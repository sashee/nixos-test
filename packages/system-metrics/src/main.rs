//! Collect basic host metrics once and report them to a local monitoring-platform receiver.
//!
//! Runs as a systemd oneshot on a timer (see `modules/system-metrics.nix`), so this is a
//! collect-encode-post-exit program: no daemon, no buffering, no retry. A failed run exits
//! non-zero and the timer tries again on its next tick, which keeps the failure visible in
//! `systemctl status` instead of hidden in a retry loop.
//!
//! Only the *transport* can fail a run. Every measurement degrades instead: a field that cannot
//! be read is sent as null, and a whole group that cannot be enumerated contributes no records.
//! The alternative -- the collector's original behaviour, where any required field aborted the
//! batch -- meant an unreadable `flake.lock` could cost a tick's CPU, memory and filesystem
//! samples, letting the least important field destroy the most important data.

mod block;
mod chrony;
mod collect;
mod dnscrypt;
mod otlp;
mod sensors;
mod smart;
mod systemd;
mod uds;

use std::collections::BTreeMap;
use std::fs;
use std::path::{Path, PathBuf};
use std::process::{Command, ExitCode};
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use collect::{Record, Value};

const DEFAULT_SOCKET: &str = "/run/monitoring-platform/monitoring-platform.sock";
const INGEST_PATH: &str = "/v1/logs";
const PROTOBUF: &str = "application/x-protobuf";
const SYSTEM_PROFILE: &str = "/nix/var/nix/profiles/system";

struct Options {
    socket: PathBuf,
    resource_attributes: Vec<(String, Value)>,
    exclude_fstypes: Vec<String>,
    cpu_sample: Duration,
    dry_run: bool,
    sysfs_root: PathBuf,
    btrfs_scrub_dir: PathBuf,
    boot_partition_result: Option<PathBuf>,
    hwmon_root: Option<PathBuf>,
    profiles_dir: PathBuf,
    flake_lock: Option<PathBuf>,
    flake_input: String,
    success_dir: PathBuf,
    units: Vec<String>,
    timers: Vec<String>,
    journal_window: Duration,
    iroh_failsafe_marker: Option<PathBuf>,
    failsafe_rule_tag: String,
    nts_providers: Vec<chrony::Provider>,
    doh_providers: Vec<DohProvider>,
    dnscrypt_unit: String,
    dns_window: Duration,
    only: Vec<String>,
    systemctl: Option<PathBuf>,
    busctl: Option<PathBuf>,
    journalctl: Option<PathBuf>,
    smartctl: Option<PathBuf>,
    nft: Option<PathBuf>,
    chronyc: Option<PathBuf>,
}

/// A configured DoH provider: the stamp key dnscrypt-proxy knows it by, and the hostname that
/// stamp dials.
///
/// The name needs no translation, unlike the NTS side -- `server_names` is
/// `builtins.attrNames doh.stamps`, so what lib/doh-stamps.nix calls a provider is literally what
/// turns up in the journal.
///
/// `hostname` is here and the stamp's address family is NOT, which is the opposite of the obvious
/// choice and is the whole point. dnscrypt-proxy pins a stamp's address in a map keyed by hostname
/// -- one slot, last writer wins -- so two stamps sharing a hostname both dial whichever address
/// won, and a `-ipv6` entry can answer over v4 (lib/doh-stamps.nix documents the race;
/// tests/doh-upstream.nix has observed it in both directions). The family in a provider's name is
/// therefore a label, not a promise, and reporting it as an attribute would only have dressed a
/// coin flip up as a fact -- it is already a suffix of `provider` for anyone who wants the label.
///
/// The hostname is the fact underneath it. Two records sharing one are one dial target and so one
/// failure, which is what `operator` says for the NTS providers one level up; it also makes "is
/// this entry's family suffix trustworthy" answerable from the records alone -- it is exactly when
/// no other configured record shares its hostname.
#[derive(Debug, Clone, PartialEq)]
struct DohProvider {
    name: String,
    hostname: String,
}

fn parse_doh_provider(spec: &str) -> Result<DohProvider, String> {
    let (name, hostname) = spec
        .split_once('=')
        .ok_or_else(|| format!("doh provider {spec:?} is not NAME=HOSTNAME"))?;
    if name.is_empty() || hostname.is_empty() {
        return Err(format!("doh provider {spec:?} has an empty component"));
    }
    Ok(DohProvider { name: name.to_owned(), hostname: hostname.to_owned() })
}

impl Options {
    /// Whether a measurement type belongs in this run's batch.
    ///
    /// Empty `--only` means everything, which is what the fifteen-minute collection wants. The
    /// six-hourly DoH collection is the same binary with a different flag set, and needs this so
    /// it does not re-sample CPU, filesystems and sensors four more times a day -- records that
    /// would be indistinguishable from the ones the main timer already produces.
    fn wants(&self, kind: &str) -> bool {
        self.only.is_empty() || self.only.iter().any(|only| only == kind)
    }
}

const USAGE: &str = "\
usage: system-metrics [options]

  --socket PATH             receiver unix socket (default: /run/monitoring-platform/monitoring-platform.sock)
  --resource-attr KEY=VALUE resource attribute to attach to every record; repeatable
  --exclude-fstype TYPE     filesystem type to skip; repeatable. No types are excluded by
                            default -- the list is owned by the NixOS module so there is only
                            one copy of it
  --cpu-sample-seconds N    seconds between the two /proc/stat samples (default: 1)
  --sysfs-root PATH         root of sysfs, for the zram sweep, the block devices, the
                            btrfs filesystems' own counters, and the kernel's
                            oops/warn/lockup counters (default: /sys)
  --btrfs-scrub-dir PATH    directory of btrfs-progs' scrub.status.<uuid> files. They are
                            readable by root only; without them the scrub_* fields are null
                            (default: /var/lib/btrfs)
  --boot-partition-result PATH  file holding the boot partition check's result, `true` or
                            `false`; its presence enables the boot_partition_check record
  --hwmon-root PATH         hwmon class directory (default: <sysfs-root>/class/hwmon)
  --profiles-dir PATH       nix profiles directory (default: /nix/var/nix/profiles)
  --flake-lock PATH         deployed flake.lock; without it the common_* fields are null
  --flake-input NAME        flake.lock node to report (default: common)
  --success-dir PATH        directory of <unit>.last-success markers
                            (default: /var/lib/common-monitoring)
  --unit NAME               systemd unit to report on; repeatable. Failing units are always
                            reported whether listed or not
  --timer NAME              systemd timer to report on; repeatable
  --journal-window-seconds N  how far back the journal counts reach (default: 900)
  --iroh-failsafe-marker PATH  last-engaged marker; its presence enables the failsafe record
  --failsafe-rule-tag TAG   nft rule comment marking an engaged failsafe
                            (default: iroh-ssh-failsafe)
  --nts-provider NAME=HOSTNAME@OPERATOR
                            an NTS time provider, as lib/nts-servers.nix describes it;
                            repeatable. None of the three comes out of chrony: it knows the
                            hostname, and nothing at all about the operator
  --doh-provider NAME=HOSTNAME
                            a DoH provider stamp and the hostname it dials, as
                            lib/doh-stamps.nix describes it; repeatable. The hostname and not
                            the stamp's address family: two stamps sharing one share a dial
                            target, so the family in a name is a label, not a promise
  --dnscrypt-unit NAME      unit whose journal the DoH reports are read from
                            (default: dnscrypt-proxy.service)
  --dns-window-seconds N    how far back the DoH journal read reaches (default: 21600). MUST
                            span dnscrypt-proxy's cert_refresh_delay, or no refresh pass falls
                            inside it and every provider reports unknown
  --only TYPE               restrict the batch to this measurement type; repeatable. Without it
                            every collector this run is configured for contributes
  --systemctl PATH          systemctl binary; without it no unit records
  --busctl PATH             busctl binary; without it no timer records. Separate from
                            systemctl because timer elapse properties are only machine-readable
                            over the bus
  --journalctl PATH         journalctl binary; without it no journal or dns_provider records
  --smartctl PATH           smartctl binary; without it drive records carry no SMART data
  --nft PATH                nft binary; without it port_22_open is null
  --chronyc PATH            chronyc binary; without it no time_provider records
  --dry-run                 print the batch instead of posting it
  --help                    this text
";

