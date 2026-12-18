# The spec's exact u-boot.bin, booted in QEMU's raspi4b against a card image from the real
# image builder (lib/rpi-image.nix). What it proves about the boot chain the Pi will run:
#
#   - U-Boot reads its environment from the card and the copy fw_setenv wrote from Linux is
#     the one it uses (and the reverse: what U-Boot saves, fw_printenv reads);
#   - ENV_WRITEABLE_LIST: a variable outside bootcount/upgrade_available in the stored env
#     is ignored;
#   - sysboot loads /boot/normal/extlinux.conf (the format modules/rpi-bootloader.nix writes,
#     with no DEFAULT) through the nested btrfs layout, the absolute symlinks and zstd;
#   - boot counting: three failed boots of a trial, then altbootcmd and /boot/fallback;
#   - the watchdog: U-Boot starts it (15 s) and leaves it running into the kernel, so a hung
#     kernel is reset by it; U-Boot keeps feeding it while it reads a 24 MiB kernel.
#
# What it cannot: the bcm2712 SoC, the Pi 5's SD controller, UART10, the EEPROM firmware stage
# and config.txt, and the Pi 5 kernel itself (QEMU's Cortex-A72 has no 16K pages). The
# "kernels" here are a few hand-assembled arm64 instructions behind a valid Image header: one
# halts the board through the PM block (QEMU exits 0: the success signal), one hangs.
{ pkgs            # the build machine's nixpkgs: image tools, QEMU host, fw_* tools
, qemuPkgs        # a nixpkgs whose QEMU takes the bcm2835 watchdog backport (11.1)
, fat             # packages/rpi-boot-fat
, hostname ? "nixos-rpi5"
}:
let
  inherit (pkgs) lib;

  # QEMU's bcm2835 PM block resets the instant the full-reset bit is written, so U-Boot's
  # watchdog start was a reset. The upstream fix (QEMU 11.2, not yet in nixpkgs) gives it a
  # real WDOG countdown.
  qemu = (qemuPkgs.qemu.override {
    hostCpuTargets = [ "aarch64-softmmu" ];
    minimal = true;
  }).overrideAttrs (o: {
    patches = (o.patches or [ ]) ++ [
      ./qemu-bcm2835-powermgt-watchdog-timer.patch
      ./qemu-bcm2835-powermgt-free-timer.patch
    ];
  });

  pi4Dtb = "${pkgs.raspberrypifw}/share/raspberrypi/boot/bcm2711-rpi-4-b.dtb";

  # arm64 Image: a 64-byte header (branch to +64, image_size, flags = 4K pages + place
  # anywhere, the ARM\x64 magic) then code, padded with incompressible bytes to `sizeMiB`, so
  # reading it from the card takes U-Boot longer than its watchdog timeout.
  fakeImage = name: words: sizeMiB: pkgs.runCommand "fake-${name}-Image" {
    nativeBuildInputs = [ pkgs.python3 ];
  } ''
    python3 - <<'EOF' > $out
    import hashlib, struct, sys
    size = ${toString sizeMiB} * 1024 * 1024
    header = struct.pack("<IIQQQQQQII", 0x14000010, 0, 0, size, 0xA, 0, 0, 0, 0x644D5241, 0)
    code = b"".join(struct.pack("<I", w) for w in [${lib.concatMapStringsSep ", " toString words}])
    out = bytearray(header + code)
    block, n = b"", 0
    while len(out) < size:
        out += hashlib.sha256(b"${name}" + n.to_bytes(8, "little")).digest()
        n += 1
    sys.stdout.buffer.write(bytes(out[:size]))
    EOF
  '';
  # Halt via the PM block, the way the Pi's poweroff handler does: RSTS partition 63, a short
  # WDOG, full reset. QEMU's PM model turns that into a shutdown.
  poweroffWords = [
    3535782400 # movz x0, #0xfe10, lsl #16    -> 0xfe100000, the PM block
    1384164001 # movz w1, #0x0555
    1923825665 # movk w1, #0x5a00, lsl #16
    3103793153 # str  w1, [x0, #0x20]         RSTS
    1384120641 # movz w1, #0x000a
    1923825665 # movk w1, #0x5a00, lsl #16
    3103794177 # str  w1, [x0, #0x24]         WDOG
    1384121345 # movz w1, #0x0020
    1923825665 # movk w1, #0x5a00, lsl #16
    3103792129 # str  w1, [x0, #0x1c]         RSTC
    3573751903 # 1: wfe
    402653183  #    b 1b
  ];
  poweroffImage = fakeImage "poweroff" poweroffWords 24;
  # For the scenarios about extlinux.conf itself: no watchdog race to stage, so a short read.
  poweroffSmall = fakeImage "poweroff-small" poweroffWords 1;
  hangImage = fakeImage "hang" [ 3573751903 402653183 ] 24;

  extlinux = import ../../lib/rpi-extlinux.nix { inherit lib; };

  # A stand-in generation with the toplevel shape U-Boot reads: kernel, initrd, dtbs/, and
  # the extlinux.conf the real module writes. `appendSuffix` is added to APPEND after the
  # generator's checks: what it refuses to write, to see what U-Boot would make of it.
  generation = { name, image, kernelParams ? [ "console=ttyAMA0" "fake=${name}" ], appendSuffix ? "" }:
    pkgs.runCommand "fake-generation-${name}" { } ''
      mkdir -p $out/dtbs/broadcom
      cp ${image} $out/kernel
      head -c 4096 /dev/zero > $out/initrd
      cp ${pi4Dtb} $out/dtbs/broadcom/
      echo "#!/bin/sh" > $out/init
      ${extlinux { inherit kernelParams; }}
      ${lib.optionalString (appendSuffix != "") ''
        SUFFIX=${lib.escapeShellArg appendSuffix} \
          awk '/^  APPEND /{ $0 = $0 ENVIRON["SUFFIX"] } 1' $out/extlinux.conf > extlinux.conf
        mv extlinux.conf $out/extlinux.conf
      ''}
    '';
  good = generation { name = "good"; image = poweroffImage; };
  hang = generation { name = "hang"; image = hangImage; };

  # kernelParams that make APPEND exactly `len` bytes for a generation named `name`: the
  # store path's length is fixed by the name ("/nix/store/" + 32-char hash + "-" + name).
  appendOf = name: len:
    let
      outLen = 44 + lib.stringLength "fake-generation-${name}";
      fixed = lib.stringLength "init=" + outLen + lib.stringLength "/init console=ttyAMA0 fake=${name} pad=";
    in [ "console=ttyAMA0" "fake=${name}" "pad=${lib.concatStrings (lib.genList (_: "p") (len - fixed))}" ];
  # U-Boot's limit: 1023 bytes boot (and the generator accepts them), 1024 do not.
  appendMax = generation { name = "max"; image = poweroffSmall; kernelParams = appendOf "max" 1023; };
  appendOver = generation { name = "ovr"; image = poweroffSmall; kernelParams = appendOf "ovr" 1023; appendSuffix = "x"; };
  # U-Boot's macro pass: ${var} expands from its environment, \ escapes and ' quotes go.
  appendMacros = generation { name = "mac"; image = poweroffSmall; appendSuffix = " m1=\${bootlimit} m2=a\\b m3='q'"; };
  # ...so the generator refuses both.
  rejected = name: kernelParams: pkgs.testers.testBuildFailure (pkgs.runCommand "fake-generation-${name}" { } ''
    mkdir $out
    ${extlinux { inherit kernelParams; }}
  '');
  rejectedLong = rejected "rjl" (appendOf "rjl" 1024);
  rejectedMacro = rejected "rjm" [ "x=\${y}" ];

  # QEMU's SD card must be a power of two: 96 + 415 + 1 = 512 MiB.
  image = normal: fallback: import ../../lib/rpi-image.nix {
    inherit pkgs fat hostname normal fallback;
    toplevel = normal;
    mainSizeMiB = 415;
    minFreeMiB = 64;
  };
  imageGoodNormal = image good hang;
  imageHangNormal = image hang good;
  imageAppendOver = image appendOver appendMax;
  imageAppendMacros = image appendMacros appendMacros;
