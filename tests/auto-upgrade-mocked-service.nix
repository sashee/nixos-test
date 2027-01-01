{ nixpkgs
, pkgs
, autoUpgradeModule
, stateVersion
, nodeModule ? { }
, flakeRef
}:

let
  fakeNixosRebuild = pkgs.runCommand "fake-nixos-rebuild" { } ''
    mkdir -p $out/bin
    cat > $out/bin/nixos-rebuild <<'EOF'
    #!${pkgs.runtimeShell}
    set -eu
    printf 'nixos-rebuild' >> /run/auto-upgrade-calls.log
    printf ' %s' "$@" >> /run/auto-upgrade-calls.log
    printf '\n' >> /run/auto-upgrade-calls.log
    EOF
    chmod +x $out/bin/nixos-rebuild
  '';
  # The same, for a node with its own install step (the rpi boot loader): there the upgrade
  # does not call nixos-rebuild but evaluates and builds the toplevel itself, sets the profile
  # and hands it to the install step. That last call is what is mocked.
  fakeInstall = pkgs.writeShellScript "fake-install" ''
    printf 'install %s\n' "$*" >> /run/auto-upgrade-calls.log
  '';
in
nixpkgs.lib.nixos.runTest {
  name = "auto-upgrade-mocked-service";
  hostPkgs = pkgs;

  nodes.machine = { config, lib, ... }: {
    imports = [ autoUpgradeModule nodeModule ];

    # mkDefault so a full system config (e.g. the rpi one) can set its own flake.
    common.autoUpgrade.flake = lib.mkDefault flakeRef;

    # Off: a test node's writable store is a RAM-backed tmpfs of a few hundred MB, below the
    # deployed 1 GiB floor, so the guard would terminate the run before the command shape
    # this test asserts on is ever reached. tests/auto-upgrade-disk-guard.nix owns the guard.
    common.autoUpgrade.minFreeBytes = 0;

    # This test covers timer + command shape; reboot behavior is covered by the
    # auto-upgrade-reboot test. Force both reboot paths off so the mocked rebuild (which never
    # updates the system profile) never reboots mid-test. (nodeModule is the rpi config, which
    # enables rebootOnChange.)
    system.autoUpgrade.allowReboot = lib.mkForce false;
    common.autoUpgrade.rebootOnChange = lib.mkForce false;

    networking.hostName = "auto-upgrade-mocked-service";
    system.stateVersion = stateVersion;

    # The mocks append to this; create it up front so the test can count it before the first
    # upgrade run. The test driver runs every command with `set -euo pipefail`, so reading a
    # missing file fails rather than counting zero.
    systemd.tmpfiles.rules = [ "f /run/auto-upgrade-calls.log 0644 root root -" ];

    system.build.nixos-rebuild = lib.mkForce fakeNixosRebuild;
    common.autoUpgrade.installCommand =
      lib.mkIf (config.common.rpiBootloader.enable or false) (lib.mkForce "${fakeInstall}");

    # The prebuild phase is deliberately NOT exercised here -- tests/auto-upgrade-prebuild.nix
    # runs the real one against a purpose-built flake. It also cannot be mocked the way it
    # used to be: the old `path = mkBefore [ fakeNix ]` trick no longer intercepts anything,
    # because the prebuild is a writeShellApplication that puts its own runtimeInputs
    # (including the real nix) at the front of PATH. So replace the whole phase with a marker
    # that logs exactly one line, keeping this test about the unit's shape.
    systemd.services.nixos-upgrade.preStart = lib.mkForce ''
      ${pkgs.coreutils}/bin/printf 'prebuild\n' >> /run/auto-upgrade-calls.log
    '';

    # The upgrade drags a GC in ahead of itself. An unbounded collect over the 9p-mounted
    # host store would dominate this test's runtime, so make it a no-op; that the real GC is
    # pulled in (and not skipped by its own guard) is covered by
    # tests/nix-gc-upgrade-exclusion.nix.
    systemd.services.nix-gc.script = lib.mkForce "${pkgs.coreutils}/bin/true";
  };

  testScript = { nodes, ... }: let
    installPath = nodes.machine.common.autoUpgrade.installCommand != null;
  in ''
    import shlex

    machine.start()
    machine.wait_for_unit("multi-user.target")

    machine.succeed("systemctl show nixos-upgrade.timer -p TimersCalendar --value | grep -F '*-*-* 00:00:00'")
    machine.succeed("systemctl show nixos-upgrade.timer -p Persistent --value | grep -F yes")
    machine.succeed("systemctl show nixos-upgrade.timer -p RandomizedDelayUSec --value | grep -F '2h'")
    machine.succeed("systemctl is-active --quiet nixos-upgrade.timer")

    def prop(unit, name):
        # Returned verbatim, not parsed: systemd renders these inconsistently -- the timer's
        # LastTriggerUSecMonotonic comes out as "12.910274s" while the service's
        # InactiveEnterTimestampMonotonic comes out as raw microseconds, and both are a bare
        # "0" while unset. So compare them for *change*; a monotonic clock only moves
        # forward, so "changed" means "advanced".
        return machine.succeed(f"systemctl show {unit} -p {name} --value").strip()

    def wait_until_changed(unit, name, previous):
        machine.wait_until_succeeds(
            f'test "$(systemctl show {unit} -p {name} --value)" != {shlex.quote(previous)}',
            timeout=120,
        )

    def calls():
        return int(machine.succeed("wc -l < /run/auto-upgrade-calls.log").strip())

    def trigger_daily_upgrade():
        """Cross the next daily occurrence; return how many mocked calls that run logged.

        Readiness comes from systemd's record of the timer firing and of the service
        invocation ending -- NOT from Result/ActiveState, which already read
        success/inactive for a unit that has never started. Both timestamps are
        CLOCK_MONOTONIC, so the date jumps below cannot move them.
        """
        # Here `inactive` means only "nothing running right now" (also true when the unit
        # never ran), so the snapshots are taken against a quiet unit.
        machine.wait_until_succeeds(
            "systemctl show nixos-upgrade.service -p ActiveState --value | grep -Fqx inactive"
        )
        before_trigger = prop("nixos-upgrade.timer", "LastTriggerUSecMonotonic")
        before_finish = prop("nixos-upgrade.service", "InactiveEnterTimestampMonotonic")
        before_calls = calls()

        # The next LOCAL midnight by the guest's own clock, never a fixed date: the clock has to
        # move forward, and a fixed date is eventually in the past (the guest boots up to 34h
        # ahead of real time, lib/test-rtc-base.nix). A backward jump past a never-fired timer's
        # start makes systemd rebase it on the new time, so it waits for the day after.
        midnight = int(machine.succeed("date -d 'tomorrow 00:00' +%s").strip())

        # The jump to 1 minute past may land inside the 2h randomized delay window; 2h05m is
        # past the whole window. Together they cross this day's occurrence exactly once. Epoch
        # seconds, since a wall-clock 02:05 does not exist on the day DST starts.
        machine.succeed(f"date -s @{midnight + 60}")
        machine.succeed(f"date -s @{midnight + 2 * 3600 + 5 * 60}")

        wait_until_changed("nixos-upgrade.timer", "LastTriggerUSecMonotonic", before_trigger)
        wait_until_changed("nixos-upgrade.service", "InactiveEnterTimestampMonotonic", before_finish)
        machine.succeed("systemctl show nixos-upgrade.service -p Result --value | grep -qx success")
        return calls() - before_calls

    # One daily occurrence == one run == two mocked calls (prebuild + the rebuild: nixos-rebuild,
    # or the install step).
    first = trigger_daily_upgrade()
    assert first == 2, f"one upgrade should log 2 calls (prebuild + rebuild), got {first}"

    # The timer must re-arm: the next daily occurrence adds exactly one more run.
    next_day = trigger_daily_upgrade()
    assert next_day == 2, f"the next day's occurrence should add 2 more calls, got {next_day}"

    with subtest("the prebuild runs before the rebuild"):
        # spec/features/auto-upgrade.md orders the whole prebuild (gc, lock update, eval,
        # one-by-one build) ahead of the rebuild. Ordering, not just presence: a rebuild that
        # ran first would be building an un-prepared system.
        machine.succeed("test \"$(tail -n 2 /run/auto-upgrade-calls.log | sed -n '1p')\" = 'prebuild'")

    with subtest("a GC is ordered before the upgrade"):
        # Declared here, exercised for real in tests/nix-gc-upgrade-exclusion.nix. Pinned
        # because the alternative implementation -- calling `systemctl start --wait
        # nix-gc.service` from the prebuild -- is silently broken: the upgrade is
        # `activating` at that point, so nix-gc's own guard would skip it.
        machine.succeed("systemctl show nixos-upgrade.service -p Wants --value | grep -F 'nix-gc.service'")
        machine.succeed("systemctl show nixos-upgrade.service -p After --value | grep -F 'nix-gc.service'")

  '' + (if installPath then ''
    with subtest("the update installs the flake's toplevel through the install step"):
        # The deployed rpi path (spec/features/rpi/rpi-bootloader.md, "Update process"): the
        # gate decides first, then the toplevel of the configured flake goes to the install
        # step. Build caps: the prebuild's are pinned in tests/auto-upgrade-prebuild.nix, and
        # by then the toplevel is built.
        machine.succeed("systemctl show nixos-upgrade.service -p ExecCondition --value | grep -F rpi-boot-update-gate")
        machine.succeed("""
          second="$(tail -n 2 /run/auto-upgrade-calls.log | sed -n '2p')"
          case "$second" in
            "install /nix/store/"*"-stand-in-update-system") ;;
            *) echo "unexpected: $second" >&2; exit 1 ;;
          esac
        """)
  '' else ''
    machine.succeed("""
      second="$(tail -n 2 /run/auto-upgrade-calls.log | sed -n '2p')"
      case "$second" in
        "nixos-rebuild boot "*) ;;
        *) exit 1 ;;
      esac
      case "$second" in *"--refresh"*) ;; *) exit 1 ;; esac
      case "$second" in *"--flake ${flakeRef}"*) ;; *) exit 1 ;; esac
      case "$second" in *"--print-build-logs"*) ;; *) exit 1 ;; esac
      case "$second" in *"--commit-lock-file"*) ;; *) exit 1 ;; esac
      case "$second" in *"--upgrade"*) ;; *) exit 1 ;; esac
      # Concurrency caps: the unattended upgrade must stay bounded on low-RAM hosts (see
      # the flags comment in modules/auto-upgrade.nix). Pinned so they cannot silently drop.
      case "$second" in *"--cores 1"*) ;; *) exit 1 ;; esac
      case "$second" in *"--max-jobs 1"*) ;; *) exit 1 ;; esac
    """)
  '');
}
