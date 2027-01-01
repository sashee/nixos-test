"""Damages a card image in one way at a time and runs boot-partition-check on it.

argv: <card image> <config.json without the devices>; see boot-partition-damage.nix.
"""
import json
import os
import re
import struct
import subprocess
import sys
import zlib

card_image, config_json = sys.argv[1:3]
config = json.load(open(config_json))
FILES = sorted(config["files"])
MiB = 1024 * 1024
DISK_BYTES = os.path.getsize(card_image)
LAST = DISK_BYTES // 512 - 1  # the backup header's sector
failures = []


class Card:
    """A fresh copy of the card, its FAT partition cut out into a file of its own."""

    def __init__(self):
        subprocess.run(["cp", "--sparse=always", "--no-preserve=mode", card_image, "disk.img"], check=True)
        with open("disk.img", "rb") as disk, open("fat.img", "wb") as fat:
            disk.seek(32 * MiB)
            fat.write(disk.read(64 * MiB))

    def read(self, image, offset, length):
        with open(image, "rb") as f:
            f.seek(offset)
            return f.read(length)

    def write(self, image, offset, data):
        with open(image, "r+b") as f:
            f.seek(offset)
            f.write(data)

    def flip(self, image, offset):
        self.write(image, offset, bytes([self.read(image, offset, 1)[0] ^ 0xFF]))

    def u16(self, offset):
        return struct.unpack("<H", self.read("fat.img", offset, 2))[0]

    def u32(self, offset):
        return struct.unpack("<I", self.read("fat.img", offset, 4))[0]

    def fix_header_checksum(self, header_at):
        header = bytearray(self.read("disk.img", header_at, 92))
        header[0x10:0x14] = bytes(4)
        self.write("disk.img", header_at + 0x10, struct.pack("<I", zlib.crc32(header)))

    def mtool(self, tool, *args):
        subprocess.run([tool, "-i", "fat.img", *args], check=True,
                       env={**os.environ, "MTOOLS_SKIP_CHECK": "1"})


def run_check(**changes):
    settings = {"disk": "disk.img", "partition": "fat.img", **config, **changes}
    with open("config.json", "w") as f:
        json.dump(settings, f)
    result = subprocess.run(["boot-partition-check", "config.json"], capture_output=True, text=True)
    return result.returncode, result.stdout.splitlines(), result.stderr


def case(name, damage, *expected, **changes):
    """After `damage`, the check reports exactly the `expected` problems (regexes), in order."""
    card = Card()
    damage(card)
    before = card.read("fat.img", 0, 64 * MiB)
    status, lines, stderr = run_check(**changes)
    if expected:
        good = (status == 1 and len(lines) == len(expected)
                and all(re.fullmatch(want, got) for want, got in zip(expected, lines)))
    else:
        good = status == 0 and lines == [f"the boot partition is valid: {changes.get('partition', 'fat.img')}"]
    good = good and stderr == "" and before == card.read("fat.img", 0, 64 * MiB)
    print(f"{'ok  ' if good else 'FAIL'} {name}", flush=True)
    if not good:
        print(f"     exit {status}, stdout {lines}, stderr {stderr!r}\n     expected {expected}", flush=True)
        failures.append(name)


def nothing(card):
    pass


case("the card as the image builder makes it", nothing)

# ---- MBR ----
TYPE = r"MBR: the first partition is not of the protective type"
START = r"MBR: the first partition does not start at sector 1"
OTHERS = r"MBR: there is more than one partition"
SIGNATURE = r"MBR: the signature is missing"
case("MBR: the partition type", lambda c: c.write("disk.img", 0x1C2, b"\x0c"), TYPE)
for at in range(0x1C6, 0x1CA):
    case(f"MBR: the start sector, byte {at:#x}", lambda c, at=at: c.flip("disk.img", at), START)
for at in (0x1CE, 0x1DE, 0x1EE, 0x1FD):
    case(f"MBR: another partition, byte {at:#x}", lambda c, at=at: c.flip("disk.img", at), OTHERS)
for at in (0x1FE, 0x1FF):
    case(f"MBR: the signature, byte {at:#x}", lambda c, at=at: c.flip("disk.img", at), SIGNATURE)
case("MBR: all zeros", lambda c: c.write("disk.img", 0, bytes(512)), TYPE, START, SIGNATURE)
case("MBR: boot code is not looked at", lambda c: c.write("disk.img", 0, b"\xfa" * 440))

# ---- GPT ----
PRIMARY, BACKUP = 512, LAST * 512


def header_problem(which):
    return rf"GPT: the {which} header does not match its checksum"


def entries_problem(which):
    return rf"GPT: the {which} entries do not match their checksum"


DIFFERENT = r"GPT: the primary and the backup entries have different checksums"
MOVED = r"GPT: the backup header is at sector \d+, not at the disk's last, \d+"

for which, header_at, entries_at in (("primary", PRIMARY, 1024), ("backup", BACKUP, BACKUP - 16384)):
    for at in (0x00, 0x0F, 0x10, 0x13, 0x14, 0x5B):
        case(f"GPT: the {which} header, byte {at:#x}",
             lambda c, at=header_at + at: c.flip("disk.img", at),
             header_problem(which),
             # 0x5B is in the entries' checksum itself.
             *([entries_problem(which), DIFFERENT] if at == 0x5B else []))
    case(f"GPT: the {which} header's sector after the header is not looked at",
         lambda c, at=header_at + 92: c.flip("disk.img", at))
    for at in (0, 16383):
        case(f"GPT: the {which} entries, byte {at}",
             lambda c, at=entries_at + at: c.flip("disk.img", at), entries_problem(which))


