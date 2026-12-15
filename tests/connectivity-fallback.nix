{ nixpkgs, pkgs, stateVersion, machineModule }:

# The whole setup-helper story on a REAL radio stack (mac80211_hwsim), nothing
# mocked at all: the check reads association state straight from the kernel, and
# hwsim gives us a real one. The machine runs the host's real NetworkManager; the
# module's AP profile must actually start a WPA2 AP. A "phone" lives in a
# network namespace holding the second hwsim radio AND one end of a veth pair:
#   * over the veth ("the LAN") it plays a wired neighbor for the station-mode
#     firewall checks: with the default-deny firewall module active, the AP
#     service ports must be unreachable in station mode even with listeners
#     bound, and reachable only while setup mode runs (the setup script inserts
#     session-scoped nixos-fw accepts, iifname-scoped to the AP interface);
#   * over the air it provisions the machine like a phone would: associates with
#     passphrase == SSID, gets a DHCP lease through the firewall accepts, walks
#     captive DNS -> redirect -> portal, and submits home-wifi credentials.
# Reboots are real (portal submit and the setupTimeout safety net both
# power-cycle the VM), and the VM's root disk persists across them, so the saved
# NetworkManager profile survives like on an SD card. Across three boots this
# covers: provisioning, profile persistence + NetworkManager auto-joining the
# submitted network (check passes, setup never re-enters), the natural OnBootSec
# timer in both the associated no-op and the unassociated self-heal directions,
# and the real safety-net reboot.
#
# Slow-boot proofing (a KVM-less CI runner boots this under TCG, where
# multi-user can take longer than bootGrace): the check timer is never disarmed
# and the driver never races it. Everything the check's outcome depends on is
# guest-side and ordered ahead of the timer (the boot-time radio and home-router
# units, the test-wait-associated gate for the provisioned boot, and the module's
# own After=NetworkManager/nftables), so the timer may fire before the driver gets
# a single command in and every phase still holds.
#
# bootGrace/setupTimeout are shortened here (KVM, interactive choreography);
# the PRODUCTION timer constants are covered by connectivity-fallback-timing.nix
# (icount time-warp). hwsim cannot model brcmfmac firmware quirks (the pinned
# channel and 20MHz width it needs): the test checks the AP really runs on them,
# but whether the firmware accepts them remains hardware-validated.
#
# machineModule picks the system under test: the aarch64 variant passes the REAL
# rpi system config (rpiSystemModule, i.e. hosts/rpi5 on the exact Pi kernel,
# which ships mac80211_hwsim -- verified 6.18.34, 2026-07-14) with only
# auto-upgrade/monitoring disabled, so the whole deployed stack (doh egress
# firewall, dnscrypt, iroh-ssh) is live during the flow. The x86 variant boots the
# same rpi config on x86 nixpkgs.
let
  ssid = "nixos-rpi5-setup";
  homePsk = "homenet12345";

  wpaConf = pkgs.writeText "phone-wpa.conf" ''
    network={
      ssid="${ssid}"
      psk="${ssid}"
    }
  '';

  hostapdConf = pkgs.writeText "home-hostapd.conf" ''
    interface=wlan2
    driver=nl80211
    ssid=HomeNet
    hw_mode=g
    channel=6
    wpa=2
    wpa_key_mgmt=WPA-PSK
    wpa_passphrase=${homePsk}
    rsn_pairwise=CCMP
  '';

  # Where the portal's profile for the submitted network lands (nmcli names the file
  # after the profile), and the boot-#3 marker; both on the persistent root disk.
  homeProfile = "/etc/NetworkManager/system-connections/HomeNet.nmconnection";
  noHomeRouter = "/var/lib/test-fallback/no-home-router";

  # For the portal's rarely taken paths, driven against a second copy of the deployed
  # portal script: `systemctl` is replaced so a successful submit records its reboot
  # instead of performing it, and for the failure path `nmcli` is replaced by one that
  # always fails. Both log where the test can read them.
  portalLog = "/run/portal-under-test";
  fakeSystemctl = pkgs.writeShellScriptBin "systemctl" ''
    echo "systemctl $*" >> ${portalLog}/systemctl.log
  '';
  failingNmcli = pkgs.writeShellScriptBin "nmcli" ''
    echo "nmcli $*" >> ${portalLog}/nmcli.log
    exit 1
  '';

  # udhcpc action script for the phone (runs inside the netns): configure the
  # interface from the lease and record the offered options for assertions.
  udhcpcScript = pkgs.writeShellScript "phone-udhcpc-script" ''
    # $ip/$mask/$router/$dns/$interface come from udhcpc's lease environment.
    IP=${pkgs.iproute2}/bin/ip
    case "$1" in
      bound|renew)
        $IP addr replace "$ip/''${mask:-24}" dev "$interface"
        $IP route replace default via "$router"
        printf 'ip=%s\nrouter=%s\ndns=%s\n' "$ip" "$router" "$dns" > /tmp/phone-lease.env
        ;;
    esac
  '';
