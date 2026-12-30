# fegies-ci — production checklist

Per-host prerequisites and on-call runbook for the runner fleet. Work through
this **before pointing a host at the production Forgejo**. Design context:
[`PLAN.md`](PLAN.md) (§3 architecture, §4 security model, §7 verified vs.
still-to-verify).

## 1. Secrets to create

| Secret | Purpose | How | Consumed by |
| --- | --- | --- | --- |
| Org API token | org-scoped ephemeral runner registration `POST /orgs/{org}/actions/runners` (slot template `runner-token`) and orphan-runner `DELETE` (dispatcher) | Forgejo PAT for org `fegies` (org admin/Actions admin; exact scope still to pin live — PLAN §7) | `fegies.ci.pool.forgejo.runnerTokenFile` |
| Read-only org dispatch token | dispatcher polls `GET /orgs/{org}/actions/runners/jobs` + reads `GET /orgs/{org}/repos` | Forgejo **read-only** org PAT for `fegies` (`read:organization`/`read:repository` — pin exact scope live) | `fegies.ci.pool.dispatchTokenFile` (`fegies-ci-dispatch-token`) |
| Cache HMAC secret | shared between the host cache server and every in-VM cache proxy; **must match byte-for-byte** | `openssl rand -hex 32` into one host-side file, **or** leave it to `fegies.ci.secrets.enable = true` (generated at first boot, `/var/lib/fegies-ci-secrets/cache-secret`, 0400 root) | *both* `fegies.ci.cacheServer.secretFile` **and** `fegies.ci.pool.cacheSecretFile` (both default to `fegies.ci.secrets.cacheSecretFile` when secrets are on) |
| atticd RS256 secret | signs/verifies the per-job attic push tokens (minted fresh per launch) | `openssl genrsa -traditional 4096 \| base64 -w0` into an env file `ATTIC_SERVER_TOKEN_RS256_SECRET_BASE64=…`, **or** leave it to `fegies.ci.secrets.enable = true` (generated at first boot, `/var/lib/fegies-ci-secrets/atticd-env`, 0440 root:fegies-ci-pool) | `fegies.ci.atticCache.secretFile` (defaults to `fegies.ci.secrets.atticSecretFile` when secrets are on) |

**Or let the host generate the two cryptographic secrets.** Setting
`fegies.ci.secrets.enable = true` makes the host generate any missing file at
first boot (`fegies-ci-secrets-gen.service`, a root oneshot ordered before
cache-server, atticd, the attic bootstrap, the dispatcher and the pool slot
template; they `requires`/`after` it, so a failed generation blocks them):

- `/var/lib/fegies-ci-secrets/cache-secret` — `openssl rand -hex 32`, 0400
  root:root;
- `/var/lib/fegies-ci-secrets/atticd-env` —
  `ATTIC_SERVER_TOKEN_RS256_SECRET_BASE64=<openssl genrsa -traditional 4096 | base64 -w0>`,
  0440 root:fegies-ci-pool (so the `fegies-ci-pool` slot units' `atticd-atticadm`
  wrapper can read it; systemd loads it as root via EnvironmentFile).

Both files are **generate-missing only**: an existing non-empty regular file
is left untouched (never overwritten), an existing *empty* file, a symlink or
a directory at either path fails the unit loud, and re-runs are idempotent.
Missing parent directories are created 0700 root:root; existing ones are
never chmod/chowned. `fegies.ci.secrets.cacheSecretFile` /
`atticSecretFile` relocate them (`stateDir` changes both defaults), and the
consumer options default to the generated paths; if you explicitly point a
consumer at a different file while `secrets.enable` is on, evaluation fails
with a clear assertion. **Rotation stays manual**: delete the file, then
`systemctl restart fegies-ci-secrets-gen` (regenerates only the missing file)
and restart the consumers (§5).

