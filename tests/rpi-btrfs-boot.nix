# The rpi system booting from the card's btrfs the way the Pi will (spec/features/partitions/
# main.md, spec/features/rpi/rpi-bootloader.md): the Pi's own kernel and the initrd
# hosts/rpi5/boot-hardware.nix builds -- its module list, with the allow-missing module
# closure that would drop a missing module silently -- mount the main partition of a card
# image from the real builder, with the deployed mount options, and the system comes up on it.
# Nothing else boots a btrfs root with this kernel before the card does.
#
# The card is the node's only disk, as on the Pi: the root is its second partition and the
# U-Boot environment its first 32 MiB. Only the device names differ -- QEMU has no
# platform-1000fff000.mmc -- so the root's fsType and options are taken from the deployed
# config (tests/rpi-boot-deployed.nix holds those to the spec) and only the device is replaced.
# The kernel and initrd are loaded by QEMU rather than U-Boot (tests/rpi-uboot-raspi4b covers
# that hop), and the nix store is the test's own, mounted over the card's /nix/store.
#
# The card's other partition is here with the real files on it, so this is also where the boot
# partition check runs with the deployed hashes, next to a root filesystem on the same disk, and
# where the system boots from a card whose primary partition table is gone.
{ nixpkgs, pkgs, machineModule, bootHardwareModules, stateVersion, card, rootFileSystem, globalTimeout ? 1800 }:

nixpkgs.lib.nixos.runTest {
  name = "rpi-btrfs-boot";
  hostPkgs = pkgs;
  inherit globalTimeout;
  # boot-hardware.nix sets nixpkgs.overlays (the initrd's allow-missing module closure).
  node.pkgsReadOnly = false;

  nodes.machine = { lib, ... }: {
    imports = [ machineModule ] ++ bootHardwareModules;

    # The card's GUIDs, label and btrfs UUID are derived from it, and the reclaim settings
    # service finds the filesystem by that UUID.
    networking.hostName = card.hostname;
    system.stateVersion = stateVersion;
    common.rpi5Hardware = {
      wifiMac = "02:00:00:00:00:01";
      bluetoothMac = "02:00:00:00:00:02";
    };

    virtualisation.diskImage = null;
    virtualisation.useDefaultFilesystems = false;
    virtualisation.fileSystems."/" = {
      device = "/dev/disk/by-id/virtio-card-part2";
      inherit (rootFileSystem) fsType options;
    };
    common.rpiBootloader.envDevice = "/dev/disk/by-id/virtio-card";
    virtualisation.qemu.options = [
      "-drive file=$SHARED_DIR/card.img,format=raw,if=none,id=card"
      "-device virtio-blk-pci,drive=card,serial=card"
    ];
  };

  testScript = ''
    import subprocess

    # The test driver's PATH has no zstd, and a plain pipe would hide that behind dd's success.
    card = machine.shared_dir / "card.img"
    subprocess.run(["${pkgs.bash}/bin/bash", "-euo", "pipefail", "-c",
                    f"${pkgs.zstd}/bin/zstdcat ${card} | dd of={card} bs=4M iflag=fullblock conv=sparse status=none"],
                   check=True)
    assert card.stat().st_size > 96 * 1024 * 1024, f"the card image is {card.stat().st_size} bytes"

    machine.start()
    machine.wait_for_unit("multi-user.target")

    with subtest("the initrd loaded btrfs and mounted the card's main partition as /"):
        machine.succeed("grep -q '^btrfs ' /proc/modules")
        assert machine.succeed("findmnt -no FSTYPE /").strip() == "btrfs"
        source = machine.succeed("findmnt -no SOURCE /").strip()
        assert source.startswith(machine.succeed("readlink -f /dev/disk/by-id/virtio-card-part2").strip()), source
        machine.succeed("grep -qw bcm2835_wdt.nowayout=1 /proc/cmdline")

    with subtest("mounted with the deployed options, on the default subvolume @"):
        options = machine.succeed("findmnt -no OPTIONS /").strip().split(",")
        print(f"/ is mounted with {options}")
        for want in ("noatime", "discard=async", "subvol=/@"):
            assert want in options, (want, options)
        assert any(o.startswith("compress=zstd") for o in options), options
        assert "ID 256 " in machine.succeed("btrfs subvolume get-default /"), "@ is not the default"

    with subtest("@/nix, @/home and @/swap are nested subvolumes"):
        for path in ("/nix", "/home", "/swap"):
            inode = machine.succeed(f"stat -c %i {path}").strip()
            assert inode == "256", f"{path} is not a subvolume root (inode {inode})"
        # Paths are relative to their parent: @ at the top (5), the rest inside @. (systemd's
        # tmpfiles adds more at runtime -- /srv, /var/lib/machines -- which is fine.)
        listing = machine.succeed("btrfs subvolume list /")
        subvols = {}
        for line in listing.splitlines():
            words = line.split()
            subvols[words[-1]] = (words[1], words[6])  # path -> (id, parent id)
        assert subvols.get("@") == ("256", "5"), listing
        for name in ("nix", "home", "swap"):
            assert name in subvols and subvols[name][1] == "256", (name, listing)

    with subtest("the reclaim settings landed on this filesystem"):
        uuid = machine.succeed("findmnt -no UUID /").strip()
        result = machine.succeed("systemctl show -p Result --value btrfs-reclaim-settings.service").strip()
        assert result == "success", result
        for knob in ("dynamic_reclaim", "periodic_reclaim"):
            value = machine.succeed(f"cat /sys/fs/btrfs/{uuid}/allocation/data/{knob}").strip()
            assert value == "1", f"{knob} = {value}"

    with subtest("the FAT partition is not mounted"):
        part1 = machine.succeed("readlink -f /dev/disk/by-id/virtio-card-part1").strip()
        machine.fail(f"findmnt -rn -S {part1}")
        machine.fail("findmnt -rn -t vfat")

    with subtest("the card's own files are root's, and the environment reads"):
        owners = machine.succeed("stat -c '%n %U:%G' /boot/normal /boot/fallback /etc/NIXOS /home /swap")
        assert all(line.endswith(" root:root") for line in owners.strip().splitlines()), owners
        assert machine.succeed("rpi-boot-env -n bootcount").strip() == "0"
        assert machine.succeed("rpi-boot-env -n upgrade_available").strip() == "0"

    with subtest("the boot partition check accepts the card, and sees damage done under the running system"):
        machine.succeed("boot-partition-check")

        def signature(data):
            """The MBR's last two bytes, changed on the card itself: the guest's cache keeps the old."""
            with open(card, "r+b") as f:
                f.seek(0x1FE)
                f.write(data)

        def cached_signature():
            return machine.succeed("dd if=/dev/disk/by-id/virtio-card bs=512 count=1 status=none"
                                   " | tail -c 2 | od -An -tx1").split()

        assert cached_signature() == ["55", "aa"]
        signature(b"\0\0")
        assert cached_signature() == ["55", "aa"], "the card's first sector is not cached"
        status, out = machine.execute("boot-partition-check")
        assert (status, out.strip()) == (1, "MBR: the signature is missing"), (status, out)
        signature(b"\x55\xaa")
        machine.succeed("boot-partition-check")

    with subtest("the system boots from the backup GPT when the MBR and the primary GPT are gone"):
        machine.shutdown()
        with open(card, "r+b") as f:
            f.write(bytes(34 * 512))
        machine.start()
        machine.wait_for_unit("multi-user.target")
        status, out = machine.execute("boot-partition-check")
        assert status == 1 and "GPT: the primary header does not match its checksum" in out, (status, out)
  '';
}
