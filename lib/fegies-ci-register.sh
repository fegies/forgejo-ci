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
#   FEGIES_SLOT               required — numeric slot id (^[0-9]+$)
#   FEGIES_RUNNER_NAME        default "fegies-ci-slot-$FEGIES_SLOT"
#   FEGIES_RUNNER_TOKEN_FILE  default "$CREDENTIALS_DIRECTORY/runner-token"
#   FEGIES_CACHE_SECRET_FILE  default "$CREDENTIALS_DIRECTORY/cache-secret"
#   FEGIES_CACHE_URL          default "http://10.0.2.2:4127/"
#   FEGIES_SEED_OUT           default "/run/fegies-ci-pool/seed-$FEGIES_SLOT.json"
#   FEGIES_LEDGER_FILE        default "/var/lib/fegies-ci-pool/registered-runners"
#
# Effects (consumed by the VM and lib/fegies-ci-prune.sh):
#   - POST /api/v1/orgs/{org}/actions/runners  {"name",…,"ephemeral":true}
#   - writes FEGIES_SEED_OUT (chmod 600):
#       {forgejo_url, uuid, token, cache_url, cache_secret}
#   - appends "<runner-id> <epoch> <slot>" to FEGIES_LEDGER_FILE.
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
FEGIES_RUNNER_NAME="${FEGIES_RUNNER_NAME:-fegies-ci-slot-$FEGIES_SLOT}"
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

# No `curl -f`: we need the HTTP status even for non-2xx to report it.
if ! http_code="$(curl -sS -o "$response_body" -w '%{http_code}' \
  -X POST \
  -H "Authorization: token $org_token" \
  -H "Content-Type: application/json" \
  -H "Accept: application/json" \
  --data "$request_body" \
  "$FEGIES_FORGEJO_URL/api/v1/orgs/$FEGIES_ORG/actions/runners")"; then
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

# --- registration ledger (source of truth for fegies-ci-prune.sh) ----------

mkdir -p "$(dirname "$FEGIES_LEDGER_FILE")"
printf '%s %s %s\n' "$runner_id" "$(date +%s)" "$FEGIES_SLOT" >> "$FEGIES_LEDGER_FILE"

echo "fegies-ci: registered runner $FEGIES_RUNNER_NAME (id=$runner_id, slot=$FEGIES_SLOT)"
