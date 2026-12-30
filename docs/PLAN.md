# fegies-ci — Forgejo CI runner fleet

Design for a Forgejo Actions runner setup for `gitea.fegies.me`, delivered as a
flake based on **stable nixpkgs** (currently `nixos-26.11`).

## 1. Goal & requirements

Three hard properties:

1. **Builds run in an ephemeral environment per build** — nothing carries over.
2. **Build caching works, but in a controlled manner** — per-repository
   scoped, bounded retention.
3. **No long-lived credentials are available to the build itself.** (Design
   target; accepted residuals are documented in
   [`THREAT-MODEL.md`](THREAT-MODEL.md).)

## 2. Platform facts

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
  returns `{id, uuid, token}` directly usable by the runner — no separate
  registration step. See
  [forgejo-sdk issue #148](https://codeberg.org/mvdkleijn/forgejo-sdk/issues/148).
  The on-demand pool registers **org-scoped** (one org token; repo taken from
  the job row's `repo_id`) — per-repo PATs are not needed.
- **Jobs API is polling-only on v15**: `GET /api/v1/orgs/{org}/actions/runners/jobs?labels=<comma list>`
  returns a bare array (or `null` when empty) of `{id, attempt, handle, repo_id,
  runs_on, status, task_id}`; there is no block-until-job endpoint, no `ready`
  status, and webhooks need Forgejo 17+ (non-LTS) — so the dispatcher polls.
  Concurrency/`needs:`-blocked jobs report `waiting` too (claim-timeout
  heuristic in §3). `GET /api/v1/orgs/{org}/repos` serves the `repo_id` → repo
  name map. `one-job --handle <h>` (FetchSingleTask RPC) needs Forgejo ≥15.
  Runner package pinned by nixos-26.11 is **forgejo-runner 13.3.0**.
- **Runner list API has no registration timestamps**: `GET
  /api/v1/orgs/{org}/actions/runners` is a bare
  JSON array of `ActionRunner` (Gitea-style `page`/`limit` pagination,
  `X-Total-Count` header). Staleness bookkeeping is therefore ours: the
  dispatcher sweeps `fegies-ci-*` ephemeral runners with no live unit / job dir
  (plus the per-job `runner.id` pid record) — no host-side ledger file.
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
  push token (see [`THREAT-MODEL.md`](THREAT-MODEL.md)).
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
├─ fegies-ci-pool-dispatch.service     org-wide dispatcher (User=fegies-ci-pool,
│                                      Rust, no persistent state):
│                                      GET /orgs/{org}/actions/runners/jobs
│                                      (one poll/tick) + /orgs/{org}/repos map,
│                                      D-Bus UnitRemoved wake-up, admission
│                                      (per-repo slots, maxConcurrent,
│                                      MemAvailable ≥ minFreeMiB),
│                                      orphan-runner DELETE + job-dir sweep
│    └─ fegies-ci-pool@<repo>.<handle>.service   systemd template, one
│       (started/stopped by dispatcher         instance per job, qemu PID 1
│        via polkit-granted D-Bus StartUnit/    (RuntimeMaxSec 2h30m, no
│        no want-links, no autostart)          Restart — dispatcher retries)
│        └─ ExecStart = fegies-ci-run %i  (Rust launcher, lib/fegies-ci-dispatch)
│           1. read /var/lib/fegies-ci-pool/jobs/<repo>.<handle>/job.json
│           2. register an ephemeral ORG-scoped runner (org token, host-side):
│              POST /api/v1/orgs/fegies/actions/runners
│              {"name":"fegies-ci-<repo>-<handle>","ephemeral":true}
│              and mint the job's attic push token (atticd-atticadm
│              make-token --sub fegies-ci-<repo>-<handle> --validity
│              <runtimeMaxSec + 60s>
│              --pull <repo-cache> --push <repo-cache> — no create/configure/
│              delete grants)
│           3. write seed.json (0600, incl. the job handle) + create three
│              raw SPARSE disks via set_len (no qcow2, no qemu-img):
│              upper.raw 40 G (overlay upper), tmp.raw 16 G (/tmp),
│              repo.raw 8 G (workspace) — all in the job dir — and format
│              each on the HOST with mkfs.ext4 (job.mkfs; pool jobTemplate:
│              absolute e2fsprogs path; -q -L fegies-{upper,tmp,repo} -F
│              -m 0 -O ^has_journal -E lazy_itable_init=1,nodiscard)
│           4. exec QEMU by DIRECT KERNEL LOADING (image = linkFarm:
│              system.squashfs / kernel / initrd / kernel-params):
│              -kernel <bzImage> -initrd <initrd> -append "$(cat kernel-params)"
│              -drive system.squashfs  read-only virtio — the store's lower layer
│              -drive upper.raw / tmp.raw / repo.raw  raw virtio drives
│              seed via -fw_cfg name=opt/org.fegies/ci-seed,
│              file=<jobdir>/seed.json (JSON: forgejo_url, uuid, token,
│              cache_url, cache_secret, handle[, nix_cache_*])
│              -enable-kvm -cpu host
│              -nic user,model=virtio-net-pci,net=10.0.2.0/24,host=10.0.2.2,dhcpstart=10.0.2.15
│              -nographic (+ ga.sock / monitor.sock in the job dir)
│   5. VM takes exactly one job (forgejo-runner one-job --handle <h> --wait),
│      powers off gracefully via qemu-guest-agent; Forgejo deletes the
│      ephemeral runner; dispatcher sweep removes the job dir
│      (fs::remove_dir_all) once no live unit exists
│   ...  fegies-ci-vms.slice: MemoryMax = Σ slots × (pool.memory + 512 MiB)
│        hard ceiling; polkit rule grants fegies-ci-pool manage-units
│        ONLY for fegies-ci-pool@* start/stop.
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
  button, evdev, qemu_fw_cfg — tuned to what is actually `=m` in the pin),
  mounts the squashfs at `/nix-ro` (read-only) and the upper disk at
  `/nix-rt`, and hands over via `init=<toplevel>/prepare-root`. `/` is a
  **single overlayfs over the whole `/nix` tree** (store + its sqlite DB
  together, keeping Nix's hardlink/store-id assumptions intact; GC whiteouts
  land on the upper; `/var/log/journal` is created on the upper at
  activation). The three fresh ext4 disks are formatted **on the host by
  the launcher before QEMU starts**; the initrd only mounts them (ext4 kernel
  module in `boot.initrd.kernelModules`, ext4 not in
  `boot.initrd.supportedFilesystems` so no e2fsprogs in the initrd).
  The squashfs lower, ext4 upper and overlay root are an initrd chain
  (the overlay is the real root, mounted pre-pivot). Stage 2 mounts
  `/tmp` and `/workspace` (`noCheck`, `noatime,errors=continue`);
  `systemd-remount-fs` (cannot reconfigure the overlay rootfs) and
  `networking.firewall` (iptables absent from the closure) are disabled.
