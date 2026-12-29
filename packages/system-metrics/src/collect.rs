//! Collectors. Every parser is a pure `&str -> T`, so the unit tests below run them against
//! fixture text instead of the live `/proc` -- a test that read the real `/proc/meminfo` could
//! only assert "some number came back", which is not a test of the parsing.
//!
//! I/O lives in `main.rs`; nothing here opens a file except the two `statvfs`-shaped helpers,
//! which have no text form to parse.

use std::collections::HashSet;
use std::path::Path;

/// A value as it goes into a measurement body or attribute set. Mirrors the subset of OTLP's
/// `AnyValue` this producer emits (see `otlp.rs`); anything richer would not survive the
/// receiver's flat attribute model anyway.
///
/// `Null` is the "could not be collected" case. Every field in a record is emitted on every run,
/// so a measurement type has one stable key set and a consumer never has to distinguish "the key
/// is gone" from "the schema changed"; see the `From<Option<Value>>` impl below, which is how
/// every fallible read reaches this enum.
#[derive(Debug, Clone, PartialEq)]
pub enum Value {
    Str(String),
    Int(i64),
    Double(f64),
    Bool(bool),
    Null,
}

impl Value {
    pub fn str(s: impl Into<String>) -> Self {
        Value::Str(s.into())
    }
}

/// The single conversion every fallible collector goes through: `None` becomes `Null` rather than
/// dropping the key. Written as a `From` so call sites read `.with_field("current", maybe_value)`
/// and no caller has to remember the convention.
impl From<Option<Value>> for Value {
    fn from(value: Option<Value>) -> Self {
        value.unwrap_or(Value::Null)
    }
}

/// One measurement. `event_name` becomes the receiver's `type` column and must be non-empty:
/// the receiver rejects records without it (they are not OTLP Events).
#[derive(Debug, Clone, PartialEq)]
pub struct Record {
    pub event_name: String,
    pub attributes: Vec<(String, Value)>,
    pub body: Vec<(String, Value)>,
}

impl Record {
    pub fn new(event_name: &str) -> Self {
        Record { event_name: event_name.to_owned(), attributes: Vec::new(), body: Vec::new() }
    }

    pub fn with_attr(mut self, key: &str, value: impl Into<Value>) -> Self {
        self.attributes.push((key.to_owned(), value.into()));
        self
    }

    pub fn with_field(mut self, key: &str, value: impl Into<Value>) -> Self {
        self.body.push((key.to_owned(), value.into()));
        self
    }
}

// ---------------------------------------------------------------------------------------------
// CPU

#[derive(Debug, Clone, Copy, PartialEq)]
pub struct LoadAvg {
    pub one: f64,
    pub five: f64,
    pub fifteen: f64,
}

pub fn parse_loadavg(text: &str) -> Option<LoadAvg> {
    let mut fields = text.split_whitespace();
    Some(LoadAvg {
        one: fields.next()?.parse().ok()?,
        five: fields.next()?.parse().ok()?,
        fifteen: fields.next()?.parse().ok()?,
    })
}

/// The aggregate `cpu` line of `/proc/stat`, reduced to the only two sums that matter here.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct CpuTimes {
    pub total: u64,
    pub idle: u64,
}

/// Reads the aggregate `cpu` line. `iowait` counts as idle: the CPU is not executing anything
/// during it, and calling a disk-bound host "busy" would make the number mean two things.
/// `guest`/`guest_nice` are excluded from the total because the kernel already counts them
/// inside `user`/`nice`.
pub fn parse_cpu_times(proc_stat: &str) -> Option<CpuTimes> {
    let line = proc_stat.lines().find(|l| l.starts_with("cpu "))?;
    let values: Vec<u64> =
        line.split_whitespace().skip(1).take(8).filter_map(|v| v.parse().ok()).collect();
    if values.len() < 4 {
        return None;
    }
    let idle = values[3] + values.get(4).copied().unwrap_or(0);
    Some(CpuTimes { total: values.iter().sum(), idle })
}

