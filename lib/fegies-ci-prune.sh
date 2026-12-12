#!/usr/bin/env bash
# fegies-ci — prune stale ephemeral runners via the Forgejo API.
#
# Runs from the fegies-ci-prune timer (modules/prune.nix). Plain,
# env-parametrized shell so tests/e2e can run it standalone: every tool is
# resolved via PATH — no nix-store paths, no Nix builtins in here.
#
# Why a host-side ledger? Forgejo's runner list API (swagger `ActionRunner`)
# exposes NO registration timestamp — only {id, uuid, name, status, …}. So the
# ledger "<id> <epoch> <slot-instance>" written by lib/fegies-ci-register.sh is the
# source of truth for what is stale. The runner list API is only used to
# decide whether a ledger's runner still exists server-side.
#
# Env contract (optional unless marked required):
#   FEGIES_FORGEJO_URL        required — Forgejo base URL
#   FEGIES_ORG                default "fegies"
#   FEGIES_RUNNER_TOKEN_FILE  default "$CREDENTIALS_DIRECTORY/runner-token"
#   FEGIES_NAME_PREFIX        default "fegies-ci-" — safety belt: only DELETE
#                             runners whose server-side name matches. Covers
#                             BOTH naming schemes: org-scope slots register
#                             as "fegies-ci-slot-<n>" and repo-scoped slots
#                             (WORKSTREAM B) as "fegies-ci-<repo>-<n>".
#   FEGIES_MAX_AGE            default "24h" — ledger age after which a
#                             still-registered runner is deleted ([0-9]+[smhd])
#   FEGIES_LEDGER_FILE        default "/var/lib/fegies-ci-pool/registered-runners"
#   FEGIES_KEEP_LEDGER        default 500 — ledger trimmed to its last N lines
#
# Failure policy: this runs from a timer and must not look failed when
# Forgejo hiccups — API-level failures produce a warning and exit 0
# (soft-fail). Configuration errors (missing URL/token, malformed FEGIES_*)
# fail loudly instead, because silently pruning nothing for months would be
# worse than a visible failed timer unit. 404 on DELETE counts as success.

set -euo pipefail

fail() {
  echo "fegies-ci: prune: $*" >&2
  exit 1
}

warn_stop() {
  echo "fegies-ci: prune warning: $*" >&2
  exit 0
}

# --- env ---------------------------------------------------------------------

FEGIES_ORG="${FEGIES_ORG:-fegies}"
# WORKSTREAM B: repo-scoped runners are named "fegies-ci-<repo>-<n>" (org
# scope keeps "fegies-ci-slot-<n>"), so the safety-belt default moved to the
# common prefix.
FEGIES_NAME_PREFIX="${FEGIES_NAME_PREFIX:-fegies-ci-}"
FEGIES_MAX_AGE="${FEGIES_MAX_AGE:-24h}"
FEGIES_LEDGER_FILE="${FEGIES_LEDGER_FILE:-/var/lib/fegies-ci-pool/registered-runners}"
FEGIES_KEEP_LEDGER="${FEGIES_KEEP_LEDGER:-500}"
# (The ${CD:-} guard keeps `set -u` happy when CREDENTIALS_DIRECTORY is
# unset; the readable/empty checks below then fail clearly, never cryptically.)
FEGIES_RUNNER_TOKEN_FILE="${FEGIES_RUNNER_TOKEN_FILE:-${CREDENTIALS_DIRECTORY:-}/runner-token}"

# --- validate config (hard fail: these are ours to fix, not server hiccups) --

if ! [[ "$FEGIES_MAX_AGE" =~ ^[0-9]+[smhd]$ ]]; then
  fail "FEGIES_MAX_AGE '$FEGIES_MAX_AGE' is invalid (expected e.g. 90s, 30m, 24h, 2d)"
fi
age_n="${FEGIES_MAX_AGE%?}"
age_n=$((10#$age_n)) # 10#: tolerate leading zeros (avoid octal interpretation)
case "${FEGIES_MAX_AGE: -1}" in
  s) max_age_secs=$((age_n)) ;;
  m) max_age_secs=$((age_n * 60)) ;;
  h) max_age_secs=$((age_n * 3600)) ;;
  d) max_age_secs=$((age_n * 86400)) ;;
esac

if ! [[ "$FEGIES_KEEP_LEDGER" =~ ^[0-9]+$ ]]; then
  fail "FEGIES_KEEP_LEDGER '$FEGIES_KEEP_LEDGER' is invalid (expected a non-negative integer)"
