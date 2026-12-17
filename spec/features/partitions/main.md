## Main partition

* spans the remaining of the disk
* BTRFS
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

