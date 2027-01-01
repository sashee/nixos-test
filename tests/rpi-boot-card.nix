# The card for the rpi test nodes that boot QEMU's disk but need the Pi's card next to it: the
# U-Boot environment and the boot partition (spec/features/system/checking-boot-partition.md).
#
# From the real builder (./rpi-test-card.nix), so the partition table and the FAT are what it puts
# on a card. The files on the FAT have the real names and other contents: u-boot.bin takes an
# aarch64 build, which the x86 nodes would otherwise wait for. tests/rpi-btrfs-boot.nix holds the
# real files to the deployed hashes.
#
#   image -- the raw disk image
#   files -- common.bootPartitionCheck.files for it
{ pkgs, fat }:
let
  inherit (pkgs) lib;
  contents = lib.genAttrs fat.fatFileNames (name: "stand-in for ${name}\n");
in
{
  image = import ./rpi-test-card.nix {
    inherit pkgs;
    fat = fat // { fatFiles = pkgs.linkFarm "stand-in-fat-files" (lib.mapAttrs pkgs.writeText contents); };
    # Room for the stand-in generation's closure; a node would only wait for more.
    mainSizeMiB = 256;
    compress = false;
  };
  files = lib.mapAttrs
    (_: content: builtins.convertHash {
      hash = builtins.hashString "sha256" content;
      hashAlgo = "sha256";
      toHashFormat = "sri";
    })
    contents;
}
