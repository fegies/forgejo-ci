# Host-generated cache-server + atticd secrets (first boot).
#
# By default the two long-lived cryptographic secrets — the Actions cache
# HMAC secret and the atticd RS256 signing key env file — are operator-
# provisioned (docs/PRODUCTION.md §1). Enabling `fegies.ci.secrets.enable`
# instead generates any missing file ON THE HOST at first boot, so manual
# generation becomes optional:
#
#   * `cacheSecretFile`  — `openssl rand -hex 32` (64 hex chars),
#                          root:root 0400;
#   * `atticSecretFile`  — env file `ATTIC_SERVER_TOKEN_RS256_SECRET_BASE64=`
#                          + `openssl genrsa -traditional 4096 | base64 -w0`,
#                          root:fegies-ci-pool 0440 (when that group exists —
#                          the attic `atticd-atticadm` admWrapper runs as
#                          `fegies-ci-pool` in slot units and reads the file
#                          with sed; atticd itself reads it as root via
#                          systemd EnvironmentFile).
#
# Generation is GENERATE-MISSING only: an existing regular non-empty file is
# never overwritten (an empty one, a symlink or a directory fails loud so a
# half-written operator file is not silently trusted and a redirected path is
# not trusted at all). Missing parent dirs are created 0700 root:root;
# existing dirs are never chmod/chowned. Rotation stays manual
# (delete the file → `systemctl restart fegies-ci-secrets-gen` → restart the
# consumers).
#
# The module sets `mkDefault` on the consumers' secret-file options
# (`fegies.ci.cacheServer.secretFile`, `fegies.ci.pool.cacheSecretFile`,
# `fegies.ci.atticCache.secretFile`) to the generated paths and asserts that
# the effective options equal the generated paths — so a user-set custom
# secret while `secrets.enable` is on is a clear eval-time error, not a
# silent mismatch.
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
    mkDefault
    types
    ;
  cfg = config.fegies.ci.secrets;

  secretsScript = pkgs.writeShellScript "fegies-ci-secrets-gen" ''
    set -euo pipefail

    state_dir=${lib.escapeShellArg cfg.stateDir}
    cache_secret=${lib.escapeShellArg cfg.cacheSecretFile}
    attic_env=${lib.escapeShellArg cfg.atticSecretFile}

    log() { echo "fegies-ci-secrets: $*" >&2; }

    # Create a missing directory 0700 root:root; an EXISTING directory is
    # left untouched (never chmod/chown an operator-chosen path such as
    # /tmp). Fails if the path exists and is not a directory.
    ensure_dir() {
      if [ -e "$1" ] || [ -L "$1" ]; then
        if [ ! -d "$1" ] || [ -L "$1" ]; then
          echo "fegies-ci-secrets: ERROR: '$1' exists and is not a directory — refusing to continue" >&2
          exit 1
        fi
      else
        install -d -m 0700 -o root -g root "$1"
      fi
    }

    ensure_dir "$state_dir"
    ensure_dir "$(dirname "$cache_secret")"
    ensure_dir "$(dirname "$attic_env")"

    # ── cache HMAC secret ───────────────────────────────────────────────
    if [ -e "$cache_secret" ] || [ -L "$cache_secret" ]; then
      if [ -L "$cache_secret" ] || [ ! -f "$cache_secret" ]; then
        echo "fegies-ci-secrets: ERROR: existing cache secret '$cache_secret' must be a regular file, not a symlink/directory" >&2
        exit 1
      fi
      if [ ! -s "$cache_secret" ]; then
        echo "fegies-ci-secrets: ERROR: existing cache secret '$cache_secret' is empty — remove it to regenerate" >&2
        exit 1
      fi
      log "cache secret exists ($cache_secret), keeping it"
    else
      tmp="$(mktemp "$(dirname "$cache_secret")/.cache-secret.XXXXXX")"
      trap 'rm -f "$tmp"' EXIT
      (umask 077; openssl rand -hex 32 > "$tmp")
      chown root:root "$tmp"
      chmod 0400 "$tmp"
      mv -f "$tmp" "$cache_secret"
      trap - EXIT
      log "generated cache secret ($cache_secret, 0400 root:root)"
    fi

    # ── atticd RS256 env file ───────────────────────────────────────────
    if [ -e "$attic_env" ] || [ -L "$attic_env" ]; then
      if [ -L "$attic_env" ] || [ ! -f "$attic_env" ]; then
        echo "fegies-ci-secrets: ERROR: existing attic secret '$attic_env' must be a regular file, not a symlink/directory" >&2
        exit 1
      fi
      if [ ! -s "$attic_env" ]; then
        echo "fegies-ci-secrets: ERROR: existing attic secret '$attic_env' is empty — remove it to regenerate" >&2
        exit 1
      fi
      log "attic secret exists ($attic_env), keeping it"
    else
      tmp="$(mktemp "$(dirname "$attic_env")/.atticd-env.XXXXXX")"
      trap 'rm -f "$tmp"' EXIT
      (umask 077; printf 'ATTIC_SERVER_TOKEN_RS256_SECRET_BASE64=%s\n' "$(openssl genrsa -traditional 4096 2>/dev/null | base64 -w0)" > "$tmp")
      chown root:root "$tmp"
      # admWrapper (modules/attic-cache.nix) runs as fegies-ci-pool inside slot
      # units and reads this file with sed — the group must be fegies-ci-pool
      # when that user/group exists (pool.nix creates it when pool.enable).
      if getent group fegies-ci-pool >/dev/null 2>&1; then
        chgrp fegies-ci-pool "$tmp"
        chmod 0440 "$tmp"
      else
        chmod 0400 "$tmp"
      fi
      mv -f "$tmp" "$attic_env"
      trap - EXIT
      log "generated attic secret ($attic_env, 0440 root:fegies-ci-pool if group exists)"
    fi

    log "done"
  '';
