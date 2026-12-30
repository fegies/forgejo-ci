#!/usr/bin/env python3
"""Mock Forgejo (Actions) server for the fegies-ci test harness.

Emulates the subset of the Forgejo v15.0.12 HTTP API that the fegies-ci
on-demand pool dispatcher (`fegies-ci-dispatch`), the per-job launcher
(`fegies-ci-run`) and an ephemeral `forgejo-runner` talk to:

    GET    /api/v1/version
    POST   /api/v1/orgs/{org}/actions/runners          register runner (org)
    GET    /api/v1/orgs/{org}/actions/runners          paginated list
    GET    /api/v1/orgs/{org}/actions/runners/{id}     get one runner
    DELETE /api/v1/orgs/{org}/actions/runners/{id}     deregister
    GET    /api/v1/orgs/{org}/actions/runners/jobs     queued job rows
                                                       (?labels=a,b filter)
    GET    /api/v1/orgs/{org}/repos                    org repo list (repo map)
    GET    /api/v1/repos/{owner}/{repo}/actions/runners/jobs
                                                       same job list, repo alias
    POST   /api/v1/repos/{owner}/{repo}/actions/runners
                                                       register runner (repo
                                                       scope, Forgejo ≥ v15
                                                       `registerRepoRunner`
                                                       — same body/response
                                                       shape as the org route)
    POST   /api/actions/...                            runner connect-protocol
                                                       polling (FetchTask etc.)
    GET    /_inspect/requests                          recorded requests
    GET    /_inspect/runners                           registry snapshot
    GET    /_inspect/jobs                              queued-jobs snapshot
    POST   /_inspect/jobs                              enqueue jobs for tests
    GET    /_inspect/repos                             org repos snapshot
    POST   /_inspect/repos                             (re)set the org repos
    POST   /_inspect/reset                             clear state

(/_inspect/* is the harness's own side-channel: its traffic is deliberately
 NOT recorded in the request log, and reset empties it completely.)

Jobs list (`GET /api/v1/orgs/{org}/actions/runners/jobs`):
  * Query `labels` is a comma-separated label list; a job row matches when its
    `runs_on` is a SUPERSET of the requested labels (comparison strips any
    `:backend` suffix, like the dispatcher's label matching). No `labels`
    param ⇒ every queued row.
  * Response shape: a BARE JSON ARRAY of `{id, attempt, handle, repo_id,
    runs_on, status, task_id}`. When no row matches, the mock returns the JSON
    literal `null` (content-type application/json), mirroring Forgejo v15's
    null-empty list behaviour (the dispatcher tolerates both `null` and `[]`).
  * Rows are seeded through `POST /_inspect/jobs` (body: a job object, or a
    list of job objects, or `{"jobs": [...]}`); defaults fill the missing
    `attempt` (1), `runs_on` ([]), `status` ("waiting"), `task_id` (0), and
    `handle` is generated when absent. `GET /_inspect/jobs` returns the
    seeded rows.
  * Org repos (for the dispatcher's repo_id → name map): `POST /_inspect/repos`
    with a list of `{id, name}` (or `{"repos": [...]}`); `GET
    /api/v1/orgs/{org}/repos` serves them as a bare array with
    `X-Total-Count` + `Link` pagination (`page`/`limit`, `per_page` alias).

Python 3 standard library only.

Swagger-derived shapes (source: https://gitea.fegies.me/swagger.v1.json,
"Forgejo API", version 15.0.12, basePath /api/v1 -- fetched 2026-12-12):

  * RegisterRunnerOptions (POST body):
      name        string  (required)
      description string  (optional)
      ephemeral   boolean (optional -- the pool always sends true)
  * RegisterRunnerResponse (POST response body):
      id    integer int64
      token string
      uuid  string
  * ActionRunner (POST response of GET one; elements of GET list):
      id integer int64, name string, uuid string,
      status string enum [offline, idle, active], labels array of string,
      ephemeral boolean, description string, version string,
      owner_id integer int64, repo_id integer int64.
      -- "busy" is not a documented Forgejo v15 field (GitHub-typical);
         the mock emits busy:false as well so tests can bind to it.
  * ActionRunnerList (GET list response): a BARE JSON ARRAY of
    ActionRunner with the total in the `X-Total-Count` response header
    and a `Link` header (rel="next") when further pages remain -- the
    Gitea/Forgejo-typical list form. The GitHub-style envelope
    {"total_count": N, "entries": [...]} does NOT apply; tolerance is
    only in the query string: `limit` (Forgejo) and `per_page` (GitHub)
    are both accepted next to 1-based `page`.
  * Failure bodies mirror APIError / APIValidationError /
    APIUnauthorizedError / APINotFound: {"message": str, "url": str}.

Documented contract deviations (deliberate, see tests/ docstrings too):
  * POST register returns HTTP 200 here; swagger documents 201. The
    harness contract (and `curl -f`) accept both, but tests pin 200.
  * 401 for missing/wrong credentials and 422 for a malformed register
    body (swagger shows 400 → error; Gitea uses 422 for validation in
    practice, GitHub for token/ephemeral shape too).
  * Auth is enforced only on register POST; reads/deletes stay open so
    the dispatcher / launcher can be exercised without permission plumbing
    (the Authorization header is still recorded and inspectable).
  * The {org} segment (and the repo {owner}/{repo} segments on the repo-scoped
    alias routes) is not modelled; any value is accepted. Repo-scoped
    `actions/runners/jobs` ignores the repo segment and serves the same
    queued-job list as the org route.
  * The jobs list returns `null` (not `[]`) when nothing matches — Forgejo
    returns null for an empty list; dispatcher tests pin tolerance of both.

The /api/actions/* endpoints reply 200 with Content-Type
"application/proto" and an EMPTY body for every POST: an empty response
deserializes as an empty anypb message, which forgejo-runner reads as
"no task"/no-op -- so a runner configured with the registered uuid and
token connects and polls forever without a real Forgejo.

State: registry {id -> runner} with monotonically increasing ids, uuid4
uuids and 40-hex-char tokens, the seeded queued jobs, the org repo map and a
request log. With --state-file the registry, the id counter, jobs, repos and
the request log are persisted after every mutation and resumed on startup.
`--port 0` binds an ephemeral port;
the chosen "listening on ..." line is always printed to stdout so a
parent process can discover the port.

Usage:
  python3 tests/mock_forgejo.py --port 8553
  python3 tests/mock_forgejo.py --port 8554 --token fegies-test-token --quiet
  python3 tests/mock_forgejo.py --port 0 --state-file /tmp/mf-state.json
"""