fn parse_args(args: impl Iterator<Item = String>) -> Result<Option<Options>, String> {
    let mut options = Options {
        socket: PathBuf::from(DEFAULT_SOCKET),
        resource_attributes: Vec::new(),
        exclude_fstypes: Vec::new(),
        cpu_sample: Duration::from_secs(1),
        dry_run: false,
        sysfs_root: PathBuf::from("/sys"),
        btrfs_scrub_dir: PathBuf::from("/var/lib/btrfs"),
        boot_partition_result: None,
        hwmon_root: None,
        profiles_dir: PathBuf::from("/nix/var/nix/profiles"),
        flake_lock: None,
        flake_input: "common".to_owned(),
        success_dir: PathBuf::from("/var/lib/common-monitoring"),
        units: Vec::new(),
        timers: Vec::new(),
        journal_window: Duration::from_secs(900),
        iroh_failsafe_marker: None,
        failsafe_rule_tag: "iroh-ssh-failsafe".to_owned(),
        nts_providers: Vec::new(),
        doh_providers: Vec::new(),
        dnscrypt_unit: "dnscrypt-proxy.service".to_owned(),
        // Six hours, against dnscrypt-proxy's four-hour cert_refresh_delay, so a full refresh
        // pass always falls inside the window. The two numbers are coupled and the NixOS module
        // asserts on them; see modules/system-metrics.nix.
        dns_window: Duration::from_secs(21600),
        only: Vec::new(),
        systemctl: None,
        busctl: None,
        journalctl: None,
        smartctl: None,
        nft: None,
        chronyc: None,
    };

    let mut args = args;
    while let Some(arg) = args.next() {
        let mut value = |name: &str| -> Result<String, String> {
            args.next().ok_or_else(|| format!("{name} needs a value"))
        };
        match arg.as_str() {
            "--help" | "-h" => return Ok(None),
            "--socket" => options.socket = PathBuf::from(value("--socket")?),
            "--resource-attr" => {
                let raw = value("--resource-attr")?;
                let (key, val) = raw
                    .split_once('=')
                    .ok_or_else(|| format!("--resource-attr expects KEY=VALUE, got {raw:?}"))?;
                options.resource_attributes.push((key.to_owned(), Value::str(val)));
            }
            "--exclude-fstype" => options.exclude_fstypes.push(value("--exclude-fstype")?),
            "--cpu-sample-seconds" => {
                let raw = value("--cpu-sample-seconds")?;
                let seconds: f64 = raw
                    .parse()
                    .map_err(|_| format!("--cpu-sample-seconds expects a number, got {raw:?}"))?;
                if !(seconds.is_finite() && seconds > 0.0) {
                    return Err(format!("--cpu-sample-seconds must be positive, got {raw:?}"));
                }
                options.cpu_sample = Duration::from_secs_f64(seconds);
            }
            "--sysfs-root" => options.sysfs_root = PathBuf::from(value("--sysfs-root")?),
            "--btrfs-scrub-dir" => options.btrfs_scrub_dir = PathBuf::from(value("--btrfs-scrub-dir")?),
            "--boot-partition-result" => {
                options.boot_partition_result = Some(PathBuf::from(value("--boot-partition-result")?))
            }
            "--hwmon-root" => options.hwmon_root = Some(PathBuf::from(value("--hwmon-root")?)),
            "--profiles-dir" => options.profiles_dir = PathBuf::from(value("--profiles-dir")?),
            "--flake-lock" => options.flake_lock = Some(PathBuf::from(value("--flake-lock")?)),
            "--flake-input" => options.flake_input = value("--flake-input")?,
            "--success-dir" => options.success_dir = PathBuf::from(value("--success-dir")?),
            "--unit" => options.units.push(value("--unit")?),
            "--timer" => options.timers.push(value("--timer")?),
            "--journal-window-seconds" => {
                let raw = value("--journal-window-seconds")?;
                let seconds: u64 = raw.parse().map_err(|_| {
                    format!("--journal-window-seconds expects a whole number, got {raw:?}")
                })?;
                if seconds == 0 {
                    return Err("--journal-window-seconds must be positive".to_owned());
                }
                options.journal_window = Duration::from_secs(seconds);
            }
            "--iroh-failsafe-marker" => {
                options.iroh_failsafe_marker = Some(PathBuf::from(value("--iroh-failsafe-marker")?))
            }
            "--failsafe-rule-tag" => options.failsafe_rule_tag = value("--failsafe-rule-tag")?,
            "--nts-provider" => {
                options.nts_providers.push(chrony::parse_provider(&value("--nts-provider")?)?)
            }
            "--doh-provider" => {
                options.doh_providers.push(parse_doh_provider(&value("--doh-provider")?)?)
            }
            "--dnscrypt-unit" => options.dnscrypt_unit = value("--dnscrypt-unit")?,
            "--dns-window-seconds" => {
                let raw = value("--dns-window-seconds")?;
                let seconds: u64 = raw.parse().map_err(|_| {
                    format!("--dns-window-seconds expects a whole number, got {raw:?}")
                })?;
                if seconds == 0 {
                    return Err("--dns-window-seconds must be positive".to_owned());
                }
                options.dns_window = Duration::from_secs(seconds);
            }
            "--only" => options.only.push(value("--only")?),
            "--systemctl" => options.systemctl = Some(PathBuf::from(value("--systemctl")?)),
            "--busctl" => options.busctl = Some(PathBuf::from(value("--busctl")?)),
            "--journalctl" => options.journalctl = Some(PathBuf::from(value("--journalctl")?)),
            "--smartctl" => options.smartctl = Some(PathBuf::from(value("--smartctl")?)),
            "--nft" => options.nft = Some(PathBuf::from(value("--nft")?)),
            "--chronyc" => options.chronyc = Some(PathBuf::from(value("--chronyc")?)),
            "--dry-run" => options.dry_run = true,
            other => return Err(format!("unknown argument {other:?}")),
        }
    }

    Ok(Some(options))
}

// ---------------------------------------------------------------------------------------------
// Reading helpers. Each returns an Option, and every caller turns that into a null field.

fn read(path: impl AsRef<Path>) -> Option<String> {
    fs::read_to_string(path).ok()
}

/// Trailing-newline-free contents of a `/proc/sys` style file.
fn read_trimmed(path: impl AsRef<Path>) -> Option<String> {
    read(path).map(|s| s.trim().to_owned())
}

/// One unsigned integer, the way sysfs and `/proc/sys` print every counter and bitmask read here.
fn read_u64(path: impl AsRef<Path>) -> Option<u64> {
    read_trimmed(path)?.parse().ok()
}

fn read_link(path: impl AsRef<Path>) -> Option<String> {
    fs::read_link(path).ok().map(|target| target.to_string_lossy().into_owned())
}

/// Standard output of a command that exited zero, or `None` if it could not be run.
///
/// A tool that is absent, unreadable or failing is the same thing as a fact this host cannot
/// report, so it degrades to nulls exactly like an unreadable file does.
fn output(program: &Path, args: &[&str]) -> Option<String> {
    let result = Command::new(program).args(args).output().ok()?;
    if !result.status.success() {
        return None;
    }
    String::from_utf8(result.stdout).ok()
}

fn unix_micros_now() -> Option<u64> {
    SystemTime::now().duration_since(UNIX_EPOCH).ok().map(|d| d.as_micros() as u64)
}

/// CLOCK_MONOTONIC in microseconds, which is what systemd's `*Monotonic` properties are measured
/// against. Wall-clock would be the wrong base on a host whose clock steps by hours at first
/// sync.
fn monotonic_micros_now() -> u64 {
    let now = rustix::time::clock_gettime(rustix::time::ClockId::Monotonic);
    now.tv_sec as u64 * 1_000_000 + now.tv_nsec as u64 / 1_000
}

// ---------------------------------------------------------------------------------------------
// Records

fn cpu_record(cpu_sample: Duration) -> Record {
    let loadavg = read("/proc/loadavg").as_deref().and_then(collect::parse_loadavg);

    let stat = read("/proc/stat");
    let first = stat.as_deref().and_then(collect::parse_cpu_times);
    std::thread::sleep(cpu_sample);
    let second = read("/proc/stat").as_deref().and_then(collect::parse_cpu_times);
    let utilization = first
        .zip(second)
        .and_then(|(first, second)| collect::utilization_percent(&first, &second));

    Record::new("system.cpu")
        .with_field("load1", loadavg.map(|l| Value::Double(l.one)))
        .with_field("load5", loadavg.map(|l| Value::Double(l.five)))
        .with_field("load15", loadavg.map(|l| Value::Double(l.fifteen)))
        .with_field("cores", stat.as_deref().map(|s| Value::Int(collect::parse_cpu_count(s) as i64)))
        .with_field("utilization_percent", utilization.map(Value::Double))
}

/// Sums a per-zram-device sysfs attribute across every device.
///
/// A host with no zram sums to zero rather than to null: "there is no zram" and "zram holds
/// nothing" are both honestly zero bytes of RAM spent on swap, and the swap size is already
/// reported separately by `swap_total_bytes`.
fn zram_sum(sysfs_root: &Path, attribute: &str, parse: impl Fn(&str) -> Option<u64>) -> u64 {
    let Ok(entries) = fs::read_dir(sysfs_root.join("block")) else {
        return 0;
    };
    entries
        .filter_map(Result::ok)
        .filter(|entry| entry.file_name().to_string_lossy().starts_with("zram"))
        .filter_map(|entry| read(entry.path().join(attribute)))
        .filter_map(|text| parse(text.trim()))
        .sum()
}

fn memory_record(sysfs_root: &Path) -> Record {
    let memory = read("/proc/meminfo").as_deref().and_then(collect::parse_meminfo);
    let vmstat = read("/proc/vmstat");

    Record::new("system.memory")
        .with_field("total_bytes", memory.map(|m| Value::Int(m.total as i64)))
        .with_field("free_bytes", memory.map(|m| Value::Int(m.free as i64)))
        .with_field("available_bytes", memory.map(|m| Value::Int(m.available as i64)))
        .with_field("swap_total_bytes", memory.map(|m| Value::Int(m.swap_total as i64)))
        .with_field("swap_free_bytes", memory.map(|m| Value::Int(m.swap_free as i64)))
        .with_field(
            "zramswap_memory_bytes",
            Value::Int(zram_sum(sysfs_root, "mm_stat", collect::parse_zram_mem_used_total) as i64),
        )
        .with_field(
            "zramswap_total_bytes",
            Value::Int(zram_sum(sysfs_root, "disksize", |text| text.parse().ok()) as i64),
        )
        .with_field(
            "oom_kill",
            vmstat
                .as_deref()
                .and_then(|text| collect::parse_named_counter(text, "oom_kill"))
                .map(|count| Value::Int(count as i64)),
        )
}

/// One record per distinct filesystem, and a second one with btrfs's own figures if it is btrfs.
///
/// Bind mounts and the NixOS read-only `/nix/store` remount report the same `f_fsid` as the
/// filesystem they come from, so keeping only the first mountpoint per fsid stops one disk being
/// counted several times over. Every btrfs subvolume has an `f_fsid` of its own, though, so there
/// the filesystem's UUID is what decides.
fn filesystem_records(
    exclude_fstypes: &[String],
    sysfs_root: &Path,
    btrfs_scrub_dir: &Path,
    now_unix_micros: Option<u64>,
) -> Vec<Record> {
    let Some(mounts) = read("/proc/mounts") else {
        return Vec::new();
    };

    let mut seen = Vec::new();
    let mut records = Vec::new();
    for mount in collect::parse_mounts(&mounts, exclude_fstypes) {
        let usage = match collect::usage(Path::new(&mount.mountpoint)) {
            Ok(usage) => usage,
            // A mount can disappear or refuse statvfs (an unreachable network mount) between
            // reading /proc/mounts and stat'ing it. Reporting it with null sizes would claim the
            // filesystem exists and is unmeasurable, when in practice it is simply gone.
            Err(e) => {
                eprintln!("skipping {}: {e}", mount.mountpoint);
                continue;
            }
        };
        let btrfs_uuid = (mount.fstype == "btrfs")
            .then(|| btrfs_uuid(sysfs_root, usage.fsid))
            .flatten();
        // An f_fsid of 0 is a filesystem that has none, so it identifies nothing.
        let identity = btrfs_uuid
            .clone()
            .or_else(|| (usage.fsid != 0).then(|| format!("{:016x}", usage.fsid)));
        if identity.is_some() && seen.contains(&identity) {
            continue;
        }
        seen.push(identity);

        records.push(
            Record::new("system.filesystem")
                .with_attr("mountpoint", Value::str(&mount.mountpoint))
                .with_attr("device", Value::str(&mount.device))
                .with_attr("fstype", Value::str(&mount.fstype))
                .with_field("total_bytes", Value::Int(usage.total as i64))
                .with_field("free_bytes", Value::Int(usage.free as i64))
                .with_field("available_bytes", Value::Int(usage.available as i64)),
        );
        records.extend(btrfs_uuid.map(|uuid| {
            btrfs_record(
                &mount.mountpoint,
                &uuid,
                usage.total,
                sysfs_root,
                btrfs_scrub_dir,
                now_unix_micros,
            )
        }));
    }
    records
}

