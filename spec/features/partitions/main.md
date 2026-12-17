## Main partition

* holds the system and at least 15GiB extra free space
* BTRFS
    * crc32c checksum
    * single data
    * dup metadata
    * nodesize: 16K
    * sectorsize: 4K
    * compress with zstd
    * label: <hostname>-root
* mounted with:
    * noatime
    * compressed: zstd
    * discard=async
    * rescue=usebackuproot
* subvolumes:
    * @ => / (default subvolume)
        * @/nix => /nix
        * @/swap => /swap
        * @/home => /home

