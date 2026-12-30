# Guest-side configuration of the per-job CI runner VM.
#
# Consumed by lib/mk-runner-image.nix when building the VM image; importing
# this module on a real host is pointless. The VM performs exactly one job
# (forgejo-runner one-job, ephemeral) and powers off.
#
# Direct-kernel boot on a squashfs store + per-job overlay: there is no
# bootloader and no boot disk. fegies-ci-run (lib/fegies-ci-dispatch) boots
#   -kernel <bzImage> -initrd <initrd> -append "$(cat kernel-params)"
#   -drive system.squashfs (read-only virtio disk, the store's lower layer)
#   -drive upper.raw (sparse raw ext4 upper of the root overlay)
#   -drive tmp.raw / repo.raw (sparse raw per-job ext4 disks)
# The three per-job disks are no-journal ext4 (ephemeral, single boot),
# formatted on the host by the launcher (job.json `mkfs`, flags in
# mkfs_ext4_args in lib/fegies-ci-dispatch) before QEMU starts; the initrd
# only mounts them. The initrd needs only the ext4 kernel module.
#
# ROOT LAYOUT (single overlayfs over the whole /nix tree):
#
#   fileSystems."/" = overlayfs
#       lowerdir=/nix-ro   (the squashfs disk, mounted read-only, layout:
#                           nix/store/...)
#       upperdir=/nix-rt/upper + workdir=/nix-rt/work on the nix-upper ext4
#   → / is a writable overlay of the whole /nix tree: the sqlite DB inside
#   /nix/var/nix/db rides the same overlay (keeps Nix's hardlink/store-id
#   assumptions intact; GC whiteouts land in the upper), /etc and /var
#   (incl. the persisted journal in /var/log/journal) are created on the
#   upper at activation time (the stage-2 prepare-root re-runs activation at
#   every boot, so nothing is pre-baked into the squashfs).
#
#   Per-job ext4 disks: /tmp (tmp disk, noatime, errors=continue) and the
#   runner workspace (repo disk) at /workspace — the runner config's
#   host.workdir_parent key ("the parent directory of a job's working
#   directory", not the container: option).
#
# KERNEL-FREE STAGE-2 TREE (see lib/mk-runner-image.nix): the squashfs is cut
# from the stage-2 tree and must not contain the kernel drv, so this module
# neutralizes every NixOS mechanism that would pull it into the real-root
# store:
#
#   * no bootloader — the diet toplevel the builder copies carries no
#     grub/bootspec/kernel bits.
#   * `boot.kernelModules = []`: the generated /etc/modules-load.d/nixos.conf
#     is empty, so systemd-modules-load.service runs with zero entries and
#     exits 0. Nothing loads modules from the real root (udev coldplug
#     modprobes fail harmlessly: there is no /lib/modules in the store).
#   * the whole appliance module set lives in the INITRD: kvm/kvm-amd/
#     kvm-intel (nested KVM; the mismatching vendor module fails harmlessly
#     via SuccessExitStatus, the nested=1 options ride along via
#     boot.extraModprobeConfig — see fegies.ci.runnerVm.nestedKvmHostPassthrough
#     and the nested-kvm status ExecStartPre marker), overlay + squashfs +
#     ext4 (root chain), virtio networking/storage/PCI, qemu_fw_cfg (the seed
#     is read from /sys/firmware/qemu_fw_cfg, populated pre-pivot; modules
#     loaded pre-pivot stay resident), and virtio_console (required for the
#     qemu guest-agent virtio-serial port).
#   * virtio_scsi is not in the list: the pin's kernel has
#     CONFIG_VIRTIO_SCSI=n and no SCSI device is present.
#   * `boot.initrd.includeDefaultModules = false` keeps the SATA/NVMe/SCSI
#     default set out (everything the appliance touches is listed above).
#
# The runner unit owns the whole nix config for the job:
#
#   * `nix.daemon.enable = false` (supported by this pin). Without the
#     daemon, nix runs single-user inside the invoking process — the job's
#     environment (root of the runner unit). That makes the post-build push
#     hook workable: NIX_CONF_DIR (our /run/fegies-ci/nix-conf) is inherited
#     by the processes the unit and job spawn, and post-build-hook runs
#     inside the invoking nix process with the job's env — no daemon boundary
#     to cross to learn OUT_PATHS or GITHUB_EVENT_NAME.
#   * `boot.nixStoreMountOpts = []`: the pin's default remounts /nix/store
#     read-only in stage 2 (for the unprivileged daemon), which would break
#     the single-user builds. Clearing it skips the remount and keeps the
#     store the writable overlay upper that jobs build into.
#   * At boot, the seed's optional attic fields (nix_cache_url/token/name/
#     public_key) turn into /run/fegies-ci/nix-conf/nix.conf (substituters,
#     trust keys, post-build-hook) plus /run/fegies-ci/nix-push-hook.sh;
#     missing attic fields = "mirror/upstream only".
#   * The guest substitutes from `http://10.0.2.2:4129` (the host-side nix
#     mirror, slirp gateway). Nix falls back to the next substituter when it
#     is absent.
{
  config,
  lib,
  pkgs,
  ...
}:

let
  inherit (lib)
    concatMapStrings
    concatStringsSep
    filterAttrs
    mkForce
    mkIf
    mkOption
    mkPackageOption
    optionalString
    toList
    mapAttrsToList
    types
    ;
  cfg = config.fegies.ci.runnerVm;

  seed = "/sys/firmware/qemu_fw_cfg/by_name/${cfg.seedName}/raw";

  # Disks are bound by /dev/disk/by-id/virtio-<serial> — every drive in
  # fegies-ci-run (lib/fegies-ci-dispatch) carries qemu serial= (stable regardless of the
  # virtio enumeration order, incl. the RO lower-store disk).
  storeDisk = "/dev/disk/by-id/virtio-fegies-store";
  upperDisk = "/dev/disk/by-id/virtio-fegies-upper";
  tmpDisk = "/dev/disk/by-id/virtio-fegies-tmp";
  repoDisk = "/dev/disk/by-id/virtio-fegies-repo";
  # (No systemd device unit names needed: all initrd mounts are static units
  # whose What=/dev/... paths resolve to device deps in systemd; the disks
  # are formatted on the host before QEMU starts.)

  # Initrd mount points for the squashfs lower tree and the ext4 upper.
  sqfsMount = "/nix-ro"; # contains nix/store/... (the squashfs root)
  upperMount = "/nix-rt"; # overlay upperdir + workdir live here

  # Static guest network (no DHCP): slirp user networking with the explicit
  # QEMU nic `-nic user,model=virtio-net-pci,net=10.0.2.0/24,host=10.0.2.2,
  # dhcpstart=10.0.2.15` (lib/fegies-ci-dispatch DEFAULT_NIC): the guest is
  # 10.0.2.15/24, gateway 10.0.2.2, slirp DNS 10.0.2.3. DHCP cost ~5 s per
  # boot (dhcpcd lease probing BEFORE the runner could declare); assigning
  # the same lease statically removes both dhcpcd and the wait for it.
  guestIp = "10.0.2.15";
  guestPrefix = "24";
  slirpGateway = "10.0.2.2";
  slirpDns = "10.0.2.3";

  # Assign the static address + default route + bring the link up, on the
  # first non-lo Ethernet interface (virtio-net-pci on the default pc/Q35
  # machine comes up as ens3 in this pin, but the script does not hardcode
  # the name: predictable naming is interface-order dependent). Idempotent
  # (ip addr/route replace) and fast: no DHCP round trip, no sleeps.
  netSetupScript = pkgs.writeShellScript "fegies-ci-net-setup" ''
    set -euo pipefail
    export PATH="${lib.makeBinPath [ pkgs.iproute2 pkgs.coreutils pkgs.gawk ]}"
    for _ in $(seq 1 100); do
      iface="$(ip -o link show 2>/dev/null | awk -F': ' '$2 != "lo" { print $2; exit }' || true)"
      if [ -n "$iface" ]; then
        ip link set dev "$iface" up
        ip -4 addr replace ${guestIp}/${guestPrefix} dev "$iface"
        ip -4 route replace default via ${slirpGateway} dev "$iface"
        if [ -n "$(ip -4 route show default 2>/dev/null || true)" ]; then
          exit 0
        fi
      fi
      sleep 0.05
    done
    {
      echo "fegies-ci: static network setup failed after 5s (slirp NIC never appeared)"
      echo "── links:"; ip -o link show
      echo "── addrs:"; ip -o addr show
      echo "── routes:"; ip -o route show
      echo "── dmesg tail:"; dmesg | tail -n 20 2>/dev/null || true
    } >&2
    exit 1
  '';

  # The pin's network-online.target does not block on a network address
  # being configured (it has no wait-online dependency without networkd, and
  # with static networking there is no dhcpcd to wait for): keep an explicit
  # default-route check before one-job's Declare (a failing Pre fails the
  # unit → ExecStopPost powers the slot off, exactly like every other
  # fail-fast path). The route is expected immediately (fegies-net-setup),
  # so the loop polls at 0.1 s and only waits when the runner wins the race
  # against the setup service.
  waitForRoute = pkgs.writeShellScript "fegies-ci-wait-net" ''
    set -euo pipefail
    export PATH="${lib.makeBinPath [ pkgs.iproute2 pkgs.coreutils pkgs.util-linux pkgs.systemd pkgs.kmod ]}"
    for _ in $(seq 1 100); do
      # no grep on this PATH (the runner unit's PATH is a different set) —
      # test with -n directly.
      if [ -n "$(ip -4 route show default 2>/dev/null || true)" ]; then
        exit 0
      fi
      sleep 0.1
    done
    {
      echo "fegies-ci: no default route after 10s (static network setup never ran)"
      echo "── links:"; ip -o link show
      echo "── addrs:"; ip -o addr show
      echo "── routes:"; ip -o route show
      echo "── lsmod (net/virtio/fw):"; lsmod 2>/dev/null | /run/current-system/sw/bin/grep -E "virtio|fw_cfg|net" || true
      echo "── net setup unit:"; journalctl -u fegies-net-setup --no-pager -n 40 2>&1 || true
      echo "── dmesg tail:"; dmesg | tail -n 20 2>/dev/null || journalctl -k -n 20 --no-pager 2>&1 || true
    } >&2
    exit 1
  '';

  # Guest journal marker (nested-KVM observability): ONE stable-format
  # ExecStartPre line emitted at every boot —
  #   fegies-ci: nested-kvm status: dev-kvm=<present|missing> kvm-intel-nested=<value|absent> kvm-amd-nested=<value|absent>
  # Values are read from the guest's sysfs and tolerated per-field (absent
  # = module/parameter missing or unreadable); no sleeps, well under 1 s.
  nestedKvmStatusScript = pkgs.writeShellScript "fegies-ci-nested-kvm-status" ''
    set -euo pipefail
    export PATH="${lib.makeBinPath [ pkgs.coreutils ]}"

    read_nested() {
      local v=""
      if [ -r "$1" ]; then
        v="$(tr -d '[:space:]' <"$1" 2>/dev/null || true)"
      fi
      printf '%s' "''${v:-absent}"
    }

    if [ -c /dev/kvm ]; then dev=present; else dev=missing; fi
    echo "fegies-ci: nested-kvm status: dev-kvm=$dev kvm-intel-nested=$(read_nested /sys/module/kvm_intel/parameters/nested) kvm-amd-nested=$(read_nested /sys/module/kvm_amd/parameters/nested)"
  '';

  # Static runner config; the runtime values (fetch URL) come from the fw_cfg
  # seed and are substituted at boot. Everything sensitive lives under /run
  # (tmpfs, mode 0600).
  runnerConfigTemplate = pkgs.writeText "fegies-ci-runner-config.yaml" ''
    runner:
      labels:
