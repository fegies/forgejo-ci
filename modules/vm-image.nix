# Guest-side configuration of the per-job CI runner VM.
#
# This module is consumed by lib/mk-runner-image.nix inside a throwaway VM
# image; importing it on a real host is pointless. The VM performs exactly one
# job (forgejo-runner one-job, ephemeral semantics) and powers off afterwards.
#
# NOTE: guest config exercised end-to-end by the e2e harness (boot → seed
# read → config render → runner poll → poweroff; see docs/PLAN.md §7);
# executing a REAL Forgejo task (`one-job` receiving a job) remains a §7 gate.
{
  config,
  lib,
  pkgs,
  ...
}:

let
  inherit (lib)
    concatMapStrings
    mkIf
    mkOption
    mkPackageOption
    types
    ;
  cfg = config.fegies.ci.runnerVm;

  seed = "/sys/firmware/qemu_fw_cfg/by_name/${cfg.seedName}/raw";

  # Static runner config; the runtime values (fetch URL) come from the fw_cfg
  # seed and are substituted at boot. Everything sensitive lives under /run
  # (tmpfs, mode 0600).
  runnerConfigTemplate = pkgs.writeText "fegies-ci-runner-config.yaml" ''
    runner:
      labels:
${concatMapStrings (label: "        - ${label}\n") cfg.labels}
      timeout: ${cfg.timeout}
      fetch_interval: ${cfg.fetchInterval}
    server:
      connections:
        forgejo:
          url: __FORGEJO_URL__
          uuid: __RUNNER_UUID__
          token: __RUNNER_TOKEN__
    cache:
      enabled: ${if cfg.cacheEnabled then "true" else "false"}
      external_server: __CACHE_URL__
      # runner 13.x only resolves a `file:` URL here — a bare path fails with
      # "unsupported secret URL" and silently disables the cache.
      secret_url: file:/run/fegies-ci/cache-secret
  '';
in
{
  options.fegies.ci.runnerVm = {
    enable = lib.mkEnableOption "per-job CI runner behavior (ephemeral Forgejo runner in a disposable VM)";

    package = mkPackageOption pkgs "forgejo-runner" { };

    seedName = mkOption {
      type = types.str;
      default = "opt/org.fegies/ci-seed";
      description = "fw_cfg name under which the pool injects the seed JSON (forgejo_url, uuid, token, cache_url, cache_secret).";
    };

    labels = mkOption {
      type = types.listOf types.str;
      default = [ "nixos-kvm:host" ];
      description = ''
        Backend labels this VM declares to Forgejo. Workflows dispatch on these
        via `runs-on`. The `host` backend runs steps directly in this VM.
      '';
    };

    timeout = mkOption {
      type = types.str;
      default = "2h";
      description = "Per-job timeout. Must stay below the pool slot's RuntimeMaxSec.";
    };

    fetchInterval = mkOption {
      type = types.str;
      default = "3s";
      description = "How often the idle VM polls Forgejo for a job.";
    };

    cacheEnabled = mkOption {
      type = types.bool;
      default = true;
      description = "Whether jobs get access to the fleet's Actions cache via the in-VM proxy.";
    };

    extraSystemPackages = mkOption {
      type = types.listOf types.package;
      default = [ ];
      description = "Extra packages jobs may rely on inside the VM.";
    };
  };

  config = mkIf cfg.enable {
    boot = {
      growPartition = true;
      loader.grub = {
        enable = true;
        device = lib.mkDefault "/dev/vda";
      };
      # Boot unattended on serial console; the pool runs qemu -nographic.
      loader.timeout = lib.mkDefault 0;
      kernelParams = [ "console=ttyS0" ];
      # NixOS VM tests inside the job need nested KVM; load both host-arch
      # candidates (the one not matching simply fails to modprobe).
      kernelModules = [
        "kvm-amd"
        "kvm-intel"
      ];
    };

    fileSystems."/" = {
      device = "/dev/disk/by-label/nixos";
      fsType = "ext4";
    };

    # VM images from this module start at this baseline.
    system.stateVersion = lib.mkDefault "26.11";

    # Graceful shutdown from the host via qemu-guest-agent.
    services.qemuGuest.enable = true;

    # Jobs build with the project's flakes; dependencies come from the
    # read-only public binary cache (no credentials involved).
    nix.settings.experimental-features = [
      "nix-command"
      "flakes"
    ];

    environment.systemPackages =
      # Mirror services.forgejo-runner's hostPackages: what host-backend jobs
      # and GH-compatible actions expect to find.
      (with pkgs; [
        bash
        coreutils
        curl
        gawk
        git
        gnused
        jq
        nodejs
        wget
      ])
      ++ cfg.extraSystemPackages;

    # oneshot: seed → config → run exactly one job → poweroff.
    systemd.services.fegies-ci-runner = {
      description = "Fegies CI ephemeral Forgejo runner (one job, then poweroff)";
      wantedBy = [ "multi-user.target" ];
      wants = [ "network-online.target" ];
      after = [ "network-online.target" ];

      serviceConfig = {
        Type = "oneshot";
        ExecStart = pkgs.writeShellScript "fegies-ci-runner" ''
          set -euo pipefail

          state=/run/fegies-ci
          mkdir -p "$state"
          chmod 700 "$state"

          if [[ ! -e ${seed} ]]; then
            echo "fegies-ci: fw_cfg seed '${cfg.seedName}' missing — aborting" >&2
            exit 1
          fi

          FORGEJO_URL="$(jq -r .forgejo_url ${seed})"
          RUNNER_UUID="$(jq -r .uuid ${seed})"
          RUNNER_TOKEN="$(jq -r .token ${seed})"
          CACHE_URL="$(jq -r .cache_url ${seed})"
          jq -r .cache_secret ${seed} > "$state/cache-secret"
          chmod 600 "$state/cache-secret"

          config="$state/runner-config.yaml"
          sed \
            -e "s|__FORGEJO_URL__|''${FORGEJO_URL}|g" \
            -e "s|__RUNNER_UUID__|''${RUNNER_UUID}|g" \
            -e "s|__RUNNER_TOKEN__|''${RUNNER_TOKEN}|g" \
            -e "s|__CACHE_URL__|''${CACHE_URL}|g" \
            ${runnerConfigTemplate} > "$config"
          chmod 600 "$config"

          set +e
          # --wait: poll until a job is assigned (idle slots are eventually
          # recycled by the pool's RuntimeMaxSec).
          ${lib.getExe cfg.package} one-job --wait --config "$config"
          rc=$?
          set -e

          # One job done (or failed) — the ephemeral runner is gone either way.
          systemctl --no-block poweroff || true
          exit $rc
        '';
        # Waiting for a job to be offered must not look like a hang.
        TimeoutStartSec = "0";
        RuntimeDirectory = "fegies-ci";
        # Belt-and-braces poweroff: ExecStopPost runs even when the runner
        # script itself fails early (e.g. missing fw_cfg seed) — otherwise the
        # slot VM hangs until the host's RuntimeMaxSec kills it.
        ExecStopPost = "${pkgs.systemd}/bin/systemctl --no-block poweroff";
      };
    };
  };
}
