{ nixpkgs, pkgs, stateVersion, machineModule }:

# spec/anya-feher-laptop.md: "all drives are opened with discard allowed" -- fstrim otherwise
# can't work (modules/luks-allow-discards.nix).
#
# The subject is a default that has to reach a LUKS device this repo never names: on the laptop
# the device is declared in the on-device hardware-configuration.nix. So the node declares one in
# a module of its own, under a name none of the repo's modules mention, and the test checks the
# kernel's view of the opened volume -- not the option value.
#
# The volume is formatted on the host side before the VM starts (cryptsetup works on an image
# file without privileges), so the initrd opens it on the first and only boot.
let
  uuid = "3a1d6a8e-0b6c-4c1e-9f1e-6d2b9b6f7c01";
  # Not a secret: it unlocks a throwaway image. A key file rather than a typed passphrase, so
  # nothing has to be answered at an initrd prompt.
  key = pkgs.writeText "luks-discards-test.key" "not-a-secret";
in
nixpkgs.lib.nixos.runTest {
  name = "luks-discards";
  hostPkgs = pkgs;

  nodes.machine = { lib, ... }: {
    imports = [ machineModule ];
    networking.hostName = "luks-discards";
    system.stateVersion = stateVersion;

    # Stand-in for hardware-configuration.nix. mkVMOverride because qemu-vm itself clears
    # boot.initrd.luks.devices at that priority; the definition still goes through the same
    # option type, which is where the default lives.
    boot.initrd.luks.devices = lib.mkVMOverride {
      hwcrypt = {
        device = "/dev/disk/by-uuid/${uuid}";
        keyFile = "/luks-discards-test.key";
      };
    };
    # Not boot.initrd.secrets: secrets are appended by the bootloader, and a test VM boots its
    # kernel directly. And not boot.initrd.extraFiles: the host uses the systemd initrd, which
    # ignores it -- the key is missing and the boot waits at a passphrase prompt.
    boot.initrd.systemd.contents."/luks-discards-test.key".source = key;

    # The disk has to accept discards itself (QEMU passes them on only with discard=unmap),
    # otherwise dm-crypt has nothing to forward them to and the checks below prove nothing.
    # $(pwd) is the machine's state directory, where the test script puts the image.
    virtualisation.qemu.options = [
      "-drive if=none,id=luks,format=raw,discard=unmap,file=$(pwd)/luks.img"
      "-device virtio-blk-pci,drive=luks,serial=luks"
    ];
  };

  testScript = ''
    import subprocess

    img = machine.state_dir / "luks.img"
    with open(img, "wb") as f:
        f.truncate(64 * 1024 * 1024)
    subprocess.run(
        [
            "${pkgs.cryptsetup}/bin/cryptsetup", "luksFormat", "--batch-mode",
            "--type", "luks2", "--uuid", "${uuid}",
            # Fast key derivation: this image guards nothing, and the boot has to open it.
            "--pbkdf", "pbkdf2", "--pbkdf-force-iterations", "1000",
            # No /run/cryptsetup lock directory in the build sandbox.
            "--disable-locks",
            "--key-file", "${key}", str(img),
        ],
        check=True,
    )

    machine.start()
    machine.wait_for_unit("multi-user.target")

    with subtest("the volume is opened with discards allowed"):
        # The kernel's own table for the mapping: allow_discards is the dm-crypt flag that
        # --allow-discards sets, so this is the setting as it took effect, not as configured.
        table = machine.succeed("dmsetup table hwcrypt")
        assert "allow_discards" in table, table

    with subtest("fstrim reaches the disk through the encryption layer"):
        # Without the flag the mapping reports 0 here, and fstrim --quiet-unsupported -- the
        # weekly timer and the after-GC trim -- skips the filesystem without a word.
        dm = machine.succeed("basename $(readlink -f /dev/mapper/hwcrypt)").strip()
        max_bytes = int(machine.succeed(f"cat /sys/block/{dm}/queue/discard_max_bytes"))
        assert max_bytes > 0, f"{dm} accepts no discards"

        machine.succeed(
            "mkfs.ext4 -q /dev/mapper/hwcrypt",
            "mkdir -p /mnt/hw",
            "mount /dev/mapper/hwcrypt /mnt/hw",
        )
        out = machine.succeed("fstrim -v /mnt/hw").strip()
        assert out.startswith("/mnt/hw: ") and "trimmed" in out and " 0 B " not in out, out
  '';
}
