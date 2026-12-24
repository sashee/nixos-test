# The rpi5's boot hardware (spec/features/rpi/rpi-bootloader.md, spec/rpi-features.md,
# spec/features/partitions/main.md): kernel, device tree, kernel command line and the btrfs
# root on the card. Composed by mkRpi5 only -- the test nodes boot QEMU's kernel and disk --
# while the boot-state logic these feed lives in modules/rpi-bootloader.nix, which the host
# config itself imports.
#
# Replaces nixos-raspberrypi's sd-image and raspberry-pi-5.base modules. Of nixos-raspberrypi
# only the vendor kernel is left: mkRpi5 puts it in `pkgs.linuxPackages_rpi5` (built from its
# kernel overlays with this flake's nixpkgs). The firmware is nixpkgs'.
{ config, lib, pkgs, ... }:
let
  cfg = config.common.rpi5Hardware;
  ids = import ../../lib/rpi-boot-ids.nix { inherit lib; } config.networking.hostName;

  # Either case: every tool prints addresses upper-case (btmgmt, hciconfig, bluetoothctl).
  macType = lib.types.strMatching "([0-9a-fA-F]{2}:){5}[0-9a-fA-F]{2}";
  macBytes = mac: lib.concatStringsSep " " (lib.splitString ":" (lib.toLower mac));
  # The Bluetooth binding's local-bd-address is least-significant byte first
  # (Documentation/devicetree/bindings/net/bluetooth/bluetooth.txt), the reverse of how an
  # address is written. Verified on the Pi: the firmware's own property holds the bytes the
  # other way round from the address the controller reports (btmgmt info).
  bdAddrBytes = mac: lib.concatStringsSep " " (lib.reverseList (lib.splitString ":" (lib.toLower mac)));

  # Precompiled with plain dtc so applying them needs only the DTBs. dtsText would be compiled
  # against the kernel's dev output, which ties even an overlay-only change to a kernel build.
  overlay = name: dts: {
    inherit name;
    dtboFile = pkgs.runCommand "${name}.dtbo" { nativeBuildInputs = [ pkgs.buildPackages.dtc ]; } ''
      dtc -@ -I dts -O dtb -o $out ${pkgs.writeText "${name}.dts" dts}
    '';
  };
  fragment = n: path: body: ''
    fragment@${toString n} {
      target-path = "${path}";
      __overlay__ { ${body} };
    };
  '';
  # Both SoC steppings: the vendor's D0 DTB (bcm2712-d-rpi-5-b.dtb, what U-Boot picks on a
  # rev-1 board) is compatible with "brcm,bcm2712-d0" only, and NixOS skips an overlay whose
  # compatible does not intersect the DTB's -- with a log line, not an error.
  overlayDts = fragments: ''
    /dts-v1/;
    /plugin/;
    / {
      compatible = "brcm,bcm2712", "brcm,bcm2712-d0";
      ${lib.concatStrings fragments}
    };
  '';

  paths = {
    coolingFan = "/cooling_fan";
    rp1Pwm = "/axi/pcie@1000120000/rp1/pwm@9c000";
    wifi = "/axi/mmc@1100000/wifi@1";
    bluetooth = "/soc@107c000000/serial@7d50c000/bluetooth";
    dma32 = "/axi/dma@10000";
    dma40 = "/axi/dma@10600";
    eepromSpi = "/soc@107c000000/spi@7d004000";
  };

  # The two DTB names FDTDIR must hold: U-Boot picks by board revision, the same names as on
  # the FAT partition.
  dtbNames = [ "broadcom/bcm2712-rpi-5-b.dtb" "broadcom/bcm2712-d-rpi-5-b.dtb" ];
