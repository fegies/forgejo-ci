from __future__ import annotations

# Behavioral + contract tests for the host-side nginx pull-through mirror
# (modules/nix-mirror.nix; flake checks `nix-mirror-nginx-t` /
# `nix-mirror-runtime`).
#
# Fixture: a stub origin (stdlib http.server, per-path hit counters) serves
# /nix-cache-info, fixture *.narinfo, and fake /nar/<...> blobs. The test
# boots the MODULE-rendered nginx config as a subprocess and drives the
# mirror port, asserting:
#
#   * the guest-contract mirror URL http://10.0.2.2:<port> is consistent
#     with the rendered listener
#   * option -> config text plumbing (maxCacheSize=77M reaches
#     proxy_cache_path, TTL pattern, cache lock, loopback bind, TLS setup,
#     no root `user` directive)
#   * /nix-cache-info passthrough (incl. `Priority: 40`) with short TTL
#   * narinfo positive-cached: a 2nd fill does NOT re-hit the origin
#   * narinfo 404 negative-cached: a 2nd 404 within TTL does NOT re-hit
#   * /nar/* cached
#   * proxy_cache_lock herd collapse: parallel identical narinfo lookups
#     collapse to exactly ONE origin hit
#   * unknown paths pass through UNCACHED (origin re-hit every time)
#   * the mirror forwards the upstream Host and strips Accept-Encoding
#     (so a gzip-asking client can't poison the cache for nix)
#   * non-GET/HEAD methods (POST/PUT/DELETE) are rejected by nginx and
#     never reach the origin (`limit_except GET HEAD { deny all; }`)
#   * error logging is conditional (`map $status` + `access_log ... if=`):
#     2xx/3xx cache traffic silent, 4xx/5xx journal-logged
#
# Config resolution (zero nix dependency on the env path):
#   1. FEGIES_NIX_MIRROR_* env vars — set by `checks.nix-mirror-runtime`
#      (sandboxed build).
#   2. fallback for `nix develop -c python3 -m unittest discover -s tests`:
#      `nix build --offline .#checks.x86_64-linux.nix-mirror-runtime` and
#      read the config/ports/binaries materialized in its $out. This needs
#      the store primed (run `nix flake check` first); else the suite skips
#      with an actionable message.
#
# Sandbox-safety: only stdlib, everything binds 127.0.0.1 (loopback is
# available inside the Nix build sandbox), no /nix-cache-info requests are
# made before readiness (a raw socket connect is used so counters stay
# pristine), and the exact 60 s TTLs are pinned via config-text assertions
# (not by sleeping for minutes).

import http.client
import os
import re
import shutil
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

_HERE = os.path.dirname(os.path.abspath(__file__))

HOST = "127.0.0.1"
READY_TIMEOUT = 15.0        # seconds until the mirror port must accept
STOP_TIMEOUT = 15.0         # seconds until the SIGTERM'ed nginx must be gone
REQUEST_TIMEOUT = 10.0
NIX_BUILD_TIMEOUT = 600.0

# The flake checks render the module with this (unusual) upstream stub port
# and a non-default maxCacheSize; the values are shared literals with the
# flake check below — keep them in sync if you change the check.
STUB_PORT = 44921
CHECK_MAX_CACHE_SIZE = "77M"


# --------------------------------------------------------------------------- #
# Stub origin: counts every request it actually serves, plus records the
# FIRST request's headers per path (for the Host / Accept-Encoding asserts).
# --------------------------------------------------------------------------- #

_INFO_PATH = "/nix-cache-info"
_INFO_BODY = b"StoreDir: /nix/store\nWantMassQuery: 1\nPriority: 40\n"

_POSITIVE = "/aaaa1111-hello.narinfo"
_POSITIVE_BODY = (
    b"URL: nar/5555aaaa.nar.xz\n"
    b"Compression: xz\n"
    b"FileHash: sha256:0a25d1a4a5f0e3f6f0c7eba5f0cba6c3b3cfe1b1\n"
    b"FileSize: 123\n"
    b"NarHash: sha256:63b3e5b2cfec3d3e6a3e697e56cbcb0bdfd1b5a2\n"
    b"NarSize: 123\n"
    b"Sig: fixture-fegies-test:AAAA\n"
)

# Unlisted narinfo/nar paths answer 404 (persistent negative fixture).
_MISS = "/ffff0000-missing.narinfo"
_HERD = "/eeee1111-herd.narinfo"
_PASSTHROUGH = "/unknown-nix-cache-path"