/// Busy share between two samples. `None` when the counters did not advance (a sample interval
/// too short to have crossed a tick) or ran backwards (a CPU going offline can drop its
/// accumulated time from the aggregate line). Both are "unknown", not 0%.
pub fn utilization_percent(first: &CpuTimes, second: &CpuTimes) -> Option<f64> {
    let total = second.total.checked_sub(first.total)?;
    let idle = second.idle.checked_sub(first.idle)?;
    if total == 0 {
        return None;
    }
    let busy = total.saturating_sub(idle) as f64;
    Some((busy / total as f64) * 100.0)
}

/// Online CPUs, counted from the per-core `cpuN` lines of `/proc/stat` -- the same file the
/// utilisation comes from, so the two can never describe different sets of CPUs.
pub fn parse_cpu_count(proc_stat: &str) -> usize {
    proc_stat
        .lines()
        .filter(|l| l.starts_with("cpu") && l.as_bytes().get(3).is_some_and(u8::is_ascii_digit))
        .count()
}

// ---------------------------------------------------------------------------------------------
// Memory

#[derive(Debug, Clone, Copy, PartialEq)]
pub struct Memory {
    pub total: u64,
    pub free: u64,
    pub available: u64,
    pub swap_total: u64,
    pub swap_free: u64,
}

/// `/proc/meminfo` values are kB (1024 bytes), converted to bytes here so every byte-valued
/// field this producer emits has the same unit.
pub fn parse_meminfo(text: &str) -> Option<Memory> {
    let field = |name: &str| -> Option<u64> {
        let line = text.lines().find(|l| l.starts_with(&format!("{name}:")))?;
        let kb: u64 = line.split_whitespace().nth(1)?.parse().ok()?;
        Some(kb * 1024)
    };

    Some(Memory {
        total: field("MemTotal")?,
        free: field("MemFree")?,
        // MemAvailable, not MemTotal - MemFree: reclaimable page cache is available to
        // applications, and counting it as used makes every healthy host look full.
        available: field("MemAvailable")?,
        // A kernel built without CONFIG_SWAP has no such lines at all, and 0 is the honest
        // reading of "there is no swap" either way.
        swap_total: field("SwapTotal").unwrap_or(0),
        swap_free: field("SwapFree").unwrap_or(0),
    })
}

/// Third field of a zram device's `mm_stat`: RAM actually consumed, including zsmalloc metadata
/// and fragmentation.
///
/// `SwapTotal`/`SwapFree` describe the *uncompressed* logical swap and say nothing about what it
/// costs; this is the only file that does. The per-attribute `mem_used_total` file was removed
/// from modern kernels, so `mm_stat` is the source.
pub fn parse_zram_mem_used_total(mm_stat: &str) -> Option<u64> {
    mm_stat.split_whitespace().nth(2)?.parse().ok()
}

/// A counter from a file of `name value` lines: `/proc/vmstat`, and btrfs's `error_stats` and
/// `commit_stats`. All cumulative, so a consumer reads one as a delta between two rows rather than
/// as a level.
pub fn parse_named_counter(text: &str, name: &str) -> Option<u64> {
    text.lines()
        .find_map(|line| line.strip_prefix(name)?.strip_prefix(' ')?.trim().parse().ok())
}

// ---------------------------------------------------------------------------------------------
// Filesystems

#[derive(Debug, Clone, PartialEq)]
pub struct Mount {
    pub device: String,
    pub mountpoint: String,
    pub fstype: String,
}

/// `/proc/mounts` escapes space, tab, newline and backslash in the device and mountpoint fields
/// as three-digit octal. Undoing that matters for real mountpoints ("/mnt/My Disk"), and getting
/// it wrong would silently mislabel a record's `mountpoint` attribute.
fn unescape_mount_field(field: &str) -> String {
    let bytes = field.as_bytes();
    let mut out = String::with_capacity(field.len());
    let mut i = 0;
    while i < bytes.len() {
        if bytes[i] == b'\\' && i + 3 < bytes.len() {
            if let Some(byte) = std::str::from_utf8(&bytes[i + 1..i + 4])
                .ok()
                .and_then(|octal| u8::from_str_radix(octal, 8).ok())
            {
                out.push(byte as char);
                i += 4;
                continue;
            }
        }
        out.push(bytes[i] as char);
        i += 1;
    }
    out
}

