# The extlinux.conf every rpi generation carries (spec/features/rpi/rpi-bootloader.md,
# "extlinux.conf"), as a shell snippet that writes "$out/extlinux.conf" for the toplevel at
# $out. Shared by modules/rpi-bootloader.nix and the U-Boot QEMU test's stand-in generations,
# so what the real binary is tested against is the format the system writes.
#
# LABEL is required: pxe_utils drops LINUX/INITRD/FDTDIR/APPEND outside a label. There is no
# DEFAULT: with none, U-Boot boots the first label not yet attempted. Paths are absolute and
# resolve from the btrfs default subvolume.
{ lib }:
{ kernelParams, fdtdir ? true }:
''
  {
    echo "LABEL $out"
    echo "  LINUX $out/kernel"
    echo "  INITRD $out/initrd"
    ${lib.optionalString fdtdir ''echo "  FDTDIR $out/dtbs"''}
    echo "  APPEND init=$out/init "${lib.escapeShellArg (lib.concatStringsSep " " kernelParams)}
  } > $out/extlinux.conf
  # What U-Boot does with APPEND (boot/pxe_utils.c, label_boot): the rest of the line,
  # verbatim, then cli_simple_process_macros() into a CONFIG_SYS_CBSIZE (1024) buffer.
  #   - 1024 bytes or more is "bootarg overflow": the label does not boot and bootcmd
  #     resets, so a disarmed generation loops forever;
  #   - ''${var} and $(var) expand from U-Boot's environment, one level of \ escapes is
  #     removed and ' quotes are dropped: the kernel would get another command line.
  # tests/rpi-uboot-raspi4b boots both sides of each.
  append=$(sed -n 's/^  APPEND //p' $out/extlinux.conf)
  append_len=$(printf %s "$append" | wc -c)
  if [ "$append_len" -gt 1023 ]; then
    echo "extlinux.conf: APPEND is $append_len bytes; U-Boot boots at most 1023" >&2
    exit 1
  fi
  case "$append" in
    *'$'* | *'\'* | *"'"*)
      echo "extlinux.conf: APPEND contains \$, \\ or ': U-Boot would rewrite it: $append" >&2
      exit 1 ;;
  esac
''
