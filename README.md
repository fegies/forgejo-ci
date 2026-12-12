# fegies-ci

Forgejo Actions CI runner fleet for `gitea.fegies.me`: **one ephemeral runner
VM per build job**, host-managed, with a controlled shared build cache.

- Design rationale and rollout plan: [`docs/PLAN.md`](docs/PLAN.md)
- based on **stable nixpkgs** (`nixos-26.11`)
- status (2026-12-12): `nix flake check` green (incl. both wiring checks), 30
  unit tests green, and the e2e harness **green** (`nix run .#e2e`, real KVM
  boot of the runner image against a mock Forgejo, 2× ~91 s) — see
  [`docs/PLAN.md §7`](docs/PLAN.md#7-status-of-the-nix-implementation);
  remaining live gates + per-host pre-roll checklist: [`docs/PRODUCTION.md`](docs/PRODUCTION.md)

## How it works

```
host (bare metal, /dev/kvm)
 ├─ fegies-ci-pool@<slot>.service   registers an ephemeral runner, boots a
 │                                  per-job VM (qcow2 overlay on a shared
 │                                  Nix-built image), tears down after one job
 ├─ fegies-ci-prune.timer           deletes registered-but-never-jobed
 │                                  runners via the API (ledger-driven)
 ├─ fegies-ci-pool-reset.timer      self-heals failed slots (reset-failed)
 └─ fegies-ci-cache-server          persistent Actions cache for the fleet
```

Each job VM registers itself as an **ephemeral** Forgejo runner
(`ephemeral: true`, `forgejo-runner one-job`), receives *exactly one* job, and
is deleted server-side afterwards — the runner token is worthless after that.
The accepted residual: the VM's fw_cfg seed (uuid, token, cache HMAC secret)
is readable by the guest for its whole lifetime — jobs run as the same user
as the in-VM runner — so a malicious *trusted* job could abuse the cache
secret to forge cache requests for any repo until it is rotated. This is a
host-owned risk; only org-owned workflows reach these runners, the fleet
cache binds to host loopback, and the secret is rotated periodically — see the
[security model](docs/PLAN.md#4-security-model) and
[production checklist](docs/PRODUCTION.md).

## Verification status

```bash
nix flake check                                          # wiring checks + image eval
nix develop -c python3 -m unittest discover -s tests -v  # 30 contract tests vs. a mock Forgejo
nix run .#e2e                                            # e2e harness — real KVM boot chain (expects /dev/kvm)
```

`tests/` mocks the Forgejo v15.0.12 Actions API and runs the real
`lib/fegies-ci-{register,prune}.sh` against it. What is verified vs. what
still gates production use: [`docs/PLAN.md §7`](docs/PLAN.md#7-status-of-the-nix-implementation).

## Using the flake

```nix
{
  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-26.11";
    fegies-ci.url = "git+https://gitea.fegies.me/fegies/fegies-ci.git";
    # while unpublished: "path:~/projects/fegies-ci"
  };

  outputs = { self, nixpkgs, fegies-ci, ... }: {
    nixosConfigurations.ci-host = nixpkgs.lib.nixosSystem {
      system = "x86_64-linux";
      modules = [
        fegies-ci.nixosModules.default
        ({ config, ... }: {
          fegies.ci.cacheServer = {
            enable = true;
            secretFile = "/path/to/cache-secret";
          };
          fegies.ci.pool = {
            enable = true;
            slots = 2;
            forgejo = {
              url = "https://gitea.fegies.me";
              org = "fegies";
              runnerTokenFile = "/path/to/org-api-token";
            };
            cacheSecretFile = "/path/to/cache-secret"; # same file as above
            image = fegies-ci.lib.mkRunnerImage { };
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
| `flake.nix` | flake outputs: `nixosModules.default`, `lib.mkRunnerImage`, `packages.<system>.ci-vm` (+ `forgejo-runner`), dev shell, wiring `checks` |
| `modules/pool.nix` | host-side: per-slot systemd template unit (register → boot VM → recycle; `slots` + `autostart` want-links, hardened unit, `RuntimeMaxSec` recycling) |
| `modules/prune.nix` | host-side: `fegies-ci-prune.timer` — ledger-driven deletion of stale ephemeral runners |
| `modules/vm-image.nix` | guest-side: per-job runner VM (fw_cfg seed → one-job → poweroff) |
| `modules/cache-server.nix` | host-side: persistent `forgejo-runner cache-server` (loopback bind) |
| `lib/fegies-ci-register.sh` | env-parametrized: POST registration, write seed JSON + ledger line |
| `lib/fegies-ci-boot.sh` | env-parametrized: fresh qcow2 overlay + qemu argv, `exec` qemu as the unit's PID 1 |
| `lib/fegies-ci-prune.sh` | env-parametrized: ledger replay → `DELETE` stale runners (soft-fails on API errors) |
| `lib/mk-runner-image.nix` | wraps the VM config into a qcow2 image via `make-disk-image.nix` |
| `tests/` | mock Forgejo (v15.0.12 Actions API subset) + 30 unittest: REST + register/prune script contracts |
| `docs/PLAN.md` | the full investigation & plan |
| `docs/PRODUCTION.md` | per-host pre-roll checklist + on-call runbook |
