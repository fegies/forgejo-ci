# fegies-ci

Forgejo Actions CI runner fleet for `gitea.fegies.me`: **one ephemeral runner
VM per build job**, host-managed, with a controlled, repo-scoped build cache.

- Design rationale and rollout plan: [`docs/PLAN.md`](docs/PLAN.md)
- based on **stable nixpkgs** (`nixos-26.11`)
- status (2026-12-30): on-demand pool (dispatcher + per-job VM instances via
  the Rust launcher), `nix flake check` green (10 checks), 44 python unit tests
  green (1 environmental skip) + Rust crate tests (39 + 20), and the e2e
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
nix flake check        # 10 checks: host-config-wiring, pool-autostart-wiring, pool-repo-scoping,
                       # direct-kernel-wiring, ci-vm-stage2-kernel-free, ci-vm-nested-kvm-guest,
                       # nested-kvm-host-wiring, atticd-roundtrip, nix-mirror-nginx-t, nix-mirror-runtime
nix develop -c python3 -m unittest discover -s tests -v  # 45 tests: 44 green, 1 environmental skip
nix build .#fegies-ci-dispatch && (cd lib/fegies-ci-dispatch && cargo test)  # Rust: 39 dispatcher + 15 launcher tests
nix run .#e2e          # e2e harness — real KVM direct-kernel boot + dispatch leg (expects /dev/kvm)
```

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
            cacheServer = {
              enable = true;
              secretFile = "/path/to/cache-secret";   # openssl rand -hex 32
            };
            nixMirror.enable = true;                  # pull-through mirror of cache.nixos.org, loopback :4129
            nestedKvm.enable = true;                  # nested-KVM host guarantee (dev box: AMD, kvm_amd nested=1) — modprobe options + boot-time check gates slots
            atticCache = {
              enable = true;                          # per-repo attic caches, loopback :4130
              secretFile = "/path/to/atticd-env";     # ATTIC_SERVER_TOKEN_RS256_SECRET_BASE64=…
            };                                        # (openssl genrsa -traditional 4096 | base64 -w0)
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
              cacheSecretFile = "/path/to/cache-secret";         # same file as above
              # optional knobs (defaults shown):
              # pollIntervalSeconds = 10; claimTimeoutSeconds = 60;
              # diskGraceSeconds = 120; minFreeMiB = 1024; maxConcurrent = null;
              # maxLaunchesPerHandle = 3; runtimeMaxSec = "2h30m"; vmsMemoryMax = null;
              # the direct-kernel image: linkFarm of system.squashfs /
              # kernel / initrd / kernel-params (see lib/mk-runner-image.nix
              # for building custom variants via fegies-ci.lib.mkRunnerImage)
              image = fegies-ci.packages.x86_64-linux.ci-vm;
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

## Repo layout

| Path | Purpose |
| --- | --- |
| `flake.nix` | flake outputs: `nixosModules.default`, `lib.mkRunnerImage`, `packages.<system>.ci-vm` (linkFarm of the four direct-kernel artifacts), `packages.<system>.fegies-ci-dispatch` (launcher + dispatcher), `forgejo-runner`, `apps.e2e`, dev shell, wiring `checks` |
| `modules/pool.nix` | host-side: on-demand pool — dispatcher unit `fegies-ci-pool-dispatch`, per-job template `fegies-ci-pool@<repo>.<handle>` (`ExecStart = fegies-ci-run %i`, `RuntimeMaxSec` 2h30m, `MemoryMax = memory + 512M`), `fegies-ci-vms.slice`, polkit rule, options (`repos[].slots`, `dispatchTokenFile`, `pollIntervalSeconds`, `claimTimeoutSeconds`, `diskGraceSeconds`, `minFreeMiB`, `maxConcurrent`, `maxLaunchesPerHandle`, `runtimeMaxSec`, `vmsMemoryMax`) |
| `lib/fegies-ci-dispatch/` | Rust crate: `fegies-ci-run` per-job launcher (job.json → register org runner → seed + raw sparse disks + host-side `mkfs.ext4` → exec qemu) and `fegies-ci-dispatch` dispatcher loop (org jobs list poll, D-Bus UnitRemoved wake, admission, orphan/disk sweeps) |
| `modules/cache-server.nix` | host-side: persistent `forgejo-runner cache-server` (loopback bind) |
| `modules/nix-mirror.nix` | host-side: nginx pull-through mirror of `cache.nixos.org` (loopback :4129, size-capped `proxy_cache`, signed byte-passthrough) |
| `modules/attic-cache.nix` | host-side: `atticd` on loopback :4130 + idempotent per-repo cache bootstrap (public caches + public-key map) |
| `modules/nested-kvm.nix` | host-side: `fegies.ci.nestedKvm` — vendor-agnostic nested-KVM guarantee (`kvm_amd`/`kvm-intel` nested=1 modprobe options + boot-blocking `fegies-ci-nested-kvm-check` oneshot; pool template + dispatcher require it) |
| `modules/vm-image.nix` | guest-side: per-job runner VM appliance (direct-kernel boot: overlay root over the squashfs store, fw_cfg seed → handle-aware `one-job --handle` → poweroff; boot-rendered `nix.conf` + push hook) |
| `lib/fegies-ci-nested-kvm-check.sh` | env-parametrized: host nested-KVM verdict (vendor module + `nested` Y/1 + `/dev/kvm` chardev); LOUD reload/remedy journal on failure |
| `lib/fegies-ci-nix-push-hook.sh` | guest-side nix `post-build-hook`: `attic push --no-closure` of `OUT_PATHS` (never fails the build; skips `pull_request` events) |
| `lib/mk-runner-image.nix` | builds the four direct-kernel artifacts from the VM config (kernel-free zstd squashfs of the stage-2 tree + kernel/initrd/kernel-params) |
| `tests/` | mock Forgejo (v15.0.12 Actions API subset incl. jobs list + org repos) + unittest contracts (mock REST, push-hook, nested-KVM check, nix-mirror) + the e2e harness (dispatch leg + launcher) |
| `docs/PLAN.md` | the full investigation & plan |
| `docs/PRODUCTION.md` | per-host pre-roll checklist + on-call runbook |
