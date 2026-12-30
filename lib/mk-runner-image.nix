# Builds the direct-kernel boot artifacts for a per-job CI runner VM:
# system.squashfs, kernel, initrd and kernel-params, returned as
#   { storeSquashfs; kernel; initrd; kernelParams; }
# and consumed by the dispatcher's job template (fegies-ci-run job.json image
# paths). flake.nix wraps them into the `ci-vm` linkFarm.
#
# kernelParams is assembled here from config.boot.kernelParams plus
# `init=<toplevel>/prepare-root`, not via boot.kernelParams: the toplevel
# builder embeds config.boot.kernelParams in bootspec, which would make the
# toplevel derivation depend on itself.
#
# The guest store is intentionally NOT the complete nix closure.
# system.squashfs is cut from the stage-2 tree of the toplevel —
#
#     ${toplevel}/init           (this pin: a copy of the systemd binary)
#     ${toplevel}/prepare-root   (this pin's stage-2; executed via `init=`)
#     ${toplevel}/activate       (activation script, re-run at every boot)
#     ${toplevel}/etc            (→ /etc activation script and its targets)
#     ${toplevel}/sw             (→ the system-path user environment)
#
#   — plus the store paths those trees reference (extracted transitively from
#   script text and symlink targets), hardlinked into /nix/store/<...> inside
#   the squashfs. The diet toplevel directory (everything except
#   kernel/initrd/bootloader bits) is copied at its own store path so
#   `init=<that path>/prepare-root` resolves inside the real root.
#
#   Not via pkgs.closureInfo: that would tie the toplevel's closure — and
#   thus the kernel and initialRamdisk derivations — back into the squashfs
#   builder. The squashfs derivation must build without the kernel drv ever
#   entering it.
#
# STRUCTURAL GUARD: the builder fails if any gathered store path has the
#   kernel or initrd drv as its store prefix (matched by hash-stripped
#   basename against `linux-<version>` / `initrd-linux-<version>`, including
#   derived paths such as `linux-<version>-shrunk`). This proves the exclusion
#   for this pin and guards against future nixpkgs changes sneaking kernel
#   references back into the stage-2 tree. The flake check
#   `ci-vm-stage2-kernel-free` re-proves it from the builder manifest.
#
# GUEST STORE CAVEAT: the store is not a complete closure — kernel and
#   initrd derivations are excluded (the kernel rides on the host command
#   line, the initrd inside the initramfs). Guests must NOT run
#   `nix-store --verify` (it would report missing references).
#
{
  # The nixpkgs flake to build against. Defaults to this flake's pin
  # (github:NixOS/nixpkgs nixos-26.11); override to track the consumer's
  # nixpkgs instead.
  nixpkgs,
  lib ? nixpkgs.lib,
  system ? "x86_64-linux",
  extraModules ? [ ],
  # Attribute set merged into fegies.ci.runnerVm (label flavor, timeout, …).
  runnerVm ? { },
}:

let
  pkgs = nixpkgs.legacyPackages.${system};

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

  toplevel = vm.config.system.build.toplevel;
  kernelDrv = vm.config.system.build.kernel;
  initrdDrv = vm.config.system.build.initialRamdisk;

  # File names inside the kernel and initrd store outputs.
  kernelFileName = vm.config.system.boot.loader.kernelFile or "bzImage";
  initrdFileName = vm.config.system.boot.loader.initrdFile or "initrd";

  kernelVersion = vm.config.boot.kernelPackages.kernel.version;
  # '.' escaped for the shell regex below.
  escapeRe = s: builtins.replaceStrings [ "." ] [ "\\." ] s;
  # Hash-stripped store basename prefixes that belong to the kernel or
  # initrd derivations (initialRamdisk is makeInitrdNG with
  # name = "initrd-<kernel name>").
  guardBase = "^(linux-${escapeRe kernelVersion}|initrd-linux-${escapeRe kernelVersion})(-|$)";
  refRegex = "/nix/store/[0-9a-z]{32}-[A-Za-z0-9+._-]+";

  # Direct-kernel cmdline file (see header comment).
  kernelParamsFile = pkgs.writeText "fegies-ci-kernel-params" (lib.concatStringsSep " " (
    vm.config.boot.kernelParams ++ [ "init=${toplevel}/prepare-root" ]
  ));

  storeSquashfsDrv = pkgs.runCommand "fegies-ci-vm-store-squashfs"
    {
      nativeBuildInputs = with pkgs; [
        squashfsTools
        coreutils
        findutils
        gnugrep
        gnused
      ];
      inherit toplevel guardBase refRegex;
    }
    ''
      set -euo pipefail

      sqroot="$PWD/sqroot"
      storeRoot="$sqroot/nix/store"
      mkdir -p "$out" "$storeRoot"

      # Store paths carry read-only modes (dirs usually 0555). Hardlinked
      # files share inodes with the (possibly read-only-mounted) store —
      # chmodding them would either fail or mutate the host store. Only the
      # directories we copy are ours, so make THOSE writable for the
      # exclusion rm / error recovery, and leave file modes exactly as
      # copied.
      chmod_dirs_uw() {  # chmod_dirs_uw <dir tree> — make dirs writable
        find "$1" -type d -exec chmod u+w {} + 2>/dev/null || true
      }

      copy_tree() {  # copy_tree <src> <dest>
        if [ -e "$2" ] || [ -L "$2" ]; then
          return 0
        fi
        if cp -al -- "$1" "$2" 2>/dev/null; then
          chmod_dirs_uw "$2"
          return 0
        fi
        echo "fegies-ci-walk: cp -al failed for $1 — removing leftovers, plain copying" >&2
        # cross-filesystem hardlinks (EXDEV; the leftover is an empty
        # 0555 dir at most): start over with a plain recursive copy.
        chmod_dirs_uw "$2"
        rm -rf -- "$2"
        cp -a --reflink=auto -- "$1" "$2"
        chmod_dirs_uw "$2"
      }

      # ── 1. Diet toplevel at its own store path (the `init=` target). ────
      topBase="$(basename "$toplevel")"
      copy_tree "$toplevel" "$storeRoot/$topBase"
      # Never-walked content: kernel + initrd + bootloader extras +
      # initrd-secrets appenders + bootspec (it embeds kernel/initrd paths)
      # + anything the bootloader kernel-module plumbing added. Parent
      # dirs were made writable by copy_tree; rm only unlinks our own
      # directory entries, it never writes the (hardlinked) file inodes.
      for f in kernel initrd kernel-params boot.json \
               append-initrd-secrets restore-initrd-secrets \
               kernel-modules boot-stage-1 specialisation; do
        rm -rf -- "$storeRoot/$topBase/$f"
      done

      # ── 2. Transitive walk over referenced store paths ─────────────────
      guard_violated() {
        {
          echo "fegies-ci: STRUCTURAL GUARD violated: store path $1"
          echo "fegies-ci:   matches kernel/initrd prefix ${guardBase}"
          echo "fegies-ci:   the stage-2 tree pulled kernel/initrd derivations in."
          echo "fegies-ci:   Likely cause: a NixOS module re-embeds /lib/modules (the"
          echo "fegies-ci:   kernel drv) or bootloader bits in the real root."
          echo "fegies-ci:   Neutralize that module option in modules/vm-image.nix"
          echo "fegies-ci:   (see the comments there) — the squashfs must stay kernel-free."
        } >&2
        exit 3
      }

      # Extracts store-path tokens found in a copied tree (scripts, unit
      # files, wrappers, symlink targets). grep/xargs legitimately fail when
      # nothing matches — benign (|| true); pipefail still governs the
      # FINAL guard loop so a hit propagates (exit 3 → pipeline → set -e).
      collect_refs() {  # collect_refs <staged top dir>
        find "$1" -type f -print0 2>/dev/null \
          | xargs -0 -r grep -aohE "$refRegex" 2>/dev/null \
            >> .work/refs.tmp || true
        find "$1" -type l -printf '%l\n' 2>/dev/null >> .work/refs.tmp || true
        sed -E 's#^(.*/nix/store/[0-9a-z]{32}-[^/]+).*$#\1#' .work/refs.tmp \
          | sort -u \
          | while IFS= read -r ref; do
              # only genuine store paths survive the reduction — unit text
              # carries things like /dev/null and /proc/mounts, which a
              # non-matching line leaves untouched.
              case "$ref" in
                /nix/store/[0-9a-z][0-9a-z][0-9a-z][0-9a-z][0-9a-z][0-9a-z][0-9a-z][0-9a-z][0-9a-z][0-9a-z][0-9a-z][0-9a-z][0-9a-z][0-9a-z][0-9a-z][0-9a-z][0-9a-z][0-9a-z][0-9a-z][0-9a-z][0-9a-z][0-9a-z][0-9a-z][0-9a-z][0-9a-z][0-9a-z][0-9a-z][0-9a-z][0-9a-z][0-9a-z][0-9a-z][0-9a-z]-*) ;;
                *) continue ;;
              esac
              case "$ref" in
                *.drv|*.lock|*.check|*.dep|*.chroot) continue ;;
              esac
              [ -n "$ref" ] || continue
              [ -e "$ref" ] || continue
              name="$(printf '%s' "$ref" | sed -E 's#^/nix/store/[a-z0-9]{32}-##')"
              if [[ "$name" =~ $guardBase ]]; then
                guard_violated "$ref"
              fi
              printf '%s\n' "$ref"
            done
        : > .work/refs.tmp
      }

      mkdir -p .work
      printf '%s\n' "/nix/store/$topBase" > .work/scanned
      collect_refs "$storeRoot/$topBase" >> .work/paths

      while :; do
        pending="$(comm -23 <(sort -u .work/paths) <(sort -u .work/scanned))"
        [ -n "$pending" ] || break
        printf '%s\n' "$pending" > .work/pending
        while IFS= read -r p; do
          copy_tree "$p" "$storeRoot/$(basename "$p")"
        done < .work/pending
        while IFS= read -r p; do
          collect_refs "$storeRoot/$(basename "$p")" >> .work/paths
          printf '%s\n' "$p" >> .work/scanned
        done < .work/pending
      done

      sort -u .work/paths > "$out/manifest"

      # Belt-and-braces guard over the entire manifest.
      bad="$(sed -E 's#^/nix/store/[a-z0-9]{32}-##' "$out/manifest" | grep -E "$guardBase" || true)"
      if [ -n "$bad" ]; then
        echo "fegies-ci: STRUCTURAL GUARD (final): kernel/initrd store paths leaked:" >&2
        printf '%s\n' "$bad" >&2
        exit 1
      fi

      # The diet toplevel must be part of the manifest (init= needs it, and
      # it is the seed the walk started from).
      grep -qF "/nix/store/$topBase" "$out/manifest" \
        || { echo "fegies-ci: toplevel $topBase missing from the manifest" >&2; exit 1; }

      npaths="$(wc -l < "$out/manifest")"
      size="$(du -sh "$sqroot" | cut -f1)"
      echo "fegies-ci: stage-2 tree: $size across $npaths store paths"
      echo "fegies-ci: guest store caveat — the store is NOT a complete closure"
      echo "           (kernel+initrd drvs excluded): guests must not run"
      echo "           nix-store --verify."

      mksquashfs "$sqroot" "$out/system.squashfs" \
        -comp zstd -noappend -all-root -no-recovery
      size="$(du -h "$out/system.squashfs" | cut -f1)"
      echo "fegies-ci: system.squashfs (zstd): $size"
    '';

  storeSquashfs = "${storeSquashfsDrv}/system.squashfs";

  kernel = "${kernelDrv}/${kernelFileName}";
  initrd = "${initrdDrv}/${initrdFileName}";
  kernelParams = kernelParamsFile;
in

{
  inherit storeSquashfs kernel initrd kernelParams;
}
