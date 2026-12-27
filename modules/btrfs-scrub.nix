{ config, lib, pkgs, ... }:

# spec/features/partitions/main.md, "Periodic scrubbing": every block of the root filesystem is
# read back and checked against its checksum about once a week. Normal reads only check what
# something happens to read; this catches the cold data -- old store paths, the fallback
# generation, the boot files -- before it is needed.
#
# A weekly calendar timer would not do: a scrub is cancelled by every shutdown, and on the
# laptop's HDD one pass can take longer than a session. So the timer only asks daily, and the
# service decides:
#
#   * `btrfs scrub resume` first. btrfs-progs keeps the position of an interrupted scrub in
#     /var/lib/btrfs/scrub.status.<uuid> (written every 5 s), and resumes from there whether the
#     scrub was cancelled by a stop or cut off by a power loss. Exit 2 means there is nothing to
#     resume: the last scrub finished (not cancelled), or there never was one.
#   * Only then the age check. After exit 2 the status file's last record is a finished pass,
#     and progs rewrites the file at the end of a pass and never on a read, so its mtime is when
#     that pass finished. A resumed pass's own t_start stays the original start, which is why
#     the mtime and not the record is the clock.
#
# Exit codes pass through: `resume` and `start` exit 3 when the scrub found uncorrectable
# errors, which fails the unit. The next day's run then finds a finished pass and skips it, so a
# damaged disk is not re-read every day.
let
  cfg = config.common.btrfsScrub;
  sevenDays = 7 * 24 * 60 * 60;
in
{
  options.common.btrfsScrub.enable = lib.mkOption {
    type = lib.types.bool;
    # Derived, not set per host: every deployed root is btrfs (the Pi's in
    # hosts/rpi5/boot-hardware.nix, the laptops' in their on-device hardware configuration),
    # while VM test nodes keep QEMU's ext4 root -- where the scrub would fail -- unless the test
    # gives them a btrfs one.
    default = (config.fileSystems."/".fsType or null) == "btrfs";
    defaultText = lib.literalExpression ''config.fileSystems."/".fsType == "btrfs"'';
    description = "Whether to scrub the root btrfs filesystem periodically.";
  };

  config = lib.mkIf cfg.enable {
    systemd.services.btrfs-scrub = {
      description = "Scrub the root btrfs filesystem";
      documentation = [ "man:btrfs-scrub(8)" ];
      path = [ pkgs.btrfs-progs pkgs.coreutils pkgs.util-linux ];
      serviceConfig = {
        # Not oneshot: a oneshot is still starting while its ExecStart runs, and stopping a unit
        # that is starting skips ExecStop -- the scrub would never be cancelled.
        Type = "simple";
        IOSchedulingClass = "idle";
        # btrfs-progs cancels its scrub on SIGINT only. Without this, a stop's SIGTERM leaves the
        # kernel scrubbing (it ignores signals before 6.19) and shutdown waits for it.
        ExecStop = pkgs.writeShellScript "btrfs-scrub-cancel" ''
          # systemd also runs ExecStop after the scrub has ended on its own; $MAINPID is only
          # set while the main process lives, so a scrub started by hand is not cancelled then.
          [ -n "''${MAINPID:-}" ] || exit 0
          # Until the main process is gone: systemd kills whatever is left the moment this
          # returns, and btrfs-progs writes the cancelled scrub's position to its status file
          # only on its way out (the laptop VM test lost that record to the kill). Repeated,
          # because a stop can land between the resume and the start; a cancel with nothing
          # running just fails.
          while kill -0 "$MAINPID" 2>/dev/null; do
            ${lib.getExe pkgs.btrfs-progs} scrub cancel / >/dev/null 2>&1 || true
            ${pkgs.coreutils}/bin/sleep 0.2
          done
        '';
      };
      script = ''
        rc=0
        btrfs scrub resume -B / || rc=$?
        case "$rc" in
          0) exit 0 ;;
          2) ;;
          *) exit "$rc" ;;
        esac

        status_file=/var/lib/btrfs/scrub.status.$(findmnt -no UUID /)
        if [ -e "$status_file" ]; then
          age=$(( $(date +%s) - $(stat -c %Y "$status_file") ))
          if [ "$age" -le ${toString sevenDays} ]; then
            echo "the last scrub finished $(( age / 3600 )) hours ago, within 7 days: nothing to do"
            exit 0
          fi
        fi
        exec btrfs scrub start -B /
      '';
    };

    systemd.timers.btrfs-scrub = {
      description = "Scrub the root btrfs filesystem";
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnBootSec = "30min";
        OnUnitActiveSec = "24h";
      };
    };
  };
}
