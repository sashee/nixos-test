## System

* zram swap enabled
* everything should work in IPv6-only networks and IPv4-only networks as well
* vm.dirty_bytes = 268435456
* vm.dirty_background_bytes = 67108864
* fstrim timer is enabled
* PSI is active (/proc/pressure exists)
* taint bit E is not set
    * modules are signed using kmodigest and the kernel gets the signatures

### IO scheduler

* for SATA/USB (`sd*`) and SD/eMMC (`mmcblk*`) disks => set to BFQ
* otherwise keep the kernel default

### Nix CPU and IO scheduling

* applies to the gc, the auto-upgrade, and the nix-daemon
* they go into a top-level systemd slice with this config:
    * CPUWeight=20
    * IOWeight=20

### Time synchronization

* time synchronization is using chrony
    * uses NTS with a predetermined pool of servers (only hostnames)
    * must use multiple servers to detect incorrect servers
    * must be able to persist NTS cookies between reboots
    * must write the last known good time regularly and bump the time forward to this persisted value on boot

* time correction service
    * [motivation](./time-correction-motivation.md)
    * [implementation details](./time-correction-details.md)
    * a separate service runs every hour and after boot
    * it chooses 2 distinct sets of providers, where each set contains a provider for DoH and a provider for NTS
    * for each set
        * resolve the IP address of the NTS using the DoH (follow redirects if needed)
        * it bypasses the time checks for the received TLS certificates
        * get the NTS session tokens, also bypassing time checks for the certificates
        * get the authenticated time from the NTP
        * check the received timestamp
            * if it's before a known floor (nixpkgs.lastModified) => error
            * retroactively verify all the seen TLS certificates
        * any error fails the service run
    * if the times received do not agree within tolerance => error
    * if the current system time is within the validity times of all TLS certificates used for the verification => finish with success
    * otherwise => sets the system time to the received timestamp

### Checking the FAT partition

* whenever the FAT partition needs to be changed, the process described here shall be used

* check the MBR
    * check that these bytes are correct:
        * 0x1C2: 0xEE
        * 0x1C6: 0x01 0x00 0x00 0x00
        * 0x1CE-0x1FD: all 0x00
        * 0x1FE: 0x55 0xAA
    * any difference => failed
* check the GPT
    * primary header: sector 1, backup header: last sector of the disk
    * for both headers (offsets are within the header):
        * header checksum: 4 bytes at 0x10 (little-endian)
            * crc32 of the first 92 bytes, with the checksum itself replaced with zeros
        * entries checksum: 4 bytes at 0x58 (little-endian)
            * crc32 of the 16384 bytes of the entries
            * primary: 16384 bytes starting from sector 2
            * backup: the 16384 bytes before the backup header's sector
    * the backup position in the primary header (8 bytes at 0x20) == last sector of the disk
    * the entries checksum is the same in both headers
    * any difference or error => failed
* `fsck.fat -n` on the partition
    * exits with error => failed
* check the boot sector backup against the boot sector
    * read 2 bytes (little-endian) at 0x0B => sector size
    * read 2 bytes (little-endian) at 0x32 => boot sector backup position
    * calculate boot sector backup position in bytes => sector size * boot sector backup position
        * if it is 0 => failed
    * `cmp -n 512 -i "0:$off"`
        * `$off`: the backup boot sector position in bytes
        * different or error => failed
* if the FAT partition declares the full file list
    * `mdir -/ -a`: check that only the required files are present
    * if there are other files => failed
* `mcopy` and calculate the correct hash
    * if a hash does not match or the file can't be read => failed

