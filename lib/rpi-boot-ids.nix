# The derived identifiers of the rpi bootloader spec (spec/features/rpi/rpi-bootloader.md,
# spec/features/partitions/main.md): every GUID/UUID on the card is
#   sha256 of a name, first 32 hex digits, 13th and 17th digits replaced with `8`
# formatted 8-4-4-4-12. The 13th digit is the UUID version nibble and the 17th the variant
# nibble, so the result is a well-formed version-8 ("custom") RFC 9562 UUID.
#
# Pure data in, data out: the image builder writes these onto the card and the host config
# reads the same values (the btrfs sysfs path needs the filesystem UUID), so neither side can
# drift from the other.
{ lib }:
let
  derive = name:
    let
      h = builtins.substring 0 32 (builtins.hashString "sha256" name);
      # 0-based positions 12 and 16 are the spec's 13th and 17th digits.
      fixed = lib.concatStrings (lib.imap0
        (i: c: if i == 12 || i == 16 then "8" else c)
        (lib.stringToCharacters h));
      part = start: len: builtins.substring start len fixed;
    in
    "${part 0 8}-${part 8 4}-${part 12 4}-${part 16 4}-${part 20 12}";
in
hostname: rec {
  inherit derive;
  diskGuid = derive "${hostname}-partition";
  fatPartitionGuid = derive "${hostname}-partition-fat";
  mainPartitionGuid = derive "${hostname}-partition-main";
  rootLabel = "${hostname}-root";
  rootUuid = derive rootLabel;
}
