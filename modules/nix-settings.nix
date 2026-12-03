{ config, lib, pkgs, ... }:

let
  cfg = config.common.nixSettings;

  # nix-gc must not collect while an upgrade is mid-flight. modules/auto-upgrade.nix builds
  # the new system one derivation per `nix` process and deliberately keeps no GC roots
  # between those invocations, so a concurrent collect deletes outputs from under the loop
  # and the upgrade fails. spec/features/gc.md: "it does not run if the nixos-upgrade script
  # is running".
  #
  # Three systemd details this spelling exists to dodge, all measured on the Pi rather than
  # assumed (see the probe notes in the commit that added this):
  #
  #   * a script, NOT `ExecCondition=! systemctl ...`. A leading `!` in an Exec* line is
  #     systemd's *privilege* prefix, not shell negation, so that spelling silently inverts
  #     the test into "collect only while upgrading". (`Condition*=` directives do support
  #     `!`; the Exec* family does not.)
  #
  #   * `ActiveState`, NOT `systemctl is-active`. is-active exits 3 for BOTH `inactive` and
  #     `activating`, so it cannot tell idle from busy. That distinction is the whole point
  #     here: the upgrade spends its entire multi-hour prebuild -- lock update, eval, and the
  #     one-by-one build loop -- in ExecStartPre, i.e. `activating`.
  #
  #   * `exit 1`, never 255 and never a signal. 1-254 makes systemd *skip* the unit
  #     (ActiveState=inactive, Result=success); 255 or a signal makes it *fail*.
  #
  # Not a lock: this samples state, so a GC and an upgrade starting in the same instant can
  # still race. That residual case is the one spec/features/gc.md already tolerates (the
  # upgrade fails and the next GC cleans up). The far more likely ordering -- a GC already
  # running when the upgrade is triggered -- is handled on the other side, by the upgrade's
  # After=nix-gc.service making it wait for the in-flight run.
  skipIfUpgrading = pkgs.writeShellApplication {
    name = "nix-gc-skip-if-upgrading";
    runtimeInputs = [ config.systemd.package ];
    text = ''
      state="$(systemctl show nixos-upgrade.service --property=ActiveState --value)"
      case "$state" in
        # Empty covers hosts that do not have the unit at all (auto-upgrade disabled).
        inactive | failed | "")
          exit 0
          ;;
        *)
          echo "nix-gc: nixos-upgrade.service is $state; skipping this run"
          exit 1
          ;;
      esac
    '';
  };

  # spec/features/gc.md: every GC ends with an fstrim. The flags are those of util-linux's
  # own fstrim.service (the weekly services.fstrim timer) -- same filesystems, unsupported
  # ones skipped silently -- plus a 1 MiB minimum extent. Copied rather than read from that
  # unit, which would mean reading a build output during evaluation; tests/nix-settings.nix
  # compares them against the unit the running system has instead.
  #
  # Why trim after the GC at all: the GC is what frees the space the next build writes into,
  # and a flash device that is never told writes into it slowly. Measured on the Pi's SD card
  # 2026-12-03: ~9 MB/s sustained writes before an fstrim, 35 MB/s after.
  #
  # Why the minimum: ext4 sends one discard per free extent, and the cost is per command. A
  # laptop NVMe with nix-churned free space took ~45 min for a full trim (412k free extents,
  # ~5 ms each); 89% of those extents are under 1 MiB but hold only a third of the space. The
  # weekly timer keeps its default minimum and trims the rest: ext4 skips an already-trimmed
  # group only when the new minimum is not smaller than the last run's (fs/ext4/mballoc.c),
  # so the weekly run re-walks everything. The Pi is unaffected either way -- ext4 raises the
  # minimum to the device's discard granularity, 4 MiB on its SD card.
  fstrimAfterGc = lib.concatStringsSep " " [
    (lib.getExe' pkgs.util-linux "fstrim")
    "--listed-in /etc/fstab:/proc/self/mountinfo"
    "--verbose"
    "--quiet-unsupported"
    "--minimum 1M"
  ];
in
{
  options.common.nixSettings = {
    gcOptions = lib.mkOption {
      type = lib.types.str;
      default = "--delete-older-than 14d";
      example = "--delete-old";
      description = ''
        Arguments passed to nix-collect-garbage for the automatic GC. Default keeps
        14 days of generations (laptops, which have a boot menu to roll back from).
        Hosts with no interactive boot selection and tight disk (e.g. the Pi) can
        use "--delete-old" to keep only the current generation.
      '';
    };

    gcDates = lib.mkOption {
      type = lib.types.str;
      default = "weekly";
      example = "daily";
      description = ''
        systemd calendar expression for the periodic GC (spec/features/gc.md: "plus there
        is a weekly gc"). This is the backstop only -- the two GCs that matter in practice
        are the post-boot one (gcOnBootDelay) and the one the auto-upgrade pulls in before
        it starts building.
      '';
    };

    gcOnBootDelay = lib.mkOption {
      type = lib.types.str;
      default = "15min";
      description = ''
        Delay after boot before the GC runs (spec/features/gc.md: "after boot it deletes
        old generations and runs gc"). Not longer than every VM test's guest runtime --
        the long suites run past it under TCG -- so the test nodes built on a host config
        push it past the end of the run instead (testNodeBootGcDeferred in flake.nix, see
        the note in lib/test-rtc-base.nix).

        Note this is additive to the timer's Persistent=true, which already replays a
        *missed* periodic slot after boot; OnBootSec covers boots where nothing was missed.
      '';
    };
  };

  config = lib.mkMerge [
    {
      nix = {
        gc = {
          # Must stay true even though the schedule is overridden below:
          # modules/monitoring.nix gates its GC health check on config.nix.gc.automatic, so
          # turning this off makes the check silently *skip* rather than fail.
          automatic = true;
          options = cfg.gcOptions;
          dates = cfg.gcDates;
        };

        settings = {
          auto-optimise-store = true;
          # Fsync store path contents before registering them in the Nix DB, so a
          # power cut mid-upgrade/GC can't leave a path registered as valid with
          # non-durable contents. Costs some write speed on builds/substitutions.
          fsync-store-paths = true;
          experimental-features = [ "nix-command" "flakes" ];
        };
      };

      # No rule of our own for /nix/var/nix/builds (spec/features/gc.md, "nix build
      # directories are cleaned up automatically"): nixpkgs already ships
      #   d /nix/var/nix/builds 0755 <daemonUser> <daemonGroup> 7d -
      # in nixos/modules/services/system/nix-daemon.nix, and systemd-tmpfiles-clean.timer
      # applies that age daily. Nix only removes a build directory when a build ends
      # normally, so a SIGKILLed one (OOM, power cut) does leak its whole tree -- but the
      # leak is bounded at ~7 days rather than permanent, and nix-collect-garbage ignoring
      # these is irrelevant because tmpfiles, not the collector, is what reclaims them.
      #
      # An earlier attempt here added `R! /nix/var/nix/builds` plus an ageless `d` line to
      # clear them at boot instead. Do not reinstate that: an ageless `d` for the same path
      # *wins the duplicate-line conflict* and silences nixpkgs' 7d rule, trading a working
      # bounded cleanup for boot-only cleanup -- and boot-only misses the case that motivated
      # it, since an upgrade that OOMs does not reboot, so the orphan still faces the next
      # upgrade. tests/nix-build-dir-cleanup.nix pins the inherited behaviour so a future
      # shadowing regression fails rather than going quiet.

      # spec/features/system/system.md, "Nix CPU and IO scheduling": nix work -- builds, the
      # GC, the nightly upgrade -- yields CPU and disk to everything else on the machine.
      #
      # A slice of its own at the top level, beside system.slice and user.slice, rather than
      # lower weights on the units where they already sit: a weight only competes with its
      # siblings. A weight-20 nix-daemon inside system.slice would lose to the other services,
      # but system.slice as a whole would still be an equal peer of user.slice, so on a laptop
      # a build would keep taking half the CPU from the desktop. On the Pi there is a second
      # reason: system.slice there has no cpu controller of its own (measured 2026-12-03), so
      # every system service competes thread by thread -- four rustc threads against the
      # media-store tunnel's one or two is what stalled the music.
      #
      # No dash in the name: systemd reads `a-b.slice` as a child of `a.slice`.
      #
      # IOWeight is only enforced on disks whose scheduler is BFQ (modules/io-scheduler.nix);
      # mq-deadline and none ignore it. Measured on the Pi's SD card under BFQ, a background
      # reader in a weight-20 top-level slice slowed a 32 MiB read from system.slice to 1.3x
      # its idle time; at weight 100, 2x; under mq-deadline, 35x.
      systemd.slices.nix = {
        description = "Nix builds, upgrades and garbage collection (background priority)";
        sliceConfig = {
          CPUWeight = 20;
          IOWeight = 20;
        };
      };

      # Builds requested by non-root clients (the Makefile's test runs, `nixos-rebuild --sudo`)
      # run as children of the daemon, so they land in the slice with it. Root clients do not
      # go through the daemon at all -- nix opens the store in-process whenever the caller can
      # write /nix/var/nix -- which is why nix-gc and nixos-upgrade are placed separately
      # below, and why a `sudo nixos-rebuild` builds outside the slice, in the caller's session.
      systemd.services.nix-daemon.serviceConfig.Slice = "nix.slice";
    }

    # Guarded on nix.gc.automatic even though it is set true just above, because a host or
    # test can force it off (tests/monitoring/rpi.nix and tests/monitoring/restic.nix both
    # do). The timer is what needs it: nixpkgs defines nix-gc.timer only when automatic is
    # set (its wantedBy comes from the service's startAt, empty otherwise), so an
    # unconditional OnBootSec would create an orphan timer wanted by nothing. nix-gc.service
    # itself exists whenever nix.enable is set. With automatic off nothing starts it -- no
    # timer, and the upgrade's Wants= (modules/auto-upgrade.nix) is guarded the same way --
    # so only a run started by hand goes without the guard, the slice and the trim below.
    (lib.mkIf config.nix.gc.automatic {
      # Boot trigger, on top of the periodic OnCalendar from nix.gc.dates. A timer with
      # both fires on whichever comes first, independently -- which is exactly "after boot"
      # plus "weekly".
      systemd.timers.nix-gc.timerConfig.OnBootSec = cfg.gcOnBootDelay;

      systemd.services.nix-gc.serviceConfig = {
        ExecCondition = lib.getExe skipIfUpgrading;

        # The GC deletes as root in-process, so its IO is its own unit's.
        Slice = "nix.slice";

        # ExecStartPost, so the trim is part of the GC run: the upgrade's
        # After=nix-gc.service waits for it, and a run the ExecCondition skipped trims
        # nothing (ExecStartPost cannot run unless ExecStart did). "-" because a failed trim
        # must not fail the GC (spec/features/gc.md): nix-gc is monitored, and a trim can
        # fail for reasons that say nothing about the collection -- a device erroring on
        # discard, an ext4 whose block groups are smaller than the 1 MiB minimum (EINVAL;
        # tests/nix-settings.nix fails one on purpose). Filesystems that cannot trim at all --
        # a LUKS volume opened without discards, a VM's 9p store -- are not failures:
        # --quiet-unsupported skips them with exit 0. mkAfter, so modules/monitoring.nix's
        # success marker -- also an ExecStartPost -- records the GC before the trim starts: a
        # trim cut short by a shutdown must not make a completed GC look like it never ran.
        ExecStartPost = lib.mkAfter [ "-${fstrimAfterGc}" ];
      };
    })

    # The nightly upgrade runs as root, so its builds happen inside this unit, as children of
    # the prebuild loop's `nix build`, rather than under nix-daemon
    # (tests/auto-upgrade-disk-guard.nix pins which cgroup they land in). Guarded like nix-gc
    # above: nixpkgs only defines the unit when auto-upgrade is on, and a Slice= on a unit
    # that does not otherwise exist would create one systemd refuses to load.
    (lib.mkIf config.system.autoUpgrade.enable {
      systemd.services.nixos-upgrade.serviceConfig.Slice = "nix.slice";
    })
  ];
}
