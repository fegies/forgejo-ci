//! Shared types and pure helpers for the fegies-ci on-demand runner pool.
//!
//! Used by both binaries:
//! - `fegies-ci-run`: per-job launcher (replaces fegies-ci-register.sh + fegies-ci-boot.sh)
//! - `fegies-ci-dispatch`: dispatcher loop (slice 2)

use anyhow::{anyhow, bail, Context, Result};
use serde::{Deserialize, Serialize};
use std::path::{Component, Path, PathBuf};
use std::time::Duration;

pub mod dispatch;

pub const DEFAULT_ORG: &str = "fegies";
pub const DEFAULT_RUNNER_TOKEN_CRED: &str = "runner-token";
pub const DEFAULT_CACHE_SECRET_CRED: &str = "cache-secret";
pub const DEFAULT_CACHE_URL: &str = "http://10.0.2.2:4127/";
pub const DEFAULT_CPU_MODEL: &str = "host";
pub const DEFAULT_CPUS: u32 = 4;
pub const DEFAULT_MEMORY_MIB: u32 = 2048;
pub const DEFAULT_UPPER_DISK_SIZE: &str = "40G";
pub const DEFAULT_TMP_DISK_SIZE: &str = "16G";
pub const DEFAULT_REPO_DISK_SIZE: &str = "8G";
pub const DEFAULT_QEMU: &str = "qemu-system-x86_64";
pub const DEFAULT_MKFS: &str = "mkfs.ext4";
pub const DEFAULT_NIC: &str = "user,model=virtio-net-pci,net=10.0.2.0/24,host=10.0.2.2,dhcpstart=10.0.2.15";
pub const DEFAULT_ATTIC_VALIDITY: &str = "9h";
pub const DEFAULT_ATTIC_KEY_FILE: &str = "/var/lib/fegies-attic/cache-keys";
pub const DEFAULT_ATTIC_ADM: &str = "atticd-atticadm";
pub const DEFAULT_STATEDIR: &str = "/var/lib/fegies-ci-pool";

/// Per-job configuration written by the dispatcher to
/// `<job-dir>/job.json`.
///
/// `forgejo_url` is the host-view URL: the launcher uses it for the runner
/// registration API call. The seed written into the guest normally carries the
/// same URL (production serves one public URL to both sides). When the host and
/// guest views differ (the e2e harness: host `127.0.0.1:<port>`, guest slirp
/// alias `10.0.2.2:<port>`), `forgejo_guest_url` overrides the seed's
/// `forgejo_url`; unset/empty ⇒ `forgejo_url` is used for both.
#[derive(Debug, Clone, Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct JobConfig {
    /// Filled by the dispatcher from the instance; optional in the template.
    #[serde(default)]
    pub repo: String,
    /// Filled by the dispatcher from the instance; optional in the template.
    #[serde(default)]
    pub handle: String,
    #[serde(default)]
    pub runner_name: Option<String>,
    /// Host-view Forgejo URL (launcher registration API call). Required in
    /// the final `job.json`; the dispatcher validates the template carries it.
    #[serde(default)]
    pub forgejo_url: String,
    /// Optional guest-view Forgejo URL (seed's `forgejo_url`). Empty/absent ⇒
    /// same as `forgejo_url`.
    #[serde(default)]
    pub forgejo_guest_url: Option<String>,
    #[serde(default = "default_org")]
    pub org: String,
    #[serde(default = "Credentials::default")]
    pub credentials: Credentials,
    #[serde(default = "default_cache_url")]
    pub cache_url: String,
    pub image: ImageConfig,
    #[serde(default = "default_cpu_model")]
    pub cpu_model: String,
    #[serde(default = "default_cpus")]
    pub cpus: u32,
    #[serde(default = "default_memory")]
    pub memory: u32,
    #[serde(default = "default_upper_disk_size")]
    pub nix_upper_disk_size: String,
    #[serde(default = "default_tmp_disk_size")]
    pub tmp_disk_size: String,
    #[serde(default = "default_repo_disk_size")]
    pub repo_disk_size: String,
    #[serde(default = "default_qemu")]
    pub qemu: String,
    /// Host-side ext4 formatter run on the three fresh per-job disks before
    /// QEMU starts (the guest initrd no longer formats them). `None` / JSON
    /// `null` disables formatting (the disks are then left untouched).
    #[serde(default = "default_mkfs")]
    pub mkfs: Option<String>,
    #[serde(default)]
    pub attic: Option<AtticConfig>,
}

