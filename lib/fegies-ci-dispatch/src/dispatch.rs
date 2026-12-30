//! Dispatcher configuration, Forgejo API parsing, and pure per-tick decision
//! logic. Everything here is side-effect free (aside from filesystem reads /
//! job-dir writes in the small helpers), so the decision table is testable
//! without systemd or Forgejo.

use crate::*;
use anyhow::{bail, Context, Result};
use serde::{Deserialize, Serialize};
use std::collections::{HashMap, HashSet};
use std::path::{Path, PathBuf};

pub const DEFAULT_DISPATCH_TOKEN_CRED: &str = "fegies-ci-dispatch-token";
pub const DEFAULT_POLL_INTERVAL_SECS: u64 = 10;
pub const DEFAULT_CLAIM_TIMEOUT_SECS: u64 = 60;
pub const DEFAULT_DISK_GRACE_SECS: u64 = 120;
pub const DEFAULT_MIN_FREE_MIB: u64 = 1024;
pub const DEFAULT_MAX_LAUNCHES_PER_HANDLE: u32 = 3;
pub const DEFAULT_REPO_MAP_INTERVAL_TICKS: u32 = 10;
pub const DEFAULT_ORPHAN_SWEEP_INTERVAL_SECS: u64 = 30;
pub const RUNNER_NAME_PREFIX: &str = "fegies-ci-";
/// A runner that is not positively identified as an orphan (e.g. no owning
/// job dir yet) is only deleted once it has been seen in this many sweeps.
pub const ORPHAN_MIN_SEEN_SWEEPS: u32 = 2;

// ---------------------------------------------------------------------------
// Config
// ---------------------------------------------------------------------------

#[derive(Debug, Clone, Deserialize, Serialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct RepoSlot {
    pub name: String,
    pub slots: u32,
}

#[derive(Debug, Clone, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct DispatchConfigFile {
    pub forgejo_url: String,
    #[serde(default = "default_org")]
    pub org: String,
    #[serde(default)]
    pub labels: Vec<String>,
    #[serde(default)]
    pub repos: Vec<RepoSlot>,
    #[serde(default = "default_dispatch_token_cred")]
    pub dispatch_token_credential: String,
    #[serde(default = "default_poll_interval")]
    pub poll_interval_secs: u64,
    #[serde(default = "default_claim_timeout")]
    pub claim_timeout_secs: u64,
    #[serde(default = "default_disk_grace")]
    pub disk_grace_secs: u64,
    #[serde(default = "default_min_free_mib", alias = "minFreeMiB")]
    pub min_free_mib: u64,
    #[serde(default)]
    pub max_concurrent: Option<u32>,
    #[serde(default = "default_max_launches")]
    pub max_launches_per_handle: u32,
    #[serde(default = "default_statedir")]
    pub statedir: PathBuf,
    pub job_template: JobConfig,
    #[serde(default)]
    pub dry_run: bool,
}

fn default_org() -> String {
    DEFAULT_ORG.to_string()
}
fn default_dispatch_token_cred() -> String {
    DEFAULT_DISPATCH_TOKEN_CRED.to_string()
}
fn default_poll_interval() -> u64 {
    DEFAULT_POLL_INTERVAL_SECS
}
fn default_claim_timeout() -> u64 {
    DEFAULT_CLAIM_TIMEOUT_SECS
}
fn default_disk_grace() -> u64 {
    DEFAULT_DISK_GRACE_SECS
}
fn default_min_free_mib() -> u64 {
    DEFAULT_MIN_FREE_MIB
}
fn default_max_launches() -> u32 {
    DEFAULT_MAX_LAUNCHES_PER_HANDLE
}
fn default_statedir() -> PathBuf {
    PathBuf::from(DEFAULT_STATEDIR)
}

/// Normalized, validated dispatch settings.
#[derive(Debug, Clone)]
pub struct DispatchConfig {
    pub forgejo_url: String,
    pub org: String,
    /// Bare labels (any `:backend` suffix stripped), deduplicated, order kept.
    pub labels: Vec<String>,
    pub repos: Vec<RepoSlot>,
    pub dispatch_token_credential: String,
    pub poll_interval_secs: u64,
    pub claim_timeout_secs: u64,
    pub disk_grace_secs: u64,
    pub min_free_mib: u64,
    pub max_concurrent: u32,
    pub max_launches_per_handle: u32,
    pub statedir: PathBuf,
    pub job_template: JobConfig,
    pub dry_run: bool,
}

/// Strip a `:backend` suffix (e.g. `nixos-kvm:host` → `nixos-kvm`).
pub fn bare_label(label: &str) -> &str {
    match label.split_once(':') {
        Some((bare, _)) => bare,
        None => label,
    }
}

fn normalize_labels(raw: &[String]) -> Result<Vec<String>> {
    let mut out: Vec<String> = Vec::new();
    for l in raw {
        let bare = bare_label(l.trim()).trim();
        if bare.is_empty() {
            bail!("configured label '{l}' is empty after stripping the backend suffix");
        }
        if !out.iter().any(|x| x == bare) {
            out.push(bare.to_string());
        }
    }
    Ok(out)
}

/// Lowercased scheme of a `scheme://…` URL, or `None` when there is no
/// scheme. `forgejo_url` is interpolated into API URLs (`{url}/api/v1/…`),
/// so it must be a plain `https://` (or loopback `http://`) base URL.
fn url_scheme(url: &str) -> Option<String> {
    let (scheme, rest) = url.split_once("://")?;
    let valid = !scheme.is_empty()
        && scheme.chars().next().map(|c| c.is_ascii_alphabetic()).unwrap_or(false)
        && scheme
            .chars()
            .all(|c| c.is_ascii_alphanumeric() || c == '+' || c == '.' || c == '-');
    if valid && !rest.is_empty() {
        Some(scheme.to_ascii_lowercase())
    } else {
        None
    }
}

/// Host part of a `scheme://host[:port][/…]` URL, lowercased (includes the
/// brackets of an IPv6 literal like `[::1]`); empty for a malformed URL.
fn url_host(url: &str) -> String {
    let after = match url.split_once("://") {
        Some((_, rest)) => rest,
        None => return String::new(),
    };
    let authority = after.split(['/', '?', '#']).next().unwrap_or("");
    let host = if authority.starts_with('[') {
        match authority.find(']') {
            Some(i) => &authority[..=i],
            None => authority,
        }
    } else {
        authority.split(':').next().unwrap_or("")
    };
    host.to_ascii_lowercase()
}

fn is_loopback_host(host: &str) -> bool {
    host == "127.0.0.1" || host == "localhost" || host == "[::1]"
}

/// Plain `http://` is only tolerated for a loopback Forgejo URL: the org
/// runner token and read-only dispatch token travel on every request, so
/// anything else would put them on the wire in clear text. Same rule as
/// `modules/pool.nix` (assertion) and `modules/nix-mirror.nix`.
fn validate_forgejo_url(url: &str) -> Result<()> {
    let trimmed = url.trim();
    if trimmed.is_empty() {
        bail!("forgejoUrl must not be empty");
    }
    let scheme = url_scheme(trimmed).ok_or_else(|| {
        anyhow::anyhow!("forgejoUrl must be an http(s):// URL, got '{trimmed}'")
    })?;
    let host = url_host(trimmed);
    if host.is_empty() {
        bail!("forgejoUrl must include a host, got '{trimmed}'");
    }
    match scheme.as_str() {
        "https" => Ok(()),
        "http" if is_loopback_host(&host) => Ok(()),
        "http" => bail!(
            "forgejoUrl must use https:// (plain http:// is only allowed for a loopback Forgejo: 127.0.0.1, localhost or [::1]), got '{trimmed}'"
        ),
        other => bail!("forgejoUrl must be an http(s):// URL, got scheme '{other}' in '{trimmed}'"),
    }
}