_NAR = "/nar/bbbb2222.nar"
_NAR_BODY = b"nar-bytes-0001"

_HEADERS = "/cccc3333-headers.narinfo"


class _StubOriginHandler(BaseHTTPRequestHandler):
    """One stub origin response table: fixtures else 404."""

    def log_message(self, *args, **kwargs) -> None:  # keep the output clean
        pass

    def _record_and_answer(self) -> None:
        stub = self.server.stub
        fixture = _FIXTURES.get(self.path)
        with stub.lock:
            stub.counts[self.path] = stub.counts.get(self.path, 0) + 1
            stub.methods.append((self.command, self.path))
            stub.first_headers.setdefault(
                self.path,
                {k.lower(): v for k, v in self.headers.items()})
        if fixture is None:
            status, ctype, body = 404, "text/plain", b"not found"
        else:
            status, ctype, body = fixture
        self.send_response(status)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self) -> None:
        self._record_and_answer()

    def do_HEAD(self) -> None:
        self._record_and_answer()

    def do_POST(self) -> None:
        self._record_and_answer()

    def do_PUT(self) -> None:
        self._record_and_answer()

    def do_DELETE(self) -> None:
        self._record_and_answer()


_FIXTURES = {
    _INFO_PATH: (200, "text/plain", _INFO_BODY),
    _POSITIVE: (200, "text/plain", _POSITIVE_BODY),
    _NAR: (200, "application/octet-stream", _NAR_BODY),
    _HEADERS: (200, "text/plain", _POSITIVE_BODY),
}


class _StubOrigin:
    """Counting stub upstream on loopback."""

    def __init__(self, port: int) -> None:
        self.port = port
        self.lock = threading.Lock()
        self.counts: dict[str, int] = {}
        self.methods: list[tuple[str, str]] = []
        self.first_headers: dict[str, dict[str, str]] = {}
        self.httpd = ThreadingHTTPServer((HOST, port), _StubOriginHandler)
        self.httpd.stub = self
        self._thread = threading.Thread(target=self.httpd.serve_forever,
                                        daemon=True)
        self._thread.start()

    def requests(self, path: str) -> int:
        with self.lock:
            return self.counts.get(path, 0)

    def headers_of(self, path: str) -> dict[str, str]:
        with self.lock:
            return dict(self.first_headers[path])

    def stop(self) -> None:
        self.httpd.shutdown()
        self.httpd.server_close()
        self._thread.join(5)


# --------------------------------------------------------------------------- #
# Context resolution: module-rendered nginx config + binaries.
# --------------------------------------------------------------------------- #

def _resolve_context(cls) -> dict:
    """Return {config, nginx, mirror_port, stub_port, mirror_url}.

    Either straight from the flake-check environment, or via a fallback
    `nix build --offline` of the runtime check (which materializes the
    same artifacts into its $out). Raises unittest.SkipTest if neither is
    reachable — the flake checks still cover the module in that case.
    """
    env = os.environ
    if env.get("FEGIES_NIX_MIRROR_CONFIG"):
        try:
            return {
                "config": env["FEGIES_NIX_MIRROR_CONFIG"],
                "nginx": env["FEGIES_NGINX_BIN"],
                "mirror_port": int(env["FEGIES_NIX_MIRROR_PORT"]),
                "stub_port": int(env["FEGIES_NIX_MIRROR_STUB_PORT"]),
                "mirror_url": env["FEGIES_NIX_MIRROR_URL"],
                "source": "env",
            }
        except KeyError as exc:
            raise AssertionError(
                f"FEGIES_NIX_MIRROR_CONFIG is set but {exc} is missing — "
                "the flake check wiring is broken") from None

    nix = shutil.which("nix")
    if nix is None:
        raise unittest.SkipTest(
            "no FEGIES_NIX_MIRROR_* env and no nix on PATH — run this "
            "suite inside `nix develop` (after `nix flake check` primed "
            "the store), or via the `nix-mirror-runtime` flake check")

    machine = os.uname().machine
    if not sys.platform.startswith("linux") or machine not in (
            "x86_64", "aarch64"):
        raise unittest.SkipTest(
            f"the nix-mirror-runtime fallback check is only wired for "
            f"linux x86_64/aarch64, not {machine}")

    build_dir = tempfile.mkdtemp(prefix="fegies-nix-mirror-context-")
    cls.addClassCleanup(shutil.rmtree, build_dir, ignore_errors=True)
    link = os.path.join(build_dir, "check")
    repo_root = os.path.dirname(_HERE)
    system = f"{machine}-linux"
    proc = subprocess.run(
        [nix, "build", "--offline", "-o", link,
         f"{repo_root}#checks.{system}.nix-mirror-runtime"],
        capture_output=True, text=True, timeout=NIX_BUILD_TIMEOUT)
    if proc.returncode != 0:
        raise unittest.SkipTest(
            "nix build --offline .#checks.x86_64-linux.nix-mirror-runtime "
            "failed (has `nix flake check` run yet / is the store primed "
            f"offline?)\n{proc.stderr[-2000:]}")
    def _read_out(name: str) -> str:
        with open(os.path.join(link, name), "r", encoding="utf-8") as fh:
            return fh.read()

    return {
        "config": os.path.join(link, "nginx.conf"),
        "nginx": os.path.join(link, "bin", "nginx"),
        "mirror_port": int(_read_out("mirror-port")),
        "stub_port": int(_read_out("stub-port")),
        "mirror_url": _read_out("mirror-url").strip(),
        "source": "nix-fallback",
    }


