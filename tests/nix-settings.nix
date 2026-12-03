{ nixpkgs, pkgs, stateVersion, machineModule, gcOptions, gcDates }:

# machineModule is a real host configuration: it brings modules/nix-settings.nix with it, so
# what is asserted here is that module as the host composes it.

let
  # A derivation that records the cgroup its builder runs in. /bin/sh rather than a store
  # path: it is in nix's default sandbox paths, so the expression needs no store path the
  # guest would have to register first. Without use-cgroups the build gets no cgroup
  # namespace, so /proc/self/cgroup shows the full path.
  sliceProbe = pkgs.writeText "slice-probe.nix" ''
    derivation {
      name = "slice-probe";
      system = builtins.currentSystem;
      builder = "/bin/sh";
      args = [ "-c" "read -r cg < /proc/self/cgroup; echo \"$cg\" > $out" ];
    }
  '';
in
nixpkgs.lib.nixos.runTest {
  name = "nix-settings";
  hostPkgs = pkgs;
  # Generous ceiling (not a fixed wait): fine under KVM, but the rpi variant runs
  # under slow TCG emulation on the KVM-less aarch64 CI runner and needs the room.
  globalTimeout = 1800;

  nodes.machine = {
    imports = [ machineModule ];
    networking.hostName = "nix-settings";

    system.stateVersion = stateVersion;

    # A filesystem whose disk accepts discards, so the GC's fstrim has something to report:
    # QEMU passes discards through only with discard=unmap, and the guest's other filesystems
    # (the 9p/overlay store, tmpfs) are ones fstrim skips as unsupported.
    virtualisation.emptyDiskImages = [{
      size = 64;
      driveConfig.driveExtraOpts.discard = "unmap";
      driveConfig.deviceExtraOpts.serial = "trimdisk";
    }];
    virtualisation.fileSystems."/trimdisk" = {
      device = "/dev/disk/by-id/virtio-trimdisk";
      fsType = "ext4";
      autoFormat = true;
    };
  };

  testScript = ''
    machine.start()
    machine.wait_for_unit("multi-user.target")

    # Out of the store before the GC subtest below runs: the guest's store registers only
    # the system closure, so a GC deletes every path the test script alone refers to.
    machine.succeed("cp ${sliceProbe} /tmp/slice-probe.nix")

    machine.succeed("systemctl is-enabled nix-gc.timer")
    machine.succeed("systemctl is-active nix-gc.timer")
    machine.succeed("systemctl show nix-gc.service -p ExecStart --value | grep -o '/nix/store/[^ ;]*' | xargs grep -F -- '${gcOptions}'")
    machine.succeed("nix config show | grep -F 'auto-optimise-store = true'")
    machine.succeed("nix config show | grep -F 'fsync-store-paths = true'")

    with subtest("GC runs after boot and on the periodic slot"):
        # spec/features/gc.md: "after boot it deletes old generations and runs gc" plus a
        # weekly backstop. Both live on one timer; systemd reports the calendar and the
        # monotonic trigger separately, so assert both -- dropping either silently loses a
        # trigger the spec asks for.
        machine.succeed("systemctl show nix-gc.timer -p TimersCalendar --value | grep -F '${gcDates}'")
        # Read off the unit file, not systemd's TimersMonotonic property: that property
        # comes back empty here, and rather than reverse-engineer when systemd chooses to
        # populate it, assert the trigger the spec actually asks for.
        machine.succeed("systemctl cat nix-gc.timer | grep -E '^OnBootSec='")

    with subtest("the periodic slot still replays after a missed boot"):
        # Persistent comes from nixpkgs, but it is what makes a laptop that was off for a
        # week collect on the next boot rather than waiting for the next calendar slot.
        machine.succeed("systemctl show nix-gc.timer -p Persistent --value | grep -Fqx yes")

    with subtest("the upgrade guard is wired and does not block an idle host"):
        # nix-gc must refuse to run while an upgrade is mid-flight
        # (spec/features/gc.md). Only the wiring is checked here; that the guard actually
        # skips -- and that a skipped run does not get recorded as a success -- needs an
        # auto-upgrade unit to exist and is covered by tests/nix-gc-upgrade-exclusion.nix.
        machine.succeed("systemctl show nix-gc.service -p ExecCondition --value | grep -F 'nix-gc-skip-if-upgrading'")

        # This node has no nixos-upgrade.service at all, which is the case the guard's
        # empty/inactive branch exists for: GC must still run. A condition-skipped unit also
        # reports Result=success, so Result alone cannot tell the two apart -- the guard's
        # own log line is what distinguishes them.
        machine.succeed("systemctl start nix-gc.service", timeout=900)
        machine.succeed("systemctl show nix-gc.service -p Result --value | grep -qx success")
        machine.fail("journalctl -u nix-gc.service --no-pager | grep -F 'skipping this run'")

    with subtest("each GC ends with an fstrim of free extents of 1 MiB and up"):
        # spec/features/gc.md. Behavioural on /trimdisk: the GC the subtest above started
        # trimmed it, as part of the same run.
        import re
        gc_log = machine.succeed("journalctl -u nix-gc.service --no-pager -o cat")
        assert re.search(r"^/trimdisk: .* trimmed on ", gc_log, re.M), gc_log

        # The rest is read off the unit: the weekly timer's flags plus the minimum, and "-"
        # (ignore_errors=yes) so a filesystem fstrim cannot handle never fails the GC.
        post = machine.succeed("systemctl show nix-gc.service -p ExecStartPost --value")
        entry = next(e for e in post.split("}") if "fstrim" in e)
        for want in [
            "--listed-in /etc/fstab:/proc/self/mountinfo",
            "--quiet-unsupported",
            "--minimum 1M",
            "ignore_errors=yes",
        ]:
            assert want in entry, f"{want!r} missing from {entry!r}"

    with subtest("nix work runs in a top-level background slice"):
        # spec/features/system/system.md, "Nix CPU and IO scheduling". Top level, beside
        # system.slice and user.slice, because a weight only competes with its siblings.
        assert machine.succeed("systemctl show nix.slice -p Slice --value").strip() == "-.slice"
        # nixos-upgrade's builds landing there is checked behaviourally, from inside a build,
        # in tests/auto-upgrade-disk-guard.nix; this pins the placement on every host.
        for unit in ["nix-daemon.service", "nix-gc.service", "nixos-upgrade.service"]:
            got = machine.succeed(f"systemctl show {unit} -p Slice --value").strip()
            assert got == "nix.slice", f"{unit} runs in {got!r}"

        # From the kernel, not from systemctl: systemd reports the configured weight either
        # way, and only the cgroup files show that the cpu and io controllers are on at the
        # top level and the values reached them. nix-daemon is socket-activated and an empty
        # slice has no cgroup, so start it first.
        machine.succeed("systemctl start nix-daemon.service")
        assert machine.succeed("cat /sys/fs/cgroup/nix.slice/cpu.weight").strip() == "20"
        assert machine.succeed("head -n1 /sys/fs/cgroup/nix.slice/io.weight").strip() == "default 20"

    with subtest("a build through the daemon runs in the slice"):
        # Builders are forked by the daemon and inherit its cgroup -- checked from inside a
        # real build rather than assumed. NIX_REMOTE=daemon because this client is root, and
        # a root client would otherwise build in-process, in the test shell's own cgroup.
        out = machine.succeed(
            "NIX_REMOTE=daemon nix-build --no-out-link --option substitute false /tmp/slice-probe.nix"
        ).strip()
        cgroup = machine.succeed(f"cat {out}").strip()
        assert cgroup.startswith("0::/nix.slice/nix-daemon.service"), cgroup
  '';
}
