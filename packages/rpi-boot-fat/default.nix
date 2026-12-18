# The files of the rpi5 FAT partition (spec/features/rpi/rpi-bootloader.md, "FAT partition")
# and the U-Boot environment seed written before the first partition ("Pre-first partition").
#
# Everything here is pinned to the spec's nixpkgs revision (the `nixpkgs-rpi-boot` flake
# input), never to the host's nixpkgs: these files are written to the card once, by hand, and
# must not change when the system's nixpkgs moves. The spec pins each file by hash, and
# `checks` compares every file against the hash the spec lists, read from the spec itself, so
# the spec stays the single source of truth for the expected bytes.
#
#   buildPkgs   -- the pinned nixpkgs for the machine doing the work (x86 or aarch64); runs
#                  rpi-eeprom-config, fdtput, mkenvimage. Their output does not depend on the
#                  build machine.
#   aarch64Pkgs -- the pinned nixpkgs for aarch64-linux. U-Boot is built natively there (the
#                  spec: "has to use aarch64 emulation": a cross build embeds a different
#                  compiler string), and the mainline DTBs come from its linux_7_3, which is
#                  in cache.nixos.org.
{ buildPkgs, aarch64Pkgs, specFile }:
let
  inherit (buildPkgs) lib;

  # ---- U-Boot -----------------------------------------------------------------------------
  # The spec's CONFIG_ lines, verbatim and in spec order: every line that lives under the
  # "#### u-boot.bin" heading and is exactly a `* CONFIG_...` bullet.
  ubootConfigLines =
    let
      lines = lib.splitString "\n" (builtins.readFile specFile);
      section = builtins.foldl'
        (acc: l:
          if lib.hasPrefix "#### u-boot.bin" l then acc // { inside = true; }
          else if acc.inside && lib.hasPrefix "#" l then acc // { inside = false; }
          else if acc.inside then
            let m = builtins.match "[[:space:]]*\\* (CONFIG_[A-Z0-9_]+=.*)" l;
            in if m == null then acc else acc // { out = acc.out ++ m; }
          else acc)
        { inside = false; out = [ ]; }
        lines;
    in
    section.out;

  uboot = aarch64Pkgs.buildUBoot {
    defconfig = "rpi_arm64_defconfig";
    extraConfig = lib.concatStringsSep "\n" ubootConfigLines + "\n";
    extraMeta.platforms = [ "aarch64-linux" ];
    filesToInstall = [ "u-boot.bin" ".config" ];
  };

  # "needs a check that verifies that every option set in the config makes it into the
  # resolved config". buildUBoot appends extraConfig with no olddefconfig and U-Boot's
  # Kconfig warns about nothing: a misspelt name, a wrong type or an unmet dependency just
  # drops the line. `=n` must read `# ... is not set` or be absent (a symbol hidden by an
  # unmet dependency is not written at all).
  ubootConfigCheck = buildPkgs.runCommand "rpi-uboot-config-check" { } ''
    cfg=${uboot}/.config
    fail=0
    while IFS= read -r line; do
      [ -n "$line" ] || continue
      name=''${line%%=*}
      value=''${line#*=}
      if [ "$value" = n ]; then
        if grep -q "^$name=" "$cfg"; then
          echo "u-boot: $name should be off but is: $(grep "^$name=" "$cfg")" >&2
          fail=1
        fi
      elif ! grep -qxF -- "$line" "$cfg"; then
        echo "u-boot: '$line' is not in the resolved config (got: $(grep "^$name=" "$cfg" || echo absent))" >&2
        fail=1
      fi
    done < ${buildPkgs.writeText "uboot-extra.config" (lib.concatStringsSep "\n" ubootConfigLines + "\n")}
    [ "$fail" -eq 0 ]
    echo ${toString (builtins.length ubootConfigLines)} > $out
  '';

  # ---- config.txt -------------------------------------------------------------------------
  configTxt = buildPkgs.writeText "config.txt" ''
    [all]
    arm_64bit=1
    kernel=u-boot.bin
    kernel_watchdog_timeout=15
    bootloader_update=1
    upstream_kernel=1
  '';

  # ---- pieeprom ---------------------------------------------------------------------------
  eepromTimestamp = 1796169600;
  eepromBase = buildPkgs.fetchurl {
    url = "https://raw.githubusercontent.com/raspberrypi/rpi-eeprom/v2026.12.02-2712/firmware-2712/default/pieeprom-2026-12-02.bin";
    hash = "sha256-/mMowTbseSEMjwJbKImzuSTgoEsa9vQn188HgpXKGtw=";
  };
  # Must start with [all] and keep the spec's key order and the trailing newline: the hash
  # covers this text, embedded in the image.
  bootConf = buildPkgs.writeText "boot.conf" ''
    [all]
    BOOT_UART=1
    BOOT_ORDER=0xf1
    POWER_OFF_ON_HALT=0
    WAIT_FOR_POWER_BUTTON=0
    BOOT_WATCHDOG_TIMEOUT=60
    FREEZE_VERSION=0
    ENABLE_SELF_UPDATE=1
    NET_INSTALL_ENABLED=0
  '';
  eeprom = buildPkgs.runCommand "rpi-pieeprom" {
    nativeBuildInputs = [ buildPkgs.raspberrypi-eeprom ];
  } ''
    mkdir $out
    rpi-eeprom-config --config ${bootConf} --timestamp ${toString eepromTimestamp} \
      --out $out/pieeprom.upd ${eepromBase}
    SOURCE_DATE_EPOCH=${toString eepromTimestamp} rpi-eeprom-digest -c 2712 \
      -i $out/pieeprom.upd -o $out/pieeprom.sig
  '';

  # ---- dtb --------------------------------------------------------------------------------
  # Mainline 7.3's DTBs with the two early-watchdog changes, applied with fdtput in the
  # spec's order (the order changes the bytes).
  dtbs = buildPkgs.runCommand "rpi-fat-dtbs" {
    nativeBuildInputs = [ buildPkgs.dtc ];
  } ''
    mkdir $out
    for f in bcm2712-rpi-5-b.dtb bcm2712-d-rpi-5-b.dtb; do
      cp ${aarch64Pkgs.linux_7_3}/dtbs/broadcom/$f $out/$f
      chmod u+w $out/$f
      fdtput -t s $out/$f /aliases watchdog /soc@107c000000/watchdog@7d200000
      fdtput $out/$f /soc@107c000000/watchdog@7d200000 early-watchdog
    done
  '';

  # ---- U-Boot environment seed ------------------------------------------------------------
  # One redundant-format env image; the card carries two identical copies of it, at 8 MiB
  # and 24 MiB.
  envImage = buildPkgs.runCommand "rpi-uboot-env.bin" {
    nativeBuildInputs = [ buildPkgs.ubootTools ];
  } ''
    printf 'bootcount=0\nupgrade_available=0\n' > seed.txt
    mkenvimage -r -s 0x4000 -o $out seed.txt
  '';
  # The 1 MiB .. 32 MiB region exactly as the image builder lays it down: zeros with the env
  # copies at 8 MiB and 24 MiB. The spec pins this region's initial hash.
  preFirstPartition = buildPkgs.runCommand "rpi-pre-first-partition.bin" { } ''
    truncate -s $((31 * 1024 * 1024)) $out
    dd if=${envImage} of=$out bs=1M seek=7 conv=notrunc status=none
    dd if=${envImage} of=$out bs=1M seek=23 conv=notrunc status=none
  '';

  # The FAT partition's content: flat, nothing else (spec: "there are no other files").
  fatFiles = buildPkgs.runCommand "rpi-fat-files" { } ''
    mkdir $out
    cp ${configTxt} $out/config.txt
    cp ${uboot}/u-boot.bin $out/u-boot.bin
    cp ${dtbs}/*.dtb $out/
    cp ${eeprom}/pieeprom.upd ${eeprom}/pieeprom.sig $out/
  '';

  # ---- hash checks against the spec ------------------------------------------------------
  # `* name (`sha256-...`)` bullets anywhere in the spec, plus the pre-first-partition hash.
  specHashes =
    let
      lines = lib.splitString "\n" (builtins.readFile specFile);
      fileHash = l: builtins.match "[[:space:]]*\\* ([A-Za-z0-9._,-]+) \\(`(sha256-[A-Za-z0-9+/=]+)`\\).*" l;
      regionHash = l: builtins.match "\\* the hash from 1MiB to 32MiB: `(sha256-[A-Za-z0-9+/=]+)`.*" l;
    in
    builtins.listToAttrs (lib.concatMap
      (l:
        let f = fileHash l; r = regionHash l; in
        if f != null then [ (lib.nameValuePair (builtins.elemAt f 0) (builtins.elemAt f 1)) ]
        else if r != null then [ (lib.nameValuePair "pre-first-partition" (builtins.head r)) ]
        else [ ])
      lines);
  actualFiles = {
    "config.txt" = configTxt;
    "u-boot.bin" = "${uboot}/u-boot.bin";
    "bcm2712-rpi-5-b.dtb" = "${dtbs}/bcm2712-rpi-5-b.dtb";
    "bcm2712-d-rpi-5-b.dtb" = "${dtbs}/bcm2712-d-rpi-5-b.dtb";
    "pieeprom.upd" = "${eeprom}/pieeprom.upd";
    "pieeprom.sig" = "${eeprom}/pieeprom.sig";
    "pre-first-partition" = preFirstPartition;
  };
  hashCheck = names: buildPkgs.runCommand "rpi-fat-hash-check" {
    nativeBuildInputs = [ buildPkgs.openssl ];
  } ''
    fail=0
    ${lib.concatMapStrings (n: ''
      want=${lib.escapeShellArg (specHashes.${n} or "MISSING-IN-SPEC")}
      got="sha256-$(openssl dgst -sha256 -binary ${actualFiles.${n}} | openssl base64 -A)"
      if [ "$want" = "$got" ]; then
        echo "${n}: $got"
      else
        echo "${n}: spec says $want, built $got" >&2
        fail=1
      fi
    '') names}
    [ "$fail" -eq 0 ]
    touch $out
  '';
in
{
  inherit uboot configTxt eeprom dtbs envImage preFirstPartition fatFiles specHashes;
  checks = {
    # Everything that runs on any build machine.
    rpi-fat-hashes = hashCheck [
      "config.txt"
      "bcm2712-rpi-5-b.dtb"
      "bcm2712-d-rpi-5-b.dtb"
      "pieeprom.upd"
      "pieeprom.sig"
      "pre-first-partition"
    ];
    # Needs the native aarch64 U-Boot build.
    rpi-uboot-hash = hashCheck [ "u-boot.bin" ];
    rpi-uboot-config = ubootConfigCheck;
  };
}
