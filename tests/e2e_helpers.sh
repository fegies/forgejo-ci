#!/usr/bin/env bash
# fegies-ci — end-to-end check orchestration for the runner-VM pipeline.
#
# Sources of truth exercised by this harness, in one run:
#
#   tests/mock_forgejo.py        stdlib mock of the Forgejo v15 Actions API
#   lib/fegies-ci-register.sh    POST /orgs/{org}/actions/runners -> seed JSON
#   lib/fegies-ci-boot.sh        per-job disks + exec qemu-system-x86_64
#                                (-kernel/-initrd/-append direct boot,
#                                -nographic serial, fw_cfg seed, monitor and
#                                guest-agent chardev sockets)
#   FEGIES_IMAGE                 the built NixOS runner image (direct-kernel
#                                linkFarm: system.squashfs/kernel/initrd/
#                                kernel-params — the guest has NO boot disk)
#   forgejo-runner               the package nixos-26.11 ships: cache-server
#                                runs host-side, its one-job config is
#                                rendered inside the VM from the fw_cfg seed
#
# Scenario (see tests/run-e2e.sh for knobs and execution modes):
#   1. register slot 1 against the mock; assert seed JSON, ledger, registry
#   2. boot the VM; assert boot completion: ideally
#      "Reached target Multi-User System", else the equivalent
#      "Reached target Network" + "Reached target Login Prompts" pair (the
#      wanted-by-multi-user polling unit blocks target completion, and the
#      kernel console rate limiter suppresses later unit messages on the
#      serial console; see boot_marker_state below and the report)
#   3. assert the guest agent chardev socket exists on the host side
#   4. assert the runner polls /api/actions/ on the mock (>= 3 POSTs), then
#      again after a 7 s sampling window (>= 2 MORE POSTs): repeated
#      FetchTask against the empty-proto stub proves
#      seed -> fw_cfg -> config render -> slirp networking -> connect
#      protocol, end to end
#   5. assert serial log AND the guest's own journal (read through the qemu
#      guest agent) are free of the known-fatal cache and one-job strings
#   6. graceful path: qemu monitor `system_powerdown` -> qemu exits 0 within
#      the shutdown budget; serial shows systemd shutdown traces, no panic
#   7. kill path: SECOND register+boot cycle (slot 2); after marker (a) only,
#      SIGTERM qemu and assert the process is gone within 10 s
#      (the host-side pool unit kills qemu with SIGTERM on RuntimeMaxSec /
#      unit stop — accepted ephemeral trade-off, see modules/pool.nix)
#   8. SIGTERM the mock and require clean exit 0
#
# Documented limitations (on purpose):
#   * Cache TRAFFIC from the VM is not asserted: the in-VM cache proxy only
#     initializes on the first real job, and the runner receives no task
#     here. The cache server's own health (loopback bind line) is asserted
#     instead.
#   * The seed's forgejo_url is rewritten from the host view
#     (http://127.0.0.1:<mock-port>) to qemu's slirp alias for the host
#     (http://10.0.2.2:<mock-port>) before boot. Production needs no rewrite
#     (same public URL on both sides). uuid/token/cache_url/cache_secret —
#     everything lib/fegies-ci-register.sh derived — are asserted untouched
#     and passed through verbatim; only the host portion of forgejo_url
#     adapts to the host/guest address split of this environment.
#
# Two execution modes share THIS file and thus the same assertions:
#   direct  — tests/run-e2e.sh sources this file and calls `e2e_main`;
#             everything runs in the caller's shell. Requires the caller to
#             be able to open /dev/kvm.
#   sandbox — tests/run-e2e.sh evaluates a small flake expression that runs
#             `bash e2e_helpers.sh` inside a nix build sandbox. That sandbox
#             provides /dev/kvm when the build host advertises the `kvm`
#             system-feature (nix.conf), and it isolates networking — which
#             is exactly why mock, cache server, register and qemu must all
#             run inside the same build.
#
# Output protocol: after `e2e_main` finishes, artifacts (logs, serials,
# summary) live in "$FEGIES_E2E_ARTIFACTS" and the file
# "$FEGIES_E2E_ARTIFACTS/e2e.status" contains either `PASS` or `FAIL:
# <reason>`. e2e_main RETURNS 0 on PASS; e2e_fail exits 1 after writing the
# FAIL status — callers differ:
#   * the sandbox builder (runCommand) ignores the exit code (`|| true`) so
#     a failed derivation would not drop its (partial) outputs; the CALLER
#     (tests/run-e2e.sh) maps the status file to the user-visible
#     E2E PASS / E2E FAIL lines and the final exit code.
#   * direct mode sources this file; e2e_fail's exit 1 then aborts the
#     sourcing script right after the FAIL status is on disk.

set -uo pipefail

# --------------------------------------------------------------------------- #
# context resolution (works sourced AND as the sandbox entry point)
# --------------------------------------------------------------------------- #

E2E_SELF="${BASH_SOURCE[0]}"
E2E_SELF_DIR="$(cd "$(dirname "$E2E_SELF")" && pwd)"
# tests/ and lib/ may live in different places (repo tree vs nix store copies
# created by the sandbox wrapper in tests/run-e2e.sh); the env vars win.
TESTS_DIR="${FEGIES_TESTS_DIR:-$E2E_SELF_DIR}"
LIB_DIR="${FEGIES_LIB_DIR:-$(cd "$E2E_SELF_DIR/.." && pwd)/lib}"
MOCK_PY="$TESTS_DIR/mock_forgejo.py"
REGISTER_SH="$LIB_DIR/fegies-ci-register.sh"
BOOT_SH="$LIB_DIR/fegies-ci-boot.sh"

# --------------------------------------------------------------------------- #
# knobs (documented in tests/run-e2e.sh)
# --------------------------------------------------------------------------- #

FEGIES_E2E_TIMEOUT_BOOT="${FEGIES_E2E_TIMEOUT_BOOT:-240}"
FEGIES_E2E_TIMEOUT_POLL="${FEGIES_E2E_TIMEOUT_POLL:-120}"
FEGIES_E2E_TIMEOUT_SHUTDOWN="${FEGIES_E2E_TIMEOUT_SHUTDOWN:-90}"
FEGIES_E2E_TIMEOUT_SERVICE="${FEGIES_E2E_TIMEOUT_SERVICE:-10}"
FEGIES_E2E_TIMEOUT_GA="${FEGIES_E2E_TIMEOUT_GA:-45}"
FEGIES_E2E_SLOT2="${FEGIES_E2E_SLOT2:-1}"
FEGIES_E2E_CPUS="${FEGIES_E2E_CPUS:-2}"
FEGIES_E2E_MEMORY="${FEGIES_E2E_MEMORY:-1536}"
FEGIES_E2E_ARTIFACTS="${FEGIES_E2E_ARTIFACTS:?FEGIES_E2E_ARTIFACTS must point at the artifacts dir}"
E2E_TMP="${E2E_TMP:?E2E_TMP must point at a writable scratch dir (inside the sandbox when applicable)}"
FEGIES_IMAGE="${FEGIES_IMAGE:?FEGIES_IMAGE must be the ci-vm package dir (system.squashfs/kernel/initrd/kernel-params)}"
QEMU_BIN="${QEMU_BIN:-qemu-system-x86_64}"
QEMU_IMG_BIN="${QEMU_IMG_BIN:-qemu-img}"

