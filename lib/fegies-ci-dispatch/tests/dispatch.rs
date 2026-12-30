use fegies_ci_dispatch::dispatch::*;
use fegies_ci_dispatch::*;
use std::collections::HashMap;
use std::net::TcpListener;
use std::path::PathBuf;
use std::sync::{Arc, Mutex};
use std::thread;

fn tmpdir(name: &str) -> PathBuf {
    let d = std::env::temp_dir().join(format!("fegies-ci-dispatch-test-{}-{}", name, std::process::id()));
    let _ = std::fs::remove_dir_all(&d);
    std::fs::create_dir_all(&d).unwrap();
    d
}

const TEMPLATE: &str = r#"{
  "repo": "ignored",
  "handle": "ignored",
  "forgejoUrl": "https://gitea.example.test",
  "org": "fegies",
  "credentials": {"runnerToken": "runner-token", "cacheSecret": "cache-secret"},
  "image": {
    "squashfs": "/nix/store/aaa-system.squashfs",
    "kernel": "/nix/store/bbb-kernel/bzImage",
    "initrd": "/nix/store/ccc-initrd/initrd",
    "kernelParams": "/nix/store/ddd-kernel-params"
  },
  "cpus": 4,
  "memory": 2048
}"#;

fn config_json(extra: &str) -> String {
    // `extra` is a comma-prefixed list of additional top-level fields.
    let tail = if extra.is_empty() {
        String::new()
    } else {
        format!(",{}", extra.trim_start_matches(','))
    };
    format!(
        r#"{{
  "forgejoUrl": "http://127.0.0.1:1",
  "org": "fegies",
  "labels": ["nixos-kvm:host", "nixos-kvm"],
  "repos": [{{"name": "alpha", "slots": 1}}, {{"name": "beta", "slots": 2}}],
  "jobTemplate": {TEMPLATE}{tail}
}}"#
    )
}

fn cfg_default() -> DispatchConfig {
    let txt = config_json("");
    let f: DispatchConfigFile = serde_json::from_str(&txt).unwrap();
    f.validate().unwrap()
}

fn host() -> HostInfo {
    HostInfo { uptime_secs: 10_000, mem_avail_mib: 50_000 }
}

fn job(id: i64, handle: &str, repo_id: i64, status: &str, labels: &[&str]) -> JobRow {
    JobRow {
        id,
        attempt: 1,
        handle: handle.to_string(),
        repo_id,
        runs_on: Some(labels.iter().map(|s| s.to_string()).collect()),
        status: status.to_string(),
        task_id: 0,
    }
}

fn repo_map() -> HashMap<i64, String> {
    HashMap::from([(1, "alpha".to_string()), (2, "beta".to_string())])
}

fn unit(instance: &str, state: &str, start_mono_us: Option<u64>) -> UnitInfo {
    let inst = Instance::parse(instance).unwrap();
    UnitInfo {
        instance: instance.to_string(),
        repo: inst.repo,
        handle: inst.handle,
        active_state: state.to_string(),
        start_mono_us,
    }
}

fn base_state() -> TickState {
    TickState {
        units: Some(vec![]),
        jobs: vec![],
        repo_map: repo_map(),
        host: host(),
        job_dirs: vec![],
        runners: vec![],
        last_orphan_sweep_secs: None,
        now_secs: 10_000,
        recently_started: vec![],
        prev_instances: vec![],
        first_seen_secs: HashMap::new(),
    }
}

/// Call `plan` with a fresh seen-once map (most legacy tests).
fn plan_(
    cfg: &DispatchConfig,
    st: &TickState,
    launches: &mut HashMap<LaunchKey, u32>,
) -> PlanOutcome {
    let mut seen = HashMap::new();
    plan(cfg, st, launches, &mut seen)
}

fn starts(actions: &[Action]) -> Vec<String> {
    actions
        .iter()
        .filter_map(|a| match a {
            Action::StartUnit { instance } => Some(instance.clone()),
            _ => None,
        })
        .collect()
}

// ---------------------------------------------------------------------------
// Config / parsing
// ---------------------------------------------------------------------------

#[test]
fn config_parses_defaults_and_normalizes_labels() {
    let cfg = cfg_default();
    assert_eq!(cfg.labels, vec!["nixos-kvm"]);
    assert_eq!(cfg.max_concurrent, 3); // sum of repo slots
    assert_eq!(cfg.poll_interval_secs, 10);
    assert_eq!(cfg.claim_timeout_secs, 60);
    assert_eq!(cfg.disk_grace_secs, 120);
    assert_eq!(cfg.min_free_mib, 1024);
    assert_eq!(cfg.max_launches_per_handle, 3);
    assert_eq!(cfg.dispatch_token_credential, "fegies-ci-dispatch-token");
    assert_eq!(cfg.statedir, PathBuf::from(DEFAULT_STATEDIR));
    assert!(!cfg.dry_run);
    assert_eq!(cfg.org, "fegies");
    assert_eq!(cfg.job_template.forgejo_url, "https://gitea.example.test");
}

#[test]
fn config_explicit_overrides_and_validation() {
    let txt = config_json(
        r#", "maxConcurrent": 1, "pollIntervalSecs": 5, "claimTimeoutSecs": 30,
        "diskGraceSecs": 60, "minFreeMiB": 2048, "maxLaunchesPerHandle": 2,
        "dispatchTokenCredential": "tok", "dryRun": true, "statedir": "/tmp/x""#,
    );
    // The template object is embedded last; extra fields are placed after it.
    let f: DispatchConfigFile = serde_json::from_str(&txt).unwrap();
    let c = f.validate().unwrap();
    assert_eq!(c.max_concurrent, 1);
    assert_eq!(c.poll_interval_secs, 5);
    assert_eq!(c.claim_timeout_secs, 30);
    assert_eq!(c.disk_grace_secs, 60);
    assert_eq!(c.min_free_mib, 2048);
    assert_eq!(c.max_launches_per_handle, 2);
    assert_eq!(c.dispatch_token_credential, "tok");
    assert!(c.dry_run);
    assert_eq!(c.statedir, PathBuf::from("/tmp/x"));

    // zero slots / duplicate repos / empty repos are rejected
    for bad in [
        r#""repos": [{"name": "a", "slots": 0}]"#,
        r#""repos": [{"name": "a", "slots": 1}, {"name": "a", "slots": 2}]"#,
        r#""repos": []"#,
        r#""repos": [{"name": "bad name", "slots": 1}]"#,
    ] {
        let base = config_json("");
        let t = base.replace(
            r#""repos": [{"name": "alpha", "slots": 1}, {"name": "beta", "slots": 2}]"#,
            bad,
        );
        assert_ne!(t, base, "replace did not apply for {bad}");
        let f: DispatchConfigFile = serde_json::from_str(&t).unwrap();
        assert!(f.validate().is_err(), "expected error for {bad}");
    }
}

#[test]
fn bare_label_strips_backend() {
    assert_eq!(bare_label("nixos-kvm:host"), "nixos-kvm");
    assert_eq!(bare_label("nixos-kvm"), "nixos-kvm");
    assert_eq!(bare_label("a:b:c"), "a");
}

