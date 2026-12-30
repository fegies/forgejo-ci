# NixOS module entry point.
#
# This is a plain NixOS module (the module system passes it `config`, `lib`,
# `pkgs`, …). `flake.nix` wraps it as `nixosModules.default` (which sets
# `_module.args.fegiesCi = self`):
#
#   nixosModules.default = {
#     imports = [ ./modules ];
#     _module.args.fegiesCi = self;
#   };
#
# i.e. the flake's own outputs (`self`) are threaded in as the `fegiesCi`
# module argument so `fegies.ci.pool.image` can default to the flake-shipped
# `ci-vm` package (`self.packages.<system>.ci-vm`) without every consumer
# writing `image = fegies-ci.packages…`.
#
# When the module files are imported directly without that wrapper, the
# argument is absent and `pool.image` falls back to a lazy error telling the
# user to set it explicitly or to use `fegies-ci.nixosModules.default`.
{
  imports = [
    ./attic-cache.nix
    ./nested-kvm.nix
    ./pool.nix
    ./vm-image.nix
    ./cache-server.nix
    ./nix-mirror.nix
    ./secrets.nix
  ];
}
