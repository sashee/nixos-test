## Bootloader

### Partitions

* GPT partition table
    * with protective MBR
    * disk GUID: sha256 of `<hostname>-partition`, first 32 hex digits, 13th and 17th digits replaced with `8`
* the first 32MiB is left free
* a 64MiB FAT32 partition
    * partition type: `C12A7328-F81F-11D2-BA4B-00A0C93EC93B` (EFI)
    * partition GUID: sha256 of `<hostname>-partition-fat`, first 32 hex digits, 13th and 17th digits replaced with `8`
* then the [main partition](../partitions/main.md)

### Pre-first partition

* uses nixpkgs revision `f13cc2263db2091fb4650f8029eb334455cbde33`
* 2 copies of the U-boot configuration are set on the card:
    * two identical copies, written to 8MiB and 24MiB
    * the `bootcount` and the `upgrade_available` are set, both to 0
        *  `mkenvimage -r -s 0x4000 -o env.bin seed.txt`, seed.txt: bootcount=0, upgrade_available=0
* the hash from 1MiB to 32MiB: `sha256-mCTbuxST91WNDn4SX5mWES8XgzJpngE1SyNkvl/vaYw=`
    * this is only the initial value, it will change during runtime

### FAT partition

* config.txt (`sha256-RnP0ySKil8KL1a9jIws9bwjdAfqfnPTGRy7OJdXi720=`)
* u-boot.bin (`sha256-9NWX8lvAMF2l7eTZACz5GPZoYpINgx+EjFzN806j5Q0=`)
* dtb
    * bcm2712-rpi-5-b.dtb (`sha256-/PuuxassRZNG7bwOkQeQ+MjLOkCutzPG2tuSVbORBkg=`)
    * bcm2712-d-rpi-5-b.dtb (`sha256-NYoaTtnennNsR4QSlMuVv57aTVB5lOVOqkkRc7CuaBI=`)
* firmware
    * pieeprom.upd (`sha256-89GsSYh79d5dW1B31FBzZJYtzrA97cW/jDZPFXjhS3c=`)
    * pieeprom.sig (`sha256-d0TzgCoiZU2pzAnQ8q/YKUXFqAxKDK4kS5oUPTpDgyI=`)

* all the files are fixed and are not auto-updated
* these files are never written from the system, only manually
    * also not mounted
        * `systemd.generators.systemd-gpt-auto-generator = "/dev/null"`
* flat structure, no directories
* there are no other files in the partition

#### pieeprom

* generated with `rpi-eeprom-config --config --timestamp <timestamp>`
    * command is coming from nixpkgs
        * revision `f13cc2263db2091fb4650f8029eb334455cbde33`
        * package `raspberrypi-eeprom`
    * firmware file is coming from:
        * from `https://github.com/raspberrypi/rpi-eeprom`
        * version `v2026.12.02-2712`
        * file `firmware-2712/default/pieeprom-2026-12-02.bin`
    * timestamp is `1796169600`
        * needs to be bumped otherwise it won't be applied by the firmware
* config (everything goes into the `[all]` section, in the order that appears here):
    * bootloader log on UART
        * BOOT_UART=1
    * only SD
        * BOOT_ORDER=0xf1
    * headless
        * POWER_OFF_ON_HALT=0
        * WAIT_FOR_POWER_BUTTON=0
    * watchdog for until U-boot starts
        * BOOT_WATCHDOG_TIMEOUT=60
    * update firmware
        * FREEZE_VERSION=0
        * ENABLE_SELF_UPDATE=1
    * speedup
        * NET_INSTALL_ENABLED=0

* pieeprom.sig: `SOURCE_DATE_EPOCH=<timestamp> rpi-eeprom-digest -c 2712`
    * same timestamp as for the config

#### config.txt

* everything goes into the `[all]` section in the order it appears here
* u-boot booting
    * arm_64bit=1
    * kernel=u-boot.bin
* arm the watchdog until u-boot takes it over
    * kernel_watchdog_timeout=15
* allow bootloader updates
    * bootloader_update=1
* DTB files
    * upstream_kernel=1

#### dtb

