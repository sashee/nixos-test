## Monitoring system metrics

* depends on the [local collector](./local-collector.md) and sends the measurements to it
* collects every 15 minutes and 5 minutes after boot
* the metrics are in the `system` namespace, so each measurement is `system.<name>` and when there are sub measurement then `system.<name>.<sub>` (can be more
  levels)
* all fields can be missing if the value can not be collected

* resource attributes:
    * service.name: "system-metrics"
    * host.name: /proc/sys/kernel/hostname
    * boot_id: /proc/sys/kernel/random/boot_id
* scope attributes:
    * name: "system-metrics"
    * version: crate version

### metrics

#### cpu

* body:
    * load1: /proc/loadavg
    * load5: /proc/loadavg
    * load15: /proc/loadavg
    * utilization_percent: /proc/stat over 1 sec
    * cores: /proc/stat cpuN

#### memory

* body:
    * total_bytes: MemTotal
    * free_bytes: MemFree
    * available_bytes: MemAvailable
    * swap_total_bytes: SwapTotal
    * swap_free_bytes: SwapFree
    * zramswap_memory_bytes: sum over /sys/block/zram*/mm_stat mem_used_total
    * zramswap_total_bytes: sum over /sys/block/zram*/disksize
    * oom_kill: /proc/vmstat

#### filesystem

filtered for only the useful drives

* attributes:
    * mountpoint
    * device
    * fstype
* body:
    * total_bytes: f_blocks * f_frsize
    * free_bytes: f_bfree * f_frsize
    * available_bytes: f_bavail * f_frsize
    * lifetime_written_bytes: /sys/fs/<fstype>/<dev>/lifetime_write_kbytes * 1024,
      ext4 and f2fs only; persists across reboots; <dev> is the block device the mount
      sits on (mmcblk0p2, dm-0 under LUKS)
    * errors_count: /sys/fs/<fstype>/<dev>/errors_count, only ext4
    * last_error_seconds_ago: /sys/fs/<fstype>/<dev>/last_error_time, only ext4, missing if 0
    * warning_count: /sys/fs/<fstype>/<dev>/warning_count, only ext4

#### drive

for every physical block device: whole disks under /sys/block with a `device` link

* attributes:
    * sn: drive serial number
    * model
    * kind: nvme | sata | usb | sd | emmc
* body:
    * device: kernel name (nvme0n1, sda, mmcblk0) -- a body field, not an attribute,
      because the name is not stable across boots
    * read_bytes: /sys/block/<dev>/stat sectors read * 512
    * written_bytes: sectors written * 512
    * discarded_bytes: sectors discarded * 512
    * reads: reads completed
    * writes: writes completed
    * flushes: flush requests completed
    * read_time_ms: time spent reading
    * write_time_ms: time spent writing
    * io_time_ms: time the device had I/O in flight
    * passed: SMART, when enabled
    * power_on_hours: SMART, when enabled
* sub measurements: (only if drive has SMART)
    * nvme: if the drive is nvme
        * attributes:
            * sn: drive serial number
            * model
        * body:
            * percentage_used
            * available_spare
            * media_errors
            * unsafe_shutdowns
            * critical_warning
    * sata: if the drive is sata
        * attributes:
            * sn: drive serial number
            * model
        * body:
            * reallocated_sector_ct
            * reported_uncorrect
            * command_timeout
            * current_pending_sector
            * offline_uncorrectable
            * power_cycle_count
            * udma_crc_error_count
            * wear_leveling_count
            * total_lbas_written
            * failing_now
            * failed_past

#### generation

* body:
    * current: /nix/var/nix/profiles/system -> system-N-link
    * current_system: /run/current-system
    * booted_system: /run/booted-system
    * count: number of system-*-link

#### host