#[derive(Debug, Clone, Deserialize, Serialize)]
#[serde(rename_all = "camelCase", default)]
pub struct Credentials {
    /// LoadCredential *name* (not a path) of the org runner registration token.
    #[serde(default = "default_runner_token_cred")]
    pub runner_token: String,
    /// LoadCredential *name* of the cache HMAC secret.
    #[serde(default = "default_cache_secret_cred")]
    pub cache_secret: String,
}

impl Default for Credentials {
    fn default() -> Self {
        Credentials {
            runner_token: default_runner_token_cred(),
            cache_secret: default_cache_secret_cred(),
        }
    }
}

#[derive(Debug, Clone, Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct ImageConfig {
    pub squashfs: PathBuf,
    pub kernel: PathBuf,
    pub initrd: PathBuf,
    pub kernel_params: PathBuf,
}

/// Attic nix-cache config. Present ⇒ mint a per-job token; missing pieces
/// (token or cache public key) keep the seed attic-free (all-or-nothing).
#[derive(Debug, Clone, Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct AtticConfig {
    /// Base URL of the attic server as seen from the job VM.
    pub server_url: String,
    /// Attic cache name; default is the job's repo name.
    #[serde(default)]
    pub cache: Option<String>,
    #[serde(default = "default_attic_key_file")]
    pub key_file: PathBuf,
    #[serde(default = "default_attic_adm")]
    pub adm: String,
    #[serde(default = "default_attic_validity")]
    pub validity: String,
}

impl AtticConfig {
    pub fn cache_name(&self, repo: &str) -> String {
        match &self.cache {
            Some(c) if !c.is_empty() => c.clone(),
            _ => repo.to_string(),
        }
    }
    /// Seed's `nix_cache_url`: `{server_url without trailing slash}/{cache}`.
    pub fn nix_cache_url(&self, repo: &str) -> String {
        format!("{}/{}", self.server_url.trim_end_matches('/'), self.cache_name(repo))
    }
}

fn default_org() -> String { DEFAULT_ORG.to_string() }
fn default_cache_url() -> String { DEFAULT_CACHE_URL.to_string() }
fn default_cpu_model() -> String { DEFAULT_CPU_MODEL.to_string() }
fn default_cpus() -> u32 { DEFAULT_CPUS }
fn default_memory() -> u32 { DEFAULT_MEMORY_MIB }
fn default_upper_disk_size() -> String { DEFAULT_UPPER_DISK_SIZE.to_string() }
fn default_tmp_disk_size() -> String { DEFAULT_TMP_DISK_SIZE.to_string() }
fn default_repo_disk_size() -> String { DEFAULT_REPO_DISK_SIZE.to_string() }
fn default_qemu() -> String { DEFAULT_QEMU.to_string() }
fn default_mkfs() -> Option<String> { Some(DEFAULT_MKFS.to_string()) }
fn default_runner_token_cred() -> String { DEFAULT_RUNNER_TOKEN_CRED.to_string() }
fn default_cache_secret_cred() -> String { DEFAULT_CACHE_SECRET_CRED.to_string() }
fn default_attic_key_file() -> PathBuf { PathBuf::from(DEFAULT_ATTIC_KEY_FILE) }
fn default_attic_adm() -> String { DEFAULT_ATTIC_ADM.to_string() }
fn default_attic_validity() -> String { DEFAULT_ATTIC_VALIDITY.to_string() }

impl JobConfig {
    pub fn runner_name(&self) -> String {
        match &self.runner_name {
            Some(n) if !n.is_empty() => n.clone(),
            _ => format!("fegies-ci-{}-{}", self.repo, self.handle),
        }
    }
    /// URL written to the seed's `forgejo_url`: the guest-view override when
    /// set and non-empty, else the host-view `forgejo_url`.
    pub fn seed_forgejo_url(&self) -> String {
        match &self.forgejo_guest_url {
            Some(u) if !u.is_empty() => u.clone(),
            _ => self.forgejo_url.clone(),
        }
    }
}

