# Host-side nginx pull-through mirror of `https://cache.nixos.org` for the
# per-job runner VM fleet.
#
# ── GUEST-SIDE CONTRACT (read this first) ──────────────────────────────── #
# The runner VMs (guest side, a *different* module/workstream) substitute
# from this mirror at
#
#     http://10.0.2.2:<port>          # default: http://10.0.2.2:4129
#
# `10.0.2.2` is QEMU slirp's gateway address: guest traffic there is NAT'ed
# to the *host's* loopback, where the vhost below listens (127.0.0.1 only).
# The URL is exported as the read-only option
# `fegies.ci.nixMirror.mirrorUrl`; do NOT hand-write the address anywhere
# else. Changing `fegies.ci.nixMirror.port` without re-rendering the guest
# `nix.conf` (runner VM module) breaks every job silently.
#
# This file wires ONLY the host side — guest substituter config is not here.
#
# ── Design notes ───────────────────────────────────────────────────────── #
# * Byte-passthrough: nginx `proxy_cache` in front of the origin; responses —
#   including `.narinfo` signatures — are cached and served untouched. No
#   secret, no key material, no access to /nix or any other cache: guests
#   verify substitutions with their own signature checks.
# * `proxy_cache_lock on` collapses the thundering herd when N VMs ask for
#   the same narinfo in lockstep: one origin fetch fills the cache and the
#   waiters are served from it.
# * Per-URI TTL pattern:
#     /nar/*            200 → 365d  (content-addressed NAR = near-immutable;
#                        upstream Cache-Control/Expires passthrough wins)
#     *.narinfo         200 → 24h   (hash-prefixed name = immutable)
#                       404 → 60s   (negative caching, so a missing narinfo
#                        doesn't retry-storm the origin across the fleet)
#     /nix-cache-info   200 → 60s   (fields pass through untouched, keeping
#                        the origin's `Priority: 40` semantics)
#     everything else   plain uncached passthrough.
# * Same systemd-hardening family as modules/cache-server.nix: dedicated
#   user, loopback bind, UMask 0077, Protect*, RestrictAddressFamilies,
#   empty CapabilityBoundingSet, StateDirectory — and no access to /nix.
# * The nginx config is generated statically (pkgs.writeText) so flake
#   checks can `nginx -t` it offline; every writable path (pid, cache
#   dir) is RELATIVE to nginx's `-p` prefix, so the identical file runs
#   from /var/lib (StateDirectory) and from throwaway test prefixes.
#
# TODO(later phases):
#  - the upstream is resolved statically (getaddrinfo at unit start);
#    `systemctl restart` picks up DNS changes. Swap in a `resolver` block
#    only if this ever bites.
#  - NARs bigger than nginx's temp-file budget (default 1 GiB) stream
#    through uncached; raise `proxy_max_temp_file_size` if the footprint
#    profile demands caching them.
#  - `mirrorFlakeRegistry` mirrors only the registry JSON; the `github:`
#    fetches its entries reference still go directly from the guest (nix
#    resolves `github:` specs itself). Full registry mirroring would need
#    nix-side config and is out of scope.
#  - TLS verification uses the nixpkgs CA bundle; pinning a custom CA for a
#    self-hosted origin would need an extra option.
#  - Abuse hardening: plain HTTP is only accepted for a loopback upstream
#    (asserted below; tests use `http://127.0.0.1:<port>`), the catch-all
#    `location /` is GET/HEAD-only (`limit_except`), and 4xx/5xx responses
#    are journal-logged while 2xx/3xx cache traffic stays silent. No
#    per-IP `limit_req`: every guest reaches the mirror from the same
#    slirp NAT address (10.0.2.2 → host loopback), so a per-IP bucket is a
#    single shared fleet bucket; legit `nix` fetches narinfo for hundreds
#    of deps in parallel and a tight bucket risks breaking heavy builds.
#    If a runaway loop ever shows up, throttle the guest's nix, not here.
{
  config,
  lib,
  pkgs,
  ...
}:

