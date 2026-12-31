# Features for the RPI 5

## Information

* hostname: `nixos-rpi5`

## Installation

* [](./features/installation.md)

## System

* [](./features/system/system.md)
* DWARF/BTF disabled in the kernel due to disk space running out when compiling otherwise
* vm.dirty_bytes = 67108864
* vm.dirty_background_bytes = 16777216
* bluetooth enabled
* journal max size = 256M
* kernel is coming from https://github.com/nvmd/nixos-raspberrypi

### Checked requirements

* these kernel modules have to be available:
    * [](./features/rpi/required-modules.txt)
* these firmware files have to be present (compressed or not) in the firmware directory:
    * [](./features/rpi/required-firmware.txt)
* device tree, in every DTB U-Boot can load:
    * node exists, enabled, its compatible list contains the given string
        * [](./features/rpi/required-device-tree.txt)
    * every setting of the device tree overlays holds

### Kernel command line

* tryboot still works
    * reboot=w
* optimizations, vendor defaults
    * coherent_pool=1M
    * pci=pcie_bus_safe
    * numa_policy=interleave
    * numa=fake=8
* only the debug connector outputs messages
    * console=ttyAMA10,115200
* bluetooth needs this
    * 8250.nr_uarts=1
* plus what NixOS adds by default

### Device tree overlays

* cooling fan enabled:
    * /cooling_fan and the RP1 PWM (pwm@9c000) get status = "okay"
* wifi@1: local-mac-address => from hardware.nix
* bluetooth: local-bd-address => from hardware.nix

## Hardware.nix

* these are inputs for the system in build time
* defined on the machine itself, the build fails if any of them are missing

* bluetooth MAC address
* wifi MAC address

## Partitions

* [](./features/partitions/main.md)
* the initial size of the main partition can not be more than 28GiB
* root is mounted from `/dev/disk/by-path/platform-1000fff000.mmc-part2`

## Wifi

* [](./features/wifi.md)

### Setup helper

* if there is no wifi connection after 5 minutes of boot then it enters setup mode
* in setup mode:
    * automatically reboots after 10 minutes
    * starts a Wifi network where the password is the same as the ssid
    * the ssid is `nixos-rpi5-setup`
    * this network is a captive portal and has a webserver
    * opens the ports on the firewall that is needed for its operations
    * this webserver allows selecting a wifi network and providing a password
    * when an ssid+pw is provided, they are written to a place where networkmanager can find it and then reboot

## DNS-over-HTTPS

* [](./features/doh.md)
* captive portal handling is not needed

## Auto upgrade

* [](./features/auto-upgrade.md)
* if the new boot target is different from the booted system:
    * [check the boot partition](./features/system/checking-boot-partition.md)
    * if it is valid => reboot

## Auto GC

* [](./features/gc.md)
* only the last generation is kept

## Monitoring

* [](./features/monitoring.md)
* runs every 30 minutes

### Monitoring-platform monitoring

* [system metrics](./features/monitoring/system-metrics.md)
* [detected devices](./features/monitoring/detected-devices.md)

### Inverter monitoring

* [](./features/inverter-monitoring/inverter-monitoring.md)

### BMS monitoring

* [](./features/bms-monitoring/bms-monitoring.md)

## Monitoring platform

* [monitoring platform](./features/monitoring-platform/monitoring-platform.md)

## Pw-mgr

* [pw-mgr](./features/pw-mgr/pw-mgr.md)

## Media-store

* [media-store](./features/media-store/media-store.md)

## Thingspeak solar reporting

* a timer that fires every minute
* reads these via systemd:
    * an API key for the monitoring platform
    * a write API key for thingspeak
    * the iroh endpoint ticket
* if the clock is not synchronized, exit early
* the data interval: the end is the current time truncated to the interval, the start is end minus the interval
* it reads the last value in the data interval for these measurements from the monitoring platform (using the API key via its API, via iroh):
    * bms.status.soc_percent
    * bms.status.pack_power_watts
    * bms.status.temperature_1_celsius
    * bms.status.pack_voltage_volts
    * inverter.status.pv1_charging_power_watts
    * inverter.status.pv2_charging_power_watts
    * inverter.status.output_active_power_watts
    * inverter.status.battery_voltage_volts
* if there is at least one value:
    * make a POST request to https://api.thingspeak.com/update?api_key=<thingspeak key>&created_at=<timestamp>&field<N>=<val>
        * where:
            * <N> is the index of the measurement (1-based, the line it is specified in this document)
            * <val> is the value
            * <timestamp> is the end of the data interval in ISO8601 format in seconds with Z
            * and <thingspeak_key> is the thingspeak write API key
        * each measurement that has a value are added as fields to the query parameters
        * a 2XX status code where the body is not "0" is a success

## Auto-reboot

* network-based watchdog
    * every 10 minutes it tries to resolve a DNS address
    * if it hasn't succeeded in 3 hours then reboot

## Bootloader

* [](./features/rpi/rpi-bootloader.md)

## Backups

* [](./features/backups.md)
* there is one configured REST backend that backs up everything that needs backup

## Dotfiles

* [](./features/dotfiles.md)

## Iroh SSH

* [](./features/iroh-ssh.md)

## Firewall

* [](./features/firewall.md)
