use fegies_ci_dispatch::dispatch::write_runner_id;
use fegies_ci_dispatch::*;
use std::io::{Read, Write};
use std::net::TcpListener;
use std::path::PathBuf;
use std::thread;

fn tmpdir(name: &str) -> PathBuf {
    let d = std::env::temp_dir().join(format!("fegies-ci-test-{}-{}", name, std::process::id()));
    let _ = std::fs::remove_dir_all(&d);
    std::fs::create_dir_all(&d).unwrap();
    d
}

const FIXTURE_JOB: &str = r#"{
  "repo": "projectMercury",
  "handle": "9d52c7d8-aebe-426b-b015-dd453aacaada",
  "runnerName": "fegies-ci-projectMercury-9d52c7d8-aebe-426b-b015-dd453aacaada",
  "forgejoUrl": "https://gitea.example.test",
  "org": "fegies",
  "credentials": {"runnerToken": "runner-token", "cacheSecret": "cache-secret"},
  "cacheUrl": "http://10.0.2.2:4127/",
  "image": {
    "squashfs": "/nix/store/aaa-system.squashfs",
    "kernel": "/nix/store/bbb-kernel/bzImage",
    "initrd": "/nix/store/ccc-initrd/initrd",
    "kernelParams": "/nix/store/ddd-kernel-params"
  },
  "cpuModel": "host",
  "cpus": 4,
  "memory": 2048,
  "nixUpperDiskSize": "40G",
  "tmpDiskSize": "16G",
  "repoDiskSize": "8G",
  "qemu": "qemu-system-x86_64",
  "mkfs": "/nix/store/eee-e2fsprogs/bin/mkfs.ext4",
  "attic": {
    "serverUrl": "http://10.0.2.2:4130",
    "cache": "projectMercury",
    "keyFile": "/var/lib/fegies-attic/cache-keys",
    "adm": "atticd-atticadm",
    "validity": "9060s"
  }
}"#;

#[test]
fn job_json_parses_and_defaults() {
    let cfg: JobConfig = serde_json::from_str(FIXTURE_JOB).unwrap();
    assert_eq!(cfg.repo, "projectMercury");
    assert_eq!(cfg.handle, "9d52c7d8-aebe-426b-b015-dd453aacaada");
    assert_eq!(cfg.org, "fegies");
    assert_eq!(cfg.credentials.runner_token, "runner-token");
    assert_eq!(cfg.credentials.cache_secret, "cache-secret");
    assert_eq!(cfg.cache_url, "http://10.0.2.2:4127/");
    assert_eq!(cfg.cpus, 4);
    assert_eq!(cfg.memory, 2048);
    assert_eq!(cfg.qemu, "qemu-system-x86_64");
    assert_eq!(cfg.mkfs.as_deref(), Some("/nix/store/eee-e2fsprogs/bin/mkfs.ext4"));
    assert_eq!(cfg.attic.as_ref().unwrap().validity, "9060s");

    // Minimal job.json: defaults apply.
    let minimal = r#"{
      "repo": "r", "handle": "h1", "forgejoUrl": "https://x",
      "image": {"squashfs": "/s", "kernel": "/k", "initrd": "/i", "kernelParams": "/p"}
    }"#;
    let m: JobConfig = serde_json::from_str(minimal).unwrap();
    assert_eq!(m.org, "fegies");
    assert_eq!(m.credentials.runner_token, "runner-token");
    assert_eq!(m.credentials.cache_secret, "cache-secret");
    assert_eq!(m.cache_url, "http://10.0.2.2:4127/");
    assert_eq!(m.cpu_model, "host");
    assert_eq!(m.cpus, 4);
    assert_eq!(m.memory, 2048);
    assert_eq!(m.nix_upper_disk_size, "40G");
    assert_eq!(m.tmp_disk_size, "16G");
    assert_eq!(m.repo_disk_size, "8G");
    assert_eq!(m.qemu, "qemu-system-x86_64");
    assert_eq!(m.mkfs.as_deref(), Some("mkfs.ext4"));
    assert!(m.attic.is_none());
    // Explicit null disables host-side formatting.
    let nomkfs = r#"{
      "repo": "r", "handle": "h1", "forgejoUrl": "https://x", "mkfs": null,
      "image": {"squashfs": "/s", "kernel": "/k", "initrd": "/i", "kernelParams": "/p"}
    }"#;
    let n: JobConfig = serde_json::from_str(nomkfs).unwrap();
    assert!(n.mkfs.is_none());
    assert_eq!(m.runner_name(), "fegies-ci-r-h1");
    assert_eq!(m.image.kernel_params, PathBuf::from("/p"));
}

