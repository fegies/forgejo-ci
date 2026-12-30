from __future__ import annotations

# Shared fixtures for the fegies-ci test harness (Python 3 stdlib only).
#
# Provides:
#   * REPO_ROOT / MOCK_PATH: stable paths independent of the caller's cwd
#     (also used by tests that must import sibling modules under exotic
#     discovery modes: ``sys.path`` includes this file's directory).
#   * free_port(): pick a loopback port for the mock subprocess.
#   * MockForgejoServer: spawn tests/mock_forgejo.py, wait for readiness on
#     GET /api/v1/version, offer tiny REST + /_inspect/ helpers, and stop()
#     via SIGTERM while ASSERTING the clean (exit 0) shutdown contract.
#   * MockServerTest: unittest mixin giving a class-scoped server
#     (setUpClass spawns, class cleanup stops) with a per-test state reset
#     through POST /_inspect/reset.
#   * MockForgejoServer.jobs()/enqueue_jobs()/repos()/set_repos() for the
#     dispatcher-facing mock endpoints (/_inspect/jobs, /_inspect/repos).
#   * script_env / run_lib_script / scratch helpers for the remaining
#     shell-script contract tests in tests/test_scripts.py (guest push hook,
#     nested-KVM check; os.environ["PATH"] is passed through, as imposed).
#     The host-side register/boot/prune scripts are gone — fegies-ci-run /
#     fegies-ci-dispatch (lib/fegies-ci-dispatch, Rust) replace them.
#
# Sandbox-safe: the child only depends on sys.executable, the mock's file
# path, and stdlib defaults (tempfile honors any TMPDIR the build sets).

import http.client
import json
import os
import shutil
import socket
import subprocess
import sys
import tempfile
import time
import unittest

_HERE = os.path.dirname(os.path.abspath(__file__))
if _HERE not in sys.path:
    sys.path.insert(0, _HERE)

REPO_ROOT = os.path.dirname(_HERE)
MOCK_PATH = os.path.join(_HERE, "mock_forgejo.py")

MOCK_HOST = "127.0.0.1"
READY_TIMEOUT = 15.0        # seconds until GET /api/v1/version must answer
STOP_TIMEOUT = 15.0         # seconds until the SIGTERM'ed child must be gone
REQUEST_TIMEOUT = 10.0
SCRIPT_TIMEOUT = 60.0

# Registration endpoint under test for the default FEGIES_ORG ("fegies").
REGISTER_PATH = "/api/v1/orgs/fegies/actions/runners"


def free_port() -> int:
    """Bind-once-throw-away port pick (small TOCTOU window, fine for tests)."""
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as sock:
        sock.bind((MOCK_HOST, 0))
        return sock.getsockname()[1]


def closed_port() -> int:
    """A loopback port with (almost surely) nothing listening behind it."""
    return free_port()


