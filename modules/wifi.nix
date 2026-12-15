# Spec: spec/features/wifi.md, on every host -- NetworkManager; power save is off; a random MAC
# per SSID, the same on every connection to that network; scans never show the permanent MAC;
# DHCP sends no identifier that links one network to another, and no hostname; the global
# regulatory domain is HU. Guarded by the <host>-wifi checks.
#
# Why not iwd (which rpi5 ran until 2026-12): its per-network MAC is applied with the interface
# up wherever the driver allows it, and dhcpcd only re-reads the hardware address of an interface
# that is down -- so it went on using the permanent MAC (DHCPv4 never worked; the IPv6
# link-local, router solicitations and DHCPv6 DUID all carried it). iwd's own DHCP drops any
# network without DHCPv4, and the hosts must work on IPv6-only ones (spec/features/system).
#
# Known limitation, accepted (2026-12): after a failed WPA handshake NetworkManager takes the
# stored password for wrong and asks a secret agent for a new one. A host with no agent (the Pi)
# then stops autoconnecting that network until a reboot -- a router still starting up or a marginal
# signal is enough to cause it. On the Pi the connectivity watchdog's reboot bounds that to ~3h.
# It never happened in 24 days of the Pi's iwd journal (every boot joined first time).
{ config, lib, ... }:
{
  options.common.wifi.regulatoryCountry = lib.mkOption {
    type = lib.types.strMatching "[A-Z]{2}";
    default = "HU";
    description = ''
      ISO 3166 alpha-2 country of the global wireless regulatory domain. Set at boot through
      a modprobe.d option; also read by connectivity-fallback before it starts beaconing.
    '';
  };

  # A modprobe.d option per the spec, not the kernel command line. It only takes effect while
  # cfg80211 is a loadable module, which is true on every host's kernel today. If a kernel ever
  # builds it in, the option is ignored without an error. The <host>-wifi checks read the
  # effective domain back from the kernel to catch that.
  config.boot.extraModprobeConfig = ''
    options cfg80211 ieee80211_regdom=${config.common.wifi.regulatoryCountry}
  '';
  # Without regulatory.db, cfg80211 cannot apply that domain and stays on 00 (world). Every
  # host already turns this on through enableRedistributableFirmware; stated here because the
  # domain depends on it.
  config.hardware.wirelessRegulatoryDatabase = true;

  config.networking.networkmanager = {
    enable = true;

    # The global default for every profile that leaves wifi.powersave at "default" -- i.e. every
    # network joined from the Plasma GUI or the Pi's setup portal. Applied on each activation.
    wifi.powersave = false;

    # A MAC per SSID, seeded by /var/lib/NetworkManager/secret_key: the same on every connection
    # to that network and across reboots; a reinstall may change it, which the spec allows. A
    # global default again, so it reaches every profile that leaves cloned-mac-address unset.
    # NetworkManager sets it itself before each activation and only then starts its DHCP
    # clients, so they never see a stale address.
    wifi.macAddress = "stable-ssid";
    # The module's default, restated because the spec rests on it: while not connected,
    # NetworkManager puts a random MAC on the interface for its scans. It does that itself, so it
    # holds on chips that cannot randomize scan addresses (the Pi's brcmfmac).
    wifi.scanRandMacAddress = true;

    # DHCP on wifi profiles (ethernet is out of scope for now): every identifier derives from the
    # current, per-SSID MAC above, and the hostname is not sent -- NetworkManager sends it by
    # default. A [connection-*] section is consulted ahead of [connection], key by key.
    settings."connection-wifi" = {
      match-device = "type:wifi";
      "ipv4.dhcp-client-id" = "mac";
      # 0, not false: NetworkManager parses this default as an integer ternary (0/1), and an
      # unparsable "false" silently falls back to the profile's legacy default -- true.
      "ipv4.dhcp-send-hostname" = 0;
      # Its default ("lease", falling back to a DUID from /etc/machine-id) is the same on every
      # network; "ll" is a DUID-LL from the current MAC.
      "ipv6.dhcp-duid" = "ll";
      # Its default ("ifname", a hash of the interface name) is the same on every network.
      "ipv6.dhcp-iaid" = "mac";
      "ipv6.dhcp-send-hostname" = 0;
    };
  };
}
