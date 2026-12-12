from __future__ import annotations

# Script-contract tests for the host-side shell scripts:
#
#   lib/fegies-ci-register.sh   POST /orgs/{org}/actions/runners, write seed
#                               JSON (fw_cfg input for the VM), update ledger
#   lib/fegies-ci-prune.sh      remove stale runners + compact the ledger
#
# These scripts are developed in a parallel worktree; when they are not in
# tree, every script test SKIPS with "lib/fegies-ci-*.sh not in tree yet"
# (the suite still passes here, and runs fully where the whole tree is
# checked out - CI). When present, each script is executed as a subprocess
# (`bash <script>`) against the mock Forgejo server from tests/mock_forgejo.py,
# with os.environ["PATH"] passed through: the devShell / nix flake check
# environment guarantees curl + jq on PATH, everything else comes from the
# sandbox environment.
#
# Contract being pinned (do not weaken these tests without updating the
# script contract in the same change):
#
#   register env: FEGIES_FORGEJO_URL (required), FEGIES_ORG (default
#   "fegies"), FEGIES_SLOT (required, ^[0-9]+$), FEGIES_RUNNER_NAME
#   (default "fegies-ci-slot-$FEGIES_SLOT"), FEGIES_RUNNER_TOKEN_FILE
#   (default "$CREDENTIALS_DIRECTORY/runner-token"),
#   FEGIES_CACHE_SECRET_FILE (default "$CREDENTIALS_DIRECTORY/cache-secret"),
#   FEGIES_CACHE_URL (default "http://10.0.2.2:4127/"),
#   FEGIES_SEED_OUT (default "/run/fegies-ci-pool/seed-$slot.json"; parent
#   auto-created, file chmod 600), FEGIES_LEDGER_FILE (default
#   "/var/lib/fegies-ci-pool/registered-runners"; parent auto-created).
#   Writes seed JSON with keys forgejo_url, uuid, token, cache_url,
#   cache_secret; appends "<id> <epoch> <slot>" to the ledger; prints a
#   one-line summary; exit 0 on success. Errors (missing URL, non-digit
#   slot, unreachable server, HTTP 401) exit non-zero with diagnostics on
#   stderr.
#
#   prune env: FEGIES_FORGEJO_URL, FEGIES_ORG (default "fegies"),
#   FEGIES_RUNNER_TOKEN_FILE, FEGIES_NAME_PREFIX (default
#   "fegies-ci-slot-"), FEGIES_MAX_AGE (default "24h"; ^[0-9]+[smhd]$),
#   FEGIES_LEDGER_FILE, FEGIES_KEEP_LEDGER (default 500). Deletes stale
#   ledger entries whose remote runner still exists (404-as-success),
#   compacts the ledger to the last KEEP_LEDGER lines, and ALWAYS exits 0
#   (soft-fail with a stderr warning when the server is unreachable).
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

from support import (MockServerTest, REPO_ROOT, closed_port,  # noqa: E402
                     lib_script, run_lib_script, scratch_dir, script_env,
                     write_file)

REGISTER_PATH = "/api/v1/orgs/fegies/actions/runners"

REGISTER_NAME = "fegies-ci-register.sh"
PRUNE_NAME = "fegies-ci-prune.sh"
REGISTER_SCRIPT = lib_script(REGISTER_NAME)
PRUNE_SCRIPT = lib_script(PRUNE_NAME)

SUITE_TOKEN = "script-suite-token"
CACHE_SECRET = "cache-secret-hmac"          # written WITHOUT a trailing \n
DEFAULT_CACHE_URL = "http://10.0.2.2:4127/"
DEFAULT_NAME_PREFIX = "fegies-ci-slot-"

NOW = int(time.time())
AGED = NOW - 48 * 3600                      # beyond the default 24h window
EPOCH_TOLERANCE = 300

MISSING_TREE_MSG = "lib/fegies-ci-*.sh not in tree yet"
_OMIT = object()                            # sentinel: leave env var unset

_HAVE_REGISTER = os.path.exists(REGISTER_SCRIPT)
_HAVE_PRUNE = os.path.exists(PRUNE_SCRIPT)


