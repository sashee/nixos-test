# The hashes spec/features/rpi/rpi-bootloader.md gives, by name: one per
# `* name (`sha256-...`)` bullet -- the files of the FAT partition -- plus
# "pre-first-partition", the card's 1 MiB to 32 MiB as the image lays it down.
#
# Read from the spec at evaluation, so what builds the files (packages/rpi-boot-fat) and what
# checks the card (modules/rpi-bootloader.nix) cannot expect different bytes.
{ lib }:
specFile:
let
  lines = lib.splitString "\n" (builtins.readFile specFile);
  fileHash = l: builtins.match "[[:space:]]*\\* ([A-Za-z0-9._,-]+) \\(`(sha256-[A-Za-z0-9+/=]+)`\\).*" l;
  regionHash = l: builtins.match "\\* the hash from 1MiB to 32MiB: `(sha256-[A-Za-z0-9+/=]+)`.*" l;
in
builtins.listToAttrs (lib.concatMap
  (l:
    let f = fileHash l; r = regionHash l; in
    if f != null then [ (lib.nameValuePair (builtins.elemAt f 0) (builtins.elemAt f 1)) ]
    else if r != null then [ (lib.nameValuePair "pre-first-partition" (builtins.head r)) ]
    else [ ])
  lines)
