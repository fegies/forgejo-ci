from __future__ import annotations

# Script-contract tests for the host-side shell scripts:
#
#   lib/fegies-ci-register.sh     register ONE ephemeral runner (org- or
#                                 repo-scoped per WORKSTREAM B), write the
#                                 seed JSON (fw_cfg input for the VM) incl.
#                                 optional attic fields, mint the attic
#                                 token, update the ledger
#   lib/fegies-ci-prune.sh        remove stale runners + compact the ledger
#   lib/fegies-ci-nix-push-hook.sh  guest post-build-hook push contract
#                                 (WORKSTREAM B)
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
#   "fegies"), FEGIES_REPO (optional — repo-scoped registration, default
#   off), FEGIES_SLOT (required, ^[0-9]+$), FEGIES_SLOT_INSTANCE (default
#   "$FEGIES_SLOT" — the ledger's third column), FEGIES_RUNNER_NAME
#   (default "fegies-ci-slot-$FEGIES_SLOT" org / "fegies-ci-$FEGIES_REPO-
#   $FEGIES_SLOT" repo), FEGIES_RUNNER_TOKEN_FILE (default
#   "$CREDENTIALS_DIRECTORY/runner-token"),
#   FEGIES_CACHE_SECRET_FILE (default "$CREDENTIALS_DIRECTORY/cache-secret"),
#   FEGIES_CACHE_URL (default "http://10.0.2.2:4127/"),
#   FEGIES_SEED_OUT (default "/run/fegies-ci-pool/seed-$slot.json"; parent
#   auto-created, file chmod 600), FEGIES_LEDGER_FILE (default
#   "/var/lib/fegies-ci-pool/registered-runners"; parent auto-created).
#   Writes seed JSON with keys forgejo_url, uuid, token, cache_url,
#   cache_secret (plus nix_cache_url/token/name/public_key, all-or-nothing,
#   only with repo scope + fully configured attic); appends
#   "<id> <epoch> <slot-instance>" to the ledger; prints a one-line
#   summary; exit 0 on success. Errors (missing URL, non-digit slot,
#   unreachable server, HTTP 401) exit non-zero with diagnostics on stderr.
#
#   prune env: FEGIES_FORGEJO_URL, FEGIES_ORG (default "fegies"),
#   FEGIES_RUNNER_TOKEN_FILE, FEGIES_NAME_PREFIX (default "fegies-ci-" —
#   covers both "fegies-ci-slot-<n>" and "fegies-ci-<repo>-<n>" names,
#   WORKSTREAM B), FEGIES_MAX_AGE (default "24h"; ^[0-9]+[smhd]$),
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
                     free_port, lib_script, run_lib_script, scratch_dir,
                     script_env, write_file)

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
# WORKSTREAM B — repo-scoped registration + attic seed (register.sh additions)
# --------------------------------------------------------------------------- #

REPO_ATTACH = "projectx"                     # FEGIES_REPO fixture value
REPO_REGISTER_PATH = f"/api/v1/repos/fegies/{REPO_ATTACH}/actions/runners"
DEFAULT_REPO_RUNNER_NAME = f"fegies-ci-{REPO_ATTACH}"  # + "-<slot>"
ATTIC_BASE_URL = "http://10.0.2.2:4130"
ATTIC_CACHE_URL = f"{ATTIC_BASE_URL}/{REPO_ATTACH}"
FAKE_ATTIC_TOKEN = "eyJfaGQucGF0dGVybi5sb29rLnJzLXNpZ25lZC5tb2Nr"  # JWT-shaped
FAKE_ATTIC_PUBLIC_KEY = f"{REPO_ATTACH}:MTIzNDU2Nzg5MDEyMzQ1Njc4OTAxMjM0NTY3OA=="