/// Parsed instance name `<repo>.<handle>`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Instance {
    pub repo: String,
    pub handle: String,
}

impl Instance {
    pub fn parse(s: &str) -> Result<Self> {
        let (repo, handle) = s
            .split_once('.')
            .ok_or_else(|| anyhow!("invalid instance '{s}': expected <repo>.<handle>"))?;
        if repo.is_empty() || !repo.chars().all(is_repo_char) {
            bail!("invalid instance '{s}': repo '{repo}' must match ^[a-zA-Z0-9_-]+$");
        }
        if handle.is_empty() || !handle.chars().all(is_handle_char) {
            bail!("invalid instance '{s}': handle '{handle}' must match ^[0-9a-zA-Z_-]+$");
        }
        Ok(Instance { repo: repo.to_string(), handle: handle.to_string() })
    }
    pub fn to_string(&self) -> String {
        format!("{}.{}", self.repo, self.handle)
    }
}

fn is_repo_char(c: char) -> bool {
    c.is_ascii_alphanumeric() || c == '_' || c == '-'
}
fn is_handle_char(c: char) -> bool {
    c.is_ascii_alphanumeric() || c == '_' || c == '-'
}

/// Job directory: `$FEGIES_STATEDIR/jobs/<instance>`.
pub fn job_dir(statedir: &Path, instance: &str) -> PathBuf {
    statedir.join("jobs").join(instance)
}

/// Load and parse `job.json` from a job dir, then validate repo/handle
/// consistency against the instance name.
pub fn load_job(job_dir: &Path, instance: &Instance) -> Result<JobConfig> {
    let path = job_dir.join("job.json");
    let text = std::fs::read_to_string(&path)
        .with_context(|| format!("cannot read {}", path.display()))?;
    let cfg: JobConfig = serde_json::from_str(&text)
        .with_context(|| format!("cannot parse {}", path.display()))?;
    if cfg.repo != instance.repo {
        bail!("job.json repo '{}' does not match instance repo '{}'", cfg.repo, instance.repo);
    }
    if cfg.handle != instance.handle {
        bail!("job.json handle '{}' does not match instance handle '{}'", cfg.handle, instance.handle);
    }
    Ok(cfg)
}

fn validate_path_components(label: &str, p: &str) -> Result<()> {
    if p.is_empty() {
        bail!("job.json {label} path is empty");
    }
    if p.contains('\0') {
        bail!("job.json {label} path contains a NUL byte");
    }
    let path = Path::new(p);
    if path
        .components()
        .any(|c| matches!(c, Component::ParentDir | Component::CurDir))
    {
        bail!("job.json {label} path must not contain '.' or '..': '{p}'");
    }
    Ok(())
}

/// Executable paths from `job.json` (`qemu`, `mkfs`) are run directly via
/// `Command::new` (no shell). A bare command name (no `/`, e.g. the defaults
/// `qemu-system-x86_64` / `mkfs.ext4`) is a PATH lookup (the documented
/// contract of `format_disk`); anything with a path separator must be
/// absolute, so a tampered template cannot point the launcher at a relative
/// path (resolved against the launcher's cwd) or escape via `..`.
pub fn validate_exec_path(label: &str, p: &str) -> Result<()> {
    validate_path_components(label, p)?;
    if !Path::new(p).is_absolute() && p.contains('/') {
        bail!("job.json {label} path must be absolute: '{p}'");
    }
    Ok(())
}

