# fegies-ci — Forgejo CI runner fleet

Design for a Forgejo Actions runner setup for `gitea.fegies.me`, delivered as a
flake based on **stable nixpkgs** (currently `nixos-26.11`).

## 1. Goal & requirements

Three hard properties:

1. **Builds run in an ephemeral environment per build** — nothing carries over.
2. **Build caching works, but in a controlled manner** — per-repository
   scoped, bounded retention.
3. **No long-lived credentials are available to the build itself.** (Design
   target; accepted residuals — the fw_cfg seed's guest readability, which
   now includes the short-lived per-repo attic push token — are documented in
   §4.)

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
  The **repo-scoped** variant `POST /api/v1/repos/{owner}/{repo}/actions/runners`
  (operationId `registerRepoRunner`, verified against the live v15.0.12
  swagger) shares the same request/response shape — that is the endpoint the
  per-repo pool registers through.
- **Runner list API has no registration timestamps** (verified against the
  live v15.0.12 swagger): `GET /api/v1/orgs/{org}/actions/runners` is a bare
  JSON array of `ActionRunner` (Gitea-style `page`/`limit` pagination,
  `X-Total-Count` header). Staleness bookkeeping is therefore ours: the pool
  keeps a host-side ledger (`<id> <epoch> <slot-instance>`) as the prune source of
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
  turned off (upstream intends to make it read-only outright). The one
  credential we deliberately add on top is the short-lived, repo-scoped attic
  push token (§4). (Non-deliberate exposure — the fw_cfg seed's readability
  to the job — is the accepted residual in §4.)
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
├─ fegies-ci-pool@<repo>.<n>.service    per-repo warm pool — one slot group
│   (autostart want-links per repo ×   per fegies.ci.pool.repos entry;
│    slot; wiring asserted by flake    Restart=always; RuntimeMaxSec 8 h
│    checks)                           recycles slots (killing a still-
│                                      running job too)
│   1. register an ephemeral REPO-scoped runner (repo PAT, host-side only):
│      POST /api/v1/repos/fegies/<repo>/actions/runners
│      {"name":"fegies-ci-<repo>-<n>","ephemeral":true}
│      and mint the slot's attic push token on the host
│      (atticd-atticadm make-token --sub fegies-ci-slot-<n> --validity 9h
│      --pull <repo-cache> --push <repo-cache> — no create/configure/
│      delete grants; claims dumped to the journal)
│   2. boot the per-job VM by DIRECT KERNEL LOADING — no bootloader, no
│      boot disk (image = linkFarm: system.squashfs / kernel / initrd /
│      kernel-params):
│      -kernel <bzImage> -initrd <initrd> -append "$(cat kernel-params)"
│      -drive system.squashfs  read-only virtio disk — the store's lower layer
│      -drive nix-upper.qcow2  fresh per-job ext4 (overlay upper)   40 G
│      -drive tmp.qcow2        fresh per-job ext4 (/tmp)           16 G
│      -drive repo.qcow2       fresh per-job ext4 (workspace)       8 G
│      (the three qcow2 are thin, discard=unmap, deleted after the job)
│      seed via qemu -fw_cfg name=opt/org.fegies/ci-seed,file=… (JSON:
│      forgejo_url, uuid, token, cache_url, cache_secret[, nix_cache_*])
│      -enable-kvm -cpu host -nic user,model=virtio-net-pci -nographic
│      (+ guest-agent virtio-serial channel and monitor socket)
│   3. VM takes exactly one job (forgejo-runner one-job --wait), powers off
│      gracefully via qemu-guest-agent; Forgejo deletes the ephemeral runner
│   4. housekeeping timers:
│      - fegies-ci-prune: ledger-driven DELETE of stale registered runners
│      - fegies-ci-pool-reset: self-heals a burned StartLimitBurst
├─ fegies-ci-cache-server.service       persistent host-side Actions cache
│    server (fixed secret, fixed disk, 7d/30d retention, 127.0.0.1:4127)
├─ fegies-ci-nix-mirror.service         nginx pull-through mirror of
│    cache.nixos.org (127.0.0.1:4129, proxy_cache with a size cap,
│    proxy_cache_lock; narinfo signatures pass through untouched — no
│    secrets, guests verify substitutions with their own keys)
└─ atticd.service                       per-repo attic nix caches
   + fegies-ci-attic-bootstrap          (127.0.0.1:4130, local sqlite +
                                        storage dir; the idempotent bootstrap
                                        oneshot creates one public cache per
                                        pool repo and records its public key)
