# The rpi boot-state machine (spec/features/rpi/rpi-bootloader.md, "Update process") end to
# end on the real host config, with the test driver standing in for U-Boot.
#
# Three generations of the same host config -- A (what the card was imaged with), B (a good
# update) and C (an update that never becomes healthy) -- are three nodes sharing ONE root
# disk and ONE raw card with the U-Boot environment (both in the driver's shared dir). "Booting a
# generation" is starting that node: its kernel, initrd and init are exactly that
# generation's, as U-Boot's sysboot would load them. Between boots the driver plays U-Boot:
# it reads and writes the environment with the real fw_printenv/fw_setenv against the same
# image file, applies bootcount_env's rule (count only while upgrade_available, altbootcmd
# once bootcount > bootlimit) and starts whichever generation /boot/normal or /boot/fallback
# names.
#
# Of Bless's health checks, the watchdog and clock checks are the deployed ones -- the clock
# against an NTP island node, with chrony in place of the deployed NTS chain -- and only the
# iroh tunnel is a stand-in.
#
# What it does not cover: U-Boot itself (tests/rpi-uboot-raspi4b.nix runs the real binary),
# the btrfs/extlinux path U-Boot reads, and the bcm2835 watchdog (an i6300esb stands in, so
# "PID 1 holds /dev/watchdog0" is real but the hand-over from a running boot watchdog is not).
{ nixpkgs, pkgs, stateVersion, machineModule, card, globalTimeout ? 3600 }:
let
  system = pkgs.stdenv.hostPlatform.system;
  # The flake the update process builds in the last subtest: its "toplevel" is just enough of
  # a system for the install step (init and extlinux.conf), so the real nixos-upgrade unit --
  # gate, prebuild, install, reboot rule -- runs end to end without building a NixOS.
  updateFlake = pkgs.writeText "flake.nix" ''
    {
      inputs.common.url = "path:/etc/common-src";
      outputs = { self, common }: {
        nixosConfigurations.rpi5.config.system.build.toplevel = derivation {
          name = "fake-update-system";
          system = "${system}";
          builder = "${pkgs.bash}/bin/bash";
          args = [ "-c" "${pkgs.coreutils}/bin/mkdir $out; echo '#!/bin/sh' > $out/init; echo LABEL $out > $out/extlinux.conf" ];
        };
      };
    }
  '';

  node = generation: { lib, ... }: {
    imports = [ machineModule ];
    networking.hostName = "rpi-boot-trial";
    system.stateVersion = stateVersion;
    # The test framework turns switching off by default; manual deploys need it.
    system.switch.enable = true;
    # The only difference between the three generations.
    environment.etc."rpi-boot-test-generation".text = generation;

    common.rpiBootloader = {
      enable = true;
      envDevice = "/dev/disk/by-id/virtio-card";
      # Test-speed timers; the logic is the deployed one.
      blessInterval = "20s";
      trialDeadline = "150s";
      disarmAfter = "1min";
      disarmInterval = "1min";
      # The stand-in for what a VM cannot do: the iroh tunnel needs a relay, so a flag file
      # plays "the tunnel answers". The clock and watchdog checks are the deployed ones.
      blessChecks.iroh-tunnel = "test -e /run/test-trial-healthy";
    };

    common.bootPartitionCheck.files = lib.mkForce card.files;

    # The deployed clock check asks chrony. The deployed time chain (NTS over DoH,
    # modules/time-sync.nix) is off on test nodes, so: plain chrony, pointed at the island.
    services.chrony = {
      enable = true;
      servers = [ "ntp-server" ];
      # Not waiting on a server that is down at boot on purpose; as deployed, rtcsync.
      initstepslew.enabled = false;
      enableRTCTrimming = false;
    };

    # The update process as deployed (hosts/rpi5: daily, rebootOnChange), pointed at the
    # guest flake above. Only what a VM cannot do is changed.
    common.autoUpgrade = {
      enable = lib.mkOverride 40 true;
      flake = lib.mkOverride 40 "/etc/nixos#rpi5";
      minFreeBytes = 0;
    };
    systemd.services.nix-gc.script = lib.mkForce "${pkgs.coreutils}/bin/true";
    environment.systemPackages = [ pkgs.git ];
    virtualisation.additionalPaths = [ pkgs.bash pkgs.coreutils ];
    nix.settings.sandbox = lib.mkForce false;
    nix.settings.substituters = lib.mkForce [ ];

    virtualisation.diskImage = "$SHARED_DIR/root.qcow2";
    virtualisation.qemu.options = [
      "-device i6300esb"
      "-drive file=$SHARED_DIR/card.img,format=raw,if=none,id=card"
      "-device virtio-blk-pci,drive=card,serial=card"
    ];
  };
