# fegies-ci — Forgejo CI runner fleet

Design for a Forgejo Actions runner setup for `gitea.fegies.me`, delivered as a
flake based on **stable nixpkgs** (currently `nixos-26.11`).

## 1. Goal & requirements

Three hard properties:

1. **Builds run in an ephemeral environment per build** — nothing carries over.
2. **Build caching works, but in a controlled manner** — per-repository scoped,
   secret never exposed to builds, bounded retention.
3. **No credentials/tokens are available to the build itself.** (Design
   target; one accepted residual — the fw_cfg seed's guest readability — is
   documented in §4.)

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
- **Runner list API has no registration timestamps** (verified against the
  live v15.0.12 swagger): `GET /api/v1/orgs/{org}/actions/runners` is a bare
  JSON array of `ActionRunner` (Gitea-style `page`/`limit` pagination,
  `X-Total-Count` header). Staleness bookkeeping is therefore ours: the pool
  keeps a host-side ledger (`<id> <epoch> <slot>`) as the prune source of
  truth.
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
  adds credentials beyond this. (Non-deliberate exposure — the fw_cfg seed's
  readability to the job — is the accepted residual in §4.)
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
│   (autostart want-links per slot;    RuntimeMaxSec 8 h recycles slots
│    wiring asserted by flake checks)  (killing a still-running job too)
│   1. register ephemeral runner: POST /api/v1/orgs/fegies/actions/runners
│      {"name":"fegies-ci-slot-<n>","ephemeral":true}   (org token, host-side only)
│   2. boot per-job VM:
│      - Nix-built qcow2 image + fresh qcow2 overlay per boot (discarded)
│      - seed via qemu -fw_cfg name=opt/org.fegies/ci-seed,file=… (JSON:
│        forgejo_url, uuid, token, cache_url, cache_secret)
│      - -enable-kvm -cpu host -nic user,model=virtio-net-pci -nographic
│        (+ guest-agent virtio-serial channel and monitor socket)
│   3. VM takes exactly one job (forgejo-runner one-job --wait), powers off
│      gracefully via qemu-guest-agent; Forgejo deletes the ephemeral runner
│   4. housekeeping timers:
│      - fegies-ci-prune: ledger-driven DELETE of stale registered runners
│      - fegies-ci-pool-reset: self-heals a burned StartLimitBurst
└─ fegies-ci-cache-server.service      persistent host-side cache server
    (fixed secret, fixed disk, 7d/30d retention, binds 127.0.0.1)
```

Inside the VM (see `modules/vm-image.nix`):

- reads the seed from fw_cfg at boot, writes `config.yaml` + cache secret under
  `/run/fegies-ci` (mode 0600),
- `forgejo-runner one-job` with a `host` backend label — steps run **directly
  in the disposable VM**; the VM *is* the ephemeral build environment,
- after the job (success or failure): poweroff (graceful via `qemuGuest`,
  with an `ExecStopPost` poweroff backstop).
- Rootful Podman inside the VM for `docker://` labels is a *later* phase; the
  per-job VM makes nested-container concerns moot when we get there.

## 4. Security model

| Secret | Lives in | Reachable by builds? |
| --- | --- | --- |
| Org API token (runner registration + prune) | host only (`LoadCredential` on pool/prune units) | **No** — never enters a VM |
| Ephemeral runner UUID/token | injected into the VM per boot | Yes — rides in the seed (same user as the runner); but server-enforced single-use: **dead after the job**, no residual risk |
| Cache HMAC secret | host cache server + in-VM runner proxy (`LoadCredential`, enters VMs *inside the seed*) | **Yes — residual risk (below)**: jobs run as the same user as the proxy, so a malicious *trusted* job can forge cache requests for any repo (cross-repo poisoning) until rotation |
| Registry credentials | nowhere | **No** — images are Nix-built; no registry logins |
| Nix binary cache | `cache.nixos.org`, read-only, public | uses no credentials |
| Forgejo automatic run token | injected per run by Forgejo | Yes — platform-inherent: repo-scoped, short-lived, read-only for forks |

