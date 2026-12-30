# fegies-ci — threat model

This document describes the security model of the runner fleet: what is
trusted, what each party can reach, and which risks are accepted. It is the
reference for operators and for future changes to the flake. Per-host
operational steps live in [`PRODUCTION.md`](PRODUCTION.md); the design
rationale is in [`PLAN.md`](PLAN.md).

The model is **host-owned**: the operator trusts the host (bare-metal NixOS,
the `fegies-ci-pool` user, and the Forgejo instance) and treats every job VM,
and everything a job can do inside it, as hostile.

## 1. Assets

| Asset | Where it lives | Why it matters |
| --- | --- | --- |
| Org runner token (`forgejo.runnerTokenFile`) | Host only; loaded by the slot template as `runner-token` | Registers ephemeral org runners and deletes orphans: allows creating runners that can run jobs for any repo in the org |
| Read-only org dispatch token (`dispatchTokenFile`) | Host only; loaded by the dispatcher as `fegies-ci-dispatch-token` | Reads the org jobs list and repo map |
| Attic RS256 signing key (`atticCache.secretFile`) | Host only: atticd env file, 0440 root:fegies-ci-pool; read by `atticd` and by the `atticd-atticadm` wrapper in slot units | Mints attic tokens for **any** cache when read |
| Cache HMAC secret (`cacheServer.secretFile` / `pool.cacheSecretFile`) | Host cache server, and every job VM (in the fw_cfg seed) | Forges Actions-cache requests for **any** repository in the org |
| Ephemeral runner UUID/token | Injected into a job VM's fw_cfg seed per launch | Single-use runner credential; worthless after the job |
| Attic push token | Minted on the host per launch, in the job VM's fw_cfg seed | Pull/push to the job's own repo cache for its lifetime |
| Host cache/mirror/attic services | Host loopback ports 4127/4129/4130 | Shared state between jobs and repos |
| Job outputs / caches | Attic storage, Actions cache dir, mirror cache | Integrity of what other jobs build from |
| The host itself | Host OS, systemd, `/dev/kvm` | Everything above |

## 2. Actors and trust boundaries

```
   Forgejo (org fegies)                     Operator / host
        │  jobs list, runner register          │ reads journal, rotates secrets
        ▼                                      ▼
  ┌─────────────────────────── host (trusted) ───────────────────────────┐
  │ fegies-ci-pool-dispatch   (User=fegies-ci-pool, org read token)      │
  │   └─ fegies-ci-pool@<repo>.<handle> (User=fegies-ci-pool,            │
  │        org runner token + cache secret)                              │
  │        └─ qemu-system-x86_64  ── slirp (10.0.2.2 → host loopback) ──┐│
  │               │                                                      ││
  │               ▼                                                      ▼│
  │        ┌──────────── job VM (UNTRUSTED) ────────────┐   cache-server │
  │        │ root in VM == forgejo-runner job user       │   nix-mirror   │
  │        │ workflow steps, nix builds, privileged root │   atticd        │
  │        └────────────────────────────────────────────┘                │
  └──────────────────────────────────────────────────────────────────────┘
```

- **Job VM (untrusted).** A disposable QEMU/KVM guest running exactly one
  job. The job runs as root in the guest and shares that user with the
  in-VM `forgejo-runner`. It can read the fw_cfg seed, rewrite its own
  `nix.conf`, unset environment variables, and call any host service the
  slirp network exposes.
- **Forgejo (trusted).** The job list, runner registration API and the
  automatic per-run token (`FORGEJO_TOKEN`/`GITHUB_TOKEN`) are the platform's
  responsibility. The org tokens on the host are Forgejo credentials.
- **Host services (trusted, loopback-only).** The Actions cache server, the
  nix mirror and atticd bind `127.0.0.1`; job VMs reach them through QEMU
  slirp's `10.0.2.2` (NAT to host loopback). Nothing on the LAN can reach
  them.
- **Operators (trusted).** Root on the host, able to read the org tokens and
  the attic signing key.

## 3. Secrets and reachability

The fw_cfg seed is readable by the guest for the VM's whole lifetime (it
cannot be scrubbed from inside). It carries everything the in-VM runner
needs:

| Secret | Reachable by a job? | Residual |
| --- | --- | --- |
| Org runner token | **No** — never enters a VM | Only on the host; rotate per `PRODUCTION.md` §5 |
| Read-only dispatch token | **No** — never enters a VM | Only on the host (dispatcher) |
| Attic RS256 signing key | **No** — never enters a VM | Readable by the `fegies-ci-pool` user on the host (0440); host compromise can mint any cache token |
| Ephemeral runner UUID/token | **Yes** — in the seed | Server-enforced single-use; dead after the job |
| Cache HMAC secret | **Yes** — in the seed | A malicious job can forge cache requests for any repo until the secret is rotated — the one cross-repo capability |
| Attic push token | **Yes** — in the seed | Pattern-scoped (pull+push only, no create/configure/delete) to that repo's cache; TTL `runtimeMaxSec` + 60 s; dies with the job (RuntimeMaxSec 2h30m) |
| Guest store image | Read-only, public | Contains only build inputs (kernel-free stage-2 tree); never secrets |
| Nix mirror cache | Public | Signed byte passthrough of `cache.nixos.org`; no secrets, no keys; guests verify signatures |

`seed.json` and the job directory are 0600/0700 on the host (`UMask=0077`,
`StateDirectoryMode=0700`). The per-job `job.json` carries credential *names*
only, never values.

## 4. Threats and mitigations

### 4.1 A job reads its seed and misbehaves (malicious workflow)

**What it can do.** Read the seed (ephemeral runner token, cache HMAC secret,
attic push token). Push arbitrary Nix store paths to its own repo's attic
cache. Sign Actions-cache requests with the shared HMAC and attempt cache
operations for **any** repository. Bypass the in-VM `pull_request` skip.
Use the VM's root privileges inside its own guest.

**Mitigations.**

- **Runner token is single-use.** The Forgejo server de-registers the
  ephemeral runner after the one job; a stolen token is worthless.
- **Attic token is scoped and short-lived.** `atticd-atticadm make-token
  --pull <repo> --push <repo>` (no create/configure/destroy grants). Its
  validity is `runtimeMaxSec` + 60 s, so it outlives the slot unit by a minute
  only; a token cannot affect another repo's cache.
- **Cache HMAC secret is the cross-repo capability.** Accepted residual: it
  is shared by design so every in-VM cache proxy can talk to the host cache
  server. Rotate on any suspected job compromise (`PRODUCTION.md` §5) and in
  a quiet window (in-flight jobs re-sign with the new secret). The server's
  per-repo namespace and PR write isolation still apply to a forged request;
  the secret allows the same forged calls a job could make for its own repo,
  plus other repos' namespaces.
- **Org tokens never enter a VM**, and the launcher only starts a VM for a
  waiting job row whose `repo_id` maps to a configured pool repo
  (`modules/pool.nix`, dispatcher `classify_jobs`).
- **Loopback-only services**: a job reaches the cache server, mirror and
  atticd only through slirp; nothing is exposed on the host's real
  interfaces.
- **In-VM guards are depth-of-defense only** (the push hook's
  `pull_request` skip, `nix.conf` rendering, config quote-escaping). A
  malicious root job can bypass any of them; the blast radius controls above
  are the authoritative ones.

### 4.2 A malicious fork PR / untrusted contributor

A fork-PR job runs in a disposable VM exactly like any other job. It can
poison **only its own repository's** attic cache (≤ `runtimeMaxSec` + 60 s, the token validity;
the cache is public and repo-scoped) and forge cache requests for the
repositories the HMAC secret covers. It cannot read other repos' secrets,
cannot touch the host, cannot reach non-loopback services on the host, and
cannot register a runner or delete anything (those need the host-only org
token). The cache server's PR write isolation keeps fork writes namespaced
away from the base branch's shared cache entries.

Same residual class as repository R trusting its own workflows; see the
accepted residual risks in §5.

### 4.3 Host-supplied paths and inputs

The dispatcher renders `job.json` from a validated template; the launcher
validates every path it consumes and never runs a shell:

- `qemu` and `mkfs` must be absolute paths or bare names; no `.`/`..`
  components; image artifact paths must be absolute.
- The dispatcher writes job dirs with `0700`/`0600` and refuses symlinks at
  the leaf (`write_job_dir`); `RemoveJobDir` uses a no-follow helper
  (`remove_job_dir_if_real`; `std::fs::remove_dir_all` does not follow
  symlinks).
- `forgejo.url` must be `https://` unless loopback; `forgejo.org` is
  restricted to `[A-Za-z0-9._-]+`; `atticCache.repos` rejects leading `-`;
  URL/org consistency is asserted at eval and re-validated by the dispatcher.
- `atticd` only accepts the two literal `Host` headers
  (`127.0.0.1:<port>`, `10.0.2.2:<port>`).

