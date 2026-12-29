{ config, lib, pkgs, ... }:

let
  cfg = config.common.restic;

  credentialPath = backup: credentialName:
    "${backup.credentialDirectory}/${credentialName}";

  wrapperFor = name: backup:
    let
      sandbox = lib.getExe backup.sandbox;
    in
    pkgs.writeShellApplication {
      name = "restic-${name}";
      runtimeInputs = [ pkgs.coreutils ];
      text = ''
        if [ -z "''${CREDENTIALS_DIRECTORY:-}" ]; then
          echo "CREDENTIALS_DIRECTORY is not set" >&2
          exit 1
        fi

        RESTIC_PASSWORD_FILE="$CREDENTIALS_DIRECTORY/repository-password"
        export RESTIC_PASSWORD_FILE

        # The repository location is a credential like the rest; restic reads it from the file
        # via RESTIC_REPOSITORY_FILE (set on the unit, see repositoryFile below), so it never
        # lands in the environment or in the store. The scheme lives in the blob, but
        # backend.type selects which backend credentials get loaded, so a mismatch would
        # otherwise surface as an opaque "unable to open repository".
        case "$(cat "$CREDENTIALS_DIRECTORY/repository")" in
          ${backup.backend.type}:*) ;;
          *)
            echo "repository credential does not name a ${backup.backend.type} repository" >&2
            exit 1
            ;;
        esac

        ${
          if backup.backend.type == "rest" then ''
            RESTIC_REST_USERNAME="$(cat "$CREDENTIALS_DIRECTORY/backend-username")"
            RESTIC_REST_PASSWORD="$(cat "$CREDENTIALS_DIRECTORY/backend-password")"
            export RESTIC_REST_USERNAME RESTIC_REST_PASSWORD
          '' else if backup.backend.type == "s3" then ''
            AWS_ACCESS_KEY_ID="$(cat "$CREDENTIALS_DIRECTORY/aws-access-key-id")"
            AWS_SECRET_ACCESS_KEY="$(cat "$CREDENTIALS_DIRECTORY/aws-secret-access-key")"
            export AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY
          '' else ''
            echo "unsupported restic backend: ${backup.backend.type}" >&2
            exit 1
          ''
        }

        # Every restic run is sandboxed; only `backup` gets the backup paths and the capability.
        if [ "''${1:-}" = "backup" ]; then
          exec ${sandbox} backup ${lib.getExe pkgs.restic} "$@"
        fi

        exec ${sandbox} repository ${lib.getExe pkgs.restic} "$@"
      '';
    };

  # Landlock rights (setpriv(1) names) on a directory the unit owns.
  ownDirectoryRights = "read-file,read-dir,write-file,make-dir,make-reg,remove-dir,remove-file,truncate,refer";

  # Runs a command under this backup's Landlock ruleset: setpriv applies it right before the exec,
  # and everything the command starts inherits it. Landlock decides on top of file permissions, so
  # it holds against CAP_DAC_READ_SEARCH, opens by file handle included. It restricts opening
  # files, not looking them up: names and metadata stay visible.
  #
  # Readable in either phase: the store, the unit's credentials and name resolution. Writable: the
  # unit's cache and its private /tmp, nothing else.
  #   repository: no backup paths, and the unit's CAP_DAC_READ_SEARCH is dropped.
  #   backup: the backup paths, which in the unit are the snapshot's, and the runtime directory
  #     (upstream's --files-from list) too, read-only, with the capability.
  sandboxFor = name: backup:
    pkgs.writeShellApplication {
      name = "restic-${name}-sandbox";
      text = ''
        phase=$1
        shift
        args=(
          --no-new-privs
          --landlock-access fs
          --landlock-rule "path-beneath:execute,read-file,read-dir:/nix/store"
          --landlock-rule "path-beneath:read-file,read-dir:$CREDENTIALS_DIRECTORY"
          --landlock-rule "path-beneath:${ownDirectoryRights}:$CACHE_DIRECTORY"
          --landlock-rule "path-beneath:${ownDirectoryRights}:/tmp"
        )
        # A rule on a missing path fails the run, so these are only added where they exist.
        for file in /etc/resolv.conf /etc/hosts; do
          if [ -e "$file" ]; then
            args+=(--landlock-rule "path-beneath:read-file:$file")
          fi
        done

        case "$phase" in
          repository)
            # Clearing the inheritable set clears the ambient one with it, so the command starts
            # with no capabilities at all.
            args+=(--inh-caps=-all --ambient-caps=-all)
            ;;
          backup)
            args+=(--landlock-rule "path-beneath:read-file,read-dir:$RUNTIME_DIRECTORY")
            paths=(${lib.escapeShellArgs backup.paths})
            for path in "''${paths[@]}"; do
              # read-dir is rejected on a file.
              if [ -d "$path" ]; then
                args+=(--landlock-rule "path-beneath:read-file,read-dir:$path")
              else
                args+=(--landlock-rule "path-beneath:read-file:$path")
              fi
            done
            ;;
          *)
            echo "unknown sandbox phase: $phase" >&2
            exit 2
            ;;
        esac

        exec ${pkgs.util-linux}/bin/setpriv "''${args[@]}" -- "$@"
      '';
    };

  backupToResticConfig = name: backup:
    {
      inherit (backup) paths;
      exclude = backup.exclude;
      extraBackupArgs = [ "--group-by=" ];
      # Opens (or creates) the repository in upstream's pre-start.
      initialize = true;
      package = wrappers.${name};
      passwordFile = "$CREDENTIALS_DIRECTORY/repository-password";
      # The repository location comes from the credential, so the unit carries a path to it
      # rather than the location itself. Not "$CREDENTIALS_DIRECTORY/repository" like
      # passwordFile above: repositoryFile is typed as an absolute path, so it has to name
      # systemd's documented runtime location for the unit's credentials directly. Upstream
      # asserts exactly one of repository/repositoryFile/environmentFile is set.
      repository = null;
      repositoryFile = "/run/credentials/restic-backups-${name}.service/repository";
      # Upstream's `restic-<name>` PATH script bakes the unit's environment into a
      # world-readable store path, and cannot decrypt systemd credentials anyway.
      createWrapper = false;
      pruneOpts = [ ];
      runCheck = false;
      timerConfig = backup.timerConfig;
      # The dynamic user the unit runs as (DynamicUser below).
      user = "restic-${name}";
    };

  # One wrapper per backup, shared by every restic run of it.
  wrappers = lib.mapAttrs wrapperFor cfg.backups;
  resticFor = name: lib.getExe wrappers.${name};

  # Retention, then check. The check runs whatever retention did, so the repository is verified
  # after every backup; a retention failure fails the unit afterwards unless prune.ignoreErrors
  # (useful for append-only repositories).
  maintenanceScript = name: backup:
    let
      restic = resticFor name;
      opts = lib.concatStringsSep " " ([ "--group-by=" ] ++ backup.prune.opts);
    in
    pkgs.writeShellApplication {
      name = "restic-${name}-maintenance";
      text = ''
        retention=0
        ${restic} unlock || retention=$?
        ${restic} forget --prune ${opts} || retention=$?
        ${restic} check
        ${if backup.prune.ignoreErrors then ''
          if [ "$retention" -ne 0 ]; then
            echo "retention failed (exit $retention), ignored: prune.ignoreErrors" >&2
          fi
        '' else ''
          exit "$retention"
        ''}
      '';
    };

  # Every backup reads a read-only btrfs snapshot, so what it reads is one moment in time and the
  # services writing the files keep running. To them the snapshot is what a power cut would have
  # left, which is what a database with a write-ahead log recovers from.
  #   restic-snapshots-cleanup: once per boot, deletes the snapshots a power cut left behind.
  #   restic-snapshot-<name>: holds the snapshot, from its start to its stop. It requires the
  #     cleanup, and the backup requires it, so they run in that order and a failure of one keeps
  #     the next from starting. StopWhenUnneeded= stops it when the backup ends, however it ends.
  #   restic-backups-<name>: has the snapshot's files mounted over the original paths.
  # Creating a snapshot and deleting it are separate writes, so a power cut between them leaves
  # it behind whatever is done here: hence the fixed place and the cleanup.
  snapshotDirectory = "restic-snapshots";
  snapshotPath = name: "/var/lib/${snapshotDirectory}/${name}";
  snapshotUnit = name: "restic-snapshot-${name}";
  cleanupUnit = "restic-snapshots-cleanup";

  # -c: return once the deletion is on disk. Without it a crash can bring the snapshot back.
  deleteSnapshotScript = name:
    pkgs.writeShellApplication {
      name = "${snapshotUnit name}-delete";
      runtimeInputs = [ pkgs.btrfs-progs ];
      text = ''
        if [ -e ${snapshotPath name} ]; then
          btrfs subvolume delete -c ${snapshotPath name}
        fi
      '';
    };

  # Everything in the directory, not only the snapshots of the backups configured now: a renamed
  # or removed backup may have left one too. What is not a snapshot fails it.
  cleanupScript = pkgs.writeShellApplication {
    name = cleanupUnit;
    runtimeInputs = [ pkgs.btrfs-progs ];
    text = ''
      shopt -s nullglob dotglob
      leftovers=("$STATE_DIRECTORY"/*)
      if [ "''${#leftovers[@]}" -gt 0 ]; then
        btrfs subvolume delete -c "''${leftovers[@]}"
      fi
    '';
  };

  # Snapshots the one subvolume holding the backup's paths, and links each path's copy in it as
  # $RUNTIME_DIRECTORY/<index>. Where the subvolume starts is only known here, and with it where
  # in the snapshot a path is: a snapshot of /home has /home/user at user.
  createSnapshotScript = name: backup:
    pkgs.writeShellApplication {
      name = "${snapshotUnit name}-create";
      runtimeInputs = [ pkgs.btrfs-progs pkgs.coreutils pkgs.findutils pkgs.gawk pkgs.gnugrep pkgs.util-linux ];
      text = ''
        snapshot=${snapshotPath name}
        paths=(${lib.escapeShellArgs backup.paths})
        fail() { echo "$*" >&2; exit 1; }

        # Not findmnt --target: that goes by device number, which a bind mount does not change.
        # The host's mounts, not this unit's: ProtectSystem= mounts /root, /home and the state
        # directory over themselves in here.
        mounts=$(findmnt --task 1 --noheadings --list --output TARGET)

        subvolume=
        links=()
        for path in "''${paths[@]}"; do
          real=$(realpath -e -- "$path")
          [ "$(stat -f -c %T -- "$real")" = btrfs ] || fail "$path is not on btrfs, so it cannot be backed up from a snapshot"

          # The top directory of a btrfs subvolume, and nothing else in it, is inode 256. A mount
          # before that is a directory mounted from elsewhere (a bind mount): the snapshot has
          # whatever is under it instead.
          top=$real
          while [ "$(stat -c %i -- "$top")" != 256 ]; do
            if grep -Fxq -- "$top" <<< "$mounts"; then
              fail "$path is in $top, a bind mount, so it cannot be backed up from a snapshot"
            fi
            top=$(dirname -- "$top")
          done
          [ "$top" = "''${subvolume:-$top}" ] || fail "the backup paths span multiple subvolumes: $path is in $top, the ones before it in $subvolume"
          subvolume=$top

          # A mount or a subvolume further down is an empty directory in the snapshot, so what is in
          # it would be missing from the backup without a word. Mounts go by the list: one of a
          # directory in the same subvolume has no device number of its own.
          while IFS= read -r mount; do
            [[ "$mount" != "''${real%/}"/?* ]] || fail "$mount, in $path, is a mount, so what is in it would be missing from the snapshot"
          done <<< "$mounts"

          # Subvolumes do have one. The files are in use, so some may go while this looks.
          device=$(stat -c %d -- "$real")
          other=$(find "$real" -ignore_readdir_race -xdev -type d -printf '%D %p\n' \
            | awk -v device="$device" '$1 != device && !found++ { sub(/^[^ ]* /, ""); print }')
          [ -z "$other" ] || fail "the backup paths span multiple subvolumes: $other, in $path, is a subvolume of its own"

          links+=("$snapshot/''${real#"$subvolume"}")
        done

        btrfs subvolume snapshot -r "$subvolume" "$snapshot"
        for index in "''${!links[@]}"; do
          ln -s -- "''${links[$index]}" "$RUNTIME_DIRECTORY/$index"
        done
      '';
    };

  # What the units handling snapshots run with: root, as btrfs asks for CAP_SYS_ADMIN to delete a
  # subvolume. That capability allows far more than btrfs, which is taken away again: mount and bpf
  # by the system call filter, setns by RestrictNamespaces=. No ProtectProc=, which would hide PID 1
  # and with it the host's mounts.
  snapshotServiceConfig = {
    Type = "oneshot";
    RemainAfterExit = true;
    # Closed to everyone but root: a snapshot holds a copy of everything in the subvolume. The
    # backup gets at its own paths in it through the mounts below.
    StateDirectory = snapshotDirectory;
    StateDirectoryMode = "0700";
    CapabilityBoundingSet = [ "CAP_SYS_ADMIN" ];
    SystemCallFilter = [ "@system-service" "~@privileged" "~@resources" ];
    SystemCallArchitectures = "native";
    NoNewPrivileges = true;
    ProtectSystem = "strict";
    PrivateNetwork = true;
    RestrictAddressFamilies = "none";
    RestrictNamespaces = true;
    PrivateDevices = true;
    PrivateIPC = true;
    ProtectClock = true;
    ProtectControlGroups = true;
    ProtectHostname = true;
    ProtectKernelLogs = true;
    ProtectKernelModules = true;
    ProtectKernelTunables = true;
    LockPersonality = true;
    MemoryDenyWriteExecute = true;
    RestrictRealtime = true;
    RestrictSUIDSGID = true;
    KeyringMode = "private";
    UMask = "0077";
  };

  cleanupService = {
    description = "Delete the restic snapshots a power cut left behind";
    wantedBy = [ "multi-user.target" ];
    # Once per boot: run again under a backup, it would delete the snapshot being read. So it stays
    # active, and a switch leaves it alone. Only if it failed does the next backup run it again.
    restartIfChanged = false;
    serviceConfig = snapshotServiceConfig // {
      ExecStart = lib.getExe cleanupScript;
    };
  };

  credentialPaths = backup: map (credentialPath backup) (credentialNames backup);
  credentialNames = backup: [ "repository" "repository-password" ] ++ backup.backend.credentials;

  snapshotServiceFor = name: backup: {
    description = "btrfs snapshot for the restic backup ${name}";
    requires = [ "${cleanupUnit}.service" ];
    after = [ "${cleanupUnit}.service" ];
    # A restart would pull the snapshot out from under a running backup.
    restartIfChanged = false;
    unitConfig = {
      StopWhenUnneeded = true;
      # The backup's own condition: a backup that is skipped needs no snapshot.
      ConditionPathExists = credentialPaths backup;
    };
    serviceConfig = snapshotServiceConfig // {
      # Also looks at the backup paths, whoever owns them.
      CapabilityBoundingSet = [ "CAP_SYS_ADMIN" "CAP_DAC_READ_SEARCH" ];
      RuntimeDirectory = snapshotUnit name;
      RuntimeDirectoryMode = "0700";
      ExecStart = [
        (lib.getExe (deleteSnapshotScript name))
        (lib.getExe (createSnapshotScript name backup))
      ];
      # Not ExecStop=, which a failed start skips.
      ExecStopPost = lib.getExe (deleteSnapshotScript name);
      # Waits for a btrfs commit, which on an SD card busy with something else can take minutes.
      TimeoutStopSec = "15min";
    };
  };

  # A path as BindReadOnlyPaths= takes it inside double quotes: a bare ":" would end it and a bare
  # "%" start a specifier. systemd only warns about a line it cannot parse, and then runs the unit
  # without that mount. Not \" for a quote, which ends the string all the same.
  escapeBindPath = lib.replaceStrings [ "\\" "\"" ":" "%" ] [ "\\\\" "\\x22" "\\:" "%%" ];

  # The unit restic runs in, upstream's restic-backups-<name> with its timer. It runs as a
  # dynamic user holding only CAP_DAC_READ_SEARCH (read any file, whatever its owner and mode),
  # and what restic may touch is decided per run by the Landlock sandbox above, not by mounts: the
  # ones here only swap the backup paths for their copies in the snapshot. The systemd hardening
  # below is the second layer.
  serviceConfigFor = name: backup:
    {
      requires = [ "${snapshotUnit name}.service" ];
      after = [ "${snapshotUnit name}.service" ];
      environment = {
        # The system CA store: security.pki.caBundle is the bundle /etc/ssl/certs points at, built
        # from security.pki.certificateFiles, so a test CA added there is trusted here too.
        SSL_CERT_FILE = config.security.pki.caBundle;
      };
      unitConfig.ConditionPathExists = credentialPaths backup;
      serviceConfig = {
        # The snapshot's files, at the paths they were taken from: the repository, the excludes and
        # the sandbox all go by the original paths. A missing source fails the unit, so restic
        # never falls back to the live files or to an empty directory.
        BindReadOnlyPaths = lib.imap0 (index: path: ''"/run/${snapshotUnit name}/${toString index}:${escapeBindPath path}"'') backup.paths;
        # Backend/repo secrets are systemd-creds-encrypted blobs on disk, decrypted at
        # runtime into $CREDENTIALS_DIRECTORY (never plaintext at rest, never in git/store).
        LoadCredentialEncrypted = map (credential: "${credential}:${credentialPath backup credential}") (credentialNames backup);
        DynamicUser = true;
        AmbientCapabilities = [ "CAP_DAC_READ_SEARCH" ];
        CapabilityBoundingSet = [ "CAP_DAC_READ_SEARCH" ];
        # The capability does not apply to files of uids outside a user namespace.
        PrivateUsers = false;
        # @sandbox for Landlock, capset for setpriv (it sets capabilities even when told to change
        # none), which ~@privileged would take. ~@privileged also takes open_by_handle_at, the
        # other way CAP_DAC_READ_SEARCH reaches files by handle rather than by path.
        SystemCallFilter = [ "@system-service" "@sandbox" "~@privileged" "capset" ];
        NoNewPrivileges = true;
        ProtectKernelTunables = true;
        ProtectKernelModules = true;
        ProtectKernelLogs = true;
        ProtectControlGroups = true;
        RestrictSUIDSGID = true;
        KeyringMode = "private";
        ProtectClock = true;
        RestrictRealtime = true;
        PrivateDevices = true;
        PrivateTmp = true;
        ProtectHostname = true;
        SystemCallArchitectures = "native";
        RestrictNamespaces = true;
        LockPersonality = true;
        RestrictAddressFamilies = [ "AF_INET" "AF_INET6" ];
        ProtectProc = "noaccess";
        RemoveIPC = true;
        ProtectSystem = "strict";
        ProtectHome = "read-only";
        UMask = "0077";
        # After upstream's pre-start (repository init): clear stale locks, which the backup would
        # trip over.
        ExecStartPre = lib.mkAfter [ "${resticFor name} unlock" ];
        # After upstream's backup command.
        ExecStart = lib.mkAfter [ (lib.getExe (maintenanceScript name backup)) ];
      };
    };
in
{
  options.common.restic.backups = lib.mkOption {
    description = "Named restic backups using systemd credentials.";
    default = { };
    type = lib.types.attrsOf (lib.types.submodule ({ name, config, ... }: {
      options = {
        credentialDirectory = lib.mkOption {
          type = lib.types.str;
          example = "/etc/credentials/restic/${name}";
          description = ''
            Directory holding the systemd-creds-encrypted blobs this backup needs: `repository`
            (the full restic repository string, scheme included), `repository-password`, and the
            files named by {option}`backend.credentials`. The repository location lives here
            rather than in the configuration so it stays out of the store and out of git.
          '';
        };

        backend = lib.mkOption {
          type = lib.types.submodule {
            options = {
              type = lib.mkOption {
                type = lib.types.enum [ "rest" "s3" ];
              };

              credentials = lib.mkOption {
                type = lib.types.listOf lib.types.str;
                description = "Backend credential filenames in credentialDirectory.";
              };
            };
          };
        };

        paths = lib.mkOption {
          type = lib.types.listOf lib.types.str;
          example = [ "/home/sashee" ];
          description = ''
            Directories to back up. They are read from a btrfs snapshot taken as the backup starts,
            so the services using them keep running. They have to be in one btrfs subvolume, owned by
            root, with no other subvolume or mount inside: the backup fails otherwise.
          '';
        };

        exclude = lib.mkOption {
          type = lib.types.listOf lib.types.str;
          default = [ ];
          example = [ ".stversions" "/home/*/.cache" ];
          description = "Patterns to exclude from backups.";
        };

        prune = {
          ignoreErrors = lib.mkOption {
            type = lib.types.bool;
            default = false;
            description = "Whether prune failures should be ignored, useful for append-only repositories.";
          };

          opts = lib.mkOption {
            type = lib.types.listOf lib.types.str;
            default = [
              "--keep-daily 7"
              "--keep-weekly 4"
              "--keep-monthly 12"
            ];
            description = "Options passed to restic forget --prune.";
          };
        };

        timerConfig = lib.mkOption {
          type = lib.types.nullOr (lib.types.attrsOf lib.types.anything);
          default = {
            OnCalendar = "daily";
            Persistent = true;
            RandomizedDelaySec = "1h";
          };
          description = "systemd timer configuration for the backup.";
        };

        # Removed: the backup runs as a dynamic user now, and reads a snapshot rather than stopping
        # services. Kept, hidden, so that a configuration still setting them is told why below,
        # rather than that the option does not exist. (lib.mkRemovedOptionModule cannot be used in
        # a submodule: it asserts through `assertions`, which a submodule does not have.)
        stopServices = lib.mkOption {
          type = lib.types.nullOr (lib.types.listOf lib.types.str);
          default = null;
          visible = false;
          description = "Removed; the backup reads a btrfs snapshot.";
        };

        user = lib.mkOption {
          type = lib.types.nullOr lib.types.str;
          default = null;
          visible = false;
          description = "Removed; the backup runs as the dynamic user `restic-<name>`.";
        };

        sandbox = lib.mkOption {
          type = lib.types.package;
          readOnly = true;
          internal = true;
          description = ''
            The launcher every restic run of this backup goes through:
            `restic-<name>-sandbox repository|backup <command>...` runs the command under the
            backup's Landlock ruleset for that phase. Exposed so tests can probe the sandbox
            from inside.
          '';
        };
      };

      config.sandbox = sandboxFor name config;
    }));
  };

  config = lib.mkIf (cfg.backups != { }) {
    assertions = lib.concatLists (lib.mapAttrsToList
      (name: backup: [
        {
          assertion = backup.stopServices == null;
          message = "common.restic.backups.${name}.stopServices has been removed: the backup reads a btrfs snapshot, so no service has to be stopped for it. Remove the setting.";
        }
        {
          # systemd checks the dynamic user's name only when the unit starts, and then refuses
          # to run it at all.
          assertion = builtins.match "[A-Za-z0-9_-]+" name != null && lib.stringLength "restic-${name}" <= 31;
          message = "common.restic.backups.${name}: the backup runs as the dynamic user restic-${name}, so its name must be at most 24 characters of [A-Za-z0-9_-].";
        }
        {
          assertion = backup.user == null;
          message = "common.restic.backups.${name}.user has been removed: the backup runs as the dynamic user restic-${name}, which reads its paths whatever their owner (CAP_DAC_READ_SEARCH, confined by Landlock). Remove the setting.";
        }
      ])
      cfg.backups);

    services.restic.backups = lib.mapAttrs backupToResticConfig cfg.backups;
    systemd.services =
      lib.mapAttrs'
        (name: backup: lib.nameValuePair "restic-backups-${name}" (serviceConfigFor name backup))
        cfg.backups
      // lib.mapAttrs'
        (name: backup: lib.nameValuePair (snapshotUnit name) (snapshotServiceFor name backup))
        cfg.backups
      // { ${cleanupUnit} = cleanupService; };
  };
}