/// The UUID of the mounted btrfs an `f_fsid` belongs to: the kernel has a directory named after
/// it under `/sys/fs/btrfs` for as long as it is mounted.
fn btrfs_uuid(sysfs_root: &Path, f_fsid: u64) -> Option<String> {
    fs::read_dir(sysfs_root.join("fs/btrfs"))
        .ok()?
        .flatten()
        .filter_map(|entry| entry.file_name().into_string().ok())
        .find(|name| collect::btrfs_fsid_matches(name, f_fsid))
}

/// What btrfs counts about itself, and how its last scrub went.
///
/// The device error counters are kept on disk and only `btrfs device stats --reset` clears them.
/// They are not everything a scrub can find: a scrub adds bad data blocks to them, but a metadata
/// block with a bad checksum goes only into the scrub's own result, and so does a bad superblock.
/// That is what the `scrub_*` fields are for.
///
/// `commits` and its times are since the mount.
///
/// `last_scrub_seconds_ago` is the status file's age. btrfs-progs rewrites the file at the end of a
/// scrub and never on a read, so that is when the last one ended -- or, while one is running, a few
/// seconds.
fn btrfs_record(
    mountpoint: &str,
    uuid: &str,
    total_bytes: u64,
    sysfs_root: &Path,
    scrub_dir: &Path,
    now_unix_micros: Option<u64>,
) -> Record {
    let dir = sysfs_root.join("fs/btrfs").join(uuid);
    let allocation = |name: &str| read_u64(dir.join("allocation").join(name));
    let int = |value: Option<u64>| value.map(|n| Value::Int(n as i64));

    let error_stats = btrfs_error_stats(&dir);
    // Unknown if any device's counter is: a partial sum would read as a real one.
    let device_errors = |name: &str| {
        error_stats
            .as_ref()?
            .iter()
            .map(|text| collect::parse_named_counter(text, name))
            .sum::<Option<u64>>()
    };

    let commit_stats = read(dir.join("commit_stats"));
    let commit_stat =
        |name: &str| commit_stats.as_deref().and_then(|text| collect::parse_named_counter(text, name));

    // What no block group has claimed yet. Metadata grows by taking from this, so with none left a
    // filesystem can be out of space while df still shows some. statvfs's total is the devices'
    // whole size only for data kept in a single copy, which is how every root here is made.
    let unallocated = ["data", "metadata", "system"]
        .iter()
        .map(|kind| allocation(&format!("{kind}/disk_total")))
        .sum::<Option<u64>>()
        .and_then(|allocated| total_bytes.checked_sub(allocated));

    let scrub_status = scrub_dir.join(format!("scrub.status.{uuid}"));
    let scrub_text = read(&scrub_status);
    let scrub_errors = |name: &str| {
        scrub_text.as_deref().and_then(|text| collect::parse_scrub_counter(text, uuid, name))
    };
    let last_scrub_seconds_ago = modified_unix_micros(&scrub_status)
        .zip(now_unix_micros)
        .and_then(|(then, now)| systemd::seconds_since(now, then));

    Record::new("system.filesystem.btrfs")
        .with_attr("mountpoint", Value::str(mountpoint))
        .with_attr("uuid", Value::str(uuid))
        .with_field("write_errs", int(device_errors("write_errs")))
        .with_field("read_errs", int(device_errors("read_errs")))
        .with_field("flush_errs", int(device_errors("flush_errs")))
        .with_field("corruption_errs", int(device_errors("corruption_errs")))
        .with_field("generation_errs", int(device_errors("generation_errs")))
        .with_field("unallocated_bytes", int(unallocated))
        .with_field("data_total_bytes", int(allocation("data/total_bytes")))
        .with_field("data_used_bytes", int(allocation("data/bytes_used")))
        .with_field("metadata_total_bytes", int(allocation("metadata/total_bytes")))
        .with_field("metadata_used_bytes", int(allocation("metadata/bytes_used")))
        .with_field("commits", int(commit_stat("commits")))
        .with_field("total_commit_ms", int(commit_stat("total_commit_ms")))
        .with_field("max_commit_ms", int(commit_stat("max_commit_ms")))
        .with_field("last_scrub_seconds_ago", last_scrub_seconds_ago.map(Value::Double))
        .with_field("scrub_uncorrectable_errors", int(scrub_errors("uncorrectable_errors")))
        .with_field("scrub_corrected_errors", int(scrub_errors("corrected_errors")))
        .with_field("scrub_super_errors", int(scrub_errors("super_errors")))
}

/// Every device's `error_stats`, or `None` if there are none or one cannot be read. A device whose
/// counters btrfs could not load says `invalid` there, which has none of the names.
fn btrfs_error_stats(dir: &Path) -> Option<Vec<String>> {
    let stats: Vec<String> = fs::read_dir(dir.join("devinfo"))
        .ok()?
        .map(|device| read(device.ok()?.path().join("error_stats")))
        .collect::<Option<_>>()?;
    (!stats.is_empty()).then_some(stats)
}

fn modified_unix_micros(path: &Path) -> Option<u64> {
    let modified = fs::metadata(path).ok()?.modified().ok()?;
    Some(modified.duration_since(UNIX_EPOCH).ok()?.as_micros() as u64)
}

/// Every hwmon chip's readable attributes, one record per attribute.
///
/// Chips are matched by their `name` file and disambiguated by the `device` symlink, never by
/// the hwmonN index: the numbering is assignment order and moves between boots, so `hwmon3` is
/// `rpi_volt` on one boot and something else on the next.
fn sensor_records(hwmon_root: &Path) -> Vec<Record> {
    let Ok(chips) = fs::read_dir(hwmon_root) else {
        return Vec::new();
    };

    let mut records = Vec::new();
    for chip in chips.filter_map(Result::ok) {
        let path = chip.path();
        let chip_name = read_trimmed(path.join("name"));
        let device = fs::canonicalize(path.join("device"))
            .ok()
            .and_then(|target| Some(target.file_name()?.to_string_lossy().into_owned()));

        let Ok(files) = fs::read_dir(&path) else {
            continue;
        };
        let mut names: Vec<String> =
            files.filter_map(Result::ok).map(|f| f.file_name().to_string_lossy().into_owned()).collect();
        // read_dir order is filesystem order; sorting keeps a batch's records stable between
        // runs, which makes a diff of two dry-runs readable.
        names.sort();

        for name in names {
            let Some(parsed) = sensors::parse_sensor_filename(&name) else {
                continue;
            };
            let Some(raw) = read_trimmed(path.join(&name)) else {
                continue;
            };

            let (body_key, value) = match &parsed.reading {
                sensors::Reading::Input { body_key } => {
                    (*body_key, raw.parse::<i64>().ok().map(Value::Int))
                }
                // hwmon alarms are 0/1; anything else is a driver this producer does not
                // understand, and a null says so.
                sensors::Reading::Alarm { .. } => (
                    "triggered",
                    match raw.as_str() {
                        "0" => Some(Value::Bool(false)),
                        "1" => Some(Value::Bool(true)),
                        _ => None,
                    },
                ),
            };
            let threshold = match &parsed.reading {
                sensors::Reading::Alarm { threshold } => threshold.clone(),
                sensors::Reading::Input { .. } => None,
            };

            records.push(
                Record::new("system.sensor")
                    .with_attr("chip", chip_name.clone().map(Value::Str))
                    .with_attr("sensor", Value::str(&parsed.sensor))
                    .with_attr("kind", Value::str(&parsed.kind))
                    .with_attr(
                        "label",
                        read_trimmed(path.join(format!("{}_label", parsed.sensor))).map(Value::Str),
                    )
                    .with_attr("threshold", threshold.map(Value::Str))
                    .with_attr("device", device.clone().map(Value::Str))
                    .with_field(body_key, value),
            );
        }
    }
    records
}

/// Where udev keeps what it learned about each device, keyed `b<major>:<minor>` for block devices.
const UDEV_DATA: &str = "/run/udev/data";

/// A whole disk as the block layer sees it, before any SMART data is matched to it.
struct Disk {
    name: String,
    kind: Option<smart::DriveKind>,
    serial: Option<String>,
    model: Option<String>,
    stat: Option<block::Stat>,
}

/// Every physical block device: the entries of `/sys/block` with a `device` link. Partitions are
/// not under `/sys/block` at all, and loop, ram, zram, dm and md devices are virtual, with no
/// device behind them -- which is what keeps zram, already counted under `system.memory`, from
/// being reported as a drive.
fn block_disks(sysfs_root: &Path) -> Vec<Disk> {
    let block_dir = sysfs_root.join("block");
    let Ok(entries) = fs::read_dir(&block_dir) else {
        return Vec::new();
    };
    let mut names: Vec<String> =
        entries.filter_map(Result::ok).map(|e| e.file_name().to_string_lossy().into_owned()).collect();
    // Stable record order between runs, as for the sensors.
    names.sort();

    names
        .into_iter()
        .filter_map(|name| {
            let dir = block_dir.join(&name);
            let device = dir.join("device");
            fs::symlink_metadata(&device).ok()?;
            let sysfs_path = fs::canonicalize(&dir)
                .map(|path| path.to_string_lossy().into_owned())
                .unwrap_or_default();
            let kind = block::drive_kind(&name, &sysfs_path, read_trimmed(device.join("type")).as_deref());
            let (serial, model) = disk_identity(&name, &dir);
            let stat = read(dir.join("stat")).as_deref().and_then(block::parse_stat);
            Some(Disk { name, kind, serial, model, stat })
        })
        .collect()
}

