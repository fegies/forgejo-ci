#!/usr/bin/env bash
# fegies-ci — register ONE ephemeral runner, write the per-VM seed JSON.
#
# Consumed by the host-side pool unit (modules/pool.nix). Plain,
# env-parametrized shell so tests/e2e can run it standalone: every tool is
# resolved via PATH — no nix-store paths, no Nix builtins in here.
#
# Env contract (optional unless marked required):
#   FEGIES_FORGEJO_URL        required — Forgejo base URL, e.g. https://gitea.fegies.me
#   FEGIES_ORG                default "fegies"
#   FEGIES_REPO               optional — when set, register a REPO-scoped runner
#                             (POST /api/v1/repos/{org}/{repo}/actions/runners;
#                             Forgejo ≥ v15, same {id,uuid,token} response shape
#                             and 2xx-any acceptance as the org endpoint).
#                             Unset/empty keeps the org-scope behavior
#                             (/api/v1/orgs/{org}/actions/runners).
#   FEGIES_SLOT               required — numeric slot id (^[0-9]+$)
#   FEGIES_SLOT_INSTANCE      default "$FEGIES_SLOT" — the ledger's third column
#                             ("slot-instance"). The pool sets "<repo>.<n>"
#                             for repo-scoped instances; the format stays
#                             "<id> <epoch> <slot-instance>" either way.
#   FEGIES_RUNNER_NAME        default "fegies-ci-$FEGIES_REPO-$FEGIES_SLOT"
#                             (repo scope) or "fegies-ci-slot-$FEGIES_SLOT" (org)
#   FEGIES_RUNNER_TOKEN_FILE  default "$CREDENTIALS_DIRECTORY/runner-token"
#                             (org scope) — repo scope reads the repo's PAT,
#                             typically "$CREDENTIALS_DIRECTORY/runner-token-<repo>"
#   FEGIES_CACHE_SECRET_FILE  default "$CREDENTIALS_DIRECTORY/cache-secret"
#   FEGIES_CACHE_URL          default "http://10.0.2.2:4127/"
#   FEGIES_SEED_OUT           default "/run/fegies-ci-pool/seed-$FEGIES_SLOT.json"
#   FEGIES_LEDGER_FILE        default "/var/lib/fegies-ci-pool/registered-runners"
#
# Attic nix-cache (WORKSTREAM B). All fields optional; attic tokens are minted
# ONLY when FEGIES_REPO is set — org-scope slots stay attic-free:
#   FEGIES_ATTIC_SERVER_URL   base URL of the attic server AS SEEN FROM THE JOB
#                             VM (e.g. "http://10.0.2.2:4130" — slirp gateway).
#                             Only used to build the seed's nix_cache_url; no
#                             host-side call happens against it here.
#   FEGIES_ATTIC_ADM          default "atticd-atticadm" (from PATH) — a
#                             make-token-compatible atticd-atticadm wrapper.
#                             The wrapper is responsible for having the
#                             RS256 signing secret (ATTIC_SERVER_TOKEN_RS256_
#                             SECRET_BASE64) in the subprocess environment;
#                             the fleet wrapper loads it from the atticd env
#                             file, so the secret never lands in this unit.
#   FEGIES_ATTIC_SECRET_FILE  optional — when set, that env file's
#                             ATTIC_SERVER_TOKEN_RS256_SECRET_BASE64 is
#                             exported into the atticadm subprocess env only
#                             (used by the attic bootstrap service).
#   FEGIES_ATTIC_KEY_FILE     default "/var/lib/fegies-attic/cache-keys" — the
#                             NDJSON ("<cache>, <public_key>" objects per line)
#                             file fegies-ci-attic-bootstrap maintains.
#   FEGIES_ATTIC_CACHE        default "$FEGIES_REPO" — attic cache name.
#   FEGIES_ATTIC_TOKEN_VALIDITY  default "9h" — MUST exceed the slot unit's
#                             RuntimeMaxSec (currently 8h): the freshly minted
#                             token has to stay valid for the slot's whole
#                             residency including a full job inside it.
#
# Effects (consumed by the VM and lib/fegies-ci-prune.sh):
#   - POST {org- or repo-scoped registration endpoint} {"name",…,"ephemeral":true}
#   - writes FEGIES_SEED_OUT (chmod 600):
#       {forgejo_url, uuid, token, cache_url, cache_secret}
#       plus, when attic is fully configured: nix_cache_url (= $FEGIES_ATTIC_SERVER_URL/
#       $FEGIES_ATTIC_CACHE), nix_cache_token, nix_cache_name, nix_cache_public_key.
#       Guests treat MISSING attic fields as "mirror/upstream only", so
#       backward and forward compatible.
#   - appends "<runner-id> <epoch> <slot-instance>" to FEGIES_LEDGER_FILE.
#     The ledger is the host-side source of truth for pruning (Forgejo's
#     runner list API exposes no registration timestamps).

