//! fegies-ci-dispatch — on-demand runner pool dispatcher.
//!
//! Loop: wake on a poll timer or on systemd `UnitRemoved` signals (D-Bus,
//! non-fatal), coalesce briefly, then reconcile from scratch:
//!   systemd unit state + Forgejo org jobs + repo map + host MemAvailable
//!   → stop stale/vanished units, admit waiting jobs, sweep orphan runners
//!   and stale job dirs.

use anyhow::{anyhow, bail, Context, Result};
use fegies_ci_dispatch::dispatch::*;
use fegies_ci_dispatch::*;
use std::collections::{HashMap, HashSet};
use std::path::PathBuf;
use std::time::{Duration, Instant};

const USAGE: &str = "usage: fegies-ci-dispatch --config <path> [--credentials-dir <dir>]";
const COALESCE_MS: u64 = 150;
/// How long an HTTP 429 `Retry-After` can extend the next poll sleep.
const MAX_BACKOFF_SECS: u64 = 300;

struct Opts {
    config: PathBuf,
    credentials_dir: Option<PathBuf>,
}

fn parse_args() -> Result<Opts> {
    let mut args = std::env::args().skip(1);
    let mut config = None;
    let mut credentials_dir = None;
    while let Some(a) = args.next() {
        match a.as_str() {
            "--config" => {
                let v = args
                    .next()
                    .ok_or_else(|| anyhow!("--config requires a value"))?;
                config = Some(PathBuf::from(v));
            }
            "--credentials-dir" => {
                let v = args
                    .next()
                    .ok_or_else(|| anyhow!("--credentials-dir requires a value"))?;
                credentials_dir = Some(PathBuf::from(v));
            }
            "-h" | "--help" => {
                println!("{USAGE}");
                std::process::exit(0);
            }
            other if other.starts_with('-') => bail!("unknown argument '{other}'\n{USAGE}"),
            other => bail!("unexpected argument '{other}'\n{USAGE}"),
        }
    }
    let config = config.ok_or_else(|| anyhow!("missing --config\n{USAGE}"))?;
    Ok(Opts {
        config,
        credentials_dir,
    })
}

fn resolve_credentials_dir(opts: &Opts) -> Result<PathBuf> {
    if let Some(d) = &opts.credentials_dir {
        return Ok(d.clone());
    }
    match std::env::var("CREDENTIALS_DIRECTORY") {
        Ok(d) if !d.is_empty() => Ok(PathBuf::from(d)),
        _ => bail!("CREDENTIALS_DIRECTORY is unset (use --credentials-dir / CREDENTIALS_DIRECTORY)"),
    }
}

// ---------------------------------------------------------------------------
// Systemd queries
// ---------------------------------------------------------------------------

async fn systemctl(args: &[&str]) -> Result<String> {
    let out = tokio::process::Command::new("systemctl")
        .args(args)
        .stdin(std::process::Stdio::null())
        .output()
        .await
        .with_context(|| format!("cannot run systemctl {}", args.join(" ")))?;
    if !out.status.success() {
        bail!(
            "systemctl {} failed ({}): {}",
            args.join(" "),
            out.status,
            String::from_utf8_lossy(&out.stderr).trim()
        );
    }
    Ok(String::from_utf8_lossy(&out.stdout).to_string())
}

