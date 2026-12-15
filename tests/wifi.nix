{ nixpkgs, pkgs, stateVersion, machineModule, globalTimeout ? 3600 }:

# spec/features/wifi.md on a real radio stack (mac80211_hwsim), against the host config's own
# NetworkManager -- every host's, per the spec, which the test asserts before anything else.
#
# Three radios: wlan0 stays with NetworkManager; wlan1 and wlan2 move into an "ap" network
# namespace and serve two WPA2 networks the node knows, TestNet and OtherNet, each with DHCPv4,
# router advertisements and stateful DHCPv6 (dnsmasq) -- one at a time, so which network the node
# joins is the test's choice rather than NetworkManager's ranking. Everything the node is judged
# on is read from the outside, as a network would see it:
#
#   - its MAC, from the access point's station table;
#   - its DHCP identity, from the client's own DHCPv4/DHCPv6 messages captured on the access
#     point and decoded field by field below;
#   - the air: hwsim0 hears every frame on the simulated medium, recorded from before
#     NetworkManager starts, so a single frame carrying the permanent MAC -- a probe request, an
#     authentication, anything -- fails the test.
#
# First, before any network: the global regulatory domain is HU, as the node's kernel reports it.
#
# The run: join TestNet (power save off, a non-permanent MAC, both leases); power save is forced
# back on with the connection down and NetworkManager turns it off again on reconnect (the
# same MAC again); TestNet goes away and OtherNet appears, and the node follows it by itself with
# a different MAC; back to TestNet, the first MAC again; DHCP is checked across the two networks;
# then a real reboot, and TestNet still sees the first MAC.
#
# On rpi5 the detected-devices producer also sweeps the band, bypassing NetworkManager. It runs
# here against the real radio while wlan0 holds its permanent address (as at boot, before the
# first association): the sweep must hear TestNet and put nothing on the air.
#
# Not shown here: brcmfmac honouring power save and the new address (on the Pi:
# `iw dev wlan0 get power_save`, `iw dev wlan0 info`). Its scans take the same path as hwsim's:
# NetworkManager puts a random MAC on the interface itself while disconnected, which is what
# lets them hold on a chip that cannot randomize scan addresses.
let
  inherit (nixpkgs) lib;

  networks = [
    { ssid = "TestNet"; iface = "wlan1"; channel = 1; v4 = "192.168.50"; v6 = "fd50"; passphrase = "testnet12345"; }
    { ssid = "OtherNet"; iface = "wlan2"; channel = 11; v4 = "192.168.51"; v6 = "fd51"; passphrase = "othernet12345"; }
  ];
  byName = lib.listToAttrs (map (net: lib.nameValuePair net.ssid net) networks);

  hostapdConf = net: pkgs.writeText "test-hostapd-${net.ssid}.conf" ''
    interface=${net.iface}
    driver=nl80211
    ssid=${net.ssid}
    hw_mode=g
    channel=${toString net.channel}
    wpa=2
    wpa_key_mgmt=WPA-PSK
    wpa_passphrase=${net.passphrase}
    rsn_pairwise=CCMP
  '';

  # DHCPv6 ranges without "slaac": the advertisements set the managed flag and leave autonomous
  # addressing off, so a v6 address in the range can only have come over DHCPv6. --bind-dynamic
  # because wlan2's addresses only appear once OtherNet goes up.
  dnsmasqConf = pkgs.writeText "test-dnsmasq.conf" (''
    port=0
    bind-dynamic
    except-interface=lo
    no-resolv
    no-hosts
    dhcp-authoritative
    enable-ra
    dhcp-leasefile=/run/test-wifi/dnsmasq.leases
    pid-file=/run/test-wifi/dnsmasq.pid
  '' + lib.concatMapStrings (net: ''
    interface=${net.iface}
    dhcp-range=${net.v4}.100,${net.v4}.199,1h
    dhcp-range=${net.v6}::100,${net.v6}::1ff,64,1h
  '') networks);

  # As a network joined from the Plasma GUI is saved: nothing about MACs, DHCP or addressing, so
  # the host's own defaults decide all of it.
  nmProfile = net: pkgs.writeText "${net.ssid}.nmconnection" ''
    [connection]
    id=${net.ssid}
    type=wifi

    [wifi]
    mode=infrastructure
    ssid=${net.ssid}

    [wifi-security]
    key-mgmt=wpa-psk
    psk=${net.passphrase}

    [ipv4]
    method=auto

    [ipv6]
    method=auto
  '';
