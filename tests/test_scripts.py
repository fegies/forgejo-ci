from __future__ import annotations

# Script-contract tests for the remaining host/guest shell scripts:
#
#   lib/fegies-ci-nix-push-hook.sh     guest post-build-hook push contract
#                                      (WORKSTREAM B)
#   lib/fegies-ci-nested-kvm-check.sh  host nested-KVM boot oneshot decision table
#
# The old host-side scripts — lib/fegies-ci-register.sh, lib/fegies-ci-boot.sh
# and lib/fegies-ci-prune.sh — were replaced by the Rust crate
# lib/fegies-ci-dispatch (`fegies-ci-run` per-job launcher, `fegies-ci-dispatch`
# org jobs-list dispatcher loop). Their contract tests (register/prune/ledger,
# repo-scoped registration, attic seed/mint shape, orphan pruning) now live in
# the crate's own unit/integration tests (lib/fegies-ci-dispatch/tests/*.rs,
# run via `cargo test` / the flake's package build) and against the mock in
# tests/test_rest.py for the mock's jobs/repos endpoints.
#
# When a script is not in tree, its tests SKIP with "lib/fegies-ci-*.sh not in
# tree yet" (the suite still passes here, and runs fully where the whole tree
# is checked out - CI). When present, each script is executed as a subprocess
# (`bash <script>`) with os.environ["PATH"] passed through: the devShell /
# nix flake check environment guarantees the tools on PATH, everything else
# comes from the sandbox environment.
#
#   push hook env: GITHUB_EVENT_NAME / FORGEJO_EVENT_NAME (pull_request skips
#   the push), FEGIES_ATTIC_CACHE / FEGIES_ATTIC_SERVER_URL /
#   FEGIES_ATTIC_TOKEN (missing ⇒ silent no-op), OUT_PATHS (space-separated
#   store paths pushed via xargs under `timeout 300 attic push --no-closure
#   <cache> ...`); a failed push logs a warning and never fails the build.
#
#   nested-kvm check env knobs (tests only): FEGIES_SYS_ROOT (sysfs root
#   stub) and FEGIES_DEV_KVM (device node to probe). Real host default env is
#   left unstubbed by the knobs (see the test).
#
# tests/README note: run everything via
#   nix develop -c python3 -m unittest discover -s tests -v

import glob
import json
import os
import shutil
import subprocess
import sys
import time
import unittest

_HERE = os.path.dirname(os.path.abspath(__file__))
if _HERE not in sys.path:
    sys.path.insert(0, _HERE)

from support import (REPO_ROOT, free_port,  # noqa: E402
                     lib_script, run_lib_script, scratch_dir,
                     script_env, write_file)

# Fixtures shared by the push-hook and nested-KVM-check suites.
REPO_ATTACH = "projectx"                     # attic cache/repo fixture name
ATTIC_BASE_URL = "http://10.0.2.2:4130"
ATTIC_CACHE_URL = f"{ATTIC_BASE_URL}/{REPO_ATTACH}"
FAKE_ATTIC_TOKEN = "eyJfaGQucGF0dGVybi5sb29rLnJzLXNpZ25lZC5tb2Nr"  # JWT-shaped

NO_LIB_SH_MSG = "lib/fegies-ci-*.sh not in tree yet"


# --------------------------------------------------------------------------- #
# nix post-build push hook contract
# --------------------------------------------------------------------------- #

PUSH_HOOK_NAME = "fegies-ci-nix-push-hook.sh"


