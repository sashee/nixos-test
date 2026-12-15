{ nixpkgs, pkgs, stateVersion, machineModule }:

# Concept test: run the module's PRODUCTION timer constants (bootGrace=5min,
# setupTimeout=10min -- deliberately NOT overridden here) in seconds of wall time
# via QEMU icount. `-icount shift=0,sleep=off` derives the guest clock from
# executed instructions (1 ns each) and, whenever the guest is idle, warps the
# virtual clock to the next timer deadline instead of sleeping in real time.
# Monotonic timers (OnBootSec, systemd-run --on-active) -- which no wall-clock trick
# can reach -- fire at their real deadlines almost for free. TCG-only (no KVM), so
# busy phases (boot) run slow in wall time; the payoff is that idle waits cost nothing.
#
# The shift is FIXED, not `auto`. `auto` retunes it so busy virtual time tracks wall
# time, which makes the guest's view of its own boot as slow as the host's emulation:
# the real rpi config then took 720 virtual seconds to reach multi-user on x86, the
# check fired mid-boot at 300s, was starved past its TimeoutStartSec and killed, and
# the test failed for reasons of host speed alone. With shift=0 the same boot is ~40
# virtual seconds on any host -- a ~1 GHz guest, still slower than the Pi -- so the
# virtual timeline is a function of the instructions executed, not of the runner.
#
# Timing-sensitive scripting rule: ANY idle gap between driver commands warps the
# clock, potentially past the next boundary (the +15min safety reboot). So the
# script synchronizes with guest-side blocking sleeps and compound one-liners,
# and never polls across a boundary.
#
# machineModule is the system under test: both variants pass the REAL rpi config (hosts/rpi5
# on the Pi kernel for aarch64, on the stock kernel for x86), so the production constants
# run against the deployed stack. machineModule must not bring an -rtc flag of its own
# (rpiNodeBase / rpi5X86NodeBase, not the *SystemModule variants): this node must own the
# ONLY -rtc flag on the QEMU command line. It needs `clock=vm` (so the RTC follows the
# virtual clock), and virtualisation.qemu.options is a list, so a node that also picked up
# the shared `-rtc base=...` helper would emit two -rtc options whose merge order is
# undefined. `rtcOption` below therefore adds clock=vm to that same helper's base, the
# tomorrow-10:00 every test in this repo uses.
#
# Anything that wakes the guest periodically defeats this test: the warp only skips time
# while the guest is idle. The rpi variant forces off common.irohSsh.failsafe for that
# reason (see flake.nix) -- worth remembering before adding another polling unit to the
# node.
let
  # lib/test-rtc-base.nix's flag with clock=vm added. Its coreutils runs on the driver's
  # platform, which is hostPkgs (= pkgs) below.
  rtcOption = "-rtc clock=vm,${
    pkgs.lib.removePrefix "-rtc " (import ../lib/test-rtc-base.nix pkgs.coreutils)
  }";

  # The setup script drives the radio through nmcli; here there is no radio and
  # NetworkManager never starts (see below), so nmcli logs and plays NetworkManager's part
  # with eth1 standing in for the radio: `up` puts the AP's gateway address on it (where
  # the module's dnsmasq binds), and the device query names it. Absolute `ip`: the setup
  # script's PATH is its own runtimeInputs.
  fakeNmcli = pkgs.writeShellScriptBin "nmcli" ''
    echo "nmcli $*" >> /tmp/nmcli.log
    case "$*" in
      *"connection up"*) ${pkgs.iproute2}/bin/ip addr replace 10.42.0.1/24 dev eth1 ;;
      *GENERAL.DEVICES*) echo eth1 ;;
    esac
    exit 0
  '';
  # `link` must answer "Not connected." explicitly rather than staying silent. The check
  # treats a NON-ZERO exit from iw as "the radio is unusable, do not enter setup mode"
  # (see modules/connectivity-fallback.nix), so a fake that failed -- or that a future
  # `set -o pipefail`-ish change made fail -- would swallow the trigger, and the
  # safety-net-reboot assertion below would never fire while the test still looked like
  # it was exercising the production constants. `iw dev` lists one interface (eth1, the
  # stand-in radio), so the check has something to sample. Other subcommands (`iw reg set`,
  # from the setup script) just get logged.
  fakeIw = pkgs.writeShellScriptBin "iw" ''
    echo "iw $*" >> /tmp/iw.log
    if [ "$1" = dev ] && [ -z "''${2-}" ]; then
      printf '\tInterface eth1\n\t\ttype managed\n'
    elif [ "''${3-}" = "link" ]; then
      echo "Not connected."
    fi
    exit 0
  '';
