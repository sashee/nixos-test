{ python3Packages, writers }:
writers.writePython3Bin "boot-trial-metrics" {
  libraries = [ python3Packages.opentelemetry-proto ];
  flakeIgnore = [ "E501" ];
} (builtins.readFile ./boot_trial_metrics.py)
