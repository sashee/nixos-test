{ lib, ... }:

# spec/anya-feher-laptop.md: "all drives are opened with discard allowed" -- because fstrim
# otherwise can't work. dm-crypt drops discards unless the volume is opened with
# --allow-discards, and fstrim's --quiet-unsupported then skips the filesystem without a word:
# the weekly timer and the after-GC trim (modules/nix-settings.nix) would both report success
# and trim nothing.
#
# A default on every LUKS device rather than a setting on a named one: the devices are declared
# in the on-device hardware-configuration.nix under a machine-specific name (luks-<uuid>), which
# this repo cannot know. Declaring the option again with an extra submodule merges into
# nixpkgs' own declaration, so the default reaches whatever device the hardware config adds.
# mkDefault, so one device can still opt out.
#
# Trade-off accepted with the spec: someone holding the disk can see which blocks are free --
# not their contents.
{
  options.boot.initrd.luks.devices = lib.mkOption {
    type = lib.types.attrsOf (lib.types.submodule {
      config.allowDiscards = lib.mkDefault true;
    });
  };
}
