"""The finished rpi card image against the spec; see rpi-image-check.nix.

argv: <image.zst> <expected.json> <closure store-paths file>
"""
import base64
import hashlib
import json
import os
import re
import sqlite3
import subprocess
import sys

image_zst, expected_json, store_paths_file = sys.argv[1:4]
exp = json.load(open(expected_json))
host = exp["hostname"]
MiB = 1024 * 1024
failures = []
os.environ["MTOOLS_SKIP_CHECK"] = "1"


def check(ok, what):
    print(("ok    " if ok else "FAIL  ") + what, flush=True)
    if not ok:
        failures.append(what)


def run(*args):
    return subprocess.run(args, check=True, capture_output=True, text=True).stdout


def sri(data):
    return "sha256-" + base64.b64encode(hashlib.sha256(data).digest()).decode()


def derive(name):
    """spec: sha256 of the name, first 32 hex digits, 13th and 17th digits replaced with 8."""
    h = list(hashlib.sha256(name.encode()).hexdigest()[:32])
    h[12] = h[16] = "8"
    h = "".join(h)
    return f"{h[0:8]}-{h[8:12]}-{h[12:16]}-{h[16:20]}-{h[20:32]}"


def extract(path, part, sector):
    subprocess.run(
        ["dd", "if=disk.img", f"of={path}", "bs=4M", "iflag=skip_bytes,count_bytes",
         f"skip={part['start'] * sector}", f"count={part['size'] * sector}",
         "conv=sparse", "status=none"],
        check=True)


# The image as it lands on the card. Sparse: most of the main partition is unallocated.
subprocess.run(
    f"zstdcat {image_zst} | dd of=disk.img bs=4M iflag=fullblock conv=sparse status=none",
    shell=True, check=True)

# ---- partition table (rpi-bootloader.md "Partitions", partitions/main.md) ----
with open("disk.img", "rb") as f:
    mbr = f.read(512)
check(mbr[510:512] == b"\x55\xaa" and mbr[446 + 4] == 0xEE, "protective MBR")
pt = json.loads(run("sfdisk", "--json", "disk.img"))["partitiontable"]
sector = pt.get("sectorsize", 512)
check(pt["label"] == "gpt", "GPT partition table")
check(pt["id"].lower() == derive(f"{host}-partition"),
      f"disk GUID {pt['id']} is derived from '{host}-partition'")
parts = pt.get("partitions", [])
check(len(parts) == 2, f"two partitions (found {len(parts)})")
if len(parts) != 2:
    sys.exit("FAIL: cannot check the partitions further")
fatp, mainp = parts
check(fatp["start"] * sector == 32 * MiB, "the first 32MiB is left free: the FAT partition starts at 32MiB")
check(fatp["size"] * sector == 64 * MiB, "the FAT partition is 64MiB")
check(fatp["type"].upper() == "C12A7328-F81F-11D2-BA4B-00A0C93EC93B", "FAT partition type is EFI")
check(fatp["uuid"].lower() == derive(f"{host}-partition-fat"),
      f"FAT partition GUID is derived from '{host}-partition-fat'")
check(mainp["start"] == fatp["start"] + fatp["size"], "the main partition follows the FAT partition")
check(mainp["type"].upper() == "0FC63DAF-8483-4772-8E79-3D69D8477DE4", "main partition type is Linux")
check(mainp["uuid"].lower() == derive(f"{host}-partition-main"),
      f"main partition GUID is derived from '{host}-partition-main'")
check(mainp["size"] * sector <= 28 * 1024 * MiB, "the main partition is at most 28GiB")

# ---- before the first partition (rpi-bootloader.md "Pre-first partition") ----
with open("disk.img", "rb") as f:
    f.seek(1 * MiB)
    region = f.read(31 * MiB)
check(sri(region) == exp["preFirstPartition"], "1MiB-32MiB hash is the spec's")
check(region[7 * MiB:7 * MiB + 0x4000] == region[23 * MiB:23 * MiB + 0x4000],
      "the U-Boot environment copies at 8MiB and 24MiB are identical")
with open("fw_env.config", "w") as f:
    f.write("disk.img 0x800000 0x4000\ndisk.img 0x1800000 0x4000\n")
env = sorted(run("fw_printenv", "-l", ".", "-c", "fw_env.config").split())
check(env == ["bootcount=0", "upgrade_available=0"], f"the environment is bootcount=0, upgrade_available=0: {env}")

# ---- FAT partition (rpi-bootloader.md "FAT partition") ----
extract("fat.img", fatp, sector)
fsck = subprocess.run(["fsck.fat", "-n", "-v", "fat.img"], capture_output=True, text=True)
check(fsck.returncode == 0, "fsck.fat finds no errors")
check("32 bit entries" in fsck.stdout, "the FAT partition is FAT32")
clusters = re.search(r"(\d+) data clusters", fsck.stdout)
check(clusters is not None and int(clusters.group(1)) >= 65525,
      "FAT32 has at least 65525 clusters, so every reader takes it for FAT32")
names = sorted(e[len("::/"):] for e in run("mdir", "-i", "fat.img", "-/", "-b", "::").split())
check(names == sorted(exp["fatFiles"]), f"the FAT holds exactly the spec's files, flat: {names}")
for name, want in sorted(exp["fatFiles"].items()):
    got = subprocess.run(["mcopy", "-n", "-i", "fat.img", f"::/{name}", "-"],
                         check=True, capture_output=True).stdout
    check(sri(got) == want, f"FAT {name} hash is the spec's")

