{ config, lib, pkgs, ... }:

let
  cfg = config.common.monitoring;

  resticBackups = lib.attrNames config.common.restic.backups;
  resticBackupArgs = lib.concatMapStringsSep " " lib.escapeShellArg resticBackups;

  excludeFsTypePattern = lib.concatStringsSep "|" (map lib.escapeShellArg cfg.diskSpace.excludeFsTypes);

  # systemd has no "last successful run" timestamp, so monitored units record one
  # via OnSuccess into this directory; the checks read the marker's age.
  successDir = "/var/lib/common-monitoring";
  markerPath = unit: "${successDir}/${unit}.last-success";
  recordServiceName = name: "common-monitoring-record-${name}";

  recordSuccess = pkgs.writeShellApplication {
    name = "common-monitoring-record-success";
    runtimeInputs = [ cfg.tools.coreutils ];
    text = ''
      target="$1"
      mkdir -p "$(dirname "$target")"
      tmp="$(mktemp "$target.XXXXXX")"
      date +%s > "$tmp"
      # mktemp creates 0600, which would leave this unreadable by the measurement producer --
      # a DynamicUser unit that reports the same age as `system.unit.last_success_seconds_ago`.
      # The file holds one unix timestamp and nothing else, so it is world-readable, as the
      # connectivity-watchdog marker already is. Set before the rename so the file is never
      # briefly unreadable at its final path.
      chmod 0644 "$tmp"
      mv -f "$tmp" "$target"
    '';
  };

  # Units whose last-successful-run age the monitoring checks track. `name` is the
  # systemd.services.<name> key (no .service); `unit` is the full unit name.
  monitoredUnits =
    lib.optionals cfg.restic.enable
      (map (b: rec { name = "restic-backups-${b}"; unit = "${name}.service"; }) resticBackups)
    ++ lib.optional (cfg.autoUpgrade.enable && config.system.autoUpgrade.enable)
      { name = "nixos-upgrade"; unit = "nixos-upgrade.service"; }
    ++ lib.optional (cfg.nixGc.enable && config.nix.gc.automatic)
      {
        name = "nix-gc";
        unit = "nix-gc.service";
        # nix-gc carries an ExecCondition (modules/nix-settings.nix) that skips the run while
        # an upgrade is in flight, so "the unit finished without failing" no longer implies
        # "a collection happened". Recording from ExecStartPost makes the marker track real
        # work by construction: ExecStartPost cannot run unless ExecStart did. Whether
        # OnSuccess would also be safe here is untested -- and not worth depending on, since
        # getting it wrong means the check reports healthy GCs that never ran, which is
        # precisely the silent-green failure it exists to catch.
        # tests/nix-gc-upgrade-exclusion.nix asserts a skipped GC leaves the marker alone.
        recordVia = "execStartPost";
      };

  monitorScript = pkgs.writeShellApplication {
    name = "common-monitoring-checks";
    runtimeInputs = [
      cfg.tools.coreutils
      cfg.tools.curl
      cfg.tools.findutils
      cfg.tools.gawk
      cfg.tools.gnugrep
      cfg.tools.jq
      cfg.tools.nftables
      cfg.tools.smartmontools
      cfg.tools.systemd
      cfg.tools.util-linux
    ];
    text = ''
      log_file="$(mktemp)"
      report_failed=0
      checks_failed=0
      report_enabled=${lib.escapeShellArg (lib.boolToString cfg.report.enable)}
      smart_enabled=${lib.escapeShellArg (lib.boolToString cfg.smart.enable)}
      restic_enabled=${lib.escapeShellArg (lib.boolToString cfg.restic.enable)}
      boot_partition_enabled=${lib.escapeShellArg (lib.boolToString cfg.bootPartition.enable)}
      btrfs_scrub_enabled=${lib.escapeShellArg (lib.boolToString cfg.btrfsScrub.enable)}
      disk_space_enabled=${lib.escapeShellArg (lib.boolToString cfg.diskSpace.enable)}
      monitoring_auto_upgrade_enabled=${lib.escapeShellArg (lib.boolToString cfg.autoUpgrade.enable)}
      system_auto_upgrade_enabled=${lib.escapeShellArg (lib.boolToString config.system.autoUpgrade.enable)}
      nix_gc_enabled=${lib.escapeShellArg (lib.boolToString cfg.nixGc.enable)}
      nix_gc_automatic_enabled=${lib.escapeShellArg (lib.boolToString config.nix.gc.automatic)}
      generations_enabled=${lib.escapeShellArg (lib.boolToString cfg.generations.enable)}
      iroh_ssh_enabled=${lib.escapeShellArg (lib.boolToString cfg.irohSsh.enable)}
      iroh_ssh_firewall_managed=${lib.escapeShellArg (lib.boolToString (config.networking.firewall.enable && config.networking.nftables.enable))}
      restic_backups=(${resticBackupArgs})
      flake_lock=${lib.escapeShellArg (if cfg.flakeLock.path == null then "" else cfg.flakeLock.path)}
      flake_lock_input=${lib.escapeShellArg cfg.flakeLock.input}

      # Captured at start, written at end: an engagement that fires while the
      # checks run compares as after this run and is reported next run.
      run_started_seconds="$(date +%s)"
      last_run_marker="${successDir}/common-monitoring.last-run"

      cleanup() {
        rm -f "$log_file"
      }
      trap cleanup EXIT

      log() {
        printf '%s\n' "$*" | tee -a "$log_file"
      }

      fail() {
        checks_failed=1
        log "[FAIL] $*"
      }

      ok() {
        log "[OK] $*"
      }

      skip() {
        log "[SKIP] $*"
      }

      info() {
        log "[INFO] $*"
      }

      parse_duration_seconds() {
        value="$1"
        number="''${value%[smhd]}"
        unit="''${value#"$number"}"

        case "$unit" in
          s) printf '%s\n' "$number" ;;
          m) printf '%s\n' "$((number * 60))" ;;
          h) printf '%s\n' "$((number * 60 * 60))" ;;
          d) printf '%s\n' "$((number * 24 * 60 * 60))" ;;
          *)
            log "[FAIL] unsupported duration '$value'; use Ns, Nm, Nh, or Nd"
            checks_failed=1
            printf '%s\n' 0
            ;;
        esac
      }

      report_url() {
        if [ "$report_enabled" != "true" ]; then
          return 0
        fi

        if [ -z "''${CREDENTIALS_DIRECTORY:-}" ]; then
          log "[FAIL] CREDENTIALS_DIRECTORY is not set"
          report_failed=1
          return 1
        fi

        url_file="$CREDENTIALS_DIRECTORY/${cfg.report.urlCredential}"
        if [ ! -r "$url_file" ]; then
          log "[FAIL] monitoring report URL credential is missing: ${cfg.report.urlCredential}"
          report_failed=1
          return 1
        fi

        url="$(cat "$url_file")"
        printf '%s\n' "''${url%/}"
      }

      post_healthchecks() {
        if [ "$report_enabled" != "true" ]; then
          return 0
        fi

        suffix="$1"
        body_file="''${2:-}"

        url="$(report_url)" || return 1
        target="$url$suffix"

        if [ -n "$body_file" ]; then
          curl --retry 3 --fail --show-error --silent \
            --header 'Content-Type: text/plain; charset=utf-8' \
            --data-binary "@$body_file" \
            "$target" >/dev/null || report_failed=1
        else
          curl --retry 3 --fail --show-error --silent \
            --request POST \
            "$target" >/dev/null || report_failed=1
        fi
      }

      check_unit_recent() {
        label="$1"
        unit="$2"
        max_age="$3"
        max_seconds="$(parse_duration_seconds "$max_age")"

        # Alert when there has been no successful run within max_age. The unit
        # records its last success time (epoch) into this marker via OnSuccess;
        # failed runs in between never touch it, so they are correctly ignored.
        marker="${successDir}/$unit.last-success"
        if [ ! -r "$marker" ]; then
          fail "$label: $unit has no successful run recorded"
          return 0
        fi

        last_seconds="$(cat "$marker")"
        now_seconds="$(date +%s)"
        age_seconds="$((now_seconds - last_seconds))"
        last_when="$(date -u -d "@$last_seconds" +%Y-%m-%dT%H:%M:%SZ)"

        if [ "$age_seconds" -gt "$max_seconds" ]; then
          fail "$label: $unit last succeeded at $last_when, older than $max_age"
        else
          ok "$label: $unit last succeeded at $last_when"
        fi
      }

      check_smart() {
        if [ "$smart_enabled" != "true" ]; then
          skip "smart: disabled"
          return 0
        fi

        scan_json="$(smartctl --scan-open --json 2>/dev/null || true)"
        devices="$(printf '%s' "$scan_json" | jq -r '.devices[]? | [.name, (.type // "")] | @tsv' 2>/dev/null || true)"

        if [ -z "$devices" ]; then
          skip "smart: no SMART-capable devices discovered"
          return 0
        fi

        while IFS=$'\t' read -r device type; do
          [ -n "$device" ] || continue

          if [ -n "$type" ]; then
            health_json="$(smartctl --json --health --all -d "$type" "$device" 2>/dev/null || true)"
          else
            health_json="$(smartctl --json --health --all "$device" 2>/dev/null || true)"
          fi

          if printf '%s' "$health_json" | jq -e '.smart_status.passed == true' >/dev/null 2>&1; then
            ok "smart: $device reports healthy"
          else
            fail "smart: $device does not report healthy SMART status"
          fi
        done <<< "$devices"
      }

      check_restic() {
        if [ "$restic_enabled" != "true" ]; then
          skip "restic: disabled"
          return 0
        fi

        if [ "''${#restic_backups[@]}" -eq 0 ]; then
          skip "restic: no backups configured"
          return 0
        fi

        for backup in "''${restic_backups[@]}"; do
          check_unit_recent "restic $backup" "restic-backups-$backup.service" "${cfg.restic.maxAge}"
        done
      }

      check_disk_space() {
        if [ "$disk_space_enabled" != "true" ]; then
          skip "disk-space: disabled"
          return 0
        fi

        while read -r target fstype pcent used_bytes size_bytes; do
          [ -n "$target" ] || continue
          case "$fstype" in
            ${excludeFsTypePattern}) continue ;;
          esac

          used="''${pcent%\%}"
          used_h="$(numfmt --to=iec "$used_bytes")"
          size_h="$(numfmt --to=iec "$size_bytes")"
          if [ "$used" -gt "${toString cfg.diskSpace.maxUsedPercent}" ]; then
            fail "disk-space: $target is $used% full, above ${toString cfg.diskSpace.maxUsedPercent}% ($used_h / $size_h)"
          else
            ok "disk-space: $target is $used% full ($used_h / $size_h)"
          fi
        # df lists every btrfs subvolume that is mounted, all with the same figures: one line per
        # filesystem is enough.
        done < <(df --local -B1 --output=source,target,fstype,pcent,used,size \
          | awk 'NR > 1 && !($3 == "btrfs" && seen[$1]++) { print $2, $3, $4, $5, $6 }')
      }

      # The scrub unit's own state cannot answer this: it fails on uncorrectable errors, but the
      # next day's run finds a finished scrub, skips and succeeds. btrfs-progs' status file keeps
      # the last scrub's counts until the next one, one line per device.
      check_btrfs_scrub() {
        if [ "$btrfs_scrub_enabled" != "true" ]; then
          skip "btrfs-scrub: disabled"
          return 0
        fi

        uuid="$(findmnt -no UUID / || true)"
        if [ -z "$uuid" ]; then
          fail "btrfs-scrub: cannot tell the UUID of /"
          return 0
        fi

        status_file="/var/lib/btrfs/scrub.status.$uuid"
        if [ ! -e "$status_file" ]; then
          skip "btrfs-scrub: / has not been scrubbed yet"
          return 0
        fi

        # Prints the sum and whether every device's scrub ran to its end, or nothing if any
        # device's line lacks the count: an unreadable result must not pass for a clean one.
        result="$(awk -F'|' -v prefix="$uuid:" '
          index($1, prefix) == 1 {
            devices++
            delete field
            for (i = 2; i <= NF; i++) { split($i, kv, ":"); field[kv[1]] = kv[2] }
            if (field["uncorrectable_errors"] ~ /^[0-9]+$/) counted++
            errors += field["uncorrectable_errors"]
            if (field["finished"] == 1 && field["canceled"] == 0) finished++
          }
          END {
            if (devices > 0 && counted == devices)
              print errors, (finished == devices ? "finished" : "unfinished")
          }
        ' "$status_file")"
        read -r errors state <<< "$result"
        when="$(date -u -r "$status_file" +%Y-%m-%dT%H:%M:%SZ)"

        if [ -z "$errors" ]; then
          fail "btrfs-scrub: cannot read the last scrub's result from $status_file"
        elif [ "$errors" -gt 0 ]; then
          fail "btrfs-scrub: / last scrub ($state, $when) found $errors uncorrectable errors"
        else
          ok "btrfs-scrub: / last scrub ($state, $when) found no uncorrectable errors"
        fi
      }

      check_boot_partition() {
        if [ "$boot_partition_enabled" != "true" ]; then
          skip "boot-partition: disabled"
          return 0
        fi

        ${lib.optionalString cfg.bootPartition.enable ''
          if result="$(${lib.getExe config.common.bootPartitionCheck.command} 2>&1)"; then
            ok "boot-partition: $result"
          else
            while IFS= read -r problem; do
              fail "boot-partition: $problem"
            done <<< "$result"
          fi
        ''}
      }

      check_auto_upgrade() {
        if [ "$monitoring_auto_upgrade_enabled" != "true" ]; then
          skip "auto-upgrade: disabled"
          return 0
        fi

        if [ "$system_auto_upgrade_enabled" != "true" ]; then
          skip "auto-upgrade: system.autoUpgrade is disabled"
          return 0
        fi

        check_unit_recent "auto-upgrade" "nixos-upgrade.service" "${cfg.autoUpgrade.maxAge}"
      }

      check_nix_gc() {
        if [ "$nix_gc_enabled" != "true" ]; then
          skip "nix-gc: disabled"
          return 0
        fi

        if [ "$nix_gc_automatic_enabled" != "true" ]; then
          skip "nix-gc: nix.gc.automatic is disabled"
          return 0
        fi

        check_unit_recent "nix-gc" "nix-gc.service" "${cfg.nixGc.maxAge}"
      }

      check_iroh_ssh() {
        if [ "$iroh_ssh_enabled" != "true" ]; then
          skip "iroh-ssh: disabled"
          return 0
        fi

        # A skipped (missing credential) or restart-looping unit reads as
        # inactive and must alert: it is exactly the broken-remote-management
        # state monitoring exists to catch. A running-but-unreachable tunnel
        # is caught via the failsafe rule below: the failsafe watchdog probes
        # the tunnel end-to-end and opens port 22 when it stops answering.
        state="$(systemctl is-active iroh-ssh.service || true)"
        if [ "$state" != "active" ]; then
          fail "iroh-ssh: iroh-ssh.service is $state"
          return 0
        fi

        if [ "$iroh_ssh_firewall_managed" != "true" ]; then
          ok "iroh-ssh: service running"
          return 0
        fi

        # "Port 22 closed" = the failsafe's tagged runtime rule is absent from
        # the firewall's input-allow chain (there is no static 22-accept).
        # Capture instead of grep -q to avoid SIGPIPE-under-pipefail traps.
        if [ -n "$(nft list chain inet nixos-fw input-allow | grep -F 'iroh-ssh-failsafe' || true)" ]; then
          fail "iroh-ssh: failsafe engaged, port 22 open (tunnel not answering)"
          return 0
        fi

        # Engaged-and-recovered since the previous run: the failsafe refreshes
        # this marker (epoch seconds) on every iteration it holds port 22 open
        # (see modules/iroh-ssh.nix). Missing marker = never engaged, which
        # also covers hosts with the failsafe disabled. Missing last-run
        # marker = first run, so a pre-existing engagement is reported once.
        last_engaged=0
        if [ -r /var/lib/iroh-ssh-failsafe/last-engaged ]; then
          last_engaged="$(cat /var/lib/iroh-ssh-failsafe/last-engaged)"
        fi
        prev_run=0
        if [ -r "$last_run_marker" ]; then
          prev_run="$(cat "$last_run_marker")"
        fi
        if [ "$last_engaged" -gt "$prev_run" ]; then
          engaged_when="$(date -u -d "@$last_engaged" +%Y-%m-%dT%H:%M:%SZ)"
          fail "iroh-ssh: failsafe engaged at $engaged_when, since the previous monitoring run"
        else
          ok "iroh-ssh: service running, port 22 closed"
        fi
      }

      check_generations() {
        if [ "$generations_enabled" != "true" ]; then
          skip "generations: disabled"
          return 0
        fi

        count="$(find /nix/var/nix/profiles -maxdepth 1 -name 'system-*-link' | wc -l)"
        if [ "$count" -gt "${toString cfg.generations.maxCount}" ]; then
          fail "generations: $count system generations, above ${toString cfg.generations.maxCount}"
        else
          ok "generations: $count system generations"
        fi
      }

      log "host=${config.networking.hostName}"
      log "started=$(date --iso-8601=seconds)"

      info "kernel: $(uname -r)"
      info "booted: $(date -u -d "@$(( $(date +%s) - $(cut -d. -f1 /proc/uptime) ))" +%Y-%m-%dT%H:%M:%SZ)"

      # Report the deployed `common` source, read from the host's flake.lock. Purely
      # informational (never affects status); the file is world-readable on real hosts.
      # branch appears only when the flake input pins a ref (original.ref).
      if [ -n "$flake_lock" ] && [ -r "$flake_lock" ]; then
        c_type="$(jq -r --arg n "$flake_lock_input" '.nodes[$n].locked.type // ""' "$flake_lock")"
        c_owner="$(jq -r --arg n "$flake_lock_input" '.nodes[$n].locked.owner // ""' "$flake_lock")"
        c_repo="$(jq -r --arg n "$flake_lock_input" '.nodes[$n].locked.repo // ""' "$flake_lock")"
        c_url="$(jq -r --arg n "$flake_lock_input" '.nodes[$n].locked.url // ""' "$flake_lock")"
        c_rev="$(jq -r --arg n "$flake_lock_input" '.nodes[$n].locked.rev // "unknown"' "$flake_lock")"
        c_ref="$(jq -r --arg n "$flake_lock_input" '.nodes[$n].original.ref // empty' "$flake_lock")"
        c_modified="$(jq -r --arg n "$flake_lock_input" '.nodes[$n].locked.lastModified // empty' "$flake_lock")"
        case "$c_type" in
          github) c_repo_url="https://github.com/$c_owner/$c_repo" ;;
          gitlab) c_repo_url="https://gitlab.com/$c_owner/$c_repo" ;;
          sourcehut) c_repo_url="https://git.sr.ht/$c_owner/$c_repo" ;;
          *) c_repo_url="''${c_url:-$c_type:$c_owner/$c_repo}" ;;
        esac
        if [ -n "$c_modified" ]; then
          c_when="$(date -u -d "@$c_modified" +%Y-%m-%dT%H:%M:%SZ)"
        else
          c_when="unknown"
        fi
        c_line="common: repo=$c_repo_url"
        [ -n "$c_ref" ] && c_line="$c_line branch=$c_ref"
        c_line="$c_line rev=$c_rev lastModified=$c_when"
        info "$c_line"
      elif [ -n "$flake_lock" ]; then
        info "common: $flake_lock not readable"
      fi

      post_healthchecks "/start"

      check_smart
      check_restic
      check_disk_space
      check_btrfs_scrub
      check_boot_partition
      check_auto_upgrade
      check_nix_gc
      check_generations
      check_iroh_ssh

      log "finished=$(date --iso-8601=seconds)"

      if [ "$checks_failed" -eq 0 ]; then
        log "status=ok"
      else
        log "status=failed"
      fi

      log_payload="$(mktemp)"
      trap 'rm -f "$log_file" "$log_payload"' EXIT
      tail -c ${toString cfg.report.maxLogBytes} "$log_file" > "$log_payload"
      post_healthchecks "/log" "$log_payload"

      if [ "$checks_failed" -eq 0 ]; then
        post_healthchecks ""
      else
        post_healthchecks "/fail"
      fi

      # Advance only when this run's report went out (or reporting is off):
      # findings that never reached the operator must not swallow an
      # engagement -- it re-reports next run instead (duplicates are safe).
      # mktemp targets the marker's own directory, not $TMPDIR: PrivateTmp
      # puts /tmp on another filesystem and a cross-fs mv is not atomic.
      if [ "$report_failed" -eq 0 ]; then
        tmp="$(mktemp "$last_run_marker.XXXXXX")"
        printf '%s\n' "$run_started_seconds" > "$tmp"
        mv -f "$tmp" "$last_run_marker"
      fi

      if [ "$checks_failed" -ne 0 ] || [ "$report_failed" -ne 0 ]; then
        exit 1
      fi
    '';
  };
