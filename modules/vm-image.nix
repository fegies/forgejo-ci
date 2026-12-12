# Guest-side configuration of the per-job CI runner VM.
#
# This module is consumed by lib/mk-runner-image.nix inside a throwaway VM
# image; importing it on a real host is pointless. The VM performs exactly one
# job (forgejo-runner one-job, ephemeral semantics) and powers off afterwards.
#
# WORKSTREAM B. The runner unit owns the whole nix config for the job:
#
#   * `nix.daemon.enable = false` (supported by this pin,
#     nixos/modules/services/system/nix-daemon.nix). Without the daemon, nix
#     runs single-user inside the *invoking process* — the job's own
#     environment (root of the runner unit). That is what makes the
#     post-build push hook workable: NIX_CONF_DIR (our /run/fegies-ci/
#     nix-conf) is inherited by exactly the processes the unit + job spawn,
#     and post-build-hook runs *inside* the invoking nix process with the
#     job's env — no daemon boundary to cross to learn OUT_PATHS or to watch
#     GITHUB_EVENT_NAME.
#   * At boot, the seed's OPTIONAL attic fields
#     (nix_cache_url/token/name/public_key) turn into a full
#     /run/fegies-ci/nix-conf/nix.conf (substituters, trust keys,
#     post-build-hook) plus /run/fegies-ci/nix-push-hook.sh; missing attic
#     fields = "mirror/upstream only" (backward AND forward compatible).
#   * `http://10.0.2.2:4129` below is the CONVENTION of the parallel
#     nix-mirror workstream (host-side proxy on 4129, slirp gateway from the
#     guest). Nix falls back to the next substituter when it is absent, so
#     this remains safe until that module lands.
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
    concatStringsSep
    filterAttrs
    mkIf
    mkOption
    mkPackageOption
    optionalString
    toList
    mapAttrsToList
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

  # NIX_CONF_DIR REPLACES the whole config directory (there is no
  # directory-per-file include), so the boot-rendered nix.conf must carry
  # over every relevant system setting itself. Mirror `nix.settings`
  # (including this module's experimental-features) EXCEPT the
  # substituter/trust-key/hook lines, which the boot render owns entirely
  # (they depend on the seed and on ordering).
  nixConfInherited = pkgs.writeText "fegies-ci-nix-conf.inherited" (
    concatStringsSep "\n"
      (mapAttrsToList
        (k: v: "${k} = ${concatStringsSep " " (map toString (toList v))}")
        (filterAttrs
          (k: _: !builtins.elem k [
            "substituters"
            "extra-substituters"
            "trusted-public-keys"
            "extra-trusted-public-keys"
            "post-build-hook"
          ])
          config.nix.settings)
      )
    + optionalString (config.nix.extraOptions != "") "\n${config.nix.extraOptions}\n"
  );

  # The post-build hook logic (env-parametrized contract test target); the
  # boot script renders a wrapper that bakes the seed's attic values into
  # env + `exec`s this.
  pushHookScript = ./../lib/fegies-ci-nix-push-hook.sh;

  # Official cache.nixos.org signing key — copied EXACTLY from this pin's
  # nixos/modules/config/nix.nix (the NixOS module's own
  # `nix.settings.trusted-public-keys`; the same key NixOS ships to every
  # machine's /etc/nix/nix.conf). Not the garbled version floating around in
  # docs.
  upstreamCacheKey = "cache.nixos.org-1:6NCHdD59X431o0gWypbMrAURkbJ16ZPMQFGspcDShjY=";

  # Parallel workstream convention: a host-side nix mirror on port 4129,
  # reachable from the VM through slirp (10.0.2.2 → host loopback).
  mirrorUrl = "http://10.0.2.2:4129";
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

    # No nix daemon: builds/substitutions happen inside the invoking process
    # (the runner unit / job environment), which is what makes the per-job
    # NIX_CONF_DIR + post-build-hook design above work — the hook runs in the
    # job's own process env (so GITHUB_EVENT_NAME is visible and unsettable
    # only by the job itself) instead of under a shared daemon. Option exists
    # in this pin (nixos/modules/services/system/nix-daemon.nix).
    nix.daemon.enable = false;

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
      # The post-build-hook push target; unused (harmless) without attic seed
      # fields, but keeping the image sealed vs. per-seed-changing.
      ++ [ pkgs.attic-client ]
      ++ cfg.extraSystemPackages;

    # oneshot: seed → config → run exactly one job → poweroff.
    systemd.services.fegies-ci-runner = {
      description = "Fegies CI ephemeral Forgejo runner (one job, then poweroff)";
      wantedBy = [ "multi-user.target" ];
      wants = [ "network-online.target" ];
      after = [ "network-online.target" ];

      # The unit (and thereby every job process, host backend included) runs
      # with the boot-rendered nix.conf — substituters, trust keys and the
      # post-build push hook ours, nobody else's.
      environment.NIX_CONF_DIR = "/run/fegies-ci/nix-conf";

      # Tools the ExecStart/hook shell out to (findutils: xargs in the push
      # hook; systemd: poweroff).
      path = [
        pkgs.coreutils
        pkgs.gnused
        pkgs.findutils
        pkgs.jq
        pkgs.attic-client
        pkgs.systemd
      ];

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
          ATTIC_URL="$(jq -r '.nix_cache_url // empty' ${seed})"
          ATTIC_TOKEN="$(jq -r '.nix_cache_token // empty' ${seed})"
          ATTIC_NAME="$(jq -r '.nix_cache_name // empty' ${seed})"
          ATTIC_KEY="$(jq -r '.nix_cache_public_key // empty' ${seed})"
          jq -r .cache_secret ${seed} > "$state/cache-secret"
          chmod 600 "$state/cache-secret"

          # Attic fields are all-or-nothing: anything partial means the slot
          # could not mint the full attic config (e.g. missing public key) —
          # go mirror/upstream-only rather than half-trusted.
          if [ -z "$ATTIC_URL" ] || [ -z "$ATTIC_TOKEN" ] ||
             [ -z "$ATTIC_NAME" ] || [ -z "$ATTIC_KEY" ]; then
            if [ -n "$ATTIC_URL" ] || [ -n "$ATTIC_TOKEN" ] ||
               [ -n "$ATTIC_NAME" ] || [ -n "$ATTIC_KEY" ]; then
              echo "fegies-ci: seed carries partial attic config (missing" \
                "nix_cache_url/token/name/nix_cache_public_key) — mirror/upstream only" >&2
            fi
            ATTIC_URL="" ATTIC_TOKEN="" ATTIC_NAME="" ATTIC_KEY=""
          fi

          # The nix_cache_url doubles as the server base URL the hook uses
          # for its own attic client config; only pass the attic fields
          # through when the URL really encodes /<cache>.
          if [ -n "$ATTIC_URL" ]; then
            if [[ "$ATTIC_URL" == */"$ATTIC_NAME" ]]; then
              ATTIC_SERVER_URL="''${ATTIC_URL%/*}"
              export ATTIC_SERVER_URL
              export ATTIC_TOKEN ATTIC_NAME
            else
              echo "fegies-ci: attic url '$ATTIC_URL' does not encode cache '/$ATTIC_NAME' — mirror/upstream only" >&2
              ATTIC_URL="" ATTIC_TOKEN="" ATTIC_NAME="" ATTIC_KEY=""
            fi
          fi

          config="$state/runner-config.yaml"
          sed \
            -e "s|__FORGEJO_URL__|''${FORGEJO_URL}|g" \
            -e "s|__RUNNER_UUID__|''${RUNNER_UUID}|g" \
            -e "s|__RUNNER_TOKEN__|''${RUNNER_TOKEN}|g" \
            -e "s|__CACHE_URL__|''${CACHE_URL}|g" \
            ${runnerConfigTemplate} > "$config"
          chmod 600 "$config"

          # --- nix.conf (this unit sets NIX_CONF_DIR=/run/fegies-ci/nix-conf) ---
          # Order: attic first (most local), then the fleet nix mirror, then
          # upstream — build outputs resolve to the newest provenance first.
          mkdir -p "$state/nix-conf"
          {
            cat ${nixConfInherited}
            if [ -n "$ATTIC_URL" ]; then
              printf 'substituters = %s ${mirrorUrl} https://cache.nixos.org\n' "$ATTIC_URL"
              printf 'trusted-public-keys = %s ${upstreamCacheKey}\n' "$ATTIC_KEY"
              printf 'post-build-hook = %s\n' "$state/nix-push-hook.sh"
            else
              printf 'substituters = ${mirrorUrl} https://cache.nixos.org\n'
              printf 'trusted-public-keys = ${upstreamCacheKey}\n'
            fi
          } > "$state/nix-conf/nix.conf"
          chmod 600 "$state/nix-conf/nix.conf"

          # The post-build hook wrapper only exists when attic is actually
          # configured (a missing file + missing post-build-hook line are the
          # same no-op condition for nix), and carries the attic env with
          # printf %q-style quoting.
          if [ -n "$ATTIC_URL" ]; then
            {
              echo '#!/run/current-system/sw/bin/bash'
              echo "set -uo pipefail"
              printf 'FEGIES_ATTIC_CACHE=%q\n' "$ATTIC_NAME"
              printf 'FEGIES_ATTIC_SERVER_URL=%q\n' "$ATTIC_SERVER_URL"
              printf 'FEGIES_ATTIC_TOKEN=%q\n' "$ATTIC_TOKEN"
              echo 'export FEGIES_ATTIC_CACHE FEGIES_ATTIC_SERVER_URL FEGIES_ATTIC_TOKEN'
              echo "exec ${pushHookScript}"
            } > "$state/nix-push-hook.sh"
            chmod 700 "$state/nix-push-hook.sh"
          fi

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
