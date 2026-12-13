# Build-time guard: every firmware file listed in a checked-in file is in the system's
# firmware directory -- hardware.firmware, which the system links as
# /run/current-system/firmware. Wired into system.checks like required-kernel-modules.nix,
# so a generation that lost a file the hardware loads fails to BUILD, instead of the nightly
# auto-upgrade rebooting into a radio that never comes up.
#
# Each line lists alternatives separated by whitespace; at least one of them has to be
# present. A name counts in any form the kernel's loader accepts: as-is, `.zst` or `.xz`
# (hardware.firmwareCompression decides which one the directory actually holds).
{ config, lib, pkgs, ... }:
let
  cfg = config.common.requiredFirmware;
  entries = import ../lib/requirement-list.nix { inherit lib; } cfg.file;
  check = pkgs.runCommand "required-firmware-check"
    {
      firmwareDir = "${config.hardware.firmware}/lib/firmware";
      listFile = cfg.file;
    } ''
    # present NAME...: whether any NAME exists, compressed or not. -e follows symlinks, so a
    # link whose target was dropped counts as missing.
    present() {
      local name f
      for name in "$@"; do
        for f in "$name" "$name.zst" "$name.xz"; do
          [ -e "$firmwareDir/$f" ] && return 0
        done
      done
      return 1
    }
    fail=0
    ${lib.concatMapStrings (alternatives: ''
      if ! present ${lib.escapeShellArgs alternatives}; then
        echo "MISSING required firmware (any of):" ${lib.escapeShellArgs alternatives} >&2
        fail=1
      fi
    '') entries}
    if [ "$fail" -ne 0 ]; then
      echo "required-firmware: no alternative of the entries above is in $firmwareDir" >&2
      echo "List file: $listFile" >&2
      exit 1
    fi
    touch $out
  '';
in
{
  options.common.requiredFirmware = {
    enable = lib.mkEnableOption
      "build-time check that all required firmware files are in the system's firmware directory";
    file = lib.mkOption {
      type = lib.types.path;
      description = ''
        File of required firmware paths relative to the firmware directory, one entry per
        line. The whitespace-separated names on a line are alternatives: at least one has to
        be present. Blank lines and `#` comments are allowed.
      '';
    };
  };

  config = lib.mkIf cfg.enable {
    system.checks = [ check ];
    # Exposed so the flake can run the same derivation as a CI check.
    system.build.requiredFirmwareCheck = check;
  };
}
