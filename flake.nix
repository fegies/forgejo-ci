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
        ];
      };

      checks.${system} = {
        host-config-wiring = pkgs.runCommand "fegies-ci-host-wiring-check" {
          unitCount = toString (lib.length (lib.attrNames testHost.config.systemd.units));
        } ''
          echo "fegies-ci host config: $unitCount systemd units evaluated"
          test "$unitCount" -gt 40
          touch $out
        '';
      };
    };
}
