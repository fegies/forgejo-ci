# fegies-ci — production checklist

Per-host prerequisites and on-call runbook for the runner fleet. Work through
this **before pointing a host at the production Forgejo**. Design context:
[`PLAN.md`](PLAN.md) (§3 architecture, §4 security model, §7 verified vs.
still-to-verify).

## 1. Secrets to create

| Secret | Purpose | How | Consumed by |
| --- | --- | --- | --- |
| Org API token | runner registration (`POST`) + prune (`GET`/`DELETE`) on `/orgs/{org}/actions/runners` | Forgejo PAT for org `fegies`. Minimal scopes **still to pin live** (`write:action` vs `write:organization` — PLAN §7) | `fegies.ci.pool.forgejo.runnerTokenFile` |
| Cache HMAC secret | shared between the host cache server and every in-VM cache proxy; **must match byte-for-byte** | `openssl rand -hex 32`, stored in one host-side file | *both* `fegies.ci.cacheServer.secretFile` **and** `fegies.ci.pool.cacheSecretFile` |

Both files are decrypted/mounted into the units via `LoadCredential` and never
enter a job VM's reach except where §4 of PLAN says they do (the cache secret
rides in the seed — see Residual risk below).

## 2. Host kernel & KVM

- `/dev/kvm` present; the module adds user `fegies-ci-pool` to group `kvm`.
- Intel hosts: **nested virtualization** must be on —
  `cat /sys/module/kvm_intel/parameters/nested` must print `Y`; set
  `kvm_intel nested=1` (modprobe.d conf + reload/reboot). AMD hosts:
  `kvm_amd nested=1`. The job VM boots with `-cpu host`; without nested
  virt, guest VM tests either fail or crawl in emulation.
- The slot units need real device access (`/dev/kvm`): don't layer
  `PrivateDevices=`-style hardening on top by hand.

## 3. Sizing

| Resource | Formula | Defaults |
| --- | --- | --- |
| RAM | `slots × (memory + ~512 M QEMU overhead) ≤ host RAM` | 2 slots × (2048 M + 512 M) ≈ 5 GiB |
| CPU | `cpus × slots ≤ host cores − 2` (2 cores for host + cache server) | 4 vCPU × 2 slots = 8 |
| Disk | base image ≈ 3 GiB (read-only, in the Nix store) + one **sparse** overlay of `diskSize` per slot under `/var/lib/fegies-ci-pool` (default `32G` logical, allocated only as jobs write, discarded per job) | 2 × 32 G logical |

Raising `fegies.ci.pool.memory` requires bumping the slot unit's
`MemoryHigh`/`MemoryMax` (module defaults `3G`/`4G`) in the same change —
the VM must fit inside the unit budget, and the unit budget inside the host.

## 4. On-call runbook

```bash
# Watch everything (slot = one qemu PID 1; prune/pool-reset = timer units)
journalctl -u 'fegies-ci-pool@*' -u fegies-ci-prune \
  -u fegies-ci-pool-reset -u fegies-ci-cache-server -f

# Burned StartLimitBurst (fail-loop, e.g. revoked token): the fleet
# self-heals via fegies-ci-pool-reset.timer (every 10 min); manual:
systemctl reset-failed 'fegies-ci-pool@*'

# Recycle one slot by hand (drops the job running in it, if any):
systemctl restart fegies-ci-pool@1
```

- **Prune ledger**: `/var/lib/fegies-ci-pool/registered-runners`, one
  `<id> <epoch> <slot>` line per registration, trimmed to the last 500 lines.
  `fegies-ci-prune.timer` runs every 30 min (`fegies.ci.pool.prune.interval`);
  entries older than `maxIdle` (default `24h`) whose runner still exists
  server-side get `DELETE`d (name-prefix safety belt, 404 counts as success,
  API errors soft-fail).
- **Cache server**: state in `/var/lib/fegies-ci-cache`; retention 7 d
  unused / 30 d absolute (built into `forgejo-runner`); listens on
  `127.0.0.1:4127` by default config.
- A slot unit that fails repeatedly *and* stays in failed state means the
  reset timer is not running — check `systemctl list-timers`.

## 5. Rotation

- **Cache secret** (quarterly, and after any suspected job compromise — see
  below): `openssl rand -hex 32` → update the secret file →
  `systemctl restart fegies-ci-cache-server` → recycle all slots
  (`systemctl restart 'fegies-ci-pool@*'`; or let the 8 h `RuntimeMaxSec`
  churn absorb it). Pick a quiet window: in-flight VMs still sign with the
  old secret, so their cache restore/save fails until recycled.
- **Org API token** (on off-boarding or suspected leak): replace the
  `runnerTokenFile` contents, then restart the prune unit and pool slots
  (they read the credential at unit start). Running job VMs are unaffected —
  the token never enters a VM.

## 6. Residual risk (accepted, host-owned)

The fw_cfg seed is readable by the guest for the VM's whole lifetime (it
cannot be scrubbed from inside), and jobs run as the same user as the
in-VM runner — so a malicious *trusted* job can read the whole seed:
uuid, ephemeral runner token, cache HMAC secret. The runner token is dead
after the single job (server-enforced); the cache secret enables forged cache
requests for **any repository** (cross-repo cache poisoning) until rotation.
Mitigations, in order of leverage: only **org-owned workflows** reach these
runner labels; the fleet cache binds to **host loopback**; the secret is
**rotated periodically** (§5). Full analysis: [`PLAN.md §4`](PLAN.md).
