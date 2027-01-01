# The boot partition check on the real rpi config, against a card the driver damages from outside,
# the way a failing card changes under a running system. Which damage is recognised as what is
# tests/boot-partition-damage.nix's; here it is what a running host adds to it:
#
#   * the reads come from the card and not from the page cache,
#   * the healthcheck and the system.boot_partition_check measurement say what the check says --
#     the measurement read back through the real collector and receiver, from a unit that is
#     sandboxed away from the disks its check has to read,
#   * the kernel still finds the partitions when the primary GPT is gone (the `gpt` parameter).
#
# What the auto-upgrade does with the answer is tests/auto-upgrade-reboot.nix's, and the real
# files on the card under the Pi's kernel are tests/rpi-btrfs-boot.nix's.
{ nixpkgs, pkgs, machineModule, stateVersion, card, globalTimeout ? 900 }:

nixpkgs.lib.nixos.runTest {
  name = "boot-partition-check";
  hostPkgs = pkgs;
  inherit globalTimeout;

  # The collector forwards nothing until the clock is disciplined, as in
  # tests/boot-trial-metrics.nix.
  nodes.ntp = { ... }: {
    networking.hostName = "ntp-server";
    networking.firewall.allowedUDPPorts = [ 123 ];
    virtualisation.memorySize = 512;
    services.chrony = {
      enable = true;
      servers = [ ];
      extraConfig = ''
        local stratum 10
        allow all
      '';
    };
    system.stateVersion = stateVersion;
  };

  nodes.machine = { lib, ... }: {
    imports = [ machineModule ];

    networking.hostName = "boot-partition-test";
    system.stateVersion = stateVersion;
    common.autoUpgrade.enable = lib.mkForce false;
    common.irohSsh.enable = lib.mkForce false;
    # The healthcheck runs here for its lines about this check; there is nowhere to send them.
    common.monitoring.report.enable = lib.mkForce false;

    services.timesyncd = {
      enable = lib.mkForce true;
      servers = [ "ntp-server" ];
      fallbackServers = [ ];
    };

    # The card, as the boot loader module expects it; everything about the check follows.
    common.rpiBootloader = {
      enable = true;
      envDevice = "/dev/disk/by-id/virtio-card";
    };
    common.bootPartitionCheck.files = lib.mkForce card.files;
    virtualisation.qemu.options = [
      "-drive file=$SHARED_DIR/card.img,format=raw,if=none,id=card"
      "-device virtio-blk-pci,drive=card,serial=card"
    ];
  };

  testScript = (import ../lib/test-mp-auth.nix) + ''
    import json
    import subprocess
    from contextlib import contextmanager

    SOCKET = "/run/monitoring-platform/monitoring-platform.sock"
    UNIT = "system-metrics-boot-partition.service"
    DISK = "/dev/disk/by-id/virtio-card"
    PARTITION = f"{DISK}-part1"
    PARTITION_AT = 32 * 1024 * 1024
    VALID = f"the boot partition is valid: {PARTITION}"
    NO_SIGNATURE = "MBR: the signature is missing"

    card = machine.shared_dir / "card.img"
    subprocess.run(["cp", "--sparse=always", "--no-preserve=mode", "${card.image}", str(card)], check=True)
    # Where config.txt's first byte is on the card.
    CONFIG_TXT_AT = card.read_bytes().index(b"stand-in for config.txt\n")
    SIGNATURE_AT = 0x1FE


    @contextmanager
    def on_the_card(offset, data):
        """`data` on the card itself, which the guest is not told about; undone afterwards."""
        with open(card, "r+b") as f:
            f.seek(offset)
            original = f.read(len(data))
            f.seek(offset)
            f.write(data)
        try:
            yield
        finally:
            with open(card, "r+b") as f:
                f.seek(offset)
                f.write(original)


    def check():
        """The check, as an operator runs it: whether it passed, and its lines."""
        status, out = machine.execute("boot-partition-check 2>&1")
        assert status in (0, 1), (status, out)
        return status == 0, out.splitlines()


    def wrong_config_txt(line):
        return line.startswith("files: config.txt is sha256-")


    start_all()
    machine.wait_for_unit("multi-user.target")
    ntp.wait_for_unit("multi-user.target")
    machine.wait_for_unit("mp-collector.service")
    machine.wait_for_unit("monitoring-platform.service")

    with subtest("the measurement is scheduled, and a run that fails would be noticed"):
        machine.succeed("systemctl is-active system-metrics-boot-partition.timer")
        watched = machine.succeed("system-metrics --dry-run --only system.unit")
        assert UNIT in watched, watched
        # The driver owns every run from here.
        machine.succeed("systemctl stop system-metrics-boot-partition.timer")

    with subtest("the card as the image builder made it is valid"):
        assert check() == (True, [VALID]), check()

    with subtest("damage is seen on the card, whatever the page cache still holds"):
        # The devices stay open, as the disk under the root filesystem always is: the kernel
        # drops their cached pages when the last user closes them.
        machine.succeed(
            "systemd-run --unit=card-user /run/current-system/sw/bin/bash -c "
            f"'exec 3<{DISK} 4<{PARTITION}; echo open; exec /run/current-system/sw/bin/sleep infinity'"
        )
        machine.wait_until_succeeds("journalctl -u card-user -o cat | grep -qx open", timeout=60)

        def cached(device, offset):
            return machine.succeed(
                f"dd if={device} iflag=skip_bytes skip={offset} bs=1 count=1 status=none | od -An -tx1"
            ).strip()

        for device, offset, at, found in (
            (DISK, SIGNATURE_AT, SIGNATURE_AT, lambda line: line == NO_SIGNATURE),
            (PARTITION, CONFIG_TXT_AT - PARTITION_AT, CONFIG_TXT_AT, wrong_config_txt),
        ):
            before = cached(device, offset)
            assert before != "00", (device, before)
            with on_the_card(at, b"\0"):
                # Without this the subtest would pass on a check that reads through the cache.
                assert cached(device, offset) == before, f"{device} is not served from the cache"
                valid, lines = check()
                assert not valid and len(lines) == 1 and found(lines[0]), lines
            # And the other way around: the repair is seen too.
            assert check() == (True, [VALID]), check()


    def healthcheck():
        """What a run of the daily healthcheck says about the boot partition."""
        machine.succeed("systemctl reset-failed common-monitoring.service")
        # Its verdict is not this test's: other checks need credentials the node does not have.
        machine.execute("systemctl start common-monitoring.service")
        invocation = machine.succeed("systemctl show -p InvocationID --value common-monitoring.service").strip()
        log = f"journalctl _SYSTEMD_INVOCATION_ID={invocation} -o cat"
        machine.wait_until_succeeds(f"{log} | grep -q '^status='", timeout=30)
        return [line for line in machine.succeed(log).splitlines() if "] boot-partition: " in line]


    with subtest("the healthcheck passes on a valid one and fails with every problem of a damaged one"):
        assert healthcheck() == [f"[OK] boot-partition: {VALID}"], healthcheck()
        with on_the_card(SIGNATURE_AT, b"\0"), on_the_card(CONFIG_TXT_AT, b"\0"):
            lines = healthcheck()
            prefix = "[FAIL] boot-partition: "
            assert len(lines) == 2 and lines[0] == prefix + NO_SIGNATURE, lines
            assert lines[1].startswith(prefix) and wrong_config_txt(lines[1].removeprefix(prefix)), lines
            # The run as a whole, which is what the alert is sent on.
            assert machine.succeed(
                "systemctl show -p Result --value common-monitoring.service").strip() != "success"

    authenticate(machine)
    machine.wait_until_succeeds("test -e /run/systemd/timesync/synchronized", timeout=180)
    machine.wait_until_succeeds(
        "curl -sS --fail-with-body --unix-socket /run/mp-collector/mp-collector.sock"
        " http://localhost/healthz | grep -q clock", timeout=180
    )


    def records():
        raw = machine.succeed(
            f"curl -sS --fail-with-body {auth_header()}--unix-socket {SOCKET} "
            "'http://localhost/v1/measurements?type=system.boot_partition_check&limit=100'"
        )
        return json.loads(raw)["measurements"]


    def produce():
        """One run of the deployed unit: the record it put in the receiver, and its journal."""
        before = {m["id"] for m in records()}
        machine.succeed(f"systemctl reset-failed {UNIT}", f"systemctl start {UNIT}")
        for prop, want in (("Result", "success"), ("ConditionResult", "yes")):
            got = machine.succeed(f"systemctl show -p {prop} --value {UNIT}").strip()
            assert got == want, f"{prop} is {got}"
        new = []

        def arrived(_):
            new[:] = [m for m in records() if m["id"] not in before]
            return bool(new)

        retry(arrived)
        assert len(new) == 1, new
        invocation = machine.succeed(f"systemctl show -p InvocationID --value {UNIT}").strip()
        return new[0], machine.succeed(f"journalctl _SYSTEMD_INVOCATION_ID={invocation} -o cat").splitlines()


    with subtest("the measurement: valid, with the record's identity"):
        record, _ = produce()
        assert record["body"] == {"boot_partition_valid": True}, record
        attributes = record["attributes"]
        assert attributes["resource.attributes.host.name"] == "boot-partition-test", attributes
        assert attributes["resource.attributes.boot_id"] == machine.succeed(
            "cat /proc/sys/kernel/random/boot_id").strip(), attributes

    with subtest("the measurement: invalid, with the reason in the journal"):
        with on_the_card(SIGNATURE_AT, b"\0"):
            record, journal = produce()
        assert record["body"] == {"boot_partition_valid": False}, record
        assert NO_SIGNATURE in journal, journal

    with subtest("the measurement: valid again once repaired, and no result left lying around"):
        record, _ = produce()
        assert record["body"] == {"boot_partition_valid": True}, record
        machine.fail("test -e /run/system-metrics-boot-partition")

    with subtest("without the MBR and the primary GPT the kernel uses the backup"):
        machine.succeed("systemctl stop card-user.service")
        with on_the_card(0, bytes(34 * 512)):
            # What the kernel does with the disk at boot.
            machine.succeed(f"blockdev --flushbufs {DISK}", f"blockdev --rereadpt {DISK}", "udevadm settle")
            assert machine.succeed(f"dd if={DISK} bs=512 count=34 status=none | tr -d '\\0' | wc -c").strip() == "0"
            for number, name in ((1, "the FAT partition"), (2, "the main partition")):
                size = machine.succeed(f"blockdev --getsize64 {DISK}-part{number}").strip()
                assert int(size) > 0, f"{name} is {size} bytes"
            valid, lines = check()
            assert not valid, lines
            # It is the table that is broken; what is on the partition is still found and intact.
            assert all(line.startswith(("MBR: ", "GPT: ")) for line in lines), lines
  '';
}
