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
      };
    };
}
