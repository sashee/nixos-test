# The boot-state machine of the rpi bootloader (spec/features/rpi/rpi-bootloader.md): the
# U-Boot environment access, the install step, Detect failure, Bless, Trial deadline, Disarm,
# the per-generation extlinux.conf, the update-process gate and the watchdog / error-recovery
# settings.
#
# Hardware-free on purpose. Everything that only exists on the real card -- the kernel, the
# device tree, the btrfs root, the kernel command line -- is in hosts/rpi5/boot-hardware.nix,
# which only mkRpi5 composes. This module is in the host config itself, so the rpi5-x86 test
# nodes run exactly this logic, with only the env device pointed at a test disk.
#
# Shape of the state (all of it on the card, none in /run):
#   /boot/normal, /boot/fallback   symlinks straight to store paths (never to profile links),
#                                  flipped atomically (temp link + rename) and followed by
#                                  `sync -f /boot`, because U-Boot cannot replay the btrfs log
#                                  tree and so only sees committed transactions.
#   U-Boot env                     upgrade_available, bootcount (redundant copies at 8/24 MiB).
# Every writer holds /run/boot-state.lock.
{ config, lib, pkgs, ... }:
let
  cfg = config.common.rpiBootloader;

  lockFile = "/run/boot-state.lock";
  normalLink = "/boot/normal";
  fallbackLink = "/boot/fallback";

  fwEnvConfig = pkgs.writeText "fw_env.config" ''
    ${cfg.envDevice}  0x800000   0x4000
    ${cfg.envDevice}  0x1800000  0x4000
  '';

  # Shared shell helpers. Every script that touches the state sources this, so the env
  # validation rule and the atomic flip are written exactly once.
  common = pkgs.writeShellScript "rpi-boot-common" ''
    fw_cfg=${fwEnvConfig}

    log() { echo "rpi-boot: $*" >&2; }

    # "before any fw_setenv call the env files need to be validated": both reads must succeed
    # and parse as integers, or nothing that depends on them may run. Sets $ua and $bc.
    read_env() {
      ua="$(fw_printenv -c "$fw_cfg" -n upgrade_available 2>/dev/null)" || return 1
      bc="$(fw_printenv -c "$fw_cfg" -n bootcount 2>/dev/null)" || return 1
      case "$ua$bc" in
        "" | *[!0-9]*) return 1 ;;
      esac
    }

    # Fully resolved target of a link, empty if it is missing.
    resolve() { readlink -f "$1" 2>/dev/null || true; }

    # Atomic flip: temp link + rename, then commit the transaction U-Boot reads.
    set_link() {
      local link="$1" target="$2" tmp
      tmp="$(dirname "$link")/.$(basename "$link").new"
      ln -sfn "$target" "$tmp"
      mv -T "$tmp" "$link"
      sync -f "$(dirname "$link")"
    }

    take_lock() {
      exec 9>${lockFile}
      flock 9
    }

    booted="$(resolve /run/booted-system)"
    normal="$(resolve ${normalLink})"
    fallback="$(resolve ${fallbackLink})"
  '';

  runtimeInputs = [ pkgs.coreutils pkgs.util-linux pkgs.ubootTools pkgs.systemd ];

  # ---- Install step --------------------------------------------------------------------
  # Arms U-Boot and points /boot/normal at the given generation. One script for the update
  # process (the running generation's copy) and system.build.installBootLoader (what
  # `nixos-rebuild switch/boot` calls with the new toplevel). No "trial pending" check: a
  # manual deploy always becomes the next trial, and /boot/fallback is never touched here.
  installStep = pkgs.writeShellApplication {
    name = "rpi-boot-install";
    inherit runtimeInputs;
    # The helpers and the state variables come from the sourced rpi-boot-common.
    excludeShellChecks = [ "SC1091" "SC2154" ];
    text = ''
      source ${common}
      [ "$#" -ge 1 ] || { log "usage: rpi-boot-install <toplevel>"; exit 2; }
      target="$(readlink -f "$1")"
      if [ ! -e "$target/init" ] || [ ! -e "$target/extlinux.conf" ]; then
        log "$1 is not a bootable system (no init or extlinux.conf)"
        exit 1
      fi
      mkdir -p /boot
      take_lock
      if ! read_env; then
        log "U-Boot environment unreadable; not arming and not installing $target"
        exit 1
      fi
      # Both settings in one write: fw_setenv -s applies the whole script or nothing.
      printf 'upgrade_available 1\nbootcount 0\n' | fw_setenv -c "$fw_cfg" -s -
      set_link ${normalLink} "$target"
      log "armed (upgrade_available=1 bootcount=0) and ${normalLink} -> $target"
    '';
  };

  # ---- Detect failure ------------------------------------------------------------------
  detectFailure = pkgs.writeShellApplication {
    name = "rpi-boot-detect-failure";
    inherit runtimeInputs;
    # The helpers and the state variables come from the sourced rpi-boot-common.
    excludeShellChecks = [ "SC1091" "SC2154" ];
    text = ''
      source ${common}
      take_lock
      # Re-read under the lock: an install could have flipped normal meanwhile.
      normal="$(resolve ${normalLink})"; fallback="$(resolve ${fallbackLink})"
      if [ "$booted" != "$fallback" ] || [ "$fallback" = "$normal" ]; then
        log "detect-failure: not running the fallback; nothing to do"
        exit 0
      fi
      if ! read_env; then
        log "detect-failure: U-Boot environment unreadable; skipping"
        exit 0
      fi
      if [ "$ua" -eq 1 ] && [ "$bc" -gt 0 ]; then
        log "detect-failure: booted the fallback after a failed trial of $normal (bootcount=$bc); ${normalLink} -> $fallback"
        set_link ${normalLink} "$fallback"
      else
        log "detect-failure: running the fallback but upgrade_available=$ua bootcount=$bc; not a failed trial"
      fi
    '';
  };

  # ---- Bless ---------------------------------------------------------------------------
  checkScripts = lib.mapAttrs (name: text: pkgs.writeShellScript "rpi-boot-bless-${name}" text) cfg.blessChecks;
  bless = pkgs.writeShellApplication {
    name = "rpi-boot-bless";
    inherit runtimeInputs;
    # The helpers and the state variables come from the sourced rpi-boot-common.
    excludeShellChecks = [ "SC1091" "SC2154" ];
    text = ''
      source ${common}
      if [ "$booted" != "$normal" ] || [ "$normal" = "$fallback" ]; then
        exit 0
      fi
      # The checks run outside the lock: one of them dials the iroh tunnel and can take
      # seconds, and nothing they read is state this lock protects.
      healthy=1
      ${lib.concatStrings (lib.mapAttrsToList (name: script: ''
        if ${script}; then
          log "bless: ${name}: ok"
        else
          log "bless: ${name}: not yet"
          healthy=0
        fi
      '') checkScripts)}
      [ "$healthy" -eq 1 ] || exit 0
      take_lock
      normal="$(resolve ${normalLink})"; fallback="$(resolve ${fallbackLink})"
      if [ "$booted" = "$normal" ] && [ "$normal" != "$fallback" ]; then
        set_link ${fallbackLink} "$booted"
        log "bless: trial $booted is healthy; ${fallbackLink} -> $booted"
      fi
    '';
  };

  # ---- Trial deadline ------------------------------------------------------------------
  trialDeadline = pkgs.writeShellApplication {
    name = "rpi-boot-trial-deadline";
    inherit runtimeInputs;
    # The helpers and the state variables come from the sourced rpi-boot-common.
    excludeShellChecks = [ "SC1091" "SC2154" ];
    text = ''
      source ${common}
      if [ "$booted" = "$normal" ] && [ "$normal" != "$fallback" ]; then
        log "trial-deadline: $booted is still an unblessed trial; rebooting"
        systemctl reboot
      fi
    '';
  };

  # ---- Disarm --------------------------------------------------------------------------
  disarm = pkgs.writeShellApplication {
    name = "rpi-boot-disarm";
    inherit runtimeInputs;
    # The helpers and the state variables come from the sourced rpi-boot-common.
    excludeShellChecks = [ "SC1091" "SC2154" ];
    text = ''
      source ${common}
      take_lock
      normal="$(resolve ${normalLink})"; fallback="$(resolve ${fallbackLink})"
      [ -n "$normal" ] && [ "$normal" = "$fallback" ] || exit 0
      if ! read_env; then
        log "disarm: U-Boot environment unreadable; skipping"
        exit 0
      fi
      if [ "$ua" -eq 1 ] && [ "$bc" -gt 0 ]; then
        fw_setenv -c "$fw_cfg" upgrade_available 0
        log "disarm: upgrade_available=0 (bootcount stays $bc)"
      fi
    '';
  };

  # ---- Update-process gate -------------------------------------------------------------
  # Exit 0: go ahead. Exit 1: skip the update. The upgrade's ExecCondition, so a skip is a
  # clean skip, not a failed run.
  updateGate = pkgs.writeShellApplication {
    name = "rpi-boot-update-gate";
    inherit runtimeInputs;
    # The helpers and the state variables come from the sourced rpi-boot-common.
    excludeShellChecks = [ "SC1091" "SC2154" ];
    text = ''
      source ${common}
      if ! read_env; then
        log "update: U-Boot environment unreadable; skipping the update"
        exit 1
      fi
      if [ "$ua" -eq 1 ] && ! { [ "$bc" -eq 0 ] || [ "$normal" = "$fallback" ]; }; then
        log "update: a trial is running or just failed (upgrade_available=$ua bootcount=$bc, normal=$normal, fallback=$fallback); skipping the update"
        exit 1
      fi
      log "update: boot state allows an update (upgrade_available=$ua bootcount=$bc)"
    '';
  };

  # ---- extlinux.conf -------------------------------------------------------------------
  extlinuxBuilder = import ../lib/rpi-extlinux.nix { inherit lib; } {
    inherit (config.boot) kernelParams;
    fdtdir = config.hardware.deviceTree.enable;
  };
