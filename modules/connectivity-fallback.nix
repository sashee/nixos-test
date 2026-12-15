{ config, lib, pkgs, ... }:

let
  cfg = config.common.connectivityFallback;

  # How long the check spends deciding, in seconds: the first sample is taken
  # immediately, so only the gaps between samples cost time.
  associationWindow = (cfg.association.samples - 1) * cfg.association.intervalSeconds;

  # Whether this host runs the nftables-backed NixOS firewall whose nixos-fw
  # table the setup script must open the AP service ports in.
  firewallManaged = config.networking.firewall.enable && config.networking.nftables.enable;

  apProfileName = cfg.ap.ssid;
  # NetworkManager's runtime profile directory: an in-memory profile, gone at the reboot
  # that ends every setup session, so the AP can never come up on its own.
  apProfileDir = "/run/NetworkManager/system-connections";
  apProfilePath = "${apProfileDir}/${apProfileName}.nmconnection";

  gatewayCidr = "${cfg.subnet.gateway}/${toString cfg.subnet.prefix}";

  # NetworkManager AP profile. WPA2 with passphrase == SSID ("open in practice": the password
  # is the visible network name), pinned to a legal 2.4GHz channel at 20MHz. Found on the
  # rpi5 brcmfmac under iwd: auto channel selection picks regulatory-restricted channels the
  # firmware rejects (START_AP -52), so the channel MUST be pinned; and a 40MHz width is
  # rejected too (chspec ch8/40MHz -> -52), hence channel-width=20 (MHz). The gateway address
  # is static and NetworkManager runs no DHCP of its own (no "shared" method): the module's
  # dnsmasq serves DHCP and the wildcard DNS the captive portal needs. No interface-name: the
  # radio's name is udev's to give (it went wlan0 -> wld0 on the Pi once iwd's link file was
  # gone), so NetworkManager picks a wifi device that can host the AP, and the setup script asks
  # it which one.
  apProfile = pkgs.writeText "${apProfileName}.nmconnection" ''
    [connection]
    id=${apProfileName}
    type=wifi
    autoconnect=false

    [wifi]
    mode=ap
    ssid=${cfg.ap.ssid}
    band=bg
    channel=${toString cfg.ap.channel}
    channel-width=20

    [wifi-security]
    key-mgmt=wpa-psk
    psk=${cfg.ap.ssid}
    proto=rsn
    pairwise=ccmp
    group=ccmp

    [ipv4]
    method=manual
    address1=${gatewayCidr}

    [ipv6]
    method=disabled
  '';

  leaseFile = "/run/connectivity-fallback-dnsmasq/dnsmasq.leases";

  # Bound to the gateway address rather than to an interface name: only the AP interface carries
  # that address, and only once the AP is up (the setup script starts dnsmasq after that), so
  # this needs no name and the unit keeps one fixed name for system-metrics to follow.
  dnsmasqConf = pkgs.writeText "connectivity-fallback-dnsmasq.conf" ''
    listen-address=${cfg.subnet.gateway}
    bind-interfaces
    except-interface=lo
    dhcp-authoritative
    dhcp-leasefile=${leaseFile}
    dhcp-range=${cfg.subnet.poolFrom},${cfg.subnet.poolTo},${cfg.subnet.netmask},${cfg.subnet.leaseTime}
    dhcp-option=option:router,${cfg.subnet.gateway}
    dhcp-option=option:dns-server,${cfg.subnet.gateway}
    address=/#/${cfg.subnet.gateway}
    no-resolv
    no-hosts
  '';

  portalPy = pkgs.writeText "connectivity-fallback-portal.py" ''
    import os, html, subprocess, threading, http.server, urllib.parse

    GATEWAY = os.environ.get("CF_GATEWAY", "10.42.0.1")
    PORT = int(os.environ.get("CF_PORT", "80"))
    TITLE = os.environ.get("CF_TITLE", "Wi-Fi setup")

    PAGE = """<!doctype html><html><head><meta name=viewport content="width=device-width,initial-scale=1"><title>%s</title></head><body style="font-family:sans-serif;max-width:28rem;margin:2rem auto;padding:0 1rem">%s</body></html>"""

    FORM = """<h1>%s</h1><p>Enter the Wi-Fi network for this device to join.</p><form method=POST action="/submit"><p><label>Network name (SSID)<br><input name=ssid required style="width:100%%;padding:.5rem"></label></p><p><label>Password<br><input name=psk type=password style="width:100%%;padding:.5rem" placeholder="leave blank for open network"></label></p><p><button type=submit style="padding:.6rem 1.2rem">Connect and reboot</button></p></form>"""

    def write_credentials(ssid, psk):
        # A saved NetworkManager profile (/etc/NetworkManager/system-connections), written by
        # nmcli, which owns the keyfile format and its escaping. One profile per SSID: an
        # earlier one under the same name goes first, so re-entering a password replaces a
        # wrong one instead of leaving NetworkManager two to choose from.
        subprocess.run(["nmcli", "connection", "delete", "id", ssid], capture_output=True)
        cmd = ["nmcli", "connection", "add", "type", "wifi", "con-name", ssid, "ssid", ssid,
               "connection.autoconnect", "yes"]
        if psk:
            cmd += ["wifi-sec.key-mgmt", "wpa-psk", "wifi-sec.psk", psk]
        subprocess.run(cmd, check=True, capture_output=True)

    def reboot_soon():
        subprocess.run(["systemctl", "reboot"], check=False)

    class H(http.server.BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"
        def log_message(self, *a):
            return
        def _send(self, code, body, headers=None):
            data = body.encode("utf-8")
            self.send_response(code)
            self.send_header("Content-Type", "text/html; charset=utf-8")
            self.send_header("Content-Length", str(len(data)))
            if headers:
                for k, v in headers.items():
                    self.send_header(k, v)
            self.end_headers()
            self.wfile.write(data)
        def do_GET(self):
            path = urllib.parse.urlparse(self.path).path
            if path == "/":
                self._send(200, PAGE % (TITLE, FORM % TITLE))
            else:
                self._send(302, "", {"Location": "http://" + GATEWAY + "/"})
        def do_POST(self):
            length = int(self.headers.get("Content-Length", "0"))
            raw = self.rfile.read(length).decode("utf-8")
            form = urllib.parse.parse_qs(raw)
            ssid = form.get("ssid", [""])[0].strip()
            psk = form.get("psk", [""])[0]
            if not (1 <= len(ssid.encode("utf-8")) <= 32):
                self._send(400, PAGE % (TITLE, "<p>Invalid SSID (1..32 bytes).</p>"))
                return
            if psk and not (8 <= len(psk) <= 63):
                self._send(400, PAGE % (TITLE, "<p>Invalid password (8..63 chars, or blank).</p>"))
                return
            try:
                write_credentials(ssid, psk)
            except subprocess.CalledProcessError:
                self._send(500, PAGE % (TITLE, "<p>Could not save the network.</p>"))
                return
            body = "<h1>Saved</h1><p>Connecting to <b>" + html.escape(ssid) + "</b> and rebooting. If it cannot join, this setup network reappears shortly.</p>"
            self._send(200, PAGE % (TITLE, body))
            try:
                self.wfile.flush()
            except Exception:
                pass
            threading.Timer(2.0, reboot_soon).start()

    http.server.ThreadingHTTPServer(("", PORT), H).serve_forever()
  '';

  setupScript = pkgs.writeShellApplication {
    name = "connectivity-fallback-setup";
    runtimeInputs = [ cfg.tools.networkmanager cfg.tools.iw cfg.tools.systemd cfg.tools.coreutils ]
      ++ lib.optional firewallManaged cfg.tools.nftables;
    text = ''
      set -x
      # Safety net first: reboot after the timeout, so a transient outage self-heals and known
      # networks are retried on the fresh boot. Armed before anything below that can fail --
      # the script stops at the first failing step, and the check runs once per boot, so a
      # session that failed to raise its AP without a reboot armed would leave the host with
      # neither an AP nor a way back until something else rebooted it.
      systemd-run --on-active=${cfg.setupTimeout} --unit=connectivity-fallback-reboot ${cfg.tools.systemd}/bin/systemctl reboot
      # Regulatory domain: required so the firmware permits beaconing in AP mode. It is already
      # the global domain from boot (modules/wifi.nix); set again in case something reset it.
      iw reg set ${config.common.wifi.regulatoryCountry} || true
      # Materialize the AP profile (regenerated from the store) and bring it up: the radio
      # leaves station mode and starts the WPA2 (open-in-practice) AP with the gateway
      # address on it. `up` returns once the AP is running, so dnsmasq below binds to an
      # interface that already has its address.
      #
      # `reload`, not `load <file>`: nixpkgs builds NetworkManager with its runtime dir at
      # /var/run/NetworkManager, and `load` compares path strings, so it rejects the /run
      # spelling of that same directory ("no settings plugin could load"). A reload rescans
      # the directory itself.
      install -d -m 0700 ${apProfileDir}
      install -m 0600 ${apProfile} ${apProfilePath}
      nmcli connection reload
      nmcli --wait 60 connection up id ${lib.escapeShellArg apProfileName}
      # The profile names no interface, so NetworkManager chose the radio; ask it which. Empty
      # would mean the AP is not up after all, and the firewall openings below need the name.
      iface="$(nmcli -g GENERAL.DEVICES connection show id ${lib.escapeShellArg apProfileName})"
      test -n "$iface"
      echo "connectivity-fallback: setup AP up on $iface"
      ${lib.optionalString firewallManaged ''
        # Open the AP service ports (DNS, DHCP, portal) on the AP interface for this setup
        # session only, so they stay closed in normal (station-mode) operation. The rules must
        # go into the NixOS firewall's own input-allow chain: an accept in a separate nftables
        # table would not bypass its drop policy (every hook chain sees the packet; any drop
        # wins). Emitted only when this host runs the nftables firewall (eval-time gate); the
        # unit is also ordered After=nftables.service, because a mid-boot trigger can otherwise
        # run before the nixos-fw table exists -- a runtime existence check would silently skip
        # the openings and leave the portal unreachable for the whole session (seen on a slow
        # TCG boot in CI). If nft fails here, the unit fails loudly instead. No teardown is
        # needed: every setup session ends in a reboot (portal submit or the setupTimeout
        # safety net above), and runtime rules do not survive it. Caveat: a firewall reload
        # mid-setup wipes them for the rest of the session.
        nft insert rule inet nixos-fw input-allow iifname "$iface" udp dport "{ 53, 67 }" accept
        nft insert rule inet nixos-fw input-allow iifname "$iface" tcp dport "{ 53, ${toString cfg.portal.listenPort} }" accept
      ''}
      # Bring up DHCP/DNS and the captive portal (started explicitly, ordering owned here).
      systemctl start --no-block connectivity-fallback-dnsmasq.service
      systemctl start --no-block connectivity-fallback-portal.service
    '';
  };

  checkScript = pkgs.writeShellApplication {
    name = "connectivity-fallback-check";
    runtimeInputs = [ cfg.tools.iw cfg.tools.systemd cfg.tools.coreutils ];
    text = ''
      # Decide on LOCAL wifi association state, and on nothing else.
      #
      # The only thing setup mode can repair is missing or wrong credentials, so
      # "not associated to any network" is the only condition it should react to.
      # Reachability of anything beyond the AP is deliberately NOT consulted: an ISP
      # outage, a blocked upstream or a rebooting router are all indistinguishable from
      # working wifi as far as this module's remedy is concerned, and treating them as
      # failures makes a healthy machine tear down its own network. On 2026-07-27 that
      # cost ~16 hours: the check probed a third-party HTTP canary
      # (detectportal.firefox.com), Mozilla moved it to another CDN, the address pinned
      # in lib/captive-portals.txt went stale, and the box rebooted every 15m23s while
      # its internet worked the whole time. Widening the probe to several DoH upstreams
      # narrowed that blast radius but kept the shape of the bug: the verdict still hung
      # on remote state that can rot. Association state cannot. It is read straight from
      # the kernel and needs no DNS, no TLS and no egress.
      #
      # `iw` (nl80211) rather than `nmcli`: the kernel's view does not depend on
      # NetworkManager's D-Bus being up, and a wedged wifi manager is precisely a moment we
      # must not misread.
      #
      # Every wifi interface counts, by whatever name it has: the names are udev's to give
      # (the Pi's radio went wlan0 -> wld0 when iwd's link file went away, and a USB radio
      # adds another), so they are listed from the kernel rather than configured.
      samples=${toString cfg.association.samples}
      interval=${toString cfg.association.intervalSeconds}
      # Held in a variable rather than written as $'\n' inline: bash does not reliably
      # apply ANSI-C quoting to the pattern of ''${var%%pat} inside double quotes.
      nl=$'\n'

      # Setup mode needs a radio to beacon on. With none at all (no wifi interface, nl80211
      # unusable, or every radio failing to answer) entering it cannot help -- it would only
      # reboot the host every bootGrace+setupTimeout, which is the failure mode this module
      # keeps re-learning. Fail safe: stay put, loudly.
      no_radio() {
        echo "connectivity-fallback: $1; NOT entering setup mode"
        exit 0
      }

      # Sampled rather than read once. Association flaps -- a roam, a scan, a driver
      # hiccup -- and a single unlucky reading at the OnBootSec deadline would otherwise
      # cost an AP and a reboot. Any one association, on any interface, anywhere in the
      # window means connected. Listed afresh each sample, so a radio that comes or goes
      # mid-window is judged as it is.
      for i in $(seq 1 "$samples"); do
        dev="$(iw dev 2>&1)" || no_radio "cannot list wifi interfaces ($dev)"
        ifaces=()
        while read -r key name _; do
          if [ "$key" = Interface ]; then ifaces+=("$name"); fi
        done <<< "$dev"
        [ "''${#ifaces[@]}" -gt 0 ] || no_radio "no wifi interface"

        queried=0
        for iface in "''${ifaces[@]}"; do
          if ! link="$(iw dev "$iface" link 2>&1)"; then
            echo "connectivity-fallback: cannot query $iface ($link)"
            continue
          fi
          queried=$((queried + 1))
          case "$link" in
            "Connected to "*)
              # First line only: `iw ... link` follows it with SSID/freq/signal detail,
              # and the journal line these tests grep for has to be a single line.
              echo "connectivity-fallback: $iface associated (''${link%%"$nl"*}), nothing to do"
              exit 0
              ;;
          esac
        done
        [ "$queried" -gt 0 ] || no_radio "no wifi interface answers"

        echo "connectivity-fallback: not associated on ''${ifaces[*]} (sample $i/$samples)"
        [ "$i" = "$samples" ] || sleep "$interval"
      done

      echo "connectivity-fallback: no wifi interface associated for ${toString associationWindow}s; entering setup mode"
      systemctl start --no-block connectivity-fallback-setup.service
    '';
  };
