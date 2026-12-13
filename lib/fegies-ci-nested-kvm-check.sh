#!/usr/bin/env bash
# fegies-ci — host-side nested-KVM boot-time verification (systemd oneshot).
#
# Installed by fegies.ci.nestedKvm.enable (modules/nested-kvm.nix):
#   boot.extraModprobeConfig gains 'options kvm-intel nested=1' AND
#   'options kvm_amd nested=1' (vendor-agnostic: the vendor-mismatching
#   line is inert — modprobe tolerates configuration for a module that is
#   not currently loaded; a dangling options/ entry simply never matches
#   and never errors, '-' and '_' are equivalent to modprobe at lookup).
# Pool slots (modules/pool.nix) `require` + order-after this unit when the
# option is on, so a failed check blocks every slot start with THIS
# journal as the first operator-visible evidence.
#
# Vendor policy (docs/PRODUCTION.md §2): vendor-appropriate. The fleet's
# dev box is AMD — kvm_amd nested=1 verified 2026-12-13; Intel hosts need
# kvm-intel nested=1. The modprobe.d side uses the DASH alias `kvm-intel`
# while sysfs module directories are UNDERSCORE-named (kvm_intel,
# kvm_amd) — both spellings resolve to the same loaded module; only the
# sysfs spelling is probed here. Parameter files live at
# /sys/module/<module>/parameters/nested.
#
# Decision table (exit 1 + LOUD stderr remedy unless the row says OK):
#   ┌─────────────────────────────────────────────────────────┬────────────┐
#   │ observed state                                          │ result     │
#   ├─────────────────────────────────────────────────────────┼────────────┤
#   │ kvm_intel present, its nested ∈ {Y,1}, dev node chardev │ 0 (OK)     │
#   │ kvm_amd  present (kvm_intel absent), nested ∈ {Y,1},    │ 0 (OK)     │
#   │                                          dev node ok    │            │
#   │ detected vendor's nested ∈ {N,0} (or param unreadable)  │ 1 + reload │
#   │                                                         │ remedy     │
#   │ neither kvm_intel nor kvm_amd in sysfs                  │ 1 + modprobe│
#   │ nested ok but dev node missing / not a chardev          │ 1 + devnode│
#   │                                                         │ remedy     │
#   └─────────────────────────────────────────────────────────┴────────────┘
# Detection is alias-level per the mission: PREFER kvm-intel, ELSE kvm_amd
# (first sysfs dir wins). A preferred module present-but-off does NOT
# silently fall through to the other vendor — that would mask exactly the
# misconfiguration this check exists for; the remedy names the detected
# vendor instead.
#
# Env contract (lib/*.sh convention: plain shell, tools via PATH only):
#   FEGIES_SYS_ROOT  default /sys      — sysfs root to probe (tests)
#   FEGIES_DEV_KVM   default /dev/kvm  — device node to probe (tests; the
#                                        unit runs with the real default)
#
# Output contract: on success exactly ONE summary line on stdout (the
# journal summary). On failure a multi-line LOUD remedy on stderr —
# including the hypercall reload path for the nested-off-at-runtime case,
# because modprobe.d options apply only at module LOAD time: a kvm module
# loaded before the option config landed (or before the module reloaded)
# stays nested-off until reloaded — hence the "eval-time guard did not
# catch it" phrasing: declarative config alone cannot fix live state.

set -euo pipefail

sys_root="${FEGIES_SYS_ROOT:-/sys}"
dev_kvm="${FEGIES_DEV_KVM:-/dev/kvm}"

say() { printf 'fegies-ci: nested-kvm: %s\n' "$*"; }
loud() { say "$@" >&2; }

# nested_value <sysfs-module-dir> — trimmed nested parameter, 'absent' when
# the parameter file is missing or unreadable. Values: Y|1 (on), N|0 (off).
nested_value() {
  local param="$1/parameters/nested"
  local v=""
  if [ -r "$param" ]; then
    v="$(tr -d '[:space:]' <"$param" 2>/dev/null || true)"
  fi
  if [ -z "$v" ]; then
    printf 'absent\n'
  else
    printf '%s\n' "$v"
  fi
}

# Vendor detection: alias-level preference kvm-intel, else kvm_amd. The
# sysfs directories (and therefore the probed paths) are underscore-named.
vendor=""
for m in kvm_intel kvm_amd; do
  if [ -d "$sys_root/module/$m" ]; then
    vendor="$m"
    break
  fi
done

dev_ok=1
[ -c "$dev_kvm" ] || dev_ok=0

findings=()
remedy_kind=""
if [ -z "$vendor" ]; then
  findings+=("no KVM vendor module in sysfs (looked for $sys_root/module/kvm_intel and $sys_root/module/kvm_amd — sysfs uses the underscore spelling of kvm-intel/kvm-amd)")
  remedy_kind="modprobe"
else
  nested="$(nested_value "$sys_root/module/$vendor")"
  case "$nested" in
    Y | 1) ;;
    N | 0)
      findings+=("$vendor loaded but nested=$nested — nested KVM is OFF (must read Y or 1)")
      remedy_kind="reload"
      ;;
    *)
      findings+=("$vendor present but its nested parameter is absent/unreadable (kernel without nested support?)")
      remedy_kind="reload"
      ;;
  esac
fi
if [ "$dev_ok" = 0 ]; then
  findings+=("$dev_kvm is missing or not a chardev (major 10 minor 232; udev creates it when a kvm module is loaded)")
  [ -n "$remedy_kind" ] || remedy_kind="devnode"
fi

scalar_findings="${findings[*]-}"
if [ -n "$scalar_findings" ]; then
  loud "FAILED — nested KVM is NOT usable by fegies-ci pool VMs. findings:"
  for f in "${findings[@]}"; do
    loud "  - $f"
  done
  case "$remedy_kind" in
    reload)
      loud "remedy — hypercall reload required: modprobe -r $vendor kvm; modprobe $vendor nested=1"
      loud "  (or reboot after configuring 'options $vendor nested=1' in modprobe.d —"
      loud "   fegies.ci.nestedKvm.enable writes it declaratively; the fleet's dev box is AMD:"
      loud "   kvm_amd nested=1 verified 2026-12-13, Intel hosts use kvm-intel nested=1)"
      loud "  eval-time guard did not catch it: modprobe.d options apply only at module LOAD —"
      loud "  a kvm module loaded before the options landed stays nested-off until reloaded."
      ;;
    modprobe)
      loud "remedy — load the vendor-appropriate module: 'modprobe kvm_amd' (AMD) or 'modprobe kvm_intel' (Intel)."
      loud "  If modprobe itself fails, the host CPU/firmware really does not offer KVM —"
      loud "  the fegies-ci pool cannot run VM jobs on this host at all."
      ;;
    devnode)
      loud "remedy — restore the KVM chardev: ensure the kvm module is loaded (modprobe kvm_amd / kvm_intel)"
      loud "  and udev creates $dev_kvm (udev rule or 'mknod $dev_kvm c 10 232'); pool slots need it —"
      loud "  modules/pool.nix keys the slot user into group kvm and must NOT run with PrivateDevices."
      ;;
  esac
  loud "see docs/PRODUCTION.md §2 and fegies.ci.nestedKvm (option surface)."
  exit 1
fi

# Success: exactly one summary journal line (stdout → journald).
say "OK vendor=$vendor nested=$nested (Y/1 accepted), $dev_kvm chardev present — nested KVM usable by fegies-ci pool VMs (vendor-appropriate: AMD= kvm_amd here, verified 2026-12-13; Intel= kvm-intel)"
