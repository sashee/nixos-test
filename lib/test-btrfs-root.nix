{ lib, ... }:

# A VM test node with its root on btrfs, laid out like the deployed roots
# (spec/features/partitions/main.md) where it matters to a test: /home is a subvolume of its own,
# nested in the root's. QEMU's default root is ext4, which restic backups cannot run on, as they
# read a btrfs snapshot (modules/restic.nix).
#
# The disk starts out empty and the initrd formats it on the first boot, so unlike an image the test
# driver makes this needs nothing in the test script. It survives machine.crash().
{
  virtualisation.useDefaultFilesystems = false;
  virtualisation.diskSize = lib.mkDefault 4096;
  virtualisation.fileSystems."/" = {
    # The root disk by its serial: rootDevice's default goes by a label, which mkfs is not given.
    device = "/dev/disk/by-id/virtio-root";
    fsType = "btrfs";
    autoFormat = true;
    options = [ "noatime" "compress=zstd" ];
  };

  # Before the activation script creates the users' home directories, which would make it a plain
  # directory.
  boot.initrd.systemd.services.test-home-subvolume = {
    description = "Create /home as a btrfs subvolume (test only)";
    requiredBy = [ "initrd-root-fs.target" ];
    before = [ "initrd-root-fs.target" ];
    after = [ "sysroot.mount" ];
    unitConfig = {
      DefaultDependencies = false;
      RequiresMountsFor = "/sysroot";
      ConditionPathExists = "!/sysroot/home";
    };
    serviceConfig = {
      Type = "oneshot";
      ExecStart = "/bin/btrfs subvolume create /sysroot/home";
    };
  };
}