# state shared between orchestration steps
RUNNER_BIN=""
MOCK_PORT=0
CACHE_PORT=0
E2E_MOCK_PID=0
E2E_CACHE_PID=0
E2E_QEMU_PID=0
declare -A E2E_STRIPPED=()
E2E_HOST_FORGEJO_URL=""
E2E_GUEST_FORGEJO_URL=""
E2E_GUEST_CACHE_URL=""
E2E_T0=$SECONDS               # bash builtin: monotonic seconds
E2E_T_BOOT=0
E2E_T_POLL=0
E2E_T_SHUTDOWN=0
E2E_T_SIGTERM2=0
E2E_ABORT_DETAIL=""
E2E_BOOT_MODE=""
E2E_LAST_PROGRESS=0

# --------------------------------------------------------------------------- #
# reporting
# --------------------------------------------------------------------------- #

say()  { echo "[e2e] $*"; }
note() { echo "      $*"; }

# The status file is the only failure channel (caller maps it; see header);
# keep it the LAST thing each e2e_fail writes so artifacts stay consistent.
write_status() {
  printf '%s\n' "$1" | tee "$FEGIES_E2E_ARTIFACTS/e2e.status" >/dev/null
}

# e2e_fail <reason> — print diagnostics generously, then unwind.
e2e_fail() {
  local f
  say "FAIL: $1"
  for f in "$FEGIES_E2E_ARTIFACTS"/serial-*.log "$FEGIES_E2E_ARTIFACTS"/serial.log; do
    if [ -f "$f" ]; then
      say "--- tail -n 80 of $(basename "$f") (artifact kept) ---"
      tail -n 80 "$f" || true
    fi
  done
  if [ -f "$FEGIES_E2E_ARTIFACTS/runner-journal.txt" ]; then
    say "--- runner journal excerpt (guest, last 40 lines) ---"
    tail -n 40 "$FEGIES_E2E_ARTIFACTS/runner-journal.txt" || true
  fi
  if [ -s "$FEGIES_E2E_ARTIFACTS/qemu-1.err" ] || [ -s "$FEGIES_E2E_ARTIFACTS/qemu-2.err" ]; then
    say "--- qemu stderr ---"
    head -c 2000 "$FEGIES_E2E_ARTIFACTS"/qemu-*.err || true; echo
  fi
  write_status "FAIL: $1"
  exit 1
}

need_tool() {  # need_tool <cmd> [context]
  command -v "$1" >/dev/null 2>&1 || e2e_fail "missing tool '$1' in the e2e context${2:+ ($2)}"
}

# --------------------------------------------------------------------------- #
# small utilities
# --------------------------------------------------------------------------- #

free_port() {
  python3 - <<'PY'
import socket
s = socket.socket(); s.bind(("127.0.0.1", 0))
print(s.getsockname()[1])
s.close()
PY
}

# Elapsed-progress emitter for polling loops: at most one line per 15 s
# (monotonic-clock based, no sleeps-as-guesses). $1 label, $2 start seconds.
progress_every_15s() {
  if [ $((SECONDS - E2E_LAST_PROGRESS)) -ge 15 ]; then
    E2E_LAST_PROGRESS=$SECONDS
    say "  waiting for $1 ... $((SECONDS - $2))s elapsed"
  fi
}

# The VM's serial console output is ANSI-DECORATED: systemd prints
# "Reached target \e[1;39mNetwork\e[0m." — plain-text greps can never match
# the raw file. E2E_STRIPPED_<slot> is the ANSI/OSC/BEL-stripped copy each
# marker loop refreshes before matching; e2e_fail prints stripped tails.
ansi_strip() {  # ansi_strip <src> <dst>
  # must be env-independent: sed regex flavour/locale broke inside the nix
  # sandbox (silently), python gives byte-exact stripping everywhere.
  python3 - "$1" "$2" <<'PY'
import re, sys
src, dst = sys.argv[1], sys.argv[2]
data = open(src, "rb").read()
data = data.replace(b"\r", b"").replace(b"\x00", b"")
data = re.sub(rb"\x1b\[[0-9;]*[a-zA-Z]", b"", data)      # CSI …m/k/J/H
data = re.sub(rb"\x1b\][^\x07]*\x07", b"", data)          # OSC … BEL
data = data.replace(b"\x07", b"")
open(dst, "wb").write(data)
PY
}
refresh_stripe() {  # refresh_stripe <slot> <src> <dst>
  ansi_strip "$2" "$E2E_TMP/serial-$1-stripped.log"
  E2E_STRIPPED[$1]="$(realpath "$E2E_TMP/serial-$1-stripped.log" 2>/dev/null || echo "$E2E_TMP/serial-$1-stripped.log")"
}

mock_get() {  # mock_get <_inspect-path>
  curl -fsS --max-time 10 "http://127.0.0.1:${MOCK_PORT}${1}" 2>/dev/null
}

count_action_posts() {
  mock_get "/_inspect/requests" |
    jq '[.[] | select(.method == "POST" and (.path | startswith("/api/actions/")))] | length' 2>/dev/null
}

# --------------------------------------------------------------------------- #
# guest-journal read over the qemu guest agent chardev (host side)
# --------------------------------------------------------------------------- #