# ---- main partition: btrfs (partitions/main.md) ----
extract("main.img", mainp, sector)
sup = run("btrfs", "inspect-internal", "dump-super", "main.img")


def field(key):
    m = re.search(rf"^{key}\s+(.*)$", sup, re.M)
    return m.group(1).strip() if m else None


label = f"{host}-root"
check(field("label") == label, f"btrfs label is '{label}'")
check(field("fsid") == derive(label), "btrfs UUID is derived from the label")
check((field("csum_type") or "").startswith("0 (crc32c)"), "crc32c checksums")
check(field("nodesize") == "16384", "nodesize 16K")
check(field("sectorsize") == "4096", "sectorsize 4K")
free = int(field("total_bytes")) - int(field("bytes_used"))
check(free >= exp["minFreeMiB"] * MiB,
      f"{free // MiB} MiB free, at least {exp['minFreeMiB']} MiB")

types = set(re.findall(r"\btype ((?:DATA|METADATA|SYSTEM)\S*)",
                       run("btrfs", "inspect-internal", "dump-tree", "-t", "chunk", "main.img")))
data = {t for t in types if t.startswith("DATA")}
meta = {t for t in types if t.startswith("METADATA")}
check(data == {"DATA|single"}, f"single data: {sorted(data)}")
check(meta == {"METADATA|DUP"}, f"dup metadata: {sorted(meta)}")

root = run("btrfs", "inspect-internal", "dump-tree", "-t", "root", "main.img")
refs = {}  # subvolume id -> (parent subvolume id, directory inode in the parent, name)
for m in re.finditer(r"key \((\S+) ROOT_REF (\d+)\)[^\n]*\n\s*root ref key dirid (\d+) sequence \d+ name (\S+)", root):
    parent = 5 if m.group(1) == "FS_TREE" else int(m.group(1))
    refs[int(m.group(2))] = (parent, int(m.group(3)), m.group(4))
top = [sv for sv, (parent, _, name) in refs.items() if parent == 5 and name == "@"]
check(len(top) == 1 and len(refs) == 4, f"subvolumes: @ and three more ({refs})")
at = top[0] if top else None
nested = {name: sv for sv, (parent, dirid, name) in refs.items() if parent == at and dirid == 256}
check(set(nested) == {"nix", "home", "swap"}, f"@/nix, @/home, @/swap are nested in @: {sorted(nested)}")
default = re.search(r"location key \((\d+) ROOT_ITEM \S+\) type DIR\s*\n[^\n]*\n\s*name: default", root)
check(default is not None and int(default.group(1)) == at, "@ is the default subvolume")

owners, zstd_extents = {}, 0
dump = subprocess.Popen(["btrfs", "inspect-internal", "dump-tree", "main.img"],
                        stdout=subprocess.PIPE, text=True)
for line in dump.stdout:
    m = re.search(r" uid (\d+) gid (\d+)", line)
    if m:
        owners[m.groups()] = owners.get(m.groups(), 0) + 1
    if "compression 3" in line:
        zstd_extents += 1
check(dump.wait() == 0, "dump-tree read the whole filesystem")
check(set(owners) == {("0", "0")}, f"everything is owned by root:root (uid, gid -> inodes: {owners})")
check(zstd_extents > 0, f"zstd compression ({zstd_extents} zstd extents)")

# ---- content ----
store_paths = set(open(store_paths_file).read().split())


def restore(subvol, regex, dest):
    os.makedirs(dest)
    subprocess.run(["btrfs", "restore", "-S", "-r", str(subvol), "--path-regex", regex, "main.img", dest],
                   check=True, capture_output=True)


if at is not None and "nix" in nested:
    restore(at, r"^/(|boot(|/.*))$", "at")
    for link in ("normal", "fallback"):
        path = f"at/boot/{link}"
        target = os.readlink(path) if os.path.islink(path) else None
        check(target == exp[link], f"/boot/{link} -> {target}: the generation's store path, not a profile link")
    restore(nested["nix"], r"^/(|store(|/[^/]+))$", "nix")
    # .links is nix's own (the optimise hard-link directory), created whenever a store is
    # opened -- the builder opens this one to load the database.
    in_store = {"/nix/store/" + n for n in os.listdir("nix/store") if n != ".links"}
    check(in_store == store_paths,
          f"/nix/store holds exactly the system's closure ({len(in_store)} entries, want {len(store_paths)};"
          f" extra {sorted(in_store - store_paths)}, missing {sorted(store_paths - in_store)})")
    restore(nested["nix"], r"^/(|var(|/nix(|/(db|profiles)(|/.*))))$", "nixvar")
    db = sqlite3.connect("nixvar/var/nix/db/db.sqlite")
    valid = {row[0] for row in db.execute("select path from ValidPaths")}
    check(valid == store_paths, f"the nix database registers exactly the closure ({len(valid)} paths)")
    profile = "nixvar/var/nix/profiles/system"
    gen = os.readlink(profile) if os.path.islink(profile) else None
    gen_target = os.readlink(f"nixvar/var/nix/profiles/{gen}") if gen else None
    check(gen_target == exp["toplevel"], f"the system profile's one generation is the image's ({gen} -> {gen_target})")

if failures:
    sys.exit(f"{len(failures)} check(s) failed:\n  " + "\n  ".join(failures))
print("all checks passed")
