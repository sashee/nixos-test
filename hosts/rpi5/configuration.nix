{ config, pkgs, lib, dotfiles, nixpkgs-stable, nixpkgs-unstable, ... }:
let
  inherit (pkgs.stdenv.hostPlatform) system;
  stable   = import nixpkgs-stable   { inherit system; config.allowUnfree = true; };
  unstable = import nixpkgs-unstable { inherit system; config.allowUnfree = true; };
  nixUtils = import "${dotfiles}/lib.nix" {
    pkgs  = stable;
    inherit unstable;
    nixgl = null;
    # Headless box, so the GUI programs go. Measured 2026-07-29 by diffing the nixUtils
    # closure with and without vlc + flameshot + keepassxc + claude: 7.26 GB -> 5.74 GB,
    # i.e. 1.52 GB and 385 of 2421 paths, and nothing outside this env references any of
    # them. The tail is bigger than the programs themselves suggest -- vlc drags in
    # qtdeclarative-5.15, openjdk-jre, samba, flite and freepats; keepassxc/flameshot drag
    # in Qt 6 + gtk4; and one of them pulls a *second* systemd build (distinct store path
    # from the system's own).
    #
    # The path count matters as much as the bytes: `nix` accumulates narinfo metadata per
    # path, and that growth (measured at 5.9 GB) is what forced a mid-build process restart
    # during the 2026-07-29 upgrade, so 16% fewer paths directly lowers the peak.
    #
    # opencode came off separately, and only became skippable with the dotfiles bump that
    # split host-tools-mcp into its own program: mcp-register/-prefix and the broker used
    # to ride on opencode's and claude's `scripts`, so dropping both agents would have
    # taken the registration CLIs -- the way this headless box is driven -- with them.
    skip  = [
      "chromium"
      "vkquake"
      "libreoffice"
      "tor-browser"
      "vlc"
      "flameshot"
      "keepassxc"
      "claude"
      "opencode"
    ];
  };
  no = lib.mkForce lib.kernel.no;
  yes = lib.mkForce lib.kernel.yes;
  # mkRpi5 passes no specialArgs beyond dotfiles/nixpkgs-*, so the helper that builds the
  # rest: URL and names the backend credentials is imported rather than injected.
  resticLib = import ../../lib/restic.nix { inherit lib; };