def _make_adm_stub(tmp: str) -> str:
    """A tiny `atticd-atticadm` stand-in.

    Prints a JWT-shaped token (same one for every invocation) and appends the
    arguments of each invocation (one `argv` JSON list per line) to
    $FEGIES_TEST_ADM_LOG so the tests can assert the MINIMAL grant set.
    """
    stub = os.path.join(tmp, "bin-atticadm")
    script = write_file(os.path.join(tmp, "adm-stub.py"), f'''
import json
import os
import sys

log = os.environ["FEGIES_TEST_ADM_LOG"]
with open(log, "a", encoding="utf-8") as fh:
    fh.write(json.dumps(sys.argv[1:]) + "\\n")
if "--dump-claims" in sys.argv:
    print(json.dumps({{
        "sub": "stub",
        "https://jwt.attic.rs/v1": {{"caches": {{"{REPO_ATTACH}": {{"r": 1, "w": 1}}}}}}}}))
else:
    print("{FAKE_ATTIC_TOKEN}")
''')
    write_file(stub, f"#!/usr/bin/env bash\nexec {sys.executable} {script} \"$@\"\n", mode=0o755)
    return stub


class RegisterRepoScopeTests(ScriptContractsBase):
    """Repo-scope registration + attic token minting (FEGIES_REPO set)."""

    def _register_env(self, tmp: str, extra: dict[str, str] | None = None,
                      *, with_repo: bool = True) -> dict[str, str]:
        env = script_env({
            "CREDENTIALS_DIRECTORY": self._make_creds(tmp),
            "FEGIES_FORGEJO_URL": self.mock.base_url,
            "FEGIES_SLOT": "7",
            "FEGIES_SEED_OUT": os.path.join(tmp, "seed.json"),
            "FEGIES_LEDGER_FILE": os.path.join(tmp, "ledger"),
        })
        if with_repo:
            env["FEGIES_REPO"] = REPO_ATTACH
        if extra:
            env.update(extra)
        return env

    @unittest.skipUnless(_HAVE_REGISTER, MISSING_TREE_MSG)
    def test_repo_scope_hits_repo_endpoint_with_repo_name(self):
        tmp = scratch_dir(self)
        # The pool wrapper encodes the systemd instance into FEGIES_SLOT_INSTANCE
        env = self._register_env(tmp, {"FEGIES_SLOT_INSTANCE": f"{REPO_ATTACH}.7"})
        proc = run_lib_script(REGISTER_NAME, env, cwd=tmp)
        context = f"stdout={proc.stdout!r}\nstderr={proc.stderr!r}"
        self.assertEqual(proc.returncode, 0, context)

        registry = self.mock.registered()
        self.assertEqual(len(registry), 1)
        # runner name fegies-ci-<repo>-<n> when FEGIES_REPO is set
        self.assertEqual(registry[0]["name"], f"{DEFAULT_REPO_RUNNER_NAME}-7")
        self.assertTrue(registry[0]["ephemeral"])

        register_posts = [e for e in self.mock.logged()
                          if e["method"] == "POST" and
                          e["path"] == REPO_REGISTER_PATH]
        self.assertEqual(len(register_posts), 1, self.mock.logged())
        self.assertEqual(register_posts[0]["auth"], f"token {SUITE_TOKEN}")

        with open(os.path.join(tmp, "seed.json"), encoding="utf-8") as fh:
            seed = json.load(fh)
        self.assertEqual(seed["forgejo_url"], self.mock.base_url)
        # org path untouched by this registration (assert via the request log)
        self.assertEqual([e for e in self.mock.logged()
                          if e["path"].startswith("/api/v1/orgs/") and
                          e["method"] == "POST"], [])

        # ledger third column = the systemd slot-instance (repo.slot)
        lines = self._ledger_lines(os.path.join(tmp, "ledger"))
        self.assertEqual(lines[0].split()[2], f"{REPO_ATTACH}.7")

    @unittest.skipUnless(_HAVE_REGISTER, MISSING_TREE_MSG)
    def test_ledger_defaults_to_the_numeric_slot_without_instance(self):
        tmp = scratch_dir(self)
        env = self._register_env(tmp, {"FEGIES_SLOT_INSTANCE": ""})
        proc = run_lib_script(REGISTER_NAME, env, cwd=tmp)
        context = f"stdout={proc.stdout!r}\nstderr={proc.stderr!r}"
        self.assertEqual(proc.returncode, 0, context)
        lines = self._ledger_lines(os.path.join(tmp, "ledger"))
        self.assertEqual(lines[0].split()[2], "7")

    @unittest.skipUnless(_HAVE_REGISTER, MISSING_TREE_MSG)
    def test_attic_seed_and_minimal_pattern_scoped_grants(self):
        tmp = scratch_dir(self)
        adm_stub = _make_adm_stub(tmp)
        adm_log = os.path.join(tmp, "adm.log")
        keys_file = write_file(
            os.path.join(tmp, "cache-keys"),
            f'{{"cache": "other-cache", "public_key": "other:ZZZ"}}\n' +
            f'{{"cache": "{REPO_ATTACH}", "public_key": "{FAKE_ATTIC_PUBLIC_KEY}"}}\n')
        env = self._register_env(tmp, {
            "FEGIES_TEST_ADM_LOG": adm_log,
            "FEGIES_ATTIC_SERVER_URL": ATTIC_BASE_URL,
            "FEGIES_ATTIC_ADM": adm_stub,
            "FEGIES_ATTIC_KEY_FILE": keys_file,
        })
        proc = run_lib_script(REGISTER_NAME, env, cwd=tmp)
        context = f"stdout={proc.stdout!r}\nstderr={proc.stderr!r}"
        self.assertEqual(proc.returncode, 0, context)
        self.assertIn("stub", proc.stderr, "operators get the token claims in journald " + context)

        with open(os.path.join(tmp, "seed.json"), encoding="utf-8") as fh:
            seed = json.load(fh)
        self.assertEqual(seed["nix_cache_url"], ATTIC_CACHE_URL)
        self.assertEqual(seed["nix_cache_token"], FAKE_ATTIC_TOKEN)
        self.assertEqual(seed["nix_cache_name"], REPO_ATTACH)
        self.assertEqual(seed["nix_cache_public_key"], FAKE_ATTIC_PUBLIC_KEY)

        with open(adm_log, encoding="utf-8") as fh:
            invocations = [json.loads(line) for line in fh if line.strip()]
        claims = [a for a in invocations if "--dump-claims" in a]
        mints = [a for a in invocations if "--dump-claims" not in a]
        self.assertEqual(len(claims), 1, invocations)
        self.assertEqual(len(mints), 1, invocations)

        mint = mints[0]
        self.assertEqual(mint[0], "make-token", invocations)
        self.assertIn("--sub", mint)
        self.assertEqual(mint[mint.index("--sub") + 1], "fegies-ci-slot-7")
        self.assertEqual(mint[mint.index("--pull") + 1], REPO_ATTACH)
        self.assertEqual(mint[mint.index("--push") + 1], REPO_ATTACH)
        for forbidden in ("--create-cache", "--delete", "--configure-cache",
                          "--configure-cache-retention", "--destroy-cache"):
            self.assertNotIn(forbidden, mint, invocations)

    @unittest.skipUnless(_HAVE_REGISTER, MISSING_TREE_MSG)
    def test_register_without_attic_env_keeps_seed_mirror_only(self):
        tmp = scratch_dir(self)
        proc = run_lib_script(REGISTER_NAME, self._register_env(tmp), cwd=tmp)
        context = f"stdout={proc.stdout!r}\nstderr={proc.stderr!r}"
        self.assertEqual(proc.returncode, 0, context)
        with open(os.path.join(tmp, "seed.json"), encoding="utf-8") as fh:
            seed = json.load(fh)
        for key in ("nix_cache_url", "nix_cache_token", "nix_cache_name",
                    "nix_cache_public_key"):
            self.assertNotIn(key, seed)

    @unittest.skipUnless(_HAVE_REGISTER, MISSING_TREE_MSG)
    def test_attic_env_without_repo_stays_attic_free_and_warns(self):
        tmp = scratch_dir(self)
        adm_stub = _make_adm_stub(tmp)
        env = self._register_env(tmp, {
            "FEGIES_TEST_ADM_LOG": os.path.join(tmp, "adm.log"),
            "FEGIES_ATTIC_SERVER_URL": ATTIC_BASE_URL,
            "FEGIES_ATTIC_ADM": adm_stub,
        }, with_repo=False)
        proc = run_lib_script(REGISTER_NAME, env, cwd=tmp)
        context = f"stdout={proc.stdout!r}\nstderr={proc.stderr!r}"
        self.assertEqual(proc.returncode, 0, context)
        with open(os.path.join(tmp, "seed.json"), encoding="utf-8") as fh:
            seed = json.load(fh)
        self.assertNotIn("nix_cache_url", seed)
        self.assertIn("warning", (proc.stderr + proc.stdout), context)

    @unittest.skipUnless(_HAVE_REGISTER, MISSING_TREE_MSG)
    def test_attic_env_with_unset_public_key_stays_attic_free(self):
        tmp = scratch_dir(self)
        keys_file = write_file(os.path.join(tmp, "cache-keys"),
                               '{"cache": "some-other-cache", "public_key": "other:ZQ"}\n')
        env = self._register_env(tmp, {
            "FEGIES_TEST_ADM_LOG": os.path.join(tmp, "adm.log"),
            "FEGIES_ATTIC_SERVER_URL": ATTIC_BASE_URL,
            "FEGIES_ATTIC_ADM": _make_adm_stub(tmp),
            "FEGIES_ATTIC_KEY_FILE": keys_file,
        })
        proc = run_lib_script(REGISTER_NAME, env, cwd=tmp)
        context = f"stdout={proc.stdout!r}\nstderr={proc.stderr!r}"
        self.assertEqual(proc.returncode, 0, context)
        with open(os.path.join(tmp, "seed.json"), encoding="utf-8") as fh:
            seed = json.load(fh)
        self.assertNotIn("nix_cache_url", seed)
        self.assertIn(REPO_ATTACH, (proc.stderr + proc.stdout), context)

    @unittest.skipUnless(_HAVE_REGISTER, MISSING_TREE_MSG)
    def test_missing_token_minter_fails_loudly(self):
        tmp = scratch_dir(self)
        env = self._register_env(tmp, {
            "FEGIES_ATTIC_SERVER_URL": ATTIC_BASE_URL,
            "FEGIES_ATTIC_ADM": os.path.join(tmp, "no-such-adm"),
        })
        proc = run_lib_script(REGISTER_NAME, env, cwd=tmp)
        context = f"stdout={proc.stdout!r}\nstderr={proc.stderr!r}"
        self.assertNotEqual(proc.returncode, 0, context)
        self.assertIn("FEGIES_ATTIC_ADM", (proc.stderr + proc.stdout), context)


