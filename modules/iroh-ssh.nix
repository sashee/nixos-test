{ config, lib, pkgs, irohPipe, ... }:

let
  cfg = config.common.irohSsh;

  secretPath = "${cfg.credentialDirectory}/iroh-secret";

  # Eval-time gate for the failsafe, same as connectivity-fallback: runtime
  # nft inserts only make sense when this host runs the nftables firewall.
  firewallManaged = config.networking.firewall.enable && config.networking.nftables.enable;

  # Marks the failsafe's runtime rule so open/close/monitoring all find it
  # unambiguously in `nft list chain inet nixos-fw input-allow`.
  failsafeComment = "iroh-ssh-failsafe";

  # Where the failsafe records the last time it held port 22 open (epoch
  # seconds). Read by modules/monitoring.nix's check_iroh_ssh so an engagement
  # that recovered between monitoring runs is still reported. Created via
  # StateDirectory on the failsafe unit.
  failsafeStateDir = "/var/lib/iroh-ssh-failsafe";

  # Started by the failsafe the first time in a boot that its probe gets sshd's banner through
  # the tunnel, for units that may only run once the operator could get in
  # (modules/crash-recovery.nix arms panic-on-oops from it).
  answeredTarget = "iroh-ssh-answered.target";

  # The canonical connect ticket: endpoint id only, no relay urls. Derived from
  # the secret alone (see iroh-pipe's src/bin/iroh-pipe-ticket.rs), so it is
  # exactly the ticket operators distribute -- which is why the failsafe probes
  # this and nothing else. Published by the listener itself (ExecStartPre below),
  # so it always names the endpoint the running listener answers on. Readable
  # only by root (the failsafe) and the listener's own user; nothing else needs
  # it, and `sudo cat` is how an operator reads it.
  ticketPath = "/run/iroh-ssh/ticket";

  ticketScript = pkgs.writeShellApplication {
    name = "iroh-ssh-publish-ticket";
    runtimeInputs = [ irohPipe pkgs.coreutils ];
    text = ''
      # Written atomically: the failsafe reads this on a timer and must never
      # observe a half-written ticket. The trap matters because the derivation
      # can fail (an unreadable or malformed credential) between mktemp and mv,
      # which would otherwise litter the runtime directory on every retry. A
      # failure leaves the previous ticket in place, which is the fail-safe
      # outcome: a stale ticket with nothing answering on it reads as down.
      # Mode is left at mktemp's 0600 -- see ticketPath above.
      tmp="$(mktemp '${ticketPath}.XXXXXX')"
      trap 'rm -f "$tmp"' EXIT
      iroh-pipe-ticket > "$tmp"
      mv -f "$tmp" '${ticketPath}'
    '';
  };

  failsafeScript = pkgs.writeShellApplication {
    name = "iroh-ssh-failsafe";
    runtimeInputs = [ irohPipe pkgs.nftables pkgs.coreutils pkgs.gnugrep pkgs.gnused config.systemd.package ];
    text = ''
      probe_interval=${toString cfg.failsafe.probeIntervalSeconds}
      recheck_interval=${toString cfg.failsafe.recheckIntervalSeconds}
      down=0

      # Liveness is a functional probe, not unit-state inspection: dial the
      # canonical ticket and expect sshd's banner back. Four bytes of "SSH-"
      # prove discovery, the QUIC handshake, the local forward, and sshd
      # answering — so a missing credential, a crash loop, a blocked relay,
      # unresolvable discovery, and a dead sshd all read as the same thing:
      # not ready. Nothing here depends on the listener's implementation at
      # all: the ticket is derived from the secret by unit wiring, never parsed
      # out of the listener's output, so the listener could be swapped for
      # stock dumbpipe unchanged.
      #
      # Probing the id-only ticket is the point, not an accident. It is what
      # operators hold, and it exercises discovery — the path a ticket with a
      # baked-in relay url would skip, hiding exactly the failure that leaves
      # a distributed ticket unresolvable.
      probe_ok() {
        # No file means the listener has not started with a provisioned
        # credential this boot, which correctly reads as not-ready.
        ticket="$(cat '${ticketPath}' 2>/dev/null || true)"
        [ -n "$ticket" ] || return 1
        # sshd speaks first, so nothing needs to be sent. head's early close
        # SIGPIPEs the connect tool — guard the pipeline; timeout bounds it.
        banner="$(timeout 15 iroh-pipe-connect "$ticket" </dev/null 2>/dev/null | head -c 4 || true)"
        [ "$banner" = "SSH-" ]
      }

      port_is_open() {
        # Capture instead of grep -q: an early-exit grep can SIGPIPE nft and
        # turn a found match into a non-zero pipeline under pipefail.
        [ -n "$(nft list chain inet nixos-fw input-allow | grep -F '${failsafeComment}' || true)" ]
      }

      record_engaged() {
        # Wall-clock on purpose (unlike the iteration-counted downtime below):
        # this timestamp only orders reports against monitoring's last run, it
        # never feeds the open/close decision. Refreshed on every down
        # iteration, not just on insert, so an engagement overlapping a
        # monitoring run still shows activity after that run's start and gets
        # reported by the next one.
        tmp="$(mktemp '${failsafeStateDir}/last-engaged.XXXXXX')"
        date +%s > "$tmp"
        # 0644, not mktemp's 0600: the measurement producer reports this as
        # `system.iroh_failsafe.last_engaged_seconds_ago` and runs as a DynamicUser. The file is
        # one unix timestamp, so there is nothing here to keep from it.
        chmod 0644 "$tmp"
        mv -f "$tmp" '${failsafeStateDir}/last-engaged'
      }

      open_port() {
        record_engaged
        if ! port_is_open; then
          nft insert rule inet nixos-fw input-allow tcp dport 22 accept comment '"${failsafeComment}"'
          echo "iroh-ssh tunnel not answering for $down seconds: opened port 22"
        fi
      }

      close_port() {
        # Delete by handle; `nft -a` prints one rule per line with its handle.
        nft -a list chain inet nixos-fw input-allow \
          | sed -En 's/.*comment "${failsafeComment}".*# handle ([0-9]+)$/\1/p' \
          | while read -r handle; do
              nft delete rule inet nixos-fw input-allow handle "$handle"
              echo "iroh-ssh tunnel answering: closed port 22"
            done
      }

      # Only the first answer of the boot starts it: starting an active target again would pull
      # in again whatever among the units it wants has been stopped since. A failure is logged
      # rather than fatal, so it cannot take the failsafe down with it.
      mark_answered() {
        if ! systemctl is-active --quiet ${answeredTarget}; then
          systemctl start --no-block ${answeredTarget} \
            || echo "iroh-ssh tunnel answering, but starting ${answeredTarget} failed"
        fi
      }

      # Two-rate loop: while probes succeed there is one iroh connection per
      # probe_interval (hourly by default); a failure switches to the fast
      # recheck_interval so the delaySeconds window is actually measurable
      # and a recovered tunnel closes port 22 promptly. The first probe runs
      # right away, so a credential-less boot (a missing ticket file, no
      # traffic) opens port 22 delaySeconds after boot, not an hour later.
      # Counting iterations is monotonic by construction: wall-clock jumps
      # (NTP, tests warping `date -s`) must not trip the failsafe early, so
      # no `date` arithmetic here.
      while true; do
        if probe_ok; then
          down=0
          close_port
          mark_answered
          sleep "$probe_interval"
        else
          down=$((down + recheck_interval))
          if [ "$down" -ge ${toString cfg.failsafe.delaySeconds} ]; then
            # Re-checked every recheck while down: a firewall reload
            # atomically replaces the nixos-fw table, silently dropping the
            # runtime rule.
            open_port
          fi
          sleep "$recheck_interval"
        fi
      done
    '';
  };