#[test]
fn attic_config_defaults_and_url() {
    let j = r#"{ "repo": "abc", "handle": "h", "forgejoUrl": "https://x",
      "image": {"squashfs": "/s", "kernel": "/k", "initrd": "/i", "kernelParams": "/p"},
      "attic": {"serverUrl": "http://10.0.2.2:4130/"} }"#;
    let c: JobConfig = serde_json::from_str(j).unwrap();
    let a = c.attic.unwrap();
    assert_eq!(a.cache_name("abc"), "abc");
    assert_eq!(a.nix_cache_url("abc"), "http://10.0.2.2:4130/abc");
    assert_eq!(a.validity, "9060s");
    assert_eq!(a.adm, "atticd-atticadm");
    assert_eq!(a.key_file, PathBuf::from("/var/lib/fegies-attic/cache-keys"));
}

#[test]
fn parse_size_works() {
    assert_eq!(parse_size("40G").unwrap(), 40 * 1024u64.pow(3));
    assert_eq!(parse_size("16G").unwrap(), 16 * 1024u64.pow(3));
    assert_eq!(parse_size("8G").unwrap(), 8 * 1024u64.pow(3));
    assert_eq!(parse_size("512K").unwrap(), 512 * 1024);
    assert_eq!(parse_size("1M").unwrap(), 1024 * 1024);
    assert_eq!(parse_size("2T").unwrap(), 2 * 1024u64.pow(4));
    assert_eq!(parse_size("123").unwrap(), 123);
    assert_eq!(parse_size("64g").unwrap(), 64 * 1024u64.pow(3));
    assert!(parse_size("").is_err());
    assert!(parse_size("12GB").is_err());
    assert!(parse_size("-1G").is_err());
    assert!(parse_size("abc").is_err());
    // Zero / empty numeric part / non-digit numeric part ⇒ rejected.
    for bad in ["0", "0G", "0K", "0M", "0T", " 0 ", "G", "  K", "+1G", "1.5G", "1 G", "1_0G"] {
        assert!(parse_size(bad).is_err(), "parse_size({bad:?}) must fail");
    }
    // Leading/trailing whitespace around the number is tolerated.
    assert_eq!(parse_size(" 8G ").unwrap(), 8 * 1024u64.pow(3));
    // Overflow still rejected.
    assert!(parse_size("99999999999999999999999T").is_err());
}

#[test]
fn job_paths_validated() {
    let cfg: JobConfig = serde_json::from_str(FIXTURE_JOB).unwrap();
    assert!(validate_job_paths(&cfg).is_ok());
    // Bare command name (PATH lookup) and absolute path are both fine.
    let mut c = cfg.clone();
    c.qemu = "qemu-system-x86_64".into();
    assert!(validate_job_paths(&c).is_ok());
    c.qemu = "/nix/store/fff-qemu/bin/qemu-system-x86_64".into();
    assert!(validate_job_paths(&c).is_ok());
    // Relative-with-separator, `.`/`..`, NUL and empty are rejected.
    for bad in ["./qemu", "bin/qemu", "../qemu", ".", "..", "/nix/store/../bin/qemu", "/..", "/nix/store/bin/qemu\0x", ""] {
        c.qemu = bad.into();
        assert!(validate_job_paths(&c).is_err(), "qemu={bad:?} must fail");
    }

    // mkfs: bare name / absolute / None okay; relative-with-slash & traversal rejected.
    let mut c = cfg.clone();
    c.mkfs = Some("mkfs.ext4".into());
    assert!(validate_job_paths(&c).is_ok());
    c.mkfs = Some("./mkfs.ext4".into());
    assert!(validate_job_paths(&c).is_err());
    c.mkfs = Some("sbin/mkfs.ext4".into());
    assert!(validate_job_paths(&c).is_err());
    c.mkfs = Some("/usr/../bin/mkfs.ext4".into());
    assert!(validate_job_paths(&c).is_err());
    c.mkfs = None;
    assert!(validate_job_paths(&c).is_ok());

    // Image artifact paths: each must be absolute and free of `..`.
    let bases = cfg.clone();
    let fields: [fn(&mut JobConfig) -> &mut PathBuf; 4] = [
        |c| &mut c.image.squashfs,
        |c| &mut c.image.kernel,
        |c| &mut c.image.initrd,
        |c| &mut c.image.kernel_params,
    ];
    for f in fields {
        let mut c = bases.clone();
        *f(&mut c) = PathBuf::from("relative/artifact");
        assert!(validate_job_paths(&c).is_err());
        let mut c = bases.clone();
        *f(&mut c) = PathBuf::from("/nix/store/../escape");
        assert!(validate_job_paths(&c).is_err());
    }
}

#[test]
fn instance_validation() {
    let i = Instance::parse("projectMercury.9d52c7d8-aebe-426b-b015-dd453aacaada").unwrap();
    assert_eq!(i.repo, "projectMercury");
    assert_eq!(i.handle, "9d52c7d8-aebe-426b-b015-dd453aacaada");
    Instance::parse("repo_1.abc-DEF_123").unwrap();
    assert!(Instance::parse("nodot").is_err());
    assert!(Instance::parse("a.b.c").is_err());
    assert!(Instance::parse(".abc").is_err());
    assert!(Instance::parse("repo.").is_err());
    assert!(Instance::parse("bad repo.abc").is_err());
    assert!(Instance::parse("repo.has/slash").is_err());
}