/// Serial and model from wherever this kind of disk keeps them, for the drives SMART does not
/// cover -- and the serial is also what SMART is matched on, for the ones it does.
fn disk_identity(name: &str, dir: &Path) -> (Option<String>, Option<String>) {
    if name.starts_with("sd") {
        // A SCSI disk's sysfs model is the 16-character INQUIRY field and it has no serial file at
        // all; udev's database has both whole.
        let entry = read_trimmed(dir.join("dev")).and_then(|dev| read(Path::new(UDEV_DATA).join(format!("b{dev}"))));
        let serial = entry.as_deref().and_then(|e| block::udev_property(e, "ID_SERIAL_SHORT"));
        let model = entry
            .as_deref()
            .and_then(|e| block::udev_property(e, "ID_MODEL_ENC"))
            .map(|m| block::decode_udev_enc(&m));
        (block::identity(serial), block::identity(model))
    } else {
        // NVMe and MMC keep both on the device (the controller, the card: `model` on one, `name`
        // on the other); virtio-blk keeps a serial on the disk itself and has no model.
        let serial = read(dir.join("device/serial")).or_else(|| read(dir.join("serial")));
        let model = read(dir.join("device/model")).or_else(|| read(dir.join("device/name")));
        (block::identity(serial), block::identity(model))
    }
}

/// What `smartctl` reports, one entry per device it can talk to, with the device name `--scan-open`
/// gave it.
fn smart_drives(smartctl: &Path) -> Vec<(String, smart::Drive)> {
    let Some(scan) = output(smartctl, &["--scan-open", "--json"]) else {
        return Vec::new();
    };

    smart::parse_scan(&scan)
        .iter()
        .filter_map(|device| {
            let mut args = vec!["--json", "--health", "--all"];
            if let Some(dev_type) = &device.dev_type {
                args.push("-d");
                args.push(dev_type);
            }
            args.push(&device.name);

            // smartctl exits non-zero for conditions that are still perfectly readable (bit 2 is
            // "some SMART command failed"), so the JSON is parsed regardless of status.
            let text = Command::new(smartctl)
                .args(&args)
                .output()
                .ok()
                .and_then(|out| String::from_utf8(out.stdout).ok())?;
            Some((device.name.clone(), smart::parse_smart(&text)?))
        })
        .collect()
}

/// One `system.drive` per physical block device, plus a family-specific sub measurement for the
/// ones SMART reports on.
///
/// SMART is matched to a disk by serial first and by name only as a fallback (`block::match_smart`):
/// smartctl addresses an NVMe drive by its controller (`/dev/nvme0`) while the block device is the
/// namespace (`nvme0n1`), and the serial is what both agree on. A matched drive keeps SMART's serial
/// and model as its identity -- the
/// identity its records carried before the block counters were added -- and takes its `kind` from
/// the block layer, which can say `usb` where SMART, looking through the bridge, says `sata`.
///
/// The families are separate measurement types rather than one record with a `kind` attribute
/// because `type` is the only indexed column in the receiver's store: as `system.drive.nvme` a
/// query for wear rides the index, while as an attribute it would scan every row ever written.
fn drive_records(sysfs_root: &Path, smartctl: Option<&Path>) -> Vec<Record> {
    let smart = smartctl.map(smart_drives).unwrap_or_default();
    let disks = block_disks(sysfs_root);

    let matched = block::match_smart(
        &disks.iter().map(|d| (d.name.as_str(), d.serial.as_deref())).collect::<Vec<_>>(),
        &smart.iter().map(|(name, d)| (name.as_str(), d.serial.as_deref())).collect::<Vec<_>>(),
    );
    for (i, (name, drive)) in smart.iter().enumerate() {
        if !matched.contains(&Some(i)) {
            eprintln!(
                "smartctl reports {name} (serial {:?}), which matches no block device; not reported",
                drive.serial
            );
        }
    }

    let mut records = Vec::new();
    for (disk, matched) in disks.iter().zip(&matched) {
        let drive = matched.map(|i| &smart[i].1);
        let serial = drive.and_then(|d| d.serial.clone()).or_else(|| disk.serial.clone());
        let model = drive.and_then(|d| d.model.clone()).or_else(|| disk.model.clone());
        let identify = |record: Record| {
            record
                .with_attr("sn", serial.clone().map(Value::Str))
                .with_attr("model", model.clone().map(Value::Str))
        };

        let stat = disk.stat;
        let count = |n: u64| Value::Int(n as i64);
        let bytes = |sectors: u64| count(sectors.saturating_mul(block::SECTOR_BYTES));
        records.push(
            identify(Record::new("system.drive"))
                .with_attr("kind", disk.kind.or(drive.and_then(|d| d.kind)).map(|k| Value::str(k.as_str())))
                .with_field("device", Value::str(&disk.name))
                .with_field("read_bytes", stat.map(|s| bytes(s.read_sectors)))
                .with_field("written_bytes", stat.map(|s| bytes(s.write_sectors)))
                .with_field("discarded_bytes", stat.and_then(|s| s.discard_sectors).map(bytes))
                .with_field("reads", stat.map(|s| count(s.reads)))
                .with_field("writes", stat.map(|s| count(s.writes)))
                .with_field("flushes", stat.and_then(|s| s.flushes).map(count))
                .with_field("read_time_ms", stat.map(|s| count(s.read_ms)))
                .with_field("write_time_ms", stat.map(|s| count(s.write_ms)))
                .with_field("io_time_ms", stat.map(|s| count(s.io_ms)))
                .with_field("passed", drive.and_then(|d| d.passed).map(Value::Bool))
                .with_field("power_on_hours", drive.and_then(|d| d.power_on_hours).map(Value::Int)),
        );

        let Some(drive) = drive else {
            continue;
        };
        if let Some(nvme) = &drive.nvme {
            records.push(
                identify(Record::new("system.drive.nvme"))
                    .with_field("percentage_used", nvme.percentage_used.map(Value::Int))
                    .with_field("available_spare", nvme.available_spare.map(Value::Int))
                    .with_field("media_errors", nvme.media_errors.map(Value::Int))
                    .with_field("unsafe_shutdowns", nvme.unsafe_shutdowns.map(Value::Int))
                    .with_field("critical_warning", nvme.critical_warning.map(Value::Int)),
            );
        }

        if let Some(sata) = &drive.sata {
            let attribute = |name: &str| sata.attributes.get(name).copied().map(Value::Int);
            records.push(
                identify(Record::new("system.drive.sata"))
                    .with_field("reallocated_sector_ct", attribute("reallocated_sector_ct"))
                    .with_field("reported_uncorrect", attribute("reported_uncorrect"))
                    .with_field("command_timeout", attribute("command_timeout"))
                    .with_field("current_pending_sector", attribute("current_pending_sector"))
                    .with_field("offline_uncorrectable", attribute("offline_uncorrectable"))
                    .with_field("power_cycle_count", attribute("power_cycle_count"))
                    .with_field("udma_crc_error_count", attribute("udma_crc_error_count"))
                    .with_field("wear_leveling_count", attribute("wear_leveling_count"))
                    .with_field("total_lbas_written", attribute("total_lbas_written"))
                    .with_field("failing_now", Value::Int(sata.failing_now as i64))
                    .with_field("failed_past", Value::Int(sata.failed_past as i64)),
            );
        }
    }
    records
}

/// The system profile symlink only exists once something has set it (`nixos-rebuild`, or
/// `nix-env -p`), so a freshly booted VM has no generation number at all.
fn generation_record(profiles_dir: &Path) -> Record {
    let profile = read_link(SYSTEM_PROFILE);
    let count = fs::read_dir(profiles_dir).ok().map(|entries| {
        entries
            .filter_map(Result::ok)
            .filter(|entry| {
                let name = entry.file_name().to_string_lossy().into_owned();
                name.starts_with("system-") && name.ends_with("-link")
            })
            .count()
    });

    Record::new("system.generation")
        .with_field(
            "current",
            profile.as_deref().and_then(collect::parse_generation).map(|n| Value::Int(n as i64)),
        )
        .with_field("current_system", read_link("/run/current-system").map(Value::Str))
        .with_field("booted_system", read_link("/run/booted-system").map(Value::Str))
        .with_field("count", count.map(|c| Value::Int(c as i64)))
}

