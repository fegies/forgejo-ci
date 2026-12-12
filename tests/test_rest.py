from __future__ import annotations

# Test suite exercising tests/mock_forgejo.py itself: HTTP behaviors, both the
# happy paths (REST contract of register/list/get/delete + connect protocol +
# /_inspect/ endpoints) and the error paths (401/422/404/405).
#
# Fixture: each suite spawns the mock as a subprocess on a freshly picked
# loopback port ("--port <picked>"), waits for readiness on
# GET /api/v1/version, resets state via POST /_inspect/reset before every
# test (keeping tests independent on a shared class fixture), and terminates
# the child with SIGTERM at class teardown while asserting a clean exit 0.
#
# Only http.client + unittest + subprocess are used (Python 3 stdlib), so the
# suite runs unmodified inside the Nix sandbox: nothing here relies on HOME
# or on non-stdlib tmp paths beyond tempfile defaults.
#
# Note on shapes: everything mimics the v15.0.12 swagger of the live
# instance (https://gitea.fegies.me/swagger.v1.json). The runner LIST is a
# bare JSON array with X-Total-Count (Gitea/Forgejo-typical pagination), NOT
# a GitHub-style {"total_count": N, "entries": [...]} envelope; the register
# POST returns bare {"id", "uuid", "token"} with HTTP 200 (harness contract;
# swagger documents 201 -- see mock_forgejo.py docstring).
#
# tests/README note: run everything via
#   nix develop -c python3 -m unittest discover -s tests -v

import json
import os
import re
import sys
import unittest
import uuid

_HERE = os.path.dirname(os.path.abspath(__file__))
if _HERE not in sys.path:
    sys.path.insert(0, _HERE)

from support import (MockForgejoServer, MockServerTest, REGISTER_PATH,  # noqa: E402
                     scratch_dir)

SUITE_TOKEN = "rest-suite-token"
VERSION_PATH = "/api/v1/version"
CONT_PROTO = "application/proto"

_TOKEN_HEX_40 = re.compile(r"\A[0-9a-f]{40}\Z")