#[test]
fn job_json_consistency_checked() {
    let dir = tmpdir("consistency");
    std::fs::write(dir.join("job.json"), FIXTURE_JOB).unwrap();
    let good = Instance::parse("projectMercury.9d52c7d8-aebe-426b-b015-dd453aacaada").unwrap();
    load_job(&dir, &good).unwrap();
    let bad_repo = Instance::parse("other.9d52c7d8-aebe-426b-b015-dd453aacaada").unwrap();
    assert!(load_job(&dir, &bad_repo).is_err());
    let bad_handle = Instance::parse("projectMercury.zzz").unwrap();
    assert!(load_job(&dir, &bad_handle).is_err());
}

#[test]
fn argv_matches_boot_script_fixture() {
    let dir = tmpdir("argv");
    let instance = "projectMercury.9d52c7d8-aebe-426b-b015-dd453aacaada";
    let jobdir = job_dir(&dir, instance);
    std::fs::create_dir_all(&jobdir).unwrap();
    let kp = std::env::temp_dir().join(format!("fegies-ci-test-kp-{}", std::process::id()));
    std::fs::write(&kp, "console=ttyS0 init=/nix/store/xxx/init\n").unwrap();
    let job = FIXTURE_JOB.replace(
        "/nix/store/ddd-kernel-params",
        &kp.display().to_string(),
    );
    std::fs::write(jobdir.join("job.json"), job).unwrap();
    let inst = Instance::parse(instance).unwrap();
    let cfg = load_job(&jobdir, &inst).unwrap();
    validate_job_paths(&cfg).unwrap();
    let argv = qemu_argv(&cfg, instance, &jobdir).unwrap();
    let jd = jobdir.display();
    let expected: Vec<String> = vec![
        "qemu-system-x86_64",
        "-enable-kvm",
        "-cpu", "host",
        "-smp", "4",
        "-m", "2048",
        "-name", "fegies-ci-projectMercury.9d52c7d8-aebe-426b-b015-dd453aacaada",
        "-kernel", "/nix/store/bbb-kernel/bzImage",
        "-initrd", "/nix/store/ccc-initrd/initrd",
        "-append", "console=ttyS0 init=/nix/store/xxx/init",
        "-drive", "file=/nix/store/aaa-system.squashfs,if=none,read-only=on,format=raw,id=sqfs-lower",
        "-device", "virtio-blk-pci,drive=sqfs-lower,serial=fegies-store",
        "-drive", &format!("file={jd}/upper.raw,if=none,format=raw,cache=unsafe,id=disk-upper"),
        "-device", "virtio-blk-pci,drive=disk-upper,serial=fegies-upper",
        "-drive", &format!("file={jd}/tmp.raw,if=none,format=raw,cache=unsafe,id=disk-tmp"),
        "-device", "virtio-blk-pci,drive=disk-tmp,serial=fegies-tmp",
        "-drive", &format!("file={jd}/repo.raw,if=none,format=raw,cache=unsafe,id=disk-repo"),
        "-device", "virtio-blk-pci,drive=disk-repo,serial=fegies-repo",
        "-nic", "user,model=virtio-net-pci,net=10.0.2.0/24,host=10.0.2.2,dhcpstart=10.0.2.15",
        "-fw_cfg", &format!("name=opt/org.fegies/ci-seed,file={jd}/seed.json"),
        "-nographic",
        "-device", "virtio-serial-pci",
        "-chardev", &format!("socket,id=fegies-ga,server=on,wait=off,path={jd}/ga.sock"),
        "-device", "virtserialport,chardev=fegies-ga,name=org.qemu.guest_agent.0",
        "-monitor", &format!("unix:{jd}/monitor.sock,server=on,wait=off"),
    ].into_iter().map(String::from).collect();
    assert_eq!(argv, expected);
    // No qcow2 / discard options in raw drives.
    let joined = argv.join(" ");
    assert!(!joined.contains("qcow2"));
    assert!(!joined.contains("discard"));
    // cache=unsafe on the three per-job drives only, never the RO lower.
    for d in ["upper", "tmp", "repo"] {
        let drive = argv
            .iter()
            .find(|a| a.contains(&format!("id=disk-{d}")))
            .unwrap();
        assert!(drive.contains("cache=unsafe"), "missing cache=unsafe on {d}");
    }
    let lower = argv.iter().find(|a| a.contains("id=sqfs-lower")).unwrap();
    assert!(lower.contains("read-only=on") && lower.contains("format=raw"));
    assert!(!lower.contains("cache=unsafe"));
    let _ = std::fs::remove_file(&kp);
}