#[test]
fn parse_jobs_response_shapes() {
    assert!(parse_jobs_response("null").unwrap().is_empty());
    assert!(parse_jobs_response("[]").unwrap().is_empty());
    let rows = parse_jobs_response(
        r#"[{"id":1,"attempt":2,"handle":"h-1","repo_id":7,"runs_on":["nixos-kvm"],"status":"waiting","task_id":9}]"#,
    )
    .unwrap();
    assert_eq!(rows[0].id, 1);
    assert_eq!(rows[0].attempt, 2);
    assert_eq!(rows[0].handle, "h-1");
    assert_eq!(rows[0].repo_id, 7);
    assert_eq!(rows[0].runs_on.as_deref(), Some(&["nixos-kvm".to_string()][..]));
    assert_eq!(rows[0].status, "waiting");
    assert_eq!(rows[0].task_id, 9);
    // wrapped form tolerated
    let wrapped = parse_jobs_response(r#"{"jobs":[{"id":2,"handle":"h","status":"running"}]}"#).unwrap();
    assert_eq!(wrapped.len(), 1);
    assert!(parse_jobs_response("{\"foo\": 1}").is_err());
    assert!(parse_jobs_response("nonsense").is_err());
}

#[test]
fn parse_repos_and_runners_shapes() {
    let repos = parse_repos_page(
        r#"[{"id":1,"name":"alpha"},{"id":"x","name":"skip"},{"name":"noid"},{"id":2,"name":"beta"}]"#,
    )
    .unwrap();
    assert_eq!(repos, vec![(1, "alpha".to_string()), (2, "beta".to_string())]);
    assert!(parse_repos_page(r#"{"data":[{"id":3,"name":"gamma"}]}"#).unwrap().len() == 1);

    let runners = parse_runners_response(
        r#"[{"id":7,"name":"fegies-ci-alpha-h1","ephemeral":true},{"id":8,"name":"other","ephemeral":false}]"#,
    )
    .unwrap();
    assert_eq!(runners.len(), 2);
    assert_eq!(runners[0].id_string().as_deref(), Some("7"));
    assert!(runners[0].ephemeral);
    let wrapped = parse_runners_response(r#"{"entries":[{"id":"9","name":"fegies-ci-a-b"}]}"#).unwrap();
    assert_eq!(wrapped[0].id_string().as_deref(), Some("9"));
    let wrapped2 = parse_runners_response(r#"{"data":[{"id":10,"name":"fegies-ci-a-b"}]}"#).unwrap();
    assert_eq!(wrapped2[0].id_string().as_deref(), Some("10"));
}

fn unit_row(name: &str, load_state: &str, active_state: &str, unit_path: &str) -> UnitRow {
    UnitRow {
        name: name.to_string(),
        load_state: load_state.to_string(),
        active_state: active_state.to_string(),
        unit_path: unit_path.to_string(),
    }
}

#[test]
fn list_units_rows_map_to_pool_units() {
    let path1 = "/org/freedesktop/systemd1/unit/fegies_2dci_2dpool_40alpha_2eh_2d1_2eservice";
    let path2 = "/org/freedesktop/systemd1/unit/fegies_2dci_2dpool_40alpha_2eh_2d2_2eservice";
    let path4 = "/org/freedesktop/systemd1/unit/fegies_2dci_2dpool_40beta_2eh_2d4_2eservice";
    let rows = vec![
        unit_row("fegies-ci-pool@alpha.h-1.service", "loaded", "active", path1),
        unit_row("fegies-ci-pool@alpha.h-2.service", "loaded", "failed", path2),
        unit_row("other@alpha.h.service", "loaded", "active", "/org/other"),
        unit_row("fegies-ci-pool@bogus.service", "loaded", "active", "/org/bogus"),
        unit_row("fegies-ci-pool@beta.h-3.service", "masked", "inactive", "/org/masked"),
        unit_row("fegies-ci-pool@beta.h-4.service", "not-found", "activating", path4),
    ];
    let timestamps = HashMap::from([
        (path1.to_string(), 123_456_000u64),
        (path2.to_string(), 0u64),
        // path4 absent → None
    ]);
    let units = pool_units_from_rows(&rows, &timestamps);
    let instances: Vec<&str> = units.iter().map(|u| u.instance.as_str()).collect();
    assert_eq!(instances, vec!["alpha.h-1", "alpha.h-2", "beta.h-4"]);

    let u = &units[0];
    assert_eq!(u.repo, "alpha");
    assert_eq!(u.handle, "h-1");
    assert_eq!(u.active_state, "active");
    assert_eq!(u.start_mono_us, Some(123_456_000));
    assert!(u.is_live());

    let f = &units[1];
    assert_eq!(f.repo, "alpha");
    assert_eq!(f.handle, "h-2");
    assert_eq!(f.active_state, "failed");
    assert_eq!(f.start_mono_us, None); // monotonic 0 → unknown
    assert!(!f.is_live());

    let d = &units[2];
    assert_eq!(d.active_state, "activating");
    assert_eq!(d.start_mono_us, None); // missing timestamp → None
    assert!(d.is_live());
}

#[test]
fn mem_available_parsing() {
    let meminfo = "MemTotal:       16316856 kB\nMemFree:         1234567 kB\nMemAvailable:   12000000 kB\n";
    assert_eq!(parse_mem_available_mib(meminfo), Some(12000000 / 1024));
    assert_eq!(parse_mem_available_mib("MemFree: 1 kB\n"), None);
}

#[test]
fn render_job_config_fills_fields() {
    let cfg = cfg_default();
    let inst = Instance::parse("beta.abc-123").unwrap();
    let job = render_job_config(&cfg, &inst);
    assert_eq!(job.repo, "beta");
    assert_eq!(job.handle, "abc-123");
    assert_eq!(job.runner_name(), "fegies-ci-beta-abc-123");
    assert_eq!(job.org, "fegies");
    assert_eq!(job.forgejo_url, "https://gitea.example.test");
    assert_eq!(job.cpus, 4);
}

// ---------------------------------------------------------------------------
// Decision table
// ---------------------------------------------------------------------------

#[test]
fn label_subset_matching() {
    let configured: Vec<String> = vec!["nixos-kvm".to_string()];
    assert!(labels_match(&["nixos-kvm".to_string()], &configured));
    assert!(labels_match(&["nixos-kvm:host".to_string()], &configured));
    assert!(labels_match(&["nixos-kvm".to_string()], &vec!["nixos-kvm:host".to_string()]));
    assert!(!labels_match(&["other".to_string()], &configured));
    assert!(!labels_match(&["nixos-kvm".to_string(), "extra".to_string()], &configured));
    // Empty runs_on is the empty set: a subset of any label set → matches.
    assert!(labels_match(&[], &configured));
    assert!(labels_match(&[], &vec![]));

    let cfg = cfg_default();
    let mut st = base_state();
    st.jobs = vec![
        job(1, "h-match", 1, "waiting", &["nixos-kvm:host"]),
        job(2, "h-nomatch", 1, "waiting", &["other"]),
        job(3, "h-running", 1, "running", &["nixos-kvm"]),
        job(4, "h-empty", 1, "waiting", &[]),
        job(5, "h-missing", 2, "waiting", &[]), // runs_on null/None
    ];
    st.jobs[4].runs_on = None;
    let mut launches = HashMap::new();
    let out = plan_(&cfg, &st, &mut launches);
    // Waiting jobs whose labels match (incl. empty/None runs_on) are admitted.
    assert_eq!(starts(&out.actions), vec!["alpha.h-match", "beta.h-missing"]);
    assert!(out.running_handles.contains("h-running"));

    // Non-running statuses (cancelled/completed/blocked/unknown) are NOT running.
    let mut st2 = base_state();
    st2.jobs = vec![
        job(1, "h-cancelled", 1, "cancelled", &["nixos-kvm"]),
        job(2, "h-completed", 1, "completed", &["nixos-kvm"]),
        job(3, "h-blocked", 1, "blocked", &["nixos-kvm"]),
        job(4, "h-weird", 1, "something-else", &["nixos-kvm"]),
    ];
    let out = plan_(&cfg, &st2, &mut HashMap::new());
    assert!(starts(&out.actions).is_empty());
    assert!(out.running_handles.is_empty(), "{:?}", out.running_handles);
    assert!(out.waiting_handles.is_empty());
    // A unit for one of those handles is treated as vanished (stop).
    let mut st3 = base_state();
    let start = (st3.host.uptime_secs - 5) * 1_000_000;
    st3.units = Some(vec![unit("alpha.h-completed", "active", Some(start))]);
    st3.jobs = vec![job(2, "h-completed", 1, "completed", &["nixos-kvm"])];
    let out = plan_(&cfg, &st3, &mut HashMap::new());
    assert!(out.actions.iter().any(|a| matches!(a, Action::StopUnit { instance, reason: StopReason::Vanished } if instance == "alpha.h-completed")));
}

#[test]
fn dedupe_by_handle_and_skip_when_unit_exists() {
    let cfg = cfg_default();
    // Same handle reported twice (e.g. attempt rows) → one launch.
    let mut st = base_state();
    st.jobs = vec![
        job(1, "dup", 1, "waiting", &["nixos-kvm"]),
        job(2, "dup", 1, "waiting", &["nixos-kvm"]),
    ];
    let mut launches = HashMap::new();
    let out = plan_(&cfg, &st, &mut launches);
    assert_eq!(starts(&out.actions), vec!["alpha.dup"]);

    // Existing active unit for the handle → no launch; counting uses that unit.
    let mut st = base_state();
    st.units = Some(vec![unit("alpha.h1", "active", Some(9_999_000_000))]);
    st.jobs = vec![job(1, "h1", 1, "waiting", &["nixos-kvm"])];
    let out = plan_(&cfg, &st, &mut HashMap::new());
    assert!(starts(&out.actions).is_empty());
    assert!(out.cap_skips.is_empty());
    // alpha has 1 slot already filled by h1 → a different handle in alpha is capped.
    st.jobs.push(job(2, "h2", 1, "waiting", &["nixos-kvm"]));
    let out = plan_(&cfg, &st, &mut HashMap::new());
    assert!(starts(&out.actions).is_empty());
    assert!(out
        .cap_skips
        .iter()
        .any(|s| s.handle == "h2" && s.reason == CapReason::RepoSlots));
}

#[test]
fn per_repo_slots_and_global_cap() {
    let cfg = cfg_default(); // alpha 1, beta 2, maxConcurrent 3
    let mut st = base_state();
    st.jobs = vec![
        job(1, "a1", 1, "waiting", &["nixos-kvm"]),
        job(2, "a2", 1, "waiting", &["nixos-kvm"]),
        job(3, "b1", 2, "waiting", &["nixos-kvm"]),
        job(4, "b2", 2, "waiting", &["nixos-kvm"]),
        job(5, "b3", 2, "waiting", &["nixos-kvm"]),
    ];
    let out = plan_(&cfg, &st, &mut HashMap::new());
    assert_eq!(starts(&out.actions), vec!["alpha.a1", "beta.b1", "beta.b2"]);
    // a2 skipped by repo slots; b3 skipped by repo slots.
    assert!(out
        .cap_skips
        .iter()
        .any(|s| s.handle == "a2" && s.reason == CapReason::RepoSlots));

    // Global cap lower than sum of slots.
    let txt = config_json(r#", "maxConcurrent": 2"#);
    let c = serde_json::from_str::<DispatchConfigFile>(&txt).unwrap().validate().unwrap();
    let out = plan_(&c, &st, &mut HashMap::new());
    assert_eq!(starts(&out.actions), vec!["alpha.a1", "beta.b1"]);
    assert!(out
        .cap_skips
        .iter()
        .any(|s| s.reason == CapReason::MaxConcurrent));

    // Existing live units consume capacity: alpha has 1 live → no alpha launch.
    // The unit must belong to a job in the list (running), otherwise it is treated
    // as a vanished job and stopped/uncounted.
    st.units = Some(vec![unit("alpha.existing", "active", Some(9_999_000_000))]);
    st.jobs.push(job(6, "existing", 1, "running", &["nixos-kvm"]));
    let out = plan_(&cfg, &st, &mut HashMap::new());
    assert_eq!(starts(&out.actions), vec!["beta.b1", "beta.b2"]);
}

#[test]
fn mem_available_gate() {
    let cfg = cfg_default();
    let mut st = base_state();
    st.host.mem_avail_mib = 1023;
    st.jobs = vec![job(1, "a1", 1, "waiting", &["nixos-kvm"])];
    let out = plan_(&cfg, &st, &mut HashMap::new());
    assert!(starts(&out.actions).is_empty());
    assert!(out
        .cap_skips
        .iter()
        .any(|s| s.reason == CapReason::MinFreeMem));

    st.host.mem_avail_mib = 1024;
    let out = plan_(&cfg, &st, &mut HashMap::new());
    assert_eq!(starts(&out.actions), vec!["alpha.a1"]);
}

#[test]
fn stale_claim_stopped_and_uncounted() {
    let cfg = cfg_default(); // claim timeout 60s, alpha 1 slot
    let mut st = base_state();
    // Unit started 100s ago (uptime 10_000s); handle still waiting → stale.
    let start = (st.host.uptime_secs - 100) * 1_000_000;
    st.units = Some(vec![unit("alpha.stale", "active", Some(start))]);
    st.jobs = vec![
        job(1, "stale", 1, "waiting", &["nixos-kvm"]),
        job(2, "fresh", 1, "waiting", &["nixos-kvm"]),
    ];
    let out = plan_(&cfg, &st, &mut HashMap::new());
    // Only the stale unit is stopped; the stale handle itself is not relaunched
    // in the same tick (the stop must complete first). The stale unit is not
    // counted, so the freed alpha slot admits the next handle in input order.
    assert_eq!(
        out.actions,
        vec![
            Action::StartUnit { instance: "alpha.fresh".into() },
            Action::StopUnit { instance: "alpha.stale".into(), reason: StopReason::StaleClaim },
        ]
    );
    assert_eq!(starts(&out.actions), vec!["alpha.fresh"]);
    // Next tick: only "fresh" remains while the stale unit is still listed →
    // the stale unit's handle vanished, so the unit is stopped and uncounted,
    // freeing alpha's slot for "fresh".
    st.jobs.retain(|j| j.handle == "fresh");
    let out = plan_(&cfg, &st, &mut HashMap::new());
    assert_eq!(starts(&out.actions), vec!["alpha.fresh"]);
    assert!(out
        .actions
        .iter()
        .any(|a| matches!(a, Action::StopUnit { instance, reason: StopReason::Vanished } if instance == "alpha.stale")));

    // Fresh unit (started 10s ago) is live and counted → alpha full, no stop.
    let mut st2 = base_state();
    let start = (st2.host.uptime_secs - 10) * 1_000_000;
    st2.units = Some(vec![unit("alpha.booting", "activating", Some(start))]);
    st2.jobs = vec![
        job(1, "booting", 1, "waiting", &["nixos-kvm"]),
        job(2, "other", 1, "waiting", &["nixos-kvm"]),
    ];
    let out = plan_(&cfg, &st2, &mut HashMap::new());
    assert!(starts(&out.actions).is_empty());
    assert!(!out.actions.iter().any(|a| matches!(a, Action::StopUnit { .. })));
}

#[test]
fn vanished_job_stops_unit() {
    let cfg = cfg_default();
    let mut st = base_state();
    let start = (st.host.uptime_secs - 5) * 1_000_000;
    st.units = Some(vec![unit("alpha.gone", "active", Some(start))]);
    st.jobs = vec![]; // job vanished entirely
    let mut launches = HashMap::from([(("alpha".to_string(), "gone".to_string()), 1u32)]);
    let out = plan_(&cfg, &st, &mut launches);
    assert!(out
        .actions
        .iter()
        .any(|a| matches!(a, Action::StopUnit { instance, reason: StopReason::Vanished } if instance == "alpha.gone")));
    // Stopped-but-not-vanished (failed unit) is not stopped again.
    let mut st2 = base_state();
    st2.units = Some(vec![unit("alpha.dead", "failed", Some(start))]);
    let out = plan_(&cfg, &st2, &mut HashMap::new());
    assert!(!out.actions.iter().any(|a| matches!(a, Action::StopUnit { .. })));
}

#[test]
fn relaunch_cap_and_relaunch_after_stopped_unit() {
    // maxLaunchesPerHandle 3, alpha 1.
    let txt = config_json(r#", "maxLaunchesPerHandle": 2"#);
    let cfg = serde_json::from_str::<DispatchConfigFile>(&txt).unwrap().validate().unwrap();
    let mut st = base_state();
    st.jobs = vec![job(1, "h", 1, "waiting", &["nixos-kvm"])];

    // First launch.
    let key = ("alpha".to_string(), "h".to_string());
    let mut launches = HashMap::new();
    let out = plan_(&cfg, &st, &mut launches);
    assert_eq!(starts(&out.actions), vec!["alpha.h"]);
    *launches.entry(key.clone()).or_insert(0) += 1;
    // The unit now exists and is failed → relaunch allowed (attempt 2).
    st.units = Some(vec![unit("alpha.h", "failed", Some(9_999_000_000))]);
    let out = plan_(&cfg, &st, &mut launches);
    assert_eq!(starts(&out.actions), vec!["alpha.h"]);
    *launches.entry(key.clone()).or_insert(0) += 1;
    // Third time: cap reached.
    let out = plan_(&cfg, &st, &mut launches);
    assert!(starts(&out.actions).is_empty());
    assert!(out
        .cap_skips
        .iter()
        .any(|s| s.handle == "h" && s.reason == CapReason::RetryCap));
    // Launch record dropped once the (repo, handle) leaves waiting+running
    // and has no unit → cap resets when the same handle returns.
    st.units = Some(vec![]);
    st.jobs = vec![];
    plan_(&cfg, &st, &mut launches);
    assert!(!launches.contains_key(&key));
    // A handle returns on a new job: its count starts fresh.
    st.jobs = vec![job(2, "h", 1, "waiting", &["nixos-kvm"])];
    let out = plan_(&cfg, &st, &mut launches);
    assert_eq!(starts(&out.actions), vec!["alpha.h"]);
}

#[test]
fn launch_retry_budget_is_keyed_by_repo_and_handle() {
    // maxLaunchesPerHandle 1, alpha 1 slot, beta 2 slots.
    let txt = config_json(r#", "maxLaunchesPerHandle": 1"#);
    let cfg = serde_json::from_str::<DispatchConfigFile>(&txt).unwrap().validate().unwrap();
    let mut st = base_state();
    st.jobs = vec![
        job(1, "shared", 1, "waiting", &["nixos-kvm"]),
        job(2, "shared", 2, "waiting", &["nixos-kvm"]),
    ];
    let key_a = ("alpha".to_string(), "shared".to_string());
    let key_b = ("beta".to_string(), "shared".to_string());
    // Repo alpha already spent its whole retry budget on "shared".
    let mut launches = HashMap::from([(key_a.clone(), 1u32)]);
    let out = plan_(&cfg, &st, &mut launches);
    // Alpha is capped, but beta's job has the same handle in a different repo:
    // its own (repo, handle) key is fresh, so beta launches.
    assert!(out
        .cap_skips
        .iter()
        .any(|s| s.repo == "alpha" && s.handle == "shared" && s.reason == CapReason::RetryCap));
    assert_eq!(starts(&out.actions), vec!["beta.shared"]);
    // Beta's count is not initialized by plan (the dispatcher records it on
    // launch); record it and confirm beta is then capped on its own budget.
    *launches.entry(key_b.clone()).or_insert(0) += 1;
    st.jobs = vec![job(2, "shared", 2, "waiting", &["nixos-kvm"])];
    let out = plan_(&cfg, &st, &mut launches);
    assert!(starts(&out.actions).is_empty());
    assert!(out
        .cap_skips
        .iter()
        .any(|s| s.repo == "beta" && s.handle == "shared" && s.reason == CapReason::RetryCap));
    // Alpha's job vanished from the job list → its launch count is dropped.
    assert!(!launches.contains_key(&key_a));
    assert!(launches.contains_key(&key_b));
    // Alpha's handle returns with a fresh job: the vanished count was dropped,
    // so alpha can launch again while beta's same-handle count is untouched.
    st.jobs = vec![job(3, "shared", 1, "waiting", &["nixos-kvm"])];
    let out = plan_(&cfg, &st, &mut launches);
    assert_eq!(starts(&out.actions), vec!["alpha.shared"]);
}

#[test]
fn unknown_repo_id_reported_and_skipped() {
    let cfg = cfg_default();
    let mut st = base_state();
    st.jobs = vec![job(1, "mystery", 99, "waiting", &["nixos-kvm"])];
    let out = plan_(&cfg, &st, &mut HashMap::new());
    assert!(starts(&out.actions).is_empty());
    assert_eq!(out.unknown_repo_ids, vec![99]);

    let mut tr = RepoMapTracker::default();
    // First call (startup) always refreshes; a refresh resets the counter to
    // 0, so periodic refreshes are exactly `period` ticks apart (not
    // `period - 1` as the old reset-to-1 behaviour produced).
    assert!(tr.should_refresh(false, 10)); // startup (call 0)
    let mut refreshed_at = vec![];
    for k in 1..=30 {
        if tr.should_refresh(false, 10) {
            refreshed_at.push(k);
        }
    }
    assert_eq!(refreshed_at, vec![11, 22]);
    // Unknown repo id forces an immediate refresh.
    assert!(tr.should_refresh(true, 10));
    assert!(!tr.should_refresh(false, 10));
    assert!(tr.should_refresh(true, 10)); // unknown again forces again
}

#[test]
fn repo_map_tracker_refresh_period_is_exact() {
    let mut tr = RepoMapTracker::default();
    assert!(tr.should_refresh(false, 10)); // startup
    let mut refreshed_at = vec![];
    for k in 1..=25 {
        if tr.should_refresh(false, 10) {
            refreshed_at.push(k);
        }
    }
    assert_eq!(refreshed_at, vec![11, 22]);
    // Failed refresh: unknown id ignored until the next period is due.
    let mut tr = RepoMapTracker::default();
    assert!(tr.should_refresh(false, 4)); // startup
    tr.record_refresh(false);
    // Unknown-id refreshes are suppressed while failing until the regular
    // period (4 ticks) is due; print the sequence for clarity.
    let calls: Vec<bool> = (0..8).map(|_| tr.should_refresh(true, 4)).collect();
    assert_eq!(calls, vec![false, false, false, false, true, false, false, false], "{calls:?}");
    tr.record_refresh(true);
    assert!(tr.should_refresh(true, 4), "unknown not retried after success");
}

#[test]
fn orphan_runner_sweep_policy() {
    let cfg = cfg_default();
    let mut st = base_state();
    st.units = Some(vec![
        unit("alpha.live", "active", Some(9_999_000_000)),
        unit("beta.waiting-unit", "failed", Some(9_999_000_000)),
    ]);
    st.jobs = vec![
        job(1, "live", 1, "waiting", &["nixos-kvm"]),
        job(2, "waiting-unit", 2, "waiting", &["nixos-kvm"]),
        job(3, "running-h", 2, "running", &["nixos-kvm"]),
    ];
    st.job_dirs = vec![JobDirInfo {
        instance: "alpha.live".into(),
        runner_id: Some("11".into()),
        age_secs: 5,
    }];
    st.runners = vec![
        // owned by live job dir (runner.id 11) → keep
        RunnerRow { id: Some(serde_json::json!(11)), name: "fegies-ci-alpha-live".into(), ephemeral: true },
        // waiting handle suffix → keep
        RunnerRow { id: Some(serde_json::json!(12)), name: "fegies-ci-beta-waiting-unit".into(), ephemeral: true },
        // running handle suffix → keep
        RunnerRow { id: Some(serde_json::json!(13)), name: "fegies-ci-beta-running-h".into(), ephemeral: true },
        // not ephemeral → keep
        RunnerRow { id: Some(serde_json::json!(14)), name: "fegies-ci-alpha-ghost".into(), ephemeral: false },
        // wrong prefix → keep
        RunnerRow { id: Some(serde_json::json!(15)), name: "other-ghost".into(), ephemeral: true },
        // orphan: ephemeral, fegies-ci-* prefix, no owner/handle → delete
        RunnerRow { id: Some(serde_json::json!(16)), name: "fegies-ci-alpha-ghost".into(), ephemeral: true },
        // orphan in a dash-containing repo name: no live job dir, handle absent → delete
        RunnerRow { id: Some(serde_json::json!(17)), name: "fegies-ci-my-repo-oldhandle".into(), ephemeral: true },
    ];
    // Sweep 1: runners 16/17 are not yet positively identified as orphans
    // (no dead job dir, not seen in a previous sweep) → grace keeps them.
    let mut seen = HashMap::new();
    let out = plan(&cfg, &st, &mut HashMap::new(), &mut seen);
    assert!(!out.actions.iter().any(|a| matches!(a, Action::DeleteRunner { .. })));
    assert!(out.orphan_sweep_ran);
    assert!(seen.get(&"16".to_string()).copied().unwrap_or(0) >= 1);
    assert!(seen.get(&"17".to_string()).copied().unwrap_or(0) >= 1);
    assert!(!seen.contains_key("11")); // owned runners never enter the seen map
    // Sweep 2: now seen in an earlier sweep → deleted.
    let out = plan(&cfg, &st, &mut HashMap::new(), &mut seen);
    let deleted: Vec<String> = out
        .actions
        .iter()
        .filter_map(|a| match a {
            Action::DeleteRunner { id, .. } => Some(id.clone()),
            _ => None,
        })
        .collect();
    assert_eq!(deleted, vec!["16", "17"]);

    // Positive orphan identification: a dead job dir (instance not listed as a
    // unit, older than grace, carrying runner.id) deletes on the FIRST sweep.
    let mut st_dead = st.clone();
    st_dead.job_dirs.push(JobDirInfo {
        instance: "alpha.dead".into(),
        runner_id: Some("16".into()),
        age_secs: 999,
    });
    st_dead.runners = vec![RunnerRow {
        id: Some(serde_json::json!(16)),
        name: "fegies-ci-alpha-ghost".into(),
        ephemeral: true,
    }];
    let mut seen_dead = HashMap::new();
    let out = plan(&cfg, &st_dead, &mut HashMap::new(), &mut seen_dead);
    assert!(out.actions.iter().any(|a| matches!(a, Action::DeleteRunner { id, .. } if id == "16")));

    // Rate-limit: sweep skipped when last sweep < 30s ago.
    let mut st_recent = st.clone();
    st_recent.last_orphan_sweep_secs = Some(st_recent.now_secs - 10);
    let mut seen_recent = HashMap::from([("16".to_string(), 1u32), ("17".to_string(), 1u32)]);
    let out = plan(&cfg, &st_recent, &mut HashMap::new(), &mut seen_recent);
    assert!(!out.orphan_sweep_ran);
    assert!(!out.actions.iter().any(|a| matches!(a, Action::DeleteRunner { .. })));
    st_recent.last_orphan_sweep_secs = Some(st_recent.now_secs - 31);
    let out = plan(&cfg, &st_recent, &mut HashMap::new(), &mut seen_recent);
    assert_eq!(out.actions.iter().filter(|a| matches!(a, Action::DeleteRunner { .. })).count(), 2);

    // Unit list unavailable → skip the sweep entirely (never delete blind).
    let mut st_nounits = st.clone();
    st_nounits.units = None;
    let mut seen_nounits = HashMap::from([("16".to_string(), 5u32), ("17".to_string(), 5u32)]);
    let out = plan(&cfg, &st_nounits, &mut HashMap::new(), &mut seen_nounits);
    assert!(!out.orphan_sweep_ran);
    assert!(!out.actions.iter().any(|a| matches!(a, Action::DeleteRunner { .. })));
    // The seen map is left untouched when no sweep ran.
    assert_eq!(seen_nounits.get("16"), Some(&5));

    // Runner whose handle is only running: keep (handle match).
    let mut st_handle = base_state();
    st_handle.runners = vec![RunnerRow {
        id: Some(serde_json::json!(20)),
        name: "fegies-ci-alpha-h-running".into(),
        ephemeral: true,
    }];
    st_handle.jobs = vec![job(1, "h-running", 2, "running", &["nixos-kvm"])];
    let out = plan_(&cfg, &st_handle, &mut HashMap::new());
    assert!(out.actions.iter().all(|a| !matches!(a, Action::DeleteRunner { .. })));

    // Exact runner-name matching: only `fegies-ci-<repo>-<handle>` matches a
    // known (repo, handle) pair; a suffix from another repo does not, and
    // empty handles never match.
    assert!(runner_name_matches("fegies-ci-my-repo-h-1", "my-repo", "h-1"));
    assert!(!runner_name_matches("fegies-ci-my-repo-h-1", "my-repo", "h-2"));
    assert!(!runner_name_matches("fegies-ci-my-repo-h-1", "other", "h-1"));
    assert!(!runner_name_matches("fegies-ci-alpha-", "alpha", ""));
    assert!(!runner_name_matches("h-1", "alpha", "h-1"));
}

#[test]
fn orphan_sweep_requires_exact_repo_and_handle_runner_name() {
    let cfg = cfg_default();
    let mut st = base_state();
    // Handle "abc" is waiting in repo alpha.
    st.jobs = vec![job(1, "abc", 1, "waiting", &["nixos-kvm"])];
    st.units = Some(vec![]);
    let mut seen = HashMap::new();
    plan(&cfg, &st, &mut HashMap::new(), &mut seen);
    // First sweep: the exact expected name is protected (never enters seen).
    st.runners = vec![
        ghost_runner(60, "fegies-ci-alpha-abc"),
        ghost_runner(61, "fegies-ci-other-abc"),
    ];
    let mut seen = HashMap::from([("61".to_string(), 5u32)]);
    let out = plan(&cfg, &st, &mut HashMap::new(), &mut seen);
    assert!(!out.actions.iter().any(|a| matches!(a, Action::DeleteRunner { id, .. } if id == "60")));
    // A runner for a different repo that merely ends in the same handle is
    // NOT protected and (pre-seen) is deleted.
    assert!(out.actions.iter().any(|a| matches!(a, Action::DeleteRunner { id, .. } if id == "61")), "{:?}", out.actions);
    // Same for an owned instance with a matching handle but another repo.
    let mut st2 = base_state();
    st2.units = Some(vec![unit("beta.abc", "active", Some(9_999_000_000))]);
    st2.runners = vec![ghost_runner(62, "fegies-ci-other-abc")];
    let mut seen2 = HashMap::from([("62".to_string(), 5u32)]);
    let out = plan(&cfg, &st2, &mut HashMap::new(), &mut seen2);
    assert!(out.actions.iter().any(|a| matches!(a, Action::DeleteRunner { id, .. } if id == "62")));
}

#[test]
fn recently_started_entries_expire_after_ttl() {
    let mut map = HashMap::from([
        ("alpha.old".to_string(), 100u64),
        ("alpha.fresh".to_string(), 190u64),
    ]);
    // TTL 60s at t=200: alpha.old (age 100) expires, alpha.fresh (age 10) stays.
    let fresh = prune_recently_started(&mut map, 200, 60);
    assert_eq!(fresh, vec!["alpha.fresh".to_string()]);
    assert!(!map.contains_key("alpha.old"));
    // Exact boundary is kept (age == ttl).
    let fresh = prune_recently_started(&mut map, 250, 60);
    assert_eq!(fresh, vec!["alpha.fresh".to_string()]);
    // One second past the TTL is dropped.
    let fresh = prune_recently_started(&mut map, 251, 60);
    assert!(fresh.is_empty());
    assert!(map.is_empty());
}

#[test]
fn config_validate_forgejo_url_and_org() {
    // forgejoUrl: https:// always ok; plain http:// only for loopback hosts
    // (127.0.0.1 / localhost / [::1], with or without port) — the tokens
    // would otherwise travel in clear text.
    let with_url = |url: &str| {
        let base = config_json("");
        let t = base.replace(
            r#""forgejoUrl": "http://127.0.0.1:1""#,
            &format!(r#""forgejoUrl": "{url}""#),
        );
        serde_json::from_str::<DispatchConfigFile>(&t).unwrap().validate()
    };
    for ok in [
        "https://gitea.fegies.me",
        "https://gitea.fegies.me:8443",
        "http://127.0.0.1:1",
        "http://127.0.0.1",
        "http://localhost:3000",
        "http://[::1]:3000",
        "http://[::1]",
    ] {
        assert!(with_url(ok).is_ok(), "expected valid forgejoUrl {ok}");
    }
    for bad in [
        "http://gitea.fegies.me",
        "http://10.0.2.2:3000",
        "ftp://gitea.fegies.me",
        "gitea.fegies.me",
        "https://",
    ] {
        assert!(with_url(bad).is_err(), "expected invalid forgejoUrl {bad}");
    }

    // org: interpolated into /api/v1/orgs/{org}/… URLs → [A-Za-z0-9._-]+.
    // Set on the parsed struct (both top-level org and jobTemplate.org) so
    // the JSON document is never corrupted by quotes/slashes and the
    // org/jobTemplate.org consistency check does not mask the charset check
    // under test.
    let with_org = |org: &str| {
        let mut cfg: DispatchConfigFile =
            serde_json::from_str(&config_json("")).unwrap();
        cfg.org = org.to_string();
        cfg.job_template.org = org.to_string();
        cfg.validate()
    };
    for ok in ["fegies", "my_org-1.2"] {
        assert!(with_org(ok).is_ok(), "expected valid org {ok}");
    }
    for bad in ["fe gies", "fe/gies", "fe\"gies", "fe'gies", ""] {
        assert!(with_org(bad).is_err(), "expected invalid org {bad}");
    }
}

#[test]
fn config_validate_rejects_disk_grace_not_above_claim_timeout() {
    for (claim, grace, ok) in [(60u64, 120u64, true), (60, 61, true), (60, 60, false), (61, 60, false)] {
        let txt = config_json(&format!(
            r#", "claimTimeoutSecs": {claim}, "diskGraceSecs": {grace}"#
        ));
        let f: DispatchConfigFile = serde_json::from_str(&txt).unwrap();
        let res = f.validate();
        assert_eq!(res.is_ok(), ok, "claim={claim} grace={grace}: {:?}", res.err());
    }
}

#[test]
fn disk_sweep_policy() {
    let cfg = cfg_default(); // disk grace 120s
    let mut st = base_state();
    st.units = Some(vec![unit("alpha.live", "active", Some(9_999_000_000))]);
    st.job_dirs = vec![
        // live unit → keep regardless of age
        JobDirInfo { instance: "alpha.live".into(), runner_id: None, age_secs: 9999 },
        // absent unit, within grace → keep
        JobDirInfo { instance: "alpha.young".into(), runner_id: None, age_secs: 60 },
        // absent unit, exact boundary → keep (must be older than grace)
        JobDirInfo { instance: "alpha.edge".into(), runner_id: None, age_secs: 120 },
        // absent unit, older than grace → remove
        JobDirInfo { instance: "alpha.old".into(), runner_id: None, age_secs: 121 },
        // failed unit still listed → not an owner (terminal): remove
        JobDirInfo { instance: "beta.failed".into(), runner_id: None, age_secs: 500 },
    ];
    st.units
        .as_mut()
        .unwrap()
        .push(unit("beta.failed", "failed", None));
    let out = plan_(&cfg, &st, &mut HashMap::new());
    let removed: Vec<String> = out
        .actions
        .iter()
        .filter_map(|a| match a {
            Action::RemoveJobDir { instance } => Some(instance.clone()),
            _ => None,
        })
        .collect();
    assert_eq!(removed, vec!["alpha.old", "beta.failed"]);
    // A failed unit is not carried into `live_instances` (prev_instances
    // grace), so it cannot protect its runner/job dir on later ticks either.
    assert!(out.live_instances.contains(&"alpha.live".to_string()));
    assert!(!out.live_instances.contains(&"beta.failed".to_string()));

    // D-Bus unit listing failure (units None) → skip the disk sweep.
    let mut st_none = st;
    st_none.units = None;
    let out = plan_(&cfg, &st_none, &mut HashMap::new());
    assert!(!out.actions.iter().any(|a| matches!(a, Action::RemoveJobDir { .. })));
}

#[test]
fn action_descriptions_are_readable() {
    assert!(Action::StartUnit { instance: "a.h".into() }.describe().contains("StartUnit"));
    assert!(Action::StopUnit { instance: "a.h".into(), reason: StopReason::StaleClaim }
        .describe()
        .contains("stale claim"));
    assert!(Action::DeleteRunner { id: "1".into(), name: "fegies-ci-a-h".into() }
        .describe()
        .contains("fegies-ci-a-h"));
    assert!(Action::RemoveJobDir { instance: "a.h".into() }.describe().contains("a.h"));
}

// ---------------------------------------------------------------------------
// Filesystem helpers
// ---------------------------------------------------------------------------

#[test]
fn write_job_dir_layout_and_permissions() {
    use std::os::unix::fs::PermissionsExt;
    let state = tmpdir("jobdir");
    let cfg = cfg_default();
    let inst = Instance::parse("beta.h-42").unwrap();
    let dir = write_job_dir(&state, &cfg, &inst).unwrap();
    assert_eq!(dir, state.join("jobs/beta.h-42"));
    assert_eq!(std::fs::metadata(&dir).unwrap().permissions().mode() & 0o777, 0o700);
    let job_path = dir.join("job.json");
    assert_eq!(std::fs::metadata(&job_path).unwrap().permissions().mode() & 0o777, 0o600);
    let parsed: JobConfig = serde_json::from_str(&std::fs::read_to_string(&job_path).unwrap()).unwrap();
    assert_eq!(parsed.repo, "beta");
    assert_eq!(parsed.handle, "h-42");
    assert_eq!(parsed.runner_name(), "fegies-ci-beta-h-42");
    assert_eq!(parsed.org, "fegies");
    assert_eq!(parsed.forgejo_url, "https://gitea.example.test");
    // Stale runner.id is cleared for a new launch.
    std::fs::write(dir.join("runner.id"), "99\n").unwrap();
    write_job_dir(&state, &cfg, &inst).unwrap();
    assert!(!dir.join("runner.id").exists());
}

#[test]
fn scan_job_dirs_reads_runner_id_and_age() {
    let state = tmpdir("scandirs");
    let jobs = state.join("jobs");
    std::fs::create_dir_all(jobs.join("alpha.h1")).unwrap();
    std::fs::write(jobs.join("alpha.h1/runner.id"), " 77\n").unwrap();
    std::fs::create_dir_all(jobs.join("beta.h2")).unwrap();
    std::fs::write(jobs.join("not-a-dir"), "x").unwrap();
    let now = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .unwrap()
        .as_secs();
    let dirs = scan_job_dirs(&state, now + 500).unwrap();
    assert_eq!(dirs.len(), 2);
    assert_eq!(dirs[0].instance, "alpha.h1");
    assert_eq!(dirs[0].runner_id.as_deref(), Some("77"));
    assert!(dirs[0].age_secs >= 500);
    assert_eq!(dirs[1].instance, "beta.h2");
    assert_eq!(dirs[1].runner_id, None);

    // Missing jobs dir is not an error.
    assert!(scan_job_dirs(&tmpdir("empty-state"), now).unwrap().is_empty());
}

// ---------------------------------------------------------------------------
// HTTP parsing against a loopback mock (fetch paths are in the binary; this
// covers the shared parsing + auth header conventions used by it)
// ---------------------------------------------------------------------------

fn mock_sequence(responses: Vec<(u16, &'static str, &'static str)>) -> (String, Arc<Mutex<Vec<String>>>) {
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let addr = listener.local_addr().unwrap();
    let seen: Arc<Mutex<Vec<String>>> = Arc::new(Mutex::new(Vec::new()));
    let seen2 = seen.clone();
    thread::spawn(move || {
        for (status, extra_headers, body) in responses {
            let Ok((mut stream, _)) = listener.accept() else { break };
            use std::io::{Read, Write};
            let mut buf = [0u8; 8192];
            let n = stream.read(&mut buf).unwrap_or(0);
            seen2.lock().unwrap().push(String::from_utf8_lossy(&buf[..n]).to_string());
            let resp = format!(
                "HTTP/1.1 {status} X\r\nContent-Type: application/json\r\n{extra_headers}Content-Length: {}\r\nConnection: close\r\n\r\n{body}",
                body.len()
            );
            let _ = stream.write_all(resp.as_bytes());
        }
    });
    (format!("http://{addr}"), seen)
}

#[tokio::test]
async fn jobs_endpoint_auth_header_and_labels_query() {
    let (base, seen) = mock_sequence(vec![(
        200,
        "",
        r#"[{"id":1,"attempt":1,"handle":"h1","repo_id":2,"runs_on":["nixos-kvm"],"status":"waiting","task_id":5}]"#,
    )]);
    let http = reqwest::Client::new();
    let url = format!("{base}/api/v1/orgs/fegies/actions/runners/jobs?labels=nixos-kvm");
    let resp = http
        .get(&url)
        .header("Authorization", "token LISTPAT")
        .header("Accept", "application/json")
        .send()
        .await
        .unwrap();
    assert!(resp.status().is_success());
    let rows = parse_jobs_response(&resp.text().await.unwrap()).unwrap();
    assert_eq!(rows.len(), 1);
    assert_eq!(rows[0].handle, "h1");
    let req = seen.lock().unwrap()[0].clone();
    assert!(req.starts_with("GET /api/v1/orgs/fegies/actions/runners/jobs?labels=nixos-kvm HTTP/1.1"), "{req}");
    assert!(req.to_ascii_lowercase().contains("authorization: token listpat"), "{req}");
}

#[tokio::test]
async fn repos_pagination_via_short_page_and_total_count() {
    // Page 1: 50 entries (full page) → needs page 2; page 2: short page stops.
    let page1 = format!(
        "[{}]",
        (0..50)
            .map(|i| format!(r#"{{"id":{i},"name":"r{i}"}}"#))
            .collect::<Vec<_>>()
            .join(",")
    );
    let page1: &'static str = Box::leak(page1.into_boxed_str());
    let (base, seen) = mock_sequence(vec![
        (200, "", page1),
        (200, "", r#"[{"id":50,"name":"r50"},{"id":51,"name":"r51"}]"#),
    ]);
    let http = reqwest::Client::new();
    let mut map = HashMap::new();
    let mut page = 1;
    loop {
        let url = format!("{base}/api/v1/orgs/fegies/repos?page={page}&limit=50");
        let resp = http.get(&url).header("Authorization", "token T").send().await.unwrap();
        let entries = parse_repos_page(&resp.text().await.unwrap()).unwrap();
        let n = entries.len();
        for (id, name) in entries {
            map.insert(id, name);
        }
        if n < 50 {
            break;
        }
        page += 1;
    }
    assert_eq!(map.len(), 52);
    assert_eq!(map.get(&51).map(String::as_str), Some("r51"));
    let reqs = seen.lock().unwrap().clone();
    assert!(reqs[0].starts_with("GET /api/v1/orgs/fegies/repos?page=1&limit=50 "), "{}", reqs[0]);
    assert!(reqs[1].starts_with("GET /api/v1/orgs/fegies/repos?page=2&limit=50 "), "{}", reqs[1]);
}

#[tokio::test]
async fn runners_endpoint_and_delete_404_tolerance() {
    let (base, seen) = mock_sequence(vec![
        (200, "X-Total-Count: 3\r\n", r#"{"entries":[{"id":1,"name":"fegies-ci-a-h","ephemeral":true}]}"#),
        (404, "", r#"{"message":"not found"}"#),
    ]);
    let http = reqwest::Client::new();
    let resp = http
        .get(&format!("{base}/api/v1/orgs/fegies/actions/runners?page=1&limit=100"))
        .header("Authorization", "token T")
        .send()
        .await
        .unwrap();
    let rows = parse_runners_response(&resp.text().await.unwrap()).unwrap();
    assert_eq!(rows.len(), 1);
    assert_eq!(rows[0].id_string().as_deref(), Some("1"));

    // DELETE semantics used by the dispatcher: 404 counts as success.
    let resp = http
        .delete(&format!("{base}/api/v1/orgs/fegies/actions/runners/1"))
        .header("Authorization", "token T")
        .send()
        .await
        .unwrap();
    let ok = resp.status().is_success() || resp.status().as_u16() == 404;
    assert!(ok);
    let reqs = seen.lock().unwrap().clone();
    assert!(reqs[1].starts_with("DELETE /api/v1/orgs/fegies/actions/runners/1 HTTP/1.1"), "{}", reqs[1]);
}

#[test]
fn dispatch_binary_requires_config_and_help() {
    let bin = env!("CARGO_BIN_EXE_fegies-ci-dispatch");
    let out = std::process::Command::new(bin).arg("--help").output().unwrap();
    assert!(out.status.success());
    assert!(String::from_utf8_lossy(&out.stdout).contains("--config"));
    let out = std::process::Command::new(bin).output().unwrap();
    assert!(!out.status.success());
    assert!(String::from_utf8_lossy(&out.stderr).contains("--config"));
}

#[test]
fn config_load_from_file() {
    let dir = tmpdir("cfgfile");
    let path = dir.join("dispatch.json");
    std::fs::write(&path, config_json(r#", "dryRun": true"#)).unwrap();
    let cfg = load_dispatch_config(&path).unwrap();
    assert!(cfg.dry_run);
    assert_eq!(cfg.labels, vec!["nixos-kvm"]);
    std::fs::write(dir.join("bad.json"), "{ not json").unwrap();
    assert!(load_dispatch_config(&dir.join("bad.json")).is_err());
}


// ---------------------------------------------------------------------------
// HTTP helpers against loopback mock (moved into the library so they can be
// called directly)
// ---------------------------------------------------------------------------

fn cfg_for_base(base: &str, labels: &[&str]) -> DispatchConfig {
    let labels_json = serde_json::to_string(labels).unwrap();
    let txt = format!(
        r#"{{
  "forgejoUrl": "{base}",
  "org": "fegies",
  "labels": {labels_json},
  "repos": [{{"name": "alpha", "slots": 1}}, {{"name": "beta", "slots": 2}}],
  "jobTemplate": {TEMPLATE}
}}"#
    );
    let f: DispatchConfigFile = serde_json::from_str(&txt).unwrap();
    f.validate().unwrap()
}

#[tokio::test]
async fn http_fetch_jobs_url_encodes_labels_and_auth_header() {
    let (base, seen) = mock_sequence(vec![
        (200, "", r#"[{"id":1,"handle":"h1","repo_id":2,"status":"waiting"}]"#),
        // null body → empty
        (200, "", "null"),
    ]);
    let cfg = cfg_for_base(&base, &["nixos-kvm:host", "gpu x"]);
    let http = reqwest::Client::new();
    let rows = fetch_jobs(&http, &cfg, "LISTPAT").await.unwrap();
    assert_eq!(rows.len(), 1);
    assert_eq!(rows[0].handle, "h1");
    let rows2 = fetch_jobs(&http, &cfg, "LISTPAT").await.unwrap();
    assert!(rows2.is_empty());
    let reqs = seen.lock().unwrap().clone();
    // labels stripped of :backend and deduped → "nixos-kvm,gpu x", encoded.
    assert!(
        reqs[0].starts_with("GET /api/v1/orgs/fegies/actions/runners/jobs?labels=nixos-kvm%2Cgpu+x HTTP/1.1")
            || reqs[0].starts_with("GET /api/v1/orgs/fegies/actions/runners/jobs?labels=nixos-kvm%2Cgpu%20x HTTP/1.1"),
        "{}", reqs[0]
    );
    assert!(reqs[0].to_ascii_lowercase().contains("authorization: token listpat"), "{}", reqs[0]);
}

#[tokio::test]
async fn http_fetch_jobs_rejects_non_2xx_and_reports_retry_after() {
    let (base, _seen) = mock_sequence(vec![(429, "Retry-After: 42\r\n", r#"{"message":"slow down"}"#)]);
    let cfg = cfg_for_base(&base, &["nixos-kvm"]);
    let http = reqwest::Client::new();
    let err = fetch_jobs(&http, &cfg, "T").await.unwrap_err();
    let msg = format!("{err:#}");
    assert!(msg.contains("HTTP 429"), "{msg}");
    assert!(msg.contains("Retry-After 42s"), "{msg}");
    assert_eq!(parse_retry_after(" 17 "), Some(17));
    assert_eq!(parse_retry_after("garbage"), None);
}

#[tokio::test]
async fn http_fetch_runners_pagination_and_total_count() {
    // Page 1: 2 rows with X-Total-Count 3 (and limit is 100, but short-page
    // logic stops on < LIMIT; simulate full page by having total > page rows
    // would need 100 rows — instead check that a short page stops after 1).
    let (base, seen) = mock_sequence(vec![
        (200, "X-Total-Count: 3\r\n", r#"{"entries":[{"id":1,"name":"fegies-ci-a-h","ephemeral":true}]}"#),
    ]);
    let cfg = cfg_for_base(&base, &[]);
    let http = reqwest::Client::new();
    let rows = fetch_runners(&http, &cfg, "T").await.unwrap();
    assert_eq!(rows.len(), 1);
    let reqs = seen.lock().unwrap().clone();
    assert!(reqs[0].starts_with("GET /api/v1/orgs/fegies/actions/runners?page=1&limit=100 "), "{}", reqs[0]);
}

#[tokio::test]
async fn http_fetch_repo_map_paginates_by_accumulated_count() {
    // 50 entries on page 1 with duplicate ids within page (map.len() < 50 by
    // duplicates) and X-Total-Count 51; page 2 has the remaining entry.
    let page1: String = format!(
        "[{}]",
        (0..50)
            .map(|i| {
                let id = if i < 49 { i } else { 0 }; // duplicate id 0
                format!(r#"{{"id":{id},"name":"r{i}"}}"#)
            })
            .collect::<Vec<_>>()
            .join(",")
    );
    let (base, seen) = mock_sequence(vec![
        (200, "X-Total-Count: 52\r\n", Box::leak(page1.into_boxed_str()) as &'static str),
        (200, "", r#"[{"id":50,"name":"r50"},{"id":51,"name":"r51"},{"id":52,"name":"r52"}]"#),
    ]);
    let cfg = cfg_for_base(&base, &[]);
    let http = reqwest::Client::new();
    let fetched = fetch_repo_map(&http, &cfg, "T").await.unwrap();
    assert!(fetched.complete);
    let map = fetched.map;
    // page1: 50 rows, 49 unique ids (0..=48, id 0 duplicated); page2: 3 → 52 unique.
    assert_eq!(map.len(), 52);
    assert_eq!(map.get(&52).map(String::as_str), Some("r52"));
    let reqs = seen.lock().unwrap().clone();
    assert_eq!(reqs.len(), 2);
    assert!(reqs[0].starts_with("GET /api/v1/orgs/fegies/repos?page=1&limit=50 "), "{}", reqs[0]);
    assert!(reqs[1].starts_with("GET /api/v1/orgs/fegies/repos?page=2&limit=50 "), "{}", reqs[1]);

    // X-Total-Count stopping: page 1 full 50 rows, total 50 → stop at 1 page.
    let page_full: String = format!(
        "[{}]",
        (0..50)
            .map(|i| format!(r#"{{"id":{i},"name":"r{i}"}}"#))
            .collect::<Vec<_>>()
            .join(",")
    );
    let (base2, seen2) = mock_sequence(vec![
        (200, "X-Total-Count: 50\r\n", Box::leak(page_full.into_boxed_str()) as &'static str),
    ]);
    let cfg2 = cfg_for_base(&base2, &[]);
    let fetched2 = fetch_repo_map(&http, &cfg2, "T").await.unwrap();
    assert!(fetched2.complete);
    assert_eq!(fetched2.map.len(), 50);
    assert_eq!(seen2.lock().unwrap().len(), 1);
}

#[tokio::test]
async fn http_fetch_repo_map_reports_incomplete_at_page_cap() {
    // 40 full pages + one more page would follow; the cap makes the fetch
    // incomplete (so the caller merges instead of replacing the map).
    let page: String = format!(
        "[{}]",
        (0..50)
            .map(|i| format!(r#"{{"id":{i},"name":"r{i}"}}"#))
            .collect::<Vec<_>>()
            .join(",")
    );
    let page: &'static str = Box::leak(page.into_boxed_str());
    let responses = (0..40)
        .map(|_| (200u16, "X-Total-Count: 9999\r\n", page))
        .collect::<Vec<_>>();
    let (base, _seen) = mock_sequence(responses);
    let cfg = cfg_for_base(&base, &[]);
    let http = reqwest::Client::new();
    let fetched = fetch_repo_map(&http, &cfg, "T").await.unwrap();
    assert!(!fetched.complete);
}

#[test]
fn repo_map_merge_never_replaces_wholesale() {
    let mut existing = HashMap::from([(1, "alpha".to_string()), (2, "beta".to_string())]);
    let fetched = HashMap::from([(3, "gamma".to_string()), (2, "beta-renamed".to_string())]);
    merge_repo_map(&mut existing, &fetched);
    assert_eq!(existing.get(&1).map(String::as_str), Some("alpha"));
    assert_eq!(existing.get(&2).map(String::as_str), Some("beta-renamed"));
    assert_eq!(existing.get(&3).map(String::as_str), Some("gamma"));
    // Empty partial page leaves the existing map intact.
    merge_repo_map(&mut existing, &HashMap::new());
    assert_eq!(existing.len(), 3);
}

#[test]
fn repo_map_apply_replaces_on_complete_and_merges_on_incomplete() {
    let mut existing = HashMap::from([(1, "alpha".to_string()), (2, "beta".to_string())]);
    // Complete fetch: renamed id 2 and deleted id 1 are reflected.
    let complete = RepoMapFetch {
        map: HashMap::from([(2, "beta-renamed".to_string()), (3, "gamma".to_string())]),
        complete: true,
    };
    apply_repo_map_fetch(&mut existing, &complete);
    assert_eq!(existing.len(), 2);
    assert_eq!(existing.get(&1), None);
    assert_eq!(existing.get(&2).map(String::as_str), Some("beta-renamed"));
    assert_eq!(existing.get(&3).map(String::as_str), Some("gamma"));

    // Incomplete fetch: merge only, existing entries (incl. ids not in the
    // partial page) stay.
    let incomplete = RepoMapFetch {
        map: HashMap::from([(2, "beta-again".to_string()), (4, "delta".to_string())]),
        complete: false,
    };
    apply_repo_map_fetch(&mut existing, &incomplete);
    assert_eq!(existing.len(), 3);
    assert_eq!(existing.get(&2).map(String::as_str), Some("beta-again"));
    assert_eq!(existing.get(&3).map(String::as_str), Some("gamma"));
    assert_eq!(existing.get(&4).map(String::as_str), Some("delta"));
}

#[tokio::test]
async fn http_delete_runner_404_is_success() {
    let (base, seen) = mock_sequence(vec![
        (204, "", ""),
        (404, "", r#"{"message":"not found"}"#),
        (500, "", r#"{"message":"boom"}"#),
    ]);
    let cfg = cfg_for_base(&base, &[]);
    let http = reqwest::Client::new();
    delete_runner(&http, &cfg, "T", "1").await.unwrap();
    delete_runner(&http, &cfg, "T", "2").await.unwrap();
    assert!(delete_runner(&http, &cfg, "T", "3").await.is_err());
    let reqs = seen.lock().unwrap().clone();
    assert!(reqs[0].starts_with("DELETE /api/v1/orgs/fegies/actions/runners/1 HTTP/1.1"), "{}", reqs[0]);
}

// ---------------------------------------------------------------------------
// Orphan sweep race protections
// ---------------------------------------------------------------------------

fn ghost_runner(id: i64, name: &str) -> RunnerRow {
    RunnerRow { id: Some(serde_json::json!(id)), name: name.into(), ephemeral: true }
}

#[test]
fn orphan_sweep_protects_fresh_units_and_recent_instances() {
    let cfg = cfg_default();
    // (a) Dispatcher just started a unit; systemd has not listed it yet.
    // The freshly registered runner (no job dir runner.id yet) must survive.
    let mut st = base_state();
    st.units = Some(vec![]);
    st.recently_started = vec!["alpha.fresh".into()];
    st.runners = vec![ghost_runner(30, "fegies-ci-alpha-fresh")];
    // Even with a pre-seen runner id, ownership by a recently started unit
    // protects it.
    let mut seen = HashMap::from([("30".to_string(), 5u32)]);
    let out = plan(&cfg, &st, &mut HashMap::new(), &mut seen);
    assert!(!out.actions.iter().any(|a| matches!(a, Action::DeleteRunner { .. })), "{:?}", out.actions);
    // Job dir for the fresh instance protects its runner.id too (no handle match needed).
    st.runners = vec![ghost_runner(31, "fegies-ci-alpha-other")];
    st.job_dirs = vec![JobDirInfo { instance: "alpha.fresh".into(), runner_id: Some("31".into()), age_secs: 0 }];
    let mut seen = HashMap::from([("31".to_string(), 5u32)]);
    let out = plan(&cfg, &st, &mut HashMap::new(), &mut seen);
    assert!(!out.actions.iter().any(|a| matches!(a, Action::DeleteRunner { .. })));

    // (b) Instance seen in the previous tick's listing (list churn) → protected.
    let mut st = base_state();
    st.units = Some(vec![]);
    st.prev_instances = vec!["alpha.prev".into()];
    st.runners = vec![ghost_runner(32, "fegies-ci-alpha-prev")];
    let mut seen = HashMap::from([("32".to_string(), 5u32)]);
    let out = plan(&cfg, &st, &mut HashMap::new(), &mut seen);
    assert!(!out.actions.iter().any(|a| matches!(a, Action::DeleteRunner { .. })));

    // (c) A listed unit in deactivating state still owns its instance/runner.
    let mut st = base_state();
    st.units = Some(vec![unit("alpha.deactivating", "deactivating", Some(9_999_000_000))]);
    st.runners = vec![ghost_runner(33, "fegies-ci-alpha-deactivating")];
    // handle is not waiting/running (job vanished), so the unit is stopped,
    // but the runner must NOT be swept while the unit is still listed.
    let mut seen = HashMap::from([("33".to_string(), 5u32)]);
    let out = plan(&cfg, &st, &mut HashMap::new(), &mut seen);
    assert!(out.actions.iter().any(|a| matches!(a, Action::StopUnit { .. })));
    assert!(!out.actions.iter().any(|a| matches!(a, Action::DeleteRunner { .. })), "{:?}", out.actions);
    // Live listed units (activating/active) still own the runner by name.
    // Terminal listed units (failed/inactive) do NOT: they hold no slot and
    // their job is gone, so the orphan runner and job dir must be sweepable.
    for state in ["activating", "active"] {
        let mut st = base_state();
        st.units = Some(vec![unit("alpha.x", state, Some(9_999_000_000))]);
        st.runners = vec![RunnerRow { id: Some(serde_json::json!(40)), name: "fegies-ci-alpha-x".into(), ephemeral: true }];
        st.job_dirs = vec![JobDirInfo { instance: "alpha.x".into(), runner_id: Some("40".into()), age_secs: 0 }];
        let mut seen = HashMap::from([("40".to_string(), 5u32)]);
        let out = plan(&cfg, &st, &mut HashMap::new(), &mut seen);
        assert!(!out.actions.iter().any(|a| matches!(a, Action::DeleteRunner { .. })), "state={state}: {:?}", out.actions);
    }
    for state in ["failed", "inactive"] {
        let mut st = base_state();
        st.units = Some(vec![unit("alpha.x", state, Some(9_999_000_000))]);
        st.runners = vec![RunnerRow { id: Some(serde_json::json!(40)), name: "fegies-ci-alpha-x".into(), ephemeral: true }];
        st.job_dirs = vec![JobDirInfo { instance: "alpha.x".into(), runner_id: Some("40".into()), age_secs: 999 }];
        let mut seen = HashMap::from([("40".to_string(), 5u32)]);
        let out = plan(&cfg, &st, &mut HashMap::new(), &mut seen);
        assert!(
            out.actions.iter().any(|a| matches!(a, Action::DeleteRunner { id, .. } if id == "40")),
            "state={state}: {:?}", out.actions
        );
        assert!(
            out.actions.iter().any(|a| matches!(a, Action::RemoveJobDir { instance } if instance == "alpha.x")),
            "state={state}: {:?}", out.actions
        );
    }

    // (d) Late-claimed runner (job in_progress → no waiting/running row):
    // protected by its live unit's job dir runner.id and by the unit's name.
    let mut st = base_state();
    st.units = Some(vec![unit("alpha.claimed", "active", Some(9_999_000_000))]);
    st.runners = vec![ghost_runner(34, "fegies-ci-alpha-renamed-by-launcher")];
    st.job_dirs = vec![JobDirInfo { instance: "alpha.claimed".into(), runner_id: Some("34".into()), age_secs: 1 }];
    let mut seen = HashMap::from([("34".to_string(), 5u32)]);
    let out = plan(&cfg, &st, &mut HashMap::new(), &mut seen);
    assert!(!out.actions.iter().any(|a| matches!(a, Action::DeleteRunner { .. })));

    // (e) Seen-once grace: a fresh unmatched runner is kept on its first
    // sweep and deleted on the next.
    let mut st = base_state();
    st.runners = vec![ghost_runner(35, "fegies-ci-alpha-grace")];
    let mut seen = HashMap::new();
    let out = plan(&cfg, &st, &mut HashMap::new(), &mut seen);
    assert!(!out.actions.iter().any(|a| matches!(a, Action::DeleteRunner { .. })));
    let out = plan(&cfg, &st, &mut HashMap::new(), &mut seen);
    assert!(out.actions.iter().any(|a| matches!(a, Action::DeleteRunner { id, .. } if id == "35")));
}

#[test]
fn orphan_sweep_deletes_positive_dead_dir_orphan_first_sweep() {
    let cfg = cfg_default();
    let mut st = base_state();
    st.units = Some(vec![]);
    st.job_dirs = vec![JobDirInfo { instance: "alpha.dead".into(), runner_id: Some("36".into()), age_secs: 999 }];
    st.runners = vec![ghost_runner(36, "fegies-ci-alpha-dead")];
    let mut seen = HashMap::new();
    let out = plan(&cfg, &st, &mut HashMap::new(), &mut seen);
    assert!(out.actions.iter().any(|a| matches!(a, Action::DeleteRunner { id, .. } if id == "36")));
    // Young dead dir (within disk grace) is not a positive orphan.
    st.job_dirs = vec![JobDirInfo { instance: "alpha.dead".into(), runner_id: Some("36".into()), age_secs: 10 }];
    let mut seen = HashMap::new();
    let out = plan(&cfg, &st, &mut HashMap::new(), &mut seen);
    assert!(!out.actions.iter().any(|a| matches!(a, Action::DeleteRunner { .. })));
}

// ---------------------------------------------------------------------------
// Stale-claim fallback clock
// ---------------------------------------------------------------------------

#[test]
fn stale_claim_falls_back_to_first_seen_clock() {
    let cfg = cfg_default(); // claim timeout 60s, alpha 1 slot
    // Unit listed without a systemd start timestamp (timestamp property fetch
    // failed or ActiveEnterTimestampMonotonic missing/0).
    let mut st = base_state();
    st.now_secs = 5_000;
    st.units = Some(vec![unit("alpha.stuck", "active", None)]);
    st.jobs = vec![
        job(1, "stuck", 1, "waiting", &["nixos-kvm"]),
        job(2, "next", 1, "waiting", &["nixos-kvm"]),
    ];
    // First observation: clock starts now.
    let out = plan_(&cfg, &st, &mut HashMap::new());
    assert!(!out.actions.iter().any(|a| matches!(a, Action::StopUnit { .. })));
    assert_eq!(out.next_first_seen.get("alpha.stuck"), Some(&5_000));
    assert!(starts(&out.actions).is_empty()); // alpha full while unit live

    // 61s later (first seen 61s ago): stale → stop and free the slot.
    let mut st2 = st.clone();
    st2.now_secs = 5_061;
    st2.first_seen_secs = out.next_first_seen.clone();
    let out2 = plan_(&cfg, &st2, &mut HashMap::new());
    assert!(out2.actions.iter().any(|a| matches!(
        a, Action::StopUnit { instance, reason: StopReason::StaleClaim } if instance == "alpha.stuck"
    )), "{:?}", out2.actions);
    assert_eq!(starts(&out2.actions), vec!["alpha.next"]);
    assert!(!out2.next_first_seen.contains_key("alpha.stuck"));

    // Fresh (10s old by fallback clock) is not stale.
    let mut st3 = st.clone();
    st3.now_secs = 5_010;
    st3.first_seen_secs = HashMap::from([("alpha.stuck".to_string(), 5_000u64)]);
    let out3 = plan_(&cfg, &st3, &mut HashMap::new());
    assert!(!out3.actions.iter().any(|a| matches!(a, Action::StopUnit { .. })));
}

// ---------------------------------------------------------------------------
// ListUnits row timestamp association (by unit object path, no positional zip)
// ---------------------------------------------------------------------------

#[test]
fn list_units_timestamps_match_by_unit_path() {
    // Timestamps are keyed by unit object path: a row with no timestamp entry
    // (or another unit's path) gets None; order/duplicates in the map don't
    // leak one unit's start time onto another.
    let pa = "/org/freedesktop/systemd1/unit/a";
    let pb = "/org/freedesktop/systemd1/unit/b";
    let rows = vec![
        unit_row("fegies-ci-pool@alpha.a.service", "loaded", "active", pa),
        unit_row("fegies-ci-pool@beta.b.service", "loaded", "deactivating", pb),
        unit_row("fegies-ci-pool@beta.c.service", "loaded", "active", "/org/missing"),
    ];
    let timestamps = HashMap::from([
        (pb.to_string(), 42u64),
        (pa.to_string(), 9_000_000u64),
        ("/org/unrelated".to_string(), 777u64),
    ]);
    let units = pool_units_from_rows(&rows, &timestamps);
    assert_eq!(units.len(), 3);
    assert_eq!(units[0].instance, "alpha.a");
    assert_eq!(units[0].start_mono_us, Some(9_000_000));
    assert_eq!(units[1].instance, "beta.b");
    assert_eq!(units[1].active_state, "deactivating");
    assert_eq!(units[1].start_mono_us, Some(42));
    assert_eq!(units[2].instance, "beta.c");
    assert_eq!(units[2].start_mono_us, None);

    // A malformed pool instance name is dropped even with a timestamp.
    let bad = vec![unit_row("fegies-ci-pool@alpha.a.service", "loaded", "active", pa)];
    assert_eq!(pool_units_from_rows(&bad, &timestamps).len(), 1);
    let bad = vec![unit_row("fegies-ci-pool@alphah.service", "loaded", "active", pa)];
    assert!(pool_units_from_rows(&bad, &timestamps).is_empty());
}

// ---------------------------------------------------------------------------
// MemAvailable unavailable: admission blocked, maintenance continues
// ---------------------------------------------------------------------------

#[test]
fn meminfo_unavailable_blocks_admission_but_keeps_maintenance() {
    let cfg = cfg_default();
    // HostInfo with unknown MemAvailable maps to 0 MiB.
    assert_eq!(meminfo_available(None), 0);
    assert_eq!(meminfo_available(Some(1234)), 1234);

    let mut st = base_state();
    st.host.mem_avail_mib = meminfo_available(None);
    let start = (st.host.uptime_secs - 100) * 1_000_000;
    st.units = Some(vec![
        unit("alpha.stale", "active", Some(start)),  // stale waiting → stop
        unit("alpha.gone", "active", Some(start)),   // vanished → stop
    ]);
    st.jobs = vec![
        job(1, "stale", 1, "waiting", &["nixos-kvm"]),
        job(2, "fresh", 1, "waiting", &["nixos-kvm"]),
    ];
    st.job_dirs = vec![JobDirInfo { instance: "beta.old".into(), runner_id: None, age_secs: 999 }];
    st.runners = vec![ghost_runner(50, "fegies-ci-beta-orphan")];
    st.first_seen_secs = HashMap::new();
    let mut seen = HashMap::from([("50".to_string(), 3u32)]);
    let out = plan(&cfg, &st, &mut HashMap::new(), &mut seen);
    // No launches, and the waiting candidate records MinFreeMem.
    assert!(starts(&out.actions).is_empty());
    assert!(out.cap_skips.iter().any(|s| s.handle == "fresh" && s.reason == CapReason::MinFreeMem));
    // Maintenance still happens: stale stop, vanished stop, orphan delete,
    // disk sweep.
    assert!(out.actions.iter().any(|a| matches!(a, Action::StopUnit { instance, reason: StopReason::StaleClaim } if instance == "alpha.stale")));
    assert!(out.actions.iter().any(|a| matches!(a, Action::StopUnit { instance, reason: StopReason::Vanished } if instance == "alpha.gone")));
    assert!(out.actions.iter().any(|a| matches!(a, Action::DeleteRunner { id, .. } if id == "50")));
    assert!(out.actions.iter().any(|a| matches!(a, Action::RemoveJobDir { instance } if instance == "beta.old")));
}

// ---------------------------------------------------------------------------
// Disk sweep validation / symlinks, write_job_dir hardening
// ---------------------------------------------------------------------------

#[test]
fn disk_sweep_validates_instance_names_and_skips_symlinks() {
    let state = tmpdir("sweep-validate");
    let jobs = state.join("jobs");
    std::fs::create_dir_all(&jobs).unwrap();
    let now = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .unwrap()
        .as_secs();
    // Real old dirs: one valid, one invalid name, one symlink to outside.
    std::fs::create_dir_all(jobs.join("alpha.old")).unwrap();
    std::fs::create_dir_all(jobs.join("not a valid name")).unwrap();
    let outside = state.join("outside");
    std::fs::create_dir_all(&outside).unwrap();
    std::fs::write(outside.join("keep"), "x").unwrap();
    std::os::unix::fs::symlink(&outside, jobs.join("alpha.link")).unwrap();
    // Make everything old (backdate via touch not portable; use now_secs far ahead).
    let dirs = scan_job_dirs(&state, now + 10_000).unwrap();
    let names: Vec<&str> = dirs.iter().map(|d| d.instance.as_str()).collect();
    assert_eq!(names, vec!["alpha.old"]);
    assert!(is_valid_job_instance("alpha.old"));
    assert!(is_valid_job_instance("my-repo.h_1-uuid"));
    assert!(!is_valid_job_instance("../escape"));
    assert!(!is_valid_job_instance("a.b.c"));
    assert!(!is_valid_job_instance(".hidden"));
    assert!(!is_valid_job_instance("no-dot"));
    assert!(!is_valid_job_instance("alpha."));
    // Symlink target untouched by a scan.
    assert!(outside.join("keep").exists());
}

#[test]
fn remove_job_dir_skips_symlink_leaf_and_never_traverses() {
    let state = tmpdir("rmjobdir");
    let jobs = state.join("jobs");
    std::fs::create_dir_all(&jobs).unwrap();

    // Real stale job dir: removed with its contents.
    let real = jobs.join("alpha.old");
    std::fs::create_dir_all(real.join("sub")).unwrap();
    std::fs::write(real.join("sub/f"), "x").unwrap();
    remove_job_dir_if_real(&state, "alpha.old").unwrap();
    assert!(!real.exists());

    // Leaf is a symlink to an outside dir: skipped, target untouched.
    let outside = state.join("outside");
    std::fs::create_dir_all(&outside).unwrap();
    std::fs::write(outside.join("keep"), "x").unwrap();
    std::os::unix::fs::symlink(&outside, jobs.join("alpha.link")).unwrap();
    let _ = remove_job_dir_if_real(&state, "alpha.link");
    assert!(outside.join("keep").exists());
    assert!(std::fs::symlink_metadata(jobs.join("alpha.link")).is_ok());

    // A symlink *inside* a real job dir: the dir is removed, the link target
    // is never traversed/removed.
    let real2 = jobs.join("alpha.old2");
    std::fs::create_dir_all(&real2).unwrap();
    std::os::unix::fs::symlink(&outside, real2.join("evil")).unwrap();
    remove_job_dir_if_real(&state, "alpha.old2").unwrap();
    assert!(!real2.exists());
    assert!(outside.join("keep").exists());

    // Invalid instance names are refused before any removal.
    assert!(remove_job_dir_if_real(&state, "../outside").is_err());
    assert!(remove_job_dir_if_real(&state, "no-dot").is_err());
    assert!(outside.join("keep").exists());

    // Missing dir is a no-op.
    remove_job_dir_if_real(&state, "beta.gone").unwrap();
}

#[test]
fn write_job_dir_hardening_modes_and_symlink_leaf() {
    use std::os::unix::fs::PermissionsExt;
    let state = tmpdir("jobdir-hard");
    let cfg = cfg_default();
    let inst = Instance::parse("beta.h-7").unwrap();
    let dir = write_job_dir(&state, &cfg, &inst).unwrap();
    // <statedir>/jobs itself is 0700 too.
    assert_eq!(
        std::fs::metadata(state.join("jobs")).unwrap().permissions().mode() & 0o777,
        0o700
    );
    assert_eq!(std::fs::metadata(&dir).unwrap().permissions().mode() & 0o777, 0o700);

    // A symlink planted at the job-dir leaf is refused (never followed).
    let state2 = tmpdir("jobdir-hard2");
    std::fs::create_dir_all(state2.join("jobs")).unwrap();
    let outside = state2.join("outside");
    std::fs::create_dir_all(&outside).unwrap();
    std::os::unix::fs::symlink(&outside, state2.join("jobs/beta.h-8")).unwrap();
    let inst2 = Instance::parse("beta.h-8").unwrap();
    assert!(write_job_dir(&state2, &cfg, &inst2).is_err());
    assert!(!outside.join("job.json").exists());

    // A symlink at job.json is refused, and runner.id symlink is not followed.
    let dir2 = write_job_dir(&state, &cfg, &Instance::parse("beta.h-9").unwrap()).unwrap();
    std::fs::write(state.join("victim"), "SENTINEL").unwrap();
    std::os::unix::fs::symlink(state.join("victim"), dir2.join("runner.id")).unwrap();
    write_job_dir(&state, &cfg, &Instance::parse("beta.h-9").unwrap()).unwrap();
    assert_eq!(std::fs::read_to_string(state.join("victim")).unwrap(), "SENTINEL");
}