class MockRestSuite(MockServerTest):
    """HTTP contract of the mock Forgejo server (shared subprocess fixture)."""

    MOCK_KWARGS = {"token": SUITE_TOKEN}

    # -- helpers -------------------------------------------------------- #

    def _register(self, payload, auth: str | None = "token", token: str | None = None):
        """POST the register endpoint; auth=None omits the header entirely."""
        body = payload if isinstance(payload, bytes) else json.dumps(payload).encode()
        headers = {}
        if auth is not None:
            headers["Authorization"] = f"{auth} {token if token is not None else SUITE_TOKEN}"
        headers.setdefault("Content-Type", "application/json")
        return self.mock.request("POST", REGISTER_PATH, body=body, headers=headers)

    def _register_ok(self, name: str) -> dict:
        """Happy register; returns the {"id","uuid","token"} response body."""
        status, _, raw = self._register({"name": name, "ephemeral": True})
        self.assertEqual(status, 200, raw)
        return json.loads(raw)

    def _assert_error_body(self, status, headers, raw, expected: int) -> dict:
        self.assertEqual(status, expected, raw)
        self.assertTrue(headers["content-type"].startswith("application/json"),
                        headers)
        payload = json.loads(raw)
        self.assertIsInstance(payload.get("message"), str)
        self.assertTrue(payload["message"])
        return payload

    # -- version endpoint ------------------------------------------------ #

    def test_version_shape(self):
        status, headers, raw = self.mock.request("GET", VERSION_PATH)
        self.assertEqual(status, 200, raw)
        self.assertTrue(headers["content-type"].startswith("application/json"))
        self.assertHeaderContentLength(headers, raw)
        self.assertEqual(json.loads(raw), {"version": "15.0.12"})

    # -- register endpoint ----------------------------------------------- #

    def test_register_happy_path_and_incrementing_ids(self):
        first = self._register_ok("fegies-ci-slot-1")
        self.assertEqual(set(first), {"id", "uuid", "token"})
        self.assertIsInstance(first["id"], int)
        self.assertIsInstance(first["uuid"], str)
        # UUID must be a real, parseable UUID (runner uses it to connect).
        self.assertEqual(uuid.UUID(first["uuid"]).version, 4)
        # Token is the persistable secret: exactly 40 hex chars per contract.
        token_re = _TOKEN_HEX_40.match(first["token"])  # anchors the match
        self.assertIsNotNone(token_re)
        self.assertGreaterEqual(len(first["token"]), 40)

        second = self._register_ok("fegies-ci-slot-2")
        self.assertEqual(second["id"], first["id"] + 1)  # ids increment
        self.assertNotEqual(second["uuid"], first["uuid"])
        self.assertNotEqual(second["token"], first["token"])

    def test_register_wrong_or_missing_auth_is_401(self):
        payload = {"name": "fegies-ci-slot-9", "ephemeral": True}
        # Completely missing header.
        status, headers, raw = self._register(payload, auth=None)
        body = self._assert_error_body(status, headers, raw, 401)
        # Wrong token value.
        status, headers, raw = self._register(payload, token=SUITE_TOKEN + "X")
        self._assert_error_body(status, headers, raw, 401)
        self.assertEqual(body["message"].split(":")[0], "access unauthorized")

    def test_register_body_validation_is_422(self):
        cases = [
            # non-JSON body
            b"this is not json{",
            # JSON but not an object
            [1, 2, 3],
            # missing name
            {"ephemeral": True},
            # empty name / non-string name
            {"name": "", "ephemeral": True},
            {"name": 3, "ephemeral": True},
            # missing / false / mis-typed ephemeral
            {"name": "fegies-ci-slot-1"},
            {"name": "fegies-ci-slot-1", "ephemeral": False},
            {"name": "fegies-ci-slot-1", "ephemeral": "true"},
        ]
        for payload in cases:
            with self.subTest(payload=payload):
                status, headers, raw = self._register(payload)
                self._assert_error_body(status, headers, raw, 422)

    # -- list / get / delete endpoints ----------------------------------- #

    def test_list_reflects_creations_with_swagger_shape(self):
        names = ["fegies-ci-slot-1", "fegies-ci-slot-2", "fegies-ci-slot-3"]
        for i, name in enumerate(names, start=1):
            self._register_ok(name)
        status, headers, raw = self.mock.request(
            "GET", REGISTER_PATH)
        self.assertEqual(status, 200, raw)
        self.assertHeaderContentLength(headers, raw)
        entries = json.loads(raw)
        # Gitea/Forgejo-typical list: bare array + X-Total-Count header.
        self.assertEqual(headers["x-total-count"], "3")
        self.assertEqual(len(entries), 3)
        self.assertEqual([e["name"] for e in entries], names)
        for entry in entries:
            self.assertIn("id", entry)
            self.assertIn("uuid", entry)
            self.assertIn("status", entry)
            self.assertTrue(entry["ephemeral"], entry)
            self.assertFalse(entry["busy"], entry)   # never assigned a job
        self.assertEqual([e["id"] for e in entries],
                         sorted(e["id"] for e in entries))

    def test_list_pagination_params(self):
        ids = [self._register_ok(f"fegies-ci-slot-{i}")["id"]
               for i in (1, 2, 3)]

        def list_page(params: str):
            status, headers, raw = self.mock.request(
                "GET", f"{REGISTER_PATH}?{params}")
            self.assertEqual(status, 200, raw)
            return json.loads(raw), headers

        entries, headers = list_page("page=2&limit=1")
        self.assertEqual(len(entries), 1)
        self.assertEqual(entries[0]["id"], ids[1])     # page 2, 1 per page
        self.assertEqual(headers["x-total-count"], "3")
        entries, headers = list_page("page=1&per_page=2")
        self.assertEqual([e["id"] for e in entries], ids[:2])  # per_page alias
        self.assertEqual(headers["x-total-count"], "3")
        entries, headers = list_page("page=9&limit=1")
        self.assertEqual(entries, [])                   # past the end: empty
        self.assertEqual(headers["x-total-count"], "3")
        entries, headers = list_page("")                # default: everything
        self.assertEqual(len(entries), 3)

    def test_get_runner_by_id(self):
        created = self._register_ok("fegies-ci-slot-4")
        status, headers, raw = self.mock.request(
            "GET", f"{REGISTER_PATH}/{created['id']}")
        self.assertEqual(status, 200, raw)
        entry = json.loads(raw)
        self.assertEqual(entry["id"], created["id"])
        self.assertEqual(entry["name"], "fegies-ci-slot-4")
        self.assertEqual(entry["uuid"], created["uuid"])
        self.assertTrue(entry["ephemeral"])
        self.assertFalse(entry["busy"])

        unknown = created["id"] + 9999
        status, headers, raw = self.mock.request(
            "GET", f"{REGISTER_PATH}/{unknown}")
        self._assert_error_body(status, headers, raw, 404)

    def test_delete_runner_then_gone(self):
        created = self._register_ok("fegies-ci-slot-5")
        path = f"{REGISTER_PATH}/{created['id']}"
        status, headers, raw = self.mock.request("DELETE", path)
        self.assertEqual(status, 204, raw)
        self.assertEqual(raw, b"")
        self.assertHeaderContentLength(headers, raw)
        # GET now 404s and the list no longer contains the runner.
        status, _, raw = self.mock.request("GET", path)
        self.assertEqual(status, 404, raw)
        status, headers, raw = self.mock.request("GET", REGISTER_PATH)
        self.assertEqual(status, 200)
        self.assertEqual(json.loads(raw), [])
        self.assertEqual(headers["x-total-count"], "0")
        # Unknown id on DELETE -> 404 (the pruner reads that as success).
        status, headers, raw = self.mock.request(
            "DELETE", f"{REGISTER_PATH}/{created['id'] + 9876}")
        self._assert_error_body(status, headers, raw, 404)

    # -- runner connect-protocol ----------------------------------------- #

    def test_connect_protocol_answers_empty_proto(self):
        rpc_paths = [
            "/api/actions/RunnerService/FetchTask",
            "/api/actions/RunnerService/UpdateTask",
            "/api/actions/RunnerService/Heartbeat",
            "/api/actions",  # tolerant bare prefix
        ]
        for path in rpc_paths:
            with self.subTest(path=path):
                status, headers, raw = self.mock.request(
                    "POST", path, body=b"\x12\x10\x00-whatever-proto",
                    headers={"Content-Type": "application/proto"})
                self.assertEqual(status, 200, raw)
                self.assertEqual(headers["content-type"], CONT_PROTO)
                self.assertEqual(raw, b"")
                self.assertEqual(int(headers["content-length"]), 0)

    def test_connect_protocol_rejects_other_methods(self):
        status, _, raw = self.mock.request(
            "GET", "/api/actions/RunnerService/FetchTask")
        self.assertEqual(status, 405, raw)

    # -- introspection ------------------------------------------------------ #

    def test_inspect_requests_capture_register_posts(self):
        self._register({"name": "fegies-ci-slot-1", "ephemeral": True})
        self._register({"name": "fegies-ci-slot-2", "ephemeral": True})
        self._register({"name": "fegies-ci-slot-3", "ephemeral": True},
                       token=SUITE_TOKEN + "X")          # will 401

        entries = [e for e in self.mock.logged()
                   if e["method"] == "POST" and e["path"] == REGISTER_PATH]
        self.assertEqual(len(entries), 3)
        for i, entry in enumerate(entries):
            # body_len mirrors exactly what was sent (bodies are canonical
            # json.dumps payloads in this test).
            expected_body = json.dumps({"name": f"fegies-ci-slot-{i+1}",
                                        "ephemeral": True}).encode()
            self.assertEqual(entry["body_len"], len(expected_body))
            self.assertIsInstance(entry["body_json"], dict)
            self.assertEqual(entry["body_json"]["name"],
                             f"fegies-ci-slot-{i+1}")
            self.assertIs(entry["body_json"]["ephemeral"], True)
        # the trimmed PAT appears in the recorded Authorization header
        self.assertEqual(entries[0]["auth"], f"token {SUITE_TOKEN}")
        self.assertEqual(entries[1]["auth"], f"token {SUITE_TOKEN}")
        self.assertEqual(entries[2]["auth"], f"token {SUITE_TOKEN}X")

    def test_inspect_reset_clears_everything(self):
        self._register_ok("fegies-ci-slot-1")
        self._register_ok("fegies-ci-slot-2")
        self.assertEqual(len(self.mock.registered()), 2)

        status, _, raw = self.mock.request("POST", "/_inspect/reset")
        self.assertEqual(status, 200, raw)
        self.assertEqual(json.loads(raw), {"ok": True})
        self.assertEqual(self.mock.logged(), [])
        self.assertEqual(self.mock.registered(), [])

        # Ids stay monotonic across a reset (no reuse).
        third = self._register_ok("fegies-ci-slot-3")
        before = [e["id"] for e in self.mock.registered()]
        self.assertEqual(before, [third["id"]])

    def test_inspect_unknown_paths_are_404_json(self):
        for path in ("/_inspect/nope", "/_inspect/requests/extra", "/foo"):
            with self.subTest(path=path):
                status, headers, raw = self.mock.request("GET", path)
                self._assert_error_body(status, headers, raw, 404)