set -euo pipefail

fail() {
  echo "fegies-ci: register: $*" >&2
  exit 1
}

# --- env -------------------------------------------------------------------

if [ -z "${FEGIES_FORGEJO_URL:-}" ]; then
  fail "FEGIES_FORGEJO_URL is required but unset or empty"
fi

FEGIES_SLOT="${FEGIES_SLOT:-}"
if [ -z "$FEGIES_SLOT" ]; then
  fail "FEGIES_SLOT is required but unset or empty"
elif ! [[ "$FEGIES_SLOT" =~ ^[0-9]+$ ]]; then
  fail "FEGIES_SLOT '$FEGIES_SLOT' must match ^[0-9]+\$"
fi

FEGIES_ORG="${FEGIES_ORG:-fegies}"
FEGIES_REPO="${FEGIES_REPO:-}"
FEGIES_SLOT_INSTANCE="${FEGIES_SLOT_INSTANCE:-$FEGIES_SLOT}"
if [ -n "$FEGIES_REPO" ]; then
  FEGIES_RUNNER_NAME="${FEGIES_RUNNER_NAME:-fegies-ci-$FEGIES_REPO-$FEGIES_SLOT}"
else
  FEGIES_RUNNER_NAME="${FEGIES_RUNNER_NAME:-fegies-ci-slot-$FEGIES_SLOT}"
fi
# (The ${CD:-} guard keeps `set -u` happy when CREDENTIALS_DIRECTORY is
# unset — the fallback then resolves to the same literal path the contract
# spells out, e.g. "/runner-token", and fails clearly below.)
FEGIES_RUNNER_TOKEN_FILE="${FEGIES_RUNNER_TOKEN_FILE:-${CREDENTIALS_DIRECTORY:-}/runner-token}"
FEGIES_CACHE_SECRET_FILE="${FEGIES_CACHE_SECRET_FILE:-${CREDENTIALS_DIRECTORY:-}/cache-secret}"
FEGIES_CACHE_URL="${FEGIES_CACHE_URL:-http://10.0.2.2:4127/}"
FEGIES_SEED_OUT="${FEGIES_SEED_OUT:-/run/fegies-ci-pool/seed-$FEGIES_SLOT.json}"
FEGIES_LEDGER_FILE="${FEGIES_LEDGER_FILE:-/var/lib/fegies-ci-pool/registered-runners}"

# --- inputs ----------------------------------------------------------------

if [ ! -r "$FEGIES_RUNNER_TOKEN_FILE" ]; then
  fail "runner token file '$FEGIES_RUNNER_TOKEN_FILE' is not readable (check FEGIES_RUNNER_TOKEN_FILE / CREDENTIALS_DIRECTORY)"
fi

# The module may hand us a file with a trailing newline (LoadCredential of a
# writeText-style token): strip ALL whitespace before sending.
org_token="$(tr -d '[:space:]' < "$FEGIES_RUNNER_TOKEN_FILE")"
if [ -z "$org_token" ]; then
  fail "runner token in '$FEGIES_RUNNER_TOKEN_FILE' is empty after whitespace trimming"
fi

if [ ! -r "$FEGIES_CACHE_SECRET_FILE" ]; then
  fail "cache secret file '$FEGIES_CACHE_SECRET_FILE' is not readable (check FEGIES_CACHE_SECRET_FILE / CREDENTIALS_DIRECTORY)"
fi

# --- registration ----------------------------------------------------------

mkdir -p "$(dirname "$FEGIES_SEED_OUT")"

response_body="$(mktemp)"
trap 'rm -f "$response_body"' EXIT

request_body="$(jq -n --arg name "$FEGIES_RUNNER_NAME" \
  '{name: $name, description: "fegies-ci per-job VM (ephemeral)", ephemeral: true}')"

# Repo-scoped registration (FEGIES_REPO set) uses the Forgejo ≥ v15
# repo endpoint — same RegisterRunnerOptions/RegisterRunnerResponse
# swagger shape as the org endpoint (verified against the live
# v15.0.12 swagger: operationId `registerRepoRunner`).
if [ -n "$FEGIES_REPO" ]; then
  register_url="$FEGIES_FORGEJO_URL/api/v1/repos/$FEGIES_ORG/$FEGIES_REPO/actions/runners"
else
  register_url="$FEGIES_FORGEJO_URL/api/v1/orgs/$FEGIES_ORG/actions/runners"