- **static guest networking (no DHCP)**: the guest sits on slirp with the
  explicit nic (`net=10.0.2.0/24,host=10.0.2.2,dhcpstart=10.0.2.15`);
  `networking.useDHCP = false` (no dhcpcd, no `af_packet` module in the
  initrd) and `fegies-net-setup.service` assigns 10.0.2.15/24 + default
  route via 10.0.2.2 before the runner (which keeps a default-route check as
  its second `ExecStartPre`); `/etc/resolv.conf` points at slirp's DNS
  `10.0.2.3` (`networking.resolvconf.enable = false`).
- **the guest store is deliberately kernel-free**: `boot.kernelModules = []`
  (`systemd-modules-load` no-ops), `boot.nixStoreMountOpts = []`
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

The full threat model — assets, actors, per-secret reachability, mitigations
and accepted residual risks — is in [`THREAT-MODEL.md`](THREAT-MODEL.md).
The one-paragraph summary:

- Long-lived host secrets (org runner token, read-only dispatch token, attic
  RS256 signing key) never enter a job VM.
- The fw_cfg seed is readable by the guest for the VM's whole lifetime and
  carries the single-use ephemeral runner token, the shared cache HMAC
  secret and (when attic is on) the runtimeMaxSec+60s repo-scoped attic push
  token. The
  runner token is dead after its one job; the attic token is pattern-scoped
  to that repo's cache; the cache HMAC secret is the one cross-repo
  capability (rotate on suspected compromise).