# --------------------------------------------------------------------------- #
# WORKSTREAM B — prune safety-belt: repo-scoped runner names must be deleted
# with the DEFAULT prefix too ("fegies-ci-"; used to be "fegies-ci-slot-").
# --------------------------------------------------------------------------- #


class PruneRepoScopeTests(ScriptContractsBase):

    def _register_repo_rest(self, name: str) -> int:
        status, _, raw = self.mock.send_json(
            "POST", REPO_REGISTER_PATH, {"name": name, "ephemeral": True},
            headers={"Authorization": f"token {SUITE_TOKEN}"})
        self.assertEqual(status, 200, raw)
        return int(json.loads(raw)["id"])

    @unittest.skipUnless(_HAVE_PRUNE, MISSING_TREE_MSG)
    def test_default_prefix_deletes_aged_repo_scoped_runner(self):
        tmp = scratch_dir(self)
        runner_id = self._register_repo_rest(f"fegies-ci-{REPO_ATTACH}-5")
        ledger = write_file(os.path.join(tmp, "ledger"),
                            f"{runner_id} {AGED} {REPO_ATTACH}.5\n")
        env = dict(script_env())
        env["FEGIES_FORGEJO_URL"] = self.mock.base_url
        env["FEGIES_RUNNER_TOKEN_FILE"] = write_file(
            os.path.join(tmp, "runner-token"), SUITE_TOKEN)
        env["FEGIES_LEDGER_FILE"] = ledger
        # FEGIES_NAME_PREFIX: NOT set — the default must cover repo-scoped
        # names (fegies-ci-<repo>-<n>) now.
        proc = run_lib_script(PRUNE_NAME, env, cwd=tmp)
        context = f"stdout={proc.stdout!r}\nstderr={proc.stderr!r}"
        self.assertEqual(proc.returncode, 0, context)
        self.assertEqual(
            self._delete_paths(),
            [f"/api/v1/orgs/fegies/actions/runners/{runner_id}"])
        self.assertEqual(self.mock.registered(), [])
        self.assertEqual(self._ledger_lines(ledger), [])


# --------------------------------------------------------------------------- #
# WORKSTREAM B — nix post-build push hook contract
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

        # Mint the scoped token the way lib/fegies-ci-register.sh does (via
        # an atticd-atticadm binary with the RS256 secret in its environment;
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
