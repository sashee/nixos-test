{ nixpkgs, pkgs, machineModule, stateVersion, globalTimeout ? 900 }:

# End-to-end check of the inverter producer against emulated USB serial hardware.
#
# The node gets three QEMU `usb-serial` devices -- emulated FTDI FT232 adapters, bound by the
# guest's real ftdi_sio driver and named by the guest's real udev, so they arrive as genuine
# /dev/ttyUSB* with genuine /dev/serial/by-{id,path} symlinks. Each one's wire end is a unix
# socket the test driver holds, so the driver *is* the hardware: one socket answers the Voltronic
# command set, one chatters like the battery BMS, and one says nothing.
#
# Two of the three publish no USB serial number, which is what the fleet's actual inverter adapter
# does (a CH340, 1a86:7523, with an empty serial descriptor). udev then derives the same by-id
# name for both, and they collide onto one symlink -- so an implementation that enumerated that
# directory would find one candidate for two devices and could miss the inverter entirely. That is
# a real bug the first version of this producer had, and reproducing the descriptor shape is what
# turns it into a test.
#
# That is what makes the discovery half testable at all. Every other way of faking a serial port
# (a pty, a fixture directory) would skip the two things most likely to break in the field: that
# the port can be opened and configured for 2400 8N1 at all, and that the producer can tell an
# inverter from the other device on the same bus without a human pointing at it.
#
# What it deliberately does NOT reproduce: QEMU passes bytes through as fast as the socket
# allows, so nothing here runs at 2400 baud -- the simulated inverter only takes a token moment
# over each answer. Timing assumptions -- the ~460ms QPIGS frame, the
# response deadline -- are the aarch64 hardware's business, not this test's.
#
# The measurement path itself is the real deployed one, as in tests/system-metrics.nix: the
# producer posts to the on-host mp-collector, which forwards to the real receiver, and the
# assertions read the results back out of the receiver's query API.

let
  # Fast enough that a subtest is seconds rather than minutes, slow enough that the cycles are
  # distinguishable. The production values are the module's defaults; what is under test here is
  # behaviour per cycle, not the cadence.
  intervalSeconds = 5;

  # The identity re-read, which at the production hour no test could reach. Several poll cycles
  # rather than one, so that not every cycle starts with a refresh.
  staticRefreshSeconds = 15;

  invSocket = "/tmp/inverter-monitoring-test-inverter.sock";
  bmsSocket = "/tmp/inverter-monitoring-test-bms.sock";
  idleSocket = "/tmp/inverter-monitoring-test-idle.sock";

  # `server=off` (the default): QEMU connects out, so the driver binds every socket before the
  # machine starts and there is no window where the guest probes a port with nothing behind it.
  # The alternative -- QEMU listening -- would have the producer fail discovery on the first
  # start and sit out a RestartSec before anyone could answer it.
  #
  # `serial` is null for the adapters that stand in for the fleet's CH340. A USB serial chip that
  # publishes no iSerialNumber makes udev derive the by-id name from vendor and product alone, so
  # every adapter of that model gets the SAME by-id name.
  #
  # It has to be an explicitly EMPTY `serial=`, not an omitted one: with the property unset QEMU
  # synthesises a serial from the bus topology (`1-0000:00:0a.0-3`), which is unique per port and
  # would quietly defeat the whole point of these two devices.
  #
  # The `id=` on the device -- as opposed to the one on the chardev -- exists so the monitor can
  # `device_del` it, which is how the last subtest unplugs an adapter. That is a definite USB
  # detach: the guest logs `usb N-1: USB disconnect` and ftdi_sio hangs up the tty, which is the
  # state that subtest is about and which muting the simulator does not reach.
  usbSerial = id: path: serial: [
    "-chardev socket,id=${id},path=${path}"
    "-device usb-serial,id=${id}-dev,bus=xhci.0,chardev=${id},serial=${nixpkgs.lib.optionalString (serial != null) serial}"
  ];
in

