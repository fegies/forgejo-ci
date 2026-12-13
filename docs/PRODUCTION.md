# fegies-ci — production checklist

Per-host prerequisites and on-call runbook for the runner fleet. Work through
this **before pointing a host at the production Forgejo**. Design context:
[`PLAN.md`](PLAN.md) (§3 architecture, §4 security model, §7 verified vs.
still-to-verify).

## 1. Secrets to create

| Secret | Purpose | How | Consumed by |
| --- | --- | --- | --- |
| Org API token | housekeeping only: prune lists/deletes `/orgs/{org}/actions/runners` (expected to cover org- and repo-scoped runners — `TODO(live)`, pool.nix) | Forgejo PAT for org `fegies`. Minimal scopes **still to pin live** (`write:action` vs `write:organization` — PLAN §7) | `fegies.ci.pool.forgejo.runnerTokenFile` |
| Per-repo PAT (one per pool repo) | repo-scoped runner registration `POST /api/v1/repos/{owner}/{repo}/actions/runners` | Forgejo PAT scoped to **that repo's** Actions admin; scopes still to pin live (PLAN §7) | `fegies.ci.pool.repos[].runnerTokenFile` |
| Cache HMAC secret | shared between the host cache server and every in-VM cache proxy; **must match byte-for-byte** | `openssl rand -hex 32`, stored in one host-side file | *both* `fegies.ci.cacheServer.secretFile` **and** `fegies.ci.pool.cacheSecretFile` |
| atticd RS256 secret | signs/verifies the per-slot attic push tokens (each minted fresh at slot boot) | `openssl genrsa -traditional 4096 \| base64 -w0` into an env file: `ATTIC_SERVER_TOKEN_RS256_SECRET_BASE64=…` | `fegies.ci.atticCache.secretFile` |

The **nix mirror has no secrets**: it is a signed byte-passthrough proxy of
`cache.nixos.org` (`.narinfo` signatures pass through untouched) — nothing to
protect, nothing to rotate.

Host-side files reach units via `LoadCredential` (or the atticd
`environmentFile`) and never enter a job VM's reach except where §4 of PLAN
says they do: the seed carries the runner uuid/token, the cache HMAC secret
and the 9 h attic push token (see Residual risk below).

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
    enabled, every pool slot `require`s it, so a failed check blocks slot
    starts). If runtime state ever diverges from the static config (module
    loaded before the options landed), the check fails LOUD in its journal
    with the hypercall reload remedy: `modprobe -r kvm_amd kvm; modprobe
    kvm_amd nested=1` (Intel hosts: `kvm_intel`) — or reboot after the
    options are configured. `systemctl status
    fegies-ci-nested-kvm-check` shows the verdict offline of any pool
    activity.
- The slot units need real device access (`/dev/kvm`): don't layer
  `PrivateDevices=`-style hardening on top by hand.

## 3. Sizing

| Resource | Formula | Defaults |
| --- | --- | --- |
| RAM | `Σ(repos[].slots) × (memory + ~512 M QEMU overhead) ≤ host RAM` | 3 slots × (2048 M + 512 M) ≈ 7.5 GiB |
| CPU | `cpus × Σ(repos[].slots) ≤ host cores − 2` (headroom for host + cache/mirror/atticd) | 4 vCPU × 3 slots = 12 |
| Disk — image | read-only in the Nix store: `system.squashfs` ≈ **405 MiB** (zstd) + kernel 14 MiB + initrd 27 MiB | ~0.5 GiB |
| Disk — per job | **three thin qcow2** per slot under `/var/lib/fegies-ci-pool` (virtual caps `nixUpperDiskSize`/`tmpDiskSize`/`repoDiskSize`, allocated only as jobs write, `discard=unmap`, deleted after the job) | 40 G + 16 G + 8 G logical per slot |
| Disk — nix mirror | nginx pull-through cache, LRU-evicted at the cap | ≤ `nixMirror.maxCacheSize` (default 100 G) |
| Disk — attic | local sqlite + storage dir under `/var/lib/atticd`, grows with what jobs push (age-based GC off until `atticCache.retentionPeriod` is set) | unbounded until retention is tuned |
| Disk — Actions cache | `/var/lib/fegies-ci-cache`; 7 d unused / 30 d absolute retention built into `forgejo-runner` | modest |

Raising `fegies.ci.pool.memory` requires bumping the slot unit's
`MemoryHigh`/`MemoryMax` (module defaults `3G`/`4G`) in the same change —
the VM must fit inside the unit budget, and the unit budget inside the host.

## 4. On-call runbook

```bash
# Watch everything (slot = one qemu PID 1 per <repo>.<n>; timers for prune/pool-reset)
journalctl -u 'fegies-ci-pool@*' -u fegies-ci-prune \
  -u fegies-ci-pool-reset -u fegies-ci-cache-server \
  -u fegies-ci-nix-mirror -u atticd -u fegies-ci-attic-bootstrap -f

# Burned StartLimitBurst (fail-loop, e.g. revoked PAT): the fleet
# self-heals via fegies-ci-pool-reset.timer (every 10 min); manual:
systemctl reset-failed 'fegies-ci-pool@*'

# Recycle one slot by hand (drops the job running in it, if any; the next
# boot registers a fresh runner and mints a fresh attic token):
systemctl restart fegies-ci-pool@projectMercury.1

# attic caches re-created / public keys re-recorded (idempotent oneshot):
systemctl restart fegies-ci-attic-bootstrap
```

