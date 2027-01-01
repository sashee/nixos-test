"""boot-partition-check: are the partition table and the boot partition intact?

spec/features/system/checking-boot-partition.md. Usage:
    boot-partition-check CONFIG.json

CONFIG.json: {"disk": PATH, "partition": PATH, "completeFileList": BOOL,
              "files": {NAME: "sha256-<base64>", ...}}

Every check runs, whatever the ones before it found. Prints one line per problem and exits 1,
or says that the boot partition is valid and exits 0. Nothing is written.
"""
import base64
import fcntl
import hashlib
import json
import os
import stat
import struct
import subprocess
import sys
import zlib

SECTOR = 512
GPT_HEADER_BYTES = 92
GPT_ENTRIES_BYTES = 16384
BLKFLSBUF = 0x1261  # linux/fs.h: _IO(0x12, 97)


def run_tool(*args, **options):
    """No stdin: mtools changes the settings of a terminal it finds there, and the kernel stops it
    for that, for good, when it is not in the terminal's foreground (`timeout 60 boot-...`)."""
    return subprocess.run(args, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, **options,
                          # mtools otherwise refuses a FAT that is not a whole number of tracks.
                          env={**os.environ, "MTOOLS_SKIP_CHECK": "1"})


def drop_cache(path):
    """Everything read from `path` after this came from the disk after this.

    The kernel drops a block device's cached pages when its last user closes it, and the disk
    the root filesystem is on always has one. The disk and its partition have a cache each. An
    image file has neither, so there is nothing to drop.
    """
    fd = os.open(path, os.O_RDONLY)
    try:
        if stat.S_ISBLK(os.fstat(fd).st_mode):
            fcntl.ioctl(fd, BLKFLSBUF)
    finally:
        os.close(fd)


def read_at(path, offset, length):
    with open(path, "rb") as f:
        f.seek(offset)
        data = f.read(length)
    if len(data) != length:
        raise OSError(f"{path} ends before byte {offset + length}")
    return data


def size_of(path):
    with open(path, "rb") as f:
        return f.seek(0, os.SEEK_END)


def check_mbr(mbr):
    expected = [
        (0x1C2, b"\xee", "the first partition is not of the protective type"),
        (0x1C6, b"\x01\x00\x00\x00", "the first partition does not start at sector 1"),
        (0x1CE, bytes(0x1FE - 0x1CE), "there is more than one partition"),
        (0x1FE, b"\x55\xaa", "the signature is missing"),
    ]
    return [what for offset, want, what in expected if mbr[offset:offset + len(want)] != want]


def check_gpt(disk):
    last = size_of(disk) // SECTOR - 1
    copies = {
        "primary": (SECTOR, 2 * SECTOR),
        "backup": (last * SECTOR, last * SECTOR - GPT_ENTRIES_BYTES),
    }
    problems = []
    headers = {}
    for name, (header_at, entries_at) in copies.items():
        header = headers[name] = read_at(disk, header_at, GPT_HEADER_BYTES)
        if zlib.crc32(header[:0x10] + bytes(4) + header[0x14:]) != u32(header, 0x10):
            problems.append(f"the {name} header does not match its checksum")
        if zlib.crc32(read_at(disk, entries_at, GPT_ENTRIES_BYTES)) != u32(header, 0x58):
            problems.append(f"the {name} entries do not match their checksum")
    backup_at = struct.unpack_from("<Q", headers["primary"], 0x20)[0]
    if backup_at != last:
        problems.append(f"the backup header is at sector {backup_at}, not at the disk's last, {last}")
    if u32(headers["primary"], 0x58) != u32(headers["backup"], 0x58):
        problems.append("the primary and the backup entries have different checksums")
    return problems


def u32(data, offset):
    return struct.unpack_from("<I", data, offset)[0]


def check_fsck(partition):
    fsck = run_tool("fsck.fat", "-n", partition, stderr=subprocess.STDOUT)
    if fsck.returncode == 0:
        return []
    return [f"fsck.fat exited with {fsck.returncode}: {one_line(fsck.stdout)}"]


def check_boot_sector(partition):
    boot_sector = read_at(partition, 0, SECTOR)
    sector_bytes, backup_sector = (struct.unpack_from("<H", boot_sector, at)[0] for at in (0x0B, 0x32))
    backup_at = sector_bytes * backup_sector
    # Comparing the boot sector with itself would always pass.
    if backup_at == 0:
        return ["the boot sector names no backup"]
    if read_at(partition, backup_at, SECTOR) != boot_sector:
        return [f"the boot sector differs from its backup at byte {backup_at}"]
    return []


def check_file_list(partition, files):
    listing = run_tool("mdir", "-i", partition, "-/", "-a", "-b", "::", stderr=subprocess.PIPE)
    if listing.returncode != 0:
        return [f"mdir exited with {listing.returncode}: {one_line(listing.stderr)}"]
    found = [line.removeprefix("::/") for line in listing.stdout.decode(errors="replace").splitlines()]
    return [f"{name} should not be there" for name in found if name not in files]


def check_file(partition, name, want):
    copy = run_tool("mcopy", "-n", "-i", partition, f"::/{name}", "-", stderr=subprocess.PIPE)
    if copy.returncode != 0:
        return [f"{name} can not be read: {one_line(copy.stderr)}"]
    got = "sha256-" + base64.b64encode(hashlib.sha256(copy.stdout).digest()).decode()
    return [] if got == want else [f"{name} is {got}, not {want}"]


def one_line(output):
    return "; ".join(line.strip() for line in output.decode(errors="replace").splitlines() if line.strip())


def problems_of(subject, check, *args):
    """The check's findings. Not being able to run it is one too."""
    try:
        found = check(*args)
    except (OSError, ValueError) as error:  # ValueError: an offset before the start of a tiny disk
        found = [str(error)]
    return [f"{subject}: {problem}" for problem in found]


def check_all(config):
    disk, partition, files = config["disk"], config["partition"], config["files"]

    def drop_caches():
        drop_cache(disk)
        drop_cache(partition)
        return []

    return [
        *problems_of("device", drop_caches),
        *problems_of("MBR", lambda: check_mbr(read_at(disk, 0, SECTOR))),
        *problems_of("GPT", check_gpt, disk),
        *problems_of("FAT", check_fsck, partition),
        *problems_of("FAT", check_boot_sector, partition),
        *(problems_of("files", check_file_list, partition, files) if config["completeFileList"] else []),
        *(problem for name, want in sorted(files.items())
          for problem in problems_of("files", check_file, partition, name, want)),
    ]


def main():
    if len(sys.argv) != 2:
        print("usage: boot-partition-check CONFIG.json", file=sys.stderr)
        return 2
    with open(sys.argv[1]) as f:
        config = json.load(f)
    problems = check_all(config)
    for problem in problems:
        print(problem)
    if problems:
        return 1
    print(f"the boot partition is valid: {config['partition']}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
