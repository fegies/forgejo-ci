# Rust package for the on-demand runner pool: `fegies-ci-run` (per-job
# launcher, slot template ExecStart) and `fegies-ci-dispatch` (org jobs-list
# dispatcher loop). Plain buildRustPackage with default flags; Cargo.lock is
# the source of truth for dependencies.
{
  lib,
  rustPlatform,
}:

rustPlatform.buildRustPackage {
  pname = "fegies-ci-dispatch";
  version = "0.1.0";
  src = ./.;
  cargoLock.lockFile = ./Cargo.lock;

  meta = {
    description = "Host-side on-demand runner pool launcher and dispatcher for fegies-ci";
    mainProgram = "fegies-ci-dispatch";
    license = lib.licenses.mit;
    platforms = lib.platforms.linux;
  };
}
