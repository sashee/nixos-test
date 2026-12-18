# An rpi test node that boots the way the Pi does, as far as the update process can tell.
#
# On the Pi, hosts/rpi5/boot-hardware.nix turns the U-Boot boot-state machine on, and with it
# the update process changes shape: the gate (ExecCondition) and the install step run, not
# nixos-rebuild, and the reboot rule compares against /boot/normal. Only mkRpi5 composes that
# file, so a test node is on the nixos-rebuild path unless it imports this. For the checks
# whose subject is the update process (tests/auto-upgrade-*.nix,
# tests/nix-gc-upgrade-exclusion.nix).
#
# What it adds is what the card would give the system, nothing of the test's own:
#   - the U-Boot environment as the image lays it down: a disk with the env copies at 8 and
#     24 MiB, disarmed. snapshot=on, so the read-only store file backs it and writes last
#     until QEMU exits (env persistence across boots is tests/rpi-boot-trial.nix's);
#   - the image's /boot: both links at the booted generation;
#   - a stand-in /etc/nixos flake whose toplevel is just enough of a system for the install
#     step (init and extlinux.conf), so the update runs end to end without building a NixOS.
#     A test that brings its own flake overwrites it.
{ envImage }:
{ config, lib, pkgs, ... }:
let
  envDisk = pkgs.runCommand "uboot-env-disk" { } ''
    truncate -s 32M $out
    dd if=${envImage} of=$out bs=1M seek=8 conv=notrunc status=none
    dd if=${envImage} of=$out bs=1M seek=24 conv=notrunc status=none
  '';
  flakeAttr = lib.last (lib.splitString "#" config.common.autoUpgrade.flake);
  standInFlake = pkgs.writeText "flake.nix" ''
    {
      inputs.common.url = "path:/etc/common-src";
      outputs = { self, common }: {
        nixosConfigurations."${flakeAttr}".config.system.build.toplevel = derivation {
          name = "stand-in-update-system";
          system = "${pkgs.stdenv.hostPlatform.system}";
          builder = "${pkgs.bash}/bin/bash";
          args = [ "-c" "${pkgs.coreutils}/bin/mkdir $out; echo '#!/bin/sh' > $out/init; echo LABEL $out > $out/extlinux.conf" ];
        };
      };
    }
  '';
in
{
  common.rpiBootloader = {
    enable = true;
    envDevice = "/dev/disk/by-id/virtio-ubootenv";
  };

  virtualisation.qemu.options = [
    "-drive file=${envDisk},format=raw,if=none,id=ubootenv,snapshot=on"
    "-device virtio-blk-pci,drive=ubootenv,serial=ubootenv"
  ];

  systemd.services.rpi-test-card-state = {
    description = "Test stand-in for what the card image carries: /boot links, /etc/nixos";
    wantedBy = [ "multi-user.target" ];
    after = [ "local-fs.target" ];
    before = [ "rpi-boot-detect-failure.service" "nixos-upgrade.service" ];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
    };
    path = [ pkgs.coreutils ];
    script = ''
      if [ ! -e /boot/normal ]; then
        booted="$(readlink -f /run/booted-system)"
        mkdir -p /boot
        ln -s "$booted" /boot/normal
        ln -s "$booted" /boot/fallback
        sync -f /boot
      fi
      if [ ! -e /etc/nixos/flake.nix ]; then
        mkdir -p /etc/nixos /etc/common-src
        printf '{ outputs = _: { }; }\n' > /etc/common-src/flake.nix
        install -m 0644 ${standInFlake} /etc/nixos/flake.nix
      fi
    '';
  };

  # The stand-in flake is text, so its builder paths carry no string context: they must be
  # in the guest store, and the sandbox would not bind-mount them (as in
  # tests/auto-upgrade-prebuild.nix). No substituters: the VM has no network.
  virtualisation.additionalPaths = [ pkgs.bash pkgs.coreutils ];
  nix.settings.sandbox = lib.mkForce false;
  nix.settings.substituters = lib.mkForce [ ];
}