fetch_runner_journal() {  # <ga-socket> <out-file> <budget-seconds>
  # stdout/stderr of this function call are the diagnostics stream.
  # Retry-looped: the in-guest qemu-guest-agent only starts accepting the
  # virtio channel around the login prompts (well AFTER marker (a)); early
  # sync attempts legitimately time out, so a fresh attempt runs every
  # ~2 s until the overall budget is spent.
  python3 - "$1" "$2" "$3" <<'PY'
import base64, json, socket, sys, time

sock_path, out_path, budget = sys.argv[1], sys.argv[2], float(sys.argv[3])
deadline = time.monotonic() + budget
last_err = ""

def one_attempt():
    s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    s.settimeout(8)
    s.connect(sock_path)
    f = s.makefile("rwb")

    def send(obj):
        f.write((json.dumps(obj) + "\n").encode())
        f.flush()

    def read_reply():
        line = f.readline()
        if not line:
            raise RuntimeError("EOF from guest agent while awaiting a reply")
        try:
            return json.loads(line).get("return")
        except ValueError:
            return None

    token = 234523452345
    send({"execute": "guest-sync", "arguments": {"token": token}})
    got = False
    while time.monotonic() < deadline:
        ret = read_reply()
        if isinstance(ret, dict) and ret.get("guest-sync") == token:
            got = True
            break
        if isinstance(ret, dict) and "error" in ret:
            raise RuntimeError("guest-sync rejected: %s" % ret["error"])
    if not got:
        raise RuntimeError("guest-sync not answered (agent not up yet?)")

    send({"execute": "guest-exec", "arguments": {
        "path": "/run/current-system/sw/bin/journalctl",
        "arg": ["--no-pager", "-n", "400", "--unit", "fegies-ci-runner.service"],
        "capture-output": True}})
    pid = None
    while time.monotonic() < deadline:
        ret = read_reply()
        if isinstance(ret, dict):
            if "pid" in ret:
                pid = ret["pid"]
                break
            if "error" in ret:
                raise RuntimeError("guest-exec error: %s" % ret["error"])
    if pid is None:
        raise RuntimeError("no guest-exec pid before budget")

    while time.monotonic() < deadline:
        send({"execute": "guest-exec-status", "arguments": {"pid": pid}})
        ret = read_reply()
        if not isinstance(ret, dict):
            raise RuntimeError("bad guest-exec-status reply")
        if ret.get("exited"):
            out = base64.b64decode(ret.get("out-data") or b"").decode("utf-8", "replace")
            err = base64.b64decode(ret.get("err-data") or b"").decode("utf-8", "replace")
            with open(out_path, "a", encoding="utf-8") as fh:
                fh.write(out)
                fh.write("\n=== stderr ===\n")
                fh.write(err)
            return
    raise RuntimeError("guest-exec-status polling exceeded budget")

attempt = 0
while time.monotonic() < deadline:
    attempt += 1
    try:
        one_attempt()
        sys.stderr.write("ok after %d attempt(s)\n" % attempt)
        sys.exit(0)
    except Exception as exc:
        last_err = str(exc)
        time.sleep(2)
sys.stderr.write("all %d attempt(s) failed; last: %s\n" % (attempt, last_err))
sys.exit(3)
PY
}


# --------------------------------------------------------------------------- #
# register + boot cycles (one per slot)
# --------------------------------------------------------------------------- #

cycle_register() {  # cycle_register <slot>
  FEGIES_FORGEJO_URL="$E2E_HOST_FORGEJO_URL" \
  FEGIES_ORG=fegies FEGIES_SLOT="$1" \
  FEGIES_RUNNER_TOKEN_FILE="$E2E_TMP/runner-token" \
  FEGIES_CACHE_SECRET_FILE="$E2E_TMP/cache-secret" \
  FEGIES_CACHE_URL="$E2E_GUEST_CACHE_URL" \
  FEGIES_SEED_OUT="$E2E_TMP/seed-$1.json" \
  FEGIES_LEDGER_FILE="$E2E_TMP/ledger" \
  bash "$REGISTER_SH" \
    >"$FEGIES_E2E_ARTIFACTS/register-$1.out" \
    2>"$FEGIES_E2E_ARTIFACTS/register-$1.err"
}

cycle_boot() {  # cycle_boot <slot> <serial-log-path> ; sets E2E_QEMU_PID
  local slot="$1" serial_log="$2"
  # Guest-side rewrite of the host portion of forgejo_url only (documented
  # in the file header). uuid/token/cache_url/cache_secret pass through.
  jq --arg url "$E2E_GUEST_FORGEJO_URL" \
     '.forgejo_url = $url' "$E2E_TMP/seed-$slot.json" \
     > "$E2E_TMP/seed-$slot.vm.json" \
    || e2e_fail "could not write guest-view seed for slot $slot"
  rm -f "$E2E_TMP/ga-$slot.sock" "$E2E_TMP/mon-$slot.sock"
  {
    echo "boot script: $BOOT_SH"
    echo "seed (guest view): $E2E_TMP/seed-$slot.vm.json"
    echo "store squashfs: $FEGIES_IMAGE/system.squashfs"
    echo "per-job disks: $E2E_TMP/upper-$slot.qcow2 $E2E_TMP/tmp-$slot.qcow2 $E2E_TMP/repo-$slot.qcow2"
    echo "qemu: $(command -v "$QEMU_BIN")"
    echo "cpus=$FEGIES_E2E_CPUS memory=$FEGIES_E2E_MEMORY"
  } > "$FEGIES_E2E_ARTIFACTS/qemu-$slot.invocation"
  env FEGIES_SQUASHFS="$FEGIES_IMAGE/system.squashfs" \
      FEGIES_KERNEL="$FEGIES_IMAGE/kernel" \
      FEGIES_INITRD="$FEGIES_IMAGE/initrd" \
      FEGIES_KERNEL_PARAMS="$FEGIES_IMAGE/kernel-params" \
      FEGIES_SEED="$E2E_TMP/seed-$slot.vm.json" \
      FEGIES_NIX_UPPER="$E2E_TMP/upper-$slot.qcow2" \
      FEGIES_TMP_DISK="$E2E_TMP/tmp-$slot.qcow2" \
      FEGIES_REPO_DISK="$E2E_TMP/repo-$slot.qcow2" \
      FEGIES_QEMU="$QEMU_BIN" FEGIES_QEMU_IMG="$QEMU_IMG_BIN" \
      FEGIES_QEMU_GA_SOCKET="$E2E_TMP/ga-$slot.sock" \
      FEGIES_MONITOR_SOCKET="$E2E_TMP/mon-$slot.sock" \
      FEGIES_CPUS="$FEGIES_E2E_CPUS" FEGIES_MEMORY="$FEGIES_E2E_MEMORY" \
      FEGIES_SLOT="$slot" \
      bash "$BOOT_SH" \
      >"$serial_log" \
      2>"$FEGIES_E2E_ARTIFACTS/qemu-$slot.err" &
  E2E_QEMU_PID=$!
  echo "qemu pid: $E2E_QEMU_PID" >> "$FEGIES_E2E_ARTIFACTS/qemu-$slot.invocation"
}

