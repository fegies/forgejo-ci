//! fegies-ci-run — per-job launcher for the on-demand runner pool.
//!
//! Replaces fegies-ci-register.sh + fegies-ci-boot.sh for one job:
//!   fegies-ci-run <repo>.<handle>
//! Reads $FEGIES_STATEDIR/jobs/<instance>/job.json (default statedir
//! /var/lib/fegies-ci-pool), registers an ephemeral org runner, mints an
//! attic token (if configured), writes seed.json (0600), creates sparse raw
//! disks (each formatted no-journal ext4 by job.mkfs on the host), and execs
//! QEMU (replacing this process, so QEMU is PID 1 of the systemd unit).
//!
//! `--print-argv <instance>` parses job.json and prints the QEMU argv (one
//! arg per line) without registering, touching disks, or networking.

use anyhow::{bail, Result};
use fegies_ci_dispatch::dispatch::write_runner_id;
use fegies_ci_dispatch::*;
use std::os::unix::process::CommandExt;
use std::path::PathBuf;
use std::process::Command;

const USAGE: &str = "usage: fegies-ci-run [--print-argv] [--credentials-dir <dir>] <repo>.<handle>";

struct Opts {
    print_argv: bool,
    credentials_dir: Option<PathBuf>,
    instance: String,
}

fn parse_args() -> Result<Opts> {
    let mut args = std::env::args().skip(1);
    let mut print_argv = false;
    let mut credentials_dir = None;
    let mut instance = None;
    while let Some(a) = args.next() {
        match a.as_str() {
            "--print-argv" => print_argv = true,
            "--credentials-dir" => {
                let v = args.next().ok_or_else(|| anyhow::anyhow!("--credentials-dir requires a value"))?;
                credentials_dir = Some(PathBuf::from(v));
            }
            "-h" | "--help" => {
                println!("{USAGE}");
                std::process::exit(0);
            }
            other if other.starts_with('-') => bail!("unknown argument '{other}'\n{USAGE}"),
            other => {
                if instance.is_some() {
                    bail!("unexpected extra argument '{other}'\n{USAGE}");
                }
                instance = Some(other.to_string());
            }
        }
    }
    let instance = instance.ok_or_else(|| anyhow::anyhow!("missing instance name\n{USAGE}"))?;
    Ok(Opts { print_argv, credentials_dir, instance })
}

fn statedir() -> PathBuf {
    PathBuf::from(std::env::var("FEGIES_STATEDIR").unwrap_or_else(|_| DEFAULT_STATEDIR.to_string()))
}

fn credentials_dir(opts: &Opts) -> Result<PathBuf> {
    if let Some(d) = &opts.credentials_dir {
        return Ok(d.clone());
    }
    match std::env::var("CREDENTIALS_DIRECTORY") {
        Ok(d) if !d.is_empty() => Ok(PathBuf::from(d)),
        _ => bail!("CREDENTIALS_DIRECTORY is unset (use --credentials-dir / CREDENTIALS_DIRECTORY)"),
    }
}

#[tokio::main(flavor = "current_thread")]
async fn main() {
    if let Err(e) = run().await {
        eprintln!("fegies-ci: run: {e:#}");
        std::process::exit(1);
    }
}

async fn run() -> Result<()> {
    let opts = parse_args()?;
    let instance = Instance::parse(&opts.instance)?;
    let dir = job_dir(&statedir(), &opts.instance);
    let cfg = load_job(&dir, &instance)?;
    validate_artifacts(&cfg)?;

    if opts.print_argv {
        for a in qemu_argv(&cfg, &opts.instance, &dir)? {
            println!("{a}");
        }
        return Ok(());
    }

    // Validate sizes early (before network/disk side effects).
    let upper_size = parse_size(&cfg.nix_upper_disk_size)?;
    let tmp_size = parse_size(&cfg.tmp_disk_size)?;
    let repo_size = parse_size(&cfg.repo_disk_size)?;

    let cred_dir = credentials_dir(&opts)?;
    let org_token = read_credential_trimmed(&cred_dir, &cfg.credentials.runner_token)?;
    let cache_secret = read_credential_raw(&cred_dir, &cfg.credentials.cache_secret)?;

    // 1. Register an ephemeral ORG-scoped runner. The client carries bounded
    //    connect/request timeouts (20s/10s) so a hung Forgejo cannot hold the
    //    slot; `register_runner` retries transient failures briefly.
    let http = build_http_client()?;
    let reg = register_runner(&http, &cfg, &org_token).await?;
    // Record the registered runner id in the job dir so the dispatcher's
    // orphan-runner sweep can recognize runners owned by a live unit.
    write_runner_id(&dir, &reg.id)?;
    eprintln!(
        "fegies-ci: registered runner {} (id={}, instance={})",
        cfg.runner_name(), reg.id, opts.instance
    );

    // 2. Mint attic token (if configured). All-or-nothing: seed only gets
    //    attic fields when BOTH token and cache public key are available.
    let attic_seed = if let Some(attic) = &cfg.attic {
        let cache = attic.cache_name(&cfg.repo);
        let sub = format!("fegies-ci-{}-{}", cfg.repo, cfg.handle);
        let token = mint_attic_token(&attic.adm, &sub, &attic.validity, &cache).await?;
        let public_key = match std::fs::read_to_string(&attic.key_file) {
            Ok(text) => match lookup_public_key(&text, &cache) {
                Some(pk) => Some(pk),
                None => {
                    eprintln!(
                        "fegies-ci: run: warning: no public key for cache '{}' in {} (seed stays attic-free)",
                        cache, attic.key_file.display()
                    );
                    None
                }
            },
            Err(_) => {
                eprintln!(
                    "fegies-ci: run: warning: attic keys file {} missing/unreadable (seed stays attic-free)",
                    attic.key_file.display()
                );
                None
            }
        };
        public_key.map(|pk| AtticSeed {
            url: attic.nix_cache_url(&cfg.repo),
            token,
            name: cache,
            public_key: pk,
        })
    } else {
        None
    };

    // 3. Seed + raw sparse disks, formatted as throwaway no-journal ext4
    //    HERE (host side, before QEMU starts) when job.mkfs is set — the
    //    guest initrd only mounts them. Formatting on the host is faster than
    //    in the guest (the old fegies-disks-init initrd step cost ~1 s of the
    //    boot, including e2fsprogs binary loading into the initrd).
    let seed = build_seed(&cfg, &reg.uuid, &reg.token, &cache_secret, attic_seed);
    write_seed(&dir, &seed)?;
    // Filesystem labels must match modules/vm-image.nix (log + debugging aid).
    let disks: [(&str, &str, u64); 3] = [
        ("upper.raw", "fegies-upper", upper_size),
        ("tmp.raw", "fegies-tmp", tmp_size),
        ("repo.raw", "fegies-repo", repo_size),
    ];
    for (file, label, size) in disks {
        let path = dir.join(file);
        create_raw_disk(&path, size)?;
        if let Some(mkfs) = &cfg.mkfs {
            format_disk(mkfs, &path, label)?;
        }
    }

    // 4. Build argv and exec QEMU (replaces this process → QEMU is PID 1).
    let argv = qemu_argv(&cfg, &opts.instance, &dir)?;
    let mut cmd = Command::new(&argv[0]);
    cmd.args(&argv[1..]);
    let err = cmd.exec();
    Err(anyhow::anyhow!("exec {} failed: {err}", argv[0]))
}
