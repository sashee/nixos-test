## Main partition

* holds the system and at least 15GiB extra free space
* partition
    * partition type: `0FC63DAF-8483-4772-8E79-3D69D8477DE4` (Linux)
    * partition GUID: sha256 of `<hostname>-partition-main`, first 32 hex digits, 13th and 17th digits replaced with `8`
* BTRFS
    * crc32c checksum
    * single data
    * dup metadata
    * nodesize: 16K
    * sectorsize: 4K
    * compress with zstd
    * label: `<hostname>-root`
    * uuid: sha256 of the `label`, first 32 hex digits, 13th and 17th digits replaced with `8`
* mounted with:
    * noatime
    * compressed: zstd
    * discard=async
    * rescue=usebackuproot
    * default subvolume
* subvolumes:
    * @ => / (default subvolume)
        * @/nix => /nix
        * @/swap => /swap
        * @/home => /home
* all files outside the /home is owned by root:root initially
* sysfs settings after every boot:
    * /sys/fs/btrfs/${uuid}/allocation/data/dynamic_reclaim = 1
    * /sys/fs/btrfs/${uuid}/allocation/data/periodic_reclaim = 1

### Periodic scrubbing

* runs 30 minutes after boot and every 24 hours after that
* idle IO priority
* stopping the service runs `btrfs scrub cancel /`

* `btrfs scrub resume -B /`
    * exit code == 0 => success
    * exit code == 2 => continue
    * any other code => error
* status file: `/var/lib/btrfs/scrub.status.$(findmnt -no UUID /)`
* timestamp: `stat -c %Y <status file>`
* if timestamp is more than 7 days ago or status file does not exist
    * `btrfs scrub start -B /`