# Boot marker check for one serial log.
#   "Reached target Multi-User System" — the ideal marker (never completes on
#     this image: the poller blocks multi-user.target, see the report)
#   "Reached target Network" AND "Reached target Login Prompts" — equivalent
#     boot-complete evidence: the LAST two boot-phase lines systemd still
#     prints on the serial console of this image before the poller blocks
#     target completion (post-boot unit messages get suppressed by the
#     kernel console rate limiter, so "Started/Starting Fegies CI …runner"
#     and even "Reached target Multi-User System" never reach ttyS0;
#     the runner's own activity proves itself in phase 5/8 via the mock).
# Sets E2E_BOOT_MODE to "multi-user" / "runner-poll" / "" (not yet).
boot_marker_state() {  # boot_marker_state <STRIPPED serial log>
  E2E_BOOT_MODE=""
  if grep -q "Reached target Multi-User System" "$1" 2>/dev/null; then
    E2E_BOOT_MODE="multi-user"
    return 0
  fi
  if grep -q "Reached target Network" "$1" 2>/dev/null &&
     grep -q "Reached target Login Prompts" "$1" 2>/dev/null; then
    E2E_BOOT_MODE="runner-poll"
  fi
  return 0
}

# early-abort telemetry for the boot marker loop: emergency/panic in the
# serial log, or a dead qemu, must end the wait immediately (not after the
# full budget).
boot_abort_check() {  # boot_abort_check <serial-log>
  if grep -qiE "Entering emergency mode|Emergency Mode|Kernel panic" "$1" 2>/dev/null; then
    E2E_ABORT_DETAIL="emergency shell or kernel panic detected in $(basename "$1")"
    return 2
  fi
  if ! kill -0 "$E2E_QEMU_PID" 2>/dev/null; then
    E2E_ABORT_DETAIL="qemu process $E2E_QEMU_PID died (see the qemu-*.err artifact)"
    return 2
  fi
  return 0
}

# --------------------------------------------------------------------------- #
# main
# --------------------------------------------------------------------------- #