# --------------------------------------------------------------------------- #
# Shared base
# --------------------------------------------------------------------------- #


class ScriptContractsBase(MockServerTest):
    """Mock gateway + helpers shared by the register and prune suites."""

    MOCK_KWARGS = {"token": SUITE_TOKEN}

    def _register_rest(self, name: str) -> int:
        """Register a runner the way the pool would (prune fixtures)."""
        status, _, raw = self.mock.send_json(
            "POST", REGISTER_PATH, {"name": name, "ephemeral": True},
            headers={"Authorization": f"token {SUITE_TOKEN}"})
        self.assertEqual(status, 200, raw)
        return int(json.loads(raw)["id"])

    def _delete_paths(self) -> list[str]:
        return [e["path"] for e in self.mock.logged()
                if e["method"] == "DELETE"]

    def _ledger_lines(self, path: str) -> list[str]:
        if not os.path.exists(path):
            return []
        with open(path, encoding="utf-8") as fh:
            return [line for line in fh.read().splitlines() if line.strip()]

    @staticmethod
    def _make_creds(tmp: str, token: str = SUITE_TOKEN) -> str:
        """Populate $CREDENTIALS_DIRECTORY with runner-token + cache-secret.

        Returns the directory itself (contract default:
        "$CREDENTIALS_DIRECTORY/runner-token" and ".../cache-secret").
        The token file has a TRAILING NEWLINE on purpose: `$(<file)` style
        reads trim whitespace, and the mock must observe the trimmed token.
        The cache secret has no newline so the seed copy is unambiguous."""
        directory = os.path.join(tmp, "cred")
        write_file(os.path.join(directory, "runner-token"), token + "\n")
        write_file(os.path.join(directory, "cache-secret"), CACHE_SECRET)
        return directory


# --------------------------------------------------------------------------- #
# register.sh contract
# --------------------------------------------------------------------------- #


