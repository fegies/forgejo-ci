# Per-repository attic binary cache (WORKSTREAM B).
#
# Runs atticd on host loopback (slirp maps 10.0.2.2 onto it for the job VMs).
# One cache per configured pool repo (names are the single source of truth —
# this module reads `config.fegies.ci.pool.repos` at eval, like the seed
# builder does); the `fegies-ci-attic-bootstrap` oneshot creates the caches
# and records each cache's PUBLIC key into ${keyFile}. Slot units then mint a
# short-lived, pattern-scoped pull/push token per repo at job launch time
# (lib/fegies-ci-dispatch fegies-ci-run) and put it into the VM seed; the guest
# turns the fields into substituters + a post-build push hook (modules/vm-image.nix).
#
# Host-header finding (verified against attic's source at the 26.11 pin's
# vendored commit 7a19204df10d606c5070e6bb72615c3461900c05):
#   * `restrict_host` (server/src/middleware.rs) compares the RAW `Host`
#     header byte-for-byte against `allowed-hosts`; empty list = allow all;
#     missing/invalid → 400, disallowed → 400. Entries must therefore spell
#     host AND port exactly like the client does ("127.0.0.1:4130",
#     "10.0.2.2:4130" — slirp forwards 10.0.2.2 to host loopback without
#     rewriting the Host header).
#   * `api-endpoint` is deliberately LEFT UNSET here: when missing, atticd
#     synthesizes the per-request API endpoint from the (allowed) Host
#     header, so host clients get http://127.0.0.1:4130/ and guests
#     http://10.0.2.2:4130/ — with a fixed api-endpoint one class of clients
#     would get unreachable URLs. The allowed-hosts pin keeps the synthesis
#     inside the two legitimate values.
{
  config,
  lib,
  pkgs,
  ...
}:

let
  cfg = config.fegies.ci.atticCache;

  listenHost = "127.0.0.1";
  listenAddr = "${listenHost}:${toString cfg.port}";

  # Host-side attic URL used by the bootstrap's `attic` CLI calls (see the
  # atticd `api-endpoint` note above why the client still works against
  # either Host).
  localUrl = "http://${listenAddr}";

  # NDJSON lines {"cache": "<repo>", "public_key": "<name>:<b64>"} — parsed
  # per line by the launcher (lib/fegies-ci-dispatch) to fill
  # nix_cache_public_key.
  defaultKeyFile = "/var/lib/fegies-attic/cache-keys";

  # The config atticadm signs tokens against. Same settings the atticd
  # service runs with (incl. the upstream module's chunking/storage defaults)
  # — mirrors upstream atticd.nix's atticadmShim, which always passes the
  # checked config; atticd.service runs the same file through --mode
  # check-config, so this copy stays validated transitively.
  atticadmConfigFile = (pkgs.formats.toml { }).generate "fegies-ci-atticd.toml" config.services.atticd.settings;

  # A build hook: without systemd-run (the upstream `atticd-atticadm`
  # wrapper spawns a transient unit — wrong shape for calling from inside a
  # hardened slot unit or a flake-check sandbox), this wrapper loads the
  # signing secret straight from the atticd env file per invocation. Same
  # contract: `atticd-atticadm make-token …`.
  admWrapper = pkgs.writeShellScriptBin "atticd-atticadm" ''
    set -eu
    # Anything this wrapper or atticadm might create stays private.
    umask 077
    # Caller-provided secret (bootstrap unit, tests) wins; else load it from
    # the attic environmentFile the way systemd's EnvironmentFile would:
    # strip an optional `export ` prefix, quotes and whitespace, keep the
    # last assignment. Refuse a symlink or non-regular secret file — the
    # secret is read directly by this wrapper (which runs as fegies-ci-pool
    # inside slot units), not via systemd's root-side EnvironmentFile.
    if [ -z "''${ATTIC_SERVER_TOKEN_RS256_SECRET_BASE64:-}" ]; then
      if [ -L '${cfg.secretFile}' ] || [ ! -f '${cfg.secretFile}' ]; then
        echo "fegies-ci-attic: secret file '${cfg.secretFile}' must be a regular file, not a symlink/directory" >&2
        exit 1
      fi
      secret="$(sed -n 's/^[[:space:]]*\(export[[:space:]]\{1,\}\)\{0,1\}ATTIC_SERVER_TOKEN_RS256_SECRET_BASE64[[:space:]]*=[[:space:]]*//p' '${cfg.secretFile}' | tail -n1 | tr -d '[:space:]"')"
      [ -n "$secret" ] || {
        echo "fegies-ci-attic: no ATTIC_SERVER_TOKEN_RS256_SECRET_BASE64 in '${cfg.secretFile}'" >&2
        exit 1
      }
      export ATTIC_SERVER_TOKEN_RS256_SECRET_BASE64="$secret"
    fi
    exec '${cfg.package}/bin/atticadm' -f '${atticadmConfigFile}' "$@"
  '';

  # Per-repo cache bootstrap. Idempotent: `attic cache info` succeeds for an
  # existing cache (create is only called when info 404s — atticd would
  # answer CacheAlreadyExists otherwise, which the attic CLI reports as an
  # error). Retention is only applied when the option sets it (default null:
  # time-based GC stays off, left for later tuning — see the bootstrap
  # comment at the `retention` branch).
  bootstrapScript = pkgs.writeShellScript "fegies-ci-attic-bootstrap" ''
    set -euo pipefail

    keys_file="$FEGIES_ATTIC_KEYS_FILE"
    base_url="$FEGIES_ATTIC_SERVER_URL"

    # attic CLI auth is config-file-based only (no --token flag): render a
    # throwaway client config with the 10-minute admin token.
    tmp="$(mktemp -d)"
    trap 'rm -rf "$tmp"' EXIT
    export XDG_CONFIG_HOME="$tmp"
    mkdir -p "$tmp/attic"
    chmod 700 "$tmp" "$tmp/attic"

    admin_token="$(
      "${admWrapper}/bin/atticd-atticadm" make-token \
        --sub fegies-ci-bootstrap --validity 10m \
        --pull '*' --push '*' \
        --create-cache '*' \
        --configure-cache '*' \
        --configure-cache-retention '*'
    )"

    cat > "$tmp/attic/config.toml" <<EOF
    default-server = "fleet"
    [servers.fleet]
    endpoint = "$base_url/"
    token = "$admin_token"
    EOF
    chmod 600 "$tmp/attic/config.toml"

    : > "$tmp/fresh.ndjson"
    for repo in $FEGIES_ATTIC_REPOS; do
      if ! attic cache info "$repo" >/dev/null 2>&1; then
        attic cache create "$repo" --public
      fi
      # `attic cache info` prints to STDERR (including the Public Key line —
      # parse tolerantly around the label); also surface it in the journal
      # for operators.
      info="$(attic cache info "$repo" 2>&1)"
      echo "fegies-ci-attic: cache info: $info" >&2
      public_key="$(printf '%s\n' "$info" | sed -n 's/^[[:space:]]*Public Key:[[:space:]]*//p' | head -n1)"
      if [ -n "$public_key" ]; then
        jq -cn --arg cache "$repo" --arg public_key "$public_key" \
          '{cache: $cache, public_key: $public_key}' >> "$tmp/fresh.ndjson"
      else
        echo "fegies-ci-attic: warning: no Public Key in 'attic cache info $repo' — keeping the previous entry, if any" >&2
      fi

      # Retention is opt-in (default OFF): an atticd prune deletes NARs
      # already referenced by a build — pick a period only once proven
      # against real CI keep-sets.
      if [ -n "''${FEGIES_ATTIC_RETENTION:-}" ]; then
        attic cache configure "$repo" --retention-period "$FEGIES_ATTIC_RETENTION"
      fi
    done

    # Merge: latest fresh entry per cache wins; caches no longer in the pool
    # keep their last recorded key (harmless, and survives a bootstrap run
    # that hit a hiccup on one repo).
    {
      if [ -s "$keys_file" ]; then
        cat "$keys_file"
      fi
      cat "$tmp/fresh.ndjson"
    } | jq -sr 'map(select((.cache // "") != "" and (.public_key | type == "string" and length > 0)))
                | group_by(.cache) | map(.[-1]) | sort_by(.cache) | .[]' \
      > "$tmp/keys.ndjson"

    install -m 0644 "$tmp/keys.ndjson" "$keys_file"
    echo "fegies-ci-attic: wrote $keys_file (jq -sr .cache → public_key NDJSON)"
  '';