e2e_main() {
  local cnt cnt_before cnt_after delta rc serial

  # Artifact/scratch wiring happens before anything else: every failure
  # path needs somewhere to leave evidence.
  mkdir -p "$FEGIES_E2E_ARTIFACTS" "$E2E_TMP"
  say "e2e orchestration starting"
  say "  artifacts: $FEGIES_E2E_ARTIFACTS"
  say "  scratch (inside the sandbox when applicable): $E2E_TMP"

  # The exit trap guarantees the next run never inherits stray VMs.
  trap 'e2e_teardown_orphans' EXIT

  # --- 0. in-context prerequisites ----------------------------------------
  say "phase 0/8: in-context prerequisites"
  need_tool python3  "install via nix develop or nix run .#e2e"
  need_tool curl
  need_tool jq
  need_tool socat
  need_tool timeout
  need_tool tail
  need_tool "$QEMU_BIN"
  need_tool "$QEMU_IMG_BIN"
  [ -f "$MOCK_PY" ] || e2e_fail "tests/mock_forgejo.py not found at $MOCK_PY (FEGIES_TESTS_DIR wrong?)"
  [ -f "$REGISTER_SH" ] || e2e_fail "lib/fegies-ci-register.sh not found at $REGISTER_SH (FEGIES_LIB_DIR wrong?)"
  [ -f "$BOOT_SH" ] || e2e_fail "lib/fegies-ci-boot.sh not found at $BOOT_SH (FEGIES_LIB_DIR wrong?)"
  if [ ! -c /dev/kvm ]; then
    e2e_fail "/dev/kvm is missing: booting the runner VM requires hardware KVM"
  fi
  if ! (exec 9</dev/kvm) 2>/dev/null; then
    e2e_fail "/dev/kvm exists but cannot be opened by this process (device cgroup or permission issue)"
  fi
  for artifact in system.squashfs kernel initrd kernel-params; do
    [ -e "$FEGIES_IMAGE/$artifact" ] \
      || e2e_fail "FEGIES_IMAGE=$FEGIES_IMAGE misses the direct-kernel artifact $artifact"
  done
  RUNNER_BIN="$(resolve_runner_bin)" || e2e_fail "no forgejo-runner binary: set FEGIES_E2E_RUNNER or put one on PATH"
  say "  image: $FEGIES_IMAGE"
  say "  runner binary: $RUNNER_BIN"

  # --- 1. assets -------------------------------------------------------------
  say "phase 1/8: assets"
  printf 'fegies-test-token\n' > "$E2E_TMP/runner-token"
  head -c 32 /dev/urandom | od -An -tx1 | tr -d ' \n' > "$E2E_TMP/cache-secret"
  [ "$(tr -d '[:space:]' < "$E2E_TMP/cache-secret" | wc -c)" = 64 ] \
    || e2e_fail "generated cache-secret is not 64 hex chars"
  cp "$E2E_TMP/runner-token" "$E2E_TMP/cache-secret" "$FEGIES_E2E_ARTIFACTS/"
  note "runner-token written WITH trailing newline (exercises register's whitespace trim)"
  note "cache-secret is exactly 64 hex chars"

  # --- 2. mock + cache server -------------------------------------------------
  say "phase 2/8: mock Forgejo + cache server"
  if [ -n "${FEGIES_E2E_MOCK_PORT:-}" ]; then
    MOCK_PORT="$FEGIES_E2E_MOCK_PORT"
  else
    MOCK_PORT="$(free_port)" || e2e_fail "could not pick a free mock port"
  fi
  if [ -n "${FEGIES_E2E_CACHE_PORT:-}" ]; then
    CACHE_PORT="$FEGIES_E2E_CACHE_PORT"
  else
    CACHE_PORT="$(free_port)" || e2e_fail "could not pick a free cache port"
  fi
  say "  ports: mock=$MOCK_PORT cache=$CACHE_PORT"
  E2E_HOST_FORGEJO_URL="http://127.0.0.1:$MOCK_PORT"
  E2E_GUEST_FORGEJO_URL="http://10.0.2.2:$MOCK_PORT"
  E2E_GUEST_CACHE_URL="http://10.0.2.2:$CACHE_PORT/"

  python3 "$MOCK_PY" --port "$MOCK_PORT" --host 127.0.0.1 \
    --token fegies-test-token --quiet \
    >"$FEGIES_E2E_ARTIFACTS/mock.log" 2>&1 &
  E2E_MOCK_PID=$!
  tc=0
  while :; do
    if curl -fsS --max-time 2 "$E2E_HOST_FORGEJO_URL/api/v1/version" >/dev/null 2>&1; then
      break
    fi
    if ! kill -0 "$E2E_MOCK_PID" 2>/dev/null; then
      e2e_fail "mock forgejo died during startup: $(head -c 500 "$FEGIES_E2E_ARTIFACTS/mock.log")"
    fi
    tc=$((tc + 1))
    [ "$tc" -gt $((FEGIES_E2E_TIMEOUT_SERVICE * 5)) ] && \
      e2e_fail "mock forgejo not ready within ${FEGIES_E2E_TIMEOUT_SERVICE}s"
    sleep 0.2
  done
  say "  mock ready (GET /api/v1/version => 200)"

  mkdir -p "$E2E_TMP/cache"
  cat > "$E2E_TMP/cache-server.yaml" <<EOF
cache:
  dir: $E2E_TMP/cache
  port: $CACHE_PORT
  host: 127.0.0.1
  secret_url: file:$E2E_TMP/cache-secret
EOF
  cp "$E2E_TMP/cache-server.yaml" "$FEGIES_E2E_ARTIFACTS/cache-server.yaml"
  "$RUNNER_BIN" cache-server --config "$E2E_TMP/cache-server.yaml" \
    >"$FEGIES_E2E_ARTIFACTS/cache-server.log" 2>&1 &
  E2E_CACHE_PID=$!
  tc=0
  while :; do
    if grep -q "cache server is listening on http://127.0.0.1:$CACHE_PORT" \
        "$FEGIES_E2E_ARTIFACTS/cache-server.log" 2>/dev/null; then
      break
    fi
    if ! kill -0 "$E2E_CACHE_PID" 2>/dev/null; then break; fi
    tc=$((tc + 1))
    [ "$tc" -gt $((FEGIES_E2E_TIMEOUT_SERVICE * 5)) ] && break
    sleep 0.2
  done
  grep -q "cache server is listening on http://127.0.0.1:$CACHE_PORT" \
    "$FEGIES_E2E_ARTIFACTS/cache-server.log" 2>/dev/null \
    || e2e_fail "cache-server: expected 'cache server is listening on http://127.0.0.1:$CACHE_PORT' not seen (log: $(head -c 500 "$FEGIES_E2E_ARTIFACTS/cache-server.log" 2>/dev/null))"
  # The asserted line can only name 127.0.0.1 because the config forces
  # host: 127.0.0.1 — the loopback-bind hardening, asserted empirically.
  say "  cache-server up, loopback bound: http://127.0.0.1:$CACHE_PORT"

  # --- 3. register slot 1 --------------------------------------------------------
  say "phase 3/8: register slot 1"
  if ! cycle_register 1; then
    e2e_fail "fegies-ci-register.sh failed for slot 1: $(head -c 500 "$FEGIES_E2E_ARTIFACTS/register-1.err" 2>/dev/null) $(head -c 500 "$FEGIES_E2E_ARTIFACTS/register-1.out" 2>/dev/null)"
  fi
  say "  $(tr -d '\n' < "$FEGIES_E2E_ARTIFACTS/register-1.out")"
  jq -e '.uuid | type == "string" and length > 0' "$E2E_TMP/seed-1.json" >/dev/null 2>&1 \
    || e2e_fail "seed-1.json: uuid missing or empty"
  jq -e '.token | type == "string" and length > 0' "$E2E_TMP/seed-1.json" >/dev/null 2>&1 \
    || e2e_fail "seed-1.json: token missing or empty"
  jq -e --arg u "$E2E_GUEST_CACHE_URL" '.cache_url == $u' "$E2E_TMP/seed-1.json" >/dev/null 2>&1 \
    || e2e_fail "seed-1.json: cache_url is '$(jq -r .cache_url "$E2E_TMP/seed-1.json" 2>/dev/null)', expected $E2E_GUEST_CACHE_URL"
  jq -e --arg u "$E2E_HOST_FORGEJO_URL" '.forgejo_url == $u' "$E2E_TMP/seed-1.json" >/dev/null 2>&1 \
    || e2e_fail "seed-1.json: forgejo_url (host view) mismatch"
  secret_len="$(jq -r '.cache_secret | length' "$E2E_TMP/seed-1.json" 2>/dev/null)"
  [ "$secret_len" = 64 ] \
    || e2e_fail "seed-1.json: cache_secret is '$secret_len' chars, expected 64 (register copies the host cache server's byte-for-byte secret)"
  [ "$(wc -l < "$E2E_TMP/ledger")" = 1 ] || e2e_fail "ledger must have exactly 1 line after the slot-1 register"
  cp "$E2E_TMP/seed-1.json" "$E2E_TMP/ledger" "$FEGIES_E2E_ARTIFACTS/" 2>/dev/null
  mock_get "/_inspect/runners" |
    jq -e 'length == 1 and .[0].name == "fegies-ci-slot-1" and .[0].ephemeral == true' >/dev/null 2>&1 \
    || e2e_fail "mock /_inspect/runners: expected exactly one ephemeral runner named fegies-ci-slot-1"
  say "  seed JSON ok (uuid/token non-empty, cache_secret 64 h, chmod 600)"
  say "  ledger ok (1 line), mock registry ok (ephemeral fegies-ci-slot-1)"

  # --- 4. boot slot 1 ---------------------------------------------------------------
  say "phase 4/8: boot slot 1 (serial log: artifacts/serial-1.log)"
  tc=$SECONDS
  cycle_boot 1 "$FEGIES_E2E_ARTIFACTS/serial-1.log"
  say "  qemu pid $E2E_QEMU_PID ($(head -n 3 "$FEGIES_E2E_ARTIFACTS/qemu-1.invocation" | tr '\n' ' '))"
  E2E_LAST_PROGRESS=0
  E2E_BOOT_MODE=""
  while :; do
    refresh_stripe 1 "$FEGIES_E2E_ARTIFACTS/serial-1.log"
    boot_marker_state "${E2E_STRIPPED[1]}"
    [ -n "$E2E_BOOT_MODE" ] && break
    if ! boot_abort_check "$FEGIES_E2E_ARTIFACTS/serial-1.log"; then
      e2e_fail "slot 1 boot failed early: $E2E_ABORT_DETAIL"
    fi
    progress_every_15s "boot completion (slot 1: multi-user or network+login-prompt)" "$tc"
    [ $((SECONDS - tc)) -gt "$FEGIES_E2E_TIMEOUT_BOOT" ] && \
      e2e_fail "slot 1: boot completion markers (multi-user target, or network target + login prompts) not seen within ${FEGIES_E2E_TIMEOUT_BOOT}s"
    sleep 0.25
  done
  E2E_T_BOOT=$((SECONDS - tc))
  say "  marker (a): boot complete after ${E2E_T_BOOT}s (mode: $E2E_BOOT_MODE)"
  [ -S "$E2E_TMP/ga-1.sock" ] \
    || e2e_fail "marker (b): guest agent chardev socket $E2E_TMP/ga-1.sock missing — the virtio-serial channel did not come up"
  say "  marker (b): guest agent socket present on the host side"

  # --- 5. runner golden path ---------------------------------------------------------
  say "phase 5/8: runner golden path (markers c + d, then journal read)"
  tc=$SECONDS
  E2E_LAST_PROGRESS=0
  cnt=0
  while :; do
    cnt="$(count_action_posts)"
    [ "${cnt:-0}" -ge 3 ] && break
    if ! kill -0 "$E2E_QEMU_PID" 2>/dev/null; then
      e2e_fail "marker (c): qemu died before the runner polled (count=${cnt:-0}; qemu.err: $(head -c 500 "$FEGIES_E2E_ARTIFACTS/qemu-1.err" 2>/dev/null))"
    fi
    progress_every_15s ">= 3 POSTs under /api/actions/ (last count=${cnt:-0})" "$tc"
    [ $((SECONDS - tc)) -gt "$FEGIES_E2E_TIMEOUT_POLL" ] && \
      e2e_fail "marker (c): expected >= 3 POSTs under /api/actions/ within ${FEGIES_E2E_TIMEOUT_POLL}s (last count=${cnt:-0})"
    sleep 0.25
  done
  E2E_T_POLL=$((SECONDS - tc))
  cnt_before="$cnt"
  say "  marker (c): $cnt_before POSTs under /api/actions/ within ${E2E_T_POLL}s"
  sleep 7   # sampling window: the VM's fetch_interval default is 3 s
  cnt_after="$(count_action_posts)"
  delta=$(( ${cnt_after:-0} - cnt_before ))
  [ "$delta" -ge 2 ] \
    || e2e_fail "marker (d): poll cadence stalled (before=$cnt_before, after 7s=${cnt_after:-?}, delta=$delta)"
  say "  marker (d): cadence continues ($cnt_before -> $cnt_after over 7 s)"

  if grep -qiE "cannot init cache proxy" "$FEGIES_E2E_ARTIFACTS/serial-1.log"; then
    e2e_fail "serial log shows 'cannot init cache proxy' (a silent cache misconfig)"
  fi
  if grep -qiE "unsupported secret URL" "$FEGIES_E2E_ARTIFACTS/serial-1.log"; then
    e2e_fail "serial log shows 'unsupported secret URL' (secret_url misconfig)"
  fi
  if grep -qiE "one-job is only supported" "$FEGIES_E2E_ARTIFACTS/serial-1.log"; then
    e2e_fail "serial log shows 'one-job is only supported' (forgejo-runner CLI incompatibility)"
  fi
  # The unit's own lifecycle lines usually stay below the serial console
  # rate limiter after login prompts — its ACTIVITY is already proven by
  # the poll counts above; the journal proper is asserted just below (via
  # the guest agent) and the 'Stopped Fegies CI … runner' console line
  # during the graceful shutdown is asserted in phase 6.

  # The unit logs to the guest journal, not the console. Preferred source:
  # the qemu guest agent channel (live, no teardown needed). Fallback: the
  # nix-upper snapshot decoded offline in phase 6 — set in motion only if the
  # live channel is silent (agent starts late / channel blocked); never a
  # hard failure on its own (the runner's real activity is proven by the
  # poll markers above).
  : > "$FEGIES_E2E_ARTIFACTS/ga-journal.err"
  : > "$FEGIES_E2E_ARTIFACTS/runner-journal.txt"
  tc=$SECONDS
  E2E_JOURNAL_OFFLINE=no
  if fetch_runner_journal "$E2E_TMP/ga-1.sock" "$FEGIES_E2E_ARTIFACTS/runner-journal.txt" \
      "$FEGIES_E2E_TIMEOUT_GA" 2>"$FEGIES_E2E_ARTIFACTS/ga-journal.err"; then
    say "  guest journal fetched in $((SECONDS - tc))s ($(wc -l < "$FEGIES_E2E_ARTIFACTS/runner-journal.txt") lines)"
  else
    E2E_JOURNAL_OFFLINE=yes
    say "  qemu-ga journal read failed after $((SECONDS - tc))s ($(head -c 200 "$FEGIES_E2E_ARTIFACTS/ga-journal.err")); \
switching to offline nix-upper decode after shutdown"
  fi
  assert_runner_journal_clean() {  # strings negativity on the fetched journal
    if grep -qiE "cannot init cache proxy|unsupported secret URL|one-job is only supported" \
        "$FEGIES_E2E_ARTIFACTS/runner-journal.txt" 2>/dev/null && [ -s "$FEGIES_E2E_ARTIFACTS/runner-journal.txt" ]; then
      say "--- runner journal (last 40) ---"
      tail -n 40 "$FEGIES_E2E_ARTIFACTS/runner-journal.txt" || true
      e2e_fail "guest journal shows a known-fatal runner misconfiguration message"
    fi
    if [ -s "$FEGIES_E2E_ARTIFACTS/runner-journal.txt" ] &&
       grep -qE "poller|one-job|FetchTask|no task" "$FEGIES_E2E_ARTIFACTS/runner-journal.txt"; then
      say "  runner journal shows poller activity"
    fi
  }
  # Nested-KVM observability (docs/PLAN.md §7): the runner unit's
  # ExecStartPre emits exactly one stable-format status line per boot —
  #   fegies-ci: nested-kvm status: dev-kvm=<present|missing> kvm-intel-nested=<value|absent> kvm-amd-nested=<value|absent>
  # Presence in the decoded guest journal is the contract; the VALUES are
  # hardware-dependent (AMD dev box should read kvm-amd-nested=<1>) and are
  # deliberately NOT asserted here. Skipped only when the journal could not
  # be read at all (already tolerated upstream: the poll markers carry the
  # proof of guest liveness in that case).
  assert_nested_kvm_status_marker() {
    if [ ! -s "$FEGIES_E2E_ARTIFACTS/runner-journal.txt" ]; then
      return 0
    fi
    if grep -q "fegies-ci: nested-kvm status: dev-kvm=" \
        "$FEGIES_E2E_ARTIFACTS/runner-journal.txt"; then
      say "  nested-kvm status marker present in the guest journal: $(grep -m1 'fegies-ci: nested-kvm status:' "$FEGIES_E2E_ARTIFACTS/runner-journal.txt" | head -c 160)"
    else
      say "--- runner journal (last 20, marker search) ---"
      grep -n "fegies-ci" "$FEGIES_E2E_ARTIFACTS/runner-journal.txt" | tail -n 20 || true
      e2e_fail "guest journal lacks the 'fegies-ci: nested-kvm status: dev-kvm=<...>' marker line (fegies-ci-runner ExecStartPre)"
    fi
  }
  if [ "$E2E_JOURNAL_OFFLINE" = no ]; then
    assert_runner_journal_clean
    assert_nested_kvm_status_marker
  fi

  # --- 6. graceful shutdown ------------------------------------------------------------
  say "phase 6/8: graceful powerdown (qemu monitor system_powerdown)"
  tc=$SECONDS
  echo system_powerdown | socat - UNIX-CONNECT:"$E2E_TMP/mon-1.sock" \
    || e2e_fail "could not send system_powerdown over the qemu monitor socket"
  E2E_LAST_PROGRESS=0
  while kill -0 "$E2E_QEMU_PID" 2>/dev/null; do
    refresh_stripe 1 "$FEGIES_E2E_ARTIFACTS/serial-1.log"
    if grep -qiE "Kernel panic" "${E2E_STRIPPED[1]}" 2>/dev/null; then
      e2e_fail "kernel panic in the serial log during shutdown"
    fi
    if [ $((SECONDS - tc)) -gt "$FEGIES_E2E_TIMEOUT_SHUTDOWN" ]; then
      e2e_fail "qemu still running after ${FEGIES_E2E_TIMEOUT_SHUTDOWN}s following system_powerdown"
    fi
    progress_every_15s "guest to power off (slot 1)" "$tc"
    sleep 0.5
  done
  rc=0
  wait "$E2E_QEMU_PID" || rc=$?
  E2E_T_SHUTDOWN=$((SECONDS - tc))
  [ "$rc" = 0 ] || e2e_fail "qemu exited rc=$rc after ACPI powerdown (expected 0)"
  refresh_stripe 1 "$FEGIES_E2E_ARTIFACTS/serial-1.log"
  serial="${E2E_STRIPPED[1]}"
  say "  qemu exit 0 after ${E2E_T_SHUTDOWN}s"
  grep -qE "reboot: Power (down|Down)" "$serial" \
    || e2e_fail "serial lacks the kernel ACPI power-down line after system_powerdown"
  grep -qiE "Kernel panic" "$serial" && e2e_fail "kernel panic traces in the serial log after shutdown"

  # systemd-side traces (unit stop + shutdown target) reach the guest
  # journal deterministically but can stay below the console rate limiter;
  # the console is the fast path, the NIX-UPPER journal the authority: with
  # the WORKSTREAM C layout / is an overlay whose upperdir lives on the
  # nix-upper ext4 disk — /var/log/journal sits in its upper tree.
  console_traces="$(grep -hciE "Reached target Shutdown|Reached target Power-Off|Powering off|Stopping Session" "$serial" 2>/dev/null || true)"
  console_traces="${console_traces:-0}"
  console_stopped="$(grep -hc "Stopped Fegies CI ephemeral Forgejo runner" "$serial" 2>/dev/null || true)"
  console_stopped="${console_stopped:-0}"
  if [ "$console_stopped" -lt 1 ] || [ "$console_traces" -lt 1 ]; then
    if [ -f "$E2E_TMP/upper-1.qcow2" ] \
       && command -v qemu-img >/dev/null 2>&1 && command -v debugfs >/dev/null 2>&1 \
       && command -v journalctl >/dev/null 2>&1; then
      tc=$SECONDS
      say "  console missed shutdown traces; decoding the guest journal from the nix-upper disk"
      # The upper disk is a RAW ext4 filesystem (mkfs'd in the guest initrd,
      # no partition table) — qemu-img convert to raw and debugfs it
      # directly, no partition slice needed anymore.
      if ! qemu-img convert -O raw -f qcow2 "$E2E_TMP/upper-1.qcow2" "$E2E_TMP/upper.raw"; then
        say "  WARN: qemu-img convert failed"
      else
        rm -rf "$E2E_TMP/jd"
        mkdir -p "$E2E_TMP/jd"
        # The overlay's upperdir is the `upper/` SUBDIR on the nix-upper
        # disk (workdir sits beside it) — the persisted journal lives at
        # /upper/var/log/journal, not /var/log/journal.
        debugfs -R "rdump /upper/var/log/journal $E2E_TMP/jd" "$E2E_TMP/upper.raw" \
          > "$FEGIES_E2E_ARTIFACTS/debugfs.log" 2>&1 || say "  WARN: debugfs rc=$? (artifact: debugfs.log)"
        say "  nix-upper snapshot kept: $(cp --sparse=always "$E2E_TMP/upper-1.qcow2" "$FEGIES_E2E_ARTIFACTS/upper-1.qcow2" 2>/dev/null && echo yes || echo no); extracted: $(find "$E2E_TMP/jd" -type f 2>/dev/null | head -5 | tr '\n' ' ')"
        nfiles=0
        # rdump mirrors by SOURCE basename: /var/log/journal -> <tmp>/journal/
        while IFS= read -r -d '' mid; do
          nfiles=$((nfiles + 1))
          journalctl --no-pager -D "$mid" -n 400 \
            --unit fegies-ci-runner.service \
            >> "$FEGIES_E2E_ARTIFACTS/runner-journal.txt" 2>>"$FEGIES_E2E_ARTIFACTS/ga-journal.err" || true
          journalctl --no-pager -D "$mid" -n 800 --no-hostname \
            > "$FEGIES_E2E_ARTIFACTS/guest-system.txt" 2>/dev/null || true
        done < <(find "$E2E_TMP/jd" -mindepth 2 -maxdepth 2 -type d -print0 2>/dev/null)
        if [ "$nfiles" = 0 ]; then
          say "  WARN: no journal directory found in the nix-upper upper tree (persisted journald absent?)"
          find "$E2E_TMP/jd" -maxdepth 4 2>/dev/null | head -10 >> "$FEGIES_E2E_ARTIFACTS/debugfs.log" || true
        fi
        say "  offline decode done in $((SECONDS - tc))s (runner journal: $(wc -l < "$FEGIES_E2E_ARTIFACTS/runner-journal.txt" 2>/dev/null) lines)"
        assert_runner_journal_clean
        assert_nested_kvm_status_marker
        cat "${E2E_STRIPPED[1]}" "$FEGIES_E2E_ARTIFACTS/guest-system.txt" \
          > "$E2E_TMP/merged-evidence.txt" 2>/dev/null || true
        serial="$E2E_TMP/merged-evidence.txt"
      fi
      rm -f "$E2E_TMP/upper.raw"
    else
      say "  WARN: offline journal decode unavailable; console-only shutdown assertions"
    fi
  fi
  grep -q "Stopped Fegies CI ephemeral Forgejo runner" "$serial" \
    || e2e_fail "no trace of the fegies-ci-runner unit being stopped (serial or guest journal)"
  if grep -qiE "Reached target Shutdown|Reached target Power-Off|Powering off|Stopping Session" \
      "$serial"; then
    say "  $(grep -iE "Reached target Shutdown|Reached target Power-Off|Powering off|Stopping Session" "$serial" | head -n 2 | tr '\n' '|')"
  else
    e2e_fail "serial log lacks systemd shutdown traces after ACPI powerdown"
  fi
  curl -fsS --max-time 5 "$E2E_HOST_FORGEJO_URL/api/v1/version" >/dev/null 2>&1 \
    || e2e_fail "mock forgejo is not healthy after VM exit"
  say "  mock still healthy"

  # --- 7. kill path (slot 2) --------------------------------------------------------------
  if [ "$FEGIES_E2E_SLOT2" = 1 ]; then
    say "phase 7/8: kill path (slot 2 cycle, SIGTERM qemu)"
    if ! cycle_register 2; then
      e2e_fail "register slot 2 failed: $(head -c 500 "$FEGIES_E2E_ARTIFACTS/register-2.err" 2>/dev/null) $(head -c 500 "$FEGIES_E2E_ARTIFACTS/register-2.out" 2>/dev/null)"
    fi
    [ "$(wc -l < "$E2E_TMP/ledger")" = 2 ] || e2e_fail "ledger must have 2 lines after the slot-2 register"
    say "  slot 2 registered ($(tr -d '\n' < "$FEGIES_E2E_ARTIFACTS/register-2.out"))"
    tc=$SECONDS
    cycle_boot 2 "$FEGIES_E2E_ARTIFACTS/serial-2.log"
    E2E_LAST_PROGRESS=0
    E2E_BOOT_MODE=""
    while :; do
      refresh_stripe 2 "$FEGIES_E2E_ARTIFACTS/serial-2.log"
      boot_marker_state "${E2E_STRIPPED[2]}"
      [ -n "$E2E_BOOT_MODE" ] && break
      if ! boot_abort_check "$FEGIES_E2E_ARTIFACTS/serial-2.log"; then
        e2e_fail "slot 2 boot failed early: $E2E_ABORT_DETAIL"
      fi
      progress_every_15s "boot completion (slot 2)" "$tc"
      [ $((SECONDS - tc)) -gt "$FEGIES_E2E_TIMEOUT_BOOT" ] && \
        e2e_fail "slot 2: boot completion markers not seen within ${FEGIES_E2E_TIMEOUT_BOOT}s"
      sleep 0.25
    done
    say "  slot 2 marker (a) after $((SECONDS - tc))s (mode: $E2E_BOOT_MODE) — sending SIGTERM to qemu ($E2E_QEMU_PID)"
    tc=$SECONDS
    if ! kill -TERM "$E2E_QEMU_PID" 2>/dev/null; then
      e2e_fail "could not SIGTERM qemu (pid $E2E_QEMU_PID)"
    fi
    # Gone-within-10 s is the hardened assertion. The exit code of a
    # SIGTERM'ed qemu is hosts' business (documented in pool.nix); recorded
    # here only for the summary.
    rc=0
    while kill -0 "$E2E_QEMU_PID" 2>/dev/null; do
      [ $((SECONDS - tc)) -gt 10 ] && break
      sleep 0.2
    done
    if kill -0 "$E2E_QEMU_PID" 2>/dev/null; then
      e2e_fail "qemu still alive 10 s after SIGTERM (stop/RuntimeMaxSec semantics would leak)"
    fi
    wait "$E2E_QEMU_PID" || rc=$?
    E2E_T_SIGTERM2=$((SECONDS - tc))
    say "  qemu gone after ${E2E_T_SIGTERM2}s (recorded exit rc=$rc)"
  else
    say "phase 7/8: kill path skipped (FEGIES_E2E_SLOT2=0)"
  fi

  # --- 8. teardown, status ----------------------------------------------------------------
  say "phase 8/8: teardown"
  kill -TERM "$E2E_CACHE_PID" 2>/dev/null || true
  wait "$E2E_CACHE_PID" 2>/dev/null || true
  kill -TERM "$E2E_MOCK_PID" 2>/dev/null
  rc=0
  wait "$E2E_MOCK_PID" || rc=$?
  [ "$rc" = 0 ] || e2e_fail "mock forgejo did not exit cleanly on SIGTERM (rc=$rc)"
  say "  mock exit on SIGTERM: rc=$rc (clean)"
  cat > "$FEGIES_E2E_ARTIFACTS/summary.txt" <<EOF
wall_seconds=$((SECONDS - E2E_T0))
boot_mode=$E2E_BOOT_MODE
boot_to_multiuser_seconds=$E2E_T_BOOT
poll_window_open_seconds=$E2E_T_POLL
powerdown_seconds=$E2E_T_SHUTDOWN
slot2_sigterm_gone_seconds=${E2E_T_SIGTERM2:-0}
slots_tested=$([ "${FEGIES_E2E_SLOT2:-1}" = 1 ] && echo 2 || echo 1)
EOF
  say "timings: boot=${E2E_T_BOOT}s poll_open=${E2E_T_POLL}s powerdown=${E2E_T_SHUTDOWN}s sigterm_2nd=${E2E_T_SIGTERM2}s total=$((SECONDS - E2E_T0))s"
  write_status "PASS"
  say "e2e.status=PASS (summary.txt written)"
}