in
{
  # The radio stack this module drives: NetworkManager, and the regulatory domain the setup
  # script re-applies before beaconing (common.wifi.regulatoryCountry).
  imports = [ ./wifi.nix ];

  options.common.connectivityFallback = {
    enable = lib.mkEnableOption "WiFi connectivity fallback captive-portal provisioning";

    ap = {
      ssid = lib.mkOption {
        type = lib.types.str;
        default = "${config.networking.hostName}-setup";
        description = "Setup AP SSID. Reused verbatim as the WPA2 passphrase.";
      };
      channel = lib.mkOption {
        type = lib.types.ints.between 1 11;
        default = 6;
        description = "2.4GHz AP channel. Must be pinned (auto-select fails on brcmfmac).";
      };
    };

    subnet = {
      gateway = lib.mkOption { type = lib.types.str; default = "10.42.0.1"; description = "AP gateway/portal IP."; };
      prefix = lib.mkOption { type = lib.types.ints.between 8 30; default = 24; description = "AP subnet prefix length."; };
      netmask = lib.mkOption { type = lib.types.str; default = "255.255.255.0"; description = "AP subnet netmask (for dnsmasq)."; };
      poolFrom = lib.mkOption { type = lib.types.str; default = "10.42.0.10"; description = "DHCP pool start."; };
      poolTo = lib.mkOption { type = lib.types.str; default = "10.42.0.100"; description = "DHCP pool end."; };
      leaseTime = lib.mkOption { type = lib.types.str; default = "1h"; description = "DHCP lease time."; };
    };

    bootGrace = lib.mkOption {
      type = lib.types.str;
      default = "5min";
      description = "Delay after boot before the connectivity check runs (OnBootSec).";
    };

    setupTimeout = lib.mkOption {
      type = lib.types.str;
      default = "10min";
      description = "How long setup mode stays up before an automatic reboot.";
    };

    portal = {
      listenPort = lib.mkOption { type = lib.types.port; default = 80; description = "Captive-portal HTTP port."; };
      title = lib.mkOption { type = lib.types.str; default = "Wi-Fi setup"; description = "Portal page title."; };
    };

    association = {
      samples = lib.mkOption {
        type = lib.types.ints.positive;
        default = 6;
        description = ''
          How many times the check reads the interface's association state before
          concluding the device is not on a network. Any single association ends the
          check as connected.

          More than one because association flaps: a roam, a background scan or a driver
          hiccup can make a momentary reading say "not connected" on a host that is fine,
          and the price of believing it is an AP plus a reboot. The default spends 50s
          (see intervalSeconds) deciding -- roughly what the old DoH probe loop occupied,
          so the surrounding timer budget is unchanged.
        '';
      };

      intervalSeconds = lib.mkOption {
        type = lib.types.ints.positive;
        default = 10;
        description = ''
          Delay between association samples. The check's worst-case duration is
          (samples - 1) x this, and TimeoutStartSec on the check service is derived from
          it, so the two cannot drift apart.
        '';
      };
    };

    tools = {
      networkmanager = lib.mkOption {
        type = lib.types.package;
        default = config.networking.networkmanager.package;
        defaultText = lib.literalExpression "config.networking.networkmanager.package";
        description = "Provides `nmcli`, from the NetworkManager the host runs.";
      };
      iw = lib.mkPackageOption pkgs "iw" { };
      dnsmasq = lib.mkPackageOption pkgs "dnsmasq" { };
      python3 = lib.mkPackageOption pkgs "python3" { };
      nftables = lib.mkPackageOption pkgs "nftables" { };
      coreutils = lib.mkPackageOption pkgs "coreutils" { };
      systemd = lib.mkPackageOption pkgs "systemd" { };
    };
  };

  config = lib.mkIf cfg.enable {
    assertions = [
      { assertion = config.networking.networkmanager.enable;
        message = "common.connectivityFallback drives the radio through NetworkManager; enable it."; }
      { assertion = builtins.stringLength cfg.ap.ssid >= 8;
        message = "common.connectivityFallback.ap.ssid must be >= 8 chars (reused as WPA2 passphrase)."; }
    ];

    environment.systemPackages = [ cfg.tools.iw ];

    # No static firewall openings: the setup script inserts session-scoped accepts for
    # the AP service ports into the running nixos-fw ruleset, so in normal (station
    # mode) operation the ports are closed like everything else.

    systemd.services.connectivity-fallback-check = {
      description = "Check WiFi association; enter WiFi setup mode if not associated";
      # Ordered after NetworkManager like the setup service below, for a narrower reason:
      # OnBootSec is monotonic from KERNEL boot, so it does not wait for userspace. On a boot
      # slow enough that NetworkManager has not started by bootGrace, the check would
      # otherwise sample a radio nobody is managing, read "not associated" every time, and
      # raise the AP on a host that would have joined a network seconds later. `After=` only
      # (no Wants=), so this cannot pull NetworkManager into a transaction that does not
      # already have it -- which is what keeps the timing test working, where it is
      # deliberately left unwanted.
      after = [ "NetworkManager.service" ];
      serviceConfig = {
        Type = "oneshot";
        ExecStart = lib.getExe checkScript;
        # Explicit rather than inheriting DefaultTimeoutStartSec (90s), because the
        # consequence of hitting it is silent: the sampling loop would be killed before
        # `systemctl start ... setup.service`, so a host with no wifi would never raise
        # the setup AP. Derived from the sampling window rather than hardcoded, so
        # raising association.samples cannot quietly push the loop past the ceiling.
        TimeoutStartSec = "${toString (associationWindow + 30)}s";
      };
    };

    systemd.timers.connectivity-fallback-check = {
      wantedBy = [ "timers.target" ];
      timerConfig = { OnBootSec = cfg.bootGrace; AccuracySec = "1s"; Unit = "connectivity-fallback-check.service"; };
    };

    # Started only by the check service; never wanted by a boot target. Ordered after
    # NetworkManager (the script drives it via nmcli) and after the firewall (the
    # nixos-fw table must exist for the port openings), so a trigger that lands
    # mid-boot (slow boot + short bootGrace) waits instead of racing either.
    systemd.services.connectivity-fallback-setup = {
      description = "WiFi setup mode: AP + captive portal";
      after = [ "NetworkManager.service" ] ++ lib.optional firewallManaged "nftables.service";
      serviceConfig = { Type = "oneshot"; RemainAfterExit = true; ExecStart = lib.getExe setupScript; };
    };

    systemd.services.connectivity-fallback-dnsmasq = {
      description = "DHCP + wildcard DNS for the WiFi setup AP";
      serviceConfig = {
        RuntimeDirectory = "connectivity-fallback-dnsmasq";
        ExecStart = "${cfg.tools.dnsmasq}/bin/dnsmasq -k --conf-file=${dnsmasqConf}";
        Restart = "on-failure";
      };
    };

    systemd.services.connectivity-fallback-portal = {
      description = "Captive portal web server for WiFi setup";
      path = [ cfg.tools.systemd cfg.tools.networkmanager ];
      environment = {
        CF_GATEWAY = cfg.subnet.gateway;
        CF_PORT = toString cfg.portal.listenPort;
        CF_TITLE = cfg.portal.title;
      };
      serviceConfig = {
        ExecStart = "${cfg.tools.python3}/bin/python3 ${portalPy}";
        Restart = "on-failure";
      };
    };
  };
}
