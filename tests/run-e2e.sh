#!/usr/bin/env bash
# fegies-ci — end-to-end check harness entry point.
#
#   bash tests/run-e2e.sh
#
# Verifies the whole per-job pipeline of this repo under KVM in one
# self-contained, non-interactive run:
#
#   mock Forgejo (tests/mock_forgejo.py: runners + jobs list + org repos)
#     -> dispatch leg: waiting job row (handle, repo_id, runs_on) + repo map
#        row asserted on the mock; per-run job dir + job.json materialised
#     -> fegies-ci-run <repo>.<handle>  (Rust launcher, packages.fegies-ci-dispatch;
#        replaces the deleted lib/fegies-ci-register.sh + fegies-ci-boot.sh)
#        registers the ephemeral org runner fegies-ci-<repo>-<handle>, writes
#        seed.json (incl. handle, 0600), creates + mkfs.ext4-formats the raw
#        sparse disks on the host, execs qemu
#           -> NixOS ci-vm boots from the seed -> forgejo-runner one-job
#              --handle <h> --wait polls /api/actions/ on the mock
#              -> ACPI powerdown via <jobdir>/monitor.sock   (graceful path)
#              -> SIGTERM straight to qemu                    (kill path, job dir 2)
#   plus forgejo-runner cache-server running host-side on 127.0.0.1
#
# The orchestration lives in tests/e2e_helpers.sh — SHARED by both modes, so
# there is exactly one set of assertions:
#
#   direct  — the caller's shell runs everything; for hosts where the
#             invoking user can open /dev/kvm (CI runners / bare metal).
#   sandbox — `nix build --impure` runs the SAME helpers inside a nix build
#             sandbox. Needed when the calling process cannot open
#             /dev/kvm even though it exists (container device cgroups):
#             build hosts with system-features "kvm" expose /dev/kvm to
#             builders. A future `nix flake check` wrapper runs exactly
#             this mode.
#
# Artifacts (serial logs, mock/cache logs, seeds, guest journal, summary)
# always survive a FAIL (the failing serial's tail is echoed) and are
# cleaned after PASS unless FEGIES_E2E_KEEP=1.
#
# Knobs (environment, every value defaultable):
#   FEGIES_E2E_IMAGE            already-built ci-vm package dir containing
#                               system.squashfs/kernel/initrd/kernel-params
#                               (linkFarm, WORKSTREAM C — no nixos.qcow2
#                               anymore). Unset: built here from the repo
#                               flake (packages.x86_64-linux.ci-vm).
#   FEGIES_E2E_RUNNER           forgejo-runner package dir (bin/forgejo-runner)
#                               or the binary directly. Unset: built here
#                               (packages.x86_64-linux.forgejo-runner).
#   FEGIES_E2E_DISPATCH_BIN     fegies-ci-dispatch package dir (bin/fegies-ci-run
#                               + bin/fegies-ci-dispatch) or the fegies-ci-run
#                               binary directly. Unset: built here
#                               (packages.x86_64-linux.fegies-ci-dispatch).
#   FEGIES_E2E_WORKDIR          per-run scratch dir; default: fresh
#                               /tmp/opencode/fegies-e2e.XXXXXX (removed
#                               first if it already exists).
#   FEGIES_E2E_KEEP             =1 keeps the workdir + artifacts after PASS.
#   FEGIES_E2E_MODE             auto (default) | direct | sandbox
#   FEGIES_E2E_QEMU             qemu-system-x86_64 override (direct mode;
#                               PATH-provided qemu is otherwise required).
#                               Recorded as job.json's "qemu" field (the
#                               launcher execs it).
#   FEGIES_E2E_MOCK_PORT        pin the mock's port (default: pick free)
#   FEGIES_E2E_CACHE_PORT       pin the cache server's port (default: free)
#   FEGIES_E2E_CPUS, _MEMORY    VM resources (defaults 2 / 1536)
#   FEGIES_E2E_SLOT2            =0 skips the slot-2 SIGTERM cycle (default 1)
#   FEGIES_E2E_TIMEOUT_BOOT     seconds for the multi-user marker (240)
#   FEGIES_E2E_TIMEOUT_POLL     seconds for >= 3 /api/actions/ POSTs (120)
#   FEGIES_E2E_TIMEOUT_SHUTDOWN seconds for ACPI powerdown (90)
#
# Exit codes: 0 = E2E PASS, 1 = E2E FAIL (message includes the reason).

