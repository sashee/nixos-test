{ nixpkgs, pkgs, commonDesktopModule, stateVersion }:

let
  resticLib = import ../lib/restic.nix { lib = nixpkgs.lib; };
  nixpkgsDate = nixpkgs.lastModifiedDate;
  testClockDate = "${builtins.substring 0 4 nixpkgsDate}-${builtins.substring 4 2 nixpkgsDate}-${builtins.substring 6 2 nixpkgsDate}";
  testClockBase = "${testClockDate}T23:00:00";

  pruneOpts = [ "--keep-last 1" ];
  # kvmclock is an x86-only CPU property: on aarch64 qemu exits at startup with
  # "Property 'host-arm-cpu.kvmclock' not found", and -cpu host needs KVM, which
  # the CI arm64 runner lacks (TCG). ARM guests keep the default CPU model;
  # date -s clock jumps work there without disabling a paravirt clock.
  cpuTuning = nixpkgs.lib.optionals pkgs.stdenv.hostPlatform.isx86_64 [
    "-cpu"
    "host,kvmclock=off"
  ];

  # Keeps a unit waiting, before its own work, for as long as the file exists.
  holdWhile = file: pkgs.writeShellScript "hold-while" ''
    while [ -e ${file} ]; do ${pkgs.coreutils}/bin/sleep 0.2; done
  '';

  # An HTTPS REST backend signed by a test CA that the client trusts only through the system CA
  # store (security.pki.certificateFiles) -- the bundle the unit's SSL_CERT_FILE points at.
  tlsCert = import ./test-cert.nix { inherit pkgs; } { name = "restic-backend"; sans = [ "restic-backend" ]; };

  # Runs inside the backup's Landlock sandbox -- through the module's own launcher, as an extra
  # ExecStartPre -- and fails the unit on any breach of spec/features/backups.md's hardening: only
  # what the phase needs is readable, nothing is writable but the unit's own directories. Checked
  # from the inside because a sandbox can be weaker than its configuration reads, and no
  # config-shape assertion would notice. Not every denial is Landlock's alone: in the repository
  # phase, which drops CAP_DAC_READ_SEARCH, file permissions deny the root-only paths too, and no
  # phase may write / or the backup paths anyway. Landlock is what denies the world-readable file
  # outside the backup paths (and in the repository phase the one inside), /proc, listing /,
  # writes to the runtime directory and /var/tmp, and, in the backup phase, every read.
  sandboxProbe = phase: pkgs.writeShellScript "restic-sandbox-probe-${phase}" ''
    export PATH=${nixpkgs.lib.makeBinPath [ pkgs.coreutils pkgs.util-linux ]}
    fail() { echo "sandbox probe (${phase}): $*"; exit 1; }
    # Never into /dev/null: it is outside the sandbox, so the redirect would fail before the
    # command ran, and pass for a denial.
    quiet() { "$@" > /tmp/sandbox-probe-out 2>&1; }
    for path in /etc/shadow /var/lib/systemd/credential.secret /etc/credentials/restic/sandbox/repository /root/sandbox-outside /var/lib/sandbox-outside/world-readable /var/lib/restic-snapshots/sandbox/var/lib/sandbox-outside/world-readable /proc/self/status; do
      if quiet cat "$path"; then fail "$path is readable"; fi
    done
    if quiet ls /; then fail "/ can be listed"; fi
    quiet cat "$CREDENTIALS_DIRECTORY/repository-password" || fail "cannot read its credentials"
    for path in /sandbox-probe "$RUNTIME_DIRECTORY/sandbox-probe" /var/tmp/sandbox-probe; do
      if quiet touch "$path"; then fail "$path is writable"; fi
    done
    quiet touch "$CACHE_DIRECTORY/sandbox-probe" || fail "its cache directory is not writable"
    rm -f "$CACHE_DIRECTORY/sandbox-probe"
    # Raising the inheritable set only works for a capability the process holds: a test of the
    # capability that does not need /proc.
    ${if phase == "backup" then ''
      quiet setpriv --inh-caps=+dac_read_search true || fail "does not hold CAP_DAC_READ_SEARCH"
      quiet cat /var/lib/sandbox-private/root-only || fail "cannot read a root-only file in its backup path"
      quiet cat "$RUNTIME_DIRECTORY/includes" || fail "cannot read its --files-from list"
      if quiet touch /var/lib/sandbox-private/sandbox-probe; then fail "its backup path is writable"; fi
    '' else ''
      if quiet setpriv --inh-caps=+dac_read_search true; then fail "holds CAP_DAC_READ_SEARCH"; fi
      if quiet cat /var/lib/sandbox-inside/world-readable; then fail "the backup paths are readable"; fi
    ''}
    echo "sandbox probe (${phase}): ok"
  '';
