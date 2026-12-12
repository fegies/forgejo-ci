# Builds a bootable qcow2 image for a per-job CI runner VM.
#
# Wraps modules/vm-image.nix in a NixOS configuration and converts it into a
# disk image via upstream's nixos/lib/make-disk-image.nix. The result is a
# derivation whose .qcow2 is the VM root disk; fegies.ci.pool.image expects it.
#
# NOTE: untested scaffold (2026-12-12) — see docs/PLAN.md §6 (smoke test
# first: nested-KVM + boot check) before use.
{
  # The nixpkgs flake to build against. Defaults to this flake's pin
  # (final: nixos-26.11); override to track the consumer's nixpkgs instead.
  nixpkgs,
  lib ? nixpkgs.lib,
  system ? "x86_64-linux",
  extraModules ? [ ],
  # Attribute set merged into fegies.ci.runnerVm (label flavor, timeout, …).
  runnerVm ? { },
}:

let
  vm = nixpkgs.lib.nixosSystem {
    inherit system;
    modules =
      [
        ../modules
        {
          fegies.ci.runnerVm = {
            enable = true;
          } // runnerVm;
        }
      ]
      ++ extraModules;
  };

  diskImage = import "${nixpkgs}/nixos/lib/make-disk-image.nix" {
    inherit lib;
    pkgs = vm.pkgs;
    config = vm.config;
    format = "qcow2";
    # SeaBIOS boots the MBR grub written at image build time; no OVMF needed.
    partitionTableType = "legacy";
  };
in
diskImage