nixpkgs.lib.nixos.runTest {
  name = "inverter-monitoring";
  hostPkgs = pkgs;
  inherit globalTimeout;

  nodes.machine = { lib, ... }: {
    imports = [ machineModule ];

    networking.hostName = "inverter-test";
    # None of these can work in a VM, and none of them is what this test is about: auto-upgrade
    # needs /etc/nixos, monitoring and iroh-ssh need credentials.
    common.autoUpgrade.enable = lib.mkForce false;
    common.monitoring.enable = lib.mkForce false;
    common.irohSsh.enable = lib.mkForce false;

    # The sibling producer, off -- and this one is not about credentials. hosts/rpi5 enables it, so
    # without this it runs here too and competes for the same three adapters. That breaks the
    # premise of the `probed first` subtest below: it forces a probe order with the remembered-device
    # file, which only decides anything if this producer is the one deciding. With bms-monitoring
    # also sweeping, it holds each candidate's flock for its own listen window, and the inverter
    # skips the very port the subtest seeded -- so the run never reaches the `unsolicited` log line
    # it waits for.
    #
    # The contention between the two producers is not lost by switching it off here: it is the
    # subject of tests/bms-monitoring.nix, which runs both together and asserts each holds its own
    # port. This test stays about the inverter.
    common.bmsMonitoring.enable = lib.mkForce false;

    common.inverterMonitoring = {
      intervalSeconds = lib.mkForce intervalSeconds;
      # Paid once per candidate port, and there are three. The production 10s would put half a
      # minute of pure waiting in front of every subtest.
      bmsListenSeconds = lib.mkForce 2;
      # Nothing here runs at 2400 baud, so a frame arrives at once or not at all.
      responseTimeoutSeconds = lib.mkForce 2;
      staticRefreshSeconds = lib.mkForce staticRefreshSeconds;
      # restartSec is deliberately NOT overridden: 15 minutes is a spec value, so the unit here
      # carries the one the hosts deploy and the subtest below asserts it. The single subtest
      # that waits out an automatic restart shortens it with a runtime drop-in instead.
    };

    # This node has no time source, so its clock is never set and the collector holds every
    # batch for its full buffer window before shipping it marked `mp.clock.uncertain`. At the
    # default 300s that is five minutes per assertion, and the test times out long before it
    # finishes.
    #
    # Shortened rather than fixed by giving the node an NTP server: the clock path is not what
    # this test is about -- upstream's own suite covers the collector's buffering and step
    # detection, and tests/system-metrics.nix covers the deployed no-gate consequence. Here it
    # is purely latency between the producer posting and the receiver being readable.
    services.mp-collector.bufferTimeoutSecs = lib.mkForce 2;

    # ftdi_sio is what binds QEMU's emulated FT232. udev would autoload it on the modalias, but
    # naming it here means a kernel that dropped it fails as a missing module rather than as a
    # mysteriously empty /dev/serial/by-id.
    boot.kernelModules = [ "ftdi_sio" ];

    virtualisation.qemu.options = [
      # x86 QEMU has no USB controller unless asked; without this the devices below have no bus
      # to attach to and QEMU refuses to start.
      "-device qemu-xhci,id=xhci"
    ]
    # Three adapters, matching what the Pi actually has plus the case that broke the first
    # implementation:
    #   inv  -- the inverter, no serial number (the CH340, 1a86:7523)
    #   bms  -- the battery BMS, with a serial number (the FT232R, 0403:6001)
    #   idle -- a third serial-less adapter that says nothing at all. It collides with `inv` on
    #           by-id, so a producer that enumerated that directory would see ONE candidate for
    #           the two of them and could miss the inverter entirely.
    ++ usbSerial "inv" invSocket null
    ++ usbSerial "bms" bmsSocket "BMS0001"
    ++ usbSerial "idle" idleSocket null;

    system.stateVersion = stateVersion;
  };

  # Concatenated rather than interpolated: `''` strips each literal's own indentation, so a
  # `${...}` inside this one would dedent the helper's function bodies out of their own `def`s.
  testScript = (import ../lib/test-mp-auth.nix) + ''
    import json
    import os
    import re
    import socket
    import threading
    import time

    SOCKET = "/run/monitoring-platform/monitoring-platform.sock"
    INV_SOCKET = "${invSocket}"
    BMS_SOCKET = "${bmsSocket}"
    IDLE_SOCKET = "${idleSocket}"
    INTERVAL = ${toString intervalSeconds}

    # ------------------------------------------------------------------------------------
    # The inverter, in Python.
    #
    # The framing is re-implemented here rather than shared with the Rust: two independent
    # readings of spec/features/inverter-monitoring/protocol.md is the point. If the producer's
    # CRC and this one agreed because they were the same code, this test would prove nothing
    # about either.

    def crc16(data):
        crc = 0
        for byte in data:
            crc ^= byte << 8
            for _ in range(8):
                crc = ((crc << 1) ^ 0x1021) & 0xFFFF if crc & 0x8000 else (crc << 1) & 0xFFFF
        return crc


    def escape(byte):
        # '(' , LF and CR would collide with the framing, so the protocol bumps them.
        return byte + 1 if byte in (0x28, 0x0A, 0x0D) else byte


    def frame(payload):
        body = b"(" + payload
        crc = crc16(body)
        return body + bytes([escape(crc >> 8), escape(crc & 0xFF)]) + b"\r"


    def qpigs(battery="54.20", load="012", pv1="01819"):
        text = (
            "000.0 00.0 226.7 50.0 0997 0825 %s 429 %s 041 080 0062 "
            "09.2 196.4 00.00 00000 00010110 00 00 %s 010" % (load, battery, pv1)
        )
        assert len(text) == 106, f"the fixture must stay 106 bytes, got {len(text)}"
        return text.encode()


    def qpigs2(pv2="01156"):
        return f"05.4 212.5 {pv2} ".encode()


    CLEAR = b"0" * 36

    # What the deployed unit answered on 2026-12-31.
    Q1 = (
        b"00001 03424 01 00 00 021 030 025 019 02 00 000 0030 0066 0000 00.00 11 0 060 "
        b"030 080 030 58.40 000 120 0 0000"
    )
    QPGS0 = (
        b"0 92932210103714 B 00 000.0 00.00 229.8 50.00 0574 0121 007 52.4 000 062 "
        b"090.0 000 00574 00121 001 10100110 0 2 080 120 030 00 000 091.2 00"
    )
    # And what it answers near the end of a boot, when most other commands are back to normal.
    QPGS0_BOOTING = (
        b"0 00000000000000 P 00 000.0 00.00 000.0 00.00 0000 0000 000 00.0 000 000 "
        b"000.0 000 00000 00000 000 00000000 0 0 000 000 000 00 000 000.0 00"
    )
    # How long the unit takes over an answer. Nowhere near what 2400 baud costs, which is up to
    # two thirds of a second and would leave the probes no time between two cycles here. But not
    # nothing either: the probes do not pause, so against instant answers they would fit so many
    # into one log entry that the journal splits it.
    ANSWER_SECONDS = 0.02

    # Everything the simulator will say, and the switches the subtests flip. One dict behind one
    # lock rather than a class: the test needs to change it from the driver thread and read it
    # back, and nothing else about it is interesting.
    state = {
        "qpigs": qpigs(),
        "qpigs2": qpigs2(),
        "qpiws": CLEAR,
        "mode": b"B",
        # The identity is a switch too, because "read once at connect" and "re-read on the
        # refresh" are indistinguishable while the answers never change.
        "serial": b"92932210103714",
        "model_code": b"044",
        "nak_qpigs2": False,
        "nak_qmn": False,
        "corrupt_next_qpigs": False,
        "booting": False,
        "mute": False,
    }
    # Not in `state`: the driver type-checks this script, and a set sharing a dict with bytes
    # and bools loses its type.
    seen = set()
    lock = threading.Lock()


    def respond(command):
        with lock:
            # The unplugged-cable case: the port is still open, the device says nothing.
            if state["mute"]:
                return None
            if command == b"QID":
                return frame(state["serial"])
            if command == b"QVFW":
                return frame(b"VERFW:00072.04")
            if command == b"QVFW3":
                return frame(b"VERFW:00012.21")
            if command == b"QMN":
                return frame(b"NAK") if state["nak_qmn"] else frame(b"MKS2-8000")
            if command == b"QGMN":
                return frame(state["model_code"])
            if command == b"QMOD":
                return frame(state["mode"])
            if command == b"QPIGS":
                built = frame(state["qpigs"])
                if state["corrupt_next_qpigs"]:
                    state["corrupt_next_qpigs"] = False
                    # Flip a payload byte and leave the CRC alone: a frame that arrives whole
                    # and fails its checksum, which is what line noise looks like.
                    built = bytearray(built)
                    built[10] ^= 0xFF
                    built = bytes(built)
                return built
            if command == b"QPIGS2":
                return frame(b"NAK") if state["nak_qpigs2"] else frame(state["qpigs2"])
            if command == b"QPIWS":
                return frame(state["qpiws"])
            if command == b"Q1":
                return frame(Q1)
            if command == b"QPGS0":
                return frame(QPGS0_BOOTING if state["booting"] else QPGS0)
        return None


    def serve_inverter(conn):
        buffered = b""
        while True:
            chunk = conn.recv(256)
            if not chunk:
                return
            buffered += chunk
            while b"\r" in buffered:
                request, buffered = buffered.split(b"\r", 1)
                # <ASCII command><CRC hi><CRC lo>; the producer's CRC is verified by its own
                # unit tests, so this only needs the name.
                command = request[:-2]
                with lock:
                    seen.add(command.decode(errors="replace"))
                reply = respond(command)
                if reply:
                    time.sleep(ANSWER_SECONDS)
                    conn.sendall(reply)


    def serve_bms(conn):
        # Speaks without being asked, which is the entire definition of "not the inverter".
        conn.setblocking(False)
        while True:
            try:
                conn.sendall(b"\x55\xaa\x01\x02\x03\x04")
            except BlockingIOError:
                pass
            except OSError:
                return
            try:
                conn.recv(256)
            except (BlockingIOError, OSError):
                pass
            time.sleep(0.2)


    def listener(path):
        if os.path.exists(path):
            os.unlink(path)
        server = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        server.bind(path)
        server.listen(1)
        return server


    def accept_into(server, handler):
        def run():
            conn, _ = server.accept()
            try:
                handler(conn)
            except OSError:
                pass
        thread = threading.Thread(target=run, daemon=True)
        thread.start()
        return thread


    def serve_idle(conn):
        # Neither chatters nor answers: a port that has to be probed and rejected on the QID
        # timeout rather than on unsolicited traffic.
        conn.setblocking(False)
        while True:
            try:
                conn.recv(256)
            except BlockingIOError:
                pass
            except OSError:
                return
            time.sleep(0.2)


    # Bound before the machine starts: QEMU connects out to all three of these as it boots.
    inverter_server = listener(INV_SOCKET)
    bms_server = listener(BMS_SOCKET)
    idle_server = listener(IDLE_SOCKET)
    accept_into(inverter_server, serve_inverter)
    accept_into(bms_server, serve_bms)
    accept_into(idle_server, serve_idle)

    # ------------------------------------------------------------------------------------

    def query(params):
        # --fail-with-body, so an unauthenticated read fails here naming its status instead of
        # surfacing as a KeyError on the missing "measurements" field: curl exits 0 on a 401.
        raw = machine.succeed(
            f"curl -sS --fail-with-body {auth_header()}--unix-socket {SOCKET} "
            f"'http://localhost/v1/measurements?{params}'"
        )
        return json.loads(raw)["measurements"]


    def of_type(kind, limit=1000):
        """Every stored record of one type, newest first, up to `limit`.

        Filtered by the reader rather than here, because every read comes back through the test
        driver's backdoor as one base64 blob down a virtio-console, and an unfiltered page is a
        thousand records of it. In the sibling suite one such decode arrived corrupt on the
        rpi5-x86 leg on 2026-08-21 and failed the build; both suites issue something over a
        hundred reads per run, so that is a lot of exposure for the sake of a field or two.

        1000 is also the API's own page cap, which is why the old `limit=2000` here never meant
        anything: the reader clamped it. A `type=` filter is what actually widens the reach, since
        it selects over the whole table rather than over a fixed-size window of the newest rows of
        every type -- a window this node slides by tens of records an interval.
        """
        return query(f"type={kind}&limit={limit}")


    def statuses():
        return of_type("inverter.status")


    def flags():
        return of_type("inverter.status.flag")


    def latest():
        # The read API orders event_time DESC, id DESC, so one row is the newest status record.
        # Asked for as one row: this is the hot path, inside nearly every predicate below.
        rows = of_type("inverter.status", limit=1)
        assert rows, "no inverter.status measurement in the store"
        return rows[0]


    def next_status():
        """Wait for one more status record to land.

        NOT a way to wait for the effect of something the test just did. The row that lands next
        may have been read off the wire before it: the producer posts at the end of a cycle and
        the collector forwards on its own flush schedule, so at any moment there is a record in
        flight that predates whatever the test has just changed. Waiting for an effect means
        retrying on the value it changes -- `changed`, `cleared`, `corrupted` and
        `answered_again` below are all that shape.

        Counting is sound only while the count can still grow: `of_type` stops at the API's
        1000-row cap, and a saturated count would never exceed `before`. inverter.status arrives
        once an interval, so the suite would have to run for well over an hour to reach it.
        """
        before = len(statuses())
        retry(lambda _: len(statuses()) > before)
        return latest()


    def restarts():
        return int(machine.succeed(
            "systemctl show -p NRestarts --value inverter-monitoring.service"
        ).strip())


    def journal_cursor():
        cursor = machine.succeed(
            "journalctl -u inverter-monitoring.service --no-pager -n0 --show-cursor "
            "| sed -n 's/^-- cursor: //p'"
        ).strip()
        assert cursor, "no journal cursor, so the assertions after it would read the whole boot"
        return cursor


    def journal_since(cursor):
        return machine.succeed(
            f"journalctl -u inverter-monitoring.service --no-pager --after-cursor '{cursor}'"
        )


    def asked_again(command, times=1):
        """Wait until the producer has sent `command` `times` more times, each in its own cycle.

        For switches whose effect is that nothing is published: there is no record to wait for, and
        by design no log line either.
        """
        for _ in range(times):
            with lock:
                seen.discard(command)
            retry(lambda _: command in seen)


    def assert_nothing_is_published(why):
        """Nothing new reaches the store over several cycles, and returns how many records it has.

        A record from a cycle that ended before the switch can still be on its way through the
        collector, so that one is given time to land first.
        """
        machine.sleep(INTERVAL + 3)
        settled = len(statuses())
        machine.sleep(3 * INTERVAL)
        assert len(statuses()) == settled, why
        return settled


    def wait_for_log(cursor, text):
        machine.wait_until_succeeds(
            "journalctl -u inverter-monitoring.service --no-pager "
            f"--after-cursor '{cursor}' | grep -qF '{text}'",
            timeout=120,
        )


    def probe_lines(cursor):
        """The weak-light probe entries after `cursor`: when each started, and its answers.

        One tuple per journal entry -- `-o cat` prints an entry as one line -- of the start in
        unix seconds and a list of (command, sent, answered, answer), times in milliseconds.
        """
        lines = machine.succeed(
            "journalctl -u inverter-monitoring.service --no-pager -o cat "
            f"--after-cursor '{cursor}' | sed -n 's/^.*weak-light probes started at //p'"
        ).splitlines()

        def parsed(answer):
            match = re.fullmatch(
                r"(\w+) sent \+(\d+)ms (?:received|no answer by) \+(\d+)ms (.*)", answer
            )
            assert match, f"unreadable probe: {answer!r}"
            command, sent, answered, rest = match.groups()
            return command, int(sent), int(answered), rest

        return [
            (float(started), [parsed(answer) for answer in answers.split("; ")])
            for started, answers in (line.split(": ", 1) for line in lines)
        ]


    def assert_no_partial_records():
        """No stored status record is missing a reading, or the unit's identity.

        An invalid cycle is not published at all, so a record with some of its readings null
        would be a cycle that went wrong getting through anyway -- the very thing the rules are
        for. Every subtest that provokes one checks this afterwards.
        """
        for row in statuses():
            body = row["body"]
            for key in [
                "mode", "battery_voltage_volts", "pv2_voltage_volts", "warnings_raw", "charge_stage"
            ]:
                assert body[key] is not None, f"published with {key} null: {body}"
            attributes = row["attributes"]
            for key in ["serial_number", "firmware", "firmware_panel", "model", "model_code"]:
                name = f"resource.attributes.inverter.{key}"
                assert name in attributes, f"published without {key}: {attributes}"


    def links_of(tty, kind):
        """The `/dev/serial/<kind>/` link names udev made for one tty.

        Asked of udev rather than reconstructed from `ls -l`: this is the same database the
        producer's directory scan is reading, so a disagreement here would be a real one rather
        than a shell-quoting artefact.
        """
        raw = machine.succeed(f"udevadm info -q symlink -n /dev/{tty}").split()
        prefix = f"serial/{kind}/"
        return sorted(link[len(prefix):] for link in raw if link.startswith(prefix))


    def by_path_of(tty):
        """The by-path name the producer keys `tty` by: the smallest of its links."""
        links = links_of(tty, "by-path")
        assert links, f"udev made no by-path link for {tty}"
        return links[0]


    def tty_behind(by_id_fragment):
        return machine.succeed(
            f"basename $(readlink -f /dev/serial/by-id/*{by_id_fragment}*)"
        ).strip()


    machine.start()
    machine.wait_for_unit("multi-user.target")

    # As early as possible, and earlier than the other two tests need it: this producer is a daemon
    # started at boot, not a oneshot the script drives, so it is already posting cycles by the time
    # anything here runs. authenticate() restarts the collector and a restart discards the outbox,
    # so every second between boot and this line is inverter records thrown away. Nothing below
    # asserts on the earliest ones -- every subtest drives a fresh cycle and waits for it -- but
    # doing this after `udevadm settle` would widen that window by the length of a coldplug
    # backlog, which on the emulated aarch64 node is tens of seconds.
    machine.wait_for_unit("mp-collector.service")
    machine.wait_for_unit("monitoring-platform.service")
    authenticate(machine)

    # The two serial-less adapters CONTEST one by-id link, and udev re-picks the winner on every
    # event touching either of them. multi-user is not the end of that: the coldplug trigger only
    # enqueues, and on an emulated aarch64 node its backlog is still being worked tens of seconds
    # after the target is up -- long enough that the producer, started at boot, reads the
    # directory mid-flight. Settling here is what makes "who owns the shared name" a fixed fact
    # for the rest of the file rather than one that moves between two reads of it.
    machine.succeed("udevadm settle --timeout=180")

    with subtest("two of the three adapters collide on one by-id name"):
        machine.wait_until_succeeds(
            "test -e /dev/ttyUSB0 && test -e /dev/ttyUSB1 && test -e /dev/ttyUSB2"
        )
        machine.wait_until_succeeds("test -d /dev/serial/by-path")

        # Three devices, three physical ports, three by-path names. This is the identity the
        # producer keys on, and it is unique by construction.
        by_path = {f"ttyUSB{n}": links_of(f"ttyUSB{n}", "by-path") for n in range(3)}
        distinct_ports = {by_path_of(f"ttyUSB{n}") for n in range(3)}
        assert len(distinct_ports) == 3, f"ports are not distinguishable: {by_path}"

        # But only TWO by-id names, because the two serial-less adapters generate the same one
        # and udev can only make that link once. A producer enumerating this directory would
        # find two candidates for three devices -- the bug this test exists for.
        #
        # The exact spelling differs from the Pi's: an EMPTY serial descriptor (what QEMU can
        # emulate) makes udev drop the separator, `usb-QEMU_QEMU_USB_SERIAL-if00-port0`, where
        # the CH340's ABSENT one leaves a trailing underscore, `usb-1a86_USB2.0-Ser_-...`. The
        # collision is identical; only the cosmetics differ, so nothing here matches on the
        # name's shape.
        by_id = machine.succeed("ls /dev/serial/by-id/").split()
        assert len(by_id) == 2, f"expected the collision to leave two by-id names, got {by_id}"
        assert any("BMS0001" in name for name in by_id), by_id
        shared_by_id = next(name for name in by_id if "BMS0001" not in name)

    with subtest("the producer finds the inverter despite the collision, and remembers it"):
        machine.wait_for_unit("inverter-monitoring.service")
        next_status()

        # Which socket it attached to is not a naming question: only the inverter's chardev
        # answers the command set, so having been asked for them at all is the proof.
        with lock:
            asked = set(seen)
        assert {"QID", "QPGS0", "QPIGS", "QPIWS"} <= asked, asked

        inverter_port = latest()["attributes"]["resource.attributes.inverter.device"]
        assert inverter_port in distinct_ports, (
            f"{inverter_port} is not one of the by-path names {by_path}"
        )

        # Remembered by the port, byte for byte the same string that is reported.
        remembered = machine.succeed("cat /var/lib/inverter-monitoring/last-device").strip()
        assert remembered == inverter_port, f"remembered {remembered!r}, reported {inverter_port!r}"
        # Not a ttyUSB number, which is handed out in enumeration order and would point at a
        # different device after a reboot.
        assert "ttyUSB" not in remembered, remembered

    with subtest("the unit is a daemon systemd restarts a quarter of an hour after any exit"):
        # Spec values, and the only place they are visible: the producer is a daemon started at
        # boot, and every exit -- clean or not -- costs `RestartSec` before the next attempt.
        # Read off the rendered unit rather than from the option, because the claim is that
        # systemd was told. That is as far as the unit text can be trusted, though -- see the
        # subtest below, where a key systemd printed in `systemctl cat` was one it had ignored.
        unit = machine.succeed("systemctl cat inverter-monitoring.service")
        assert "Restart=always" in unit, unit
        assert "RestartSec=900" in unit, unit
        # Asked of systemd, not of the unit text: NixOS wires `wantedBy` as a symlink in
        # multi-user.target.wants rather than as an [Install] section, so the text says nothing
        # about what starts this at boot.
        wanted = machine.succeed(
            "systemctl show -p WantedBy --value inverter-monitoring.service"
        )
        assert "multi-user.target" in wanted, wanted

    with subtest("systemd accepted every key in the unit file"):
        # This is here because the first real deploy logged
        # "Unknown key 'StartLimitIntervalSec' in section [Service], ignoring" -- it is a [Unit]
        # key, and systemd parses per-section and drops an unknown one with a log line and a
        # zero exit. Nothing in the suite noticed, because the unit still started.
        journal = machine.succeed("journalctl -u inverter-monitoring.service --no-pager -b")
        assert "Unknown key" not in journal, journal

        # And the setting is not merely accepted but in force. Without it the default (5 starts
        # in 10s) parks the unit in `failed` after a run of fast exits, which is exactly the
        # case this service is built to survive.
        limit = machine.succeed(
            "systemctl show -p StartLimitIntervalUSec --value inverter-monitoring.service"
        ).strip()
        assert limit == "0", f"the start rate limit is still in force: {limit}"

    with subtest("the by-id name is reported when there is one, and never a borrowed one"):
        # Two devices claim `shared_by_id` and only one owns the symlink, so whether the
        # inverter has a by-id name at all depends on which of them won. Both outcomes are
        # correct; reporting the OTHER device's name would not be.
        #
        # Both sides of the comparison are reads of a link that settled before the first subtest
        # ran, and the producer resolves the name afresh on every cycle rather than remembering
        # it from connect -- so there is no window here for the two to have seen different owners.
        owner = machine.succeed(
            f"basename $(readlink -f /dev/serial/by-id/{shared_by_id})"
        ).strip()
        name = latest()["attributes"].get("resource.attributes.inverter.device_name")
        if by_path_of(owner) == inverter_port:
            assert name == shared_by_id, f"reported {name!r}, expected {shared_by_id!r}"
        else:
            # The link went to the other claimant. An absent attribute is the honest answer --
            # better than borrowing a name that resolves elsewhere.
            assert name is None, f"reported {name!r} for a device that owns no by-id link"

    with subtest("a chattering device is skipped even when it is probed first"):
        # The probe order is shuffled, so the run above may never have touched the BMS at all.
        # The remembered-device file is the one lever that makes the order deterministic: it is
        # always tried first, so seeding it with the BMS forces the case this subtest is about.
        bms_port = by_path_of(tty_behind("BMS0001"))
        assert bms_port and bms_port != inverter_port, (bms_port, inverter_port)
        machine.succeed(
            f"printf '%s\\n' {bms_port} > /var/lib/inverter-monitoring/last-device"
            # Written by root into a 0700 DynamicUser directory; without this the service could
            # read the hint but not replace it, and would log a failure to remember instead.
            " && chmod 666 /var/lib/inverter-monitoring/last-device"
        )
        seen_lines = int(machine.succeed(
            "journalctl -u inverter-monitoring.service --no-pager | wc -l"
        ).strip())
        machine.succeed("systemctl restart inverter-monitoring.service")
        machine.wait_for_unit("inverter-monitoring.service")

        # Waited for by what the restarted process itself says and does. A status record landing
        # after the restart proves nothing about which process produced it -- a cycle read off the
        # wire beforehand can still be in the collector's buffer, and on a slow node it routinely
        # is, which had this reading the journal before the new process had probed anything.
        machine.wait_until_succeeds(
            "journalctl -u inverter-monitoring.service --no-pager "
            f"| tail -n +{seen_lines + 1} | grep -q unsolicited"
        )
        machine.wait_until_succeeds(
            f"grep -qxF {inverter_port} /var/lib/inverter-monitoring/last-device"
        )

        fresh = machine.succeed(
            "journalctl -u inverter-monitoring.service --no-pager "
            f"| tail -n +{seen_lines + 1}"
        )
        # Rejected for the right reason -- it spoke first -- and never written to.
        assert "unsolicited" in fresh, fresh
        assert bms_port in fresh, fresh
        assert inverter_port in fresh, fresh
        device = latest()["attributes"]["resource.attributes.inverter.device"]
        assert device == inverter_port, f"attached to the wrong device: {device}"
        # And the bad hint is replaced rather than kept.
        remembered = machine.succeed("cat /var/lib/inverter-monitoring/last-device").strip()
        assert remembered == inverter_port, remembered

    with subtest("the unit's identity is read once and carried as resource attributes"):
        attributes = latest()["attributes"]
        assert attributes["resource.attributes.inverter.serial_number"] == "92932210103714"
        assert attributes["resource.attributes.inverter.model"] == "MKS2-8000"
        assert attributes["resource.attributes.inverter.model_code"] == "044"
        assert attributes["resource.attributes.inverter.firmware"] == "VERFW:00072.04"
        assert attributes["resource.attributes.inverter.firmware_panel"] == "VERFW:00012.21"
        assert attributes["resource.attributes.service.name"] == "inverter-monitoring"
        with lock:
            asked = set(seen)
        assert {"QID", "QVFW", "QVFW3", "QMN", "QGMN"} <= asked, asked

    with subtest("one cycle is one record carrying every field, scaled"):
        body = latest()["body"]
        # Values, not wire text: 54.20 volts is a number and 0997 VA is 997.
        assert body["battery_voltage_volts"] == 54.2, body
        assert body["output_apparent_power_va"] == 997, body
        assert body["output_active_power_watts"] == 825, body
        assert body["grid_voltage_volts"] == 0.0, body
        assert body["output_voltage_volts"] == 226.7, body
        assert body["pv1_charging_power_watts"] == 1819, body
        assert body["mode"] == "battery", body
        assert body["mode_code"] == "B", body
        # QPIGS2 answered, so the second string is real rather than null.
        assert body["pv2_voltage_volts"] == 212.5, body
        assert body["pv2_charging_power_watts"] == 1156, body
        # Device status bits, decoded left to right: 00010110 is load on, charging from SCC.
        assert body["load_on"] is True, body
        assert body["charging"] is True, body
        assert body["charging_scc"] is True, body
        assert body["charging_ac"] is False, body
        assert body["switch_on"] is True, body
        assert body["float_charge"] is False, body
        # And Q1's: the temperatures, the fan and the charge stage. QPIGS' own temperature is only
        # the highest of these four, so it is not reported.
        assert "heat_sink_temperature_celsius" not in body, body
        assert body["scc_temperature_celsius"] == 21, body
        assert body["inverter_temperature_celsius"] == 30, body
        assert body["inverter_battery_temperature_celsius"] == 25, body
        assert body["transformer_temperature_celsius"] == 19, body
        assert body["fan_speed_percent"] == 30, body
        assert body["charge_stage_code"] == "11", body
        assert body["charge_stage"] == "bulk", body
        assert "link_invalid_measurements" in body, body
        # A healthy unit: no warning bits, and therefore no flag records at all.
        assert body["warnings_asserted_count"] == 0, body
        assert body["warnings_raw"] == "0" * 36, body
        assert body["inverter_fault"] is False, body
        assert flags() == [], "a healthy unit must not emit flag records"

    with subtest("a changing reading changes the record"):
        with lock:
            state["qpigs"] = qpigs(battery="49.80", load="077")

        # By value, not by "one more record". The cycle in flight when this line runs read QPIGS
        # under the OLD fixture, and it is that record which lands next -- CI caught exactly
        # that, a row carrying 54.2 from the cycle whose wire read fell in the same instant as
        # this assignment. Which record carries the new value is not the claim; that it lands is.
        def changed(_):
            return latest()["body"]["battery_voltage_volts"] == 49.8

        retry(changed)
        body = latest()["body"]
        assert body["battery_voltage_volts"] == 49.8, body
        assert body["output_load_percent"] == 77, body

    with subtest("an asserted warning bit becomes a named flag record"):
        bits = bytearray(b"0" * 36)
        bits[5] = ord("1")   # line_fail
        bits[17] = ord("1")  # eeprom_fault
        with lock:
            state["qpiws"] = bytes(bits)

        def asserted(_):
            return latest()["body"]["warnings_asserted_count"] == 2

        retry(asserted)

        body = latest()["body"]
        assert body["warnings_asserted_count"] == 2, body
        assert body["warnings_raw"][5] == "1", body

        named = {
            (m["attributes"]["record.attributes.bit"],
             m["attributes"]["record.attributes.flag"])
            for m in flags()
        }
        assert ("a5", "line_fail") in named, named
        assert ("a17", "eeprom_fault") in named, named

    with subtest("clearing the bits stops the flag records without hiding the recovery"):
        with lock:
            state["qpiws"] = CLEAR

        def cleared(_):
            return latest()["body"]["warnings_asserted_count"] == 0

        retry(cleared)
        # Counted only once the clear has actually landed: a cycle still carrying the old bits
        # would otherwise be attributed to the window below.
        settled = len(flags())
        # The historical flag rows stay -- nothing is deleted -- but no new ones are written.
        machine.sleep(2 * INTERVAL + 2)
        assert len(flags()) == settled, "flag records are still being emitted after recovery"

    # The central claim of the failure taxonomy, and the reason the spec's two statements about
    # failure could not both be taken literally: a corrupt frame costs its cycle -- counted, not
    # published -- and not fifteen minutes of darkness.
    with subtest("a corrupt frame invalidates its cycle without restarting the service"):
        before_restarts = restarts()
        baseline = latest()["body"]
        with lock:
            state["corrupt_next_qpigs"] = True

        # Counted on the next cycle that IS published; the invalid one never is.
        def corrupted(_):
            return latest()["body"]["link_discarded_frames"] > baseline["link_discarded_frames"]

        retry(corrupted)
        body = latest()["body"]
        for counter in ["link_discarded_frames", "link_invalid_measurements"]:
            assert body[counter] > baseline[counter], (counter, baseline, body)
        machine.succeed("systemctl is-active --quiet inverter-monitoring.service")
        assert restarts() == before_restarts, (
            f"the service restarted over a bad CRC ({before_restarts} -> {restarts()})"
        )
        assert_no_partial_records()

    # The deployed unit NAKs QPIGS2 around a restart, then answers it normally. A producer that
    # stopped asking after the NAK reported pv2 as null until something restarted it -- days, on
    # the Pi. Now a NAK costs its whole cycle, and still only that cycle.
    with subtest("a NAK invalidates its cycle without failing the run, and does not latch"):
        before_restarts = restarts()
        baseline = latest()["body"]
        with lock:
            state["nak_qpigs2"] = True
        asked_again("QPIGS2")
        with lock:
            state["nak_qpigs2"] = False

        # Published again, which takes an answer to QPIGS2 and so a re-send after the NAK.
        retry(lambda _: (
            latest()["body"]["link_unsupported_commands"] > baseline["link_unsupported_commands"]
        ))
        body = latest()["body"]
        assert body["link_invalid_measurements"] > baseline["link_invalid_measurements"], body
        assert body["pv2_voltage_volts"] == 212.5, body
        assert body["pv2_current_amps"] == 5.4, body
        assert body["pv2_charging_power_watts"] == 1156, body
        assert restarts() == before_restarts, "the service restarted over a NAK"
        assert_no_partial_records()

    # What the deployed unit does at dusk and dawn: it restarts itself over and over, and for about
    # a second near the end of each boot everything looks normal except that QPIWS has no warnings
    # in it. A cycle that falls there was published as a unit without warnings. Only the missing
    # serial number in QPGS0 gives it away, which is the one thing this unit gets wrong here.
    with subtest("a unit that is still booting is not published, however good the rest looks"):
        before_restarts = restarts()
        baseline = latest()["body"]
        cursor = journal_cursor()
        with lock:
            state["booting"] = True
        settled = assert_nothing_is_published("a cycle from a booting unit was published")
        with lock:
            state["booting"] = False

        retry(lambda _: len(statuses()) > settled)
        body = latest()["body"]
        # Three whole intervals went by with nothing published.
        assert body["link_invalid_measurements"] >= baseline["link_invalid_measurements"] + 3, body
        # The counter is all the trace it leaves: at dusk and dawn this happens every minute.
        log = journal_since(cursor)
        assert "inverter-monitoring: " not in log, log
        assert restarts() == before_restarts, "the service restarted over an invalid cycle"
        assert_no_partial_records()

    # Temporary, like the feature: see packages/inverter-monitoring/src/weak_light.rs. The odd
    # answers -- timeouts, bad frames, a port lost halfway -- are covered by its unit tests; what
    # needs the real unit is the journal, the cadence and the link counters.
    with subtest("weak light fills the time between cycles with probes, one log entry per gap"):
        sunny = machine.succeed("journalctl -u inverter-monitoring.service --no-pager")
        assert "weak-light" not in sunny, f"probed in full sun: {sunny}"

        before_restarts = restarts()
        baseline = latest()["body"]
        cursor = journal_cursor()
        with lock:
            # 49 W over the two strings, one under the threshold.
            state["qpigs"] = qpigs(pv1="00020")
            state["qpigs2"] = qpigs2(pv2="00029")
        wait_for_log(cursor, "weak-light probes started at")

        # A NAK to one of the probed commands. Of the cycles, only a refresh of the static data asks
        # for it too: that one fails, and is tried again and again until the NAKs stop. The probing
        # goes on all the while, because what it goes by is the last VALID cycle.
        nak_cursor = journal_cursor()
        with lock:
            state["nak_qmn"] = True
        retry(lambda _: sum(
            any(answer == "NAK" for _, _, _, answer in probes)
            for _, probes in probe_lines(nak_cursor)
        ) >= 3)
        machine.sleep(${toString staticRefreshSeconds})
        with lock:
            state["nak_qmn"] = False

        # The counters moved by the cycles' own NAKs, one each at most, and by none of the probes'.
        retry(lambda _: (
            latest()["body"]["link_unsupported_commands"] > baseline["link_unsupported_commands"]
        ))
        published = latest()["body"]
        assert published["pv1_charging_power_watts"] == 20, published
        assert published["pv2_charging_power_watts"] == 29, published
        lines = probe_lines(cursor)
        answers = [probe for _, probes in lines for probe in probes]
        probe_naks = sum(answer == "NAK" for _, _, _, answer in answers)
        naks, invalid = (
            published[counter] - baseline[counter]
            for counter in ["link_unsupported_commands", "link_invalid_measurements"]
        )
        assert naks <= invalid, f"{naks} NAKs over {invalid} invalid cycles"
        assert probe_naks > naks, f"{probe_naks} NAKed probes, {naks} counted"

        # Rounds of the same six commands, not always in the same order, with their answers.
        rounds = [
            tuple(command for command, _, _, _ in probes[at:at + 6])
            for _, probes in lines
            for at in range(0, len(probes) - 5, 6)
        ]
        assert rounds, f"no gap was long enough for a whole round: {lines}"
        for commands in rounds:
            assert set(commands) == {"QPGS0", "QID", "QVFW", "QVFW3", "QMN", "QGMN"}, commands
        assert len(set(rounds)) > 1, f"{len(rounds)} rounds, all of them {rounds[0]}"
        answered = {(command, answer) for command, _, _, answer in answers}
        assert ("QGMN", '"044"') in answered, answered
        assert ("QPGS0", f'"{QPGS0.decode()}"') in answered, answered

        # One command at a time, none in the last 3 seconds before a cycle, and one entry for the
        # whole gap. A gap is under two seconds here, so two in one would start that close.
        for _, probes in lines:
            times = [(sent, answered) for _, sent, answered, _ in probes]
            assert all(after[0] >= before[1] for before, after in zip(times, times[1:])), times
            assert times[-1][0] < (INTERVAL - 3) * 1000, times
        starts = [started for started, _ in lines]
        assert all(after - before > INTERVAL / 2 for before, after in zip(starts, starts[1:])), starts

        # And it ends with the first valid cycle that has the sun back in it.
        with lock:
            state["qpigs"] = qpigs()
            state["qpigs2"] = qpigs2()
        retry(lambda _: latest()["body"]["pv1_charging_power_watts"] == 1819)
        cursor = journal_cursor()
        machine.sleep(2 * INTERVAL + 2)
        assert probe_lines(cursor) == [], "still probing in full sun"
        assert restarts() == before_restarts, "the service restarted over the probing"
        assert_no_partial_records()

    # The identity is read at connect, but not ONLY at connect: protocol.md says these answers
    # cannot change while the unit is powered, so the case this covers is the one where the
    # premise is false -- a unit swapped behind the same adapter, which without the refresh keeps
    # being reported under the old serial number until something restarts the service.
    with subtest("the identity is re-read on the static refresh, not pinned at connect"):
        assert latest()["attributes"][
            "resource.attributes.inverter.serial_number"
        ] == "92932210103714", "this subtest needs the original serial to still be reported"

        with lock:
            state["serial"] = b"92932210109999"
            # Cleared so its reappearance is proof of a re-read rather than a memory of the
            # read at connect.
            seen.discard("QID")

        def reidentified(_):
            return latest()["attributes"].get(
                "resource.attributes.inverter.serial_number"
            ) == "92932210109999"

        # No restart and no reconnect anywhere in here: the refresh happens inside the running
        # session, at the start of an ordinary poll cycle.
        before_restarts = restarts()
        retry(reidentified)
        assert restarts() == before_restarts, "the identity changed by way of a restart"
        with lock:
            assert "QID" in seen, "the serial number changed without QID being re-sent"

        # The whole set is re-read, not just the command that happened to change, and the rest
        # of the identity survives it.
        attributes = latest()["attributes"]
        assert attributes["resource.attributes.inverter.model"] == "MKS2-8000", attributes
        assert attributes["resource.attributes.inverter.firmware"] == "VERFW:00072.04", attributes

    # On 2026-12-14 the deployed unit restarted during a refresh. Two commands got no answer, and
    # the next one a default from the booting unit: `043`, which reads like any model code. All of
    # it was kept, and was on every record for the next hour.
    with subtest("a refresh that goes wrong is discarded whole and tried again in the next cycle"):
        before_restarts = restarts()
        with lock:
            state["nak_qmn"] = True
            state["model_code"] = b"043"
        # Once may be the refresh that was due anyway. Twice more, a cycle apart each, is a retry:
        # the next one due is several cycles away.
        asked_again("QMN")
        started = time.monotonic()
        asked_again("QMN", times=2)
        waited = time.monotonic() - started
        # Two refreshes on schedule would be ${toString (2 * staticRefreshSeconds)}s.
        assert waited < ${toString staticRefreshSeconds} + INTERVAL, f"two retries took {waited:.0f}s"

        settled = assert_nothing_is_published("published on top of a failed refresh")
        with lock:
            state["nak_qmn"] = False
            state["model_code"] = b"044"
        retry(lambda _: len(statuses()) > settled)

        codes = {row["attributes"]["resource.attributes.inverter.model_code"] for row in statuses()}
        assert codes == {"044"}, codes
        assert restarts() == before_restarts, "the service restarted over a failed refresh"
        assert_no_partial_records()

    with subtest("the producer is watched by the other producer"):
        # A long-running unit, so `active` means something -- which is why this one can be in
        # system-metrics' watch list where system-metrics itself cannot.
        machine.succeed("systemctl reset-failed system-metrics.service")
        machine.succeed("systemctl start system-metrics.service")

        def watching():
            """The newest system.unit record about this producer, or None if there is not one yet.

            Both halves of the filter are the reader's: `type=`, and `attr.<key>`, whose key the
            API quotes as one literal JSON path segment -- so the dotted attribute name goes
            through verbatim rather than being read as three levels of nesting.
            """
            rows = query(
                "type=system.unit"
                "&attr.record.attributes.unit=inverter-monitoring.service"
                "&limit=1"
            )
            return rows[0] if rows else None

        retry(lambda _: watching() is not None)
        unit = watching()
        assert unit["body"]["active_state"] == "active", unit["body"]

    # The other half of the taxonomy. A unit that stops answering entirely -- the cable pulled,
    # the adapter wedged, or the deployed unit's controller going dark at dusk -- is the case that
    # SHOULD cost a restart: nothing this process can do will fix it. One silent read is enough;
    # the spec's "every failure exits the unit" has no threshold.
    with subtest("a unit that goes silent ends the run so systemd can start it over"):
        # The wait is shortened here and only here. A runtime drop-in rather than a config
        # override, so the unit every other subtest ran against -- and the one the assertion
        # near the top is about -- is the one the hosts deploy, at the spec's 15 minutes.
        machine.succeed(
            "mkdir -p /run/systemd/system/inverter-monitoring.service.d",
            "printf '[Service]\\nRestartSec=5\\n' > "
            "/run/systemd/system/inverter-monitoring.service.d/fast-restart.conf",
            # Applies to the next restart; it does not touch the running process.
            "systemctl daemon-reload",
        )
        assert "RestartSec=5" in machine.succeed(
            "systemctl cat inverter-monitoring.service"
        ), "the drop-in did not take, and the wait below is 15 minutes long"

        before_restarts = restarts()
        with lock:
            state["mute"] = True

        machine.wait_until_succeeds(
            "test \"$(systemctl show -p NRestarts --value inverter-monitoring.service)\" "
            f"-gt {before_restarts}",
            timeout=180,
        )
        journal = machine.succeed("journalctl -u inverter-monitoring.service --no-pager")
        assert "no valid answer" in journal, journal

        # And it comes back on its own once the unit does: the restart is a recovery path, not
        # a tombstone. Counted from here: the silence published nothing, and anything posted
        # before it landed long before the restart did.
        before = len(statuses())
        with lock:
            state["mute"] = False
        machine.wait_until_succeeds("systemctl is-active --quiet inverter-monitoring.service")
        retry(lambda _: len(statuses()) > before)
        assert_no_partial_records()

    # The third case, and the one the mute above is routinely mistaken for: the adapter itself goes
    # away mid-cycle. LAST, because the device does not come back.
    #
    # A hung-up tty answers a *read* with an instant zero-length result, byte-for-byte what an
    # unanswered command looks like, which is how the sibling producer came to treat a vanished
    # adapter as a quiet one and spin on it for 154 seconds when the fleet's Pi lost its xHCI
    # controller on 2026-08-21.
    #
    # This producer reaches the same end by a different road, and the difference is worth writing
    # down because it is why the fix here is less visible than the sibling's: it WRITES before every
    # read, and a write to a hung-up tty fails EIO outright. So in the poll loop the command is what
    # notices, and that path was already fatal and already prompt -- which is what the assertions
    # below check, since it is what actually happens.
    #
    # The read path still matters here, in the two places no write precedes it: `listen()` during
    # discovery, which probes for unprompted chatter and has no early exit at all, and a `read_frame`
    # whose write was accepted before the device went. Neither is reachable from this harness --
    # discovery only runs at boot and after a restart, by which time the adapter is simply absent
    # rather than vanishing mid-read -- so both are covered by unit tests against a real hangup on a
    # real fd instead. See packages/inverter-monitoring/src/port.rs.
    #
    # Asserted semantically rather than by the clock: a spin would show up as the response timeouts
    # it had to wait out, so their absence is what says the run ended on the disconnect.
    with subtest("an adapter that vanishes ends the run at once instead of reading as a mute unit"):
        machine.succeed("systemctl is-active --quiet inverter-monitoring.service")
        device = latest()["attributes"]["resource.attributes.inverter.device"]
        inv_tty = next(f"ttyUSB{n}" for n in range(3) if by_path_of(f"ttyUSB{n}") == device)
        before_restarts = restarts()

        # Everything it says from here on, and nothing it said before: the mute subtest above
        # produced the silence messages on purpose, so the negative assertions need a window.
        cursor = machine.succeed(
            "journalctl -u inverter-monitoring.service --no-pager -n0 --show-cursor "
            "| sed -n 's/^-- cursor: //p'"
        ).strip()
        assert cursor, "no journal cursor, so the assertions below would read the whole boot"

        # A genuine USB unplug: the guest takes it through its real ftdi_sio and its real udev.
        machine.send_monitor_command("device_del inv-dev")
        machine.wait_until_fails(f"test -e /dev/{inv_tty}", timeout=120)

        def gave_up(_):
            return restarts() > before_restarts

        retry(gave_up)
        after = machine.succeed(
            "journalctl -u inverter-monitoring.service --no-pager "
            f"--after-cursor '{cursor}'"
        )

        # It ended on the port rather than on the protocol: a lost adapter is not something a retry
        # can mend, and the module documents a 15-minute wait as the answer. Either half of the
        # exchange may be the one that notices -- the write does, here -- so this asserts the
        # property both share rather than pinning the message of whichever wins the race.
        #
        # Three spellings, because the write races udev for which errno it gets. ftdi_sio hands back
        # EIO while the port is hung up but still registered, and ENODEV once it has been
        # unregistered; on 2026-08-22 CI took the second road and failed a build here on a run that
        # was otherwise correct. `exchange` in packages/inverter-monitoring/src/main.rs maps either
        # to Failure::Fatal, so both are the prompt end this subtest is about, and pinning one of
        # them was asserting the timing of a udev callback rather than the producer's behaviour.
        assert (
            "Input/output error" in after
            or "No such device" in after
            or "the port hung up" in after
        ), after
        # And not by way of a read without a single valid answer, which is what it would have ended
        # on had the disconnect read as a mute unit.
        assert "no valid answer" not in after, after
  '';
}