/// Query `fegies-ci-pool@*.service` units. `None` when systemd cannot be
/// queried (callers skip unit-dependent sweeps).
async fn list_pool_units() -> Option<Vec<UnitInfo>> {
    let list = match systemctl(&[
        "list-units",
        "--type=service",
        "--all",
        "--plain",
        "--no-legend",
        POOL_UNIT_PATTERN,
    ])
    .await
    {
        Ok(s) => s,
        Err(e) => {
            eprintln!("fegies-ci: dispatch: error: systemctl list-units: {e:#}");
            return None;
        }
    };
    let mut units: Vec<UnitInfo> = list
        .lines()
        .filter_map(parse_list_units_line)
        .collect();
    if units.is_empty() {
        return Some(units);
    }
    match systemctl(&[
        "show",
        "--no-pager",
        "--property=Id,ActiveState,ActiveEnterTimestampMonotonic",
        POOL_UNIT_PATTERN,
    ])
    .await
    {
        Ok(stdout) => {
            // Match blocks to units strictly by their `Id=` field; never zip
            // by position (partial/extra blocks or blank lines would misassign
            // another unit's start time).
            let blocks = parse_show_blocks(&stdout);
            apply_show_blocks(&mut units, &blocks);
        }
        Err(e) => {
            eprintln!(
                "fegies-ci: dispatch: warning: systemctl show failed (unit start times unavailable): {e:#}"
            );
        }
    }
    Some(units)
}

// ---------------------------------------------------------------------------
// Host info
// ---------------------------------------------------------------------------

/// Read `/proc/uptime` and `/proc/meminfo`. A missing/unparseable
/// `MemAvailable` is NOT fatal: it returns `HostInfo` with
/// `mem_avail_mib = 0` (admission-blocked) so maintenance sweeps keep running.
/// A missing uptime is also tolerated (0 → falls back to the dispatcher's
/// monotonic clock for stale-claim age).
fn host_info() -> HostInfo {
    let uptime_secs = std::fs::read_to_string("/proc/uptime")
        .ok()
        .and_then(|t| t.split_whitespace().next().and_then(|s| s.parse::<f64>().ok()))
        .map(|f| f as u64);
    let mem_avail = std::fs::read_to_string("/proc/meminfo")
        .ok()
        .and_then(|m| parse_mem_available_mib(&m));
    if mem_avail.is_none() {
        eprintln!(
            "fegies-ci: dispatch: warning: MemAvailable unavailable from /proc/meminfo; admission blocked this tick (maintenance continues)"
        );
    }
    self_host_info(uptime_secs, mem_avail)
}

fn self_host_info(uptime_secs: Option<u64>, mem_avail_mib: Option<u64>) -> HostInfo {
    HostInfo {
        uptime_secs: uptime_secs.unwrap_or(0),
        mem_avail_mib: meminfo_available(mem_avail_mib),
    }
}

// Forgejo HTTP helpers live in the library (`dispatch::*`) so they can be
// tested directly; the binary calls them via `use fegies_ci_dispatch::dispatch::*;`.

// ---------------------------------------------------------------------------
// D-Bus UnitRemoved watcher (async zbus task → tokio mpsc; non-fatal)
// ---------------------------------------------------------------------------

/// Spawn the watcher on the current-thread tokio runtime. Connection and
/// subscription happen inside the task so a D-Bus failure is logged once and
/// the dispatcher keeps running poll-only.
fn spawn_dbus_watcher(tx: tokio::sync::mpsc::Sender<String>) {
    tokio::spawn(async move {
        if let Err(e) = dbus_watcher(tx).await {
            eprintln!(
                "fegies-ci: dispatch: warning: D-Bus UnitRemoved watcher unavailable ({e:#}); continuing poll-only"
            );
        }
    });
}

async fn dbus_watcher(tx: tokio::sync::mpsc::Sender<String>) -> Result<()> {
    use futures_lite::StreamExt;
    use zbus::message::Type;
    use zbus::match_rule::MatchRule;
    use zbus::{Connection, MessageStream};

    let conn = Connection::system()
        .await
        .context("cannot connect to the system bus")?;
    let rule = MatchRule::builder()
        .msg_type(Type::Signal)
        .interface("org.freedesktop.systemd1.Manager")
        .context("cannot build match rule")?
        .member("UnitRemoved")
        .context("cannot build match rule")?
        .path("/org/freedesktop/systemd1")
        .context("cannot build match rule")?
        .build();
    let mut stream = MessageStream::for_match_rule(rule, &conn, Some(64))
        .await
        .context("cannot subscribe to org.freedesktop.systemd1.Manager.UnitRemoved")?;
    while let Some(msg) = stream.next().await {
        let msg = match msg {
            Ok(m) => m,
            Err(e) => {
                eprintln!("fegies-ci: dispatch: warning: D-Bus message error: {e}");
                continue;
            }
        };
        let unit: String = match msg.body().deserialize::<String>() {
            Ok(u) => u,
            Err(_) => continue,
        };
        let unit = unit.trim_start_matches('/');
        if unit.starts_with(POOL_UNIT_PREFIX) && tx.send(unit.to_string()).await.is_err() {
            break; // receiver gone
        }
    }
    Ok(())
}