in
{
  options.common.irohSsh = {
    enable = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = "Whether to expose the local sshd over an iroh tunnel.";
    };

    credentialDirectory = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      description = ''
        Directory containing the systemd-creds-encrypted iroh secret key.
        Required when enabled; left unset so a host cannot silently forget it.

        Rotate by pointing this at a *new* directory rather than overwriting the
        blob in place (docs/rpi5-rescue.md): the switch is then a reviewable
        config change that restarts the listener as a side effect, the old
        credential stays on disk, and reverting the commit converges the host
        back to the identity whose ticket the operator still holds.
      '';
    };

    failsafe = {
      enable = lib.mkOption {
        type = lib.types.bool;
        default = true;
        description = ''
          Open firewall port 22 while the iroh tunnel has not been ready for
          delaySeconds (missing credential, crash loop, unreachable relay), so
          the operator can still ssh in over the local network and repair
          remote management; close it again as soon as the tunnel is ready.
          Only active when this host runs the nftables firewall.

          Readiness is measured on the operator's own connect path: the
          canonical id-only ticket, dialed through endpoint-id discovery. iroh
          runs discovery two ways at once and takes whichever answers: a DNS TXT
          lookup of `_iroh.<id>.dns.iroh.link`, and an HTTPS fetch of the signed
          record from the pkarr relay at dns.iroh.link that the listener
          publishes to. A discovery outage reads as not-ready only when both
          fail -- correctly, since a distributed ticket is unresolvable then for
          every client built on this binary too. So the failsafe is fate-shared
          with dns.iroh.link, but no longer with cached negative answers for the
          endpoint's `_iroh` name (see delaySeconds); the HTTPS path still
          resolves dns.iroh.link itself through the system resolver. A client
          that only does DNS discovery (anything on iroh 1.0.2 or older, which
          fetched over HTTPS only in browsers) can still fail while this reads
          ready.
        '';
      };

      delaySeconds = lib.mkOption {
        type = lib.types.ints.positive;
        default = 900;
        description = ''
          Continuous not-ready seconds before port 22 is opened. Must exceed
          the self-healing window of a lost relay race at boot: a relay-less
          ticket makes probes depend on endpoint-id discovery, which cannot
          succeed until the listener has published its record.

          That window used to include a resolver's negative cache. The probe
          queried the endpoint's `_iroh.*.dns.iroh.link` name before the
          listener had published and got NXDOMAIN, which dnscrypt-proxy then
          served from its cache for 600s (its `cache_neg_max_ttl` default)
          however often the probe rechecked: time-to-publish plus 600s, ~660s
          observed (an ~11 min outage on the rpi5, 2026-07-18), which is what
          this 900s default was sized against. Since this binary moved off iroh
          1.0.2 (1.0.3 extended HTTPS discovery past browsers) the probe also
          fetches the record over HTTPS from the pkarr relay the listener
          publishes to, with no cache of the record in between, so discovery
          recovers as soon as the publish lands and the budget is
          time-to-publish alone. 900s is therefore generous rather than tight.
          Lower it only after measuring time-to-publish on the slowest host,
          under boot load.
        '';
      };

      probeIntervalSeconds = lib.mkOption {
        type = lib.types.ints.positive;
        default = 3600;
        description = ''
          Seconds between tunnel probes while the last probe succeeded. Each
          probe dials the host's own listener over iroh with an ephemeral
          key, so this is the steady-state relay traffic cadence.
        '';
      };

      recheckIntervalSeconds = lib.mkOption {
        type = lib.types.ints.positive;
        default = 30;
        description = ''
          Seconds between probes after a failure: measures the delaySeconds
          window, and bounds how quickly an engaged failsafe closes port 22
          once the tunnel answers again.
        '';
      };
    };

  };

  config = lib.mkIf cfg.enable {
    assertions = [
      {
        assertion = cfg.credentialDirectory != null;
        message = "common.irohSsh.credentialDirectory must be set when the iroh SSH tunnel is enabled (or set common.irohSsh.enable = false).";
      }
    ];

    # Access is via the tunnel; port 22 stays closed in the default-deny firewall.
    services.openssh.enable = lib.mkDefault true;
    services.openssh.openFirewall = lib.mkDefault false;

    # For the client side (`iroh-pipe-connect` in an ssh ProxyCommand) and for
    # generating the key (`iroh-pipe-generate-secret`).
    environment.systemPackages = [ irohPipe ];

    systemd.services.iroh-ssh = {
      description = "SSH reachability over iroh";
      wantedBy = [ "multi-user.target" ];
      wants = [ "network-online.target" ];
      after = [ "network-online.target" ];
      # Skip (instead of crash-loop) until the operator provisions the blob.
      unitConfig.ConditionPathExists = [ secretPath ];
      serviceConfig = {
        # The listener reads the key from $CREDENTIALS_DIRECTORY/iroh-secret,
        # which systemd populates from the encrypted blob below, and forwards to
        # the local sshd -- port 22, the one the failsafe below opens. The
        # (public) connect ticket lands in the journal; the secret never touches argv.
        ExecStart = "${lib.getExe' irohPipe "iroh-pipe-listen-tcp"} 127.0.0.1:22";
        # Publish the canonical ticket the failsafe probes. Deliberately part of
        # *this* unit rather than a service of its own: it then derives the
        # ticket from the very credential the listener is about to load, so the
        # two can never name different endpoint ids. A blob written without a
        # restart therefore leaves the ticket matching the running listener and
        # the probe keeps succeeding -- rotation moves both or neither, which is
        # what makes a half-finished rotation harmless instead of pinning port 22
        # open forever against a healthy tunnel.
        #
        # ExecStartPre, so the ticket exists before the endpoint binds or waits
        # on a relay: a freshly provisioned host is probeable at once and a lost
        # relay race at boot cannot change what gets probed. The derivation is
        # offline by construction (a pure function of the key, no reactor -- see
        # iroh-pipe-ticket.rs), so nothing here needs the network.
        ExecStartPre = lib.getExe ticketScript;
        # RuntimeDirectoryPreserve keeps the ticket readable while the listener
        # is down, which is exactly when an operator is sshed in over the
        # failsafe's port-22 opening wanting to read it. Note that preserve plus
        # DynamicUser makes systemd put the real directory at
        # /run/private/iroh-ssh behind a 0700 root:root gate, with
        # /run/iroh-ssh a symlink into it -- so the ticket is root-only however
        # the mode below is set, and RuntimeDirectoryMode is belt-and-braces.
        # This unit's UMask=0077 leaves the file itself at 0600.
        RuntimeDirectory = "iroh-ssh";
        RuntimeDirectoryMode = "0700";
        RuntimeDirectoryPreserve = "yes";
        # Remote-access lifeline: come back even after a clean exit.
        Restart = "always";
        RestartSec = 5;
        # The key is a systemd-creds-encrypted blob on disk (create with
        # `systemd-creds encrypt --name=iroh-secret …`); systemd decrypts it
        # into $CREDENTIALS_DIRECTORY at runtime. Encrypted at rest; never in git/the store.
        LoadCredentialEncrypted = [ "iroh-secret:${secretPath}" ];
        DynamicUser = true;
        NoNewPrivileges = true;
        CapabilityBoundingSet = "";
        SystemCallFilter = [ "@system-service" "~@resources" ];
        SystemCallArchitectures = "native";
        MemoryDenyWriteExecute = true;
        ProcSubset = "pid";
        # AF_NETLINK: iroh's network monitor watches route/interface changes.
        # AF_UNIX: glibc NSS lookups go through the nscd socket on NixOS.
        RestrictAddressFamilies = [ "AF_INET" "AF_INET6" "AF_NETLINK" "AF_UNIX" ];
        ProtectSystem = "strict";
        ProtectHome = true;
        PrivateTmp = true;
        PrivateDevices = true;
        ProtectKernelTunables = true;
        ProtectKernelModules = true;
        ProtectKernelLogs = true;
        ProtectControlGroups = true;
        ProtectClock = true;
        ProtectHostname = true;
        ProtectProc = "invisible";
        RestrictNamespaces = true;
        RestrictRealtime = true;
        RestrictSUIDSGID = true;
        LockPersonality = true;
        RemoveIPC = true;
        KeyringMode = "private";
        UMask = "0077";
      };
    };

    # Failsafe: while the tunnel is not ready, the host would be unreachable
    # for exactly the repairs that need it, so after delaySeconds of downtime
    # port 22 opens to the local network (sshd itself is key-only) and closes
    # the moment the tunnel is ready again. Runs as root (nft needs
    # CAP_NET_ADMIN); ordered after nftables.service because the nixos-fw
    # table must exist before rules can be inserted (see connectivity-fallback
    # for the full rationale on both the ordering and why the rule must live
    # in nixos-fw's own input-allow chain).
    systemd.services.iroh-ssh-failsafe = lib.mkIf (cfg.failsafe.enable && firewallManaged) {
      description = "Open firewall port 22 while the iroh SSH tunnel is down";
      wantedBy = [ "multi-user.target" ];
      # Deliberately *not* ordered after iroh-ssh.service, even though that is
      # what publishes the ticket this probes: the listener waits for
      # network-online.target, and the failsafe is the one thing that must run
      # when networking is broken. A missing ticket already reads as not-ready,
      # and at recheckIntervalSeconds against delaySeconds a few early failed
      # probes at boot cost nothing.
      after = [ "nftables.service" ];
      serviceConfig = {
        ExecStart = lib.getExe failsafeScript;
        Restart = "always";
        RestartSec = 5;
        StateDirectory = "iroh-ssh-failsafe";
      };
    };
    systemd.targets.${lib.removeSuffix ".target" answeredTarget} = lib.mkIf (cfg.failsafe.enable && firewallManaged) {
      description = "SSH answered through the iroh tunnel";
    };
  };
}