#[test]
fn seed_all_or_nothing_attic() {
    let cfg: JobConfig = serde_json::from_str(FIXTURE_JOB).unwrap();
    let none = build_seed(&cfg, "u", "t", "sec", None);
    let v = serde_json::to_value(&none).unwrap();
    assert_eq!(v["forgejo_url"], "https://gitea.example.test");
    assert_eq!(v["handle"], "9d52c7d8-aebe-426b-b015-dd453aacaada");
    assert!(v.get("nix_cache_url").is_none());

    let some = build_seed(
        &cfg, "u", "t", "sec",
        Some(AtticSeed {
            url: "http://10.0.2.2:4130/projectMercury".into(),
            token: "atk".into(),
            name: "projectMercury".into(),
            public_key: "pk".into(),
        }),
    );
    let v = serde_json::to_value(&some).unwrap();
    assert_eq!(v["nix_cache_url"], "http://10.0.2.2:4130/projectMercury");
    assert_eq!(v["nix_cache_token"], "atk");
    assert_eq!(v["nix_cache_name"], "projectMercury");
    assert_eq!(v["nix_cache_public_key"], "pk");

    // Empty token or empty pk ⇒ no attic fields at all.
    for (tok, pk) in [("", "pk"), ("atk", "")] {
        let s = build_seed(&cfg, "u", "t", "sec", Some(AtticSeed {
            url: "u".into(), token: tok.into(), name: "n".into(), public_key: pk.into(),
        }));
        let v = serde_json::to_value(&s).unwrap();
        assert!(v.get("nix_cache_url").is_none());
        assert!(v.get("nix_cache_token").is_none());
        assert!(v.get("nix_cache_public_key").is_none());
    }
}

#[test]
fn seed_forgejo_url_guest_override_and_default() {
    // Without an override the seed carries the host-view forgejoUrl (default).
    let cfg: JobConfig = serde_json::from_str(FIXTURE_JOB).unwrap();
    assert!(cfg.forgejo_guest_url.is_none());
    assert_eq!(cfg.seed_forgejo_url(), "https://gitea.example.test");
    let seed = build_seed(&cfg, "u", "t", "sec", None);
    assert_eq!(seed.forgejo_url, "https://gitea.example.test");

    // An explicit forgejoGuestUrl overrides ONLY the seed; forgejo_url (host API
    // view used for registration) stays unchanged. Empty string also falls back.
    let mut cfg2: JobConfig = serde_json::from_str(FIXTURE_JOB).unwrap();
    cfg2.forgejo_url = "http://127.0.0.1:18080".into();
    cfg2.forgejo_guest_url = Some("http://10.0.2.2:18080".into());
    assert_eq!(cfg2.seed_forgejo_url(), "http://10.0.2.2:18080");
    let seed2 = build_seed(&cfg2, "u", "t", "sec", None);
    assert_eq!(seed2.forgejo_url, "http://10.0.2.2:18080");
    assert_eq!(cfg2.forgejo_url, "http://127.0.0.1:18080");

    let mut cfg3 = cfg2.clone();
    cfg3.forgejo_guest_url = Some(String::new());
    assert_eq!(cfg3.seed_forgejo_url(), "http://127.0.0.1:18080");

    // camelCase JSON key round-trips (serde rename_all).
    let raw = r#"{"repo":"r","handle":"h","forgejoUrl":"http://host","forgejoGuestUrl":"http://guest",
      "image":{"squashfs":"/s","kernel":"/k","initrd":"/i","kernelParams":"/p"}}"#;
    let parsed: JobConfig = serde_json::from_str(raw).unwrap();
    assert_eq!(parsed.seed_forgejo_url(), "http://guest");
    let out = serde_json::to_value(&parsed).unwrap();
    assert_eq!(out["forgejoGuestUrl"], "http://guest");
    assert_eq!(out["forgejoUrl"], "http://host");
}

#[test]
fn public_key_lookup_ndjson() {
    let f = concat!(
        r#"{"cache":"other","public_key":"pk-other"}"#, "\n",
        r#"{"cache":"abc","public_key":"pk-abc"}"#, "\n",
        r#"{"cache":"abc","public_key":"pk-abc-2"}"#, "\n",
        r#"{"cache":"empty","public_key":""}"#, "\n",
        "not json\n",
    );
    assert_eq!(lookup_public_key(f, "abc").as_deref(), Some("pk-abc"));
    assert_eq!(lookup_public_key(f, "other").as_deref(), Some("pk-other"));
    assert_eq!(lookup_public_key(f, "empty"), None);
    assert_eq!(lookup_public_key(f, "missing"), None);
}

fn mock_server(status: &'static str, body: &'static str, seen: std::sync::Arc<std::sync::Mutex<String>>) -> String {
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let addr = listener.local_addr().unwrap();
    thread::spawn(move || {
        let (mut stream, _) = listener.accept().unwrap();
        let mut buf = [0u8; 8192];
        let n = stream.read(&mut buf).unwrap();
        *seen.lock().unwrap() = String::from_utf8_lossy(&buf[..n]).to_string();
        let resp = format!(
            "HTTP/1.1 {status}\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}",
            body.len()
        );
        stream.write_all(resp.as_bytes()).unwrap();
    });
    format!("http://{addr}")
}