### 4.4 Cross-module misconfiguration

The flake asserts the invariants that would otherwise fail silently:
`runtimeMaxSec` parses as a systemd duration (the attic token validity is
derived as `runtimeMaxSec` + 60 s), `atticServerUrl`/`cacheServerUrl` ports
matching the services, `nixMirror.port
== 4129` when the default runner image is used, `maxCacheSize` non-zero, and
`secrets.enable` consumer paths equal to the generated ones.

### 4.5 Secrets on the host

- `LoadCredential` feeds the units; tokens are not in environment files or
  world-readable files.
- `secrets.enable` generates missing secrets at first boot: 0400 root for the
  cache HMAC, 0440 root:fegies-ci-pool for the attic env file. Existing
  files are never overwritten; a symlink or directory fails the unit loud.
- The `atticd` RS256 key is group-readable by `fegies-ci-pool` because the
  slot unit's `atticd-atticadm` wrapper runs as that user. A host-level
  compromise of `fegies-ci-pool` can therefore mint tokens for **any** cache
  — rotate on any suspected host compromise.
- Full unit hardening is described in `PRODUCTION.md` §2 (both the dispatcher
  and the slot template carry the same hardened systemd `serviceConfig`
  family; `PrivateUsers`/`PrivateDevices`/syscall filters are deliberately
  not set because the slot needs `/dev/kvm` and launches QEMU).

### 4.6 Availability and resource exhaustion

- Per-repo `slots`, global `maxConcurrent`, `MemAvailable >= minFreeMiB`,
  the `fegies-ci-vms.slice` `MemoryMax` ceiling and per-unit `MemoryMax`
  bound concurrent jobs and memory.
- `RuntimeMaxSec` (default 2h30m) hard-caps a running job; the guest job
  timeout (default 2h) is shorter.
- A hung Forgejo cannot hold a slot: registration and dispatcher HTTP clients
  have bounded connect/request timeouts; the dispatcher's retry/backoff is
  bounded (`maxLaunchesPerHandle`, `Retry-After` cap).
- Failed starts are bounded (dispatcher `StartLimitBurst`/`Interval`,
  per-handle retry cap).
- The mirror cache is size-capped (`maxCacheSize`) and the attic cache can be
  retention-capped (`retentionPeriod`); attic storage is unbounded by default
  (accepted trade-off, `PLAN.md` §5).
- A job can use the VM's full CPU/memory for its lifetime; it cannot escape
  its cgroup or the VM.

## 5. Accepted residual risks

| Residual | Why accepted | Operator action |
| --- | --- | --- |
| Cache HMAC secret readable by every job (cross-repo cache forgery until rotation) | The in-VM cache proxy needs it; the shared secret is the design | Rotate on suspected compromise; reject PRs from untrusted forks if cross-repo cache integrity matters |
| attic push token readable by the job, valid up to ~60 s after `RuntimeMaxSec` | The job's nix must push outputs; pattern scope limits it to one repo's cache | Poisoned cache entries are repo-owned and expire; TTL bounds the window |
| Attic RS256 key readable by host `fegies-ci-pool` user | The slot unit's `atticd-atticadm` wrapper runs as that user | Treat host compromise as total; rotate the key |
| Kernel-free store (not a complete closure) | Kernel/initrd are excluded from the stage-2 squashfs by design | Never run `nix-store --verify` inside a job VM |
| No per-IP `limit_req` on the mirror | All guests share the slirp NAT source address; a per-IP bucket would throttle the whole fleet | Throttle a runaway guest job at its source |
| At `fegies.ci.secrets.enable`, the generated secrets are created by a root oneshot | Generation is generate-missing only; rotation stays manual | Follow `PRODUCTION.md` §5 to rotate |

Out-of-scope risks (platform-owned, not covered by this flake): Forgejo
itself, the automatic per-run `FORGEJO_TOKEN`/`GITHUB_TOKEN`, the host
kernel and KVM, disk encryption of the host, and anyone who already has
root on the host.

## 6. What is not a trust boundary

- The in-VM `nix.conf`, the push hook's PR check, the runner config render
  and the seed field validation are operational defaults and depth-of-defense,
  not isolation: a malicious job runs as root in the VM and can change them.
- The `nixos-kvm:host` label is not a security boundary; jobs dispatch on
  labels, and any org repo can request the label.
- The dispatcher's `forgejo.org`/`forgejo.url` checks are input validation
  against misconfiguration, not protection against a compromised Forgejo.