/// The host's identity and the kernel's own health counters.
///
/// `monotonic_time_seconds` is the run's one reading of CLOCK_MONOTONIC, taken with the batch's
/// timestamp, so a consumer can line records up against the monotonic timestamps systemd and the
/// journal use. It is not `uptime_seconds` (CLOCK_BOOTTIME), which keeps counting through suspend.
///
/// The counters are reported raw, and two of them need care when read:
/// * `hung_task_detect_count` goes up by one on every scan for as long as a task stays stuck, so
///   it is a rate, not a count of incidents.
/// * `tainted` is a bitmask whose healthy value is not 0 wherever out-of-tree or staging modules
///   load (1024 on the Pi: the staging gpib driver sets C). An alert masks the bits it cares about.
///
/// The `psi_*` totals are null when PSI is off -- compiled out, or built default-disabled and
/// booted without `psi=1`, which is how the Pi's kernel ships.
fn host_record(
    flake_lock: Option<&PathBuf>,
    input: &str,
    sysfs_root: &Path,
    now_monotonic_micros: u64,
) -> Record {
    let locked = flake_lock
        .and_then(read)
        .and_then(|text| collect::parse_flake_lock(&text, input));

    let psi = |resource: &str| {
        read(format!("/proc/pressure/{resource}"))
            .as_deref()
            .map(collect::parse_psi_totals)
            .unwrap_or_default()
    };
    let (io, memory, cpu) = (psi("io"), psi("memory"), psi("cpu"));
    let stall_seconds = |micros: Option<u64>| micros.map(|m| Value::Double(m as f64 / 1_000_000.0));
    let number = |path: PathBuf| read_u64(path).map(|n| Value::Int(n as i64));
    let kernel = sysfs_root.join("kernel");

    Record::new("system.host")
        .with_field(
            "uptime_seconds",
            read("/proc/uptime").as_deref().and_then(collect::parse_uptime_seconds).map(Value::Double),
        )
        .with_field(
            "monotonic_time_seconds",
            Value::Double(now_monotonic_micros as f64 / 1_000_000.0),
        )
        .with_field("kernel_release", read_trimmed("/proc/sys/kernel/osrelease").map(Value::Str))
        .with_field(
            "nixos_version",
            read_trimmed("/run/current-system/nixos-version").map(Value::Str),
        )
        .with_field(
            "common_commit_id",
            locked.as_ref().and_then(|l| l.rev.clone()).map(Value::Str),
        )
        .with_field("common_last_modified", locked.as_ref().and_then(|l| l.last_modified).map(Value::Int))
        .with_field("common_ref", locked.as_ref().and_then(|l| l.reference.clone()).map(Value::Str))
        .with_field("oops_count", number(kernel.join("oops_count")))
        .with_field("warn_count", number(kernel.join("warn_count")))
        .with_field(
            "hung_task_detect_count",
            number(PathBuf::from("/proc/sys/kernel/hung_task_detect_count")),
        )
        .with_field("psi_io_full_total_seconds", stall_seconds(io.full))
        .with_field("psi_io_some_total_seconds", stall_seconds(io.some))
        .with_field("psi_memory_full_total_seconds", stall_seconds(memory.full))
        .with_field("psi_memory_some_total_seconds", stall_seconds(memory.some))
        .with_field("psi_cpu_some_total_seconds", stall_seconds(cpu.some))
        .with_field("tainted", number(PathBuf::from("/proc/sys/kernel/tainted")))
        .with_field("softlockup_count", number(kernel.join("softlockup_count")))
        .with_field("hardlockup_count", number(kernel.join("hardlockup_count")))
        .with_field("rcu_stall_count", number(kernel.join("rcu_stall_count")))
}

/// Whether the iroh-ssh failsafe has opened port 22, and when it last did.
///
/// "Port 22 closed" is the absence of the failsafe's tagged runtime rule: there is no static
/// 22-accept in the firewall, so the tag is the only thing that ever opens it.
fn iroh_failsafe_record(
    marker: &Path,
    rule_tag: &str,
    nft: Option<&PathBuf>,
    now_unix_micros: Option<u64>,
) -> Record {
    let port_22_open = nft
        .and_then(|nft| output(nft, &["list", "chain", "inet", "nixos-fw", "input-allow"]))
        .map(|chain| chain.contains(rule_tag));

    let last_engaged = read_trimmed(marker)
        .and_then(|text| text.parse::<u64>().ok())
        .zip(now_unix_micros)
        .and_then(|(engaged_unix_seconds, now)| {
            systemd::seconds_since(now, engaged_unix_seconds.checked_mul(1_000_000)?)
        });

    Record::new("system.iroh_failsafe")
        .with_field("port_22_open", port_22_open.map(Value::Bool))
        .with_field("last_engaged_seconds_ago", last_engaged.map(Value::Double))
}

/// The boot partition check's result. The check reads the raw disk, which takes root, so it runs
/// before this program does and leaves its answer in a file.
fn boot_partition_record(result: &Path) -> Record {
    let valid = read_trimmed(result).and_then(|text| text.parse::<bool>().ok());
    Record::new("system.boot_partition_check")
        .with_field("boot_partition_valid", valid.map(Value::Bool))
}

/// Units to report on: the configured watch list, plus anything currently failing.
///
/// "Failing" includes `auto-restart`, not just `failed`: a unit crash-looping under `Restart=`
/// never settles into `failed`, and that is precisely the state `n_restarts` exists to expose.
fn units_to_report(systemctl: &Path, watch: &[String]) -> Vec<String> {
    let mut units: Vec<String> = watch.to_vec();
    if let Some(text) = output(
        systemctl,
        &["list-units", "--state=failed,auto-restart", "--plain", "--no-legend", "--no-pager"],
    ) {
        for unit in systemd::parse_unit_names(&text) {
            if !units.contains(&unit) {
                units.push(unit);
            }
        }
    }
    units
}

fn show(systemctl: &Path, unit: &str, properties: &[&str]) -> BTreeMap<String, String> {
    // Every property read here is rendered raw by `show` (states are plain strings, monotonic
    // timestamps plain integers). Timespan-valued properties are NOT -- see timer_records --
    // so anything added to this list wants checking against `busctl` first.
    let mut args = vec!["show", unit, "--no-pager"];
    let property_args: Vec<String> = properties.iter().map(|p| format!("--property={p}")).collect();
    args.extend(property_args.iter().map(String::as_str));
    output(systemctl, &args).map(|text| systemd::parse_show_properties(&text)).unwrap_or_default()
}

fn unit_records(
    systemctl: &Path,
    watch: &[String],
    success_dir: &Path,
    now_monotonic_micros: u64,
    now_unix_micros: Option<u64>,
) -> Vec<Record> {
    units_to_report(systemctl, watch)
        .into_iter()
        .map(|unit| {
            let properties = show(
                systemctl,
                &unit,
                &[
                    "ActiveState",
                    "SubState",
                    "Result",
                    "NRestarts",
                    "ActiveEnterTimestampMonotonic",
                ],
            );
            let property = |name: &str| properties.get(name).filter(|v| !v.is_empty()).cloned();

            let active_enter = property("ActiveEnterTimestampMonotonic")
                .as_deref()
                .and_then(systemd::parse_micros)
                .and_then(|then| systemd::seconds_since(now_monotonic_micros, then));

            // The marker is written by the unit's own OnSuccess handler, so a run that failed
            // never touches it -- which is the whole reason this is not derivable from
            // ActiveEnterTimestamp, a value a failing unit keeps refreshing.
            let last_success = read_trimmed(success_dir.join(format!("{unit}.last-success")))
                .and_then(|text| text.parse::<u64>().ok())
                .zip(now_unix_micros)
                .and_then(|(unix_seconds, now)| {
                    systemd::seconds_since(now, unix_seconds.checked_mul(1_000_000)?)
                });

            Record::new("system.unit")
                .with_attr("unit", Value::str(&unit))
                .with_field("active_state", property("ActiveState").map(Value::Str))
                .with_field("sub_state", property("SubState").map(Value::Str))
                .with_field("result", property("Result").map(Value::Str))
                .with_field(
                    "n_restarts",
                    property("NRestarts").and_then(|v| v.parse::<i64>().ok()).map(Value::Int),
                )
                .with_field("active_enter_seconds_ago", active_enter.map(Value::Double))
                .with_field("last_success_seconds_ago", last_success.map(Value::Double))
        })
        .collect()
}

/// Read over D-Bus rather than through `systemctl show`.
///
/// `show` is systemd's human-facing renderer, and for these two properties that matters:
/// it prints `NextElapseUSecMonotonic` as the timespan `1d 1h 9min 11.561569s`, where the
/// property itself is a plain `t 90551561569`. Asking the bus for the value skips the
/// formatting entirely instead of re-parsing prose back into a number.
fn timer_records(
    busctl: &Path,
    watch: &[String],
    now_monotonic_micros: u64,
    now_unix_micros: Option<u64>,
) -> Vec<Record> {
    watch
        .iter()
        .map(|timer| {
            let path = systemd::bus_unit_path(timer);
            let elapse = output(
                busctl,
                &[
                    "get-property",
                    "org.freedesktop.systemd1",
                    &path,
                    "org.freedesktop.systemd1.Timer",
                    "NextElapseUSecMonotonic",
                    "NextElapseUSecRealtime",
                ],
            )
            .map(|text| systemd::parse_busctl_micros(&text))
            .unwrap_or_default();
            let property = |index: usize| elapse.get(index).copied().flatten();

            // A calendar timer schedules in realtime and reports USEC_INFINITY on the monotonic
            // side; an OnBootSec timer does the opposite, and once it has elapsed it reports
            // neither -- normal operation, not a fault, and it lands as a null.
            let monotonic =
                property(0).and_then(|then| systemd::seconds_until(now_monotonic_micros, then));
            let realtime = property(1)
                .zip(now_unix_micros)
                .and_then(|(then, now)| systemd::seconds_until(now, then));

            Record::new("system.timer")
                .with_attr("unit", Value::str(timer))
                .with_field("next_elapse_seconds_until", monotonic.or(realtime).map(Value::Double))
        })
        .collect()
}

/// One record per configured NTS provider, whatever chrony has to say about it.
///
/// Both reads are `-N` (names, not the resolved address, which is anycast for two of the four
/// providers) and `-a` (including sources whose hostname has not resolved, which are absent
/// otherwise -- so the record would vanish exactly when the provider is most broken). See
/// `chrony.rs` for why each of those is load-bearing.
///
/// A chronyc that cannot be run at all leaves both reads empty, which produces a record per
/// provider with every field null rather than no records: "chrony did not answer" is a different
/// fact from "this provider is unreachable", and only one of them is about the provider.
fn time_provider_records(chronyc: &Path, providers: &[chrony::Provider]) -> Vec<Record> {
    let sources = output(chronyc, &["-c", "-N", "sources", "-a"]).unwrap_or_default();
    let authdata = output(chronyc, &["-c", "-N", "authdata", "-a"]).unwrap_or_default();

    chrony::statuses(providers, &sources, &authdata)
        .into_iter()
        .zip(providers)
        .map(|(status, provider)| {
            Record::new("system.time_provider")
                .with_attr("provider", Value::str(&provider.name))
                .with_attr("operator", Value::str(&provider.operator))
                .with_field("reachable", status.reachable.map(Value::Bool))
                .with_field("reach", status.reach.map(|reach| Value::Int(reach as i64)))
                .with_field("state", status.state.map(Value::str))
                .with_field("stratum", status.stratum.map(Value::Int))
                .with_field("poll_seconds", status.poll_seconds.map(Value::Double))
                .with_field(
                    "last_rx_seconds",
                    status.last_rx_seconds.map(|seconds| Value::Int(seconds as i64)),
                )
                .with_field("offset_seconds", status.offset_seconds.map(Value::Double))
                .with_field("auth_mode", status.auth_mode.map(Value::str))
                .with_field("nts_ke_count", status.nts_ke_count.map(Value::Int))
                .with_field("nts_ke_attempts", status.nts_ke_attempts.map(Value::Int))
                .with_field(
                    "nts_last_ke_seconds",
                    status.nts_last_ke_seconds.map(|seconds| Value::Int(seconds as i64)),
                )
                .with_field("nts_cookies", status.nts_cookies.map(Value::Int))
                .with_field("nts_naks", status.nts_naks.map(Value::Int))
        })
        .collect()
}

