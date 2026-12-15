# What a test node needs for the host's own NetworkManager to drive a mac80211_hwsim radio.
#
# qemu-vm.nix forces `networking.wireless.enable = mkVMOverride false` on every test VM, which on a
# NetworkManager host removes the wpa_supplicant it drives: NetworkManager then fails to D-Bus
# activate it and never touches the radio. This undoes exactly that override, under the same
# condition NetworkManager's own module turns wpa_supplicant on, so the node runs the deployed
# stack rather than a VM-flavoured one.
#
# The radios themselves: wlan0 stays with NetworkManager, and every further one -- the other end
# of the test, an access point or a phone -- is listed in `testHwsim.netnsOf` and moved into its
# network namespace by test-radios.service on every boot, ahead of NetworkManager and its
# wpa_supplicant. Ahead of both because a radio NetworkManager has seen would be claimed, and
# moving one is a wlan "remove" uevent, which nixpkgs' udev rule answers with a try-restart of
# wpa_supplicant: during its start-up that kills it, and in the fallback's setup mode it would
# take the AP down. The ordering alone covers only the moves, not udev acting on the radios: the
# radios' add events (the try-restart rule matches those too) and the moves' remove events queue
# behind the boot's coldplug, which udev works through at a few events a second under TCG (the
# aarch64 CI runner). So the try-restarts landed minutes into boot, killing the running
# wpa_supplicant under NetworkManager, and the fallback's AP failed to come up. So the unit
# also waits for udev to settle, which runs them while wpa_supplicant still waits on it (a
# no-op). The timeout is far above the 2-5 min that backlog took under TCG (measured
# 2026-12-15, the larger with udev debug logging on); under KVM it settles at once.
# A test's own boot-time setup orders After= test-radios.service.
#
# Imported by every test that puts a real radio under NetworkManager (tests/wifi.nix,
# tests/connectivity-fallback.nix), so the workarounds cannot drift between them.
{ config, lib, pkgs, ... }:
let
  netnsOf = config.testHwsim.netnsOf;
  # hwsim names its radios wlan0, wlan1, ... in creation order.
  moved = lib.genList (i: "wlan${toString (i + 1)}") (lib.length (lib.attrNames netnsOf));
in
{
  options.testHwsim.netnsOf = lib.mkOption {
    type = lib.types.attrsOf lib.types.str;
    example = { wlan1 = "phone"; wlan2 = "home"; };
    description = ''
      The mac80211_hwsim radios after wlan0, each mapped to the network namespace it is moved
      into. Must name wlan1, wlan2, ... without gaps: the attribute count is the radio count.
    '';
  };

  config = {
    assertions = [{
      assertion = lib.attrNames netnsOf == lib.sort lib.lessThan moved;
      message = "testHwsim.netnsOf must name exactly ${lib.concatStringsSep ", " moved}.";
    }];

    networking.wireless.enable = lib.mkIf
      (config.networking.networkmanager.enable
        && config.networking.networkmanager.wifi.backend == "wpa_supplicant")
      (lib.mkOverride 9 true);

    boot.kernelModules = [ "mac80211_hwsim" ];
    boot.extraModprobeConfig = "options mac80211_hwsim radios=${toString (lib.length moved + 1)}";

    systemd.services.test-radios = {
      wantedBy = [ "multi-user.target" ];
      before = [ "NetworkManager.service" "wpa_supplicant.service" ];
      path = [ pkgs.iproute2 pkgs.iw pkgs.coreutils config.systemd.package ];
      serviceConfig = { Type = "oneshot"; RemainAfterExit = true; };
      script = ''
        while [ ! -e /sys/class/net/${lib.last moved} ]; do sleep 0.2; done
        ${lib.concatMapStrings (ns: ''
          ip netns add ${ns}
        '') (lib.unique (lib.attrValues netnsOf))}
        ${lib.concatMapStrings (iface: ''
          iw phy "$(cat /sys/class/net/${iface}/phy80211/name)" set netns name ${netnsOf.${iface}}
          ip netns exec ${netnsOf.${iface}} ip link set ${iface} up
        '') moved}
        udevadm settle --timeout=600
      '';
    };
  };
}