/// Mounts worth measuring, in `/proc/mounts` order, minus the excluded filesystem types.
///
/// A mountpoint that appears twice keeps only its LAST entry: that is the mount actually visible
/// at the path, and the earlier one is shadowed and unreachable.
pub fn parse_mounts(text: &str, exclude_fstypes: &[String]) -> Vec<Mount> {
    let excluded: HashSet<&str> = exclude_fstypes.iter().map(String::as_str).collect();

    let mut mounts: Vec<Mount> = Vec::new();
    for line in text.lines() {
        let mut fields = line.split_whitespace();
        let (Some(device), Some(mountpoint), Some(fstype)) =
            (fields.next(), fields.next(), fields.next())
        else {
            continue;
        };
        if excluded.contains(fstype) {
            continue;
        }
        let mountpoint = unescape_mount_field(mountpoint);
        mounts.retain(|m| m.mountpoint != mountpoint);
        mounts.push(Mount {
            device: unescape_mount_field(device),
            mountpoint,
            fstype: fstype.to_owned(),
        });
    }
    mounts
}

#[derive(Debug, Clone, Copy, PartialEq)]
pub struct Usage {
    pub fsid: u64,
    pub total: u64,
    pub free: u64,
    pub available: u64,
}

/// Block counts are in `f_frsize` units; `f_bsize` is the preferred I/O size and using it here
/// is the classic way to get sizes wrong on filesystems where the two differ.
///
/// `f_flag` is deliberately not reported. An SD card that has flipped its root filesystem
/// read-only would be worth knowing about, but the collector runs under `ProtectSystem=strict`,
/// which read-only-remounts the whole hierarchy inside its own mount namespace -- so `ST_RDONLY`
/// here describes the sandbox, not the disk, and comes back set for every mount on a perfectly
/// healthy host. A field that is always true measures nothing.
pub fn usage(path: &Path) -> std::io::Result<Usage> {
    let stat = rustix::fs::statvfs(path)?;
    let unit = if stat.f_frsize > 0 { stat.f_frsize } else { stat.f_bsize };
    Ok(Usage {
        fsid: stat.f_fsid,
        total: stat.f_blocks * unit,
        free: stat.f_bfree * unit,
        available: stat.f_bavail * unit,
    })
}

/// Whether a btrfs mount's `f_fsid` belongs to the filesystem with this UUID, on whichever
/// subvolume the mount shows.
///
/// btrfs folds the UUID's four 32-bit words into two and mixes the subvolume's id into the second
/// (`btrfs_statfs`), so every subvolume of one filesystem reports a different `f_fsid`. The first
/// word is the UUID's alone and has to match; what is left of the second is the subvolume id,
/// which is 5 for the top level and at least 256 for the rest.
///
/// This and not the mount's source or its `st_dev`: the source can be a `/dev/mapper` name or a
/// `/dev/disk/by-*` link, which this unit's private `/dev` cannot resolve, and btrfs's `st_dev` is
/// an anonymous device that no `/sys/dev/block` entry names. The ioctl that returns the UUID
/// directly would need `unsafe`.
pub fn btrfs_fsid_matches(uuid: &str, f_fsid: u64) -> bool {
    let digits: String = uuid.chars().filter(|&c| c != '-').collect();
    let words: Option<Vec<u32>> = (0..4)
        .map(|i| u32::from_str_radix(digits.get(i * 8..i * 8 + 8)?, 16).ok())
        .collect();
    let Some([a, b, c, d]) = words.as_deref().filter(|_| digits.len() == 32) else {
        return false;
    };
    let subvolume = (f_fsid >> 32) as u32 ^ b ^ d;
    f_fsid as u32 == a ^ c && (subvolume == 5 || subvolume >= 256)
}

/// One counter out of btrfs-progs' scrub status file, summed over the filesystem's devices.
///
/// The file is a version line and then one line per device, `<uuid>:<devid>|name:value|...`. It
/// describes the last scrub, including one that is still running or was cancelled: progs rewrites
/// it every few seconds with what that scrub has counted so far.
///
/// `None` unless every device's line has the counter, since a partial sum would read as a real one.
pub fn parse_scrub_counter(text: &str, uuid: &str, name: &str) -> Option<u64> {
    let counts: Vec<u64> = text
        .lines()
        .filter_map(|line| line.strip_prefix(uuid)?.strip_prefix(':'))
        .map(|device| {
            device
                .split('|')
                .filter_map(|field| field.split_once(':'))
                .find(|(key, _)| *key == name)
                .and_then(|(_, value)| value.parse().ok())
        })
        .collect::<Option<_>>()?;
    (!counts.is_empty()).then(|| counts.iter().sum())
}

