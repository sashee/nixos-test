# What a test node needs for the host's own NetworkManager to drive a mac80211_hwsim radio.
#
# qemu-vm.nix forces `networking.wireless.enable = mkVMOverride false` on every test VM, which on a
# NetworkManager host removes the wpa_supplicant it drives: NetworkManager then fails to D-Bus
# activate it and never touches the radio. This undoes exactly that override, under the same
# condition NetworkManager's own module turns wpa_supplicant on, so the node runs the deployed
# stack rather than a VM-flavoured one.
#
# Imported by every test that puts a real radio under NetworkManager (tests/wifi.nix,
# tests/connectivity-fallback.nix), so the workaround cannot drift between them.
{ config, lib, ... }:
{
  networking.wireless.enable = lib.mkIf
    (config.networking.networkmanager.enable
      && config.networking.networkmanager.wifi.backend == "wpa_supplicant")
    (lib.mkOverride 9 true);
}