let
  inherit (lib)
    elemAt
    mkEnableOption
    mkIf
    mkMerge
    mkOption
    optionalString
    types
    ;

  cfg = config.fegies.ci.nixMirror;

  # ── GUEST-SIDE CONTRACT ── single source of truth for the URL the runner
  # VMs substitute from (slirp maps 10.0.2.2 onto the host's loopback).
  mirrorUrl = "http://10.0.2.2:${toString cfg.port}";

  # Only meaningful with `mirrorFlakeRegistry = true`: the optional second
  # vhost serves the global flake registry JSON from the +1 port.
  flakeRegistryUrl = "http://10.0.2.2:${toString (cfg.port + 1)}/flake-registry.json";

  # Everything writable lives under the StateDirectory at runtime; in the
  # generated config the paths stay relative and are anchored by `-p`.
  stateDir = "/var/lib/fegies-ci-nix-mirror";

  # host[:port] of an upstream URL — used as the proxied Host header and as
  # the TLS SNI name. A *static* proxy_pass is resolved once at nginx startup
  # (getaddrinfo), which is intentional; see the TODO above.
  upstreamHostOf =
    url:
    let
      m = builtins.match "(https?)://([^/?]+)(/?)?" url;
    in
    if m == null then
      throw
        "fegies.ci.nixMirror upstreams must be plain scheme://host[:port] URLs (no path), got: ${url}"
    else
      elemAt m 1;

  upstreamHost = upstreamHostOf cfg.upstream;
  registryUpstreamHost = upstreamHostOf cfg.flakeRegistryUpstream;

  # Plain `http://` is only tolerated for a loopback origin: only
  # 127.0.0.1, localhost or [::1] (with or without a port) are accepted
  # (the offline flake checks and tests point at a local stub). Anything
  # else would ship a guest-reachable mirror's origin traffic in clear text.
  isLoopbackHttpUpstream =
    url:
    let
      # host[:port] without any path/query (same shape upstreamHostOf
      # enforces), then compare the host literally — no ERE escapes needed.
      m = builtins.match "[Hh][Tt][Tt][Pp]://([^/?#]+)/?" url;
      authority = if m == null then "" else elemAt m 0;
    in
    authority == "127.0.0.1"
    || lib.hasPrefix "127.0.0.1:" authority
    || authority == "localhost"
    || lib.hasPrefix "localhost:" authority
    || authority == "[::1]"
    || lib.hasPrefix "[::1]:" authority;

  caBundle = "${pkgs.cacert}/etc/ssl/certs/ca-bundle.crt";

  configFile = pkgs.writeText "fegies-ci-nix-mirror.conf" ''
    # Generated by modules/nix-mirror.nix — do not edit.
    # All writable paths (pid, cache, temp dirs) are relative to nginx's
    # --prefix: production runs with -p ${stateDir}
    # (systemd StateDirectory), the flake checks use throwaway prefixes.

    pid nginx.pid;
    error_log stderr warn;

    events {
        worker_connections 4096;
    }

    http {
        server_tokens off;

        # Successful cache traffic is not worth a journal line per request
        # (a full mirror fill is thousands of 200/304 hits), but 4xx/5xx
        # responses MUST be observable: a runaway guest loop hammering an
        # unknown path or a broken upstream shows up as a stream of
        # non-2xx/3xx lines. The `map` feeds nginx's conditional access log.
        map $status $fegies_log_error {
            ~^[23] 0;
            default 1;
        }
        log_format fegies_error '$remote_addr "$request" $status '
                                 '$body_bytes_sent "$http_user_agent" '
                                 'cache=$upstream_cache_status '
                                 'host="$host"';
        access_log stderr fegies_error if=$fegies_log_error;

        proxy_http_version 1.1;
        proxy_set_header Host ${upstreamHost};
        # Fresh TCP connection per origin request (no keepalive pool).
        proxy_set_header Connection "";
        # Cache and serve identity-encoded bodies only: a client that asked
        # for gzip must not fill the cache with an encoded body that a
        # non-decompressing client (nix) would then fetch verbatim.
        proxy_set_header Accept-Encoding "";

        # TLS to the origin: SNI carries the upstream name, chain verified.
        proxy_ssl_server_name on;
        proxy_ssl_name ${upstreamHost};
        proxy_ssl_protocols TLSv1.2 TLSv1.3;
        proxy_ssl_verify on;
        proxy_ssl_trusted_certificate ${caBundle};
        proxy_ssl_verify_depth 2;

        # N VMs asking for the same narinfo concurrently: exactly one origin
        # fetch fills the cache; the waiters are served from it.
        proxy_cache_lock on;

        # CI mirror: prefer a slightly stale entry over hammering an origin
        # that is currently erroring or timing out.
        proxy_cache_use_stale error timeout http_500 http_502 http_503 http_504;

        # Debuggable through the guest: MISS / HIT / EXPIRED / ... .
        add_header X-Fegies-Nix-Cache $upstream_cache_status always;

        proxy_cache_path cache/
                        levels=1:2
                        keys_zone=fegies-nix-cache:64m
                        max_size=${cfg.maxCacheSize}
                        inactive=90d
                        use_temp_path=off;

        server {
            # Loopback only — guests reach it via slirp (10.0.2.2 → here).
            listen 127.0.0.1:${toString cfg.port};
            server_name _;

            # Unknown paths push straight through, uncached. Read-only:
            # nested nix fetches are GET/HEAD only, so anything else
            # (POST/PUT/DELETE…) is denied here instead of being proxied to
            # the origin (no abuse amplification, no request smuggling).
            location / {
                limit_except GET HEAD {
                    deny all;
                }
                proxy_pass ${cfg.upstream};
                proxy_cache off;
            }

            # StoreDir / WantMassQuery / Priority — passed through so the
            # origin's Priority: 40 semantics reach the guests. Short TTL:
            # the file is tiny and policy must refresh quickly.
            location = /nix-cache-info {
                proxy_pass ${cfg.upstream};
                proxy_cache fegies-nix-cache;
                proxy_cache_valid 200 1m;
                # The 60 s answer here is ours, not the origin's.
                proxy_ignore_headers Cache-Control Expires;
            }

            # narinfo lookups are the herd path.
            location ~ \.narinfo$ {
                limit_except GET HEAD {
                    deny all;
                }
                proxy_pass ${cfg.upstream};
                proxy_cache fegies-nix-cache;
                # The content hash is embedded in the name ⇒ immutable.
                proxy_cache_valid 200 24h;
                # Negative caching: a 404 must not fan out to the origin for
                # every retry while the fleet churns on the same path.
                proxy_cache_valid 404 1m;
                # narinfo names embed the content hash, so these TTLs are
                # authoritative regardless of what the origin sends.
                proxy_ignore_headers Cache-Control Expires;
            }

            # NAR blob fetches — near-immutable (the URL carries the store
            # path's content hash). The origin's own Cache-Control/Expires
            # passes through and wins when it is present.
            location /nar/ {
                limit_except GET HEAD {
                    deny all;
                }
                proxy_pass ${cfg.upstream};
                proxy_cache fegies-nix-cache;
                proxy_cache_valid 200 365d;
            }
        }
${optionalString cfg.mirrorFlakeRegistry ''
        # ── Optional second vhost: global flake registry mirror ──
        # Serves the registry JSON (priority semantics and TTLs unchanged —
        # the origin is authoritative; this only shaves the fetch latency).
        # The `github:` fetches inside the JSON still leave the guest
        # directly; see the TODO in the module header.
        server {
            listen 127.0.0.1:${toString (cfg.port + 1)};
            server_name _;

            location = /flake-registry.json {
                limit_except GET HEAD {
                    deny all;
                }
                proxy_pass ${cfg.flakeRegistryUpstream};
                proxy_set_header Host ${registryUpstreamHost};
                proxy_ssl_name ${registryUpstreamHost};
                proxy_cache fegies-nix-cache;
                proxy_cache_valid 200 1h;
            }

            # This vhost exists only for the registry JSON.
            location / {
                return 404;
            }
        }
''}
    }
  '';
