{ nixpkgs, pkgs, stateVersion, machineModule, dirtyBytes, dirtyBackgroundBytes
, bluetooth ? true
, journalMaxUse ? null
, emulatedDisks ? true
}:

# The shared System feature (spec/features/system/system.md): zram swap, the
# byte-based dirty-page writeback thresholds, the fstrim timer, and PSI. The zram assertions are
# value-agnostic because the hosts size it differently; the writeback ones are
# not, so the expected values come in as arguments -- the per-host numbers live
# in flake.nix next to the other spec constants (gcOptions, keptAfterGc).
#
# `bluetooth`: whether this node is expected to have it enabled. Same shape and same reason as
# the parameter of the same name in tests/common-desktop.nix -- the hosts disagree (the rpi5
# spec asks for it, anya-feher-laptop's spec asks for it off), so this cannot be a constant.
# The disabled case is asserted by the host's own test, tests/anya-feher-laptop.nix.
#
# `journalMaxUse`: expected SystemMaxUse, or null for "this host does not cap the journal".
# Only the rpi5 spec asks for a cap (its 29 GB SD cannot afford journald's ~10%-of-the-disk
# default), so unlike dirtyBytes this has no laptop counterpart to pass -- hence the default
# rather than a required argument.
#
# `emulatedDisks`: whether to attach the SATA/USB/SD/NVMe disks the IO scheduler rule is
# checked against. Off only for the aarch64 rpi node: it boots the exact Pi kernel, which is
# built for the Pi's own hardware and need not drive these emulated controllers. That node
# still checks what only it can -- that the deployed kernel ships a working BFQ and gives the
# nix slice its weight -- and the rule itself is the same file on every host.
nixpkgs.lib.nixos.runTest {
  name = "system";
  hostPkgs = pkgs;
  # Generous ceiling (not a fixed wait): fine under KVM, but the rpi variant runs
  # under slow TCG emulation on the KVM-less aarch64 CI runner and needs the room.
  globalTimeout = 1800;

  nodes.machine = { ... }: {
    imports = [ machineModule ];

    networking.hostName = "system-test";
    system.stateVersion = stateVersion;

    # One disk on each kind of controller the IO scheduler rule tells apart, backed by QEMU's
    # null driver: no image files, reads return zeroes. SATA (AHCI) and USB both surface as
    # sd*, the SD card as mmcblk*, NVMe as nvme*; the root disk is virtio (vda).
    virtualisation.qemu.options = nixpkgs.lib.optionals emulatedDisks (
      let
        nullDisk = name: "-blockdev driver=null-co,node-name=${name},size=67108864,read-zeroes=on";
      in
      [
        "-device ahci,id=ahci0"
        (nullDisk "sata0")
        "-device ide-hd,drive=sata0,bus=ahci0.0"
        "-device qemu-xhci,id=xhci0"
        (nullDisk "usb0")
        "-device usb-storage,drive=usb0,bus=xhci0.0"
        "-device sdhci-pci"
        (nullDisk "sd0")
        "-device sd-card,drive=sd0"
        (nullDisk "nvme0")
        "-device nvme,drive=nvme0,serial=nvme0"
      ]
    );
  };

  testScript = ''
    machine.wait_for_unit("multi-user.target")

    # zram swap device comes up
    machine.wait_until_succeeds("swapon --show=NAME --noheadings | grep -q zram", timeout=60)
    machine.succeed("test -e /dev/zram0")

    # the setup service completed successfully
    machine.succeed("systemctl show systemd-zram-setup@zram0.service -p Result --value | grep -qx success")

    # default compression algorithm is zstd
    machine.succeed("grep -q '\[zstd\]' /sys/block/zram0/comp_algorithm")

    # device has a nonzero size. Deliberately ratio-agnostic: this test is shared by the
    # laptop variants (memoryPercent 50, the module default) and the rpi one (100, raised
    # after the 2026-07-29 OOM), so it can only assert that sizing happened at all.
    machine.succeed('test "$(cat /sys/block/zram0/disksize)" -gt 0')

    # every sysctl in /etc/sysctl.d applied: systemd-sysctl fails the unit on a
    # key the running kernel rejects, so this catches a knob that went away
    # under us rather than only the two values asserted below.
    machine.succeed("systemctl show systemd-sysctl.service -p Result --value | grep -qx success")

    # the spec'd writeback thresholds are live in the kernel
    assert machine.succeed("cat /proc/sys/vm/dirty_bytes").strip() == "${toString dirtyBytes}"
    assert machine.succeed("cat /proc/sys/vm/dirty_background_bytes").strip() == "${toString dirtyBackgroundBytes}"

    # ... and they are the thresholds actually in force: the kernel zeroes the
    # ratio counterpart of whichever byte knob was written last, so a nonzero
    # ratio here would mean the byte value never took (defaults are 20 and 10).
    assert machine.succeed("cat /proc/sys/vm/dirty_ratio").strip() == "0"
    assert machine.succeed("cat /proc/sys/vm/dirty_background_ratio").strip() == "0"

    # the fstrim timer is enabled. Compared to "enabled" rather than trusting the exit code,
    # which is 0 for "static" too -- a unit nothing pulls in. is-active is the half that says
    # the timer is armed in this boot, not only linked into timers.target.
    assert machine.succeed("systemctl is-enabled fstrim.timer").strip() == "enabled"
    machine.succeed("systemctl is-active fstrim.timer")

    with subtest("PSI is active"):
        # spec/features/system/system.md: the files exist, each with the `some` line every
        # resource has. On the aarch64 node this is the deciding check -- the Pi's kernel is built
        # PSI_DEFAULT_DISABLED, so without the boot parameter there is no /proc/pressure at all.
        # The x86 kernels turn PSI on by default and would pass without it, so the parameter is
        # asserted too: it is what keeps the spec off a kernel config default.
        machine.succeed("grep -qw psi=1 /proc/cmdline")
        for resource in ["cpu", "io", "memory"]:
            machine.succeed(
                "grep -qE '^some avg10=[0-9.]+ avg60=[0-9.]+ avg300=[0-9.]+ total=[0-9]+$' "
                f"/proc/pressure/{resource}"
            )

    with subtest("taint bit E is not set"):
        # spec/features/system/system.md: the modules are signed (kmodigest) and the kernel
        # has their certificates (modules/kernel-module-certificates.nix). The first module that
        # fails to verify sets E. This node boots the generation's $out/kernel directly; that
        # systemd-boot installs the same image is tests/kernel-module-signatures.nix.
        assert machine.succeed("cut -d' ' -f1 /proc/modules").split(), "no modules loaded"
        failures = machine.succeed(
            "journalctl -k -b --no-pager --grep 'module verification failed' --output cat || true"
        ).strip()
        assert not failures, f"module signatures did not verify: {failures}"
        tainted = int(machine.succeed("cat /proc/sys/kernel/tainted"))
        assert tainted & (1 << 13) == 0, f"kernel tainted E (unsigned module): tainted={tainted}"

    with subtest("BFQ is loaded at boot"):
        # Every disk lists the schedulers the kernel has registered, and bfq is a module, so
        # seeing it means it was loaded -- by boot.kernelModules, before anything could ask
        # for it. On the aarch64 node this is also the check that the deployed Pi kernel ships
        # a working BFQ at all.
        machine.succeed("grep -qw bfq /sys/block/vda/queue/scheduler")

    with subtest("the nix slice's IO weight reaches BFQ"):
        # The value BFQ enforces, read from the kernel. systemd writes it when it creates the
        # slice's cgroup, so it reads 20 only if BFQ was already loaded by then -- the
        # ordering modules/io-scheduler.nix loads BFQ at boot for; otherwise BFQ's default of
        # 100 would sit there unnoticed. nix-daemon is socket-activated: start it so the slice
        # has a cgroup.
        machine.succeed("systemctl start nix-daemon.service")
        assert machine.succeed("head -n1 /sys/fs/cgroup/nix.slice/io.bfq.weight").strip() == "default 20"
    ${nixpkgs.lib.optionalString emulatedDisks ''
      with subtest("SATA, USB and SD disks use BFQ; NVMe and virtio keep the kernel default"):
          # spec/features/system/system.md, "IO scheduler". The controllers' drivers are
          # modules udev loads in stage 2, so wait for all four disks rather than racing them.
          machine.wait_until_succeeds(
              "test -e /sys/block/mmcblk0 && test -e /sys/block/nvme0n1"
              " && test $(ls -d /sys/block/sd* | wc -l) -eq 2",
              timeout=120,
          )
          machine.succeed("udevadm settle")

          def scheduler(dev):
              return machine.succeed(f"cat /sys/block/{dev}/queue/scheduler").strip()

          def sd_disk_on(bus):
              # SATA and USB both name their disks sd*; the sysfs path says which is which.
              return machine.succeed(
                  "for d in /sys/block/sd*; do"
                  f" case $(readlink -f $d) in */{bus}*) basename $d;; esac;"
                  " done"
              ).strip()

          sata, usb = sd_disk_on("ata"), sd_disk_on("usb")
          assert sata and usb and sata != usb, (sata, usb)
          for dev in [sata, usb, "mmcblk0"]:
              assert "[bfq]" in scheduler(dev), f"{dev}: {scheduler(dev)}"
          for dev in ["nvme0n1", "vda"]:
              assert "[bfq]" not in scheduler(dev), f"{dev}: {scheduler(dev)}"
    ''}
    ${nixpkgs.lib.optionalString (journalMaxUse != null) ''
      # the spec'd journal cap reached the config journald reads
      machine.succeed("grep -qE '^[[:space:]]*SystemMaxUse=${journalMaxUse}[[:space:]]*$' /etc/systemd/journald.conf")

      # ... and journald accepted the key. This is the half that would otherwise go untested:
      # the size actually in force is not exposed anywhere queryable, and systemd's config
      # parser only *warns* on an unrecognised key and carries on, so a typo would leave the
      # journal silently uncapped with a passing grep above.
      machine.fail(
          "journalctl -b -u systemd-journald --no-pager"
          " | grep -qiE 'unknown key|failed to parse|invalid'"
      )

      # journald is up on that config rather than crash-looping on it
      machine.succeed("systemctl is-active systemd-journald.service")
    ''}
    ${nixpkgs.lib.optionalString bluetooth ''
      # BlueZ is installed and bluetoothd is wired up to start.
      machine.succeed("systemctl is-enabled bluetooth.service")

      # powerOnBoot, which is the half that would otherwise go untested: a guest has no radio,
      # so hci0 never appears and "is the adapter powered" is unaskable here. What IS checkable
      # is the setting the nixpkgs module derives from it.
      machine.succeed("grep -qi 'AutoEnable *= *true' /etc/bluetooth/main.conf")
    ''}
  '';
}
