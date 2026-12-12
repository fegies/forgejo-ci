# Builds a bootable qcow2 image for a per-job CI runner VM.
#
# Wraps modules/vm-image.nix in a NixOS configuration and converts it into a
# disk image via upstream's nixos/lib/make-disk-image.nix. The result is a
# derivation whose .qcow2 is the VM root disk; fegies.ci.pool.image expects it.
#
# NOTE: the image builds and boots (e2e harness: ~6 s to the runner poll
# after this file gained the virtio initrd modules + guest runner PATH); the
# nested-KVM smoke test inside the job VM remains a §7 gate.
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
        # The base config evaluates no initrd block-device drivers at all
        # (default includeDefaultModules adds SATA/PATA only), so a qemu
        # `-drive …,if=virtio` root disk was invisible and boot fell into the
        # initrd emergency shell. Mirror upstream's profiles/qemu-guest.nix
        # storage/net driver set for the devices lib/fegies-ci-boot.sh uses.
        {
          boot.initrd.availableKernelModules = [
            "virtio_blk"
            "virtio_pci"
            "virtio_net"
            "virtio_mmio"
            "virtio_scsi"
            "9pnet_virtio"
            "virtiofs"
            "virtio_balloon"
            "virtio_console"
            "virtio_rng"
          ];
        }
        # The fegies-ci-runner ExecStart script binds `jq`, `sed`, `chmod`,
        # `mkdir` and `systemctl` by PATH lookup, and the internally-defined
        # unit never sets `path` (systemd's default PATH is /usr/bin:/bin on
        # NixOS, where only coreutils-linked wrapper bins live) — with the
        # image as defined the unit instantaneously died with
        # "jq: command not found" and ExecStopPost powered the VM off.
        # Give the unit the tools its script actually shells out to.
        ({ pkgs, ... }: {
          systemd.services.fegies-ci-runner.path = with pkgs; [
            coreutils
            gnused
            jq
            systemd
          ];
        })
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