- All cache services bind host loopback; jobs reach them only through QEMU
  slirp. The dispatcher admits a job only for a waiting row whose `repo_id`
  maps to a configured pool repo.
- In-VM guards (push-hook PR skip, rendered `nix.conf`) are depth-of-defense
  only.

## 5. Trade-offs accepted

- **Nested KVM** for NixOS integration tests inside the job VM (~10–30%; needs
  host `kvm_intel nested=1` and `-cpu host` on the job VM). *Still to be
  verified live — §7 gate.*
- **Boot latency**: cold VM boot to the runner's first poll is ~6.6 s after
  kernel start (host-side mkfs, static IP/no DHCP, disabled failing units),
  ~77 s wall for the e2e run. Negligible vs. multi-minute jobs.
- **On-demand: polling latency**: Forgejo v15's jobs API is polling-only (no
  block-until-job, no webhooks before 17+), so a queued job waits up to
  `pollInterval` (default 10 s) before the dispatcher starts its unit — plus
  the cold VM boot. Idle cost is ~0 (no warm VMs; only the 64 M dispatcher).
- **Blocked-waiting ambiguity**: concurrency/`needs:`-held jobs also report
  `status == "waiting"` (no `ready` on v15), so a handle whose unit has not
  claimed a job after `claimTimeout` (default 60 s) is treated as blocked and
  its unit stopped; relaunches are capped in memory (`maxLaunchesPerHandle`).
  A slow-booting job can be stopped once and relaunched — accepted.
- **No persistent dispatcher state**: in-memory retry/claim bookkeeping is
  lost on restart; reconcile is idempotent from systemd unit state + the
  Forgejo job list + job dirs.
- **Admission / slice gates**: per-repo `slots`, global `maxConcurrent`,
  `MemAvailable ≥ minFreeMiB`, and the `fegies-ci-vms.slice` `MemoryMax`
  ceiling (default Σ slots × (memory + 512 MiB)) cap peak memory — peak, not
  steady-state.
- **Hard job cap**: `RuntimeMaxSec = 2h30m` stops a still-running job at the
  boundary (fresh image/runner config per job beats unbounded residency).
- **Orphan sweep replaces prune**: the dispatcher DELETEs `fegies-ci-*`
  ephemeral runners with no live unit/job dir (and removes stale job dirs
  after `diskGrace`), soft-failing on API errors; 404 counts as success. No
  ledger, no prune/reset timers.
- **Attic tokens are minted per launch, valid for `runtimeMaxSec` + 60 s**:
  the token outlives the slot unit by only 60 s — scoped to one repo's cache.
- **Raw sparse disks**: per-job disks are `set_len` sparse raw files in
  `/var/lib/fegies-ci-pool/jobs/<instance>/` (removed by the sweep); no
  qcow2/`qemu-img` and no `discard=unmap`; the three per-job drives ride
  `cache=unsafe` (guest fsyncs don't hit host durability — throwaway disks,
  no crash-safety requirement; a host crash loses the job and its dir is
  removed). The launcher formats each disk on the HOST before QEMU starts
  (`mkfs.ext4 -q -L fegies-{upper,tmp,repo} -F -m 0 -O ^has_journal -E
  lazy_itable_init=1,nodiscard`; job.json `mkfs`, pool jobTemplate carries
  the absolute e2fsprogs path) — a fresh no-journal, 0%-reserved, nodiscard,
  lazy-itable ext4 each launch (mounted `noatime,errors=continue`; `/tmp` +
  `/workspace` `noCheck = true`). Logical caps 40 G + 16 G + 8 G per running
  job, physical growth = what jobs write.
- **Mirror size cap**: the pull-through cache is bounded by
  `fegies.ci.nixMirror.maxCacheSize` (default `100G`); nginx evicts
  LRU-style once the cap is reached, and NARs bigger than nginx's temp-file
  budget (default 1 GiB) stream through uncached.
- **Attic retention off by default**: atticd never discards by age until
  `fegies.ci.atticCache.retentionPeriod` is set (deliberately unset until
  proven against real CI keep-sets) — attic disk grows with what jobs push.