/// One record per configured DoH provider, derived from dnscrypt-proxy's own journal.
///
/// The window has to span `cert_refresh_delay` or no refresh pass falls inside it and every
/// provider reports unknown; the NixOS module asserts that it does. See `dnscrypt.rs` for why
/// `ok` is an absence rule rather than something read off a failure line.
fn dns_provider_records(
    journalctl: &Path,
    unit: &str,
    providers: &[DohProvider],
    window: Duration,
    now_unix_micros: Option<u64>,
) -> Vec<Record> {
    let since = format!("-{}s", window.as_secs());
    // No `--priority` filter, and that is not an oversight: dlog writes to stderr with no level
    // prefix and the unit passes no `-syslog`, so systemd stamps NOTICE, INFO and WARNING alike
    // with SyslogLevel=, which defaults to info. Narrowing by priority here would drop every line
    // this reads or none of them, depending on where the threshold fell.
    let text = output(
        journalctl,
        &[
            "--unit",
            unit,
            "--since",
            &since,
            "--output=json",
            "--output-fields=MESSAGE,__REALTIME_TIMESTAMP",
            "--no-pager",
        ],
    )
    .unwrap_or_default();

    let entries = dnscrypt::parse_entries(&text);
    let names: Vec<String> = providers.iter().map(|p| p.name.clone()).collect();

    dnscrypt::statuses(&names, &entries, now_unix_micros)
        .into_iter()
        .zip(providers)
        .map(|(status, provider)| {
            Record::new("system.dns_provider")
                .with_attr("provider", Value::str(&provider.name))
                .with_attr("hostname", Value::str(&provider.hostname))
                .with_field("ok", status.ok.map(Value::Bool))
                .with_field("rtt_ms", status.rtt_ms.map(Value::Int))
                .with_field("error", status.error.map(Value::Str))
                .with_field("probe_age_seconds", status.probe_age_seconds.map(Value::Double))
                .with_field("last_ok_seconds", status.last_ok_seconds.map(Value::Double))
                .with_field("last_fail_seconds", status.last_fail_seconds.map(Value::Double))
                // In the body rather than the attributes, for the reason system.journal gives:
                // changing the window would otherwise re-key every provider's series. It is also
                // the only thing that says what an absent `ok` covers.
                .with_field("window_seconds", Value::Int(window.as_secs() as i64))
        })
        .collect()
}

/// One record per source that logged at warning or worse in the window -- a unit, the kernel, or
/// "unattributed" (see `systemd::journal_source`); none for a quiet host.
///
/// The window is `now - interval` rather than a journal cursor, because a cursor is state and
/// this producer deliberately has none. A message landing exactly on the boundary may be counted
/// twice or missed, which is tolerable for a count in a way it would not be for log text.
fn journal_records(journalctl: &Path, window: Duration) -> Vec<Record> {
    let since = format!("-{}s", window.as_secs());
    let Some(text) = output(
        journalctl,
        &[
            "--since",
            &since,
            "--priority=warning",
            "--output=json",
            "--output-fields=PRIORITY,_SYSTEMD_UNIT,_TRANSPORT,SYSLOG_FACILITY",
            "--no-pager",
        ],
    ) else {
        return Vec::new();
    };

    systemd::parse_journal_counts(&text)
        .into_iter()
        .map(|(unit, counts)| {
            Record::new("system.journal")
                .with_attr("unit", Value::str(&unit))
                .with_field("warning", Value::Int(counts.warning as i64))
                .with_field("err", Value::Int(counts.err as i64))
                .with_field("crit", Value::Int(counts.crit as i64))
                // Emitted so a consumer can turn the counts into a rate without knowing the
                // timer's cadence, and in the body rather than the attributes: changing the
                // window would otherwise re-key every unit's series.
                .with_field("window_seconds", Value::Int(window.as_secs() as i64))
        })
        .collect()
}

// ---------------------------------------------------------------------------------------------

fn format_pairs(pairs: &[(String, Value)]) -> String {
    pairs
        .iter()
        .map(|(key, value)| match value {
            Value::Str(s) => format!("{key}={s}"),
            Value::Int(i) => format!("{key}={i}"),
            Value::Double(d) => format!("{key}={d}"),
            Value::Bool(b) => format!("{key}={b}"),
            Value::Null => format!("{key}=null"),
        })
        .collect::<Vec<_>>()
        .join(" ")
}

fn run(options: Options) -> Result<(), String> {
    // Captured before collection so every record in the batch carries one reading of the clock;
    // the receiver does the same with its own processed_time.
    let time_unix_nano = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map_err(|e| format!("system clock is before the unix epoch: {e}"))?
        .as_nanos() as u64;
    let now_unix_micros = unix_micros_now();
    let now_monotonic_micros = monotonic_micros_now();

    let mut resource_attributes = vec![("service.name".to_owned(), Value::str("system-metrics"))];
    if let Some(hostname) = read_trimmed("/proc/sys/kernel/hostname") {
        resource_attributes.push(("host.name".to_owned(), Value::Str(hostname)));
    }
    if let Some(boot_id) = read_trimmed("/proc/sys/kernel/random/boot_id") {
        resource_attributes.push(("boot_id".to_owned(), Value::Str(boot_id)));
    }
    resource_attributes.extend(options.resource_attributes.iter().cloned());

    // Each group is gated on `wants` before it runs, not filtered afterwards: the six-hourly DoH
    // collection is this same binary with `--only`, and a filter at the end would still have slept
    // through the CPU sample and stat'd every mount to throw the results away.
    let mut records = Vec::new();
    if options.wants("system.cpu") {
        records.push(cpu_record(options.cpu_sample));
    }
    if options.wants("system.memory") {
        records.push(memory_record(&options.sysfs_root));
    }
    if options.wants("system.filesystem") {
        records.extend(filesystem_records(
            &options.exclude_fstypes,
            &options.sysfs_root,
            &options.btrfs_scrub_dir,
            now_unix_micros,
        ));
    }
    // Every host, SMART or not: the block counters need no tool and no capability, and SMART only
    // adds to the records of the drives it can talk to.
    if options.wants("system.drive") {
        records.extend(drive_records(&options.sysfs_root, options.smartctl.as_deref()));
    }
    if options.wants("system.generation") {
        records.push(generation_record(&options.profiles_dir));
    }
    if options.wants("system.host") {
        records.push(host_record(
            options.flake_lock.as_ref(),
            &options.flake_input,
            &options.sysfs_root,
            now_monotonic_micros,
        ));
    }
    if let Some(marker) = &options.iroh_failsafe_marker {
        if options.wants("system.iroh_failsafe") {
            records.push(iroh_failsafe_record(
                marker,
                &options.failsafe_rule_tag,
                options.nft.as_ref(),
                now_unix_micros,
            ));
        }
    }
    if let Some(result) = &options.boot_partition_result {
        if options.wants("system.boot_partition_check") {
            records.push(boot_partition_record(result));
        }
    }
    if options.wants("system.sensor") {
        let hwmon_root = options
            .hwmon_root
            .clone()
            .unwrap_or_else(|| options.sysfs_root.join("class/hwmon"));
        records.extend(sensor_records(&hwmon_root));
    }
    if let Some(systemctl) = &options.systemctl {
        if options.wants("system.unit") {
            records.extend(unit_records(
                systemctl,
                &options.units,
                &options.success_dir,
                now_monotonic_micros,
                now_unix_micros,
            ));
        }
    }
    if let Some(busctl) = &options.busctl {
        if options.wants("system.timer") {
            records.extend(timer_records(
                busctl,
                &options.timers,
                now_monotonic_micros,
                now_unix_micros,
            ));
        }
    }
    if let Some(journalctl) = &options.journalctl {
        if options.wants("system.journal") {
            records.extend(journal_records(journalctl, options.journal_window));
        }
    }
    if let Some(chronyc) = &options.chronyc {
        if options.wants("system.time_provider") && !options.nts_providers.is_empty() {
            records.extend(time_provider_records(chronyc, &options.nts_providers));
        }
    }
    if let Some(journalctl) = &options.journalctl {
        if options.wants("system.dns_provider") && !options.doh_providers.is_empty() {
            records.extend(dns_provider_records(
                journalctl,
                &options.dnscrypt_unit,
                &options.doh_providers,
                options.dns_window,
                now_unix_micros,
            ));
        }
    }

    if options.dry_run {
        println!("resource {}", format_pairs(&resource_attributes));
        println!("scope {} {}", otlp::SCOPE_NAME, otlp::SCOPE_VERSION);
        for record in &records {
            println!(
                "record {} | attrs: {} | body: {}",
                record.event_name,
                format_pairs(&record.attributes),
                format_pairs(&record.body)
            );
        }
        return Ok(());
    }

    let payload = otlp::encode(&otlp::build_request(&resource_attributes, &records, time_unix_nano));
    let response = uds::post(&options.socket, INGEST_PATH, PROTOBUF, &payload)?;

    if response.status != 200 {
        return Err(format!(
            "receiver answered {} for {} record(s): {}",
            response.status,
            records.len(),
            String::from_utf8_lossy(&response.body).trim()
        ));
    }

    // A 200 does not mean everything landed: OTLP reports per-record rejections in the body so
    // clients stop retrying data that will never be accepted. Treating that as success would
    // lose measurements without a trace.
    let rejections = otlp::decode_rejections(&response.body)
        .map_err(|e| format!("undecodable ExportLogsServiceResponse: {e}"))?;
    if rejections.count > 0 {
        return Err(format!(
            "receiver rejected {} of {} record(s): {}",
            rejections.count,
            records.len(),
            rejections.message
        ));
    }

    println!("reported {} measurements to {}", records.len(), options.socket.display());
    Ok(())
}