class RegisterContractTests(ScriptContractsBase):

    @unittest.skipUnless(_HAVE_REGISTER, MISSING_TREE_MSG)
    def test_happy_path_with_defaults_writes_seed_and_ledger(self):
        tmp = scratch_dir(self)
        creds = self._make_creds(tmp)  # token received WITH trailing newline
        seed_path = os.path.join(tmp, "created", "by", "script", "seed-3.json")
        ledger_path = os.path.join(tmp, "also-created", "registered-runners")
        env = script_env({
            "CREDENTIALS_DIRECTORY": creds,
            "FEGIES_FORGEJO_URL": self.mock.base_url,
            "FEGIES_SLOT": "3",
            # FEGIES_ORG, FEGIES_RUNNER_NAME, FEGIES_CACHE_URL,
            # FEGIES_RUNNER_TOKEN_FILE, FEGIES_CACHE_SECRET_FILE: defaults.
            "FEGIES_SEED_OUT": seed_path,       # parents do not exist yet
            "FEGIES_LEDGER_FILE": ledger_path,  # parents do not exist yet
        })

        proc = run_lib_script(REGISTER_NAME, env, cwd=tmp)
        context = f"stdout={proc.stdout!r}\nstderr={proc.stderr!r}"
        self.assertEqual(proc.returncode, 0, context)
        # Contract: "prints a one-line summary"; the stream is not pinned,
        # so count non-empty lines across stdout+stderr combined.
        summary = [line for line in
                   f"{proc.stdout}\n{proc.stderr}".splitlines() if line.strip()]
        self.assertEqual(len(summary), 1, context)

        # -- seed JSON -------------------------------------------------------
        with open(seed_path, encoding="utf-8") as fh:
            seed = json.load(fh)                     # valid JSON
        for key in ("forgejo_url", "uuid", "token", "cache_url",
                    "cache_secret"):
            self.assertIn(key, seed, f"seed missing {key!r}: {seed!r}")
        self.assertEqual(seed["forgejo_url"], self.mock.base_url)
        self.assertEqual(seed["cache_url"], DEFAULT_CACHE_URL)
        self.assertEqual(seed["cache_secret"], CACHE_SECRET)
        self.assertEqual(os.stat(seed_path).st_mode & 0o777, 0o600)

        # -- what the mock saw -------------------------------------------------
        registry = self.mock.registered()
        self.assertEqual(len(registry), 1)
        runner = registry[0]
        self.assertEqual(runner["name"], "fegies-ci-slot-3")   # default name
        self.assertTrue(runner["ephemeral"])
        self.assertEqual(seed["uuid"], runner["uuid"])
        self.assertEqual(seed["token"], runner["token"])
        register_posts = [e for e in self.mock.logged()
                          if e["method"] == "POST" and
                          e["path"] == REGISTER_PATH]
        self.assertEqual(len(register_posts), 1)
        # header used the TRIMMED token (no trailing newline)
        self.assertEqual(register_posts[0]["auth"], f"token {SUITE_TOKEN}")

        # -- ledger --------------------------------------------------------------
        lines = self._ledger_lines(ledger_path)
        self.assertEqual(len(lines), 1, lines)
        columns = lines[0].split()
        self.assertEqual(len(columns), 3, lines)
        self.assertEqual(columns[0], str(runner["id"]))
        self.assertEqual(columns[2], "3")
        epoch = int(columns[1])
        self.assertLessEqual(abs(epoch - int(time.time())), EPOCH_TOLERANCE)

    @unittest.skipUnless(_HAVE_REGISTER, MISSING_TREE_MSG)
    def test_honors_explicit_env_overrides(self):
        tmp = scratch_dir(self)
        creds = self._make_creds(tmp)
        seed_path = os.path.join(tmp, "seed.json")
        ledger_path = os.path.join(tmp, "ledger")
        env = script_env({
            "CREDENTIALS_DIRECTORY": creds,
            "FEGIES_FORGEJO_URL": self.mock.base_url,
            "FEGIES_ORG": "org-alt",
            "FEGIES_SLOT": "9",
            "FEGIES_RUNNER_NAME": "custom-runner-name",
            "FEGIES_CACHE_URL": "http://10.11.12.13:9999/",
            "FEGIES_SEED_OUT": seed_path,
            "FEGIES_LEDGER_FILE": ledger_path,
        })

        proc = run_lib_script(REGISTER_NAME, env, cwd=tmp)
        context = f"stdout={proc.stdout!r}\nstderr={proc.stderr!r}"
        self.assertEqual(proc.returncode, 0, context)

        with open(seed_path, encoding="utf-8") as fh:
            seed = json.load(fh)
        self.assertEqual(seed["cache_url"], "http://10.11.12.13:9999/")

        runner = self.mock.registered()[0]
        self.assertEqual(runner["name"], "custom-runner-name")

        register_posts = [e for e in self.mock.logged()
                          if e["method"] == "POST" and
                          e["path"] == "/api/v1/orgs/org-alt/actions/runners"]
        self.assertEqual(len(register_posts), 1)
        self.assertEqual(register_posts[0]["auth"], f"token {SUITE_TOKEN}")
        self.assertEqual(seed["uuid"], runner["uuid"])
        self.assertEqual(seed["token"], runner["token"])

        lines = self._ledger_lines(ledger_path)
        self.assertEqual(len(lines), 1)
        self.assertEqual(lines[0].split()[0], str(runner["id"]))
        self.assertEqual(lines[0].split()[2], "9")

    @unittest.skipUnless(_HAVE_REGISTER, MISSING_TREE_MSG)
    def test_missing_forgejo_url_fails(self):
        tmp = scratch_dir(self)
        creds = self._make_creds(tmp)
        env = script_env({
            "CREDENTIALS_DIRECTORY": creds,
            "FEGIES_SLOT": "3",
            "FEGIES_SEED_OUT": os.path.join(tmp, "seed.json"),
            "FEGIES_LEDGER_FILE": os.path.join(tmp, "ledger"),
            # FEGIES_FORGEJO_URL deliberately absent
        })
        proc = run_lib_script(REGISTER_NAME, env, cwd=tmp)
        context = f"stdout={proc.stdout!r}\nstderr={proc.stderr!r}"
        self.assertNotEqual(proc.returncode, 0, context)
        self.assertTrue((proc.stderr or proc.stdout).strip(),
                        "expected a diagnostic for the missing URL")

    @unittest.skipUnless(_HAVE_REGISTER, MISSING_TREE_MSG)
    def test_non_digit_slot_fails(self):
        tmp = scratch_dir(self)
        creds = self._make_creds(tmp)
        env = script_env({
            "CREDENTIALS_DIRECTORY": creds,
            "FEGIES_FORGEJO_URL": self.mock.base_url,
            "FEGIES_SLOT": "slot-three",           # violates ^[0-9]+$
            "FEGIES_SEED_OUT": os.path.join(tmp, "seed.json"),
            "FEGIES_LEDGER_FILE": os.path.join(tmp, "ledger"),
        })
        proc = run_lib_script(REGISTER_NAME, env, cwd=tmp)
        context = f"stdout={proc.stdout!r}\nstderr={proc.stderr!r}"
        self.assertNotEqual(proc.returncode, 0, context)

    @unittest.skipUnless(_HAVE_REGISTER, MISSING_TREE_MSG)
    def test_unreachable_server_fails(self):
        tmp = scratch_dir(self)
        creds = self._make_creds(tmp)
        env = script_env({
            "CREDENTIALS_DIRECTORY": creds,
            "FEGIES_FORGEJO_URL": f"http://127.0.0.1:{closed_port()}",
            "FEGIES_SLOT": "3",
            "FEGIES_SEED_OUT": os.path.join(tmp, "seed.json"),
            "FEGIES_LEDGER_FILE": os.path.join(tmp, "ledger"),
        })
        proc = run_lib_script(REGISTER_NAME, env, cwd=tmp)
        context = f"stdout={proc.stdout!r}\nstderr={proc.stderr!r}"
        self.assertNotEqual(proc.returncode, 0, context)
        self.assertTrue((proc.stderr or proc.stdout).strip(),
                        "expected a diagnostic for the unreachable server")

    @unittest.skipUnless(_HAVE_REGISTER, MISSING_TREE_MSG)
    def test_wrong_token_fails_and_reports_http_code(self):
        tmp = scratch_dir(self)
        creds = self._make_creds(tmp, token="deliberately-wrong-token")
        env = script_env({
            "CREDENTIALS_DIRECTORY": creds,
            "FEGIES_FORGEJO_URL": self.mock.base_url,
            "FEGIES_SLOT": "3",
            "FEGIES_SEED_OUT": os.path.join(tmp, "seed.json"),
            "FEGIES_LEDGER_FILE": os.path.join(tmp, "ledger"),
        })
        proc = run_lib_script(REGISTER_NAME, env, cwd=tmp)
        context = f"stdout={proc.stdout!r}\nstderr={proc.stderr!r}"
        self.assertNotEqual(proc.returncode, 0, context)
        combined = proc.stderr + proc.stdout
        self.assertIn("401", combined, context)

    @unittest.skipUnless(_HAVE_REGISTER, MISSING_TREE_MSG)
    def test_fails_clearly_without_curl_or_jq_on_path(self):
        if shutil.which("curl") and shutil.which("jq"):
            self.skipTest("curl and jq are on PATH (CI/devShell); this "
                          "missing-tool failure mode is only exercised "
                          "when the tools are absent")
        tmp = scratch_dir(self)
        creds = self._make_creds(tmp)
        # Bare PATH: common shell utilities, but NOT curl/jq.
        bin_dir = os.path.join(tmp, "bin")
        os.mkdir(bin_dir)
        whitelist = ("bash", "env", "cat", "mkdir", "install", "chmod",
                     "sed", "head", "cut", "tr", "sort", "uniq", "awk",
                     "dirname", "basename", "readlink", "stat", "grep",
                     "wc", "python3")
        for tool in whitelist:
            found = shutil.which(tool)
            if found:
                os.symlink(found, os.path.join(bin_dir, tool))
        env = script_env({
            "CREDENTIALS_DIRECTORY": creds,
            "FEGIES_FORGEJO_URL": self.mock.base_url,
            "FEGIES_SLOT": "3",
            "FEGIES_SEED_OUT": os.path.join(tmp, "seed.json"),
            "FEGIES_LEDGER_FILE": os.path.join(tmp, "ledger"),
        }, keep_path=False)
        env["PATH"] = bin_dir
        proc = run_lib_script(REGISTER_NAME, env, cwd=tmp)
        context = f"stdout={proc.stdout!r}\nstderr={proc.stderr!r}"
        self.assertNotEqual(proc.returncode, 0, context)
        combined = f"{proc.stderr}\n{proc.stdout}"
        self.assertTrue("curl" in combined or "jq" in combined,
                        f"expected a clear missing-tool message (curl/jq); "
                        f"got: {context}")


