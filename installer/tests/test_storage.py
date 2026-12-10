from contextlib import nullcontext
import os
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

from storage import (Assignment, Disk, ESP, Extent, GIB, MIB, Plan, check_identity,
                     free_extents, inspect_kept_partitions)


def partition(path, filesystem, size, kind=None):
    return {"path": path, "type": "part", "parttype": kind, "fstype": filesystem,
            "size": size, "partuuid": path, "maj:min": "8:1"}


def disk(*parts, sector=512, sequence="1", blocked=False, table="gpt", size=64 * GIB):
    node = {"path": "/dev/sda", "type": "disk", "size": size, "log-sec": sector,
            "pttype": table, "children": list(parts)}
    return Disk(node, sequence, blocked, (Extent(GIB // sector, size // sector - 34),))


class StorageTest(unittest.TestCase):
    def test_erase_layout_on_512_and_4096_byte_disks(self):
        for sector in (512, 4096):
            with self.subTest(sector=sector):
                plan = Plan("erase", (disk(sector=sector, size=8 * GIB),))
                plan.validate()
                efi, root = plan.layout()
                self.assertEqual(efi.start * sector, MIB)
                self.assertEqual(efi.sectors * sector, GIB)
                self.assertEqual(efi.end + 1, root.start)
                self.assertEqual(root.sectors * sector, 7 * GIB - 2 * MIB)
                self.assertTrue(plan.destructive)

    def test_erase_layout_requires_room_after_the_efi_partition(self):
        with self.assertRaisesRegex(ValueError, "no space for a root partition"):
            Plan("erase", (disk(size=GIB),)).validate()

    def test_free_extent_reuses_efi_and_stays_within_the_extent(self):
        current = disk(partition("/dev/sda1", "vfat", GIB, ESP), size=8 * GIB)
        extent, = current.free
        plan = Plan("free", (current,), extent=extent)
        plan.validate()
        efi, root = plan.layout()
        self.assertIsNone(efi)
        self.assertGreaterEqual(root.start, extent.start)
        self.assertLessEqual(root.end, extent.end)
        self.assertIn("Reuse /dev/sda1", plan.review())

    def test_free_extent_on_mbr_is_rejected(self):
        current = disk(table="dos")
        with self.assertRaisesRegex(ValueError, "GPT"):
            Plan("free", (current,), extent=current.free[0]).validate()

    def test_manual_assignments_and_no_unrequested_format(self):
        current = disk(partition("/dev/sda1", "vfat", GIB, ESP),
                       partition("/dev/sda2", "ext4", 8 * GIB),
                       partition("/dev/sda3", "swap", 2 * GIB))
        selected = (Assignment("/dev/sda1", "/boot/efi"), Assignment("/dev/sda2", "/"),
                    Assignment("/dev/sda3", "swap"))
        plan = Plan("manual", (current,), selected)
        plan.validate()
        self.assertFalse(plan.destructive)
        self.assertNotIn("Format", plan.review())
        with self.assertRaisesRegex(ValueError, "reserved"):
            Plan("manual", (current,), (*selected[:2], Assignment("/dev/sda3", "/etc/data", True))).validate()

    def test_existing_format_is_explicit(self):
        current = disk(partition("/dev/sda1", "vfat", GIB, ESP),
                       partition("/dev/sda2", "xfs", 8 * GIB))
        efi = Assignment("/dev/sda1", "/boot/efi")
        with self.assertRaisesRegex(ValueError, "selected for formatting"):
            Plan("existing", (current,), (efi, Assignment("/dev/sda2", "/"))).validate()
        plan = Plan("existing", (current,), (efi, Assignment("/dev/sda2", "/", True)))
        plan.validate()
        self.assertTrue(plan.destructive)

    def test_active_or_replaced_disk_invalidates_the_review(self):
        current = disk()
        plan = Plan("erase", (current,))
        for replacement in (disk(sequence="2"), disk(blocked=True)):
            with self.subTest(replacement=replacement), patch("storage.discover", return_value={
                    current.path: replacement}):
                with self.assertRaisesRegex(ValueError, "changed or is now in use"):
                    check_identity(plan)
        with patch("storage.discover", return_value={current.path: current}):
            check_identity(plan)

    def test_populated_efi_partition_cannot_be_formatted(self):
        current = disk(partition("/dev/sda1", "vfat", GIB, ESP))
        plan = Plan("manual", (current,), (Assignment("/dev/sda1", "/boot/efi", True),))
        with tempfile.TemporaryDirectory() as temp:
            scratch = Path(temp)
            (scratch / "EFI").mkdir()
            with patch("storage.mounted", return_value=nullcontext(scratch)):
                with self.assertRaisesRegex(ValueError, "preserve"):
                    inspect_kept_partitions(plan, "tester", scratch)

    def test_parted_reads_real_gpt_free_extent(self):
        import subprocess
        with tempfile.TemporaryDirectory() as temp:
            image = Path(temp, "disk.img")
            image.touch()
            os.truncate(image, 64 * GIB)
            subprocess.run(["sfdisk", "--lock=yes", str(image)],
                           input="label: gpt\nunit: sectors\n\nstart=2048, size=2097152, type=U\n",
                           text=True, check=True, stdout=subprocess.DEVNULL)
            self.assertTrue(any(extent.start == 2099200 and extent.end > 2099200
                                for extent in free_extents(str(image))))


if __name__ == "__main__":
    unittest.main()