- **Boot / shutdown**: graceful powerdown via guest agent (monitor
  `system_powerdown`), SIGTERM stops qemu within 10 s.
- **Fail-loop retry**: template units carry no `Restart=` and
  `StartLimitIntervalSec = 0`; the dispatcher owns relaunch (in-memory
  `maxLaunchesPerHandle`, default 3) — no reset-failed timer needed.

## 6. Rollout plan

1. **Smoke test the kernel boundary first**: boot the image, run a trivial
   NixOS VM test inside it, confirm nested KVM acceleration
   (`/dev/kvm` present in guest, QEMU reports KVM, no device-cgroup denials).
2. On-demand pool: org dispatcher (`fegies-ci-pool-dispatch`) + per-job
   template instances (`fegies-ci-pool@<repo>.<handle>`) via the Rust launcher
   `fegies-ci-run` — implemented (host module, crate, guest handle seed, e2e
   dispatch leg + launcher assertions).
3. Cache server on the host + `actions/cache` round-trip: restore/save, then
   verify PR write isolation (PR job cannot read/write the main branch cache).
4. Scale to real repos (`projectMercury`: `npm run check`/`test`,
   `dotnet build`/`test` via its flake dev shells) once the live gates in §7
   pass.
5. Later phases: podman-in-VM labels for GitHub-compatible actions; possible
   upstream nixpkgs contribution (module support for `one-job`/ephemeral
   mode).

Before pointing a real host at the production Forgejo, work through
[`PRODUCTION.md`](PRODUCTION.md): secrets, host kernel, sizing, on-call
runbook and rotation. The security model and accepted residuals are in
[`THREAT-MODEL.md`](THREAT-MODEL.md).

## 7. Status of the Nix implementation

**Verified 2026-12-30** (nixos-26.11 pin, forgejo-runner v13.3.0, target
live Forgejo v15.0.14):

- **Rust crate `lib/fegies-ci-dispatch`** (`fegies-ci-run` launcher +
  `fegies-ci-dispatch` dispatcher): **46 dispatcher + 25 launcher unit/
  integration tests** green (`cargo test --offline` from `nix develop`; cargo
  and rustc are in the devShell) — label
  matching, dedupe by handle, admission caps (per-repo / global / memory),
  stale claim timeout, signal debounce, repo-map miss, orphan/disk sweep,
  job.json parsing (incl. `mkfs` default/`null`), registration, seed, raw
  disks, host-side mkfs (fake executable args/order + real mkfs.ext4 when
  available), qemu argv (explicit static slirp nic).