in
nixpkgs.lib.nixos.runTest {
  name = "connectivity-fallback";
  hostPkgs = pkgs;

  nodes.machine = { config, lib, pkgs, ... }: {
    imports = [ machineModule ./nm-wifi-node.nix ];

    networking.hostName = "nixos-rpi5";

    # Three virtual radios (tests/nm-wifi-node.nix): the first stays with the machine's
    # NetworkManager; wlan1 is the phone's, wlan2 the home router's.
    testHwsim.netnsOf = { wlan1 = "phone"; wlan2 = "home"; };

    # The machine's radio is not called wlan0, as on the Pi: there udev's onboard naming
    # calls it wld0 (from the devicetree alias), and a module that assumed wlan0 silently
    # never entered setup mode. hwsim radios are virtual and get no onboard name, so the
    # rename is explicit here; the module must find the radio by whatever name it has.
    systemd.network.links."10-test-station-name" = {
      matchConfig.OriginalName = "wlan0";
      linkConfig.Name = "wld0";
    };

    # On every boot, once the radios are in place and still ahead of NetworkManager: the
    # phone gets its LAN, a veth pair into its netns, so it can also probe the machine like
    # a wired neighbor (192.168.99.1 = machine, .2 = phone), and the home router's radio its
    # address. NetworkManager's udev rules leave veth devices unmanaged.
    systemd.services.test-lan = {
      wantedBy = [ "multi-user.target" ];
      requires = [ "test-radios.service" ];
      after = [ "test-radios.service" ];
      before = [ "NetworkManager.service" "wpa_supplicant.service" ];
      path = [ pkgs.iproute2 ];
      serviceConfig = { Type = "oneshot"; RemainAfterExit = true; };
      script = ''
        ip link add lan0 type veth peer name lan1
        ip link set lan1 netns phone
        ip addr replace 192.168.99.1/24 dev lan0
        ip link set lan0 up
        ip netns exec phone ip addr replace 192.168.99.2/24 dev lan1
        ip netns exec phone ip link set lan1 up
        ip netns exec home ip addr replace 192.168.77.1/24 dev wlan2
      '';
    };

    # The home wifi network, brought up at BOOT from inside the guest (not by the
    # test driver): on a slow (TCG) boot the check timer can fire before the
    # driver gets a single command in, so anything the check's outcome depends on
    # must be ready guest-side, ordered ahead of the timer. Boot #1: beacons but
    # the machine has no credentials yet -> unassociated. Boot #2: the machine
    # joins with the portal-saved profile -> associated. Boot #3: the driver plants
    # the marker on the persistent disk during boot #2 -> no home wifi at all.
    systemd.services.home-router = {
      wantedBy = [ "multi-user.target" ];
      requires = [ "test-lan.service" ];
      after = [ "test-lan.service" ];
      unitConfig.ConditionPathExists = "!${noHomeRouter}";
      serviceConfig = { Type = "oneshot"; RemainAfterExit = true; };
      script = ''
        ${pkgs.systemd}/bin/systemd-run --unit=home-ap ${pkgs.iproute2}/bin/ip netns exec home \
          ${pkgs.hostapd}/bin/hostapd ${hostapdConf}
        ${pkgs.systemd}/bin/systemd-run --unit=home-dhcp ${pkgs.iproute2}/bin/ip netns exec home \
          ${pkgs.dnsmasq}/bin/dnsmasq -k --conf-file=/dev/null --port=0 \
          --interface=wlan2 --bind-interfaces \
          --dhcp-leasefile=/tmp/home-dnsmasq.leases \
          --dhcp-range=192.168.77.10,192.168.77.50,255.255.255.0,1h
      '';
    };
    # Boot #2 determinism: "home router up" is not "machine associated" --
    # NetworkManager still has to scan and join after boot. When this boot is expected to come up
    # provisioned (psk present, no boot-#3 marker), hold the check timer until
    # wld0 really is on HomeNet; bounded so a genuine regression fails the
    # association assertion instead of hanging the boot. Skipped on boot #1 (no
    # profile) and boot #3 (marker), where being unassociated is the point.
    systemd.services.test-wait-associated = {
      wantedBy = [ "multi-user.target" ];
      unitConfig.ConditionPathExists = [ homeProfile "!${noHomeRouter}" ];
      path = [ pkgs.iw pkgs.gnugrep pkgs.coreutils ];
      serviceConfig = { Type = "oneshot"; RemainAfterExit = true; };
      script = ''
        for _ in $(seq 1 120); do
          if iw dev wld0 link | grep -q 'SSID: HomeNet'; then exit 0; fi
          sleep 1
        done
        exit 0
      '';
    };
    # The check must never race guest-side state: hold the timer until the home
    # router is up and (on provisioned boots) the machine has actually joined it.
    # An already-elapsed OnBootSec then fires immediately when the timer starts.
    systemd.timers.connectivity-fallback-check.after = [
      "home-router.service"
      "test-wait-associated.service"
    ];

    # Not enabled here: hosts/rpi5 turns it on, and the test relies on that.
    common.connectivityFallback = {
      # Shortened (see header); safe on slow boots because nothing driver-side
      # races the timer (see the slow-boot proofing note above). setupTimeout
      # must outlast boot #1's whole phone choreography (scan/associate/DHCP/
      # portal round-trips) even under TCG, or the safety net reboots mid-subtest.
      bootGrace = "90s";
      setupTimeout = "5min";
    };

    environment.systemPackages = [ pkgs.curl pkgs.dnsutils ];
    system.stateVersion = stateVersion;
  };

  testScript = { nodes, ... }:
    let
      portalExec = nodes.machine.systemd.services.connectivity-fallback-portal.serviceConfig.ExecStart;
      realNmcli = nodes.machine.common.connectivityFallback.tools.networkmanager;
    in ''
    import re


    def phone(cmd):
        return machine.succeed(f"ip netns exec phone {cmd}")


    machine.start()
    machine.wait_for_unit("multi-user.target")
    machine.wait_for_unit("NetworkManager.service")
    machine.wait_for_unit("test-lan.service")
    # The rename really happened, or the rest would only prove the wlan0 case again.
    machine.succeed("test -e /sys/class/net/wld0 && ! test -e /sys/class/net/wlan0")

    with subtest("sanity: the LAN veth carries traffic (phone reachable from machine)"):
        machine.succeed(
            "systemd-run --unit=sanityhttp ip netns exec phone "
            "${pkgs.python3}/bin/python3 -m http.server 8080"
        )
        machine.wait_until_succeeds("curl -s -o /dev/null http://192.168.99.2:8080/")
        machine.succeed("systemctl stop sanityhttp")

    with subtest("offline: the natural timer enters setup mode; a real WPA2 AP starts"):
        # The OnBootSec timer is deliberately NOT disarmed: on a slow (TCG) boot it
        # can fire before the driver gets a single command in, so the test must
        # tolerate setup mode being active at any point from here on. Not
        # wait_for_unit: that fails fast on "inactive, no pending jobs", the normal
        # state while the timer has not fired yet.
        machine.wait_until_succeeds(
            '[ "$(systemctl is-active connectivity-fallback-setup.service)" = active ]',
            timeout=300,
        )
        machine.wait_for_unit("connectivity-fallback-dnsmasq.service")
        machine.wait_for_unit("connectivity-fallback-portal.service")
        # NetworkManager chose the radio (the profile names none) and the script learned it.
        machine.succeed(
            "journalctl -u connectivity-fallback-setup.service -o cat | grep -q 'setup AP up on wld0'"
        )
        rules = machine.succeed("nft list chain inet nixos-fw input-allow")
        assert 'iifname "wld0" udp dport { 53, 67 } accept' in rules, rules
        assert 'iifname "wld0" tcp dport { 53, 80 } accept' in rules, rules
        # NetworkManager really beacons: the phone's radio sees the setup SSID.
        machine.wait_until_succeeds(
            "ip netns exec phone iw dev wlan1 scan | grep -q 'SSID: ${ssid}'"
        )

    with subtest("the AP runs on the channel and width the brcmfmac firmware accepts"):
        # Read from the radio, not the profile: what the kernel reports is what the
        # firmware would be asked for. 40MHz is what it rejected under iwd.
        info = machine.succeed("iw dev wld0 info")
        assert "type AP" in info, info
        assert "ssid ${ssid}" in info, info
        assert re.search(r"channel 6 \(2437 MHz\), width: 20 MHz", info), info
        # An in-memory profile: the reboot that ends the session takes it away.
        machine.succeed("test -e /run/NetworkManager/system-connections/${ssid}.nmconnection")

    with subtest("phone associates with passphrase == SSID and gets a DHCP lease"):
        phone("${pkgs.wpa_supplicant}/bin/wpa_supplicant -B -i wlan1 -c ${wpaConf}")
        machine.wait_until_succeeds(
            "ip netns exec phone iw dev wlan1 link | grep -q 'SSID: ${ssid}'"
        )
        machine.wait_until_succeeds(
            "ip netns exec phone ${pkgs.busybox}/bin/udhcpc -i wlan1 -f -n -q -t 8 -T 3 "
            "-s ${udhcpcScript}"
        )
        lease = machine.succeed("cat /tmp/phone-lease.env")
        assert "router=10.42.0.1" in lease, lease
        assert "dns=10.42.0.1" in lease, lease
        ip_line = [l for l in lease.splitlines() if l.startswith("ip=10.42.0.")]
        assert ip_line, lease
        offered = int(ip_line[0].removeprefix("ip=10.42.0."))
        assert 10 <= offered <= 100, lease
        machine.succeed("grep -q . /run/connectivity-fallback-dnsmasq/dnsmasq.leases")
        dns = [l.removeprefix("dns=") for l in lease.splitlines() if l.startswith("dns=")][0]
        # The phone applies the DHCP-provided DNS (netns-scoped resolv.conf).
        machine.succeed(
            f"mkdir -p /etc/netns/phone && printf 'nameserver %s\\n' {dns} "
            "> /etc/netns/phone/resolv.conf"
        )

    with subtest("captive probe over the air reaches the portal form"):
        # `host` speaks DNS directly against the netns resolv.conf (the
        # DHCP-provided server), proving the wildcard answer. curl cannot do the
        # same on NixOS: glibc resolves via nscd, which runs in the ROOT network
        # namespace and cannot reach the AP subnet -- so the HTTP redirect flow
        # pins the mapping.
        machine.wait_until_succeeds(
            "ip netns exec phone host -t A captive.example | grep -q '10.42.0.1'"
        )
        page = machine.succeed(
            "ip netns exec phone curl -sL --resolve captive.example:80:10.42.0.1 "
            "http://captive.example/probe"
        )
        assert "Wi-Fi setup" in page, page
        assert 'action="/submit"' in page, page

    with subtest("invalid submission is rejected and writes nothing"):
        phone(
            "curl -s -o /dev/null -w '%{http_code}' -X POST --data 'ssid=Valid&psk=short' "
            "http://10.42.0.1/submit | grep -qx 400"
        )
        machine.fail("nmcli connection show Valid")

    with subtest("phone submits the home network; machine reboots for real"):
        phone(
            "curl -s -X POST --data 'ssid=HomeNet&psk=${homePsk}' "
            "http://10.42.0.1/submit | grep -q Saved"
        )
        machine.wait_for_shutdown()

    with subtest("boot #2: the portal's profile persisted, and the AP's did not"):
        machine.start()
        machine.wait_for_unit("multi-user.target")
        machine.wait_for_unit("NetworkManager.service")
        machine.succeed('[ "$(stat -c %a ${homeProfile})" = 600 ]')
        fields = machine.succeed(
            "nmcli -g 802-11-wireless.ssid,connection.autoconnect connection show HomeNet"
        ).split()
        assert fields == ["HomeNet", "yes"], fields
        # The password from the keyfile, not `nmcli -s`: NetworkManager answers each GetSecrets
        # with an Updated signal, libnm answers that by re-fetching the profile without secrets
        # over the ones nmcli just merged, and when the reply lands first nmcli prints an empty
        # psk and exits 0 (~10% of reads, NetworkManager 1.56).
        psk = machine.succeed("sed -n 's/^psk=//p' ${homeProfile}").strip()
        assert psk == "${homePsk}", psk
        machine.fail("nmcli connection show ${ssid}")

    with subtest("boot #2: the boot-time home router is up"):
        machine.wait_for_unit("home-router.service")
        machine.wait_for_unit("home-ap.service")

    with subtest("boot #2: NetworkManager auto-joins HomeNet with the provisioned profile"):
        machine.wait_until_succeeds(
            "iw dev wld0 link | grep -q 'SSID: HomeNet'", timeout=120
        )
        # Association is not a lease: this waits out DHCP. Generous for TCG, where
        # the old dhcpcd stack sat on the radio's carrier for 65s after association
        # (CI, while udev's event backlog from late-probing devices drained).
        machine.wait_until_succeeds(
            "ip -4 -o addr show wld0 | grep -q 192.168.77.", timeout=180
        )

    with subtest("boot #2, station mode: AP ports are firewalled even with listeners bound"):
        # Runs on boot #2 because station mode no longer exists on boot #1 (the
        # natural timer takes it to setup mode), and the port-80 listener would
        # collide with the portal there. The check firing mid-subtest is harmless
        # -- wld0 is associated, so it starts nothing.
        machine.succeed(
            "systemd-run --unit=fakeportal ${pkgs.python3}/bin/python3 "
            "-m http.server 80"
        )
        machine.succeed(
            "systemd-run --unit=fakedns ${pkgs.dnsmasq}/bin/dnsmasq -k "
            "--conf-file=/dev/null --no-resolv --no-hosts --port=53 "
            "--address=/#/192.0.2.1 --listen-address=192.168.99.1 --bind-interfaces"
        )
        # Prove the listeners are really there, so the firewall is the only thing
        # the phone's failures below can be blamed on. HTTP is probed live via lo
        # (trusted); DNS only via bound sockets, because on the real rpi config
        # the DoH module REJECTS machine-originated port-53 egress to anything
        # but localhost (the phone-side probes below are in a separate netns and
        # unaffected).
        machine.wait_until_succeeds("curl -s -o /dev/null http://192.168.99.1/")
        machine.wait_until_succeeds("ss -lnu | grep -q '192.168.99.1:53'")
        machine.succeed("ss -lnt | grep -q '192.168.99.1:53'")
        machine.fail(
            "ip netns exec phone curl -s --connect-timeout 3 -o /dev/null "
            "http://192.168.99.1/"
        )
        machine.fail("ip netns exec phone host -t A -W 2 foo.example 192.168.99.1")
        machine.fail("ip netns exec phone host -T -t A -W 2 foo.example 192.168.99.1")
        machine.succeed("systemctl stop fakeportal fakedns")

    with subtest("boot #2: natural timer fires associated -> no setup mode"):
        # Names the interface and the BSSID line the check read, so this proves the
        # verdict came from wld0's real association rather than from some other path.
        machine.wait_until_succeeds(
            "journalctl -u connectivity-fallback-check.service "
            "| grep -q 'wld0 associated (Connected to .*), nothing to do'",
            timeout=180,
        )
        machine.succeed(
            '[ "$(systemctl is-active connectivity-fallback-setup.service)" = inactive ]'
        )

    with subtest("boot #2: the portal saves open networks, replaces re-entered ones, reports failures"):
        # The deployed portal script once more, on a side port, so these submissions cost no
        # reboots: only `systemctl` is swapped (and `nmcli`, for the failure). The real portal
        # took the WPA2 path on boot #1.
        def start_portal(nmcli_bin):
            machine.succeed("rm -rf ${portalLog} && install -d ${portalLog}")
            machine.succeed(
                "systemd-run --collect --unit=portal-under-test --setenv=CF_PORT=8080 "
                f"--setenv=PATH=${fakeSystemctl}/bin:{nmcli_bin} ${portalExec}"
            )
            machine.wait_until_succeeds("curl -s -o /dev/null http://127.0.0.1:8080/")

        def submit(form, code):
            out = machine.succeed(
                f"curl -s -w '\\n%{{http_code}}' -X POST --data '{form}' http://127.0.0.1:8080/submit"
            )
            body, _, got = out.rpartition("\n")
            assert got == str(code), (form, got, body)

        start_portal("${realNmcli}/bin")

        # A blank password is an open network: a profile with no security at all, joined
        # automatically. Saved, then the reboot that ends every session.
        submit("ssid=OpenCafe&psk=", 200)
        fields = machine.succeed(
            "nmcli -g 802-11-wireless.ssid,connection.autoconnect connection show OpenCafe"
        ).split()
        assert fields == ["OpenCafe", "yes"], fields
        machine.fail(
            "grep -q '^\\[wifi-security\\]' /etc/NetworkManager/system-connections/OpenCafe.nmconnection"
        )
        machine.wait_until_succeeds("grep -qx 'systemctl reboot' ${portalLog}/systemctl.log", timeout=30)

        # Entered twice -- the first password was wrong: one profile, with the second one.
        submit("ssid=Twice&psk=firstpass1", 200)
        submit("ssid=Twice&psk=secondpass2", 200)
        names = machine.succeed("nmcli -g NAME connection show").split("\n")
        assert names.count("Twice") == 1, names
        # From the keyfile, as on boot #2 (`nmcli -s` can print an empty psk).
        psk = machine.succeed(
            "sed -n 's/^psk=//p' /etc/NetworkManager/system-connections/Twice.nmconnection"
        ).strip()
        assert psk == "secondpass2", psk

        # NetworkManager refusing the profile: an error page, and no reboot -- the session
        # stays up for another try.
        machine.succeed("systemctl stop portal-under-test")
        start_portal("${failingNmcli}/bin")
        submit("ssid=Broken&psk=brokenpass1", 500)
        machine.succeed("grep -q 'nmcli connection add .* con-name Broken' ${portalLog}/nmcli.log")
        # The reboot of a successful submit is 2s out; give it twice that to show up.
        machine.succeed("sleep 4; test ! -e ${portalLog}/systemctl.log")

        machine.succeed("systemctl stop portal-under-test")
        machine.succeed("nmcli connection delete OpenCafe Twice")

    with subtest("boot #2: home wifi dies -> setup re-opens the firewall; safety net reboots"):
        # Plant the marker (persistent disk) so boot #3 has no home wifi either.
        machine.succeed("install -D /dev/null ${noHomeRouter}")
        # Killing hostapd takes the association itself away, which is exactly the
        # signal the check now reads -- no stand-in service in between.
        machine.succeed("systemctl stop home-ap home-dhcp")
        machine.wait_until_succeeds("! iw dev wld0 link | grep -q 'SSID: HomeNet'")
        machine.succeed("systemctl start connectivity-fallback-check.service")
        machine.wait_for_unit("connectivity-fallback-setup.service")
        rules = machine.succeed("nft list chain inet nixos-fw input-allow")
        assert 'iifname "wld0" udp dport { 53, 67 } accept' in rules, rules
        # The setupTimeout (5min) systemd-run unit reboots the machine on its own.
        machine.wait_for_shutdown()

    with subtest("boot #3: self-heal loop re-enters setup mode with no help"):
        machine.start()
        machine.wait_for_unit("multi-user.target")
        machine.wait_until_succeeds(
            '[ "$(systemctl is-active connectivity-fallback-setup.service)" = active ]',
            timeout=240,
        )
  '';
}