in
{
  options.fegies.ci.atticCache = {
    enable = lib.mkEnableOption "the fleet attic binary cache (per-repo write scoping for the job VMs)";

    package = lib.mkPackageOption pkgs "attic-server" { };

    clientPackage = lib.mkPackageOption pkgs "attic-client" { };

    port = lib.mkOption {
      type = lib.types.port;
      default = 4130;
      description = "TCP port atticd listens on (host loopback; guests reach it via slirp). Must match `fegies.ci.pool.atticServerUrl`.";
    };

    secretFile = lib.mkOption {
      type = lib.types.path;
      description = ''
        Environment file with `ATTIC_SERVER_TOKEN_RS256_SECRET_BASE64` (the
        RS256 key atticd verifies and atticad signs tokens with). Same
        lifecycle as `fegies.ci.cacheServer.secretFile`: generate once with
        `openssl genrsa -traditional 4096 | base64 -w0`, rotate only together
        with a full token/recycle sweep.
      '';
    };

    storagePath = lib.mkOption {
      type = lib.types.path;
      default = "/var/lib/atticd/storage";
      description = ''
        Local storage directory. Default lives under the atticd service's
        StateDirectory (`/var/lib/atticd`, upstream module-owned), which keeps
        the upstream unit's ReadWritePaths/ProtectSystem wiring valid as-is.
      '';
    };

    databasePath = lib.mkOption {
      type = lib.types.path;
      default = "/var/lib/atticd/server.db";
      description = "Local sqlite database file (never in-memory — caches must survive atticd restarts). Also under the atticd StateDirectory.";
    };

    allowedHosts = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [
        "127.0.0.1:${toString cfg.port}"
        "10.0.2.2:${toString cfg.port}"
      ];
      description = ''
        Literal `Host` headers atticd accepts (atticd compares the raw header
        byte-for-byte against this list; empty would allow everything, do not
        relax). Guests send `10.0.2.2:<port>` through slirp; the host sends
        `127.0.0.1:<port>`.
      '';
    };

    repos = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = lib.unique (map (r: r.name) (config.fegies.ci.pool.repos or [ ]));
      defaultText = "the names of fegies.ci.pool.repos (single source of truth)";
      description = ''
        Caches to bootstrap (one per repo). Defaults to the pool's repo
        names; set explicitly only when adding caches the pool does not
        serve.
      '';
    };

    keyFile = lib.mkOption {
      type = lib.types.path;
      default = defaultKeyFile;
      description = ''
        NDJSON entries ({cache, public_key} objects, one per line) under the
        bootstrap unit's StateDirectory (`fegies-attic`); read by the slot
        units' registration to put `nix_cache_public_key` into the VM seed.
        Values are public by definition (nix.conf trust anchor), hence 0644.
      '';
    };

    retentionPeriod = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      example = "7d";
      description = ''
        Per-cache retention (`attic cache configure --retention-period`),
        OFF by default — atticd GC then never discards by age (zero is the
        global default anyway). Leave unset until real CI keep-sets prove a
        period; a PR-highly-referenceable NAR is still "not old enough".
      '';
    };

    admWrapper = lib.mkOption {
      type = lib.types.package;
      default = admWrapper;
      defaultText = "unit-safe atticd-atticadm wrapper (loads the secret env file per invocation; no systemd-run)";
      description = "atticd-atticadm make-token-compatible executable the slot launcher uses (jobTemplate.attic.adm).";
    };
  };

  config = lib.mkIf cfg.enable {
    assertions = [
      {
        # atticd only ever sees token-bound pull/push/create/… pattern
        # checks plus storage — all fine as a dynamic user; the only thing
        # we must NOT do is share the secret with more units than needed.
        assertion = cfg.retentionPeriod == null || cfg.repos != [ ];
        message = "fegies.ci.atticCache.retentionPeriod is set but fegies.ci.atticCache.repos is empty — no cache to apply it to.";
      }
      {
        # Repo names are passed to the bootstrap as a space-separated list
        # (FEGIES_ATTIC_REPOS, looped over unquoted by the shell) and used as
        # attic cache names — restrict them to the same charset pool.nix
        # enforces so no name can split into extra words/flags. A leading `-`
        # would be read as a flag by `attic cache info/create/configure` (e.g.
        # `-x`) — the first char must be alphanumeric/underscore (also the
        # pool's repo-name charset), so `-flag`-shaped names are rejected.
        assertion = lib.all (r: builtins.match "[a-zA-Z0-9_][a-zA-Z0-9_-]*" r != null) cfg.repos;
        message = "fegies.ci.atticCache.repos contains a name outside [a-zA-Z0-9_][a-zA-Z0-9_-]* (no leading `-`): (${lib.concatStringsSep ", " (lib.filter (r: builtins.match "[a-zA-Z0-9_][a-zA-Z0-9_-]*" r == null) cfg.repos)}).";
      }
    ];

    services.atticd = {
      enable = true;
      package = cfg.package;
      environmentFile = cfg.secretFile;
      settings = {
        listen = lib.mkDefault listenAddr;
        allowed-hosts = lib.mkDefault cfg.allowedHosts;
        # Above the nixpkgs module's mkDefault (priority 1000), below a user's
        # explicit assignment (priority 100).
        database.url = lib.mkOverride 900 "sqlite://${cfg.databasePath}?mode=rwc";
        storage = lib.mkOverride 900 {
          type = "local";
          path = cfg.storagePath;
        };
        # api-endpoint deliberately unset: atticd then synthesizes it from the
        # (allowed) Host header — 127.0.0.1:4130 for host clients, 10.0.2.2:4130
        # for the VMs — instead of baking one unreachable prefix in. A fixed
        # substituter-endpoint is equally unnecessary: the guests' substituters
        # line comes from the seed, not from atticd.
      };
    };

    users.users.fegies-ci-attic = {
      isSystemUser = true;
      group = "fegies-ci-attic";
    };
    users.groups.fegies-ci-attic = { };

    systemd.services.fegies-ci-attic-bootstrap = {
      description = "Fegies CI attic cache bootstrap (create per-repo caches, record public keys)";
      wantedBy = [ "multi-user.target" ];
      wants = [ "atticd.service" ];
      after = [ "network-online.target" "atticd.service" ];

      path = [
        cfg.clientPackage
        pkgs.jq
      ];

      environment = {
        FEGIES_ATTIC_REPOS = lib.concatStringsSep " " cfg.repos;
        FEGIES_ATTIC_SERVER_URL = localUrl;
        FEGIES_ATTIC_KEYS_FILE = cfg.keyFile;
        FEGIES_ATTIC_RETENTION = lib.optionalString (cfg.retentionPeriod != null) cfg.retentionPeriod;
      };

      serviceConfig = {
        Type = "oneshot";
        ExecStart = "${bootstrapScript}";
        # Everything the atticd DynamicUser exposes is chowned already; the
        # key file is (re)installed 0644 because fegies-ci-pool slot units
        # read it cross-user.
        User = "fegies-ci-attic";
        Group = "fegies-ci-attic";
        StateDirectory = "fegies-attic";
        # Same family as the cache-server unit (modules/cache-server.nix):
        # no devices/kvm, strict fs, no SIG-capabilities, loopback only.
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
        ReadWritePaths = [ "/var/lib/fegies-attic" ];
      };
    };
  };
}