fi

# --- nothing to do -----------------------------------------------------------

# An empty/missing ledger means we never registered anything (or cleaned it
# already): don't even require credentials or a reachable Forgejo.
if [ ! -s "$FEGIES_LEDGER_FILE" ]; then
  echo "fegies-ci: prune: nothing to do (ledger '$FEGIES_LEDGER_FILE' missing or empty)"
  exit 0
fi

if [ -z "${FEGIES_FORGEJO_URL:-}" ]; then
  fail "FEGIES_FORGEJO_URL is required but unset or empty"
fi

if [ ! -r "$FEGIES_RUNNER_TOKEN_FILE" ]; then
  fail "runner token file '$FEGIES_RUNNER_TOKEN_FILE' is not readable (check FEGIES_RUNNER_TOKEN_FILE / CREDENTIALS_DIRECTORY)"
fi

# Same trim/authorization pattern as lib/fegies-ci-register.sh.
org_token="$(tr -d '[:space:]' < "$FEGIES_RUNNER_TOKEN_FILE")"
if [ -z "$org_token" ]; then
  fail "runner token in '$FEGIES_RUNNER_TOKEN_FILE' is empty after whitespace trimming"
fi

# --- scratch files -----------------------------------------------------------

workdir="$(mktemp -d)"
trap 'rm -rf "$workdir"' EXIT
server_tsv="$workdir/server.tsv" # "<id>\t<name>>" per server-side runner
body_file="$workdir/body"
hdr_file="$workdir/headers"

# --- list server-side runners (paginated) ------------------------------------
#
# Response shape verified against the live Forgejo v15.0.12 swagger
# (https://gitea.fegies.me/swagger.v1.json, `getOrgRunners` / ActionRunner):
#   GET /api/v1/orgs/{org}/actions/runners?page=P&limit=100
#   -> HTTP 200, top-level JSON *array* of ActionRunner
#      {id, uuid, name, description, status, ephemeral, labels, version,
#       owner_id, repo_id} — no registration timestamps.
#   Paginated via `page` (1-based) / `limit` (Gitea-style); the
#   X-Total-Count header carries the total. The bare array is the primary
#   parse; a legacy `{entries: [...]}` / `{data: [...]}` envelope is only a
#   fallback. Auth (`Authorization: token …`) is enforced on listing too.

page=1
page_limit=100
max_pages=1000 # hard cap: fail soft instead of looping forever
while :; do
  if ! http_code="$(curl -sS -D "$hdr_file" -o "$body_file" -w '%{http_code}' \
    -H "Authorization: token $org_token" \
    -H "Accept: application/json" \
    "$FEGIES_FORGEJO_URL/api/v1/orgs/$FEGIES_ORG/actions/runners?page=$page&limit=$page_limit")"; then
    warn_stop "listing runners failed: curl could not reach $FEGIES_FORGEJO_URL (page $page)"
  fi

  if [[ "$http_code" != 2* ]]; then
    warn_stop "listing runners failed (HTTP $http_code) on page $page: $(head -c 500 "$body_file" 2>/dev/null || echo '(no body)')"
  fi

  page_count="$(jq -r '(if type == "array" then . else (.entries // .data // empty) end) | length' "$body_file" 2>/dev/null)" ||
    warn_stop "listing runners failed (HTTP $http_code): unexpected response shape on page $page: $(head -c 500 "$body_file")"

  jq -rc '(if type == "array" then . else (.entries // .data // empty) end)[]
          | select(.id | type == "number")
          | "\(.id)\t\(.name // "")"' \
    "$body_file" >> "$server_tsv" 2>/dev/null ||
    warn_stop "listing runners failed: unexpected response shape on page $page"

  total_count="$(grep -i '^x-total-count:' "$hdr_file" 2>/dev/null | head -n1 | tr -dc '0-9' || true)"

  page=$((page + 1))
  # Stop when the header total is reached, or the current page is short
  # (last page), or a hard page cap trips.
  if [ -n "$total_count" ]; then
    collected="$(wc -l < "$server_tsv")"
    [ "$collected" -ge "$total_count" ] && break
  fi
  [ "$page_count" -ge "$page_limit" ] || break
  if [ "$page" -gt "$max_pages" ]; then
    warn_stop "listing runners aborted: more than $max_pages pages of runners (?): bailing out"
  fi
