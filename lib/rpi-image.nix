# The full rpi5 disk image (spec/features/installation.md, spec/features/rpi/rpi-bootloader.md
# "Partitions", spec/features/partitions/main.md).
#
# A build-machine derivation: only the CONTENT is aarch64. GPT, FAT, btrfs and the env copies
# are laid down with the build machine's own tools, so on an x86 laptop nothing here is
# emulated except what the toplevel's closure already needs.
#
# Layout (MiB): 0 GPT + protective MBR | 8 env | 24 env (redundant) | 32 FAT32 (64) |
# 96 main btrfs (mainSizeMiB) | 1 MiB tail for the backup GPT.
#
# The output is zstd-compressed: the raw image is mostly unallocated btrfs space, and the Nix
# store keeps no sparse files, so a raw output would cost the full card size on disk.
# `zstdcat <img>.zst | dd of=/dev/sdX bs=4M conv=fsync` writes it.
{ pkgs                      # the build machine's nixpkgs
, lib ? pkgs.lib
, hostname
, toplevel                  # the generation both links point at
, normal ? toplevel         # overrides, for tests that need a trial state on the card
, fallback ? toplevel
, fat                       # packages/rpi-boot-fat for the same spec
, mainSizeMiB ? 28 * 1024   # spec: the initial main partition is at most 28 GiB
, minFreeMiB ? 15 * 1024    # spec: "at least 15GiB extra free space"
, compress ? true
}:
let
  ids = import ./rpi-boot-ids.nix { inherit lib; } hostname;
  closure = pkgs.closureInfo { rootPaths = [ toplevel normal fallback ]; };
  totalMiB = 96 + mainSizeMiB + 1;
