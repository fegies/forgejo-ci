# fegies-ci

Forgejo Actions CI runner fleet for `gitea.fegies.me`: **one ephemeral runner
VM per build job**, host-managed, with a controlled, repo-scoped build cache.

- Design rationale and rollout plan: [`docs/PLAN.md`](docs/PLAN.md)
- based on **stable nixpkgs** (`nixos-26.11`)
- status (2026-12-13): `nix flake check` green (10 checks), 60 unit tests
  green (2 environmental skips), and the e2e harness **green** (`nix run .#e2e`,
  real KVM direct-kernel boot of the runner image against a mock Forgejo —
  boot ~7 s, ~83 s wall) — see
  [`docs/PLAN.md §7`](docs/PLAN.md#7-status-of-the-nix-implementation);
  remaining live gates + per-host pre-roll checklist:
  [`docs/PRODUCTION.md`](docs/PRODUCTION.md)

## How it works

```
host (bare metal NixOS, /dev/kvm)
 ├─ fegies-ci-pool@<repo>.<n>.service  per-repo warm pool: registers an
 │                                     EPHEMERAL repo-scoped runner (repo
 │                                     PAT), mints a 9 h attic push token
 │                                     for that repo's cache, boots a
 │                                     per-job VM, tears down after one job
 │                                     (RuntimeMaxSec 8 h recycles slots)
 ├─ fegies-ci-prune.timer              deletes registered-but-never-jobed
 │                                     runners via the API (ledger-driven)
 ├─ fegies-ci-pool-reset.timer         self-heals failed slots (reset-failed)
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
no boot disk: `lib/fegies-ci-boot.sh` QEMU-loads kernel + initrd directly and
attaches the squashfs **read-only** plus three **fresh thin qcow2 disks per
job** (nix-upper 40 G / tmp 16 G / repo 8 G, `discard=unmap`, deleted after
the job). Guest root is a single overlayfs over the whole `/nix` tree
(squashfs lower + fresh ext4 upper); `/tmp` and the runner workspace get
their own disks.

Each job VM registers itself as an **ephemeral** Forgejo runner
(`ephemeral: true`, `forgejo-runner one-job`), receives *exactly one* job, and
is deleted server-side afterwards — the runner token is worthless after that.

The accepted residual: the VM's fw_cfg seed (uuid, runner token, cache HMAC
secret and — when attic is on — the 9 h per-repo attic push token) is readable
by the guest for its whole lifetime, and jobs run as the same user as the
in-VM runner. Blast radius is contained by construction: slots are
**repo-pinned** (a slot only ever picks up its repo's jobs, and its attic
token is pattern-scoped to that repo's cache only), the token's **9 h TTL**
dies with the slot budget, all cache servers bind to **host loopback**, and
the push hook's fork-PR guard is depth-of-defense only — so a malicious
fork-PR can poison **only its own repo's** cache for ≤9 h, the same residual
class as repo R trusting its own workflows. See the
[security model](docs/PLAN.md#4-security-model) and the
[production checklist](docs/PRODUCTION.md).

## Verification status

```bash
nix flake check                                          # 10 checks: wiring + mirror + attic + direct-kernel + nested-kvm
nix develop -c python3 -m unittest discover -s tests -v  # 62 tests: 60 green, 2 environmental skips
nix run .#e2e                                            # e2e harness — real KVM direct-kernel boot (expects /dev/kvm)
```

`tests/` mocks the Forgejo v15.0.12 Actions API and runs the real
`lib/fegies-ci-{register,prune,nix-push-hook}.sh` against it (plus the nginx
mirror contract against a stub origin). What is verified vs. what still gates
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
              # one warm-pool slot group per repo (per-repo CI concurrency):
              repos = [{
                name = "projectMercury";
                slots = 2;
                runnerTokenFile = "/path/to/projectMercury-pat";
              }];
              forgejo = {
                url = "https://gitea.fegies.me";
                org = "fegies";
                runnerTokenFile = "/path/to/org-api-token"; # housekeeping/prune only
              };
              cacheSecretFile = "/path/to/cache-secret";  # same file as above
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
| `flake.nix` | flake outputs: `nixosModules.default`, `lib.mkRunnerImage`, `packages.<system>.ci-vm` (linkFarm of the four direct-kernel artifacts, + `forgejo-runner`), `apps.e2e`, dev shell, wiring `checks` |
| `modules/pool.nix` | host-side: per-repo warm pool — systemd template unit `fegies-ci-pool@<repo>.<n>` (register → mint attic token → boot VM → recycle; per-repo PATs, hardened unit, `RuntimeMaxSec` recycling) |
| `modules/prune.nix` | host-side: `fegies-ci-prune.timer` — ledger-driven deletion of stale ephemeral runners |
| `modules/cache-server.nix` | host-side: persistent `forgejo-runner cache-server` (loopback bind) |
| `modules/nix-mirror.nix` | host-side: nginx pull-through mirror of `cache.nixos.org` (loopback :4129, size-capped `proxy_cache`, signed byte-passthrough) |
| `modules/attic-cache.nix` | host-side: `atticd` on loopback :4130 + idempotent per-repo cache bootstrap (public caches + public-key ledger) |
| `modules/nested-kvm.nix` | host-side: `fegies.ci.nestedKvm` — vendor-agnostic nested-KVM guarantee (`kvm_amd`/`kvm-intel` nested=1 modprobe options + boot-blocking `fegies-ci-nested-kvm-check` oneshot; pool slots require it) |
| `modules/vm-image.nix` | guest-side: per-job runner VM appliance (direct-kernel boot: overlay root over the squashfs store, fw_cfg seed → one-job → poweroff; boot-rendered `nix.conf` + push hook) |
| `lib/fegies-ci-register.sh` | env-parametrized: POST registration (org- or repo-scoped), mint the slot's attic token, write seed JSON + ledger line |
| `lib/fegies-ci-boot.sh` | env-parametrized: fresh per-job disks + direct-kernel qemu argv (`-kernel/-initrd/-append`), `exec` qemu as the unit's PID 1 |
| `lib/fegies-ci-prune.sh` | env-parametrized: ledger replay → `DELETE` stale runners (soft-fails on API errors) |
| `lib/fegies-ci-nested-kvm-check.sh` | env-parametrized: host nested-KVM verdict (vendor module + `nested` Y/1 + `/dev/kvm` chardev); LOUD reload/remedy journal on failure |
| `lib/fegies-ci-nix-push-hook.sh` | guest-side nix `post-build-hook`: `attic push --no-closure` of `OUT_PATHS` (never fails the build; skips `pull_request` events) |
| `lib/mk-runner-image.nix` | builds the four direct-kernel artifacts from the VM config (kernel-free zstd squashfs of the stage-2 tree + kernel/initrd/kernel-params) |
| `tests/` | mock Forgejo (v15.0.12 Actions API subset) + unittest contracts (register/prune/push-hook/nix-mirror) + the e2e harness |
| `docs/PLAN.md` | the full investigation & plan |
| `docs/PRODUCTION.md` | per-host pre-roll checklist + on-call runbook |
