# fegies-ci

Forgejo Actions CI runner fleet for `gitea.fegies.me`: **one ephemeral runner
VM per build job**, host-managed, with a controlled shared build cache.

- Design rationale and rollout plan: [`docs/PLAN.md`](docs/PLAN.md)
- based on **stable nixpkgs** (`nixos-26.11`)
- status: scaffold — validate per [`docs/PLAN.md §6`](docs/PLAN.md#6-rollout-plan) before production use

## How it works

```
host (bare metal, /dev/kvm)
 ├─ fegies-ci-pool@<slot>.service   registers an ephemeral runner, boots a
 │                                  per-job VM (qcow2 overlay on a shared
 │                                  Nix-built image), tears down after one job
 └─ fegies-ci-cache-server          persistent Actions cache for the fleet
```

Each job VM registers itself as an **ephemeral** Forgejo runner
(`ephemeral: true`, `forgejo-runner one-job`), receives *exactly one* job, and
is deleted server-side afterwards. Secrets never enter the job except the
ephemeral token (single-use) and Forgejo's own per-run token — see the
[security model](docs/PLAN.md#4-security-model).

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
| `flake.nix` | flake outputs: `nixosModules.default`, `lib.mkRunnerImage`, `packages.<system>.ci-vm` |
| `modules/pool.nix` | host-side: per-slot systemd template unit (register → boot VM → recycle) |
| `modules/vm-image.nix` | guest-side: per-job runner VM (fw_cfg seed → one-job → poweroff) |
| `modules/cache-server.nix` | host-side: persistent `forgejo-runner cache-server` |
| `lib/mk-runner-image.nix` | wraps the VM config into a qcow2 image via `make-disk-image.nix` |
| `docs/PLAN.md` | the full investigation & plan |