- `nix flake check` **green** with **12 checks**:
  - `host-config-wiring` — the all-on host module evaluates to its full
    systemd wiring;
  - `pool-default-image` — with the module imported through
    `nixosModules.default` and no explicit `fegies.ci.pool.image`, the option
    defaults to the flake's `packages.<system>.ci-vm` linkFarm (same store
    path) and a minimal pool config evaluates with no failed assertions;
  - `secrets-wiring` — `fegies.ci.secrets.enable` with no explicit secret
    paths: consumer options default to `/var/lib/fegies-ci-secrets/{cache-secret,atticd-env}`,
    `fegies-ci-secrets-gen.service` exists (root oneshot, wantedBy multi-user,
    before the consumers, PATH includes openssl; script carries
    `openssl rand -hex 32` + `genrsa -traditional 4096 | base64 -w0`,
    generate-missing-only with atomic `mv`, 0400/0440/chgrp fegies-ci-pool),
    cache-server/atticd/bootstrap/dispatcher/slot template read the generated
    paths and `wants`+`after` the generator, secrets disabled (all-on
    testHost) leaves the unit absent, and a mismatching explicit secretFile
    trips the module assertion;
  - `pool-autostart-wiring` — NO per-instance want-links; template
    `fegies-ci-pool@` (`ExecStart = fegies-ci-run %i`, no `Restart`,
    `RuntimeMaxSec = 2h30m`, `MemoryMax = memory + 512M`, `Slice =
    fegies-ci-vms.slice`, org-scoped `runner-token`/`cache-secret`
    credentials, no per-repo `runner-token-<repo>`, same hardened
    `serviceConfig` family as the dispatcher incl. `MemoryDenyWriteExecute`,
    `ProtectKernel*`, `LockPersonality`, `RestrictSUIDSGID`/`RestrictRealtime`),
    dispatcher unit
    `fegies-ci-pool-dispatch` (wantedBy multi-user.target, hardened,
    `MemoryMax = 64M`, `fegies-ci-dispatch-token` credential),
    `fegies-ci-vms.slice`, polkit rule; no `fegies-ci-prune` /
    `fegies-ci-pool-reset` units;
  - `pool-repo-scoping` — rendered dispatcher config carries `org`,
    `repos = [{name, slots}]`,
    `jobTemplate` (cacheUrl, attic serverUrl/keyFile/adm/validity, credential
    *names*);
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
    artifacts; kernel-params carry `console=ttyS0`
    + `init=<toplevel>/prepare-root`; dispatcher `jobTemplate.image` resolves
    to the four artifacts; `fegies-ci-run --print-argv` has
    `-kernel/-initrd/-append`, a read-only raw lower drive (no `cache=unsafe`),
    raw `cache=unsafe` per-job drives in the job dir
    (`upper.raw`/`tmp.raw`/`repo.raw`, no `discard=unmap`, no
    qcow2/`qemu-img`), the explicit static slirp `-nic
    user,model=virtio-net-pci,net=10.0.2.0/24,host=10.0.2.2,dhcpstart=10.0.2.15`,
    no-journal ext4 mkfs / `errors=continue` mounts / static networking /
    failing-unit trims (asserted in `ci-vm-nested-kvm-guest`),
    `-fw_cfg …file=<jobdir>/seed.json`, ga/monitor sockets
    in the job dir (`ga.sock`, `monitor.sock`); system.squashfs is a zstd
    squashfs;
  - `ci-vm-stage2-kernel-free` — walks the squashfs builder's manifest
    (641 store paths for this pin), zero kernel/initrd matches;
  - `nested-kvm-host-wiring` — with `fegies.ci.nestedKvm.enable = true`
    (set on the all-on test host): both vendor option lines
    (`options kvm-intel nested=1` + `options kvm_amd nested=1`) land in
    `boot.extraModprobeConfig`, the boot-blocking
    `fegies-ci-nested-kvm-check.service` oneshot exists (Type=oneshot,
    RemainAfterExit, wantedBy/before multi-user.target), the pool template
    and dispatcher `require`+order after it — and with nestedKvm OFF stays
    free of the dependency (the option stands alone);
  - `ci-vm-nested-kvm-guest` — with
    `fegies.ci.runnerVm.nestedKvmHostPassthrough` (default `true`): BOTH
    nested option lines are in the appliance's `boot.extraModprobeConfig`
    AND the built initrd's `/etc/modprobe.d/nixos.conf` (unpacked from the
    ci-vm initrd artifact — this pin's initrd copies the real root's
    modprobe file in, there is no `boot.initrd.extraModprobeConfig`), the
    `fegies-ci: nested-kvm status:` journal marker appears exactly once in
    the runner unit's ExecStartPre (never in its ExecStart), and the runner
    script is handle-aware (`one-job --handle "$HANDLE" --wait --config`,
    legacy `--wait` fallback when the seed has no handle).
- **46 unittest green, 1 environmental skip** (47 collected;
  `nix develop -c python3 -m unittest discover -s tests -v`): the stdlib-only
  mock of the Forgejo v15.0.12 Actions API (**jobs list** labels superset +
  `:backend` strip, `null` empty, repo map `/orgs/{org}/repos`, `/_inspect/*
  jobs/repos` + state-file persistence), the push-hook semantics (PR skip,
  `timeout 300`, never-fail), the nested-KVM check-script decision table, and
  nginx mirror runtime behavior.
