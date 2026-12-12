{
  description = "fegies-ci — per-job ephemeral VM runners for Forgejo Actions on gitea.fegies.me";

  inputs.nixpkgs.url = "github:NixOS/nixpkgs/nixos-26.11";

  outputs =
    { self, nixpkgs }:
    let
      system = "x86_64-linux";
      lib = nixpkgs.lib;
      pkgs = nixpkgs.legacyPackages.${system};

      # Build a per-job runner VM image (qcow2). Takes fegies.ci.runnerVm
      # overrides as `runnerVm`, plus extra NixOS modules if needed.
      mkRunnerImage =
        args: (import ./lib/mk-runner-image.nix) ({ nixpkgs = nixpkgs; } // args);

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
            fegies.ci.pool = {
              enable = true;
              slots = 2;
              image = self.packages.${system}.ci-vm;
              forgejo.runnerTokenFile = pkgs.writeText "dummy-token" "dummy";
              cacheSecretFile = pkgs.writeText "dummy-cache-secret" "dummy";
            };
          }
        ];
      };
    in
    {
      nixosModules.default = ./modules;

      lib.mkRunnerImage = mkRunnerImage;

      packages.${system} = {
        # Convenience default image; usually you reference this from
        # fegies.ci.pool.image or build your own with lib.mkRunnerImage.
        ci-vm = mkRunnerImage { };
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

        # systemd never auto-instantiates templates: assert the pool module
        # installed one want-linked unit per configured slot.
        pool-autostart-wiring = pkgs.runCommand "fegies-ci-pool-autostart-check" {
          expectedSlots = toString testHost.config.fegies.ci.pool.slots;
          instanceUnits = toString (lib.length (
            lib.filter
              (u: lib.hasPrefix "fegies-ci-pool@" u && u != "fegies-ci-pool@.service")
              (lib.attrNames testHost.config.systemd.units)
          ));
          allWanted = toString (lib.all
            (i: (
              (testHost.config.systemd.units."fegies-ci-pool@${toString i}.service".wantedBy or [ ]) != [ ]
            ))
            (lib.range 1 testHost.config.fegies.ci.pool.slots));
        } ''
          echo "expected $expectedSlots slot instances, found $instanceUnits, all wantedBy wired: $allWanted"
          test "$allWanted" = 1
          test "$instanceUnits" = "$expectedSlots"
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
      };
    };
}