# --------------------------------------------------------------------------- #
# prune.sh contract
# --------------------------------------------------------------------------- #


class PruneContractTests(ScriptContractsBase):

    def _run_prune(self, tmp: str, ledger: str, url=_OMIT,
                   max_age=None, keep=None) -> subprocess.CompletedProcess:
        env = dict(script_env())
        env["FEGIES_FORGEJO_URL"] = (self.mock.base_url if url is _OMIT
                                     else url)
        env["FEGIES_RUNNER_TOKEN_FILE"] = write_file(
            os.path.join(tmp, "runner-token"), SUITE_TOKEN)
        env["FEGIES_LEDGER_FILE"] = ledger
        if max_age is not None:
            env["FEGIES_MAX_AGE"] = max_age
        if keep is not None:
            env["FEGIES_KEEP_LEDGER"] = str(keep)
        return run_lib_script(PRUNE_NAME, env, cwd=tmp)

    @unittest.skipUnless(_HAVE_PRUNE, MISSING_TREE_MSG)
    def test_fresh_entry_is_kept_without_deletes(self):
        tmp = scratch_dir(self)
        runner_id = self._register_rest(f"{DEFAULT_NAME_PREFIX}1")
        fresh_line = f"{runner_id} {NOW} 1"
        ledger = write_file(os.path.join(tmp, "ledger"), fresh_line + "\n")
        proc = self._run_prune(tmp, ledger)
        context = f"stdout={proc.stdout!r}\nstderr={proc.stderr!r}"
        self.assertEqual(proc.returncode, 0, context)
        self.assertEqual(self._delete_paths(), [])
        self.assertEqual(len(self.mock.registered()), 1)
        self.assertEqual(self._ledger_lines(ledger), [fresh_line])

    @unittest.skipUnless(_HAVE_PRUNE, MISSING_TREE_MSG)
    def test_aged_entry_with_remote_runner_is_deleted(self):
        tmp = scratch_dir(self)
        runner_id = self._register_rest(f"{DEFAULT_NAME_PREFIX}97")
        ledger = write_file(os.path.join(tmp, "ledger"),
                            f"{runner_id} {AGED} 97\n")
        proc = self._run_prune(tmp, ledger)
        context = f"stdout={proc.stdout!r}\nstderr={proc.stderr!r}"
        self.assertEqual(proc.returncode, 0, context)
        delete_path = f"/api/v1/orgs/fegies/actions/runners/{runner_id}"
        self.assertEqual(self._delete_paths(), [delete_path])
        self.assertEqual(self.mock.registered(), [])
        self.assertNotIn(str(runner_id),
                         "\n".join(self._ledger_lines(ledger)))

    @unittest.skipUnless(_HAVE_PRUNE, MISSING_TREE_MSG)
    def test_aged_entry_absent_remotely_makes_no_delete(self):
        tmp = scratch_dir(self)
        ledger = write_file(os.path.join(tmp, "ledger"),
                            f"555001 {AGED} 55\n")
        proc = self._run_prune(tmp, ledger)
        context = f"stdout={proc.stdout!r}\nstderr={proc.stderr!r}"
        self.assertEqual(proc.returncode, 0, context)
        self.assertEqual(self._delete_paths(), [])

    @unittest.skipUnless(_HAVE_PRUNE, MISSING_TREE_MSG)
    def test_empty_or_missing_ledger_is_a_noop(self):
        for variant, content in (("missing", None), ("empty", "")):
            with self.subTest(variant=variant):
                tmp = scratch_dir(self)
                ledger_path = os.path.join(tmp, "void", "registered-runners")
                if content is not None:
                    ledger_path = write_file(ledger_path, content)
                proc = self._run_prune(tmp, ledger_path)
                context = f"stdout={proc.stdout!r}\nstderr={proc.stderr!r}"
                self.assertEqual(proc.returncode, 0, context)
                self.assertEqual(self._delete_paths(), [])

    @unittest.skipUnless(_HAVE_PRUNE, MISSING_TREE_MSG)
    def test_unreachable_server_soft_fails_with_warning(self):
        tmp = scratch_dir(self)
        ledger = write_file(os.path.join(tmp, "ledger"),
                            f"424242 {NOW} 2\n555002 {AGED} 5\n")
        proc = self._run_prune(tmp, ledger,
                               url=f"http://127.0.0.1:{closed_port()}")
        context = f"stdout={proc.stdout!r}\nstderr={proc.stderr!r}"
        self.assertEqual(proc.returncode, 0,
                         "soft-fail on unreachable server: " + context)
        self.assertTrue(proc.stderr.strip(), "warning expected: " + context)
        self.assertEqual(self._delete_paths(), [])

    @unittest.skipUnless(_HAVE_PRUNE, MISSING_TREE_MSG)
    def test_prune_deletes_and_compacts_to_last_keep_lines(self):
        # Two aged entries that DO exist remotely (deleted), three fresh
        # ones, FEGIES_KEEP_LEDGER=2: recipients are dropped for the
        # deleted ids, then the ledger is truncated to the LAST 2 lines --
        # regardless of how aged-but-absent lines are handled locally, so
        # the assertion is interpretation-neutral.
        tmp = scratch_dir(self)
        deleted_1 = self._register_rest(f"{DEFAULT_NAME_PREFIX}3")
        deleted_2 = self._register_rest(f"{DEFAULT_NAME_PREFIX}4")
        lines = [
            f"{deleted_1} {AGED} 3",
            f"{deleted_2} {AGED} 4",
            f"770001 {NOW} 1",
            f"770002 {NOW} 2",
            f"770003 {NOW} 3",
        ]
        ledger = write_file(os.path.join(tmp, "ledger"),
                            "\n".join(lines) + "\n")
        proc = self._run_prune(tmp, ledger, keep="2")
        context = f"stdout={proc.stdout!r}\nstderr={proc.stderr!r}"
        self.assertEqual(proc.returncode, 0, context)
        self.assertEqual(
            self._delete_paths(),
            [f"/api/v1/orgs/fegies/actions/runners/{deleted_1}",
             f"/api/v1/orgs/fegies/actions/runners/{deleted_2}"])
        self.assertEqual(self._ledger_lines(ledger), lines[-2:])
        self.assertEqual(self.mock.registered(), [])

    @unittest.skipUnless(_HAVE_PRUNE, MISSING_TREE_MSG)
    def test_max_age_accepts_other_units(self):
        tmp = scratch_dir(self)
        runner_id = self._register_rest(f"{DEFAULT_NAME_PREFIX}5")
        ledger = write_file(os.path.join(tmp, "ledger"),
                            f"{runner_id} {NOW - 3600} 5\n")   # 1h old
        proc = self._run_prune(tmp, ledger, max_age="30m")
        context = f"stdout={proc.stdout!r}\nstderr={proc.stderr!r}"
        self.assertEqual(proc.returncode, 0, context)
        delete_path = f"/api/v1/orgs/fegies/actions/runners/{runner_id}"
        self.assertEqual(self._delete_paths(), [delete_path])
        self.assertNotIn(str(runner_id),
                         "\n".join(self._ledger_lines(ledger)))


# --------------------------------------------------------------------------- #
# Shell syntax / style gates for whatever lib/*.sh exist
# --------------------------------------------------------------------------- #


class LibShellGates(unittest.TestCase):

    def _sh_files(self) -> list[str]:
        return sorted(glob.glob(os.path.join(REPO_ROOT, "lib", "*.sh")))

    def test_bash_syntax(self):
        files = self._sh_files()
        if not files:
            self.skipTest(MISSING_TREE_MSG)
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
            self.skipTest(MISSING_TREE_MSG)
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


if __name__ == "__main__":
    unittest.main()
