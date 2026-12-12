# Persistent host-side Actions cache server shared by all per-job runner VMs.
#
# The runners' in-VM cache *proxy* forwards to this server, signing requests
# with a shared HMAC secret (`cacheSecretFile`). Jobs only ever see a one-time
# ACTIONS_CACHE_URL for the proxy; the secret never reaches job processes.
# Server-side scoping (per repository, PR write isolation) and retention
# (7d unused / 30d absolute) are built into forgejo-runner.
#
# NOTE: untested scaffold (2026-12-12) — see docs/PLAN.md §6 before use.
# TODO(verify): bind address of `cache-server` (guest VMs reach the host via
# the slirp gateway 10.0.2.2 → host loopback; if it binds all interfaces, a
# host firewall rule limiting inbound :port keeps it private).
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
    mkPackageOption
    types
    ;
  cfg = config.fegies.ci.cacheServer;

  settingsFormat = pkgs.formats.yaml { };

  configFile = settingsFormat.generate "fegies-ci-cache-server.yaml" {
    cache = {
      dir = "/var/lib/fegies-ci-cache";
      port = cfg.port;
      # The default binds all interfaces (checked against runner v13.3.0); the
      # fleet cache must not be reachable from the LAN. Guests reach it anyway
      # because slirp maps 10.0.2.2 onto host loopback.
      host = "127.0.0.1";
      # systemd LoadCredential mount; read by the runner at start-up.
      secret_url = "file:$CREDENTIALS_DIRECTORY/cache-secret";
    };
  };
in
{
  options.fegies.ci.cacheServer = {
    enable = lib.mkEnableOption "the fleet-wide Forgejo Actions cache server";

    package = mkPackageOption pkgs "forgejo-runner" { };

    port = mkOption {
      type = types.port;
      default = 4127;
      description = "TCP port the cache server listens on.";
    };

    secretFile = mkOption {
      type = types.path;
      description = ''
        File containing the shared HMAC secret. Must match what
        `fegies.ci.pool.cacheSecretFile` feeds into the runner VMs.
        Generate once, e.g.: `openssl rand -hex 32`.
      '';
    };
  };

  config = mkIf cfg.enable {
    users.users.fegies-ci-cache = {
      isSystemUser = true;
      group = "fegies-ci-cache";
    };
    users.groups.fegies-ci-cache = { };

    systemd.services.fegies-ci-cache-server = {
      description = "Fegies CI Forgejo Actions cache server";
      wantedBy = [ "multi-user.target" ];
      wants = [ "network-online.target" ];
      after = [ "network-online.target" ];

      environment.HOME = "/var/lib/fegies-ci-cache";

      serviceConfig = {
        Type = "simple";
        ExecStart = "${lib.getExe cfg.package} cache-server --config ${configFile}";
        Restart = "on-failure";
        RestartSec = "5s";
        User = "fegies-ci-cache";
        Group = "fegies-ci-cache";
        StateDirectory = "fegies-ci-cache";
        LoadCredential = [ "cache-secret:${cfg.secretFile}" ];
        NoNewPrivileges = true;
        PrivateTmp = true;
        ProtectHome = true;
        ProtectSystem = "strict";
        ProtectKernelTunables = true;
        ProtectKernelLogs = true;
        ProtectControlGroups = true;
        ProtectClock = true;
        ProtectHostname = true;
        RestrictSUIDSGID = true;
        CapabilityBoundingSet = "";
        UMask = "0077";
        RestrictAddressFamilies = [
          "AF_INET"
          "AF_INET6"
        ];
      };
    };
  };
}