// ---------------------------------------------------------------------------
// Dispatch state
// ---------------------------------------------------------------------------

struct Dispatch {
    cfg: DispatchConfig,
    http: reqwest::Client,
    token: String,
    repo_map: HashMap<i64, String>,
    repo_map_tracker: RepoMapTracker,
    /// Launches THIS process attempted per handle.
    launches: HashMap<String, u32>,
    last_orphan_sweep: Option<Instant>,
    start: Instant,
    /// Rate-limited log timestamps (seconds since `start`) per message key.
    last_log: HashMap<String, u64>,
    /// Instances this process started; treated as unit-owned until systemd
    /// lists them (removed once a successful listing includes them).
    recently_started: HashSet<String>,
    /// Instances seen in the previous tick's listing.
    prev_instances: Vec<String>,
    /// Fallback stale-claim clock: instance → first-seen monotonic seconds.
    first_seen: HashMap<String, u64>,
    /// Runner id → seen count across orphan sweeps (in-memory grace).
    runner_seen: HashMap<String, u32>,
    /// Extra delay (seconds) for the next poll, from HTTP 429 Retry-After.
    next_backoff_secs: u64,
}

impl Dispatch {
    fn now_mono_secs(&self) -> u64 {
        self.start.elapsed().as_secs()
    }

    fn log_rate_limited(&mut self, key: &str, every_secs: u64, msg: String) {
        let now = self.now_mono_secs();
        match self.last_log.get(key) {
            Some(&last) if now.saturating_sub(last) < every_secs => {}
            _ => {
                self.last_log.insert(key.to_string(), now);
                eprintln!("fegies-ci: dispatch: {msg}");
            }
        }
    }

    /// Read and clear the backoff set by the last tick (0 if none).
    fn take_backoff(&mut self) -> u64 {
        std::mem::take(&mut self.next_backoff_secs)
    }

    fn note_retry_after_from_err(&mut self, err: &anyhow::Error) {
        let msg = format!("{err:#}");
        if let Some(rest) = msg.split("Retry-After ").nth(1) {
            if let Some(num) = rest
                .split('s')
                .next()
                .and_then(|s| s.trim().parse::<u64>().ok())
            {
                self.next_backoff_secs =
                    self.next_backoff_secs.max(num.min(MAX_BACKOFF_SECS));
            }
        }
    }

