{ config, lib, pkgs, ... }:

let
  cfg = config.common.autoUpgrade;

  planParse = import ../lib/upgrade-plan-parse.nix { inherit pkgs; };

  flakeParts = if cfg.flake == null then [ ] else lib.splitString "#" cfg.flake;
  flakeRoot = if cfg.flake == null then null else builtins.head flakeParts;

  # `nixos-rebuild --flake /etc/nixos` with no '#attr' resolves to
  # nixosConfigurations.<hostname>; mirror that fallback or the prebuild below would
  # instantiate a different configuration than the rebuild that follows it.
  flakeAttr =
    if cfg.flake == null then null
    else if builtins.length flakeParts > 1 then builtins.elemAt flakeParts 1
    else config.networking.hostName;

  # Assembled here and passed through escapeShellArg at the call site, so the shell never
  # has to quote anything itself. The attribute name needs literal double quotes (hostnames
  # contain dashes), and an indented Nix string takes those verbatim -- trying to build the
  # same value inside the script's own `''` block is where the escaping gets unreadable.
  toplevelAttr =
    if flakeRoot == null then null
    else ''${flakeRoot}#nixosConfigurations."${flakeAttr}".config.system.build.toplevel.drvPath'';

  # Everything the upgrade does before `nixos-rebuild` (spec/features/auto-upgrade.md):
  # update the lock, instantiate, then build every outstanding derivation in its own `nix`
  # process.
  #
  # Why one process per derivation: a single `nix build` of the toplevel keeps per-goal state
  # for every derivation it has already finished -- measured at ~16 MB per completed build on
  # this config -- so a large plan walks the coordinator off the end of a 4 GB host. 443
  # builds reached 6.5 GB and were OOM-killed; the full 1552-derivation plan would need
  # ~25 GB, which no amount of swap or --max-jobs tuning fixes. Building one at a time caps
  # the peak at ~6 MB per invocation (measured flat across 45 consecutive builds), leaving
  # the evaluation below as the high-water mark at ~1.1 GB.
  #
  # This is NOT the known nix#5200 / nix#10862 "eval memory held during build" issue: the
  # growth reproduces in a process that does no evaluation at all.
  prebuild =
    if flakeRoot == null then null
    else pkgs.writeShellApplication {
      name = "nixos-upgrade-prebuild";
      runtimeInputs = [
        pkgs.coreutils
        pkgs.gawk
        pkgs.gnugrep
        # `nix flake update --commit-lock-file` shells out to git. Must be a real git, not
        # the sandboxed nix-utils wrapper that cannot write outside $HOME (same reason the
        # unit sets `path` below).
        pkgs.git
        config.nix.package
      ];
      text = ''
        echo "auto-upgrade: updating flake inputs in ${flakeRoot}"
        ${lib.escapeShellArgs [ "nix" "flake" "update" "common" "--flake" flakeRoot "--commit-lock-file" ]}

        # One evaluation, in a process that then exits so its heap goes with it.
        echo "auto-upgrade: instantiating ${flakeAttr}"
        drv="$(nix eval --raw ${lib.escapeShellArg toplevelAttr})"
        echo "auto-upgrade: toplevel is $drv"

        plan="$(mktemp)"
        todo="$(mktemp)"
        topo="$(mktemp)"
        ordered="$(mktemp)"
        # Written by the watchdog when it trips, read by the parent. A file rather than a
        # variable because the watchdog runs in a background subshell, whose assignments
        # the parent never sees.
        guard="$(mktemp)"
        trap 'rm -f "$plan" "$todo" "$topo" "$ordered" "$guard"' EXIT

        # Reads the .drv, so this costs no second evaluation.
        nix build --dry-run "$drv^*" >/dev/null 2>"$plan"

        # Parsing nix's human-readable plan, with a self-check against nix's own count --
        # see lib/upgrade-plan-parse.nix for why that check is load-bearing. It exits
        # non-zero on a mismatch, which `set -o errexit` turns into a failed upgrade rather
        # than a silent fallback to one monolithic build.
        ${lib.getExe planParse} "$plan" > "$todo"
        count="$(wc -l < "$todo" | tr -d ' ')"

        if [ "$count" -eq 0 ]; then
          echo "auto-upgrade: nothing to build"
          exit 0
        fi

        # Dependency order, so every invocation finds its inputs already present and
        # therefore has exactly one goal. `nix-store --requisites` on a .drv returns the
        # closure topologically sorted, dependencies first.
        nix-store --query --requisites "$drv" | grep '[.]drv$' > "$topo" || true
        awk 'NR == FNR { want[$0] = 1; next } ($0 in want)' "$todo" "$topo" > "$ordered"

        ordered_count="$(wc -l < "$ordered" | tr -d ' ')"
        if [ "$ordered_count" -ne "$count" ]; then
          echo "auto-upgrade: $count derivations to build but $ordered_count found in the closure; refusing to continue" >&2
          exit 1
        fi

        # The disk guard (spec/features/auto-upgrade.md: "during the upgrade, monitor the
        # available disk space / if it goes below 1GB then terminate the upgrade").
        min_free=${toString cfg.minFreeBytes}
        check_seconds=${toString cfg.diskCheckSeconds}

        # How many consecutive unreadable samples the watchdog tolerates before it treats the
        # build as untrackable and terminates it. Not one: `df` here reads a filesystem that
        # is being hammered by the very build it is measuring, and a single transient failure
        # is not a reason to abandon a multi-hour upgrade. Not unbounded either: a guard that
        # cannot measure the disk is not guarding it, and letting the build run on is exactly
        # the unmonitored state the 2026-09-21 outage happened in.
        max_read_failures=3

        # `--output=avail` is the *available* figure, excluding the root reserve -- see the
        # minFreeBytes description. -B1 makes it bytes; the header line is dropped by tail.
        #
        # Returns non-zero instead of printing on any failure, and validates the result, so
        # every caller has to decide what an unreadable disk means. The alternative -- a bare
        # `avail="$(free_bytes)"` -- is silently fatal under the `set -o errexit -o pipefail`
        # that writeShellApplication puts at the top of this script: see disk_watchdog.
        free_bytes() {
          local out
          out="$(df -B1 --output=avail /nix/store 2>/dev/null | tail -n 1 | tr -d ' ')" || return 1
          # A df that "succeeds" with no rows, or with something that is not a byte count,
          # is just as unusable as one that exits non-zero, and `[ "$out" -lt ... ]` on it
          # would abort the caller rather than report anything.
          case "$out" in
            "" | *[!0-9]*) return 1 ;;
          esac
          printf '%s\n' "$out"
        }

        # Runs beside a build and kills it if the floor is crossed. Killing the `nix build` is
        # what stops the work: the upgrade runs as root, so nix builds in-process and the
        # builder is that process's child, not this script's (tests/auto-upgrade-disk-guard.nix
        # pins the cgroup it runs in), and nix takes its builders down with it when
        # terminated. SIGTERM rather than
        # SIGKILL deliberately -- nix cleans up its build directory on a graceful shutdown
        # but leaks the whole tree when killed outright, which on a nearly-full disk is the
        # opposite of helpful (tests/nix-build-dir-cleanup.nix documents that leak).
        #
        # No escalation to SIGKILL if TERM is slow, for the same reason: nix does handle
        # TERM (it unwinds and reports "interrupted by the user"), and this host stalls in
        # fsync for 20-150s under writeback, so a short escalation timer would mostly fire
        # during a stall and convert a clean shutdown into a leaked build tree.
        disk_watchdog() {
          local bpid="$1" name="$2" avail failures=0
          while kill -0 "$bpid" 2>/dev/null; do
            sleep "$check_seconds"

            # A failed reading must not take the watchdog down with it. This runs in a
            # background subshell that inherited errexit and pipefail, so an unguarded
            # `avail="$(free_bytes)"` would exit the subshell on the first transient df
            # failure -- and do it *silently*: the parent never waits on this job for its
            # status, it only reads "$guard", so a dead watchdog and a quiet one are
            # indistinguishable. The rest of the build, possibly hours of it, would then run
            # with no guard at all, which is precisely the failure this whole feature exists
            # to prevent. So: log every failed sample, and terminate rather than keep
            # pretending to guard once they stop looking transient.
            if ! avail="$(free_bytes)"; then
              failures=$((failures + 1))
              echo "auto-upgrade: disk guard: cannot read available space on /nix/store while building $name ($failures/$max_read_failures)" >&2
              if [ "$failures" -lt "$max_read_failures" ]; then
                continue
              fi
              printf 'auto-upgrade: disk guard: available space unreadable %s times in a row while building %s; terminating the upgrade rather than building on unguarded\n' \
                "$failures" "$name" > "$guard"
              kill -TERM "$bpid" 2>/dev/null || true
              return 0
            fi
            failures=0

            if [ "$avail" -lt "$min_free" ]; then
              printf 'auto-upgrade: disk guard: %s bytes available while building %s, below %s; terminating the upgrade\n' \
                "$avail" "$name" "$min_free" > "$guard"
              kill -TERM "$bpid" 2>/dev/null || true
              return 0
            fi
          done
        }

        guarded_build() {
          local drv="$1"
          local name avail rc=0 build_pid watch_pid outs o
          name="$(basename "$drv" .drv)"

          # Before starting, so an upgrade that begins under the floor stops immediately
          # rather than making things worse first. An unreadable disk stops it too -- same
          # rule as the watchdog -- but it has to say why: left to errexit this aborted the
          # whole upgrade with nothing in the journal but a non-zero exit.
          if ! avail="$(free_bytes)"; then
            echo "auto-upgrade: disk guard: cannot read available space on /nix/store before building $name; terminating the upgrade" >&2
            return 1
          fi
          if [ "$avail" -lt "$min_free" ]; then
            echo "auto-upgrade: disk guard: $avail bytes available before building $name, below $min_free; terminating the upgrade" >&2
            return 1
          fi

          : > "$guard"

          # ^* -- ALL outputs, not just the default one. The kernel derivation has three
          # (out, dev, modules) and an out-only build leaves the derivation unbuilt as far
          # as nix is concerned, so the nixos-rebuild that follows would recompile the whole
          # thing and defeat the loop. Same trap the Makefile's export-rpi-kernel documents.
          nix build "$drv^*" --no-link --max-jobs 1 --cores 1 &
          build_pid=$!

          disk_watchdog "$build_pid" "$name" &
          watch_pid=$!

          # Waiting on the build directly, with the watchdog as the background job, rather
          # than polling the build from the foreground: a foreground poll would not notice
          # a finished build until its next tick, and at one tick per derivation that is
          # hours added to a 1500-derivation plan.
          wait "$build_pid" || rc=$?

          kill "$watch_pid" 2>/dev/null || true
          wait "$watch_pid" 2>/dev/null || true

          if [ -s "$guard" ]; then
            cat "$guard" >&2

            # Reclaim what the killed build wrote. Nix deletes a partial output when a build
            # *fails*, but not when its client is interrupted: verified outside the VM, a
            # SIGTERMed `nix build` leaves an invalid, nobody-owned output path of whatever
            # size it had reached (356 MB in the probe). Leaving that behind would hold the
            # filesystem at the floor until the next GC -- precisely the state the guard
            # exists to escape, and it would make the next night's trip come sooner.
            #
            # `nix-store --delete` works on invalid paths and refuses anything still
            # reachable from a GC root, so it cannot remove a genuinely built output.
            outs="$(nix-store --query --outputs "$drv" 2>/dev/null || true)"
            for o in $outs; do
              [ -e "$o" ] || continue
              if nix-store --delete "$o" >/dev/null 2>&1; then
                echo "auto-upgrade: disk guard: reclaimed partial output $o" >&2
              fi
            done

            return 1
          fi
          return "$rc"
        }

        echo "auto-upgrade: building $count derivations, one per nix process"

        i=0
        while read -r d; do
          i=$((i + 1))
          echo "auto-upgrade: [$i/$count] $(basename "$d" .drv)"
          guarded_build "$d"
        done < "$ordered"

        echo "auto-upgrade: all $count derivations built"
      '';
    };

  # Reboot after a successful boot-generation upgrade when the freshly-built generation differs
  # from the running system. operation = "boot" already made it the default generation, so the
  # reboot just activates it. Compares the full system toplevel, so ANY change triggers a reboot --
  # unlike system.autoUpgrade.allowReboot, which reboots only on kernel/initrd/kernel-modules changes.
  # spec/rpi-features.md: "if the new boot target is different from the booted system: check the
  # boot partition; if it is valid => reboot". A failed check skips only the reboot: the new
  # generation stays installed, and the next night's run asks again.
  # A host with its own boot target (the rpi's /boot/normal) names it in `bootTarget`; the
  # rest compare against the system profile, which `nixos-rebuild boot` advances.
  rebootIfChanged = pkgs.writeShellApplication {
    name = "nixos-upgrade-reboot-if-changed";
    runtimeInputs = [ pkgs.coreutils config.systemd.package ];
    text = ''
      booted="$(readlink -f /run/booted-system)"
      target="$(readlink -f ${lib.escapeShellArg (if cfg.bootTarget != null then cfg.bootTarget else "/nix/var/nix/profiles/system")})"
      if [ "$booted" != "$target" ]; then
        ${lib.optionalString (cfg.rebootCheck != null) ''
          if ! ${cfg.rebootCheck}; then
            echo "auto-upgrade: boot target $target differs from booted system $booted, but the check before the reboot failed; not rebooting"
            exit 0
          fi
        ''}
        echo "auto-upgrade: boot target $target differs from booted system $booted; scheduling reboot"
        shutdown -r +1
      fi
    '';
  };

  # The update for hosts with their own install step (spec/features/rpi/rpi-bootloader.md,
  # "Update process"): the prebuild has built everything; resolve the toplevel, and only if it
  # is not already the boot target set the system profile and run the install step -- the
  # running generation's copy, which is why it is this unit's, not the new toplevel's.
  installUpdate =
    if flakeRoot == null || cfg.installCommand == null then null
    else pkgs.writeShellApplication {
      name = "nixos-upgrade-install";
      runtimeInputs = [ pkgs.coreutils config.nix.package ];
      text = ''
        drv="$(nix eval --raw ${lib.escapeShellArg toplevelAttr})"
        new="$(nix build --no-link --print-out-paths --max-jobs 1 --cores 1 "$drv^out")"
        current="$(readlink -f ${lib.escapeShellArg cfg.bootTarget} 2>/dev/null || true)"
        if [ "$new" = "$current" ]; then
          echo "auto-upgrade: $new is already the boot target; nothing to install"
          exit 0
        fi
        echo "auto-upgrade: installing $new"
        nix-env -p /nix/var/nix/profiles/system --set "$new"
        ${cfg.installCommand} "$new"
      '';
    };