/// Org names are interpolated verbatim into `/api/v1/orgs/{org}/…` URLs:
/// restrict them to `[A-Za-z0-9._-]+` (same charset as the NixOS assertion
/// in `modules/pool.nix`) so a name with spaces/quotes/slashes cannot build
/// malformed API URLs.
fn is_valid_org(org: &str) -> bool {
    !org.is_empty()
        && org
            .chars()
            .all(|c| c.is_ascii_alphanumeric() || c == '.' || c == '_' || c == '-')
}

impl DispatchConfigFile {
    pub fn validate(self) -> Result<DispatchConfig> {
        validate_forgejo_url(&self.forgejo_url)?;
        let org = self.org.trim().to_string();
        if org.is_empty() {
            bail!("org must not be empty");
        }
        if !is_valid_org(&org) {
            bail!("org '{org}' must match ^[A-Za-z0-9._-]+$ (org is interpolated into API URLs)");
        }
        if self.org != org {
            bail!("org '{}' must not carry surrounding whitespace", self.org);
        }
        let labels = normalize_labels(&self.labels)?;
        if !self.job_template.org.is_empty() && self.job_template.org != org {
            bail!(
                "jobTemplate.org '{}' does not match org '{}'",
                self.job_template.org,
                org
            );
        }
        if self.job_template.forgejo_url.is_empty() {
            bail!("jobTemplate.forgejoUrl must be set (the guest-facing Forgejo URL)");
        }
        // The guest-facing URL is not held to the https-unless-loopback rule:
        // the in-VM runner reaches it through slirp (plain http://10.0.2.2
        // in the e2e harness), and the host-side tokens never go there.
        if url_scheme(self.job_template.forgejo_url.trim()).is_none() {
            bail!(
                "jobTemplate.forgejoUrl must be an http(s):// URL, got '{}'",
                self.job_template.forgejo_url
            );
        }
        if self.job_template.image.squashfs.as_os_str().is_empty() {
            bail!("jobTemplate.image is required");
        }
        if self.repos.is_empty() {
            bail!("repos must list at least one {{name, slots}} entry");
        }
        let mut seen: HashSet<&str> = HashSet::new();
        for r in &self.repos {
            if r.name.is_empty() || !r.name.chars().all(is_repo_char) {
                bail!("invalid repo name '{}': must match ^[a-zA-Z0-9_-]+$", r.name);
            }
            if r.slots == 0 {
                bail!("repo '{}' must have slots >= 1", r.name);
            }
            if !seen.insert(r.name.as_str()) {
                bail!("duplicate repo '{}' in repos", r.name);
            }
        }
        if self.poll_interval_secs == 0 {
            bail!("pollIntervalSecs must be >= 1");
        }
        if self.min_free_mib == 0 {
            bail!("minFreeMiB must be >= 1 (0 would disable the meminfo-unavailable admission block)");
        }
        // A normal launch's job dir is created before StartUnit; the orphan
        // runner sweep treats a job dir older than diskGraceSecs with no owned
        // unit as positively dead. If diskGraceSecs were <= claimTimeoutSecs,
        // a runner that is still registering/booting (unit live, claim wait
        // not yet timed out) could look like a dead-dir orphan and be deleted
        // mid-claim. Keep the orphan disk grace strictly longer than the claim
        // timeout.
        if self.disk_grace_secs <= self.claim_timeout_secs {
            bail!(
                "diskGraceSecs ({}) must be greater than claimTimeoutSecs ({})",
                self.disk_grace_secs,
                self.claim_timeout_secs
            );
        }
        let total_slots: u32 = self.repos.iter().map(|r| r.slots).sum();
        let max_concurrent = match self.max_concurrent {
            Some(0) => bail!("maxConcurrent must be >= 1 when set"),
            Some(m) => m,
            None => total_slots,
        };
        if self.dispatch_token_credential.trim().is_empty() {
            bail!("dispatchTokenCredential must not be empty");
        }
        Ok(DispatchConfig {
            forgejo_url: self.forgejo_url.trim_end_matches('/').to_string(),
            org,
            labels,
            repos: self.repos,
            dispatch_token_credential: self.dispatch_token_credential,
            poll_interval_secs: self.poll_interval_secs,
            claim_timeout_secs: self.claim_timeout_secs,
            disk_grace_secs: self.disk_grace_secs,
            min_free_mib: self.min_free_mib,
            max_concurrent,
            max_launches_per_handle: self.max_launches_per_handle,
            statedir: self.statedir,
            job_template: self.job_template,
            dry_run: self.dry_run,
        })
    }
}

pub fn load_dispatch_config(path: &Path) -> Result<DispatchConfig> {
    let text = std::fs::read_to_string(path)
        .with_context(|| format!("cannot read dispatch config {}", path.display()))?;
    let file: DispatchConfigFile = serde_json::from_str(&text)
        .with_context(|| format!("cannot parse dispatch config {}", path.display()))?;
    file.validate()
        .with_context(|| format!("invalid dispatch config {}", path.display()))
}

/// Render the per-job `job.json`: template + repo/handle/runnerName/org/
/// forgejoUrl filled from the instance and dispatch config.
pub fn render_job_config(cfg: &DispatchConfig, instance: &Instance) -> JobConfig {
    let mut job = cfg.job_template.clone();
    job.repo = instance.repo.clone();
    job.handle = instance.handle.clone();
    job.runner_name = Some(format!(
        "{RUNNER_NAME_PREFIX}{}-{}",
        instance.repo, instance.handle
    ));
    job.org = cfg.org.clone();
    job.forgejo_url = cfg.job_template.forgejo_url.clone();
    job
}

// ---------------------------------------------------------------------------
// Forgejo API rows
// ---------------------------------------------------------------------------

/// One row from `GET /api/v1/orgs/{org}/actions/runners/jobs`.
#[derive(Debug, Clone, Deserialize, Default)]
pub struct JobRow {
    #[serde(default)]
    pub id: i64,
    #[serde(default)]
    pub attempt: i64,
    #[serde(default)]
    pub handle: String,
    #[serde(default)]
    pub repo_id: i64,
    #[serde(default)]
    pub runs_on: Option<Vec<String>>,
    #[serde(default)]
    pub status: String,
    #[serde(default)]
    pub task_id: i64,
}

/// Forgejo v15 returns a bare array or `null`; accept `{jobs: [...]}` too.
pub fn parse_jobs_response(body: &str) -> Result<Vec<JobRow>> {
    let trimmed = body.trim();
    if trimmed.is_empty() || trimmed == "null" {
        return Ok(Vec::new());
    }
    let v: serde_json::Value =
        serde_json::from_str(trimmed).context("jobs response is not valid JSON")?;
    let arr = match v {
        serde_json::Value::Null => return Ok(Vec::new()),
        serde_json::Value::Array(a) => a,
        serde_json::Value::Object(o) => match o.get("jobs") {
            Some(serde_json::Value::Array(a)) => a.clone(),
            Some(serde_json::Value::Null) => return Ok(Vec::new()),
            _ => bail!("jobs response object has no 'jobs' array"),
        },
        _ => bail!("jobs response has unexpected JSON shape"),
    };
    let mut out = Vec::with_capacity(arr.len());
    for item in arr {
        out.push(serde_json::from_value::<JobRow>(item).context("unexpected job row shape")?);
    }
    Ok(out)
}