    async fn reconcile(&mut self, _tick: u64) {
        let units = list_pool_units().await;
        // MemAvailable unavailable → 0 MiB (admission blocked) but maintenance
        // sweeps keep running; never abort the whole tick.
        let host = host_info();

        // Jobs fetch failure: skip the tick entirely. Running admission against
        // an empty list would look like "all jobs vanished" and stop live units.
        let jobs = match fetch_jobs(&self.http, &self.cfg, &self.token).await {
            Ok(j) => j,
            Err(e) => {
                self.log_rate_limited(
                    "fetch-jobs",
                    30,
                    format!("error: cannot fetch jobs: {e:#}"),
                );
                self.note_retry_after_from_err(&e);
                return;
            }
        };

        // Repo map refresh on startup, periodically, or for unknown repo_ids.
        let unknown = unknown_repo_ids(&jobs, &self.repo_map);
        if self
            .repo_map_tracker
            .should_refresh(!unknown.is_empty(), DEFAULT_REPO_MAP_INTERVAL_TICKS)
        {
            match fetch_repo_map(&self.http, &self.cfg, &self.token).await {
                Ok(m) => {
                    // MERGE into the existing map; never replace it wholesale
                    // with a possibly-partial page.
                    merge_repo_map(&mut self.repo_map, &m);
                    self.repo_map_tracker.record_refresh(true);
                }
                Err(e) => {
                    self.repo_map_tracker.record_refresh(false);
                    self.log_rate_limited(
                        "repo-map-refresh",
                        60,
                        format!("warning: repo map refresh failed: {e:#}"),
                    );
                    self.note_retry_after_from_err(&e);
                }
            }
        }

        // Orphan runner listing (only when the sweep may run and units are valid).
        let sweep_due = match self.last_orphan_sweep {
            None => true,
            Some(t) => t.elapsed().as_secs() >= DEFAULT_ORPHAN_SWEEP_INTERVAL_SECS,
        };
        let mut runners = Vec::new();
        let mut runners_err = false;
        if sweep_due && units.is_some() {
            match fetch_runners(&self.http, &self.cfg, &self.token).await {
                Ok(r) => runners = r,
                Err(e) => {
                    self.log_rate_limited(
                        "fetch-runners",
                        60,
                        format!(
                            "warning: cannot list runners (orphan sweep skipped): {e:#}"
                        ),
                    );
                    self.note_retry_after_from_err(&e);
                    runners_err = true;
                }
            }
        }

        let now_secs = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map(|d| d.as_secs())
            .unwrap_or(0);
        let job_dirs = scan_job_dirs(&self.cfg.statedir, now_secs).unwrap_or_else(|e| {
            self.log_rate_limited(
                "scan-job-dirs",
                60,
                format!("warning: cannot scan job dirs: {e:#}"),
            );
            Vec::new()
        });

        let state = TickState {
            units,
            jobs,
            repo_map: self.repo_map.clone(),
            host,
            job_dirs,
            runners,
            last_orphan_sweep_secs: self
                .last_orphan_sweep
                .map(|t| now_secs.saturating_sub(t.elapsed().as_secs())),
            now_secs,
            recently_started: self.recently_started.iter().cloned().collect(),
            prev_instances: self.prev_instances.clone(),
            first_seen_secs: self.first_seen.clone(),
        };

        let outcome = plan(&self.cfg, &state, &mut self.launches, &mut self.runner_seen);

        // Update per-tick bookkeeping. A valid listing that includes an
        // instance means systemd now tracks it, so it no longer needs the
        // "just started" protection (if it is still listed, ownership holds
        // through the unit list itself).
        if state.units.is_some() {
            let seen: HashSet<&str> = outcome.instances_seen.iter().map(String::as_str).collect();
            self.recently_started.retain(|i| !seen.contains(i.as_str()));
        }
        self.prev_instances = outcome.instances_seen.clone();
        if state.units.is_some() {
            self.first_seen = outcome.next_first_seen.clone();
        }

        if !outcome.unknown_repo_ids.is_empty() {
            let ids: Vec<String> = outcome.unknown_repo_ids.iter().map(|i| i.to_string()).collect();
            self.log_rate_limited(
                "unknown-repo",
                60,
                format!("unknown repo_id(s) {}, skipping their job(s)", ids.join(",")),
            );
        }
        for skip in &outcome.cap_skips {
            let (key, msg) = match skip.reason {
                CapReason::RetryCap => (
                    format!("retry-cap-{}", skip.handle),
                    format!(
                        "handle {} hit maxLaunchesPerHandle ({}), skipping",
                        skip.handle, self.cfg.max_launches_per_handle
                    ),
                ),
                CapReason::RepoSlots => (
                    format!("repo-slots-{}", skip.repo),
                    format!("repo {} at slot cap, job {} queued", skip.repo, skip.handle),
                ),
                CapReason::MaxConcurrent => (
                    "max-concurrent".to_string(),
                    format!(
                        "global maxConcurrent {} reached, job {} queued",
                        self.cfg.max_concurrent, skip.handle
                    ),
                ),
                CapReason::MinFreeMem => (
                    "min-free-mem".to_string(),
                    format!(
                        "MemAvailable {} MiB below minFreeMiB {} MiB, job {} queued",
                        state.host.mem_avail_mib, self.cfg.min_free_mib, skip.handle
                    ),
                ),
                CapReason::RepoNotConfigured => (
                    format!("repo-unconfigured-{}", skip.repo),
                    format!(
                        "repo {} not configured in pool repos, skipping job {}",
                        skip.repo, skip.handle
                    ),
                ),
            };
            self.log_rate_limited(&key, 30, msg);
        }

        let mut started_instances: Vec<String> = Vec::new();
        for action in outcome.actions {
            if self.cfg.dry_run {
                eprintln!("fegies-ci: dispatch: [dry-run] {}", action.describe());
                // Count launch attempts even in dry-run so tests can observe caps.
                if let Action::StartUnit { instance } = &action {
                    if let Ok(inst) = Instance::parse(instance) {
                        *self.launches.entry(inst.handle.clone()).or_insert(0) += 1;
                    }
                }
                continue;
            }
            match action {
                Action::StartUnit { instance } => match Instance::parse(&instance) {
                    Ok(inst) => {
                        // Count the attempt before doing anything, even on failure.
                        *self.launches.entry(inst.handle.clone()).or_insert(0) += 1;
                        match write_job_dir(&self.cfg.statedir, &self.cfg, &inst) {
                            Ok(_) => {
                                let unit = format!("{POOL_UNIT_PREFIX}{instance}.service");
                                match systemctl(&["start", &unit]).await {
                                    Ok(_) => {
                                        started_instances.push(instance.clone());
                                        eprintln!("fegies-ci: dispatch: started {unit}")
                                    }
                                    Err(e) => self.log_rate_limited(
                                        &format!("start-{instance}"),
                                        30,
                                        format!("error: cannot start {unit}: {e:#}"),
                                    ),
                                }
                            }
                            Err(e) => self.log_rate_limited(
                                &format!("write-jobdir-{instance}"),
                                30,
                                format!("error: cannot write job dir for {instance}: {e:#}"),
                            ),
                        }
                    }
                    Err(e) => eprintln!(
                        "fegies-ci: dispatch: error: invalid instance {instance}: {e:#}"
                    ),
                },
                Action::StopUnit { ref instance, .. } => {
                    let unit = format!("{POOL_UNIT_PREFIX}{instance}.service");
                    match systemctl(&["stop", &unit]).await {
                        Ok(_) => eprintln!("fegies-ci: dispatch: {}", action.describe()),
                        Err(e) => self.log_rate_limited(
                            &format!("stop-{instance}"),
                            30,
                            format!("error: cannot stop {unit}: {e:#}"),
                        ),
                    }
                }
                Action::DeleteRunner { ref id, ref name } => {
                    match delete_runner(&self.http, &self.cfg, &self.token, id).await {
                        Ok(()) => eprintln!("fegies-ci: dispatch: {}", action.describe()),
                        Err(e) => self.log_rate_limited(
                            &format!("delete-{id}"),
                            30,
                            format!("error: cannot delete orphan runner {name} (id={id}): {e:#}"),
                        ),
                    }
                }
                Action::RemoveJobDir { ref instance } => {
                    // Defense in depth: validate the instance name before any
                    // remove_dir_all, and never remove a symlink or non-dir.
                    if !is_valid_job_instance(instance) {
                        eprintln!(
                            "fegies-ci: dispatch: error: refusing to remove invalid job dir instance '{instance}'"
                        );
                        continue;
                    }
                    let dir = job_dir(&self.cfg.statedir, instance);
                    match std::fs::symlink_metadata(&dir) {
                        Ok(m) if m.file_type().is_symlink() || !m.file_type().is_dir() => {
                            eprintln!(
                                "fegies-ci: dispatch: warning: skipping non-directory job dir {}",
                                dir.display()
                            );
                            continue;
                        }
                        Ok(_) => {}
                        Err(e) if e.kind() == std::io::ErrorKind::NotFound => continue,
                        Err(e) => {
                            eprintln!(
                                "fegies-ci: dispatch: error: cannot inspect {}: {e}",
                                dir.display()
                            );
                            continue;
                        }
                    }
                    match std::fs::remove_dir_all(&dir) {
                        Ok(()) => eprintln!("fegies-ci: dispatch: {}", action.describe()),
                        Err(e) if e.kind() == std::io::ErrorKind::NotFound => {}
                        Err(e) => eprintln!(
                            "fegies-ci: dispatch: error: cannot remove {}: {e}",
                            dir.display()
                        ),
                    }
                }
            }
        }
        for instance in started_instances {
            self.recently_started.insert(instance);
        }
        if sweep_due && !runners_err {
            // Sweep completed; back off for the interval. (On error, leave the
            // timestamp alone so the sweep is retried next tick.)
            self.last_orphan_sweep = Some(Instant::now());
        }
    }
}