/// Validate the job-configured executable and image artifact paths (shape
/// only; existence is checked by `validate_artifacts`).
pub fn validate_job_paths(cfg: &JobConfig) -> Result<()> {
    validate_exec_path("qemu", &cfg.qemu)?;
    if let Some(mkfs) = &cfg.mkfs {
        validate_exec_path("mkfs", mkfs)?;
    }
    for (label, p) in [
        ("image.squashfs", &cfg.image.squashfs),
        ("image.kernel", &cfg.image.kernel),
        ("image.initrd", &cfg.image.initrd),
        ("image.kernelParams", &cfg.image.kernel_params),
    ] {
        let s = p
            .to_str()
            .ok_or_else(|| anyhow!("job.json {label} path is not valid UTF-8"))?;
        validate_path_components(label, s)?;
        if !p.is_absolute() {
            bail!("job.json {label} path must be absolute: '{}'", p.display());
        }
    }
    Ok(())
}

/// Validate the job-configured paths and that the four image artifacts exist.
pub fn validate_artifacts(cfg: &JobConfig) -> Result<()> {
    validate_job_paths(cfg)?;
    for p in [
        &cfg.image.squashfs,
        &cfg.image.kernel,
        &cfg.image.initrd,
        &cfg.image.kernel_params,
    ] {
        if !p.exists() {
            bail!("image artifact missing: {}", p.display());
        }
    }
    Ok(())
}

/// Parse a disk size like `40G` / `16M` / `512K` / `1T` / `123` (bytes).
/// Binary 1024-based suffixes (G = GiB), like qemu-img does.
/// Zero, empty and non-digit numeric parts are rejected.
pub fn parse_size(s: &str) -> Result<u64> {
    let s = s.trim();
    if s.is_empty() {
        bail!("empty disk size");
    }
    let last = s.chars().last().unwrap();
    let (num, mult) = match last.to_ascii_uppercase() {
        'K' => (&s[..s.len() - 1], 1024u64),
        'M' => (&s[..s.len() - 1], 1024u64.pow(2)),
        'G' => (&s[..s.len() - 1], 1024u64.pow(3)),
        'T' => (&s[..s.len() - 1], 1024u64.pow(4)),
        _ => (s, 1u64),
    };
    let num = num.trim_start();
    if num.is_empty() || !num.chars().all(|c| c.is_ascii_digit()) {
        bail!("invalid disk size '{s}'");
    }
    let n: u64 = num
        .parse()
        .map_err(|_| anyhow!("invalid disk size '{s}'"))?;
    if n == 0 {
        bail!("disk size must be > 0: '{s}'");
    }
    n.checked_mul(mult).ok_or_else(|| anyhow!("disk size overflow '{s}'"))
}

/// A single seed JSON object written to `<job-dir>/seed.json` (0600).
///
/// Attic fields are all-or-nothing: either all four are present or none.
#[derive(Debug, Clone, Deserialize, Serialize)]
pub struct Seed {
    pub forgejo_url: String,
    pub uuid: String,
    pub token: String,
    pub cache_url: String,
    pub cache_secret: String,
    pub handle: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub nix_cache_url: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub nix_cache_token: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub nix_cache_name: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub nix_cache_public_key: Option<String>,
}

/// Attic seed fields, populated only when both token and public key exist.
#[derive(Debug, Clone)]
pub struct AtticSeed {
    pub url: String,
    pub token: String,
    pub name: String,
    pub public_key: String,
}

/// Build the seed. `attic` is `None` unless both token AND public key were
/// obtained (caller enforces all-or-nothing; this also verifies non-empty).
pub fn build_seed(
    cfg: &JobConfig,
    uuid: &str,
    token: &str,
    cache_secret: &str,
    attic: Option<AtticSeed>,
) -> Seed {
    let attic = attic.filter(|a| !a.token.is_empty() && !a.public_key.is_empty());
    Seed {
        forgejo_url: cfg.seed_forgejo_url(),
        uuid: uuid.to_string(),
        token: token.to_string(),
        cache_url: cfg.cache_url.clone(),
        cache_secret: cache_secret.to_string(),
        handle: cfg.handle.clone(),
        nix_cache_url: attic.as_ref().map(|a| a.url.clone()),
        nix_cache_token: attic.as_ref().map(|a| a.token.clone()),
        nix_cache_name: attic.as_ref().map(|a| a.name.clone()),
        nix_cache_public_key: attic.as_ref().map(|a| a.public_key.clone()),
    }
}

