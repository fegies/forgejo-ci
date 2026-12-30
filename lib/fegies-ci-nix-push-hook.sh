#!/usr/bin/env bash
# fegies-ci — nix post-build-hook that pushes build outputs to the repo's
# attic cache (WORKSTREAM B).
#
# Pointed at via `post-build-hook = /run/fegies-ci/nix-push-hook.sh` inside
# the runner unit's NIX_CONF_DIR (/run/fegies-ci/nix-conf/nix.conf, rendered
# at boot by modules/vm-image.nix). The file at that path is a WRAPPER the
# boot script renders from the seed (attic URL/token baked in + `exec` of
# this env-parametrized script) — this file is only ever the logic, so
# tests can drive the exact contract via env:
#
# Env contract (all rendered by the guest boot script, optional unless marked):
#   FEGIES_ATTIC_CACHE     required — attic cache name (== repo name)
#   FEGIES_ATTIC_SERVER_URL  required — attic base URL as seen from the VM
#                          (e.g. "http://10.0.2.2:4130"; the hook derives the
#                          server base for the attic client config from it)
#   FEGIES_ATTIC_TOKEN     required — attic JWT minted at slot start
#   OUT_PATHS              set by nix for post-build-hook: space-separated
#                          store output paths of the just-finished derivation
#   DRV_NAME               set by nix: informational only (journald context)
#
# Semantics (this script ALWAYS exits 0 — a push must never fail a build):
#   1. no attic env / no OUT_PATHS        → silently nothing to do
#   2. GITHUB_EVENT_NAME == pull_request  → skip (no push), exit 0
#      (Forgejo mirrors the GITHUB_* variable set; fork PRs must not write
#      into the base repo's cache. DEPTH-OF-DEFENSE ONLY: a malicious job
#      runs as root in the VM and can unset the variable or push by hand —
#      no in-VM guard is authoritative. The real blast-radius control is the
#      repo-PINNED, pattern-scoped attic token: it only ever allows push to
#      the triggering repo's own cache.)
#   3. otherwise: `attic push --no-closure <cache> <paths>` via xargs, under
#      `timeout 300` so a wedged push can never hang the build; failures are
#      logged to stderr and swallowed.
#
# Auth: the attic CLI has no per-invocation token flag; the hook renders a
# throwaway attic client config (endpoint + token) in a private temp dir and
# points XDG_CONFIG_HOME at it for the push only.

set -uo pipefail

# 1. nothing configured to push to / nothing pushed → no-op.
if [ -z "${FEGIES_ATTIC_CACHE:-}" ] || [ -z "${FEGIES_ATTIC_SERVER_URL:-}" ] ||
  [ -z "${FEGIES_ATTIC_TOKEN:-}" ] || [ -z "${OUT_PATHS:-}" ]; then
  exit 0
fi

# 2. PR guard: fork/PR builds must not write the base repo's cache.
event="${GITHUB_EVENT_NAME:-${FORGEJO_EVENT_NAME:-}}"
if [ "$event" = "pull_request" ]; then
  echo "fegies-ci: nix-push-hook: $event event — skipping attic push for '${DRV_NAME:-?}'" >&2
  exit 0
fi

# 3. push under timeout, never failing the build.
if ! attic_bin="$(command -v attic 2>/dev/null)"; then
  echo "fegies-ci: nix-push-hook: warning: attic not on PATH — skipping push of $OUT_PATHS" >&2
  exit 0
fi

# Throwaway client config (contains the token!): world-invisible perms via
# mktemp's 700 dir, and removed with the shell.
attic_cfg="$(mktemp -d /tmp/fegies-push-XXXXXX)"
trap 'rm -rf "$attic_cfg"' EXIT
mkdir -p "$attic_cfg/attic"
server_url="${FEGIES_ATTIC_SERVER_URL%/}"
# TOML basic-string quoting: escape backslash + double quote so no seed
# value (server URL, token) can break out of the string or inject TOML.
toml_quote() {
  local v="$1" c i
  if [[ "$v" == *$'\n'* || "$v" == *$'\r'* ]]; then
    return 1
  fi
  # " and \ are the only characters that need escaping in a TOML basic
  # string: emit one extra backslash before each of them (single pass, so
  # the freshly inserted backslashes are not escaped again).
  c=""
  for ((i = 0; i < ${#v}; i++)); do
    case "${v:i:1}" in
      ['"'\\]) c+="\\${v:i:1}" ;;
      *) c+="${v:i:1}" ;;
    esac
  done
  printf '"%s"' "$c"
}
{
  printf 'default-server = "fleet"\n'
  printf '[servers.fleet]\n'
  if endpoint_q="$(toml_quote "$server_url/")" &&
     token_q="$(toml_quote "$FEGIES_ATTIC_TOKEN")"; then
    printf 'endpoint = %s\n' "$endpoint_q"
    printf 'token = %s\n' "$token_q"
  else
    echo "fegies-ci: nix-push-hook: warning: attic env carries a newline — skipping push of $OUT_PATHS" >&2
    exit 0
  fi
} > "$attic_cfg/attic/config.toml"

echo "fegies-ci: nix-push-hook: pushing $OUT_PATHS to attic cache '$FEGIES_ATTIC_CACHE'" >&2
# `timeout` bounds the whole push so a wedged atticd upload can neither hang
# the build nor hold the slot for its remaining residency; `xargs` fans the
# OUT_PATHS (space separated) into a single `attic push` invocation.
export XDG_CONFIG_HOME="$attic_cfg"
if ! printf '%s\n' "$OUT_PATHS" |
    timeout 300 xargs "$attic_bin" push --no-closure "$FEGIES_ATTIC_CACHE"; then
  echo "fegies-ci: nix-push-hook: warning: attic push failed — NOT failing the build; check the host atticd" >&2
fi

# The build must never depend on the side effect above.
exit 0
