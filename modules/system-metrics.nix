{ config, lib, pkgs, ... }:

# Periodically reports this host's own CPU, memory, filesystem usage and NixOS generation over a
# LOCAL unix socket -- the first producer for what was until now an empty receiver (upstream's
# remote iroh transport has not landed).
#
# Not to be confused with modules/monitoring.nix, which reports host *health* outward to a
# Healthchecks URL and alerts on it. This module makes no judgements: it collects numbers and
# stores them, so history exists to look at later.
#
# The socket it posts to is deliberately not named here. The hosts point it at the on-host
# `mp-collector` (the monitoring-platform input's nix/collector-module.nix), which forwards to
# whichever receiver is configured -- so when the receiver moves off the Pi, the only thing that
# changes is the collector's `forwardTo`. This module, and every other producer, keeps posting to
# the same local socket and needs no edit. Posting straight at a receiver still works and is what
# the defaults below describe.
#
# The wire format only accepts binary OTLP (protobuf, logs signal, Events), so the producer cannot
# be a shell script -- it is a small Rust binary in packages/system-metrics built on
# opentelemetry-proto, the crate the receiver decodes with.

let
  cfg = config.common.systemMetrics;

  ntsServers = import ../lib/nts-servers.nix { inherit lib; };
  dohStamps = import ../lib/doh-stamps.nix { inherit lib; };

  # dnscrypt-proxy's own default, in minutes, for the case where nothing sets it. Only reached on
  # a host that enables the resolver without modules/doh.nix, which pins it explicitly precisely
  # so this fallback is never the operative number on a host we deploy.
  certRefreshMinutes =
    lib.attrByPath [ "cert_refresh_delay" ] 240 config.services.dnscrypt-proxy.settings;

  # A `common.*` option from a module this host may not import.
  #
  # Load-bearing: this module is imported by configurations that import none of the other
  # `common.*` features -- qemu-graphical is the standing example -- and in Nix a missing option
  # is an evaluation error, not a `false`. The same trap the `config.services ? mp-collector`
  # guards below exist for.
  #
  # Deliberately NOT used for nixpkgs' own options (`services.chrony`, `nix.gc`,
  # `system.autoUpgrade`, ...): those are always present, so a guard there would only turn a
  # typo into a silently disabled feature.
  commonFeature = path: default: lib.attrByPath path default config.common;

  # Units whose state is worth a record, derived from what this host actually enables rather
  # than listed as constants. A hardcoded list rots in the worst possible way: a name that
  # matches no unit reports nulls forever and reads exactly like a healthy unit that happens to
  # be quiet. (The name to get wrong here is the upgrade one -- `nixos-upgrade.service`, not
  # `auto-upgrade.service`, which does not exist.)
  defaultUnits =
    lib.optional config.services.chrony.enable "chronyd.service"
    ++ lib.optional config.services.dnscrypt-proxy.enable "dnscrypt-proxy.service"
    ++ lib.optionals (commonFeature [ "irohSsh" "enable" ] false) [
      "iroh-ssh.service"
      "iroh-ssh-failsafe.service"
    ]
    ++ lib.optionals (commonFeature [ "connectivityFallback" "enable" ] false) [
      "connectivity-fallback-check.service"
      "connectivity-fallback-setup.service"
      "connectivity-fallback-dnsmasq.service"
      "connectivity-fallback-portal.service"
    ]
    ++ lib.optional (commonFeature [ "connectivityWatchdog" "enable" ] false)
      "connectivity-watchdog.service"
    ++ lib.optional (commonFeature [ "timeSync" "enable" ] false) "time-correction.service"
    ++ map (name: "restic-backups-${name}.service")
      (lib.attrNames (commonFeature [ "restic" "backups" ] { }))
    ++ lib.optional config.nix.gc.automatic "nix-gc.service"
    # Its `result` is only news for a day: a scrub that found uncorrectable errors fails the unit,
    # and the next day's run finds a finished scrub, skips and succeeds. The lasting facts are
    # `system.filesystem.btrfs`'s scrub_* fields.
    ++ lib.optional (commonFeature [ "btrfsScrub" "enable" ] false) "btrfs-scrub.service"
    ++ lib.optional config.system.autoUpgrade.enable "nixos-upgrade.service"
    # The two USB producers. Unlike this one they are long-running, so `active` is a fact about
    # them rather than an artefact of being mid-run -- and their characteristic failure, exiting and
    # being restarted every 15 minutes because the adapter is gone, is invisible anywhere else:
    # their measurements simply stop, which reads the same as an inverter that is switched off or a
    # pack that is disconnected.
    #
    # It matters more for these two than for anything else in this list, because they are the only
    # units on the host that can take each other's failure with them: they share the `/dev/ttyUSB*`
    # pool and arbitrate with an advisory flock, so "one of them is restart-looping" is the shape a
    # contention bug would have.
    ++ lib.optional (commonFeature [ "inverterMonitoring" "enable" ] false)
      "inverter-monitoring.service"
    ++ lib.optional (commonFeature [ "bmsMonitoring" "enable" ] false)
      "bms-monitoring.service"
    # The ThingSpeak reporter's tunnel, for the reason its own module gives: it is skipped
    # rather than failed when its ticket is missing, and a skipped unit looks like nothing at
    # all. Its reporting oneshot is deliberately absent -- see the `units` option description --
    # so the timer below is what says the reporting still happens.
    #
    # Its `n_restarts` is per outage, not per boot: the tunnel exits whenever its connection
    # closes and sends RESTART_RESET=1 each time it is back up (modules/thingspeak.nix), so the
    # count returns to 0 on recovery. A reconnect shows as `active_enter_seconds_ago` starting over.
    ++ lib.optional (commonFeature [ "thingspeak" "enable" ] false
      && commonFeature [ "thingspeak" "tunnel" "enable" ] false)
      "thingspeak-tunnel.service"
    # Both hops of the measurement path. The receiver earns its place: if it dies the collector
    # buffers and these records arrive late, so its unit state is recoverable evidence. The
    # producer does not -- see the `units` option description.
    ++ lib.optional (config.services ? mp-collector && config.services.mp-collector.enable)
      "mp-collector.service"
    ++ lib.optional
      (config.services ? monitoring-platform && config.services.monitoring-platform.enable)
      "monitoring-platform.service"
    # The password manager's backend and the tunnel that is its only way in. The tunnel is here
    # for thingspeak-tunnel's reason -- skipped rather than failed with no secret -- and the
    # backend because a dead vault is otherwise noticed only by whoever next needs a password.
    ++ lib.optional (config.services ? pw-mgr && config.services.pw-mgr.enable) "pw-mgr.service"
    ++ lib.optional (commonFeature [ "pwMgrTunnel" "enable" ] false) "pw-mgr-tunnel.service"
    # The media library and its tunnel, for the same two reasons.
    ++ lib.optional (config.services ? media-store && config.services.media-store.enable)
      "media-store.service"
    ++ lib.optional (commonFeature [ "mediaStoreTunnel" "enable" ] false)
      "media-store-tunnel.service"
    # The DoH producer, which belongs here even though `system-metrics.service` deliberately does
    # not: that exclusion is about a oneshot observing ITSELF, always mid-run and so always
    # `activating`. This one is observed by the fifteen-minute unit while it sits idle between
    # six-hourly runs, so `active_enter_seconds_ago` means what it says.
    #
    # That is the fact nothing else carries. A failed run is reported with or without this entry,
    # because failing units always are -- but a timer that has quietly stopped firing produces no
    # failure at all, and at four runs a day the records thinning out is not something anyone
    # notices. Gated on the same condition that creates the unit, so a host with no DoH providers
    # does not watch a name that matches nothing.
    ++ lib.optional (cfg.dnsProviders != { }) "system-metrics-dns.service"
    # The boot partition check's producer, for the same reason.
    ++ lib.optional cfg.bootPartition.enable "system-metrics-boot-partition.service";

  # Timers where a stopped schedule is invisible until something else goes wrong. Deliberately
  # not every timer on the host: 11 of them at this cadence would be more rows per year than the
  # entire rest of the batch, and `logrotate`/`tmpfiles-clean`/`zpool-trim` failing is either
  # harmless or (for zpool-trim on a host with no pools) meaningless.
  defaultTimers =
    lib.optional config.system.autoUpgrade.enable "nixos-upgrade.timer"
    ++ lib.optional config.nix.gc.automatic "nix-gc.timer"
    ++ lib.optional (commonFeature [ "connectivityWatchdog" "enable" ] false)
      "connectivity-watchdog.timer"
    ++ lib.optional (commonFeature [ "timeSync" "enable" ] false) "time-correction.timer"
    ++ lib.optional (commonFeature [ "thingspeak" "enable" ] false) "thingspeak.timer"
    ++ lib.optional config.services.fstrim.enable "fstrim.timer"
    ++ lib.optional (commonFeature [ "btrfsScrub" "enable" ] false) "btrfs-scrub.timer";

  # The NTS providers this host actually points chrony at, described the way lib/nts-servers.nix
  # describes them. Intersected with that file rather than taken from it wholesale, so a host that
  # configures a subset reports that subset -- and a hostname the file does not describe is left
  # out rather than reported under a guessed operator, which would make two servers look like two
  # independent votes when nobody knows whether they are.
  #
  # Gated on chronyd actually running, not merely on the server list being set. That list keeps
  # its default when `common.timeSync.enable` is false -- which is the state every VM test node is
  # in, since the test base turns the feature off at priority 90 -- so without the gate those
  # hosts would configure four providers against a daemon that is not there.
  configuredNtsProviders =
    let
      wanted = commonFeature [ "timeSync" "servers" ] [ ];
    in
    lib.optionalAttrs config.services.chrony.enable (
      lib.filterAttrs (_: p: lib.elem p.hostname wanted) ntsServers.providers
    );

  # The DoH stamps this host actually gives dnscrypt-proxy. `server_names` is
  # `builtins.attrNames doh.stamps` (modules/doh.nix), so these keys are exactly the names that
  # turn up in the journal -- no translation, unlike the NTS side.
  # Gated on the resolver running for the same reason as the NTS side: with dnscrypt-proxy off
  # there is no journal to read, and every provider would report unknown forever.
  configuredDohProviders =
    let
      wanted = lib.attrByPath [ "server_names" ] [ ] config.services.dnscrypt-proxy.settings;
    in
    lib.optionalAttrs config.services.dnscrypt-proxy.enable (
      lib.filterAttrs (name: _: lib.elem name wanted) dohStamps.endpoints
    );

  excludeArgs = lib.concatMap (t: [ "--exclude-fstype" t ]) cfg.excludeFsTypes;
  resourceArgs =
    lib.concatLists (lib.mapAttrsToList (k: v: [ "--resource-attr" "${k}=${v}" ]) cfg.resourceAttributes);
  unitArgs = lib.concatMap (u: [ "--unit" u ]) cfg.units;
  timerArgs = lib.concatMap (t: [ "--timer" t ]) cfg.timers;

  ntsProviderArgs = lib.concatLists (
    lib.mapAttrsToList (name: p: [ "--nts-provider" "${name}=${p.hostname}@${p.operator}" ])
      cfg.timeProviders
  );
  dohProviderArgs = lib.concatLists (
    lib.mapAttrsToList (name: hostname: [ "--doh-provider" "${name}=${hostname}" ]) cfg.dnsProviders
  );

  collectArgs = [
    "--socket"
    cfg.socketPath
    "--cpu-sample-seconds"
    (toString cfg.cpuSampleSeconds)
    "--sysfs-root"
    cfg.sysfsRoot
    "--hwmon-root"
    cfg.hwmonRoot
    "--profiles-dir"
    cfg.profilesDir
    "--success-dir"
    cfg.successDir
    "--journal-window-seconds"
    (toString cfg.journalWindowSeconds)
    "--flake-input"
    cfg.flakeLock.input
    # systemd's own tools rather than a PATH lookup: the unit runs with no PATH worth trusting,
    # and `systemctl` from a different systemd than PID 1 is a class of bug worth designing out.
    "--systemctl"
    "${config.systemd.package}/bin/systemctl"
    # Timer elapse times are read over the bus rather than from `systemctl show`, which renders
    # them as prose ("1d 1h 9min 11.561569s") where the property is a plain integer.
    "--busctl"
    "${config.systemd.package}/bin/busctl"
    "--journalctl"
    "${config.systemd.package}/bin/journalctl"
  ]
  ++ lib.optionals (cfg.flakeLock.path != null) [ "--flake-lock" cfg.flakeLock.path ]
  # chronyc rides the fifteen-minute tick: chronyd maintains the reachability register on its own
  # poll schedule, so reading it is a local socket round trip and costs no network traffic at all.
  ++ lib.optionals (cfg.timeProviders != { }) (
    [ "--chronyc" (lib.getExe' cfg.tools.chrony "chronyc") ] ++ ntsProviderArgs
  )
  ++ lib.optionals cfg.smart.enable [ "--smartctl" (lib.getExe' cfg.smart.package "smartctl") ]
  ++ lib.optionals cfg.irohFailsafe.enable [
    "--iroh-failsafe-marker"
    cfg.irohFailsafe.marker
    "--failsafe-rule-tag"
    cfg.irohFailsafe.ruleTag
    "--nft"
    (lib.getExe' cfg.tools.nftables "nft")
  ]
  ++ excludeArgs ++ resourceArgs ++ unitArgs ++ timerArgs;

  # btrfs-progs' record of each filesystem's last scrub is 0600 root, and the collector is a
  # DynamicUser. So root copies it into the unit's own runtime directory before each run.
  #
  # Not LoadCredential=, which exists for this: it needs the file's full path at evaluation, and
  # that ends in the filesystem's UUID, which only the machine knows. Handing it the directory
  # instead also takes the progress socket btrfs-progs leaves there, and that one is stale after a
  # power cut in the middle of a scrub.
  #
  # The timestamps are kept because the file's mtime is itself a field: when the scrub ended.
  scrubStatusRuntimeDir = "system-metrics";
  copyScrubStatus = pkgs.writeShellScript "system-metrics-copy-scrub-status" ''
    shopt -s nullglob
    for status in /var/lib/btrfs/scrub.status.*; do
      ${pkgs.coreutils}/bin/install -m 0444 --preserve-timestamps "$status" "$RUNTIME_DIRECTORY/"
    done
  '';

  # The DoH half runs on its own, much slower schedule, so it is its own invocation rather than
  # more flags on the one above.
  #
  # `--only` is what keeps that from being expensive: without it this run would also re-sample CPU,
  # filesystems and sensors four more times a day, producing records indistinguishable from the
  # ones the fifteen-minute timer already stores. The DoH records themselves are nearly free per
  # run and would be nearly all duplicates at the faster cadence -- fifteen of every sixteen rows
  # re-reporting one four-hourly probe -- which is the whole reason the two cadences differ.
  dnsCollectArgs = [
    "--socket"
    cfg.socketPath
    "--only"
    "system.dns_provider"
    "--dnscrypt-unit"
    cfg.dns.unit
    "--dns-window-seconds"
    (toString cfg.dns.windowSeconds)
    "--journalctl"
    "${config.systemd.package}/bin/journalctl"
  ]
  ++ dohProviderArgs ++ resourceArgs;

  bootPartitionRuntimeDir = "system-metrics-boot-partition";
  bootPartitionResult = "/run/${bootPartitionRuntimeDir}/result";
  # What is wrong goes to the journal, as the measurement only says that something is.
  recordBootPartition = pkgs.writeShellScript "system-metrics-record-boot-partition" ''
    if ${lib.getExe config.common.bootPartitionCheck.command}; then valid=true; else valid=false; fi
    echo "$valid" > ${bootPartitionResult}
  '';
  bootPartitionCollectArgs = [
    "--socket"
    cfg.socketPath
    "--only"
    "system.boot_partition_check"
    "--boot-partition-result"
    bootPartitionResult
  ]
  ++ resourceArgs;

  # What the producers on a slower schedule than the main one have in common.
  slowService = {
    # Same ordering as the main unit, for the same reason.
    after = [
      (if cfg.viaCollector then "mp-collector.service" else "monitoring-platform.service")
      "time-sync.target"
    ];

    # Same gate as the main collector, and it matters more for the DoH half: every field its record
    # carries is an age, so a pre-sync run would date them against a clock reading somewhere near
    # the epoch.
    unitConfig.ConditionPathExists = lib.mkIf cfg.requireClockSync cfg.syncedMarker;

    serviceConfig = {
      Type = "oneshot";

      DynamicUser = true;
      SupplementaryGroups = [ cfg.group ];

      NoNewPrivileges = true;
      ProtectSystem = "strict";
      CapabilityBoundingSet = "";
      # Stricter than the main collector where it can be, because these read a file or a journal
      # and a unix socket, and most of the reasons that unit has to relax them do not apply: they
      # walk no mount table, so /home can be gone entirely, and they scan no block devices.
      ProtectHome = true;
      PrivateTmp = true;
      PrivateDevices = true;
      # NOT ProcSubset = "pid", and the reason is not about the collectors these runs select.
      # `subset=pid` hides every non-process file in /proc, /proc/sys included, and the
      # producer reads /proc/sys/kernel/hostname and /proc/sys/kernel/random/boot_id
      # UNCONDITIONALLY -- before `--only` is consulted, because they are resource attributes
      # rather than a measurement. With them hidden this unit still posts a batch in which
      # every body field is right and every record is anonymous: no host.name, no boot_id. On
      # a fleet that is not a degraded record, it is a record attributed to nobody, and it
      # fails silently because the reads are already Option-valued for the case where /proc is
      # not there at all. tests/time-dns-providers.nix asserts the envelope for exactly this.
      ProtectProc = "invisible";
      ProtectKernelTunables = true;
      ProtectKernelModules = true;
      ProtectControlGroups = true;
      ProtectClock = true;
      ProtectHostname = true;
      RestrictNamespaces = true;
      RestrictRealtime = true;
      RestrictSUIDSGID = true;
      LockPersonality = true;
      MemoryDenyWriteExecute = true;
      SystemCallFilter = [ "@system-service" ];
      SystemCallArchitectures = "native";
      RestrictAddressFamilies = [ "AF_UNIX" ];
    };
  };

  # The same invocation the timer runs, on the operator's PATH. `system-metrics --dry-run`
  # prints the batch the next run would send without sending it, which on a headless box
  # reached over the iroh tunnel is the only way to ask "what does it think the disk looks
  # like" without waiting for a tick. Built from collectArgs so the two cannot drift. It reads
  # btrfs's scrub results where btrfs-progs keeps them, so those need sudo here.
  collectCommand = pkgs.writeShellApplication {
    name = "system-metrics";
    text = ''
      exec ${lib.escapeShellArgs ([ (lib.getExe cfg.package) ] ++ collectArgs)} "$@"
    '';
  };
in
{
  options.common.systemMetrics = {
    # Opt-in, unlike most common.* features: it is only useful where a receiver is actually
    # listening, so the hosts that run one turn it on explicitly.
    enable = lib.mkEnableOption "reporting host metrics to a local monitoring-platform receiver";

    package = lib.mkOption {
      type = lib.types.package;
      default = pkgs.callPackage ../packages/system-metrics/package.nix { };
      defaultText = lib.literalExpression "pkgs.callPackage ../packages/system-metrics/package.nix { }";
      description = "The collector binary to run.";
    };

    socketPath = lib.mkOption {
      type = lib.types.path;
      default = "/run/monitoring-platform/monitoring-platform.sock";
      description = ''
        Unix socket to post to. Hosts should wire this from
        `services.mp-collector.socketPath` (the on-host forwarding collector) or from
        `services.monitoring-platform.socketPath` (a receiver on this host) rather than
        restating either default.

        The default is still the receiver's socket, because that is the only endpoint that
        exists on a host importing nothing else. Wiring it to the collector instead is what
        makes the receiver's location a property of one option on one service -- see the
        module header, and [](#opt-common.systemMetrics.viaCollector).
      '';
    };

    group = lib.mkOption {
      type = lib.types.str;
      default = "monitoring-platform";
      description = ''
        Group this producer joins in order to reach the socket. Membership is the entire
        access control at either end (both runtime directories are 0750 and group-owned), so
        this must match whichever service owns
        [](#opt-common.systemMetrics.socketPath) -- `services.mp-collector.group` or
        `services.monitoring-platform.group`.
      '';
    };

    viaCollector = lib.mkOption {
      type = lib.types.bool;
      readOnly = true;
      default = config.services ? mp-collector
        && config.services.mp-collector.enable
        && cfg.socketPath == config.services.mp-collector.socketPath;
      defaultText = lib.literalExpression
        "the on-host mp-collector is enabled and socketPath is its socket";
      description = ''
        Whether this producer posts through the on-host clock-correcting collector rather
        than straight at a receiver.

        Derived rather than set, and read-only, because it is not a policy -- it is a fact
        about where [](#opt-common.systemMetrics.socketPath) points. Anything that has to
        behave differently on the two paths (today: the clock gate below, and
        `modules/time-sync.nix`, which would otherwise re-arm it) reads this, so pointing the
        socket somewhere else cannot leave a stale assumption behind.

        The `?` guard is load-bearing: on a host that does not import the collector module
        the option does not exist, and reading it would be an evaluation error rather than a
        `false`.
      '';
    };

    resourceAttributes = lib.mkOption {
      type = lib.types.attrsOf lib.types.str;
      default = { };
      example = { "device.id" = "rpi5-budapest"; };
      description = ''
        Extra OTLP resource attributes attached to every record, queryable as
        `attr.resource.attributes.<key>`. `service.name` and `host.name` are always sent.
      '';
    };

    excludeFsTypes = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = import ../lib/exclude-fs-types.nix;
      description = ''
        Filesystem types not reported as `system.filesystem` measurements. Shared with the
        disk-space health check, so both agree on what counts as a real volume.
      '';
    };

    syncedMarker = lib.mkOption {
      type = lib.types.path;
      default = "/run/systemd/timesync/synchronized";
      description = ''
        The path whose existence means "the clock is synchronised".

        Which daemon owns the clock decides this, so it is an option rather than a constant:
        systemd-timesyncd writes the default path itself, while chrony writes nothing of the
        kind and `modules/time-sync.nix` points this at the marker its chrony-wait unit
        creates. Getting it wrong in either direction is silent -- a marker that never appears
        stops the collector forever, and one that appears too early puts pre-sync timestamps
        into a store that cannot delete them.
      '';
    };

    requireClockSync = lib.mkOption {
      type = lib.types.bool;
      default = !cfg.viaCollector && config.services.timesyncd.enable;
      defaultText = lib.literalExpression
        "!config.common.systemMetrics.viaCollector && config.services.timesyncd.enable";
      description = ''
        Skip runs until the clock is reported synchronised, by conditioning the unit on
        [](#opt-common.systemMetrics.syncedMarker).

        The Pi has no RTC battery, so between boot and the first sync its clock reads somewhere
        near the epoch. That timestamp is non-zero and therefore perfectly conforming, so the
        receiver stores it verbatim -- and the receiver has no retention (its SPEC lists that as
        a non-goal) while its read API sorts and paginates on `event_time`. A few 1970 rows
        would sit at the far end of every query forever. Losing the first sample or two of a
        boot is much the cheaper mistake.

        A skipped run is reported by systemd as a satisfied-condition no-op rather than a
        failure, which is the honest description: nothing is broken, the host just does not yet
        know what time it is.

        **Off by default once [](#opt-common.systemMetrics.viaCollector) holds**, because then
        it is no longer the cheaper mistake: the collector exists precisely to make the
        pre-sync window recoverable. It holds a batch stamped against an unsynchronised clock,
        rewrites the timestamps once the offset is known, and flushes marked
        `mp.clock.uncertain` if sync never arrives at all -- so the samples this gate would
        throw away are preserved and correctly dated instead. Keeping both would leave the
        correction path dead code on the one host that needs it. It is still an ordinary
        option: a host can set it back to `true`.

        Where it does apply, the default follows timesyncd only because that is the stock NixOS
        time source. It is not "off unless timesyncd": `modules/time-sync.nix` turns it back on
        when chrony owns the clock, which it must, since enabling chrony forces
        `services.timesyncd.enable` to false and would otherwise switch this gate off on
        precisely the host that needs it.
      '';
    };

    cpuSampleSeconds = lib.mkOption {
      type = lib.types.ints.positive;
      default = 1;
      description = ''
        Seconds between the two /proc/stat samples the CPU utilisation is derived from. The
        run blocks for this long, so it is also the floor on the unit's duration.
      '';
    };

    sysfsRoot = lib.mkOption {
      type = lib.types.path;
      default = "/sys";
      description = ''
        Root of sysfs: where the zram devices, the block devices behind `system.drive`, the
        btrfs filesystems' own counters, and the kernel's oops, warn and
        lockup counters of `system.host` are read.
      '';
    };

    hwmonRoot = lib.mkOption {
      type = lib.types.path;
      default = "${cfg.sysfsRoot}/class/hwmon";
      defaultText = lib.literalExpression ''"''${config.common.systemMetrics.sysfsRoot}/class/hwmon"'';
      description = ''
        Directory of hwmon chips to sweep for `system.sensor`.

        Separate from [](#opt-common.systemMetrics.sysfsRoot) so a VM test can point it at a
        fixture tree without also redirecting the zram sweep, which has real devices to read in
        a guest. A QEMU guest has essentially no hwmon at all, so without a fixture
        `system.sensor` is a record no test could assert anything about -- and the sweep's real
        subject is exactly the shapes a guest lacks: chips without a `_label`, two chips sharing
        a `name`, and the `_alarm` spellings.
      '';
    };

    profilesDir = lib.mkOption {
      type = lib.types.path;
      default = "/nix/var/nix/profiles";
      description = "Directory whose `system-*-link` entries are counted as `generation.count`.";
    };

    successDir = lib.mkOption {
      type = lib.types.path;
      default = "/var/lib/common-monitoring";
      description = ''
        Directory of `<unit>.last-success` markers, reported as
        `system.unit.last_success_seconds_ago`.

        Written by `modules/monitoring.nix` from the monitored unit's own `OnSuccess=`, which is
        what makes it different from `active_enter_seconds_ago`: a run that failed never touches
        the marker, while a failing unit keeps refreshing its activation timestamp. "Last
        succeeded" is therefore not derivable from unit state, and is the one field the health
        report has that nothing else does.
      '';
    };

    flakeLock = {
      path = lib.mkOption {
        type = lib.types.nullOr lib.types.path;
        default = "/etc/nixos/flake.lock";
        description = ''
          Deployed `flake.lock`, read for the `common_*` fields of `system.host`. Null leaves
          them null, which is what a VM test that has no `/etc/nixos` gets.

          Reports what the lock says, not what the running system was built from: a
          `--override-input common ...` build leaves the lock untouched. Same property the
          Healthchecks report has always had.
        '';
      };

      input = lib.mkOption {
        type = lib.types.str;
        default = "common";
        description = ''
          `flake.lock` node whose locked revision is reported. Matches
          [](#opt-common.monitoring.flakeLock.input) so the two never disagree about which input
          "common" means.
        '';
      };
    };

    units = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = defaultUnits;
      defaultText = lib.literalMD "the units of whichever `common.*` features this host enables";
      description = ''
        Units reported as `system.unit`. Units that are failing or restart-looping are always
        reported whether they are listed here or not, so this list is about units whose *health*
        matters even while they look fine.

        Derived from the host's own configuration rather than hardcoded: a name that matches no
        unit produces a record of nulls, which is indistinguishable from a healthy unit that
        happens to be idle.

        `system-metrics.service` is deliberately absent. A `Type=oneshot` unit is `activating`
        until its ExecStart exits, so the producer observing itself would report `activating` on
        every single run -- and its real failure mode, not running at all, is already visible as
        a gap in the timestamps.

        `system-metrics-dns.service` **is** present, and the difference is which unit does the
        observing. The DoH collection is a different oneshot on a six-hourly timer, so the
        fifteen-minute producer sees it idle and `active_enter_seconds_ago` reports when it last
        ran. Nor is its absence self-evident the way the main producer's is: at four runs a day,
        `system.dns_provider` rows quietly ceasing looks much like the cadence they were always
        arriving at.
      '';
    };

    timers = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = defaultTimers;
      defaultText = lib.literalMD "the timers of whichever `common.*` features this host enables";
      description = ''
        Timers reported as `system.timer`, carrying only `next_elapse_seconds_until` -- "is this
        still scheduled". When it last ran is already `active_enter_seconds_ago` on the service
        the timer triggers, so recording it here too would be one fact in two places.
      '';
    };

    timeProviders = lib.mkOption {
      type = lib.types.attrsOf (lib.types.submodule {
        options = {
          hostname = lib.mkOption {
            type = lib.types.str;
            description = "The name chrony knows this provider by, i.e. what `chronyc -N` prints.";
          };
          operator = lib.mkOption {
            type = lib.types.str;
            description = "The organisation that runs it.";
          };
        };
      });
      default = configuredNtsProviders;
      defaultText = lib.literalMD
        "the entries of `lib/nts-servers.nix` this host points chrony at";
      description = ''
        NTS providers reported as `system.time_provider`, one record each, keyed by the attribute
        name.

        None of this comes out of chrony, which is why it is configuration rather than discovery.
        `chronyc -N` prints the hostname from chrony's own config (`ptbtime1.ptb.de`), never the
        key (`ptb1`), and `operator` is not a chrony concept at any level -- it exists because the
        quorum rule counts organisations rather than hostnames, and two PTB machines are one
        failure. Both live in `lib/nts-servers.nix`.

        Derived from [](#opt-common.timeSync.servers) rather than hardcoded, so a host that points
        chrony at a subset reports that subset. A hostname `lib/nts-servers.nix` does not describe
        is left out rather than reported under a guessed operator: an operator invented here would
        make two servers look like two independent votes when nothing knows whether they are.

        Empty disables the record and drops `--chronyc` from the invocation entirely.
      '';
    };

    dnsProviders = lib.mkOption {
      type = lib.types.attrsOf lib.types.str;
      default = lib.mapAttrs (_: e: e.hostname) configuredDohProviders;
      defaultText = lib.literalMD
        "the `lib/doh-stamps.nix` endpoints this host gives dnscrypt-proxy, mapped to their hostname";
      description = ''
        DoH providers reported as `system.dns_provider`, one record each, mapped to the hostname
        that stamp dials.

        The names need no translation, unlike the NTS side: `server_names` is
        `builtins.attrNames doh.stamps`, so what `lib/doh-stamps.nix` calls a provider is literally
        what turns up in dnscrypt-proxy's journal.

        The hostname and **not** the stamp's address family, which is the opposite of the obvious
        choice. dnscrypt-proxy pins a stamp's address in a map keyed by hostname -- one slot, last
        writer wins -- so two stamps sharing a hostname both dial whichever address won, and a
        `-ipv6` entry can answer over v4. `lib/doh-stamps.nix` documents the race and
        `tests/doh-upstream.nix` has observed it in both directions, which is why six of the twelve
        endpoints are stamped in one family alone and `tests/doh-endpoints.nix` puts a floor under
        that count.

        So the family in a provider's name is a label, not a promise, and reporting it as an
        attribute would have dressed a coin flip up as a fact. It is also already a suffix of the
        `provider` attribute, so nothing is lost -- and beware that the suffix carries exactly the
        same caveat there.

        The hostname is the fact underneath it. Two records sharing one are one dial target and so
        one failure, which is what [](#opt-common.systemMetrics.timeProviders)'s `operator` says
        for the NTS side. It also makes "is this entry's family suffix trustworthy" answerable from
        the records alone: it is trustworthy exactly when no other configured record shares its
        hostname.

        Empty disables the record and its timer.
      '';
    };

    dns = {
      unit = lib.mkOption {
        type = lib.types.str;
        default = "dnscrypt-proxy.service";
        description = "Unit whose journal the DoH refresh reports are read from.";
      };

      windowSeconds = lib.mkOption {
        type = lib.types.ints.positive;
        default = 21600;
        description = ''
          How far back the `system.dns_provider` journal read reaches.

          **Must span dnscrypt-proxy's `cert_refresh_delay`**, and an assertion below enforces it.
          That refresh is the only thing that probes every configured server, so a window shorter
          than it contains no pass at all and every provider reports `ok` absent -- not failed,
          which is the honest reading, but also not useful. At the stock 240-minute refresh a
          six-hour window always contains a complete pass, and consecutive runs at
          [](#opt-common.systemMetrics.dns.timerConfig)'s cadence tile the timeline with neither a
          gap nor a double count.

          The coupling is the reason `modules/doh.nix` pins `cert_refresh_delay` explicitly rather
          than leaving it at dnscrypt-proxy's default: a version bump that changed that default
          would otherwise silently empty this record with no error anywhere.
        '';
      };

      timerConfig = lib.mkOption {
        type = lib.types.attrsOf lib.types.anything;
        default = {
          OnBootSec = "10m";
          OnUnitActiveSec = "6h";
          AccuracySec = "5m";
        };
        description = ''
          systemd timer configuration for the DoH collection.

          Six-hourly rather than the fifteen minutes the rest of the producer runs at, because the
          underlying probe is four-hourly: at the faster cadence fifteen of every sixteen rows
          would re-report one probe with only `probe_age_seconds` moving, which is ~420k rows a
          year against ~17k for the same information. Detection latency is the price -- up to four
          hours for the refresh to notice plus up to six for a run to observe it -- and it is the
          right trade here, because a pool that has failed *completely* stops answering and
          `common.connectivityWatchdog` reboots on that within three hours. What this record is
          for is the slow erosion above that floor, which no fuse catches.

          `OnBootSec` is later than the main collector's so the two do not contend on a cold boot,
          and `AccuracySec` is generous because nothing here is time-critical -- it lets systemd
          coalesce the wakeup rather than waking the box alone for it.
        '';
      };
    };

    bootPartition = {
      enable = lib.mkOption {
        type = lib.types.bool;
        default = commonFeature [ "bootPartitionCheck" "enable" ] false;
        defaultText = lib.literalExpression "config.common.bootPartitionCheck.enable";
        description = ''
          Whether to run the boot partition check and report its result as
          `system.boot_partition_check`.
        '';
      };

      timerConfig = lib.mkOption {
        type = lib.types.attrsOf lib.types.anything;
        default = {
          OnBootSec = "10m";
          OnUnitActiveSec = "6h";
          AccuracySec = "5m";
        };
        description = "systemd timer configuration for the boot partition check.";
      };
    };

    journalWindowSeconds = lib.mkOption {
      type = lib.types.ints.positive;
      default = 900;
      description = ''
        How far back the `system.journal` counts reach. Should match the collection interval:
        the producer holds no state, so there is no journal cursor to resume from and the window
        is simply `now - this`. A message landing on the boundary may be counted twice or missed,
        which is tolerable for a count in a way it would never be for log text.
      '';
    };

    smart = {
      enable = lib.mkEnableOption ''
        adding SMART health to the `system.drive` records -- `passed`, `power_on_hours`, and the
        `system.drive.nvme` / `system.drive.sata` sub measurements. The drive records themselves,
        with the block layer's I/O counters, are produced on every host either way: they come from
        sysfs, which this unit can read as it stands.

        Off by default because it is the one collector that cannot run inside this unit's
        sandbox as it stands: smartctl needs raw access to the block device, so enabling this
        drops `PrivateDevices`, grants `CAP_SYS_RAWIO` and allows block devices through
        `DeviceAllow`. Worth it on a laptop with an NVMe whose wear level is the only warning
        you get; pointless on the Pi, whose SD card exposes no SMART at all
      '';

      package = lib.mkOption {
        type = lib.types.package;
        default = pkgs.smartmontools;
        defaultText = lib.literalExpression "pkgs.smartmontools";
        description = "Package providing `smartctl`.";
      };
    };

    irohFailsafe = {
      enable = lib.mkOption {
        type = lib.types.bool;
        default = commonFeature [ "irohSsh" "enable" ] false;
        defaultText = lib.literalExpression "config.common.irohSsh.enable";
        description = ''
          Report `system.iroh_failsafe`: whether the failsafe has opened port 22, and when it
          last engaged.

          "Port 22 open" is the presence of the failsafe's tagged rule in the firewall -- there
          is no static 22-accept, so that tag is the only thing that ever opens it. Reading the
          rule set needs `CAP_NET_ADMIN`, which enabling this grants.
        '';
      };

      marker = lib.mkOption {
        type = lib.types.path;
        default = "/var/lib/iroh-ssh-failsafe/last-engaged";
        description = "Marker `modules/iroh-ssh.nix` refreshes while the failsafe holds port 22 open.";
      };

      ruleTag = lib.mkOption {
        type = lib.types.str;
        default = "iroh-ssh-failsafe";
        description = "Comment the failsafe tags its runtime nftables rule with.";
      };
    };

    tools = {
      nftables = lib.mkOption {
        type = lib.types.package;
        default = pkgs.nftables;
        defaultText = lib.literalExpression "pkgs.nftables";
        description = "Package providing `nft`, used to read the firewall's input-allow chain.";
      };

      chrony = lib.mkOption {
        type = lib.types.package;
        default = config.services.chrony.package;
        defaultText = lib.literalExpression "config.services.chrony.package";
        description = ''
          Package providing `chronyc`, used to read `system.time_provider`.

          Separate from `services.chrony.package` so a VM test can point it at a fixture without
          also replacing the daemon the rest of the host depends on -- the same reason
          [](#opt-common.systemMetrics.smart.package) is its own option.
        '';
      };

      chronyGroup = lib.mkOption {
        type = lib.types.str;
        default = "chrony";
        description = ''
          Group owning chronyd's command socket directory, which the producer must join to read
          `system.time_provider`.

          A plain string rather than a reference to `services.chrony.group`, because nixpkgs'
          chrony module has no such option: it hardcodes the name, in a tmpfiles rule and nowhere
          else. Naming it here at least makes the dependency visible, and gives a host whose
          chrony is packaged differently somewhere to say so.
        '';
      };

      chronyRuntimeDir = lib.mkOption {
        type = lib.types.path;
        default = "/run/chrony";
        description = ''
          Directory holding chronyd's command socket, which the producer needs **write** access
          to.

          Not a typo for read access. `chronyc` does not simply connect to `chronyd.sock`: it
          binds a reply socket of its own in the same directory, under `chronyc.$PID/$RANDOM/`,
          because chronyd has to be able to send the answer back to a path it can see (chrony's
          client.c, `open_unix_socket`). So the unit needs this in `ReadWritePaths` on top of
          membership of [](#opt-common.systemMetrics.tools.chronyGroup) -- `ProtectSystem=strict`
          would otherwise leave it read-only and every read would fail, reporting nulls that look
          exactly like a chrony with nothing to say.

          Compiled into chrony rather than configured, so like the group there is no nixpkgs
          option to read it from.
        '';
      };

      chronySocket = lib.mkOption {
        type = lib.types.path;
        default = "${cfg.tools.chronyRuntimeDir}/chronyd.sock";
        defaultText = lib.literalExpression ''"''${config.common.systemMetrics.tools.chronyRuntimeDir}/chronyd.sock"'';
        description = ''
          chronyd's command socket.

          The producer needs write permission on it -- connecting to a unix *datagram* socket is a
          write, not a read -- which is why this is named separately from the directory: the two
          are chmod'd together and both are necessary.

          It is also the only endpoint that answers the whole command set. chronyd grants
          `full_access` to the unix socket alone; requests arriving on the UDP command port get a
          restricted set that excludes `authdata`, so a fallback to it would silently cost every
          NTS field.
        '';
      };
    };

    timerConfig = lib.mkOption {
      type = lib.types.attrsOf lib.types.anything;
      default = {
        OnBootSec = "5m";
        OnUnitActiveSec = "15m";
        AccuracySec = "30s";
      };
      description = ''
        systemd timer configuration for the collector.

        15 minutes rather than something finer because the receiver has no retention -- its
        SPEC lists retention and downsampling as non-goals -- so every sample is permanent, and
        on the Pi permanent means on a 29 GB SD card.

        Measured cost, taken from the Pi's own store: 4382 rows over 8.18 days at ~610 bytes a
        row on disk, i.e. the five-record batch this producer started with came to roughly 200k
        rows a year. A batch is now closer to 40 records -- sensors, watched units, timers -- so
        budget on the order of 1.3M rows and ~800 MB a year, against 16 GB free. Halving the
        interval doubles both.

        If that becomes the binding constraint, the cheapest saving is per-record cadence rather
        than a slower timer: SMART health (`passed`, `power_on_hours`, the `system.drive.nvme` /
        `.sata` sub measurements) changes on the scale of days and is sampled 96 times a day purely
        because it shares this schedule. Not the drives' I/O counters, though: they are only worth
        their resolution, and a slower cadence would hide exactly the bursts they exist to show.

        Deliberately no `Persistent`: a measurement describes the moment it was taken, so
        catching up on samples missed while the host was off would record the present under
        past timestamps.
      '';
    };
  };

  config = lib.mkIf cfg.enable {
    assertions = [
      {
        assertion = cfg.group != "";
        message = "common.systemMetrics.group must name the socket's owning group.";
      }
      {
        # Every tick would fail against a socket nothing is serving: a loud unit that says
        # nothing useful. Only checkable where the receiver's module is in the imports list at
        # all -- on other hosts its options do not exist, hence the `?` guard.
        assertion = !(config.services ? monitoring-platform)
          || config.services.monitoring-platform.enable
          || cfg.socketPath != config.services.monitoring-platform.socketPath;
        message = ''
          common.systemMetrics posts to ${cfg.socketPath}, but
          services.monitoring-platform.enable is false on this host. Enable the receiver, point
          common.systemMetrics.socketPath at another one, or disable common.systemMetrics.
        '';
      }
      {
        # The same trap one hop earlier, and the likelier one now that the hosts point at the
        # collector: importing collector-module.nix and wiring socketPath from it, but never
        # setting `enable`. Same `?` guard, same reason.
        assertion = !(config.services ? mp-collector)
          || config.services.mp-collector.enable
          || cfg.socketPath != config.services.mp-collector.socketPath;
        message = ''
          common.systemMetrics posts to ${cfg.socketPath}, but services.mp-collector.enable is
          false on this host. Enable the collector, point common.systemMetrics.socketPath at a
          receiver directly, or disable common.systemMetrics.
        '';
      }
      {
        # The whole DoH record rests on this inequality. dnscrypt-proxy's refresh is the only
        # thing that probes every configured server, so a window that does not span one contains
        # no pass, and `ok` is absent for every provider on every run -- a record that is
        # perfectly well-formed, never alarms, and says nothing. Exactly the failure this feature
        # exists to avoid, so it is a build error rather than a silence.
        assertion =
          cfg.dnsProviders == { } || cfg.dns.windowSeconds >= certRefreshMinutes * 60;
        message = ''
          common.systemMetrics.dns.windowSeconds is ${toString cfg.dns.windowSeconds}, but
          dnscrypt-proxy refreshes its servers every ${toString certRefreshMinutes} minutes
          (${toString (certRefreshMinutes * 60)}s). A window shorter than the refresh interval
          contains no probe of most providers, so system.dns_provider would report `ok` as absent
          on nearly every run. Raise common.systemMetrics.dns.windowSeconds to at least
          ${toString (certRefreshMinutes * 60)}, or lower
          services.dnscrypt-proxy.settings.cert_refresh_delay.
        '';
      }
      {
        # SupplementaryGroups names a group that would not exist, and systemd refuses to start a
        # unit whose supplementary group is unresolvable -- so this would be a every-tick failure
        # with a message about users rather than about time.
        assertion = cfg.timeProviders == { } || config.services.chrony.enable;
        message = ''
          common.systemMetrics.timeProviders names ${toString (lib.length (lib.attrNames cfg.timeProviders))}
          NTS provider(s), but services.chrony.enable is false on this host. The record is read
          from chronyd's command socket, so there is nothing to read and the unit would fail on
          its missing "${cfg.tools.chronyGroup}" group. Enable chrony, or set
          common.systemMetrics.timeProviders to { }.
        '';
      }
      {
        # Membership of the wrong group leaves the socket unreachable and every tick failing,
        # which is loud but says nothing about the cause. Checked against whichever service the
        # producer resolved to, so a half-moved wiring (collector socket, receiver group) is a
        # build error rather than a runtime one.
        assertion = !cfg.viaCollector || cfg.group == config.services.mp-collector.group;
        message = ''
          common.systemMetrics posts through the collector at ${cfg.socketPath} but joins the
          group "${cfg.group}", while that socket is owned by
          "${config.services.mp-collector.group}". Access is the mode on the containing runtime
          directory, so every run would fail on permissions. Wire common.systemMetrics.group
          from services.mp-collector.group.
        '';
      }
    ];

    environment.systemPackages = [ collectCommand ];

    # Makes chronyd's command socket reachable by its own group, which membership alone does NOT
    # achieve. nixpkgs' chronyd unit sets `UMask=0027`, and that masks the group-write bit off
    # both things chronyc needs:
    #
    #   /run/chrony             chrony asks for 0770 and gets 0750 -- but chronyc does not merely
    #                           connect, it binds a reply socket of its own in this directory
    #                           (client.c, `open_unix_socket`), which 0750 forbids.
    #   /run/chrony/chronyd.sock  lands at 0750, and *connecting* to a unix datagram socket needs
    #                           write permission on it, not read.
    #
    # `+` so the chmod runs as root rather than as the sandboxed service, and ExecStartPost so it
    # runs after the socket has been bound -- chronyd is Type=notify and binds cmdmon before it
    # signals readiness. Re-applied on every chronyd restart, which a tmpfiles rule would not be.
    #
    # `-` as well, and it is the more important half. Without it systemd treats a non-zero exit
    # here as a failure of the START JOB and stops chronyd: a chmod that exists only so a
    # monitoring record can be read would take the host's only time source down with it, on a Pi
    # whose clock has no RTC battery to fall back on. That is the same inversion the `-` on
    # `ReadWritePaths` below is there to prevent, and the blast radius is larger here. Everything
    # this command touches is outside this module's control -- the compiled-in socket path, whether
    # a future chronyd still binds cmdmon before READY=1, whatever a host has overridden
    # `tools.chronySocket` to -- so the failure it must not cause is exactly the one it cannot
    # rule out. Ignored, a failed chmod costs the time record its NTS fields and nothing else.
    #
    # Scoped to these two paths rather than relaxing the unit's UMask, which would also make
    # chrony.keys and the drift file group-writable -- and this group now contains a producer that
    # has no business writing either.
    #
    # Worth doing at all because the alternative is not read-only access, it is WRONG DATA: with
    # the socket unreachable chronyc silently falls back to the UDP command port on 127.0.0.1,
    # which chronyd serves with `full_access = 0` (cmdmon.c). `authdata` is not among the commands
    # allowed there, so `sources` would keep working while every NTS field came back null --
    # indistinguishable from a provider that has never established keys.
    # The condition sits on the SERVICE rather than on `ExecStartPost`, which is not a style
    # choice: `types.attrsOf` drops a member whose whole definition discharges to nothing, but an
    # `mkIf` deeper than that leaves the attribute name behind with the rest of the submodule at
    # its defaults. Written as `systemd.services.chronyd.serviceConfig.ExecStartPost = mkIf ...`
    # this module would emit a `chronyd.service` carrying no ExecStart on every host that has no
    # chrony -- which per `configuredNtsProviders` above is every VM test node -- and systemd
    # refuses to load such a unit. Silent, because nothing pulls it in.
    systemd.services.chronyd = lib.mkIf (cfg.timeProviders != { }) {
      serviceConfig.ExecStartPost = [
        "-+${pkgs.coreutils}/bin/chmod g+w ${cfg.tools.chronyRuntimeDir} ${cfg.tools.chronySocket}"
      ];
    };

    systemd.services.system-metrics = {
      description = "Report host measurements to the local monitoring platform";
      # Ordering only, not Requires: both the collector and the receiver are Type=notify, so
      # After really does mean "the socket is bound and accepting" rather than "the process
      # forked". A run with nothing listening should fail loudly on the timer rather than drag
      # a service in.
      #
      # Only the hop this host posts to, never both. Naming the receiver is not free on a host
      # that posts through the collector: a schema migration can hold the receiver in `activating`
      # for hours (it extends its own start timeout, monitoring-platform SPEC.md §9.2), every run
      # in that window would queue behind it, and buffering through exactly that is the
      # collector's job.
      after = [
        (if cfg.viaCollector then "mp-collector.service" else "monitoring-platform.service")
        "time-sync.target"
      ];

      # The measured half of "only report once the clock is real"; see requireClockSync. A
      # condition, not a check inside the collector, because systemd already knows how to skip
      # a unit without calling it a failure -- and because the marker is timesyncd's own answer
      # rather than this module guessing at a plausible date.
      unitConfig.ConditionPathExists = lib.mkIf cfg.requireClockSync cfg.syncedMarker;

      serviceConfig = {
        Type = "oneshot";
        # The binary directly rather than collectCommand, so `systemctl cat` shows the flags
        # this run was configured with instead of an opaque wrapper path.
        ExecStart = lib.escapeShellArgs (
          [ (lib.getExe cfg.package) ]
          ++ collectArgs
          ++ [ "--btrfs-scrub-dir" "/run/${scrubStatusRuntimeDir}" ]
        );
        # `+` for root, `-` because a copy that fails costs the scrub fields and must not cost the
        # rest of the batch.
        ExecStartPre = "-+${copyScrubStatus}";
        RuntimeDirectory = scrubStatusRuntimeDir;

        # The collector needs no identity of its own and no state; the one privilege it does
        # need is membership of the receiver's group, which is what gates the socket.
        #
        # systemd-journal is the second: a DynamicUser unit sees only its own logs, so without
        # it `system.journal` would count this unit's own messages and nothing else -- zero on
        # every healthy run, which reads exactly like a quiet host.
        # chrony is the third, and only where the time record is on: chronyc does not merely read
        # /run/chrony/chronyd.sock, it creates its own reply socket in that directory (chrony's
        # client.c binds one under `dirname(server_path)`), so it needs WRITE access there --
        # which is why group membership is the mechanism and the directory is 0770 chrony:chrony.
        DynamicUser = true;
        SupplementaryGroups =
          [ cfg.group "systemd-journal" ]
          ++ lib.optional (cfg.timeProviders != { }) cfg.tools.chronyGroup;

        # Generous next to a cpuSampleSeconds-long run: the point is to kill a run wedged on
        # an unresponsive socket before the next tick, not to police collection speed.
        TimeoutStartSec = "${toString (cfg.cpuSampleSeconds + 60)}s";

        NoNewPrivileges = true;
        ProtectSystem = "strict";
        # chronyc binds a reply socket beside chronyd's, so this directory has to be writable --
        # see tools.chronyRuntimeDir. Group membership alone is not enough: ProtectSystem=strict
        # would leave it read-only, and the failure is silent, since a chronyc that cannot answer
        # degrades to the same nulls as a chrony with nothing to say.
        #
        # `-` because NOTHING ELSE CREATES THIS DIRECTORY: chronyd mkdirs it itself at startup
        # (chrony's conf.c, `UTI_CreateDirAndParents`), and nixpkgs' chrony module declares
        # neither a RuntimeDirectory nor a tmpfiles rule for it -- its rules cover the state
        # directory only. So on a boot where chronyd never started, /run/chrony does not exist,
        # and an unprefixed entry here fails namespace setup (226/NAMESPACE) rather than being
        # ignored, taking the ENTIRE run with it: cpu, memory, filesystem, drive, sensor, unit,
        # timer and journal records all lost because the time daemon is down. That is the
        # inversion this crate's header warns about -- the least important field destroying the
        # most important data -- and it is worst exactly when the host is already in trouble.
        # Prefixed, a missing directory costs the time record its fields and nothing else, which
        # is also the honest reading: chronyd is not running, so chrony has nothing to say.
        ReadWritePaths = lib.mkIf (cfg.timeProviders != { }) [ "-${cfg.tools.chronyRuntimeDir}" ];
        # Reading the firewall's rule set is a privileged operation even though it changes
        # nothing; smartctl needs to issue device commands. Both are granted only when the
        # record that needs them is switched on, so the default sandbox is unchanged.
        # Joined into a string rather than left a list, because the all-off case is the one that
        # matters: NixOS renders a serviceConfig list as one line per element, so with neither
        # record on this would emit no CapabilityBoundingSet= at all and the unit would keep the FULL
        # default set. "The default sandbox is unchanged" above would then be exactly backwards --
        # unchanged means unbounded. A joined string gives systemd one space-separated assignment
        # when there is something to grant, and `CapabilityBoundingSet=` (reset to empty) when there
        # is not.
        CapabilityBoundingSet = lib.concatStringsSep " " (
          lib.optional cfg.irohFailsafe.enable "CAP_NET_ADMIN"
          ++ lib.optional cfg.smart.enable "CAP_SYS_RAWIO"
        );
        AmbientCapabilities =
          lib.optional cfg.irohFailsafe.enable "CAP_NET_ADMIN"
          ++ lib.optional cfg.smart.enable "CAP_SYS_RAWIO";
        # NOT `true`: that replaces /home with an empty tmpfs, and this unit walks the mount
        # table -- a separate /home would then be reported as a tmpfs, i.e. dropped by
        # excludeFsTypes, and silently disappear from the results on a healthy host.
        ProtectHome = "read-only";
        # Safe only because tmpfs is in excludeFsTypes; otherwise the per-unit /tmp would be
        # reported as a filesystem that no other process on the host can see.
        PrivateTmp = true;
        # smartctl talks to the block device directly, and a private /dev has no block devices
        # in it at all -- so with SMART on, the sweep would scan nothing and quietly report no
        # drives on a host that has them.
        PrivateDevices = !cfg.smart.enable;
        DeviceAllow = lib.mkIf cfg.smart.enable [ "block-* r" ];
        ProtectKernelTunables = true;
        ProtectKernelModules = true;
        ProtectControlGroups = true;
        ProtectClock = true;
        ProtectHostname = true;
        # Hides other processes, which this unit never reads. NOT ProcSubset = "pid": that would
        # hide /proc/meminfo, /proc/stat and /proc/loadavg, i.e. every input it has -- and, less
        # obviously, /proc/sys/kernel/hostname and /proc/sys/kernel/random/boot_id, which every
        # batch carries as resource attributes whatever collectors it ran. The second half is
        # the one to remember: it applies to ANY invocation of this binary, including one that
        # collects nothing this unit collects. See system-metrics-dns below.
        ProtectProc = "invisible";
        RestrictNamespaces = true;
        RestrictRealtime = true;
        RestrictSUIDSGID = true;
        LockPersonality = true;
        MemoryDenyWriteExecute = true;
        SystemCallFilter = [ "@system-service" ];
        SystemCallArchitectures = "native";
        # Same kernel-enforced local-only guarantee the receiver gives itself: this producer
        # talks to unix sockets -- the receiver's, and the system bus that `systemctl show`
        # goes through -- and has no business opening a network connection. AF_NETLINK is what
        # nft needs to read the rule set, and is only allowed where that record is on.
        RestrictAddressFamilies = [ "AF_UNIX" ] ++ lib.optional cfg.irohFailsafe.enable "AF_NETLINK";
      };
    };

    systemd.timers.system-metrics = {
      wantedBy = [ "timers.target" ];
      timerConfig = cfg.timerConfig // { Unit = "system-metrics.service"; };
    };

    # The DoH half, on its own six-hourly schedule. A separate unit rather than a branch inside
    # the one above, because the producer holds no state -- there is nowhere for it to remember
    # "I last did the DoH read four hours ago", so the only thing that can run a subset on a
    # slower cadence is a second timer.
    systemd.services.system-metrics-dns = lib.mkIf (cfg.dnsProviders != { }) (lib.mkMerge [
      slowService
      {
        description = "Report DoH upstream health to the local monitoring platform";
        serviceConfig = {
          ExecStart = lib.escapeShellArgs ([ (lib.getExe cfg.package) ] ++ dnsCollectArgs);
          SupplementaryGroups = [ "systemd-journal" ];
          # No CPU sample to wait out; this is one journalctl read and one post.
          TimeoutStartSec = "60s";
        };
      }
    ]);

    systemd.timers.system-metrics-dns = lib.mkIf (cfg.dnsProviders != { }) {
      wantedBy = [ "timers.target" ];
      timerConfig = cfg.dns.timerConfig // { Unit = "system-metrics-dns.service"; };
    };

    # The boot partition check, six-hourly too. It reads the raw disk, so root runs it ahead of the
    # producer and leaves the result in the unit's own runtime directory -- which systemd removes
    # after every run, so a check that could not run leaves a null behind, not the last answer.
    systemd.services.system-metrics-boot-partition = lib.mkIf cfg.bootPartition.enable (lib.mkMerge [
      slowService
      {
        description = "Check the boot partition and report it to the local monitoring platform";
        serviceConfig = {
          ExecStartPre = "-+${recordBootPartition}";
          ExecStart = lib.escapeShellArgs ([ (lib.getExe cfg.package) ] ++ bootPartitionCollectArgs);
          RuntimeDirectory = bootPartitionRuntimeDir;
          # PrivateDevices also closes the unit's device cgroup, which `+` does not get around.
          DeviceAllow = map (device: "${device} r")
            [ config.common.bootPartitionCheck.disk config.common.bootPartitionCheck.partition ];
          # A second's work, but on an SD card that a build may be keeping busy.
          TimeoutStartSec = "5min";
        };
      }
    ]);

    systemd.timers.system-metrics-boot-partition = lib.mkIf cfg.bootPartition.enable {
      wantedBy = [ "timers.target" ];
      timerConfig = cfg.bootPartition.timerConfig // { Unit = "system-metrics-boot-partition.service"; };
    };
  };
}