/// Parse the NDJSON cache-keys file: lines of `{cache, public_key}`; return
/// the public key for the first matching entry with a non-empty string key.
pub fn lookup_public_key(ndjson: &str, cache: &str) -> Option<String> {
    for line in ndjson.lines() {
        let line = line.trim();
        if line.is_empty() {
            continue;
        }
        let Ok(v) = serde_json::from_str::<serde_json::Value>(line) else { continue };
        if v.get("cache").and_then(|c| c.as_str()) == Some(cache) {
            if let Some(pk) = v.get("public_key").and_then(|p| p.as_str()) {
                if !pk.is_empty() {
                    return Some(pk.to_string());
                }
            }
        }
    }
    None
}

/// Registration response shape from Forgejo (`RegisterRunnerResponse`).
#[derive(Debug, Clone, Deserialize)]
pub struct RegisterResponse {
    pub id: serde_json::Value,
    pub uuid: String,
    pub token: String,
}

/// Build the QEMU argv for a job. `job_dir` holds seed.json, disks, sockets.
/// Raw sparse disks (no qcow2, no discard=unmap); the three per-job drives
/// use cache=unsafe: it drops host O_DSYNC/fsync per write, so guest fsyncs
/// don't hit host durability. A host crash during a job loses the job; the
/// job dir is removed; the disks are throwaway (no crash-safety requirement).
pub fn qemu_argv(cfg: &JobConfig, instance: &str, job_dir: &Path) -> Result<Vec<String>> {
    let append = std::fs::read_to_string(&cfg.image.kernel_params)
        .with_context(|| format!("cannot read kernel params {}", cfg.image.kernel_params.display()))?;
    // The shell script uses "$(cat …)" which strips trailing newlines. Also
    // strip trailing `\r` so a CRLF-terminated kernel-params file does not
    // hand the kernel a stray `\r` on the cmdline.
    let append = append.trim_end_matches(['\n', '\r']);

    let upper = job_dir.join("upper.raw");
    let tmp = job_dir.join("tmp.raw");
    let repo = job_dir.join("repo.raw");
    let seed = job_dir.join("seed.json");
    let ga_sock = job_dir.join("ga.sock");
    let mon_sock = job_dir.join("monitor.sock");

    let cmd: Vec<String> = vec![
        cfg.qemu.clone(),
        "-enable-kvm".into(),
        "-cpu".into(), cfg.cpu_model.clone(),
        "-smp".into(), cfg.cpus.to_string(),
        "-m".into(), cfg.memory.to_string(),
        "-name".into(), format!("fegies-ci-{instance}"),
        "-kernel".into(), cfg.image.kernel.display().to_string(),
        "-initrd".into(), cfg.image.initrd.display().to_string(),
        "-append".into(), append.to_string(),
        "-drive".into(), format!("file={},if=none,read-only=on,format=raw,id=sqfs-lower", cfg.image.squashfs.display()),
        "-device".into(), "virtio-blk-pci,drive=sqfs-lower,serial=fegies-store".into(),
        "-drive".into(), format!("file={},if=none,format=raw,cache=unsafe,id=disk-upper", upper.display()),
        "-device".into(), "virtio-blk-pci,drive=disk-upper,serial=fegies-upper".into(),
        "-drive".into(), format!("file={},if=none,format=raw,cache=unsafe,id=disk-tmp", tmp.display()),
        "-device".into(), "virtio-blk-pci,drive=disk-tmp,serial=fegies-tmp".into(),
        "-drive".into(), format!("file={},if=none,format=raw,cache=unsafe,id=disk-repo", repo.display()),
        "-device".into(), "virtio-blk-pci,drive=disk-repo,serial=fegies-repo".into(),
        // Explicit slirp network (guest static IP 10.0.2.15/24, gw + DNS
        // 10.0.2.2 / 10.0.2.3 in modules/vm-image.nix): the guest no longer
        // runs DHCP, so the slirp defaults are spelled out here as the single
        // source of truth for both sides.
        "-nic".into(), DEFAULT_NIC.into(),
        "-fw_cfg".into(), format!("name=opt/org.fegies/ci-seed,file={}", seed.display()),
        "-nographic".into(),
        "-device".into(), "virtio-serial-pci".into(),
        "-chardev".into(), format!("socket,id=fegies-ga,server=on,wait=off,path={}", ga_sock.display()),
        "-device".into(), "virtserialport,chardev=fegies-ga,name=org.qemu.guest_agent.0".into(),
        "-monitor".into(), format!("unix:{},server=on,wait=off", mon_sock.display()),
    ];
    // ga + monitor sockets are always included (job dirs are short paths).
    Ok(cmd)
}

