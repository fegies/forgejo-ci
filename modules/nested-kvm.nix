# Host-side declarative nested-KVM capability guarantee for the runner fleet.
#
# The job-VM design leans on nested KVM: per-job VMs run NixOS VM tests with
# `-cpu host`. The required host state is a module option:
#   AMD hosts:   kvm_amd nested=1
#   Intel hosts: kvm-intel nested=1
# Both option lines are always written; the vendor-mismatching line is inert —
# modprobe tolerates configuration for a module that is not loaded, and
# dashes and underscores are equivalent at lookup.
#
# Runtime divergence is still possible: modprobe.d options apply only at
# module load time, so a kvm module loaded before the config landed stays
# nested-off until reloaded. Enabling this option also installs a boot-time
# verification oneshot (below) that fails loud with the reload remedy.
#
# The check unit stands alone as a host guarantee (works with pool.enable =
# false). The pool dependencies (after/requires on the template and the
# dispatcher) live in modules/pool.nix.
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
  # via FEGIES_SYS_ROOT / FEGIES_DEV_KVM. LOUD remedy on stderr, one
  # summary line on stdout.
  checkScript = ./../lib/fegies-ci-nested-kvm-check.sh;
in
{
  options.fegies.ci.nestedKvm = {
    enable = mkOption {
      type = types.bool;
      default = false;
      description = ''
        Declaratively guarantee nested KVM across reboots and kernel updates.

        When enabled:
        - `boot.extraModprobeConfig` gains BOTH `options kvm-intel nested=1`
          and `options kvm_amd nested=1`; the vendor-mismatching line is
          inert.
        - a boot-blocking verification oneshot
          `fegies-ci-nested-kvm-check.service` asserts the resolved runtime
          state: a kvm vendor module is present in sysfs, its `nested`
          parameter reads Y/1, and `/dev/kvm` is a chardev. On failure it
          exits 1 with a loud journal remedy (reload the module with
          `nested=1`, or reboot after configuring the options). On success:
          one summary journal line.
        - while the pool is also enabled, every `fegies-ci-pool@` slot
          requires + orders after the check, so a failed check blocks slot
          starts with the remedy visible in the journal.

        `systemctl status fegies-ci-nested-kvm-check` shows the verdict
        offline of any pool activity.
      '';
    };
  };

  config = mkIf cfg.enable {
    boot.extraModprobeConfig = ''
      # Nested KVM for the fegies-ci runner fleet (fegies.ci.nestedKvm): the
      # line for the host's CPU vendor is active, the other one is inert.
      options kvm-intel nested=1
      options kvm_amd nested=1
    '';

    systemd.services.fegies-ci-nested-kvm-check = {
      description = "Fegies CI nested-KVM boot verification (kvm vendor module + nested=1 + /dev/kvm chardev)";
      # Ordered before multi-user.target so the verdict (and its failure
      # remedy) is on the console/journal at boot time. Wanted only, not
      # required: a failed check must be loud, not block the whole host.
      wantedBy = [ "multi-user.target" ];
      before = [ "multi-user.target" ];

      # The script resolves its tools via PATH only.
      path = with pkgs; [ coreutils ];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        ExecStart = "${checkScript}";
      };
    };
  };
}
