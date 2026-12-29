{ nixpkgs, pkgs, stateVersion, machineModule, globalTimeout ? 900 }:

# spec/features/partitions/main.md, "Periodic scrubbing", on the real host config
# (modules/btrfs-scrub.nix). The module acts on / only, and QEMU's default root is ext4, so
# the node's root is a fresh btrfs the driver makes -- which also lets the driver damage a block
# under it, the way a failing disk would.
#
# The driver runs the service itself, as the timer would, through every branch of the spec:
# no status file, a recent and an old one, a stop in the middle of a scrub, a power cut in the
# middle of one, and a scrub that finds damage. What is asserted is what btrfs did -- the kernel's
# "scrub: started" lines and btrfs-progs' status record -- not what the script printed, so a
# script that took the wrong branch and still exited 0 fails.
#
# The resume subtests need a scrub in flight to interrupt, so they slow the disk down in QEMU, the
# way the laptop's HDD is slow. Not the kernel's scrub_speed_max: btrfs-progs 7.3's `scrub start`
# and `resume` overwrite it with their own --limit, 0 without one, for as long as they run.
nixpkgs.lib.nixos.runTest {
  name = "btrfs-scrub";
  hostPkgs = pkgs;
  inherit globalTimeout;

  nodes.machine = { lib, ... }: {
    imports = [ machineModule ];

    networking.hostName = "btrfs-scrub";
    system.stateVersion = stateVersion;

    # The upgrade would fail in a VM (no /etc/nixos), and across the power cut below it would
    # run at boot next to the scrub; this test is about the scrub.
    common.autoUpgrade.enable = lib.mkForce false;
    # The healthcheck runs here for its lines about this disk; there is nowhere to send them.
    common.monitoring.report.enable = lib.mkForce false;

    virtualisation.diskImage = null;
    virtualisation.useDefaultFilesystems = false;
    virtualisation.fileSystems."/" = {
      device = "/dev/disk/by-id/virtio-btrfsroot";
      fsType = "btrfs";
      # The deployed roots' options that change what lands on disk.
      options = [ "noatime" "compress=zstd" ];
    };
    virtualisation.qemu.options = [
      "-drive file=$SHARED_DIR/root.img,format=raw,if=none,id=btrfsroot"
      "-device virtio-blk-pci,drive=btrfsroot,serial=btrfsroot"
    ];
  };

  testScript = { nodes, ... }: ''
    import mmap
    import os
    import subprocess

    # The whole image is the filesystem (no partition table), so a byte offset on the guest's
    # disk is the same offset in this file.
    root_img = machine.shared_dir / "root.img"
    subprocess.run(["${pkgs.coreutils}/bin/truncate", "-s", "2G", str(root_img)], check=True)
    subprocess.run(["${pkgs.btrfs-progs}/bin/mkfs.btrfs", "--quiet", "--label", "btrfs-scrub",
                    str(root_img)], check=True)

    def boot():
        machine.start()
        machine.wait_for_unit("multi-user.target")

    def unit(name, prop):
        # One property at a time with --value: plain `show -p` omits empty ones.
        return machine.succeed(f"systemctl show -p {prop} --value {name}").strip()

    def record():
        """The last scrub's record in btrfs-progs' status file, as ints."""
        lines = machine.succeed(f"cat {status_file}").strip().splitlines()
        assert lines[0] == "scrub status:1", lines
        return {k: int(v) for k, v in (f.split(":", 1) for f in lines[1].split("|")[1:])}

    def mtime():
        return int(machine.succeed(f"stat -c %Y {status_file}").strip())

    # The kernel's own log, read from its buffer: unlike the journal it holds a line as soon as
    # it is printed, so a count taken right after a run cannot miss that run's line.
    def kernel_log():
        return machine.succeed("dmesg")

    def scrubs_started():
        """How many scrubs the kernel started this boot: one per `start`, one per `resume`."""
        return kernel_log().count("scrub: started on devid 1")

    def start():
        # reset-failed: a stopped scrub leaves the unit failed, and back-to-back starts would
        # otherwise run into the start rate limit.
        machine.succeed("systemctl reset-failed btrfs-scrub.service")
        machine.succeed("systemctl start btrfs-scrub.service")

    def run():
        """One run, as the timer starts it, to its end."""
        machine.succeed("systemctl reset-failed btrfs-scrub.service")
        machine.succeed("systemctl start --wait btrfs-scrub.service")
        assert unit("btrfs-scrub.service", "Result") == "success"

    def logged(text):
        invocation = unit("btrfs-scrub.service", "InvocationID")
        machine.wait_until_succeeds(
            f"journalctl _SYSTEMD_INVOCATION_ID={invocation} -o cat | grep -qF '{text}'", timeout=30)

    def disk_reads_per_second(limit):
        """Caps the root disk's reads in QEMU (0: no cap). Gone at the next machine.start()."""
        machine.send_monitor_command(f"block_set_io_throttle btrfsroot 0 {limit} 0 0 0 0")
        # The monitor echoes what it is sent, so its reply cannot tell success; QEMU's view of
        # the drive can.
        info = machine.send_monitor_command("info block btrfsroot")
        if limit:
            assert f"bps_rd={limit} " in info, info
        else:
            assert "I/O throttling" not in info, info

    def wait_in_progress():
        """Until btrfs-progs has saved some progress of a running scrub (it does every 5 s)."""
        machine.wait_until_succeeds(
            f"grep -q '|finished:0$' {status_file} && ! grep -q '|last_physical:0|' {status_file}",
            timeout=120)

    def finished_days_ago(days):
        machine.succeed(f"touch -d '{days} days ago' {status_file}")

    def healthcheck(check):
        """What a run of the daily healthcheck says about one of its checks."""
        machine.succeed("systemctl reset-failed common-monitoring.service")
        # Its verdict is not this test's: other checks need credentials the node does not have.
        machine.execute("systemctl start common-monitoring.service")
        invocation = unit("common-monitoring.service", "InvocationID")
        log = f"journalctl _SYSTEMD_INVOCATION_ID={invocation} -o cat"
        machine.wait_until_succeeds(f"{log} | grep -q '^status='", timeout=30)
        return [line for line in machine.succeed(log).splitlines() if f"] {check}: " in line]

    # The Pi reports measurements, the laptop only the healthcheck.
    HAS_METRICS = ${if nodes.machine.common.systemMetrics.enable then "True" else "False"}

    def metrics(kind, attribute):
        """The body of the one record of this type the metrics producer would send now."""
        found = [
            line for line in machine.succeed(f"system-metrics --dry-run --only {kind.removesuffix('.btrfs')}").splitlines()
            if line.startswith(f"record {kind} |") and f" {attribute} " in line
        ]
        assert len(found) == 1, (kind, attribute, found)
        return dict(field.split("=", 1) for field in found[0].split("| body: ")[1].split())

    boot()
    uuid = machine.succeed("findmnt -no UUID /").strip()
    status_file = f"/var/lib/btrfs/scrub.status.{uuid}"
    # Something for the throttled scrubs to take a while over. Random, so compress=zstd stores
    # it as it is.
    machine.succeed("mkdir -p /var/lib/scrub-test")
    machine.succeed("dd if=/dev/urandom of=/var/lib/scrub-test/bulk bs=1M count=256 conv=fsync status=none")

    with subtest("the timer runs 30 minutes after boot and every 24 hours after that"):
        machine.succeed("systemctl is-active btrfs-scrub.timer")
        timer = machine.succeed("systemctl cat btrfs-scrub.timer")
        assert "OnBootSec=30min" in timer, timer
        assert "OnUnitActiveSec=24h" in timer, timer
        assert "OnCalendar" not in timer, timer
        # And systemd armed it, so a directive it ignored cannot pass the lines above.
        elapse = unit("btrfs-scrub.timer", "NextElapseUSecMonotonic")
        assert elapse not in ("", "0", "infinity"), f"no monotonic elapse is armed: {elapse!r}"
        assert unit("btrfs-scrub.service", "ActiveEnterTimestampMonotonic") == "0", "already ran"
        # From here the driver starts every run; on a slow run the timer must not add one in
        # the middle of a subtest.
        machine.succeed("systemctl stop btrfs-scrub.timer")

    with subtest("the scrub runs at idle IO priority"):
        ioclass = unit("btrfs-scrub.service", "IOSchedulingClass")
        assert ioclass in ("3", "idle"), ioclass

    with subtest("no status file: the resume finds nothing, and a scrub starts"):
        machine.succeed(f"test ! -e {status_file}")
        assert healthcheck("btrfs-scrub") == ["[SKIP] btrfs-scrub: / has not been scrubbed yet"]
        if HAS_METRICS:
            body = metrics("system.filesystem.btrfs", "mountpoint=/")
            assert body["last_scrub_seconds_ago"] == "null", body
        before = scrubs_started()
        run()
        logged("nothing to resume")
        assert scrubs_started() == before + 1
        r = record()
        assert (r["finished"], r["canceled"], r["t_resumed"]) == (1, 0, 0), r

    with subtest("the healthcheck and the metrics report the clean scrub, once for the whole filesystem"):
        # A second subvolume mounted next to /, as the Pi has: to statvfs and df a filesystem of
        # its own, with the same figures.
        machine.succeed(
            "btrfs subvolume create /second-subvolume",
            "mkdir -p /mnt/second",
            "mount -o subvol=second-subvolume /dev/disk/by-id/virtio-btrfsroot /mnt/second",
        )
        [scrub] = healthcheck("btrfs-scrub")
        assert scrub.startswith("[OK] btrfs-scrub: / last scrub (finished, "), scrub
        assert scrub.endswith(") found no uncorrectable errors"), scrub
        reported_disks = {line.split()[2] for line in healthcheck("disk-space")}
        mounted = set(machine.succeed("findmnt -t btrfs -no TARGET --list").split())
        assert {"/", "/mnt/second"} <= mounted, mounted
        assert reported_disks & mounted == {"/"}, (reported_disks, mounted)

        if HAS_METRICS:
            usage = metrics("system.filesystem", "fstype=btrfs")
            assert usage["total_bytes"] == str(2 * 1024 ** 3), usage
            body = metrics("system.filesystem.btrfs", f"uuid={uuid}")
            assert body["scrub_uncorrectable_errors"] == "0", body
            assert 0 <= float(body["last_scrub_seconds_ago"]) < 600, body
            # Watched by name, so a scrub that stops being scheduled shows.
            assert metrics("system.unit", "unit=btrfs-scrub.service")["result"] == "success"
            metrics("system.timer", "unit=btrfs-scrub.timer")
        machine.succeed("umount /mnt/second")

    with subtest("the last scrub finished within 7 days: nothing to do"):
        finished_days_ago(6)
        before, stamp = scrubs_started(), mtime()
        run()
        logged("within 7 days: nothing to do")
        assert scrubs_started() == before
        assert mtime() == stamp, "the status file was rewritten"

    with subtest("the last scrub finished more than 7 days ago: a scrub starts"):
        finished_days_ago(8)
        before, previous = scrubs_started(), record()["t_start"]
        # t_start counts whole seconds, and under KVM the scrub above ended well under a second
        # ago: a pass started in the same second could not be told from it by its start.
        machine.wait_until_succeeds(f"test $(date +%s) -gt {previous}", timeout=10)
        run()
        assert scrubs_started() == before + 1
        r = record()
        assert (r["finished"], r["canceled"]) == (1, 0), r
        assert r["t_start"] > previous, (r, previous)
        now = int(machine.succeed("date +%s").strip())
        assert now - mtime() < 600, "the status file is not from this scrub"

    with subtest("stopping the service cancels the scrub, and the next run resumes it"):
        finished_days_ago(8)
        disk_reads_per_second(16 * 1024 * 1024)
        start()
        wait_in_progress()
        interrupted = record()["t_start"]
        # Every process of the unit, the scrub's included, is in the idle class.
        for pid in machine.succeed(
                "cat /sys/fs/cgroup/system.slice/btrfs-scrub.service/cgroup.procs").split():
            ioprio = machine.succeed(f"ionice -p {pid}").strip()
            assert ioprio.startswith("idle"), (pid, ioprio)

        machine.succeed("systemctl stop btrfs-scrub.service")
        r = record()
        assert r["canceled"] == 1 and r["last_physical"] > 0, r
        assert "scrub: not finished on devid 1 with status: -125" in kernel_log()

        disk_reads_per_second(0)
        before = scrubs_started()
        run()
        assert scrubs_started() == before + 1
        r = record()
        assert (r["finished"], r["canceled"]) == (1, 0), r
        # Resumed, not started over: a resume keeps the pass's start and records when it went on.
        assert r["t_start"] == interrupted and r["t_resumed"] > 0, (r, interrupted)

    with subtest("a power cut in the middle of a scrub: the first run after boot resumes it"):
        finished_days_ago(8)
        disk_reads_per_second(16 * 1024 * 1024)
        start()
        wait_in_progress()
        # On disk, as a power cut after a while of scrubbing would find it.
        machine.succeed("sync")
        interrupted = record()["t_start"]
        machine.crash()

        boot()
        machine.succeed("systemctl stop btrfs-scrub.timer")
        r = record()
        assert (r["finished"], r["canceled"]) == (0, 0), r
        run()
        r = record()
        assert (r["finished"], r["canceled"]) == (1, 0), r
        assert r["t_start"] == interrupted and r["t_resumed"] > 0, (r, interrupted)

    # Last: it leaves a damaged file behind.
    with subtest("a damaged data block: the unit fails, btrfs records the error, and the next day's run does not scrub again"):
        machine.succeed("head -c 1048576 /dev/urandom > /var/lib/scrub-test/victim && sync")
        head = bytes.fromhex(machine.succeed(
            "head -c 4096 /var/lib/scrub-test/victim | od -An -v -tx1 | tr -d ' \\n'").strip())
        # Flip every bit of the file's first block on the disk, behind the filesystem's back.
        with open(root_img, "r+b") as image:
            with mmap.mmap(image.fileno(), 0) as disk:
                offset = disk.find(head)
                assert offset >= 0, "the file's first block is not on the disk"
                assert disk.find(head, offset + 1) < 0, "the file's first block is on the disk twice"
                disk[offset:offset + 4096] = bytes(b ^ 0xff for b in head)
                disk.flush()
            os.fsync(image.fileno())
        machine.succeed("echo 3 > /proc/sys/vm/drop_caches")

        finished_days_ago(8)
        machine.succeed("systemctl reset-failed btrfs-scrub.service")
        machine.fail("systemctl start --wait btrfs-scrub.service")
        # The start's exit code is the result: 3, uncorrectable errors (data has one copy).
        assert unit("btrfs-scrub.service", "ExecMainStatus") == "3"
        r = record()
        assert (r["finished"], r["canceled"]) == (1, 0), r
        assert r["csum_errors"] >= 1 and r["uncorrectable_errors"] >= 1, r
        # Kept by btrfs itself, on disk, for whatever checks it later.
        machine.fail("btrfs device stats --check /")
        # The kernel names the file, which is what a repair starts from.
        assert "scrub-test/victim" in kernel_log(), "no scrub error names the file"

        found = r["uncorrectable_errors"]
        def reported():
            [line] = healthcheck("btrfs-scrub")
            assert line.startswith("[FAIL] btrfs-scrub: / last scrub (finished, "), line
            assert line.endswith(f") found {found} uncorrectable errors"), line
            if HAS_METRICS:
                body = metrics("system.filesystem.btrfs", f"uuid={uuid}")
                assert body["scrub_uncorrectable_errors"] == str(found), body
                assert int(body["corruption_errs"]) >= r["csum_errors"], (body, r)
        reported()

        # The failed unit is cleared by the next run, which finds a finished pass and skips:
        # a damaged disk is not read end to end every day.
        before = scrubs_started()
        run()
        logged("within 7 days: nothing to do")
        assert scrubs_started() == before
        # The damage is still there, and so are the reports of it.
        reported()
  '';
}
