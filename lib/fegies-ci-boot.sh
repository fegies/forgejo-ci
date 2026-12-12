#!/usr/bin/env bash
# fegies-ci — boot ONE per-job CI runner VM on a fresh qcow2 overlay.
#
# Consumed by the host-side pool unit (modules/pool.nix) via `exec`, so qemu
# ends up as PID 1 of the slot unit. Plain, env-parametrized shell so
# tests/e2e can run it standalone: every tool is resolved via PATH — no
# nix-store paths, no Nix builtins in here.
#
# Env contract (optional unless marked required):
#   FEGIES_IMAGE           required — package dir whose $FEGIES_IMAGE/nixos.qcow2
#                          is the (read-only) qcow2 backing file
#   FEGIES_SEED            required — seed JSON file, injected via fw_cfg
#   FEGIES_OVERLAY         required — per-job qcow2 overlay; rm -f'ed and
#                          created fresh before every boot
#   FEGIES_QEMU            default "qemu-system-x86_64"
#   FEGIES_QEMU_IMG        default "qemu-img"
#   FEGIES_DISK_SIZE       default "32G" (logical overlay size)
#   FEGIES_CPUS            default 4
#   FEGIES_MEMORY          default 2048 MiB
#   FEGIES_CPU             default "host" (nested KVM, see docs/PLAN.md §5)
#   FEGIES_VM_NAME         default "fegies-ci-slot-$FEGIES_SLOT" (FEGIES_SLOT
#                          set) or "fegies-ci-vm"
#   FEGIES_QEMU_GA_SOCKET  optional — when set and non-empty, expose a
#                          guest-agent virtio-serial channel (in-guest
#                          services.qemuGuest, graceful shutdown from the host)
#   FEGIES_MONITOR_SOCKET  optional — when set and non-empty, expose the QEMU
#                          human monitor on a host unix socket

set -euo pipefail

fail() {
  echo "fegies-ci: boot: $*" >&2
  exit 1
}

# --- validate required env (fail before touching overlay/seed) --------------

for required in FEGIES_IMAGE FEGIES_SEED FEGIES_OVERLAY; do
  if [ -z "${!required:-}" ]; then
    fail "$required is required but unset or empty"
  fi
done

# --- defaults ----------------------------------------------------------------

FEGIES_QEMU="${FEGIES_QEMU:-qemu-system-x86_64}"
FEGIES_QEMU_IMG="${FEGIES_QEMU_IMG:-qemu-img}"
FEGIES_DISK_SIZE="${FEGIES_DISK_SIZE:-32G}"
FEGIES_CPUS="${FEGIES_CPUS:-4}"
FEGIES_MEMORY="${FEGIES_MEMORY:-2048}"
FEGIES_CPU="${FEGIES_CPU:-host}"

if [ -z "${FEGIES_VM_NAME:-}" ]; then
  if [ -n "${FEGIES_SLOT:-}" ]; then
    FEGIES_VM_NAME="fegies-ci-slot-$FEGIES_SLOT"
  else
    FEGIES_VM_NAME="fegies-ci-vm"
  fi
fi

# --- fresh qcow2 overlay (per-job disk state is discarded with it) -----------

rm -f "$FEGIES_OVERLAY"
"$FEGIES_QEMU_IMG" create -f qcow2 -F qcow2 \
  -b "$FEGIES_IMAGE/nixos.qcow2" \
  "$FEGIES_OVERLAY" \
  "$FEGIES_DISK_SIZE"

# --- qemu argv (array so quoting survives) -----------------------------------

cmd=(
  "$FEGIES_QEMU"
  -enable-kvm
  -cpu "$FEGIES_CPU"
  -smp "$FEGIES_CPUS"
  -m "$FEGIES_MEMORY"
  -name "$FEGIES_VM_NAME"
  -drive "file=$FEGIES_OVERLAY,if=virtio,format=qcow2"
  -nic "user,model=virtio-net-pci"
  -fw_cfg "name=opt/org.fegies/ci-seed,file=$FEGIES_SEED"
  -nographic
)

if [ -n "${FEGIES_QEMU_GA_SOCKET:-}" ]; then
  cmd+=(
    -device virtio-serial-pci
    -chardev "socket,id=fegies-ga,server=on,wait=off,path=$FEGIES_QEMU_GA_SOCKET"
    -device "virtserialport,chardev=fegies-ga,name=org.qemu.guest_agent.0"
  )
fi

if [ -n "${FEGIES_MONITOR_SOCKET:-}" ]; then
  cmd+=( -monitor "unix:$FEGIES_MONITOR_SOCKET,server=on,wait=off" )
fi

# qemu must be PID 1 of the unit: exec so systemd signals (stop, timeout)
# reach qemu directly and no wrapper shell lingers around it.
exec "${cmd[@]}"
