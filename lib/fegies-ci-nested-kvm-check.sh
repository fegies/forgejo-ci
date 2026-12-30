#!/usr/bin/env bash
# fegies-ci — host-side nested-KVM boot-time verification (systemd oneshot).
#
# Installed by fegies.ci.nestedKvm.enable (modules/nested-kvm.nix):
#   boot.extraModprobeConfig gains 'options kvm-intel nested=1' AND
#   'options kvm_amd nested=1' (the vendor-mismatching line is inert; '-' and
#   '_' are equivalent at modprobe lookup). Pool slots (modules/pool.nix)
#   `require` + order-after this unit when the option is on, so a failed
#   check blocks every slot start with this journal as the evidence.
#
# Vendor policy: vendor-appropriate. modprobe.d uses the dash alias
# `kvm-intel`; sysfs module directories are underscore-named (kvm_intel,
# kvm_amd) — only the sysfs spelling is probed here. Parameter files live at
# /sys/module/<module>/parameters/nested.
#
# Decision table (exit 1 + loud stderr remedy unless the row says OK):
#   ┌─────────────────────────────────────────────────────────┬────────────┐
#   │ observed state                                          │ result     │
#   ├─────────────────────────────────────────────────────────┼────────────┤
#   │ kvm_intel present, nested ∈ {Y,1}, dev node chardev     │ 0 (OK)     │
#   │ kvm_amd present (kvm_intel absent), nested ∈ {Y,1},     │ 0 (OK)     │
#   │                                          dev node ok    │            │
#   │ detected vendor's nested ∈ {N,0} (or param unreadable)  │ 1 + reload │
#   │                                                         │ remedy     │
#   │ neither kvm_intel nor kvm_amd in sysfs                  │ 1 + modprobe│
#   │ nested ok but dev node missing / not a chardev          │ 1 + devnode│
#   │                                                         │ remedy     │
#   └─────────────────────────────────────────────────────────┴────────────┘
# Detection prefers kvm-intel, else kvm_amd (first sysfs dir wins). A
# preferred module present-but-off does not silently fall through to the
# other vendor; the remedy names the detected vendor instead.
#
# Env contract (tools via PATH only):
#   FEGIES_SYS_ROOT  default /sys      — sysfs root to probe (tests)
#   FEGIES_DEV_KVM   default /dev/kvm  — device node to probe (tests)
#
# Output contract: on success exactly ONE summary line on stdout (journal
# summary). On failure a multi-line loud remedy on stderr (including the
# module reload path for the nested-off-at-runtime case: modprobe.d options
# apply only at module load time).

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
      loud "remedy — module reload required: modprobe -r $vendor kvm; modprobe $vendor nested=1"
      loud "  (or reboot after fegies.ci.nestedKvm.enable has written 'options $vendor nested=1'"
      loud "   to modprobe.d; modprobe.d options apply only at module LOAD time.)"
      ;;
    modprobe)
      loud "remedy — load the vendor-appropriate module: 'modprobe kvm_amd' (AMD) or 'modprobe kvm_intel' (Intel)."
      loud "  If modprobe itself fails, the host CPU/firmware does not offer KVM —"
      loud "  the pool cannot run VM jobs on this host."
      ;;
    devnode)
      loud "remedy — restore the KVM chardev: ensure the kvm module is loaded (modprobe kvm_amd / kvm_intel)"
      loud "  and udev creates $dev_kvm (or 'mknod $dev_kvm c 10 232'); pool slots need it."
      ;;
  esac
  loud "see docs/PRODUCTION.md §2 and fegies.ci.nestedKvm."
  exit 1
fi

# Success: exactly one summary journal line (stdout → journald).
say "OK vendor=$vendor nested=$nested (Y/1 accepted), $dev_kvm chardev present — nested KVM usable by fegies-ci pool VMs"
