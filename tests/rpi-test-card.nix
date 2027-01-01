# A small card image from the real builder (lib/rpi-image.nix) for the real hostname -- so the
# derived GUIDs, labels and UUID are the card's -- with the real FAT files and environment.
# Used by two checks: rpi-image-layout (its layoutCheck, lib/rpi-image-check.nix) and
# rpi-btrfs-boot (tests/rpi-btrfs-boot.nix boots the rpi system from it); and, smaller and with
# stand-ins for the FAT files, by the nodes tests/rpi-boot-card.nix is for.
#
# Only the generation is a stand-in: the shape of a toplevel (kernel, initrd, dtbs, init and
# the extlinux.conf the real module writes) plus a real closure behind it, so the store copy,
# the nix database and the links are exercised without building a NixOS. The size is small
# for the same reason; the builder asserts the real one (at most 28 GiB, 15 GiB free) at eval
# and build time. The FAT carries u-boot.bin, so this builds where aarch64 builds (the rpi5
# set; on the laptop, binfmt).
{ pkgs, fat, hostname ? "nixos-rpi5", mainSizeMiB ? 512, compress ? true }:
let
  extlinux = import ../lib/rpi-extlinux.nix { inherit (pkgs) lib; };
  generation = pkgs.runCommand "stand-in-generation" { } ''
    mkdir -p $out/dtbs/broadcom
    echo kernel > $out/kernel
    echo initrd > $out/initrd
    echo "#!/bin/sh" > $out/init
    ln -s ${pkgs.hello} $out/sw
    ${extlinux { kernelParams = [ "console=ttyAMA10,115200" ]; }}
  '';
  image = import ../lib/rpi-image.nix {
    inherit pkgs fat hostname mainSizeMiB compress;
    toplevel = generation;
    minFreeMiB = 64;
  };
in
image
