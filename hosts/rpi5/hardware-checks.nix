# The rpi5's checked requirements that only the real image can carry: the firmware files and
# the device tree (spec/rpi-features.md, "Checked requirements"). The kernel-module half is
# in configuration.nix (common.requiredKernelModules), because every aarch64 test node boots
# the same kernel and so can carry it too.
#
# Composed by mkRpi5 only, NOT imported by configuration.nix. The brcm firmware comes from
# hardware.enableRedistributableFirmware in ./boot-hardware.nix, which only mkRpi5 composes,
# so on a test node (rpiNodeBase, the rpi5-x86 variant) the firmware check would fail the
# node's toplevel build. The device tree check would pass on the aarch64
# nodes, since they boot the same kernel's dtbs, but there it would check a DTB the VM never
# loads (QEMU virt generates its own). So it stays here with the firmware one.
{ ... }:
{
  imports = [
    ../../modules/required-firmware.nix
    ../../modules/required-device-tree.nix
  ];

  common.requiredFirmware = {
    enable = true;
    file = ../../spec/features/rpi/required-firmware.txt;
  };

  common.requiredDeviceTree = {
    enable = true;
    file = ../../spec/features/rpi/required-device-tree.txt;
    # The DTBs FDTDIR serves. U-Boot picks one by board revision (rev 0 -> bcm2712-rpi-5-b,
    # rev 1 / D0 -> bcm2712-d-rpi-5-b), the same names as on the FAT partition, so both must
    # pass.
    dtbs = [ "broadcom/bcm2712-rpi-5-b.dtb" "broadcom/bcm2712-d-rpi-5-b.dtb" ];
  };
}