// ---------------------------------------------------------------------------
// Main
// ---------------------------------------------------------------------------

#[tokio::main(flavor = "current_thread")]
async fn main() {
    if let Err(e) = run().await {
        eprintln!("fegies-ci: dispatch: {e:#}");
        std::process::exit(1);
    }
}

async fn run() -> Result<()> {
    let opts = parse_args()?;
    let cfg = load_dispatch_config(&opts.config)?;
    let cred_dir = resolve_credentials_dir(&opts)?;
    let token = read_credential_trimmed(&cred_dir, &cfg.dispatch_token_credential)?;
    let http = reqwest::Client::builder()
        .timeout(Duration::from_secs(20))
        .build()
        .context("cannot build HTTP client")?;

    eprintln!(
        "fegies-ci: dispatch: starting (org={}, labels=[{}], repos=[{}], maxConcurrent={}, poll={}s, dryRun={})",
        cfg.org,
        cfg.labels.join(","),
        cfg.repos.iter().map(|r| format!("{}:{}", r.name, r.slots)).collect::<Vec<_>>().join(","),
        cfg.max_concurrent,
        cfg.poll_interval_secs,
        cfg.dry_run
    );

    let (tx, mut rx) = tokio::sync::mpsc::channel::<String>(64);
    spawn_dbus_watcher(tx);

    let mut d = Dispatch {
        cfg,
        http,
        token,
        repo_map: HashMap::new(),
        repo_map_tracker: RepoMapTracker::default(),
        launches: HashMap::new(),
        last_orphan_sweep: None,
        start: Instant::now(),
        last_log: HashMap::new(),
        recently_started: HashSet::new(),
        prev_instances: Vec::new(),
        first_seen: HashMap::new(),
        runner_seen: HashMap::new(),
        next_backoff_secs: 0,
    };

    let base_poll = Duration::from_secs(d.cfg.poll_interval_secs);
    let mut tick: u64 = 0;
    loop {
        // Backoff from a previous HTTP 429 `Retry-After`: sleep longer than
        // the base poll interval (bounded by MAX_BACKOFF_SECS).
        let extra = d.take_backoff();
        let poll = if extra > 0 {
            base_poll + Duration::from_secs(extra.min(MAX_BACKOFF_SECS))
        } else {
            base_poll
        };
        tokio::select! {
            _ = tokio::time::sleep(poll) => {}
            Some(_unit) = rx.recv() => {}
        }
        // Coalesce/drain any signals arriving in the next ~150 ms.
        let deadline = tokio::time::Instant::now() + Duration::from_millis(COALESCE_MS);
        loop {
            match tokio::time::timeout_at(deadline, rx.recv()).await {
                Ok(Some(_)) => continue,
                Ok(None) => break,
                Err(_) => break,
            }
        }
        tick += 1;
        d.reconcile(tick).await;
    }
}