in
{
  options.common.rpiBootloader = {
    enable = lib.mkEnableOption "the rpi U-Boot boot-state machine (spec/features/rpi/rpi-bootloader.md)";

    envDevice = lib.mkOption {
      type = lib.types.str;
      default = "/dev/disk/by-path/platform-1000fff000.mmc";
      description = ''
        The card: the block device holding the U-Boot environment copies (at 8 MiB and 24 MiB)
        and the FAT partition (modules/boot-partition-check.nix). The default is the Pi 5's SD
        controller, the card U-Boot's `mmc 0` reads. Tests point it at a disk of their own.
      '';
    };

    blessChecks = lib.mkOption {
      type = lib.types.attrsOf lib.types.str;
      description = ''
        Health checks Bless requires before making a trial the fallback: name -> shell
        snippet that exits 0 when healthy. All must pass in the same run.
      '';
    };

    blessInterval = lib.mkOption {
      type = lib.types.str;
      default = "2min";
      description = "How often Bless re-checks a running trial. The spec leaves it open.";
    };

    trialDeadline = lib.mkOption {
      type = lib.types.str;
      default = "1h";
      description = "Reboot a trial that is still unblessed this long after boot.";
    };

    disarmAfter = lib.mkOption {
      type = lib.types.str;
      default = "15min";
      description = "First Disarm run after boot.";
    };

    disarmInterval = lib.mkOption {
      type = lib.types.str;
      default = "1h";
      description = "Disarm re-runs this often.";
    };

    metrics = {
      socketPath = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        description = ''
          The local collector's socket (spec: "depends on the local collector"). null turns
          the system.boot_trial producer off.
        '';
      };
      interval = lib.mkOption {
        type = lib.types.str;
        default = "60min";
        description = "Collection interval (spec: every 60 minutes).";
      };
      firstAfter = lib.mkOption {
        type = lib.types.str;
        default = "5min";
        description = ''
          First collection after boot. Before Disarm's first run (15 min), so the state a
          fallback boot leaves (upgrade_available=1, bootcount above the limit) is reported
          before Disarm clears upgrade_available. The spec does not say when the first run is.
        '';
      };
    };

    installStep = lib.mkOption {
      type = lib.types.package;
      readOnly = true;
      default = installStep;
      description = "The install step, for the update process.";
    };

    updateGate = lib.mkOption {
      type = lib.types.package;
      readOnly = true;
      default = updateGate;
      description = "The update-process precondition (exit 1 = skip the update).";
    };

    envTool = lib.mkOption {
      type = lib.types.package;
      readOnly = true;
      default = pkgs.writeShellApplication {
        name = "rpi-boot-env";
        runtimeInputs = [ pkgs.ubootTools ];
        text = ''exec fw_printenv -c ${fwEnvConfig} "$@"'';
      };
      description = "fw_printenv with this host's env config, for operators and metrics.";
    };
  };

  config = lib.mkIf cfg.enable {
    common.rpiBootloader.blessChecks = {
      # "iroh-ssh tunnel is up and reachable": the failsafe's own probe -- dial the published
      # ticket and expect sshd's banner back.
      iroh-tunnel = lib.mkDefault "${config.common.irohSsh.probe}/bin/iroh-ssh-probe";
      # "clock is synced"
      clock-synced = lib.mkDefault
        "${lib.getExe' config.services.chrony.package "chronyc"} waitsync 1 >/dev/null 2>&1";
      # "PID 1 holds /dev/watchdog0, so that watchdog feeding is working"
      pid1-holds-watchdog = lib.mkDefault ''
        for fd in /proc/1/fd/*; do
          [ "$(readlink "$fd" 2>/dev/null)" = /dev/watchdog0 ] && exit 0
        done
        exit 1
      '';
    };

    system.systemBuilderCommands = extlinuxBuilder;
    system.build.installBootLoader = lib.getExe installStep;
    boot.loader.grub.enable = lib.mkDefault false;

    environment.systemPackages = [ config.common.rpiBootloader.envTool ];

    # Both links are GC roots in their own right: GC keeps one system generation, and the
    # fallback is usually older than it.
    systemd.tmpfiles.rules = [
      "L+ /nix/var/nix/gcroots/rpi-boot-normal - - - - ${normalLink}"
      "L+ /nix/var/nix/gcroots/rpi-boot-fallback - - - - ${fallbackLink}"
    ];

    systemd.services.rpi-boot-detect-failure = {
      description = "Detect a failed boot trial (U-Boot fell back)";
      wantedBy = [ "multi-user.target" ];
      after = [ "local-fs.target" ];
      unitConfig.ConditionPathExists = normalLink;
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        ExecStart = lib.getExe detectFailure;
      };
    };

    systemd.services.rpi-boot-bless = {
      description = "Bless a healthy boot trial as the fallback";
      after = [ "rpi-boot-detect-failure.service" ];
      unitConfig.ConditionPathExists = normalLink;
      serviceConfig = {
        Type = "oneshot";
        ExecStart = lib.getExe bless;
      };
    };
    systemd.timers.rpi-boot-bless = {
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnBootSec = cfg.blessInterval;
        OnUnitActiveSec = cfg.blessInterval;
      };
    };

    systemd.services.rpi-boot-trial-deadline = {
      description = "Reboot a boot trial that was never blessed";
      unitConfig.ConditionPathExists = normalLink;
      serviceConfig = {
        Type = "oneshot";
        ExecStart = lib.getExe trialDeadline;
      };
    };
    systemd.timers.rpi-boot-trial-deadline = {
      wantedBy = [ "timers.target" ];
      timerConfig.OnBootSec = cfg.trialDeadline;
    };

    systemd.services.rpi-boot-disarm = {
      description = "Disarm U-Boot boot counting once the boot target is blessed";
      unitConfig.ConditionPathExists = normalLink;
      serviceConfig = {
        Type = "oneshot";
        ExecStart = lib.getExe disarm;
      };
    };
    systemd.timers.rpi-boot-disarm = {
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnBootSec = cfg.disarmAfter;
        OnUnitActiveSec = cfg.disarmInterval;
      };
    };

    # ---- Monitoring (spec: "Monitoring") ----
    systemd.services.boot-trial-metrics = lib.mkIf (cfg.metrics.socketPath != null) {
      description = "Report the U-Boot boot-trial state (system.boot_trial)";
      after = [ "mp-collector.service" ];
      wants = [ "mp-collector.service" ];
      serviceConfig = {
        Type = "oneshot";
        # Root: the environment lives on the raw SD device.
        ExecStart = "${pkgs.callPackage ../packages/boot-trial-metrics/package.nix { }}/bin/boot-trial-metrics --socket ${cfg.metrics.socketPath} --env-tool ${lib.getExe cfg.envTool}";
        ProtectSystem = "strict";
        # fw_printenv takes /run/fw_printenv.lock, the same lock fw_setenv writers hold.
        ReadWritePaths = [ "/run" ];
        ProtectHome = true;
        PrivateTmp = true;
        NoNewPrivileges = true;
      };
    };
    systemd.timers.boot-trial-metrics = lib.mkIf (cfg.metrics.socketPath != null) {
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnBootSec = cfg.metrics.firstAfter;
        OnUnitActiveSec = cfg.metrics.interval;
      };
    };

    # ---- Watchdog (spec: "Watchdog") ----
    # The kernel keeps feeding the watchdog U-Boot left running until PID 1 opens it, for at
    # most open_timeout; nowayout stops userspace from disarming it. Stage-2 PID 1 only:
    # an initrd PID 1 would disarm it at switch-root (and leave a stale magic close behind).
    boot.kernelParams = [ "watchdog.open_timeout=300" ];
    systemd.settings.Manager.RuntimeWatchdogSec = "300";

    # ---- Error recovery ----
    systemd.enableEmergencyMode = false;
    systemd.targets.multi-user.unitConfig = {
      JobTimeoutSec = "15min";
      JobTimeoutAction = "reboot-force";
    };

    # ---- Update process ----
    common.autoUpgrade = lib.mkIf config.common.autoUpgrade.enable {
      updateGate = lib.getExe updateGate;
      installCommand = lib.getExe installStep;
      bootTarget = normalLink;
      # spec/rpi-features.md, "Auto upgrade": reboot only if the boot partition is valid.
      rebootCheck = lib.getExe config.common.bootPartitionCheck.command;
    };

    # The card's FAT partition, held to the files the spec lists ("there are no other files in
    # the partition").
    common.bootPartitionCheck = {
      enable = true;
      disk = cfg.envDevice;
      files = removeAttrs
        (import ../lib/rpi-boot-hashes.nix { inherit lib; } ../spec/features/rpi/rpi-bootloader.md)
        [ "pre-first-partition" ];
      completeFileList = true;
    };
  };
}