in
{
  options.common.autoUpgrade = {
    enable = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = "Whether to enable automatic NixOS boot-generation updates.";
    };

    flake = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      example = "/etc/nixos#my-laptop";
      description = ''
        Flake URI and NixOS configuration attribute used by nixos-rebuild.
      '';
    };

    updateGate = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      description = ''
        Command run before anything else in the upgrade, as the unit's ExecCondition. Exit 0
        lets the upgrade go ahead; 1-254 skips the run cleanly -- the unit does not fail, and
        neither the upgrade nor the reboot hook runs. (A skip still counts as a success for
        OnSuccess=, so the monitoring marker is refreshed by a run that did nothing.)
      '';
    };

    installCommand = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      description = ''
        Replaces `nixos-rebuild boot` with: build the toplevel, and if it differs from
        `bootTarget`, set the system profile to it and run this command with it as the only
        argument. Requires `bootTarget`.
      '';
    };

    bootTarget = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      example = "/boot/normal";
      description = ''
        Symlink naming the system the next boot starts. Used to skip installing an unchanged
        generation and by `rebootOnChange`; null means the system profile.
      '';
    };

    rebootOnChange = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = ''
        Reboot (via `shutdown -r +1`) after a successful upgrade whenever the new boot
        generation differs from the currently running system -- i.e. on ANY change, not only
        kernel/initrd/kernel-modules changes (which is all `system.autoUpgrade.allowReboot`
        covers). Enable only one of the two reboot paths.
      '';
    };

    rebootCheck = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      description = ''
        Command that decides whether it is safe to reboot, run when `rebootOnChange` is about to.
        If it fails there is no reboot; the upgrade itself still succeeds.
      '';
    };

    minFreeBytes = lib.mkOption {
      type = lib.types.ints.unsigned;
      default = 3221225472; # 3 GiB
      description = ''
        spec/features/auto-upgrade.md: "if it goes below 3GB then terminate the upgrade".
        Terminate the upgrade when available space on the filesystem holding /nix/store
        drops below this, killing the in-flight `nix build` rather than letting it run to
        ENOSPC.

        0 disables the guard, which is what VM tests that drive the upgrade but are not
        about the guard want: a test node's writable store is a RAM-backed tmpfs of a few
        hundred MB, so the default floor is below it from the first second and every such
        test would abort before building anything.

        *Available*, not free: this is `df`'s figure, which excludes the ext4 root reserve
        (1.27 GB on the Pi's old ext4 root; btrfs has no such reserve). The upgrade's nix runs as root and
        can spend that reserve, so tripping here leaves it intact as headroom for the
        cleanup that follows, rather than stopping at a cliff edge. A full store filesystem
        has corrupted this host's nix database before.

        Measured against 50 days of the Pi's own `system.filesystem` records: the one kernel
        compile in that window (6.18.39 -> 6.18.42, 8.25 h) bottomed out at 5.33 GB
        available, and the fastest fill ever recorded was 348 MB/min. The earlier 1 GiB floor
        cleared both; the spec raised it to 3GB, which leaves more of the card for btrfs metadata
        (dup) and for the cleanup that follows a kill.

        Deliberately not nix's own `min-free`. That setting garbage-collects instead of
        aborting, and here it would collect the very outputs the one-derivation-per-process
        loop just built (they are unrooted between invocations -- `--no-link`), bypassing
        the `nix-gc` ExecCondition in modules/nix-settings.nix that exists to keep a GC out
        of a running upgrade.
      '';
    };

    diskCheckSeconds = lib.mkOption {
      type = lib.types.ints.positive;
      default = 5;
      description = ''
        How often to sample available space while a derivation builds.

        The check has to run *during* a build, not only between them: the build that
        exhausted the Pi on 2026-09-21 started with 9.3 GB available and consumed all of it
        by itself, so a per-derivation precheck alone would have waved it through.

        Five seconds rather than one because the measurements say the interval is not where
        the margin comes from. At the fastest fill ever observed on this host (348 MB/min),
        five seconds costs 29 MB of overshoot against a 1 GiB floor -- 2.9% -- and going to
        one second would recover 23 MB of that. Raising minFreeBytes is roughly 20x more
        effective per unit of cost, and the dominant lag is nix's teardown after the
        kill, not the sampling.
      '';
    };

  };

  config = lib.mkIf cfg.enable {
    assertions = [
      {
        assertion = cfg.flake != null;
        message = "common.autoUpgrade.flake must be set when common.autoUpgrade.enable is true.";
      }
      {
        assertion = cfg.installCommand == null || cfg.bootTarget != null;
        message = "common.autoUpgrade.installCommand needs common.autoUpgrade.bootTarget.";
      }
      {
        assertion = !(cfg.rebootOnChange && config.system.autoUpgrade.allowReboot);
        message = "common.autoUpgrade.rebootOnChange and system.autoUpgrade.allowReboot both reboot after an upgrade; enable only one.";
      }
    ];

    nix.settings.experimental-features = [ "nix-command" "flakes" ];

    system.autoUpgrade = {
      enable = true;
      inherit (cfg) flake;
      dates = "daily";
      flags = [
        "--print-build-logs"
        "--commit-lock-file"
        # Bound build concurrency for the unattended upgrade only; an interactive
        # nixos-rebuild still uses every core. On the 4 GB Pi `cgroup_disable=memory` is on
        # the rpi kernel cmdline, so there is no memory cgroup and MemoryHigh=/MemoryMax=
        # are inert. A 2026-07-20 upgrade was OOM-killed with two 1.1 GiB rustc plus the
        # evaluator's retained ~2 GiB heap -- exactly the shape these flags remove.
        #   --cores 1     -> NIX_BUILD_CORES=1, which nixpkgs' cargo build hook passes as
        #                    `-j`, so Rust crates compile one at a time.
        #   --max-jobs 1  -> one derivation at a time, so the kernel and the locally built
        #                    Rust packages cannot pile up together.
        # These are not the only lever, and alone they are not enough: the 2026-07-29 OOM
        # killed the top-level `nix` process at ~4.6 GB of anon demand while every compiler
        # alive at that moment came to 401 MB combined, so serializing builds would not have
        # saved it. Swap sizing is the other lever -- zram is compressed RAM and therefore
        # *does* buy effective capacity (~5:1 measured on the evaluator's heap), which is why
        # hosts/rpi5/configuration.nix now sets zramSwap.memoryPercent = 100.
        # Substitutions are unaffected (max-substitution-jobs/http-connections are
        # separate), so download-only nights are as fast as before; a from-source kernel
        # bump goes from ~4h to ~11h, which is acceptable for an unattended nightly.
        "--cores"
        "1"
        "--max-jobs"
        "1"
      ];
      operation = "boot";
      randomizedDelaySec = "2h";
    };

    systemd.services.nixos-upgrade.environment = {
      GIT_AUTHOR_NAME = "NixOS Auto-upgrade";
      GIT_AUTHOR_EMAIL = "root@${config.networking.hostName}";
      GIT_COMMITTER_NAME = "NixOS Auto-upgrade";
      GIT_COMMITTER_EMAIL = "root@${config.networking.hostName}";
    };

    # The gate as ExecCondition, not a preStart line: a skip is not a failure. It runs after
    # the GC it pulls in (After=), so a skipped night still collects.
    systemd.services.nixos-upgrade.serviceConfig.ExecCondition =
      lib.mkIf (cfg.updateGate != null) cfg.updateGate;
    systemd.services.nixos-upgrade.preStart =
      lib.optionalString (prebuild != null) (lib.getExe prebuild);
    systemd.services.nixos-upgrade.script = lib.mkIf (installUpdate != null)
      (lib.mkForce (lib.getExe installUpdate));

    # GC before the upgrade (spec/features/auto-upgrade.md: "run the nix-gc first"), pulled
    # in as a dependency rather than invoked from the prebuild script. Two reasons:
    #
    #   * `Wants=` rather than `Requires=`: a GC failure must never block upgrades. This host
    #     has had a corrupted nix DB before, and "GC is broken" should not also mean "no
    #     security updates".
    #
    #   * the obvious alternative -- `systemctl start --wait nix-gc.service` from the prebuild
    #     -- deadlocks against nix-gc's own guard. That guard skips the GC whenever
    #     nixos-upgrade is not idle, and a unit running its ExecStartPre is `activating`, so
    #     the upgrade would skip the very GC it just asked for. With After=, the upgrade is
    #     still `inactive` while the dependency runs (measured), so the guard passes.
    #
    # This ordering also resolves the reverse race for free: a GC already in flight when the
    # upgrade is triggered makes the upgrade wait for it rather than run alongside it.
    #
    # Conditional on nix.gc.automatic so a host without an automatic GC does not declare a
    # dependency on a unit that does not exist. (Whether systemd tolerates a missing Wants=
    # target is beside the point -- not asserting it is cheaper than depending on it.)
    systemd.services.nixos-upgrade.wants = lib.optional config.nix.gc.automatic "nix-gc.service";
    systemd.services.nixos-upgrade.after = lib.optional config.nix.gc.automatic "nix-gc.service";

    # After a successful boot-generation upgrade, reboot if anything changed (opt-in). Runs only
    # on ExecStart success and exits 0 either way, so the unit still succeeds and nixos-upgrade's
    # OnSuccess (the monitoring last-success marker) still fires before the +1min reboot.
    systemd.services.nixos-upgrade.serviceConfig.ExecStartPost =
      lib.mkIf cfg.rebootOnChange (lib.getExe rebootIfChanged);

    # The system `git` may be a sandboxed wrapper (nix-utils) that cannot write
    # outside the user's home; auto-upgrade commits the lock in the flake dir
    # (e.g. /etc/nixos), so ensure a real git is first on the service PATH.
    systemd.services.nixos-upgrade.path = lib.mkBefore [ pkgs.git ];
  };
}