in
{
  options.fegies.ci.nixMirror = {
    enable = mkEnableOption ''
      the host-side nginx pull-through mirror of the nix binary cache
      (default upstream: `https://cache.nixos.org`). Guests substitute from
      it at `http://10.0.2.2:<port>` (slirp maps 10.0.2.2 onto the host's
      loopback) — see `fegies.ci.nixMirror.port` and
      `fegies.ci.nixMirror.mirrorUrl`
    '';

    package = mkOption {
      type = types.package;
      default = pkgs.nginx;
      defaultText = "pkgs.nginx";
      description = "nginx package the mirror service runs.";
    };

    port = mkOption {
      type = types.port;
      default = 4129;
      description = ''
        Loopback TCP port the mirror listens on.

        GUEST-SIDE CONTRACT: every runner VM substitutes from
        `http://10.0.2.2:<this port>` (slirp maps 10.0.2.2 onto the host's
        loopback). The runner-VM module renders the guest `nix.conf` from
        this same port — read `fegies.ci.nixMirror.mirrorUrl` instead of
        re-deriving the string.
      '';
    };

    maxCacheSize = mkOption {
      type = types.str;
      default = "100G";
      example = "50G";
      description = ''
        On-disk size cap for the pull-through cache; flows into
        `proxy_cache_path max_size=` (suffix plain number with `k`, `m`,
        `g` or `t`). nginx evicts LRU-style once the cap is reached.
      '';
    };

    upstream = mkOption {
      type = types.str;
      default = "https://cache.nixos.org";
      description = ''
        Upstream origin the mirror pulls from: plain `scheme://host[:port]`
        (no path). Must be `https://` for any non-loopback host (an assertion
        rejects plain `http://` except a loopback stub: `127.0.0.1`,
        `localhost` or `[::1]`). Keep the default for production; the flake
        checks and tests override it with a loopback stub server.
      '';
    };

    mirrorFlakeRegistry = mkOption {
      type = types.bool;
      default = false;
      description = ''
        Also serve a cached copy of the global flake registry JSON on a
        second vhost at port+1, for guests to use as
        `nix.settings.flake-registry`
        (`fegies.ci.nixMirror.flakeRegistryUrl`).

        Off by default: the JSON is small, nix caches client-side via
        `tarball-ttl` (default 1h), and the second vhost is one more thing
        to keep alive. Note this mirrors only the JSON itself — the
        `github:` fetches its entries reference still go directly from the
        guest.
      '';
    };

    flakeRegistryUpstream = mkOption {
      type = types.str;
      default = "https://channels.nixos.org";
      description = ''
        Upstream origin for the flake-registry vhost: plain
        `scheme://host[:port]` (no path). `https://` required for non-loopback
        hosts, same loopback-only `http://` allowance as `upstream`. Only used
        when `mirrorFlakeRegistry` is enabled; the offline flake checks
        override it with a loopback stub (static proxy_pass needs resolvable
        names).
      '';
    };

    mirrorUrl = mkOption {
      type = types.str;
      readOnly = true;
      description = ''
        GUEST-SIDE CONTRACT: the URL runner VMs substitute from,
        `http://10.0.2.2:<port>` (slirp 10.0.2.2 → host loopback). Single
        source of truth for host-side wiring; the runner-VM module must
        render the guest `nix.conf` from this value.
      '';
    };

    flakeRegistryUrl = mkOption {
      type = types.str;
      readOnly = true;
      description = ''
        URL for the guest's `nix.settings.flake-registry`,
        `http://10.0.2.2:<port+1>/flake-registry.json`. Only usable when
        `mirrorFlakeRegistry` is enabled.
      '';
    };

    configFile = mkOption {
      type = types.path;
      readOnly = true;
      visible = false;
      description = ''
        Generated nginx config (internal plumbing, exposed so the flake
        checks and tests can `nginx -t`/run the exact production file with
        a private `-p` prefix).
      '';
    };
  };

  config = mkMerge [
    {
      fegies.ci.nixMirror.mirrorUrl = mirrorUrl;
      fegies.ci.nixMirror.flakeRegistryUrl = flakeRegistryUrl;
      fegies.ci.nixMirror.configFile = configFile;
    }

    (mkIf cfg.enable {
      assertions = [
        {
          assertion =
            (builtins.match "[0-9]+[kKmMgGtT]?" cfg.maxCacheSize) != null
            && builtins.match "0+[kKmMgGtT]?" cfg.maxCacheSize == null;
          message = "fegies.ci.nixMirror.maxCacheSize must be a plain non-zero "
            + "number, optionally suffixed k/m/g/t (nginx accepts `100G`), got: "
            + cfg.maxCacheSize;
        }
        {
          assertion = !cfg.mirrorFlakeRegistry || cfg.port < 65535;
          message = "fegies.ci.nixMirror.mirrorFlakeRegistry adds a second "
            + "vhost on port+1, so fegies.ci.nixMirror.port must stay below "
            + "the port range limit";
        }
        {
          # Plain http:// to a non-loopback host would put the mirror's
          # origin traffic on the wire unencrypted. Only the offline
          # test/flake-check loopback stub may use http://.
          assertion =
            lib.hasPrefix "https://" cfg.upstream
              || isLoopbackHttpUpstream cfg.upstream;
          message = "fegies.ci.nixMirror.upstream must use https:// "
            + "(plain http:// is only allowed for a loopback stub: "
            + "127.0.0.1, localhost or [::1]), got: "
            + cfg.upstream;
        }
        {
          assertion =
            !(cfg.mirrorFlakeRegistry
              && !lib.hasPrefix "https://" cfg.flakeRegistryUpstream
              && !isLoopbackHttpUpstream cfg.flakeRegistryUpstream);
          message = "fegies.ci.nixMirror.flakeRegistryUpstream must use "
            + "https:// (plain http:// is only allowed for a loopback stub: "
            + "127.0.0.1, localhost or [::1]), got: "
            + cfg.flakeRegistryUpstream;
        }
      ];

      # nginx runs as its own user; nothing else on the host may read the
      # cache dir (UMask + StateDirectory keep the contents 0700).
      users.users.fegies-ci-nix-mirror = {
        isSystemUser = true;
        group = "fegies-ci-nix-mirror";
      };
      users.groups.fegies-ci-nix-mirror = { };

      systemd.services.fegies-ci-nix-mirror = {
        description = "Fegies CI nix binary-cache pull-through mirror (${cfg.upstream})";
        wantedBy = [ "multi-user.target" ];
        wants = [ "network-online.target" ];
        after = [ "network-online.target" ];

        serviceConfig = {
          Type = "simple";
          # nginx stays in the foreground; the StateDirectory is the -p
          # prefix the (relative) pid/cache paths resolve against.
          ExecStart = lib.getExe cfg.package + " -g 'daemon off;' "
            + "-p ${stateDir} -c ${configFile}";
          # proxy_cache_path's top-level dir must exist; nginx creates the
          # levels/tmp subdirs itself (also fine under ProtectSystem=strict,
          # since StateDirectory is writable).
          ExecStartPre = [ "${pkgs.coreutils}/bin/mkdir -p ${stateDir}/cache" ];
          Restart = "on-failure";
          RestartSec = "5s";

          User = "fegies-ci-nix-mirror";
          Group = "fegies-ci-nix-mirror";
          StateDirectory = "fegies-ci-nix-mirror";

          # NoNewPrivileges/PrivateTmp/ProtectSystem — same hardening family
          # as the cache server: loopback-only listener on an unprivileged
          # port, no caps, no /nix access, no credentials.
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
    })
  ];
}
