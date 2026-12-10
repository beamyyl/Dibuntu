"""Discover live disks, validate a reviewed storage plan, and install to it."""
from contextlib import contextmanager, ExitStack
from dataclasses import dataclass
import json
import os
from pathlib import Path
import re
import stat
import subprocess
import tempfile
import time
from uuid import uuid4

GIB = 1024**3
MIB = 1024**2
ESP = "c12a7328-f81f-11d2-ba4b-00a0c93ec93b"
LINUX = "0fc63daf-8483-4772-8e79-3d69d8477de4"
MIN_ROOT = 32 * GIB
FIELDS = ("PATH,KNAME,TYPE,MODEL,SIZE,RO,SERIAL,WWN,PTTYPE,PTUUID,PARTUUID,"
          "PARTTYPE,FSTYPE,UUID,MAJ:MIN,MOUNTPOINTS,LOG-SEC,START,LABEL")
REPO = Path(__file__).resolve().parents[1]
RESERVED = {"bin", "boot", "dev", "etc", "lib", "lib32", "lib64", "libx32", "lost+found",
            "media", "proc", "root", "run", "sbin", "snap", "sys", "tmp", "usr", "var",
            "minbase", ".bootstrap-leftovers"}


def capture(*args):
    return subprocess.check_output(args, text=True, env={**os.environ, "LC_ALL": "C"}).strip()


def descendants(node):
    yield node
    for child in node.get("children", []):
        yield from descendants(child)


def mounted_devices():
    # Mounts in other namespaces also make a disk ineligible.
    used = set()
    namespaces = set()
    for process in Path("/proc").glob("[0-9]*"):
        try:
            namespace = (process / "ns/mnt").stat().st_ino
            if namespace in namespaces:
                continue
            with (process / "mountinfo").open() as mounts:
                for line in mounts:
                    fields = line.split()
                    used.add(fields[2])
                    source = fields[fields.index("-") + 2]
                    if source.startswith("/dev/"):
                        try:
                            device = os.stat(source).st_rdev
                            used.add(f"{os.major(device)}:{os.minor(device)}")
                        except FileNotFoundError:
                            pass
            namespaces.add(namespace)
        except (FileNotFoundError, ProcessLookupError, PermissionError):
            continue
    for line in Path("/proc/swaps").read_text().splitlines()[1:]:
        device = os.stat(line.split()[0].replace(r"\040", " ")).st_rdev
        used.add(f"{os.major(device)}:{os.minor(device)}")
    return used


@dataclass(frozen=True)
class Extent:
    start: int
    end: int

    @property
    def sectors(self):
        return self.end - self.start + 1


@dataclass(frozen=True)
class Disk:
    node: dict
    sequence: str
    blocked: bool
    free: tuple

    @property
    def path(self):
        return self.node["path"]

    @property
    def parts(self):
        return tuple(child for child in self.node.get("children", []) if child["type"] == "part")

    @property
    def sector(self):
        return self.node["log-sec"]

    def identity(self, *, filesystems=True):
        fields = ("path", "maj:min", "size", "serial", "wwn", "pttype", "ptuuid", "log-sec",
                  "start", "partuuid", "parttype")
        if filesystems:
            fields += ("uuid", "fstype")
        return (self.sequence, tuple(tuple(item.get(key) for key in fields)
                                    for item in descendants(self.node)))

    @property
    def esps(self):
        return tuple(p for p in self.parts if (p.get("parttype") or "").lower() == ESP)


def free_extents(path):
    try:
        table = json.loads(capture("parted", "--script", "--json", path, "unit", "s", "print", "free"))
    except subprocess.CalledProcessError:
        return ()
    return tuple(Extent(int(row["start"].removesuffix("s")), int(row["end"].removesuffix("s")))
                 for row in table["disk"].get("partitions", []) if row["type"] == "free")