```

Inside the VM (see `modules/vm-image.nix`):

- **boot chain**: QEMU loads kernel + initrd directly (`-kernel/-initrd/
  -append`); the initrd carries the whole appliance module set (kvm /
  kvm-amd / kvm-intel, overlay + squashfs + ext4, virtio pci/blk/net/console,
  af_packet, button, evdev, qemu_fw_cfg — tuned to what is actually `=m` in
  the pin), formats the three fresh ext4 disks (`fegies-disks-init`), mounts
  the squashfs at `/nix-ro` (read-only) and the upper disk at `/nix-rt`, and
  hands over via `init=<toplevel>/prepare-root`. `/` is a **single overlayfs
  over the whole `/nix` tree** (store + its sqlite DB together, keeping
  Nix's hardlink/store-id assumptions intact; GC whiteouts land on the
  upper; `/var/log/journal` is created on the upper at activation).
- **the guest store is deliberately kernel-free**: `boot.kernelModules = []`
  (the vendored `systemd-modules-load` no-ops), `boot.nixStoreMountOpts = []`
  (the pin default would bind-remount the store read-only in stage 2 — fatal
  for single-user job builds), and the squashfs is cut from the *stage-2
  tree* with an in-builder guard that hard-fails if any kernel/initrd store
  path leaks in (flake check `ci-vm-stage2-kernel-free` re-proves it from the
  artifact side). Consequence: the store is **not a complete closure** —
  guests must NOT run `nix-store --verify`.
- reads the seed from fw_cfg at boot, writes `config.yaml` + cache secret
  under `/run/fegies-ci` (mode 0600), and — when the seed carries attic
  fields — renders `NIX_CONF_DIR=/run/fegies-ci/nix-conf/nix.conf`
  (substituters: attic → nix mirror → cache.nixos.org; trusted keys: the
  repo cache's public key + cache.nixos.org's, copied from the pin) plus the
  post-build hook `/run/fegies-ci/nix-push-hook.sh`. Attic seed fields are
  all-or-nothing: missing/partial ⇒ "mirror/upstream only".
- `nix.daemon.enable = false`: nix runs single-user inside the invoking
  process — the job's own environment. That is what makes the post-build
  push hook workable: it runs *inside* the invoking nix process with the
  job's env (so `OUT_PATHS` and `GITHUB_EVENT_NAME` are directly visible).
- `forgejo-runner one-job` with a `host` backend label — steps run **directly
  in the disposable VM**; the VM *is* the ephemeral build environment. The
  runner workspace rides the repo disk (`host.workdir_parent = /workspace`),
  `/tmp` the tmp disk.
- after the job (success or failure): poweroff (graceful via `qemuGuest`,
  with an `ExecStopPost` poweroff backstop).
- Rootful Podman inside the VM for `docker://` labels is a *later* phase; the
  per-job VM makes nested-container concerns moot when we get there.

## 4. Security model

| Secret | Lives in | Reachable by builds? |
| --- | --- | --- |
| Org API token (prune housekeeping) | host only (`LoadCredential` on the prune unit) | **No** — never enters a VM |
| Per-repo PAT (repo-scoped runner registration) | host only (`LoadCredential` as `runner-token-<repo>` on the slot unit) | **No** — never enters a VM |
| Ephemeral runner UUID/token | injected into the VM per boot | Yes — rides in the seed (same user as the runner); but server-enforced single-use: **dead after the job**, no residual risk |
| Cache HMAC secret | host cache server + in-VM runner proxy (`LoadCredential`, enters VMs *inside the seed*) | **Yes — residual risk (below)**: jobs run as the same user as the proxy, so a malicious job can forge cache requests for any repo (cross-repo poisoning) until rotation |
| Attic push token (per-repo) | minted on the host at slot start (`atticd-atticadm make-token`), rides the seed | **Yes — residual risk (below)**: by design — the job's nix needs it to push. Pattern-scoped to that repo's cache only (pull+push, no create/configure/delete grants), 9 h validity |
| atticd RS256 secret | host only (atticd env file; tokens are signed through the `atticd-atticadm` wrapper, so it never lands in slot units) | **No** — never enters a VM |
| Nix binary cache (pull-through mirror) | nginx `proxy_cache` in front of `cache.nixos.org`; `.narinfo` signatures pass through untouched | **No** — carries no secrets and no key material; guests verify substitutions with their own signature checks |
| Guest store integrity | kernel-free squashfs (stage-2 tree only, not a complete closure) | caveat: guests must **not** run `nix-store --verify` — it would report missing references (kernel/initrd drvs are deliberately excluded) |
| Registry credentials | nowhere | **No** — images are Nix-built; no registry logins |
| Forgejo automatic run token | injected per run by Forgejo | Yes — platform-inherent: repo-scoped, short-lived, read-only for forks |

