# fegies-ci — Forgejo CI runner fleet

Design for a Forgejo Actions runner setup for `gitea.fegies.me`, delivered as a
flake based on **stable nixpkgs** (currently `nixos-26.11`).

## 1. Goal & requirements

Three hard properties:

1. **Builds run in an ephemeral environment per build** — nothing carries over.
2. **Build caching works, but in a controlled manner** — per-repository scoped,
   secret never exposed to builds, bounded retention.
3. **No credentials/tokens are available to the build itself.**

## 2. Verified facts (research 2026-12)

- **nixpkgs module status.** `services.forgejo-runner` (nixpkgs PR
  [#529621](https://github.com/NixOS/nixpkgs/pull/529621), merged 2026-08) is the
  modern module: UUID/token connections, `secrets` via systemd `LoadCredential`,
  auto-detected docker/podman runtimes. **It only supports persistent runners
  (`daemon`)** — `one-job`/ephemeral mode is explicitly unsupported, so this
  project deviates and consumes only the `forgejo-runner` *package*.
- **Ephemeral runners.** Forgejo supports runner registration with
  `ephemeral: true`: the runner receives **at most one job** and is then
  de-registered by the server (enforced, cannot be ignored). Only
  `forgejo-runner one-job` works in this mode (docs:
  [security](https://forgejo.org/docs/latest/admin/actions/security/#ephemeral-runners)).
  This is the recommended mode for runners created on demand — it makes a stolen
  runner token worthless after the single job.
- **Registration HTTP API** (Forgejo ≥ v15):
  `POST /api/v1/orgs/{org}/actions/runners` with `{"name": …, "ephemeral": true}`
  (admin/org/user/repo scopes) returns `{id, uuid, token}` directly usable by the
  runner — no separate registration step. See
  [forgejo-sdk issue #148](https://codeberg.org/mvdkleijn/forgejo-sdk/issues/148).
- **Actions cache.** The runner ships a cache proxy + cache server. Jobs get a
  one-time `ACTIONS_CACHE_URL` pointing at the *proxy*; the proxy signs requests
  towards the server with a shared HMAC secret that stays in the runner/cache
  server. Entries are per-repository; **PR write isolation** is built in (fork
  PR writes are namespaced to the PR ref; only merged branches write to the
  shared namespace). Entries expire after 7 days unused / 30 days absolute.
  `forgejo-runner cache-server` runs the server standalone
  (`cache.external_server` points runners at it).
- **Job-side credentials are platform-inherent.** Forgejo injects an automatic
  per-run token (`FORGEJO_TOKEN`/`GITHUB_TOKEN`) into every step: short-lived,
  scoped to the triggering repository, read-only for fork PRs. It cannot be
  turned off (upstream intends to make it read-only outright). Nothing we deploy
  adds credentials beyond this.
- **Containers-in-containers is fragile.** Rootless Podman inside a
  user-namespaced systemd-nspawn container hits known rough edges
  (crun `proc` mount EPERM, [podman #22218](https://github.com/containers/podman/issues/22218),
  manual cgroup2 delegation). Fully-unprivileged nspawn cannot pass `/dev/kvm`
  at all (device nodes must be created outside the user namespace). This ruled
  out the earlier nested-container designs.
- **VM-per-job avoids all of that.** A QEMU/KVM guest is a normal kernel:
  rootful tooling inside is fine (single job, disposable), and Podman/Docker
  inside behave as on bare metal. The cost: **nested KVM** for NixOS VM tests
  (host CPU `nested` flag + `-cpu host`), roughly a 10–30% penalty on test VMs,
  and it rules out Firecracker-style hypervisors that forbid nesting.

## 3. Architecture

```
host (bare metal NixOS, /dev/kvm)
├─ fegies-ci-pool@{1..N}.service       N concurrency slots; Restart=always;
│   1. register ephemeral runner: POST /api/v1/orgs/fegies/actions/runners
│      {"name":"fegies-ci-slot-<n>","ephemeral":true}   (org token, host-side only)
│   2. boot per-job VM:
│      - Nix-built qcow2 image + fresh qcow2 overlay per boot (discarded)
│      - seed via qemu -fw_cfg name=opt/org.fegies/ci-seed,file=… (JSON:
│        forgejo_url, uuid, token, cache_url, cache_secret)
│      - -enable-kvm -cpu host -nic user,model=virtio-net-pci -nographic
│   3. VM takes exactly one job (forgejo-runner one-job), powers off;
│      RuntimeMaxSec recycles idle slots; Forgejo deletes the ephemeral runner
└─ fegies-ci-cache-server.service      persistent host-side cache server
    (fixed secret, fixed disk, 7d/30d retention)
```

Inside the VM (see `modules/vm-image.nix`):

- reads the seed from fw_cfg at boot, writes `config.yaml` + cache secret under
  `/run/fegies-ci` (mode 0600),
- `forgejo-runner one-job` with a `host` backend label — steps run **directly
  in the disposable VM**; the VM *is* the ephemeral build environment,
- after the job (success or failure): poweroff.
- Rootful Podman inside the VM for `docker://` labels is a *later* phase; the
  per-job VM makes nested-container concerns moot when we get there.

## 4. Security model

| Secret | Lives in | Reachable by builds? |
| --- | --- | --- |
| Org API token (runner registration) | host only (`LoadCredential` on pool units) | **No** — never enters a VM |
| Ephemeral runner UUID/token | injected into the VM per boot | Yes, but server-enforced single-use; worthless after the job |
| Cache HMAC secret | host cache server + in-VM runner proxy (`LoadCredential`/seed) | **No** — jobs only get a one-time proxied `ACTIONS_CACHE_URL` |
| Registry credentials | nowhere | **No** — images are Nix-built; no registry logins |
| Nix binary cache | `cache.nixos.org`, read-only, public | uses no credentials |
| Forgejo automatic run token | injected per run by Forgejo | Yes — platform-inherent: repo-scoped, short-lived, read-only for forks |

## 5. Trade-offs accepted

- **Nested KVM** for NixOS integration tests inside the job VM (~10–30%; needs
  host `kvm_intel nested=1` and `-cpu host` on the job VM).
- **Boot latency** ~5–15 s per job (VM boot before the runner polls) — negligible
  vs. multi-minute jobs.
- **Idle cost**: warm pool of N VMs polling (`RuntimeMaxSec` recycles idle
  slots). A later phase can boot VMs on demand by watching the Forgejo task API.
- **Housekeeping**: ephemeral runners that never receive a job linger in Forgejo
  until its own timeout; the pool periodically prunes stale entries via
  `GET/DELETE /api/v1/orgs/fegies/actions/runners/{id}`.

## 6. Rollout plan

1. **Smoke test the kernel boundary first**: boot the image, run a trivial
   NixOS VM test inside it, confirm nested KVM acceleration
   (`/dev/kvm` present in guest, QEMU reports KVM, no device-cgroup denials).
2. Pool prototype: one `fegies-ci-pool@1` slot + scratch repo workflow
   (`runs-on: nixos-kvm`) doing `echo` + `nix flake check` on a sample flake.
3. Cache server on the host + `actions/cache` round-trip: restore/save, then
   verify PR write isolation (PR job cannot read/write the main branch cache).
4. Scale to N slots; wire the first real workflow (`projectMercury`:
   `npm run check`/`test`, `dotnet build`/`test` via its flake dev shells).
5. Later phases: podman-in-VM labels for GitHub-compatible actions; on-demand
   booting; possible upstream nixpkgs contribution (module support for
   `one-job`/ephemeral mode).

## 7. Status of the Nix implementation

**Verified as of 2026-12-12** (via `nix flake check` + a real `nix build .#ci-vm`):

- `forgejo-runner` exists in nixos-26.11 (**v13.3.0**); the default `ci-vm`
  image builds; the disk image output file is **`nixos.qcow2`** (pool module
  references it accordingly).
- `forgejo-runner one-job` (v13.3.0) parses `--config` (global `-c`) and has a
  `--wait` flag ("waits until task has been assigned") — the VM's runner unit
  uses `--wait`, so idle slots poll until Forgejo offers a job.

**Still to verify live** (rollout steps 1–2 must gate production use):

- grub boots unattended under `qemu -nographic` (`console=ttyS0`,
  `boot.loader.timeout = 0`).
- nested KVM inside the job VM (host `nested` flag + `-cpu host`) — the
  requirement the whole design leans on.
- `cache-server` bind address (slirp guest → host loopback via `10.0.2.2`), and
  the full `actions/cache` round trip incl. PR write isolation.
- API scopes required for org-scoped runner registration (`write:action`
  and/or `write:organization`).
- End-to-end seed path: fw_cfg → `fegies-ci-runner` unit → one job → poweroff.

## 8. References

- Forgejo: [runner registration](https://forgejo.org/docs/latest/admin/actions/registration/),
  [securing Actions deployments](https://forgejo.org/docs/latest/admin/actions/security/),
  [cache docs](https://forgejo.org/docs/latest/user/actions/advanced-features/#cache)
- nixpkgs: `services.forgejo-runner`
  ([module](https://github.com/NixOS/nixpkgs/blob/master/nixos/modules/services/continuous-integration/forgejo-runner.nix),
  [PR #529621](https://github.com/NixOS/nixpkgs/pull/529621))
- systemd-nspawn device/userns background:
  [systemd-nspawn(1)](https://www.freedesktop.org/software/systemd/man/latest/systemd-nspawn.html),
  [podman #22218](https://github.com/containers/podman/issues/22218)
- [NixOS 26.11 announcement](https://nixos.org/blog/announcements/2026/nixos-2611/)