${concatMapStrings (label: "        - ${label}\n") cfg.labels}
      timeout: ${cfg.timeout}
      fetch_interval: ${cfg.fetchInterval}
    host:
      # The runner workspace rides the per-job repo disk, mounted at
      # /workspace (see fileSystems below). `host.workdir_parent` is the
      # parent directory of a job's working directory; default absent →
      # $HOME/.cache/act/.
      workdir_parent: /workspace
    server:
      connections:
        forgejo:
          url: __FORGEJO_URL__
          uuid: __RUNNER_UUID__
          token: __RUNNER_TOKEN__
    cache:
      enabled: ${if cfg.cacheEnabled then "true" else "false"}
      external_server: __CACHE_URL__
      # runner 13.x only resolves a `file:` URL here — a bare path fails with
      # "unsupported secret URL" and silently disables the cache.
      secret_url: file:/run/fegies-ci/cache-secret
  '';

  # NIX_CONF_DIR REPLACES the whole config directory (there is no
  # directory-per-file include), so the boot-rendered nix.conf must carry
  # over every relevant system setting itself. Mirror `nix.settings`
  # (including this module's experimental-features) EXCEPT the
  # substituter/trust-key/hook lines, which the boot render owns entirely
  # (they depend on the seed and on ordering).
  nixConfInherited = pkgs.writeText "fegies-ci-nix-conf.inherited" (
    concatStringsSep "\n"
      (mapAttrsToList
        (k: v: "${k} = ${concatStringsSep " " (map toString (toList v))}")
        (filterAttrs
          (k: _: !builtins.elem k [
            "substituters"
            "extra-substituters"
            "trusted-public-keys"
            "extra-trusted-public-keys"
            "post-build-hook"
            # Meaningless in a single-user (no daemon) guest and misleading
            # if inherited from a host/consumer module.
            "trusted-users"
            "allowed-users"
          ])
          config.nix.settings)
      )
    + optionalString (config.nix.extraOptions != "") "\n${config.nix.extraOptions}\n"
  );

  # The post-build hook logic (env-parametrized contract test target); the
  # boot script renders a wrapper that bakes the seed's attic values into
  # env + `exec`s this.
  pushHookScript = ./../lib/fegies-ci-nix-push-hook.sh;

  # Official cache.nixos.org signing key — the same key NixOS ships in
  # nix.settings.trusted-public-keys.
  upstreamCacheKey = "cache.nixos.org-1:6NCHdD59X431o0gWypbMrAURkbJ16ZPMQFGspcDShjY=";

  # Host-side nix mirror on port 4129, reachable from the VM through slirp
  # (10.0.2.2 → host loopback). Must match fegies.ci.nixMirror.port (asserted
  # in modules/pool.nix).
  mirrorUrl = "http://10.0.2.2:4129";
