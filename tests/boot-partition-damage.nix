# The boot partition check (packages/boot-partition-check) against a card damaged in every way
# spec/features/system/checking-boot-partition.md names, one at a time: each has to be reported, as
# what it is and as nothing else. And what the spec leaves out has to pass.
#
# No VM: the check takes image files. What only a real block device shows -- a cache hiding the
# damage, and what the host does with the answer -- is tests/boot-partition-check.nix's.
{ pkgs, card, completeFileList }:
let
  config = pkgs.writeText "config.json" (builtins.toJSON {
    inherit (card) files;
    inherit completeFileList;
  });
in
pkgs.runCommand "boot-partition-damage" {
  nativeBuildInputs = [
    (pkgs.callPackage ../packages/boot-partition-check/package.nix { })
    pkgs.python3
    pkgs.util-linux
    pkgs.mtools
    pkgs.dosfstools
  ];
} ''
  python3 ${./boot-partition-damage.py} ${card.image} ${config}
  touch $out
''