fi

# No `curl -f`: we need the HTTP status even for non-2xx to report it.
if ! http_code="$(curl -sS -o "$response_body" -w '%{http_code}' \
  -X POST \
  -H "Authorization: token $org_token" \
  -H "Content-Type: application/json" \
  -H "Accept: application/json" \
  --data "$request_body" \
  "$register_url")"; then
  fail "runner registration failed: curl could not reach $FEGIES_FORGEJO_URL"
fi

body_text="$(cat "$response_body" 2>/dev/null || true)"
[ -n "$body_text" ] || body_text="(empty body)"

if ! [[ "$http_code" =~ ^2[0-9][0-9]$ ]]; then
  fail "runner registration failed (HTTP $http_code): $body_text"
fi

# Response shape (Forgejo ≥ v15, swagger `RegisterRunnerResponse`):
#   {id: int, uuid: string, token: string}
# Swagger documents HTTP 201 and the mock 200 — accept ANY 2xx.
runner_uuid="$(jq -er '.uuid | select(type == "string" and length > 0)' "$response_body" 2>/dev/null)" ||
  fail "runner registration failed (HTTP $http_code): response .uuid missing or empty: $body_text"

runner_token="$(jq -er '.token | select(type == "string" and length > 0)' "$response_body" 2>/dev/null)" ||
  fail "runner registration failed (HTTP $http_code): response .token missing or empty: $body_text"

runner_id="$(jq -er '.id | select(type == "number")' "$response_body" 2>/dev/null)" ||
  fail "runner registration failed (HTTP $http_code): response .id missing or not a number: $body_text"

# --- seed JSON for the VM (read at boot from fw_cfg) -----------------------

# cache_secret is the raw file contents (no trimming) — must match byte-for-
# byte between the host cache server and the in-VM cache proxy.
jq -n \
  --arg forgejo_url "$FEGIES_FORGEJO_URL" \
  --arg uuid "$runner_uuid" \
  --arg token "$runner_token" \
  --arg cache_url "$FEGIES_CACHE_URL" \
  --rawfile cache_secret "$FEGIES_CACHE_SECRET_FILE" \
  '{forgejo_url: $forgejo_url, uuid: $uuid, token: $token, cache_url: $cache_url, cache_secret: $cache_secret}' \
  > "$FEGIES_SEED_OUT"
chmod 600 "$FEGIES_SEED_OUT"

