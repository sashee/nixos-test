{ nixpkgs, pkgs, stateVersion, machineModule }:

# Trigger semantics for the connectivity check, isolated from the radio stack.
#
# This is the regression test for the shape of the 2026-07-27 outage. Back then the check
# asked the internet whether it should raise the setup AP: it probed a single third-party
# HTTP canary (detectportal.firefox.com), Mozilla migrated that host to a new CDN, the
# pinned address went stale, and the box rebooted every 15m23s for ~16 hours while its
# internet worked the whole time. The fix is not a better probe -- it is asking a question
# the module can actually act on. Setup mode hands out new wifi credentials, so the only
# condition it can repair is "not associated to any network", and that is read from the
# kernel: `iw dev` for the wifi interfaces, `iw dev <iface> link` for each one's state.
#
# What has to hold, and what breaks silently if it does not:
#
#   1. Sustained non-association enters setup mode -- otherwise a Pi that lost its wifi
#      never offers a way back in, and the module does nothing at all.
#   2. A SINGLE association anywhere in the sampling window wins. Association flaps (a
#      roam, a background scan, a driver hiccup), and if one unlucky reading were enough
#      the module would reproduce the old bootloop from a purely local cause. This is the
#      property the sampling loop exists for; with samples=1 the test above still passes
#      and only this one fails.
#   3. No usable radio (no wifi interface at all, or none that answers -- a dead driver)
#      must NOT enter setup mode. Without a radio the AP cannot beacon either, so the only
#      reachable outcome is a reboot every bootGrace+setupTimeout -- the same bootloop,
#      now caused by hardware rather than by someone else's CDN.
#   4. Interfaces are taken as the kernel names them, and all of them count. The Pi's
#      radio went wlan0 -> wld0 when iwd's udev link file went away, which a configured
#      name silently missed (case 3's fail-safe then kept setup mode off for good). An
#      association on any radio is connected; one radio that does not answer does not
#      stop setup mode on another that does.
#
# `iw` is replaced by a fake: `iw dev` lists the interfaces a case names, and each
# interface's `link` pops one line off that interface's own queue file, so the driver can
# script exactly what each sample sees -- which is the only way to test case 2 at all.
# Everything real about the radio (station mode, AP mode, DHCP, the portal, the firewall
# openings) is covered by connectivity-fallback.nix on mac80211_hwsim.
#
# machineModule is the system under test: the aarch64 variant passes the REAL rpi config
# (hosts/rpi5 on the Pi kernel, with only auto-upgrade and monitoring disabled), so the
# deployed stack -- dnscrypt, the doh egress rules, the default-deny firewall -- is live
# while the check runs. The x86 variant boots the same rpi config on x86 nixpkgs.
let
  interfaces = "/run/fake-iw-interfaces";
  queuePrefix = "/run/fake-iw-queue-";

  samples = 3;
  intervalSeconds = 2;

  # Stands in for `iw`.
  #   `iw dev`              -> the interfaces listed in ${interfaces}, in iw's layout
  #   `iw dev <iface> link` -> pops the first line of that interface's queue:
  #       up   -> print what an associated interface looks like, exit 0
  #       down -> "Not connected.", exit 0
  #       gone -> iw's own wording for a missing device, on stderr, exit non-zero
  #   anything else (the setup script's `iw reg set`) -> exit 0
  # An exhausted queue keeps returning its last verdict, so a test that under-fills it
  # fails on the assertion it is making rather than on a surprise from the fake.
  fakeIw = pkgs.writeShellScriptBin "iw" ''
    if [ "$1" = dev ] && [ -z "''${2-}" ]; then
      cat ${interfaces} 2>/dev/null | while read -r name; do
        if [ -n "$name" ]; then printf '\tInterface %s\n\t\ttype managed\n' "$name"; fi
      done
      exit 0
    fi
    if [ "$1" != dev ] || [ "''${3-}" != link ]; then
      exit 0
    fi
    queue="${queuePrefix}$2"
    verdict="$(head -n 1 "$queue" 2>/dev/null || true)"
    if [ "$(wc -l < "$queue" 2>/dev/null || echo 0)" -gt 1 ]; then
      tail -n +2 "$queue" > "$queue.next" && mv "$queue.next" "$queue"
    fi
    case "$verdict" in
      up)
        printf 'Connected to 02:00:00:00:01:00 (on %s)\n\tSSID: FakeNet\n\tfreq: 2437\n' "$2"
        ;;
      gone)
        echo "command failed: No such device (-19)" >&2
        exit 240
        ;;
      *)
        echo "Not connected."
        ;;
    esac
  '';