#[tokio::test]
async fn register_runner_against_mock() {
    let seen = std::sync::Arc::new(std::sync::Mutex::new(String::new()));
    let base = mock_server("201 Created", r#"{"id":7,"uuid":"u-1","token":"tok-1"}"#, seen.clone());
    let job = FIXTURE_JOB.replace("https://gitea.example.test", &base);
    let cfg: JobConfig = serde_json::from_str(&job).unwrap();
    let http = reqwest::Client::new();
    let reg = register_runner(&http, &cfg, "ORGTOKEN").await.unwrap();
    assert_eq!(reg.uuid, "u-1");
    assert_eq!(reg.token, "tok-1");
    assert_eq!(reg.id, serde_json::json!(7));
    let req = seen.lock().unwrap().clone();
    assert!(req.starts_with("POST /api/v1/orgs/fegies/actions/runners HTTP/1.1"), "req: {req}");
    assert!(req.contains("authorization: token ORGTOKEN") || req.contains("Authorization: token ORGTOKEN"), "req: {req}");
    assert!(req.contains(r#""ephemeral":true"#));
    assert!(req.contains(r#""name":"fegies-ci-projectMercury-9d52c7d8-aebe-426b-b015-dd453aacaada""#));
    assert!(req.contains(r#""description":"fegies-ci per-job VM (ephemeral)""#));

    // The launcher must record the registered runner id in the job dir.
    let dir = tmpdir("runner-id");
    write_runner_id(&dir, &reg.id).unwrap();
    assert_eq!(std::fs::read_to_string(dir.join("runner.id")).unwrap(), "7\n");
    use std::os::unix::fs::PermissionsExt;
    let meta = std::fs::metadata(dir.join("runner.id")).unwrap();
    assert_eq!(meta.permissions().mode() & 0o777, 0o600);
}

#[test]
fn write_runner_id_rejects_non_numeric() {
    let dir = tmpdir("runner-id-bad");
    assert!(write_runner_id(&dir, &serde_json::json!(null)).is_err());
    assert!(write_runner_id(&dir, &serde_json::json!("")).is_err());
    // String IDs are normalized as-is.
    write_runner_id(&dir, &serde_json::json!("42")).unwrap();
    assert_eq!(std::fs::read_to_string(dir.join("runner.id")).unwrap(), "42\n");
}

#[tokio::test]
async fn register_runner_rejects_non_2xx_and_bad_body() {
    let seen = std::sync::Arc::new(std::sync::Mutex::new(String::new()));
    let base = mock_server("403 Forbidden", r#"{"message":"denied"}"#, seen.clone());
    let job = FIXTURE_JOB.replace("https://gitea.example.test", &base);
    let cfg: JobConfig = serde_json::from_str(&job).unwrap();
    let http = reqwest::Client::new();
    let err = register_runner(&http, &cfg, "ORGTOKEN").await.unwrap_err();
    assert!(err.to_string().contains("HTTP 403"), "{err}");

    let seen2 = std::sync::Arc::new(std::sync::Mutex::new(String::new()));
    let base2 = mock_server("200 OK", r#"{"id":1,"uuid":"u"}"#, seen2.clone());
    let job2 = FIXTURE_JOB.replace("https://gitea.example.test", &base2);
    let cfg2: JobConfig = serde_json::from_str(&job2).unwrap();
    let err = register_runner(&http, &cfg2, "T").await.unwrap_err();
    assert!(err.to_string().contains(".token missing"), "{err}");
}

/// Mock server that serves `responses.len()` requests on one listener, each
/// with its own status + body, counting requests in `count`.
fn mock_server_seq(
    responses: Vec<(&'static str, &'static str)>,
    count: std::sync::Arc<std::sync::atomic::AtomicUsize>,
) -> String {
    use std::sync::atomic::Ordering;
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let addr = listener.local_addr().unwrap();
    thread::spawn(move || {
        for (status, body) in responses {
            let Ok((mut stream, _)) = listener.accept() else { break };
            let mut buf = [0u8; 8192];
            let _ = stream.read(&mut buf);
            count.fetch_add(1, Ordering::SeqCst);
            let resp = format!(
                "HTTP/1.1 {status}\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}",
                body.len()
            );
            let _ = stream.write_all(resp.as_bytes());
        }
    });
    format!("http://{addr}")
}

#[tokio::test]
async fn register_runner_retries_5xx_then_succeeds() {
    use std::sync::atomic::{AtomicUsize, Ordering};
    let count = std::sync::Arc::new(AtomicUsize::new(0));
    let base = mock_server_seq(
        vec![
            ("503 Service Unavailable", r#"{"message":"try later"}"#),
            ("502 Bad Gateway", r#"{"message":"bad gw"}"#),
            ("201 Created", r#"{"id":9,"uuid":"u-retry","token":"tok-retry"}"#),
        ],
        count.clone(),
    );
    let job = FIXTURE_JOB.replace("https://gitea.example.test", &base);
    let cfg: JobConfig = serde_json::from_str(&job).unwrap();
    let http = build_http_client().unwrap();
    let reg = register_runner_with_backoff(&http, &cfg, "T", 3, std::time::Duration::from_millis(1))
        .await
        .unwrap();
    assert_eq!(reg.uuid, "u-retry");
    assert_eq!(reg.token, "tok-retry");
    assert_eq!(count.load(Ordering::SeqCst), 3, "should have retried 2 times");
}

#[tokio::test]
async fn register_runner_does_not_retry_4xx_and_bounds_5xx() {
    use std::sync::atomic::{AtomicUsize, Ordering};
    // 403 is fatal: only one request reaches the server, no retry.
    let count = std::sync::Arc::new(AtomicUsize::new(0));
    let base = mock_server_seq(
        vec![
            ("403 Forbidden", r#"{"message":"denied"}"#),
            ("201 Created", r#"{"id":1,"uuid":"u","token":"t"}"#),
        ],
        count.clone(),
    );
    let job = FIXTURE_JOB.replace("https://gitea.example.test", &base);
    let cfg: JobConfig = serde_json::from_str(&job).unwrap();
    let http = build_http_client().unwrap();
    let err = register_runner_with_backoff(&http, &cfg, "T", 3, std::time::Duration::from_millis(1))
        .await
        .unwrap_err();
    assert!(err.to_string().contains("HTTP 403"), "{err}");
    assert_eq!(count.load(Ordering::SeqCst), 1, "403 must not be retried");

    // Persistent 500: bounded by max_attempts (2 here), error mentions attempts.
    let count2 = std::sync::Arc::new(AtomicUsize::new(0));
    let base2 = mock_server_seq(
        vec![
            ("500 Internal Server Error", r#"{"message":"boom"}"#),
            ("500 Internal Server Error", r#"{"message":"boom"}"#),
        ],
        count2.clone(),
    );
    let job2 = FIXTURE_JOB.replace("https://gitea.example.test", &base2);
    let cfg2: JobConfig = serde_json::from_str(&job2).unwrap();
    let err = register_runner_with_backoff(&http, &cfg2, "T", 2, std::time::Duration::from_millis(1))
        .await
        .unwrap_err();
    assert!(err.to_string().contains("HTTP 500"), "{err}");
    assert!(err.to_string().contains("2 attempts"), "{err}");
    assert_eq!(count2.load(Ordering::SeqCst), 2);
}

/// A server that accepts the connection and reads the request but never
/// writes a response (simulates a hung Forgejo).
fn stalled_server() -> String {
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let addr = listener.local_addr().unwrap();
    thread::spawn(move || {
        let _conns: Vec<_> = listener.incoming().take(4).collect();
        // Hold the accepted sockets open, never respond.
        thread::sleep(std::time::Duration::from_secs(30));
    });
    format!("http://{addr}")
}

#[tokio::test]
async fn register_runner_times_out_on_stalled_server() {
    let base = stalled_server();
    let job = FIXTURE_JOB.replace("https://gitea.example.test", &base);
    let cfg: JobConfig = serde_json::from_str(&job).unwrap();
    let http = reqwest::Client::builder()
        .timeout(std::time::Duration::from_millis(300))
        .build()
        .unwrap();
    let start = std::time::Instant::now();
    let err = register_runner_with_backoff(&http, &cfg, "T", 1, std::time::Duration::from_millis(1))
        .await
        .unwrap_err();
    assert!(start.elapsed() < std::time::Duration::from_secs(5), "took {:?}", start.elapsed());
    assert!(err.to_string().contains("could not reach"), "{err}");
}

#[test]
fn http_client_has_bounded_timeouts() {
    // `reqwest::Client` does not expose its timeout config, so assert the
    // exported constants are the intended bounded values (the launcher builds
    // its client via `build_http_client`, which applies them).
    assert_eq!(HTTP_TIMEOUT, std::time::Duration::from_secs(20));
    assert_eq!(HTTP_CONNECT_TIMEOUT, std::time::Duration::from_secs(10));
    assert!(HTTP_CONNECT_TIMEOUT <= HTTP_TIMEOUT);
    assert!(REGISTER_MAX_ATTEMPTS >= 2 && REGISTER_MAX_ATTEMPTS <= 3);
    assert!(build_http_client().is_ok());
}

#[test]
fn create_raw_disk_sparse_and_replaces() {
    let dir = tmpdir("disks");
    let p = dir.join("upper.raw");
    std::fs::write(&p, b"old contents").unwrap();
    create_raw_disk(&p, 1024 * 1024).unwrap();
    let meta = std::fs::metadata(&p).unwrap();
    assert_eq!(meta.len(), 1024 * 1024);
    use std::os::unix::fs::MetadataExt;
    let blocks = meta.blocks();
    assert!(blocks * 512 < 1024 * 1024, "file should be sparse (blocks={blocks})");
}

#[test]
fn mkfs_args_for_ephemeral_ext4() {
    let args = mkfs_ext4_args(std::path::Path::new("/tmp/x/upper.raw"), "fegies-upper");
    let want: Vec<String> = [
        "-q", "-L", "fegies-upper", "-F", "-m", "0", "-O", "^has_journal",
        "-E", "lazy_itable_init=1,nodiscard", "/tmp/x/upper.raw",
    ]
    .into_iter()
    .map(String::from)
    .collect();
    assert_eq!(args, want);
}

/// A fake `mkfs.ext4` executable: records its argv (one line, space-joined
/// with a tab between `cwd marker and each arg) into `log` and exits 0.
fn fake_mkfs(dir: &std::path::Path, log: &std::path::Path, fail: bool) -> PathBuf {
    use std::os::unix::fs::PermissionsExt;
    let p = dir.join("fake-mkfs.ext4");
    let body = format!(
        "#!/bin/sh\nprintf '%s\\t' \"$@\" >> \"{}\"\nprintf '\\n' >> \"{}\"\nexit {}\n",
        log.display(),
        log.display(),
        if fail { 1 } else { 0 }
    );
    std::fs::write(&p, body).unwrap();
    std::fs::set_permissions(&p, std::fs::Permissions::from_mode(0o755)).unwrap();
    p
}

#[test]
fn format_disk_runs_fake_mkfs_with_args() {
    let dir = tmpdir("format-disk");
    let log = dir.join("mkfs.log");
    let fake = fake_mkfs(&dir, &log, false);
    let dev = dir.join("upper.raw");
    create_raw_disk(&dev, 1024 * 1024).unwrap();
    format_disk(fake.to_str().unwrap(), &dev, "fegies-upper").unwrap();
    let text = std::fs::read_to_string(&log).unwrap();
    let rec: Vec<&str> = text.trim_end_matches(['\n', '\t']).split('\t').collect();
    assert_eq!(
        rec,
        vec![
            "-q", "-L", "fegies-upper", "-F", "-m", "0", "-O", "^has_journal",
            "-E", "lazy_itable_init=1,nodiscard", dev.to_str().unwrap(),
        ]
    );
    let _ = std::fs::remove_dir_all(&dir);
}

#[test]
fn format_disk_reports_failure_and_missing_binary() {
    let dir = tmpdir("format-disk-fail");
    let log = dir.join("mkfs.log");
    let fake = fake_mkfs(&dir, &log, true);
    let dev = dir.join("tmp.raw");
    create_raw_disk(&dev, 1024 * 1024).unwrap();
    let err = format_disk(fake.to_str().unwrap(), &dev, "fegies-tmp").unwrap_err();
    assert!(err.to_string().contains("failed"), "{err}");
    // Missing formatter ⇒ error mentioning the binary.
    let err = format_disk(&dir.join("nope-mkfs").display().to_string(), &dev, "fegies-tmp").unwrap_err();
    assert!(err.to_string().contains("nope-mkfs"), "{err}");
    let _ = std::fs::remove_dir_all(&dir);
}

#[test]
fn format_disk_real_mkfs_if_available() {
    // Skip when mkfs.ext4 is not installed on the test host (the nix build
    // sandbox / cargo test environment may lack e2fsprogs on PATH).
    let Ok(mkfs) = which_mkfs() else {
        eprintln!("skipping: mkfs.ext4 not found on PATH");
        return;
    };
    let dir = tmpdir("format-disk-real");
    let dev = dir.join("upper.raw");
    create_raw_disk(&dev, 8 * 1024 * 1024).unwrap();
    format_disk(&mkfs, &dev, "fegies-upper").unwrap();
    // The formatted file must now carry the ext4 superblock magic 0xEF53 at
    // offset 0x438 (1024 + 56) — independent of blkid availability.
    use std::io::{Read, Seek, SeekFrom};
    let mut f = std::fs::File::open(&dev).unwrap();
    f.seek(SeekFrom::Start(0x438)).unwrap();
    let mut magic = [0u8; 2];
    f.read_exact(&mut magic).unwrap();
    assert_eq!(u16::from_le_bytes(magic), 0xEF53, "ext4 superblock magic missing");
    let _ = std::fs::remove_dir_all(&dir);
}

fn which_mkfs() -> Result<String, ()> {
    for dir in std::env::var("PATH").unwrap_or_default().split(':') {
        let p = std::path::Path::new(dir).join("mkfs.ext4");
        if p.is_file() {
            return Ok(p.display().to_string());
        }
    }
    Err(())
}

#[test]
fn write_seed_mode_0600() {
    use std::os::unix::fs::PermissionsExt;
    let dir = tmpdir("seed");
    let cfg: JobConfig = serde_json::from_str(FIXTURE_JOB).unwrap();
    let seed = build_seed(&cfg, "u", "t", "sec\nraw", None);
    write_seed(&dir, &seed).unwrap();
    let meta = std::fs::metadata(dir.join("seed.json")).unwrap();
    assert_eq!(meta.permissions().mode() & 0o777, 0o600);
    let text = std::fs::read_to_string(dir.join("seed.json")).unwrap();
    let v: serde_json::Value = serde_json::from_str(&text).unwrap();
    assert_eq!(v["cache_secret"], "sec\nraw");
    assert_eq!(v["uuid"], "u");
    assert_eq!(v["token"], "t");
}

#[test]
fn credentials_trimmed_and_raw() {
    let dir = tmpdir("creds");
    std::fs::write(dir.join("runner-token"), "  tok-1\n").unwrap();
    std::fs::write(dir.join("cache-secret"), "secret\n").unwrap();
    assert_eq!(read_credential_trimmed(&dir, "runner-token").unwrap(), "tok-1");
    assert_eq!(read_credential_raw(&dir, "cache-secret").unwrap(), "secret\n");
    std::fs::write(dir.join("empty"), " \n\t").unwrap();
    assert!(read_credential_trimmed(&dir, "empty").is_err());
    assert!(read_credential_trimmed(&dir, "missing").is_err());
    // Raw reader rejects empty / whitespace-only content but preserves
    // non-empty values byte-for-byte (trailing newline included).
    std::fs::write(dir.join("raw-empty"), "").unwrap();
    assert!(read_credential_raw(&dir, "raw-empty").is_err());
    assert!(read_credential_raw(&dir, "empty").is_err());
    assert!(read_credential_raw(&dir, "missing").is_err());
}

#[test]
fn qemu_argv_strips_crlf_kernel_params() {
    let dir = tmpdir("argv-crlf");
    let instance = "projectMercury.9d52c7d8-aebe-426b-b015-dd453aacaada";
    let jobdir = job_dir(&dir, instance);
    std::fs::create_dir_all(&jobdir).unwrap();
    let kp = std::env::temp_dir().join(format!("fegies-ci-test-kp-crlf-{}", std::process::id()));
    std::fs::write(&kp, "console=ttyS0 init=/nix/store/xxx/init\r\n").unwrap();
    let job = FIXTURE_JOB.replace(
        "/nix/store/ddd-kernel-params",
        &kp.display().to_string(),
    );
    std::fs::write(jobdir.join("job.json"), job).unwrap();
    let inst = Instance::parse(instance).unwrap();
    let cfg = load_job(&jobdir, &inst).unwrap();
    let argv = qemu_argv(&cfg, instance, &jobdir).unwrap();
    let i = argv.iter().position(|a| a == "-append").unwrap();
    assert_eq!(argv[i + 1], "console=ttyS0 init=/nix/store/xxx/init");
    let _ = std::fs::remove_file(&kp);
}

#[test]
fn print_argv_mode_does_not_touch_state() {
    let bin = env!("CARGO_BIN_EXE_fegies-ci-run");
    let state = tmpdir("printargv-state");
    let instance = "projectMercury.9d52c7d8-aebe-426b-b015-dd453aacaada";
    let jobdir = job_dir(&state, instance);
    std::fs::create_dir_all(&jobdir).unwrap();
    let kp = std::env::temp_dir().join(format!("fegies-ci-test-kp2-{}", std::process::id()));
    std::fs::write(&kp, "console=ttyS0\n").unwrap();
    // Image artifacts must exist; point them at temp files.
    let sq = state.join("system.squashfs");
    let ke = state.join("bzImage");
    let ir = state.join("initrd");
    for p in [&sq, &ke, &ir] { std::fs::write(p, b"x").unwrap(); }
    let job = FIXTURE_JOB
        .replace("/nix/store/ddd-kernel-params", &kp.display().to_string())
        .replace("/nix/store/aaa-system.squashfs", &sq.display().to_string())
        .replace("/nix/store/bbb-kernel/bzImage", &ke.display().to_string())
        .replace("/nix/store/ccc-initrd/initrd", &ir.display().to_string());
    std::fs::write(jobdir.join("job.json"), job).unwrap();
    let out = std::process::Command::new(bin)
        .env("FEGIES_STATEDIR", &state)
        .env_remove("CREDENTIALS_DIRECTORY")
        .args(["--print-argv", instance])
        .output()
        .unwrap();
    assert!(out.status.success(), "stderr: {}", String::from_utf8_lossy(&out.stderr));
    let lines: Vec<String> = String::from_utf8(out.stdout).unwrap().lines().map(String::from).collect();
    assert_eq!(lines[0], "qemu-system-x86_64");
    assert!(lines.contains(&format!("name=opt/org.fegies/ci-seed,file={}", jobdir.join("seed.json").display())));
    assert!(lines.iter().any(|l| l == &format!("unix:{},server=on,wait=off", jobdir.join("monitor.sock").display())));
    // No side effects: no seed.json, no disks.
    assert!(!jobdir.join("seed.json").exists());
    assert!(!jobdir.join("upper.raw").exists());
    assert!(!jobdir.join("tmp.raw").exists());
    assert!(!jobdir.join("repo.raw").exists());
    let _ = std::fs::remove_file(&kp);
}
