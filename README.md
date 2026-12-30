# fegies-ci

Forgejo Actions CI runner fleet for `gitea.fegies.me`: **one ephemeral runner
VM per build job**, host-managed, with a controlled, repo-scoped build cache.

- Design rationale and rollout plan: [`docs/PLAN.md`](docs/PLAN.md)
- based on **stable nixpkgs** (`nixos-26.11`)
- status (2026-12-30): on-demand pool (dispatcher + per-job VM instances via
  the Rust launcher), `nix flake check` green (12 checks), 47 python unit tests
  (46 green, 1 environmental skip) + Rust crate tests (46 dispatcher + 25
  launcher, both green), and the e2e
  harness **green** (`nix run .#e2e`, real KVM direct-kernel boot of the runner
  image against a mock Forgejo incl. a dispatch leg — first poll ~6.6 s after
  kernel start, ~77 s wall; was ~11.9 s before the boot-speed changes; see
  docs/PLAN.md §7) — see
  [`docs/PLAN.md §7`](docs/PLAN.md#7-status-of-the-nix-implementation);
  remaining live gates + per-host pre-roll checklist:
  [`docs/PRODUCTION.md`](docs/PRODUCTION.md)

## How it works

```
host (bare metal NixOS, /dev/kvm)
 ├─ fegies-ci-pool-dispatch.service    org-wide dispatcher (User=fegies-ci-pool,
 │                                     no persistent state): polls the org
 │                                     jobs list + repo map, starts/stops one
 │                                     VM instance per waiting job under
 │                                     per-repo/global/memory admission
 │  └─ fegies-ci-pool@<repo>.<handle>.service   systemd template (no
 │     (started on demand via polkit,           want-links, no autostart;
 │      qemu is PID 1)                          RuntimeMaxSec 2h30m):
 │     fegies-ci-run — registers an EPHEMERAL org runner, mints a 9 h
 │     repo-scoped attic push token, writes seed.json + three raw sparse
 │     disks in /var/lib/fegies-ci-pool/jobs/<repo>.<handle>/, execs QEMU
 │     directly (-kernel/-initrd/-append, read-only squashfs lower, raw
 │     upper/tmp/repo drives, fw_cfg seed, ga+monitor sockets); after the
 │     job the VM powers off and the dispatcher sweeps the job dir
 ├─ fegies-ci-vms.slice                MemoryMax hard ceiling (Σ slots ×
 │                                     (memory + 512 M))
 ├─ fegies-ci-cache-server             persistent Actions cache for the
 │                                     fleet (loopback :4127)
 ├─ fegies-ci-nix-mirror               nginx pull-through mirror of
 │                                     cache.nixos.org (loopback :4129,
 │                                     signatures pass through untouched —
 │                                     no secrets to guests)
 └─ atticd + fegies-ci-attic-bootstrap per-repo attic nix caches (loopback
                                       :4130; bootstrap idempotently creates
                                       one public cache per pool repo and
                                       records its public key)
```

**The image** — `nix build .#ci-vm` yields a linkFarm of exactly four
direct-kernel boot artifacts: `system.squashfs` (zstd, ~405 MiB — the
**kernel-free stage-2 store tree**, not the drv closure), `kernel` (bzImage),
`initrd` (carries the whole appliance module set) and `kernel-params`
(`console=ttyS0 … init=<toplevel>/prepare-root`). There is no bootloader and
no boot disk: the Rust launcher (`fegies-ci-run`, crate
`lib/fegies-ci-dispatch`) QEMU-loads kernel + initrd directly and attaches the
squashfs **read-only** plus three **fresh raw sparse disks per job**
(`upper.raw` 40 G / `tmp.raw` 16 G / `repo.raw` 8 G, created via `set_len`,
formatted on the host with `mkfs.ext4` (no-journal) before QEMU starts, no
qcow2/`qemu-img`, removed with the job dir). Guest root is a single overlayfs
over the whole `/nix` tree (squashfs lower + fresh ext4 upper); `/tmp` and the
runner workspace get their own disks. Guest networking is static on slirp
(10.0.2.15/24, gw 10.0.2.2, DNS 10.0.2.3) — no DHCP/dhcpcd.

Each job VM registers an **ephemeral** Forgejo runner (`ephemeral: true`,
`forgejo-runner one-job --handle <h>`), receives *exactly one* job, and is
deleted server-side afterwards — the runner token is worthless after that.

The accepted residual: the VM's fw_cfg seed (uuid, runner token, cache HMAC
secret and — when attic is on — the 9 h per-repo attic push token) is readable
by the guest for its whole lifetime, and jobs run as the same user as the
in-VM runner. Blast radius is contained by construction: runners register
**org-scoped**, the dispatcher launches an instance only for a waiting job row
whose `repo_id` maps to a configured repo, and the job's attic token is
pattern-scoped to **that repo's cache only**; the token's **9 h TTL** exceeds
the 2h30m `RuntimeMaxSec`, all cache servers bind to **host loopback**, and
the push hook's fork-PR guard is depth-of-defense only — so a malicious
fork-PR can poison **only its own repo's** cache for ≤9 h, the same residual
class as repo R trusting its own workflows. See the
[security model](docs/PLAN.md#4-security-model) and the
[production checklist](docs/PRODUCTION.md).

## Verification status

```bash
nix flake check        # 12 checks: host-config-wiring, secrets-wiring, pool-default-image,
                       # pool-autostart-wiring, pool-repo-scoping, direct-kernel-wiring,
                       # ci-vm-stage2-kernel-free, ci-vm-nested-kvm-guest, nested-kvm-host-wiring,
                       # atticd-roundtrip, nix-mirror-nginx-t, nix-mirror-runtime
nix develop -c python3 -m unittest discover -s tests -v  # 47 tests: 46 green, 1 environmental skip (atticd round-trip, opt-in)
nix develop -c bash -c 'cd lib/fegies-ci-dispatch && cargo test --offline'  # Rust: 46 dispatcher + 25 launcher tests, all green (cargo/rustc in devShell)
nix run .#e2e          # e2e harness — real KVM direct-kernel boot + dispatch leg (expects /dev/kvm)
```

The pool slot template `fegies-ci-pool@` carries the same hardened
`serviceConfig` family as the dispatcher (`ProtectKernel*`,
`ProtectControlGroups`, `ProtectClock`, `ProtectHostname`, `RestrictSUIDSGID`,
`LockPersonality`, `RestrictRealtime`, `MemoryDenyWriteExecute`,
`NoNewPrivileges`, `CapabilityBoundingSet=""`, `UMask=0077`; `PrivateUsers`,
`PrivateDevices`, syscall filters off — see `docs/PRODUCTION.md §2`).

`tests/` mocks the Forgejo v15.0.12 Actions API (runners, org jobs list, org
repos) and exercises the mock contracts, the push hook, the nested-KVM check
and the nginx mirror contract; the Rust crate tests cover the dispatcher and
launcher contracts. What is verified vs. what still gates
production use: [`docs/PLAN.md §7`](docs/PLAN.md#7-status-of-the-nix-implementation).

## Using the flake

```nix
{
  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-26.11";
    fegies-ci.url = "git+https://gitea.fegies.me/fegies/forgejo-ci.git";
    # while unpublished: "path:~/projects/fegies-ci"
  };

  outputs = { self, nixpkgs, fegies-ci, ... }: {
    nixosConfigurations.ci-host = nixpkgs.lib.nixosSystem {
      system = "x86_64-linux";
      modules = [
        fegies-ci.nixosModules.default
        ({ config, ... }: {
          fegies.ci = {
            # Host-generated secrets (optional — replaces the two secretFile
            # paths below): on first boot a root oneshot creates
            # /var/lib/fegies-ci-secrets/{cache-secret,atticd-env} only when
            # missing (never overwrites; rotation stays manual, PRODUCTION §5).
            # The consumer secretFile/secretPath options default to those
            # paths; with this enabled, do NOT also set them explicitly.
            secrets.enable = true;
            cacheServer.enable = true;                # loopback :4127
            nixMirror.enable = true;                  # pull-through mirror of cache.nixos.org, loopback :4129
            nestedKvm.enable = true;                  # nested-KVM host guarantee (dev box: AMD, kvm_amd nested=1) — modprobe options + boot-time check gates slots
            atticCache.enable = true;                 # per-repo attic caches, loopback :4130
            pool = {
              enable = true;
              # per-repo concurrency budget (max concurrent VM instances):
              repos = [{ name = "projectMercury"; slots = 2; }];
              forgejo = {
                url = "https://gitea.fegies.me";
                org = "fegies";
                runnerTokenFile = "/path/to/org-api-token";     # registration + orphan DELETE
              };
              dispatchTokenFile = "/path/to/org-dispatch-token"; # read-only jobs list + repo map
              # Manual alternative (secrets.enable = false): point the
              # consumer options at operator-created files instead of letting
              # the host generate them:
              # cacheServer.secretFile = "/path/to/cache-secret";   # openssl rand -hex 32
              # atticCache.secretFile = "/path/to/atticd-env";      # ATTIC_SERVER_TOKEN_RS256_SECRET_BASE64=… (openssl genrsa -traditional 4096 | base64 -w0)
              # cacheSecretFile = "/path/to/cache-secret";          # same file as cacheServer.secretFile
              # optional knobs (defaults shown):
              # pollIntervalSeconds = 10; claimTimeoutSeconds = 60;
              # diskGraceSeconds = 120; minFreeMiB = 1024; maxConcurrent = null;
              # maxLaunchesPerHandle = 3; runtimeMaxSec = "2h30m"; vmsMemoryMax = null;
              # `image` defaults to the ci-vm package shipped by the flake
              # (`fegies-ci.packages.x86_64-linux.ci-vm`: linkFarm of
              # system.squashfs / kernel / initrd / kernel-params). Override
              # only for a custom variant (see lib/mk-runner-image.nix and
              # fegies-ci.lib.mkRunnerImage):
              # image = fegies-ci.packages.x86_64-linux.ci-vm;
            };
          };
        })
      ];
    };
  };
}
```

Workflows then target the runner label:

```yaml
jobs:
  test:
    runs-on: nixos-kvm
    steps:
      - uses: https://gitea.fegies.me/actions/checkout@v4
      - run: nix flake check
```

## Options reference

All module options live under the `fegies.ci.*` namespace, imported via
`fegies-ci.nixosModules.default`. Options marked **required** have no default
and must be set; booleans default to `false` unless shown otherwise.
(`fegies.ci.nixMirror.mirrorUrl`, `flakeRegistryUrl` and `configFile` are
read-only derived values — do not set them.)

### `fegies.ci.pool` — host-side on-demand runner pool (`modules/pool.nix`)

| Option | Type | Default | Description |
| --- | --- | --- | --- |
| `enable` | bool | `false` | Enable the on-demand per-job VM runner pool (dispatcher + slot template + slice + polkit). |
| `repos` | list of `{ name, slots }` | `[]` | Repos served by the pool, one slot budget each. `name` matches `^[a-zA-Z0-9_-]+$` (no `.`; also the attic cache name); `slots` (positive int, default 1) is the per-repo concurrency cap. Must be non-empty when enabled. |
| `dispatchTokenFile` | path | **required** | Read-only org PAT for the dispatcher's jobs list, repo map and orphan listing (loaded as `fegies-ci-dispatch-token` into the dispatcher unit). |
| `forgejo.url` | str | `"https://gitea.fegies.me"` | Forgejo base URL (jobs list, repo map, runner registration). |
| `forgejo.org` | str | `"fegies"` | Organization scope for runner registration and the jobs list. |
| `forgejo.runnerTokenFile` | path | **required** | Org API token for ephemeral org runner registration and orphan DELETE; loaded by slot units as `runner-token` (never enters a VM). |
| `atticServerUrl` | str | `"http://10.0.2.2:4130"` | Attic base URL as seen from inside a VM (slirp gateway → host loopback); must match `atticCache.port`. Only used when `atticCache.enable`. |
| `cacheServerUrl` | str | `"http://10.0.2.2:4127/"` | Actions cache server URL as seen from inside a VM (slirp gateway → host loopback). |
| `cacheSecretFile` | path | **required** | Shared cache HMAC secret file (same value as `cacheServer.secretFile`); loaded by slot units as `cache-secret`. |
| `image` | package | the flake's `ci-vm` package (`fegies-ci.packages.<system>.ci-vm`) | Runner VM image: linkFarm of `system.squashfs` / `kernel` / `initrd` / `kernel-params`. Override for a custom variant built with `fegies-ci.lib.mkRunnerImage { }`. When `./modules` is imported without the flake wrapper, there is no default and it must be set. |
| `dispatchPackage` | package | built from `lib/fegies-ci-dispatch` (same as `fegies-ci.packages.fegies-ci-dispatch`) | Package providing `fegies-ci-run` (slot template ExecStart) and `fegies-ci-dispatch`. Plumb `self.packages.<system>.fegies-ci-dispatch` to share the build. |
| `nixUpperDiskSize` | str | `"40G"` | Logical size of the per-job raw sparse `upper.raw` disk (overlay upperdir/workdir: journal + store whiteouts). |
| `tmpDiskSize` | str | `"16G"` | Logical size of the per-job raw sparse `/tmp` disk. |
| `repoDiskSize` | str | `"8G"` | Logical size of the per-job raw sparse runner workspace disk. |
| `cpu` | str | `"host"` | Guest CPU model; `host` is required for nested KVM used by NixOS VM tests. |
| `cpus` | positive int | `4` | vCPUs per VM. |
| `memory` | positive int (MiB) | `2048` | RAM per VM. The slot unit's `MemoryMax` is this + 512 MiB (QEMU overhead). |
| `qemuPackage` | package | `pkgs.qemu_kvm` | QEMU package (only `qemu-system-x86_64` is used). |
| `pollIntervalSeconds` | positive int | `10` | Seconds between org jobs-list polls; also the sleep after a D-Bus wake-up. |
| `claimTimeoutSeconds` | positive int | `60` | A started unit not yet running after this long is treated as blocked (stopped and not counted against the caps). |
| `diskGraceSeconds` | positive int | `120` | Age after which a job dir with no live unit is swept. |
| `minFreeMiB` | positive int | `1024` | Host `MemAvailable` required before the dispatcher admits a new job. |
| `maxConcurrent` | null or positive int | `null` | Global cap on concurrently active VM units; `null` ⇒ sum of `repos[].slots`. |
| `maxLaunchesPerHandle` | positive int | `3` | Per-handle launch retry cap (per dispatcher process). |
| `dryRun` | bool | `false` | Log dispatcher actions instead of executing them (first-deployment safety valve). |
| `runtimeMaxSec` | str | `"2h30m"` | Hard per-slot runtime cap (`RuntimeMaxSec` on `fegies-ci-pool@`); must exceed `runnerVm.timeout` and stay below the 9 h attic token validity. |
| `vmsMemoryMax` | null or str | `null` | Hard `MemoryMax` of `fegies-ci-vms.slice`; `null` ⇒ sum over repos of `slots × (memory + 512 MiB)`. Example: `"12G"`. |

### `fegies.ci.secrets` — host-generated secrets (`modules/secrets.nix`)

When enabled, a root oneshot (`fegies-ci-secrets-gen`) generates any missing
secret at first boot; existing files are never overwritten. The consumer
secret-file options (`cacheServer.secretFile`, `pool.cacheSecretFile`,
`atticCache.secretFile`) default to the generated paths and must equal them
(asserted) — do not set them explicitly together with `secrets.enable`.

| Option | Type | Default | Description |
| --- | --- | --- | --- |
| `enable` | bool | `false` | Generate missing cache-server HMAC secret + atticd RS256 secret on the host at first boot. Rotation stays manual: delete the file, `systemctl restart fegies-ci-secrets-gen`, restart consumers. |
| `stateDir` | str | `"/var/lib/fegies-ci-secrets"` | Directory holding the generated secret files (0700 root:root). |
| `cacheSecretFile` | str | `"${stateDir}/cache-secret"` | Generated cache HMAC secret (64 hex chars, 0400 root:root). |
| `atticSecretFile` | str | `"${stateDir}/atticd-env"` | Generated atticd env file (`ATTIC_SERVER_TOKEN_RS256_SECRET_BASE64=…`, 0440 root:fegies-ci-pool when that group exists). |

### `fegies.ci.cacheServer` — Actions cache server (`modules/cache-server.nix`)

| Option | Type | Default | Description |
| --- | --- | --- | --- |
| `enable` | bool | `false` | Enable the fleet-wide Forgejo Actions cache server (loopback :4127). |
| `package` | package | `pkgs.forgejo-runner` | Forgejo runner package providing `cache-server`. |
| `port` | port | `4127` | TCP port the cache server listens on (loopback bind). |
| `secretFile` | path | **required** | File with the shared HMAC secret (`openssl rand -hex 32`); must match `pool.cacheSecretFile`. |

### `fegies.ci.atticCache` — per-repo attic binary cache (`modules/attic-cache.nix`)

| Option | Type | Default | Description |
| --- | --- | --- | --- |
| `enable` | bool | `false` | Enable the fleet attic binary cache (per-repo write scoping; `atticd` loopback :4130 + per-repo cache bootstrap). |
| `package` | package | `pkgs.attic-server` | atticd package. |
| `clientPackage` | package | `pkgs.attic-client` | `attic` CLI package used by the bootstrap. |
| `port` | port | `4130` | TCP port atticd listens on (host loopback; guests reach it via slirp); must match `pool.atticServerUrl`. |
| `secretFile` | path | **required** | Env file with `ATTIC_SERVER_TOKEN_RS256_SECRET_BASE64` (`openssl genrsa -traditional 4096 \| base64 -w0`). |
| `storagePath` | path | `"/var/lib/atticd/storage"` | Local storage directory (under atticd's StateDirectory). |
| `databasePath` | path | `"/var/lib/atticd/server.db"` | Local sqlite database file (persists across restarts). |
| `allowedHosts` | list of str | `[ "127.0.0.1:<port>" "10.0.2.2:<port>" ]` | Literal `Host` headers atticd accepts (guests send `10.0.2.2:<port>`, the host `127.0.0.1:<port>`); do not relax. |
| `repos` | list of str | names of `pool.repos` | Caches to bootstrap (one per repo); set explicitly only for caches the pool does not serve. |
| `keyFile` | path | `"/var/lib/fegies-attic/cache-keys"` | `{cache, public_key}` NDJSON entries (one per line) read into the VM seed (public trust anchor, 0644). |
| `retentionPeriod` | null or str | `null` | Per-cache attic retention (e.g. `"7d"`); `null` ⇒ atticd GC never discards by age. |
| `admWrapper` | package | unit-safe `atticd-atticadm` wrapper | `atticd-atticadm`-compatible executable the slot launcher uses for token minting (loads the secret env file per invocation). |

### `fegies.ci.nixMirror` — nginx pull-through mirror (`modules/nix-mirror.nix`)

| Option | Type | Default | Description |
| --- | --- | --- | --- |
| `enable` | bool | `false` | Enable the host-side nginx pull-through mirror of the nix binary cache (default upstream `https://cache.nixos.org`); guests substitute from `http://10.0.2.2:<port>`. |
| `package` | package | `pkgs.nginx` | nginx package the mirror runs. |
| `port` | port | `4129` | Loopback TCP port the mirror listens on; the guest `nix.conf` substitutes from `10.0.2.2:<port>`. |
| `maxCacheSize` | str | `"100G"` | On-disk size cap for the pull-through cache (`proxy_cache_path max_size=`; plain number with optional `k`/`m`/`g`/`t` suffix, e.g. `"50G"`). |
| `upstream` | str | `"https://cache.nixos.org"` | Upstream origin (`scheme://host[:port]`, no path). Must be `https://` for any non-loopback host: an assertion rejects plain `http://` unless the host is a loopback stub (`127.0.0.1`, `localhost`, `[::1]`, with or without a port) — the flake checks/tests use `http://127.0.0.1:<port>`. |
| `mirrorFlakeRegistry` | bool | `false` | Also serve a cached copy of the global flake registry JSON on a second vhost at `port+1` (guests use `flakeRegistryUrl`). |
| `flakeRegistryUpstream` | str | `"https://channels.nixos.org"` | Upstream origin (`scheme://host[:port]`) for the flake-registry vhost; only used when `mirrorFlakeRegistry` is enabled. Same `https://`-unless-loopback assertion as `upstream`. |
| `mirrorUrl` | str (read-only) | derived `http://10.0.2.2:<port>` | Guest-side substituter URL (single source of truth for the guest `nix.conf`). |
| `flakeRegistryUrl` | str (read-only) | derived `http://10.0.2.2:<port+1>/flake-registry.json` | URL for the guest's `nix.settings.flake-registry`; usable when `mirrorFlakeRegistry` is enabled. |
| `configFile` | path (read-only, hidden) | generated nginx config | Internal plumbing exposed for `nginx -t` checks/tests. |

Mirror hardening (not options, always on): every proxying `location` is
GET/HEAD-only via nginx `limit_except` (non-GET/HEAD answers 403, never
proxied); access logging is conditional so 2xx/3xx cache traffic stays silent
while **4xx/5xx responses land in the journal** for runaway-loop/broken-
upstream visibility; no per-IP `limit_req` (all guests share the slirp NAT
source 10.0.2.15 → 10.0.2.2, so a per-IP bucket would throttle the whole
fleet and break parallel `nix` fetches).

### `fegies.ci.nestedKvm` — host nested-KVM guarantee (`modules/nested-kvm.nix`)

| Option | Type | Default | Description |
| --- | --- | --- | --- |
| `enable` | bool | `false` | Declaratively guarantee nested KVM: adds both `options kvm-intel nested=1` and `options kvm_amd nested=1` modprobe options and a boot-blocking `fegies-ci-nested-kvm-check.service` oneshot that asserts the runtime state (vendor module present, `nested` reads Y/1, `/dev/kvm` chardev). When the pool is also enabled, pool slots + dispatcher require/order after the check. |

### `fegies.ci.runnerVm` — guest-side runner VM appliance (`modules/vm-image.nix`)

These options configure the VM image itself (appliance built via
`fegies-ci.lib.mkRunnerImage { runnerVm = { … }; }` / `packages.ci-vm`); they
are not host options, but may be set on a NixOS configuration that enables the
guest module.

| Option | Type | Default | Description |
| --- | --- | --- | --- |
| `enable` | bool | `false` | Enable per-job CI runner behavior (ephemeral Forgejo runner in a disposable VM). |
| `package` | package | `pkgs.forgejo-runner` | Forgejo runner package. |
| `seedName` | str | `"opt/org.fegies/ci-seed"` | fw_cfg name under which the pool injects the seed JSON (forgejo_url, uuid, token, cache_url, cache_secret, optional handle, optional nix cache fields). |
| `labels` | list of str | `[ "nixos-kvm:host" ]` | Backend labels this VM declares to Forgejo (workflows dispatch on these via `runs-on`). |
| `timeout` | str | `"2h"` | Per-job timeout; must stay below `pool.runtimeMaxSec` (default `2h30m`). |
| `fetchInterval` | str | `"3s"` | How often the idle VM polls Forgejo for a job. |
| `cacheEnabled` | bool | `true` | Whether jobs get access to the fleet Actions cache via the in-VM proxy. |
| `extraSystemPackages` | list of package | `[]` | Extra packages jobs may rely on inside the VM. |
| `nestedKvmHostPassthrough` | bool | `true` | Pass the nested-KVM modprobe options through to the appliance so the guest's kvm vendor module exposes nested virtualization (pipeline test-VMs can boot with `-cpu host`). |

## Repo layout

| Path | Purpose |
| --- | --- |
| `flake.nix` | flake outputs: `nixosModules.default` (the `modules/` tree with the flake's own outputs threaded in as the `fegiesCi` module argument, so `fegies.ci.pool.image` defaults to `packages.<system>.ci-vm`), `lib.mkRunnerImage`, `packages.<system>.ci-vm` (linkFarm of the four direct-kernel artifacts), `packages.<system>.fegies-ci-dispatch` (launcher + dispatcher), `forgejo-runner`, `apps.e2e`, dev shell, wiring `checks` |
| `modules/pool.nix` | host-side: on-demand pool — dispatcher unit `fegies-ci-pool-dispatch`, per-job template `fegies-ci-pool@<repo>.<handle>` (`ExecStart = fegies-ci-run %i`, `RuntimeMaxSec` 2h30m, `MemoryMax = memory + 512M`), `fegies-ci-vms.slice`, polkit rule, options (`repos[].slots`, `dispatchTokenFile`, `pollIntervalSeconds`, `claimTimeoutSeconds`, `diskGraceSeconds`, `minFreeMiB`, `maxConcurrent`, `maxLaunchesPerHandle`, `runtimeMaxSec`, `vmsMemoryMax`) |
| `lib/fegies-ci-dispatch/` | Rust crate: `fegies-ci-run` per-job launcher (job.json → register org runner → seed + raw sparse disks + host-side `mkfs.ext4` → exec qemu) and `fegies-ci-dispatch` dispatcher loop (org jobs list poll, D-Bus UnitRemoved wake, admission, orphan/disk sweeps) |
| `modules/cache-server.nix` | host-side: persistent `forgejo-runner cache-server` (loopback bind) |
| `modules/nix-mirror.nix` | host-side: nginx pull-through mirror of `cache.nixos.org` (loopback :4129, size-capped `proxy_cache`, signed byte-passthrough, GET/HEAD-only proxying, 4xx/5xx journal logging, https-unless-loopback upstream assertion) |
| `modules/attic-cache.nix` | host-side: `atticd` on loopback :4130 + idempotent per-repo cache bootstrap (public caches + public-key map) |
| `modules/nested-kvm.nix` | host-side: `fegies.ci.nestedKvm` — vendor-agnostic nested-KVM guarantee (`kvm_amd`/`kvm-intel` nested=1 modprobe options + boot-blocking `fegies-ci-nested-kvm-check` oneshot; pool template + dispatcher require it) |
| `modules/secrets.nix` | host-side: `fegies.ci.secrets` — first-boot host generation of the cache HMAC secret + atticd RS256 env file (`fegies-ci-secrets-gen` oneshot, generate-missing only, never overwrites; consumers default to the generated paths and order/want it) |
| `modules/vm-image.nix` | guest-side: per-job runner VM appliance (direct-kernel boot: overlay root over the squashfs store, fw_cfg seed → handle-aware `one-job --handle` → poweroff; boot-rendered `nix.conf` + push hook) |
| `lib/fegies-ci-nested-kvm-check.sh` | env-parametrized: host nested-KVM verdict (vendor module + `nested` Y/1 + `/dev/kvm` chardev); LOUD reload/remedy journal on failure |
| `lib/fegies-ci-nix-push-hook.sh` | guest-side nix `post-build-hook`: `attic push --no-closure` of `OUT_PATHS` (never fails the build; skips `pull_request` events) |
| `lib/mk-runner-image.nix` | builds the four direct-kernel artifacts from the VM config (kernel-free zstd squashfs of the stage-2 tree + kernel/initrd/kernel-params) |
| `tests/` | mock Forgejo (v15.0.12 Actions API subset incl. jobs list + org repos) + unittest contracts (mock REST, push-hook, nested-KVM check, nix-mirror) + the e2e harness (dispatch leg + launcher) |
| `docs/PLAN.md` | the full investigation & plan |
| `docs/PRODUCTION.md` | per-host pre-roll checklist + on-call runbook |