Per-repo PATs are **not needed** (registration is org-scoped; repo scoping comes
from the job row's `repo_id` + the repo-scoped attic token).

The **nix mirror has no secrets**: it is a signed byte-passthrough proxy of
`cache.nixos.org` (`.narinfo` signatures pass through untouched) — nothing to
protect, nothing to rotate.

Host-side files reach units via `LoadCredential` (or the atticd
`environmentFile`) and never enter a job VM's reach except where §4 of PLAN
says they do: the seed carries the runner uuid/token, the cache HMAC secret
and the 9 h attic push token (see Residual risk below). The org runner token
and the read-only dispatch token never enter a VM.

## 2. Host kernel & KVM

- `/dev/kvm` present; the module adds user `fegies-ci-pool` to group `kvm`.
- **Nested virtualization must be on, vendor-appropriately** — the same
  sysfs file decides on both vendors:
  `/sys/module/<vendor-module>/parameters/nested` must read `Y`/`1`, where
  the vendor module is `kvm_amd` on AMD hosts and `kvm_intel` (modprobe
  alias `kvm-intel`) on Intel hosts. **This fleet's dev box is AMD** —
  `kvm_amd` with `nested=1` verified 2026-12-13. The job VM boots with
  `-cpu host`; without nested virt, guest VM tests either fail or crawl in
  emulation.
  - Declarative form: `fegies.ci.nestedKvm.enable = true` writes BOTH
    modprobe option lines (`options kvm-intel nested=1` +
    `options kvm_amd nested=1` — the vendor-mismatching line is inert:
    modprobe tolerates configuration for a not-loaded module) and installs
    `fegies-ci-nested-kvm-check.service` (boot oneshot; with the pool
    enabled, the slot template and dispatcher `require` it, so a failed
    check blocks slot starts). If runtime state ever diverges from the static config (module
    loaded before the options landed), the check fails LOUD in its journal
    with the hypercall reload remedy: `modprobe -r kvm_amd kvm; modprobe
    kvm_amd nested=1` (Intel hosts: `kvm_intel`) — or reboot after the
    options are configured. `systemctl status
    fegies-ci-nested-kvm-check` shows the verdict offline of any pool
    activity.
- The slot units need real device access (`/dev/kvm`): don't layer
  `PrivateDevices=`-style hardening on top by hand. The host kernel config
  otherwise stays unchanged (KVM + nested virt, kvm group membership for
  `fegies-ci-pool`).
- The slot template's `serviceConfig` carries the same hardened family as the
  dispatcher: `NoNewPrivileges`, `ProtectHome`, `ProtectSystem=strict`,
  `ProtectKernelTunables`/`ProtectKernelModules`/`ProtectKernelLogs`,
  `ProtectControlGroups`, `ProtectClock`, `ProtectHostname`, `PrivateTmp`,
  `RestrictSUIDSGID`, `LockPersonality`, `RestrictRealtime`,
  `MemoryDenyWriteExecute` (safe: `fegies-ci-run`, `mkfs.ext4` and the
  atticadm wrapper have no JIT; QEMU is a separate `exec`'d process),
  `CapabilityBoundingSet=""` and `UMask=0077`, `ReadWritePaths` limited to
  the pool state dir (plus `StateDirectory`); `PrivateUsers` is
  deliberately off (KVM chardev ownership under it is unproven).

## 3. Sizing

Sizing is **peak**, not steady-state: the pool is on-demand, so idle cost is
~0 (no warm VMs; only the 64 M dispatcher). Budget for all slots being busy at
once:

| Resource | Formula | Defaults |
| --- | --- | --- |
| RAM | `Σ(repos[].slots) × (memory + 512 M QEMU overhead) + 64 M dispatcher ≤ host RAM`; `fegies-ci-vms.slice` `MemoryMax` = same sum (or `pool.vmsMemoryMax`) as a hard ceiling; admission also gates on `MemAvailable ≥ minFreeMiB` | 3 slots × (2048 M + 512 M) ≈ 7.5 GiB + 64 M |
| CPU | `cpus × Σ(repos[].slots) ≤ host cores − 2` (headroom for host + cache/mirror/atticd) | 4 vCPU × 3 slots = 12 |
| Disk — image | read-only in the Nix store: `system.squashfs` ≈ **405 MiB** (zstd) + kernel 14 MiB + initrd 27 MiB | ~0.5 GiB |
| Disk — per job | **three raw sparse files** (`upper.raw`/`tmp.raw`/`repo.raw`) in `/var/lib/fegies-ci-pool/jobs/<repo>.<handle>/`, created via `set_len` and formatted on the host with `mkfs.ext4` (no-journal, no reserved blocks, nodiscard; `job.mkfs` / pool `jobTemplate.mkfs`) before QEMU starts (no qcow2, no `qemu-img`), physical growth only as the job writes, removed by the dispatcher's job-dir sweep after the unit exits (`diskGraceSeconds`) | 40 G + 16 G + 8 G logical per running job |
| Disk — nix mirror | nginx pull-through cache, LRU-evicted at the cap | ≤ `nixMirror.maxCacheSize` (default 100 G) |
| Disk — attic | local sqlite + storage dir under `/var/lib/atticd`, grows with what jobs push (age-based GC off until `atticCache.retentionPeriod` is set) | unbounded until retention is tuned |
| Disk — Actions cache | `/var/lib/fegies-ci-cache`; 7 d unused / 30 d absolute retention built into `forgejo-runner` | modest |

The slot unit's `MemoryMax` is derived (`pool.memory + 512M`, `MemoryHigh`
`memory + 256M`) and the slice `MemoryMax` is the sum over slots, so raising
`fegies.ci.pool.memory` propagates automatically — but the VM must still fit
inside the unit budget and the unit budget inside the host. The pool's
`runtimeMaxSec` (default `2h30m`) must stay below the 9h attic token validity
(asserted by the module) and above the guest job timeout (default 2h).

## 4. On-call runbook

```bash
# Watch everything (dispatcher + one qemu PID 1 per <repo>.<handle> job)
journalctl -u fegies-ci-pool-dispatch -u 'fegies-ci-pool@*' \
  -u fegies-ci-cache-server -u fegies-ci-nix-mirror -u atticd \
  -u fegies-ci-attic-bootstrap -f

# List / stop job instances (template: one instance per waiting job)
systemctl list-units 'fegies-ci-pool@*'
systemctl stop 'fegies-ci-pool@projectMercury.<handle>'

# Dispatcher decision trail (dry-run with pool.dryRun = true logs actions only)
journalctl -u fegies-ci-pool-dispatch -n 200 --no-pager

# attic caches re-created / public keys re-recorded (idempotent oneshot):
systemctl restart fegies-ci-attic-bootstrap

# first-boot secret generation (generate-missing; idempotent on restart):
systemctl status fegies-ci-secrets-gen
journalctl -u fegies-ci-secrets-gen -b
```

- **Host-generated secrets** (`fegies.ci.secrets.enable = true`): one root
  oneshot `fegies-ci-secrets-gen.service` creates
  `/var/lib/fegies-ci-secrets/{cache-secret,atticd-env}` if missing, ordered
  before cache-server, atticd, the attic bootstrap, the dispatcher and the
  pool slot template (which `requires`/`after` it). Existing files are never
  overwritten (a symlink or directory at the path fails the unit); the unit
  logs only what it did (never secret values).

- **Dispatcher**: `fegies-ci-pool-dispatch.service` (User=fegies-ci-pool,
  `MemoryMax=64M`, `Restart=on-failure`, ordered after `dbus.socket`); polls
  the org jobs list and starts/stops `fegies-ci-pool@<repo>.<handle>.service`
  via a polkit rule granting ONLY `manage-units` start/stop on concrete
  instance units (`^fegies-ci-pool@[a-zA-Z0-9_.-]+\.service$` — the bare
  template `fegies-ci-pool@.service` and any non-instance name are not
  granted). A crash-loop is bounded (`StartLimitBurst=5` /
  `StartLimitIntervalSec=300`): five failed starts in 5 min leave the unit
  failed, so a fatal config/credential error is visible in
  `systemctl status fegies-ci-pool-dispatch` instead of restart-spamming
  forever — fix the cause, then `systemctl reset-failed
  fegies-ci-pool-dispatch && systemctl start fegies-ci-pool-dispatch`.
  Template instances have no `Restart=`; the dispatcher owns retry
  (`maxLaunchesPerHandle`, in memory, lost on restart — reconcile is
  idempotent from systemd unit state + Forgejo). No prune ledger, no
  prune/pool-reset timers.
- **Orphan sweep**: the dispatcher DELETEs `fegies-ci-*` ephemeral runners
  that have no live unit/job dir (404 counts as success, API errors
  soft-fail), and removes stale job dirs under
  `/var/lib/fegies-ci-pool/jobs/<repo>.<handle>/` (no live unit && age >
  `diskGraceSeconds`, default 120 s). Stuck disk? check
  `systemctl list-units 'fegies-ci-pool@*'` first, then remove the dir by
  hand only if its unit is gone.
- **Cache server**: state in `/var/lib/fegies-ci-cache`; retention 7 d
  unused / 30 d absolute (built into `forgejo-runner`); listens on
  `127.0.0.1:4127` by default config.
- **Nix mirror**: state in `/var/lib/fegies-ci-nix-mirror` (nginx `-p`
  prefix: pid + LRU-capped `proxy_cache`). Access logging is conditional:
  2xx/3xx cache traffic stays silent (debug cache hits *through the guest*
  via the `X-Fegies-Nix-Cache` response header — MISS/HIT/EXPIRED), while
  **4xx/5xx responses are logged to the journal** (`access_log stderr
  fegies_error if=…`; `journalctl -u fegies-ci-nix-mirror | grep
  'fegies'`/status field). A burst of 403/404 lines is the signal for a
  runaway guest loop or a mis-pointed upstream; there is no per-IP
  `limit_req` because all guests share the slirp NAT source address
  (10.0.2.15 → 10.0.2.2), so a per-IP bucket would be one fleet-wide bucket
  and a tight one breaks parallel `nix` fetches — if a runaway loop appears,
  locate the guest job and throttle it there (the mirror rejects non-GET/HEAD
  methods outright, so the catch-all passthrough cannot be used to POST to
  the origin).
- **atticd**: state under `/var/lib/atticd` (sqlite `server.db` + `storage/`);
  per-repo public-key map `/var/lib/fegies-attic/cache-keys` (NDJSON,
  0644 — values are public by definition, nix.conf trust anchors); the
  bootstrap oneshot is idempotent (create only on `cache info` miss).
- **Guest store caveat**: the VM's store is the kernel-free stage-2 squashfs,
  deliberately **not a complete closure** (kernel/initrd derivations
  excluded) — never run `nix-store --verify` inside a job VM (it would
  report missing references). This is by design, not corruption.
- A job unit that fails stays failed until the dispatcher's relaunch cap is
  exhausted or the job leaves `waiting`; check the dispatcher journal for the
  stop reason (stale claim / launch error) rather than a reset timer.

## 5. Rotation

- **Org API token** (`forgejo.runnerTokenFile`: registration + orphan
  DELETE): replace the file contents, then restart the dispatcher and the
  slot template's future instances (`systemctl restart
  fegies-ci-pool-dispatch`; job instances read the credential at launch).
  Running job VMs are unaffected — the token never enters a VM, and its
  ephemeral runner token is single-use. If the dispatcher is failed after a
  crash-loop (`StartLimitBurst=5` in 5 min — e.g. the old file was removed
  before the new one landed), the restart alone will not clear it:
  `systemctl reset-failed fegies-ci-pool-dispatch` first, then start it.
- **Read-only org dispatch token** (`dispatchTokenFile`, credential
  `fegies-ci-dispatch-token`): replace the file contents, then
  `systemctl restart fegies-ci-pool-dispatch`. Never enters a VM.
- **Per-repo PATs: gone** — no per-repo token files exist anymore.
- **Attic push tokens: nothing to rotate by hand** — every launch mints a
  fresh 9 h token (pattern-scoped to that repo's cache; validity asserted >
  `runtimeMaxSec`); each job's token dies with its unit.
- **atticd RS256 secret** (only on suspected leak — including host
  compromise, since the file is 0440 root:fegies-ci-pool and thus readable by
  the launcher group — rotating invalidates every live attic token):
  regenerate with `openssl genrsa -traditional 4096
  | base64 -w0` → update the env file → `systemctl restart atticd` → new
  launches mint against the new key immediately; in-flight jobs keep their
  old token until their `RuntimeMaxSec` (stop them manually if needed).
  With `fegies.ci.secrets.enable`: delete `/var/lib/fegies-ci-secrets/atticd-env`
  → `systemctl restart fegies-ci-secrets-gen` → `systemctl restart atticd`.
- **Cache HMAC secret** (quarterly, and after any suspected job compromise):
  `openssl rand -hex 32` → update the secret file →
  `systemctl restart fegies-ci-cache-server` → new launches get the new
  secret; stop in-flight job units to recycle (`systemctl stop
  'fegies-ci-pool@*'`). Pick a quiet window: in-flight VMs still sign with
  the old secret, so their cache restore/save fails until recycled.
  With `fegies.ci.secrets.enable`: `rm /var/lib/fegies-ci-secrets/cache-secret`
  → `systemctl restart fegies-ci-secrets-gen` → `systemctl restart
  fegies-ci-cache-server` → stop in-flight job units as above (slot units read
  the credential at launch, so new instances get the new secret).
- **Nix mirror: no secrets** — nothing to rotate.

## 6. Residual risk (accepted, host-owned)

The fw_cfg seed is readable by the guest for the VM's whole lifetime (it
cannot be scrubbed from inside), and jobs run as the same user as the
in-VM runner — so a malicious job can read the whole seed: uuid, ephemeral
runner token, cache HMAC secret and the 9 h attic push token. The runner
token is dead after the single job (server-enforced). The attic token is the
deliberate exposure (the job's nix needs it to push build outputs); its
blast radius is contained by construction — the dispatcher launches a job
only for a waiting row whose `repo_id` maps to a configured repo, the token is
pattern-scoped to **that repo's cache only**, its 9 h TTL outlives the 2h30m
`RuntimeMaxSec` by construction, and atticd binds **host loopback**. The push hook's `pull_request`
guard is depth-of-defense only (a malicious root job can bypass any in-VM
guard), so a malicious fork-PR can poison **only its own repo's** cache for
≤9 h — the same residual class as repo R trusting its own workflows. The
cache HMAC secret remains the one cross-repo capability (forged Actions-cache
requests for any repo until rotated). The long-lived secrets are only the
two org tokens (registration + read-only dispatch) and atticd's RS256 secret
file (§5). Note the RS256 key file is group-readable by `fegies-ci-pool`
(0440, §1) because the slot units' `atticd-atticadm` wrapper reads it — a
host-level compromise of the launcher user (not the guest) can therefore
mint tokens for **any** cache, so rotate on any suspected host compromise
(§5). The cache HMAC secret and the atticd RS256 file can be
host-generated on first boot (`fegies.ci.secrets.enable`, §1) — generation
does not change the residual, only who ran openssl and when. Full analysis:
[`PLAN.md §4`](PLAN.md).

## 7. Live gates before production

Per PLAN §7, still to verify on a real host (this file covers the per-host
prerequisites for each):

- nested KVM inside the job VM (§2 above) — host-side config is now
  declaratively covered (`fegies.ci.nestedKvm.enable`) and the guest's
  per-boot `nested-kvm status:` journal marker is e2e-asserted; what is
  still pending is the actual L3 run (a nixos-VM test inside a job VM);
- org token scopes for registration + orphan DELETE, and the read-only job
  list token scope (PLAN §7 on-demand gates; documented-201 register status
  code is a formality — any 2xx is accepted);
- `one-job --handle` (`FetchSingleTask` RPC) on 15.0.14, jobs-list response
  shape (`repo_id`/`handle`/`status` waiting for concurrency-held jobs,
  `null` empty) and `GET /orgs/{org}/repos` pagination/fields (§1);
- real `actions/cache` round trip + PR write isolation;
- guest attic-branch `nix.conf` render with a real attic seed (unit-tested
  only; the e2e boots the mirror/upstream branch);
- flake-registry `github:` fetch interception (mirror option exists for the
  registry JSON, default off);
- mirror abuse hardening on a real host: the 4xx/5xx journal logging is
  visible in `journalctl -u fegies-ci-nix-mirror` (unit-tested as config text
  + runtime GET/HEAD-only; the journal path under systemd `StandardOutput`
  was not exercised outside the test prefix), and real nested `nix` fetches
  never trip a `limit_except` (GET/HEAD only by construction; every
  proxying location answers 403 to non-GET/HEAD — `POST` is unit-tested);
- dispatcher crash-loop bounds: kill the dispatcher 5× within 5 min on a
  real host and confirm `systemctl status` shows `failed` with
  `start-limit-hit` (the `StartLimitBurst=5`/`StartLimitIntervalSec=300`
  unit config is asserted in the generated unit file; the live reset-failed
  recovery path is not);
- Podman labels phase (later phase, PLAN §6).