class StatePersistenceTest(unittest.TestCase):
    """--state-file persists registry + request log and they resume."""

    def test_state_file_roundtrip(self):
        tmp = scratch_dir(self)
        state_file = os.path.join(tmp, "pool-state.json")
        server = MockForgejoServer(token="persist-token", state_file=state_file)
        try:
            status, _, raw = server.send_json(
                "POST", REGISTER_PATH,
                {"name": "fegies-ci-slot-1", "ephemeral": True},
                headers={"Authorization": "token persist-token"})
            self.assertEqual(status, 200, raw)
            payload = json.loads(raw)
        finally:
            server.stop()

        self.assertTrue(os.path.exists(state_file))
        with open(state_file, encoding="utf-8") as fh:
            persisted = json.load(fh)
        self.assertEqual(persisted["version"], 1)
        self.assertEqual(len(persisted["runners"]), 1)
        self.assertEqual(persisted["next_id"], payload["id"] + 1)
        self.assertTrue(persisted["requests"])   # request log persisted too

        resumed = MockForgejoServer(token="persist-token",
                                    state_file=state_file)
        try:
            entries = resumed.registered()
            self.assertEqual(len(entries), 1)
            self.assertEqual(entries[0]["id"], payload["id"])
            self.assertEqual(entries[0]["uuid"], payload["uuid"])
            self.assertEqual(entries[0]["token"], payload["token"])
            logged = resumed.logged()
            self.assertTrue(any(e["method"] == "POST" and
                                e["path"] == REGISTER_PATH for e in logged))
            # The id counter survived: the next registration continues
            # monotonically instead of reusing payload["id"].
            status, _, second_raw = resumed.send_json(
                "POST", REGISTER_PATH,
                {"name": "fegies-ci-slot-2", "ephemeral": True},
                headers={"Authorization": "token persist-token"})
            self.assertEqual(status, 200, second_raw)
            self.assertEqual(json.loads(second_raw)["id"], payload["id"] + 1)
        finally:
            resumed.stop()


if __name__ == "__main__":  # pragma: no cover
    unittest.main()