**Residual risk (accepted; owned by the host operators).** The fw_cfg seed is
readable by the guest for the VM's entire lifetime — the guest cannot scrub
it — and jobs run as the *same user* as the in-VM runner (host backend), so a
malicious job can read the whole seed: uuid, ephemeral runner token, cache
HMAC secret and the attic push token. The attic token joins the seed **by
design** (the job's nix must use it to push build outputs), so the question
is blast radius, not exposure:

- **repo-pinned slots**: a slot registers through its repo's PAT against the
  repo-scoped API, so it only ever picks up that repo's jobs — and its attic
  token is pattern-scoped to **that repo's cache only**;
- **9 h TTL**: the token dies with the slot budget (validity exceeds the 8 h
  `RuntimeMaxSec` by construction); **rotation is automatic** — re-registering
  slots mints fresh tokens;
- **loopback-only servers**: the Actions cache server, atticd and the nix
  mirror all bind host loopback; the remaining exposure is the host itself;
- the **PR guard is depth-of-defense only**: the push hook skips
  `pull_request` events, but a malicious root job can bypass any in-VM guard
  (unset the variable, push by hand).

Net: a malicious **fork-PR** can poison *only its own repo's* attic cache,
for ≤9 h — the same residual class as repo R trusting its own workflows. The
long-lived secrets are only atticd's RS256 secret file and the PATs
(rotation procedures in [`PRODUCTION.md`](PRODUCTION.md)). The cache HMAC
secret remains the one cross-repo capability (forged Actions-cache
restore/save for any repo until rotated).

## 5. Trade-offs accepted

- **Nested KVM** for NixOS integration tests inside the job VM (~10–30%; needs
  host `kvm_intel nested=1` and `-cpu host` on the job VM). *Still to be
  verified live — §7 gate.*
- **Boot latency** ~7 s (runner polls ~12.6 s after power-on, serial-verified
  by the e2e harness) — negligible vs. multi-minute jobs.
- **Per-repo idle cost**: every repo × slot is a warm VM polling, so idle
  slots across *all* configured repos hold RAM/CPU even when those repos have
  no jobs — per-repo pinning buys scope at the cost of per-repo headroom
  (the pre-workstream-B org-wide pool concentrated the same VMs under one
  budget). `RuntimeMaxSec` recycles idle slots; on-demand booting is a later
  phase.
- **Recycling kills a running job**: `RuntimeMaxSec = 8 h` caps a slot's
  residency and also stops a still-running job at the boundary — accepted,
  because fresh image/runner config per boot beats unbounded residency (the
  per-job timeout default, 2 h, must stay well below it).
- **Attic tokens are 9 h, minted per slot boot**: validity must exceed the 8 h
  slot budget (register script default `9h`), so a slot's token outlives its
  residency by at most an hour — scoped to one repo's cache, this is dead
  weight, not a leverage point.
- **Mirror size cap**: the pull-through cache is bounded by
  `fegies.ci.nixMirror.maxCacheSize` (default `100G`); nginx evicts
  LRU-style once the cap is reached, and NARs bigger than nginx's temp-file
  budget (default 1 GiB) stream through uncached.
- **Attic retention off by default**: atticd never discards by age until
  `fegies.ci.atticCache.retentionPeriod` is set (deliberately unset until
  proven against real CI keep-sets) — attic disk grows with what jobs push.
- **Housekeeping**: ephemeral runners that never receive a job linger in
  Forgejo until its own timeout; `fegies-ci-prune.timer` deletes stale entries
  via `GET/DELETE /api/v1/orgs/fegies/actions/runners/{id}` — driven by the
  host-side ledger (the list API exposes no registration timestamps, §2),
  with a name-prefix safety belt (default `fegies-ci-`, covering org-scope
  `fegies-ci-slot-<n>` and repo-scope `fegies-ci-<repo>-<n>`) and soft-fail
  on API errors.
- **Burned start limits self-heal**: a fail-loop (e.g. revoked token) trips
  `StartLimitBurst` and wedges slots in failed state;
  `fegies-ci-pool-reset.timer` runs `systemctl reset-failed 'fegies-ci-pool@*'`
  every 10 min so the pool recovers without a human — while the burst itself
  keeps the API from being hammered.

## 6. Rollout plan

1. **Smoke test the kernel boundary first**: boot the image, run a trivial
   NixOS VM test inside it, confirm nested KVM acceleration
   (`/dev/kvm` present in guest, QEMU reports KVM, no device-cgroup denials).
2. Pool prototype: one `fegies-ci-pool@<scratch-repo>.1` slot + scratch repo
   workflow (`runs-on: nixos-kvm`) doing `echo` + `nix flake check` on a
   sample flake.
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

**Verified 2026-12-12/13** (commands run from the repo; nixos-26.11 pin,
forgejo-runner v13.3.0, live Forgejo v15.0.12):

- `nix flake check` **green** with **10 checks**:
  - `host-config-wiring` — the all-on host module evaluates to its full
    systemd wiring;
  - `pool-autostart-wiring` — one want-linked
    `fegies-ci-pool@<repo>.<n>.service` unit per configured repo × slot
    (per-repo pool model; systemd does not auto-instantiate templates);
  - `pool-repo-scoping` — the slot wrapper exports the instance split
    (repo / numeric slot) plus per-repo credentials, and the register
    contract straddles both endpoints (org default, repo-scoped when
    `FEGIES_REPO` is set);
  - `atticd-roundtrip` — sandbox-safe subset: boots atticd with throwaway
    config/sqlite/storage on loopback, mints a scope-limited token via
    `atticd-atticadm`, creates the per-repo cache, and asserts both sides of
    what guests use (`attic cache info`'s Public Key line and the public
    `GET /<cache>/nix-cache-info` substituter endpoint); the full push
    round-trip is the **opt-in unittest** `FEGIES_TEST_ATTICD_ROUNDTRIP=1`
    (the nix build sandbox cannot run `attic push --no-closure`);
  - `nix-mirror-nginx-t` — offline `nginx -t` of the generated config
    (default variant + optional flake-registry vhost; `maxCacheSize` flows
    into `proxy_cache_path max_size`);
  - `nix-mirror-runtime` — stub origin + real nginx on loopback: passthrough,
    TTLs, negative caching, lock collapse;
  - `direct-kernel-wiring` — the `ci-vm` linkFarm holds exactly the four
    artifacts and `nixos.qcow2` is gone; kernel-params carry `console=ttyS0`
    + `init=<toplevel>/prepare-root`; the pool unit plumbers the four
    artifacts as env; the boot script's qemu argv has `-kernel/-initrd/
    -append`, a read-only lower drive, exactly three `discard=unmap` per-job
    drives and no bootloader/qcow2-root remnants; system.squashfs is a zstd
    squashfs;
  - `ci-vm-stage2-kernel-free` — walks the squashfs builder's manifest
    (**641 store paths** for this pin), zero kernel/initrd matches;
  - `nested-kvm-host-wiring` — with `fegies.ci.nestedKvm.enable = true`
    (set on the all-on test host): both vendor option lines
    (`options kvm-intel nested=1` + `options kvm_amd nested=1`) land in
    `boot.extraModprobeConfig`, the boot-blocking
    `fegies-ci-nested-kvm-check.service` oneshot exists (Type=oneshot,
    RemainAfterExit, wantedBy/before multi-user.target), the pool template
    `requires`+orders after it — and with nestedKvm OFF the pool template
    stays free of the dependency (the option stands alone);
  - `ci-vm-nested-kvm-guest` — with
    `fegies.ci.runnerVm.nestedKvmHostPassthrough` (default `true`): BOTH
    nested option lines are in the appliance's `boot.extraModprobeConfig`
    AND the built initrd's `/etc/modprobe.d/nixos.conf` (unpacked from the
    ci-vm initrd artifact — this pin's initrd copies the real root's
    modprobe file in, there is no `boot.initrd.extraModprobeConfig`), and
    the `fegies-ci: nested-kvm status:` journal marker appears exactly
    once in the runner unit's ExecStartPre (never in its ExecStart).
- **60 unittest green, 2 environmental skips** (62 collected; `nix develop -c python3 -m
  unittest discover -s tests -v`): the stdlib-only mock of the Forgejo
  v15.0.12 Actions API + script contracts — register (org and repo scope,
  attic seed fields, minimal pattern-scoped grants), prune policy (incl. the
  widened default name prefix and soft-fail), the push-hook semantics (PR
  skip, `timeout 300`, never-fail), the nested-KVM check-script decision
  table (`FEGIES_SYS_ROOT`/`FEGIES_DEV_KVM` stubs), bash-syntax/shellcheck,
  and the nginx mirror runtime behavior.
- `nix build .#ci-vm` yields the **4-artifact linkFarm**:
  `system.squashfs` (zstd, **405 MiB** — cut from the **stage-2 tree**: a
  transitive walk of the diet toplevel's `init`/`etc`/`system-path` trees
  plus the store paths they reference — NOT the drv closure), `kernel`
  (bzImage, 14 MiB), `initrd` (27 MiB, carries the whole appliance module
  set) and `kernel-params` (`console=ttyS0 … init=<toplevel>/prepare-root`).
  No bootloader; `boot.growPartition` is moot without a root disk.
- The e2e harness behind `nix run .#e2e` is **green** (E2E PASS, **~83 s
  wall**, boot ~7 s): builds the image, boots it under KVM in its own nix
  sandbox (auto-falls back from `direct` when the calling shell cannot open
  `/dev/kvm`), drives `lib/fegies-ci-register.sh` against the mock Forgejo,
  boots the guest via `lib/fegies-ci-boot.sh` (direct kernel:
  `-kernel/-initrd/-append`), and asserts the full chain. Serial evidence:
  the squashfs lower mounted at `/nix-ro` + the ext4 upper at `/nix-rt`,
  overlay root assembly ("Find NixOS closure"), the runner polling ~12.6 s
  after power-on; plus the guest-agent chardev pair, the loopback
  cache-server bind line, graceful ACPI powerdown (guest journal decoded
  offline from the overlay proves systemd went down cleanly) and the SIGTERM
  kill path (qemu gone in ≤1 s).
- attic's `restrict_host` compares the **raw `Host` header byte-for-byte**
  against `allowed-hosts` (verified against attic's source at the pin's
  vendored commit) — entries must spell host AND port exactly like the client
  (`127.0.0.1:4130` host, `10.0.2.2:4130` guests); `api-endpoint` is
  deliberately unset so atticd synthesizes it from the (allowed) Host header.
- Repo-scoped registration verified against the live v15.0.12 swagger
  (operationId `registerRepoRunner`, same `RegisterRunnerResponse` shape as
  the org endpoint — §2).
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

**Still to verify live** — the true gates before production use (per-host
prerequisites: [`PRODUCTION.md`](PRODUCTION.md)):

- **Flake-registry `github:` fetch interception**: the mirror's optional
  registry vhost serves only the registry JSON (`mirrorFlakeRegistry`,
  default off); the `github:` fetches its entries reference still leave the
  guest directly — full registry mirroring would need nix-side config.
- **Guest attic-branch nix.conf render** — contract-tested only so far (unit
  tests drive the seed → `nix.conf`/push-hook render); the e2e boots the
  mirror/upstream branch. *(unverified end-to-end with a real attic seed)*
- **Nested KVM inside the job VM** — the requirement the whole design leans
  on. Vendor-appropriate host config (corrected from the earlier
  Intel-only assumption): this fleet's dev box is **AMD** — `/sys/module/
  kvm_amd/parameters/nested` = `1` verified 2026-12-13 — while Intel hosts
  need `kvm-intel nested=1`. `fegies.ci.nestedKvm.enable = true` now writes
  both option lines declaratively (`host.attr`-level, reboots/kernel-update
  safe: the vendor-mismatching line is inert) and installs a boot-time
  check (`fegies-ci-nested-kvm-check.service`, oneshot; pool slots `require`
  it) whose failure journal carries the hypercall reload remedy
  (`modprobe -r kvm_amd kvm; modprobe kvm_amd nested=1` — or reboot after
  configuring the options; the eval-time guard cannot catch a module loaded
  before the options landed). **Verified by e2e marker presence**: every
  guest boot journal now carries
  `fegies-ci: nested-kvm status: dev-kvm=… kvm-intel-nested=… kvm-amd-nested=…`
  (the harness asserts the line, not the hardware-dependent values).
  **The full live gate is still pending**: an actual L3 nixos-VM test
  inside a job VM (L2 `-cpu host` run, `/dev/kvm` visible in the guest, no
  device-cgroup denials).
- **Real `actions/cache` round trip** against the host cache server:
  restore/save hit/miss *and* PR write isolation (fork-PR cache writes
  namespaced away from the base branch).
- **Registration token scopes with a real PAT**: `write:action` vs
  `write:organization` for the repo-scoped `POST /repos/{owner}/{repo}/
  actions/runners` (the module's `TODO(verify)`).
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
- attic: `restrict_host` middleware (verified against attic's source at the
  26.11 pin's vendored commit `7a19204df10d606c5070e6bb72615c3461900c05`);
  nixpkgs `services.atticd`
- systemd-nspawn device/userns background:
  [systemd-nspawn(1)](https://www.freedesktop.org/software/systemd/man/latest/systemd-nspawn.html),
  [podman #22218](https://github.com/containers/podman/issues/22218)
- [NixOS 26.11 announcement](https://nixos.org/blog/announcements/2026/nixos-2611/)