in
assert lib.assertMsg (mainSizeMiB <= 28 * 1024) "rpi image: the main partition may be at most 28 GiB";
let image = pkgs.runCommand "${hostname}-sd.img${lib.optionalString compress ".zst"}" {
  nativeBuildInputs = with pkgs; [
    btrfs-progs dosfstools mtools util-linux proot libfaketime zstd nix coreutils
  ];
  # The system the image carries, buildable on its own: on an x86 build machine the aarch64
  # closure can be built where that is native (the Pi) and copied over first. The rest is what
  # ./rpi-image-check.nix compares the finished image against.
  passthru = { inherit toplevel normal fallback hostname minFreeMiB fat; };
} ''
  set -euo pipefail

  # ---- root filesystem tree: everything inside the default subvolume @ ----
  root=$PWD/tree/@
  mkdir -p $root/nix/store $root/home $root/swap $root/boot $root/etc
  xargs -I % cp -a --reflink=auto % -t $root/nix/store/ < ${closure}/store-paths

  # The store database, loaded now rather than on first boot, so the card is a valid NixOS
  # store from its first mount.
  nix-store --store "$root" --load-db < ${closure}/registration

  # One system profile generation, the image's. The update process advances it.
  mkdir -p $root/nix/var/nix/profiles
  ln -s ${toplevel} $root/nix/var/nix/profiles/system-1-link
  ln -s system-1-link $root/nix/var/nix/profiles/system

  # Both links point straight at store paths, never at a profile link.
  ln -s ${normal} $root/boot/normal
  ln -s ${fallback} $root/boot/fallback
  touch $root/etc/NIXOS

  # "at least 15GiB extra free space": checked on the uncompressed tree, so zstd only adds.
  used_mib=$(( $(du -sb --apparent-size tree | cut -f1) / 1024 / 1024 ))
  if [ $(( ${toString mainSizeMiB} - used_mib )) -lt ${toString minFreeMiB} ]; then
    echo "rpi image: $used_mib MiB of content leaves less than ${toString minFreeMiB} MiB free in ${toString mainSizeMiB} MiB" >&2
    exit 1
  fi

  # ---- main partition: btrfs ----
  # Everything on it is root:root (spec/features/partitions/main.md), but the tree above is the
  # build user's (uid 1000, which is `nixos` on the Pi), and mkfs.btrfs records what stat
  # returns. fakeroot cannot change that: mkfs.btrfs walks the tree with glibc's nftw, whose
  # internal fstatat calls never reach an LD_PRELOAD wrapper. proot -0 rewrites the stat
  # results at the syscall level instead. (`unshare -r` would too, but Ubuntu 24.04 -- the
  # CI runners -- forbids unprivileged user namespaces.) Checked after mkfs below.
  truncate -s ${toString mainSizeMiB}M main.img
  faketime -f "1970-01-01 00:00:01" proot -0 mkfs.btrfs \
    --csum crc32c -d single -m dup --nodesize 16k --sectorsize 4k \
    --label ${ids.rootLabel} --uuid ${ids.rootUuid} \
    --rootdir tree \
    --subvol default:@ --subvol @/nix --subvol @/home --subvol @/swap \
    --compress zstd \
    main.img
  btrfs check main.img
  # Every inode in every tree; a failed dump (or none found) fails the assignment.
  owners=$(btrfs inspect-internal dump-tree main.img \
    | grep -oE ' uid [0-9]+ gid [0-9]+' | sort | uniq -c)
  echo "inode owners on the main partition:"; echo "$owners"
  if echo "$owners" | grep -qv ' uid 0 gid 0$'; then
    echo "rpi image: inodes on the main partition that are not root:root" >&2
    exit 1
  fi

  # ---- FAT partition: flat, exactly the spec's files ----
  truncate -s 64M fat.img
  mkfs.vfat -F 32 --invariant fat.img
  # FAT32 means at least 65525 clusters: below that, a reader decides by cluster count and
  # takes the volume for FAT16 whatever the boot sector says.
  clusters=$(fsck.fat -v -n fat.img | sed -n 's/^ *\([0-9]*\) data clusters.*/\1/p')
  if [ -z "$clusters" ] || [ "$clusters" -lt 65525 ]; then
    echo "rpi image: the FAT partition has '$clusters' clusters; FAT32 needs at least 65525" >&2
    exit 1
  fi
  for f in ${fat.fatFiles}/*; do
    mcopy -i fat.img -m "$f" ::/
  done
  mdir -i fat.img ::/

  # ---- disk ----
  truncate -s ${toString totalMiB}M disk.img
  sfdisk --no-reread --no-tell-kernel disk.img <<EOF
  label: gpt
  label-id: ${ids.diskGuid}
  unit: sectors

  start=$((32 * 2048)), size=$((64 * 2048)), type=C12A7328-F81F-11D2-BA4B-00A0C93EC93B, uuid=${ids.fatPartitionGuid}
  start=$((96 * 2048)), size=$((${toString mainSizeMiB} * 2048)), type=0FC63DAF-8483-4772-8E79-3D69D8477DE4, uuid=${ids.mainPartitionGuid}
  EOF
  dd if=${fat.envImage} of=disk.img bs=1M seek=8 conv=notrunc,sparse status=none
  dd if=${fat.envImage} of=disk.img bs=1M seek=24 conv=notrunc,sparse status=none
  dd if=fat.img of=disk.img bs=1M seek=32 conv=notrunc,sparse status=none
  dd if=main.img of=disk.img bs=1M seek=96 conv=notrunc,sparse status=none
  sfdisk --dump disk.img

  # The pre-first-partition region must still be exactly the spec's.
  dd if=disk.img bs=1M skip=1 count=31 status=none | cmp - ${fat.preFirstPartition}

  ${if compress then "zstd -T0 -q disk.img -o $out" else "mv disk.img $out"}
''; in
# The spec check of this very image (./rpi-image-check.nix), built on demand.
lib.extendDerivation true {
  layoutCheck = import ./rpi-image-check.nix { inherit pkgs image; };
} image
