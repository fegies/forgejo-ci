{
  description = "fegies-ci — per-job ephemeral VM runners for Forgejo Actions on gitea.fegies.me";

  inputs.nixpkgs.url = "github:NixOS/nixpkgs/nixos-26.11";

  outputs =
    { self, nixpkgs }:
    let
      system = "x86_64-linux";
      lib = nixpkgs.lib;
      pkgs = nixpkgs.legacyPackages.${system};

      # Build the direct-kernel boot artifacts for the per-job runner VM
      # (WORKSTREAM C). Takes fegies.ci.runnerVm overrides as `runnerVm`,
      # plus extra NixOS modules if needed. The flat attrset (see
      # lib/mk-runner-image.nix for the full contract) is turned into the
      # `ci-vm` linkFarm below (flake outputs must stay derivations).
      mkRunnerImage =
        args: (import ./lib/mk-runner-image.nix) ({ nixpkgs = nixpkgs; } // args);

      # The four artifacts of the direct-kernel image, in a single
      # linkFarm-style derivation (so `fegies.ci.pool.image` stays a plain
      # package; pool.nix plumbers FEGIES_SQUASHFS/FEGIES_KERNEL/
      # FEGIES_INITRD/FEGIES_KERNEL_PARAMS from these four names).
      bootArtifacts = mkRunnerImage { };
      ciVmFarm = pkgs.linkFarm "fegies-ci-vm" [
        {
          name = "system.squashfs";
          path = bootArtifacts.storeSquashfs;
        }
        {
          name = "kernel";
          path = bootArtifacts.kernel;
        }
        {
          name = "initrd";
          path = bootArtifacts.initrd;
        }
        {
          name = "kernel-params";
          path = bootArtifacts.kernelParams;
        }
      ];

      # Host-side Rust package for the on-demand pool: `fegies-ci-run` (slot
      # launcher) + `fegies-ci-dispatch` (org jobs-list dispatcher loop).
      fegies-ci-dispatch-pkg =
        pkgs.callPackage ./lib/fegies-ci-dispatch/package.nix { };

      # Host configuration with every module enabled, used only to keep the
      # host-side systemd wiring and option plumbing honest in CI: all NixOS
      # module assertions and unit definitions are evaluated without building
      # a system (see checks.host-config-wiring).
      testHost = lib.nixosSystem {
        inherit system;
        modules = [
          self.nixosModules.default
          {
            fegies.ci.cacheServer = {
              enable = true;
              secretFile = pkgs.writeText "dummy-cache-secret" "dummy";
            };
            fegies.ci.atticCache = {
              enable = true;
              secretFile = pkgs.writeText "dummy-attic-secret"
                "ATTIC_SERVER_TOKEN_RS256_SECRET_BASE64=dummy-attic-secret";
            };
            # Nested-KVM capability guarantee (vendor-appropriate: this
            # dev box is AMD — kvm_amd nested=1 verified 2026-12-13;
            # Intel hosts use kvm-intel nested=1): declarative modprobe
            # option lines + boot-blocking check oneshot; the pool
            # template (checked below) requires it only when the pool is
            # enabled too.
            fegies.ci.nestedKvm.enable = true;
            fegies.ci.pool = {
              enable = true;
              dispatchPackage = self.packages.${system}.fegies-ci-dispatch;
              # `image` deliberately NOT set: the default is the flake's
              # ci-vm package (exercised by checks.pool-default-image).
              forgejo.runnerTokenFile = pkgs.writeText "dummy-token" "dummy";
              dispatchTokenFile = pkgs.writeText "dummy-dispatch-token" "dummy-dispatch";
              cacheSecretFile = pkgs.writeText "dummy-cache-secret" "dummy";
              # On-demand pool: two repos, 2+1 slot budgets (dispatcher-enforced).
              repos = [
                {
                  name = "project-slack";
                  slots = 2;
                }
                {
                  name = "projectMercury";
                  slots = 1;
                }
              ];
            };
          }
        ];
      };
    in
    {
      # `nixosModules.default` is an attrset module: it imports ./modules and
      # sets `_module.args.fegiesCi = self` (the flake's own outputs), so
      # `fegies.ci.pool.image` defaults to this flake's `ci-vm` package
      # (`self.packages.<system>.ci-vm`) without the consumer writing it.
      nixosModules.default = {
        imports = [ ./modules ];
        _module.args.fegiesCi = self;
      };

      lib.mkRunnerImage = mkRunnerImage;

      packages.${system} = {
        # Direct-kernel runner image artifacts (linkFarm): system.squashfs,
        # kernel, initrd, kernel-params — consumed by fegies.ci.pool.image
        # (see lib/mk-runner-image.nix).
        ci-vm = ciVmFarm;
        # Host-side on-demand pool launcher + dispatcher.
        fegies-ci-dispatch = fegies-ci-dispatch-pkg;
        # Exposed for the test harness (harness runs cache-server host-side).
        forgejo-runner = pkgs.forgejo-runner;
      };

      devShells.${system}.default = pkgs.mkShell {
        packages = with pkgs; [
          python3
          curl
          jq
          shellcheck
          qemu_kvm
          socat
          util-linux
          e2fsprogs
          git
          cargo
          rustc
        ];
      };

      # End-to-end check harness entry point:
      #   nix run .#e2e
      # Builds the runner VM image, boots it under KVM against the mock
      # Forgejo + a real cache server, and asserts the full chain (see
      # tests/run-e2e.sh). Runs OUTSIDE the sandbox: it needs /dev/kvm, the
      # nix CLI for image builds, and loopback ports.
      apps.${system}.e2e = {
        type = "app";
        program = builtins.toString (pkgs.writeShellScript "fegies-ci-e2e" ''
          export PATH="${lib.makeBinPath [
            pkgs.python3
            pkgs.curl
            pkgs.jq
            pkgs.shellcheck
            pkgs.qemu_kvm
            pkgs.socat
            pkgs.util-linux
            pkgs.e2fsprogs
            pkgs.nix
            pkgs.git
          ]}:''${PATH:-}"
          # The script copies itself into the store; hand it the checkout it
          # should evaluate when invoked via `nix run .#e2e` from inside the
          # repo, else fall back to its own git-based resolution.
          export FEGIES_E2E_REPO_ROOT="$(git -C "$PWD" rev-parse --show-toplevel 2>/dev/null || true)"
          # Per-job launcher package (fegies-ci-run): the app never runs the
          # dispatcher itself, but the e2e helpers invoke fegies-ci-run, so
          # the built package is an input and handed over via the knob.
          export FEGIES_E2E_DISPATCH_BIN="${fegies-ci-dispatch-pkg}/bin/fegies-ci-run"
          exec ${./tests/run-e2e.sh}
        '');
      };

      checks.${system} = {
        host-config-wiring = pkgs.runCommand "fegies-ci-host-wiring-check" {
          unitCount = toString (lib.length (lib.attrNames testHost.config.systemd.units));
        } ''
          echo "fegies-ci host config: $unitCount systemd units evaluated"
          test "$unitCount" -gt 40
          touch $out
        '';

        # ── fegies.ci.pool.image default (flake-shipped ci-vm) ──────────────
        #
        # With the module imported through the flake entry point
        # (`fegies-ci.nixosModules.default`) and NO explicit
        # `fegies.ci.pool.image`, the option must default to this flake's
        # `packages.<system>.ci-vm` linkFarm (exact same store path), and a
        # minimal pool config (no image) must evaluate with no failed
        # assertions. A direct `./modules` import (no flake wrapper) keeps
        # the old requirement: the option has no value unless set — the
        # fallback error is lazy, so merely NOT reading pool.image stays fine.
        pool-default-image =
          let
            flakeHost = lib.nixosSystem {
              inherit system;
              modules = [
                self.nixosModules.default
                {
                  fegies.ci.pool = {
                    enable = true;
                    # `image` deliberately omitted: the flake default.
                    forgejo.runnerTokenFile = "/dev/null";
                    dispatchTokenFile = "/dev/null";
                    cacheSecretFile = "/dev/null";
                    repos = [
                      {
                        name = "projectMercury";
                        slots = 1;
                      }
                    ];
                  };
                }
              ];
            };
            plainHost = lib.nixosSystem {
              inherit system;
              modules = [
                ./modules
                {
                  fegies.ci.runnerVm.enable = true;
                }
              ];
            };
            boolStr = b: if b then "true" else "false";
          in
          pkgs.runCommand "fegies-ci-pool-default-image-check" {
            image = flakeHost.config.fegies.ci.pool.image;
            expected = self.packages.${system}.ci-vm;
            testHostImage = testHost.config.fegies.ci.pool.image;
            # fegies-ci's own assertions only (a minimal host has no
            # fileSystems/bootloader → NixOS-level "must be bootable"
            # assertions that are irrelevant here).
            failedAssertions = lib.concatStringsSep " | " (
              map (a: a.message or "?") (
                lib.filter (
                  a: !a.assertion && lib.hasPrefix "fegies.ci." (a.message or "?")
                ) flakeHost.config.assertions
              )
            );
            plainEvalsWithoutImage = boolStr (plainHost.config.fegies.ci.pool.enable == false);
          } ''
            set -euo pipefail
            [ "$image" = "$expected" ] \
              || { echo "FAIL: fegies.ci.pool.image default '$image' != packages.ci-vm '$expected'" >&2; exit 1; }
            [ "$testHostImage" = "$expected" ] \
              || { echo "FAIL: testHost pool.image '$testHostImage' != packages.ci-vm '$expected'" >&2; exit 1; }
            [ -z "$failedAssertions" ] \
              || { echo "FAIL: minimal flake-module host failed assertions: $failedAssertions" >&2; exit 1; }
            [ "$plainEvalsWithoutImage" = "true" ] \
              || { echo "FAIL: plain ./modules import without image must stay evaluable (image lazy)" >&2; exit 1; }
            echo "fegies-ci pool default image: OK (default == flake ci-vm: $image)"
            touch $out
          '';

        # ── fegies.ci.secrets: host-generated cache + attic secrets ────────
        #
        # A host with cacheServer + atticCache + pool + secrets enabled and
        # NO explicit secretFile options: the module must default all three
        # consumer options to the generated paths under
        # /var/lib/fegies-ci-secrets, install the fegies-ci-secrets-gen
        # oneshot (root, generate-missing-only script with the openssl
        # commands, before the consumers), and order/require every consumer
        # after it. Also proves the secrets-gen unit is absent with secrets
        # disabled (testHost).
        secrets-wiring =
          let
            secretsHost = lib.nixosSystem {
              inherit system;
              modules = [
                self.nixosModules.default
                {
                  fegies.ci.secrets.enable = true;
                  fegies.ci.cacheServer.enable = true;
                  fegies.ci.atticCache.enable = true;
                  fegies.ci.pool = {
                    enable = true;
                    # image: the flake default (packages.${system}.ci-vm)
                    forgejo.runnerTokenFile = pkgs.writeText "secrets-check-token" "dummy";
                    dispatchTokenFile = pkgs.writeText "secrets-check-dispatch-token" "dummy";
                    repos = [ { name = "projectMercury"; slots = 1; } ];
                  };
                }
              ];
            };
            sc = secretsHost.config;
            gen = sc.systemd.services.fegies-ci-secrets-gen;
            genExec = toString gen.serviceConfig.ExecStart;
            genScript = builtins.readFile genExec;
            genOnTestHost = testHost.config.systemd.units ? "fegies-ci-secrets-gen.service";
            attrList = l: lib.concatStringsSep " " (map toString l);
            boolStr = b: if b then "true" else "false";
            consumerAfter = map (u: {
              name = u;
              after = attrList (sc.systemd.services.${u}.after or [ ]);
              requires = attrList (sc.systemd.services.${u}.requires or [ ]);
            }) [ "fegies-ci-cache-server" "fegies-ci-pool-dispatch" "fegies-ci-pool@" "fegies-ci-attic-bootstrap" "atticd" ];
            # A user-set secretFile that differs from the generated path must
            # trip the module's assertions (secrets.enable says "the generated
            # paths ARE the consumer paths").
            mismatchHost = lib.nixosSystem {
              inherit system;
              modules = [
                ./modules
                {
                  fegies.ci.secrets.enable = true;
                  fegies.ci.cacheServer = {
                    enable = true;
                    secretFile = pkgs.writeText "mismatch-cache-secret" "x";
                  };
                }
              ];
            };
            mismatchAssertionFailed = boolStr (lib.any (a: !a.assertion && lib.hasInfix "fegies.ci.secrets" (a.message or ""))
              (mismatchHost.config.assertions or [ ]));
          in
          pkgs.runCommand "fegies-ci-secrets-wiring-check" {
            nativeBuildInputs = with pkgs; [ gnugrep coreutils jq ];
            inherit genScript;
            cacheSecret = toString sc.fegies.ci.cacheServer.secretFile;
            poolCacheSecret = toString sc.fegies.ci.pool.cacheSecretFile;
            atticSecret = toString sc.fegies.ci.atticCache.secretFile;
            cacheLedger = attrList (sc.systemd.services.fegies-ci-cache-server.serviceConfig.LoadCredential or [ ]);
            poolLedger = attrList (sc.systemd.services."fegies-ci-pool@".serviceConfig.LoadCredential or [ ]);
            atticEnvFile = toString sc.services.atticd.environmentFile;
            genType = toString gen.serviceConfig.Type;
            genRemain = toString gen.serviceConfig.RemainAfterExit;
            genUser = toString gen.serviceConfig.User;
            genWantedBy = attrList gen.wantedBy;
            genBefore = attrList gen.before;
            genPath = attrList (map toString (gen.path or [ ]));
            hasGenOnTestHost = boolStr genOnTestHost;
            consumers = builtins.toJSON consumerAfter;
            mismatchAssertionFailedStr = mismatchAssertionFailed;
            allSecretsAssertions =
              boolStr (sc.fegies.ci.secrets.enable
                && sc.fegies.ci.cacheServer.secretFile == sc.fegies.ci.secrets.cacheSecretFile
                && sc.fegies.ci.pool.cacheSecretFile == sc.fegies.ci.secrets.cacheSecretFile
                && sc.fegies.ci.atticCache.secretFile == sc.fegies.ci.secrets.atticSecretFile);
          } ''
            set -euo pipefail

            # consumer options default to the generated paths (mkDefault wins
            # only when nothing explicit is set)
            [ "$cacheSecret" = "/var/lib/fegies-ci-secrets/cache-secret" ] \
              || { echo "FAIL: cacheServer.secretFile='$cacheSecret'" >&2; exit 1; }
            [ "$poolCacheSecret" = "/var/lib/fegies-ci-secrets/cache-secret" ] \
              || { echo "FAIL: pool.cacheSecretFile='$poolCacheSecret'" >&2; exit 1; }
            [ "$atticSecret" = "/var/lib/fegies-ci-secrets/atticd-env" ] \
              || { echo "FAIL: atticCache.secretFile='$atticSecret'" >&2; exit 1; }
            [ "$allSecretsAssertions" = "true" ] \
              || { echo "FAIL: fegies.ci.secrets assertions failed in the all-default config" >&2; exit 1; }

            # gen unit shape: root oneshot, wantedBy multi-user, before consumers
            [ "$genType" = "oneshot" ] || { echo "FAIL: gen Type=$genType" >&2; exit 1; }
            [ "$genRemain" = "1" ] || { echo "FAIL: gen RemainAfterExit=$genRemain" >&2; exit 1; }
            [ "$genUser" = "root" ] || { echo "FAIL: gen User=$genUser" >&2; exit 1; }
            case "$genWantedBy" in *"multi-user.target"*) ;; *) echo "FAIL: gen wantedBy=$genWantedBy" >&2; exit 1;; esac
            for u in fegies-ci-cache-server.service fegies-ci-pool-dispatch.service atticd.service fegies-ci-attic-bootstrap.service 'fegies-ci-pool@.service'; do
              case "$genBefore" in
                *"$u"*) ;;
                *) echo "FAIL: gen before misses $u ($genBefore)" >&2; exit 1;;
              esac
            done
            case "$genPath" in
              *openssl*) ;;
              *) echo "FAIL: gen path lacks openssl ($genPath)" >&2; exit 1;;
            esac

            # script content: commands + atomic/perms + generate-missing-only
            printf '%s\n' "$genScript" > gen.sh
            grep -qF 'openssl rand -hex 32' gen.sh
            grep -qF 'openssl genrsa -traditional 4096' gen.sh
            grep -qF 'base64 -w0' gen.sh
            grep -qF 'ATTIC_SERVER_TOKEN_RS256_SECRET_BASE64' gen.sh
            grep -qF '/var/lib/fegies-ci-secrets/cache-secret' gen.sh
            grep -qF '/var/lib/fegies-ci-secrets/atticd-env' gen.sh
            grep -qF 'chmod 0400' gen.sh
            grep -qF 'chmod 0440' gen.sh
            grep -qF 'chgrp fegies-ci-pool' gen.sh
            grep -qF 'if [ -e "$cache_secret" ]' gen.sh
            grep -qF 'if [ -e "$attic_env" ]' gen.sh
            grep -qF 'mv -f "$tmp"' gen.sh

            # consumers read the generated paths
            case "$cacheLedger" in
              *"cache-secret:/var/lib/fegies-ci-secrets/cache-secret"*) ;;
              *) echo "FAIL: cache-server LoadCredential=$cacheLedger" >&2; exit 1;;
            esac
            case "$poolLedger" in
              *"cache-secret:/var/lib/fegies-ci-secrets/cache-secret"*) ;;
              *) echo "FAIL: pool LoadCredential=$poolLedger" >&2; exit 1;;
            esac
            [ "$atticEnvFile" = "/var/lib/fegies-ci-secrets/atticd-env" ] \
              || { echo "FAIL: atticd environmentFile=$atticEnvFile" >&2; exit 1; }

            # every consumer requires + orders after the generator (requires,
            # not wants: a failed generator must BLOCK the consumers)
            printf '%s\n' "$consumers" > consumers.json
            for u in fegies-ci-cache-server fegies-ci-pool-dispatch 'fegies-ci-pool@' fegies-ci-attic-bootstrap atticd; do
              grep -qF "\"name\":\"$u\"" consumers.json \
                || { echo "FAIL: consumer $u missing from services" >&2; exit 1; }
              jq -e --arg u "$u" '.[] | select(.name == $u) | (.after | contains("fegies-ci-secrets-gen.service")) and (.requires | contains("fegies-ci-secrets-gen.service"))' consumers.json >/dev/null \
                || { echo "FAIL: consumer $u lacks requires/after fegies-ci-secrets-gen.service" >&2; exit 1; }
            done

            # secrets disabled (testHost) ⇒ generator unit absent
            [ "$hasGenOnTestHost" = "false" ] \
              || { echo "FAIL: fegies-ci-secrets-gen.service present despite secrets disabled" >&2; exit 1; }

            # secrets.enable + explicit mismatching secretFile ⇒ assertion fails
            [ "$mismatchAssertionFailedStr" = "true" ] \
              || { echo "FAIL: mismatching cacheServer.secretFile did not trip a fegies.ci.secrets assertion" >&2; exit 1; }

            echo "fegies-ci secrets wiring: OK"
            touch $out
          '';

        # ── direct-kernel boot wiring (on-demand launcher) ──────────────────
        #
        # 1. the ci-vm linkFarm contains EXACTLY the four artifacts and
        #    nixos.qcow2 is GONE;
        # 2. the kernel cmdline file carries console=ttyS0 (and this pin's
        #    required init=<toplevel>/prepare-root);
        # 3. the dispatcher's jobTemplate points at the four artifacts
        #    (farm links resolve to the real files);
        # 4. the launcher's `fegies-ci-run --print-argv <instance>` against a
        #    fixture job.json produces the direct-kernel qemu argv:
        #    -kernel/-initrd/-append present, squashfs drive read-only raw,
        #    three raw per-job drives (upper.raw/tmp.raw/repo.raw) inside the
        #    job dir, no qcow2 / discard=unmap / nixos.qcow2, ga+monitor
        #    sockets in the job dir, fw_cfg seed in the job dir;
        # 5. system.squashfs is a zstd squashfs (unsquashfs -s header probe).
        direct-kernel-wiring = pkgs.runCommand "fegies-ci-direct-kernel-wiring-check" {
          nativeBuildInputs = with pkgs; [ gnugrep coreutils squashfsTools ];
          image = self.packages.${system}.ci-vm;
          launcher = self.packages.${system}.fegies-ci-dispatch;
          dispatchConfig = testHost.config.systemd.services.fegies-ci-pool-dispatch.serviceConfig.ExecStart;
          envParams = "${testHost.config.fegies.ci.pool.image}/kernel-params";
          envSquash = "${testHost.config.fegies.ci.pool.image}/system.squashfs";
          envKernel = "${testHost.config.fegies.ci.pool.image}/kernel";
          envInitrd = "${testHost.config.fegies.ci.pool.image}/initrd";
        } ''
          set -euo pipefail

          # 1. exactly the four artifacts, no root disk of yesteryear
          listing="$(cd "$image" && ls -1 | sort | tr '\n' ' ')"
          echo "ci-vm farm contents: $listing"
          case "$listing" in
            "initrd kernel kernel-params system.squashfs ") ;;
            *) echo "FAIL: ci-vm must contain exactly initrd/kernel/kernel-params/system.squashfs" >&2; exit 1 ;;
          esac
          [ ! -e "$image/nixos.qcow2" ] \
            || { echo "FAIL: nixos.qcow2 must be gone (direct-kernel boot)" >&2; exit 1; }

          # 2. cmdline: console + init= (systemd-initrd hands over via
          #    <closure>/prepare-root inside the real root in this pin; see
          #    lib/mk-runner-image.nix)
          grep -q "console=ttyS0" "$envParams"
          grep -qE "init=/nix/store/[a-z0-9]{32}-nixos-system-.*/prepare-root" "$envParams" \
            || { echo "FAIL: kernel-params lack init=<toplevel>/prepare-root" >&2; exit 1; }

          # 3. dispatcher jobTemplate wiring: the four artifact paths must
          #    resolve INTO the four artifacts (farm links dereference to the
          #    real files — kernel → <linux>/bzImage, initrd → <initrd>/initrd)
          case "$dispatchConfig" in
            *fegies-ci-dispatch*--config*) ;;
            *) echo "FAIL: dispatcher ExecStart does not run fegies-ci-dispatch --config (got '$dispatchConfig')" >&2; exit 1 ;;
          esac
          for f in "$envSquash system.squashfs" "$envKernel bzImage" \
                   "$envInitrd initrd" "$envParams fegies-ci-kernel-params"; do
            path="''${f% *}"
            want="''${f##* }"
            resolved="$(readlink -f "$path")"
            case "$(basename "$resolved")" in
              *"$want") ;;
              *) echo "FAIL: image artifact '$path' does not resolve to *$want (got '$resolved')" >&2; exit 1 ;;
            esac
          done

          # 4. launcher qemu argv contract: build a fixture instance under a
          #    temp statedir and ask `fegies-ci-run --print-argv` for the
          #    exact argv. Dummy artifact files satisfy validate_artifacts.
          export FEGIES_STATEDIR="$PWD/statedir"
          inst="demorepo.abcdef01-2345-6789-abcd-ef0123456789"
          jobdir="$FEGIES_STATEDIR/jobs/$inst"
          mkdir -p "$jobdir" "$PWD/artifacts"
          touch "$PWD/artifacts/system.squashfs" "$PWD/artifacts/kernel" \
                "$PWD/artifacts/initrd"
          printf 'console=ttyS0 init=/run/prepare-root\n' > "$PWD/artifacts/kernel-params"
          cat > "$jobdir/job.json" <<EOF_JSON
          {
            "repo": "demorepo",
            "handle": "abcdef01-2345-6789-abcd-ef0123456789",
            "forgejoUrl": "https://forgejo.example",
            "org": "fegies",
            "credentials": { "runnerToken": "runner-token", "cacheSecret": "cache-secret" },
            "cacheUrl": "http://10.0.2.2:4127/",
            "image": {
              "squashfs": "$PWD/artifacts/system.squashfs",
              "kernel": "$PWD/artifacts/kernel",
              "initrd": "$PWD/artifacts/initrd",
              "kernelParams": "$PWD/artifacts/kernel-params"
            },
            "cpuModel": "host",
            "cpus": 4,
            "memory": 2048,
            "nixUpperDiskSize": "40G",
            "tmpDiskSize": "16G",
            "repoDiskSize": "8G",
            "qemu": "qemu-system-x86_64",
            "mkfs": "mkfs.ext4"
          }
          EOF_JSON

          "$launcher/bin/fegies-ci-run" --print-argv "$inst" > argv.txt
          echo "launcher argv:"
          cat argv.txt

          grep -qx -- '-kernel' argv.txt
          grep -qx -- '-initrd' argv.txt
          grep -qx -- '-append' argv.txt
          grep -q "^file=$PWD/artifacts/system.squashfs,if=none,read-only=on,format=raw,id=sqfs-lower$" argv.txt \
            || { echo "FAIL: the store lower drive must be read-only=on,format=raw" >&2; exit 1; }
          grep -q 'virtio-blk-pci,drive=sqfs-lower,serial=fegies-store' argv.txt \
            || { echo "FAIL: the store lower must ride a virtio-blk device with its serial" >&2; exit 1; }
          if grep 'id=sqfs-lower' argv.txt | grep -q 'cache=unsafe'; then
            echo "FAIL: cache=unsafe must not be on the read-only squashfs lower" >&2; exit 1
          fi
          for d in upper tmp repo; do
            grep -qx "file=$jobdir/$d.raw,if=none,format=raw,cache=unsafe,id=disk-$d" argv.txt \
              || { echo "FAIL: per-job $d drive must be a raw cache=unsafe drive in the job dir" >&2; exit 1; }
          done
          if grep -q 'discard=unmap' argv.txt; then
            echo "FAIL: discard=unmap must be gone (raw sparse drives)" >&2; exit 1
          fi
          if grep -q 'format=qcow2\|nixos.qcow2\|qemu-img' argv.txt; then
            echo "FAIL: qcow2/qemu-img references linger in launcher argv" >&2; exit 1
          fi
          grep -q "fw_cfg" argv.txt
          grep -q "file=$jobdir/seed.json" argv.txt \
            || { echo "FAIL: fw_cfg seed must live in the job dir" >&2; exit 1; }
          grep -q "path=$jobdir/ga.sock" argv.txt \
            || { echo "FAIL: ga socket must live in the job dir" >&2; exit 1; }
          grep -q "unix:$jobdir/monitor.sock" argv.txt \
            || { echo "FAIL: monitor socket must live in the job dir" >&2; exit 1; }
          # explicit slirp nic (the guest uses static 10.0.2.15/24, no DHCP)
          grep -q '^user,model=virtio-net-pci,net=10\.0\.2\.0/24,host=10\.0\.2\.2,dhcpstart=10\.0\.2\.15$' argv.txt \
            || { echo "FAIL: -nic must be the explicit static slirp network (got: $(grep -A1 -- '^-nic$' argv.txt | tr '\n' ' '))" >&2; exit 1; }
          grep -qx -- '-enable-kvm' argv.txt
          grep -qx -- '-cpu' argv.txt
          grep -qx -- '-smp' argv.txt
          grep -qx -- '-m' argv.txt

          # 5. system.squashfs really is a zstd squashfs
          unsquashfs -s "$envSquash" | grep -qi "zstd" \
            || { echo "FAIL: system.squashfs is not zstd-compressed" >&2; exit 1; }

          echo "fegies-ci direct-kernel wiring: OK"
          touch $out
        '';

        # ── WORKSTREAM C: empirical kernel-free proof of the stage-2 tree ──
        #
        # The squashfs builder's manifest lists every store path the walk
        # gathered. For THIS pin the walk must contain ZERO store paths
        # whose hash-stripped basename belongs to the kernel or initrd
        # derivations (`linux-<version>`, `initrd-linux-<version>`): the
        # in-builder guard already hard-fails; this check re-states it
        # from the artifact side (the check's OWN env intentionally
        # includes the kernel version — the proof is that the squashfs
        # does NOT contain those store paths).
        ci-vm-stage2-kernel-free =
          let
            probe = lib.nixosSystem {
              inherit system;
              modules = [
                ./modules
                { fegies.ci.runnerVm.enable = true; }
              ];
            };
          in
          pkgs.runCommand "fegies-ci-stage2-kernel-free-check" {
            nativeBuildInputs = with pkgs; [ gnugrep coreutils gnused ];
            image = self.packages.${system}.ci-vm;
            kVer = probe.config.boot.kernelPackages.kernel.version;
          } ''
            set -euo pipefail
            squash="$(readlink -f "$image/system.squashfs")"
            manifest="$(dirname "$squash")/manifest"
            [ -e "$manifest" ] || { echo "FAIL: builder manifest missing at $manifest" >&2; exit 1; }
            [ -n "$kVer" ] || { echo "FAIL: could not probe kernel version" >&2; exit 1; }
            img="$(sed -E 's/[.]/\\./g' <<<"$kVer")"

            npaths="$(wc -l < "$manifest")"
            echo "stage-2 tree: $npaths store paths (kernel version $kVer)"
            test "$npaths" -gt 50 \
              || { echo "FAIL: suspiciously small stage-2 tree" >&2; exit 1; }

            bad="$(sed -E 's#^/nix/store/[a-z0-9]{32}-##' "$manifest" \
              | grep -E "^(linux-''${img}|initrd-linux-''${img})(-|$)" || true)"
            if [ -n "$bad" ]; then
              echo "FAIL: kernel/initrd store paths inside the stage-2 tree:" >&2
              printf '%s\n' "$bad" >&2
              exit 1
            fi

            # cross-check the diet toplevel (the init=<…>/prepare-root target)
            # is part of the walk.
            grep -qE '/nix/store/[a-z0-9]{32}-nixos-system-' "$manifest" \
              || { echo "FAIL: diet toplevel missing from the manifest" >&2; exit 1; }

            echo "fegies-ci stage-2 tree is kernel/initrd-store-free: OK"
            touch $out
          '';

        # On-demand pool wiring: NO per-repo × slot want-links (VMs are
        # started by the dispatcher, not at boot); the template exists with
        # ExecStart = <fegies-ci-run> %i, Restart is NOT always, MemoryMax
        # derives from pool.memory, the template loads only org-scoped
        # credentials, the dispatcher unit + slice + polkit rule exist, and
        # no prune/reset units linger.
        pool-autostart-wiring =
          let
            poolUnits = lib.filter (u: lib.hasPrefix "fegies-ci-pool@" u) (lib.attrNames testHost.config.systemd.units);
            instanceUnits = lib.filter (u: u != "fegies-ci-pool@.service") poolUnits;
            template = testHost.config.systemd.services."fegies-ci-pool@";
            dispatch = testHost.config.systemd.services.fegies-ci-pool-dispatch;
            names = lib.attrNames testHost.config.systemd.units;
            # prune/reset absence covers every systemd attr namespace: units,
            # service/timer/slice attr names (incl. timers that never surface
            # in systemd.units when not generated as unit files).
            pruneResetNames =
              (lib.filter (n: lib.hasPrefix "fegies-ci-prune" n || lib.hasPrefix "fegies-ci-pool-reset" n) names)
              ++ (lib.filter (n: lib.hasPrefix "fegies-ci-prune" n || lib.hasPrefix "fegies-ci-pool-reset" n) (
                lib.attrNames testHost.config.systemd.services
                ++ lib.attrNames testHost.config.systemd.timers
                ++ lib.attrNames testHost.config.systemd.slices
                ++ lib.attrNames testHost.config.systemd.units
              ));
            hasPrune = lib.any (u: lib.hasPrefix "fegies-ci-prune" u) pruneResetNames;
            hasReset = lib.any (u: lib.hasPrefix "fegies-ci-pool-reset" u) pruneResetNames;
            hasDispatch = lib.elem "fegies-ci-pool-dispatch.service" names;
            sliceExists = testHost.config.systemd.slices ? fegies-ci-vms;
            dispatcherWanted = dispatch.wantedBy;
            dispatcherExec = dispatch.serviceConfig.ExecStart;
            templateExec = template.serviceConfig.ExecStart;
            templateRestart = template.serviceConfig.Restart or null;
            templateHasRestart = template.serviceConfig ? Restart;
            templateRuntimeMaxSec = toString (template.serviceConfig.RuntimeMaxSec or null);
            expectedRuntimeMaxSec = testHost.config.fegies.ci.pool.runtimeMaxSec;
            templateMemoryMax = template.serviceConfig.MemoryMax;
            templateSlice = template.serviceConfig.Slice or "";
            templateCredentials = template.serviceConfig.LoadCredential or [ ];
            dispatcherCredentials = dispatch.serviceConfig.LoadCredential or [ ];
            dispatcherHardening = {
              inherit (dispatch.serviceConfig)
                User
                MemoryMax
                NoNewPrivileges
                ProtectSystem
                PrivateTmp
                ProtectHome
                CapabilityBoundingSet
                UMask
                ;
              group = dispatch.serviceConfig.Group;
            };
            polkit = testHost.config.security.polkit.extraConfig;
            dispatchArgv = lib.splitString " " (toString dispatcherExec);
            cfgIdx = lib.lists.findFirstIndex (x: x == "--config") null dispatchArgv;
            dispatchConfigFile =
              if cfgIdx == null then "" else builtins.readFile (builtins.elemAt dispatchArgv (cfgIdx + 1));
            boolStr = b: if b then "true" else "false";
          in
          pkgs.runCommand "fegies-ci-pool-autostart-check" {
            nativeBuildInputs = with pkgs; [ gnugrep coreutils jq ];
            instanceUnitsStr = lib.concatStringsSep " " instanceUnits;
            hasPrune = boolStr hasPrune;
            hasReset = boolStr hasReset;
            hasDispatch = boolStr hasDispatch;
            sliceExists = boolStr sliceExists;
            dispatcherWanted = lib.concatStringsSep " " dispatcherWanted;
            dispatcherExec = toString dispatcherExec;
            templateExec = toString templateExec;
            templateHasRestart = boolStr templateHasRestart;
            templateRestart = toString (if templateRestart == null then "<unset>" else templateRestart);
            templateRuntimeMaxSec = templateRuntimeMaxSec;
            expectedRuntimeMaxSec = expectedRuntimeMaxSec;
            templateMemoryMax = toString templateMemoryMax;
            templateMemoryHigh = toString (template.serviceConfig.MemoryHigh or "");
            templateSlice = templateSlice;
            templateCreds = lib.concatStringsSep " " templateCredentials;
            dispatcherCreds = lib.concatStringsSep " " dispatcherCredentials;
            dispatcherHardening = builtins.toJSON dispatcherHardening;
            inherit polkit;
            dispatchConfigJson = dispatchConfigFile;
          } ''
            set -euo pipefail

            # 1. no per-instance units (no autostart want links); only the template
            echo "pool instance units: ''${instanceUnitsStr:-<none>}"
            test -z "$instanceUnitsStr" || { echo "FAIL: per-instance pool units must not exist: $instanceUnitsStr" >&2; exit 1; }

            # 2. no prune/reset machinery
            [ "$hasPrune" = "false" ] || { echo "FAIL: fegies-ci-prune units still present" >&2; exit 1; }
            [ "$hasReset" = "false" ] || { echo "FAIL: fegies-ci-pool-reset units still present" >&2; exit 1; }

            # 3. template unit: ExecStart = fegies-ci-run %i, NO Restart key
            #    at all (dispatcher owns retry policy), RuntimeMaxSec from
            #    pool.runtimeMaxSec (default 2h30m), MemoryMax from pool.memory
            #    (2048+512 = 2560M), vm slice, org-scoped LoadCredentials only
            #    (runner-token + cache-secret, no per-repo runner-token-<repo>).
            case "$templateExec" in
              *fegies-ci-run*%i*) ;;
              *) echo "FAIL: template ExecStart does not run fegies-ci-run %i (got '$templateExec')" >&2; exit 1 ;;
            esac
            [ "$templateHasRestart" = "false" ] \
              || { echo "FAIL: template serviceConfig must not have a Restart key (got Restart='$templateRestart')" >&2; exit 1; }
            [ "$templateRestart" = "<unset>" ] \
              || { echo "FAIL: template Restart must be unset (got '$templateRestart')" >&2; exit 1; }
            [ "$templateRuntimeMaxSec" = "$expectedRuntimeMaxSec" ] \
              || { echo "FAIL: template RuntimeMaxSec='$templateRuntimeMaxSec' (want '$expectedRuntimeMaxSec' from pool.runtimeMaxSec)" >&2; exit 1; }
            case "$templateMemoryMax" in
              2560M|2560M*) ;;
              *) echo "FAIL: template MemoryMax='$templateMemoryMax' (want 2560M from memory 2048+512)" >&2; exit 1 ;;
            esac
            echo "template MemoryHigh=$templateMemoryHigh (memory+256)"
            [ "$templateSlice" = "fegies-ci-vms.slice" ] || { echo "FAIL: template Slice='$templateSlice'" >&2; exit 1; }
            printf '%s\n' "$templateCreds" > creds.txt
            grep -q 'runner-token:' creds.txt || { echo "FAIL: template lacks runner-token credential" >&2; exit 1; }
            grep -q 'cache-secret:' creds.txt || { echo "FAIL: template lacks cache-secret credential" >&2; exit 1; }
            if grep -q 'runner-token-' creds.txt; then
              echo "FAIL: per-repo runner-token-<repo> credentials must be gone" >&2; exit 1
            fi

            # 4. slice
            [ "$sliceExists" = "true" ] || { echo "FAIL: fegies-ci-vms.slice missing" >&2; exit 1; }

            # 5. dispatcher unit: exists, wantedBy multi-user, ExecStart <dispatch> --config <path>,
            #    token credential, hardening.
            [ "$hasDispatch" = "true" ] || { echo "FAIL: fegies-ci-pool-dispatch.service missing" >&2; exit 1; }
            case "$dispatcherWanted" in *"multi-user.target"*) ;; *) echo "FAIL: dispatcher not wantedBy multi-user.target ($dispatcherWanted)" >&2; exit 1;; esac
            case "$dispatcherExec" in
              *fegies-ci-dispatch*--config*) ;;
              *) echo "FAIL: dispatcher ExecStart does not run fegies-ci-dispatch --config (got '$dispatcherExec')" >&2; exit 1 ;;
            esac
            printf '%s\n' "$dispatcherCreds" | grep -q 'fegies-ci-dispatch-token:' \
              || { echo "FAIL: dispatcher lacks dispatch-token credential" >&2; exit 1; }
            echo "$dispatcherHardening" > hardening.json
            jq -e '.User == "fegies-ci-pool" and .group == "fegies-ci-pool" and .MemoryMax == "64M" and .NoNewPrivileges == true and .ProtectSystem == "strict" and .PrivateTmp == true and .ProtectHome == true and .CapabilityBoundingSet == ""' hardening.json >/dev/null \
              || { echo "FAIL: dispatcher hardening: $dispatcherHardening" >&2; exit 1; }

            # 6. polkit rule present: grant manage-units for fegies-ci-pool@*.service only
            printf '%s\n' "$polkit" > polkit.js
            grep -qF 'polkit.addRule' polkit.js
            grep -qF 'action.id' polkit.js
            grep -qF 'org.freedesktop.systemd1.manage-units' polkit.js
            grep -qF 'subject.user' polkit.js
            grep -qF 'fegies-ci-pool' polkit.js
            grep -qF 'fegies-ci-pool@' polkit.js
            grep -qF '"start"' polkit.js
            grep -qF '"stop"' polkit.js

            # 7. rendered dispatch config parses and carries repos + jobTemplate
            printf '%s\n' "$dispatchConfigJson" > dispatch.json
            jq -e '.repos | length == 2' dispatch.json >/dev/null \
              || { echo "FAIL: dispatch config repos list wrong" >&2; exit 1; }
            jq -e '.jobTemplate.credentials.runnerToken == "runner-token" and .jobTemplate.credentials.cacheSecret == "cache-secret"' dispatch.json >/dev/null \
              || { echo "FAIL: dispatch config jobTemplate.credentials wrong" >&2; exit 1; }
            jq -e '.jobTemplate.attic.serverUrl == "http://10.0.2.2:4130" and (.jobTemplate.attic.adm | endswith("atticd-atticadm")) and (.jobTemplate.attic.keyFile | length > 0)' dispatch.json >/dev/null \
              || { echo "FAIL: dispatch config jobTemplate.attic wrong" >&2; exit 1; }
            jq -c '{org,labels,repos:.repos}' dispatch.json

            echo "fegies-ci pool on-demand wiring: OK"
            touch $out
          '';

        # ── Workstream A: host-side nix pull-through mirror (modules/nix-mirror.nix) ──
        #
        # Both checks evaluate the module standalone with a LOOPBACK STUB
        # `upstream`: the build sandbox cannot resolve cache.nixos.org for
        # the module's static proxy_pass, but "127.0.0.1" needs no DNS and
        # the rendered file is otherwise byte-identical to production (the
        # host literals below are identical across checks, so writeText
        # determinism shares one store path).
        #
        # nix-mirror-nginx-t: offline `nginx -t` parse of the config (default
        #   variant + the optional flake-registry vhost). The module keeps
        #   pid/cache paths relative to nginx's `-p` prefix, so the bare
        #   build dir with a `cache/` subdir is enough — no /var/lib needed.
        # nix-mirror-runtime: behavioral check run by tests/test_nix_mirror.py
        #   (stub origin + real nginx on loopback; passthrough, TTLs,
        #   negative caching, lock collapse). The materialized $out below
        #   lets the same unittest run from `nix develop` via
        #   `nix build --offline .#checks.x86_64-linux.nix-mirror-runtime`.

        nix-mirror-nginx-t =
          let
            mirrorHost = mirrorFlakeRegistry:
              lib.nixosSystem {
                system = "x86_64-linux";
                modules = [
                  ./modules
                  {
                    fegies.ci.nixMirror = {
                      enable = true;
                      # loopback stub for the static proxy_pass (see above)
                      upstream = "http://127.0.0.1:44921";
                      # non-default on purpose: proves the option flows
                      # into proxy_cache_path max_size
                      maxCacheSize = "77M";
                      # the registry vhost's own static proxy_pass also
                      # needs a sandbox-resolvable name
                      flakeRegistryUpstream = "http://127.0.0.1:44922";
                      inherit mirrorFlakeRegistry;
                    };
                  }
                ];
              };
            plain = (mirrorHost false).config.fegies.ci.nixMirror;
            withRegistry = (mirrorHost true).config.fegies.ci.nixMirror;
          in
          pkgs.runCommand "fegies-ci-nix-mirror-nginx-t" {
            plainConfig = plain.configFile;
            registryConfig = withRegistry.configFile;
          } ''
            mkdir -p cache
            ${pkgs.nginx}/bin/nginx -t -p "$PWD" -c "$plainConfig"
            ${pkgs.nginx}/bin/nginx -t -p "$PWD" -c "$registryConfig"
            grep -q "max_size=77M" "$plainConfig"
            grep -q "max_size=77M" "$registryConfig"
            grep -q "listen 127.0.0.1:4130;" "$registryConfig"
            grep -q "location = /flake-registry.json" "$registryConfig"
            # abuse hardening: GET/HEAD-only proxying + conditional error
            # logging (2xx/3xx silent, 4xx/5xx journal-logged)
            grep -q "limit_except GET HEAD {" "$plainConfig"
            grep -q "limit_except GET HEAD {" "$registryConfig"
            grep -q "map \$status \$fegies_log_error" "$plainConfig"
            grep -q 'access_log stderr fegies_error if=\$fegies_log_error;' "$plainConfig"
            touch $out
          '';

        nix-mirror-runtime =
          let
            mirrorHost = lib.nixosSystem {
              system = "x86_64-linux";
              modules = [
                ./modules
                {
                  fegies.ci.nixMirror = {
                    enable = true;
                    # loopback stub bound by the python test fixture
                    upstream = "http://127.0.0.1:44921";
                    maxCacheSize = "77M";
                  };
                }
              ];
            };
            mirrorCfg = mirrorHost.config.fegies.ci.nixMirror;
          in
          pkgs.runCommand "fegies-ci-nix-mirror-runtime-check" {
            FEGIES_NGINX_BIN = "${pkgs.nginx}/bin/nginx";
            FEGIES_NIX_MIRROR_CONFIG = mirrorCfg.configFile;
            FEGIES_NIX_MIRROR_PORT = toString mirrorCfg.port;
            FEGIES_NIX_MIRROR_STUB_PORT = "44921";
            FEGIES_NIX_MIRROR_URL = mirrorCfg.mirrorUrl;
          } ''
            cp -r ${./tests} tests
            chmod -R u+w tests
            ${pkgs.python3}/bin/python3 -m unittest discover -s tests \
              -p 'test_nix_mirror.py' -v
            # Materialize for the standalone unittest fallback
            # (tests/test_nix_mirror.py under `nix develop`).
            mkdir -p $out/bin
            cp "$FEGIES_NIX_MIRROR_CONFIG" $out/nginx.conf
            printf '%s\n' "$FEGIES_NIX_MIRROR_PORT" > $out/mirror-port
            printf '%s\n' "$FEGIES_NIX_MIRROR_STUB_PORT" > $out/stub-port
            printf '%s\n' "$FEGIES_NIX_MIRROR_URL" > $out/mirror-url
            ln -s "$FEGIES_NGINX_BIN" $out/bin/nginx
          '';

        # ── fegies.ci.nestedKvm (host capability option) ────────────────────
        #
        # With nestedKvm.enable = true (set on testHost above) and the pool
        # enabled:
        #   1. BOTH vendor option lines land in boot.extraModprobeConfig
        #      (vendor-agnostic: the kvm-intel line is inert on the AMD dev
        #      box, kvm_amd on Intel hosts);
        #   2. the boot-blocking oneshot fegies-ci-nested-kvm-check exists
        #      (Type=oneshot, RemainAfterExit, wantedBy+before
        #      multi-user.target);
        #   3. the pool template requires + orders after the check unit;
        #   4. with nestedKvm OFF (probe host), the pool template stays
        #      free of the dependency (the option stands alone as a host
        #      guarantee when pool.enable = false).
        nested-kvm-host-wiring =
          let
            offProbe = lib.nixosSystem {
              inherit system;
              modules = [
                self.nixosModules.default
                {
                  fegies.ci.pool = {
                    enable = true;
                    forgejo.runnerTokenFile = pkgs.writeText "off-probe-token" "dummy";
                    dispatchTokenFile = pkgs.writeText "off-probe-dispatch-token" "dummy";
                    cacheSecretFile = pkgs.writeText "off-probe-secret" "dummy";
                    repos = [
                      {
                        name = "offProbeRepo";
                        slots = 1;
                      }
                    ];
                  };
                  # fegies.ci.nestedKvm deliberately unset (default false).
                }
              ];
            };
          in
          pkgs.runCommand "fegies-ci-nested-kvm-host-wiring-check" {
            modprobeRoot = testHost.config.boot.extraModprobeConfig;
            checkExecStart = toString testHost.config.systemd.services.fegies-ci-nested-kvm-check.serviceConfig.ExecStart;
            checkWantedBy = toString testHost.config.systemd.services.fegies-ci-nested-kvm-check.wantedBy;
            checkBefore = toString testHost.config.systemd.services.fegies-ci-nested-kvm-check.before;
            checkType = toString testHost.config.systemd.services.fegies-ci-nested-kvm-check.serviceConfig.Type;
            checkRemainAfterExit = toString testHost.config.systemd.services.fegies-ci-nested-kvm-check.serviceConfig.RemainAfterExit;
            templateAfter = toString testHost.config.systemd.services."fegies-ci-pool@".after;
            templateRequires = toString testHost.config.systemd.services."fegies-ci-pool@".requires;
            templateAfterOff = toString offProbe.config.systemd.services."fegies-ci-pool@".after;
            templateRequiresOff = toString offProbe.config.systemd.services."fegies-ci-pool@".requires;
            nativeBuildInputs = with pkgs; [ gnugrep coreutils ];
          } ''
            set -euo pipefail

            # 1. vendor-agnostic modprobe options, both lines present verbatim
            printf '%s\n' "$modprobeRoot" > modprobeRoot.txt
            grep -qF 'options kvm-intel nested=1' modprobeRoot.txt
            grep -qF 'options kvm_amd nested=1' modprobeRoot.txt

            # 2. check unit shape: boot-blocking oneshot, precise dependencies
            [ "$checkType" = "oneshot" ] || { echo "FAIL: check unit Type=$checkType" >&2; exit 1; }
            [ "$checkRemainAfterExit" = "1" ] || { echo "FAIL: check unit RemainAfterExit=$checkRemainAfterExit" >&2; exit 1; }
            case "$checkWantedBy" in *"multi-user.target"*) ;; *) echo "FAIL: wantedBy=$checkWantedBy" >&2; exit 1;; esac
            case "$checkBefore" in *"multi-user.target"*) ;; *) echo "FAIL: before=$checkBefore" >&2; exit 1;; esac
            case "$checkExecStart" in
              *fegies-ci-nested-kvm-check.sh) ;;  # store path basename
              *) echo "FAIL: check unit does not exec the lib script (ExecStart=$checkExecStart)" >&2; exit 1;;
            esac

            # 3. pool template depends on the check (after AND requires)
            case "$templateAfter" in
              *"fegies-ci-nested-kvm-check.service"*) ;;
              *) echo "FAIL: pool template after=$templateAfter misses the check unit" >&2; exit 1;;
            esac
            case "$templateRequires" in
              *"fegies-ci-nested-kvm-check.service"*) ;;
              *) echo "FAIL: pool template requires=$templateRequires misses the check unit" >&2; exit 1;;
            esac

            # 4. the dependency is conditional (nestedKvm off ⇒ untouched)
            combined_off="$templateAfterOff|$templateRequiresOff"
            case "$combined_off" in
              *"fegies-ci-nested-kvm-check"*) echo "FAIL: check unit referenced with nestedKvm disabled (after=$templateAfterOff requires=$templateRequiresOff)" >&2; exit 1;;
            esac

            echo "fegies-ci nested-kvm host wiring: OK (modprobe lines + check oneshot + pool requires/after; off-probe clean)"
            touch $out
          '';

        # ── fegies.ci.runnerVm.nestedKvmHostPassthrough (guest side) ────────
        #
        # The appliance's kvm-* modules load in the INITRD; in this pin the
        # initrd-copied /etc/modprobe.d/nixos.conf (system/boot/systemd/
        # initrd.nix: ".source = environment.etc."modprobe.d/nixos.conf".
        # source") is the authoritative modprobe option channel — asserted
        # here twice:
        #   a) at eval level: boot.extraModprobeConfig carries BOTH option
        #      lines by default (option default = true);
        #   b) empirically: the BUILT initrd's /etc/modprobe.d/nixos.conf
        #      (unpacked from the ci-vm linkFarm's initrd artifact) carries
        #      them too — this pins the initrd-time mechanism, not just the
        #      option evaluation.
        # Plus the guest journal marker (ExecStartPre): present EXACTLY
        # once in the runner unit and never in its ExecStart.
        ci-vm-nested-kvm-guest =
          let
            probe = lib.nixosSystem {
              inherit system;
              modules = [
                ./modules
                { fegies.ci.runnerVm.enable = true; } # nestedKvmHostPassthrough default
              ];
            };
            boolStr = b: if b then "true" else "false";
          in
          pkgs.runCommand "fegies-ci-vm-nested-kvm-guest-check" {
            nativeBuildInputs = with pkgs; [ coreutils gnugrep zstd cpio jq ];
            inherit (bootArtifacts) initrd;
            # The file the initrd's /etc/modprobe.d/nixos.conf SYMLINK points
            # at must be an explicit input: the nix sandbox mounts only the
            # check's closure, so the symlink inside the extracted initrd
            # cpio would otherwise dangle (its target is an input of the
            # initrd drv, not of THIS check).
            modprobeConf = probe.config.environment.etc."modprobe.d/nixos.conf".source;
            modprobeRoot = probe.config.boot.extraModprobeConfig;
            passthroughDefault = toString probe.config.fegies.ci.runnerVm.nestedKvmHostPassthrough;
            execStartPre =
              lib.concatStringsSep "\n"
                (map toString probe.config.systemd.services.fegies-ci-runner.serviceConfig.ExecStartPre);
            # ExecStart / ExecStartPre at MODULE level are script PATHS — the
            # marker TEXT lives inside the nested-kvm-status writeShellScript
            # file, so both files are inputs for content greps below.
            markerScript =
              builtins.elemAt probe.config.systemd.services.fegies-ci-runner.serviceConfig.ExecStartPre 0;
            runnerExecStart = probe.config.systemd.services.fegies-ci-runner.serviceConfig.ExecStart;
            # The runner ExecStart is a writeShellScript store path; its
            # TEXT (the one-job invocation) lives in that script file.
            # runCommand attr: strings become env vars; the script path is a
            # store path, so the runner ExecStart script is passed by path and
            # read inside the builder.
            # (string env vars are not coerced from store paths — both
            # derivations convert to string explicitly)
            runnerScript = toString (
              probe.config.systemd.services.fegies-ci-runner.serviceConfig.ExecStart
            );
            # Ephemeral-disk speedups: host-side no-journal ext4 mkfs (the
            # launcher) + mount options; no initrd disks-init unit anymore.
            hasDisksInit = boolStr (probe.config.boot.initrd.systemd.services ? fegies-disks-init);
            initrdDid = lib.concatStringsSep " " (lib.attrNames probe.config.boot.initrd.systemd.services);
            # attrset of fs -> bool (attrNamesToTrue type); list enabled ones.
            initrdSupportedFs = lib.concatStringsSep " " (
              lib.attrNames (lib.filterAttrs (_: v: v) probe.config.boot.initrd.supportedFilesystems)
            );
            initrdExt4Supported = boolStr (probe.config.boot.initrd.supportedFilesystems.ext4 or false);
            # extraBin still carries the NixOS default (fsck) entries; assert
            # only that blkid/mkfs are NOT added by our module.
            initrdExtraBin = lib.concatStringsSep " " (lib.attrNames probe.config.boot.initrd.systemd.extraBin);
            initrdShell = boolStr probe.config.boot.initrd.systemd.shell.enable;
            poolDispatchConfig =
              let
                exec = toString testHost.config.systemd.services.fegies-ci-pool-dispatch.serviceConfig.ExecStart;
                argv = lib.splitString " " exec;
                idx = lib.lists.findFirstIndex (x: x == "--config") null argv;
              in
              if idx == null then "" else builtins.readFile (builtins.elemAt argv (idx + 1));
            upperMountOpts =
              (lib.findFirst
                (m: m.where == "/nix-rt")
                { options = ""; }
                probe.config.boot.initrd.systemd.mounts
              ).options;
            upperMountWants = lib.concatStringsSep " " (
              (lib.findFirst
                (m: m.where == "/nix-rt")
                { }
                probe.config.boot.initrd.systemd.mounts
              ).wants or [ ]
            );
            tmpFsOpts = lib.concatStringsSep "," probe.config.fileSystems."/tmp".options;
            wsFsOpts = lib.concatStringsSep "," probe.config.fileSystems."/workspace".options;
            # Static networking (no DHCP): the guest config.
            guestUseDHCP = boolStr probe.config.networking.useDHCP;
            guestDhcpcdEnable =
              if probe.config.systemd.services ? dhcpcd then boolStr probe.config.systemd.services.dhcpcd.enable else "<absent>";
            guestResolvconfEnable = boolStr probe.config.networking.resolvconf.enable;
            guestResolvConf = probe.config.environment.etc."resolv.conf".text or "";
            netSetupExec =
              toString probe.config.systemd.services.fegies-net-setup.serviceConfig.ExecStart;
            runnerAfter = lib.concatStringsSep " " probe.config.systemd.services.fegies-ci-runner.after;
            # Failing-unit trims.
            firewallEnable = boolStr probe.config.networking.firewall.enable;
            remountFsEnable =
              if probe.config.systemd.services ? systemd-remount-fs then boolStr probe.config.systemd.services.systemd-remount-fs.enable else "<absent>";
            suppressedUnits = lib.concatStringsSep " " probe.config.systemd.suppressedSystemUnits;
          } ''
            set -euo pipefail

            # (a) eval level ------------------------------------------------
            [ "$passthroughDefault" = "1" ] \
              || { echo "FAIL: nestedKvmHostPassthrough default is '$passthroughDefault'" >&2; exit 1; }
            printf '%s\n' "$modprobeRoot" > modprobeRoot.txt
            grep -qF 'options kvm-intel nested=1' modprobeRoot.txt
            grep -qF 'options kvm_amd nested=1' modprobeRoot.txt

            # (b) built initrd ----------------------------------------------
            rm -rf rd && mkdir rd
            zstd -dc "$initrd" > initrd.cpio
            (cd rd && cpio -i -m -u < ../initrd.cpio) > /dev/null 2>&1 || true
            link="$(readlink rd/etc/modprobe.d/nixos.conf 2>/dev/null || true)"
            [ -n "$link" ] \
              || { echo "FAIL: rd/etc/modprobe.d/nixos.conf missing in the built initrd (modprobe.d copy absent)" >&2; exit 1; }
            case "$link" in
              "$modprobeConf") ;;  # the pin's copy mechanism: initrd ships the real-root file
              *) echo "FAIL: initrd /etc/modprobe.d/nixos.conf -> '$link', expected $modprobeConf" >&2; exit 1;;
            esac
            grep -qF 'options kvm-intel nested=1' "$modprobeConf"
            grep -qF 'options kvm_amd nested=1' "$modprobeConf"

            # (c) the journal marker: exactly once per boot — its text lives
            # in the nested-kvm-status ExecStartPre SCRIPT (first entry),
            # never in the runner's main ExecStart script; the unit carries
            # exactly two ExecStartPre entries (marker, wait-net).
            n_pre_paths="$(printf '%s\n' "$execStartPre" | grep -cF 'fegies-ci-nested-kvm-status' || true)"
            [ "''${n_pre_paths:-0}" -eq 1 ] \
              || { echo "FAIL: expected exactly one nested-kvm-status ExecStartPre path (count=$n_pre_paths): $execStartPre" >&2; exit 1; }
            n_entries="$(printf '%s\n' "$execStartPre" | grep -c . || true)"
            [ "''${n_entries:-0}" -eq 2 ] \
              || { echo "FAIL: runner unit must have exactly 2 ExecStartPre (marker + wait-net), got $n_entries: $execStartPre" >&2; exit 1; }
            grep -qF 'fegies-ci: nested-kvm status: dev-kvm=' "$markerScript" \
              || { echo "FAIL: marker text missing from the status script $markerScript" >&2; exit 1; }
            n_start="$(grep -cF 'fegies-ci: nested-kvm status: dev-kvm=' "$runnerScript" || true)"
            [ "''${n_start:-0}" = 0 ] \
              || { echo "FAIL: marker must not appear in the runner ExecStart script (count=$n_start)" >&2; exit 1; }

            # (d) guest handle-aware one-job invocation: the runner ExecStart
            # script reads the optional seed `handle` and passes it as
            # `one-job --handle "$HANDLE"`, falling back to the legacy
            # `one-job --wait --config` form only when the handle is empty.
            cp "$runnerScript" runner-script.txt
            grep -qF '.handle // empty' runner-script.txt \
              || { echo "FAIL: runner script does not read the optional seed handle" >&2; exit 1; }
            grep -qF 'one-job --handle "$HANDLE" --wait --config' runner-script.txt \
              || { echo "FAIL: runner script lacks handle-aware one-job invocation" >&2; exit 1; }
            grep -qF 'one-job --wait --config' runner-script.txt \
              || { echo "FAIL: runner script lacks legacy one-job --wait fallback" >&2; exit 1; }
            grep -qF -- '--handle "$HANDLE"' runner-script.txt \
              || { echo "FAIL: runner script does not pass --handle \"\$HANDLE\"" >&2; exit 1; }

            # (e) ephemeral-disk speedups, moved to the HOST: the initrd no
            # longer formats disks — no fegies-disks-init unit, no initrd
            # blkid/e2fsprogs (ext4 dropped from initrd.supportedFilesystems,
            # no disk-tool extraBin; the initrd shell stays enabled because
            # the pin's initrd-find-nixos-closure is a bash script) — and the
            # launcher formats the
            # three disks with no-journal/0%-reserved/nodiscard/lazy-itable
            # mkfs.ext4 (asserted by cargo tests `mkfs_args_for_ephemeral_ext4`
            # + `format_disk_runs_fake_mkfs_with_args`; the pool jobTemplate
            # carries the absolute e2fsprogs mkfs.ext4 path here).
            [ "$hasDisksInit" = "false" ] \
              || { echo "FAIL: initrd fegies-disks-init unit must be gone (host-side mkfs)" >&2; exit 1; }
            printf '%s\n' "$initrdDid" > initrd-services.txt
            grep -q 'fegies-disks-init' initrd-services.txt \
              && { echo "FAIL: initrd services still reference fegies-disks-init: $initrdDid" >&2; exit 1; }
            case " $initrdExtraBin " in
              *" blkid "*|*" mkfs.ext4 "*|*" fsck.ext4 "*)
                echo "FAIL: initrd extraBin must not carry disk tools (got '$initrdExtraBin')" >&2; exit 1;;
            esac
            [ "$initrdExt4Supported" = "false" ] \
              || { echo "FAIL: ext4 must be disabled in boot.initrd.supportedFilesystems (pulls e2fsprogs into the initrd)" >&2; exit 1; }
            case " $initrdSupportedFs " in
              *" squashfs "*) ;; *) echo "FAIL: squashfs missing from initrd supportedFilesystems ($initrdSupportedFs)" >&2; exit 1;;
            esac
            case " $initrdSupportedFs " in
              *" overlay "*) ;; *) echo "FAIL: overlay missing from initrd supportedFilesystems ($initrdSupportedFs)" >&2; exit 1;;
            esac
            [ "$initrdShell" = "true" ] \
              || { echo "FAIL: initrd shell must stay enabled (this pin's initrd-find-nixos-closure is a bash script)" >&2; exit 1; }
            [ -z "$upperMountWants" ] \
              || { echo "FAIL: upper initrd mount still waits on a unit ($upperMountWants)" >&2; exit 1; }

            printf '%s\n' "$poolDispatchConfig" > pool-dispatch.json
            mkfs_tpl="$(jq -r '.jobTemplate.mkfs // ""' pool-dispatch.json)"
            case "$mkfs_tpl" in
              */bin/mkfs.ext4) ;;
              *) echo "FAIL: pool jobTemplate.mkfs must be an absolute e2fsprogs mkfs.ext4 path (got '$mkfs_tpl')" >&2; exit 1;;
            esac
            case "$mkfs_tpl" in
              *-e2fsprogs-*/bin/mkfs.ext4) ;;
              *) echo "FAIL: pool jobTemplate.mkfs does not resolve into an e2fsprogs store path (got '$mkfs_tpl')" >&2; exit 1;;
            esac
            qemu_tpl="$(jq -r '.jobTemplate.qemu // ""' pool-dispatch.json)"
            case "$qemu_tpl" in
              */bin/qemu-system-x86_64) ;;
              *) echo "FAIL: pool jobTemplate.qemu must be an absolute qemu path (got '$qemu_tpl')" >&2; exit 1;;
            esac

            [ "$upperMountOpts" = "noatime,errors=continue" ] \
              || { echo "FAIL: ext4 upper mount options must be noatime,errors=continue (got '$upperMountOpts')" >&2; exit 1; }
            case ",$tmpFsOpts," in *,noatime,*) ;; *) echo "FAIL: /tmp lacks noatime" >&2; exit 1;; esac
            case ",$tmpFsOpts," in *,errors=continue,*) ;; *) echo "FAIL: /tmp lacks errors=continue" >&2; exit 1;; esac
            case ",$wsFsOpts," in *,noatime,*) ;; *) echo "FAIL: /workspace lacks noatime" >&2; exit 1;; esac
            case ",$wsFsOpts," in *,errors=continue,*) ;; *) echo "FAIL: /workspace lacks errors=continue" >&2; exit 1;; esac

            # (f) static guest networking (no DHCP): dhcpcd gone, static
            # address/route assigned by fegies-net-setup before the runner,
            # /etc/resolv.conf points at slirp DNS, runner waits on setup.
            [ "$guestUseDHCP" = "false" ] \
              || { echo "FAIL: networking.useDHCP must be false (static slirp networking)" >&2; exit 1; }
            [ "$guestDhcpcdEnable" = "false" ] || [ "$guestDhcpcdEnable" = "<absent>" ] \
              || { echo "FAIL: dhcpcd service must be absent/disabled (got enable=$guestDhcpcdEnable)" >&2; exit 1; }
            [ -n "$netSetupExec" ] || { echo "FAIL: fegies-net-setup ExecStart missing" >&2; exit 1; }
            grep -qF 'ip -4 addr replace 10.0.2.15/24 dev' "$netSetupExec" \
              || { echo "FAIL: net setup does not assign static 10.0.2.15/24 ($netSetupExec)" >&2; exit 1; }
            grep -qF 'ip -4 route replace default via 10.0.2.2 dev' "$netSetupExec" \
              || { echo "FAIL: net setup does not set default route via 10.0.2.2 ($netSetupExec)" >&2; exit 1; }
            [ "$guestResolvconfEnable" = "false" ] \
              || { echo "FAIL: networking.resolvconf must be disabled with static /etc/resolv.conf" >&2; exit 1; }
            printf '%s\n' "$guestResolvConf" > resolv.txt
            grep -qF 'nameserver 10.0.2.3' resolv.txt \
              || { echo "FAIL: /etc/resolv.conf must point at slirp DNS 10.0.2.3 (got: $(cat resolv.txt))" >&2; exit 1; }
            case "$runnerAfter" in
              *fegies-net-setup.service*) ;;
              *) echo "FAIL: runner unit must be ordered after fegies-net-setup.service (after=$runnerAfter)" >&2; exit 1;;
            esac

            # (g) stage-2 trims: failing units disabled (firewall needs
            # iptables absent in the closure; systemd-remount-fs cannot
            # reconfigure the overlay rootfs).
            [ "$firewallEnable" = "false" ] \
              || { echo "FAIL: networking.firewall.enable must be false (iptables absent; unit failed twice)" >&2; exit 1; }
            [ "$remountFsEnable" = "false" ] \
              || { echo "FAIL: systemd-remount-fs must be disabled (overlay rootfs cannot be remounted)" >&2; exit 1; }
            case " $suppressedUnits " in
              *" systemd-remount-fs.service "*) ;;
              *) echo "FAIL: systemd.suppressedSystemUnits must suppress systemd-remount-fs.service (got '$suppressedUnits')" >&2; exit 1;;
            esac

            echo "fegies-ci nested-kvm guest passthrough: OK (initrd nixos.conf carries the option lines; marker in ExecStartPre exactly once; handle-aware one-job; host-side mkfs; static net; failing-unit trims)"
            touch $out
          '';

        # Repo-scope plumbing for the on-demand pool: the rendered dispatcher
        # config carries the repos list (repo scoping enforced by the
        # dispatcher from job repo_id + per-job attic token) and the
        # jobTemplate carries org, cacheUrl and attic fields. The old shell
        # scripts (lib/fegies-ci-register.sh / boot.sh / prune.sh) are gone.
        pool-repo-scoping =
          let
            dispatchExec = toString testHost.config.systemd.services.fegies-ci-pool-dispatch.serviceConfig.ExecStart;
            argv = lib.splitString " " dispatchExec;
            cfgIdx = lib.lists.findFirstIndex (x: x == "--config") null argv;
            dispatchConfigFile =
              if cfgIdx == null then "" else builtins.readFile (builtins.elemAt argv (cfgIdx + 1));
          in
          pkgs.runCommand "fegies-ci-pool-repo-scoping-check" {
            nativeBuildInputs = with pkgs; [ gnugrep coreutils jq ];
            inherit dispatchConfigFile;
            # Flake source is the git tree: these tracked files are deleted in
            # the worktree (still in git history, hence absent from the store).
            oldScriptsGone = if (
              !(builtins.pathExists ./lib/fegies-ci-register.sh)
              && !(builtins.pathExists ./lib/fegies-ci-boot.sh)
              && !(builtins.pathExists ./lib/fegies-ci-prune.sh)
              && !(builtins.pathExists ./modules/prune.nix)
            ) then "true" else "false";
          } ''
            set -euo pipefail

            # old shell machinery deleted (replaced by the Rust launcher)
            [ "$oldScriptsGone" = "true" ] \
              || { echo "FAIL: old shell scripts / prune module still exist" >&2; exit 1; }

            # config JSON: org + repos list ({name, slots} per repo)
            printf '%s\n' "$dispatchConfigFile" > cfg.json
            jq -e '.org == "fegies"' cfg.json >/dev/null \
              || { echo "FAIL: config org" >&2; exit 1; }
            jq -e '.repos == [{"name":"project-slack","slots":2},{"name":"projectMercury","slots":1}]' cfg.json >/dev/null \
              || { echo "FAIL: config repos: $(jq -c .repos cfg.json)" >&2; exit 1; }

            # jobTemplate: cacheUrl, attic fields (atticCache enabled in testHost), credentials names
            jq -e '.jobTemplate.cacheUrl == "http://10.0.2.2:4127/"' cfg.json >/dev/null \
              || { echo "FAIL: jobTemplate.cacheUrl missing" >&2; exit 1; }
            jq -e '.jobTemplate.attic.serverUrl == "http://10.0.2.2:4130"' cfg.json >/dev/null \
              || { echo "FAIL: jobTemplate.attic.serverUrl wrong" >&2; exit 1; }
            jq -e '.jobTemplate.attic.adm | endswith("/bin/atticd-atticadm")' cfg.json >/dev/null \
              || { echo "FAIL: jobTemplate.attic.adm wrong" >&2; exit 1; }
            jq -e '.jobTemplate.attic.keyFile | length > 0' cfg.json >/dev/null \
              || { echo "FAIL: jobTemplate.attic.keyFile wrong" >&2; exit 1; }
            jq -e '.jobTemplate.credentials == {"runnerToken":"runner-token","cacheSecret":"cache-secret"}' cfg.json >/dev/null \
              || { echo "FAIL: jobTemplate.credentials wrong" >&2; exit 1; }
            jq -e '.jobTemplate.image.squashfs | endswith("/system.squashfs")' cfg.json >/dev/null \
              || { echo "FAIL: jobTemplate.image.squashfs wrong" >&2; exit 1; }

            echo "fegies-ci pool repo-scoping (dispatcher config + jobTemplate): OK"
            touch $out
          '';

        # Sandbox-safe subset of an attic round-trip (the mission's
        # atticd-roundtrip, minus the one half the build sandbox cannot do):
        # boot atticd with a throwaway config + sqlite + local storage on
        # loopback, mint a scope-limited token via atticd-atticadm, create
        # the per-repo cache, then assert both sides of what the guests use:
        # `attic cache info`'s Public Key line (bootstrap parse target) and
        # the substituter endpoint GET /<cache>/nix-cache-info (public, no
        # token).
        #
        # `attic push --no-closure` CANNOT run against the nix build
        # sandbox: it needs a registered Nix store, but the sandbox mounts
        # /nix/store read-only and has no /nix/var, so libnix falls back to
        # an EMPTY chroot store in which no real store path is "valid"
        # (verified against this pin's attic: everything up to and including
        # `attic cache create` works in-sandbox, only the push half fails).
        # The full round-trip (incl. NAR push + /nar fetch) therefore lives
        # as an OPT-IN unittest — tests/test_scripts.py::AtticdRoundTripTests,
        # gated on FEGIES_TEST_ATTICD_ROUNDTRIP=1 on a host shell with
        # /nix/var (e.g. inside `nix develop`).
        atticd-roundtrip = pkgs.runCommand "fegies-ci-atticd-roundtrip" {
          nativeBuildInputs = with pkgs; [
            cacert
            coreutils
            curl
            gawk
            jq
            openssl
          ];
        } ''
            set -euo pipefail
            atticd="${pkgs.attic-server}/bin/atticd"
            atticadm="${pkgs.attic-server}/bin/atticadm"
            attic="${pkgs.attic-client}/bin/attic"
            # attic's client uses rustls-platform-verifier: without the
            # system trust store (this is the nix sandbox) it refuses to
            # build its HTTP client at all — feed it the bundle explicitly.
            export SSL_CERT_FILE="${pkgs.cacert}/etc/ssl/certs/ca-bundle.crt"
            export NIX_SSL_CERT_FILE="$SSL_CERT_FILE"
            # Keep libnix from falling back to an EMPTY chroot store (the
            # sandbox has no /nix/var) — `attic push` then treats real store
            # paths as invalid. State under $PWD keeps everything in the
            # sandbox and the store dir stays /nix/store (read-only here,
            # which is all `attic push` reads: NAR serialization + hash).
            export NIX_STATE_DIR="$PWD/nix-var/nix/state"
            export NIX_CONF_DIR="$PWD/nix-var/nix/conf"
            mkdir -p "$NIX_STATE_DIR" "$NIX_CONF_DIR"
            export NIX_STORE_DIR="${builtins.storeDir}"

            export HOME="$PWD/home"
            mkdir -p "$HOME" "$PWD/storage" "$PWD/nix-var/nix"

            cat > "$PWD/atticd.toml" <<EOF
            listen = "127.0.0.1:4139"
            allowed-hosts = ["127.0.0.1:4139"]
            [database]
            url = "sqlite://$PWD/attic.db?mode=rwc"
            [storage]
            type = "local"
            path = "$PWD/storage"
            [chunking]
            nar-size-threshold = 65536
            min-size = 16384
            avg-size = 65536
            max-size = 262144
            EOF

            export ATTIC_SERVER_TOKEN_RS256_SECRET_BASE64="$(openssl genrsa -traditional 4096 | base64 -w0)"

            "$atticd" -f "$PWD/atticd.toml" --mode monolithic &
            atticd_pid=$!
            trap 'kill "$atticd_pid" 2>/dev/null || true' EXIT

            code=""
            for _ in $(seq 1 120); do
              code="$(curl -s -o /dev/null -w '%{http_code}' http://127.0.0.1:4139/ || true)"
              if [ -n "$code" ] && [ "$code" != 000 ]; then
                break
              fi
              sleep 0.5
            done
            if [ -z "$code" ] || [ "$code" = 000 ]; then
              echo "atticd failed to come up on 127.0.0.1:4139" >&2
              exit 1
            fi
            echo "atticd listens (root path answered HTTP $code)"

            token="$(
              "$atticadm" -f "$PWD/atticd.toml" make-token \
                --sub fegies-ci-roundtrip --validity 1h \
                --pull demo --push demo --create-cache demo
            )"
            [ -n "$token" ]

            # attic CLI auth is config-file-only; the config carries the token.
            xdg="$PWD/attic-xdg"
            mkdir -p "$xdg/attic"
            chmod 700 "$xdg" "$xdg/attic"
            export XDG_CONFIG_HOME="$xdg"
            cat > "$xdg/attic/config.toml" <<EOF
            default-server = "fleet"
            [servers.fleet]
            endpoint = "http://127.0.0.1:4139/"
            token = "$token"
            EOF

            "$attic" cache create demo --public

            # Idempotent replay: `attic cache info` succeeds for an existing
            # cache (what fegies-ci-attic-bootstrap relies on).
            "$attic" cache info demo >/dev/null 2>&1

            # The bootstrap parse target: Public Key on the info output.
            info="$("$attic" cache info demo 2>&1)"
            printf 'cache info:\n%s\n' "$info"
            public_key="$(printf '%s\n' "$info" | awk '/Public Key:/ { sub(/^.*Public Key:[ \t]*/, ""); print; exit }')"
            [ -n "$public_key" ] && [ "$(printf '%s' "$public_key" | grep -c ':')" = 1 ]

            # The substituter endpoint the guests' nix.conf hits (public
            # cache ⇒ no token, no auth).
            nci="$(curl -sf http://127.0.0.1:4139/demo/nix-cache-info)"
            printf 'nix-cache-info: %s\n' "$nci"
            grep -q 'StoreDir' <<<"$nci"

            echo "fegies-ci atticd wiring (sandbox-safe round-trip subset): OK"
            touch "$out"
          '';
      };
    };
}