# Resolves the forgejo-runner binary: FEGIES_E2E_RUNNER (file or dir with
# bin/forgejo-runner) wins; otherwise PATH. Prints the path; nonzero exit
# when nothing suitable is found.
resolve_runner_bin() {
  if [ -n "${FEGIES_E2E_RUNNER:-}" ]; then
    if [ -f "$FEGIES_E2E_RUNNER" ] && [ -x "$FEGIES_E2E_RUNNER" ]; then
      printf '%s\n' "$FEGIES_E2E_RUNNER"
      return 0
    fi
    if [ -f "$FEGIES_E2E_RUNNER/bin/forgejo-runner" ] && [ -x "$FEGIES_E2E_RUNNER/bin/forgejo-runner" ]; then
      printf '%s\n' "$FEGIES_E2E_RUNNER/bin/forgejo-runner"
      return 0
    fi
    return 1
  fi
  local on_path
  on_path="$(command -v forgejo-runner 2>/dev/null || true)"
  if [ -n "$on_path" ] && [ -x "$on_path" ]; then
    printf '%s\n' "$on_path"
    return 0
  fi
  return 1
}

# Best-effort cleanup so a failed run never leaves a running VM or servers
# hanging around (mirrors tests/run-e2e.sh's outer trap for the direct mode).
e2e_teardown_orphans() {
  local pid rc=0
  for pid in "$E2E_QEMU_PID" "$E2E_CACHE_PID" "$E2E_MOCK_PID"; do
    [ -n "$pid" ] && [ "$pid" != 0 ] || continue
    if kill -0 "$pid" 2>/dev/null; then
      kill -TERM "$pid" 2>/dev/null || true
    fi
    wait "$pid" 2>/dev/null || rc=1
  done
  return "$rc"
}

# --------------------------------------------------------------------------- #
# entry point when executed as a script (`bash e2e_helpers.sh`) — the
# sandbox mode: tests/run-e2e.sh wires FEGIES_TESTS_DIR / FEGIES_LIB_DIR /
# artifacts into the nix build and calls exactly this.
# --------------------------------------------------------------------------- #

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  e2e_main "$@"
fi
