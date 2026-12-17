## Main partition

* spans the remaining of the disk
* BTRFS
* mounted with:
    * noatime
    * compressed: zstd
* subvolumes:
    * @ => /
    * @nix => /nix
    * @swap => /swap
    * @home => /home