**Residual risk (accepted; owned by the host operators).** The fw_cfg seed is
readable by the guest for the VM's entire lifetime — the guest cannot scrub
it — and jobs run as the *same user* as the in-VM runner (host backend), so a
malicious **trusted** job can read the whole seed: uuid, ephemeral runner
token, cache HMAC secret. Impact is asymmetric: the uuid/token are dead after
the job (server-enforced), but the cache secret allows forging
restore/save requests against the fleet cache **for any repository** until
the secret is rotated. Mitigations, in order of leverage:

- only **org-owned workflows** reach these runner labels (fork PRs must not);
- the fleet cache server binds **host loopback only** (`host: 127.0.0.1`,
  verified empirically against runner v13.3.0, whose default binds all
  interfaces) — the remaining exposure is the host itself;
- rotate the cache secret periodically and after any suspicion
  (`openssl rand -hex 32`, per `fegies.ci.cacheServer.secretFile`); rotation
  procedure in [`PRODUCTION.md`](PRODUCTION.md).

## 5. Trade-offs accepted

- **Nested KVM** for NixOS integration tests inside the job VM (~10–30%; needs
  host `kvm_intel nested=1` and `-cpu host` on the job VM).
- **Boot latency** ~5–15 s per job (VM boot before the runner polls) — negligible
  vs. multi-minute jobs.
- **Idle cost**: warm pool of N VMs polling (`autostart` want-links bring up
  slots 1..N; `RuntimeMaxSec` recycles idle slots). A later phase can boot VMs
  on demand by watching the Forgejo task API.
- **Recycling kills a running job**: `RuntimeMaxSec = 8 h` caps a slot's
  residency and also stops a still-running job at the boundary — accepted,
  because fresh image/runner config per boot beats unbounded residency (the
  per-job timeout default, 2 h, must stay well below it).
- **Housekeeping**: ephemeral runners that never receive a job linger in Forgejo
  until its own timeout; `fegies-ci-prune.timer` deletes stale entries via
  `GET/DELETE /api/v1/orgs/fegies/actions/runners/{id}` — driven by the
  host-side ledger (the list API exposes no registration timestamps, §2), with
  a name-prefix safety belt and soft-fail on API errors.
- **Burned start limits self-heal**: a fail-loop (e.g. revoked token) trips
  `StartLimitBurst` and wedges slots in failed state;
  `fegies-ci-pool-reset.timer` runs `systemctl reset-failed 'fegies-ci-pool@*'`
  every 10 min so the pool recovers without a human — while the burst itself
  keeps the API from being hammered.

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

Before pointing a real host at the production Forgejo, work through
[`PRODUCTION.md`](PRODUCTION.md): secrets, host kernel, sizing, on-call
runbook, rotation, and the residual-risk statement (§4).

## 7. Status of the Nix implementation

**Verified 2026-12-12** (commands run from the repo; nixos-26.11,
forgejo-runner v13.3.0, live Forgejo v15.0.12):

- `nix flake check` **green**, including both wiring checks:
  `checks.host-config-wiring` (the all-on host module evaluates to its full
  systemd wiring) and `checks.pool-autostart-wiring` (one want-linked
  `fegies-ci-pool@<n>.service` unit per configured `slots` — systemd does not
  auto-instantiate templates).
- **30 unittest green** (`nix develop -c python3 -m unittest discover -s tests
  -v`, one environmental skip): `tests/` runs a stdlib-only mock of the
  Forgejo v15.0.12 Actions API (register/list/get/delete + connect-protocol
  polling) and executes `lib/fegies-ci-{register,prune}.sh` standalone against
  it — pinning the env contract, seed JSON shape, ledger format and prune
  policy (incl. soft-fail).
- `nix build .#ci-vm` produces the base qcow2 (**`nixos.qcow2`**; the pool
  overlays it per job).
