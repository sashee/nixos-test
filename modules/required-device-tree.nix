# Build-time guard: every device tree node listed in a checked-in file exists in the DTBs
# this generation boots, is enabled, and has the given string in its `compatible` list.
# Wired into system.checks like required-kernel-modules.nix, so a kernel or overlay change
# that drops or disables a node the hardware needs fails to BUILD, before the nightly
# auto-upgrade reboots into it.
#
# Reads hardware.deviceTree.package -- the generation's `dtbs`, with any
# hardware.deviceTree.overlays already applied -- because that is what the boot path loads.
# What it cannot see is what is applied after the build: the boot firmware's config.txt
# dtparam/dtoverlay lines and its runtime fixups. A node only those enable cannot be
# required here.
#
# "Enabled" is the device tree spec's: no `status` property, or `okay`/`ok`.
{ config, lib, pkgs, ... }:
let
  cfg = config.common.requiredDeviceTree;
  entries = import ../lib/requirement-list.nix { inherit lib; } cfg.file;
  malformed = builtins.filter (entry: builtins.length entry != 2) entries;
  # Thrown here rather than as `assertions`: CI builds system.build.requiredDeviceTreeCheck
  # directly, and that path never evaluates the toplevel's assertions.
  validEntries =
    lib.throwIfNot config.hardware.deviceTree.enable
      "common.requiredDeviceTree needs hardware.deviceTree.enable: without it the generation has no dtbs to check"
      (lib.throwIf (malformed != [ ])
        "common.requiredDeviceTree: ${toString cfg.file}: every entry has to be `<node path> <compatible>`; malformed: ${builtins.toJSON malformed}"
        entries);
  check = pkgs.runCommand "required-device-tree-check"
    {
      nativeBuildInputs = [ pkgs.buildPackages.dtc ];
      dtbDir = config.hardware.deviceTree.package;
      listFile = cfg.file;
    } ''
    # check_node DTB NODE COMPATIBLE: NODE exists in DTB, is enabled, and lists COMPATIBLE.
    check_node() {
      local dtb=$1 node=$2 want=$3 status c
      if ! fdtget -p "$dtb" "$node" > /dev/null 2>&1; then
        echo "$dtb: MISSING node $node" >&2
        return 1
      fi
      status=$(fdtget -t s -d okay "$dtb" "$node" status)
      case "$status" in
        okay|ok) ;;
        *)
          echo "$dtb: node $node is not enabled (status = $status)" >&2
          return 1
          ;;
      esac
      # Compatible strings contain no whitespace, so word splitting is exact here.
      for c in $(fdtget -t s -d "" "$dtb" "$node" compatible); do
        [ "$c" = "$want" ] && return 0
      done
      echo "$dtb: node $node is not compatible with $want" >&2
      return 1
    }
    fail=0
    for rel in ${lib.escapeShellArgs cfg.dtbs}; do
      dtb=$dtbDir/$rel
      if [ ! -f "$dtb" ]; then
        echo "MISSING device tree file $rel in $dtbDir" >&2
        fail=1
        continue
      fi
      ${lib.concatMapStrings (entry: ''
        check_node "$dtb" ${lib.escapeShellArgs entry} || fail=1
      '') validEntries}
    done
    if [ "$fail" -ne 0 ]; then
      echo "required-device-tree: the nodes above fail the check" >&2
      echo "List file: $listFile" >&2
      exit 1
    fi
    touch $out
  '';
in
{
  options.common.requiredDeviceTree = {
    enable = lib.mkEnableOption
      "build-time check that all required device tree nodes exist, are enabled and are compatible";
    file = lib.mkOption {
      type = lib.types.path;
      description = ''
        File of required device tree nodes, one `<node path> <compatible>` pair per line.
        Blank lines and `#` comments are allowed.
      '';
    };
    dtbs = lib.mkOption {
      type = lib.types.nonEmptyListOf lib.types.str;
      example = [ "broadcom/bcm2712-rpi-5-b.dtb" ];
      description = ''
        The DTB files every entry is checked in, relative to hardware.deviceTree.package.
      '';
    };
  };

  config = lib.mkIf cfg.enable {
    system.checks = [ check ];
    # Exposed so the flake can run the same derivation as a CI check.
    system.build.requiredDeviceTreeCheck = check;
  };
}
