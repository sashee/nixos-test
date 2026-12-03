{ ... }:

# spec/features/system/system.md, "IO scheduler": SATA/USB (sd*) and SD/eMMC (mmcblk*) disks
# use BFQ; everything else (NVMe, virtio, ...) keeps the kernel default.
#
# Why: the kernel's default for single-queue disks, mq-deadline, has no notion of who sent a
# request, so a bulk reader or writer gets the disk in proportion to how much it queues. On the
# Pi's SD card (measured 2026-12-03), a 32 MiB read took 23 s next to a background reader and
# 155-203 s next to a 1.5 GiB buffered write, against 0.4-0.65 s idle. Under BFQ: 2.3 s and
# 21 s, with no measurable cost in throughput. BFQ is also what enforces the nix slice's
# IOWeight (modules/nix-settings.nix); mq-deadline ignores cgroup weights entirely.
#
# Not NVMe: BFQ's per-request cost makes the scheduler the bottleneck on a device that fast,
# which is why the kernel runs those with no scheduler at all.
{
  # Loaded at boot rather than on first use by the rule below. systemd writes a cgroup's BFQ
  # weight (io.bfq.weight) when it creates the cgroup, and the file only exists once BFQ is
  # loaded -- so a BFQ that arrived after nix.slice was created would leave the slice at BFQ's
  # default weight, silently.
  boot.kernelModules = [ "bfq" ];

  # Whole disks only (DEVTYPE=="disk"): partitions share their disk's queue and have no
  # scheduler of their own. "change" too, so `udevadm trigger` re-applies it.
  services.udev.extraRules = ''
    ACTION=="add|change", SUBSYSTEM=="block", ENV{DEVTYPE}=="disk", KERNEL=="sd[a-z]*|mmcblk[0-9]*", ATTR{queue/scheduler}="bfq"
  '';
}
