# Host-side pool of per-job runner VMs.
#
# Each slot (systemd template instance) registers an *ephemeral* Forgejo
# runner via the v15 HTTP API, boots a per-job VM with that seed, and recycles
# once the VM exits (Forgejo de-registers the runner server-side after the
# job).
#
# The slot unit is deliberately thin: ExecStart is a wrapper that resolves %i,
# prepares the work/state directories and `exec`s the plain shell scripts in
# lib/ (fegies-ci-register.sh → fegies-ci-boot.sh). Those files are
# env-parametrized on purpose — the tests/e2e harness runs them standalone
# with the same env contract — so all option values are wired as unit-level
# environment variables here, and no nix-store path leaks into the scripts.
#
# The org API token never leaves the host: it enters the unit via
# LoadCredential and its only consumer is the registration curl.
#
# NOTE: scripts + slot wiring verified against the mock Forgejo (tests/ + the
# e2e harness — register, boot, poll, poweroff); register against a REAL
# Forgejo (incl. PAT scopes) remains a docs/PLAN.md §7 gate before production.

{
  config,
  lib,
  pkgs,
  ...
}:

let
  inherit (lib)
    mkIf
    mkOption
    types
    ;
  cfg = config.fegies.ci.pool;

  # Plain shell scripts (all tools resolved via PATH inside them).
  registerScript = ./../lib/fegies-ci-register.sh;
  bootScript = ./../lib/fegies-ci-boot.sh;

  # Thin per-slot launcher: validate %i, prepare dirs, hand over to the two
  # scripts with per-slot env. Everything else comes from the unit's
  # `environment` (option values) or from the scripts' own defaults.
  slotWrapper = pkgs.writeShellScript "fegies-ci-pool-slot" ''
    set -euo pipefail

    slot="''${1:-}"
    if [[ ! "$slot" =~ ^[0-9]+$ ]]; then
      echo "fegies-ci: invalid slot '$slot' (must match ^[0-9]+\$)" >&2
      exit 1
    fi

    workdir="''${FEGIES_WORKDIR:-/run/fegies-ci-pool}"
    statedir="''${FEGIES_STATEDIR:-/var/lib/fegies-ci-pool}"
    mkdir -p "$workdir" "$statedir"
    chmod 700 "$workdir" "$statedir"

    # Stale sockets from a previous slot run make qemu fail to bind its
    # chardevices — always start from a clean slate.
    rm -f "$workdir/ga-$slot.sock" "$workdir/monitor-$slot.sock"

    # 1. Register an ephemeral runner + write the seed JSON (and ledger line).
    FEGIES_SLOT="$slot"
    FEGIES_SEED_OUT="$workdir/seed-$slot.json"
    FEGIES_LEDGER_FILE="$statedir/registered-runners"
    "${registerScript}"

    # 2. Boot the VM with the seed on a fresh qcow2 overlay. The boot script
    #    execs qemu, so qemu ends up as PID 1 of this unit.
    export FEGIES_SLOT
    FEGIES_SEED="$FEGIES_SEED_OUT"
    FEGIES_OVERLAY="$statedir/overlay-$slot.qcow2"
    FEGIES_QEMU_GA_SOCKET="$workdir/ga-$slot.sock"
    FEGIES_MONITOR_SOCKET="$workdir/monitor-$slot.sock"
    exec "${bootScript}"
  '';

  # Self-healing for burned StartLimitBurst: without it, a fail-loop (e.g.
  # revoked token) leaves every slot dead until a human runs
  # `systemctl reset-failed`.
  resetScript = pkgs.writeShellScript "fegies-ci-pool-reset" ''
    # systemctl itself expands the shell-style glob; `|| true` keeps the
    # oneshot green when no slot is in failed state.
    "${pkgs.systemd}/bin/systemctl" reset-failed 'fegies-ci-pool@*' || true
  '';