in
{
  options.fegies.ci.secrets = {
    enable = mkOption {
      type = types.bool;
      default = false;
      description = ''
        Generate missing cache-server HMAC secret + atticd RS256 secret on
        the host at first boot (`fegies-ci-secrets-gen.service`, oneshot,
        root). Existing files are never overwritten; rotation stays manual
        (delete the file, `systemctl restart fegies-ci-secrets-gen`, restart
        the consumers).
      '';
    };

    stateDir = mkOption {
      type = types.str;
      default = "/var/lib/fegies-ci-secrets";
      description = ''
        Directory holding the generated secret files (0700 root:root). The
        defaults of `cacheSecretFile` and `atticSecretFile` derive from it.
      '';
    };

    cacheSecretFile = mkOption {
      type = types.str;
      default = "${cfg.stateDir}/cache-secret";
      defaultText = lib.literalExpression "\"\${config.fegies.ci.secrets.stateDir}/cache-secret\"";
      description = ''
        Path of the generated cache HMAC secret (0400 root:root, 64 hex).
        Consumers' `fegies.ci.cacheServer.secretFile` and
        `fegies.ci.pool.cacheSecretFile` default to this when `enable` is
        on; they must equal it (asserted).
      '';
    };

    atticSecretFile = mkOption {
      type = types.str;
      default = "${cfg.stateDir}/atticd-env";
      defaultText = lib.literalExpression "\"\${config.fegies.ci.secrets.stateDir}/atticd-env\"";
      description = ''
        Path of the generated atticd env file
        (`ATTIC_SERVER_TOKEN_RS256_SECRET_BASE64=…`, 0440
        root:fegies-ci-pool when that group exists). Consumer
        `fegies.ci.atticCache.secretFile` defaults to this when `enable`
        is on; it must equal it (asserted).
      '';
    };
  };

  config = mkIf cfg.enable {
    assertions =
      let
        pool = config.fegies.ci.pool;
        cacheServer = config.fegies.ci.cacheServer;
        atticCache = config.fegies.ci.atticCache;
      in
      [
        {
          assertion =
            !(pool.enable or false)
            || (toString pool.cacheSecretFile == cfg.cacheSecretFile);
          message = ''
            fegies.ci.secrets.enable is on but fegies.ci.pool.cacheSecretFile
            (${toString (pool.cacheSecretFile or "")}) differs from
            fegies.ci.secrets.cacheSecretFile (${cfg.cacheSecretFile}).
            The generated secret lives at secrets.cacheSecretFile: remove the
            explicit pool.cacheSecretFile assignment, point
            fegies.ci.secrets.cacheSecretFile at your existing file, or
            disable fegies.ci.secrets.enable.
          '';
        }
        {
          assertion =
            !(cacheServer.enable or false)
            || (toString cacheServer.secretFile == cfg.cacheSecretFile);
          message = ''
            fegies.ci.secrets.enable is on but fegies.ci.cacheServer.secretFile
            (${toString (cacheServer.secretFile or "")}) differs from
            fegies.ci.secrets.cacheSecretFile (${cfg.cacheSecretFile}).
            The generated secret lives at secrets.cacheSecretFile: remove the
            explicit cacheServer.secretFile assignment, point
            fegies.ci.secrets.cacheSecretFile at your existing file, or
            disable fegies.ci.secrets.enable.
          '';
        }
        {
          assertion =
            !(atticCache.enable or false)
            || (toString atticCache.secretFile == cfg.atticSecretFile);
          message = ''
            fegies.ci.secrets.enable is on but fegies.ci.atticCache.secretFile
            (${toString (atticCache.secretFile or "")}) differs from
            fegies.ci.secrets.atticSecretFile (${cfg.atticSecretFile}).
            The generated secret lives at secrets.atticSecretFile: remove the
            explicit atticCache.secretFile assignment, point
            fegies.ci.secrets.atticSecretFile at your existing file, or
            disable fegies.ci.secrets.enable.
          '';
        }
      ];

    # Generated paths win as defaults; explicit user values still produce a
    # value, and the assertions above turn a mismatch into a clear error.
    fegies.ci.cacheServer.secretFile = mkDefault cfg.cacheSecretFile;
    fegies.ci.pool.cacheSecretFile = mkDefault cfg.cacheSecretFile;
    fegies.ci.atticCache.secretFile = mkDefault cfg.atticSecretFile;

    systemd.services.fegies-ci-secrets-gen = {
      description = "Fegies CI host secret generation (cache HMAC + atticd RS256 if missing)";
      wantedBy = [ "multi-user.target" ];
      # Runs after local filesystems are mounted; consumer units below order
      # after this oneshot and require it, so a failed generation blocks them.
      after = [ "local-fs.target" ];
      before = [
        "fegies-ci-cache-server.service"
        "fegies-ci-pool-dispatch.service"
        "atticd.service"
        "fegies-ci-attic-bootstrap.service"
        "fegies-ci-pool@.service"
      ];

      # Plain-shell script with explicit tool paths via PATH only.
      path = with pkgs; [
        openssl
        coreutils
        glibc
        gnugrep
        gnused
        gawk
      ];

      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        User = "root";
        Group = "root";
        ExecStart = "${secretsScript}";
        # No restart loop: a oneshot runs once; failures are visible in the
        # journal and block the consumers.
        UMask = "0077";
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
        # Needs CAP_CHOWN (root:root + fegies-ci-pool chown/chgrp) and
        # CAP_DAC_OVERRIDE / CAP_FOWNER for mktemp+mv into the 0700 dir and
        # reading existing root-owned files. No network/device caps.
        CapabilityBoundingSet = [
          "CAP_CHOWN"
          "CAP_DAC_OVERRIDE"
          "CAP_FOWNER"
        ];
      };
    };

    # Consumers: order + REQUIRE the generator so a failed generation blocks
    # them instead of racing an unwritten secret file (`wants` is a weak
    # dependency — systemd would start the consumer anyway once the failed
    # generator job finishes; `requires` refuses to start it and propagates
    # the failure). The generator is `before` them too, so the pair is
    # symmetric and survives either module being enabled alone.
    systemd.services.fegies-ci-cache-server = mkIf (config.fegies.ci.cacheServer.enable or false) {
      requires = [ "fegies-ci-secrets-gen.service" ];
      after = [ "fegies-ci-secrets-gen.service" ];
    };
    systemd.services.fegies-ci-pool-dispatch = mkIf (config.fegies.ci.pool.enable or false) {
      requires = [ "fegies-ci-secrets-gen.service" ];
      after = [ "fegies-ci-secrets-gen.service" ];
    };
    systemd.services."fegies-ci-pool@" = mkIf (config.fegies.ci.pool.enable or false) {
      requires = [ "fegies-ci-secrets-gen.service" ];
      after = [ "fegies-ci-secrets-gen.service" ];
    };
    systemd.services.fegies-ci-attic-bootstrap = mkIf (config.fegies.ci.atticCache.enable or false) {
      requires = [ "fegies-ci-secrets-gen.service" ];
      after = [ "fegies-ci-secrets-gen.service" ];
    };
    # atticd is defined by the nixpkgs services.atticd module (pulled in by
    # modules/attic-cache.nix when atticCache.enable); setting the attr here
    # merges with its definition (after/requires are list-merged).
    systemd.services.atticd = lib.mkIf (config.services.atticd.enable or false) {
      requires = [ "fegies-ci-secrets-gen.service" ];
      after = [ "fegies-ci-secrets-gen.service" ];
    };
  };
}
