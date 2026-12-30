# Host-side declarative nested-KVM capability guarantee for the runner fleet.
#
# WHY declarative: docs/PLAN.md §2/§7 — the whole job-VM design leans on
# nested KVM (per-job VMs must run workflow test-VMs with `-cpu host`). The
# required host state is vendor-appropriate module-option setting:
#   AMD hosts  (the fleet's dev box): kvm_amd nested=1
#              (/sys/module/kvm_amd/parameters/nested = 1, verified
#               2026-12-13 on the fleet dev box)
#   Intel hosts: kvm-intel nested=1
# BOTH option lines are always written; the vendor-mismatching line is
# inert — modprobe(8) tolerates configuration for a module that is not
# currently loaded (a dangling `options` entry simply never matches and
# never errors; dashes and underscores are equivalent to modprobe at
# lookup, so `kvm-intel` and `kvm_amd` both address their module).
#
# RUNTIME DIVERGENCE IS STILL POSSIBLE: modprobe.d options apply only at
# module LOAD time. A kvm module loaded before the option config landed
# (or before the module reloaded) stays nested-off at runtime — which the
# static config cannot fix. That is why enable ALSO installs a
# boot-blocking verification oneshot (below): it guards the partitions
# config cannot reach and hands the operator the hypercall reload remedy.
#
# The check unit stands ALONE as a host guarantee (this module works with
# pool.enable = false). The pool dependencies (after/requires on the
# fegies-ci-pool@ template and the fegies-ci-pool-dispatch service) live in
# modules/pool.nix, gated on BOTH fegies.ci.nestedKvm.enable &&
# fegies.ci.pool.enable.
{
  config,
  lib,
  pkgs,
  ...
}:

let
  inherit (lib) mkIf mkOption types;
  cfg = config.fegies.ci.nestedKvm;

  # Plain shell, tools via PATH only (unit `path` below); env-parametrized
  # for tests (FEGIES_SYS_ROOT / FEGIES_DEV_KVM). Decision table documented
  # in the header; LOUD remedy on stderr, one summary line on stdout.
  checkScript = ./../lib/fegies-ci-nested-kvm-check.sh;
in
{
  options.fegies.ci.nestedKvm = {
    enable = mkOption {
      type = types.bool;
      default = false;
      description = ''
        Declaratively guarantee nested KVM across reboots and kernel updates,
        vendor-appropriately (this fleet's dev box runs AMD:
        `kvm_amd nested=1` verified 2026-12-13; Intel hosts need
        `kvm-intel nested=1`).

        When enabled:
        - `boot.extraModprobeConfig` gains BOTH `options kvm-intel nested=1`
          and `options kvm_amd nested=1`; the vendor-mismatching line is
          inert (modprobe tolerates configuration for unloaded modules).
        - a boot-blocking verification oneshot
          `fegies-ci-nested-kvm-check.service` (Type=oneshot,
          RemainAfterExit, `wantedBy`/`before` multi-user.target) asserts
          the RESOLVED runtime state: a kvm vendor module IS present in
          sysfs, its `nested` parameter reads Y/1, and `/dev/kvm` is a
          chardev. On failure it exits 1 with a LOUD journal remedy
          (hypercall reload: `modprobe -r kvm_amd kvm; modprobe kvm_amd
          nested=1` — or reboot after configuring the options; the
          eval-time guard cannot catch a module loaded before the options
          landed). On success: one summary journal line.
        - while the pool is also enabled, every `fegies-ci-pool@` slot
          requires + orders after the check, so a failed check blocks slot
          starts with the remedy visible in the journal.

        The reload/remedy path for a live divergence is the journal of this
        unit; `systemctl status fegies-ci-nested-kvm-check` shows the
        verdict offline of any pool activity.
      '';
    };
  };

  config = mkIf cfg.enable {
    boot.extraModprobeConfig = ''
      # Nested KVM for the fegies-ci runner fleet (fegies.ci.nestedKvm):
      # vendor-appropriate — AMD hosts (the fleet's dev box is AMD, nested=1
      # verified 2026-12-13) activate the kvm_amd line; Intel hosts the
      # kvm-intel one. the vendor-mismatching line is INERT on purpose:
      # modprobe tolerates configuration for a not-currently-loaded module
      # (dangling options entries never match, never error; '-' and '_'
      # are equivalent at modprobe lookup).
      options kvm-intel nested=1
      options kvm_amd nested=1
    '';

    systemd.services.fegies-ci-nested-kvm-check = {
      description = "Fegies CI nested-KVM boot verification (kvm vendor module + nested=1 + /dev/kvm chardev)";
      # Boot-blocking visibility: ordered before multi-user.target, so the
      # verdict (and its failure remedy) is on the console/journal at boot
      # time — the pool dependency (modules/pool.nix) merely relies on the
      # very same unit. NOT required (wanted only) by the target: a failed
      # check must be LOUD, it must not dead-house the whole host.
      wantedBy = [ "multi-user.target" ];
      before = [ "multi-user.target" ];

      # Plain-shell script lib/fegies-ci-nested-kvm-check.sh resolves its
      # tools via PATH only (lib/*.sh convention: no store paths inside).
      path = with pkgs; [ coreutils ];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        ExecStart = "${checkScript}";
      };
    };
  };
}