in
nixpkgs.lib.nixos.runTest {
  name = "wifi";
  hostPkgs = pkgs;
  # Generous ceiling (not a fixed wait): fine under KVM, but the rpi variant runs under slow
  # TCG emulation on the KVM-less aarch64 CI runner, and this test boots twice.
  inherit globalTimeout;

  nodes.machine = { config, lib, pkgs, ... }:
    let
      # `test-ap up|down <network>`: one network's access point in the "ap" namespace. Starting
      # hostapd switches the interface to AP mode, a down/up that drops IPv6 addresses, so the
      # addresses go on once it is up.
      testAp = pkgs.writeShellScriptBin "test-ap" ''
        set -euo pipefail
        export PATH=${lib.makeBinPath [ pkgs.coreutils pkgs.gnugrep pkgs.iproute2 pkgs.iw pkgs.systemd ]}
        case "$2" in
        ${lib.concatMapStrings (net: ''
          ${net.ssid}) iface=${net.iface} conf=${hostapdConf net} v4=${net.v4} v6=${net.v6} ;;
        '') networks}
          *) echo "test-ap: unknown network $2" >&2; exit 1 ;;
        esac
        case "$1" in
          up)
            systemd-run --collect --unit="test-hostapd-$iface" \
              ip netns exec ap ${pkgs.hostapd}/bin/hostapd "$conf"
            until ip netns exec ap iw dev "$iface" info | grep -q 'type AP' \
              && ip netns exec ap ip link show "$iface" | grep -q 'state UP'; do
              sleep 0.2
            done
            ip netns exec ap ip addr replace "$v4.1/24" dev "$iface"
            ip netns exec ap ip -6 addr replace "$v6::1/64" dev "$iface" nodad
            ;;
          down) systemctl stop "test-hostapd-$iface" ;;
          *) echo "test-ap: up|down <network>" >&2; exit 1 ;;
        esac
      '';
    in
    {
      imports = [ machineModule ./nm-wifi-node.nix ];

      networking.hostName = "wifi-test";
      system.stateVersion = stateVersion;

      boot.kernelModules = [ "mac80211_hwsim" ];
      boot.extraModprobeConfig = "options mac80211_hwsim radios=3";

      environment.systemPackages = [ pkgs.iw pkgs.ethtool pkgs.tcpdump testAp ];

      # On every boot, ahead of NetworkManager: the access point radios leave its namespace
      # before it can claim them, wlan0 is in the power-save state real hardware boots with
      # (hwsim comes up with it off, real chips with it on, and an "off" the radio started with
      # would pass without NetworkManager doing anything), the recordings are running before its
      # first frame, TestNet is on the air and the profiles are where it loads known networks.
      # wpa_supplicant too: moving a radio is a wlan "remove" uevent, and nixpkgs' udev rule
      # answers that with a try-restart that kills a wpa_supplicant still in its start-up.
      systemd.services.test-wifi-setup = {
        wantedBy = [ "multi-user.target" ];
        before = [ "NetworkManager.service" "wpa_supplicant.service" ];
        path = [ pkgs.coreutils pkgs.gnugrep pkgs.iproute2 pkgs.iw pkgs.systemd testAp ];
        serviceConfig = { Type = "oneshot"; RemainAfterExit = true; };
        script = ''
          while [ ! -e /sys/class/net/wlan2 ]; do sleep 0.2; done
          iw dev wlan0 set power_save on
          ip netns add ap
          for i in wlan1 wlan2; do
            iw phy "$(cat /sys/class/net/$i/phy80211/name)" set netns name ap
            ip netns exec ap ip link set "$i" up
          done
          install -d /run/test-wifi

          # Everything on the medium but beacons; and per network, the traffic that carries the
          # node's addresses above the 802.11 header: its DHCP messages, ARP and ICMPv6 (neighbour
          # discovery). Not the rest, which only repeats them and would grow the files.
          ip link set hwsim0 up
          systemd-run --collect --unit=test-air \
            ${pkgs.tcpdump}/bin/tcpdump -i hwsim0 -U -w /run/test-wifi/air.pcap \
            'not (type mgt subtype beacon)'
          for i in wlan1 wlan2; do
            systemd-run --collect --unit="test-link-$i" ip netns exec ap \
              ${pkgs.tcpdump}/bin/tcpdump -i "$i" -U -w "/run/test-wifi/link-$i.pcap" \
              'udp dst port 67 or udp dst port 547 or arp or icmp6'
          done
          for u in test-air test-link-wlan1 test-link-wlan2; do
            until journalctl -u "$u" -o cat | grep -q 'listening on'; do sleep 0.2; done
          done

          # The control for the air recording: an active scan from wlan2's own (permanent)
          # address, which the test then has to find.
          ip netns exec ap iw dev wlan2 scan > /dev/null

          test-ap up TestNet
          systemd-run --collect --unit=test-dnsmasq \
            ip netns exec ap ${pkgs.dnsmasq}/bin/dnsmasq -k --conf-file=${dnsmasqConf}

          install -d -m 0700 /run/NetworkManager/system-connections
          ${lib.concatMapStrings (net: ''
            install -m 0600 ${nmProfile net} /run/NetworkManager/system-connections/${net.ssid}.nmconnection
          '') networks}
        '';
      };
    };

  testScript = { nodes, ... }:
    let
      node = nodes.machine;
      detectedDevices = lib.attrByPath [ "common" "detectedDevices" ] { enable = false; } node;
      sweeps = detectedDevices.enable && detectedDevices.wifi.enable;
    in
    if sweeps && detectedDevices.wifi.interface != "wlan0" then
      throw "tests/wifi.nix: detected-devices must scan wlan0, the radio under test"
    else ''
      import base64
      import re
      import struct

      NETWORKS = ${builtins.toJSON byName}


      def power_save():
          return machine.succeed("iw dev wlan0 get power_save").strip()


      def wait_joined(ssid):
          machine.wait_until_succeeds(f"iw dev wlan0 link | grep -q 'SSID: {ssid}'", timeout=300)


      def station(ssid):
          """The node's MAC as the access point sees it."""
          out = machine.succeed(f"ip netns exec ap iw dev {NETWORKS[ssid]['iface']} station dump")
          macs = re.findall(r"^Station ([0-9a-f:]{17})", out, re.M)
          assert len(macs) == 1, out
          return macs[0]


      def wait_leases(ssid):
          """A DHCPv4 lease and a DHCPv6 address, both from the network's dnsmasq ranges."""
          net = NETWORKS[ssid]
          machine.wait_until_succeeds(
              f"ip -4 addr show dev wlan0 | grep -Eq 'inet {net['v4']}\\.1[0-9]{{2}}/24'", timeout=300)
          machine.wait_until_succeeds(
              f"ip -6 addr show dev wlan0 | grep -Eq 'inet6 {net['v6']}::1[0-9a-f]{{2}}/128'", timeout=300)


      def permanent_mac(iface, ns=""):
          out = machine.succeed(f"{ns} ethtool -P {iface}")
          found = re.search(r"([0-9a-f]{2}(:[0-9a-f]{2}){5})", out)
          assert found, out
          return found.group(1)


      def on_air(bpf):
          """Frames in this boot's recording matching a pcap filter."""
          return int(machine.succeed(f"tcpdump -r /run/test-wifi/air.pcap -n '{bpf}' 2>/dev/null | wc -l"))


      def check_air(perm):
          w2 = permanent_mac("wlan2", "ip netns exec ap")
          control = on_air(f"wlan addr2 {w2} and type mgt subtype probe-req")
          assert control > 0, "the recording missed the control scan"
          probes = on_air(f"type mgt subtype probe-req and not wlan addr2 {w2}")
          assert probes > 0, "no scan of the node's was on the air"
          leaks = on_air(f"wlan host {perm}")
          assert leaks == 0, f"{leaks} frames carried the permanent MAC {perm}"


      # --- What the access point heard, decoded from its pcap of Ethernet frames ---------------

      def pcap_frames(pcap):
          magic, = struct.unpack("<I", pcap[:4])
          assert magic in (0xa1b2c3d4, 0xa1b23c4d), hex(magic)
          linktype, = struct.unpack("<I", pcap[20:24])
          assert linktype == 1, linktype
          off = 24
          while off + 16 <= len(pcap):
              incl, = struct.unpack("<I", pcap[off + 8:off + 12])
              frame = pcap[off + 16:off + 16 + incl]
              off += 16 + incl
              if len(frame) == incl:
                  yield frame


      def dhcp4_options(msg):
          assert msg[236:240] == b"\x63\x82\x53\x63", msg[:240].hex()
          opts, i = {}, 240
          while i < len(msg) and msg[i] != 255:
              if msg[i] == 0:
                  i += 1
                  continue
              code, length = msg[i], msg[i + 1]
              opts[code] = opts.get(code, b"") + msg[i + 2:i + 2 + length]
              i += 2 + length
          return opts


      def dhcp6_options(msg):
          opts, i = {}, 4
          while i + 4 <= len(msg):
              code, length = struct.unpack(">HH", msg[i:i + 4])
              opts.setdefault(code, []).append(msg[i + 4:i + 4 + length])
              i += 4 + length
          return opts


      def identity(pcap):
          """What a network learns from the client: every value of each identifier it sent, the
          hostname-bearing options it sent, and how many v4/v6 messages there were."""
          ids = {k: set() for k in ("chaddr", "client-id", "vendor-class", "duid", "iaid", "vendor-class-6")}
          named, counts = [], {"v4": 0, "v6": 0}
          for frame in pcap_frames(pcap):
              ethertype, = struct.unpack(">H", frame[12:14])
              if ethertype == 0x0800:
                  ip = frame[14:]
                  msg = ip[(ip[0] & 0x0F) * 4 + 8:]
                  opts = dhcp4_options(msg)
                  counts["v4"] += 1
                  ids["chaddr"].add(msg[28:34].hex())
                  for code, key in ((61, "client-id"), (60, "vendor-class")):
                      if code in opts:
                          ids[key].add(opts[code].hex())
                  named += [f"DHCPv4 option {c}" for c in (12, 81) if c in opts]
              elif ethertype == 0x86DD:
                  if frame[14 + 6] == 58:
                      continue  # ICMPv6: see link_addresses
                  assert frame[14 + 6] == 17, "DHCPv6 behind an extension header"
                  opts = dhcp6_options(frame[14 + 40 + 8:])
                  counts["v6"] += 1
                  ids["duid"] |= {v.hex() for v in opts.get(1, [])}
                  ids["iaid"] |= {v[:4].hex() for c in (3, 4, 25) for v in opts.get(c, [])}
                  ids["vendor-class-6"] |= {v.hex() for v in opts.get(16, [])}
                  named += ["DHCPv6 option 39"] if 39 in opts else []
          return ids, named, counts


      def eui64(mac):
          """The IPv6 interface identifier that link-local and SLAAC addressing derive from a MAC."""
          b = bytes.fromhex(mac.replace(":", ""))
          return bytes([b[0] ^ 0x02]) + b[1:3] + b"\xff\xfe" + b[3:]


      def link_addresses(pcap):
          """Every MAC and IPv6 interface identifier in the capture's Ethernet, ARP and IPv6
          headers and in its neighbour discovery, as (field, hex) pairs."""
          seen = set()
          for frame in pcap_frames(pcap):
              seen |= {("ethernet", frame[0:6].hex()), ("ethernet", frame[6:12].hex())}
              ethertype, = struct.unpack(">H", frame[12:14])
              if ethertype == 0x0806:
                  arp = frame[14:]
                  seen |= {("arp", arp[8:14].hex()), ("arp", arp[18:24].hex())}
              elif ethertype == 0x86DD:
                  ip = frame[14:]
                  seen |= {("ipv6 iid", ip[16:24].hex()), ("ipv6 iid", ip[32:40].hex())}
                  if ip[6] != 58:
                      continue
                  icmp = ip[40:]
                  # Where the options start, per message: router solicitation and advertisement,
                  # then neighbour solicitation and advertisement, which also name a target address.
                  start = {133: 8, 134: 16, 135: 24, 136: 24}.get(icmp[0])
                  if start is None:
                      continue
                  if start == 24:
                      seen.add(("ipv6 iid", icmp[16:24].hex()))
                  i = start
                  while i + 8 <= len(icmp) and icmp[i + 1]:
                      if icmp[i] in (1, 2):  # source/target link-layer address
                          seen.add(("ndp lladdr", icmp[i + 2:i + 8].hex()))
                      i += icmp[i + 1] * 8
          return seen


      def captured(ssid):
          path = f"/run/test-wifi/link-{NETWORKS[ssid]['iface']}.pcap"
          return base64.b64decode(machine.succeed(f"base64 -w0 {path}"))


      # --- the run ------------------------------------------------------------------------------

      with subtest("the wifi manager is NetworkManager"):
          machine.wait_for_unit("NetworkManager.service")
          # LC_ALL=C: the laptops' Hungarian locale translates nmcli's state names.
          devices = machine.succeed("LC_ALL=C nmcli -t -f DEVICE,TYPE,STATE device")
          assert re.search(r"^wlan0:wifi:(?!unmanaged)", devices, re.M), devices
          machine.fail("systemctl is-active iwd.service")

      with subtest("the global regulatory domain is HU, from a modprobe.d option"):
          # Read back from the kernel instead of the config, so it fails if the option no longer
          # applies (cfg80211 built into the kernel) or regulatory.db is missing (stays on 00).
          # Waited for: cfg80211 applies the domain asynchronously after it loads.
          machine.wait_until_succeeds(
              "iw reg get | grep -x -A1 global | grep -q '^country HU:'", timeout=60
          )
          # And from modprobe.d, not the kernel command line: modprobe applies
          # `cfg80211.<option>=` from there too, which would pass the check above as well.
          machine.fail("grep -q ieee80211_regdom /proc/cmdline")

      machine.wait_for_unit("multi-user.target")
      perm = permanent_mac("wlan0")

      with subtest("joins the known network by itself, with power save off"):
          wait_joined("TestNet")
          assert power_save() == "Power save: off", power_save()

      with subtest("on TestNet with a MAC of its own, and DHCPv4 and DHCPv6 leases"):
          test_mac = station("TestNet")
          assert test_mac != perm, f"joined TestNet with the permanent MAC {perm}"
          wait_leases("TestNet")

      # `nmcli connection down` also blocks the profile's autoconnect, so NetworkManager stays
      # out until `up`.
      with subtest("with the connection down, power save can be switched back on"):
          machine.succeed("nmcli connection down TestNet")
          machine.wait_until_succeeds("iw dev wlan0 link | grep -q 'Not connected'", timeout=60)
          machine.succeed("iw dev wlan0 set power_save on")
          assert power_save() == "Power save: on", power_save()

      with subtest("NetworkManager turns it off again when it reconnects, with the same MAC"):
          machine.succeed("nmcli connection up TestNet")
          wait_joined("TestNet")
          assert power_save() == "Power save: off", power_save()
          assert station("TestNet") == test_mac, (station("TestNet"), test_mac)

      with subtest("follows the known networks by itself: OtherNet gets a different MAC"):
          machine.succeed("test-ap up OtherNet")
          machine.succeed("test-ap down TestNet")
          wait_joined("OtherNet")
          other_mac = station("OtherNet")
          assert other_mac not in (perm, test_mac), (other_mac, perm, test_mac)
          wait_leases("OtherNet")

      with subtest("back on TestNet, the MAC is the one TestNet saw first"):
          machine.succeed("test-ap up TestNet")
          machine.succeed("test-ap down OtherNet")
          wait_joined("TestNet")
          assert station("TestNet") == test_mac, (station("TestNet"), test_mac)

      with subtest("DHCP: no identifier links the two networks, and no hostname is sent"):
          seen = {ssid: identity(captured(ssid)) for ssid in NETWORKS}
          for ssid, (ids, named, counts) in seen.items():
              assert counts["v4"] > 0 and counts["v6"] > 0, (ssid, counts)
              assert not named, (ssid, named)
              # Randomized per network: nothing built from the permanent MAC.
              for key in ("chaddr", "client-id", "duid"):
                  assert not any(perm.replace(":", "") in v for v in ids[key]), (ssid, key, ids[key])
          (test_ids, _, _), (other_ids, _, _) = seen["TestNet"], seen["OtherNet"]
          for key in test_ids:
              # "Randomized per network or not sent": whatever both networks got must differ.
              # The IAID may be 0 instead, which the spec allows (RFC 7844 clients send 0).
              ignore = {"00000000"} if key == "iaid" else set()
              shared = (test_ids[key] & other_ids[key]) - ignore
              assert not shared, (key, shared)
          print({ssid: ids for ssid, (ids, _, _) in seen.items()})

      with subtest("the permanent MAC is in none of its ARP or neighbour discovery either"):
          for ssid, mac in (("TestNet", test_mac), ("OtherNet", other_mac)):
              seen = link_addresses(captured(ssid))
              fields = {}
              for field, value in seen:
                  fields.setdefault(field, set()).add(value)
              print(ssid, fields)
              # The control: the MAC the node uses on this network is where it has to be -- the
              # sender of its ARP and of its neighbour discovery -- so these fields are read right.
              own = mac.replace(":", "")
              assert own in fields.get("arp", set()), (ssid, fields)
              assert own in fields.get("ndp lladdr", set()), (ssid, fields)
              leaks = {(f, v) for f, v in seen if v in (perm.replace(":", ""), eui64(perm).hex())}
              assert not leaks, (ssid, leaks)

    '' + lib.optionalString sweeps ''

      with subtest("detected-devices sweeps from the permanent address without transmitting"):
          # As at boot before the first association: NetworkManager off the radio, wlan0 up on
          # its permanent address, and a BSS cache that has forgotten TestNet, so only the sweep
          # can bring it back.
          machine.succeed("nmcli device set wlan0 managed no")
          machine.wait_until_succeeds("iw dev wlan0 link | grep -q 'Not connected'", timeout=60)
          machine.succeed(f"ip link set wlan0 down && ip link set wlan0 address {perm} && ip link set wlan0 up")
          machine.wait_until_succeeds("! iw dev wlan0 scan dump | grep -q 'SSID: TestNet'", timeout=120)
          before = on_air(f"wlan host {perm}")
          # The run may still fail afterwards, posting to a collector this node need not have;
          # the sweep is what is judged.
          machine.execute("systemctl start detected-devices.service")
          machine.succeed("iw dev wlan0 scan dump | grep -q 'SSID: TestNet'")
          assert on_air(f"wlan host {perm}") == before == 0, before
          # Handed back, NetworkManager rejoins TestNet by itself.
          machine.succeed("nmcli device set wlan0 managed yes")
          wait_joined("TestNet")
          assert station("TestNet") == test_mac, (station("TestNet"), test_mac)
    '' + ''

      with subtest("the permanent MAC never went on the air"):
          check_air(perm)

      with subtest("after a reboot, TestNet sees the same MAC, and the air the same silence"):
          machine.shutdown()
          machine.start()
          machine.wait_for_unit("multi-user.target")
          wait_joined("TestNet")
          assert station("TestNet") == test_mac, (station("TestNet"), test_mac)
          wait_leases("TestNet")
          check_air(perm)
    '';
}