* from the mainline kernel (`linux_7_3`, nixpkgs revision `f13cc2263db2091fb4650f8029eb334455cbde33`)
    * bcm2712-rpi-5-b.dtb
    * bcm2712-d-rpi-5-b.dtb

* modifications, in this order (`fdtput`, nixpkgs revision `f13cc2263db2091fb4650f8029eb334455cbde33`):
    * /aliases: watchdog = "/soc@107c000000/watchdog@7d200000"
    * /soc@107c000000/watchdog@7d200000: early-watchdog (empty property)

#### u-boot.bin

* generated with `buildUBoot` from nixpkgs revision `f13cc2263db2091fb4650f8029eb334455cbde33`
    * the `defconfig` is `rpi_arm64_defconfig`
    * anything else goes into the `extraConfig` part
    * needs a check that verifies that every option set in the config makes it into the resolved config
    * has to use aarch64 emulation
        * this is because it produces different binaries in different systems

* config
    * others
        * CONFIG_CMD_SYSBOOT=y
        * CONFIG_BOOTCOMMAND="sysboot mmc 0:2 any ${pxefile_addr_r} /boot/normal/extlinux.conf; reset"
        * CONFIG_BOOTCOUNT_ALTBOOTCMD="sysboot mmc 0:2 any ${pxefile_addr_r} /boot/fallback/extlinux.conf; reset"
    * btrfs support
        * CONFIG_FS_BTRFS=y
    * set that the stored config can only override bootcount and upgrade_available
        * CONFIG_ENV_WRITEABLE_LIST=y
        * CONFIG_ENV_FLAGS_LIST_STATIC="bootcount:dw,upgrade_available:dw"
    * headless
        * CONFIG_BOOTDELAY=-2
        * CONFIG_BOOT_RETRY=y
        * CONFIG_BOOT_RETRY_TIME=30
        * CONFIG_RESET_TO_RETRY=y
        * CONFIG_USE_PREBOOT=n
            * disable probing usb
    * boot counting enabled
        * CONFIG_BOOTCOUNT_LIMIT=y
        * CONFIG_BOOTCOUNT_ENV=y
        * CONFIG_BOOTCOUNT_BOOTLIMIT=3
    * env (that contains boot counting) is stored in the gap before the first partition
        * CONFIG_ENV_IS_IN_FAT=n
        * CONFIG_ENV_IS_IN_MMC=y
        * CONFIG_ENV_REDUNDANT=y
        * CONFIG_ENV_OFFSET=0x800000
        * CONFIG_ENV_OFFSET_REDUND=0x1800000
        * CONFIG_ENV_SIZE=0x4000
            * must match the config that generated the env files
    * watchdog enabled
        * CONFIG_WDT=y
        * CONFIG_WDT_BCM2835=y
        * CONFIG_WATCHDOG=y
        * CONFIG_WATCHDOG_AUTOSTART=y
        * CONFIG_WATCHDOG_TIMEOUT_MSECS=15000

### main partition

* 2 symlinks, both point to the current generation by default:
    * /boot/normal
    * /boot/fallback
* whenever they change the `sync -f /boot` has to be run
* both are nix GC roots
* they both point to the nix store and not to a profile link
* when they are changed, they have to be changed atomically (temporary symlink + mv -T)
* system generations: gc keeps 1
    * since there is no boot menu and the normal/fallback generations are GC roots, this does not make much difference

### U-boot env access

* all fw_printenv and fw_setenv calls will need to get this config via their `-c` arguments:

```
/dev/disk/by-path/platform-1000fff000.mmc  0x800000   0x4000
/dev/disk/by-path/platform-1000fff000.mmc  0x1800000  0x4000
```

* the size and the offsets must match the u-boot settings
* the `by-path/platform-1000fff000.mmc` is the SD controller on the rpi5

* before any fw_setenv call the env files need to be validated:
    * `fw_printenv -n upgrade_available`
    * `fw_printenv -n bootcount`
    * if any of these fail then the fw_setenv must not be called
    * in that case or when `fw_setenv` failed the operations that depend on that must be skipped as well

### Update process

* the units in this section `flock` the `/run/boot-state.lock`
    * install step
    * bless
    * disarm
    * detect failure

