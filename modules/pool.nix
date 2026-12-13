# Host-side pool of per-job runner VMs.
#
# WORKSTREAM B: the pool is PER-REPO. Each configured repo
# (`fegies.ci.pool.repos`) gets its own warm-pool slots, registered through
# the repo-scoped registration API with a repo-pinned PAT — a slot can only
# ever pick up that repo's jobs, and its VM seed carries attic cache fields
# scoped to that same repo (see modules/attic-cache.nix). systemd instances
# are encoded `fegies-ci-pool@<repo>.<n>` (repo names exclude `.` by option
# validation, so the wrapper can split `repo.slot` on the dot).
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
# LoadCredential and its only consumer is the registration curl. Repo PATs
# (one per repo entry) ride along as their own LoadCredentials.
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
    concatMap
    mkIf
    mkOption
    optionalAttrs
    range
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

  # Plain shell scripts (all tools resolved via PATH inside them).
  registerScript = ./../lib/fegies-ci-register.sh;
  bootScript = ./../lib/fegies-ci-boot.sh;

  # Thin per-slot launcher: validate %i (<repo>.<n> — repo names carry no
  # dot by option validation), prepare dirs, hand over to the two scripts
  # with per-instance env. Everything else comes from the unit's
  # `environment` (option values) or from the scripts' own defaults.
  slotWrapper = pkgs.writeShellScript "fegies-ci-pool-slot" ''
    set -euo pipefail

    instance="''${1:-}"
    if [[ ! "$instance" =~ ^[a-zA-Z0-9_-]+\.[0-9]+$ ]]; then
      echo "fegies-ci: invalid instance '$instance' (must match ^[a-zA-Z0-9_-]+\.[0-9]+\$)" >&2
      exit 1
    fi
    # Split on the dot: repo names have none (fegies.ci.pool.repos.name
    # validates ^[a-zA-Z0-9_-]+$).
    slot="''${instance##*.}"
    repo="''${instance%.*}"

    workdir="''${FEGIES_WORKDIR:-/run/fegies-ci-pool}"
    statedir="''${FEGIES_STATEDIR:-/var/lib/fegies-ci-pool}"
    mkdir -p "$workdir" "$statedir"
    chmod 700 "$workdir" "$statedir"

    # Stale sockets from a previous slot run make qemu fail to bind its
    # chardevices — always start from a clean slate.
    rm -f "$workdir/ga-$instance.sock" "$workdir/monitor-$instance.sock"

    # 1. Register an ephemeral runner + write the seed JSON (and ledger line).
    #    Repo scope ⇒ the per-repo PAT credential and "fegies-ci-<repo>-<n>"
    #    runner naming; FEGIES_SLOT stays the numeric slot (attic token
    #    subject), FEGIES_SLOT_INSTANCE feeds the ledger's third column.
    FEGIES_SLOT="$slot"
    FEGIES_REPO="$repo"
    FEGIES_SLOT_INSTANCE="$instance"
    FEGIES_RUNNER_TOKEN_FILE="''${CREDENTIALS_DIRECTORY:-}/runner-token-$repo"
    FEGIES_SEED_OUT="$workdir/seed-$instance.json"
    FEGIES_LEDGER_FILE="$statedir/registered-runners"
    "${registerScript}"

    # 2. Boot the VM via direct kernel loading (system.squashfs lower +
    #    per-job ext4 disks; sizes are pool options, files live per-slot in
    #    the state dir like the old overlay naming). The boot script execs
    #    qemu, so qemu ends up as PID 1 of this unit.
    export FEGIES_SLOT
    FEGIES_SEED="$FEGIES_SEED_OUT"
    FEGIES_NIX_UPPER="$statedir/upper-$instance.qcow2"
    FEGIES_TMP_DISK="$statedir/tmp-$instance.qcow2"
    FEGIES_REPO_DISK="$statedir/repo-$instance.qcow2"
    FEGIES_QEMU_GA_SOCKET="$workdir/ga-$instance.sock"
    FEGIES_MONITOR_SOCKET="$workdir/monitor-$instance.sock"
    FEGIES_VM_NAME="fegies-ci-$instance"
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

    repos = mkOption {
      default = [ ];
      type = types.listOf (types.submodule {
        options = {
          name = mkOption {
            type = types.strMatching "^[a-zA-Z0-9_-]+$";
            description = ''
              Forgejo repository (must live under `forgejo.org`). No `.` is
              allowed: the systemd instance is encoded `<repo>.<slot>` and the
              slot wrapper splits on that dot.
            '';
          };
          slots = mkOption {
            type = types.ints.positive;
            default = 1;
            description = ''
              Warm-pool VM slots for this repo — the per-repo CI concurrency
              budget (the org-wide `slots` option of the pre-WORKSTREAM-B pool
              was superseded by this per-repo setting).
            '';
          };
          runnerTokenFile = mkOption {
            type = types.path;
            description = ''
              File containing a PAT scoped to THIS repo's Actions admin
              (POST /api/v1/repos/{owner}/{repo}/actions/runners). Host-side
              only, LoadCredential'ed as `runner-token-<repo>`; never enters
              a VM.
            '';
          };
        };
      });
      description = ''
        Repositories served by this pool, one warm-pool slot group each.
        Every VM slot registers via the repo-scoped registration API with
        repo-pinned credentials, so a VM can only ever pick up jobs for its
        repo — and only that repo's attic cache
        (fegies.ci.atticCache synthesizes its cache list from these names).
      '';
    };

    autostart = mkOption {
      type = types.bool;
      default = true;
      description = ''
        Start one instance per repo × slot automatically at boot. systemd does
        not auto-instantiate templates, so this adds the per-instance units
        explicitly; set false to manage slots by hand (`systemctl start
        fegies-ci-pool@<repo>.1`).
      '';
    };

    image = mkOption {
      type = types.package;
      description = ''
        Runner VM image, e.g. `fegies-ci.lib.mkRunnerImage { }` (a
        linkFarm-style derivation of the direct-kernel boot artifacts: see
        lib/mk-runner-image.nix). The slot unit plumbers
        `FEGIES_SQUASHFS`/`FEGIES_KERNEL`/`FEGIES_INITRD`/
        `FEGIES_KERNEL_PARAMS` from its `system.squashfs` / `kernel` /
        `initrd` / `kernel-params` entries.
      '';
    };

    nixUpperDiskSize = mkOption {
      type = types.str;
      default = "40G";
      description = ''
        Logical (qcow2, sparse) size of the per-job NIX-UPPER disk — the
        ext4 hosting the root overlay's upperdir/workdir (and with it
        /var/log/journal + the store GC whiteouts).
      '';
    };
    tmpDiskSize = mkOption {
      type = types.str;
      default = "16G";
      description = "Logical size of the per-job /tmp disk (sparse).";
    };
    repoDiskSize = mkOption {
      type = types.str;
      default = "8G";
      description = "Logical size of the per-job runner workspace disk (sparse).";
    };

    forgejo = {
      url = mkOption {
        type = types.str;
        default = "https://gitea.fegies.me";
      };
      org = mkOption {
        type = types.str;
        default = "fegies";
        description = "Organization scope for runner registration (org- and repo-scoped endpoints both live under it).";
      };
      runnerTokenFile = mkOption {
        type = types.path;
        description = ''
          Org API token for the HOST-side housekeeping keyed off this org:
          fegies-ci-prune lists/deletes /api/v1/orgs/{org}/actions/runners —
          the per-repo runner PATs below must not, so this stays separate.
          TODO(verify): minimal token scopes (write:action / write:organization);
          TODO(live): confirm an org-level runner list also includes repo-level
          runners (the mock models it as such).
        '';
      };
    };

    atticServerUrl = mkOption {
      type = types.str;
      default = "http://10.0.2.2:4130";
      description = ''
        Base URL of the fleet attic server as seen *from inside a job VM*
        (slirp gateway → host loopback) — must match
        `fegies.ci.atticCache.port`. The pool only uses it to build the VM
        seed's `nix_cache_url = <base>/<repo>`; no host-side process dials
        it (the attic module's own bootstrap dials 127.0.0.1:port).
      '';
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

      path = with pkgs; [
        curl
        jq
      ];

      # Option values are wired as env (the lib/*.sh scripts read exactly
      # these names); the wrapper only adds per-repo/per-slot paths on top.
      # FEGIES_WORKDIR / FEGIES_STATEDIR mirror the RuntimeDirectory /
      # StateDirectory below. WORKSTREAM C: the four direct-kernel image
      # artifacts come from the linkFarm-style image derivation
      # (lib/mk-runner-image.nix).
      environment = {
        FEGIES_FORGEJO_URL = cfg.forgejo.url;
        FEGIES_ORG = cfg.forgejo.org;
        FEGIES_SQUASHFS = "${cfg.image}/system.squashfs";
        FEGIES_KERNEL = "${cfg.image}/kernel";
        FEGIES_INITRD = "${cfg.image}/initrd";
        FEGIES_KERNEL_PARAMS = "${cfg.image}/kernel-params";
        FEGIES_QEMU = "${lib.getExe' cfg.qemuPackage "qemu-system-x86_64"}";
        FEGIES_QEMU_IMG = "${lib.getExe' cfg.qemuPackage "qemu-img"}";
        FEGIES_CACHE_URL = cfg.cacheServerUrl;
        FEGIES_NIX_UPPER_DISK_SIZE = cfg.nixUpperDiskSize;
        FEGIES_TMP_DISK_SIZE = cfg.tmpDiskSize;
        FEGIES_REPO_DISK_SIZE = cfg.repoDiskSize;
        FEGIES_CPUS = toString cfg.cpus;
        FEGIES_MEMORY = toString cfg.memory;
        FEGIES_CPU = cfg.cpu;
        FEGIES_WORKDIR = "/run/fegies-ci-pool";
        FEGIES_STATEDIR = "/var/lib/fegies-ci-pool";
      } // optionalAttrs atticEnabled {
        # Attic (fegies.ci.atticCache enabled): mint a repo-scoped push/pull
        # token at slot start. FEGIES_ATTIC_ADM is an atticd-atticadm
        # wrapper (does network-free local signing; it loads
        # fegies.ci.atticCache.secretFile per invocation so the RS256 secret
        # never lands in this unit's env/payload); FEGIES_ATTIC_SERVER_URL
        # is the GUEST-side base URL (slirp), see the atticServerUrl option.
        FEGIES_ATTIC_ADM = "${attic.admWrapper}/bin/atticd-atticadm";
        FEGIES_ATTIC_SERVER_URL = cfg.atticServerUrl;
        FEGIES_ATTIC_KEY_FILE = attic.keyFile;
        # FEGIES_ATTIC_TOKEN_VALIDITY deliberately not set here: the register
        # script defaults to 9h, which must exceed the slot's 8h
        # RuntimeMaxSec (see the invariant comment in
        # lib/fegies-ci-register.sh).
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
        LoadCredential =
          [
            # Org token: housekeeping fallback (prune), not used by today's
            # repo-scoped slot registrations — kept so an operator can run an
            # org-scope slot by hand (wipe FEGIES_REPO from the unit env).
            "runner-token:${cfg.forgejo.runnerTokenFile}"
            "cache-secret:${cfg.cacheSecretFile}"
          ]
          # Repo-pinned PATs, one credential per configured repo (the wrapper
          # resolves $CREDENTIALS_DIRECTORY/runner-token-<repo>).
          ++ map (r: "runner-token-${r.name}:${r.runnerTokenFile}") cfg.repos;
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
    # repo × slot so the warm pool of N VMs comes up with the system.
    systemd.units = mkIf cfg.autostart (lib.listToAttrs (
      concatMap
        (repo: map
          (i: lib.nameValuePair "fegies-ci-pool@${repo.name}.${toString i}.service" {
            wantedBy = [ "multi-user.target" ];
          })
          (range 1 repo.slots))
        cfg.repos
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