/// Create/truncate a sparse raw file of `size` bytes (remove pre-existing first).
pub fn create_raw_disk(path: &Path, size: u64) -> Result<()> {
    if path.exists() {
        std::fs::remove_file(path).with_context(|| format!("cannot remove {}", path.display()))?;
    }
    let f = std::fs::File::create(path)
        .with_context(|| format!("cannot create {}", path.display()))?;
    f.set_len(size).with_context(|| format!("cannot set len on {}", path.display()))?;
    Ok(())
}

/// The mkfs.ext4 argument vector used for the three throwaway per-job ext4
/// disks (upper / tmp / repo). Disks are ephemeral, single-boot artifacts: no
/// journal, no reserved blocks (-m 0), no discard/trim to the sparse backing
/// file (nodiscard), lazy inode-table init, quiet, and force (-F, fresh zeroed
/// files carry no filesystem yet).
pub fn mkfs_ext4_args(device: &Path, label: &str) -> Vec<String> {
    [
        "-q",
        "-L",
        label,
        "-F",
        "-m",
        "0",
        "-O",
        "^has_journal",
        "-E",
        "lazy_itable_init=1,nodiscard",
    ]
    .into_iter()
    .map(String::from)
    .chain(std::iter::once(device.display().to_string()))
    .collect()
}

/// Format `device` as a fresh throwaway no-journal ext4 with filesystem
/// label `label`, by running `mkfs_bin` (path or PATH lookup; e.g.
/// "mkfs.ext4" or an absolute e2fsprogs store path). Synchronous: the
/// launcher does this for all three per-job disks BEFORE exec'ing QEMU, so
/// the guest initrd only has to mount them (the initrd mkfs cost — ~1 s of
/// the old boot — moves into launcher preparation on the host).
pub fn format_disk(mkfs_bin: &str, device: &Path, label: &str) -> Result<()> {
    let args = mkfs_ext4_args(device, label);
    let out = std::process::Command::new(mkfs_bin)
        .args(&args)
        .output()
        .with_context(|| format!("cannot run ext4 formatter '{mkfs_bin}' on {}", device.display()))?;
    if !out.status.success() {
        bail!(
            "ext4 formatter '{mkfs_bin}' failed on {} ({}): {}",
            device.display(),
            out.status,
            String::from_utf8_lossy(&out.stderr).trim()
        );
    }
    Ok(())
}

/// Write seed.json with mode 0600.
pub fn write_seed(job_dir: &Path, seed: &Seed) -> Result<()> {
    use std::io::Write;
    use std::os::unix::fs::OpenOptionsExt;
    let path = job_dir.join("seed.json");
    let json = serde_json::to_string(seed)?;
    let mut f = std::fs::OpenOptions::new()
        .write(true)
        .create(true)
        .truncate(true)
        .mode(0o600)
        .open(&path)
        .with_context(|| format!("cannot open {}", path.display()))?;
    f.write_all(json.as_bytes())?;
    f.flush()?;
    Ok(())
}

/// Read credential file `$credentials_dir/<name>`, trimmed of all whitespace
/// (token files may carry a trailing newline). Errors if missing/empty.
pub fn read_credential_trimmed(credentials_dir: &Path, name: &str) -> Result<String> {
    let path = credentials_dir.join(name);
    let raw = std::fs::read_to_string(&path)
        .with_context(|| format!("credential file {} is not readable", path.display()))?;
    let trimmed: String = raw.chars().filter(|c| !c.is_whitespace()).collect();
    if trimmed.is_empty() {
        bail!("credential in {} is empty after whitespace trimming", path.display());
    }
    Ok(trimmed)
}