def discover():
    data = json.loads(capture("lsblk", "--json", "--tree", "--bytes", "--output", FIELDS))
    used = mounted_devices()
    nodes = data["blockdevices"]
    active_uuids = {item["uuid"] for node in nodes for item in descendants(node)
                    if item["uuid"] and (item["maj:min"] in used or any(item["mountpoints"] or []))}
    disks = {}
    cmdline = Path("/proc/cmdline").read_text().split()
    live_labels = {arg.partition("=")[2].strip('"') for arg in cmdline if arg.startswith("archisolabel=")}
    for node in nodes:
        if node["type"] != "disk":
            continue
        sequence = Path("/sys/class/block", node["kname"], "diskseq")
        if not sequence.is_file():
            continue
        blocked = any(item["ro"] or item["type"] not in {"disk", "part"}
                      or item["maj:min"] in used or any(item["mountpoints"] or [])
                      or item["uuid"] in active_uuids or item["fstype"] == "iso9660"
                      or item["label"] in live_labels
                      # Official ISO labels remain identifiable after copy-to-RAM boots.
                      or re.fullmatch(r"ARCH_[0-9]{6}", item["label"] or "")
                      or any(Path("/sys/class/block", item["kname"], "holders").iterdir())
                      for item in descendants(node))
        free = ()
        if not blocked:
            if node["pttype"]:
                free = free_extents(node["path"])
            else:
                free = (Extent(0, node["size"] // node["log-sec"] - 1),)
        disks[node["path"]] = Disk(node, sequence.read_text().strip(), blocked, free)
    return disks


@dataclass(frozen=True)
class Assignment:
    path: str
    role: str
    format: bool = False

    @property
    def filesystem(self):
        return {"/boot/efi": "vfat", "swap": "swap"}.get(self.role, "ext4")


@dataclass(frozen=True)
class Plan:
    mode: str
    disks: tuple
    assignments: tuple = ()
    extent: Extent | None = None

    def layout(self):
        disk, = self.disks
        unit = MIB // disk.sector
        extent = self.extent if self.mode == "free" else Extent(unit, disk.node["size"] // disk.sector - unit)
        first = (extent.start + unit - 1) // unit * unit
        end = (extent.end + 1) // unit * unit
        esp = self.mode == "erase" or not disk.esps
        root = first + (GIB // disk.sector if esp else 0)
        if (end - root) * disk.sector < MIN_ROOT:
            raise ValueError("This layout needs at least 32 GiB for root after alignment and EFI space.")
        return (Extent(first, root - 1) if esp else None, Extent(root, end - 1))

    def validate(self):
        if not self.disks or any(disk.blocked for disk in self.disks):
            raise ValueError("Choose a disk that is available for installation.")
        if self.mode in {"erase", "free"}:
            disk, = self.disks
            if self.mode == "free":
                if disk.node["pttype"] != "gpt" or self.extent not in disk.free:
                    raise ValueError("Select an unallocated GPT extent.")
                if disk.esps and (disk.esps[0]["fstype"] != "vfat" or len(disk.esps) > 1):
                    raise ValueError("Choose an EFI partition in the existing partitions screen.")
            self.layout()
            return
        partitions = {p["path"]: (disk, p) for disk in self.disks for p in disk.parts}
        roles = {a.role for a in self.assignments}
        if len(roles) != len(self.assignments) or len({a.path for a in self.assignments}) != len(roles):
            raise ValueError("Assign each mount point and partition only once.")
        if not {"/", "/boot/efi"} <= roles:
            raise ValueError("Assign a root partition and an EFI System Partition.")
        for entry in self.assignments:
            disk, partition = partitions[entry.path]
            if entry.role == "/" and partition["size"] < MIN_ROOT:
                raise ValueError("The root partition must be at least 32 GiB.")
            if partition in disk.esps and entry.role != "/boot/efi":
                raise ValueError(f"{entry.path} is reserved for use as an EFI System Partition.")
            if entry.role == "/boot/efi":
                if partition not in disk.esps:
                    raise ValueError("The EFI partition must have the GPT EFI System Partition type.")
                if entry.format and partition["size"] < 64 * MIB:
                    raise ValueError("Select an EFI partition of at least 64 MiB for FAT32 formatting.")
            if entry.role not in {"/", "/boot/efi", "swap"}:
                if not re.fullmatch(r"(?:/[a-zA-Z0-9][a-zA-Z0-9_.-]*)+", entry.role):
                    raise ValueError("Use an absolute data mount point such as /data or /home.")
                if entry.role.split("/")[1] in RESERVED:
                    raise ValueError(f"{entry.role} is reserved for the installed system.")
                if any(entry.role.startswith(role + "/") for role in roles):
                    raise ValueError("Select separate mount points for the data filesystems.")
            if not entry.format and partition["fstype"] != entry.filesystem:
                raise ValueError(f"{entry.path} must be {entry.filesystem} or selected for formatting.")

    @property
    def destructive(self):
        return self.mode in {"erase", "free"} or any(a.format for a in self.assignments)

    def review(self):
        if self.mode in {"existing", "manual"}:
            return "\n".join(f"{a.path} → {a.role} · {a.filesystem} · "
                             f"{'Format' if a.format else 'Keep filesystem'}" for a in self.assignments)
        disk, = self.disks
        esp, root = self.layout()
        action = "Erase all partitions on" if self.mode == "erase" else "Use unallocated space on"
        esp_text = ("Create and format a 1 GiB FAT32 EFI System Partition" if esp
                    else f"Reuse {disk.esps[0]['path']} for /boot/efi and keep its files")
        return (f"{action} {disk.path}\n"
                f"Create and format {root.sectors * disk.sector / GIB:.1f} GiB ext4 for /\n{esp_text}")


def check_identity(plan):
    current = discover()
    for disk in plan.disks:
        now = current.get(disk.path)
        if now is None or now.blocked or now.identity() != disk.identity():
            raise ValueError(f"{disk.path} changed or is now in use. Review storage again.")
        if plan.extent and plan.extent not in now.free:
            raise ValueError("The selected free extent changed. Review storage again.")
    plan.validate()


@contextmanager
def mounted(device, path, filesystem, *, readonly=False):
    mode = "ro,nosuid,nodev,noexec" + (",noload" if filesystem == "ext4" else "") if readonly else "rw"
    subprocess.run(["mount", "-t", filesystem, "-o", mode, "--", device, str(path)], check=True)
    try:
        yield path
    finally:
        subprocess.run(["umount", "--", str(path)], check=True)


def inspect_kept_partitions(plan, username, scratch):
    assignments = plan.assignments
    if plan.mode == "free" and plan.disks[0].esps:
        assignments = (Assignment(plan.disks[0].esps[0]["path"], "/boot/efi"),)
    for entry in assignments:
        if entry.format and entry.role == "/boot/efi":
            # Never format an existing ESP that has files on it, even when requested.
            source = next(p for disk in plan.disks for p in disk.parts if p["path"] == entry.path)
            if source["fstype"] == "vfat":
                with mounted(entry.path, scratch, "vfat", readonly=True):
                    if any(scratch.iterdir()):
                        raise ValueError("Reuse the populated EFI System Partition to preserve its files.")
            elif source["fstype"]:
                raise ValueError("Select an empty EFI System Partition for formatting.")
        if entry.format or entry.role not in {"/", "/boot/efi", "/home"}:
            continue
        if entry.role == "/boot/efi" and capture("blkid", "-p", "-s", "VERSION", "-o", "value",
                                                entry.path) != "FAT32":
            raise ValueError("The existing EFI System Partition must be FAT32.")
        with mounted(entry.path, scratch, entry.filesystem, readonly=True):
            if entry.role == "/" and any(item.name != "lost+found" for item in scratch.iterdir()):
                raise ValueError("The existing root partition must be empty.")
            if entry.role == "/boot/efi" and (scratch / "EFI/Dibuntu").exists():
                raise ValueError("The EFI partition already contains EFI/Dibuntu.")
            if entry.role == "/home" and os.path.lexists(scratch / username):
                raise ValueError("The selected home partition already has a directory for this user.")


def create_partitions(plan, log):
    disk, = plan.disks
    esp, root = plan.layout()
    options = ["--wipe", "always", "--wipe-partitions", "always"] if plan.mode == "erase" else [
        "--append", "--wipe", "never", "--wipe-partitions", "never"]
    # Generate PARTUUIDs so new device paths are resolved from the written table.
    new = [(root, LINUX, Assignment("", "/", True), str(uuid4()))]
    if esp:
        new.insert(0, (esp, ESP, Assignment("", "/boot/efi", True), str(uuid4())))
    table = "label: gpt\nunit: sectors\n\n"
    for extent, kind, _, partuuid in new:
        table += f"start={extent.start}, size={extent.sectors}, type={kind}, uuid={partuuid}\n"
    subprocess.run(["sfdisk", "--lock=yes", *options, disk.path], input=table, text=True, stdout=log, stderr=subprocess.STDOUT, check=True)
    for _ in range(20):
        subprocess.run(["udevadm", "settle", "--timeout=5"], check=True)
        current = discover().get(disk.path)
        if current is None or current.blocked or current.sequence != disk.sequence:
            raise ValueError("The selected disk changed or became active during partitioning.")
        partitions = {(p.get("partuuid") or "").lower(): p["path"] for p in current.parts}
        if all(partuuid in partitions for _, _, _, partuuid in new):
            assignments = [Assignment(partitions[partuuid], entry.role, entry.format)
                           for _, _, entry, partuuid in new]
            if not esp:
                previous = disk.esps[0]
                preserved = partitions.get(previous["partuuid"].lower())
                if preserved != previous["path"] or not any(
                        part["partuuid"] == previous["partuuid"] and part["uuid"] == previous["uuid"]
                        and part["start"] == previous["start"] and part["size"] == previous["size"]
                        for part in current.esps):
                    raise ValueError("The existing EFI System Partition changed.")
                assignments.append(Assignment(preserved, "/boot/efi"))
            return current, assignments
        time.sleep(0.25)
    raise ValueError("The kernel did not expose the new partitions.")


def block_number(path):
    info = os.stat(path)
    if not stat.S_ISBLK(info.st_mode):
        raise ValueError(f"{path} is no longer a block device.")
    return f"{os.major(info.st_rdev)}:{os.minor(info.st_rdev)}"


def format_partitions(disks, assignments, log):
    parents = {part["path"]: disk for disk in disks for part in disk.parts}
    numbers = {part["path"]: part["maj:min"] for disk in disks for part in disk.parts}
    for entry in assignments:
        if not entry.format:
            continue
        disk = parents[entry.path]
        current = discover().get(disk.path)
        if (current is None or current.blocked
                or current.identity(filesystems=False) != disk.identity(filesystems=False)
                or block_number(entry.path) != numbers[entry.path]):
            raise ValueError(f"{entry.path} changed or is now in use.")
        options = {"vfat": ["mkfs.fat", "-F", "32"], "ext4": ["mkfs.ext4", "-F"], "swap": ["mkswap"]}
        subprocess.run([*options[entry.filesystem], entry.path], stdout=log, stderr=subprocess.STDOUT, check=True)


def install_data_filesystems(root, assignments, username, scratch):
    with (root / "etc/fstab").open("a") as fstab:
        for entry in assignments:
            if entry.role in {"/", "/boot/efi"}:
                continue
            uuid = capture("blkid", "-p", "-s", "UUID", "-o", "value", entry.path)
            if entry.role == "swap":
                fstab.write(f"UUID={uuid} none swap sw 0 0\n")
                continue
            destination = root / entry.role.lstrip("/")
            if not destination.resolve().is_relative_to(root) or destination.resolve() != destination:
                raise ValueError(f"{entry.role} resolves through a symbolic link.")
            destination.mkdir(parents=True, exist_ok=True)
            if entry.role == "/home":
                user = destination / username
                with mounted(entry.path, scratch, entry.filesystem):
                    if os.path.lexists(scratch / username):
                        raise ValueError("The selected home partition already has a directory for this user.")
                    subprocess.run(["cp", "-aT", "--", str(user), str(scratch / username)], check=True)
                    subprocess.run(["rm", "-r", "--", str(user)], check=True)
            fstab.write(f"UUID={uuid} {entry.role} ext4 defaults 0 2\n")


def install(plan, account, log):
    staging = Path(tempfile.mkdtemp(prefix="dibuntu-target-", dir="/run"))
    root, esp, scratch = (staging / name for name in ("root", "esp", "inspect"))
    for path in (root, esp, scratch):
        path.mkdir()
    try:
        check_identity(plan)
        inspect_kept_partitions(plan, account["username"], scratch)
        check_identity(plan)
        disks, assignments = plan.disks, plan.assignments
        if plan.mode in {"erase", "free"}:
            disk, assignments = create_partitions(plan, log)
            disks = (disk,)
        format_partitions(disks, assignments, log)
        devices = {a.role: a for a in assignments}
        env = {**os.environ, "DIBUNTU_USER": account["username"], "DIBUNTU_PASSWORD_STDIN": "yes"}
        for field in ("hostname", "keyboard", "timezone", "desktop"):
            env[f"DIBUNTU_{field.upper()}"] = account[field]
        with ExitStack() as mounts:
            mounts.enter_context(mounted(devices["/"].path, root, "ext4"))
            mounts.enter_context(mounted(devices["/boot/efi"].path, esp, "vfat"))
            subprocess.run(
                ["unshare", "--mount", "--propagation", "private", "--uts", "--pid", "--fork",
                 str(REPO / "work/install-mounted-as-root.sh"), str(root), str(esp), account["username"]],
                input=account["password"] + "\n", text=True, stdout=log, stderr=subprocess.STDOUT,
                env=env, check=True)
            install_data_filesystems(root, assignments, account["username"], scratch)
            subprocess.run(["sync", "-f", str(root), str(esp)], check=True)
    finally:
        # Never recursively remove a staging tree that may still hold a mounted disk.
        for path in (scratch, esp, root, staging):
            try:
                path.rmdir()
            except OSError as error:
                print(f"Could not remove staging directory {path}: {error}", file=log, flush=True)