* checks fw_printenv
    * upgrade_available == 1 && !(bootcount == 0 || /boot/normal == /boot/fallback)
        * if true => skip the update
* build the new generation
* if the new toplevel != /boot/normal
    * set the system profile to the new toplevel
    * run the install step with the new generation

#### Install step

* arms u-boot and points /boot/normal to a generation
* one script, used by:
    * the upgrade (the running generation's copy)
    * `system.build.installBootLoader` (called by `nixos-rebuild switch/boot` with the new toplevel)
* `flock` the `/run/boot-state.lock`
* arm u-boot (atomically the two settings)
    * upgrade_available=1
    * bootcount=0
* point /boot/normal to the toplevel
* any failure => exits non-zero
* no "trial pending" check
    * a manual deploy always becomes the next trial
    * /boot/fallback is not touched, so the fallback stays the last blessed generation

#### Detect failure

* runs once after boot
* only when running the fallback
    * booted == /boot/fallback && /boot/fallback != /boot/normal && fw_printenv: upgrade_available == 1 && bootcount > 0
* make /boot/normal = /boot/fallback

#### Bless

* only when running a trial
    * booted == /boot/normal && /boot/normal != /boot/fallback
* repeatedly (invoked by a timer) check if the system is healthy
    * iroh-ssh tunnel is up and reachable
    * clock is synced
    * PID 1 holds `/dev/watchdog0`
        * so that watchdog feeding is working
* if healthy
    * make /boot/fallback = booted

#### Trial deadline

* runs once, 1 hour after boot
* if still a trial (booted == /boot/normal && /boot/normal != /boot/fallback) => reboot

#### Disarm U-boot eventually

* runs 15 minutes after boot and every hour after that
* if:
    * /boot/normal == /boot/fallback and fw_printenv: upgrade_available == 1 && bootcount > 0
* then disarm u-boot
    * upgrade_available=0

### Kernel

* kernel, initrd, and the device tree all come from the generation, not from the FAT partition

#### Device tree overlays

* DMA controllers that might interfere with the firmware are disabled
    * /axi/dma@10000, /axi/dma@10600: status = disabled
* EEPROM SPI is disabled as it uses DMA:
    * /soc@107c000000/spi@7d004000: status = disabled

#### extlinux.conf

* each generation contains its extlinux.conf
* all paths are absolute paths

* LABEL: the generation's store path
* LINUX
* INITRD
* FDTDIR
    * a directory that contains a `broadcom` directory with at least 2 files with the same name as the dtb files on the FAT partition
* APPEND: <the kernel command line arguments>

#### Command line

* init=<generation>/init

### Watchdog

* kernel feeds the watchdog
    * this is automatic, no settings needed
* userspace can't stop it
    * bcm2835_wdt.nowayout=1
* systemd needs to take it over
    * watchdog.open_timeout=300
* the main systemd feeds it after taking over
    * RuntimeWatchdogSec=300
    * systemd.settings.Manager
    * not for the initrd

### Error recovery

* emergency mode is off after the initrd: a failed mount does not stop the boot
    * systemd.enableEmergencyMode = false
* deadline for multi-user
    * systemd.targets.multi-user.unitConfig.JobTimeoutSec = "15min"
    * JobTimeoutAction = "reboot-force"

### Monitoring

* depends on the [local collector](../monitoring/local-collector.md) and sends the measurements to it
* collects every 60 minutes

* resource attributes:
    * service.name: "boot-trial-metrics"
    * host.name: /proc/sys/kernel/hostname
    * boot_id: /proc/sys/kernel/random/boot_id
* scope attributes:
    * name: "boot-trial-metrics"
* measurements are in the `system` namespace: `system.boot_trial`

#### boot_trial

* body:
    * fw_readable: both `fw_printenv -n upgrade_available` and `fw_printenv -n bootcount` succeed
    * upgrade_available: integer, only when fw_readable
    * bootcount: integer, only when fw_readable
    * booted_system: /run/booted-system, fully resolved
    * booted_is_normal: bool, booted_system == /boot/normal (fully resolved)
    * booted_is_fallback: bool, booted_system == /boot/fallback (fully resolved)
