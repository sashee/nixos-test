{ config, lib, options, pkgs, ... }:

# Boot a kernel that carries its modules' signature certificates. Imported by the hosts that
# want it; there is nothing to configure.
#
# nixpkgs signs every module with a certificate of its own (kmodigest, see its
# kernel/common-flags.nix) but boots an image without them. Booted as built, the kernel trusts
# none of its modules: each load logs "module verification failed" and sets taint E.
# `rebuildImage` writes the module tree's certificates into the slot the build reserves
# (SYSTEM_EXTRA_CERTIFICATE) and relinks the image from the kept vmlinux, without recompiling.
# Signatures are still not enforced; this only lets them verify.
#
# Bootloaders find the kernel in two places, and both name the signed image:
#   - $out/kernel: U-Boot's extlinux.conf (modules/rpi-bootloader.nix) and QEMU's direct boot;
#   - boot.json (bootspec): systemd-boot installs the kernel named there. nixpkgs writes it from
#     boot.kernelPackages.kernel, after systemBuilderCommands have run, so the writer itself is
#     extended.
#
# Tested by booting what the hosts boot: tests/system.nix asserts E is clear on every host's own
# image (the aarch64 node runs the exact Pi kernel through $out/kernel, the link U-Boot boots),
# and tests/kernel-module-signatures.nix boots the laptop through UEFI and systemd-boot.
#
# It builds from the kernel's dev output. A kernel bump produces that afresh, but anything else
# that reruns this (a new extraModulePackages entry, a change to rebuild-image.nix) rebuilds the
# whole kernel derivation once GC has taken dev.
#
# The kernel's out output is kept in the closure on purpose. The toplevel, boot.json and the
# DTBs are still built from it (nixpkgs' `ln -s`, the default bootspec writer), but once both
# links name the signed image nothing in the system refers to it. GC then deletes it, and the
# next config change of any kind has to rebuild the kernel. On the Pi that is a full compile,
# since its kernel is not in a binary cache (about 8 h; on 2026-12-28 it took one new timer).
let
  file = config.system.boot.loader.kernelFile;
  signed = "${config.system.build.signedKernelImage}/${file}";
  bootspec = "$out/${config.boot.bootspec.filename}";
in
{
  system.build.signedKernelImage = config.boot.kernelPackages.rebuildImage {
    target = file;
    inherit (config.system) modulesTree;
  };

  system.extraDependencies = [ config.boot.kernelPackages.kernel ];

  # After nixpkgs' own `ln -s` of the unsigned image.
  system.systemBuilderCommands = lib.mkAfter ''
    ln -sfn -- ${signed} $out/kernel
  '';

  boot.bootspec.writer = lib.mkForce ''
    ${options.boot.bootspec.writer.default}
    ${lib.getExe pkgs.buildPackages.jq} --sort-keys --arg kernel ${signed} \
      '."org.nixos.bootspec.v1".kernel = $kernel' ${bootspec} > ${bootspec}.tmp
    mv ${bootspec}.tmp ${bootspec}
  '';
}