in
{
  options.fegies.ci.runnerVm = {
    enable = lib.mkEnableOption "per-job CI runner behavior (ephemeral Forgejo runner in a disposable VM)";

    package = mkPackageOption pkgs "forgejo-runner" { };

    seedName = mkOption {
      type = types.str;
      default = "opt/org.fegies/ci-seed";
      description = ''
        fw_cfg name under which the pool injects the seed JSON
        (forgejo_url, uuid, token, cache_url, cache_secret, optional handle,
        optional nix_cache_url/nix_cache_token/nix_cache_name/
        nix_cache_public_key).
      '';
    };

    labels = mkOption {
      type = types.listOf types.str;
      default = [ "nixos-kvm:host" ];
      description = ''
        Backend labels this VM declares to Forgejo. Workflows dispatch on these
        via `runs-on`. The `host` backend runs steps directly in this VM.
      '';
    };

    timeout = mkOption {
      type = types.str;
      default = "2h";
      description = "Per-job timeout. Must stay below the pool VM RuntimeMaxSec (pool.runtimeMaxSec, default 2h30m).";
    };

    fetchInterval = mkOption {
      type = types.str;
      default = "3s";
      description = "How often the idle VM polls Forgejo for a job.";
    };

    cacheEnabled = mkOption {
      type = types.bool;
      default = true;
      description = "Whether jobs get access to the fleet's Actions cache via the in-VM proxy.";
    };

    extraSystemPackages = mkOption {
      type = types.listOf types.package;
      default = [ ];
      description = "Extra packages jobs may rely on inside the VM.";
    };

    nestedKvmHostPassthrough = mkOption {
      type = types.bool;
      default = true;
      description = ''
        Pass the nested-KVM modprobe options through to the appliance so the
        guest's kvm vendor module (loaded from the INITRD, see
        `boot.initrd.kernelModules`) exposes nested virtualization — NixOS VM
        tests inside a job can then boot their own VMs with `-cpu host`.

        Inside the guest the line for the matching CPU is active; the
        mismatching line is inert (modprobe tolerates configuration for a
        module it does not load).

        The kvm-* modules load from the INITRD, and this pin's systemd initrd
        copies the real root's `/etc/modprobe.d/nixos.conf` into the initrd at
        build time (there is no `boot.initrd.extraModprobeConfig`). One
        setting — `boot.extraModprobeConfig` — is therefore the authoritative
        initrd-time channel. The same file also lands in the real root
        (harmless: nothing loads modules there, `boot.kernelModules = []`).
      '';
    };
  };

  config = mkIf cfg.enable {
    # ── direct-kernel boot ────────────────────────────────────────────────
    # No bootloader: fegies-ci-run (lib/fegies-ci-dispatch) boots -kernel/-initrd
    # directly (see modules/pool.nix + lib/mk-runner-image.nix).
    boot.loader.grub.enable = false;
    # Nothing is partitioned; growPartition is moot without a root disk.
    boot.growPartition = false;
    boot.loader.timeout = lib.mkDefault 0;

    # Boot unattended on serial console; the pool runs qemu -nographic and
    # passes the whole cmdline as -append.
    boot.kernelParams = [ "console=ttyS0" ];

    # Keep the store writable: the pin's default remounts /nix/store read-only
    # in stage 2 (for the unprivileged daemon), which would break the
    # single-user builds the runner unit performs (`nix.daemon.enable = false`
    # means jobs write the store). An empty list skips the stage-2 remount.
    boot.nixStoreMountOpts = [ ];

    # The appliance module set is baked into the INITRD. Module loading from
    # the real root is neutralized: kernelModules = [] ⇒ the generated
    # /etc/modules-load.d/nixos.conf is empty and systemd-modules-load.service
    # exits 0 doing nothing (SuccessExitStatus 0 1 also swallows expected
    # modprobe misses, e.g. the kvm variant not matching the guest CPU).
    boot.kernelModules = [ ];
    boot.initrd.includeDefaultModules = false;
    boot.initrd.kernelModules = [
      "kvm"
      "kvm-amd"
      "kvm-intel"
      "overlay"
      "squashfs"
      "ext4"
      "virtio_pci"
      "virtio_blk"
      "virtio_net"
      # af_packet dropped: it was only there for dhcpcd's DHCP socket; the
      # guest networking is static (fegies-net-setup, no dhcpcd).
      # CONFIG_ACPI_BUTTON=m + CONFIG_INPUT_EVDEV=m: the host's graceful
      # ACPI powerdown (qemu monitor system_powerdown) reaches logind via
      # the ACPI power button — the button driver registers the input
      # device, but the /dev/input/eventX node logind reads only appears
      # when `evdev` binds it. With /lib/modules absent from the store,
      # udev coldplug in the real root can't load either, so bake both
      # pre-pivot (resident after pivot).
      "button"
      "evdev"
      "qemu_fw_cfg"
      "virtio_console" # guest-agent virtio-serial needs it pre-pivot
    ];

    # Nested-KVM passthrough (default on): the option lines apply to the kvm
    # vendor module at load time; the kvm-* modules load in the INITRD (see
    # boot.initrd.kernelModules above) and the initrd copies the real root's
    # /etc/modprobe.d/nixos.conf in, so boot.extraModprobeConfig is the
    # authoritative channel (see the option above). The mismatching vendor
    # line is inert.
    boot.extraModprobeConfig = lib.mkIf cfg.nestedKvmHostPassthrough ''
      # fegies.ci.runnerVm.nestedKvmHostPassthrough: nested virt for VMs
      # inside this appliance (-cpu host).
      options kvm-intel nested=1
      options kvm_amd nested=1
    '';

    fileSystems."/" = {
      neededForBoot = true;
      fsType = "overlay";
      device = "overlay";
      options = [
        # mount-order edges for the generator: the lower/upper have to be
        # mounted first; systemd's fstab generator honors the x-* options
        # and resolves them against the initrd fstab units below.
        "x-systemd.requires-mounts-for=${sqfsMount}" # squashfs lower
        "x-systemd.requires-mounts-for=${upperMount}" # ext4 upper+work
      ];
      overlay = {
        # useStage1BaseDirectories = false: paths resolve INSIDE the initrd
        # (the disks are mounted there pre-pivot, `x-initrd.mount` only) —
        # they must NOT get the default /sysroot prefix.
        useStage1BaseDirectories = false;
        lowerdir = [ sqfsMount ];
        upperdir = "${upperMount}/upper";
        workdir = "${upperMount}/work";
      };
    };

    # The RO lower (squashfs) and the overlay upper disk (ephemeral
    # no-journal ext4) are INITRD-only.
    # They are mounted by static initrd mount units (boot.initrd.systemd.
    # mounts) — deliberately NOT via the initrd fstab: the generator-side
    # PATH handling for x-initrd.mount entries is implicit in systemd, and
    # explicit units give us exact ordering (before the overlay sysroot.)
    # mount they feed) and keep the real-root systemd from re-mounting them.
    boot.initrd.systemd.mounts = [
      {
        what = storeDisk;
        where = sqfsMount;
        type = "squashfs";
        options = "ro";
        unitConfig.DefaultDependencies = false;
        before = [ "initrd-fs.target" ];
        requiredBy = [ "initrd-fs.target" ];
      }
      {
        what = upperDisk;
        where = upperMount;
        type = "ext4";
        options = "noatime,errors=continue";
        unitConfig.DefaultDependencies = false;
        # The ext4 upper disk is formatted on the HOST by the launcher
        # (fegies-ci-run, job.mkfs) before QEMU starts — no initrd unit
        # needed; udev's device unit resolution (after= implicit via
        # What=/dev/...) plus the udev sysinit is enough.
        after = [ "sysinit.target" ];
        before = [ "initrd-fs.target" ];
        requiredBy = [ "initrd-fs.target" ];
      }
    ];

    # Per-job state disks (no-journal ephemeral ext4, mkfs'd on the HOST by
    # the launcher — see lib/fegies-ci-dispatch mkfs_ext4_args). Mounted in
    # stage 2 (not neededForBoot): the root overlay is the only initrd chain.
    # noCheck: the disks are freshly formatted throwaway artifacts; no fsck.
    fileSystems."/tmp" = {
      device = tmpDisk;
      fsType = "ext4";
      noCheck = true;
      options = [ "noatime" "errors=continue" ];
    };
    fileSystems."/workspace" = {
      device = repoDisk;
      fsType = "ext4";
      noCheck = true;
      options = [ "noatime" "errors=continue" ];
    };

    # The initrd mounts the squashfs lower (squashfs.ko), the ext4 upper
    # (ext4.ko) and the overlay root (overlay.ko) pre-pivot. The kernel
    # modules are already in boot.initrd.kernelModules above (`ext4`,
    # `squashfs`, `overlay`); ext4 is NOT listed in supportedFilesystems so
    # the initrd does not pull e2fsprogs (mkfs.ext4/blkid/fsck) — the disks
    # are formatted on the host by the launcher and the initrd mounts are
    # static systemd units, not fstab-generated fsck jobs. Stage 2 still has
    # ext4 (from fileSystems).
    boot.initrd.supportedFilesystems = {
      squashfs = true;
      overlay = true;
      ext4 = false;
    };

    # The initrd shell stays enabled because this pin's
    # initrd-find-nixos-closure.service is a bash script and needs the
    # interpreter.
    boot.initrd.systemd.shell.enable = true;

    # initrd: mirror the stage-2 systemd-modules-load success semantics
    # (kernel.nix applies SuccessExitStatus 0 1 there): loading one of the
    # kvm vendor modules can fail on a given guest CPU — that is expected
    # and must not fail the unit in the initrd.
    boot.initrd.systemd.services."systemd-modules-load" = {
      serviceConfig.SuccessExitStatus = "0 1";
    };

    # ── static guest networking (no DHCP) ───────────────────────────────
    # The VM is an appliance on QEMU slirp user networking with fixed
    # addresses (DEFAULT_NIC in lib/fegies-ci-dispatch: net=10.0.2.0/24,
    # host=10.0.2.2, dhcpstart=10.0.2.15): guest 10.0.2.15/24, gateway
    # 10.0.2.2, DNS 10.0.2.3. No DHCP at all — networking.useDHCP = false
    # keeps dhcpcd out of the closure.
    networking.useDHCP = false;
    # With no DHCP there is no resolvconf feed; point /etc/resolv.conf at
    # slirp's DNS forwarder directly.
    networking.resolvconf.enable = false;
    environment.etc."resolv.conf".text = ''
      nameserver ${slirpDns}
    '';

    # early: the service starts before network-pre.target / network.target,
    # right after the virtio_net driver has bound (modules pre-loaded from
    # the initrd, so the NIC exists by the time stage 2 starts).
    systemd.services.fegies-net-setup = {
      description = "Assign static slirp networking to the runner VM";
      wantedBy = [ "network-pre.target" "multi-user.target" ];
      before = [ "network-pre.target" "network.target" "network-online.target" ];
      unitConfig.DefaultDependencies = false;
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        ExecStart = toString netSetupScript;
      };
    };

    # Failing units that would otherwise run in this appliance:
    #   * systemd-remount-fs: tries to remount / (an overlayfs) with fstab
    #     options — fsconfig/reconfigure is not permitted on overlayfs. The
    #     root is already mounted with its options by the initrd assembly.
    #   * networking.firewall: the firewall unit fails because iptables is
    #     absent from the closure (and there is no inbound path to protect:
    #     the guest has no listening services on the slirp NIC; the runner is
    #     an outbound client).
    networking.firewall.enable = false;
    systemd.suppressedSystemUnits = [ "systemd-remount-fs.service" ];
    # Belt-and-braces: the systemd.services attr is always defined by the
    # NixOS systemd module, so disabling it also removes it from the unit
    # set (the suppressedSystemUnits entry covers any upstream copy).
    systemd.services.systemd-remount-fs.enable = false;

    # VM images from this module start at this baseline.
    system.stateVersion = lib.mkDefault "26.11";

    # Graceful shutdown from the host via qemu-guest-agent.
    services.qemuGuest.enable = true;

    # Persist the journal to the overlay's upper disk: / is an overlay whose
    # upperdir is the fresh ext4 upper, so /var/log/journal does not
    # pre-exist and journald's default Storage=auto would stay volatile for
    # the whole boot.
    services.journald.settings.Journal.Storage = "persistent";

    # Jobs build with the project's flakes; dependencies come from the
    # read-only public binary cache (no credentials involved).
    nix.settings.experimental-features = [
      "nix-command"
      "flakes"
    ];

    # No nix daemon: builds/substitutions happen inside the invoking process
    # (the runner unit / job environment), which is what makes the per-job
    # NIX_CONF_DIR + post-build-hook design work — the hook runs in the job's
    # own process env (GITHUB_EVENT_NAME visible, unsettable only by the job)
    # instead of under a shared daemon.
    nix.daemon.enable = false;

    environment.systemPackages =
      # Mirror services.forgejo-runner's hostPackages: what host-backend jobs
      # and GH-compatible actions expect to find.
      (with pkgs; [
        bash
        coreutils
        curl
        gawk
        git
        gnused
        jq
        nodejs
        wget
      ])
      # The post-build-hook push target; unused (harmless) without attic seed
      # fields, but keeping the image sealed vs. per-seed-changing.
      ++ [ pkgs.attic-client ]
      ++ cfg.extraSystemPackages;

    # oneshot: seed → config → run exactly one job → poweroff.
    systemd.services.fegies-ci-runner = {
      description = "Fegies CI ephemeral Forgejo runner (one job, then poweroff)";
      wantedBy = [ "multi-user.target" ];
      wants = [ "network-online.target" ];
      after = [ "network-online.target" "fegies-net-setup.service" ];

      # ExecStartPre, in order (each exactly once):
      #  1. the nested-kvm status marker (pure sysfs reads, tolerant per
      #     field, no sleeps) — observability for the nested-KVM live gate.
      #  2. the network wait: a default-route check before one-job's Declare
      #     (fegies-net-setup assigns the address/route; this guards against
      #     ordering races. A failing Pre fails the unit → its ExecStopPost
      #     powers the slot off).
      serviceConfig.ExecStartPre = [
        (toString nestedKvmStatusScript)
        (toString waitForRoute)
      ];

      # The unit (and every job process, host backend included) runs with the
      # boot-rendered nix.conf as its DEFAULT — substituters, trust keys and
      # the post-build push hook come from the seed. This is a default, NOT
      # an enforced boundary: without a nix daemon the job runs as the same
      # root user and can rewrite the file, override trust settings or unset
      # env (see docs/THREAT-MODEL.md). The blast radius is contained by the
      # repo-scoped attic token and the loopback-only caches, not by in-VM
      # enforcement.
      environment.NIX_CONF_DIR = "/run/fegies-ci/nix-conf";

      # Tools the ExecStart/hook shell out to (findutils: xargs in the push
      # hook; gawk: safe runner-config render; systemd: poweroff).
      path = [
        pkgs.coreutils
        pkgs.gawk
        pkgs.gnused
        pkgs.findutils
        pkgs.jq
        pkgs.attic-client
        pkgs.systemd
      ];

      serviceConfig = {
        Type = "oneshot";
        # Headless appliance: this one unit's output is the operator's boot
        # diagnostic — mirror it onto the (serial) console in addition to
        # the journal, or a fail-fast unit (bad seed etc.) dies invisibly
        # below the console rate limiter.
        StandardOutput = "journal+console";
        StandardError = "journal+console";
        ExecStart = pkgs.writeShellScript "fegies-ci-runner" ''
          set -euo pipefail

          state=/run/fegies-ci
          mkdir -p "$state"
          chmod 700 "$state"

          if [[ ! -e ${seed} ]]; then
            echo "fegies-ci: fw_cfg seed '${cfg.seedName}' missing — aborting" >&2
            exit 1
          fi

          FORGEJO_URL="$(jq -r .forgejo_url ${seed})"
          RUNNER_UUID="$(jq -r .uuid ${seed})"
          RUNNER_TOKEN="$(jq -r .token ${seed})"
          CACHE_URL="$(jq -r .cache_url ${seed})"
          # Optional job handle (Forgejo 15+ job attempt): when present the
          # runner asks for THAT specific job attempt (FetchSingleTask via
          # `one-job --handle`); absent/empty ⇒ legacy --wait behavior.
          HANDLE="$(jq -r '.handle // empty' ${seed})"
          echo "fegies-ci: seed handle=$HANDLE" >&2
          ATTIC_URL="$(jq -r '.nix_cache_url // empty' ${seed})"
          ATTIC_TOKEN="$(jq -r '.nix_cache_token // empty' ${seed})"
          ATTIC_NAME="$(jq -r '.nix_cache_name // empty' ${seed})"
          ATTIC_KEY="$(jq -r '.nix_cache_public_key // empty' ${seed})"
          # 0600 from creation: no window where the cache HMAC sits
          # world-readable (the unit's UMask=0077 covers it too).
          ( umask 077; jq -r .cache_secret ${seed} > "$state/cache-secret" )
          chmod 600 "$state/cache-secret"

          # nix.conf prints the attic fields UNQUOTED: any whitespace (incl.
          # an embedded newline) could inject extra nix.conf directives
          # (e.g. a second trusted-public-keys / extra-substituters line).
          # A trailing newline in the runner fields would likewise break out
          # of the YAML scalar. A seed with either is not one the launcher
          # could mint — for the runners abort; for attic, go mirror-only.
          if [[ "$FORGEJO_URL$RUNNER_UUID$RUNNER_TOKEN$CACHE_URL" == *$'\n'* ]]; then
            echo "fegies-ci: seed runner field carries a trailing newline — aborting" >&2
            exit 1
          fi
          if [[ "$ATTIC_URL$ATTIC_TOKEN$ATTIC_NAME$ATTIC_KEY" == *[[:space:]]* ]]; then
            echo "fegies-ci: attic seed field carries whitespace — mirror/upstream only" >&2
            ATTIC_URL="" ATTIC_TOKEN="" ATTIC_NAME="" ATTIC_KEY=""
          fi

          # Attic fields are all-or-nothing: anything partial means the slot
          # could not mint the full attic config (e.g. missing public key) —
          # go mirror/upstream-only rather than half-trusted.
          if [ -z "$ATTIC_URL" ] || [ -z "$ATTIC_TOKEN" ] ||
             [ -z "$ATTIC_NAME" ] || [ -z "$ATTIC_KEY" ]; then
            if [ -n "$ATTIC_URL" ] || [ -n "$ATTIC_TOKEN" ] ||
               [ -n "$ATTIC_NAME" ] || [ -n "$ATTIC_KEY" ]; then
              echo "fegies-ci: seed carries partial attic config (missing" \
                "nix_cache_url/token/name/nix_cache_public_key) — mirror/upstream only" >&2
            fi
            ATTIC_URL="" ATTIC_TOKEN="" ATTIC_NAME="" ATTIC_KEY=""
          fi

          # The nix_cache_url doubles as the server base URL the hook uses
          # for its own attic client config; only pass the attic fields
          # through when the URL really encodes /<cache>.
          if [ -n "$ATTIC_URL" ]; then
            if [[ "$ATTIC_URL" == */"$ATTIC_NAME" ]]; then
              ATTIC_SERVER_URL="''${ATTIC_URL%/*}"
              export ATTIC_SERVER_URL
              export ATTIC_TOKEN ATTIC_NAME
            else
              echo "fegies-ci: attic url '$ATTIC_URL' does not encode cache '/$ATTIC_NAME' — mirror/upstream only" >&2
              ATTIC_URL="" ATTIC_TOKEN="" ATTIC_NAME="" ATTIC_KEY=""
            fi
          fi

          # Render runner-config.yaml: the template's placeholders sit where
          # YAML scalars go, so every seed value is emitted as a JSON string
          # (a valid YAML double-quoted scalar) — a value with `|`, `&`, `\`,
          # quotes or an embedded newline can neither corrupt the document
          # nor inject lines/keys. Literal replacement is done in gawk via
          # ENVIRON (no sed regex/replacement metacharacters, no escape
          # processing) and only on the placeholder's own line.
          config="$state/runner-config.yaml"
          umask 077 # 0600 at open — no world-readable window for the render
          # JSON-encoded string (compact, no -r: -r would strip the quotes)
          quoted() { jq -cn --arg v "$1" '$v'; }
          FEGIES_Q_URL="$(quoted "$FORGEJO_URL")"
          FEGIES_Q_UUID="$(quoted "$RUNNER_UUID")"
          FEGIES_Q_TOKEN="$(quoted "$RUNNER_TOKEN")"
          FEGIES_Q_CACHE_URL="$(quoted "$CACHE_URL")"
          export FEGIES_Q_URL FEGIES_Q_UUID FEGIES_Q_TOKEN FEGIES_Q_CACHE_URL
          gawk '
            /__FORGEJO_URL__/ {
              i = index($0, "__FORGEJO_URL__")
              print substr($0, 1, i - 1) ENVIRON["FEGIES_Q_URL"] substr($0, i + 15)
              next
            }
            /__RUNNER_UUID__/ {
              i = index($0, "__RUNNER_UUID__")
              print substr($0, 1, i - 1) ENVIRON["FEGIES_Q_UUID"] substr($0, i + 15)
              next
            }
            /__RUNNER_TOKEN__/ {
              i = index($0, "__RUNNER_TOKEN__")
              print substr($0, 1, i - 1) ENVIRON["FEGIES_Q_TOKEN"] substr($0, i + 16)
              next
            }
            /__CACHE_URL__/ {
              i = index($0, "__CACHE_URL__")
              print substr($0, 1, i - 1) ENVIRON["FEGIES_Q_CACHE_URL"] substr($0, i + 15)
              next
            }
            { print }
          ' ${runnerConfigTemplate} > "$config"
          chmod 600 "$config"

          # --- nix.conf (this unit sets NIX_CONF_DIR=/run/fegies-ci/nix-conf) ---
          # Order: attic first (most local), then the fleet nix mirror, then
          # upstream — build outputs resolve to the newest provenance first.
          mkdir -p "$state/nix-conf"
          {
            cat ${nixConfInherited}
            if [ -n "$ATTIC_URL" ]; then
              printf 'substituters = %s ${mirrorUrl} https://cache.nixos.org\n' "$ATTIC_URL"
              printf 'trusted-public-keys = %s ${upstreamCacheKey}\n' "$ATTIC_KEY"
              printf 'post-build-hook = %s\n' "$state/nix-push-hook.sh"
            else
              printf 'substituters = ${mirrorUrl} https://cache.nixos.org\n'
              printf 'trusted-public-keys = ${upstreamCacheKey}\n'
            fi
          } > "$state/nix-conf/nix.conf"
          chmod 600 "$state/nix-conf/nix.conf"

          # The post-build hook wrapper only exists when attic is actually
          # configured (a missing file + missing post-build-hook line are the
          # same no-op condition for nix), and carries the attic env with
          # printf %q-style quoting.
          if [ -n "$ATTIC_URL" ]; then
            {
              echo '#!/run/current-system/sw/bin/bash'
              echo "set -uo pipefail"
              printf 'FEGIES_ATTIC_CACHE=%q\n' "$ATTIC_NAME"
              printf 'FEGIES_ATTIC_SERVER_URL=%q\n' "$ATTIC_SERVER_URL"
              printf 'FEGIES_ATTIC_TOKEN=%q\n' "$ATTIC_TOKEN"
              echo 'export FEGIES_ATTIC_CACHE FEGIES_ATTIC_SERVER_URL FEGIES_ATTIC_TOKEN'
              echo "exec ${pushHookScript}"
            } > "$state/nix-push-hook.sh"
            chmod 700 "$state/nix-push-hook.sh"
          fi

          set +e
          # --wait: poll until a job is assigned (or, with HANDLE present, a
          # specific job attempt requested). A handle from the seed is passed
          # as `--handle <h>`; when missing/empty ONLY the legacy `--wait`
          # form is used (never `--handle ""`). Idle slots are eventually
          # recycled by the pool's RuntimeMaxSec.
          if [ -n "$HANDLE" ]; then
            ${lib.getExe cfg.package} one-job --handle "$HANDLE" --wait --config "$config"
          else
            ${lib.getExe cfg.package} one-job --wait --config "$config"
          fi
          rc=$?
          set -e

          # One job done (or failed) — the ephemeral runner is gone either way.
          systemctl --no-block poweroff || true
          exit $rc
        '';
        # Waiting for a job to be offered must not look like a hang.
        TimeoutStartSec = "0";
        RuntimeDirectory = "fegies-ci";
        # Everything under /run/fegies-ci carries seed secrets (runner token,
        # cache HMAC, attic JWT): keep the dir and every file 0700/0600 from
        # creation.
        RuntimeDirectoryMode = "0700";
        UMask = "0077";
        # Belt-and-braces poweroff: ExecStopPost runs even when the runner
        # script itself fails early (e.g. missing fw_cfg seed) — otherwise the
        # slot VM hangs until the host's RuntimeMaxSec kills it.
        ExecStopPost = "${pkgs.systemd}/bin/systemctl --no-block poweroff";
      };
    };
  };
}