set -euo pipefail

# --------------------------------------------------------------------------- #
# locate ourselves / the repo (root resolved via git, as the pool unit does)
# --------------------------------------------------------------------------- #

SELF_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

die() {  # preflight/setup failure — no artifacts involved yet
  echo "E2E FAIL: $*" >&2
  exit 1
}
need_host_tool() {
  command -v "$1" >/dev/null 2>&1 \
    || die "missing '$1' on PATH — install via nix develop or nix run .#e2e"
}

if ! command -v git >/dev/null 2>&1; then
  die "git is required to locate the repo root — install via nix develop or nix run .#e2e"
fi
# The `nix run .#e2e` app wrapper exports this because the script itself lives
# in the nix store, where git cannot resolve a repo root.
REPO_ROOT="${FEGIES_E2E_REPO_ROOT:-$(git -C "$SELF_DIR/.." rev-parse --show-toplevel 2>/dev/null || true)}"
[ -n "$REPO_ROOT" ] || die "cannot determine the repo root from $SELF_DIR (not a git worktree?)"
case "$REPO_ROOT" in
  *" "*) die "repo path contains a space, which the sandbox expr cannot carry: $REPO_ROOT" ;;
esac

if [ "${1:-}" = "--help" ]; then
  sed -n '2,80p' "$SELF_DIR/run-e2e.sh"
  exit 0
fi
[ $# -eq 0 ] || { echo "usage: bash tests/run-e2e.sh (see --help)" >&2; exit 2; }

# --------------------------------------------------------------------------- #
# knobs
# --------------------------------------------------------------------------- #

FEGIES_E2E_MODE="${FEGIES_E2E_MODE:-auto}"
case "$FEGIES_E2E_MODE" in
  auto | direct | sandbox) ;;
  *) die "FEGIES_E2E_MODE='$FEGIES_E2E_MODE' invalid (auto|direct|sandbox)" ;;
esac

FEGIES_E2E_KEEP="${FEGIES_E2E_KEEP:-0}"
FEGIES_E2E_TIMEOUT_BOOT="${FEGIES_E2E_TIMEOUT_BOOT:-240}"
FEGIES_E2E_TIMEOUT_POLL="${FEGIES_E2E_TIMEOUT_POLL:-120}"
FEGIES_E2E_TIMEOUT_SHUTDOWN="${FEGIES_E2E_TIMEOUT_SHUTDOWN:-90}"
FEGIES_E2E_CPUS="${FEGIES_E2E_CPUS:-2}"
FEGIES_E2E_MEMORY="${FEGIES_E2E_MEMORY:-1536}"
FEGIES_E2E_SLOT2="${FEGIES_E2E_SLOT2:-1}"
for knob in FEGIES_E2E_TIMEOUT_BOOT FEGIES_E2E_TIMEOUT_POLL FEGIES_E2E_TIMEOUT_SHUTDOWN \
            FEGIES_E2E_CPUS FEGIES_E2E_MEMORY FEGIES_E2E_SLOT2 \
            FEGIES_E2E_MOCK_PORT FEGIES_E2E_CACHE_PORT; do
  [ -z "${!knob:-}" ] || [[ "${!knob}" =~ ^[0-9]+$ ]] \
    || die "$knob must be a non-negative integer (got '${!knob}')"
done

if [ -n "${FEGIES_E2E_WORKDIR:-}" ]; then
  WORKDIR="$FEGIES_E2E_WORKDIR"
  case "$WORKDIR" in
    "" | "/" | "/tmp" | "/tmp/opencode" | "/nix" | "/nix/store" | "/home" | "$REPO_ROOT")
      die "FEGIES_E2E_WORKDIR='$WORKDIR' is unsafe (this dir is emptied first)" ;;
  esac
  rm -rf -- "$WORKDIR"
  mkdir -p "$WORKDIR"