from __future__ import annotations

import argparse
import hmac
import json
import os
import re
import signal
import sys
import threading
import time
import uuid
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qsl, urlencode, urlsplit

# Version reported on /api/v1/version (the "live" instance this mocks).
FORGEJO_VERSION = "15.0.12"

# Self-reported runner version in ActionRunner["version"]
# (forgejo-runner v13.3.0 is what nixos-26.11 ships, docs/PLAN.md §7).
RUNNER_VERSION = "13.3.0"

DEFAULT_TOKEN = "fegies-test-token"
DEFAULT_HOST = "127.0.0.1"
DEFAULT_PAGE_SIZE = 50
MAX_PAGE_SIZE = 500
STATE_VERSION = 1
MAX_LOG_ENTRIES = 10_000           # bound the persisted/in-memory request log
MAX_BODY_BYTES = 8 * 1024 * 1024   # larger bodies are truncated, still counted
SMALL_BODY_BYTES = 64 * 1024       # only <= this is echoed as parsed JSON


# --------------------------------------------------------------------------- #
# State
# --------------------------------------------------------------------------- #


class MockState:
    """Thread-safe runner registry + request log for the mock server."""

    def __init__(self, token: str, state_file: str | None = None,
                 quiet: bool = False) -> None:
        self.lock = threading.RLock()   # RLock: mutations save() while held
        self.token = token
        self.state_file = state_file
        self.quiet = quiet
        self.runners: dict[int, dict] = {}
        self.jobs: list[dict] = []            # seeded queued jobs (fixtures)
        self.repos: list[dict] = []           # org repo map rows {id, name}
        self.requests: list[dict] = []
        self.next_id = 1
        if state_file and os.path.exists(state_file):
            self._load()

    # -- persistence -------------------------------------------------------- #

    def _load(self) -> None:
        try:
            with open(self.state_file, encoding="utf-8") as fh:
                raw = json.load(fh)
        except (OSError, ValueError):
            self.note("warning: unreadable state file, starting fresh")
            return
        # Tolerant resume: unknown shapes / missing keys start clean.
        with self.lock:
            for runner in raw.get("runners", []):
                try:
                    self.runners[int(runner["id"])] = runner
                except (KeyError, TypeError, ValueError):
                    continue
            try:
                self.next_id = max(int(raw.get("next_id", 1)),
                                   max(self.runners, default=0) + 1)
            except ValueError:
                self.next_id = max(self.runners, default=0) + 1
            jobs = raw.get("jobs", [])
            self.jobs = [j for j in jobs if isinstance(j, dict)] if isinstance(jobs, list) else []
            repos = raw.get("repos", [])
            self.repos = [r for r in repos if isinstance(r, dict)] if isinstance(repos, list) else []
            loaded = raw.get("requests", [])
            self.requests = loaded if isinstance(loaded, list) else []
        self.note(f"resumed state from {self.state_file}: "
                  f"{len(self.runners)} runners, {len(self.jobs)} jobs, "
                  f"{len(self.repos)} repos, {len(self.requests)} requests")

    def save(self) -> None:
        """Persist registry + log. Atomic; callers may hold the lock (RLock)."""
        if not self.state_file:
            return
        with self.lock:
            payload = {
                "version": STATE_VERSION,
                "next_id": self.next_id,
                "runners": [self.runners[k] for k in sorted(self.runners)],
                "jobs": list(self.jobs),
                "repos": list(self.repos),
                "requests": self.requests[-MAX_LOG_ENTRIES:],
            }
        parent = os.path.dirname(self.state_file)
        if parent:
            os.makedirs(parent, exist_ok=True)
        tmp = f"{self.state_file}.tmp.{os.getpid()}"
        with open(tmp, "w", encoding="utf-8") as fh:
            json.dump(payload, fh)
        os.replace(tmp, self.state_file)

    # -- mutations ----------------------------------------------------------- #

    def register(self, name: str, description: str, ephemeral: bool) -> dict:
        with self.lock:
            runner = {
                "id": self.next_id,
                "uuid": str(uuid.uuid4()),
                "token": os.urandom(20).hex(),   # exactly 40 hex chars
                "name": name,
                "description": description,
                "ephemeral": ephemeral,
                "created_at": int(time.time()),
                "busy": False,
            }
            self.runners[runner["id"]] = runner
            self.next_id += 1
            self.save()
            return runner

    def delete(self, runner_id: int) -> bool:
        """DELETE /runners/{id}; 404-as-success for callers (pruner races)."""
        with self.lock:
            if runner_id not in self.runners:
                return False
            del self.runners[runner_id]
            self.save()
            return True

    def reset(self) -> None:
        """Clear registry + jobs + repos + request log (ids keep growing)."""
        with self.lock:
            self.runners.clear()
            self.jobs.clear()
            self.repos.clear()
            self.requests.clear()
            self.save()

    def enqueue_jobs(self, items: list[dict]) -> list[dict]:
        """Append queued job rows (fixtures for the dispatcher)."""
        out = []
        with self.lock:
            for item in items:
                if not isinstance(item, dict):
                    raise ValueError("job row must be a JSON object")
                row = {
                    "id": int(item.get("id", len(self.jobs) + 1)),
                    "attempt": int(item.get("attempt", 1)),
                    "handle": str(item.get("handle", "") or uuid.uuid4()),
                    "repo_id": int(item.get("repo_id", 0)),
                    "runs_on": list(item.get("runs_on") or []),
                    "status": str(item.get("status", "waiting")),
                    "task_id": int(item.get("task_id", 0)),
                }
                self.jobs.append(row)
                out.append(dict(row))
            self.save()
            return out

    def set_repos(self, items: list[dict]) -> list[dict]:
        """Replace the org repo map rows {id, name}."""
        rows = []
        for item in items:
            if not isinstance(item, dict):
                raise ValueError("repo row must be a JSON object")
            if "id" not in item or "name" not in item:
                raise ValueError("repo row needs id and name")
            rows.append({"id": int(item["id"]), "name": str(item["name"])})
        with self.lock:
            self.repos = rows
            self.save()
            return list(rows)

    def log_request(self, entry: dict) -> None:
        with self.lock:
            self.requests.append(entry)
            if len(self.requests) > MAX_LOG_ENTRIES:
                self.requests = self.requests[-MAX_LOG_ENTRIES:]

    # -- projections ---------------------------------------------------------- #

    @staticmethod
    def runner_json(runner: dict) -> dict:
        """ActionRunner JSON per swagger v15 + GitHub-typical `busy`."""
        return {
            "id": runner["id"],
            "name": runner["name"],
            "uuid": runner["uuid"],
            "status": "idle",
            "labels": [],
            "ephemeral": runner["ephemeral"],
            "description": runner["description"],
            "version": RUNNER_VERSION,
            "owner_id": 0,
            "repo_id": 0,
            "busy": runner["busy"],
        }

    def note(self, message: str) -> None:
        if not self.quiet:
            print(f"mock-forgejo: {message}", file=sys.stderr, flush=True)