def change_primary_entries(card):
    """A change made to one copy only, with every checksum right."""
    card.flip("disk.img", 1024 + 0x38)  # the first partition's name
    entries = card.read("disk.img", 1024, 16384)
    card.write("disk.img", PRIMARY + 0x58, struct.pack("<I", zlib.crc32(entries)))
    card.fix_header_checksum(PRIMARY)


case("GPT: two good copies that differ", change_primary_entries, DIFFERENT)


def misplace_backup(card):
    card.write("disk.img", PRIMARY + 0x20, struct.pack("<Q", LAST - 1))
    card.fix_header_checksum(PRIMARY)


case("GPT: the primary names another sector for the backup", misplace_backup, MOVED)


def larger_card(card):
    os.truncate("disk.img", DISK_BYTES + 64 * MiB)


NO_BACKUP = (header_problem("backup"), entries_problem("backup"), MOVED, DIFFERENT)
case("GPT: the image on a larger card", larger_card, *NO_BACKUP)


def larger_card_relocated(card):
    larger_card(card)
    subprocess.run(["sfdisk", "--quiet", "--no-reread", "--no-tell-kernel", "--relocate", "gpt-bak-std", "disk.img"],
                   check=True)


case("GPT: the image on a larger card, the backup moved to its end", larger_card_relocated)
case("GPT: the end of the card is missing", lambda c: os.truncate("disk.img", DISK_BYTES - MiB), *NO_BACKUP)

# ---- the FAT itself ----
FSCK = r"FAT: fsck\.fat exited with 1: .*"
BOOT_SECTOR = r"FAT: the boot sector differs from its backup at byte 3072"


def damage_second_fat(card):
    reserved, fat_sectors = card.u16(0x0E), card.u32(0x24)
    card.flip("fat.img", (reserved + fat_sectors) * 512 + 64)


case("FAT: the two copies of the table differ", damage_second_fat, FSCK + "FATs differ.*")
case("FAT: not unmounted cleanly", lambda c: c.write("fat.img", 0x41, b"\x01"), FSCK + "Dirty bit is set.*", BOOT_SECTOR)
# fsck.fat reports this one and exits with 0.
for at in (0x24, 0x100, 0x1FF):
    case(f"FAT: the backup boot sector, byte {at:#x}", lambda c, at=at: c.flip("fat.img", 3072 + at), BOOT_SECTOR)
case("FAT: the boot sector's code", lambda c: c.flip("fat.img", 0x100), BOOT_SECTOR)
case("FAT: no backup boot sector", lambda c: c.write("fat.img", 0x32, bytes(2)),
     FSCK + "There is no backup boot sector.*", r"FAT: the boot sector names no backup")

# ---- the files ----
ONE = FILES[0]


def extra(name):
    return rf"files: {re.escape(name)} should not be there"


def add(target, *tool):
    def damage(card):
        with open("added", "w") as f:
            f.write("added")
        card.mtool("mcopy", "added", f"::/{target}")
        for args in tool:
            card.mtool(*args)
    return damage


def add_directory(card):
    card.mtool("mmd", "::/dir")


def add_in_directory(card):
    add_directory(card)
    add("dir/extra.txt")(card)


case("files: one more", add("extra.txt"), extra("extra.txt"))
case("files: one more, with a long name", add("a name with spaces.config.txt"), extra("a name with spaces.config.txt"))
case("files: one more, hidden", add("extra.txt", ("mattrib", "+h", "+s", "::/extra.txt")), extra("extra.txt"))
case("files: an empty directory", add_directory, extra("dir/"))
case("files: one more, in a directory", add_in_directory, extra("dir/"), extra("dir/extra.txt"))
case("files: one more, where the list is not the full one", add("extra.txt"), completeFileList=False)


def replace_with(content):
    def damage(card):
        with open("replacement", "wb") as f:
            f.write(content)
        card.mtool("mcopy", "-o", "replacement", f"::/{ONE}")
    return damage


def other_hash(name):
    return rf"files: {re.escape(name)} is sha256-\S+, not {re.escape(config['files'][name])}"


def flip_content(card):
    """A bit of the file's data on the disk, as the card would lose it."""
    at = card.read("fat.img", 0, 64 * MiB).index(f"stand-in for {ONE}\n".encode())
    card.flip("fat.img", at)


case("files: a damaged one", flip_content, other_hash(ONE))
case("files: another version of one", replace_with(b"something else"), other_hash(ONE))
case("files: an empty one", replace_with(b""), other_hash(ONE))
for name in FILES:
    case(f"files: {name} is missing", lambda c, name=name: c.mtool("mdel", f"::/{name}"),
         rf"files: {re.escape(name)} can not be read: .+")
case("files: a missing one, where the list is not the full one", lambda c: c.mtool("mdel", f"::/{ONE}"),
     rf"files: {re.escape(ONE)} can not be read: .+", completeFileList=False)

# ---- nothing to read ----
case("no disk: the partition is still checked", nothing,
     r"device: .*none.*", r"MBR: .*none.*", r"GPT: .*none.*", disk="none")
case("no partition: the disk is still checked", lambda c: c.flip("disk.img", 0x1FE),
     r"device: .*none.*", SIGNATURE, r"FAT: fsck\.fat exited with \d+: .+", r"FAT: .*none.*", r"files: mdir .+",
     *(r"files: \S+ can not be read: .+" for _ in FILES), partition="none")
case("an empty disk", lambda c: os.truncate("disk.img", 0),
     r"MBR: disk\.img ends before byte 512", r"GPT: disk\.img ends before byte 604")
case("several problems at once: all of them are reported",
     lambda c: (c.flip("disk.img", 0x1FE), c.flip("disk.img", 1024), flip_content(c)),
     SIGNATURE, entries_problem("primary"), other_hash(ONE))

if failures:
    sys.exit(f"{len(failures)} case(s) failed:\n  " + "\n  ".join(failures))
