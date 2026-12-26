{ nixpkgs, pkgs, machineModule, stateVersion }:

# The kernel the host's own bootloader installs trusts the modules it loads. nixpkgs signs
# every module with a certificate of its own (kmodigest) but boots an image without them, so
# each module load logs "module verification failed" and taints the kernel (E, 8192).
#
# Booted through UEFI firmware and the host's systemd-boot from a full disk image, not QEMU's
# direct `-kernel $toplevel/kernel`: systemd-boot installs the kernel boot.json names, so a
# fix that only reaches $out/kernel would pass a direct boot and still fail on the laptop.
nixpkgs.lib.nixos.runTest {
  name = "kernel-module-signatures";
  hostPkgs = pkgs;

  nodes.machine = { ... }: {
    imports = [ machineModule ];

    networking.hostName = "module-signatures-test";
    virtualisation.useBootLoader = true;
    virtualisation.useEFIBoot = true;

    # Off in the VM: no network for upgrades, no credentials for reporting/iroh.
    common.autoUpgrade.enable = nixpkgs.lib.mkForce false;
    common.monitoring.enable = nixpkgs.lib.mkForce false;
    common.irohSsh.enable = nixpkgs.lib.mkForce false;
    system.stateVersion = stateVersion;
  };

  testScript = ''
    E = 1 << 13

    machine.wait_for_unit("multi-user.target")

    # systemd-boot sets LoaderInfo; a direct kernel boot has no loader to set it.
    machine.succeed("test -e /sys/firmware/efi/efivars/LoaderInfo-4a67b082-0a4c-41cf-b6c7-440b29bb8c4f")

    # Something was loaded, or a clean taint would prove nothing.
    modules = machine.succeed("cut -d' ' -f1 /proc/modules").split()
    assert modules, "no modules loaded"

    failures = machine.succeed(
        "journalctl -k -b --no-pager --grep 'module verification failed' --output cat || true"
    ).strip()
    tainted = int(machine.succeed("cat /proc/sys/kernel/tainted"))
    machine.log(f"{len(modules)} modules loaded; tainted={tainted}")
    assert not failures, f"module signatures did not verify: {failures}"
    assert tainted & E == 0, f"kernel tainted E (unsigned module): tainted={tainted}"
  '';
}
