#!/usr/bin/env bash
# fegies-ci — boot ONE per-job CI runner VM via direct kernel loading.
#
# Consumed by the host-side pool unit (modules/pool.nix) via `exec`, so qemu
# ends up as PID 1 of the slot unit. Plain, env-parametrized shell so
# tests/e2e can run it standalone: every tool is resolved via PATH — no
# nix-store paths, no Nix builtins in here.
#
# WORKSTREAM C layout: the machine has NO bootable disk. The kernel is
# loaded with -kernel/-initrd/-append; the guest store rides a single
# read-only squashfs lower + per-job ext4 overlay disk (modules/vm-image.nix
# documents the full guest layout: root overlay over /nix, /tmp disk and
# the runner workspace on the repo disk, mkfs in the initrd).
#
# Env contract (optional unless marked required):
#   FEGIES_SQUASHFS        required — the image's system.squashfs file: the
#                          READ-ONLY lowerdir of the guest root overlay (true
#                          RO virtio disk, qemu serialization handled by
#                          per-drive serial= → /dev/disk/by-id/virtio-* in
#                          the guest)
#   FEGIES_KERNEL          required — the image's kernel file (bzImage)
#   FEGIES_INITRD          required — the image's initrd file
#   FEGIES_KERNEL_PARAMS   required — one-line kernel cmdline (console=ttyS0
#                          … init=<toplevel>/prepare-root), passed via
#                          -append '$(cat …)'
#   FEGIES_SEED            required — seed JSON file, injected via fw_cfg
#   FEGIES_NIX_UPPER       required — per-job qcow2 disk backing the overlay
#                          upper+work (ext4, mkfs'd in the initrd; also
#                          carries /var/log/journal — GC whiteouts land here)
#   FEGIES_TMP_DISK        required — per-job qcow2 disk mounted at /tmp
#   FEGIES_REPO_DISK       required — per-job qcow2 disk mounted at the
#                          runner workspace parent (host.workdir_parent)
#   FEGIES_NIX_UPPER_DISK_SIZE default "40G" (qemu-img size of NIX_UPPER)
#   FEGIES_TMP_DISK_SIZE   default "16G"
#   FEGIES_REPO_DISK_SIZE  default "8G"
#   FEGIES_QEMU            default "qemu-system-x86_64"
#   FEGIES_QEMU_IMG        default "qemu-img"
#   FEGIES_CPUS            default 4
#   FEGIES_MEMORY          default 2048 MiB
#   FEGIES_CPU             default "host" (nested KVM, see docs/PLAN.md §5)
#   FEGIES_VM_NAME         default "fegies-ci-slot-$FEGIES_SLOT" (FEGIES_SLOT
#                          set) or "fegies-ci-vm"
#   FEGIES_QEMU_GA_SOCKET  optional — when set and non-empty, expose a
#                          guest-agent virtio-serial channel (in-guest
#                          services.qemuGuest, graceful shutdown from the host)
#   FEGIES_MONITOR_SOCKET  optional — when set and non-empty, expose QEMU
#                          human monitor on a host unix socket
#
# Disk roles are bound guest-side via per-drive qemuserial= (fegies-store /
# fegies-upper / fegies-tmp / fegies-repo), so the appliance's
# /dev/disk/by-id/virtio-<serial> bindings cannot be scrambled by virtio
# enumeration order.

set -euo pipefail

fail() {
  echo "fegies-ci: boot: $*" >&2
  exit 1
}

# --- validate required env (fail before touching disks/seed) -----------------

for required in FEGIES_SQUASHFS FEGIES_KERNEL FEGIES_INITRD \
                FEGIES_KERNEL_PARAMS FEGIES_SEED \
                FEGIES_NIX_UPPER FEGIES_TMP_DISK FEGIES_REPO_DISK; do
  if [ -z "${!required:-}" ]; then
    fail "$required is required but unset or empty"
  fi
done

# --- defaults ----------------------------------------------------------------

