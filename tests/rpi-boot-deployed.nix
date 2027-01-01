# Eval-only guard on the deployed rpi5's boot settings that no VM test can see, because the VM
# tests have to replace exactly them to run at all (spec/features/rpi/rpi-bootloader.md,
# spec/rpi-features.md, spec/features/partitions/main.md):
#
#   * THE BOOT-STATE TIMERS. tests/rpi-boot-trial.nix runs the deployed logic with test-speed
#     timers (a 150 s trial deadline instead of an hour), so a wrong deployed value -- a trial
#     deadline of 1 min that reboots every update before it can be blessed, a disarm that never
#     repeats -- passes it.
#   * THE HEALTH CHECKS BLESS RUNS. The VM test stands in for the iroh tunnel and the clock; the
#     deployed checks must be the real ones, or every trial is blessed whatever its state.
#   * hosts/rpi5/boot-hardware.nix: the root filesystem, the kernel command line, the U-Boot
#     environment device and the FAT staying unmounted. Only mkRpi5 composes that file; every
#     test node boots QEMU's disk and its own command line.
#   * THE PERIODIC SCRUB. It is on because that root is btrfs, so on the deployed system only.
#   * THE BOOT PARTITION CHECK's disk and files (spec/features/system/checking-boot-partition.md).
#     The VM tests replace both with their own card's.
#
# Reads the rendered units where the claim is about what systemd was told, the options where
# the option is the artefact. Fails with `throw` during evaluation.
{ pkgs, host, fat }:

let
  lib = pkgs.lib;
  cfg = host.config;

  unitLines = name: map lib.trim (lib.splitString "\n" (cfg.systemd.units.${name}.text or ""));
  directive = name: key:
    let found = lib.filter (l: lib.hasPrefix "${key}=" l) (unitLines name);
    in map (l: lib.removePrefix "${key}=" l) found;
  expectDirective = name: key: want:
    let got = directive name key;
    in lib.optional (got != want)
      "${name}: ${key} is ${builtins.toJSON got}, the spec says ${builtins.toJSON want}";

  timers =
    # "repeatedly (invoked by a timer)": how often is not in the spec, that it repeats is.
    lib.optional (directive "rpi-boot-bless.timer" "OnUnitActiveSec" == [ ])
      "rpi-boot-bless.timer does not repeat (no OnUnitActiveSec)"
    # "runs once, 1 hour after boot"
    ++ expectDirective "rpi-boot-trial-deadline.timer" "OnBootSec" [ "1h" ]
    ++ expectDirective "rpi-boot-trial-deadline.timer" "OnUnitActiveSec" [ ]
    # "runs 15 minutes after boot and every hour after that"
    ++ expectDirective "rpi-boot-disarm.timer" "OnBootSec" [ "15min" ]
    ++ expectDirective "rpi-boot-disarm.timer" "OnUnitActiveSec" [ "1h" ]
    # Monitoring: "collects every 60 minutes"
    ++ expectDirective "boot-trial-metrics.timer" "OnUnitActiveSec" [ "60min" ]
    # Detect failure: "runs once after boot"
    ++ lib.optional (!lib.elem "multi-user.target" cfg.systemd.services.rpi-boot-detect-failure.wantedBy)
      "rpi-boot-detect-failure does not run at boot (not wanted by multi-user.target)";

  checks = cfg.common.rpiBootloader.blessChecks;
  blessChecks =
    lib.optional (lib.attrNames checks != [ "clock-synced" "iroh-tunnel" "pid1-holds-watchdog" ])
      "bless checks are ${toString (lib.attrNames checks)}"
    ++ lib.optional (!lib.hasInfix "iroh-ssh-probe" (checks.iroh-tunnel or ""))
      "the iroh-tunnel bless check does not run the tunnel probe: ${checks.iroh-tunnel or "missing"}"
    ++ lib.optional (!lib.hasInfix "chronyc waitsync" (checks.clock-synced or ""))
      "the clock-synced bless check does not ask chrony: ${checks.clock-synced or "missing"}"
    ++ lib.optional (!lib.hasInfix "/proc/1/fd" (checks.pid1-holds-watchdog or ""))
      "the watchdog bless check does not look at PID 1's descriptors";

  root = cfg.fileSystems."/";
  wantParams = [
    "reboot=w" "coherent_pool=1M" "pci=pcie_bus_safe" "numa_policy=interleave" "numa=fake=8"
    "console=ttyAMA10,115200" "8250.nr_uarts=1" "bcm2835_wdt.nowayout=1" "watchdog.open_timeout=300"
    "gpt"
  ];
  hardware =
    lib.optional (!cfg.common.rpiBootloader.enable) "the U-Boot boot-state machine is off"
    ++ lib.optional (cfg.common.rpiBootloader.envDevice != "/dev/disk/by-path/platform-1000fff000.mmc")
      "the U-Boot environment is read from ${cfg.common.rpiBootloader.envDevice}, not the SD card"
    ++ lib.optional (cfg.common.rpiBootloader.metrics.socketPath != cfg.services.mp-collector.socketPath)
      "boot_trial is not sent to the local collector"
    ++ map (p: "kernel command line lacks ${p}") (lib.subtractLists cfg.boot.kernelParams wantParams)
    ++ lib.optional (root.device != "/dev/disk/by-path/platform-1000fff000.mmc-part2")
      "the root filesystem is ${root.device}, not the SD card's second partition"
    ++ lib.optional (root.fsType != "btrfs") "the root filesystem is ${root.fsType}, not btrfs"
    ++ map (o: "the root filesystem is not mounted with ${o}")
      (lib.subtractLists root.options [ "noatime" "compress=zstd" "discard=async" "rescue=usebackuproot" ])
    # "default subvolume": no subvol=/subvolid= option, so the mount follows the default.
    ++ lib.optional (lib.any (o: lib.hasPrefix "subvol" o) root.options)
      "the root filesystem names a subvolume (${toString root.options}); it must mount the default"
    # The FAT is "also not mounted".
    ++ lib.optional ((cfg.systemd.generators.systemd-gpt-auto-generator or null) != "/dev/null")
      "systemd-gpt-auto-generator is not disabled, so the FAT partition could be mounted"
    ++ lib.optional (cfg.common.autoUpgrade.bootTarget != "/boot/normal")
      "the update process does not use /boot/normal as the boot target";

  # partitions/main.md, "Periodic scrubbing". On only because the root above is btrfs, which an
  # rpi test node has only if it asks for one (lib/test-btrfs-root.nix, tests/btrfs-scrub.nix).
  scrub =
    lib.optional (!cfg.common.btrfsScrub.enable) "the btrfs root is not scrubbed periodically"
    # "runs 30 minutes after boot and every 24 hours after that"
    ++ expectDirective "btrfs-scrub.timer" "OnBootSec" [ "30min" ]
    ++ expectDirective "btrfs-scrub.timer" "OnUnitActiveSec" [ "24h" ]
    ++ lib.optional (!lib.elem "timers.target" cfg.systemd.timers.btrfs-scrub.wantedBy or [ ])
      "btrfs-scrub.timer is not started (not wanted by timers.target)";

  check = cfg.common.bootPartitionCheck;
  checkCommand = lib.getExe check.command;
  bootPartition =
    lib.optional (!check.enable) "the boot partition check is off"
    ++ lib.optional (check.disk != "/dev/disk/by-path/platform-1000fff000.mmc")
      "the boot partition check reads ${check.disk}, not the SD card"
    ++ lib.optional (check.partition != "/dev/disk/by-path/platform-1000fff000.mmc-part1")
      "the boot partition check reads ${check.partition}, not the SD card's first partition"
    # "there are no other files in the partition": the image's FAT holds these and the check
    # knows all of them. That their contents have these hashes is rpi-fat-hashes'.
    ++ lib.optional (lib.attrNames check.files != fat.fatFileNames)
      "the boot partition check expects ${toString (lib.attrNames check.files)}; the image has ${toString fat.fatFileNames}"
    ++ lib.optional (!check.completeFileList) "the boot partition check lets other files pass"
    # Its three users.
    ++ lib.optional (cfg.common.autoUpgrade.rebootCheck != checkCommand)
      "the auto-upgrade reboots without the boot partition check"
    ++ lib.optional (!(cfg.common.monitoring.enable && cfg.common.monitoring.bootPartition.enable))
      "the healthcheck does not run the boot partition check"
    # "runs every 6 hours"
    ++ expectDirective "system-metrics-boot-partition.timer" "OnUnitActiveSec" [ "6h" ]
    ++ lib.optional (directive "system-metrics-boot-partition.timer" "OnBootSec" == [ ])
      "system-metrics-boot-partition.timer never starts (no OnBootSec)"
    ++ lib.optional (!lib.elem "timers.target" cfg.systemd.timers.system-metrics-boot-partition.wantedBy or [ ])
      "system-metrics-boot-partition.timer is not started (not wanted by timers.target)";

  errors = timers ++ blessChecks ++ hardware ++ scrub ++ bootPartition;
in
if errors != [ ] then
  throw ''
    The deployed rpi5 boot settings do not match the spec.

    ${lib.concatStringsSep "\n  " errors}
  ''
else
  pkgs.runCommand "rpi-boot-deployed-check" { } ''
    echo "boot-state timers, bless checks, boot hardware, scrub timer and boot partition check verified on ${cfg.networking.hostName}" > $out
  ''
