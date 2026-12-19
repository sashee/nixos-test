# The boot_trial producer (spec/features/rpi/rpi-bootloader.md, "Monitoring") end to end on the
# deployed rpi config: packages/boot-trial-metrics run by its own unit, through the real
# mp-collector into the receiver, read back through the receiver's API. That last hop is the
# point: the producer sets the OTLP event_name by hand (the protobuf binding predates the
# field), and only the receiver's view shows whether it became the record's type.
#
# The node is tests/rpi-deployed-boot-node.nix's: the boot loader on, a U-Boot environment disk
# and /boot laid out as the card image lays them out, so what is reported is read from the
# same places as on the Pi. What hosts/rpi5/boot-hardware.nix sets for monitoring is set here
# too (it is mkRpi5-only).
{ nixpkgs, pkgs, machineModule, stateVersion, globalTimeout ? 900 }:

nixpkgs.lib.nixos.runTest {
  name = "boot-trial-metrics";
  hostPkgs = pkgs;
  inherit globalTimeout;

  nodes.ntp = { ... }: {
    networking.hostName = "ntp-server";
    networking.firewall.allowedUDPPorts = [ 123 ];
    virtualisation.memorySize = 512;
    services.chrony = {
      enable = true;
      # An island: `local` makes chronyd serve its own clock instead of waiting for a sync.
      servers = [ ];
      extraConfig = ''
        local stratum 10
        allow all
      '';
    };
    system.stateVersion = stateVersion;
  };

  nodes.machine = { config, lib, ... }: {
    imports = [ machineModule ];

    networking.hostName = "boot-trial-metrics-test";
    common.autoUpgrade.enable = lib.mkForce false;
    common.monitoring.enable = lib.mkForce false;
    common.irohSsh.enable = lib.mkForce false;
    # The only producer this test reads; the others would only add rows to filter around.
    common.systemMetrics.enable = lib.mkForce false;

    # As on the Pi (hosts/rpi5/boot-hardware.nix).
    common.rpiBootloader.metrics.socketPath = config.services.mp-collector.socketPath;

    # mp-collector forwards nothing until the clock is disciplined. qemu-vm.nix turns timesyncd
    # off on test nodes; restored here, pointed at the island above.
    services.timesyncd = {
      enable = lib.mkForce true;
      servers = [ "ntp-server" ];
      fallbackServers = [ ];
    };
  };

  testScript = (import ../lib/test-mp-auth.nix) + ''
    import json

    SOCKET = "/run/monitoring-platform/monitoring-platform.sock"

    start_all()
    machine.wait_for_unit("multi-user.target")
    ntp.wait_for_unit("multi-user.target")
    machine.wait_for_unit("mp-collector.service")
    machine.wait_for_unit("monitoring-platform.service")
    # The driver owns every run: the deployed timer would add records of its own.
    machine.succeed("systemctl stop boot-trial-metrics.timer")
    authenticate(machine)
    machine.wait_until_succeeds(
        "curl -sS --fail-with-body --unix-socket /run/mp-collector/mp-collector.sock"
        " http://localhost/healthz | grep -q clock", timeout=180
    )

    booted = machine.succeed("readlink -f /run/booted-system").strip()
    boot_id = machine.succeed("cat /proc/sys/kernel/random/boot_id").strip()
    fw_config = machine.succeed(
        "grep -o '/nix/store/[^ ]*fw_env.config' $(readlink -f $(command -v rpi-boot-env)) | head -1"
    ).strip()


    def records():
        raw = machine.succeed(
            f"curl -sS --fail-with-body {auth_header()}--unix-socket {SOCKET} "
            "'http://localhost/v1/measurements?type=system.boot_trial&limit=100'"
        )
        return json.loads(raw)["measurements"]


    def produce():
        """One run of the deployed unit; the record it put in the receiver."""
        before = {m["id"] for m in records()}
        machine.succeed("systemctl reset-failed boot-trial-metrics.service")
        machine.succeed("systemctl start boot-trial-metrics.service")
        result = machine.succeed("systemctl show -p Result --value boot-trial-metrics.service").strip()
        assert result == "success", f"producer run failed: {result}"
        new = []

        def arrived(_):
            new[:] = [m for m in records() if m["id"] not in before]
            return bool(new)

        retry(arrived)
        assert len(new) == 1, new
        return new[0]


    with subtest("the card's initial state, with the record's identity"):
        record = produce()
        assert record["type"] == "system.boot_trial", record
        assert record["body"] == {
            "fw_readable": True,
            "upgrade_available": 0,
            "bootcount": 0,
            "booted_system": booted,
            "booted_is_normal": True,
            "booted_is_fallback": True,
        }, record["body"]
        attributes = record["attributes"]
        assert attributes["resource.attributes.service.name"] == "boot-trial-metrics", attributes
        assert attributes["resource.attributes.host.name"] == "boot-trial-metrics-test", attributes
        assert attributes["resource.attributes.boot_id"] == boot_id, attributes
        assert attributes["scope.name"] == "boot-trial-metrics", attributes

    with subtest("a running trial: the counters, booted is normal and not the fallback"):
        machine.succeed(
            f"${pkgs.ubootTools}/bin/fw_setenv -c {fw_config} upgrade_available 1",
            f"${pkgs.ubootTools}/bin/fw_setenv -c {fw_config} bootcount 2",
            # The last blessed generation. Any other store path will do: only the comparison
            # is reported.
            "ln -sfn ${pkgs.hello} /boot/fallback",
        )
        body = produce()["body"]
        assert body == {
            "fw_readable": True,
            "upgrade_available": 1,
            "bootcount": 2,
            "booted_system": booted,
            "booted_is_normal": True,
            "booted_is_fallback": False,
        }, body

    with subtest("an install pending: normal no longer the booted system, booted the fallback"):
        machine.succeed(
            "ln -sfn ${pkgs.hello} /boot/normal",
            f"ln -sfn {booted} /boot/fallback",
        )
        body = produce()["body"]
        assert body == {
            "fw_readable": True,
            "upgrade_available": 1,
            "bootcount": 2,
            "booted_system": booted,
            "booted_is_normal": False,
            "booted_is_fallback": True,
        }, body

    with subtest("an unreadable environment: fw_readable false and no counters"):
        machine.succeed(
            "dd if=/dev/zero of=/dev/disk/by-id/virtio-ubootenv bs=1M count=32 conv=fsync status=none"
        )
        body = produce()["body"]
        assert body == {
            "fw_readable": False,
            "booted_system": booted,
            "booted_is_normal": False,
            "booted_is_fallback": True,
        }, body
  '';
}