- **e2e harness green** (`nix run .#e2e`, ~77 s wall, boot 6 s): builds the
  image + `fegies-ci-dispatch` package, drives the dispatch leg against the
  mock (waiting job row → repo map → job dir/job.json), invokes `fegies-ci-run
  <repo>.<handle>` (ephemeral org runner registration, seed.json 0600, raw
  sparse disks), boots the guest via direct kernel, asserts the runner polls
  `/api/actions/`, the guest journal carries the `fegies-ci: seed handle=<h>`
  marker, guest-agent socket, graceful monitor `system_powerdown`, the
  SIGTERM kill path, host-side mkfs (ext4 superblock magic), and the absence
  of DHCP/dhcpcd activity. Boot/timing: first poll at kernel `[6.646]`;
  `boot=6s poll_open=3s powerdown=1s wall=77s`.
- attic's `restrict_host` compares the **raw `Host` header byte-for-byte**
  against `allowed-hosts`: entries spell host AND port exactly like the
  client (`127.0.0.1:4130` host, `10.0.2.2:4130` guests); `api-endpoint` is
  deliberately unset so atticd synthesizes it from the allowed Host header.
- Runner CLI flags verified against v13.3.0: `one-job --wait` and the global
  `--config`/`-c`; `one-job --handle <h>` relies on Forgejo ≥15
  `FetchSingleTask` (live gate below).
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
  value. Both it and the atticd env file can be generated on the host at
  first boot with `fegies.ci.secrets.enable = true` (generate-missing only,
  never overwrites; rotation stays manual — PRODUCTION §1/§5).
- The runner *list* API shape as recorded in §2 (bare array +
  `X-Total-Count`, no registration timestamps) matches the live v15.0.12
  swagger — the dispatcher's orphan sweep works without a ledger.

**Still to verify live** — the true gates before production use (per-host
prerequisites: [`PRODUCTION.md`](PRODUCTION.md)):

- **On-demand pool gates (against Forgejo 15.0.14)**:
  - token scope accepted for `GET /orgs/{org}/actions/runners/jobs`
    (`read:organization`/`read:repository` — pin exact minimal scope);
  - `one-job --handle` via `FetchSingleTask` RPC on 15.0.14 (fallback
    `--wait` + claim timeout);
  - response shape: `repo_id`, `handle`, `status == "waiting"` for
    concurrency-held jobs, `null` when empty;
  - `DELETE` of ephemeral org runners with the org token scope;
  - `GET /orgs/{org}/repos` pagination/fields for the repo map.
- **Flake-registry `github:` fetch interception**: the mirror's optional
  registry vhost serves only the registry JSON (`mirrorFlakeRegistry`,
  default off); the `github:` fetches its entries reference still leave the
  guest directly — full registry mirroring would need nix-side config.
- **Guest attic-branch nix.conf render** — contract-tested only so far (unit
  tests drive the seed → `nix.conf`/push-hook render); the e2e boots the
  mirror/upstream branch. *(unverified end-to-end with a real attic seed)*
- **Nested KVM inside the job VM**: `fegies.ci.nestedKvm.enable = true`
  writes both vendor option lines and installs the boot-time check
  (`fegies-ci-nested-kvm-check.service`; pool template + dispatcher
  `require` it). **Verified by e2e marker presence**; **still pending**: an
  actual L3 nixos-VM test inside a job VM (L2 `-cpu host` run, `/dev/kvm`
  visible in the guest, no device-cgroup denials).
- **Real `actions/cache` round trip** against the host cache server:
  restore/save hit/miss *and* PR write isolation (fork-PR cache writes
  namespaced away from the base branch).
- **Podman labels phase** (rootful Podman in-VM for `docker://` actions) —
  not implemented yet.

## 8. References

- Forgejo: [runner registration](https://forgejo.org/docs/latest/admin/actions/registration/),
  [securing Actions deployments](https://forgejo.org/docs/latest/admin/actions/security/),
  [cache docs](https://forgejo.org/docs/latest/user/actions/advanced-features/#cache)
- nixpkgs: `services.forgejo-runner`
  ([module](https://github.com/NixOS/nixpkgs/blob/master/nixos/modules/services/continuous-integration/forgejo-runner.nix),
  [PR #529621](https://github.com/NixOS/nixpkgs/pull/529621))
- attic: `restrict_host` middleware; nixpkgs `services.atticd`
- systemd-nspawn device/userns background:
  [systemd-nspawn(1)](https://www.freedesktop.org/software/systemd/man/latest/systemd-nspawn.html),
  [podman #22218](https://github.com/containers/podman/issues/22218)
