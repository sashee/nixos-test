## Checking the boot partition

* all reads need to make sure that they read the disk itself and not a cache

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