/// Job's `runs_on` is compatible with the configured labels when every
/// requested label (with any `:backend` suffix stripped) is configured.
/// Both sides are compared as bare labels, tolerating a `:backend` suffix on
/// either side. An empty (or missing) `runs_on` is the empty set, which is a
/// subset of any label set → matches.
pub fn labels_match(runs_on: &[String], configured: &[String]) -> bool {
    runs_on
        .iter()
        .all(|l| configured.iter().any(|c| bare_label(c.trim()) == bare_label(l.trim())))
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Candidate {
    pub id: i64,
    pub attempt: i64,
    pub handle: String,
    pub repo_id: i64,
    pub repo: String,
    pub task_id: i64,
}

/// Split rows into launch candidates (status "waiting", labels compatible,
/// non-empty handle, known repo) and the handles of running (status
/// "running") jobs. Any other status (cancelled, completed, blocked, ...) is
/// not active: it is neither a candidate nor "running" (a unit for it is
/// treated as vanished).
pub fn classify_jobs(
    rows: &[JobRow],
    configured_labels: &[String],
    repo_map: &HashMap<i64, String>,
) -> (Vec<Candidate>, HashSet<String>) {
    let mut candidates = Vec::new();
    let mut running = HashSet::new();
    for row in rows {
        if row.status == "running" {
            if !row.handle.is_empty() {
                running.insert(row.handle.clone());
            }
            continue;
        }
        if row.status != "waiting" {
            continue;
        }
        if row.handle.is_empty() {
            continue;
        }
        let runs_on = row.runs_on.clone().unwrap_or_default();
        if !labels_match(&runs_on, configured_labels) {
            continue;
        }
        let Some(repo) = repo_map.get(&row.repo_id) else {
            continue;
        };
        candidates.push(Candidate {
            id: row.id,
            attempt: row.attempt,
            handle: row.handle.clone(),
            repo_id: row.repo_id,
            repo: repo.clone(),
            task_id: row.task_id,
        });
    }
    (candidates, running)
}

/// Repo ids referenced by waiting jobs unknown to the repo map.
pub fn unknown_repo_ids(rows: &[JobRow], repo_map: &HashMap<i64, String>) -> Vec<i64> {
    let mut out = Vec::new();
    for row in rows {
        if row.status == "waiting"
            && !row.handle.is_empty()
            && !repo_map.contains_key(&row.repo_id)
            && !out.contains(&row.repo_id)
        {
            out.push(row.repo_id);
        }
    }
    out
}

/// Parse one page of `GET /api/v1/orgs/{org}/repos`. Accepts a bare array
/// (Forgejo v15) or `{entries|data: [...]}`.
pub fn parse_repos_page(body: &str) -> Result<Vec<(i64, String)>> {
    let trimmed = body.trim();
    if trimmed.is_empty() || trimmed == "null" {
        return Ok(Vec::new());
    }
    let v: serde_json::Value =
        serde_json::from_str(trimmed).context("repos response is not valid JSON")?;
    let arr = match v {
        serde_json::Value::Null => Vec::new(),
        serde_json::Value::Array(a) => a,
        serde_json::Value::Object(o) => match o.get("entries").or_else(|| o.get("data")) {
            Some(serde_json::Value::Array(a)) => a.clone(),
            Some(serde_json::Value::Null) => Vec::new(),
            _ => bail!("repos response has unexpected JSON shape"),
        },
        _ => bail!("repos response has unexpected JSON shape"),
    };
    let mut out = Vec::with_capacity(arr.len());
    for item in arr {
        let id = match item.get("id") {
            Some(serde_json::Value::Number(n)) => n.as_i64(),
            _ => None,
        };
        let name = item.get("name").and_then(|n| n.as_str());
        if let (Some(id), Some(name)) = (id, name) {
            if !name.is_empty() {
                out.push((id, name.to_string()));
            }
        }
    }
    Ok(out)
}

/// One runner from `GET /api/v1/orgs/{org}/actions/runners`.
#[derive(Debug, Clone, Deserialize, PartialEq, Eq)]
pub struct RunnerRow {
    #[serde(default)]
    pub id: Option<serde_json::Value>,
    #[serde(default)]
    pub name: String,
    #[serde(default)]
    pub ephemeral: bool,
}

impl RunnerRow {
    pub fn id_string(&self) -> Option<String> {
        match &self.id {
            Some(serde_json::Value::Number(n)) => Some(n.to_string()),
            Some(serde_json::Value::String(s)) if !s.is_empty() => Some(s.clone()),
            _ => None,
        }
    }
}

/// Accepts a bare array or `{entries|data|runners: [...]}`.
pub fn parse_runners_response(body: &str) -> Result<Vec<RunnerRow>> {
    let trimmed = body.trim();
    if trimmed.is_empty() || trimmed == "null" {
        return Ok(Vec::new());
    }
    let v: serde_json::Value =
        serde_json::from_str(trimmed).context("runners response is not valid JSON")?;
    let arr = match v {
        serde_json::Value::Null => return Ok(Vec::new()),
        serde_json::Value::Array(a) => a,
        serde_json::Value::Object(o) => match o
            .get("entries")
            .or_else(|| o.get("data"))
            .or_else(|| o.get("runners"))
        {
            Some(serde_json::Value::Array(a)) => a.clone(),
            _ => bail!("runners response object has no entries array"),
        },
        _ => bail!("runners response has unexpected JSON shape"),
    };
    let mut out = Vec::with_capacity(arr.len());
    for item in arr {
        out.push(serde_json::from_value::<RunnerRow>(item).context("unexpected runner row shape")?);
    }
    Ok(out)
}

// ---------------------------------------------------------------------------
// State inputs
// ---------------------------------------------------------------------------

/// Systemd unit state, from D-Bus
/// `org.freedesktop.systemd1.Manager.ListUnits` (+ the unit's
/// `ActiveEnterTimestampMonotonic` property).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct UnitInfo {
    pub instance: String,
    pub repo: String,
    pub handle: String,
    /// `active`, `activating`, `deactivating`, `failed`, `inactive`, ...
    pub active_state: String,
    /// `ActiveEnterTimestampMonotonic` (microseconds of uptime), if any.
    pub start_mono_us: Option<u64>,
}

impl UnitInfo {
    /// Currently occupying a slot (a VM might be running).
    pub fn is_live(&self) -> bool {
        matches!(
            self.active_state.as_str(),
            "active" | "activating" | "deactivating" | "reloading"
        )
    }

    /// Whether a listed unit still owns (protects) its runner and job dir.
    /// Only live states do; `failed` / `inactive` units are terminal: they
    /// hold no slot and their job is gone, so they must NOT protect their
    /// runner/job dir forever (orphans would never be swept after real
    /// launches fail). `not-found` rows are not represented as `UnitInfo`s
    /// (see `pool_units_from_rows`), and a transient `not-found`/`activating`
    /// row maps to `activating` — live, so ownership holds for that tick.
    pub fn owns_instance(&self) -> bool {
        self.is_live()
    }
}

/// Unit-name prefix of a per-job pool instance (`fegies-ci-pool@<instance>.service`).
pub const POOL_UNIT_PREFIX: &str = "fegies-ci-pool@";

/// One row of `org.freedesktop.systemd1.Manager.ListUnits()`:
/// `(name, description, load_state, active_state, sub_state, following,
///   unit_path, job_id, job_type, job_path)`.
/// The caller decodes the D-Bus struct into this type and drops the fields
/// that are not needed for pool reconciliation.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct UnitRow {
    /// Unit name, e.g. `fegies-ci-pool@alpha.h-1.service`.
    pub name: String,
    /// `loaded`, `not-found`, `error`, ...
    pub load_state: String,
    /// `active`, `activating`, `deactivating`, `failed`, `inactive`, ...
    pub active_state: String,
    /// D-Bus object path of the unit (`/org/freedesktop/systemd1/unit/...`).
    pub unit_path: String,
}

/// Convert `Manager.ListUnits()` rows into pool `UnitInfo`s, attaching
/// `ActiveEnterTimestampMonotonic` (monotonic microseconds, 0 → unknown) from
/// `timestamps` keyed by unit object path.
///
/// Rows are filtered to `fegies-ci-pool@<instance>.service` with a load state
/// of `loaded`/`not-found` whose instance parses as `<repo>.<handle>`; other
/// units (including malformed pool instance names) are ignored. `not-found`
/// rows have no timestamp entry (`start_mono_us == None`) → the planner's
/// `first_seen` fallback clock applies.
pub fn pool_units_from_rows(
    rows: &[UnitRow],
    timestamps: &HashMap<String, u64>,
) -> Vec<UnitInfo> {
    rows.iter()
        .filter_map(|row| {
            if row.load_state != "loaded" && row.load_state != "not-found" {
                return None;
            }
            let instance = row
                .name
                .strip_prefix(POOL_UNIT_PREFIX)?
                .strip_suffix(".service")?;
            let inst = Instance::parse(instance).ok()?;
            let start_mono_us = timestamps
                .get(&row.unit_path)
                .copied()
                .filter(|&us| us != 0);
            Some(UnitInfo {
                instance: instance.to_string(),
                repo: inst.repo,
                handle: inst.handle,
                active_state: row.active_state.clone(),
                start_mono_us,
            })
        })
        .collect()
}

