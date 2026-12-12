# Host-side housekeeping: prune stale ephemeral runners.
#
# Ephemeral runners that never received a job linger in Forgejo until the
# server's own timeout (docs/PLAN.md §5). This module installs a timer-driven
# oneshot that consults the host-side registration ledger written by
# lib/fegies-ci-register.sh (Forgejo's runner list API exposes no registration
# timestamps) and deletes runners for it via DELETE /orgs/{org}/actions/
# runners/{id}. See lib/fegies-ci-prune.sh for the exact policy.
#
# Needs network + the runner token credential only — deliberately NO kvm or
# device access, unlike the pool slot units.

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
  pool = config.fegies.ci.pool;
  cfg = config.fegies.ci.pool.prune;

  pruneScript = ./../lib/fegies-ci-prune.sh;
in
{
  options.fegies.ci.pool.prune = {
    enable = mkOption {
      type = types.bool;
      default = true;
      description = ''
        Whether to install the fegies-ci-prune timer (stale ephemeral runner
        cleanup, ledger-driven — see lib/fegies-ci-prune.sh).
      '';
    };

    maxIdle = mkOption {
      type = types.str;
      default = "24h";
      description = ''
        Ledger age after which a still-registered runner is deleted. Accepts
        <n>{s,m,h,d}, e.g. "90s", "30m", "24h", "2d".
      '';
    };

    interval = mkOption {
      type = types.str;
      default = "30min";
      description = ''
        systemd timer interval (OnUnitActiveSec) between prune runs.
      '';
    };
  };

  config = mkIf (pool.enable && cfg.enable) {
    systemd.services."fegies-ci-prune" = {
      description = "Fegies CI prune stale ephemeral runners (ledger-driven)";
      wants = [ "network-online.target" ];
      after = [ "network-online.target" ];

      path = with pkgs; [
        curl
        jq
      ];

      environment = {
        FEGIES_FORGEJO_URL = pool.forgejo.url;
        FEGIES_ORG = pool.forgejo.org;
        FEGIES_MAX_AGE = cfg.maxIdle;
        # Same on-disk ledger the pool slot units append to.
        FEGIES_LEDGER_FILE = "/var/lib/fegies-ci-pool/registered-runners";
      };

      serviceConfig = {
        Type = "oneshot";
        ExecStart = "${pruneScript}";
        # Shares the pool's state user/LEDGER; the timer decides if/when this
        # runs, so no Restart (soft-fail inside the script instead).
        User = "fegies-ci-pool";
        Group = "fegies-ci-pool";
        StateDirectory = "fegies-ci-pool";
        LoadCredential = [ "runner-token:${pool.forgejo.runnerTokenFile}" ];
        UMask = "0077";
        NoNewPrivileges = true;
        PrivateTmp = true;
        ProtectHome = true;
        ProtectSystem = "strict";
        ProtectKernelTunables = true;
        ProtectKernelModules = true;
        ProtectKernelLogs = true;
        ProtectControlGroups = true;
        ProtectClock = true;
        ProtectHostname = true;
        RestrictSUIDSGID = true;
        CapabilityBoundingSet = "";
        LockPersonality = true;
        MemoryDenyWriteExecute = true;
        RestrictRealtime = true;
        RestrictAddressFamilies = [
          "AF_UNIX"
          "AF_INET"
          "AF_INET6"
          "AF_NETLINK"
        ];
        SystemCallFilter = "@system-service";
        ReadWritePaths = [ "/var/lib/fegies-ci-pool" ];
      };
    };

    systemd.timers."fegies-ci-prune" = {
      description = "Periodically prune stale fegies-ci ephemeral runners";
      wantedBy = [ "timers.target" ];
      timerConfig = {
        Unit = "fegies-ci-prune.service";
        OnBootSec = "5min";
        OnUnitActiveSec = cfg.interval;
      };
    };
  };
}