else
  WORKDIR="$(mktemp -d /tmp/opencode/fegies-e2e.XXXXXX)"
fi
SANDBOX_EXPR="$WORKDIR/e2e-sandbox.nix"
NIX_BUILD_LOG="$WORKDIR/nix-build.log"
SANDBOX_RESULT=""
SANDBOX_RUNNER=""

# shellcheck disable=SC2329  # invoked via the EXIT/INT/TERM traps
cleanup() {
  local rc=$?
  set +e
  # direct mode: sourced helpers register this; sandbox cleans internally.
  if declare -F e2e_teardown_orphans >/dev/null 2>&1; then
    e2e_teardown_orphans 2>/dev/null || true
  fi
  if [ "$rc" != 0 ]; then
    echo "[e2e] artifacts kept at $WORKDIR (FAIL: serial logs preserved)"
  elif [ "$FEGIES_E2E_KEEP" = 1 ]; then
    echo "[e2e] artifacts kept at $WORKDIR (FEGIES_E2E_KEEP=1)"
  else
    rm -rf -- "$WORKDIR"
  fi
  exit "$rc"
}
trap cleanup EXIT
trap 'echo "E2E FAIL: interrupted" >&2; exit 130' INT
trap 'echo "E2E FAIL: terminated" >&2; exit 143' TERM

# --------------------------------------------------------------------------- #
# preflight: /dev/kvm char device (checked before anything else that boots VMs)
# --------------------------------------------------------------------------- #

[ -c /dev/kvm ] \
  || die "/dev/kvm is not present (no KVM char device) — booting the runner VM requires hardware KVM"

command -v nix >/dev/null 2>&1 \
  || die "missing nix — install via nix develop or nix run .#e2e"

# --------------------------------------------------------------------------- #
# asset resolution: always end up with valid STORE PATHS (both modes run
# helpers against store paths; direct callers pass their own dirs through)
# --------------------------------------------------------------------------- #