FEGIES_SQUASHFS="$(readlink -f "$FEGIES_SQUASHFS")"
FEGIES_KERNEL="$(readlink -f "$FEGIES_KERNEL")"
FEGIES_INITRD="$(readlink -f "$FEGIES_INITRD")"
FEGIES_KERNEL_PARAMS="$(readlink -f "$FEGIES_KERNEL_PARAMS")"
FEGIES_QEMU="${FEGIES_QEMU:-qemu-system-x86_64}"
FEGIES_QEMU_IMG="${FEGIES_QEMU_IMG:-qemu-img}"
FEGIES_NIX_UPPER_DISK_SIZE="${FEGIES_NIX_UPPER_DISK_SIZE:-40G}"
FEGIES_TMP_DISK_SIZE="${FEGIES_TMP_DISK_SIZE:-16G}"
FEGIES_REPO_DISK_SIZE="${FEGIES_REPO_DISK_SIZE:-8G}"
FEGIES_CPUS="${FEGIES_CPUS:-4}"
FEGIES_MEMORY="${FEGIES_MEMORY:-2048}"
FEGIES_CPU="${FEGIES_CPU:-host}"

# The four image artifacts must exist (fast clear failure on wiring typos).
for artifact in "$FEGIES_SQUASHFS" "$FEGIES_KERNEL" "$FEGIES_INITRD" "$FEGIES_KERNEL_PARAMS"; do
  [ -e "$artifact" ] || fail "image artifact missing: $artifact"
done
[ -s "$FEGIES_SEED" ] || fail "FEGIES_SEED is not a non-empty file: $FEGIES_SEED"

if [ -z "${FEGIES_VM_NAME:-}" ]; then
  if [ -n "${FEGIES_SLOT:-}" ]; then
    FEGIES_VM_NAME="fegies-ci-slot-$FEGIES_SLOT"
  else
    FEGIES_VM_NAME="fegies-ci-vm"
  fi
fi

# --- fresh per-job disks (upper + tmp + repo; per-job state is discarded) ----

for disk in FEGIES_NIX_UPPER FEGIES_TMP_DISK FEGIES_REPO_DISK; do
  rm -f -- "${!disk}"
done
"$FEGIES_QEMU_IMG" create -f qcow2 "$FEGIES_NIX_UPPER" "$FEGIES_NIX_UPPER_DISK_SIZE"
"$FEGIES_QEMU_IMG" create -f qcow2 "$FEGIES_TMP_DISK" "$FEGIES_TMP_DISK_SIZE"
"$FEGIES_QEMU_IMG" create -f qcow2 "$FEGIES_REPO_DISK" "$FEGIES_REPO_DISK_SIZE"

# --- qemu argv (array so quoting survives) -----------------------------------

cmd=(
  "$FEGIES_QEMU"
  -enable-kvm
  -cpu "$FEGIES_CPU"
  -smp "$FEGIES_CPUS"
  -m "$FEGIES_MEMORY"
  -name "$FEGIES_VM_NAME"
  # Direct kernel loading (no bootloader): the initrd assembles the root
  # overlay (squashfs lower + ext4 upper) and stage-2 re-activates.
  -kernel "$FEGIES_KERNEL"
  -initrd "$FEGIES_INITRD"
  -append "$(cat "$FEGIES_KERNEL_PARAMS")"
  # The store lower: genuinely read-only, zstd squashfs. The qemu `serial`
  # property lives on the BLOCK DEVICE for raw (not on -drive), so the
  # virtio-blk devices are created explicitly — same root semantics as
  # if=virtio, but with stable serials for the guest's /dev/disk/by-id
  # bindings (modules/vm-image.nix).
  -drive "file=$FEGIES_SQUASHFS,if=none,read-only=on,format=raw,id=sqfs-lower"
  -device "virtio-blk-pci,drive=sqfs-lower,serial=fegies-store"
  -drive "file=$FEGIES_NIX_UPPER,if=none,format=qcow2,discard=unmap,id=disk-upper"
  -device "virtio-blk-pci,drive=disk-upper,serial=fegies-upper"
  -drive "file=$FEGIES_TMP_DISK,if=none,format=qcow2,discard=unmap,id=disk-tmp"
  -device "virtio-blk-pci,drive=disk-tmp,serial=fegies-tmp"
  -drive "file=$FEGIES_REPO_DISK,if=none,format=qcow2,discard=unmap,id=disk-repo"
  -device "virtio-blk-pci,drive=disk-repo,serial=fegies-repo"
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
