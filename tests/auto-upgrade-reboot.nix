# expectReboot = true  -> asserts the host reboots after a changed upgrade
#                         (rpi: common.autoUpgrade.rebootOnChange)
# expectReboot = false -> asserts the host does NOT reboot and the new
#                         generation is only staged for the next manual reboot
#                         (laptops: "do not reboot automatically")
{ nixpkgs, pkgs, stateVersion, machineModule, expectReboot ? true }:

let
  # A fake "upgraded" system: its system toplevel differs from the booted one, so
  # common.autoUpgrade.rebootOnChange decides a reboot is needed. Just
  # symlinks to a tiny cached pkg — no real kernel is built.
  fakeTarget = pkgs.runCommand "fake-upgraded-system" { } ''
    mkdir -p $out
    for f in initrd kernel kernel-modules; do ln -s ${pkgs.hello} $out/$f; done
  '';

  # Mocked nixos-rebuild: simulate a kernel-changing upgrade by pointing the system
  # profile at fakeTarget (the real thing builds+activates a new boot generation).
  # A node with its own install step (the rpi boot loader, tests/rpi-deployed-boot-node.nix)
  # never calls it: there the real update runs -- gate, build of the stand-in flake, profile,
  # install step -- and the reboot rule compares against /boot/normal.
  fakeNixosRebuild = pkgs.writeShellScriptBin "nixos-rebuild" ''
    exec ${pkgs.nix}/bin/nix-env -p /nix/var/nix/profiles/system --set ${fakeTarget}
  '';
in
nixpkgs.lib.nixos.runTest {
  name = "auto-upgrade-${if expectReboot then "reboot" else "no-reboot"}";
  hostPkgs = pkgs;

  # The real host system config. The test only mocks the upgrade itself + the
  # preStart `nix`, so the reboot decision comes from the host's own
  # common.autoUpgrade.rebootOnChange setting — a host config flipping it makes
  # its variant fail.
  nodes.machine = { lib, ... }: {
    imports = [ machineModule ];

    networking.hostName = "auto-upgrade-reboot";
    system.stateVersion = stateVersion;

    system.build.nixos-rebuild = lib.mkForce fakeNixosRebuild;

    # Skip the prebuild entirely. It used to be neutralised with a stub `nix` on the unit's
    # path, which no longer works: the prebuild is a writeShellApplication and puts its own
    # runtimeInputs (the real nix) at the front of PATH, so it would try to evaluate a
    # /etc/nixos that does not exist here and fail before the reboot decision is reached.
    # The prebuild has its own test (tests/auto-upgrade-prebuild.nix); this one is about
    # what happens *after* a changed upgrade.
    systemd.services.nixos-upgrade.preStart = lib.mkForce "";

    # The upgrade pulls a GC in ahead of itself; an unbounded collect over the 9p-mounted
    # host store would dominate the runtime of a test that only cares about rebooting.
    systemd.services.nix-gc.script = lib.mkForce "${pkgs.coreutils}/bin/true";
  };

  testScript = { nodes, ... }: let
    installPath = nodes.machine.common.autoUpgrade.installCommand != null;
  in ''
    machine.start()
    machine.wait_for_unit("multi-user.target")

    # Quiesce any boot-time Persistent firing so we observe our own triggered run.
    machine.succeed("systemctl stop nixos-upgrade.timer")
    machine.wait_until_succeeds("systemctl show nixos-upgrade.service -p ActiveState --value | grep -F inactive")
    machine.succeed("shutdown -c || true")
    machine.fail("test -e /run/systemd/shutdown/scheduled")

  '' + (if installPath then ''
    FAT = "/dev/disk/by-id/virtio-card-part1"
    MCOPY = f"MTOOLS_SKIP_CHECK=1 ${pkgs.mtools}/bin/mcopy -n -o -i {FAT}"

    def install_step_done():
        # It was the install step that moved the boot target and armed U-Boot, and the profile
        # followed.
        normal = machine.succeed("readlink -f /boot/normal").strip()
        assert normal.endswith("-stand-in-update-system"), normal
        assert machine.succeed("readlink -f /nix/var/nix/profiles/system").strip() == normal
        assert machine.succeed("rpi-boot-env -n upgrade_available").strip() == "1"

    with subtest("no reboot onto a damaged boot partition, but the update itself goes through"):
        machine.succeed(
            f"{MCOPY} ::/config.txt /run/config.txt",
            f"echo damaged > /run/damaged.txt && {MCOPY} /run/damaged.txt ::/config.txt",
        )
        machine.succeed("systemctl start nixos-upgrade.service")
        assert machine.succeed("systemctl show -p Result --value nixos-upgrade.service").strip() == "success"
        install_step_done()
        machine.fail("test -e /run/systemd/shutdown/scheduled")
        # Why not, and what is wrong with the partition.
        invocation = machine.succeed("systemctl show -p InvocationID --value nixos-upgrade.service").strip()
        for line in ("files: config.txt is sha256-.*, not sha256-", "the check before the reboot failed; not rebooting"):
            machine.wait_until_succeeds(
                f"journalctl _SYSTEMD_INVOCATION_ID={invocation} -o cat | grep -q '{line}'", timeout=30)

    # Repaired. The next run has nothing new to install, and still owes the reboot.
    machine.succeed(f"{MCOPY} /run/config.txt ::/config.txt")
  '' else "") + ''
    machine.succeed("systemctl start nixos-upgrade.service")
  '' + (if expectReboot then ''
    # New generation differs from booted -> reboot scheduled (the host config
    # sets rebootOnChange; if it didn't, this wait times out and the test fails).
    machine.wait_until_succeeds("test -e /run/systemd/shutdown/scheduled", timeout=30)

    machine.succeed("shutdown -c || true")
  '' + (if installPath then ''
    install_step_done()
  '' else "") else ''
    # The upgrade completes and stages the new generation, but the machine must
    # stay up: activation waits for the next manual reboot (operation = "boot").
    machine.wait_until_succeeds("systemctl show nixos-upgrade.service -p ActiveState --value | grep -F inactive")
    machine.succeed("systemctl show nixos-upgrade.service -p Result --value | grep -qx success")
    machine.fail("test -e /run/systemd/shutdown/scheduled")
    machine.succeed('test "$(readlink -f /nix/var/nix/profiles/system)" = "${fakeTarget}"')
    machine.succeed('test "$(readlink -f /run/booted-system)" != "${fakeTarget}"')
  '');
}