in
{
  options.fegies.ci.pool = {
    enable = lib.mkEnableOption "the per-job VM runner pool (ephemeral runners)";

    slots = mkOption {
      type = types.ints.positive;
      default = 2;
      description = "Number of concurrent runner VMs, i.e. the CI concurrency limit.";
    };

    autostart = mkOption {
      type = types.bool;
      default = true;
      description = ''
        Start slots 1..slots automatically at boot. systemd does not
        auto-instantiate templates, so this adds the per-instance units
        explicitly; set false to manage slots by hand (`systemctl start
        fegies-ci-pool@1`).
      '';
    };

    image = mkOption {
      type = types.package;
      description = ''
        Runner VM image, e.g. `fegies-ci.lib.mkRunnerImage { }`. Must contain a
        `nixos.qcow2` file (see lib/mk-runner-image.nix).
      '';
    };

    forgejo = {
      url = mkOption {
        type = types.str;
        default = "https://gitea.fegies.me";
      };
      org = mkOption {
        type = types.str;
        default = "fegies";
        description = "Organization scope for runner registration (org-level runner visibility).";
      };
      runnerTokenFile = mkOption {
        type = types.path;
        description = ''
          File containing an org API token allowed to register runners
          (POST /orgs/{org}/actions/runners). Host-side only; never enters a VM.
          TODO(verify): minimal token scopes (write:action / write:organization).
        '';
      };
    };

    cacheSecretFile = mkOption {
      type = types.path;
      description = ''
        File containing the shared cache HMAC secret — the same value the
        `fegies.ci.cacheServer` runs with. Host-side only; enters VMs inside
        the seed for the in-VM cache proxy (never visible to jobs).
      '';
    };

    cacheServerUrl = mkOption {
      type = types.str;
      default = "http://10.0.2.2:4127/";
      description = ''
        URL of the fleet cache server as seen *from inside a job VM*.
        Default: slirp gateway (user-mode networking) → host loopback.
      '';
    };

    cpu = mkOption {
      type = types.str;
      default = "host";
      description = ''
        Guest CPU model; `host` is required for nested KVM used by NixOS VM
        tests. Set something else only if the hypervisor forbids nesting.
      '';
    };

    cpus = mkOption {
      type = types.ints.positive;
      default = 4;
    };
    memory = mkOption {
      type = types.ints.positive;
      default = 2048;
      description = "RAM per VM, in MiB.";
    };
    diskSize = mkOption {
      type = types.str;
      default = "32G";
      description = "Logical size of the per-job overlay disk (sparse, discarded after the job).";
    };

    qemuPackage = mkOption {
      type = types.package;
      default = pkgs.qemu_kvm;
    };
  };

  config = mkIf cfg.enable {
    users.users.fegies-ci-pool = {
      isSystemUser = true;
      group = "fegies-ci-pool";
      extraGroups = [ "kvm" ];
    };
    users.groups.fegies-ci-pool = { };

    systemd.services."fegies-ci-pool@" = {
      description = "Fegies CI runner VM slot %i (ephemeral runner, one job)";
      wantedBy = [ "multi-user.target" ];
      wants = [ "network-online.target" ];
      after = [ "network-online.target" ];

      path = with pkgs; [
        curl
        jq
      ];

      # Option values are wired as env (the lib/*.sh scripts read exactly
      # these names); the wrapper only adds per-slot paths on top.
      # FEGIES_WORKDIR / FEGIES_STATEDIR mirror the RuntimeDirectory /
      # StateDirectory below.
      environment = {
        FEGIES_FORGEJO_URL = cfg.forgejo.url;
        FEGIES_ORG = cfg.forgejo.org;
        FEGIES_IMAGE = "${cfg.image}";
        FEGIES_QEMU = "${lib.getExe' cfg.qemuPackage "qemu-system-x86_64"}";
        FEGIES_QEMU_IMG = "${lib.getExe' cfg.qemuPackage "qemu-img"}";
        FEGIES_CACHE_URL = cfg.cacheServerUrl;
        FEGIES_DISK_SIZE = cfg.diskSize;
        FEGIES_CPUS = toString cfg.cpus;
        FEGIES_MEMORY = toString cfg.memory;
        FEGIES_CPU = cfg.cpu;
        FEGIES_WORKDIR = "/run/fegies-ci-pool";
        FEGIES_STATEDIR = "/var/lib/fegies-ci-pool";
      };

      unitConfig = {
        # A fail-loop (e.g. bad token) must not hammer the Forgejo API. If the
        # burst is burned, fegies-ci-pool-reset.{service,timer} self-heal.
        StartLimitIntervalSec = 300;
        StartLimitBurst = 5;
      };

      serviceConfig = {
        Type = "simple";
        ExecStart = "${slotWrapper} %i";
        Restart = "always";
        RestartSec = "10s";
        # Slot budget: VM boot (~15 s) + idle wait (runner polls via --wait) +
        # one full job (runner timeout below is 2 h). A RuntimeMaxSec stop
        # also kills a running job — the accepted recycling trade-off
        # (docs/PLAN.md §3/§5): fresh image/runner config per boot beats
        # unbounded idle residency.
        RuntimeMaxSec = "8h";
        User = "fegies-ci-pool";
        Group = "fegies-ci-pool";
        StateDirectory = "fegies-ci-pool";
        RuntimeDirectory = "fegies-ci-pool";
        LoadCredential = [
          "runner-token:${cfg.forgejo.runnerTokenFile}"
          "cache-secret:${cfg.cacheSecretFile}"
        ];
        # File perms / resource caps: per-slot VM RAM must fit inside
        # MemoryMax — bump together with fegies.ci.pool.memory.
        UMask = "0077";
        TasksMax = 512;
        MemoryHigh = "3G";
        MemoryMax = "4G";
        CapabilityBoundingSet = "";
        LimitNOFILE = 65536;
        RestrictAddressFamilies = [
          "AF_UNIX"
          "AF_INET"
          "AF_INET6"
          "AF_NETLINK"
        ];
        NoNewPrivileges = true;
        PrivateTmp = true;
        ProtectHome = true;
        ProtectSystem = "strict";
        ReadWritePaths = [
          "/run/fegies-ci-pool"
          "/var/lib/fegies-ci-pool"
        ];
        # /dev/kvm is required — PrivateDevices must stay off.
      };
    };

    # systemd does not auto-start template instances: `wantedBy` on the
    # `@.service` template only installs the template. Add one want link per
    # slot so the warm pool of N VMs comes up with the system.
    systemd.units = mkIf cfg.autostart (lib.listToAttrs (
      map
        (i: lib.nameValuePair "fegies-ci-pool@${toString i}.service" {
          wantedBy = [ "multi-user.target" ];
        })
        (lib.range 1 cfg.slots)
    ));

    systemd.services."fegies-ci-pool-reset" = {
      description = "Reset failed state of fegies-ci-pool@ slots (self-heal burned StartLimitBurst)";
      serviceConfig = {
        Type = "oneshot";
        ExecStart = "${resetScript}";
      };
    };

    systemd.timers."fegies-ci-pool-reset" = {
      description = "Periodically reset failed state of fegies-ci-pool@ slots";
      wantedBy = [ "timers.target" ];
      timerConfig = {
        Unit = "fegies-ci-pool-reset.service";
        OnBootSec = "5min";
        OnUnitActiveSec = "10min";
      };
    };

    # TODO: on-demand booting by watching the Forgejo task list (idle cost).
  };
}
