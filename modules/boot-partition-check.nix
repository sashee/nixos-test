{ config, lib, pkgs, ... }:

# spec/features/system/checking-boot-partition.md: one command that says whether the partition
# table and the boot partition are intact. Nothing runs it from here. Its users are
#
#   * the auto-upgrade, which does not reboot into a new generation when it fails
#     (common.autoUpgrade.rebootCheck),
#   * the healthcheck (common.monitoring.bootPartition),
#   * the system.boot_partition_check measurement (common.systemMetrics.bootPartition), and
#   * whoever has just changed the partition by hand: it is on PATH.
#
# It needs root: it reads the raw devices, and drops their caches first.
let
  cfg = config.common.bootPartitionCheck;
  settings = (pkgs.formats.json { }).generate "boot-partition-check.json" {
    inherit (cfg) disk partition files completeFileList;
  };
in
{
  options.common.bootPartitionCheck = {
    enable = lib.mkEnableOption "the boot partition check";

    disk = lib.mkOption {
      type = lib.types.str;
      example = "/dev/disk/by-path/platform-1000fff000.mmc";
      description = "The disk the host boots from, whose MBR and GPT are checked.";
    };

    partition = lib.mkOption {
      type = lib.types.str;
      default = "${cfg.disk}-part1";
      defaultText = lib.literalExpression ''"''${config.common.bootPartitionCheck.disk}-part1"'';
      description = "The FAT partition on it that the firmware reads.";
    };

    files = lib.mkOption {
      type = lib.types.attrsOf lib.types.str;
      example = { "config.txt" = "sha256-RnP0ySKil8KL1a9jIws9bwjdAfqfnPTGRy7OJdXi720="; };
      description = "The files that have to be on the partition, with their SRI SHA-256 hashes.";
    };

    completeFileList = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = "Whether `files` is everything there is, so that any other file is a failure.";
    };

    command = lib.mkOption {
      type = lib.types.package;
      readOnly = true;
      default = pkgs.writeShellApplication {
        name = "boot-partition-check";
        text = ''
          exec ${lib.getExe (pkgs.callPackage ../packages/boot-partition-check/package.nix { })} ${settings}
        '';
      };
      defaultText = lib.literalMD "the check, with this host's settings";
      description = ''
        Exits 0 if the boot partition is valid. Otherwise prints what is wrong, one problem a
        line, and exits 1.
      '';
    };
  };

  config = lib.mkIf cfg.enable {
    environment.systemPackages = [ cfg.command ];
  };
}