* body:
    * uptime_seconds: /proc/uptime
    * monotonic_time_seconds: CLOCK_MONOTONIC
    * kernel_release: /proc/sys/kernel/osrelease
    * nixos_version: /run/current-system/nixos-version
    * common_commit_id: flake.lock
    * common_last_modified: flake.lock
    * common_ref : flake.lock
    * oops_count: /sys/kernel/oops_count
    * warn_count: /sys/kernel/warn_count
    * hung_task_detect_count: /proc/sys/kernel/hung_task_detect_count
    * psi_io_full_total_seconds: /proc/pressure/io, `full` line, total value / 1e6
    * psi_io_some_total_seconds: /proc/pressure/io, `some` line, total value / 1e6
    * psi_memory_full_total_seconds: /proc/pressure/memory, `full` line, total value / 1e6
    * psi_memory_some_total_seconds: /proc/pressure/memory, `some` line, total value / 1e6
    * psi_cpu_some_total_seconds: /proc/pressure/cpu, `some` line, total value / 1e6
    * tainted: /proc/sys/kernel/tainted
    * softlockup_count: /sys/kernel/softlockup_count
    * hardlockup_count: /sys/kernel/hardlockup_count
    * rcu_stall_count: /sys/kernel/rcu_stall_count

#### iroh_failsafe

* body:
    * port_22_open
    * last_engaged_seconds_ago: /var/lib/iroh-ssh-failsafe/last-engaged

#### sensor

for each /sys/class/hwmon/hwmon*/<prefix><num>_input and <prefix><num>_<threshold>_alarm and <prefix><num>_alarm

* attributes:
    * chip: name
    * sensor: <prefix><num>
    * kind: <prefix> (input) alarm (alarm)
    * label: <prefix><num>_label
    * threshold (only for alarm with threshold): <threshold>
    * device: device, resolve the symlink
* body (one value {[name]: value}):
    * name: prefix: temp=>milli_celsius, fan=>rpm, in=>milli_volts, curr=>milli_amps, power=>micro_watts, energy=>micro_joules, humidity=>milli_percent, alarm=>triggered(bool)
    * value: <prefix><num>_input or <prefix><num>_<threshold>_alarm or <prefix><num>_alarm

#### unit

for every failing systemd unit plus [chronyd, dnscrypt-proxy, iroh-ssh, iroh-ssh-failsafe, connectivity-fallback-*, connectivity-watchdog,
  time-correction, restic-*, nix-gc, nixos-upgrade, mp-collector, system-metrics, system-metrics-dns]

* attributes:
    * unit: name
* body:
    * active_state
    * sub_state
    * result
    * n_restarts
    * active_enter_seconds_ago
    * last_success_seconds_ago: for services that write a -last-success marker

#### timer

for every systemd timer in [nixos-upgrade, nix-gc, connectivity-watchdog, time-correction, fstrim]

* attributes:
    * unit: name
* body:
    * next_elapse_seconds_until

#### journal

for every systemd unit, plus the kernel (unit: "kernel", SYSLOG_FACILITY=0), plus unit: "unattributed" for other entries without a unit
that logged >= warning since (now - interval)

* attributes:
    * unit: unit name, or "kernel", or "unattributed"
* body:
    * warning: number of 4 priority messages in the last period
    * err: number of 3 priority messages in the last period
    * crit: number of <=2 priority messages in the last period
    * window_seconds: the interval of the monitoring runs

#### time_provider

* considers the providers that are configured for Chrony
* queries Chrony for which time server is healthy

* attributes:
    * provider: the provider configured
    * operator: the operator
* body:
    * reachable: reach != 0
    * reach
    * state
    * stratum
    * poll_seconds
    * last_rx_seconds
    * offset_seconds
    * auth_mode
    * nts_ke_count
    * nts_ke_attempts
    * nts_last_ke_seconds
    * nts_cookies
    * nts_naks

#### dns_provider

* runs every 6 hours (rarer than the dnscrypt-proxy refresh interval)
* evaluates all the providers that are configured for dnscrypt-proxy
* parses the journal for dnscrypt-proxy reports

* attributes:
    * provider: the provider name
    * hostname
* body:
    * ok: was there an OK for that provider
    * rtt_ms
    * error
    * probe_age_seconds
    * last_ok_seconds
    * last_fail_seconds
    * window_seconds