# --------------------------------------------------------------------------- #

class MirrorRuntimeSuite(unittest.TestCase):
    """Class-scoped stub origin + module-rendered nginx subprocess."""

    @classmethod
    def setUpClass(cls) -> None:
        cls.ctx = _resolve_context(cls)
        cls.prefix = tempfile.mkdtemp(prefix="fegies-nix-mirror-run-")
        cls.addClassCleanup(shutil.rmtree, cls.prefix, ignore_errors=True)
        # proxy_cache_path's top dir (nginx creates the levels/tmp dirs).
        os.makedirs(os.path.join(cls.prefix, "cache"), exist_ok=True)

        cls.stub = _StubOrigin(cls.ctx["stub_port"])
        cls.addClassCleanup(cls.stub.stop)

        # Parse first — same `nginx -t` contract as the flake check, so a
        # config error surfaces with the parser output, not a readiness wait.
        parsed = subprocess.run(
            [cls.ctx["nginx"], "-t", "-p", cls.prefix, "-c", cls.ctx["config"]],
            capture_output=True, text=True, timeout=30)
        if parsed.returncode != 0:
            raise AssertionError(
                f"nginx -t failed on the module config:\n{parsed.stderr}")

        cls.proc = subprocess.Popen(
            [cls.ctx["nginx"], "-p", cls.prefix, "-c", cls.ctx["config"],
             "-g", "daemon off;"],
            stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        cls.ready = False
        cls.addClassCleanup(cls._shutdown_nginx)
        cls._wait_ready()
        cls.ready = True

    @classmethod
    def _shutdown_nginx(cls) -> None:
        if cls.proc.poll() is None:
            cls.proc.terminate()               # SIGTERM (fast shutdown)
            try:
                cls.proc.communicate(timeout=STOP_TIMEOUT)
            except subprocess.TimeoutExpired:
                cls.proc.kill()
                cls.proc.communicate()
                raise AssertionError(
                    f"nginx ignored SIGTERM for {STOP_TIMEOUT}s; killed")
        # The clean-exit contract is asserted on the successful path; when
        # readiness never happened, keep the readiness error as the root
        # cause instead of masking it with a teardown report.
        if cls.ready and cls.proc.returncode != 0:
            raise AssertionError(
                f"nginx did not exit cleanly on SIGTERM (rc={cls.proc.returncode})")

    @classmethod
    def _wait_ready(cls) -> None:
        """Poll the mirror port until OUR nginx answers: a foreign listener
        on the port must not be mistaken for readiness, so readiness means
        a dedicated probe path is served from a COLD cache (first fill =
        MISS) by an origin fetch of ours."""
        probe = "/fegies-nix-mirror-readiness.narinfo"
        deadline = time.monotonic() + READY_TIMEOUT
        last: Exception | None = None
        while time.monotonic() < deadline:
            if cls.proc.poll() is not None:
                out, err = cls.proc.communicate()
                hint = ""
                if "Address already in use" in (out + err).decode(
                        "utf-8", errors="replace"):
                    hint = (f" — is something else on "
                            f"127.0.0.1:{cls.ctx['mirror_port']} "
                            "(a leftover nginx?)")
                raise AssertionError(
                    f"nginx exited early rc={cls.proc.returncode}{hint}\n"
                    f"stdout={out!r}\nstderr={err!r}")
            try:
                status, headers, _ = cls._get(probe)
                if status == 404 and \
                        headers.get("x-fegies-nix-cache") == "MISS":
                    return
                last = AssertionError(
                    f"readiness probe answered {status} "
                    f"(cache: {headers.get('x-fegies-nix-cache')}) — "
                    f"unexpected listener on "
                    f"127.0.0.1:{cls.ctx['mirror_port']}?")
            except OSError as exc:
                last = exc
            time.sleep(0.05)
        raise AssertionError(f"nginx not ready after {READY_TIMEOUT}s "
                             f"(last error: {last!r})")

    # -- helpers ------------------------------------------------------------- #

    @classmethod
    def _get(cls, path: str):
        conn = http.client.HTTPConnection(HOST, cls.ctx["mirror_port"],
                                          timeout=REQUEST_TIMEOUT)
        try:
            conn.request("GET", path)
            resp = conn.getresponse()
            data = resp.read()
            headers = {k.lower(): v for k, v in resp.getheaders()}
            return resp.status, headers, data
        finally:
            conn.close()

    # -- contract ------------------------------------------------------------ #

    def test_mirror_url_contract(self) -> None:
        """The exported guest-contract URL matches the rendered listener,
        and the default port stays pinned (guests are wired to it)."""
        self.assertEqual(self.ctx["mirror_url"],
                         f"http://10.0.2.2:{self.ctx['mirror_port']}")
        self.assertEqual(self.ctx["mirror_port"], 4129)

    def test_options_reach_config_text(self) -> None:
        """Option plumbing, pinned TTLs, and hygiene of the rendered config."""
        with open(self.ctx["config"], "r", encoding="utf-8") as fh:
            text = fh.read()
        self.assertIn(f"listen 127.0.0.1:{self.ctx['mirror_port']};", text)
        self.assertIn(f"proxy_pass http://127.0.0.1:{self.ctx['stub_port']};",
                      text)
        # maxCacheSize option (non-default 77M from the check host) flows
        # into proxy_cache_path max_size.
        self.assertIn(f"max_size={CHECK_MAX_CACHE_SIZE}", text)
        # TTL pattern: nar 365d / narinfo 24h positive + 60s negative /
        # nix-cache-info 60s.
        self.assertIn("proxy_cache_valid 200 365d;", text)
        self.assertIn("proxy_cache_valid 200 24h;", text)
        self.assertIn("proxy_cache_valid 404 1m;", text)
        self.assertIn("proxy_cache_valid 200 1m;", text)
        # Thundering-herd collapse + stale-on-error resilience.
        self.assertIn("proxy_cache_lock on;", text)
        self.assertIn("proxy_cache_use_stale", text)
        # TLS-to-origin setup (SNI + verify against the CA bundle).
        self.assertIn("proxy_ssl_server_name on;", text)
        self.assertIn("proxy_ssl_verify on;", text)
        # Identity-encoding only (gzip-cache poisoning guard).
        self.assertIn('proxy_set_header Accept-Encoding "";', text)
        # nginx must run as the unit's user, never via a root `user`
        # directive (it warns/ignores under an unprivileged master).
        self.assertIsNone(re.search(r"(?m)^\s*user\s", text),
                          "config must not contain a `user` directive")
        # Abuse hardening: read-only proxy (GET/HEAD only on every proxying
        # location) and conditional error logging (2xx/3xx silent, the rest
        # journal-logged) so runaway loops are observable without request spam.
        self.assertIn("limit_except GET HEAD {", text)
        self.assertIn("map $status $fegies_log_error", text)
        self.assertIn("access_log stderr fegies_error if=$fegies_log_error;",
                      text)
        self.assertNotIn("access_log off;", text)

    # -- runtime behavior ---------------------------------------------------- #

    def test_nix_cache_info_passthrough(self) -> None:
        """200 body passes through byte-exact (Priority included) and the
        short TTL caches it: the 2nd request does not hit the origin."""
        status, headers, body = self._get(_INFO_PATH)
        self.assertEqual(status, 200)
        self.assertEqual(body, _INFO_BODY)
        self.assertIn(b"Priority: 40", body)
        self.assertEqual(headers["x-fegies-nix-cache"], "MISS")

        status, headers, body = self._get(_INFO_PATH)
        self.assertEqual(status, 200)
        self.assertEqual(body, _INFO_BODY)
        self.assertEqual(headers["x-fegies-nix-cache"], "HIT")
        self.assertEqual(self.stub.requests(_INFO_PATH), 1)

    def test_narinfo_positive_cached(self) -> None:
        status, _, body = self._get(_POSITIVE)
        self.assertEqual(status, 200)
        self.assertEqual(body, _POSITIVE_BODY)      # signatures not touched

        status, headers, _ = self._get(_POSITIVE)
        self.assertEqual(status, 200)
        self.assertEqual(headers["x-fegies-nix-cache"], "HIT")
        self.assertEqual(self.stub.requests(_POSITIVE), 1)

    def test_narinfo_404_negative_cached(self) -> None:
        """A miss is cached (60s): the 2nd 404 comes from the mirror, so the
        origin does not see a retry-storm for a path that isn't there."""
        status, _, _ = self._get(_MISS)
        self.assertEqual(status, 404)

        status, headers, _ = self._get(_MISS)
        self.assertEqual(status, 404)
        self.assertEqual(headers["x-fegies-nix-cache"], "HIT")
        self.assertEqual(self.stub.requests(_MISS), 1)

    def test_nar_cached(self) -> None:
        status, _, body = self._get(_NAR)
        self.assertEqual(status, 200)
        self.assertEqual(body, _NAR_BODY)

        status, headers, _ = self._get(_NAR)
        self.assertEqual(status, 200)
        self.assertEqual(headers["x-fegies-nix-cache"], "HIT")
        self.assertEqual(self.stub.requests(_NAR), 1)

    def test_herd_lock_collapse(self) -> None:
        """N concurrent identical narinfo lookups: proxy_cache_lock must
        collapse them to exactly ONE origin request (all answers 404 here)."""
        n = 3
        barrier = threading.Barrier(n)
        results: list[tuple] = []

        def worker() -> None:
            barrier.wait()
            results.append(self._get(_HERD))

        threads = [threading.Thread(target=worker) for _ in range(n)]
        for thread in threads:
            thread.start()
        for thread in threads:
            thread.join(REQUEST_TIMEOUT)

        self.assertEqual(len(results), n)
        for status, headers, _ in results:
            self.assertEqual(status, 404)
            self.assertIn(headers["x-fegies-nix-cache"], ("MISS", "HIT"))
        self.assertEqual(self.stub.requests(_HERD), 1)

    def test_unknown_path_uncached_passthrough(self) -> None:
        """Everything outside the nix-cache URI shapes goes straight to the
        origin, uncached: the origin re-answers identical requests."""
        for _ in range(2):
            status, _, _ = self._get(_PASSTHROUGH)
            self.assertEqual(status, 404)
        self.assertEqual(self.stub.requests(_PASSTHROUGH), 2)

    def test_non_get_methods_rejected(self) -> None:
        """`limit_except GET HEAD { deny all; }` keeps the mirror read-only:
        a POST/PUT/DELETE to any proxying location never reaches the origin
        (nginx answers 403/405 itself)."""
        for method in ("POST", "PUT", "DELETE"):
            for path in (_PASSTHROUGH, _POSITIVE):
                conn = http.client.HTTPConnection(
                    HOST, self.ctx["mirror_port"], timeout=REQUEST_TIMEOUT)
                try:
                    conn.request(method, path, body=b"x")
                    resp = conn.getresponse()
                    resp.read()
                    self.assertIn(resp.status, (403, 405),
                                  f"{method} {path} answered {resp.status}")
                finally:
                    conn.close()
        # The origin never saw any of those methods.
        bad = [m for m in self.stub.methods
               if m[0] != "GET" and m[1] in (_PASSTHROUGH, _POSITIVE)]
        self.assertEqual(bad, [], f"non-GET reached the origin: {bad}")

    def test_upstream_request_shape(self) -> None:
        """The origin sees the configured upstream Host and no
        Accept-Encoding (an empty value removes the header): encoded-body
        cache poisoning is structurally impossible."""
        status, _, _ = self._get(_HEADERS)
        self.assertEqual(status, 200)
        headers = self.stub.headers_of(_HEADERS)
        self.assertEqual(headers.get("host"),
                         f"{HOST}:{self.ctx['stub_port']}")
        self.assertNotIn("accept-encoding", headers)
        self.assertNotIn("connection", headers)


if __name__ == "__main__":
    unittest.main()