/// Read credential file raw, byte-for-byte (no trimming). Rejects content
/// that is empty or whitespace-only so an empty file (e.g. a truncated
/// cache-secret) never silently propagates an empty credential. Non-empty
/// values are returned verbatim (trailing newlines included).
pub fn read_credential_raw(credentials_dir: &Path, name: &str) -> Result<String> {
    let path = credentials_dir.join(name);
    let raw = std::fs::read_to_string(&path)
        .with_context(|| format!("credential file {} is not readable", path.display()))?;
    if raw.trim().is_empty() {
        bail!("credential in {} is empty after whitespace trimming", path.display());
    }
    Ok(raw)
}

/// Whole-request timeout for the launcher's HTTP client: a hung TCP/TLS
/// handshake to Forgejo must not block registration (and with it the slot)
/// until the unit's RuntimeMaxSec. Matches the dispatcher's client timeout.
pub const HTTP_TIMEOUT: Duration = Duration::from_secs(20);
/// TCP connect timeout for the launcher's HTTP client.
pub const HTTP_CONNECT_TIMEOUT: Duration = Duration::from_secs(10);
/// Total attempts for `register_runner` (1 + 2 retries) on transient failures.
pub const REGISTER_MAX_ATTEMPTS: u32 = 3;
/// Base backoff between registration attempts (doubled per retry: 1s, 2s).
pub const REGISTER_RETRY_BACKOFF: Duration = Duration::from_secs(1);

/// Build the launcher's HTTP client with bounded connect and request
/// timeouts (see `HTTP_CONNECT_TIMEOUT` / `HTTP_TIMEOUT`).
pub fn build_http_client() -> Result<reqwest::Client> {
    reqwest::Client::builder()
        .connect_timeout(HTTP_CONNECT_TIMEOUT)
        .timeout(HTTP_TIMEOUT)
        .build()
        .context("cannot build HTTP client")
}

/// One registration attempt. `Ok` ⇒ parsed response; `Err(Retryable)` ⇒
/// transport error (connect/timeout) or 5xx; `Err(Fatal)` ⇒ anything else.
async fn register_runner_once(
    http: &reqwest::Client,
    cfg: &JobConfig,
    org_token: &str,
) -> std::result::Result<RegisterResponse, (bool, anyhow::Error)> {
    let url = format!(
        "{}/api/v1/orgs/{}/actions/runners",
        cfg.forgejo_url.trim_end_matches('/'),
        cfg.org
    );
    let body = serde_json::json!({
        "name": cfg.runner_name(),
        "description": "fegies-ci per-job VM (ephemeral)",
        "ephemeral": true,
    });
    let body = serde_json::to_string(&body).map_err(|e| (false, anyhow!("runner registration failed: cannot serialize body: {e}")))?;
    let resp = http
        .post(&url)
        .header("Authorization", format!("token {org_token}"))
        .header("Content-Type", "application/json")
        .header("Accept", "application/json")
        .body(body)
        .send()
        .await
        .map_err(|e| (true, anyhow!("runner registration failed: could not reach {}: {e}", cfg.forgejo_url)))?;
    let status = resp.status();
    let text = resp.text().await.unwrap_or_default();
    if !status.is_success() {
        let retry = status.is_server_error();
        return Err((
            retry,
            anyhow!("runner registration failed (HTTP {}): {}", status.as_u16(), if text.is_empty() { "(empty body)".to_string() } else { text }),
        ));
    }
    let body_display = if text.is_empty() { "(empty body)".to_string() } else { text.clone() };
    let v: serde_json::Value = serde_json::from_str(&text)
        .map_err(|_| (false, anyhow!("runner registration failed (HTTP {}): response not JSON: {}", status.as_u16(), body_display)))?;
    let uuid = v.get("uuid").and_then(|x| x.as_str()).filter(|s| !s.is_empty())
        .ok_or_else(|| (false, anyhow!("runner registration failed (HTTP {}): response .uuid missing or empty: {}", status.as_u16(), body_display)))?
        .to_string();
    let token = v.get("token").and_then(|x| x.as_str()).filter(|s| !s.is_empty())
        .ok_or_else(|| (false, anyhow!("runner registration failed (HTTP {}): response .token missing or empty: {}", status.as_u16(), body_display)))?
        .to_string();
    let id = v.get("id").filter(|x| x.is_number())
        .ok_or_else(|| (false, anyhow!("runner registration failed (HTTP {}): response .id missing or not a number: {}", status.as_u16(), body_display)))?
        .clone();
    Ok(RegisterResponse { id, uuid, token })
}