in
{
  options.common.monitoring = {
    enable = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = "Whether to run common laptop health monitoring checks.";
    };

    timerConfig = lib.mkOption {
      type = lib.types.attrsOf lib.types.anything;
      default = {
        OnCalendar = "daily";
        Persistent = true;
        RandomizedDelaySec = "10m";
      };
      description = "systemd timer configuration for common monitoring.";
    };

    report = {
      enable = lib.mkOption {
        type = lib.types.bool;
        default = true;
        description = "Whether to report monitoring results to a Healthchecks-compatible URL.";
      };

      credentialDirectory = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        description = ''
          Directory containing the Healthchecks URL credential. Required when
          reporting is enabled; left unset so a host cannot silently forget it.
        '';
      };

      urlCredential = lib.mkOption {
        type = lib.types.str;
        default = "healthchecks-url";
        description = "Credential filename containing the base Healthchecks ping URL.";
      };

      maxLogBytes = lib.mkOption {
        type = lib.types.ints.positive;
        default = 100000;
        description = "Maximum number of log bytes to send to the reporting endpoint.";
      };
    };

    tools = {
      coreutils = lib.mkPackageOption pkgs "coreutils" { };
      curl = lib.mkPackageOption pkgs "curl" { };
      findutils = lib.mkPackageOption pkgs "findutils" { };
      gawk = lib.mkPackageOption pkgs "gawk" { };
      gnugrep = lib.mkPackageOption pkgs "gnugrep" { };
      jq = lib.mkPackageOption pkgs "jq" { };
      nftables = lib.mkPackageOption pkgs "nftables" { };
      smartmontools = lib.mkPackageOption pkgs "smartmontools" { };
      systemd = lib.mkPackageOption pkgs "systemd" { };
      util-linux = lib.mkPackageOption pkgs "util-linux" { };
    };

    smart.enable = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = "Whether to auto-discover SMART-capable disks and check their health.";
    };

    diskSpace = {
      enable = lib.mkOption {
        type = lib.types.bool;
        default = true;
        description = "Whether to check local filesystem usage.";
      };

      maxUsedPercent = lib.mkOption {
        type = lib.types.ints.between 1 99;
        default = 85;
        description = "Maximum allowed used percentage for local filesystems.";
      };

      excludeFsTypes = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        default = import ../lib/exclude-fs-types.nix;
        description = "Filesystem types ignored by the disk-space check.";
      };
    };

    btrfsScrub.enable = lib.mkOption {
      type = lib.types.bool;
      default = (config.common ? btrfsScrub) && config.common.btrfsScrub.enable;
      defaultText = lib.literalExpression "config.common.btrfsScrub.enable";
      description = ''
        Whether to check that the last btrfs scrub of the root filesystem found no
        uncorrectable errors. Fails until a later scrub is clean, so after repairing the
        damage run `btrfs scrub start -B /` to clear it.
      '';
    };

    bootPartition.enable = lib.mkOption {
      type = lib.types.bool;
      default = (config.common ? bootPartitionCheck) && config.common.bootPartitionCheck.enable;
      defaultText = lib.literalExpression "config.common.bootPartitionCheck.enable";
      description = "Whether to check that the partition table and the boot partition are intact.";
    };

    restic = {
      enable = lib.mkOption {
        type = lib.types.bool;
        default = true;
        description = "Whether to check configured restic backup services.";
      };

      maxAge = lib.mkOption {
        type = lib.types.str;
        default = "14d";
        description = "Maximum age of the last successful restic backup run. Supports Ns, Nm, Nh, Nd.";
      };
    };

    autoUpgrade = {
      enable = lib.mkOption {
        type = lib.types.bool;
        default = true;
        description = "Whether to check the automatic NixOS upgrade service.";
      };

      maxAge = lib.mkOption {
        type = lib.types.str;
        default = "14d";
        description = "Maximum age of the last successful auto-upgrade run. Supports Ns, Nm, Nh, Nd.";
      };
    };

    nixGc = {
      enable = lib.mkOption {
        type = lib.types.bool;
        default = true;
        description = "Whether to check that automatic nix garbage collection runs successfully.";
      };

      maxAge = lib.mkOption {
        type = lib.types.str;
        default = "14d";
        description = "Maximum age of the last successful nix-gc run. Supports Ns, Nm, Nh, Nd.";
      };
    };

    generations = {
      enable = lib.mkOption {
        type = lib.types.bool;
        default = true;
        description = "Whether to check the number of NixOS system generations.";
      };

      maxCount = lib.mkOption {
        type = lib.types.ints.positive;
        default = 20;
        description = "Maximum allowed number of NixOS system generations.";
      };
    };

    irohSsh.enable = lib.mkOption {
      type = lib.types.bool;
      default = (config.common ? irohSsh) && config.common.irohSsh.enable;
      defaultText = lib.literalExpression "config.common.irohSsh.enable";
      description = ''
        Whether to check that the iroh SSH tunnel service is running and that
        its failsafe has not opened firewall port 22. A stopped service fails
        the check even when the credential is simply missing — a lost
        credential is exactly the broken-remote-management state to alert on.
        Also fails when the failsafe engaged since the previous monitoring
        run, even if it has already recovered.
      '';
    };

    flakeLock = {
      path = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = "/etc/nixos/flake.lock";
        description = ''
          Path to the deployed flake.lock. The report includes the locked input's
          rev/narHash/lastModified so it records which `common` the host is running.
          Set to null to omit the line.
        '';
      };

      input = lib.mkOption {
        type = lib.types.str;
        default = "common";
        description = "flake.lock node name whose locked revision is reported.";
      };
    };
  };

  config = lib.mkIf cfg.enable {
    assertions = [
      {
        assertion = !cfg.report.enable || cfg.report.credentialDirectory != null;
        message = "common.monitoring.report.credentialDirectory must be set when monitoring reporting is enabled (or set common.monitoring.report.enable = false).";
      }
    ];

    systemd.tmpfiles.rules = [ "d ${successDir} 0755 root root -" ];

    systemd.services = lib.mkMerge ([
      {
        common-monitoring = {
          description = "Common system health monitoring";
          serviceConfig = {
            Type = "oneshot";
            ExecStart = lib.getExe monitorScript;
            # Writable hole for the last-run marker: ProtectSystem=strict makes
            # all of /var/lib read-only for this unit (the .last-success
            # markers are written by the separate record units).
            StateDirectory = "common-monitoring";
            # The report URL is a systemd-creds-encrypted blob on disk (create with
            # `systemd-creds encrypt --name=<urlCredential> …`); systemd decrypts it into
            # $CREDENTIALS_DIRECTORY at runtime. Encrypted at rest; never in git/the store.
            LoadCredentialEncrypted = lib.mkIf (cfg.report.enable && cfg.report.credentialDirectory != null) [
              "${cfg.report.urlCredential}:${cfg.report.credentialDirectory}/${cfg.report.urlCredential}"
            ];
            NoNewPrivileges = true;
            ProtectSystem = "strict";
            ProtectHome = "read-only";
            PrivateTmp = true;
            ProtectKernelTunables = true;
            ProtectKernelModules = true;
            ProtectControlGroups = true;
            RestrictSUIDSGID = true;
            LockPersonality = true;
            SystemCallArchitectures = "native";
          };
        };
      }
    ] ++ map (m:
      let
        recordCmd = "${lib.getExe recordSuccess} ${markerPath m.unit}";
      in
      if (m.recordVia or "onSuccess") == "execStartPost" then {
        # For units that can be skipped by an ExecCondition -- see the nix-gc entry in
        # monitoredUnits for why the marker must hang off ExecStart having actually run.
        ${m.name}.serviceConfig.ExecStartPost = recordCmd;
      } else {
        # Record the unit's last successful run; started by the unit's OnSuccess.
        ${recordServiceName m.name} = {
          description = "Record last successful run of ${m.unit}";
          serviceConfig = {
            Type = "oneshot";
            ExecStart = recordCmd;
          };
        };
        # Have the monitored unit record success without touching its own ExecStart.
        # Deliberately not ExecStartPost here: nixos-upgrade already uses ExecStartPost for
        # its reboot hook, and OnSuccess cannot fail the unit it is attached to.
        ${m.name} = {
          unitConfig.OnSuccess = "${recordServiceName m.name}.service";
        };
      }
    ) monitoredUnits);

    systemd.timers.common-monitoring = {
      wantedBy = [ "timers.target" ];
      timerConfig = cfg.timerConfig // {
        Unit = "common-monitoring.service";
      };
    };
  };
}
