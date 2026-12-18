# A card image from ./rpi-image.nix against the spec, read the way the card will hold it --
# nothing mounted, nothing booted: the partition table (sfdisk), the bytes before the first
# partition, the FAT (mtools, fsck.fat), and the btrfs (dump-super, dump-tree, restore).
# spec/features/rpi/rpi-bootloader.md ("Partitions", "Pre-first partition", "FAT partition",
# "main partition"), spec/features/partitions/main.md, spec/rpi-features.md ("Partitions").
#
# The expectations come from the spec, not from the builder: the derived GUIDs are recomputed
# from the spec's rule (independently of lib/rpi-boot-ids.nix), and the FAT files, their hashes
# and the 1-32 MiB hash are the ones the spec states (parsed from it by packages/rpi-boot-fat).
# What the spec leaves to the image's parameters -- its generations, minimum free space -- is
# read from the image's passthru.
#
# Reachable as `<image>.layoutCheck`: tests/rpi-image-layout.nix runs it in CI on a small image,
# and `(lib.images.rpi5 { ... }).layoutCheck` runs it on a real card image.
{ pkgs, image }:
let
  inherit (image) toplevel normal fallback hostname minFreeMiB fat;
  closure = pkgs.closureInfo { rootPaths = [ toplevel normal fallback ]; };
  expected = pkgs.writeText "rpi-image-expected.json" (builtins.toJSON {
    inherit hostname minFreeMiB;
    toplevel = "${toplevel}";
    normal = "${normal}";
    fallback = "${fallback}";
    fatFiles = removeAttrs fat.specHashes [ "pre-first-partition" ];
    preFirstPartition = fat.specHashes."pre-first-partition";
  });
in
pkgs.runCommand "${image.name}-layout-check" {
  nativeBuildInputs = with pkgs; [
    python3 zstd util-linux btrfs-progs mtools dosfstools ubootTools coreutils
  ];
} ''
  python3 ${./rpi-image-check.py} ${image} ${expected} ${closure}/store-paths
  touch $out
''