/// Read `MemAvailable` from `/proc/meminfo`-shaped text, in MiB.
pub fn parse_mem_available_mib(meminfo: &str) -> Option<u64> {
    for line in meminfo.lines() {
        if let Some(rest) = line.strip_prefix("MemAvailable:") {
            let kb: u64 = rest.split_whitespace().next()?.parse().ok()?;
            return Some(kb / 1024);
        }
    }
    None
}

/// Host probes with `MemAvailable` unknown (None): admission must be blocked
/// (never launch blind) while maintenance sweeps keep running. A missing
/// `MemAvailable` is treated as 0 MiB, which fails any `min_free_mib >= 1`
/// gate; config validation guarantees `min_free_mib >= 1`.
pub fn meminfo_available(mem: Option<u64>) -> u64 {
    mem.unwrap_or(0)
}

#[derive(Debug, Clone, Copy)]
pub struct HostInfo {
    pub uptime_secs: u64,
    pub mem_avail_mib: u64,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct JobDirInfo {
    /// Instance directory name (`<repo>.<handle>`).
    pub instance: String,
    /// Runner id recorded by the launcher (`runner.id`), normalized string.
    pub runner_id: Option<String>,
    /// now - mtime, clamped at 0.
    pub age_secs: u64,
}

// ---------------------------------------------------------------------------
// Actions / decision table
// ---------------------------------------------------------------------------

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum StopReason {
    StaleClaim,
    Vanished,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Action {
    /// D-Bus `Manager.StartUnit(fegies-ci-pool@<instance>.service, "replace")`
    StartUnit { instance: String },
    /// D-Bus `Manager.StopUnit(fegies-ci-pool@<instance>.service, "replace")`
    StopUnit { instance: String, reason: StopReason },
    /// `DELETE /api/v1/orgs/{org}/actions/runners/{id}`
    DeleteRunner { id: String, name: String },
    /// `fs::remove_dir_all(<statedir>/jobs/<instance>)`
    RemoveJobDir { instance: String },
}

impl Action {
    pub fn describe(&self) -> String {
        match self {
            Action::StartUnit { instance } => format!(
                "start fegies-ci-pool@{instance}.service (D-Bus StartUnit)"
            ),
            Action::StopUnit { instance, reason } => match reason {
                StopReason::StaleClaim => format!(
                    "stop fegies-ci-pool@{instance}.service (stale claim: still waiting after claim timeout)"
                ),
                StopReason::Vanished => format!(
                    "stop fegies-ci-pool@{instance}.service (job no longer waiting/running)"
                ),
            },
            Action::DeleteRunner { id, name } => {
                format!("delete orphan runner {name} (id={id})")
            }
            Action::RemoveJobDir { instance } => format!("remove stale job dir {instance}"),
        }
    }
}

/// Everything the decision table needs for one tick.
#[derive(Debug, Clone)]
pub struct TickState {
    /// Unit list; `None` when the D-Bus unit listing failed (sweeps needing it
    /// are skipped, never done blind).
    pub units: Option<Vec<UnitInfo>>,
    pub jobs: Vec<JobRow>,
    pub repo_map: HashMap<i64, String>,
    pub host: HostInfo,
    pub job_dirs: Vec<JobDirInfo>,
    pub runners: Vec<RunnerRow>,
    /// Monotonic seconds at which the orphan runner sweep last ran.
    pub last_orphan_sweep_secs: Option<u64>,
    pub now_secs: u64,
    /// Instances this process started and that have not yet been seen in a
    /// successful unit listing. Treated as unit-owned for the runner sweep:
    /// a freshly started unit (or its just-registered runner) is never
    /// swept before systemd lists it.
    pub recently_started: Vec<String>,
    /// Instances seen as units in the previous tick's listing. Their runners
    /// and job dirs are protected even if the unit dropped out of the list
    /// for one tick.
    pub prev_instances: Vec<String>,
    /// Dispatcher-tracked first-seen instant (monotonic seconds) for unit
    /// instances still waiting for a claim. Used as the stale-claim clock
    /// when systemd's `ActiveEnterTimestampMonotonic` is unavailable (or the
    /// property fetch failed), so stale units still stop eventually.
    pub first_seen_secs: HashMap<String, u64>,
}

/// Information the caller needs after planning and executing actions.
#[derive(Debug, Clone, Default)]
pub struct PlanOutcome {
    pub actions: Vec<Action>,
    pub unknown_repo_ids: Vec<i64>,
    pub waiting_handles: HashSet<String>,
    pub running_handles: HashSet<String>,
    pub vanished_handles: HashSet<String>,
    /// Candidates skipped for reasons worth logging (retry cap, caps, memory).
    pub cap_skips: Vec<CapSkip>,
    /// Whether an orphan runner sweep ran this tick (valid unit list + due).
    pub orphan_sweep_ran: bool,
    /// Runner ids seen in this tick's runner listing (for the seen-twice grace).
    pub runner_ids_seen: HashSet<String>,
    /// First-seen fallback clock to retain for the next tick (instances that
    /// are no longer waiting units are dropped).
    pub next_first_seen: HashMap<String, u64>,
    /// Unit instances seen in this tick's listing.
    pub instances_seen: Vec<String>,
    /// Instances that were LIVE in this tick's listing (fed into
    /// `prev_instances` for the one-tick list-churn grace). Terminal units
    /// (`failed`, `inactive`) are excluded so they never keep owning a runner
    /// or job dir.
    pub live_instances: Vec<String>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct CapSkip {
    pub handle: String,
    pub repo: String,
    pub reason: CapReason,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum CapReason {
    RetryCap,
    RepoSlots,
    MaxConcurrent,
    MinFreeMem,
    RepoNotConfigured,
}

/// Key of the per-handle launch retry counter: `(repo, handle)`. Two repos
/// emitting the same handle do not share a retry budget.
pub type LaunchKey = (String, String);

/// Pure per-tick decision table. Mutates `launches` (in-memory per-(repo,
/// handle) attempt counter for THIS process; entries whose (repo, handle) has
/// no waiting/running job row and no unit are dropped) and `seen_once`
/// (runner ids seen in an earlier sweep, reset per process by the caller
/// passing a fresh map when it restarts).
///
/// `seen_once`: runner id → number of sweeps it has been seen in (count of
/// sweeps, starting at 1 on the first sweep that lists it). The caller keeps
/// this map across ticks; it is only updated on ticks where an orphan sweep
/// ran (and left untouched otherwise). A candidate runner is deleted only when
/// it is positively an orphan (matches a dead job dir with no unit) OR has
/// been seen in an earlier sweep (`seen_once[id] >= 1`, i.e. at least
/// `ORPHAN_MIN_SEEN_SWEEPS` = 2 sweeps total); a freshly registered runner
/// that has not yet been positively identified is left alone for one sweep.
pub fn plan(
    cfg: &DispatchConfig,
    st: &TickState,
    launches: &mut HashMap<LaunchKey, u32>,
    seen_once: &mut HashMap<String, u32>,
) -> PlanOutcome {
    let mut out = PlanOutcome::default();
    let mut todos: Vec<(u64, u64, Action)> = Vec::new();
    let mut next_id = 0u64;
    let mut push = |priority: u64, action: Action| {
        todos.push((priority, next_id, action));
        next_id += 1;
    };

    let (candidates, running_handles) = classify_jobs(&st.jobs, &cfg.labels, &st.repo_map);
    let waiting_handles: HashSet<String> = candidates.iter().map(|c| c.handle.clone()).collect();
    out.waiting_handles = waiting_handles.clone();
    out.running_handles = running_handles.clone();
    out.unknown_repo_ids = unknown_repo_ids(&st.jobs, &st.repo_map);

    let units_ok = st.units.is_some();
    let units: Vec<UnitInfo> = st.units.clone().unwrap_or_default();
    out.instances_seen = units.iter().map(|u| u.instance.clone()).collect();
    out.live_instances = units
        .iter()
        .filter(|u| u.is_live())
        .map(|u| u.instance.clone())
        .collect();

    // A listed unit owns its instance name only while it is live (active,
    // activating, deactivating, reloading). `failed`/`inactive` units are
    // terminal: they hold no slot and their job is gone, so they must not
    // protect their runner and job dir forever (otherwise orphans are never
    // swept after real launches fail). `not-found` rows are systemd's
    // transient listings and are not represented here (`pool_units_from_rows`
    // drops non-loaded/not-found rows; the `activating` ones are live).
    //
    // Also protected: instances this process started but systemd has not yet
    // listed (TTL-bounded), and instances that were live in the previous
    // tick's listing (one-tick grace for list churn). Never sweep on a failed
    // unit listing.
    let mut owned_instances: HashSet<String> = units
        .iter()
        .filter(|u| u.owns_instance())
        .map(|u| u.instance.clone())
        .collect();
    if units_ok {
        owned_instances.extend(st.prev_instances.iter().cloned());
    }
    owned_instances.extend(st.recently_started.iter().cloned());

    // Runner ids protected via their owning job dir's `runner.id` (covers a
    // runner that was just registered/claimed while its unit is listed in a
    // non-waiting status, e.g. late `in_progress`).
    let owned_ids: HashSet<&str> = st
        .job_dirs
        .iter()
        .filter(|d| owned_instances.contains(d.instance.as_str()))
        .filter_map(|d| d.runner_id.as_deref())
        .collect();

    // Live units per repo; handles currently occupied.
    let mut live_set: HashSet<(String, String)> = HashSet::new();
    let mut in_flight: HashMap<String, u32> = HashMap::new();
    let mut live_total: u32 = 0;
    // Instances being stopped this tick (stale/vanished): never launched in
    // the same tick.
    let mut stopping_instances: HashSet<String> = HashSet::new();
    for u in &units {
        if u.is_live() {
            live_set.insert((u.repo.clone(), u.handle.clone()));
            *in_flight.entry(u.repo.clone()).or_insert(0) += 1;
            live_total += 1;
        }
    }

    // Stale claims / vanished jobs among units.
    if units_ok {
        for u in &units {
            let in_waiting = waiting_handles.contains(&u.handle);
            let in_running = running_handles.contains(&u.handle);
            if !in_waiting && !in_running {
                if u.is_live() {
                    stopping_instances.insert(u.instance.clone());
                    push(
                        10,
                        Action::StopUnit {
                            instance: u.instance.clone(),
                            reason: StopReason::Vanished,
                        },
                    );
                    // A unit being stopped no longer occupies capacity this tick.
                    if let Some(n) = in_flight.get_mut(&u.repo) {
                        *n = n.saturating_sub(1);
                    }
                    live_total = live_total.saturating_sub(1);
                    live_set.remove(&(u.repo.clone(), u.handle.clone()));
                }
                out.vanished_handles.insert(u.handle.clone());
                continue;
            }
            if in_waiting && u.is_live() {
                // Claim clock: systemd's `ActiveEnterTimestampMonotonic` when
                // available; otherwise fall back to the dispatcher-tracked
                // first-seen instant (so stale units still stop even when
                // start timestamp could not be fetched or is missing/0).
                let age = match u.start_mono_us {
                    Some(start) => {
                        let started_secs = start / 1_000_000;
                        st.host.uptime_secs.saturating_sub(started_secs)
                    }
                    None => match st.first_seen_secs.get(&u.instance) {
                        Some(&seen) => st.now_secs.saturating_sub(seen),
                        None => 0, // first observation this tick; tracked onward
                    },
                };
                let stopped = age > cfg.claim_timeout_secs;
                if stopped {
                    stopping_instances.insert(u.instance.clone());
                    push(
                        9,
                        Action::StopUnit {
                            instance: u.instance.clone(),
                            reason: StopReason::StaleClaim,
                        },
                    );
                    if let Some(n) = in_flight.get_mut(&u.repo) {
                        *n = n.saturating_sub(1);
                    }
                    live_total = live_total.saturating_sub(1);
                    live_set.remove(&(u.repo.clone(), u.handle.clone()));
                    out.vanished_handles.insert(u.handle.clone());
                } else {
                    // Carry the dispatcher-tracked first-seen clock forward
                    // for every live waiting unit, so a later timestamp fetch
                    // failure (or missing ActiveEnterTimestampMonotonic) still
                    // has an accurate age instead of restarting the timeout.
                    out.next_first_seen.insert(
                        u.instance.clone(),
                        st.first_seen_secs.get(&u.instance).copied().unwrap_or(st.now_secs),
                    );
                }
            }
        }
    }

    // Admission per candidate (in input order).
    let repo_slots: HashMap<&str, u32> =
        cfg.repos.iter().map(|r| (r.name.as_str(), r.slots)).collect();
    let mut admitted: HashSet<(String, String)> = HashSet::new();
    let mut used_total = live_total;
    let mut used_repo = in_flight;
    for c in &candidates {
        // Duplicate rows for a handle that already has a live unit or was just
        // admitted this tick, or whose unit is being stopped → not a cap skip.
        if live_set.contains(&(c.repo.clone(), c.handle.clone())) {
            continue;
        }
        if admitted.contains(&(c.repo.clone(), c.handle.clone()))
            || out.vanished_handles.contains(&c.handle)
        {
            continue;
        }
        if stopping_instances.contains(&format!("{}.{}", c.repo, c.handle)) {
            continue;
        }
        let Some(&slots) = repo_slots.get(c.repo.as_str()) else {
            out.cap_skips.push(CapSkip {
                handle: c.handle.clone(),
                repo: c.repo.clone(),
                reason: CapReason::RepoNotConfigured,
            });
            continue;
        };
        let attempts = launches
            .get(&(c.repo.clone(), c.handle.clone()))
            .copied()
            .unwrap_or(0);
        if attempts >= cfg.max_launches_per_handle {
            out.cap_skips.push(CapSkip {
                handle: c.handle.clone(),
                repo: c.repo.clone(),
                reason: CapReason::RetryCap,
            });
            continue;
        }
        if *used_repo.get(&c.repo).unwrap_or(&0) >= slots {
            out.cap_skips.push(CapSkip {
                handle: c.handle.clone(),
                repo: c.repo.clone(),
                reason: CapReason::RepoSlots,
            });
            continue;
        }
        if used_total >= cfg.max_concurrent {
            out.cap_skips.push(CapSkip {
                handle: c.handle.clone(),
                repo: c.repo.clone(),
                reason: CapReason::MaxConcurrent,
            });
            continue;
        }
        if st.host.mem_avail_mib < cfg.min_free_mib {
            out.cap_skips.push(CapSkip {
                handle: c.handle.clone(),
                repo: c.repo.clone(),
                reason: CapReason::MinFreeMem,
            });
            continue;
        }
        let instance = format!("{}.{}", c.repo, c.handle);
        if Instance::parse(&instance).is_err() {
            continue;
        }
        admitted.insert((c.repo.clone(), c.handle.clone()));
        used_total += 1;
        *used_repo.entry(c.repo.clone()).or_insert(0) += 1;
        push(0, Action::StartUnit { instance });
    }

    // Orphan runner sweep: NEVER runs without a valid unit listing, and only
    // on a due interval. Only ephemeral `fegies-ci-*` runners are candidates
    // (not ephemeral, or named differently → foreign, never touched).
    let sweep_due = match st.last_orphan_sweep_secs {
        None => true,
        Some(last) => st.now_secs.saturating_sub(last) >= DEFAULT_ORPHAN_SWEEP_INTERVAL_SECS,
    };
    if units_ok && sweep_due {
        out.orphan_sweep_ran = true;
        // Instances with a dead job dir (instance not listed as a unit, dir
        // older than grace and carrying a runner.id). Matching a dead job dir
        // positively identifies the runner as an orphan, so it can be
        // deleted without the seen-twice grace.
        let dead_dir_ids: HashSet<&str> = st
            .job_dirs
            .iter()
            .filter(|d| !owned_instances.contains(d.instance.as_str()))
            .filter(|d| d.age_secs > cfg.disk_grace_secs)
            .filter_map(|d| d.runner_id.as_deref())
            .collect();
        // Exact expected runner names of known (repo, handle) pairs: waiting or
        // running jobs (repo from the repo map; rows with an unknown repo_id
        // cannot be mapped to a runner name and are skipped), and owned
        // instances (repo from the instance). A runner is protected only when
        // its name is EXACTLY `fegies-ci-<repo>-<handle>` for one of these
        // pairs — a suffix match from another repo does not protect a handle.
        let mut protected_names: HashSet<String> = HashSet::new();
        for row in &st.jobs {
            if row.status != "waiting" && row.status != "running" {
                continue;
            }
            if row.handle.is_empty() {
                continue;
            }
            if let Some(repo) = st.repo_map.get(&row.repo_id) {
                protected_names.insert(expected_runner_name(repo, &row.handle));
            }
        }
        for inst in &owned_instances {
            if let Ok(parsed) = Instance::parse(inst) {
                protected_names.insert(expected_runner_name(&parsed.repo, &parsed.handle));
            }
        }

        for r in &st.runners {
            if !r.name.starts_with(RUNNER_NAME_PREFIX) || !r.ephemeral {
                continue;
            }
            let Some(id) = r.id_string() else { continue };
            // Ownership checks: owned by a listed/just-started unit's job dir,
            // or its name is exactly the expected runner name of a waiting/
            // running job or an owned instance.
            if owned_ids.contains(id.as_str()) {
                continue;
            }
            if protected_names.contains(&r.name) {
                continue;
            }
            // Unprotected ephemeral pool runner: tracked for the seen-twice
            // grace (owned runners never enter the map).
            out.runner_ids_seen.insert(id.clone());
            // Grace: a runner that is not positively an orphan (no dead job
            // dir match) is only deleted once seen in an earlier sweep.
            let dead_dir_match = dead_dir_ids.contains(id.as_str());
            if !dead_dir_match && seen_once.get(&id).copied().unwrap_or(0) == 0 {
                continue;
            }
            push(
                20,
                Action::DeleteRunner {
                    id,
                    name: r.name.clone(),
                },
            );
        }
        // Track seen counts: new ids start at 1; already-seen ids increment
        // (saturating) so they remain deletable on later sweeps. Ids that are
        // no longer listed are dropped (their deletion either succeeded or
        // they would not have been listed).
        let mut next_seen: HashMap<String, u32> = HashMap::new();
        for (id, n) in seen_once.iter() {
            if out.runner_ids_seen.contains(id) {
                next_seen.insert(id.clone(), n.saturating_add(1));
            }
        }
        for id in &out.runner_ids_seen {
            next_seen.entry(id.clone()).or_insert(1);
        }
        *seen_once = next_seen;
    } else {
        out.runner_ids_seen.clear();
    }

    // Disk sweep: requires a valid unit list. A job dir whose instance is
    // owned (listed unit, recently started, or seen last tick) is kept.
    if units_ok {
        for d in &st.job_dirs {
            if owned_instances.contains(&d.instance) {
                continue;
            }
            if d.age_secs <= cfg.disk_grace_secs {
                continue;
            }
            push(
                30,
                Action::RemoveJobDir {
                    instance: d.instance.clone(),
                },
            );
        }
    }

    // Launch record cleanup: drop (repo, handle) keys with no waiting/running
    // job row and no unit, so a vanished handle's retry count resets.
    let mut live_keys: HashSet<(String, String)> = HashSet::new();
    for row in &st.jobs {
        if row.status != "waiting" && row.status != "running" {
            continue;
        }
        if row.handle.is_empty() {
            continue;
        }
        if let Some(repo) = st.repo_map.get(&row.repo_id) {
            live_keys.insert((repo.clone(), row.handle.clone()));
        }
    }
    for u in &units {
        live_keys.insert((u.repo.clone(), u.handle.clone()));
    }
    launches.retain(|k, _| live_keys.contains(k));

    todos.sort_by_key(|(p, id, _)| (*p, *id));
    out.actions = todos.into_iter().map(|(_, _, a)| a).collect();
    out
}

/// Exact runner name expected for a (repo, handle) pair, as rendered into
/// `job.json` by `render_job_config`: `fegies-ci-<repo>-<handle>`.
pub fn expected_runner_name(repo: &str, handle: &str) -> String {
    format!("{RUNNER_NAME_PREFIX}{repo}-{handle}")
}

/// `runner_name` is the expected runner name for `(repo, handle)` (exact
/// match, never a suffix match). An empty handle never matches.
pub fn runner_name_matches(runner_name: &str, repo: &str, handle: &str) -> bool {
    !handle.is_empty() && runner_name == expected_runner_name(repo, handle)
}

/// Expire entries from the `recently_started` map (instance → monotonic
/// seconds when the dispatcher successfully started it) that are older than
/// `ttl_secs`. Returns the still-fresh instances (sorted for stable
/// `TickState.recently_started`). A start whose unit systemd never lists
/// keeps ownership only for this bounded lifetime, after which the orphan and
/// job-dir sweeps can reclaim it.
pub fn prune_recently_started(map: &mut HashMap<String, u64>, now: u64, ttl_secs: u64) -> Vec<String> {
    map.retain(|_, started| now.saturating_sub(*started) <= ttl_secs);
    let mut fresh: Vec<String> = map.keys().cloned().collect();
    fresh.sort();
    fresh
}

/// Bookkeeping for periodic repo map refresh (and unknown-id refresh).
#[derive(Debug, Default)]
pub struct RepoMapTracker {
    ticks_since_refresh: Option<u32>,
    failures: u32,
}

impl RepoMapTracker {
    /// Tick 0 (first call) always refreshes; afterwards refresh every `period`
    /// ticks or immediately when `has_unknown` is true (bounded retry while
    /// refresh keeps failing, so a broken endpoint is not hammered every
    /// tick). Returns whether to refresh this tick.
    pub fn should_refresh(&mut self, has_unknown: bool, period: u32) -> bool {
        // `ticks_since_refresh` is the number of ticks since the last refresh
        // attempt; `None` before the first call. A refresh resets it to 0, so
        // the next periodic refresh is due when `period` ticks have elapsed
        // since the previous refresh.
        let due = match self.ticks_since_refresh {
            None => true,
            Some(t) => period > 0 && t >= period,
        };
        // While failing, an unknown id only re-triggers once the regular
        // period is due again.
        let unknown_due = has_unknown && self.failures == 0;
        if due || unknown_due {
            self.ticks_since_refresh = Some(0);
            true
        } else {
            self.ticks_since_refresh = Some(self.ticks_since_refresh.unwrap_or(0).saturating_add(1));
            false
        }
    }

    /// Record the outcome of an attempted refresh (success resets the failure
    /// counter; failure makes unknown-id refreshes wait for the next period).
    pub fn record_refresh(&mut self, ok: bool) {
        if ok {
            self.failures = 0;
        } else {
            self.failures = self.failures.saturating_add(1);
        }
    }
}

// ---------------------------------------------------------------------------
// Forgejo HTTP helpers (in the library so they can be tested directly
// against a loopback mock)
// ---------------------------------------------------------------------------

/// Result of a GET: status, `X-Total-Count`, `Retry-After` (seconds), body.
pub struct HttpReply {
    pub status: u16,
    pub total_count: Option<u64>,
    pub retry_after_secs: Option<u64>,
    pub body: String,
}

impl HttpReply {
    pub fn is_success(&self) -> bool {
        (200..300).contains(&self.status)
    }
}

/// ` (Retry-After Ns)` suffix for error messages, when the header was present.
pub fn http_reply_retry_suffix(reply: &HttpReply) -> String {
    reply
        .retry_after_secs
        .map(|s| format!(" (Retry-After {s}s)"))
        .unwrap_or_default()
}

pub fn truncate_body(s: &str, max: usize) -> String {
    if s.len() <= max {
        s.to_string()
    } else {
        format!("{}…", &s[..s.floor_char_boundary(max)])
    }
}

/// Parse a `Retry-After` header value: either delta-seconds or an HTTP-date
/// (only delta-seconds is honored; garbage → None).
pub fn parse_retry_after(value: &str) -> Option<u64> {
    value.trim().parse::<u64>().ok()
}

/// GET `url` with the org token; tolerates a `Retry-After` header and
/// `X-Total-Count`.
pub async fn http_get(
    http: &reqwest::Client,
    url: &str,
    token: &str,
) -> Result<HttpReply> {
    let resp = http
        .get(url)
        .header("Authorization", format!("token {token}"))
        .header("Accept", "application/json")
        .send()
        .await
        .with_context(|| format!("GET {url} failed"))?;
    let status = resp.status().as_u16();
    let total_count = resp
        .headers()
        .get("X-Total-Count")
        .and_then(|v| v.to_str().ok())
        .and_then(|s| s.trim().parse::<u64>().ok());
    let retry_after_secs = resp
        .headers()
        .get("Retry-After")
        .and_then(|v| v.to_str().ok())
        .and_then(parse_retry_after);
    let body = resp
        .text()
        .await
        .with_context(|| format!("GET {url}: cannot read body"))?;
    Ok(HttpReply {
        status,
        total_count,
        retry_after_secs,
        body,
    })
}

/// `GET /api/v1/orgs/{org}/actions/runners/jobs?labels=<comma list>`.
/// Labels are URL-encoded via reqwest's `.query()`.
pub async fn fetch_jobs(
    http: &reqwest::Client,
    cfg: &DispatchConfig,
    token: &str,
) -> Result<Vec<JobRow>> {
    let url = format!(
        "{}/api/v1/orgs/{}/actions/runners/jobs",
        cfg.forgejo_url, cfg.org
    );
    let mut req = http
        .get(&url)
        .header("Authorization", format!("token {token}"))
        .header("Accept", "application/json");
    if !cfg.labels.is_empty() {
        req = req.query(&[("labels", cfg.labels.join(","))]);
    }
    let resp = req.send().await.with_context(|| format!("GET {url} failed"))?;
    let status = resp.status().as_u16();
    let retry_after_secs = resp
        .headers()
        .get("Retry-After")
        .and_then(|v| v.to_str().ok())
        .and_then(parse_retry_after);
    let body = resp
        .text()
        .await
        .with_context(|| format!("GET {url}: cannot read body"))?;
    if !(200..300).contains(&status) {
        let retry_suffix = retry_after_secs
            .map(|s| format!(" (Retry-After {s}s)"))
            .unwrap_or_default();
        bail!(
            "GET {url}: HTTP {status}{retry_suffix}: {}",
            truncate_body(&body, 300)
        );
    }
    parse_jobs_response(&body).with_context(|| format!("GET {url}: bad body: {}", truncate_body(&body, 300)))
}

/// Result of a repo-map fetch. `complete` is false when the fetch stopped at
/// the `MAX_PAGES` pagination cap (the map is a prefix of the org's repos, so
/// it must only be merged, never used to replace the map wholesale).
#[derive(Debug, Clone)]
pub struct RepoMapFetch {
    pub map: HashMap<i64, String>,
    pub complete: bool,
}

/// Fetch the full repo map (all pages). Terminates on a short/empty page, or
/// when the ACCUMULATED number of entries reaches `X-Total-Count` (not
/// `map.len()`, which undercounts duplicate ids across pages). Sets
/// `complete = false` when the `MAX_PAGES` cap is reached first.
pub async fn fetch_repo_map(
    http: &reqwest::Client,
    cfg: &DispatchConfig,
    token: &str,
) -> Result<RepoMapFetch> {
    let mut map = HashMap::new();
    let mut complete = true;
    const LIMIT: u64 = 50;
    const MAX_PAGES: u64 = 40;
    let mut page = 1u64;
    let mut accumulated: u64 = 0;
    loop {
        let url = format!(
            "{}/api/v1/orgs/{}/repos?page={}&limit={}",
            cfg.forgejo_url, cfg.org, page, LIMIT
        );
        let reply = http_get(http, &url, token).await?;
        if !reply.is_success() {
            bail!(
                "GET {url}: HTTP {}{}: {}",
                reply.status,
                http_reply_retry_suffix(&reply),
                truncate_body(&reply.body, 300)
            );
        }
        let entries = parse_repos_page(&reply.body)
            .with_context(|| format!("GET {url}: bad body: {}", truncate_body(&reply.body, 300)))?;
        let n = entries.len() as u64;
        accumulated += n;
        for (id, name) in entries {
            map.insert(id, name);
        }
        if n < LIMIT {
            break;
        }
        if let Some(t) = reply.total_count {
            if accumulated >= t {
                break;
            }
        }
        if page >= MAX_PAGES {
            eprintln!(
                "fegies-ci: dispatch: warning: repo map pagination cap ({MAX_PAGES} pages) reached; repo map incomplete, merging into existing map"
            );
            complete = false;
            break;
        }
        page += 1;
    }
    Ok(RepoMapFetch { map, complete })
}

/// Replace the existing repo map wholesale with a COMPLETE fetch (so renamed
/// repos take their new names and deleted repos disappear).
pub fn replace_repo_map(existing: &mut HashMap<i64, String>, fetched: &HashMap<i64, String>) {
    *existing = fetched.clone();
}

/// Merge an INCOMPLETE fetched repo map into an existing map (never replace
/// wholesale with a possibly-partial page).
pub fn merge_repo_map(existing: &mut HashMap<i64, String>, fetched: &HashMap<i64, String>) {
    for (id, name) in fetched {
        existing.insert(*id, name.clone());
    }
}

/// Apply a repo-map fetch: a complete fetch replaces the map (drops renamed
/// and deleted repos), an incomplete (page-capped) fetch only merges.
pub fn apply_repo_map_fetch(
    existing: &mut HashMap<i64, String>,
    fetched: &RepoMapFetch,
) {
    if fetched.complete {
        replace_repo_map(existing, &fetched.map);
    } else {
        merge_repo_map(existing, &fetched.map);
    }
}

/// List all org runners (all pages).
pub async fn fetch_runners(
    http: &reqwest::Client,
    cfg: &DispatchConfig,
    token: &str,
) -> Result<Vec<RunnerRow>> {
    let mut out = Vec::new();
    const LIMIT: u64 = 100;
    const MAX_PAGES: u64 = 20;
    let mut page = 1u64;
    let mut accumulated: u64 = 0;
    loop {
        let url = format!(
            "{}/api/v1/orgs/{}/actions/runners?page={}&limit={}",
            cfg.forgejo_url, cfg.org, page, LIMIT
        );
        let reply = http_get(http, &url, token).await?;
        if !reply.is_success() {
            bail!(
                "GET {url}: HTTP {}{}: {}",
                reply.status,
                http_reply_retry_suffix(&reply),
                truncate_body(&reply.body, 300)
            );
        }
        let rows = parse_runners_response(&reply.body)
            .with_context(|| format!("GET {url}: bad body: {}", truncate_body(&reply.body, 300)))?;
        let n = rows.len() as u64;
        accumulated += n;
        out.extend(rows);
        if n < LIMIT {
            break;
        }
        if let Some(t) = reply.total_count {
            if accumulated >= t {
                break;
            }
        }
        if page >= MAX_PAGES {
            break;
        }
        page += 1;
    }
    Ok(out)
}

/// `DELETE /api/v1/orgs/{org}/actions/runners/{id}`. 2xx and 404 (already
/// gone) count as success.
pub async fn delete_runner(
    http: &reqwest::Client,
    cfg: &DispatchConfig,
    token: &str,
    id: &str,
) -> Result<()> {
    let url = format!(
        "{}/api/v1/orgs/{}/actions/runners/{}",
        cfg.forgejo_url, cfg.org, id
    );
    let resp = http
        .delete(&url)
        .header("Authorization", format!("token {token}"))
        .header("Accept", "application/json")
        .send()
        .await
        .with_context(|| format!("DELETE {url} failed"))?;
    let status = resp.status().as_u16();
    if (200..300).contains(&status) || status == 404 {
        return Ok(());
    }
    let body = resp.text().await.unwrap_or_default();
    bail!(
        "DELETE {url}: HTTP {status}: {}",
        truncate_body(&body, 300)
    )
}

// ---------------------------------------------------------------------------
// Filesystem helpers
// ---------------------------------------------------------------------------

/// Reject a leaf that is a symlink or not a regular file (no-follow check),
/// so a write never follows a planted symlink into another directory.
fn ensure_regular_file_no_follow(path: &Path) -> Result<()> {
    use std::os::unix::fs::MetadataExt;
    let meta = match std::fs::symlink_metadata(path) {
        Ok(m) => m,
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(()),
        Err(e) => bail!("cannot inspect {}: {e}", path.display()),
    };
    if !meta.file_type().is_file() {
        bail!(
            "refusing to write {}: existing path is not a regular file (mode {:o})",
            path.display(),
            meta.mode()
        );
    }
    Ok(())
}

/// Create `<statedir>/jobs` and `<statedir>/jobs/<instance>` (both 0700) and
/// write `job.json` (0600). Removes any stale `runner.id` from a previous
/// attempt. Never follows an existing symlink at the job-dir leaf.
pub fn write_job_dir(statedir: &Path, cfg: &DispatchConfig, inst: &Instance) -> Result<PathBuf> {
    use std::io::Write;
    use std::os::unix::fs::{OpenOptionsExt, PermissionsExt};

    let jobs_root = statedir.join("jobs");
    std::fs::create_dir_all(&jobs_root)
        .with_context(|| format!("cannot create jobs dir {}", jobs_root.display()))?;
    std::fs::set_permissions(&jobs_root, std::fs::Permissions::from_mode(0o700))
        .with_context(|| format!("cannot chmod jobs dir {}", jobs_root.display()))?;

    let dir = job_dir(statedir, &format!("{}.{}", inst.repo, inst.handle));
    match std::fs::symlink_metadata(&dir) {
        Ok(m) if m.file_type().is_symlink() || !m.file_type().is_dir() => {
            bail!("refusing to use job dir {}: not a real directory", dir.display())
        }
        Ok(_) => {}
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => {}
        Err(e) => bail!("cannot inspect job dir {}: {e}", dir.display()),
    }
    std::fs::create_dir_all(&dir)
        .with_context(|| format!("cannot create job dir {}", dir.display()))?;
    std::fs::set_permissions(&dir, std::fs::Permissions::from_mode(0o700))
        .with_context(|| format!("cannot chmod job dir {}", dir.display()))?;
    let job = render_job_config(cfg, inst);
    let json = serde_json::to_string_pretty(&job)?;
    let path = dir.join("job.json");
    ensure_regular_file_no_follow(&path)?;
    let mut f = std::fs::OpenOptions::new()
        .write(true)
        .create(true)
        .truncate(true)
        .mode(0o600)
        .custom_flags(libc_o_nofollow())
        .open(&path)
        .with_context(|| format!("cannot open {}", path.display()))?;
    f.write_all(json.as_bytes())?;
    f.flush()?;
    let runner_id_path = dir.join("runner.id");
    let _ = ensure_regular_file_no_follow(&runner_id_path).map(|_| {
        let _ = std::fs::remove_file(&runner_id_path);
    });
    Ok(dir)
}

/// `O_NOFOLLOW` value as a raw flag (Linux x86_64/generic = 0o400000).
fn libc_o_nofollow() -> i32 {
    0o400000
}

/// Write `<job-dir>/runner.id` (one line, numeric id, 0600) after registration.
/// Refuses to follow an existing symlink at the leaf.
pub fn write_runner_id(job_dir: &Path, id: &serde_json::Value) -> Result<()> {
    use std::io::Write;
    use std::os::unix::fs::OpenOptionsExt;
    let id_str = match id {
        serde_json::Value::Number(n) => n.to_string(),
        serde_json::Value::String(s) if !s.is_empty() => s.clone(),
        _ => bail!("runner id is not a number or non-empty string"),
    };
    let path = job_dir.join("runner.id");
    ensure_regular_file_no_follow(&path)?;
    let mut f = std::fs::OpenOptions::new()
        .write(true)
        .create(true)
        .truncate(true)
        .mode(0o600)
        .custom_flags(libc_o_nofollow())
        .open(&path)
        .with_context(|| format!("cannot open {}", path.display()))?;
    writeln!(f, "{id_str}")?;
    f.flush()?;
    Ok(())
}

/// Validate a job-dir instance name before any destructive action:
/// `Instance::parse` must accept it AND the name must be exactly the
/// canonical `<repo>.<handle>` form (no leading dot, no extra separators).
pub fn is_valid_job_instance(name: &str) -> bool {
    match Instance::parse(name) {
        Ok(inst) => inst.to_string() == name,
        Err(_) => false,
    }
}

/// Scan `<statedir>/jobs/*` for directory metadata (instance, runner.id, age).
/// Only real directories with a valid canonical `<repo>.<handle>` name are
/// reported; symlinks and invalid names are skipped (they are never subject
/// to `remove_dir_all`).
pub fn scan_job_dirs(statedir: &Path, now_secs: u64) -> Result<Vec<JobDirInfo>> {
    let root = statedir.join("jobs");
    let mut out = Vec::new();
    let entries = match std::fs::read_dir(&root) {
        Ok(e) => e,
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(out),
        Err(e) => return Err(anyhow!("cannot read {}: {e}", root.display())),
    };
    for ent in entries.flatten() {
        let path = ent.path();
        // symlink_metadata: do NOT follow symlinks. Only real directories.
        let Ok(meta) = std::fs::symlink_metadata(&path) else { continue };
        if meta.file_type().is_symlink() || !meta.file_type().is_dir() {
            continue;
        }
        let Some(instance) = path.file_name().and_then(|n| n.to_str()).map(String::from) else {
            continue;
        };
        if !is_valid_job_instance(&instance) {
            continue;
        }
        let age_secs = meta
            .modified()
            .ok()
            .and_then(|m| m.duration_since(std::time::UNIX_EPOCH).ok())
            .map(|d| now_secs.saturating_sub(d.as_secs()))
            .unwrap_or(0);
        let runner_id = std::fs::read_to_string(path.join("runner.id"))
            .ok()
            .map(|s| s.trim().to_string())
            .filter(|s| !s.is_empty());
        out.push(JobDirInfo {
            instance,
            runner_id,
            age_secs,
        });
    }
    out.sort_by(|a, b| a.instance.cmp(&b.instance));
    Ok(out)
}

/// Remove `<statedir>/jobs/<instance>` for a stale job dir (the
/// `Action::RemoveJobDir` handler). Defense in depth: validates the instance
/// name before any `remove_dir_all`, and refuses to remove a symlink or
/// non-directory at the leaf. `Ok(())` also covers "nothing to do" (invalid
/// name / symlink leaf / already gone); an `Err` carries a diagnostic line
/// for the dispatcher log.
///
/// `std::fs::remove_dir_all` does not follow symlinks (rustc 1.91: a leaf
/// symlink is unlinked, and a symlink among the children is unlinked rather
/// than traversed), so the `symlink_metadata` check is belt-and-braces.
pub fn remove_job_dir_if_real(statedir: &Path, instance: &str) -> Result<()> {
    if !is_valid_job_instance(instance) {
        bail!("refusing to remove invalid job dir instance '{instance}'");
    }
    let dir = job_dir(statedir, instance);
    match std::fs::symlink_metadata(&dir) {
        Ok(m) if m.file_type().is_symlink() || !m.file_type().is_dir() => {
            bail!("skipping non-directory job dir {}", dir.display());
        }
        Ok(_) => {}
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(()),
        Err(e) => bail!("cannot inspect {}: {e}", dir.display()),
    }
    match std::fs::remove_dir_all(&dir) {
        Ok(()) => Ok(()),
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(()),
        Err(e) => Err(anyhow!("cannot remove {}: {e}", dir.display())),
    }
}