done

# id -> name lookup for the ledger run
name_of() {
  awk -v id="$1" -F'\t' '$1 == id {print $2; found=1; exit} END {if (!found) exit 1}' "$server_tsv"
}

# --- replay the ledger -------------------------------------------------------

now="$(date +%s)"
new_ledger="$(mktemp "$workdir/ledger.XXXXXX")"

deleted=0
gone=0
failed_del=0
kept=0

while IFS=$' \t' read -r l_id l_epoch l_slot _rest || [ -n "${l_id:-}" ]; do
  [ -n "${l_id:-}" ] || continue

  # Malformed lines are kept verbatim (never lose possibly-good intake lines).
  if [[ ! "$l_id" =~ ^[0-9]+$ ]] || [[ ! "${l_epoch:-}" =~ ^[0-9]+$ ]]; then
    printf '%s\n' "$l_id ${l_epoch:-} ${l_slot:-}" >> "$new_ledger"
    kept=$((kept + 1))
    echo "fegies-ci: prune warning: keeping malformed ledger line: $l_id ${l_epoch:-}" >&2
    continue
  fi

  # Fresh line: nothing to do yet.
  if [ $((now - l_epoch)) -lt "$max_age_secs" ]; then
    printf '%s %s %s\n' "$l_id" "$l_epoch" "$l_slot" >> "$new_ledger"
    kept=$((kept + 1))
    continue
  fi

  if ! server_name="$(name_of "$l_id")"; then
    # Not server-side anymore: Forgejo already released it (job ran, or its
    # own timeout) — just forget the ledger line.
    gone=$((gone + 1))
    continue
  fi

  # Safety belt: only touch runners we actually own by name. A differing name
  # is unexpected; warn and keep the line for a human to look at.
  if [[ "$server_name" != "$FEGIES_NAME_PREFIX"* ]]; then
    echo "fegies-ci: prune warning: runner id=$l_id is named '$server_name', does not match FEGIES_NAME_PREFIX '$FEGIES_NAME_PREFIX' — not deleting" >&2
    printf '%s %s %s\n' "$l_id" "$l_epoch" "$l_slot" >> "$new_ledger"
    kept=$((kept + 1))
    continue
  fi

  # DELETE /orgs/{org}/actions/runners/{id} -> 204 (404 also a success).
  # Same no-`curl -f` + body-capture pattern as the register script.
  if ! del_code="$(curl -sS -o "$body_file" -w '%{http_code}' \
    -X DELETE \
    -H "Authorization: token $org_token" \
    -H "Accept: application/json" \
    "$FEGIES_FORGEJO_URL/api/v1/orgs/$FEGIES_ORG/actions/runners/$l_id")"; then
    echo "fegies-ci: prune warning: DELETE of runner id=$l_id failed (curl error) — keeping ledger line" >&2
    printf '%s %s %s\n' "$l_id" "$l_epoch" "$l_slot" >> "$new_ledger"
    kept=$((kept + 1))
    failed_del=$((failed_del + 1))
    continue
  fi

  if [[ "$del_code" == 2* ]] || [ "$del_code" = "404" ]; then
    if [ "$del_code" = "404" ]; then
      gone=$((gone + 1))
    else
      deleted=$((deleted + 1))
    fi
    continue
  fi

  del_body="$(head -c 500 "$body_file" 2>/dev/null || true)"
  echo "fegies-ci: prune warning: DELETE of runner id=$l_id failed (HTTP $del_code): ${del_body:-(no body)} — keeping ledger line" >&2
  printf '%s %s %s\n' "$l_id" "$l_epoch" "$l_slot" >> "$new_ledger"
  kept=$((kept + 1))
  failed_del=$((failed_del + 1))
done < "$FEGIES_LEDGER_FILE"

# --- rewrite the ledger (atomic rename keeps an old line level on crash) -----

tail -n "$FEGIES_KEEP_LEDGER" "$new_ledger" > "$new_ledger.trim" 2>/dev/null || : > "$new_ledger.trim"
final_lines="$(wc -l < "$new_ledger.trim")"
final_lines="${final_lines//[[:space:]]/}"
mv -f "$new_ledger.trim" "$FEGIES_LEDGER_FILE"

echo "fegies-ci: prune: deleted=$deleted already_gone=$gone delete_failed=$failed_del ledger_lines_kept=$final_lines (max_idle=$FEGIES_MAX_AGE)"
