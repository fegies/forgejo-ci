# Host-side on-demand runner pool.
#
# One org-wide dispatcher (`fegies-ci-pool-dispatch.service`) polls Forgejo's
# org jobs list and starts one ephemeral per-job VM service instance per
# waiting job:
#
#   fegies-ci-pool-dispatch.service        (User=fegies-ci-pool, polls
#                                           GET /orgs/{org}/actions/runners/jobs,
#                                           D-Bus UnitRemoved wake-ups, polkit-
#                                           granted D-Bus StartUnit/StopUnit of
#                                           fegies-ci-pool@*.service)
#     └─ fegies-ci-pool@<repo>.<handle>.service   (template, one instance
#                                                 per job, qemu is PID 1)
#           └─ ExecStart = <fegies-ci-dispatch>/bin/fegies-ci-run %i
#                 ├─ read /var/lib/fegies-ci-pool/jobs/<instance>/job.json
#                 ├─ register ephemeral org runner (POST, handle → seed)
#                 ├─ mint repo-scoped attic token (if attic enabled)
#                 ├─ create sparse raw disks (upper/tmp/repo) + mkfs.ext4 them
#                 │  on the host (no-journal ephemeral ext4), write seed.json
#                 └─ exec qemu-system-x86_64 (direct kernel, raw drives)
#
# There are NO per-repo × slot want-links: the template is never started at
# boot, the dispatcher starts/stops instances on demand. Memory/concurrency
# admission (per-repo slots, maxConcurrent, MemAvailable ≥ minFreeMiB) and
# orphan runner / stale job-dir sweeps all live in the dispatcher loop
# (lib/fegies-ci-dispatch); no persistent dispatcher state, no prune/reset
# timers.
#
# Secrets: long-lived host tokens never enter a VM and only enter the units
# that need them via LoadCredential:
#   - `runner-token` (org PAT, `fegies.ci.pool.forgejo.runnerTokenFile`):
#     ephemeral org runner registration, loaded by the slot template;
#   - `cache-secret` (`fegies.ci.pool.cacheSecretFile`): Actions cache HMAC
#     secret, loaded by the slot template;
#   - `fegies-ci-dispatch-token` (`fegies.ci.pool.dispatchTokenFile`):
#     read-only org PAT for the jobs list + repo map + orphan cleanup,
#     loaded by the dispatcher unit only.
# The job's `credentials` field carries credential *names* (resolved by the
# launcher from `$CREDENTIALS_DIRECTORY`), never paths or values.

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
    optionalAttrs
    toString
    types
    ;
  cfg = config.fegies.ci.pool;
  # Cross-module: attic seed wiring is optional — the pool runs attic-less
  # (mirror/upstream fallback inside the guest) when fegies.ci.atticCache is
  # disabled.
  attic = config.fegies.ci.atticCache;
  atticEnabled = attic.enable or false;
  # Cross-module: nested-KVM boot check (modules/nested-kvm.nix) — optional
  # and STANDALONE: when only nestedKvm.enable is set (pool disabled) the
  # check unit still exists as a host guarantee; the dependency below is
  # added only when BOTH nestedKvm.enable and pool.enable. `or false`
  # keeps this module evaluable without fegies.ci.nestedKvm imported.
  nestedKvmEnabled = config.fegies.ci.nestedKvm.enable or false;
  # Cross-module: runner VM labels (modules/vm-image.nix). `or` keeps this
  # module evaluable if vm-image is not imported; bare labels for the
  # dispatcher strip any `:backend` suffix (done silently by the Rust side
  # too — we pass the raw list so the value is visible in the config JSON).
  runnerVmLabels = config.fegies.ci.runnerVm.labels or [ "nixos-kvm:host" ];

  # Job directory layout: `<statedir>/jobs/<repo>.<handle>` with
  # job.json, seed.json, upper.raw, tmp.raw, repo.raw, ga.sock, monitor.sock.
  statedir = "/var/lib/fegies-ci-pool";

  # The flake's `ci-vm` package (default for `pool.image`), threaded in by
  # flake.nix's `nixosModules.default` as `_module.args.fegiesCi = self` when
  # the module is used through `fegies-ci.nixosModules.default`. `?` keeps the probe lazy:
  # without the flake wrapper there is no flake system, so the default is a
  # lazy error (harmless unless pool.image is actually consumed).
  flakeCiVm =
    let
      fegiesCi = config._module.args.fegiesCi or { };
      fegiesCiPkgs = fegiesCi.packages or { };
      pkgSystem = pkgs.stdenv.hostPlatform.system;
    in
    if fegiesCiPkgs ? ${pkgSystem} && fegiesCiPkgs.${pkgSystem} ? ci-vm then
      fegiesCiPkgs.${pkgSystem}.ci-vm
    else
      throw ''
        fegies.ci.pool.image has no default here: the fegies-ci flake wrapper
        (`fegies-ci.nixosModules.default`, which provides the flake's `ci-vm`
        package) was not used, or the host system is not one the flake ships
        packages for (${
          if fegiesCiPkgs == { } then "no packages" else "only ${lib.concatStringsSep ", " (builtins.attrNames fegiesCiPkgs)}"
        }; host: ${pkgSystem}). Either set `fegies.ci.pool.image` explicitly or
        import the module through `fegies-ci.nixosModules.default`.
      '';

  # Named credential files for the slot template: the launcher reads
  # `$CREDENTIALS_DIRECTORY/runner-token` and `.../cache-secret`
  # (JobConfig.credentials names, DEFAULT_*_CRED in lib/fegies-ci-dispatch).
  # The dispatcher config uses the same `statedir` path and the same
  # credential names in jobTemplate.credentials.
  slotCredentials = [
    "runner-token:${cfg.forgejo.runnerTokenFile}"
    "cache-secret:${cfg.cacheSecretFile}"
  ];

  # Dispatcher config (DispatchConfigFile JSON schema in
  # lib/fegies-ci-dispatch/src/dispatch.rs, camelCase, deny_unknown_fields
  # on RepoSlot). Rendered to an immutable store file and passed via
  # `--config <store path>` in ExecStart. No secrets here — only credential
  # *names* and non-secret system paths.
  dispatchConfigFile = pkgs.writeText "fegies-ci-pool-dispatch.json" (
    builtins.toJSON (
      {
        forgejoUrl = cfg.forgejo.url;
        org = cfg.forgejo.org;
        labels = runnerVmLabels;
        repos = map (r: { name = r.name; slots = r.slots; }) cfg.repos;
        dispatchTokenCredential = "fegies-ci-dispatch-token";
        pollIntervalSecs = cfg.pollIntervalSeconds;
        claimTimeoutSecs = cfg.claimTimeoutSeconds;
        diskGraceSecs = cfg.diskGraceSeconds;
        minFreeMiB = cfg.minFreeMiB;
        maxLaunchesPerHandle = cfg.maxLaunchesPerHandle;
        statedir = statedir;
        dryRun = cfg.dryRun;
        jobTemplate = {
          org = cfg.forgejo.org;
          forgejoUrl = cfg.forgejo.url;
          credentials = {
            runnerToken = "runner-token";
            cacheSecret = "cache-secret";
          };
          cacheUrl = cfg.cacheServerUrl;
          image = {
            squashfs = "${cfg.image}/system.squashfs";
            kernel = "${cfg.image}/kernel";
            initrd = "${cfg.image}/initrd";
            kernelParams = "${cfg.image}/kernel-params";
          };
          cpuModel = cfg.cpu;
          cpus = cfg.cpus;
          memory = cfg.memory;
          nixUpperDiskSize = cfg.nixUpperDiskSize;
          tmpDiskSize = cfg.tmpDiskSize;
          repoDiskSize = cfg.repoDiskSize;
          qemu = lib.getExe' cfg.qemuPackage "qemu-system-x86_64";
          # Host-side ext4 formatter for the three fresh per-job disks (run by
          # fegies-ci-run before QEMU starts — the guest initrd only mounts).
          mkfs = lib.getExe' pkgs.e2fsprogs "mkfs.ext4";
        }
        // optionalAttrs atticEnabled {
          attic = {
            serverUrl = cfg.atticServerUrl;
            keyFile = attic.keyFile;
            adm = "${attic.admWrapper}/bin/atticd-atticadm";
            validity = "9h";
          };
        };
      }
      // optionalAttrs (cfg.maxConcurrent != null) {
        maxConcurrent = cfg.maxConcurrent;
      }
    )
  );

  # Host-wide VM memory ceiling: sum of the per-slot budgets next to the
  # per-unit MemoryMax (slot memory + margin, same formula as the template).
  # Backstop only — the dispatcher's admission logic enforces slots and
  # per-repo/global caps first.
  slotMemoryMaxMiB = cfg.memory + 512;
  sliceMemoryMaxMiB = slotMemoryMaxMiB * (lib.foldl' (acc: r: acc + r.slots) 0 cfg.repos);
  dispatchPkg = cfg.dispatchPackage;
in
{
  options.fegies.ci.pool = {
    enable = lib.mkEnableOption "the on-demand per-job VM runner pool";

    repos = mkOption {
      default = [ ];
      type = types.listOf (types.submodule {
        options = {
          name = mkOption {
            type = types.strMatching "^[a-zA-Z0-9_-]+$";
            description = ''
              Forgejo repository served by the pool (must live under
              `forgejo.org`). No `.` is allowed: the systemd instance is
              encoded `<repo>.<handle>` and the launcher splits on that dot.
              This name is also the attic cache name (cache = repo name).
            '';
          };
          slots = mkOption {
            type = types.ints.positive;
            default = 1;
            description = ''
              Maximum concurrent VM slots for this repo — the per-repo CI
              concurrency budget, enforced by the dispatcher.
            '';
          };
        };
      });
      description = ''
        Repositories served by this pool, one slot budget each. Repo scoping
        is enforced by the dispatcher (job `repo_id` → repo name) and by the
        per-job attic token (`--pull <repo> --push <repo>`); no per-repo
        Forgejo PATs are needed.
      '';
    };

    dispatchPackage = mkOption {
      type = types.package;
      default = pkgs.callPackage (./../lib/fegies-ci-dispatch/package.nix) { };
      defaultText = "the fegies-ci-dispatch package (fegies-ci-run + fegies-ci-dispatch)";
      description = ''
        Package providing the `fegies-ci-run` launcher (slot template
        ExecStart) and `fegies-ci-dispatch` dispatcher. Defaults to building
        lib/fegies-ci-dispatch directly (same definition as the flake
        package); a flake can plumb `self.packages.''${system}.fegies-ci-dispatch`
        in to share the build.
      '';
    };

    image = mkOption {
      type = types.package;
      default = flakeCiVm;
      defaultText = lib.literalExpression "fegies-ci.packages.<system>.ci-vm (the flake's ci-vm linkFarm)";
      description = ''
        Runner VM image (a linkFarm-style derivation of the direct-kernel
        boot artifacts: see lib/mk-runner-image.nix). Defaults to the
        `ci-vm` package shipped by the fegies-ci flake when the module is
        imported through `fegies-ci.nixosModules.default`; override it to
        build a variant via `fegies-ci.lib.mkRunnerImage { … }`. The
        dispatcher's `jobTemplate.image` points at its `system.squashfs` /
        `kernel` / `initrd` / `kernel-params` entries.
      '';
    };

    nixUpperDiskSize = mkOption {
      type = types.strMatching "[0-9]+[kKmMgGtT]?";
      default = "40G";
      description = ''
        Logical (sparse raw) size of the per-job NIX-UPPER disk — the ext4
        hosting the root overlay's upperdir/workdir (and with it
        /var/log/journal + the store GC whiteouts). Plain non-zero number
        with an optional binary suffix (`K`/`M`/`G`/`T`, case-insensitive),
        e.g. `40G`; parsed by the launcher's `parse_size`.
      '';
    };
    tmpDiskSize = mkOption {
      type = types.strMatching "[0-9]+[kKmMgGtT]?";
      default = "16G";
      description = ''
        Logical size of the per-job /tmp disk (sparse raw). Non-zero number
        with an optional `K`/`M`/`G`/`T` suffix.
      '';
    };
    repoDiskSize = mkOption {
      type = types.strMatching "[0-9]+[kKmMgGtT]?";
      default = "8G";
      description = ''
        Logical size of the per-job runner workspace disk (sparse raw).
        Non-zero number with an optional `K`/`M`/`G`/`T` suffix.
      '';
    };

    forgejo = {
      url = mkOption {
        type = types.str;
        default = "https://gitea.fegies.me";
        description = "Forgejo base URL (used for org jobs list / repo map / ephemeral org runner registration).";
      };
      org = mkOption {
        type = types.str;
        default = "fegies";
        description = "Organization scope for runner registration and the jobs list (org-scoped endpoints).";
      };
      runnerTokenFile = mkOption {
        type = types.path;
        description = ''
          Org API token for the HOST-side ephemeral org runner registration
          (`POST /orgs/{org}/actions/runners`, `ephemeral:true`) and
          orphan-runner DELETE. Loaded by the slot template as the
          `runner-token` credential; never enters a VM.
        '';
      };
    };

    dispatchTokenFile = mkOption {
      type = types.path;
      description = ''
        Operator-provisioned read-only org PAT for the dispatcher's org jobs
        list (`GET /orgs/{org}/actions/runners/jobs`), repo map
        (`GET /orgs/{org}/repos`) and orphan listing. Loaded by
        `fegies-ci-pool-dispatch.service` as the `fegies-ci-dispatch-token`
        credential; never enters a VM.
      '';
    };

    atticServerUrl = mkOption {
      type = types.strMatching "https?://[^[:space:]|&\"'<>\\\\]+";
      default = "http://10.0.2.2:4130";
      description = ''
        Base URL of the fleet attic server as seen *from inside a job VM*
        (slirp gateway → host loopback) — must match
        `fegies.ci.atticCache.port`. The dispatcher's `jobTemplate.attic`
        uses it; the launcher builds the seed's `nix_cache_url =
        <base>/<repo>`. Only wired when `fegies.ci.atticCache` is enabled.
        Must be a plain `http(s)://` URL with no whitespace, quotes, `<`/`>`,
        `|`, `&` or backslash (it is interpolated into guest config).
      '';
    };

    cacheSecretFile = mkOption {
      type = types.path;
      description = ''
        File containing the shared cache HMAC secret — the same value the
        `fegies.ci.cacheServer` runs with. Host-side only; loaded by the slot
        template as `cache-secret` and enters VMs inside the seed for the
        in-VM cache proxy (never visible to jobs).
      '';
    };

    cacheServerUrl = mkOption {
      type = types.strMatching "https?://[^[:space:]|&\"'<>\\\\]+";
      default = "http://10.0.2.2:4127/";
      description = ''
        URL of the fleet cache server as seen *from inside a job VM*.
        Default: slirp gateway (user-mode networking) → host loopback.
        Must be a plain `http(s)://` URL with no whitespace, quotes, `<`/`>`,
        `|`, `&` or backslash (it is interpolated into guest config).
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
      description = "RAM per VM, in MiB. The slot unit's MemoryMax is this + 512 MiB (QEMU overhead).";
    };

    qemuPackage = mkOption {
      type = types.package;
      default = pkgs.qemu_kvm;
      description = "QEMU package (only qemu-system-x86_64 is used; no qemu-img).";
    };

    # ── Dispatcher tuning ────────────────────────────────────────────────
    pollIntervalSeconds = mkOption {
      type = types.ints.positive;
      default = 10;
      description = "Seconds between org jobs-list polls (one request per tick). Also the sleep after D-Bus wake-up.";
    };
    claimTimeoutSeconds = mkOption {
      type = types.ints.positive;
      default = 60;
      description = ''
        A handle whose unit has been active (started) longer than this without
        running is treated as blocked (needs:/concurrency held): the unit is
        stopped and not counted against the caps.
      '';
    };
    diskGraceSeconds = mkOption {
      type = types.ints.positive;
      default = 120;
      description = "Age (seconds) after which a job dir with no live unit is swept (`fs::remove_dir_all`).";
    };
    minFreeMiB = mkOption {
      type = types.ints.positive;
      default = 1024;
      description = "Host `MemAvailable` (MiB) required before the dispatcher admits a new job (memory admission gate).";
    };
    maxConcurrent = mkOption {
      type = types.nullOr types.ints.positive;
      default = null;
      description = ''
        Global cap on concurrently active VM units. `null` ⇒ sum of
        `pool.repos[].slots`.
      '';
    };
    maxLaunchesPerHandle = mkOption {
      type = types.ints.positive;
      default = 3;
      description = "Per-handle launch retry cap (in-memory, per dispatcher process): a handle launched this many times without a unit being retained is skipped.";
    };
    dryRun = mkOption {
      type = types.bool;
      default = false;
      description = "Log dispatcher actions instead of executing them (log-only safety valve for first deployment).";
    };
    runtimeMaxSec = mkOption {
      type = types.str;
      default = "2h30m";
      description = ''
        Hard per-slot runtime cap (`RuntimeMaxSec` on `fegies-ci-pool@`): the
        guest `fegies.ci.runnerVm.timeout` (default 2h) + boot margin. Must
        stay ABOVE the guest job timeout so a long job is not cut off by
        systemd; the dispatcher's claim timeout handles blocked jobs.
      '';
    };

    vmsMemoryMax = mkOption {
      type = types.nullOr types.str;
      default = null;
      example = "12G";
      description = ''
        Hard memory ceiling for `fegies-ci-vms.slice`, the slice the slot
        units run in (`MemoryMax` on the slice). `null` ⇒ sum over repos of
        slots × (memory + 512 MiB) — the sum of the per-slot unit budgets.
        A backstop next to the dispatcher's admission logic.
      '';
    };
  };

  config = mkIf cfg.enable {
    assertions = [
      {
        assertion = cfg.repos != [ ];
        message = "fegies.ci.pool.repos is empty — configure at least one {name, slots} entry.";
      }
      # Invariant: the per-job attic push token (validity "9h", pool.nix jobTemplate.attic)
      # must outlive the slot unit's RuntimeMaxSec. Compare in seconds.
      {
        assertion =
          let
            # `2h30m` style compound durations: sum the h/m/s terms.
            unit = s:
              let
                m = builtins.match "([0-9]+)h([0-9]+)m([0-9]+)s" s;
                hm = builtins.match "([0-9]+)h([0-9]+)m" s;
                h = builtins.match "([0-9]+)h" s;
                min = builtins.match "([0-9]+)m" s;
                sec = builtins.match "([0-9]+)s" s;
              in
              if m != null then 3600 * lib.toInt (builtins.elemAt m 0) + 60 * lib.toInt (builtins.elemAt m 1) + lib.toInt (builtins.elemAt m 2)
              else if hm != null then 3600 * lib.toInt (builtins.elemAt hm 0) + 60 * lib.toInt (builtins.elemAt hm 1)
              else if h != null then 3600 * lib.toInt (builtins.elemAt h 0)
              else if min != null then 60 * lib.toInt (builtins.elemAt min 0)
              else if sec != null then lib.toInt (builtins.elemAt sec 0)
              else lib.toInt s;
          in
          !atticEnabled || unit "9h" > unit cfg.runtimeMaxSec;
        message = "fegies.ci.pool.runtimeMaxSec (${cfg.runtimeMaxSec}) must be below the 9h attic token validity";
      }
      # Disk sizes: type regex ensures `<digits>[KMG T]?`; also require > 0
      # (all-zero digit run is rejected by the launcher's parse_size).
      {
        assertion =
          let
            nonZero = s: builtins.match "0+[kKmMgGtT]?" s == null;
            bad = lib.filter (s: !nonZero s) [
              cfg.nixUpperDiskSize
              cfg.tmpDiskSize
              cfg.repoDiskSize
            ];
          in
          bad == [ ];
        message =
          "fegies.ci.pool.{nixUpper,tmp,repo}DiskSize must be > 0, got: "
          + lib.concatStringsSep ", " (lib.filter (s: builtins.match "0+[kKmMgGtT]?" s != null) [
            cfg.nixUpperDiskSize
            cfg.tmpDiskSize
            cfg.repoDiskSize
          ]);
      }
    ];

    users.users.fegies-ci-pool = {
      isSystemUser = true;
      group = "fegies-ci-pool";
      extraGroups = [ "kvm" ];
    };
    users.groups.fegies-ci-pool = { };

    # ── Slot template: one ephemeral VM per job instance ─────────────────
    systemd.services."fegies-ci-pool@" = {
      description = "Fegies CI runner VM %i (on-demand, one job, ephemeral runner)";
      # NEVER wantedBy: the dispatcher starts instances on demand. In
      # particular a failed instance must be re-launched (and retry-capped)
      # by the dispatcher, not auto-restarted by systemd — hence no
      # `Restart=` and no StartLimit-based reset timer.
      wants = [ "network-online.target" ];
      # Nested-KVM boot check (modules/nested-kvm.nix), when enabled: the
      # check is wanted+before multi-user.target; `requires` propagates its
      # failure ("dependency failed"), so a host whose runtime kvm state
      # diverges from the declared modprobe options cannot start slots —
      # the check's LOUD remedy is the first thing in the journal. Empty
      # optionals keep byte-stable semantics when nestedKvm is off.
      after = [ "network-online.target" ]
        ++ lib.optionals nestedKvmEnabled [
          "fegies-ci-nested-kvm-check.service"
        ];
      requires = lib.optionals nestedKvmEnabled [
        "fegies-ci-nested-kvm-check.service"
      ];

      unitConfig = {
        # No systemd start-limit: a template is started per job handle by
        # the dispatcher, which owns the retry policy (maxLaunchesPerHandle)
        # and accounting. StartLimitIntervalSec = 0 keeps systemd from
        # rate-limiting rapid start/stop cycles across distinct instances.
        StartLimitIntervalSec = 0;
      };

      # The launcher reads job.json + sys paths (image/kernel params/qemu/attic
      # adm) written by the dispatcher; no shell tools are needed (registration
      # is Rust/reqwest, attic minting runs the adm wrapper, qemu is exec'd
      # absolute). FEGIES_STATEDIR defaults to /var/lib/fegies-ci-pool = the
      # StateDirectory below.
      serviceConfig = {
        Type = "simple";
        # `%i` is `<repo>.<handle-uuid>` — Instance::parse validates it.
        ExecStart = "${dispatchPkg}/bin/fegies-ci-run %i";
        # No Restart: failed units are relaunched (up to maxLaunchesPerHandle)
        # by the dispatcher, which owns the retry policy and accounting.
        RuntimeMaxSec = cfg.runtimeMaxSec;
        # VMs live in the vm slice with a host-wide MemoryMax backstop; the
        # dispatcher itself stays outside the slice (system.slice).
        Slice = "fegies-ci-vms.slice";
        User = "fegies-ci-pool";
        Group = "fegies-ci-pool";
        StateDirectory = "fegies-ci-pool";
        StateDirectoryMode = "0700";
        # Org runner token + cache HMAC secret. Per-repo PATs are gone:
        # registration is org-scoped and repo-scoping rides the ephemeral
        # token + job `repo_id` + repo-scoped attic token.
        LoadCredential = slotCredentials;
        # File perms / resource caps: per-slot VM RAM must fit inside
        # MemoryMax (pool.memory + 512 MiB QEMU overhead; MemoryHigh = +256).
        UMask = "0077";
        TasksMax = 512;
        MemoryHigh = "${toString (cfg.memory + 256)}M";
        MemoryMax = "${toString slotMemoryMaxMiB}M";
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
          statedir
        ];
        # /dev/kvm is required — PrivateDevices must stay off. The slot needs
        # no polkit grant: it runs as fegies-ci-pool and never calls
        # systemd (the dispatcher does, over D-Bus).
      };
    };

    # ── Dispatcher: org jobs list → start/stop slot instances ────────────
    systemd.services.fegies-ci-pool-dispatch = {
      description = "Fegies CI on-demand runner dispatcher (org jobs list → fegies-ci-pool@ instances)";
      wantedBy = [ "multi-user.target" ];
      wants = [ "network-online.target" ];
      after = [ "network-online.target" "dbus.socket" ]
        ++ lib.optionals nestedKvmEnabled [
          "fegies-ci-nested-kvm-check.service"
        ];
      requires = lib.optionals nestedKvmEnabled [
        "fegies-ci-nested-kvm-check.service"
      ];

      # No external tools needed: the dispatcher talks to systemd directly
      # over the system bus (D-Bus StartUnit/StopUnit, granted by the polkit
      # rule below).
      unitConfig = {
        # Bounded crash-loop backstop: a fatal config/credential error must
        # not turn Restart= into an endless restart every 10 s that spams
        # the journal and hides the failure. 5 starts in 5 min trips the
        # limit and leaves the unit failed for the operator to inspect;
        # normal single crashes (>=10 s RestartSec) stay well below it.
        StartLimitIntervalSec = 300;
        StartLimitBurst = 5;
      };

      serviceConfig = {
        Type = "simple";
        ExecStart = "${dispatchPkg}/bin/fegies-ci-dispatch --config ${dispatchConfigFile}";
        # Restart on failure only (clean exits are not retry-looped); the
        # unit's StartLimit* caps a tight crash loop at 5 starts / 5 min.
        Restart = "on-failure";
        RestartSec = "10s";
        User = "fegies-ci-pool";
        Group = "fegies-ci-pool";
        StateDirectory = "fegies-ci-pool";
        StateDirectoryMode = "0700";
        # Read-only org PAT for the jobs list / repo map / orphan sweep.
        LoadCredential = [ "fegies-ci-dispatch-token:${cfg.dispatchTokenFile}" ];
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
        LimitNOFILE = 65536;
        TasksMax = 64;
        MemoryHigh = "48M";
        MemoryMax = "64M";
        ReadWritePaths = [
          statedir
        ];
        # Needs to talk to systemd over the system bus (D-Bus Manager.ListUnits,
        # UnitRemoved watcher, and StartUnit/StopUnit via polkit).
      };
    };

    # ── Host-wide VM memory slice (hard ceiling) ─────────────────────────
    systemd.slices."fegies-ci-vms" = {
      description = "Fegies CI runner VMs (host-wide memory ceiling backstop)";
      sliceConfig = {
        MemoryMax = if cfg.vmsMemoryMax != null then cfg.vmsMemoryMax else "${toString sliceMemoryMaxMiB}M";
        # Resource accounting for the slice (cheap, always on) so `systemd-cgtop`
        # / `systemctl status fegies-ci-vms.slice` show the VM fleet's CPU and
        # task counts. CPUMax/CPUQuota is deliberately NOT set: the VM CPU
        # quota is a per-deployment choice (cpus × slots ≤ cores − 2 is
        # documented sizing in docs/PRODUCTION.md §3, not enforced here).
        CPUAccounting = true;
        TasksAccounting = true;
      };
    };

    # ── Polkit: grant fegies-ci-pool manage-units for fegies-ci-pool@* ──
    #
    # systemd checks org.freedesktop.systemd1.manage-units for StartUnit/
    # StopUnit with the action details holding `unit` (the full unit name,
    # e.g. fegies-ci-pool@repo.handle.service) and `verb` (start/stop). The
    # rule allows ONLY subject.user == fegies-ci-pool, ONLY manage-units,
    # ONLY units matching `^fegies-ci-pool@[a-zA-Z0-9_.-]+\.service$` (a
    # concrete instance, never the bare template `fegies-ci-pool@.service`),
    # and ONLY start/stop verbs.
    # Everything else falls through to the default polkit policy/decisions
    # (rule returns undefined = abstain, never an explicit deny).
    security.polkit.enable = true;
    security.polkit.extraConfig = lib.mkAfter ''
      // fegies-ci on-demand pool: the dispatcher manages fegies-ci-pool@
      // instances only (start/stop; nothing else).
      polkit.addRule(function(action, subject) {
        if (action.id !== "org.freedesktop.systemd1.manage-units") return;
        if (subject.user !== "fegies-ci-pool") return;
        var unit = action.lookup("unit");
        var verb = action.lookup("verb");
        // Tight match: exactly `fegies-ci-pool@<instance>.service` with at
        // least one instance-name character (rejects the bare template
        // `fegies-ci-pool@.service`, a second `@` (`foo@bar`), whitespace,
        // and any non-`.service` suffix). Instance chars are
        // [a-zA-Z0-9_.-] so dotted `repo.handle` names still pass.
        if (!unit || !/^fegies-ci-pool@[a-zA-Z0-9_.-]+\.service$/.test(unit)) return;
        if (verb !== "start" && verb !== "stop") return;
        return polkit.Result.YES;
      });
    '';
  };
}