class MockForgejoServer:
    """Subprocess wrapper around tests/mock_forgejo.py."""

    def __init__(self, token: str = "fegies-test-token",
                 state_file: str | None = None, quiet: bool = True,
                 port: int | None = None) -> None:
        self.token = token
        self.port = port if port is not None else free_port()
        self.base_url = f"http://{MOCK_HOST}:{self.port}"
        cmd = [sys.executable, MOCK_PATH, "--port", str(self.port),
               "-H", MOCK_HOST, "--token", token]
        if state_file:
            cmd += ["--state-file", state_file]
        if quiet:
            cmd += ["--quiet"]
        self.proc = subprocess.Popen(
            cmd, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
            text=False, close_fds=True)
        self._wait_ready()

    # -- lifecycle ------------------------------------------------------------- #

    def _wait_ready(self) -> None:
        deadline = time.monotonic() + READY_TIMEOUT
        last_error: Exception | None = None
        while time.monotonic() < deadline:
            if self.proc.poll() is not None:
                out, err = self.proc.communicate()
                raise AssertionError(
                    f"mock_forgejo exited early rc={self.proc.returncode}\n"
                    f"stdout={out!r}\nstderr={err!r}")
            try:
                status, _, body = self.request("GET", "/api/v1/version")
            except OSError as exc:            # connection refused while starting
                last_error = exc
                time.sleep(0.05)
                continue
            if status == 200 and json.loads(body).get("version") == "15.0.12":
                return
            time.sleep(0.05)
        self.kill()
        raise AssertionError(f"mock_forgejo not ready after {READY_TIMEOUT}s "
                             f"(last error: {last_error!r})")

    def stop(self) -> None:
        """SIGTERM + hard assertions on the clean-shutdown contract."""
        if self.proc.poll() is not None:
            return
        self.proc.terminate()                 # SIGTERM
        try:
            self.proc.communicate(timeout=STOP_TIMEOUT)
        except subprocess.TimeoutExpired:
            self.kill()
            raise AssertionError("mock_forgejo ignored SIGTERM for "
                                 f"{STOP_TIMEOUT}s; killed")
        if self.proc.returncode != 0:
            raise AssertionError(f"mock_forgejo exited rc={self.proc.returncode}, "
                                 "expected clean exit 0 on SIGTERM")

    def kill(self) -> None:
        if self.proc.poll() is None:
            self.proc.kill()
        try:
            self.proc.communicate(timeout=5)
        except subprocess.TimeoutExpired:
            pass

    # -- HTTP ------------------------------------------------------------------ #

    def request(self, method: str, path: str, body: bytes | None = None,
                headers: dict[str, str] | None = None,
                timeout: float = REQUEST_TIMEOUT):
        conn = http.client.HTTPConnection(MOCK_HOST, self.port,
                                          timeout=timeout)
        try:
            conn.request(method, path, body=body, headers=headers or {})
            resp = conn.getresponse()
            data = resp.read()
            resp_headers = {k.lower(): v for k, v in resp.getheaders()}
            return resp.status, resp_headers, data
        finally:
            conn.close()

    def send_json(self, method: str, path: str, payload,
                  headers: dict[str, str] | None = None):
        body = json.dumps(payload).encode("utf-8")
        merged = {"Content-Type": "application/json"}
        if headers:
            merged.update(headers)
        return self.request(method, path, body=body, headers=merged)

    # -- /_inspect/ helpers ------------------------------------------------------ #

    def registered(self) -> list[dict]:
        status, _, body = self.request("GET", "/_inspect/runners")
        assert status == 200, f"/_inspect/runners rc={status}: {body!r}"
        return json.loads(body)

    def logged(self) -> list[dict]:
        status, _, body = self.request("GET", "/_inspect/requests")
        assert status == 200, f"/_inspect/requests rc={status}: {body!r}"
        return json.loads(body)

    def reset(self) -> None:
        status, _, body = self.request("POST", "/_inspect/reset")
        assert status == 200 and json.loads(body) == {"ok": True}, \
            f"/_inspect/reset rc={status}: {body!r}"

    def jobs(self) -> list[dict]:
        """Seeded queued-job rows (/_inspect/jobs snapshot)."""
        status, _, body = self.request("GET", "/_inspect/jobs")
        assert status == 200, f"/_inspect/jobs rc={status}: {body!r}"
        return json.loads(body)

    def enqueue_jobs(self, payload) -> list[dict]:
        """Seed queued jobs (POST /_inspect/jobs); payload: job/list/{jobs}."""
        status, _, body = self.send_json("POST", "/_inspect/jobs", payload)
        assert status == 200, f"POST /_inspect/jobs rc={status}: {body!r}"
        return json.loads(body)

    def repos(self) -> list[dict]:
        """Org repo-map rows (/_inspect/repos snapshot)."""
        status, _, body = self.request("GET", "/_inspect/repos")
        assert status == 200, f"/_inspect/repos rc={status}: {body!r}"
        return json.loads(body)

    def set_repos(self, payload) -> list[dict]:
        """Replace the org repo map (POST /_inspect/repos)."""
        status, _, body = self.send_json("POST", "/_inspect/repos", payload)
        assert status == 200, f"POST /_inspect/repos rc={status}: {body!r}"
        return json.loads(body)


class MockServerTest(unittest.TestCase):
    """Class-scoped mock subprocess + per-request-log/state reset per test."""

    MOCK_KWARGS: dict = {}

    @classmethod
    def setUpClass(cls) -> None:
        cls.mock = MockForgejoServer(**cls.MOCK_KWARGS)
        cls.addClassCleanup(cls.mock.stop)

    def setUp(self) -> None:
        self.mock.reset()

    # -- tiny asserts helpers --------------------------------------------------- #

    def assertHeaderContentLength(self, headers: dict[str, str],
                                  body: bytes) -> None:
        self.assertIn("content-length", headers)
        self.assertEqual(int(headers["content-length"]), len(body))


# --------------------------------------------------------------------------- #
# Script-contract helpers
# --------------------------------------------------------------------------- #


def lib_script(name: str) -> str:
    path = os.path.join(REPO_ROOT, "lib", name)
    return path


def script_env(env: dict[str, str] | None = None,
               keep_path: bool = True) -> dict[str, str]:
    """Environment for lib/*.sh runs: os.environ copy with overrides.
    PATH is passed through from os.environ (contract), never rebuilt.
    Any stray FEGIES_*/CREDENTIALS_DIRECTORY values are stripped first so
    the CI environment cannot silently alter the contract under test."""
    base = {k: v for k, v in os.environ.items()
            if not k.startswith("FEGIES_") and k != "CREDENTIALS_DIRECTORY"}
    if keep_path:
        base["PATH"] = os.environ.get("PATH", "/usr/bin:/bin")
    if env:
        base.update(env)
    return base


def run_lib_script(name: str, env: dict[str, str],
                   cwd: str | None = None) -> subprocess.CompletedProcess:
    path = lib_script(name)
    if not os.path.exists(path):
        raise unittest.SkipTest(f"lib/{name} not in tree yet")
    return subprocess.run(
        ["bash", path], env=env, cwd=cwd,
        stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
        timeout=SCRIPT_TIMEOUT)


def scratch_dir(test: unittest.TestCase, prefix: str = "fegies-test-") -> str:
    directory = tempfile.mkdtemp(prefix=prefix)
    test.addCleanup(shutil.rmtree, directory, ignore_errors=True)
    return directory


def write_file(path: str, content: str, mode: int | None = None) -> str:
    parent = os.path.dirname(path)
    if parent:
        os.makedirs(parent, exist_ok=True)
    with open(path, "w", encoding="utf-8") as fh:
        fh.write(content)
    if mode is not None:
        os.chmod(path, mode)
    return path