in
nixpkgs.lib.nixos.runTest {
  name = "connectivity-fallback-trigger";
  hostPkgs = pkgs;

  nodes.machine = { lib, pkgs, ... }: {
    imports = [ machineModule ];

    networking.hostName = "nixos-rpi5";

    # Not enabled here: hosts/rpi5 turns it on, and the test relies on that.
    common.connectivityFallback = {
      # Only the check's own view of the radio is faked. NetworkManager (from the host
      # config) is real and running; the setup script's `nmcli connection up` fails on a
      # node with no radio, which the setup-mode subtests use to check that a failed
      # session still arms the safety-net reboot.
      tools.iw = lib.mkForce fakeIw;
      association = { inherit samples; inherit intervalSeconds; };
      # The check is driven by hand here, so keep the boot timer far away, and keep the
      # safety-net reboot far enough out that a started setup mode cannot power-cycle
      # the VM mid-test.
      bootGrace = "1h";
      setupTimeout = "1h";
    };

    system.stateVersion = stateVersion;
  };

  testScript = ''
    machine.wait_for_unit("multi-user.target")

    # The timer must not have fired on its own; every assertion below is about a
    # hand-started run.
    machine.succeed("systemctl is-active connectivity-fallback-check.timer")
    machine.fail("systemctl is-active connectivity-fallback-setup.service")


    def run_check(verdicts):
        """verdicts: interface -> one verdict per sample; `iw dev` lists them in this order."""
        names = " ".join(verdicts)
        machine.succeed(f"rm -f ${queuePrefix}* && printf '%s\\n' {names} > ${interfaces}")
        for name, per_sample in verdicts.items():
            machine.succeed(f"printf '%s\\n' {' '.join(per_sample)} > ${queuePrefix}{name}")
        # Back-to-back `systemctl start` of a oneshot trips the start-limit otherwise.
        machine.succeed("systemctl reset-failed connectivity-fallback-check.service || true")
        machine.succeed("systemctl start connectivity-fallback-check.service")


    def check_journal():
        # Scope the read to the service's CURRENT invocation, so a later subtest cannot
        # see an earlier one's verdict. Rotating and vacuuming between runs does not
        # achieve that: `journalctl --vacuum-time=` drops archived files by their newest
        # entry's age, so a file rotated moments earlier is younger than any usable bound
        # and survives with the old lines in it. Same pattern as tests/iroh-ssh.nix and
        # tests/nix-gc-retention.nix.
        inv = machine.succeed(
            "systemctl show -p InvocationID --value connectivity-fallback-check.service"
        ).strip()
        return machine.succeed(f"journalctl _SYSTEMD_INVOCATION_ID={inv} -o cat")


    def mono(prop):
        # One property per call: `systemctl show` with several -p flags gives no
        # documented output order, and guessing it would make this silently wrong.
        return int(
            machine.succeed(
                f"systemctl show connectivity-fallback-check.service -p {prop} --value"
            ).strip()
        ) / 1e6


    def setup_was_attempted():
        # Setup mode was genuinely triggered: the check handed off rather than silently
        # doing nothing. It cannot succeed on a node with no radio -- raising the AP is
        # where it stops (the trace shows it got that far) -- which makes this the test of
        # what a failed session leaves behind: the safety-net reboot, armed anyway. The
        # check runs once per boot, so without it a host whose AP would not come up would
        # sit with no AP and no way back.
        machine.wait_until_succeeds(
            "systemctl is-failed connectivity-fallback-setup.service", timeout=120
        )
        machine.succeed(
            "journalctl -u connectivity-fallback-setup.service -o cat "
            "| grep -q 'nmcli --wait 60 connection up'"
        )
        machine.succeed("systemctl is-active connectivity-fallback-reboot.timer")
        machine.succeed("systemctl stop connectivity-fallback-reboot.timer")
        machine.succeed("systemctl reset-failed connectivity-fallback-setup.service || true")


    def stayed_put(journal):
        assert "NOT entering setup mode" in journal, journal
        assert "entering setup mode" not in journal.replace("NOT entering setup mode", ""), journal
        machine.fail("systemctl is-active connectivity-fallback-setup.service")


    with subtest("sustained non-association enters setup mode"):
        # wld0, not wlan0: the Pi's radio under NetworkManager, as udev names it.
        run_check({"wld0": ["down"] * ${toString samples}})
        # NB: not `log` -- that name is the test driver's own logger object.
        journal = check_journal()

        assert "entering setup mode" in journal, journal
        # "nothing to do" rather than "associated": the per-sample lines say "not
        # associated", so a substring check on that word matches its own negation.
        assert "nothing to do" not in journal, journal
        # Every sample was actually taken; without this the test would pass on a check
        # that gave up after the first reading, which is the behaviour subtest 2 forbids.
        for i in range(1, ${toString samples} + 1):
            assert f"not associated on wld0 (sample {i}/${toString samples})" in journal, journal

        # The window was really waited out rather than short-circuited -- otherwise
        # association.intervalSeconds would be untested and a flap could still win.
        elapsed = mono("ExecMainExitTimestampMonotonic") - mono("ExecMainStartTimestampMonotonic")
        machine.log(f"check took {elapsed:.1f}s over ${toString samples} samples")
        window = (${toString samples} - 1) * ${toString intervalSeconds}
        assert elapsed >= window, f"check took only {elapsed}s; the samples were not spaced"

        setup_was_attempted()

    with subtest("one association anywhere in the window outvotes the rest"):
        # The flap: two bad readings and one good one. If any single "not associated"
        # were enough, this host would tear down a working link -- locally caused, but
        # the same bootloop as 2026-07-27.
        run_check({"wld0": ["down", "down", "up"]})
        journal = check_journal()

        assert "wld0 associated (Connected to 02:00:00:00:01:00" in journal, journal
        assert "nothing to do" in journal, journal
        assert "entering setup mode" not in journal, journal
        machine.fail("systemctl is-active connectivity-fallback-setup.service")

    with subtest("an association on any radio counts"):
        # A second radio that never associates -- listed first -- must not outvote the one
        # that is connected.
        run_check({
            "wlan1": ["down"] * ${toString samples},
            "wld0": ["up"] * ${toString samples},
        })
        journal = check_journal()

        assert "wld0 associated (Connected to 02:00:00:00:01:00" in journal, journal
        assert "entering setup mode" not in journal, journal
        machine.fail("systemctl is-active connectivity-fallback-setup.service")

    with subtest("a radio that does not answer leaves setup mode to one that does"):
        run_check({
            "wld0": ["gone"] * ${toString samples},
            "wlan1": ["down"] * ${toString samples},
        })
        journal = check_journal()

        assert "cannot query wld0" in journal, journal
        assert "not associated on wld0 wlan1 (sample ${toString samples}/${toString samples})" in journal, journal
        assert "entering setup mode" in journal.replace("NOT entering setup mode", ""), journal
        setup_was_attempted()

    with subtest("no radio that answers does not enter setup mode"):
        # Every listed interface failing means no device -- so no AP either. Entering setup
        # mode could only cost a reboot every bootGrace+setupTimeout while fixing nothing.
        run_check({"wld0": ["gone"] * ${toString samples}})
        journal = check_journal()

        assert "No such device" in journal, journal
        assert "no wifi interface answers" in journal, journal
        stayed_put(journal)

    with subtest("no wifi interface at all does not enter setup mode"):
        run_check({})
        journal = check_journal()

        assert "no wifi interface; NOT entering setup mode" in journal, journal
        stayed_put(journal)
  '';
}