/// Register an ephemeral ORG-scoped runner:
/// POST {forgejo_url}/api/v1/orgs/{org}/actions/runners
/// body {"name", "description": "fegies-ci per-job VM (ephemeral)", "ephemeral": true}
/// Accepts any 2xx and parses {id, uuid, token}.
/// Retries up to `REGISTER_MAX_ATTEMPTS - 1` times with exponential backoff
/// on transient failures (connect/timeout errors and 5xx responses) so a
/// blip does not burn one of the dispatcher's per-handle launches.
pub async fn register_runner(
    http: &reqwest::Client,
    cfg: &JobConfig,
    org_token: &str,
) -> Result<RegisterResponse> {
    register_runner_with_backoff(http, cfg, org_token, REGISTER_MAX_ATTEMPTS, REGISTER_RETRY_BACKOFF).await
}

/// `register_runner` with explicit attempt count and base backoff (tests use
/// tiny values to exercise the retry path without sleeping for seconds).
pub async fn register_runner_with_backoff(
    http: &reqwest::Client,
    cfg: &JobConfig,
    org_token: &str,
    max_attempts: u32,
    base_backoff: Duration,
) -> Result<RegisterResponse> {
    let mut attempt = 1u32;
    loop {
        match register_runner_once(http, cfg, org_token).await {
            Ok(reg) => return Ok(reg),
            Err((retryable, err)) => {
                if !retryable || attempt >= max_attempts.max(1) {
                    if attempt > 1 {
                        return Err(anyhow!("{err} (after {attempt} attempts)"));
                    }
                    return Err(err);
                }
                let delay = base_backoff.saturating_mul(1u32 << (attempt - 1).min(4));
                eprintln!(
                    "fegies-ci: run: warning: registration attempt {attempt}/{max_attempts} failed ({err}); retrying in {}ms",
                    delay.as_millis()
                );
                tokio::time::sleep(delay).await;
                attempt += 1;
            }
        }
    }
}

/// Mint an attic token via the adm binary. Returns the trimmed token.
/// Runs `make-token --sub <sub> --validity <validity> --pull <cache> --push <cache>`.
/// First runs with `--dump-claims` to stderr (non-fatal), never logging the token.
pub async fn mint_attic_token(
    adm: &str,
    sub: &str,
    validity: &str,
    cache: &str,
) -> Result<String> {
    let flags = ["make-token", "--sub", sub, "--validity", validity, "--pull", cache, "--push", cache];
    let dump = tokio::process::Command::new(adm)
        .args(flags)
        .arg("--dump-claims")
        .stderr(std::process::Stdio::inherit())
        .stdout(std::process::Stdio::null())
        .status()
        .await;
    match dump {
        Ok(st) if st.success() => {}
        Ok(_) => eprintln!(
            "fegies-ci: run: warning: atticd-atticadm --dump-claims failed (claims not logged; continuing)"
        ),
        Err(e) => bail!("attic token minter '{adm}' is not executable or on PATH: {e}"),
    }
    let out = tokio::process::Command::new(adm)
        .args(flags)
        .output()
        .await
        .map_err(|e| anyhow!("attic token minter '{adm}' is not executable or on PATH: {e}"))?;
    if !out.status.success() {
        bail!("attic token minting failed: '{adm} make-token' exited {}", out.status);
    }
    let token = String::from_utf8_lossy(&out.stdout).trim().to_string();
    if token.is_empty() {
        bail!("attic token minting failed: empty token");
    }
    Ok(token)
}