in
nixpkgs.lib.nixos.runTest {
  name = "rpi-boot-trial";
  hostPkgs = pkgs;
  inherit globalTimeout;

  nodes.machine = node "A";
  nodes.trial = node "B";
  nodes.bad = node "C";

  # The only time source on the test network: chronyd serving its own clock. Not started at
  # boot, so a trial first runs on a clock that has never been synchronised.
  nodes.ntp = { lib, ... }: {
    networking.hostName = "ntp-server";
    networking.firewall.allowedUDPPorts = [ 123 ];
    virtualisation.memorySize = 512;
    # The rpi nodes' RTC base, so a sync steps their clock by minutes, not by a day.
    virtualisation.qemu.options = [ (import ../lib/test-rtc-base.nix pkgs.coreutils) ];
    services.chrony = {
      enable = true;
      servers = [ ];
      extraConfig = ''
        local stratum 10
        allow all
      '';
    };
    systemd.services.chronyd.wantedBy = lib.mkForce [ ];
    system.stateVersion = stateVersion;
  };

  testScript = { nodes, ... }: let
    # B's derivation as a plain store path: the .drv file, without what drvPath's context
    # would add -- every output of B's build graph as a build input of this test.
    bDrv = builtins.unsafeDiscardOutputDependency nodes.trial.system.build.toplevel.drvPath;
    # The nightly with nothing new: the flake's toplevel is the running generation B itself.
    # The update process reads the toplevel's drvPath and builds that, so naming B's
    # derivation is enough once the guest's nix database knows it (see the subtest).
    noChangeFlake = pkgs.writeText "flake.nix" ''
      {
        inputs.common.url = "path:/etc/common-src";
        outputs = { self, common }: {
          nixosConfigurations.rpi5.config.system.build.toplevel.drvPath = "${bDrv}";
        };
      }
    '';
  in ''
    import subprocess

    A = "${nodes.machine.system.build.toplevel}"
    B = "${nodes.trial.system.build.toplevel}"
    C = "${nodes.bad.system.build.toplevel}"
    by_toplevel = {A: machine, B: trial, C: bad}
    gate = "${nodes.machine.common.rpiBootloader.updateGate}/bin/rpi-boot-update-gate"
    install_step = "${nodes.trial.common.rpiBootloader.installStep}/bin/rpi-boot-install"
    LOCK = "/run/boot-state.lock"

    env_img = machine.shared_dir / "card.img"
    fw_cfg = machine.shared_dir / "fw_env.config"
    # The card as the image builder lays it down: the env copies at 8 MiB and 24 MiB, and the FAT
    # partition the reboot rule checks.
    subprocess.run(["cp", "--sparse=always", "--no-preserve=mode", "${card.image}", str(env_img)], check=True)
    fw_cfg.write_text(f"{env_img} 0x800000 0x4000\n{env_img} 0x1800000 0x4000\n")

    def host_env(name):
        out = subprocess.run(["${pkgs.ubootTools}/bin/fw_printenv", "-l", str(machine.shared_dir), "-c", str(fw_cfg), "-n", name],
                             check=True, capture_output=True, text=True).stdout
        return int(out.strip())

    def host_setenv(name, value):
        subprocess.run(["${pkgs.ubootTools}/bin/fw_setenv", "-l", str(machine.shared_dir), "-c", str(fw_cfg), name, str(value)], check=True)

    def guest_env(m):
        ua = int(m.succeed("rpi-boot-env -n upgrade_available").strip())
        bc = int(m.succeed("rpi-boot-env -n bootcount").strip())
        return ua, bc

    def links(m):
        """The raw link targets, not resolved: the spec wants store paths, never a profile link."""
        return (m.succeed("readlink /boot/normal").strip(),
                m.succeed("readlink /boot/fallback").strip())

    def kept_alive_by(m, path, link):
        """GC cannot take `path`: nix refuses to delete it, and /boot/<link> is among its roots."""
        roots = m.succeed(f"nix-store --query --roots {path}")
        assert f"/boot/{link}" in roots or f"rpi-boot-{link}" in roots, (link, roots)
        status, out = m.execute(f"nix-store --delete {path} 2>&1")
        assert status != 0 and "still alive" in out, (status, out)

    def uboot(normal, fallback):
        """U-Boot's bootcount_env + bootcmd/altbootcmd. Returns the generation it boots."""
        ua = host_env("upgrade_available")
        bc = host_env("bootcount") + 1 if ua else 1
        if ua:
            host_setenv("bootcount", bc)
        use_fallback = bool(ua) and bc > 3
        choice = fallback if use_fallback else normal
        print(f"u-boot: upgrade_available={ua} bootcount={bc} -> {'altbootcmd' if use_fallback else 'bootcmd'}: {choice}")
        return choice

    def power_on(normal, fallback):
        m = by_toplevel[uboot(normal, fallback)]
        m.start()
        m.wait_for_unit("multi-user.target")
        return m

    def last_run_log(m, unit):
        """The journal of the unit's most recent run."""
        inv = m.succeed(f"systemctl show {unit} -p InvocationID --value").strip()
        return m.succeed(f"journalctl _SYSTEMD_INVOCATION_ID={inv} -o cat --no-pager")

    def hold_boot_lock(m):
        """Hold the boot-state lock from outside, as a concurrent state change would."""
        m.succeed("systemd-run --collect --unit=hold-boot-lock "
                  f"/run/current-system/sw/bin/flock {LOCK} /run/current-system/sw/bin/sleep infinity")
        m.wait_until_fails(f"flock --nonblock {LOCK} true")

    def release_boot_lock(m):
        m.succeed("systemctl stop hold-boot-lock.service")

    def waits_on_lock(m, unit):
        """`unit` is running and parked in flock(1): waiting for the boot-state lock."""
        m.wait_until_succeeds(
            f"cg=$(systemctl show -p ControlGroup --value {unit}) && test -n \"$cg\" && "
            "for p in $(cat /sys/fs/cgroup$cg/cgroup.procs); do "
            "[ \"$(cat /proc/$p/comm 2>/dev/null)\" = flock ] && exit 0; done; exit 1",
            timeout=60)

    # Serves time only once a subtest starts its chronyd.
    ntp.start()

    with subtest("first boot of the image: not a trial, nothing moves"):
        machine.start()
        machine.wait_for_unit("multi-user.target")
        # What the image builder writes: both links at the image's generation.
        machine.succeed(f"mkdir -p /boot && ln -s {A} /boot/normal && ln -s {A} /boot/fallback && sync -f /boot")
        machine.succeed("systemctl start rpi-boot-detect-failure rpi-boot-bless rpi-boot-disarm rpi-boot-trial-deadline")
        assert links(machine) == (A, A), links(machine)
        assert guest_env(machine) == (0, 0)
        machine.succeed(gate)

    with subtest("watchdog and error-recovery settings are live"):
        machine.wait_until_succeeds("ls -l /proc/1/fd | grep -q /dev/watchdog0", timeout=60)
        machine.succeed("systemctl show -p RuntimeWatchdogUSec | grep -qx RuntimeWatchdogUSec=5min")
        machine.succeed("systemctl show multi-user.target -p JobTimeoutUSec | grep -qx JobTimeoutUSec=15min")
        machine.succeed("systemctl show multi-user.target -p JobTimeoutAction | grep -qx JobTimeoutAction=reboot-force")
        machine.succeed("grep -qw watchdog.open_timeout=300 /proc/cmdline")
        machine.succeed(f"grep -q '^LABEL {B}$' {B}/extlinux.conf")
        machine.succeed(f"grep -q '^  APPEND init={B}/init ' {B}/extlinux.conf")

    with subtest("an unreadable environment blocks installing and updating"):
        with open(env_img, "r+b") as f:
            backup = f.read(32 * 1024 * 1024)
            f.seek(0)
            f.write(bytes(len(backup)))
        machine.succeed("blockdev --flushbufs /dev/disk/by-id/virtio-card")
        status, out = machine.execute(f"{B}/bin/switch-to-configuration boot 2>&1")
        assert status != 0 and "U-Boot environment unreadable" in out, (status, out)
        status, out = machine.execute(f"{gate} 2>&1")
        assert status != 0 and "unreadable; skipping the update" in out, (status, out)
        assert links(machine) == (A, A)
        with open(env_img, "r+b") as f:
            f.write(backup)
        machine.succeed("blockdev --flushbufs /dev/disk/by-id/virtio-card")
        assert guest_env(machine) == (0, 0)

    with subtest("a failed environment write blocks installing"):
        # Reads still work and writes fail: the validation passes, fw_setenv itself fails.
        machine.succeed("blockdev --setro /dev/disk/by-id/virtio-card")
        assert guest_env(machine) == (0, 0)
        status, out = machine.execute(f"{B}/bin/switch-to-configuration boot 2>&1")
        assert status != 0, (status, out)
        assert "U-Boot environment unreadable" not in out, f"failed at the read, not the write: {out}"
        assert links(machine) == (A, A), links(machine)
        machine.succeed("blockdev --setrw /dev/disk/by-id/virtio-card")
        assert guest_env(machine) == (0, 0)

    with subtest("manual deploy of B arms U-Boot and makes B the next trial"):
        # nixos-rebuild boot's path: B's switch-to-configuration runs B's installBootLoader.
        machine.succeed(f"{B}/bin/switch-to-configuration boot")
        assert links(machine) == (B, A), links(machine)
        assert guest_env(machine) == (1, 0)
        # A pending, not yet booted install does not block the next update.
        machine.succeed(gate)
        machine.shutdown()

    with subtest("B boots as a trial, is blessed once healthy, then U-Boot is disarmed"):
        m = power_on(B, A)
        assert m is trial
        assert trial.succeed("readlink -f /run/booted-system").strip() == B
        # A trial is running: the update is skipped.
        trial.fail(gate)
        trial.succeed("systemctl start rpi-boot-bless")
        assert links(trial) == (B, A), "blessed while the tunnel stand-in is down"
        # The tunnel answers, but the clock has never been synchronised: the time server is down.
        trial.succeed("touch /run/test-trial-healthy")
        trial.succeed("systemctl start rpi-boot-bless")
        bless_log = last_run_log(trial, "rpi-boot-bless.service")
        assert "iroh-tunnel: ok" in bless_log and "clock-synced: not yet" in bless_log, bless_log
        assert links(trial) == (B, A), "blessed with an unsynchronised clock"
        # Healthy once chrony syncs -- but another state change holds the lock, so Bless waits.
        hold_boot_lock(trial)
        ntp.succeed("systemctl start chronyd.service")
        ntp.wait_for_unit("chronyd.service")
        # A burst instead of waiting out the poll interval: the trial deadline is 150 s.
        trial.wait_until_succeeds("chronyc burst 4/4 >/dev/null && chronyc waitsync 15 0 0 1", timeout=120)
        trial.succeed("systemctl start --no-block rpi-boot-bless")
        waits_on_lock(trial, "rpi-boot-bless.service")
        assert links(trial) == (B, A), "blessed while another state change held the lock"
        release_boot_lock(trial)
        trial.wait_until_succeeds(f'test "$(readlink /boot/fallback)" = {B}', timeout=120)
        trial.wait_until_succeeds("test \"$(rpi-boot-env -n upgrade_available)\" = 0", timeout=180)
        assert guest_env(trial) == (0, 1), guest_env(trial)
        trial.succeed(gate)

    with subtest("bad update C: three trials, each rebooted by the deadline, then the fallback"):
        trial.succeed(f"{C}/bin/switch-to-configuration boot")
        assert links(trial) == (C, B)
        trial.shutdown()
        for attempt in (1, 2, 3):
            m = power_on(C, B)
            assert m is bad, f"attempt {attempt} did not boot C"
            bad.fail(gate)
            if attempt == 1:
                # B is not booted and no profile names it: /boot/fallback alone keeps the
                # generation U-Boot falls back to from the nightly GC.
                kept_alive_by(bad, B, "fallback")
            # Never healthy: the deadline reboots it (QEMU runs with -no-reboot, so it exits).
            bad.wait_for_shutdown()
        m = power_on(C, B)
        assert m is trial, "U-Boot did not fall back after bootlimit"
        trial.wait_until_succeeds(f'test "$(readlink /boot/normal)" = {B}', timeout=60)
        assert links(trial) == (B, B)
        trial.wait_until_succeeds("test \"$(rpi-boot-env -n upgrade_available)\" = 0", timeout=180)
        assert guest_env(trial) == (0, 4), guest_env(trial)
        # Detect failure ran once; the update is allowed again (and would rebuild C).
        trial.succeed(gate)

    with subtest("the update process: gate, build, profile, install step, reboot rule"):
        trial.succeed("systemctl stop nixos-upgrade.timer nix-gc.timer")
        trial.succeed(
            "mkdir -p /etc/nixos /etc/common-src",
            "printf '{ outputs = _: { }; }\\n' > /etc/common-src/flake.nix",
            "cp ${noChangeFlake} /etc/nixos/flake.nix && chmod u+w /etc/nixos/flake.nix",
            "cd /etc/nixos && git init -q && git add -A && git -c user.email=t@t -c user.name=t commit -q -m flake",
        )

        # The nightly with nothing new: the flake resolves to the running B, the boot target since
        # the fallback. Nothing is built or installed, U-Boot is not re-armed, and B is already
        # what boots: no reboot.
        #
        # B's .drv is in the guest's store (the host store, shared) but not in its nix database,
        # and its build-time closure is in neither. Registered alone, without references: with
        # B itself valid, nix reads the .drv for its output path and never looks further.
        trial.succeed(
            "printf '%s\\n%s\\n%s\\n\\n0\\n' ${bDrv} "
            "$(nix-hash --type sha256 ${bDrv}) $(nix-store --dump ${bDrv} | wc -c) | nix-store --load-db"
        )
        assert links(trial) == (B, B) and guest_env(trial) == (0, 4), (links(trial), guest_env(trial))
        trial.succeed("systemctl start nixos-upgrade.service")
        run_log = last_run_log(trial, "nixos-upgrade.service")
        assert "auto-upgrade: nothing to build" in run_log, run_log
        assert "is already the boot target" in run_log, run_log
        assert links(trial) == (B, B), links(trial)
        assert guest_env(trial) == (0, 4), f"re-armed with nothing to install: {guest_env(trial)}"
        trial.fail("test -e /run/systemd/shutdown/scheduled")

        # A real update.
        trial.succeed(
            "cp ${updateFlake} /etc/nixos/flake.nix",
            "cd /etc/nixos && git -c user.email=t@t -c user.name=t commit -q -am update",
        )
        trial.succeed("systemctl start nixos-upgrade.service")
        new = trial.succeed("readlink /boot/normal").strip()
        assert new.endswith("-fake-update-system"), new
        kept_alive_by(trial, new, "normal")
        assert trial.succeed("readlink -f /nix/var/nix/profiles/system").strip() == new
        assert links(trial) == (new, B)
        assert guest_env(trial) == (1, 0), guest_env(trial)
        # Boot target differs from the booted system: reboot scheduled.
        trial.succeed("test -e /run/systemd/shutdown/scheduled")
        trial.succeed("shutdown -c")

        # Same flake again: already the boot target, nothing is installed (bootcount stays
        # 0 and is not re-armed), but the boot target still differs from the booted system.
        trial.succeed("systemctl start nixos-upgrade.service")
        assert "is already the boot target" in last_run_log(trial, "nixos-upgrade.service")
        trial.succeed("test -e /run/systemd/shutdown/scheduled")
        trial.succeed("shutdown -c")

        # A trial is running (armed, counted, normal != fallback): the gate skips the update
        # -- a skip, not a failure: the unit does not fail, nothing is built or installed, and
        # no reboot is scheduled.
        trial.succeed("${pkgs.ubootTools}/bin/fw_setenv -c $(grep -o '/nix/store/[^ ]*fw_env.config' $(command -v rpi-boot-env) | head -1) bootcount 1")
        trial.succeed("systemctl start nixos-upgrade.service")
        trial.fail("systemctl is-failed --quiet nixos-upgrade.service")
        result = trial.succeed("systemctl show nixos-upgrade.service -p Result --value").strip()
        assert result == "exec-condition", result
        run_log = last_run_log(trial, "nixos-upgrade.service")
        assert "a trial is running or just failed" in run_log, run_log
        # Neither the prebuild nor the install ran.
        assert "auto-upgrade:" not in run_log, run_log
        trial.fail("test -e /run/systemd/shutdown/scheduled")
        assert trial.succeed("readlink /boot/normal").strip() == new

    with subtest("every state change waits for the boot-state lock"):
        # (Bless was shown waiting during B's trial.) The units' own timers would run them
        # behind the driver's back.
        trial.succeed("systemctl stop rpi-boot-bless.timer rpi-boot-disarm.timer rpi-boot-trial-deadline.timer")

        # Running the fallback B, armed and counted, normal elsewhere: Detect failure's case.
        assert links(trial) == (new, B) and guest_env(trial) == (1, 1), (links(trial), guest_env(trial))
        hold_boot_lock(trial)
        trial.succeed("systemctl restart --no-block rpi-boot-detect-failure.service")
        waits_on_lock(trial, "rpi-boot-detect-failure.service")
        assert links(trial) == (new, B), "detect-failure moved /boot/normal under someone else's lock"
        release_boot_lock(trial)
        trial.wait_until_succeeds(f'test "$(readlink /boot/normal)" = {B}', timeout=60)

        # normal == fallback, still armed and counted: Disarm's case.
        assert guest_env(trial) == (1, 1), guest_env(trial)
        hold_boot_lock(trial)
        trial.succeed("systemctl start --no-block rpi-boot-disarm.service")
        waits_on_lock(trial, "rpi-boot-disarm.service")
        assert guest_env(trial) == (1, 1), "disarm wrote the environment under someone else's lock"
        release_boot_lock(trial)
        trial.wait_until_succeeds('test "$(rpi-boot-env -n upgrade_available)" = 0', timeout=60)

        # The install step, as the update process and installBootLoader run it.
        assert links(trial) == (B, B) and guest_env(trial) == (0, 1), (links(trial), guest_env(trial))
        hold_boot_lock(trial)
        trial.succeed(f"systemd-run --collect --remain-after-exit --unit=locked-install {install_step} {C}")
        waits_on_lock(trial, "locked-install.service")
        assert links(trial) == (B, B) and guest_env(trial) == (0, 1), "install ran under someone else's lock"
        release_boot_lock(trial)
        trial.wait_until_succeeds(f'test "$(readlink /boot/normal)" = {C}', timeout=60)
        assert guest_env(trial) == (1, 0), guest_env(trial)
        assert trial.succeed("systemctl show -p Result --value locked-install.service").strip() == "success"
  '';
}
