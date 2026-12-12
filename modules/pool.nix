# Host-side pool of per-job runner VMs.
#
# Each slot (systemd template instance) registers an *ephemeral* Forgejo
# runner via the v15 HTTP API, boots a per-job VM with that seed, and recycles
# once the VM exits (Forgejo de-registers the runner server-side after the job).
#
# The org API token never leaves the host: it enters the unit via
# LoadCredential and its only consumer is the registration curl.
#
# NOTE: untested scaffold (2026-12-12) — see docs/PLAN.md §6 before use.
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

  bootSlot = pkgs.writeShellScript "fegies-ci-pool-slot" ''
    set -euo pipefail

    slot="$1"

    workdir=/run/fegies-ci-pool
    mkdir -p "$workdir"
    chmod 700 "$workdir"

    # --- 1. Register an ephemeral runner for this VM -------------------------
    # POST /orgs/{org}/actions/runners {name, ephemeral: true} -> {uuid, token}
    response="$(
      curl -sSf -X POST \
        -H "Authorization: token $(<"$CREDENTIALS_DIRECTORY/runner-token")" \
        -H "Content-Type: application/json" \
        -H "Accept: application/json" \
        --data '{"name":"fegies-ci-slot-'"$slot"'","description":"fegies-ci per-job VM (ephemeral)","ephemeral":true}' \
        "${cfg.forgejo.url}/api/v1/orgs/${cfg.forgejo.org}/actions/runners"
    )"

    seed="$workdir/seed-$slot.json"
    jq -n \
      --arg forgejo_url "${cfg.forgejo.url}" \
      --arg uuid "$(jq -r .uuid <<<"$response")" \
      --arg token "$(jq -r .token <<<"$response")" \
      --arg cache_url "${cfg.cacheServerUrl}" \
      --arg cache_secret "$(cat "$CREDENTIALS_DIRECTORY/cache-secret")" \
      '{forgejo_url: $forgejo_url, uuid: $uuid, token: $token, cache_url: $cache_url, cache_secret: $cache_secret}' \
      > "$seed"
    chmod 600 "$seed"

    # --- 2. Boot the VM with the seed ----------------------------------------
    # Fresh qcow2 overlay on the shared read-only base: per-job disk state is
    # discarded with the overlay. The overlay lives on the persistent state
    # dir (NOT /run) — job build output must not consume tmpfs/RAM.
    overlay=/var/lib/fegies-ci-pool/overlay-$slot.qcow2
    rm -f "$overlay"
    ${lib.getExe' cfg.qemuPackage "qemu-img"} create \
      -f qcow2 -F qcow2 \
      -b ${cfg.image}/nixos.qcow2 \
      "$overlay" \
      "${cfg.diskSize}"

    exec ${cfg.qemuPackage}/bin/qemu-system-x86_64 \
      -enable-kvm \
      -cpu ${cfg.cpu} \
      -smp ${toString cfg.cpus} \
      -m ${toString cfg.memory} \
      -name "fegies-ci-slot-$slot" \
      -drive file="$overlay",if=virtio,format=qcow2 \
      -nic user,model=virtio-net-pci \
      -fw_cfg "name=opt/org.fegies/ci-seed,file=$seed" \
      -nographic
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

    image = mkOption {
      type = types.package;
      description = ''
        Runner VM image, e.g. `fegies-ci.lib.mkRunnerImage { }`. Must contain a
        `disk.qcow2` (see lib/mk-runner-image.nix).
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

      unitConfig = {
        # A fail-loop (e.g. bad token) must not hammer the Forgejo API.
        StartLimitIntervalSec = 300;
        StartLimitBurst = 5;
      };

      serviceConfig = {
        Type = "simple";
        ExecStart = "${bootSlot} %i";
        Restart = "always";
        RestartSec = "10s";
        # Idle VMs poll forever; recycle the slot so fresh runner config and
        # image version get picked up. Must exceed the VM's `timeout` option
        # (2h) with headroom for job startup.
        RuntimeMaxSec = "4h";
        User = "fegies-ci-pool";
        Group = "fegies-ci-pool";
        StateDirectory = "fegies-ci-pool";
        RuntimeDirectory = "fegies-ci-pool";
        LoadCredential = [
          "runner-token:${cfg.forgejo.runnerTokenFile}"
          "cache-secret:${cfg.cacheSecretFile}"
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

    # TODO: timer to prune stale ephemeral runners that never received a job
    # (GET /orgs/fegies/actions/runners, filter ephemeral & old, DELETE).
    # TODO: on-demand booting by watching the Forgejo task list (idle cost).
  };
}