in
pkgs.runCommand "rpi-uboot-raspi4b" {
  nativeBuildInputs = [ qemu pkgs.zstd pkgs.ubootTools pkgs.coreutils pkgs.gnugrep ];
  passthru = { inherit qemu good hang appendMax appendOver appendMacros imageGoodNormal imageHangNormal; };
} ''
  set -euo pipefail

  card() {  # card <image.zst>: a fresh writable copy, and an fw_env.config for it
    zstdcat "$1" > sd.img
    printf 'sd.img 0x800000 0x4000\nsd.img 0x1800000 0x4000\n' > fw_env.config
  }
  # -l: the tools lock /run/fw_printenv.lock by default, and /run is not writable here.
  envget() { fw_printenv -l "$PWD" -c fw_env.config -n "$1"; }
  envset() { fw_setenv -l "$PWD" -c fw_env.config "$@"; }
  envis() {  # envis <name> <want> <scenario>: fails loudly if the read itself fails
    local got
    got="$(envget "$1")" || fail "$3" "cannot read $1 from the card"
    [ "$got" = "$2" ] || fail "$3" "$1 is '$got', want '$2'"
  }

  boot() {  # boot <name> <timeout>: run until the board halts (exit 0) or the timeout
    local start=$SECONDS rc=0
    timeout "$2" qemu-system-aarch64 -M raspi4b -kernel ${fat.uboot}/u-boot.bin -dtb ${pi4Dtb} \
      -drive if=none,id=card,file=sd.img,format=raw \
      -device sd-card,drive=card,bus=/generic-sdhci/sd-bus \
      -display none -monitor none -serial file:"$1.log" -serial null || rc=$?
    elapsed=$((SECONDS - start))
    echo "== $1: qemu exit $rc after ''${elapsed}s, $(grep -c '^U-Boot 20' "$1.log") U-Boot start(s)"
    grep -E 'Retrieving file|Bootlimit|WDT|Starting kernel|bootarg|Error|Failed|HIJACK' "$1.log" | cut -c1-160 | sed 's/^/   /' || true
    return $rc
  }
  fail() { echo "FAIL: $*" >&2; cat "$1.log" >&2 2>/dev/null || true; exit 1; }

  # 1. Disarmed card: boots /boot/normal once; bootcount is not saved while
  #    upgrade_available=0. No DEFAULT in extlinux.conf.
  card ${imageGoodNormal}
  boot disarmed 300 || fail disarmed "did not halt"
  grep -q "Retrieving file: /boot/normal/extlinux.conf" disarmed.log || fail disarmed "did not read /boot/normal"
  grep -q "Retrieving file: ${good}/kernel" disarmed.log || fail disarmed "did not load normal's kernel"
  envis bootcount 0 disarmed
  grep -q "WDT:   Started" disarmed.log || fail disarmed "U-Boot did not start the watchdog"

  # 2. ENV_WRITEABLE_LIST: a stored bootcmd must not replace the built-in one.
  card ${imageGoodNormal}
  envset bootcmd 'echo HIJACKED; poweroff'
  boot writeable 300 || fail writeable "did not halt"
  ! grep -q HIJACKED writeable.log || fail writeable "stored bootcmd was used"
  grep -q "Retrieving file: ${good}/kernel" writeable.log || fail writeable "normal not booted"

  # 3. A trial that boots: armed from "Linux" (fw_setenv, as the install step does); U-Boot
  #    counts it and saves the count where fw_printenv reads it.
  card ${imageGoodNormal}
  envset upgrade_available 1
  envset bootcount 0
  boot trial-ok 300 || fail trial-ok "did not halt"
  envis bootcount 1 trial-ok
  envis upgrade_available 1 trial-ok

  # 4. A trial whose kernel hangs: the watchdog resets it, three tries, then altbootcmd boots
  #    /boot/fallback. The elapsed-time floor shows the resets come from a running 15 s
  #    watchdog, not from an instant reset.
  card ${imageHangNormal}
  envset upgrade_available 1
  envset bootcount 0
  boot trial-hang 900 || fail trial-hang "did not halt"
  [ "$(grep -c "Retrieving file: ${hang}/kernel" trial-hang.log)" = 3 ] || fail trial-hang "hang kernel not tried exactly 3 times"
  grep -q "Bootlimit (3) exceeded" trial-hang.log || fail trial-hang "no bootlimit message"
  grep -q "Retrieving file: /boot/fallback/extlinux.conf" trial-hang.log || fail trial-hang "fallback not read"
  grep -q "Retrieving file: ${good}/kernel" trial-hang.log || fail trial-hang "fallback kernel not loaded"
  envis bootcount 4 trial-hang
  [ "$elapsed" -ge 45 ] || fail trial-hang "three watchdog resets in ''${elapsed}s: the watchdog cannot be running at 15 s"

  # 5. APPEND at U-Boot's limit, on an armed card: normal's 1024 bytes overflow (no boot;
  #    bootcmd resets), three times, then the fallback's 1023 bytes boot -- byte for byte.
  card ${imageAppendOver}
  envset upgrade_available 1
  envset bootcount 0
  boot append-limit 600 || fail append-limit "did not halt"
  [ "$(grep -c 'bootarg overflow 1024+0+0+1 > 1024' append-limit.log)" = 3 ] || fail append-limit "1024-byte APPEND did not overflow exactly 3 times"
  grep -q "Bootlimit (3) exceeded" append-limit.log || fail append-limit "no bootlimit message"
  want=$(sed -n 's/^  APPEND //p' ${appendMax}/extlinux.conf)
  [ "$(printf %s "$want" | wc -c)" = 1023 ] || fail append-limit "the 1023-byte generation's APPEND is $(printf %s "$want" | wc -c) bytes"
  tr -d '\r' < append-limit.log | grep -qxF "append: $want" || fail append-limit "the kernel's bootargs are not the 1023-byte APPEND"

  # 6. U-Boot rewrites APPEND before the kernel gets it.
  card ${imageAppendMacros}
  boot append-macros 300 || fail append-macros "did not halt"
  tr -d '\r' < append-macros.log | grep -qxF "append: init=${appendMacros}/init console=ttyAMA0 fake=mac m1=3 m2=ab m3=q" \
    || fail append-macros "U-Boot's macro pass did not give the expected bootargs"

  # 7. The generator refuses what 5 and 6 show U-Boot cannot pass through.
  grep -q "APPEND is 1024 bytes" ${rejectedLong}/testBuildFailure.log || { cat ${rejectedLong}/testBuildFailure.log; echo "FAIL: 1024-byte APPEND not refused" >&2; exit 1; }
  grep -q "U-Boot would rewrite it" ${rejectedMacro}/testBuildFailure.log || { cat ${rejectedMacro}/testBuildFailure.log; echo "FAIL: APPEND with \$ not refused" >&2; exit 1; }

  mkdir $out
  cp *.log $out/
''