in
nixpkgs.lib.nixos.runTest {
  name = "restic";
  hostPkgs = pkgs;
  skipTypeCheck = true;

  nodes.client = { config, ... }: {
    imports = [ commonDesktopModule ../lib/test-btrfs-root.nix ];

    networking.hostName = "restic-client";
    security.pki.certificateFiles = [ tlsCert.caFile ];
    common.autoUpgrade.enable = false;
    common.monitoring.enable = false;
    common.irohSsh.enable = false;
    # The test advances the clock; keep the Persistent nix-gc.timer from firing mid-test.
    nix.gc.automatic = nixpkgs.lib.mkForce false;
    system.stateVersion = stateVersion;

    users.users.backup-user = {
      isNormalUser = true;
      home = "/home/backup-user";
    };

    # Restic secrets are systemd-creds-encrypted blobs (LoadCredentialEncrypted); encrypt at
    # boot runtime (the host key isn't set up during activation), before the timer-rest backup.
    systemd.services.restic-timer-test-credentials = {
      wantedBy = [ "multi-user.target" ];
      before = [ "restic-backups-timer-rest.service" ];
      serviceConfig = { Type = "oneshot"; RemainAfterExit = true; };
      script = ''
        install -d -m 0700 /etc/credentials/restic/timer-rest
        install -d -m 0755 -o backup-user -g users /home/backup-user/timer-rest

        printf '%s' 'rest:http://restic-backend:8002/timer-rest' | ${pkgs.systemd}/bin/systemd-creds encrypt --name=repository - /etc/credentials/restic/timer-rest/repository
        printf '%s' 'repo-secret'    | ${pkgs.systemd}/bin/systemd-creds encrypt --name=repository-password - /etc/credentials/restic/timer-rest/repository-password
        printf '%s' 'test-user'      | ${pkgs.systemd}/bin/systemd-creds encrypt --name=backend-username - /etc/credentials/restic/timer-rest/backend-username
        printf '%s' 'backend-secret' | ${pkgs.systemd}/bin/systemd-creds encrypt --name=backend-password - /etc/credentials/restic/timer-rest/backend-password
        printf '%s\n' 'timer-rest payload' > /home/backup-user/timer-rest/payload.txt

        chmod 0600 \
          /etc/credentials/restic/timer-rest/repository \
          /etc/credentials/restic/timer-rest/repository-password \
          /etc/credentials/restic/timer-rest/backend-username \
          /etc/credentials/restic/timer-rest/backend-password
        chown backup-user:users /home/backup-user/timer-rest/payload.txt
      '';
    };

    virtualisation.qemu.options = [
      "-rtc"
      "base=${testClockBase},clock=vm"
    ] ++ cpuTuning;

    common.restic.backups.append-ignored = resticLib.rest {
      credentialDirectory = "/etc/credentials/restic/append-ignored";
      paths = [ "/home/backup-user/append-ignored" ];
      prune = {
        ignoreErrors = true;
        opts = pruneOpts;
      };
      timerConfig = null;
    };

    common.restic.backups.append-strict = resticLib.rest {
      credentialDirectory = "/etc/credentials/restic/append-strict";
      paths = [ "/home/backup-user/append-strict" ];
      prune = {
        ignoreErrors = false;
        opts = pruneOpts;
      };
      timerConfig = null;
    };

    common.restic.backups.normal-strict = resticLib.rest {
      credentialDirectory = "/etc/credentials/restic/normal-strict";
      paths = [ "/home/backup-user/normal-strict" ];
      prune = {
        ignoreErrors = false;
        opts = pruneOpts;
      };
      timerConfig = null;
    };

    common.restic.backups.check-damaged = resticLib.rest {
      credentialDirectory = "/etc/credentials/restic/check-damaged";
      paths = [ "/home/backup-user/check-damaged" ];
      prune.opts = [ "--keep-last 99" ];
      timerConfig = null;
    };

    common.restic.backups.timer-rest = resticLib.rest {
      credentialDirectory = "/etc/credentials/restic/timer-rest";
      paths = [ "/home/backup-user/timer-rest" ];
      prune.opts = [ "--keep-last 99" ];
      timerConfig = {
        OnCalendar = "daily";
        Persistent = true;
        RandomizedDelaySec = "1h";
      };
    };

    # Held between taking its snapshot and reading it while /run/backup-hold exists. The paths are
    # in /home, a subvolume of its own; one has characters in it that systemd gives a meaning to and
    # one is a file.
    common.restic.backups.held = resticLib.rest {
      credentialDirectory = "/etc/credentials/restic/held";
      paths = [ "/home/backup-user/held" "/home/backup-user/odd 100%h:b" "/home/backup-user/single-file.txt" ];
      exclude = [ "/home/backup-user/held/excluded" ];
      prune.opts = [ "--keep-last 99" ];
      timerConfig = null;
    };
    systemd.services.restic-backups-held.serviceConfig.ExecStartPre =
      nixpkgs.lib.mkOrder 2000 [ (holdWhile "/run/backup-hold") ];
    # The test starts these back to back, which otherwise trips start-limit-hit.
    systemd.services.restic-snapshot-held.unitConfig.StartLimitIntervalSec = 0;
    systemd.services.restic-backups-held.unitConfig.StartLimitIntervalSec = 0;
    # On disk rather than in /run: it is there for the boot after a power cut.
    systemd.services.restic-snapshots-cleanup.serviceConfig.ExecStartPre = holdWhile "/var/lib/cleanup-hold";

    # One path in /home's subvolume, one in the root's.
    common.restic.backups.spanning = resticLib.rest {
      credentialDirectory = "/etc/credentials/restic/spanning";
      paths = [ "/home/backup-user/spanning" "/var/lib/spanning" ];
      timerConfig = null;
    };

    common.restic.backups.tls = resticLib.rest {
      credentialDirectory = "/etc/credentials/restic/tls";
      paths = [ "/home/backup-user/tls" ];
      prune.opts = [ "--keep-last 99" ];
      timerConfig = null;
    };

    common.restic.backups.sandbox = resticLib.rest {
      credentialDirectory = "/etc/credentials/restic/sandbox";
      # The second path is world-readable: only Landlock can keep the repository phase out of it.
      # The third is in /root, which ProtectSystem= turns into a mount inside the snapshot unit: not
      # one of the host's, so no reason to refuse it.
      paths = [ "/var/lib/sandbox-private" "/var/lib/sandbox-inside" "/root/sandbox-inside" ];
      timerConfig = null;
    };
    # After upstream's pre-start (repository init, the --files-from list), right before the backup.
    systemd.services.restic-backups-sandbox.serviceConfig.ExecStartPre =
      let
        sandbox = nixpkgs.lib.getExe config.common.restic.backups.sandbox.sandbox;
      in
      nixpkgs.lib.mkOrder 2000 (map (phase: "${sandbox} ${phase} ${sandboxProbe phase}") [ "repository" "backup" ]);

    common.restic.backups.s3 = resticLib.s3 {
      credentialDirectory = "/etc/credentials/restic/s3";
      paths = [ "/home/backup-user/s3" ];
      exclude = [ "excluded.txt" ];
      timerConfig = null;
    };
  };

  nodes.backend = { pkgs, ... }: {
    networking = {
      firewall.allowedTCPPorts = [ 3900 8001 8002 8003 ];
      hostName = "restic-backend";
    };

    services.garage = {
      enable = true;
      # Not garage_1: end-of-life, and marked insecure from nixpkgs 26.11 on, so the test would
      # stop evaluating.
      package = pkgs.garage_2;
      settings = {
        replication_factor = 1;
        consistency_mode = "consistent";
        rpc_bind_addr = "[::]:3901";
        rpc_public_addr = "[::1]:3901";
        rpc_secret = "5c1915fa04d0b6739675c61bf5907eb0fe3d9c69850c83820f51b4d25d13868c";
        s3_api = {
          s3_region = "us-east-1";
          api_bind_addr = "[::]:3900";
          root_domain = ".s3.garage";
        };
      };
    };

    services.restic.server = {
      enable = true;
      appendOnly = true;
      extraFlags = [ "--no-auth" ];
      listenAddress = "8001";
      dataDir = "/var/lib/restic-append";
    };

    systemd.sockets.restic-rest-normal = {
      listenStreams = [ "8002" ];
      wantedBy = [ "sockets.target" ];
    };

    systemd.services.restic-rest-normal = {
      description = "Normal Restic REST Server";
      after = [ "network.target" "restic-rest-normal.socket" ];
      requires = [ "restic-rest-normal.socket" ];
      wantedBy = [ "multi-user.target" ];
      serviceConfig = {
        ExecStart = pkgs.writeShellScript "restic-rest-normal" ''
          set -eu
          if [ ! -e /var/lib/restic-normal/.htpasswd ]; then
            ${pkgs.apacheHttpd}/bin/htpasswd -Bbc /var/lib/restic-normal/.htpasswd test-user backend-secret
          fi
          exec ${pkgs.restic-rest-server}/bin/rest-server --path /var/lib/restic-normal
        '';
        Type = "simple";
        User = "restic";
        Group = "restic";
      };
    };

    systemd.services.restic-rest-tls = {
      wantedBy = [ "multi-user.target" ];
      after = [ "network.target" ];
      serviceConfig = {
        ExecStart = "${pkgs.restic-rest-server}/bin/rest-server --path /var/lib/restic-tls --listen :8003 --no-auth --tls --tls-cert ${tlsCert.certFile} --tls-key ${tlsCert.keyFile}";
        User = "restic";
        Group = "restic";
      };
    };

    systemd.tmpfiles.rules = [
      "d /var/lib/restic-normal 0750 restic restic -"
      "d /var/lib/restic-tls 0750 restic restic -"
    ];

    virtualisation.diskSize = 3 * 1024;
    virtualisation.qemu.options = [
      "-rtc"
      "base=${testClockBase},clock=vm"
    ] ++ cpuTuning;
    system.stateVersion = stateVersion;
  };

  testScript = ''
    import json
    import re

    start_all()

    for node in machines:
        node.wait_for_unit("multi-user.target")

    def by_hostname(hostname):
        for node in machines:
            if node.succeed("hostname").strip() == hostname:
                return node
        raise Exception(f"No machine with hostname {hostname}")

    def service_result(name):
        return client.succeed(f"systemctl show restic-backups-{name}.service -p Result --value").strip()

    # The repository location is a credential like the rest, so it is provisioned at runtime and
    # appears nowhere in the units. Single source for both the blobs and this script's own
    # out-of-band restic calls. append-* are the append-only server, the others the normal one.
    REPOS = {
        "append-ignored": "rest:http://restic-backend:8001/append-ignored",
        "append-strict": "rest:http://restic-backend:8001/append-strict",
        "normal-strict": "rest:http://restic-backend:8002/normal-strict",
        "check-damaged": "rest:http://restic-backend:8002/check-damaged",
        "timer-rest": "rest:http://restic-backend:8002/timer-rest",
        "held": "rest:http://restic-backend:8002/held",
        "spanning": "rest:http://restic-backend:8002/spanning",
        "sandbox": "rest:http://restic-backend:8002/sandbox",
        "s3": "s3:http://restic-backend:3900/restic-s3",
    }

    def write_rest_credentials(name, backend_password="backend-secret", repository=None):
        client.succeed(f"mkdir -p /etc/credentials/restic/{name} /home/backup-user/{name}")
        client.succeed(f"printf '%s' '{repository or REPOS[name]}' | ${pkgs.systemd}/bin/systemd-creds encrypt --name=repository - /etc/credentials/restic/{name}/repository")
        client.succeed(f"printf '%s' 'repo-secret' | ${pkgs.systemd}/bin/systemd-creds encrypt --name=repository-password - /etc/credentials/restic/{name}/repository-password")
        client.succeed(f"printf '%s' 'test-user' | ${pkgs.systemd}/bin/systemd-creds encrypt --name=backend-username - /etc/credentials/restic/{name}/backend-username")
        client.succeed(f"printf '%s' '{backend_password}' | ${pkgs.systemd}/bin/systemd-creds encrypt --name=backend-password - /etc/credentials/restic/{name}/backend-password")
        client.succeed(f"chmod 0700 /etc/credentials/restic/{name}")
        client.succeed(f"chmod 0600 /etc/credentials/restic/{name}/repository /etc/credentials/restic/{name}/repository-password /etc/credentials/restic/{name}/backend-username /etc/credentials/restic/{name}/backend-password")
        client.succeed(f"chown -R backup-user:users /home/backup-user/{name}")

    def write_payload(name, content):
        client.succeed(f"runuser -u backup-user -- sh -c \"printf '%s\\n' '{content}' > /home/backup-user/{name}/payload.txt\"")

    client = by_hostname("restic-client")
    backend = by_hostname("restic-backend")

    # Plaintext repo password for the test's own manual restic invocations (every repo uses
    # 'repo-secret'); the on-disk creds are systemd-creds-encrypted blobs the services decrypt.
    client.succeed("printf %s repo-secret > /tmp/plain-repo-pw")

    def fire_timer(delay_s, margin=120):
        # A fresh Persistent OnCalendar=daily timer fires at the next LOCAL midnight
        # plus a machine-seeded offset in [0, RandomizedDelaySec]. Jump the clock
        # past (next local midnight + full delay), in the guest's own timezone, to
        # fire the real timer deterministically (re-roll-safe: any offset <= delay
        # is then in the past).
        slot = int(client.succeed("date -d 'tomorrow 00:00' +%s").strip())
        target = slot + delay_s + margin
        for node in [client, backend]:
            node.succeed(f"date -s @{target}")
        return target

    backend.wait_for_unit("restic-rest-server.socket")
    backend.wait_for_unit("restic-rest-normal.socket")
    backend.wait_for_unit("garage.service")
    backend.wait_for_open_port(8001)
    backend.wait_for_open_port(8002)
    backend.wait_for_open_port(3900)

    # A fresh one-node cluster, so the first layout is version 1. The key is imported rather than
    # created, so nothing here parses Garage's human-readable output, which changes between
    # majors. Its format: GK and 24 hex digits, and 64 hex digits.
    s3_key_id = "GK0123456789abcdef01234567"
    s3_secret_key = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"
    garage_node_id = backend.succeed("garage node id -q").strip().split("@")[0]
    backend.succeed(f"garage layout assign -z qemutest -c 1G {garage_node_id}")
    backend.succeed("garage layout apply --version 1")
    backend.succeed("garage bucket create restic-s3")
    backend.succeed(f"garage key import --yes -n restic-s3 {s3_key_id} {s3_secret_key}")
    backend.succeed("garage bucket allow --read --write restic-s3 --key restic-s3")

    # The store paths of a unit's ExecStart commands, in order.
    def exec_paths(unit):
        return re.findall(r"path=(\S+) ;", client.succeed(f"systemctl show {unit} -p ExecStart --value"))

    # restic runs in one unit per backup, as a dynamic user holding only CAP_DAC_READ_SEARCH. What it
    # may touch is decided per run by the Landlock sandbox the wrapper starts it in; the only mounts
    # are the snapshot's files over the backup paths.
    unit = "restic-backups-append-ignored.service"
    for line in ["User=restic-append-ignored", "DynamicUser=true", "AmbientCapabilities=CAP_DAC_READ_SEARCH", "CapabilityBoundingSet=CAP_DAC_READ_SEARCH", "PrivateUsers=false", "ProtectSystem=strict", "ProtectHome=read-only", "X-RestartIfChanged=false"]:
        client.succeed(f"systemctl cat {unit} | grep -Fx '{line}'")
    client.fail(f"systemctl cat {unit} | grep -E '^(RootDirectory|BindPaths|TemporaryFileSystem)='")
    mounts = client.succeed(f"systemctl cat {unit} | grep '^BindReadOnlyPaths='").splitlines()
    assert mounts == ['BindReadOnlyPaths="/run/restic-snapshot-append-ignored/0:/home/backup-user/append-ignored"'], mounts
    client.succeed(f"systemctl cat {unit} | grep -F 'RestrictAddressFamilies=' | grep -F 'AF_INET' | grep -F 'AF_INET6'")
    client.fail(f"systemctl cat {unit} | grep -F 'RestrictAddressFamilies=' | grep -F 'AF_UNIX'")
    client.succeed(f"systemctl cat {unit} | grep -F 'RESTIC_PASSWORD_FILE=$CREDENTIALS_DIRECTORY/repository-password'")
    client.fail(f"systemctl cat {unit} | grep -F '/run/credentials/{unit}/repository-password'")
    client.succeed(f"systemctl cat {unit} | grep -F 'backup --group-by='")
    # Every restic run goes through the sandbox; only the backup itself in the backup phase.
    wrapper = next(p for p in exec_paths(unit) if p.endswith("/bin/restic-append-ignored"))
    # unlock is a pre-start step of its own, not part of the backup command.
    client.fail(f"grep -F 'restic unlock' {wrapper}")
    client.succeed(f"grep -E '^ *exec .*restic-append-ignored-sandbox backup ${pkgs.restic}/bin/restic \"[$]@\"$' {wrapper}")
    client.succeed(f"grep -E '^ *exec .*restic-append-ignored-sandbox repository ${pkgs.restic}/bin/restic \"[$]@\"$' {wrapper}")
    for name in ["append-ignored", "normal-strict"]:
        maintenance = next(p for p in exec_paths(f"restic-backups-{name}.service") if p.endswith("-maintenance"))
        client.succeed(f"grep -F 'forget --prune --group-by=' {maintenance}")
        client.succeed(f"grep -E ' check$' {maintenance}")
    client.succeed("systemctl cat restic-backups-s3.service | grep -F 'LoadCredentialEncrypted=aws-access-key-id:/etc/credentials/restic/s3/aws-access-key-id'")
    client.succeed("systemctl cat restic-backups-s3.service | grep -F 'LoadCredentialEncrypted=aws-secret-access-key:/etc/credentials/restic/s3/aws-secret-access-key'")
    client.succeed("systemctl cat restic-backups-s3.service | grep -F -- '--exclude-file='")

    # --- the repository location is a credential, so it must appear nowhere in the unit ---
    for name in ["append-ignored", "s3"]:
        unit = f"restic-backups-{name}.service"
        client.succeed(f"systemctl cat {unit} | grep -F 'LoadCredentialEncrypted=repository:/etc/credentials/restic/{name}/repository'")
        client.succeed(f"systemctl cat {unit} | grep -F 'RESTIC_REPOSITORY_FILE=/run/credentials/{unit}/repository'")
        client.succeed(f"systemctl cat {unit} | grep -F 'ConditionPathExists=/etc/credentials/restic/{name}/repository'")
        # Upstream would render RESTIC_REPOSITORY= from the (now absent) option; the wrapper
        # points restic at the decrypted file instead, so the location never reaches the unit.
        client.fail(f"systemctl cat {unit} | grep -F 'RESTIC_REPOSITORY='")
        client.fail(f"systemctl cat {unit} | grep -E 'rest:|s3:'")
    # createWrapper=false: no restic-<name> on the system PATH baking the environment into a
    # world-readable store path.
    client.fail("command -v restic-append-ignored")
    client.succeed("systemctl show restic-backups-timer-rest.timer -p TimersCalendar --value | grep -F '*-*-* 00:00:00'")
    client.succeed("systemctl show restic-backups-timer-rest.timer -p Persistent --value | grep -F yes")
    client.succeed("systemctl show restic-backups-timer-rest.timer -p RandomizedDelayUSec --value | grep -F '1h'")
    client.succeed("systemctl cat restic-backups-timer-rest.timer | grep -Fx 'X-OnlyManualStart=true'")
    client.succeed("systemctl is-active --quiet restic-backups-timer-rest.timer")
    client.succeed("test -f /etc/credentials/restic/timer-rest/repository")
    client.succeed("test -f /etc/credentials/restic/timer-rest/repository-password")
    client.succeed("test -f /etc/credentials/restic/timer-rest/backend-username")
    client.succeed("test -f /etc/credentials/restic/timer-rest/backend-password")
    client.succeed("test -f /home/backup-user/timer-rest/payload.txt")

    # --- the snapshot units: cleanup, then snapshot, then backup, each requiring the one before ---
    def unit_list(unit, prop):
        return client.succeed(f"systemctl show {unit} -p {prop} --value").split()

    for unit, needs in [
        ("restic-backups-held.service", "restic-snapshot-held.service"),
        ("restic-snapshot-held.service", "restic-snapshots-cleanup.service"),
    ]:
        for prop in ["Requires", "After"]:
            assert needs in unit_list(unit, prop), (unit, prop)
    assert unit_list("restic-snapshot-held.service", "StopWhenUnneeded") == ["yes"]
    # At boot, and not again once it has succeeded: a switch restarting either unit would delete a
    # snapshot being read.
    assert unit_list("restic-snapshots-cleanup.service", "WantedBy") == ["multi-user.target"]
    assert unit_list("restic-snapshots-cleanup.service", "ActiveState") == ["active"]
    for unit in ["restic-snapshot-held.service", "restic-snapshots-cleanup.service"]:
        client.succeed(f"systemctl cat {unit} | grep -Fx 'X-RestartIfChanged=false'")
        assert unit_list(unit, "PrivateNetwork") == ["yes"]
        # What CAP_SYS_ADMIN would otherwise allow.
        allowed = unit_list(unit, "SystemCallFilter")
        assert "ioctl" in allowed and not {"mount", "bpf"} & set(allowed), (unit, allowed)
        client.succeed(f"systemctl cat {unit} | grep -Fx 'RestrictNamespaces=true'")
    assert unit_list("restic-snapshots-cleanup.service", "CapabilityBoundingSet") == ["cap_sys_admin"]
    assert sorted(unit_list("restic-snapshot-held.service", "CapabilityBoundingSet")) == ["cap_dac_read_search", "cap_sys_admin"]

    client.succeed("systemctl start restic-backups-append-ignored.service || true")
    client.fail("systemctl is-failed --quiet restic-backups-append-ignored.service")
    # Without credentials the backup is skipped, and no snapshot is taken for it.
    assert unit_list("restic-snapshot-append-ignored.service", "ConditionResult") == ["no"]

    for name in ["append-ignored", "append-strict", "normal-strict", "check-damaged"]:
        write_rest_credentials(name)
        write_payload(name, f"{name} payload")

    # Fire the real restic-backups-timer-rest.timer (RandomizedDelaySec = 1h) by
    # jumping past its next occurrence. Its credentials are provisioned before the
    # service (ordering), so the timer-driven backup succeeds.
    fire_timer(3600)
    client.wait_until_succeeds("systemctl show restic-backups-timer-rest.service -p ActiveState --value | grep -F inactive && systemctl show restic-backups-timer-rest.service -p Result --value | grep -F success && journalctl -u restic-backups-timer-rest.service | grep -F 'snapshot '", timeout=120)
    assert service_result("timer-rest") == "success"
    client.succeed(f"RESTIC_REST_USERNAME=test-user RESTIC_REST_PASSWORD=backend-secret RESTIC_PASSWORD_FILE=/tmp/plain-repo-pw RESTIC_REPOSITORY={REPOS['timer-rest']} ${pkgs.restic}/bin/restic snapshots | grep -F timer-rest")
    client.succeed("systemctl stop restic-backups-timer-rest.timer")

    write_rest_credentials("normal-strict", "wrong-backend-secret")
    client.fail("systemctl start restic-backups-normal-strict.service")
    assert service_result("normal-strict") == "exit-code"
    write_rest_credentials("normal-strict")

    # A repository blob whose scheme disagrees with backend.type is caught by the wrapper's
    # guard, instead of failing later as an opaque "unable to open repository" (the rest
    # credentials would be loaded for an s3 repository).
    write_rest_credentials("normal-strict", repository=REPOS["s3"])
    client.fail("systemctl start restic-backups-normal-strict.service")
    assert service_result("normal-strict") == "exit-code"
    # Upstream's pre-start (repository init) is the first to open the repository, so the guard
    # fires there.
    client.succeed("journalctl -u restic-backups-normal-strict.service -n 30 | grep -F 'does not name a rest repository'")
    client.succeed("systemctl reset-failed restic-backups-normal-strict.service")
    write_rest_credentials("normal-strict")

    client.succeed("mkdir -p /etc/credentials/restic/s3 /home/backup-user/s3")
    client.succeed(f"printf '%s' '{REPOS['s3']}' | ${pkgs.systemd}/bin/systemd-creds encrypt --name=repository - /etc/credentials/restic/s3/repository")
    client.succeed("printf '%s' 'repo-secret' | ${pkgs.systemd}/bin/systemd-creds encrypt --name=repository-password - /etc/credentials/restic/s3/repository-password")
    client.succeed(f"printf '%s' '{s3_key_id}' | ${pkgs.systemd}/bin/systemd-creds encrypt --name=aws-access-key-id - /etc/credentials/restic/s3/aws-access-key-id")
    client.succeed(f"printf '%s' '{s3_secret_key}' | ${pkgs.systemd}/bin/systemd-creds encrypt --name=aws-secret-access-key - /etc/credentials/restic/s3/aws-secret-access-key")
    client.succeed("chmod 0700 /etc/credentials /etc/credentials/restic /etc/credentials/restic/s3")
    client.succeed("chmod 0600 /etc/credentials/restic/s3/repository /etc/credentials/restic/s3/repository-password /etc/credentials/restic/s3/aws-access-key-id /etc/credentials/restic/s3/aws-secret-access-key")
    client.succeed("chown -R backup-user:users /home/backup-user/s3")
    write_payload("s3", "s3 payload")
    client.succeed("runuser -u backup-user -- sh -c \"printf '%s\\n' 'excluded' > /home/backup-user/s3/excluded.txt\"")

    for name in ["append-ignored", "append-strict", "normal-strict", "check-damaged", "s3"]:
        client.succeed(f"systemctl start restic-backups-{name}.service")
        assert service_result(name) == "success"

    for name in ["append-ignored", "append-strict", "normal-strict"]:
        write_payload(name, f"{name} payload updated")
    write_payload("s3", "s3 payload updated")

    # Two snapshots against --keep-last 1: forget now has something to delete, and the append-only
    # server refuses it.
    client.succeed("systemctl start restic-backups-append-ignored.service")
    assert service_result("append-ignored") == "success"
    client.succeed("journalctl -b --no-pager -u restic-backups-append-ignored.service | grep -F 'ignored: prune.ignoreErrors'")
    checks = lambda unit: int(client.succeed(f"journalctl -b --no-pager -u {unit} | grep -c -F 'no errors were found' || true").strip())
    checked_before = checks("restic-backups-append-strict.service")
    client.fail("systemctl start restic-backups-append-strict.service")
    assert service_result("append-strict") == "exit-code"
    # The refusal fails the unit, but only after the check: the repository is verified anyway.
    client.wait_until_succeeds(f"test \"$(journalctl -b --no-pager -u restic-backups-append-strict.service | grep -c -F 'no errors were found')\" -gt {checked_before}", timeout=30)

    client.succeed("runuser -u backup-user -- dd if=/dev/urandom of=/home/backup-user/normal-strict/large.bin bs=1M count=64 status=none")
    client.succeed(f"RESTIC_REST_USERNAME=test-user RESTIC_REST_PASSWORD=backend-secret RESTIC_PASSWORD_FILE=/tmp/plain-repo-pw RESTIC_REPOSITORY={REPOS['normal-strict']} ${pkgs.restic}/bin/restic backup /home/backup-user/normal-strict >/tmp/create-stale-lock.log 2>&1 & printf '%s' $! > /tmp/create-stale-lock.pid")
    backend.wait_until_succeeds("set -- /var/lib/restic-normal/normal-strict/locks/*; test -e \"$1\"", timeout=10)
    client.succeed("kill -9 $(cat /tmp/create-stale-lock.pid) || true")
    backend.succeed("set -- /var/lib/restic-normal/normal-strict/locks/*; test -e \"$1\"")
    client.succeed("systemctl start restic-backups-normal-strict.service")
    assert service_result("normal-strict") == "success"
    backend.succeed("set -- /var/lib/restic-normal/normal-strict/locks/*; test ! -e \"$1\"")
    client.succeed("systemctl start restic-backups-s3.service")
    assert service_result("s3") == "success"

    # --- the backup reads a snapshot ---
    SNAPSHOTS = "/var/lib/restic-snapshots"
    PATHS = ["/home/backup-user/held", "/home/backup-user/odd 100%h:b", "/home/backup-user/single-file.txt"]

    def snapshots():
        # As btrfs has them too: a deleted one must not merely be out of sight.
        listed = client.succeed("btrfs subvolume list / | grep -F var/lib/restic-snapshots/ || true").splitlines()
        names = client.succeed(f"ls -A {SNAPSHOTS}").split()
        assert len(listed) == len(names), (listed, names)
        return sorted(names)

    # systemd stops the snapshot unit, which deletes the snapshot, just after the backup has ended.
    def snapshot_gone(name="held"):
        client.wait_until_succeeds(f"systemctl show restic-snapshot-{name}.service -p ActiveState --value | grep -Eqx 'inactive|failed'")
        assert snapshots() == [], snapshots()

    def backup_ended(name="held"):
        # A failed oneshot ends in "failed", not "inactive".
        client.wait_until_succeeds(f"systemctl show restic-backups-{name}.service -p ActiveState --value | grep -Eqx 'inactive|failed'", timeout=300)
        return service_result(name)

    # Starts the backup and leaves it waiting with its snapshot taken and restic yet to read it.
    def start_held():
        client.succeed("touch /run/backup-hold")
        client.succeed("systemctl start --no-block restic-backups-held.service")
        client.wait_until_succeeds("systemctl show restic-backups-held.service -p SubState --value | grep -Fqx start-pre")
        assert snapshots() == ["held"], snapshots()

    def restored(name):
        target = f"/tmp/restored-{name}"
        client.succeed(f"rm -rf {target} && mkdir {target}")
        client.succeed(f"{rest_env('held')} ${pkgs.restic}/bin/restic restore latest --target {target}")
        return target

    def rest_env(name):
        return f"RESTIC_REST_USERNAME=test-user RESTIC_REST_PASSWORD=backend-secret RESTIC_PASSWORD_FILE=/tmp/plain-repo-pw RESTIC_REPOSITORY={REPOS[name]}"

    def write_held(content):
        client.succeed(f"echo {content} | tee {' '.join(repr(p) for p in ['/home/backup-user/held/payload.txt', '/home/backup-user/odd 100%h:b/payload.txt', '/home/backup-user/single-file.txt'])}")

    write_rest_credentials("held")
    client.succeed("mkdir -p '/home/backup-user/odd 100%h:b'")
    write_held("before")
    client.succeed("echo x > /home/backup-user/held/deleted-meanwhile; echo x > /home/backup-user/held/excluded")

    # What is written after the snapshot is not in the backup, and what is deleted is.
    start_held()
    write_held("after")
    client.succeed("rm /home/backup-user/held/deleted-meanwhile; echo x > /home/backup-user/held/created-meanwhile")
    assert client.succeed(f"stat -c '%a %U:%G' {SNAPSHOTS}").strip() == "700 root:root"
    client.fail(f"runuser -u backup-user -- ls {SNAPSHOTS}/held")
    assert client.succeed(f"btrfs property get -ts {SNAPSHOTS}/held ro").strip() == "ro=true"
    # Another backup meanwhile takes and deletes a snapshot of its own.
    client.succeed("systemctl start restic-backups-normal-strict.service")
    assert backup_ended("normal-strict") == "success"
    client.wait_until_succeeds("systemctl show restic-snapshot-normal-strict.service -p ActiveState --value | grep -Fqx inactive")
    assert snapshots() == ["held"], snapshots()
    client.succeed("rm /run/backup-hold")
    assert backup_ended() == "success"
    snapshot_gone()
    # At the original paths, by which the absolute exclude goes too.
    target = restored("held")
    for path in ["held/payload.txt", "odd 100%h:b/payload.txt", "single-file.txt"]:
        client.succeed(f"grep -Fx before '{target}/home/backup-user/{path}'")
    client.succeed(f"test -e {target}/home/backup-user/held/deleted-meanwhile")
    client.fail(f"test -e {target}/home/backup-user/held/created-meanwhile")
    client.fail(f"test -e {target}/home/backup-user/held/excluded")
    recorded = json.loads(client.succeed(f"{rest_env('held')} ${pkgs.restic}/bin/restic snapshots --json latest"))
    assert sorted(recorded[0]["paths"]) == sorted(PATHS), recorded

    # A backup that fails while reading. (An unreadable file would not do: CAP_DAC_READ_SEARCH
    # reads it.)
    start_held()
    backend.succeed("mkdir /var/lib/restic-normal/held/keys.bak && mv /var/lib/restic-normal/held/keys/* /var/lib/restic-normal/held/keys.bak/")
    client.succeed("rm /run/backup-hold")
    assert backup_ended() == "exit-code"
    snapshot_gone()
    backend.succeed("mv /var/lib/restic-normal/held/keys.bak/* /var/lib/restic-normal/held/keys/ && rmdir /var/lib/restic-normal/held/keys.bak")

    # One that is killed.
    start_held()
    client.succeed("systemctl kill --signal=SIGKILL restic-backups-held.service")
    assert backup_ended() == "signal"
    snapshot_gone()
    client.succeed("rm /run/backup-hold")

    # A leftover in the way is deleted, not backed up.
    write_held("stale")
    client.succeed(f"btrfs subvolume snapshot -r /home {SNAPSHOTS}/held")
    write_held("fresh")
    client.succeed("systemctl start restic-backups-held.service")
    snapshot_gone()
    client.succeed(f"grep -Fx fresh {restored('fresh')}/home/backup-user/held/payload.txt")

    # --- what a snapshot would leave out fails the backup, before restic runs ---
    def refused(name, message):
        runs = client.succeed(f"systemctl show restic-backups-{name}.service -p InvocationID --value")
        client.fail(f"systemctl start restic-backups-{name}.service")
        log = client.succeed(f"journalctl -b --no-pager -o cat -u restic-snapshot-{name}.service -n 12")
        assert message in log, log
        assert client.succeed(f"systemctl show restic-backups-{name}.service -p InvocationID --value") == runs, "the backup ran"
        snapshot_gone(name)

    write_rest_credentials("spanning")
    client.succeed("mkdir -p /var/lib/spanning")
    refused("spanning", "the backup paths span multiple subvolumes: /var/lib/spanning is in /, the ones before it in /home")

    client.succeed("btrfs subvolume create /home/backup-user/held/nested")
    refused("held", "the backup paths span multiple subvolumes: /home/backup-user/held/nested, in /home/backup-user/held")
    client.succeed("btrfs subvolume delete /home/backup-user/held/nested")

    client.succeed("mkdir /home/backup-user/held/mounted && mount -t tmpfs none /home/backup-user/held/mounted")
    refused("held", "/home/backup-user/held/mounted, in /home/backup-user/held, is a mount")
    client.succeed("umount /home/backup-user/held/mounted")

    # From the same subvolume, so nothing but the list of mounts tells.
    client.succeed("mkdir -p /home/backup-user/elsewhere && mount --bind /home/backup-user/elsewhere /home/backup-user/held/mounted")
    refused("held", "/home/backup-user/held/mounted, in /home/backup-user/held, is a mount")
    client.succeed("umount /home/backup-user/held/mounted")

    client.succeed("mount --bind /home/backup-user/elsewhere /home/backup-user/held")
    refused("held", "/home/backup-user/held is in /home/backup-user/held, a bind mount")
    client.succeed("umount /home/backup-user/held")

    client.succeed("mount -t tmpfs none /home/backup-user/held")
    refused("held", "/home/backup-user/held is not on btrfs")
    client.succeed("umount /home/backup-user/held")

    client.succeed("mv /home/backup-user/held /home/backup-user/held.away")
    # Without the reason, which is in the host's language.
    refused("held", "realpath: /home/backup-user/held: ")
    client.succeed("mv /home/backup-user/held.away /home/backup-user/held")

    # --- no backup without the cleanup ---
    # A plain directory is not a snapshot, so the cleanup cannot delete it and fails.
    client.succeed(f"mkdir {SNAPSHOTS}/not-a-snapshot")
    client.fail("systemctl restart restic-snapshots-cleanup.service")
    client.fail("systemctl start restic-backups-held.service")
    assert client.succeed(f"ls -A {SNAPSHOTS}").split() == ["not-a-snapshot"]
    client.succeed(f"rmdir {SNAPSHOTS}/not-a-snapshot")
    # And the next backup tries the cleanup again.
    client.succeed("systemctl start restic-backups-held.service")
    snapshot_gone()

    backend.succeed("set -- /var/lib/restic-normal/check-damaged/data/*/*; rm \"$1\"")
    client.fail("systemctl start restic-backups-check-damaged.service")
    assert service_result("check-damaged") == "exit-code"
    client.succeed("journalctl -u restic-backups-check-damaged.service -n 80 | grep -E 'check|Fatal|not found|repository contains errors|does not exist'")

    backend.succeed("test -d /var/lib/restic-append/append-ignored/data")
    backend.succeed("test -d /var/lib/restic-normal/normal-strict/data")

    client.succeed(f"AWS_ACCESS_KEY_ID={s3_key_id} AWS_SECRET_ACCESS_KEY={s3_secret_key} RESTIC_PASSWORD_FILE=/tmp/plain-repo-pw RESTIC_REPOSITORY={REPOS['s3']} ${pkgs.restic}/bin/restic snapshots")
    client.succeed("mkdir -p /tmp/restic-restore")
    client.succeed(f"AWS_ACCESS_KEY_ID={s3_key_id} AWS_SECRET_ACCESS_KEY={s3_secret_key} RESTIC_PASSWORD_FILE=/tmp/plain-repo-pw RESTIC_REPOSITORY={REPOS['s3']} ${pkgs.restic}/bin/restic restore latest --target /tmp/restic-restore")
    client.succeed("grep -F 's3 payload updated' /tmp/restic-restore/home/backup-user/s3/payload.txt")
    client.fail("test -e /tmp/restic-restore/home/backup-user/s3/excluded.txt")

    # --- the sandbox, from the inside: each phase's probe fails the unit on a breach ---
    write_rest_credentials("sandbox")
    client.succeed("install -d -m 0700 -o backup-user -g users /var/lib/sandbox-private && install -m 0600 -o root -g root /dev/null /var/lib/sandbox-private/root-only")
    client.succeed("install -d -m 0755 /var/lib/sandbox-outside && echo visible > /var/lib/sandbox-outside/world-readable && chmod 0644 /var/lib/sandbox-outside/world-readable")
    client.succeed("echo secret > /root/sandbox-outside; mkdir /root/sandbox-inside; echo inside > /root/sandbox-inside/file")
    client.succeed("install -d -m 0755 /var/lib/sandbox-inside && echo inside > /var/lib/sandbox-inside/world-readable && chmod 0644 /var/lib/sandbox-inside/world-readable")
    rc, _ = client.execute("systemctl start restic-backups-sandbox.service")
    probe_log = client.succeed("journalctl -b --no-pager -o cat -u restic-backups-sandbox.service | grep -F 'sandbox probe' || true")
    assert rc == 0 and service_result("sandbox") == "success", probe_log
    for phase in ["repository", "backup"]:
        assert f"sandbox probe ({phase}): ok" in probe_log, probe_log
    # The root-only file was read: it is in the snapshot.
    sandbox_env = f"RESTIC_REST_USERNAME=test-user RESTIC_REST_PASSWORD=backend-secret RESTIC_PASSWORD_FILE=/tmp/plain-repo-pw RESTIC_REPOSITORY={REPOS['sandbox']}"
    for path in ["/var/lib/sandbox-private/root-only", "/root/sandbox-inside/file"]:
        client.succeed(f"{sandbox_env} ${pkgs.restic}/bin/restic ls latest | grep -Fx {path}")

    # --- TLS through the system CA store, test CA included ---
    backend.wait_for_open_port(8003)
    # The nodes boot at nixpkgs' date, before the test CA was minted at build time: move both past
    # the certificates' notBefore (Go checks the root's dates as well as the leaf's).
    not_before = max(int(client.succeed(f"date -d \"$(${pkgs.openssl}/bin/openssl x509 -in {cert} -noout -startdate | cut -d= -f2)\" +%s").strip()) for cert in ["${tlsCert.caFile}", "${tlsCert.certFile}"])
    if int(client.succeed("date +%s").strip()) < not_before + 60:
        for node in [client, backend]:
            node.succeed(f"date -s @{not_before + 3600}")
    tls_repo = "rest:https://restic-backend:8003/tls"
    write_rest_credentials("tls", repository=tls_repo)
    write_payload("tls", "tls payload")
    client.succeed("systemctl start restic-backups-tls.service")
    assert service_result("tls") == "success"
    # The unit trusts exactly the bundle /etc/ssl/certs points at.
    bundle = client.succeed("readlink -f /etc/ssl/certs/ca-certificates.crt").strip()
    client.succeed(f"systemctl show restic-backups-tls.service -p Environment --value | tr ' ' '\\n' | grep -Fx SSL_CERT_FILE={bundle}")
    tls_env = f"RESTIC_REST_USERNAME=test-user RESTIC_REST_PASSWORD=backend-secret RESTIC_PASSWORD_FILE=/tmp/plain-repo-pw RESTIC_REPOSITORY={tls_repo}"
    client.succeed(f"{tls_env} ${pkgs.restic}/bin/restic snapshots | grep -F /home/backup-user/tls")
    # Control: the stock nixpkgs bundle lacks the test CA, so it is the system store that made the
    # backup work. SSL_CERT_DIR too, as Go also loads every file under /etc/ssl/certs. restic retries
    # the failure for ~15 minutes, so cut it short and read what it logged (not piped into grep -m1:
    # the test shell runs with pipefail, and restic dies of SIGPIPE).
    client.succeed(f"{tls_env} SSL_CERT_FILE=${pkgs.cacert}/etc/ssl/certs/ca-bundle.crt SSL_CERT_DIR=/var/empty timeout 30 ${pkgs.restic}/bin/restic snapshots > /tmp/tls-control.log 2>&1 || true")
    client.succeed("grep -F 'certificate signed by unknown authority' /tmp/tls-control.log")

    # --- a power cut during a backup ---
    # Last, as it takes the client's clock back to where it booted. Its snapshot is still there
    # after it, and so is one of a backup this configuration does not have (any more). The boot's
    # cleanup deletes both, and a backup due before it is done, as a Persistent= timer's can be,
    # waits for it. The cleanup is held to give the backup something to wait for.
    start_held()
    client.succeed(f"btrfs subvolume snapshot -r / {SNAPSHOTS}/no-longer-configured")
    client.succeed("touch /var/lib/cleanup-hold && sync")
    client.crash()
    client.start()
    client.wait_until_succeeds("systemctl show restic-snapshots-cleanup.service -p ActiveState --value | grep -Fqx activating")
    assert snapshots() == ["held", "no-longer-configured"], snapshots()
    client.succeed("systemctl start --no-block restic-backups-held.service")
    # Without the ordering the snapshot unit deletes the leftover of its own at once. With it nothing
    # moves until the cleanup is let go, so the margin cannot make this flaky.
    client.sleep(5)
    assert unit_list("restic-snapshot-held.service", "ActiveState") == ["inactive"]
    assert snapshots() == ["held", "no-longer-configured"], snapshots()
    client.succeed("rm /var/lib/cleanup-hold")
    client.wait_until_succeeds("journalctl -b --no-pager -o cat -u restic-backups-held.service | grep -F 'no errors were found'", timeout=300)
    assert backup_ended() == "success"
    snapshot_gone()
  '';
}