# --------------------------------------------------------------------------- #
# HTTP handler
# --------------------------------------------------------------------------- #

_RUNNERS_ITEM_RE = re.compile(r"\A/api/v1/orgs/([^/]+)/actions/runners/([^/]+)\Z")
_RUNNERS_COLL_RE = re.compile(r"\A/api/v1/orgs/([^/]+)/actions/runners\Z")
_JOBS_COLL_RE = re.compile(r"\A/api/v1/orgs/([^/]+)/actions/runners/jobs\Z")
_REPO_JOBS_COLL_RE = re.compile(
    r"\A/api/v1/repos/([^/]+)/([^/]+)/actions/runners/jobs\Z")
_REPOS_COLL_RE = re.compile(r"\A/api/v1/orgs/([^/]+)/repos\Z")
_REPO_RUNNERS_COLL_RE = re.compile(
    r"\A/api/v1/repos/([^/]+)/([^/]+)/actions/runners\Z")


def _bare_label(label: str) -> str:
    """Strip a `:backend` suffix (mirrors the dispatcher's label matching)."""
    return label.split(":", 1)[0].strip()


def job_rows_match_labels(row: dict, wanted: list[str]) -> bool:
    """A row matches when its runs_on is a SUPERSET of the wanted labels."""
    runs_on = {_bare_label(str(l)) for l in (row.get("runs_on") or [])}
    return all(_bare_label(w) in runs_on for w in wanted)


