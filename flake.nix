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

      # Host configuration with every module enabled, used only to keep the
      # host-side systemd wiring and option plumbing honest in CI: all NixOS
      # module assertions and unit definitions are evaluated without building
      # a system (see checks.host-config-wiring).
      testHost = lib.nixosSystem {
        inherit system;
        modules = [
          ./modules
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
              image = self.packages.${system}.ci-vm;
              forgejo.runnerTokenFile = pkgs.writeText "dummy-token" "dummy";
              cacheSecretFile = pkgs.writeText "dummy-cache-secret" "dummy";
              # WORKSTREAM B: the pool is per-repo — two repos, 2+1 slots.
              repos = [
                {
                  name = "project-slack";
                  slots = 2;
                  runnerTokenFile = pkgs.writeText "slack-token" "slack";
                }
                {
                  name = "projectMercury";
                  slots = 1;
                  runnerTokenFile = pkgs.writeText "mercury-token" "mercury";
                }
              ];
            };
          }
        ];
      };

      # repo.name → slot instance names, the canonical instance inventory
      # (used by both pool-autostart-wiring and pool-repo-scoping).
      poolInstances = lib.concatMap
        (r: lib.map (i: "${r.name}.${toString i}") (lib.range 1 r.slots))
        testHost.config.fegies.ci.pool.repos;
    in
    {
      nixosModules.default = ./modules;

      lib.mkRunnerImage = mkRunnerImage;

      packages.${system} = {
        # Direct-kernel runner image artifacts (linkFarm): system.squashfs,
        # kernel, initrd, kernel-params — consumed by fegies.ci.pool.image
        # and by lib/fegies-ci-boot.sh (see lib/mk-runner-image.nix).
        ci-vm = ciVmFarm;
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
          git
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
            pkgs.nix
            pkgs.git
          ]}:''${PATH:-}"
          # The script copies itself into the store; hand it the checkout it
          # should evaluate when invoked via `nix run .#e2e` from inside the
          # repo, else fall back to its own git-based resolution.
          export FEGIES_E2E_REPO_ROOT="$(git -C "$PWD" rev-parse --show-toplevel 2>/dev/null || true)"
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

        # ── WORKSTREAM C: direct-kernel boot wiring ─────────────────────────
        #
        # 1. the ci-vm linkFarm contains EXACTLY the four artifacts and
        #    nixos.qcow2 is GONE;
        # 2. the kernel cmdline file carries console=ttyS0 (and this pin's
        #    required init=<toplevel>/prepare-root);
        # 3. the pool slot unit plumbers the four artifacts as env;
        # 4. the boot script's qemu argv: -kernel/-initrd/-append present,
        #    the squashfs drive read-only, exactly three discard=unmap
        #    per-job drives, no -drive …nixos.qcow2 and no bootloader
        #    mention anywhere;
        # 5. system.squashfs is a zstd squashfs (unsquashfs -s header probe).
        direct-kernel-wiring = pkgs.runCommand "fegies-ci-direct-kernel-wiring-check" {
          nativeBuildInputs = with pkgs; [ gnugrep coreutils squashfsTools ];
          image = self.packages.${system}.ci-vm;
          bootScript = ./lib/fegies-ci-boot.sh;
          envSquash = testHost.config.systemd.services."fegies-ci-pool@".environment.FEGIES_SQUASHFS or "";
          envKernel = testHost.config.systemd.services."fegies-ci-pool@".environment.FEGIES_KERNEL or "";
          envInitrd = testHost.config.systemd.services."fegies-ci-pool@".environment.FEGIES_INITRD or "";
          envParams = testHost.config.systemd.services."fegies-ci-pool@".environment.FEGIES_KERNEL_PARAMS or "";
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

          # 3. pool wiring: the four env values must resolve INTO the
          #    four artifacts (farm links dereference to the real files —
          #    kernel → <linux>/bzImage, initrd → <initrd>/initrd)
          for f in "$envSquash system.squashfs" "$envKernel bzImage" \
                   "$envInitrd initrd" "$envParams fegies-ci-kernel-params"; do
            path="''${f% *}"
            want="''${f##* }"
            resolved="$(readlink -f "$path")"
            case "$(basename "$resolved")" in
              *"$want") ;;
              *) echo "FAIL: FEGIES_* env '$path' does not resolve to *$want (got '$resolved')" >&2; exit 1 ;;
            esac
          done

          # 4. qemu argv contract in the boot script
          grep -q -- '-kernel' "$bootScript"
          grep -q -- '-initrd' "$bootScript"
          grep -q -- '-append' "$bootScript"
          grep -q 'FEGIES_SQUASHFS,if=none,read-only=on,format=raw' "$bootScript" \
            || { echo "FAIL: the store lower drive must be read-only=on,format=raw" >&2; exit 1; }
          grep -q 'virtio-blk-pci,drive=sqfs-lower,serial=fegies-store' "$bootScript" \
            || { echo "FAIL: the store lower must ride a virtio-blk device with its serial" >&2; exit 1; }
          n="$(grep -c 'discard=unmap' "$bootScript" || true)"
          test "$n" -eq 3 \
            || { echo "FAIL: expected exactly 3 discard=unmap drives, got $n" >&2; exit 1; }
          for pair in "upper FEGIES_NIX_UPPER" "tmp FEGIES_TMP_DISK" "repo FEGIES_REPO_DISK"; do
            d="''${pair% *}"; var="''${pair#* }"
            grep -q "$var,if=none,format=qcow2,discard=unmap" "$bootScript" \
              || { echo "FAIL: per-job $d drive must be qcow2 with discard=unmap" >&2; exit 1; }
          done
          if grep -q "nixos.qcow2" "$bootScript"; then
            echo "FAIL: nixos.qcow2 references linger in boot wiring" >&2
            exit 1
          fi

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

        # systemd never auto-instantiates templates: assert the pool module
        # installed one want-linked unit per configured repo × per-repo slot
        # (WORKSTREAM B instance encoding: fegies-ci-pool@<repo>.<n>).
        pool-autostart-wiring = pkgs.runCommand "fegies-ci-pool-autostart-check" {
          expected = lib.concatStringsSep " " (lib.sort (a: b: a < b) poolInstances);
          actual = lib.concatStringsSep " " (lib.sort (a: b: a < b) (
            lib.map
              (u: lib.removePrefix "fegies-ci-pool@" (lib.removeSuffix ".service" u))
              (lib.filter
                (u: lib.hasPrefix "fegies-ci-pool@" u && u != "fegies-ci-pool@.service")
                (lib.attrNames testHost.config.systemd.units))
          ));
          allWanted = toString (lib.all
            (n: (testHost.config.systemd.units."fegies-ci-pool@${n}.service".wantedBy or [ ]) != [ ])
            poolInstances);
        } ''
          echo "expected $expected instance units, found $actual, all wantedBy wired: $allWanted"
          test "$allWanted" = 1
          test "$actual" = "$expected"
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
                ./modules
                {
                  fegies.ci.pool = {
                    enable = true;
                    image = self.packages.${system}.ci-vm;
                    forgejo.runnerTokenFile = pkgs.writeText "off-probe-token" "dummy";
                    cacheSecretFile = pkgs.writeText "off-probe-secret" "dummy";
                    repos = [
                      {
                        name = "offProbeRepo";
                        slots = 1;
                        runnerTokenFile = pkgs.writeText "off-probe-repo-token" "dummy";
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
          in
          pkgs.runCommand "fegies-ci-vm-nested-kvm-guest-check" {
            nativeBuildInputs = with pkgs; [ coreutils gnugrep zstd cpio ];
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
            n_start="$(grep -cF 'fegies-ci: nested-kvm status: dev-kvm=' "$runnerExecStart" || true)"
            [ "''${n_start:-0}" = 0 ] \
              || { echo "FAIL: marker must not appear in the runner ExecStart script (count=$n_start)" >&2; exit 1; }

            echo "fegies-ci nested-kvm guest passthrough: OK (initrd nixos.conf carries the option lines; marker in ExecStartPre exactly once)"
            touch $out
          '';

        # WORKSTREAM B: repo-scope plumbing — the slot wrapper exports the
        # instance split (repo / numeric slot) plus per-repo credentials, and
        # the register contract straddles BOTH endpoints (org default,
        # repo-scoped when FEGIES_REPO handles it).
        pool-repo-scoping = pkgs.runCommand "fegies-ci-pool-repo-scoping-check" {
          nativeBuildInputs = [ pkgs.gnugrep pkgs.coreutils ];
          execStart = testHost.config.systemd.services."fegies-ci-pool@".serviceConfig.ExecStart;
          registerScript = ./lib/fegies-ci-register.sh;
          atticing = testHost.config.systemd.services."fegies-ci-pool@".environment.FEGIES_ATTIC_ADM or "";
        } ''
          set -euo pipefail
          wrapper="$(printf '%s' "$execStart" | cut -d' ' -f1)"
          echo "slot wrapper: $wrapper"

          # per-instance repo/slot split + per-repo credential + instance-ID
          # ledger column landed in the wrapper
          grep -q 'FEGIES_REPO=' "$wrapper"
          grep -q 'FEGIES_SLOT_INSTANCE=' "$wrapper"
          grep -q 'runner-token-' "$wrapper"

          # register straddles org default + repo-scoped endpoint
          grep -q '/api/v1/repos/' "$registerScript"
          grep -q '/api/v1/orgs/' "$registerScript"

          # attic env wired into the pool units (atticCache enabled above)
          test -n "$atticing"
          echo "pool attic env: $atticing (repo-scoped, guest-side URLs via pool.atticServerUrl)"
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