in
{
  imports = [
    ../../modules/nix-settings.nix
    ../../modules/io-scheduler.nix
    ../../modules/doh.nix
    ../../modules/restic.nix
    ../../modules/auto-upgrade.nix
    ../../modules/monitoring.nix
    ../../modules/system-metrics.nix
    ../../modules/detected-devices.nix
    ../../modules/inverter-monitoring.nix
    ../../modules/bms-monitoring.nix
    ../../modules/time-sync.nix
    ../../modules/wifi.nix
    ../../modules/connectivity-fallback.nix
    ../../modules/connectivity-watchdog.nix
    ../../modules/iroh-ssh.nix
    ../../modules/monitoring-platform-tunnel.nix
    ../../modules/pw-mgr-tunnel.nix
    ../../modules/media-store-tunnel.nix
    ../../modules/thingspeak.nix
    ../../modules/required-kernel-modules.nix
    # Spec: taint bit E is not set (spec/features/system/system.md).
    ../../modules/kernel-module-certificates.nix
    # The U-Boot boot-state machine. Enabled by ./boot-hardware.nix (mkRpi5), whose card it
    # needs; imported here so test nodes run the same logic against a test disk.
    ../../modules/rpi-bootloader.nix
    # The check of its partition table and FAT partition, which rpi-bootloader.nix turns on.
    ../../modules/boot-partition-check.nix
    # Same default-deny inbound firewall as the laptops (nftables backend,
    # allowPing=false + ICMP echo-drop pre-table). The iroh tunnel is unaffected;
    # the setup-portal ports are opened at runtime, on the AP interface, only while setup mode runs.
    ../../modules/firewall.nix
    # Periodic scrub of the btrfs root (spec/features/partitions/main.md). On because
    # ./boot-hardware.nix makes / btrfs; test nodes on QEMU's ext4 root leave it off.
    ../../modules/btrfs-scrub.nix
  ];

  # Daily boot-generation auto-upgrade: pulls the latest `common` from the host
  # flake and rebuilds. Active once /etc/nixos#rpi5 exists (common on github).
  common.autoUpgrade.enable = true;
  common.autoUpgrade.flake = "/etc/nixos#rpi5";
  # Reboot after the nightly auto-upgrade whenever anything changed, so a fresh boot always
  # matches the latest generation (not only on kernel/initrd/kernel-modules changes).
  common.autoUpgrade.rebootOnChange = true;

  networking.hostName = lib.mkDefault "nixos-rpi5";

  # Compressed RAM-backed swap (same mechanism as the laptops); useful on the 4 GB Pi.
  #
  # memoryPercent=100 rather than the module default of 50. `zram-size` is *uncompressed*
  # capacity, so the default gave 1.97 GiB of swap on this box -- and on 2026-07-29 that
  # ceiling was what turned a too-big nightly upgrade into a 5-hour outage. Measured at the
  # OOM: zram held 1.94 GiB (98% full) while `mem_used_max` was only 398 MiB, i.e. 10% of
  # RAM -- zstd was getting ~5:1 on the nix evaluator's heap, with only 1.3% of pages ever
  # incompressible (`huge_pages_since` 1678 of ~124k). So swap ran out with 90% of RAM still
  # unused by zram. Once swap was full the only reclaimable memory left was clean page cache,
  # so kswapd reclaimed ~1.62 TB worth of pages and the SD served 1.89 TB of reads (7.09 h
  # device-busy) while the build made 27 min of CPU progress in 7.5 h.
  #
  # 100 and not more: at the measured 5:1 a full 4.03 GiB costs 0.79 GiB of RAM, and even at
  # 2:1 it costs what the old 50% cost at 1:1 -- so this raises the ceiling without adding a
  # new worst case. 150 would bet on >=3:1, and `zramSwap` exposes no `mem_limit` (the sysfs
  # attribute is 0/unlimited), so there is no backstop if the ratio ever degrades.
  #
  # Not `writebackDevice`: it would push pages onto the SD, and *writes* are what wear the
  # card -- reads do not, which is why the 1.89 TB read above is harmless.
  #
  # Takes effect on reboot only: `disksize` is writable on an uninitialised zram device, so
  # a `switch` cannot resize swap that is already in use.
  zramSwap = {
    enable = true;
    memoryPercent = 100;
  };

  # Spec: fstrim timer enabled (spec/features/system/system.md). Already the nixpkgs default;
  # set here (modules/laptop-base.nix, which has the laptop copy, is not imported by this host)
  # so the spec does not rest on an upstream default staying put.
  services.fstrim.enable = true;

  # Spec: PSI is active (spec/features/system/system.md), which on this kernel takes the boot
  # parameter: it is built with PSI=y but PSI_DEFAULT_DISABLED=y (checked in the generated config
  # of 6.18.65-stable_20261127), so without `psi=1` there is no /proc/pressure and every psi_*
  # field of system.host is null. systemd-oomd runs here but manages no slice (nothing sets
  # ManagedOOM*), so turning pressure tracking on does not give it anything to kill.
  #
  # Spec: `gpt`, against partition table problems (spec/features/system/system.md). With it the
  # kernel reads the partitions from the backup GPT, in the disk's last sector, when the primary
  # is damaged; without it that disk has no partitions, and no root.
  boot.kernelParams = [ "psi=1" "gpt" ];

  # Dirty-page writeback thresholds, a quarter of the laptop values (see
  # modules/laptop-base.nix, which this host does not import). Both scales are
  # wrong for this box by default: the kernel's ratio defaults (20%/10%) allow
  # ~800/400 MiB of dirty pages on 4 GiB of RAM, and the backing store is an SD
  # card, so a pool that large is many seconds of writes queued behind any fsync.
  # Starting writeback at 16 MiB keeps it trickling instead of bursting, and the
  # 64 MiB hard limit bounds how long a writer can be blocked.
  boot.kernel.sysctl = {
    "vm.dirty_bytes" = 67108864;              # 64 MiB
    "vm.dirty_background_bytes" = 16777216;   # 16 MiB
  };

  # Spec: journal max size = 256M (spec/rpi-features.md, System). journald's default is 10% of
  # the filesystem capped at 4 GB, i.e. ~2.9 GiB on this 29 GB SD -- and it gets there: the card
  # was holding 1022 MiB across 126 boots reaching back to 2024-12-19 before this cap. That is
  # both space this host cannot spare (the nightly upgrade needs GBs of headroom for a
  # from-source kernel) and steady write wear on the SD, for logs nobody reads past the last
  # few boots.
  #
  # `settings.Journal` is a freeform [Journal] section of journald.conf (it replaced `extraConfig`
  # in 26.11), so any journald.conf key goes here as-is.
  # SystemMaxUse bounds archived + active journal files together; journald enforces it when it
  # rotates, so a switch does not shrink an over-cap journal on the spot --
  # `journalctl --vacuum-size=256M` does that immediately.
  #
  # Deliberately left alone: SystemKeepFree (default 15% of the fs), which is the other half of
  # the bound and only ever more conservative than a 256M cap here.
  services.journald.settings.Journal.SystemMaxUse = "256M";

  # Spec: bluetooth enabled (spec/rpi-features.md, System). Set here rather than in a shared
  # module because the two hosts disagree -- modules/laptop-base.nix enables it for laptops and
  # anya-feher-laptop forces it back off, so there is no common default to inherit.
  #
  # The Pi's kernel side is already in place: `bluetooth`, `btbcm`, `btqca`, `btsdio` and
  # `hci_uart` are in spec/features/rpi/required-modules.txt (they came from the loaded-module
  # snapshot, so the onboard CYW43 radio is bound whether or not bluetoothd runs). What these
  # two options add is BlueZ, bluetoothd, its D-Bus policy and adapter management.
  hardware.bluetooth.enable = true;
  # Powers hci0 at boot (and turns LE on). Written by the nixpkgs module as
  # `Policy.AutoEnable` in /etc/bluetooth/main.conf, which is the assertable half in a VM --
  # a guest has no radio for hci0 to appear on.
  hardware.bluetooth.powerOnBoot = true;

  # No interactive boot menu on the Pi + limited SD space: keep only the current
  # generation on GC (laptops keep 14 days to roll back from the boot menu).
  common.nixSettings.gcOptions = "--delete-old";

  # No nix.gc.dates override: scheduling now comes from modules/nix-settings.nix, which
  # runs GC after boot and weekly, and modules/auto-upgrade.nix, which pulls a GC in before
  # the upgrade builds anything. That last one is what the old twice-daily schedule was
  # really compensating for -- it existed because a long nightly upgrade would overrun the
  # 03:15 slot and leave the old generation plus build deps (GBs) on the SD until the next
  # night, overlapping the following upgrade. Reclaiming immediately before the build needs
  # the space addresses that directly instead of guessing at clock slots.

  # Health checks every 30 minutes (disk-space, generations, auto-upgrade). smart disabled (SD
  # card has no SMART); restic auto-skips with no backups. Reporting posts to a
  # Healthchecks URL read from a systemd-creds-encrypted file (LoadCredentialEncrypted);
  # provision it out-of-band: `systemd-creds encrypt --name=healthchecks-url - \
  # /etc/credentials/monitoring/healthchecks-url`.
  common.monitoring = {
    report.credentialDirectory = "/etc/credentials/monitoring";
    smart.enable = false;
    timerConfig.OnCalendar = "*:0/30";  # every 30 minutes (:00 and :30)
  };

  # OTLP/HTTP measurement receiver storing device measurements in SQLite under
  # /var/lib/monitoring-platform. Unrelated to common.monitoring above, which reports
  # this host's own health to Healthchecks; this one collects measurements *from*
  # devices. The module itself lives in the monitoring-platform input and is composed
  # in by rpi5HostModules (see flake.nix) -- which both the deployed system and the
  # test nodes build on -- not imported here.
  #
  # It listens on a unix socket only (RestrictAddressFamilies=AF_UNIX, enforced by the
  # kernel), so there is no port for the default-deny firewall to open: local access is
  # gated by the 0750 group-owned runtime directory, i.e. by membership of the
  # `monitoring-platform` group. Reaching it from off-box is the tunnel's job, below.
  services.monitoring-platform.enable = true;

  # The on-host collector every producer posts to, and the reason none of them names the
  # receiver. It buffers, resolves which clock frame each record was stamped in, and rewrites
  # the timestamps once the true time is known -- which is what this RTC-less box needs, since
  # its clock reads near the epoch from boot until chrony first syncs.
  #
  # It no longer posts to the receiver's socket: it posts to the tunnel's, which carries the
  # bytes over iroh to the receiver. Both ends are on this host today, so this hop is a
  # loopback that could have been a connect(2) -- which is the point. Running the split
  # transport now, while a mistake is one `systemctl status` away, means moving the receiver
  # off-box later changes no Nix at all: re-encrypt the client's iroh-ticket blob with the
  # new host's ticket and restart. Nothing below, and no producer, has to know.
  services.mp-collector.enable = true;
  services.mp-collector.forwardTo = config.common.mpTunnel.client.socketPath;
  services.mp-collector.forwardToGroup = "mp-tunnel";

  # The API key the collector presents to the receiver (SPEC.md §13). apiKeyEncrypted is the
  # module's default and is left unstated: the file is a systemd-creds blob like every other secret
  # on this host, so the module wires LoadCredentialEncrypted= and systemd decrypts it in PID 1
  # before the sandbox exists. The credential id and the file name must both be `mp-api-key`: the
  # name is authenticated into the blob, and decryption compares it.
  #
  # Provision out-of-band, ON THIS HOST -- there is no TPM on a Pi 5, so systemd-creds falls back to
  # the host key alone (/var/lib/systemd/credential.secret) and a reimaged SD needs a fresh key.
  # Issue it as the receiver's own user, or the WAL files it leaves in the 0700 state directory
  # belong to root and the receiver cannot write again:
  #   sudo -u monitoring-platform monitoring-platform create-api-key --label rpi5-collector \
  #     --db /var/lib/monitoring-platform/measurements.db \
  #   | systemd-creds encrypt --name=mp-api-key - /etc/credentials/mp-collector/mp-api-key
  #
  # This blob is load-bearing in both directions, and there is no longer a soft failure. §13 has
  # finished rolling out: the receiver enforces on the read path as well as the write path, so a
  # missing or unissued key costs DATA, not a warn line -- the collector keeps retrying a rejected
  # batch, so nothing is dropped on the floor, but nothing lands either and the outbox grows. An
  # unreadable blob is louder still: it fails this unit at start, and every producer on the host
  # posts through it.
  #
  # mkDefault so a test harness can point the collector at a key of its own without mkForce. The
  # option is single-valued, so two normal priorities would be a hard evaluation error. Upstream's
  # VM harness used to do exactly that on this config; it now runs on its own machine, and nothing
  # else defines the option, so on the deployed Pi this is the only definition.
  # tests/upstream-deployed.nix checks it is still loaded encrypted from here.
  services.mp-collector.apiKeyFile = lib.mkDefault "/etc/credentials/mp-collector/mp-api-key";

  # The two ends of the hop above (see modules/monitoring-platform-tunnel.nix). The server half
  # answers on an iroh endpoint and forwards to the receiver's socket; the client half serves
  # the socket the collector posts to and dials that endpoint. Separate credential directories
  # because they hold different things -- an identity and an address -- and because the server's
  # secret must not be the ssh tunnel's (both listeners answer the same ALPN, so one key would
  # make sshd and the receiver indistinguishable to a dialer; the module asserts this).
  #
  # The tunnel authenticates nobody: anyone holding the endpoint id can open the pipe. The gate
  # is the API key above, which the receiver checks on every batch.
  #
  # Provision out-of-band, ON THIS HOST, before deploying this -- a missing blob leaves the unit
  # *skipped* by ConditionPathExists rather than failed, and the collector then spools to the SD
  # with nothing obviously broken. The ticket is a pure function of the secret, so the second
  # command can be re-run any time to recover it:
  #   iroh-pipe-generate-secret \
  #   | systemd-creds encrypt --name=iroh-secret - /etc/credentials/mp-tunnel/server/iroh-secret
  #
  #   systemd-creds decrypt --name=iroh-secret /etc/credentials/mp-tunnel/server/iroh-secret - \
  #   | iroh-pipe-ticket /dev/stdin \
  #   | systemd-creds encrypt --name=iroh-ticket - /etc/credentials/mp-tunnel/client/iroh-ticket
  common.mpTunnel.server = {
    enable = true;
    credentialDirectory = "/etc/credentials/mp-tunnel/server";
  };
  common.mpTunnel.client = {
    enable = true;
    credentialDirectory = "/etc/credentials/mp-tunnel/client";
  };

  # First producer: CPU, memory, filesystem usage and the current NixOS generation, every 15
  # minutes. Wired from the collector's own options rather than restating its defaults, so the
  # socket path and group cannot drift apart -- and pointed at the collector rather than the
  # receiver so this block needs no edit when the receiver moves.
  common.systemMetrics = {
    enable = true;
    socketPath = config.services.mp-collector.socketPath;
    group = config.services.mp-collector.group;
  };

  # Second producer: the devices this host can see, on the module's default 15-minute cadence the
  # spec asks for -- the same one the metrics producer runs. The radio collectors are on because
  # this host's whole USB fault story this summer was invisible without them; the price is that
  # every tick takes the radio off-channel for a few seconds, and wifi is how this host is reached.
  common.detectedDevices = {
    enable = true;
    socketPath = config.services.mp-collector.socketPath;
    group = config.services.mp-collector.group;
    usb.enable = true;
    wifi.enable = true;
    bluetooth.enable = true;
  };

  # Third producer: the solar inverter on the USB serial adapter, one record a minute. Same
  # wiring rule as above -- socket and group come from the collector, not from restated
  # defaults. Everything else (2400 8N1, the command set, the 15-minute restart) is protocol or
  # spec and lives in the module.
  common.inverterMonitoring = {
    enable = true;
    socketPath = config.services.mp-collector.socketPath;
    group = config.services.mp-collector.group;
  };

  # Fourth producer: the battery BMS on the other USB serial adapter. Same wiring rule again.
  #
  # This one and the inverter above share the /dev/ttyUSB* pool and both start at boot, which is
  # the one interaction worth knowing about at the host level: they arbitrate with an advisory
  # flock on the device node, so no ordering or device pinning is declared here and none is needed.
  # See modules/bms-monitoring.nix for what that costs and why the alternative (udev-pinning each
  # cable to a fixed node) was not taken.
  #
  # Note the record cost, which is higher than the other three producers put together: a status row
  # plus one row per cell every minute, ~8.9M rows a year for a 16-cell pack. That is deliberate --
  # per-cell divergence is the whole reason to monitor a battery -- but it is the first thing to
  # turn down if the SD card fills.
  common.bmsMonitoring = {
    enable = true;
    socketPath = config.services.mp-collector.socketPath;
    group = config.services.mp-collector.group;
  };

  # The only *consumer* on this host: once a minute it reads back the latest reading of eight
  # fields the two USB producers above stored, and posts them to a ThingSpeak channel. Which is
  # what makes the solar data survive this box -- everything else here writes to an SQLite file
  # on an SD card with a documented failure history, backed up nightly and readable only through
  # the iroh tunnel.
  #
  # It goes through iroh with its own ticket rather than joining the collector's `mp-tunnel`
  # group, so the two consumers are independent: this one can be pointed at a moved receiver, or
  # revoked, without touching the measurement path that everything else on the host depends on.
  # Its own API key for the same reason -- the receiver's keys carry no scope (SPEC.md §13), so
  # separate keys buy blast radius, not permission.
  #
  # Provision out-of-band, ON THIS HOST -- same host-key caveat as the collector's key above, and
  # the same silence on a missing blob: the units are skipped by ConditionPathExists, not failed,
  # which is why common.systemMetrics watches the timer and the tunnel. If a unit does sit idle,
  # `systemctl show -p ConditionResult --value thingspeak.service` says so.
  #
  #   install -d -m 0700 /etc/credentials/thingspeak/{platform,channel,tunnel}
  #
  # Both keys are pasted into stdin rather than passed as arguments, so neither sits in the shell
  # history. `head -n 1` makes Enter the terminator instead of ctrl-D, and also absorbs the
  # newline a bracketed paste may already carry; `tr` then settles the question either way,
  # though it need not -- the reporter reads both keys through `$(cat ...)`, which strips
  # trailing newlines, as `parse_ticket` does for the ticket below.
  #
  # The reader gets an API key of its own -- issued from the receiver's /keys page, or by
  # `create-api-key` -- rather than a copy of the collector's, so revoking it cannot take the
  # measurement path down with it:
  #   head -n 1 | tr -d '\n' | systemd-creds encrypt --name=mp-api-key - \
  #     /etc/credentials/thingspeak/platform/mp-api-key
  #   head -n 1 | tr -d '\n' | systemd-creds encrypt --name=thingspeak-key - \
  #     /etc/credentials/thingspeak/channel/thingspeak-key
  #
  # And the ticket, copied from the collector's rather than re-derived from the server secret --
  # both name the same endpoint, and this needs neither the secret nor iroh-pipe-ticket. `--name`
  # must be `iroh-ticket` on both ends: it is authenticated into the blob and decryption compares
  # it. Note what sharing an endpoint does and does not buy: the two consumers are independent in
  # their credential, so either can be re-pointed at a moved receiver on its own, but until one
  # is they dial the same listener (which serves a task per stream, so that costs nothing).
  #   systemd-creds decrypt --name=iroh-ticket /etc/credentials/mp-tunnel/client/iroh-ticket - \
  #   | systemd-creds encrypt --name=iroh-ticket - \
  #       /etc/credentials/thingspeak/tunnel/iroh-ticket
  # The clock gate has to be pointed at chrony's marker, not left on the module's timesyncd
  # default: enabling chrony forces services.timesyncd.enable to false, so nothing would ever
  # create /run/systemd/timesync/synchronized and the unit would be skipped forever -- silently,
  # since a skipped unit is not a failed one. Wired from the option that owns the marker rather
  # than restating its path. modules/time-sync.nix does the same repoint for the metrics
  # producer, but does it there because every host with that producer also has chrony; this one
  # is Pi-only, so the wiring belongs here.
  common.thingspeak = {
    enable = true;
    platform.credentialDirectory = "/etc/credentials/thingspeak/platform";
    credentialDirectory = "/etc/credentials/thingspeak/channel";
    tunnel.credentialDirectory = "/etc/credentials/thingspeak/tunnel";
    syncedMarker = config.common.timeSync.syncedMarker;
  };

  users.users.nixos = {
    isNormalUser = true;
    extraGroups = [ "wheel" ];
    packages = [ nixUtils ];  # sandboxed nix-utils on the user's PATH only
    openssh.authorizedKeys.keys = [ (import ../../lib/ssh-keys.nix).sashee ];
  };

  # Nightly backup of everything on this host that needs one -- the measurement database, the
  # password manager's store (pw-mgr, below) and the media library's (media-store, below) -- in
  # one restic snapshot to the BorgBase repository (restic module imported above). The services
  # keep running: restic reads a btrfs snapshot of the root subvolume, which has all three at the
  # same moment. Each keeps its state in one SQLite database with a write-ahead log, and a
  # snapshot is to that what a power cut is, so a restored database recovers as it is opened.
  #
  # The media library's tracks are not in this backup: they live in S3 alone (blob_target,
  # below), and /var/lib/media-store holds the rest of the library -- its metadata, package.json
  # files and torrents. That matters on an append-only repository, which can never prune
  # a deleted track out again.
  #
  # restic itself runs as a throwaway dynamic user and reads the state directories with
  # CAP_DAC_READ_SEARCH -- all are 0700 and owned by their services' users -- inside a Landlock
  # sandbox that lets it read them, read-only, and nothing else of the host's. See
  # modules/restic.nix.
  #
  # Off the default midnight slot: the auto-upgrade starts 00:00-02:00 and drags a GC in
  # ahead of itself, and all of them are SD-I/O bound on this box.
  #
  # The repository location is a credential too, not config: this repo is public, so the URL
  # would otherwise be in git (and, via upstream's PATH wrapper, in a world-readable store path).
  #
  # Provision out-of-band, ON THIS HOST -- there is no TPM on a Pi 5, so systemd-creds falls back
  # to the host key (/var/lib/systemd/credential.secret) and a reimaged SD needs fresh blobs. All
  # four must exist: the unit's ConditionPathExists lists them, so a missing one makes systemd
  # *skip* the backup rather than fail it, which shows up only as a monitoring check that never
  # goes green. The file name and the --name= must match; the name is authenticated into the blob
  # (the directory is not, so a credential directory can be moved with `cp -a`).
  #   sudo install -d -m 0700 /etc/credentials/restic/borgbase
  #   printf '%s' 'rest:https://<host>/' | sudo systemd-creds encrypt --name=repository - \
  #     /etc/credentials/restic/borgbase/repository
  #   printf '%s' '<repo password>' | sudo systemd-creds encrypt --name=repository-password - \
  #     /etc/credentials/restic/borgbase/repository-password
  #   printf '%s' '<rest user>'     | sudo systemd-creds encrypt --name=backend-username - \
  #     /etc/credentials/restic/borgbase/backend-username
  #   printf '%s' '<rest password>' | sudo systemd-creds encrypt --name=backend-password - \
  #     /etc/credentials/restic/borgbase/backend-password
  #   sudo chmod 0600 /etc/credentials/restic/borgbase/*
  #
  # A further backup defined here would not just skip until provisioned: common.monitoring reports
  # a backup with no recorded success as [FAIL] from its first run, failing the whole Healthchecks
  # report. tests/monitoring/rpi.nix has to provision it too, since its OK run asserts every backup.
  #
  # /var/lib/mp-collector is deliberately not in paths: spool plus epoch table, rebuilt from
  # scratch. Nor are the credential blobs -- host-key-encrypted, so useless off this SD.
  common.restic.backups.borgbase = resticLib.rest {
    credentialDirectory = "/etc/credentials/restic/borgbase";
    paths = [ "/var/lib/monitoring-platform" "/var/lib/pw-mgr" "/var/lib/media-store" ];
    # The repository is append-only: the backend answers every DELETE with 403, so
    # `forget --prune` cannot expire anything and, left strict, fails the whole unit --
    # taking the `check` that follows it down too, and eventually the monitoring restic
    # check once the marker aged past 14d. That is the point of an append-only repo (a
    # compromised Pi must not be able to erase its own backups), so the retention has to
    # happen on the backend, not from here. Earned on 2026-09-06: this defaulted to false,
    # and because retention only has something to expire once the oldest snapshot falls
    # out of --keep-daily 7, the unit ran green for the repo's first eight days and then
    # failed every night from 2026-08-24 while the backups themselves kept succeeding.
    prune.ignoreErrors = true;
    timerConfig = {
      OnCalendar = "*-*-* 05:00:00";
      Persistent = true;
      RandomizedDelaySec = "1h";
    };
  };

  # The password manager's backend (github:sashee/pw-mgr): passkey users and per-user blob
  # storage in one SQLite file under /var/lib/pw-mgr, serving the frontend from the same socket.
  # Every vault is encrypted in the browser, so this host stores opaque bytes. Like the receiver
  # above, the module comes from its input via rpi5HostModules (see flake.nix), and it listens
  # on a unix socket only -- no port for the firewall to open, access gated by membership of
  # the `pw-mgr` group. Browsers reach it through the tunnel below and nothing else.
  services.pw-mgr.enable = true;

  # The "iroh path" of backend/SPEC.md §3.1 in sashee/e2ee-store, the backend pw-mgr runs on
  # (see modules/pw-mgr-tunnel.nix): an iroh endpoint forwarding to the backend's socket. Its
  # own secret, not the ssh tunnel's or the receiver's, because all three listeners answer the
  # same ALPN (the module asserts this).
  #
  # Provision out-of-band, ON THIS HOST -- a missing blob leaves the unit *skipped* by
  # ConditionPathExists rather than failed (common.systemMetrics watches it for that reason):
  #   install -d -m 0700 /etc/credentials/pw-mgr-tunnel
  #   iroh-pipe-generate-secret \
  #   | systemd-creds encrypt --name=iroh-secret - /etc/credentials/pw-mgr-tunnel/iroh-secret
  #
  # The ticket every device saves is a pure function of the secret, so this re-prints it any
  # time. Paste it into iroh-webview-app on Android; on a laptop run
  # `iroh-pipe-connect-unix <sock> <ticket>` under a restart policy -- it holds one connection and exits
  # when that closes, e.g. `systemd-run --user -p Restart=always -p RestartSec=5 iroh-pipe-connect-unix
  # ...` -- with `socat TCP-LISTEN:8080,bind=127.0.0.1,fork,reuseaddr UNIX-CONNECT:<sock>` in
  # front of it, and point the browser at http://localhost:8080:
  #   systemd-creds decrypt --name=iroh-secret /etc/credentials/pw-mgr-tunnel/iroh-secret - \
  #   | iroh-pipe-ticket /dev/stdin
  #
  # Users come from the module's admin wrapper, run as root; it switches to the service user
  # itself, for the WAL-ownership reason given on the receiver's create-api-key above. Each
  # prints a setup token, valid for 15 minutes, to open as http://localhost:<port>/#setup=<token>
  # through the shim (or paste on the app's start screen):
  #   pw-mgr user create <name>           # a new user
  #   pw-mgr setup-token create <name>    # another device for an existing one
  common.pwMgrTunnel = {
    enable = true;
    credentialDirectory = "/etc/credentials/pw-mgr-tunnel";
  };

  # The media library (github:sashee/media-store), the same e2ee-store backend as pw-mgr's as an
  # instance of its own: its own users, passkeys and SQLite file in /var/lib/media-store, its own
  # socket gated by the `media-store` group, and its own pin of e2ee-store, independent of
  # pw-mgr's. The module comes from its input via rpi5HostModules (see flake.nix), like pw-mgr's.
  services.media-store = {
    enable = true;
    settings = {
      # What writes into the database leave free on the SD card (backend SPEC §7.5), so the
      # library can never fill the card the nightly upgrade builds on; that one stops itself
      # at 1 GB (common.autoUpgrade). Every save writes some blobs into the database (the
      # library's directories, package.json files, torrents), so below 2 GiB plus twice their
      # size free, saving is refused with 507 and playing goes on.
      min_free_space = "2GiB";
      # The tracks (the offloadable blobs) live in S3 alone, not on the SD card. They are not
      # in the restic backup either, see above.
      blob_target = [ "s3" ];
    };
  };

  # The S3 backend the tracks go to. Its location and keys are one credential (backend SPEC
  # §10.1): this repo is public, and the bucket and endpoint are as identifying as the keys.
  #
  # NO ConditionPathExists, unlike the tunnels: the module (e2ee-store's nix/lib.nix) loads it
  # with LoadCredentialEncrypted= and nothing else, so until it is provisioned media-store.service
  # fails to start (and retries every 5s) rather than being skipped. That is the right failure
  # for the app itself -- the configuration names the backend, so the server could not start
  # without it anyway, and a failing unit is reported (common.systemMetrics) where a skipped
  # one is not.
  #
  # Provision out-of-band, ON THIS HOST (the --name= is the backend's name, "s3"; the prefix
  # has to be media-store's alone in that bucket, as the hourly sweep deletes keys of its form
  # under it that no blob owns). The plaintext goes in on stdin -- paste it, then Ctrl-D -- so
  # it is never written to the SD card, where shred cannot be trusted to erase it:
  #   sudo install -d -m 0700 /etc/credentials/media-store
  #   sudo systemd-creds encrypt --name=s3 - /etc/credentials/media-store/s3
  #     endpoint = "https://<endpoint>"
  #     region = "<region>"
  #     bucket = "<bucket>"
  #     prefix = "media-store/"
  #     access_key_id = "<key id>"
  #     secret_access_key = "<secret>"
  #     url_style = "virtual-host"
  #     read_endpoint = "https://<distribution>.cloudfront.net"
  #   sudo chmod 0600 /etc/credentials/media-store/s3
  # The last two are for e2ee-store's aws/s3-backend.yml, the bucket and CloudFront distribution
  # deployed (its outputs fill in the rest): reads go through CloudFront, which forwards them to the
  # bucket's virtual-host name, so the signatures have to be for that. Without a distribution, drop
  # read_endpoint; url_style is then whatever the provider needs (default "path").
  #   sudo systemctl restart media-store.service
  #
  # To move to another provider later, add it next to this one (a new name), list both in
  # blob_target, and only take "s3" out once `media-store storage` shows nothing left there:
  # a backend that still holds copies has to stay configured, or the server refuses to start
  # (backend SPEC §7.4).
  services.media-store.storageBackends.s3 = {
    type = "s3";
    credentialFile = "/etc/credentials/media-store/s3";
  };

  # The media library's iroh path, as pw-mgr's above: its own secret, for the same reason.
  #
  # Provision out-of-band, ON THIS HOST -- a missing blob leaves the unit *skipped*:
  #   install -d -m 0700 /etc/credentials/media-store-tunnel
  #   iroh-pipe-generate-secret \
  #   | systemd-creds encrypt --name=iroh-secret - /etc/credentials/media-store-tunnel/iroh-secret
  #
  # The ticket, for iroh-webview-app or a laptop's `iroh-pipe-connect-unix` (as pw-mgr's above):
  #   systemd-creds decrypt --name=iroh-secret /etc/credentials/media-store-tunnel/iroh-secret - \
  #   | iroh-pipe-ticket /dev/stdin
  #
  # Users, as pw-mgr's: `media-store user create <name>`, `media-store setup-token create <name>`.
  common.mediaStoreTunnel = {
    enable = true;
    credentialDirectory = "/etc/credentials/media-store-tunnel";
  };

  # Wifi is NetworkManager (modules/wifi.nix). It pulls ModemManager in by default, which can
  # probe serial ports -- and the inverter and the BMS sit on USB serial adapters. No modem here.
  networking.modemmanager.enable = false;
  common.connectivityFallback.enable = true;
  # The other half of the connectivity story: connectivityFallback only reacts to "not
  # associated to any wifi", because its remedy is new credentials. This one covers
  # associated-but-the-stack-is-wedged (brcmfmac firmware halt, wedged dnscrypt, an IPv4LL
  # lease, a broken route) by rebooting once nothing has resolved for hours -- on a headless
  # box with no LAN access that is otherwise a trip to the device.
  #
  # Shorter than the module's 24h default, which this host earned on 2026-08-22, then still on
  # iwd + dhcpcd: iwd's first association failed, it landed on a same-SSID BSS at -87 dBm, took a
  # lease from a second router on that segment (192.168.0.254) and roamed back to the right BSS
  # -- and dhcpcd does not re-DHCP on an intra-SSID roam, so the box sat behind a dead default
  # route for 7 hours.
  # The watchdog had the right verdict in the journal by 03:14 and hourly after, and was still
  # 23 hours from acting when the box was power cycled by hand.
  #
  # 3h rather than 1h because a reboot is not free on THIS host: monitoring-platform gates its
  # own startup on the clock being synced, so a reboot with no DNS means it does not come back
  # at all (that outage: `poll=48 of=60`, then `Failed to start`). Leaving a healthy box alone
  # through an ISP outage keeps local metrics flowing, where rebooting through one loses them
  # for its whole duration. 3h bounds that at ~8 pointless reboots/day and leaves short
  # hiccups alone entirely, for ~3h11m of downtime on a wedge a reboot does fix.
  common.connectivityWatchdog.enable = true;
  # 10min probes, so a 3h fuse takes ~18 consecutive failures. Left as separate seconds
  # values because the module relates them to each other at eval time: the interval has to
  # stay below afterSeconds and a multiple of the default 60s accuracySeconds, which 600 is.
  common.connectivityWatchdog.afterSeconds = 10800;
  common.connectivityWatchdog.intervalSeconds = 600;
  # SSH over iroh (see modules/iroh-ssh.nix): sshd is reached through the tunnel's
  # outbound connection, so no inbound port is needed. Secret provisioned out-of-band:
  #   iroh-pipe-generate-secret | systemd-creds encrypt --name=iroh-secret - /etc/credentials/iroh-ssh/iroh-secret
  common.irohSsh.credentialDirectory = "/etc/credentials/iroh-ssh";
  services.openssh.enable = true;
  # nix-utils runs git/ssh in a bubblewrap userns where root-owned store files
  # appear as 'nobody', so OpenSSH rejects the Include'd systemd-ssh-proxy config
  # ("Bad owner or permissions"). We don't use the proxy, so drop the Include.
  programs.ssh.systemd-ssh-proxy.enable = false;
  services.openssh.settings.PasswordAuthentication = false;
  security.sudo.wheelNeedsPassword = false;
  # The literal lives in a file so flake.nix can read it without evaluating a system;
  # see hosts/rpi5/state-version.nix. This is still the only definition.
  system.stateVersion = lib.mkDefault (import ./state-version.nix);
  # Real system tools for root/services (flakes, auto-upgrade). The sandboxed
  # nix-utils tools live on the nixos user PATH only (see users.users.nixos).
  environment.systemPackages = [ pkgs.git ];

  # The bumped rpi kernel (6.18.34-unstable_20260604) no longer builds tpm-crb as a
  # module, but systemd-initrd TPM2 support pulls tpm-crb into
  # boot.initrd.availableKernelModules on aarch64, so the initrd module closure fails
  # with "modprobe: FATAL: Module tpm-crb not found". The Pi 5 has no TPM, so disable it.
  boot.initrd.systemd.tpm2.enable = false;

  # Fail the build (and so the nightly auto-upgrade) if the configured kernel
  # is missing any module the Pi uses -- a loud, pre-reboot error when switching
  # kernels (e.g. to mainline) instead of dead hardware after the upgrade reboot.
  # The list is the spec's own (spec/rpi-features.md, "Checked requirements"). The firmware
  # and device tree halves are in ./hardware-checks.nix, which only mkRpi5 composes.
  common.requiredKernelModules = {
    enable = true;
    file = ../../spec/features/rpi/required-modules.txt;
  };

  boot.kernelPatches = [{
    name = "headless-trim";
    patch = null;
    structuredExtraConfig = {
      # ---- KERNEL DEBUG INFO: OFF (must stay off on this hardware) ----
      # We disable DWARF debug info + BTF. WHY: with debug info ON (which is what
      # BTF requires), the vmlinux + ~thousands of modules' debug info overflow the
      # 29 GB SD card during the build and it dies at `modules_install` with
      # "No space left on device" -- confirmed even WITH zlib-compressed debug info
      # AND an aggressive module trim (~3.6k modules) at 2h7m. So debug info only
      # fits on bigger/faster storage (e.g. a USB SSD); re-enable there.
      # Cost of OFF: no BTF -> systemd RestrictFileSystems= no-ops (the harmless
      # `bpf-restrict-fs` boot message) and bpftrace/CO-RE eBPF is unavailable.
      # Backtraces stay symbolized (kallsyms), ftrace/perf still work.
      DEBUG_INFO_BTF = no; DEBUG_INFO_DWARF_TOOLCHAIN_DEFAULT = no; DEBUG_INFO_DWARF4 = no; DEBUG_INFO_DWARF5 = no; DEBUG_INFO_NONE = yes;

      # ================================================================
      # HEADLESS MODULE TRIM -- DISABLED (all modules build). Uncomment the
      # block below to cut drivers this Pi never loads (~74 of ~5k are used),
      # dropping the build from ~6.5k modules toward ~3.6k (faster/smaller).
      # Keep NIC=macb (Cadence) + WiFi=brcmfmac (Broadcom) enabled.
      # NOTE: HWMON can't be disabled here (THERMAL force-selects it).
      # ================================================================
      #
      # # Discrete/desktop GPUs (keep vc4/v3d)
      # DRM_AMDGPU = no; DRM_NOUVEAU = no; DRM_I915 = no; DRM_XE = no; DRM_RADEON = no;
      # DRM_AST = no; DRM_VMWGFX = no; DRM_GMA500 = no; DRM_QXL = no; DRM_VBOXVIDEO = no;
      # DRM_VIRTIO_GPU = no;
      #
      # # Sound/audio; whole media subsystem (no camera/TV); IIO analog sensors
      # SOUND = no;
      # MEDIA_SUPPORT = no;
      # IIO = no;
      #
      # # Input: keep keyboard/mouse/evdev; drop joysticks/touch/tablets/misc
      # INPUT_JOYSTICK = no; INPUT_JOYDEV = no; INPUT_TOUCHSCREEN = no;
      # INPUT_TABLET = no; INPUT_MISC = no;
      #
      # # Staging drivers; USB-serial converter zoo
      # STAGING = no; USB_SERIAL = no;
      #
      # # Wired NIC vendors (keep CADENCE=macb)
      # NET_VENDOR_BROADCOM = no; NET_VENDOR_MARVELL = no; NET_VENDOR_MELLANOX = no;
      # NET_VENDOR_INTEL = no; NET_VENDOR_CHELSIO = no; NET_VENDOR_EMULEX = no;
      # NET_VENDOR_QLOGIC = no; NET_VENDOR_NETRONOME = no; NET_VENDOR_PENSANDO = no;
      # NET_VENDOR_CAVIUM = no; NET_VENDOR_HUAWEI = no; NET_VENDOR_AQUANTIA = no;
      # NET_VENDOR_SOLARFLARE = no; NET_VENDOR_AMD = no; NET_VENDOR_QUALCOMM = no;
      # NET_VENDOR_HISILICON = no; NET_VENDOR_REALTEK = no; NET_VENDOR_MICROCHIP = no;
      # NET_VENDOR_RENESAS = no; NET_VENDOR_STMICRO = no; NET_VENDOR_SAMSUNG = no;
      # NET_VENDOR_SOCIONEXT = no; NET_VENDOR_WANGXUN = no; NET_VENDOR_FUNGIBLE = no;
      # NET_VENDOR_NVIDIA = no; NET_VENDOR_GOOGLE = no; NET_VENDOR_AMAZON = no;
      # NET_VENDOR_META = no; NET_VENDOR_MICROSOFT = no; NET_VENDOR_CISCO = no;
      #
      # # Other Wi-Fi vendors + Broadcom softmac (keep brcmfmac fullmac)
      # WLAN_VENDOR_INTEL = no; WLAN_VENDOR_MEDIATEK = no; WLAN_VENDOR_RALINK = no;
      # WLAN_VENDOR_REALTEK = no; WLAN_VENDOR_ATH = no; WLAN_VENDOR_MARVELL = no;
      # WLAN_VENDOR_INTERSIL = no; WLAN_VENDOR_TI = no; WLAN_VENDOR_RSI = no;
      # WLAN_VENDOR_QUANTENNA = no; WLAN_VENDOR_SILABS = no; WLAN_VENDOR_ATMEL = no;
      # WLAN_VENDOR_ZYDAS = no; WLAN_VENDOR_ADMTEK = no; BRCMSMAC = no;
      #
      # # Enterprise SCSI/FC/RAID + SATA/PATA; RAID levels (keep dm_mod)
      # SCSI_LOWLEVEL = no; FUSION = no; ATA = no;
      # MD_RAID0 = no; MD_RAID1 = no; MD_RAID10 = no; MD_RAID456 = no; MD_MULTIPATH = no;
      #
      # # Exotic/enterprise filesystems (keep ext4/vfat/overlay/tmpfs/fuse; zfs via nixos)
      # XFS_FS = no; BTRFS_FS = no; F2FS_FS = no; GFS2_FS = no; OCFS2_FS = no;
      # NILFS2_FS = no; JFS_FS = no; REISERFS_FS = no; UBIFS_FS = no; CEPH_FS = no;
      # NFS_FS = no; NFSD = no; CIFS = no;
      #
      # # Exotic net protocols; VM-guest; Thunderbolt; lab DAQ; IB; CAN; ham/legacy
      # TIPC = no; SCTP = no; RDS = no; L2TP = no; VSOCKETS = no;
      # XEN = no; USB4 = no; COMEDI = no; INFINIBAND = no; CAN = no; HAMRADIO = no;
      # ATM = no; X25 = no;
    };
  }];
}