class MockForgejoHandler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"     # requires Content-Length on every reply
    server_version = "Forgejo"
    sys_version = ""                  # mimic a bare Forgejo `Server` header

    # -- plumbing ------------------------------------------------------------ #

    @property
    def state(self) -> MockState:
        return self.server.state  # type: ignore[attr-defined]

    def _base_url(self) -> str:
        host = self.headers.get("X-Forwarded-Host")
        if host:
            return f"http://{host}"
        addr = self.server.server_address
        return f"http://{addr[0]}:{addr[1]}"

    def _send(self, code: int, body: bytes, content_type: str | None = None,
              extra_headers: dict[str, str] | None = None) -> None:
        self.send_response(code)
        if content_type is not None:
            self.send_header("Content-Type", content_type)
        for name, value in (extra_headers or {}).items():
            self.send_header(name, value)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        if body and self.command != "HEAD":
            self.wfile.write(body)

    def _send_json(self, code: int, payload,
                   extra_headers: dict[str, str] | None = None) -> None:
        self._send(code, json.dumps(payload).encode("utf-8"),
                   "application/json", extra_headers)

    def _error(self, code: int, message: str,
               extra_headers: dict[str, str] | None = None) -> None:
        # Gitea-typical APIError / APINotFound shape: {message, url}.
        self._send_json(code, {"message": message,
                               "url": f"{self._base_url()}/api/swagger"},
                        extra_headers)

    def _method_not_allowed(self, allow: str) -> None:
        self._error(405, f"method not allowed: {self.command} (Allowed: {allow})",
                    {"Allow": allow})

    def log_message(self, fmt: str, *args) -> None:
        self.state.note(f'{self.address_string()} - "{fmt % args}"')

    def _drain_body(self) -> bytes:
        try:
            length = int(self.headers.get("Content-Length") or 0)
        except ValueError:
            length = 0
        length = max(0, min(length, MAX_BODY_BYTES))
        return self.rfile.read(length) if length else b""

    # -- request lifecycle ----------------------------------------------------- #

    def _dispatch(self) -> None:
        body = self._drain_body()
        path = urlsplit(self.path).path
        query = dict(parse_qsl(urlsplit(self.path).query, keep_blank_values=True))

        body_json = None
        if body and len(body) <= SMALL_BODY_BYTES:
            try:
                body_json = json.loads(body.decode("utf-8", errors="replace"))
            except ValueError:
                body_json = None

        # Tolerate one trailing slash: /api/v1/version/ == /api/v1/version
        norm = path.rstrip("/") or "/"
        introspection = norm == "/_inspect" or norm.startswith("/_inspect/")
        try:
            self._route(norm, query, body)
        except (BrokenPipeError, ConnectionResetError):
            # client hung up mid-response; nothing to salvage
            self.state.note(f"client {self.address_string()} hung up")
        finally:
            # Log EVERY request (incl. /api/actions polling and failures).
            # AFTER routing, so a GET /_inspect/requests answers with the
            # requests logged before it. /_inspect/* traffic itself is the
            # harness's own side-channel and is kept out of the log; a
            # just-completed reset therefore reads as a clean empty log.
            if not introspection:
                self.state.log_request({
                    "method": self.command,
                    # Raw path incl. query, exactly as the client sent it.
                    "path": self.path,
                    "auth": self.headers.get("Authorization"),
                    "content_type": self.headers.get("Content-Type"),
                    "body_json": body_json,
                    "body_len": len(body),
                    "ts": time.time(),
                })

    do_GET = _dispatch
    do_POST = _dispatch
    do_DELETE = _dispatch
    do_PUT = _dispatch
    do_PATCH = _dispatch

    # -- routing ---------------------------------------------------------------- #

    def _route(self, path: str, query: dict[str, str], body: bytes) -> None:
        method = self.command

        if path == "/api/v1/version":
            if method in ("GET", "HEAD"):
                return self._send_json(200, {"version": FORGEJO_VERSION})
            return self._method_not_allowed("GET")

        # Jobs list must be matched BEFORE the generic runners collection
        # (the jobs path sits under the same prefix).
        m = _JOBS_COLL_RE.match(path) or _REPO_JOBS_COLL_RE.match(path)
        if m:
            if method in ("GET", "HEAD"):
                return self._list_jobs(query)
            return self._method_not_allowed("GET")

        m = _RUNNERS_COLL_RE.match(path)
        if m:
            if method == "POST":
                return self._register_runner(body)
            if method in ("GET", "HEAD"):
                return self._list_runners(path, query)
            return self._method_not_allowed("GET, POST")

        m = _REPOS_COLL_RE.match(path)
        if m:
            if method in ("GET", "HEAD"):
                return self._list_repos(path, query)
            return self._method_not_allowed("GET")

        m = _REPO_RUNNERS_COLL_RE.match(path)
        if m:
            # Repo scope: register only (the pool registers per repo); the
            # registry itself is shared, as on a real Forgejo the repo runner
            # shows up in org-level housekeeping lists.
            if method == "POST":
                return self._register_runner(body)
            return self._method_not_allowed("POST")

        m = _RUNNERS_ITEM_RE.match(path)
        if m:
            return self._runner_item(m)

        if path == "/api/actions" or path.startswith("/api/actions/"):
            # Connect-protocol: RunnerService/FetchTask, UpdateTask, ...
            if method == "POST":
                # Empty body: the runner reads an empty anypb response,
                # i.e. "no task"/no-op, and keeps polling.
                return self._send(200, b"", "application/proto")
            return self._method_not_allowed("POST")

        if path.startswith("/api/"):
            return self._error(404, f"not found: unknown API path {path!r}")

        if path == "/_inspect/requests":
            if method in ("GET", "HEAD"):
                with self.state.lock:
                    return self._send_json(200, list(self.state.requests))
            return self._method_not_allowed("GET")

        if path == "/_inspect/runners":
            if method in ("GET", "HEAD"):
                with self.state.lock:
                    snap = [dict(self.state.runners[k])
                            for k in sorted(self.state.runners)]
                return self._send_json(200, snap)
            return self._method_not_allowed("GET")

        if path == "/_inspect/jobs":
            if method in ("GET", "HEAD"):
                with self.state.lock:
                    return self._send_json(200, [dict(j) for j in self.state.jobs])
            if method == "POST":
                try:
                    payload = json.loads(body.decode("utf-8"))
                except (ValueError, UnicodeDecodeError):
                    return self._error(422, "invalid jobs payload: body must be JSON")
                if isinstance(payload, dict) and "jobs" in payload:
                    payload = payload["jobs"]
                if isinstance(payload, dict):
                    payload = [payload]
                if not isinstance(payload, list):
                    return self._error(422, "invalid jobs payload: expected a job object or list")
                try:
                    rows = self.state.enqueue_jobs(payload)
                except (TypeError, ValueError) as exc:
                    return self._error(422, f"invalid jobs payload: {exc}")
                return self._send_json(200, rows)
            return self._method_not_allowed("GET, POST")

        if path == "/_inspect/repos":
            if method in ("GET", "HEAD"):
                with self.state.lock:
                    return self._send_json(200, [dict(r) for r in self.state.repos])
            if method == "POST":
                try:
                    payload = json.loads(body.decode("utf-8"))
                except (ValueError, UnicodeDecodeError):
                    return self._error(422, "invalid repos payload: body must be JSON")
                if isinstance(payload, dict) and "repos" in payload:
                    payload = payload["repos"]
                if isinstance(payload, dict):
                    payload = [payload]
                if not isinstance(payload, list):
                    return self._error(422, "invalid repos payload: expected a list")
                try:
                    rows = self.state.set_repos(payload)
                except (TypeError, ValueError) as exc:
                    return self._error(422, f"invalid repos payload: {exc}")
                return self._send_json(200, rows)
            return self._method_not_allowed("GET, POST")

        if path == "/_inspect/reset":
            if method == "POST":
                self.state.reset()
                self.state.note("state reset requested")
                return self._send_json(200, {"ok": True})
            return self._method_not_allowed("POST")

        if path == "/_inspect" or path.startswith("/_inspect/"):
            return self._error(404, f"not found: unknown introspection path {path!r}")

        return self._error(404, f"not found: unknown path {path!r}")

    # -- endpoints -------------------------------------------------------------- #

    def _check_auth(self) -> bool:
        header = self.headers.get("Authorization")
        if not header:
            self.state.note("register rejected: no Authorization header")
            return False
        parts = header.split(None, 1)
        # Tolerant: Gitea accepts both `token <T>` and `Bearer <T>`.
        if len(parts) != 2 or parts[0].lower() not in ("token", "bearer"):
            self.state.note("register rejected: malformed Authorization header")
            return False
        if not hmac.compare_digest(parts[1].strip(), self.state.token):
            self.state.note("register rejected: wrong token")
            return False
        return True

    def _register_runner(self, body: bytes) -> None:
        if not self._check_auth():
            return self._error(401,
                               "access unauthorized: missing or wrong token, "
                               "use 'Authorization: token <PAT>'")
        try:
            options = json.loads(body.decode("utf-8"))
        except (ValueError, UnicodeDecodeError):
            options = None
        if not isinstance(options, dict):
            return self._error(422, "invalid register request: "
                                    "body must be a JSON object")
        name = options.get("name")
        if not isinstance(name, str) or not name:
            return self._error(422, "invalid register request: "
                                    "name must be a non-empty string")
        if options.get("ephemeral") is not True:
            return self._error(422, "invalid register request: "
                                    "ephemeral must be true")
        description = options.get("description")
        if not isinstance(description, str):
            description = ""
        runner = self.state.register(name, description, True)
        self.state.note(f"registered runner id={runner['id']} name={name!r}")
        # Harness contract: HTTP 200 (swagger documents 201; see docstring).
        return self._send_json(200, {"id": runner["id"],
                                     "uuid": runner["uuid"],
                                     "token": runner["token"]})

    def _list_runners(self, path: str, query: dict[str, str]) -> None:
        with self.state.lock:
            runners = [MockState.runner_json(self.state.runners[k])
                       for k in sorted(self.state.runners)]
        total = len(runners)

        # Forgejo documents `limit`; tolerate GitHub's `per_page` too.
        size_raw = query.get("limit", query.get("per_page"))
        page_raw = query.get("page")
        try:
            page = max(1, int(page_raw)) if page_raw else 1
        except ValueError:
            page = 1
        if size_raw is not None:
            try:
                size = int(size_raw)
            except ValueError:
                size = DEFAULT_PAGE_SIZE
        else:
            size = DEFAULT_PAGE_SIZE
        size = max(0, min(size, MAX_PAGE_SIZE))

        start = (page - 1) * size
        entries = runners[start:start + size]

        headers = {"X-Total-Count": str(total)}
        rel_next = start + size < total
        if rel_next:
            # Gitea-typical rel="next" pointer for the remaining pages.
            parts = urlsplit(self.path)
            qsl = [(k, v) for (k, v) in parse_qsl(parts.query)
                   if k != "page"]
            qsl.append(("page", str(page + 1)))
            headers["Link"] = f'<{self._base_url()}{parts.path}?{urlencode(qsl)}>; rel="next"'
        return self._send_json(200, entries, headers)

    def _list_jobs(self, query: dict[str, str]) -> None:
        """GET .../actions/runners/jobs?labels=<comma list>.

        Forgejo v15 returns a bare array, or `null` when the (possibly
        filtered) list is empty. No `labels` param ⇒ every seeded row.
        """
        labels_raw = query.get("labels")
        wanted = [l.strip() for l in labels_raw.split(",") if l.strip()] if labels_raw else []
        with self.state.lock:
            rows = [dict(j) for j in self.state.jobs
                    if job_rows_match_labels(j, wanted)]
        if not rows:
            # Forgejo's null-empty list behaviour (dispatcher tolerates it).
            return self._send(200, b"null", "application/json")
        return self._send_json(200, rows)

    def _list_repos(self, path: str, query: dict[str, str]) -> None:
        with self.state.lock:
            repos = [dict(r) for r in self.state.repos]
        total = len(repos)
        size_raw = query.get("limit", query.get("per_page"))
        page_raw = query.get("page")
        try:
            page = max(1, int(page_raw)) if page_raw else 1
        except ValueError:
            page = 1
        try:
            size = int(size_raw) if size_raw is not None else DEFAULT_PAGE_SIZE
        except ValueError:
            size = DEFAULT_PAGE_SIZE
        size = max(0, min(size, MAX_PAGE_SIZE))
        start = (page - 1) * size
        entries = repos[start:start + size]
        headers = {"X-Total-Count": str(total)}
        if start + size < total:
            parts = urlsplit(self.path)
            qsl = [(k, v) for (k, v) in parse_qsl(parts.query) if k != "page"]
            qsl.append(("page", str(page + 1)))
            headers["Link"] = f'<{self._base_url()}{parts.path}?{urlencode(qsl)}>; rel="next"'
        return self._send_json(200, entries, headers)

    def _runner_item(self, m: "re.Match[str]") -> None:
        runner_id_raw = m.group(2)
        try:
            runner_id = int(runner_id_raw)
        except ValueError:
            return self._error(404, f"not found: runner id {runner_id_raw!r}")

        if self.command in ("GET", "HEAD"):
            with self.state.lock:
                runner = self.state.runners.get(runner_id)
            if runner is None:
                return self._error(404, f"not found: runner id {runner_id}")
            return self._send_json(200, MockState.runner_json(runner))

        if self.command == "DELETE":
            with self.state.lock:
                existed = self.state.delete(runner_id)
            if existed:
                self.state.note(f"deleted runner id={runner_id}")
                return self._send(204, b"")
            # 404-as-success: raced deletes (pruner) must read as fine.
            return self._error(404, f"not found: runner id {runner_id}")

        return self._method_not_allowed("GET, DELETE")