- **Prune ledger**: `/var/lib/fegies-ci-pool/registered-runners`, one
  `<id> <epoch> <slot-instance>` line per registration, trimmed to the last
  500 lines. `fegies-ci-prune.timer` runs every 30 min
  (`fegies.ci.pool.prune.interval`); entries older than `maxIdle` (default
  `24h`) whose runner still exists server-side get `DELETE`d (name-prefix
  safety belt, default `fegies-ci-` — covers org-scope `fegies-ci-slot-<n>`
  and repo-scope `fegies-ci-<repo>-<n>`; 404 counts as success, API errors
  soft-fail).
- **Cache server**: state in `/var/lib/fegies-ci-cache`; retention 7 d
  unused / 30 d absolute (built into `forgejo-runner`); listens on
  `127.0.0.1:4127` by default config.
- **Nix mirror**: state in `/var/lib/fegies-ci-nix-mirror` (nginx `-p`
  prefix: pid + LRU-capped `proxy_cache`); access logs are off on purpose —
  debug cache hits *through the guest* via the `X-Fegies-Nix-Cache` response
  header (MISS/HIT/EXPIRED).
- **atticd**: state under `/var/lib/atticd` (sqlite `server.db` + `storage/`);
  per-repo public-key ledger `/var/lib/fegies-attic/cache-keys` (NDJSON,
  0644 — values are public by definition, nix.conf trust anchors); the
  bootstrap oneshot is idempotent (create only on `cache info` miss).
- **Guest store caveat**: the VM's store is the kernel-free stage-2 squashfs,
  deliberately **not a complete closure** (kernel/initrd derivations
  excluded) — never run `nix-store --verify` inside a job VM (it would
  report missing references). This is by design, not corruption.
- A slot unit that fails repeatedly *and* stays in failed state means the
  reset timer is not running — check `systemctl list-timers`.

## 5. Rotation

- **Per-repo PATs** (on off-boarding or suspected leak): replace the
  `repos[].runnerTokenFile` contents, then restart that repo's pool slots
  (`systemctl restart 'fegies-ci-pool@<repo>.*'`; they read the credential at
  unit start). Running job VMs are unaffected — the PAT never enters a VM.
- **Org API token** (housekeeping/prune): replace the
  `forgejo.runnerTokenFile` contents, then restart the prune unit and pool
  slots (the slot template carries it as a fallback credential).
- **Attic push tokens: nothing to rotate by hand** — every slot boot mints a
  fresh 9 h token (pattern-scoped to that repo's cache); recycling slots
  (`RuntimeMaxSec` churn or manual restart) rolls them automatically.
- **atticd RS256 secret** (only on suspected leak — rotating invalidates
  every live attic token): regenerate with `openssl genrsa -traditional 4096
  | base64 -w0` → update the env file → `systemctl restart atticd` → recycle
  all slots so the next registrations mint tokens against the new key.
- **Cache HMAC secret** (quarterly, and after any suspected job compromise):
  `openssl rand -hex 32` → update the secret file →
  `systemctl restart fegies-ci-cache-server` → recycle all slots
  (`systemctl restart 'fegies-ci-pool@*'`; or let the 8 h `RuntimeMaxSec`
  churn absorb it). Pick a quiet window: in-flight VMs still sign with the
  old secret, so their cache restore/save fails until recycled.
- **Nix mirror: no secrets** — nothing to rotate.

## 6. Residual risk (accepted, host-owned)

The fw_cfg seed is readable by the guest for the VM's whole lifetime (it
cannot be scrubbed from inside), and jobs run as the same user as the
in-VM runner — so a malicious job can read the whole seed: uuid, ephemeral
runner token, cache HMAC secret and the 9 h attic push token. The runner
token is dead after the single job (server-enforced). The attic token is the
deliberate exposure (the job's nix needs it to push build outputs); its
blast radius is contained by construction — repo-pinned slots make it
pattern-scoped to **that repo's cache only**, its 9 h TTL dies with the slot
budget, and atticd binds **host loopback**. The push hook's `pull_request`
guard is depth-of-defense only (a malicious root job can bypass any in-VM
guard), so a malicious fork-PR can poison **only its own repo's** cache for
≤9 h — the same residual class as repo R trusting its own workflows. The
cache HMAC secret remains the one cross-repo capability (forged Actions-cache
requests for any repo until rotated). The long-lived secrets are only the
PATs and atticd's RS256 secret file (§5). Full analysis:
[`PLAN.md §4`](PLAN.md).

## 7. Live gates before production

Per PLAN §7, still to verify on a real host (this file covers the per-host
prerequisites for each):

- nested KVM inside the job VM (§2 above) — host-side config is now
  declaratively covered (`fegies.ci.nestedKvm.enable`) and the guest's
  per-boot `nested-kvm status:` journal marker is e2e-asserted; what is
  still pending is the actual L3 run (a nixos-VM test inside a job VM);
- real PAT scopes for repo-scoped registration, and the documented-201
  register status code (§1);
- real `actions/cache` round trip + PR write isolation;
- guest attic-branch `nix.conf` render with a real attic seed (unit-tested
  only; the e2e boots the mirror/upstream branch);
- flake-registry `github:` fetch interception (mirror option exists for the
  registry JSON, default off);
- Podman labels phase (later phase, PLAN §6).