def _make_push_hook_fixtures(tmp: str) -> str:
    """PATH stub dir: an `attic` stub (records argv; simulates failure when
    FEGIES_TEST_ATTIC_FAIL=1 in the hook's env) and a `timeout` stub (proves
    the hook bounds the push itself, then runs the real target). Records one
    JSON line per invocation into $FEGIES_TEST_HOOK_LOG as
    {"bin": <name>, "argv": [...]}. Returns the stub dir for PATH prepending."""
    stub_dir = os.path.join(tmp, "hook-bin")
    os.mkdir(stub_dir)
    recorder = write_file(os.path.join(tmp, "hook-recorder.py"), f'''
import json
import os
import sys

bin = os.environ["FEGIES_TEST_BIN"]
args = sys.argv[1:]
log = os.environ["FEGIES_TEST_HOOK_LOG"]
with open(log, "a", encoding="utf-8") as fh:
    fh.write(json.dumps({{"bin": bin, "argv": args}}) + "\\n")
if bin == "attic" and os.environ.get("FEGIES_TEST_ATTIC_FAIL") == "1":
    print("failing on purpose", file=sys.stderr)
    sys.exit(1)
if bin == "timeout":
    os.execvp(args[1], args[1:])  # bound-by-convention: run the real target
sys.exit(0)
''')
    for name in ("attic", "timeout"):
        write_file(os.path.join(stub_dir, name),
                   f"#!/usr/bin/env bash\nexport FEGIES_TEST_BIN={name}\n"
                   f"exec {sys.executable} {recorder} \"$@\"\n",
                   mode=0o755)
    return stub_dir