in
nixpkgs.lib.nixos.runTest {
  name = "connectivity-fallback-timing";
  hostPkgs = pkgs;

  nodes.machine = { config, lib, pkgs, ... }: {
    imports = [ machineModule ];

    networking.hostName = "nixos-rpi5";
    # NetworkManager is enabled by the host config but never started here: its periodic
    # work (DHCP, connectivity checks) would keep waking the guest and defeat the icount
    # warp. The module only orders After= it, so leaving it unwanted cannot hold anything up.
    systemd.services.NetworkManager.wantedBy = lib.mkForce [ ];
    systemd.services.NetworkManager-wait-online.wantedBy = lib.mkForce [ ];

    # Not enabled here: hosts/rpi5 turns it on, and the test relies on that.
    common.connectivityFallback = {
      # eth1 exists in the VM and stands in for the radio (see the fakes), so the AP-side
      # services come up cleanly. bootGrace/setupTimeout/association all stay at
      # PRODUCTION defaults -- that is the point of this test. The sampling loop is
      # deliberately NOT shortened: a guest blocked on `sleep 10` is idle, so icount
      # warps over it for almost no wall time, and running the real sample count is
      # what makes this test cover the check completing inside its TimeoutStartSec --
      # past that the check would be SIGTERMed before it ever reaches
      # `systemctl start ... setup.service`, and a host with no wifi would silently
      # never enter setup mode. TimeoutStartSec is derived from the same two options,
      # so this is the test that the derivation leaves usable headroom.
      tools.networkmanager = fakeNmcli;
      tools.iw = fakeIw;
    };

    virtualisation.qemu.options = [
      # Override the base accel=kvm:tcg -- icount requires TCG (later -machine
      # keys win over earlier ones).
      "-machine accel=tcg"
      # Guest clock from instruction count; warp over idle instead of sleeping.
      "-icount shift=0,sleep=off"
      # RTC follows the virtual clock; base per repo convention. The only -rtc on the
      # command line (see header).
      rtcOption
    ];

    system.stateVersion = stateVersion;
  };

  testScript = ''
    import time

    machine.start()
    machine.wait_for_unit("multi-user.target")
    boot_uptime = float(machine.succeed("cut -d' ' -f1 /proc/uptime"))
    t0 = time.monotonic()

    with subtest("production OnBootSec=5min fires at its real deadline"):
        # Guest-side blocking sleep past the +300s boundary AND past the sampling loop:
        # while the guest sleeps, the warp delivers the check timer at exactly 300s.
        # The status queries ride in the same command -- no idle gap to warp through.
        #
        # Probe instant = 300 (OnBootSec) + 50 (the production sampling window:
        # (association.samples - 1) x association.intervalSeconds) + margin = 380.
        # Raising either association option eats that margin. The next boundary is the
        # safety-net reboot at ~950s, so there is ample room above.
        #
        # The awk clamps to `sleep 1` on a boot that reaches multi-user after ~380s; with
        # the fixed shift the x86 variant gets there at ~40s, so the sleep is what carries
        # the driver across the check here.
        out = machine.succeed(
            "sleep \"$(awk '{d=380-$1; print (d<1)?1:d}' /proc/uptime)\"; "
            "systemctl is-active connectivity-fallback-setup.service || true; "
            # One property per call: `systemctl show` with several -p flags gives no
            # documented output order. Both queries ride in this same command, so there
            # is still no idle gap for the clock to warp through.
            "systemctl show connectivity-fallback-check.service "
            "-p ExecMainStartTimestampMonotonic --value; "
            "systemctl show connectivity-fallback-check.service "
            "-p ExecMainExitTimestampMonotonic --value"
        )
        state, check_start_us, check_exit_us = out.split()
        check_start = int(check_start_us) / 1e6
        check_exit = int(check_exit_us) / 1e6
        machine.log(
            f"check ran {check_start:.1f}s..{check_exit:.1f}s monotonic "
            f"({check_exit - check_start:.1f}s in the sampling loop); "
            f"setup.service is {state}"
        )
        assert state == "active", out
        # Two independent properties, asserted separately so a failure says which one
        # broke: the monotonic timer fired at its real 300s deadline, and the production
        # sampling loop takes the time the options say it should while staying inside the
        # check service's derived TimeoutStartSec (window + 30s).
        #
        # Bounded on BOTH sides. The upper bound is the TimeoutStartSec headroom. The
        # lower bound is the one that carries weight: the whole point of sampling is that
        # a momentary flap cannot trigger setup mode, and a check that returned in 2s
        # would have skipped the waiting entirely while every other assertion here still
        # passed. Expected 50s ((6 - 1) x 10s); the slack absorbs process-spawn overhead
        # under TCG and systemd's 1s AccuracySec.
        assert 295 <= check_start <= 305, f"check started at monotonic {check_start}s"
        sampling_loop = check_exit - check_start
        assert 45 <= sampling_loop <= 70, f"sampling loop took {sampling_loop}s"

    with subtest("production setupTimeout=10min really reboots; warp makes it cheap"):
        # ~600 further virtual seconds with zero driver interaction.
        machine.wait_for_shutdown()
        wall = time.monotonic() - t0
        # The safety-net reboot is scheduled (systemd-run --on-active=10min) as the
        # setup script's first step, right after the check exits -- so derive the span
        # rather than hardcoding it, since it moves with the sampling loop.
        virtual = (check_exit + 600) - boot_uptime
        machine.log(
            f"boot reached multi-user at guest uptime {boot_uptime:.0f}s; "
            f"then ~{virtual:.0f}s virtual took {wall:.0f}s wall"
        )
        # The span the ratio below is computed over. Every virtual second spent booting is
        # one the driver never gets to watch the warp over, so a long boot shrinks `virtual`
        # and the ratio quietly measures less and less. Assert the span explicitly so that
        # degradation fails loudly instead. Half of setupTimeout is the floor; measured 912s
        # on x86 (40s boot). With the fixed shift a boot only gets longer by executing more
        # instructions, so if this trips, look at what the boot started doing -- do not
        # lower the floor.
        assert virtual >= 300, (
            f"only {virtual:.0f}s of virtual span left after a {boot_uptime:.0f}s boot; "
            "the icount warp is barely being measured"
        )
        # The icount certificate: the virtual span must cost far less wall time than real
        # time (a non-warping run would need >= `virtual` seconds).
        #
        # Expressed as a ratio, not an absolute wall-clock bound. This used to be
        # `wall < 300`, which was already sitting at 96% of the observed value (288s) and
        # went to 99% once the production check loop lengthened the virtual span -- i.e.
        # it was one slow runner away from flaking while measuring nothing the ratio does
        # not measure better. The ratio also scales on its own if the sampling window
        # grows. Observed on x86: 0.24.
        ratio = wall / virtual
        assert ratio < 0.75, (
            f"warp too slow: {wall:.0f}s wall for {virtual:.0f}s virtual (ratio {ratio:.2f})"
        )
  '';
}