fn main() -> ExitCode {
    match parse_args(std::env::args().skip(1)) {
        Ok(None) => {
            print!("{USAGE}");
            ExitCode::SUCCESS
        }
        Ok(Some(options)) => match run(options) {
            Ok(()) => ExitCode::SUCCESS,
            Err(message) => {
                eprintln!("system-metrics: {message}");
                ExitCode::FAILURE
            }
        },
        Err(message) => {
            eprintln!("system-metrics: {message}\n\n{USAGE}");
            ExitCode::from(2)
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn args(list: &[&str]) -> Vec<String> {
        list.iter().map(|s| s.to_string()).collect()
    }

    #[test]
    fn defaults_point_at_the_module_provided_socket() {
        let options = parse_args(args(&[]).into_iter()).unwrap().unwrap();
        assert_eq!(options.socket, PathBuf::from(DEFAULT_SOCKET));
        assert_eq!(options.cpu_sample, Duration::from_secs(1));
        assert!(!options.dry_run);
        assert!(options.exclude_fstypes.is_empty());
        assert_eq!(options.sysfs_root, PathBuf::from("/sys"));
        assert_eq!(options.flake_input, "common");
    }

    /// Every tool is opt-in: without a path the records that need it are simply not produced,
    /// which is what keeps a host that has no smartctl from failing every tick.
    #[test]
    fn tools_are_absent_until_the_module_supplies_them() {
        let options = parse_args(args(&[]).into_iter()).unwrap().unwrap();
        assert!(options.systemctl.is_none());
        assert!(options.journalctl.is_none());
        assert!(options.smartctl.is_none());
        assert!(options.nft.is_none());
        assert!(options.flake_lock.is_none());
        assert!(options.iroh_failsafe_marker.is_none());
        assert!(options.boot_partition_result.is_none());
    }

    #[test]
    fn repeatable_options_accumulate() {
        let options = parse_args(
            args(&[
                "--resource-attr",
                "device.id=dev-7",
                "--resource-attr",
                "site=budapest",
                "--exclude-fstype",
                "tmpfs",
                "--exclude-fstype",
                "9p",
                "--unit",
                "chronyd.service",
                "--unit",
                "nix-gc.service",
                "--timer",
                "nix-gc.timer",
                "--dry-run",
            ])
            .into_iter(),
        )
        .unwrap()
        .unwrap();

        assert_eq!(
            options.resource_attributes,
            vec![
                ("device.id".to_owned(), Value::str("dev-7")),
                ("site".to_owned(), Value::str("budapest")),
            ]
        );
        assert_eq!(options.exclude_fstypes, vec!["tmpfs".to_owned(), "9p".to_owned()]);
        assert_eq!(options.units, vec!["chronyd.service", "nix-gc.service"]);
        assert_eq!(options.timers, vec!["nix-gc.timer"]);
        assert!(options.dry_run);
    }

    #[test]
    fn a_resource_attr_value_may_contain_equals_signs() {
        let options =
            parse_args(args(&["--resource-attr", "note=a=b"]).into_iter()).unwrap().unwrap();
        assert_eq!(options.resource_attributes, vec![("note".to_owned(), Value::str("a=b"))]);
    }

    /// The DoH spec is NAME=HOSTNAME, and the hostname half is load-bearing rather than
    /// decorative: it is what says which records share dnscrypt-proxy's one pinned-address slot
    /// per host. A spec that lost it would still parse if the separator were optional, and the
    /// records would come back naming a dial target nothing dials.
    #[test]
    fn doh_provider_specs_name_the_stamp_and_its_hostname() {
        let options = parse_args(
            args(&[
                "--doh-provider",
                "cloudflare-ipv4=cloudflare-dns.com",
                "--doh-provider",
                "cloudflare-ipv6=cloudflare-dns.com",
                "--doh-provider",
                "odvr-ipv4=odvr.nic.cz",
            ])
            .into_iter(),
        )
        .unwrap()
        .unwrap();

        // The first two share a hostname and differ only in the family suffix of their name,
        // which is the shape the attribute exists to make visible: one dial target, two records,
        // and so one failure rather than two independent ones.
        assert_eq!(
            options.doh_providers,
            vec![
                DohProvider {
                    name: "cloudflare-ipv4".to_owned(),
                    hostname: "cloudflare-dns.com".to_owned(),
                },
                DohProvider {
                    name: "cloudflare-ipv6".to_owned(),
                    hostname: "cloudflare-dns.com".to_owned(),
                },
                DohProvider {
                    name: "odvr-ipv4".to_owned(),
                    hostname: "odvr.nic.cz".to_owned(),
                },
            ]
        );

        assert!(parse_doh_provider("cloudflare-ipv4").is_err());
        assert!(parse_doh_provider("=cloudflare-dns.com").is_err());
        assert!(parse_doh_provider("cloudflare-ipv4=").is_err());
    }

    #[test]
    fn malformed_arguments_are_refused_rather_than_guessed() {
        assert!(parse_args(args(&["--resource-attr", "nokey"]).into_iter()).is_err());
        assert!(parse_args(args(&["--doh-provider", "no-separator"]).into_iter()).is_err());
        assert!(parse_args(args(&["--socket"]).into_iter()).is_err());
        assert!(parse_args(args(&["--cpu-sample-seconds", "0"]).into_iter()).is_err());
        assert!(parse_args(args(&["--cpu-sample-seconds", "-1"]).into_iter()).is_err());
        assert!(parse_args(args(&["--journal-window-seconds", "0"]).into_iter()).is_err());
        assert!(parse_args(args(&["--nope"]).into_iter()).is_err());
    }

    #[test]
    fn help_short_circuits_before_collecting_anything() {
        assert!(parse_args(args(&["--help"]).into_iter()).unwrap().is_none());
    }

    fn body_of(record: &Record) -> BTreeMap<&str, &Value> {
        record.body.iter().map(|(key, value)| (key.as_str(), value)).collect()
    }

    /// A fresh directory under the build's temp dir, named per test so parallel tests never share.
    fn fixture_dir(name: &str) -> PathBuf {
        let dir = std::env::temp_dir().join(format!("system-metrics-{name}-{}", std::process::id()));
        let _ = fs::remove_dir_all(&dir);
        fs::create_dir_all(&dir).unwrap();
        dir
    }

    /// A body key is never dropped: a consumer reading `system.host` gets the same keys from every
    /// host, whether or not this one has a flake.lock to read or a kernel that counts lockups.
    #[test]
    fn unreadable_sources_produce_null_fields_rather_than_shorter_records() {
        let record = host_record(
            Some(&PathBuf::from("/nonexistent/flake.lock")),
            "common",
            Path::new("/nonexistent"),
            0,
        );
        let keys: Vec<&str> = record.body.iter().map(|(key, _)| key.as_str()).collect();
        assert_eq!(
            keys,
            vec![
                "uptime_seconds",
                "monotonic_time_seconds",
                "kernel_release",
                "nixos_version",
                "common_commit_id",
                "common_last_modified",
                "common_ref",
                "oops_count",
                "warn_count",
                "hung_task_detect_count",
                "psi_io_full_total_seconds",
                "psi_io_some_total_seconds",
                "psi_memory_full_total_seconds",
                "psi_memory_some_total_seconds",
                "psi_cpu_some_total_seconds",
                "tainted",
                "softlockup_count",
                "hardlockup_count",
                "rcu_stall_count",
            ]
        );
        let body = body_of(&record);
        for key in ["common_commit_id", "common_last_modified", "common_ref"] {
            assert_eq!(body[key], &Value::Null, "{key}");
        }
        // Without a sysfs, every counter read from it is unknown rather than zero.
        for key in ["oops_count", "warn_count", "softlockup_count", "hardlockup_count", "rcu_stall_count"] {
            assert_eq!(body[key], &Value::Null, "{key}");
        }
    }

    /// The `/sys/kernel` counters come from under `--sysfs-root`, like every other sysfs read, and
    /// a kernel built without one of the detectors has no file for it: null, not 0.
    #[test]
    fn kernel_counters_are_read_from_the_sysfs_root() {
        let root = fixture_dir("kernel-counters");
        fs::create_dir_all(root.join("kernel")).unwrap();
        for (name, value) in [("oops_count", "2\n"), ("warn_count", "17\n"), ("softlockup_count", "1\n"), ("rcu_stall_count", "0\n")] {
            fs::write(root.join("kernel").join(name), value).unwrap();
        }

        let record = host_record(None, "common", &root, 5_250_000);
        fs::remove_dir_all(&root).unwrap();

        let body = body_of(&record);
        assert_eq!(body["oops_count"], &Value::Int(2));
        assert_eq!(body["warn_count"], &Value::Int(17));
        assert_eq!(body["softlockup_count"], &Value::Int(1));
        assert_eq!(body["rcu_stall_count"], &Value::Int(0));
        assert_eq!(body["hardlockup_count"], &Value::Null);
        // The run's monotonic reading, in seconds -- not a fresh read of some other clock.
        assert_eq!(body["monotonic_time_seconds"], &Value::Double(5.25));
    }

    fn write_files(dir: &Path, files: &[(&str, &str)]) {
        fs::create_dir_all(dir).unwrap();
        for (name, value) in files {
            fs::write(dir.join(name), value).unwrap();
        }
    }

    const BTRFS_UUID: &str = "aeb133da-7cd5-886b-8c01-349a3d792850";
    const BTRFS_TOTAL: u64 = 31_617_712_128;

    /// The Pi's root as its sysfs shows it, with `error_stats` for each device given.
    fn btrfs_fixture(name: &str, error_stats: &[&str]) -> PathBuf {
        let root = fixture_dir(name);
        let dir = root.join("fs/btrfs").join(BTRFS_UUID);
        write_files(&dir, &[(
            "commit_stats",
            "commits 286\ncur_commit_ms 0\nlast_commit_ms 38\nmax_commit_ms 4284\ntotal_commit_ms 16575\n",
        )]);
        write_files(&dir.join("allocation/data"), &[
            ("disk_total", "10183770112\n"),
            ("total_bytes", "10183770112\n"),
            ("bytes_used", "6189899776\n"),
        ]);
        // dup: twice as much on the disk as it holds.
        write_files(&dir.join("allocation/metadata"), &[
            ("disk_total", "2684354560\n"),
            ("total_bytes", "1342177280\n"),
            ("bytes_used", "375898112\n"),
        ]);
        write_files(&dir.join("allocation/system"), &[("disk_total", "67108864\n")]);
        for (devid, stats) in (1..).zip(error_stats) {
            write_files(&dir.join(format!("devinfo/{devid}")), &[("error_stats", stats)]);
        }
        root
    }

    #[test]
    fn a_btrfs_filesystem_reports_its_own_figures_and_its_last_scrub() {
        let root = btrfs_fixture("btrfs", &[
            "write_errs 1\nread_errs 2\nflush_errs 3\ncorruption_errs 4\ngeneration_errs 5\n",
            "write_errs 10\nread_errs 20\nflush_errs 30\ncorruption_errs 40\ngeneration_errs 50\n",
        ]);
        let scrub_dir = root.join("scrub");
        let status_name = format!("scrub.status.{BTRFS_UUID}");
        let status = format!(
            "scrub status:1\n{BTRFS_UUID}:1|super_errors:1|uncorrectable_errors:2|corrected_errors:3|canceled:0|finished:1\n"
        );
        write_files(&scrub_dir, &[(&status_name, &status)]);
        let ended = modified_unix_micros(&scrub_dir.join(&status_name)).unwrap();

        let record =
            btrfs_record("/", BTRFS_UUID, BTRFS_TOTAL, &root, &scrub_dir, Some(ended + 90_500_000));
        fs::remove_dir_all(&root).unwrap();

        assert_eq!(record.event_name, "system.filesystem.btrfs");
        assert_eq!(record.attributes, vec![
            ("mountpoint".to_owned(), Value::str("/")),
            ("uuid".to_owned(), Value::str(BTRFS_UUID)),
        ]);
        // The whole body, so a field that is dropped, renamed or read from the wrong file shows.
        assert_eq!(record.body, [
            ("write_errs", Value::Int(11)),
            ("read_errs", Value::Int(22)),
            ("flush_errs", Value::Int(33)),
            ("corruption_errs", Value::Int(44)),
            ("generation_errs", Value::Int(55)),
            // What `btrfs filesystem usage` said for these numbers.
            ("unallocated_bytes", Value::Int(18_682_478_592)),
            ("data_total_bytes", Value::Int(10_183_770_112)),
            ("data_used_bytes", Value::Int(6_189_899_776)),
            ("metadata_total_bytes", Value::Int(1_342_177_280)),
            ("metadata_used_bytes", Value::Int(375_898_112)),
            ("commits", Value::Int(286)),
            ("total_commit_ms", Value::Int(16_575)),
            ("max_commit_ms", Value::Int(4_284)),
            ("last_scrub_seconds_ago", Value::Double(90.5)),
            ("scrub_uncorrectable_errors", Value::Int(2)),
            ("scrub_corrected_errors", Value::Int(3)),
            ("scrub_super_errors", Value::Int(1)),
        ].map(|(key, value)| (key.to_owned(), value)));
    }

    /// A filesystem that has never been scrubbed has no status file. That is not a clean scrub, so
    /// the fields are null rather than 0.
    #[test]
    fn a_btrfs_that_was_never_scrubbed_has_no_scrub_result() {
        let root = btrfs_fixture("btrfs-unscrubbed", &["write_errs 0\nread_errs 0\n"]);
        let record = btrfs_record("/", BTRFS_UUID, BTRFS_TOTAL, &root, &root.join("none"), Some(1));
        fs::remove_dir_all(&root).unwrap();

        let body = body_of(&record);
        for key in ["last_scrub_seconds_ago", "scrub_uncorrectable_errors", "scrub_corrected_errors", "scrub_super_errors"] {
            assert_eq!(body[key], &Value::Null, "{key}");
        }
        // The rest does not depend on it.
        assert_eq!(body["write_errs"], &Value::Int(0));
        assert_eq!(body["commits"], &Value::Int(286));
    }

    /// btrfs prints `invalid` for a device whose counters it could not load. The other device's
    /// zeros are not the filesystem's.
    #[test]
    fn btrfs_error_counters_are_unknown_if_one_device_has_none() {
        let healthy = "write_errs 0\nread_errs 0\nflush_errs 0\ncorruption_errs 0\ngeneration_errs 0\n";
        let root = btrfs_fixture("btrfs-invalid", &[healthy, "invalid\n"]);
        let record = btrfs_record("/", BTRFS_UUID, BTRFS_TOTAL, &root, &root, Some(1));
        let nothing =
            btrfs_record("/", BTRFS_UUID, BTRFS_TOTAL, Path::new("/nonexistent"), &root, Some(1));
        fs::remove_dir_all(&root).unwrap();

        for record in [&record, &nothing] {
            let body = body_of(record);
            for key in ["write_errs", "read_errs", "flush_errs", "corruption_errs", "generation_errs"] {
                assert_eq!(body[key], &Value::Null, "{key}");
            }
        }
        assert_eq!(body_of(&nothing)["unallocated_bytes"], &Value::Null);
    }

    #[test]
    fn a_btrfs_mount_finds_its_uuid_among_the_mounted_ones() {
        let root = btrfs_fixture("btrfs-uuid", &[]);
        fs::create_dir_all(root.join("fs/btrfs/features")).unwrap();
        fs::create_dir_all(root.join("fs/btrfs/4c5b1e0e-0000-4000-8000-000000000000")).unwrap();
        // Subvolume 258, the Pi's /nix/store.
        let found = btrfs_uuid(&root, 0x41aca139_22b00740);
        let unknown = btrfs_uuid(&root, 0x41aca139_22b00741);
        fs::remove_dir_all(&root).unwrap();

        assert_eq!(found.as_deref(), Some(BTRFS_UUID));
        assert_eq!(unknown, None);
        assert_eq!(btrfs_uuid(Path::new("/nonexistent"), 0x41aca139_22b00740), None);
    }

    /// Only the check's own answer counts: no file, or something else in it, says nothing about the
    /// partition.
    #[test]
    fn the_boot_partition_is_valid_invalid_or_unknown() {
        let dir = fixture_dir("boot-partition");
        let valid = |content: &str| {
            fs::write(dir.join("result"), content).unwrap();
            body_of(&boot_partition_record(&dir.join("result")))["boot_partition_valid"].clone()
        };

        assert_eq!(valid("true\n"), Value::Bool(true));
        assert_eq!(valid("false\n"), Value::Bool(false));
        assert_eq!(valid(""), Value::Null);
        let missing = boot_partition_record(&dir.join("none"));
        fs::remove_dir_all(&dir).unwrap();

        assert_eq!(missing.event_name, "system.boot_partition_check");
        assert!(missing.attributes.is_empty());
        assert_eq!(missing.body, vec![("boot_partition_valid".to_owned(), Value::Null)]);
    }

    /// A host with no zram sums to zero, not to null: no zram means no RAM spent on swap.
    #[test]
    fn zram_sums_to_zero_when_there_are_no_devices() {
        assert_eq!(zram_sum(Path::new("/nonexistent"), "mm_stat", |_| Some(1)), 0);
    }

    #[test]
    fn sensor_and_drive_sweeps_are_empty_rather_than_failing_without_hardware() {
        assert!(sensor_records(Path::new("/nonexistent")).is_empty());
        assert!(drive_records(Path::new("/nonexistent"), Some(Path::new("/nonexistent/smartctl"))).is_empty());
        assert!(drive_records(Path::new("/nonexistent"), None).is_empty());
    }

    /// A disk is reported whether or not anything can talk SMART to it, and only what has a
    /// device behind it is a disk. The tree is the shape of a test VM's: a virtio disk, which has
    /// no spec'd kind and keeps its serial on the disk itself, next to a loop device.
    #[test]
    fn every_physical_disk_is_a_drive_with_its_counters() {
        let root = std::env::temp_dir().join(format!("system-metrics-block-{}", std::process::id()));
        let _ = fs::remove_dir_all(&root);
        let vda = root.join("block/vda");
        fs::create_dir_all(root.join("devices/virtio1")).unwrap();
        fs::create_dir_all(&vda).unwrap();
        std::os::unix::fs::symlink(root.join("devices/virtio1"), vda.join("device")).unwrap();
        fs::write(vda.join("serial"), "root\n").unwrap();
        fs::write(vda.join("stat"), "10 0 80 5 20 0 160 7 0 9 12 0 0 4 0 3 1\n").unwrap();
        fs::create_dir_all(root.join("block/loop0")).unwrap();
        fs::write(root.join("block/loop0/stat"), "1 0 8 1 0 0 0 0 0 1 1\n").unwrap();

        let records = drive_records(&root, None);
        fs::remove_dir_all(&root).unwrap();

        assert_eq!(records.len(), 1, "{records:?}");
        let drive = &records[0];
        assert_eq!(drive.event_name, "system.drive");
        assert_eq!(
            drive.attributes,
            vec![
                ("sn".to_owned(), Value::str("root")),
                ("model".to_owned(), Value::Null),
                ("kind".to_owned(), Value::Null),
            ]
        );
        let body: BTreeMap<&str, &Value> = drive.body.iter().map(|(k, v)| (k.as_str(), v)).collect();
        assert_eq!(body["device"], &Value::str("vda"));
        assert_eq!(body["read_bytes"], &Value::Int(80 * 512));
        assert_eq!(body["written_bytes"], &Value::Int(160 * 512));
        assert_eq!(body["discarded_bytes"], &Value::Int(4 * 512));
        assert_eq!(body["reads"], &Value::Int(10));
        assert_eq!(body["writes"], &Value::Int(20));
        assert_eq!(body["flushes"], &Value::Int(3));
        assert_eq!(body["read_time_ms"], &Value::Int(5));
        assert_eq!(body["write_time_ms"], &Value::Int(7));
        assert_eq!(body["io_time_ms"], &Value::Int(9));
        // No SMART: the keys stay, as nulls.
        assert_eq!(body["passed"], &Value::Null);
        assert_eq!(body["power_on_hours"], &Value::Null);
    }
}