in
{
  options.common.rpi5Hardware = {
    wifiMac = lib.mkOption {
      type = macType;
      example = "D8:3A:DD:00:00:01";
      description = ''
        The onboard Wi-Fi MAC address (spec/rpi-features.md, "Hardware.nix"). Set in the
        machine's own /etc/nixos/hardware.nix; there is deliberately no default, so a build
        without it fails. U-Boot does not pass the firmware's address on.
      '';
    };
    bluetoothMac = lib.mkOption {
      type = macType;
      example = "D8:3A:DD:00:00:02";
      description = "The onboard Bluetooth address, as for wifiMac.";
    };
  };

  config = {
    # ---- Kernel and firmware ----
    boot.kernelPackages = pkgs.linuxPackages_rpi5;
    boot.initrd.availableKernelModules = [
      "xhci_pci" "usbhid" "usb_storage" "vc4" "i2c_brcmstb" "pcie_brcmstb" "reset-raspberrypi" "nvme"
    ];
    # The vendor kernel lacks some modules NixOS's default initrd lists name.
    nixpkgs.overlays = [
      (final: super: {
        makeModulesClosure = x: super.makeModulesClosure (x // { allowMissing = true; });
      })
    ];
    # nixpkgs' firmware, the Wi-Fi/BT files included (raspberrypiWirelessFirmware).
    hardware.enableRedistributableFirmware = true;

    # ---- Boot loader ----
    common.rpiBootloader.enable = true;
    common.rpiBootloader.metrics.socketPath = config.services.mp-collector.socketPath;
    boot.loader.grub.enable = false;
    # The FAT partition is never mounted or written from the system. gpt-auto would mount its
    # ESP type at /efi on this non-EFI boot.
    systemd.generators.systemd-gpt-auto-generator = "/dev/null";

    # ---- Kernel command line (spec/rpi-features.md) ----
    boot.kernelParams = [
      "reboot=w"
      "coherent_pool=1M"
      "pci=pcie_bus_safe"
      "numa_policy=interleave"
      "numa=fake=8"
      "console=ttyAMA10,115200"
      # The kernel has SERIAL_8250_RUNTIME_UARTS=0: without this the Bluetooth UART
      # (bcm7271-uart) gets no 8250 port and hci0 never appears. The firmware used to add it;
      # U-Boot does not.
      "8250.nr_uarts=1"
      # spec/features/rpi/rpi-bootloader.md, "Watchdog"
      "bcm2835_wdt.nowayout=1"
    ];

    # ---- Device tree ----
    hardware.deviceTree = {
      enable = true;
      filter = "bcm2712*-rpi-5-b.dtb";
      overlays = [
        (overlay "cooling-fan" (overlayDts [
          (fragment 0 paths.coolingFan ''status = "okay";'')
          (fragment 1 paths.rp1Pwm ''status = "okay";'')
        ]))
        (overlay "radio-addresses" (overlayDts [
          (fragment 0 paths.wifi "local-mac-address = [${macBytes cfg.wifiMac}];")
          (fragment 1 paths.bluetooth "local-bd-address = [${bdAddrBytes cfg.bluetoothMac}];")
        ]))
        (overlay "no-soc-dma" (overlayDts [
          (fragment 0 paths.dma32 ''status = "disabled";'')
          (fragment 1 paths.dma40 ''status = "disabled";'')
          (fragment 2 paths.eepromSpi ''status = "disabled";'')
        ]))
      ];
    };

    # What the overlays must have produced, checked on the DTBs FDTDIR serves. The
    # required-device-tree list only proves nodes are present and enabled; NixOS skips an
    # overlay whose `compatible` does not match with nothing but a log line, so the disabled
    # nodes and the addresses need their own check.
    system.checks = [ config.system.build.rpi5DtOverlayCheck ];
    system.build.rpi5DtOverlayCheck =
      (pkgs.runCommand "rpi5-dt-overlay-check" { nativeBuildInputs = [ pkgs.buildPackages.dtc ]; } ''
        fail=0
        expect() {
          local dtb="$1" node="$2" prop="$3" want="$4" got
          got="$(fdtget -t s "$dtb" "$node" "$prop" 2>/dev/null || echo MISSING)"
          if [ "$got" != "$want" ]; then
            echo "$dtb: $node $prop = '$got', want '$want'" >&2
            fail=1
          fi
        }
        # fdtget prints bytes unpadded (`2 0 ...`); the expected strings are two digits each.
        bytes() {
          local out b
          out="$(fdtget -t bx "$@" 2>/dev/null)" || { echo MISSING; return; }
          for b in $out; do printf '%02x\n' "0x$b"; done | paste -sd' '
        }
        for rel in ${lib.escapeShellArgs dtbNames}; do
          dtb=${config.hardware.deviceTree.package}/$rel
          [ -f "$dtb" ] || { echo "FDTDIR lacks $rel" >&2; fail=1; continue; }
          expect "$dtb" ${paths.coolingFan} status okay
          expect "$dtb" ${paths.rp1Pwm} status okay
          expect "$dtb" ${paths.dma32} status disabled
          expect "$dtb" ${paths.dma40} status disabled
          expect "$dtb" ${paths.eepromSpi} status disabled
          got="$(bytes "$dtb" ${paths.wifi} local-mac-address)"
          [ "$got" = "${macBytes cfg.wifiMac}" ] || { echo "$dtb: wifi MAC '$got'" >&2; fail=1; }
          got="$(bytes "$dtb" ${paths.bluetooth} local-bd-address)"
          [ "$got" = "${bdAddrBytes cfg.bluetoothMac}" ] || { echo "$dtb: BT address '$got'" >&2; fail=1; }
        done
        [ "$fail" -eq 0 ]
        touch $out
      '');

    # ---- Root filesystem (spec/features/partitions/main.md) ----
    # The default subvolume is @, so no subvol= option; @/nix, @/swap, @/home are nested in it
    # and appear without mounts of their own (U-Boot needs the nesting: it resolves absolute
    # paths from the default subvolume and cannot see Linux mounts).
    fileSystems."/" = {
      device = "/dev/disk/by-path/platform-1000fff000.mmc-part2";
      fsType = "btrfs";
      options = [ "noatime" "compress=zstd" "discard=async" "rescue=usebackuproot" ];
    };

    # "sysfs settings after every boot"
    systemd.services.btrfs-reclaim-settings = {
      description = "btrfs data block-group reclaim on the root filesystem";
      wantedBy = [ "multi-user.target" ];
      after = [ "local-fs.target" ];
      serviceConfig.Type = "oneshot";
      script = ''
        dir=/sys/fs/btrfs/${ids.rootUuid}/allocation/data
        echo 1 > "$dir/dynamic_reclaim"
        echo 1 > "$dir/periodic_reclaim"
      '';
    };
  };
}