as_store_path() {  # as_store_path <path or dir> — nix-store-coerce when needed
  local p="${1:?}"
  case "$p" in
    /nix/store/*) printf '%s\n' "$p" ;;
    *) nix store add "$p" ;;
  esac
}

# Flake source snapshot: `nix build path:<worktree>#attr` resolves git trees
# through a linked worktree's shared .git — nix then consults the MAIN
# checkout instead of this branch (linked-git-worktree blind spot), which can
# yield stale/missing evals. Feed nix from a plain non-git snapshot of the
# flake inputs instead (same files, same pinned lock).
FLAKE_SRC="$WORKDIR/flake-src"
mkdir -p "$FLAKE_SRC"
cp -a "$REPO_ROOT/flake.nix" "$REPO_ROOT/flake.lock" "$REPO_ROOT/lib" \
      "$REPO_ROOT/modules" "$FLAKE_SRC/" \
  || die "could not snapshot $REPO_ROOT flake.{nix,lock} + lib/ + modules/ into $FLAKE_SRC"

if [ -n "${FEGIES_E2E_IMAGE:-}" ]; then
  IMAGE_PATH="$(as_store_path "$FEGIES_E2E_IMAGE")"
else
  echo "[e2e] building image: packages.x86_64-linux.ci-vm (first run can take minutes)"
  if ! nix build --no-link --out-link "$WORKDIR/image" \
      "path:$FLAKE_SRC#packages.x86_64-linux.ci-vm" 2>"$NIX_BUILD_LOG"; then
    tail -n 40 "$NIX_BUILD_LOG" >&2 || true
    die "nix build of packages.x86_64-linux.ci-vm failed (log: $NIX_BUILD_LOG)"
  fi
  IMAGE_PATH="$(readlink -f "$WORKDIR/image")"
fi
for artifact in system.squashfs kernel initrd kernel-params; do
  [ -e "$IMAGE_PATH/$artifact" ] \
    || die "image path $IMAGE_PATH misses the direct-kernel artifact $artifact — set FEGIES_E2E_IMAGE to the ci-vm out-link"
done

if [ -n "${FEGIES_E2E_RUNNER:-}" ]; then
  RUNNER_PATH="$(as_store_path "$FEGIES_E2E_RUNNER")"
else
  echo "[e2e] building runner: packages.x86_64-linux.forgejo-runner"
  if ! nix build --no-link --out-link "$WORKDIR/runner" \
      "path:$FLAKE_SRC#packages.x86_64-linux.forgejo-runner" 2>"$NIX_BUILD_LOG"; then
    tail -n 40 "$NIX_BUILD_LOG" >&2 || true
    die "nix build of packages.x86_64-linux.forgejo-runner failed (log: $NIX_BUILD_LOG)"
  fi
  RUNNER_PATH="$(readlink -f "$WORKDIR/runner")"
fi

# Per-job launcher + dispatcher package (fegies-ci-run / fegies-ci-dispatch).
if [ -n "${FEGIES_E2E_DISPATCH_BIN:-}" ]; then
  DISPATCH_PATH="$(as_store_path "$FEGIES_E2E_DISPATCH_BIN")"
else
  echo "[e2e] building launcher: packages.x86_64-linux.fegies-ci-dispatch"
  if ! nix build --no-link --out-link "$WORKDIR/dispatch" \
      "path:$FLAKE_SRC#packages.x86_64-linux.fegies-ci-dispatch" 2>"$NIX_BUILD_LOG"; then
    tail -n 40 "$NIX_BUILD_LOG" >&2 || true
    die "nix build of packages.x86_64-linux.fegies-ci-dispatch failed (log: $NIX_BUILD_LOG)"
  fi
  DISPATCH_PATH="$(readlink -f "$WORKDIR/dispatch")"
fi
# Accept either the package dir (bin/fegies-ci-run) or a direct binary path.
if [ -d "$DISPATCH_PATH" ] && [ -x "$DISPATCH_PATH/bin/fegies-ci-run" ]; then
  DISPATCH_BIN="$DISPATCH_PATH/bin/fegies-ci-run"
elif [ -x "$DISPATCH_PATH" ]; then
  DISPATCH_BIN="$DISPATCH_PATH"
else
  die "FEGIES_E2E_DISPATCH_BIN / built fegies-ci-dispatch package has no executable fegies-ci-run: $DISPATCH_PATH"
fi

# --------------------------------------------------------------------------- #
# mode selection — can this process actually open /dev/kvm?
# --------------------------------------------------------------------------- #

kvm_openable() {
  (exec 9</dev/kvm) 2>/dev/null
}
if [ "$FEGIES_E2E_MODE" = auto ]; then
  if kvm_openable; then
    FEGIES_E2E_MODE=direct
  else
    FEGIES_E2E_MODE=sandbox
    echo "[e2e] /dev/kvm exists but is not openable from this shell (container device" \
      "cgroups); running inside a nix build sandbox instead — same helpers, same assertions" >&2
  fi
fi
if [ "$FEGIES_E2E_MODE" = direct ] && ! kvm_openable; then
  die "FEGIES_E2E_MODE=direct but this process cannot open /dev/kvm — set FEGIES_E2E_MODE=sandbox (or auto)"
fi

# --------------------------------------------------------------------------- #
# DIRECT mode: run the (single-implementation) helpers in this shell
# --------------------------------------------------------------------------- #

run_direct() {
  need_host_tool python3
  need_host_tool curl
  need_host_tool jq
  need_host_tool socat
  need_host_tool timeout
  need_host_tool mkfs.ext4
  if [ -n "${FEGIES_E2E_QEMU:-}" ]; then
    [ -x "$FEGIES_E2E_QEMU" ] || die "FEGIES_E2E_QEMU='$FEGIES_E2E_QEMU' is not an executable"
    export QEMU_BIN="$FEGIES_E2E_QEMU"
  else
    need_host_tool qemu-system-x86_64
  fi

  export FEGIES_TESTS_DIR="$REPO_ROOT/tests"
  export FEGIES_LIB_DIR="$REPO_ROOT/lib"
  export FEGIES_IMAGE="$IMAGE_PATH"
  export FEGIES_E2E_RUNNER="$RUNNER_PATH"
  export FEGIES_E2E_DISPATCH_BIN="$DISPATCH_BIN"
  export FEGIES_E2E_TIMEOUT_BOOT FEGIES_E2E_TIMEOUT_POLL FEGIES_E2E_TIMEOUT_SHUTDOWN
  export FEGIES_E2E_CPUS FEGIES_E2E_MEMORY FEGIES_E2E_SLOT2
  export FEGIES_E2E_MOCK_PORT="${FEGIES_E2E_MOCK_PORT:-}"
  export FEGIES_E2E_CACHE_PORT="${FEGIES_E2E_CACHE_PORT:-}"
  export FEGIES_E2E_ARTIFACTS="$WORKDIR/artifacts"
  export E2E_TMP="$WORKDIR/scratch"
  echo "[e2e] direct mode: sourcing the shared orchestration (tests/e2e_helpers.sh)"
  # shellcheck disable=SC1091
  source "$REPO_ROOT/tests/e2e_helpers.sh"
  e2e_main
}

# --------------------------------------------------------------------------- #
# SANDBOX mode: generate a small statement over the repo files and run the
# SAME helpers inside a nix build (kvm via system-features, isolated net).
# The derivation stays green and writes artifacts/e2e.status; the mapping
# to the final exit code happens here, so artifacts always survive.
# --------------------------------------------------------------------------- #

run_sandbox() {
  SANDBOX_RUNNER="$(as_store_path "$RUNNER_PATH")"
  # WORKSTREAM C: the image is a linkFarm whose entries are symlinks into
  # OTHER derivations — a flat `nix store add` of the farm dir would carry
  # dangling symlinks (the builder's sandbox only sees its own closure).
  # Add the RESOLVED artifact paths instead (existing /nix/store paths are
  # passed through verbatim), and rebuild a farm-shaped dir inside the
  # builder for the shared helpers.
  SANDBOX_SQUASHFS="$(as_store_path "$(readlink -f "$IMAGE_PATH/system.squashfs")")"
  SANDBOX_KERNEL="$(as_store_path "$(readlink -f "$IMAGE_PATH/kernel")")"
  SANDBOX_INITRD="$(as_store_path "$(readlink -f "$IMAGE_PATH/initrd")")"
  SANDBOX_PARAMS="$(as_store_path "$(readlink -f "$IMAGE_PATH/kernel-params")")"

  # Per-job launcher package (fegies-ci-run); full package dir so the launcher
  # is on PATH with its closure.
  SANDBOX_DISPATCH="$(as_store_path "$DISPATCH_PATH")"

  # Knobs must reach the build: values arrive through `builtins.getEnv` at
  # eval time (hence --impure below).
  export FEGIES_E2E_SBX_RUNNER="$SANDBOX_RUNNER"
  export FEGIES_E2E_SBX_DISPATCH="$SANDBOX_DISPATCH"
  export FEGIES_E2E_SBX_SQUASHFS="$SANDBOX_SQUASHFS"
  export FEGIES_E2E_SBX_KERNEL="$SANDBOX_KERNEL"
  export FEGIES_E2E_SBX_INITRD="$SANDBOX_INITRD"
  export FEGIES_E2E_SBX_PARAMS="$SANDBOX_PARAMS"
  export QEMU_OVERRIDE="${FEGIES_E2E_QEMU:-}"
  export FEGIES_E2E_TIMEOUT_BOOT FEGIES_E2E_TIMEOUT_POLL FEGIES_E2E_TIMEOUT_SHUTDOWN
  export FEGIES_E2E_CPUS FEGIES_E2E_MEMORY FEGIES_E2E_SLOT2
  export FEGIES_E2E_MOCK_PORT="${FEGIES_E2E_MOCK_PORT:-}"
  export FEGIES_E2E_CACHE_PORT="${FEGIES_E2E_CACHE_PORT:-}"
  export FEGIES_E2E_FLAKE_DIR="$FLAKE_SRC"   # non-git snapshot (see above)

  cat > "$SANDBOX_EXPR" <<NIX
{
  e2eSandbox =
    let
      flakeRepo = builtins.getFlake (builtins.getEnv "FEGIES_E2E_FLAKE_DIR");
      pkgs = flakeRepo.inputs.nixpkgs.legacyPackages.x86_64-linux;
      srcTests = builtins.path { path = $REPO_ROOT/tests; name = "fegies-e2e-tests-src"; };
      srcLib = builtins.path { path = $REPO_ROOT/lib; name = "fegies-e2e-lib-src"; };
      # String knobs from the caller become PATH values, i.e. derivation
      # INPUTS — a context-less /nix/store string would NOT be visible in
      # the sandbox (builders only see their own closure of the store).
      qemuArg = builtins.getEnv "QEMU_OVERRIDE";
      optionalQemu =
        if qemuArg == ""
        then { }
        else { qemuPath = /. + qemuArg; };
    in
    pkgs.runCommand "fegies-ci-e2e" ({
      nativeBuildInputs = [
        pkgs.python3 pkgs.curl pkgs.jq pkgs.socat pkgs.qemu_kvm
        pkgs.coreutils pkgs.forgejo-runner
        # offline fallback journal decode from the nix-upper snapshot
        pkgs.e2fsprogs pkgs.systemd
        # the launcher (fegies-ci-run) is an explicit derivation input: the
        # launcherPkg attr below, wired via FEGIES_E2E_DISPATCH_BIN
      ];
      # the copied sources (PATH attrs -> store-path env vars below)
      inherit srcTests srcLib;
      # direct-kernel artifacts (WORKSTREAM C): resolved real store paths
      squashfs = /. + (builtins.getEnv "FEGIES_E2E_SBX_SQUASHFS");
      kernel = /. + (builtins.getEnv "FEGIES_E2E_SBX_KERNEL");
      init = /. + (builtins.getEnv "FEGIES_E2E_SBX_INITRD");
      params = /. + (builtins.getEnv "FEGIES_E2E_SBX_PARAMS");
      runner = /. + (builtins.getEnv "FEGIES_E2E_SBX_RUNNER");
      launcherPkg = /. + (builtins.getEnv "FEGIES_E2E_SBX_DISPATCH");
      knobBoot = builtins.getEnv "FEGIES_E2E_TIMEOUT_BOOT";
      knobPoll = builtins.getEnv "FEGIES_E2E_TIMEOUT_POLL";
      knobShutdown = builtins.getEnv "FEGIES_E2E_TIMEOUT_SHUTDOWN";
      knobCpus = builtins.getEnv "FEGIES_E2E_CPUS";
      knobMemory = builtins.getEnv "FEGIES_E2E_MEMORY";
      knobSlot2 = builtins.getEnv "FEGIES_E2E_SLOT2";
      knobMockPort = builtins.getEnv "FEGIES_E2E_MOCK_PORT";
      knobCachePort = builtins.getEnv "FEGIES_E2E_CACHE_PORT";
    } // optionalQemu) ''
      mkdir -p /build/t "\$out/artifacts"
      cp -r "\$srcTests" /build/tests
      cp -r "\$srcLib" /build/lib
      # farm-shaped mirror of the four artifacts for the shared helpers
      mkdir -p "\$PWD/farm"
      ln -s "\$squashfs" "\$PWD/farm/system.squashfs"
      ln -s "\$kernel" "\$PWD/farm/kernel"
      ln -s "\$init" "\$PWD/farm/initrd"
      ln -s "\$params" "\$PWD/farm/kernel-params"
      export OUT="\$out"
      export FEGIES_E2E_ARTIFACTS="\$out/artifacts"
      export E2E_TMP=/build/t
      export FEGIES_TESTS_DIR=/build/tests
      export FEGIES_LIB_DIR=/build/lib
      export FEGIES_IMAGE="\$PWD/farm"
      # runner: package dir (bin/forgejo-runner wins) or direct binary
      export FEGIES_E2E_RUNNER="\$runner"
      # launcher: fegies-ci-dispatch package dir (bin/fegies-ci-run)
      export FEGIES_E2E_DISPATCH_BIN="\$launcherPkg"
      if [ -n "\${qemuPath:-}" ]; then export QEMU_BIN="\$qemuPath"; fi
      export FEGIES_E2E_TIMEOUT_BOOT="\$knobBoot"
      export FEGIES_E2E_TIMEOUT_POLL="\$knobPoll"
      export FEGIES_E2E_TIMEOUT_SHUTDOWN="\$knobShutdown"
      export FEGIES_E2E_CPUS="\$knobCpus"
      export FEGIES_E2E_MEMORY="\$knobMemory"
      export FEGIES_E2E_SLOT2="\$knobSlot2"
      export FEGIES_E2E_MOCK_PORT="\$knobMockPort"
      export FEGIES_E2E_CACHE_PORT="\$knobCachePort"
      bash /build/tests/e2e_helpers.sh || true
      # The status file is the contract (tests/e2e_helpers.sh, file header).
      # Keep the derivation green so artifacts survive a FAIL; the caller
      # (this script, run-e2e.sh) reads e2e.status and exits accordingly.
      if [ ! -f "\$out/artifacts/e2e.status" ]; then
        echo "FAIL: e2e_helpers.sh exited without writing e2e.status" \
          > "\$out/artifacts/e2e.status"
      fi
      exit 0
    '';
}
NIX

  echo "[e2e] sandbox mode: nix build runs the shared helpers (kvm + isolated net); boot and polls stream below"
  local nix_rc=0
  nix build --no-link --out-link "$WORKDIR/e2e-result" --impure -L \
    --file "$SANDBOX_EXPR" e2eSandbox 2>&1 | tee "$NIX_BUILD_LOG" || nix_rc=$?

  SANDBOX_RESULT="$WORKDIR/e2e-result"
  if [ ! -e "$SANDBOX_RESULT/artifacts/e2e.status" ] && [ "$nix_rc" != 0 ]; then
    echo "[e2e] nix build failed (rc=$nix_rc), log tail:" >&2
    tail -n 60 "$NIX_BUILD_LOG" >&2 || true
    die "sandbox run failed before producing artifacts"
  fi
  if [ ! -e "$SANDBOX_RESULT/artifacts/e2e.status" ]; then
    die "sandbox produced no artifacts/e2e.status (rc=$nix_rc, log: $NIX_BUILD_LOG)"
  fi
  cp -r "$SANDBOX_RESULT/artifacts" "$WORKDIR/artifacts-copy" 2>/dev/null || true
  mv "$WORKDIR/artifacts-copy" "$WORKDIR/artifacts"
  # store copies are r-x; make the copy deletable by the self-cleaning trap
  chmod -R u+w "$WORKDIR/artifacts" 2>/dev/null || true
  # drop the out-link; the store path itself is GC candidate (documented)
  rm -f "$SANDBOX_RESULT"
}

# --------------------------------------------------------------------------- #
# dispatch
# --------------------------------------------------------------------------- #

if [ "$FEGIES_E2E_MODE" = direct ]; then
  run_direct
else
  run_sandbox
fi

status="$(cat "$WORKDIR/artifacts/e2e.status")"

if [ "$status" = PASS ]; then
  echo
  echo "E2E PASS"
  echo "  [timings] $(tr '\n' ' ' < "$WORKDIR/artifacts/summary.txt")"
  if [ "$FEGIES_E2E_KEEP" = 1 ]; then
    echo "  artifacts kept: $WORKDIR/artifacts (FEGIES_E2E_KEEP=1)"
  else
    echo "  artifacts: serial logs cleaned (set FEGIES_E2E_KEEP=1 to keep)"
  fi
  exit 0
else
  echo
  echo "E2E FAIL: ${status#FAIL: }"
  echo "  artifacts (incl. serial-*.log) kept at: $WORKDIR/artifacts"
  exit 1
fi