- Runner CLI flags verified against v13.3.0: `one-job --wait` ("waits until
  task has been assigned" — idle slots poll until Forgejo offers a job) and
  the global `--config`/`-c`.
- The live instance (**v15.0.12**) satisfies the ephemeral requirement
  (`ephemeral: true` at registration, §2).
- `cache.secret_url` **requires a `file:` URL**: runner 13.x fails on a bare
  path ("unsupported secret URL") and *silently disables the cache*; the
  in-tree config was fixed accordingly — treat the `file:` requirement as a
  hard fact.
- `cache-server` binds **loopback by config**: the runner's built-in default
  binds all interfaces; the module pins `cache.host: 127.0.0.1` (verified
  empirically). Guests still reach it via slirp (`10.0.2.2` → host loopback).
- The standalone cache server accepts **any non-empty** shared secret;
  `openssl rand -hex 32` (see `fegies.ci.cacheServer.secretFile`) is a fine
  value.
- The runner *list* API shape as recorded in §2 (bare array +
  `X-Total-Count`, no registration timestamps) matches the live v15.0.12
  swagger — hence the host-side ledger
  (`/var/lib/fegies-ci-pool/registered-runners`).
- The e2e harness behind `nix run .#e2e` is **green** (two consecutive runs,
  ~91–92 s each): builds the image, boots it under KVM in its own nix sandbox
  (auto-falls back from `direct` when the calling shell cannot open
  `/dev/kvm`), drives `lib/fegies-ci-register.sh` against the mock Forgejo,
  boots the guest (`lib/fegies-ci-boot.sh`), and asserts: boot completion
  (~6 s; image now carries virtio initrd drivers — the pre-fix image fell
  into the initrd emergency shell), guest-agent chardev pair, 3–5 runner
  polls within 10 s (`fetch_interval: 3s`) via the connect-protocol stub, and
  the absence of `cannot init cache proxy` / `unsupported secret URL` /
  `jq: command not found` failure modes in the guest journal — plus the
  shutdown paths: graceful ACPI powerdown via the qemu monitor (guest
  journal decoded offline from the overlay proves systemd went down cleanly)
  and the SIGTERM kill path (qemu gone in ≤1 s). Run-to-run variation so far:
  ~1 s. This validates register/boot/poll/poweroff end-to-end *with a mock
  Forgejo*; the two image bugs the harness exposed (missing virtio initrd
  modules, missing `jq` on the guest runner unit's PATH) are fixed in
  `lib/mk-runner-image.nix`.

**Still to verify live** — the true gates before production use (per-host
prerequisites: [`PRODUCTION.md`](PRODUCTION.md)):

- ~~grub boots **unattended under real serial**~~ — verified by the e2e
  harness (boot completes and the runner polls with a real console-ttyS0
  log; the harness accepts `Network` + `Login Prompts` targets plus live
  poller evidence because a forever-polling one-shot wanted by
  `multi-user.target` suppresses the final banner on ttyS0).
- **qemu-guest-agent sync**: the host sees the guest-agent chardev socket
  appear, but the in-guest agent stayed silent during the e2e runs (shutdown
  was driven via ACPI/`system_powerdown`, exit 0 within 1–2 s — entirely
  adequate, since the VM also self-powers-off). Worth one look if
  host-initiated *agent-mediated* commands are ever wanted.
- **Nested KVM inside the job VM** (host `kvm_intel nested=1` + `-cpu host`,
  `/dev/kvm` visible in the guest, no device-cgroup denials) — the
  requirement the whole design leans on.
- **Real `actions/cache` round trip** against the host cache server:
  restore/save hit/miss *and* PR write isolation (fork-PR cache writes
  namespaced away from the base branch).
- **Registration token scopes** with a real PAT: `write:action` vs
  `write:organization` for `POST /orgs/{org}/actions/runners` (the module's
  `TODO(verify)`).
- **Real Forgejo register status code**: the swagger documents **201**, the
  mock answers 200 — our scripts accept *any* 2xx, so this is a formality to
  confirm on the live instance, not a code-path risk.
- **Podman labels phase** (rootful Podman in-VM for `docker://` actions — the
  §6 "Later phases" item) — not implemented in any form yet.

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