class NixPushHookContractTests(unittest.TestCase):
    """lib/fegies-ci-nix-push-hook.sh — the guest's post-build-hook."""

    @classmethod
    def setUpClass(cls):
        if not os.path.exists(os.path.join(REPO_ROOT, "lib", PUSH_HOOK_NAME)):
            raise unittest.SkipTest("lib/fegies-ci-nix-push-hook.sh not in tree yet")

    def _run_hook(self, extra_env: dict[str, str]) -> subprocess.CompletedProcess:
        tmp = scratch_dir(self)
        stub_dir = _make_push_hook_fixtures(tmp)
        log = os.path.join(tmp, "hook.log")
        env = script_env({
            "PATH": stub_dir + os.pathsep + os.environ.get("PATH", ""),
            "FEGIES_TEST_HOOK_LOG": log,
        })
        env.update(extra_env)
        proc = run_lib_script(PUSH_HOOK_NAME, env, cwd=tmp)
        invocations: list[dict] = []
        if os.path.exists(log):
            with open(log, encoding="utf-8") as fh:
                invocations = [json.loads(line) for line in fh if line.strip()]
        return proc, invocations

    def test_pull_request_event_skips_the_push(self):
        env = {"GITHUB_EVENT_NAME": "pull_request",
               "FEGIES_ATTIC_CACHE": REPO_ATTACH,
               "FEGIES_ATTIC_SERVER_URL": ATTIC_BASE_URL,
               "FEGIES_ATTIC_TOKEN": FAKE_ATTIC_TOKEN,
               "OUT_PATHS": "/nix/store/pr-x-a /nix/store/pr-x-b"}
        proc, invoked = self._run_hook(env)
        context = f"stdout={proc.stdout!r}\nstderr={proc.stderr!r}"
        self.assertEqual(proc.returncode, 0, context)
        self.assertEqual(invoked, [], "a PR build must not push to the cache")
        self.assertIn("pull_request", proc.stderr + proc.stdout)

    def test_forgejo_event_name_mirrors_the_guard(self):
        env = {"FORGEJO_EVENT_NAME": "pull_request",
               "FEGIES_ATTIC_CACHE": REPO_ATTACH,
               "FEGIES_ATTIC_SERVER_URL": ATTIC_BASE_URL,
               "FEGIES_ATTIC_TOKEN": FAKE_ATTIC_TOKEN,
               "OUT_PATHS": "/nix/store/pr-x-a"}
        proc, invoked = self._run_hook(env)
        self.assertEqual(proc.returncode, 0)
        self.assertEqual(invoked, [])

    def test_normal_push_passes_out_paths_via_xargs_and_under_timeout(self):
        out_paths = "/nix/store/pr-x-a /nix/store/pr-x-b"
        env = {"GITHUB_EVENT_NAME": "push",
               "FEGIES_ATTIC_CACHE": REPO_ATTACH,
               "FEGIES_ATTIC_SERVER_URL": ATTIC_BASE_URL,
               "FEGIES_ATTIC_TOKEN": FAKE_ATTIC_TOKEN,
               "DRV_NAME": "pr-drv",
               "OUT_PATHS": out_paths}
        proc, invoked = self._run_hook(env)
        context = f"stdout={proc.stdout!r}\nstderr={proc.stderr!r}"
        self.assertEqual(proc.returncode, 0, context)
        attic_runs = [i for i in invoked if i["bin"] == "attic"]
        self.assertEqual(len(attic_runs), 1, invoked)
        self.assertEqual(attic_runs[0]["argv"],
                         ["push", "--no-closure", REPO_ATTACH,
                          "/nix/store/pr-x-a", "/nix/store/pr-x-b"])
        t = [i for i in invoked if i["bin"] == "timeout"]
        self.assertEqual(len(t), 1, "the push must be under `timeout`")
        self.assertEqual(t[0]["argv"][:2], ["300", "xargs"])

    def test_empty_or_missing_out_paths_is_a_silent_noop(self):
        for extra in ({"OUT_PATHS": ""}, {}):
            with self.subTest(extra=extra):
                env = {"GITHUB_EVENT_NAME": "push",
                       "FEGIES_ATTIC_CACHE": REPO_ATTACH,
                       "FEGIES_ATTIC_SERVER_URL": ATTIC_BASE_URL,
                       "FEGIES_ATTIC_TOKEN": FAKE_ATTIC_TOKEN}
                env.update(extra)
                proc, invoked = self._run_hook(env)
                self.assertEqual(proc.returncode, 0)
                self.assertEqual(invoked, [])

    def test_missing_attic_env_is_a_silent_noop(self):
        proc, invoked = self._run_hook({"OUT_PATHS": "/nix/store/pr-x"})
        self.assertEqual(proc.returncode, 0)
        self.assertEqual(invoked, [])

    def test_config_toml_quotes_special_chars(self):
        # Seed-derived env values must not break out of the TOML string (a
        # `"` or `\` in the server URL/token) and a newline skips the push.
        import tomllib
        tmp = scratch_dir(self)
        stub_dir = _make_push_hook_fixtures(tmp)
        captured = os.path.join(tmp, "captured")
        # At the moment `attic` runs, XDG_CONFIG_HOME points at the throwaway
        # dir holding attic/config.toml (removed when the hook exits) — save it.
        attic_stub = os.path.join(stub_dir, "attic")
        with open(attic_stub, encoding="utf-8") as fh:
            script = fh.read()
        write_file(attic_stub, script.replace(
            'exec ', f'cp "$XDG_CONFIG_HOME/attic/config.toml" {captured} 2>/dev/null; exec '),
            mode=0o755)
        env = script_env({
            "PATH": stub_dir + os.pathsep + os.environ.get("PATH", ""),
            "FEGIES_TEST_HOOK_LOG": os.path.join(tmp, "hook.log"),
            "GITHUB_EVENT_NAME": "push",
            "FEGIES_ATTIC_CACHE": REPO_ATTACH,
            "FEGIES_ATTIC_SERVER_URL": 'http://10.0.2.2:4130/' + '"\\inject',
            "FEGIES_ATTIC_TOKEN": 'tok"\\en',
            "OUT_PATHS": "/nix/store/pr-x",
        })
        proc = run_lib_script(PUSH_HOOK_NAME, env, cwd=tmp)
        self.assertEqual(proc.returncode, 0, proc.stderr)
        with open(captured, "rb") as fh:
            cfg = tomllib.load(fh)
        self.assertEqual(cfg["servers"]["fleet"]["endpoint"],
                         'http://10.0.2.2:4130/"\\inject/')
        self.assertEqual(cfg["servers"]["fleet"]["token"], 'tok"\\en')

    def test_newline_in_attic_env_skips_the_push(self):
        env = {"GITHUB_EVENT_NAME": "push",
               "FEGIES_ATTIC_CACHE": REPO_ATTACH,
               "FEGIES_ATTIC_SERVER_URL": "http://10.0.2.2:4130\ninjected = 1",
               "FEGIES_ATTIC_TOKEN": FAKE_ATTIC_TOKEN,
               "OUT_PATHS": "/nix/store/pr-x"}
        proc, invoked = self._run_hook(env)
        self.assertEqual(proc.returncode, 0)
        self.assertEqual([i for i in invoked if i["bin"] == "attic"], [])

    def test_failed_push_never_fails_the_build(self):
        env = {"GITHUB_EVENT_NAME": "push",
               "FEGIES_ATTIC_CACHE": REPO_ATTACH,
               "FEGIES_ATTIC_SERVER_URL": ATTIC_BASE_URL,
               "FEGIES_ATTIC_TOKEN": FAKE_ATTIC_TOKEN,
               "FEGIES_TEST_ATTIC_FAIL": "1",
               "OUT_PATHS": "/nix/store/pr-x"}
        proc, invoked = self._run_hook(env)
        self.assertEqual(proc.returncode, 0, "a push failure must NOT fail the build")
        self.assertEqual(len([i for i in invoked if i["bin"] == "attic"]), 1)
        self.assertIn("warning", proc.stderr + proc.stdout)