// ---------------------------------------------------------------------------------------------
// NixOS generation

/// `/nix/var/nix/profiles/system` points at `system-<N>-link`.
pub fn parse_generation(link_target: &str) -> Option<u64> {
    let name = Path::new(link_target).file_name()?.to_str()?;
    name.strip_prefix("system-")?.strip_suffix("-link")?.parse().ok()
}

// ---------------------------------------------------------------------------------------------
// Host

/// First field of `/proc/uptime`, in seconds.
pub fn parse_uptime_seconds(text: &str) -> Option<f64> {
    text.split_whitespace().next()?.parse().ok()
}

/// The cumulative stall totals of one `/proc/pressure/<resource>` file, in microseconds.
///
/// Each line is `some|full avg10=.. avg60=.. avg300=.. total=N`. Only `total` is taken: the
/// averages are the kernel's smoothing over windows this producer does not sample on, while the
/// total is a counter a consumer can difference over whatever interval it likes. Both halves are
/// optional because the `full` line of the `cpu` file only exists from 5.13 on.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub struct PsiTotals {
    pub some: Option<u64>,
    pub full: Option<u64>,
}

pub fn parse_psi_totals(text: &str) -> PsiTotals {
    let total = |kind: &str| {
        text.lines().find_map(|line| {
            let mut fields = line.split_whitespace();
            if fields.next()? != kind {
                return None;
            }
            fields.find_map(|field| field.strip_prefix("total="))?.parse().ok()
        })
    };
    PsiTotals { some: total("some"), full: total("full") }
}

/// What a `flake.lock` records about one input.
///
/// Every field is independently optional because the lock format makes them so: a `path:` input
/// has no `rev` at all, and `original.ref` exists only when the flake reference pins a branch --
/// which the deployed stubs do not, so `ref` is absent on the hosts this runs on.
#[derive(Debug, Clone, Default, PartialEq)]
pub struct LockedInput {
    pub rev: Option<String>,
    pub last_modified: Option<i64>,
    pub reference: Option<String>,
}