# --- attic nix-cache seed fields (only with repo scope) ---------------------
#
# WORKSTREAM B. Everything here is optional on purpose: guests must treat a
# seed WITHOUT attic fields as "mirror/upstream only". All-or-nothing: if any
# required piece is missing (including the cache's public key from the
# bootstrap keys file), the seed stays attic-free and the guest pulls from
# the mirror/upstream instead.
if [ -n "$FEGIES_REPO" ] && [ -n "${FEGIES_ATTIC_SERVER_URL:-}" ]; then
  FEGIES_ATTIC_ADM="${FEGIES_ATTIC_ADM:-atticd-atticadm}"
  FEGIES_ATTIC_KEY_FILE="${FEGIES_ATTIC_KEY_FILE:-/var/lib/fegies-attic/cache-keys}"
  FEGIES_ATTIC_CACHE="${FEGIES_ATTIC_CACHE:-$FEGIES_REPO}"
  # INVARIANT: must exceed the slot unit's RuntimeMaxSec (currently 8h) —
  # the token has to outlive the slot's whole residency including the job.
  FEGIES_ATTIC_TOKEN_VALIDITY="${FEGIES_ATTIC_TOKEN_VALIDITY:-9h}"

  adm_path="${FEGIES_ATTIC_ADM}"
  if [ ! -x "$adm_path" ] && ! adm_path="$(command -v "${FEGIES_ATTIC_ADM}" 2>/dev/null)"; then
    fail "attic enabled but the token minter '$FEGIES_ATTIC_ADM' is not executable or on PATH (FEGIES_ATTIC_ADM)"
  fi

  # The RS256 secret normally reaches atticadm through the FEGIES_ATTIC_ADM
  # wrapper itself (the fleet wrapper loads the atticd env file; tests can
  # stub it away). Setting FEGIES_ATTIC_SECRET_FILE explicitly (e.g. the
  # fegies-ci-attic-bootstrap service) exports the value into the atticadm
  # subprocess environment only — never into this unit's env.
  attic_secret=""
  if [ -n "${FEGIES_ATTIC_SECRET_FILE:-}" ]; then
    if [ ! -r "$FEGIES_ATTIC_SECRET_FILE" ]; then
      fail "attic signing secret file '$FEGIES_ATTIC_SECRET_FILE' (FEGIES_ATTIC_SECRET_FILE) is not readable"
    fi
    attic_secret="$(tr -d '[:space:]' < "$FEGIES_ATTIC_SECRET_FILE")"
    if [ -z "$attic_secret" ]; then
      fail "attic signing secret in '$FEGIES_ATTIC_SECRET_FILE' is empty after whitespace trimming"
    fi
  fi

  adm_cmd() {
    if [ -n "$attic_secret" ]; then
      ATTIC_SERVER_TOKEN_RS256_SECRET_BASE64="$attic_secret" "$adm_path" "$@"
    else
      "$adm_path" "$@"
    fi
  }

  token_sub="fegies-ci-slot-$FEGIES_SLOT"
  # MINIMAL pattern-scoped grants: pull+push for THIS cache only — never
  # create/delete/destroy/configure.
  adm_flags=(make-token
    --sub "$token_sub"
    --validity "$FEGIES_ATTIC_TOKEN_VALIDITY"
    --pull "$FEGIES_ATTIC_CACHE"
    --push "$FEGIES_ATTIC_CACHE")

  # Surface the token's claims (sub, cache patterns, permission matrix) in
  # the journal for operators — WITHOUT the signed token itself.
  if ! adm_cmd "${adm_flags[@]}" --dump-claims >&2; then
    echo "fegies-ci: register: warning: atticd-atticadm --dump-claims failed (claims not logged; continuing)" >&2
  fi

  attic_token="$(adm_cmd "${adm_flags[@]}")" ||
    fail "attic token minting failed: atticd-atticadm make-token exited non-zero"

  attic_public_key=""
  if [ ! -r "$FEGIES_ATTIC_KEY_FILE" ]; then
    echo "fegies-ci: register: warning: attic keys file '$FEGIES_ATTIC_KEY_FILE' missing/unreadable — has fegies-ci-attic-bootstrap run? (seed stays attic-free)" >&2
  else
    attic_public_key="$(jq -er --arg c "$FEGIES_ATTIC_CACHE" \
      'select(.cache == $c and (.public_key | type == "string" and length > 0)) | .public_key' \
      "$FEGIES_ATTIC_KEY_FILE" 2>/dev/null | head -n1 || true)"
    if [ -z "$attic_public_key" ]; then
      echo "fegies-ci: register: warning: no public key for cache '$FEGIES_ATTIC_CACHE' in '$FEGIES_ATTIC_KEY_FILE' (seed stays attic-free)" >&2
    fi
  fi

  if [ -n "$attic_token" ] && [ -n "$attic_public_key" ]; then
    jq --arg nix_cache_url "${FEGIES_ATTIC_SERVER_URL%/}/$FEGIES_ATTIC_CACHE" \
       --arg nix_cache_token "$attic_token" \
       --arg nix_cache_name "$FEGIES_ATTIC_CACHE" \
       --arg nix_cache_public_key "$attic_public_key" \
       '. + {
         nix_cache_url: $nix_cache_url,
         nix_cache_token: $nix_cache_token,
         nix_cache_name: $nix_cache_name,
         nix_cache_public_key: $nix_cache_public_key
       }' \
      "$FEGIES_SEED_OUT" > "$FEGIES_SEED_OUT.tmp"
    chmod 600 "$FEGIES_SEED_OUT.tmp" "$FEGIES_SEED_OUT"
    mv "$FEGIES_SEED_OUT.tmp" "$FEGIES_SEED_OUT"
  fi
elif [ -n "${FEGIES_ATTIC_SERVER_URL:-}" ]; then
  # Attic env present but NO FEGIES_REPO: attic tokens are scoped per repo
  # by design; org-scope slots stay attic-free.
  echo "fegies-ci: register: warning: FEGIES_ATTIC_SERVER_URL set without FEGIES_REPO — seed stays attic-free" >&2
fi

# --- registration ledger (source of truth for fegies-ci-prune.sh) ----------

# Format (kept identical across org- and repo-scoped registrations):
#   "<runner-id> <epoch> <slot-instance>" — slot-instance is the numeric slot
#   for org scope, "<repo>.<n>" for repo scope.
mkdir -p "$(dirname "$FEGIES_LEDGER_FILE")"
printf '%s %s %s\n' "$runner_id" "$(date +%s)" "$FEGIES_SLOT_INSTANCE" >> "$FEGIES_LEDGER_FILE"

echo "fegies-ci: registered runner $FEGIES_RUNNER_NAME (id=$runner_id, slot-instance=$FEGIES_SLOT_INSTANCE)"