# --------------------------------------------------------------------------- #
# Opt-in, HOST-shell atticd round-trip (full NAR push + fetch). Skipped by
# default — and impossible INSIDE `nix flake check`: `attic push` needs a
# registered Nix store (the nix build sandbox only mounts /nix/store
# read-only and has no /nix/var, so libnix falls back to an empty chroot
# store where no real store path is "valid" — see the
# checks.x86_64-linux.atticd-roundtrip comment). Run it from a host shell
# with atticd/atticd-atticadm/attic/curl/openssl on PATH:
#   FEGIES_TEST_ATTICD_ROUNDTRIP=1 nix develop -c \
#     python3 -m unittest tests.test_scripts.AtticdRoundTripTests -v
# --------------------------------------------------------------------------- #


class AtticdRoundTripTests(unittest.TestCase):

    @classmethod
    def setUpClass(cls):
        if os.environ.get("FEGIES_TEST_ATTICD_ROUNDTRIP") != "1":
            raise unittest.SkipTest(
                "opt-in (FEGIES_TEST_ATTICD_ROUNDTRIP=1): full atticd NAR "
                "round-trip needs a HOST shell with /nix/var (a nix build "
                "sandbox cannot provide one — see the module docstring)")
        for tool in ("atticd", "attic", "curl", "openssl"):
            if shutil.which(tool) is None:
                raise unittest.SkipTest(f"{tool} not on PATH")
        # atticd-atticadm (the raw atticadm binary) ships in the SAME package
        # as atticd; the PATH-installed `atticd-atticadm` on a NixOS host is
        # the systemd-run wrapper (production path), which a unit test cannot
        # drive — mint via the sibling binary instead.
        atticd_path = shutil.which("atticd")
        cls.adm_path = os.path.join(os.path.dirname(atticd_path), "atticadm")
        if not os.path.exists(cls.adm_path):
            raise unittest.SkipTest("atticadm binary not found next to atticd")

    def test_full_roundtrip_push_and_fetch(self):
        import tempfile

        root = tempfile.mkdtemp(prefix="fegies-attic-rt-")
        self.addCleanup(shutil.rmtree, root, ignore_errors=True)
        port = free_port()
        base = f"http://127.0.0.1:{port}"
        storage = os.path.join(root, "storage")
        os.mkdir(storage)
        config = os.path.join(root, "atticd.toml")
        with open(config, "w", encoding="utf-8") as fh:
            fh.write(f'listen = "127.0.0.1:{port}"\n'
                     f'allowed-hosts = ["127.0.0.1:{port}"]\n'
                     '[database]\n'
                     f'url = "sqlite://{root}/attic.db?mode=rwc"\n'
                     '[storage]\ntype = "local"\n'
                     f'path = "{storage}"\n'
                     '[chunking]\nnar-size-threshold = 65536\nmin-size = 16384\n'
                     'avg-size = 65536\nmax-size = 262144\n')

        proc = subprocess.Popen(
            ["atticd", "-f", config, "--mode", "monolithic"],
            stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
        self.addCleanup(proc.terminate)
        self.addCleanup(lambda: (proc.stdout and proc.stdout.close(),
                                 proc.stderr and proc.stderr.close()))

        # Keep the ordering honest: the secret must exist BEFORE atticd loads
        # (in production the nixos unit hands atticd the same file via its
        # EnvironmentFile; here we hand it over via the environment).
        secret = subprocess.run(
            ["openssl", "genrsa", "-traditional", "4096"],
            capture_output=True, check=True).stdout
        secret_b64 = subprocess.run(
            ["openssl", "base64", "-A"], input=secret,
            capture_output=True, check=True).stdout.decode()
        atticd_env = dict(os.environ,
                          ATTIC_SERVER_TOKEN_RS256_SECRET_BASE64=secret_b64)

        proc = subprocess.Popen(
            ["atticd", "-f", config, "--mode", "monolithic"],
            stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
            env=atticd_env)
        self.addCleanup(proc.terminate)
        self.addCleanup(lambda: (proc.stdout and proc.stdout.close(),
                                 proc.stderr and proc.stderr.close()))

        # Wait for the loopback listener.
        deadline = time.time() + 30
        seen = "000"
        while time.time() < deadline:
            out = subprocess.run(
                ["curl", "-s", "-o", "/dev/null", "-w", "%{http_code}",
                 f"{base}/"], stdout=subprocess.PIPE, text=True).stdout.strip()
            seen = out
            if out and out != "000":
                break
            if proc.poll() is not None:
                _, atticd_err = proc.communicate(timeout=5)
                self.fail(f"atticd exited early (rc={proc.returncode}): "
                          f"{atticd_err[-800:]}")
            time.sleep(0.2)
        self.assertNotIn(seen, ("", "000"), "atticd did not listen")

        # Mint the scoped token the way fegies-ci-run does (via an
        # atticd-atticadm binary with the RS256 secret in its environment;
        # the production wrapper loads the same value from the atticd env
        # file). The secret never leaves this test's env plumbing.
        attic_adm_env = dict(os.environ,
                             ATTIC_SERVER_TOKEN_RS256_SECRET_BASE64=secret_b64)
        mint_cmd = [self.adm_path, "-f", config, "make-token",
                    "--sub", "fegies-ci-unittest", "--validity", "1h",
                    "--pull", "demo", "--push", "demo",
                    "--create-cache", "demo"]
        token = subprocess.run(mint_cmd, capture_output=True, text=True,
                               check=True, env=attic_adm_env).stdout.strip()
        self.assertTrue(token.startswith("eyJ"), token)

        # attic CLI auth is config-file-only.
        xdg = os.path.join(root, "xdg")
        os.makedirs(os.path.join(xdg, "attic"))
        with open(os.path.join(xdg, "attic", "config.toml"), "w",
                  encoding="utf-8") as fh:
            fh.write('default-server = "fleet"\n[servers.fleet]\n'
                     f'endpoint = "{base}/"\ntoken = "{token}"\n')
        env = dict(os.environ, XDG_CONFIG_HOME=xdg)

        subprocess.run(["attic", "cache", "create", "demo", "--public"],
                       env=env, check=True, capture_output=True)
        info = subprocess.run(["attic", "cache", "info", "demo"], env=env,
                              capture_output=True, text=True, check=True)
        self.assertIn("Public Key:", info.stderr)

        # The host shell has /nix/var. (realpath: PATH may host symlinked
        # out-links; the store path is what has to be valid.) Our CI pushes
        # would do the same upload path; --ignore-upstream-cache-filter only
        # because `attic` itself is ALSO hosted on cache.nixos.org — attic
        # would otherwise skip it as "already in upstream" (that filter is a
        # feature for real CI builds, which is what today's hook relies on).
        pushed = os.path.realpath(shutil.which("attic"))
        self.assertTrue(pushed.startswith("/nix/store/"), pushed)
        subprocess.run(["attic", "push", "--no-closure", "demo",
                        "--ignore-upstream-cache-filter", pushed],
                       env=env, check=True, capture_output=True, timeout=300)

        # libnix follows a file inside the store back to its store-root dir;
        # atticd keys the object (and narinfo) by the path's 32-char hash
        # (the dash-free prefix of the store basename), no name suffix.
        name = pushed[len("/nix/store/"):].split("/", 1)[0].split("-", 1)[0]
        narinfo = subprocess.run(
            ["curl", "-sf", f"{base}/demo/{name}.narinfo"],
            capture_output=True, text=True, check=True).stdout
        url = next(line.split(":", 1)[1].strip() for line in
                   narinfo.splitlines() if line.startswith("URL"))
        fetched = subprocess.run(
            ["curl", "-sf", f"{base}/demo/{url}"], capture_output=True)
        self.assertEqual(fetched.returncode, 0)
        self.assertGreater(len(fetched.stdout), 0)


# --------------------------------------------------------------------------- #
# Shell syntax / style gates for whatever lib/*.sh remain (guest push hook,
# nested-KVM check; the host register/boot/prune scripts were replaced by
# the Rust crate lib/fegies-ci-dispatch)
# --------------------------------------------------------------------------- #


class LibShellGates(unittest.TestCase):

    def _sh_files(self) -> list[str]:
        return sorted(glob.glob(os.path.join(REPO_ROOT, "lib", "*.sh")))

    def test_bash_syntax(self):
        files = self._sh_files()
        if not files:
            self.skipTest(NO_LIB_SH_MSG)
        bash = shutil.which("bash")
        if bash is None:
            self.skipTest("bash not on PATH")
        for path in files:
            with self.subTest(file=path):
                proc = subprocess.run([bash, "-n", path],
                                      stdout=subprocess.PIPE,
                                      stderr=subprocess.PIPE, text=True)
                self.assertEqual(proc.returncode, 0,
                                 f"bash -n failed for {path}:\n{proc.stderr}")

    def test_shellcheck_errors(self):
        files = self._sh_files()
        if not files:
            self.skipTest(NO_LIB_SH_MSG)
        shellcheck = shutil.which("shellcheck")
        if shellcheck is None:
            self.skipTest("shellcheck not on PATH")
        for path in files:
            with self.subTest(file=path):
                proc = subprocess.run(
                    [shellcheck, "--severity=error", path],
                    stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                    text=True)
                self.assertEqual(
                    proc.returncode, 0,
                    f"shellcheck --severity=error failed for {path}:\n"
                    f"{proc.stdout}\n{proc.stderr}")


# --------------------------------------------------------------------------- #
# Nested-KVM host check contract (modules/nested-kvm.nix oneshot script)
#
#   lib/fegies-ci-nested-kvm-check.sh — decision table (see the script
#   header): vendor detection prefers kvm_intel, ELSE kvm_amd (sysfs
#   module dirs are underscore-named; the modprobe.d side of the module
#   uses the dash alias kvm-intel) — i.e. alias-level detection with
#   kvm-intel preference. Everything non-OK exits 1 with a LOUD stderr
#   remedy; exactly one summary line on stdout on success.
#
#   Env knobs (tests): FEGIES_SYS_ROOT (sysfs root stub) and
#   FEGIES_DEV_KVM (device node to probe — the dev/kvm chardev is faked
#   with /dev/null, an existing chardev on every test host; the sandbox
#   cannot mknod a real c 10 232 node).
# --------------------------------------------------------------------------- #

NESTED_KVM_CHECK_NAME = "fegies-ci-nested-kvm-check.sh"
# timing discipline: budgets <= 60 s, no sleeps (fast probe; the budget is
# an upper bound well above any realistic execution)
NESTED_CHECK_TIMEOUT = 60


class NestedKvmCheckContractTests(unittest.TestCase):
    """lib/fegies-ci-nested-kvm-check.sh — host nested-KVM boot oneshot."""

    @classmethod
    def setUpClass(cls):
        if not os.path.exists(os.path.join(REPO_ROOT, "lib",
                                           NESTED_KVM_CHECK_NAME)):
            raise unittest.SkipTest(
                "lib/fegies-ci-nested-kvm-check.sh not in tree yet")

    # -- fixtures --------------------------------------------------------------

    def _make_sys_root(self, tmp: str, *, intel: str | None = None,
                       amd: str | None = None, chardevs: bool = True) -> str:
        """Stub sysfs root: module/<m>/parameters/nested = value.

        A value of None leaves that module absent entirely (no dir at all).
        Values are written verbatim ('Y'/'1'/'N'/'0'/garbage)."""
        root = os.path.join(tmp, "sys")
        for module, value in (("kvm_intel", intel), ("kvm_amd", amd)):
            if value is None:
                continue
            params = os.path.join(root, "module", module, "parameters")
            os.makedirs(params)
            write_file(os.path.join(params, "nested"), value + "\n")
        return root

    def _run_check(self, sys_root: str, dev_node: str | None) \
            -> subprocess.CompletedProcess:
        env = dict(script_env())
        env["FEGIES_SYS_ROOT"] = sys_root
        if dev_node is not None:
            # the script defaults to /dev/kvm without this knob; tests stub
            # it because a real c 10 232 node cannot be mknod'ed unprivileged
            env["FEGIES_DEV_KVM"] = dev_node
        path = os.path.join(REPO_ROOT, "lib", NESTED_KVM_CHECK_NAME)
        return subprocess.run(
            ["bash", path], env=env,
            stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
            timeout=NESTED_CHECK_TIMEOUT)

    # -- decision table ---------------------------------------------------------

    def test_amd_nested_on_succeeds_with_yaml_or_numeric_values(self):
        for val in ("1", "Y"):
            with self.subTest(nested=val):
                tmp = scratch_dir(self)
                sys_root = self._make_sys_root(tmp, amd=val)
                proc = self._run_check(sys_root, "/dev/null")
                context = f"stdout={proc.stdout!r}\nstderr={proc.stderr!r}"
                self.assertEqual(proc.returncode, 0, context)
                # exactly ONE summary line on stdout (the journal summary)
                self.assertEqual(
                    [line for line in proc.stdout.splitlines() if line.strip()],
                    [proc.stdout.strip()], context)
                self.assertIn("kvm_amd", proc.stdout)
                self.assertIn("nested", proc.stdout)

    def test_intel_preferred_when_both_present_and_on(self):
        tmp = scratch_dir(self)
        sys_root = self._make_sys_root(tmp, intel="1", amd="0")
        proc = self._run_check(sys_root, "/dev/null")
        context = f"stdout={proc.stdout!r}\nstderr={proc.stderr!r}"
        self.assertEqual(proc.returncode, 0, context)
        self.assertIn("kvm_intel", proc.stdout)

    def test_intel_only_ok(self):
        tmp = scratch_dir(self)
        sys_root = self._make_sys_root(tmp, intel="Y")
        proc = self._run_check(sys_root, "/dev/null")
        self.assertEqual(proc.returncode, 0,
                         f"stderr={proc.stderr!r}")
        self.assertIn("kvm_intel", proc.stdout)

    def test_no_vendor_module_fails_with_modprobe_remedy(self):
        tmp = scratch_dir(self)
        sys_root = self._make_sys_root(tmp)  # both absent (dir missing)
        proc = self._run_check(sys_root, "/dev/null")
        context = f"stdout={proc.stdout!r}\nstderr={proc.stderr!r}"
        self.assertNotEqual(proc.returncode, 0, context)
        self.assertIn("modprobe", proc.stderr)
        self.assertTrue(proc.stderr.strip(), context)

    def test_nested_off_on_detected_vendor_fails_with_reload_remedy(self):
        cases = {
            "amd-numeric": {"intel": None, "amd": "0"},
            "amd-letter": {"intel": None, "amd": "N"},
            "intel-letter": {"intel": "N", "amd": None},
        }
        for case, kwargs in cases.items():
            with self.subTest(case=case, **kwargs):
                tmp = scratch_dir(self)
                sys_root = self._make_sys_root(tmp, **kwargs)
                proc = self._run_check(sys_root, "/dev/null")
                context = f"stdout={proc.stdout!r}\nstderr={proc.stderr!r}"
                self.assertNotEqual(proc.returncode, 0, context)
                # LOUD remedy: hypercall reload path, names the vendor
                self.assertIn("modprobe -r", proc.stderr)
                self.assertIn("reload", proc.stderr)
                self.assertIn("nested=1", proc.stderr)

    def test_preferred_vendor_off_does_not_fall_through(self):
        tmp = scratch_dir(self)
        # kvm_intel present-but-off, kvm_amd on: the check must FAIL naming
        # kvm_intel (policy: present-but-off never silently falls through)
        sys_root = self._make_sys_root(tmp, intel="N", amd="1")
        proc = self._run_check(sys_root, "/dev/null")
        context = f"stdout={proc.stdout!r}\nstderr={proc.stderr!r}"
        self.assertNotEqual(proc.returncode, 0, context)
        self.assertIn("kvm_intel", proc.stderr)

    def test_unreadable_nested_parameter_treated_as_off(self):
        tmp = scratch_dir(self)
        params = os.path.join(tmp, "sys", "module", "kvm_amd", "parameters")
        os.makedirs(params)
        os.chmod(params, 0o000)  # unreadable parameter dir
        try:
            proc = self._run_check(os.path.join(tmp, "sys"), "/dev/null")
        finally:
            os.chmod(params, 0o755)
        self.assertNotEqual(proc.returncode, 0,
                            f"stderr={proc.stderr!r}")

    def test_dev_kvm_missing_or_not_a_chardev_fails(self):
        tmp = scratch_dir(self)
        sys_root = self._make_sys_root(tmp, amd="1")
        plain_file = write_file(os.path.join(tmp, "not-a-chardev"), "x")
        for which, dev in (("nonexistent", os.path.join(tmp, "void")),
                           ("regular file", plain_file)):
            with self.subTest(dev=which):
                proc = self._run_check(sys_root, dev)
                context = f"stdout={proc.stdout!r}\nstderr={proc.stderr!r}"
                self.assertNotEqual(proc.returncode, 0, context)
                self.assertIn("chardev", proc.stderr, context)

    def test_real_host_default_env_is_unstubbed_by_the_knobs(self):
        # The knobs exist ONLY for tests: with neither knob in the
        # environment the script must fall back to the real defaults
        # (/sys + /dev/kvm), which is what the production unit runs with.
        # Verified indirectly: the DEFAULTS are the strings the knobs
        # replace — asserted on the script text so the suite stays green
        # on hosts whose nested-KVM state is anything at all.
        path = os.path.join(REPO_ROOT, "lib", NESTED_KVM_CHECK_NAME)
        with open(path, encoding="utf-8") as fh:
            script = fh.read()
        self.assertIn('FEGIES_SYS_ROOT:-/sys', script)
        self.assertIn('FEGIES_DEV_KVM:-/dev/kvm', script)


if __name__ == "__main__":
    unittest.main()