/// Reads one input's locked revision out of a `flake.lock`.
///
/// Reports what the lock file says, which is not necessarily what the running system was built
/// from: a `nixos-rebuild --override-input common ...` leaves the lock untouched. That is the
/// same property the Healthchecks report has had all along.
pub fn parse_flake_lock(text: &str, input: &str) -> Option<LockedInput> {
    let root: serde_json::Value = serde_json::from_str(text).ok()?;
    let node = root.get("nodes")?.get(input)?;
    let locked = node.get("locked");
    Some(LockedInput {
        rev: locked.and_then(|l| l.get("rev")).and_then(|v| v.as_str()).map(str::to_owned),
        last_modified: locked.and_then(|l| l.get("lastModified")).and_then(|v| v.as_i64()),
        reference: node
            .get("original")
            .and_then(|o| o.get("ref"))
            .and_then(|v| v.as_str())
            .map(str::to_owned),
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    const PROC_STAT: &str = "\
cpu  1000 20 300 8000 100 0 30 0 0 0
cpu0 500 10 150 4000 50 0 15 0 0 0
cpu1 500 10 150 4000 50 0 15 0 0 0
intr 12345
ctxt 67890
";

    #[test]
    fn loadavg_takes_the_three_averages() {
        let parsed = parse_loadavg("0.52 0.41 0.38 2/431 1234\n").unwrap();
        assert_eq!(parsed, LoadAvg { one: 0.52, five: 0.41, fifteen: 0.38 });
    }

    #[test]
    fn cpu_times_count_iowait_as_idle_and_ignore_guest() {
        let times = parse_cpu_times(PROC_STAT).unwrap();
        assert_eq!(times.total, 1000 + 20 + 300 + 8000 + 100 + 0 + 30 + 0);
        assert_eq!(times.idle, 8000 + 100);
    }

    #[test]
    fn cpu_count_comes_from_the_per_core_lines_only() {
        assert_eq!(parse_cpu_count(PROC_STAT), 2);
    }

    #[test]
    fn utilization_is_the_busy_share_of_the_delta() {
        let first = CpuTimes { total: 1000, idle: 900 };
        let second = CpuTimes { total: 1200, idle: 1050 };
        // 200 ticks elapsed, 150 of them idle -> 25% busy.
        assert_eq!(utilization_percent(&first, &second), Some(25.0));
    }

    #[test]
    fn utilization_is_unknown_rather_than_zero_when_nothing_elapsed() {
        let same = CpuTimes { total: 1000, idle: 900 };
        assert_eq!(utilization_percent(&same, &same), None);
    }

    /// Offlining a CPU can drop its accumulated time from the aggregate line, so the second
    /// sample reads lower than the first. That is unknown, not a negative utilisation.
    #[test]
    fn utilization_is_unknown_when_the_counters_run_backwards() {
        let first = CpuTimes { total: 1200, idle: 1050 };
        let second = CpuTimes { total: 1000, idle: 900 };
        assert_eq!(utilization_percent(&first, &second), None);
    }

    #[test]
    fn meminfo_converts_kb_to_bytes_and_prefers_available() {
        let parsed = parse_meminfo(
            "\
MemTotal:       16311428 kB
MemFree:          402060 kB
MemAvailable:   12006884 kB
Buffers:          128000 kB
SwapTotal:       8388604 kB
SwapFree:        8388604 kB
",
        )
        .unwrap();
        assert_eq!(parsed.total, 16311428 * 1024);
        assert_eq!(parsed.available, 12006884 * 1024);
        assert_eq!(parsed.swap_total, 8388604 * 1024);
        assert_eq!(parsed.swap_free, 8388604 * 1024);
        assert_ne!(parsed.available, parsed.total - parsed.free);
    }

    #[test]
    fn meminfo_tolerates_a_host_without_swap() {
        let parsed = parse_meminfo("MemTotal: 100 kB\nMemFree: 40 kB\nMemAvailable: 60 kB\n")
            .unwrap();
        assert_eq!(parsed.swap_total, 0);
        assert_eq!(parsed.swap_free, 0);
    }

    /// Fields are orig_data_size, compr_data_size, mem_used_total, mem_limit, mem_used_max, ...
    /// -- the third is the one that answers "what does this swap cost in RAM".
    #[test]
    fn zram_takes_mem_used_total_not_the_compressed_size() {
        let stat = "    4096       64    20480        0    20480        0        0        0     0\n";
        assert_eq!(parse_zram_mem_used_total(stat), Some(20480));
    }

    #[test]
    fn zram_mm_stat_that_is_truncated_is_unknown() {
        assert_eq!(parse_zram_mem_used_total("4096 64\n"), None);
    }

    #[test]
    fn named_counter_matches_the_whole_name() {
        let text = "nr_free_pages 1000\noom_kill 7\npgmajfault 29553\n";
        assert_eq!(parse_named_counter(text, "oom_kill"), Some(7));
        assert_eq!(parse_named_counter(text, "pgmajfault"), Some(29553));
        // A prefix of another counter's name must not match it.
        assert_eq!(parse_named_counter(text, "oom"), None);
        assert_eq!(parse_named_counter(text, "nr_free"), None);
    }

    fn excludes() -> Vec<String> {
        ["tmpfs", "proc", "sysfs", "9p"].iter().map(|s| s.to_string()).collect()
    }

    #[test]
    fn mounts_drop_the_excluded_filesystem_types() {
        let mounts = parse_mounts(
            "\
proc /proc proc rw,relatime 0 0
/dev/disk/by-label/nixos / ext4 rw,relatime 0 0
tmpfs /run tmpfs rw,nosuid 0 0
nixstore /nix/store 9p ro,trans=virtio 0 0
/dev/sda1 /boot vfat rw,relatime 0 0
",
            &excludes(),
        );
        let paths: Vec<&str> = mounts.iter().map(|m| m.mountpoint.as_str()).collect();
        assert_eq!(paths, vec!["/", "/boot"]);
        assert_eq!(mounts[0].fstype, "ext4");
        assert_eq!(mounts[0].device, "/dev/disk/by-label/nixos");
    }

    #[test]
    fn a_shadowed_mountpoint_keeps_only_the_visible_mount() {
        let mounts = parse_mounts(
            "\
/dev/sda1 /data ext4 rw 0 0
/dev/sdb1 /data xfs rw 0 0
",
            &excludes(),
        );
        assert_eq!(mounts.len(), 1);
        assert_eq!(mounts[0].fstype, "xfs");
    }

    #[test]
    fn mount_fields_are_octal_unescaped() {
        let mounts = parse_mounts("/dev/sdc1 /mnt/My\\040Disk ext4 rw 0 0\n", &excludes());
        assert_eq!(mounts[0].mountpoint, "/mnt/My Disk");
    }

    /// The Pi's own root: its UUID, and the `f_fsid` of its subvolumes 256 (`/`), 258 (`/nix`),
    /// 259 (`/home`) and 257 (`/swap`). `stat -f` prints the kernel's two words first-to-last,
    /// where `statvfs` puts the first one in the low half.
    #[test]
    fn every_subvolume_of_a_btrfs_matches_its_uuid() {
        let uuid = "aeb133da-7cd5-886b-8c01-349a3d792850";
        for printed in [0x22b00740_41aca13b_u64, 0x22b00740_41aca139, 0x22b00740_41aca138, 0x22b00740_41aca13a] {
            assert!(btrfs_fsid_matches(uuid, printed.rotate_left(32)), "{printed:x}");
        }
        // The top level, id 5.
        assert!(btrfs_fsid_matches(uuid, 0x22b00740_41aca03e_u64.rotate_left(32)));
    }

    #[test]
    fn another_filesystem_does_not_match_the_uuid() {
        let uuid = "aeb133da-7cd5-886b-8c01-349a3d792850";
        // One bit off in the word that is the UUID's alone.
        assert!(!btrfs_fsid_matches(uuid, 0x22b00741_41aca13b_u64.rotate_left(32)));
        // The right first word, but a remainder that is no subvolume id.
        assert!(!btrfs_fsid_matches(uuid, 0x22b00740_41aca03b_u64.rotate_left(32)));
        assert!(!btrfs_fsid_matches(uuid, 0));
        // `/sys/fs/btrfs` holds more than filesystems.
        assert!(!btrfs_fsid_matches("features", 0x22b00740_41aca13b_u64.rotate_left(32)));
        assert!(!btrfs_fsid_matches("", 0));
    }

    const SCRUB_STATUS: &str = "scrub status:1\n\
        aeb133da-7cd5-886b-8c01-349a3d792850:1|data_extents_scrubbed:198485|csum_errors:2|super_errors:1|uncorrectable_errors:2|corrected_errors:0|canceled:0|finished:1\n\
        aeb133da-7cd5-886b-8c01-349a3d792850:2|data_extents_scrubbed:198485|csum_errors:4|super_errors:0|uncorrectable_errors:1|corrected_errors:3|canceled:0|finished:1\n";

    #[test]
    fn scrub_counters_are_summed_over_the_devices() {
        let count = |name| parse_scrub_counter(SCRUB_STATUS, "aeb133da-7cd5-886b-8c01-349a3d792850", name);
        assert_eq!(count("uncorrectable_errors"), Some(3));
        assert_eq!(count("corrected_errors"), Some(3));
        assert_eq!(count("super_errors"), Some(1));
        // Whole names only.
        assert_eq!(count("errors"), None);
    }

    /// None of these is "no errors": a zero would read as a clean scrub.
    #[test]
    fn a_scrub_counter_that_cannot_be_read_is_unknown_rather_than_zero() {
        let uuid = "aeb133da-7cd5-886b-8c01-349a3d792850";
        assert_eq!(parse_scrub_counter("scrub status:1\n", uuid, "super_errors"), None);
        assert_eq!(parse_scrub_counter(SCRUB_STATUS, "4c5b1e0e-0000-4000-8000-000000000000", "super_errors"), None);
        // The second device's line is cut short, so the sum is not the filesystem's.
        let cut = format!("scrub status:1\n{uuid}:1|super_errors:1|finished:1\n{uuid}:2|csum_err");
        assert_eq!(parse_scrub_counter(&cut, uuid, "super_errors"), None);
    }

    #[test]
    fn generation_number_comes_from_the_profile_link_target() {
        assert_eq!(parse_generation("/nix/var/nix/profiles/system-42-link"), Some(42));
        assert_eq!(parse_generation("system-1-link"), Some(1));
        assert_eq!(parse_generation("/nix/store/abc-nixos-system-host-26.05"), None);
    }

    #[test]
    fn uptime_takes_the_first_field() {
        assert_eq!(parse_uptime_seconds("12345.67 98765.43\n"), Some(12345.67));
    }

    /// Verbatim shapes: io and memory carry both lines, cpu carries a `full` line of zeroes on
    /// current kernels and none at all before 5.13.
    #[test]
    fn psi_takes_the_total_of_each_line() {
        let io = "\
some avg10=0.00 avg60=0.12 avg300=0.03 total=14170894
full avg10=0.00 avg60=0.10 avg300=0.02 total=13424268
";
        assert_eq!(parse_psi_totals(io), PsiTotals { some: Some(14170894), full: Some(13424268) });

        let old_cpu = "some avg10=1.50 avg60=0.80 avg300=0.20 total=22006935\n";
        assert_eq!(parse_psi_totals(old_cpu), PsiTotals { some: Some(22006935), full: None });
    }

    /// `some` is a prefix of nothing and `full` of nothing, but a parser keyed on substrings
    /// would still read `avg10=` as a total or match `full` inside `some`'s line.
    #[test]
    fn psi_matches_the_line_kind_and_the_total_key_exactly() {
        let text = "\
full avg10=0.00 avg60=0.00 avg300=0.00 total=7
some avg10=9.99 avg60=0.00 avg300=0.00 total=11
";
        assert_eq!(parse_psi_totals(text), PsiTotals { some: Some(11), full: Some(7) });
        assert_eq!(parse_psi_totals("some avg10=0.00 total=x\n").some, None);
        assert_eq!(parse_psi_totals(""), PsiTotals::default());
    }

    #[test]
    fn a_missing_value_becomes_null_rather_than_dropping_the_key() {
        let record = Record::new("system.generation").with_field("current", None);
        assert_eq!(record.body, vec![("current".to_owned(), Value::Null)]);
    }

    const FLAKE_LOCK: &str = r#"{
      "nodes": {
        "common": {
          "locked": {
            "lastModified": 1786191634,
            "narHash": "sha256-uTC0M/3fcDjZwmS45mp+nvrR4ynziXEAealsLZKqz+U=",
            "owner": "sashee", "repo": "nixos-test", "type": "github",
            "rev": "8b3741955a446de07c0a9ae74c0a9c72421b6242"
          },
          "original": { "owner": "sashee", "repo": "nixos-test", "type": "github" }
        }
      },
      "root": "root", "version": 7
    }"#;

    /// The shape the deployed stubs actually produce: a rev and a lastModified, but no `ref`,
    /// because they name the input as `github:sashee/nixos-test` with no branch.
    #[test]
    fn flake_lock_reads_the_named_input_and_tolerates_a_missing_ref() {
        let locked = parse_flake_lock(FLAKE_LOCK, "common").unwrap();
        assert_eq!(locked.rev.as_deref(), Some("8b3741955a446de07c0a9ae74c0a9c72421b6242"));
        assert_eq!(locked.last_modified, Some(1786191634));
        assert_eq!(locked.reference, None);
    }

    #[test]
    fn flake_lock_reports_the_branch_when_the_input_pins_one() {
        let text = FLAKE_LOCK.replace(
            r#""original": { "owner": "sashee", "repo": "nixos-test", "type": "github" }"#,
            r#""original": { "owner": "sashee", "repo": "nixos-test", "type": "github", "ref": "main" }"#,
        );
        assert_eq!(parse_flake_lock(&text, "common").unwrap().reference.as_deref(), Some("main"));
    }

    #[test]
    fn flake_lock_without_the_input_is_unknown_rather_than_empty() {
        assert_eq!(parse_flake_lock(FLAKE_LOCK, "nixpkgs"), None);
        assert_eq!(parse_flake_lock("not json", "common"), None);
    }
}