# --------------------------------------------------------------------------- #
# CLI
# --------------------------------------------------------------------------- #


def _on_term(signum, _frame) -> None:
    # SystemExit unwinds serve_forever in the same signal handler thread;
    # a different-thread tcp shutdown() would need a helper thread instead.
    raise SystemExit(0)


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(
        prog="mock_forgejo.py",
        description="Mock Forgejo Actions server for fegies-ci tests "
                    "(see module docstring for the implemented API subset).")
    parser.add_argument("--port", required=True, type=int,
                        help="TCP port to bind on (0 picks an ephemeral port "
                             "and prints it as 'listening on ...')")
    parser.add_argument("-H", "--host", default=DEFAULT_HOST,
                        help=f"interface to bind on (default {DEFAULT_HOST})")
    parser.add_argument("--token", default=DEFAULT_TOKEN,
                        help="PAT the org register POST must present "
                             f"(default {DEFAULT_TOKEN!r})")
    parser.add_argument("--state-file", default=None,
                        help="JSON file to persist registry + request log "
                             "into and resume from")
    parser.add_argument("--quiet", action="store_true",
                        help="suppress per-request/state logging to stderr")
    return parser


def main(argv: list[str] | None = None) -> int:
    args = build_parser().parse_args(argv)
    state = MockState(args.token, args.state_file, args.quiet)
    httpd = ThreadingHTTPServer((args.host, args.port), MockForgejoHandler)
    httpd.daemon_threads = True
    httpd.state = state            # type: ignore[attr-defined]
    for sig in (signal.SIGTERM, signal.SIGINT):
        signal.signal(sig, _on_term)
    # Discoverability for --port 0 consumers: always announce on stdout.
    actual_host, actual_port = httpd.server_address[:2]
    print(f"mock-forgejo listening on http://{actual_host}:{actual_port}/",
          flush=True)
    try:
        httpd.serve_forever(poll_interval=0.2)
    finally:
        state.save()
        httpd.server_close()
    return 0


if __name__ == "__main__":
    main()
