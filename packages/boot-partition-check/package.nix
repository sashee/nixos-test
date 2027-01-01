{ lib, writers, dosfstools, mtools }:
writers.writePython3Bin "boot-partition-check" {
  makeWrapperArgs = [ "--prefix" "PATH" ":" (lib.makeBinPath [ dosfstools mtools ]) ];
  flakeIgnore = [ "E501" ];
} (builtins.readFile ./boot_partition_check.py)
