"""Backup inputs are untrusted until type, size, checksum and state checks pass."""
import gzip
import hashlib
import io
from pathlib import Path
import subprocess
import sys
import tarfile
import tempfile
import unittest

from recovery_tests import BIN, ROOT, bundle, entry, user, users, vfs

sys.path.insert(0, str(ROOT / "scripts"))
import state_archive as archive


class ArchiveTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(prefix="webos-archive-test-")
        self.root = Path(self.tmp.name)
        self.path = self.root / "backup.tar.gz"
        self.dest = self.root / "destination"
        self.dest.mkdir(mode=0o700)
        self.raw = bundle(vfs(entry()), users())

    def tearDown(self):
        self.tmp.cleanup()

    def save(self, raw):
        self.path.write_bytes(raw)
        self.checksum()

    def checksum(self):
        Path(str(self.path) + ".sha256").write_text(
            f"{hashlib.sha256(self.path.read_bytes()).hexdigest()}  {self.path.name}\n")

    def tar(self, members):
        output = io.BytesIO()
        with tarfile.open(fileobj=output, mode="w:gz", format=tarfile.USTAR_FORMAT) as tar:
            for name, kind, value in members:
                info = tarfile.TarInfo(name)
                info.type = kind
                if kind in (tarfile.SYMTYPE, tarfile.LNKTYPE):
                    info.linkname = "/etc/passwd"
                info.size = len(value) if kind == tarfile.REGTYPE else 0
                tar.addfile(info, io.BytesIO(value))
        self.save(output.getvalue())

    def reject(self):
        with self.assertRaises((ValueError, OSError, tarfile.TarError, EOFError)):
            archive.extract(self.path, self.dest)
        self.assertEqual(list(self.dest.iterdir()), [], "rejected archive wrote files")

    def test_round_trip_combined(self):
        self.tar([("state.db", tarfile.REGTYPE, self.raw)])
        expected = archive.extract(self.path, self.dest)
        self.assertEqual((self.dest / "state.db").read_bytes(), self.raw)
        self.assertEqual(archive.summary(archive.directory_files(self.dest)), expected)
        self.assertEqual((self.dest / "state.db").stat().st_mode & 0o777, 0o600)

    def test_legacy_and_combined_semantic_identity(self):
        vf = vfs(entry(), entry(b"/private", b"alice", b"secret", kind=0, perm=2))
        us = users(user())
        self.assertEqual(archive.summary({"vfs.db": vf, "users.db": us}),
                         archive.summary({"state.db": bundle(vf, us)}))
        self.assertNotEqual(archive.summary({"state.db": bundle(vf, us)}),
                            archive.summary({"state.db": bundle(vf.replace(b"secret", b"public"), us)}))

    def test_legacy_archive(self):
        self.tar([("vfs.db", tarfile.REGTYPE, vfs(entry()))])
        self.assertEqual(archive.extract(self.path, self.dest)["accounts"], 0)

    def test_missing_migrated_state_cannot_use_legacy_summary(self):
        (self.dest / "vfs.db").write_bytes(vfs(entry()))
        (self.dest / "state-format").write_bytes(b"2\n")
        with self.assertRaises(ValueError):
            archive.directory_files(self.dest)

    def test_no_checksum_is_rejected(self):
        self.tar([("state.db", tarfile.REGTYPE, self.raw)])
        Path(str(self.path) + ".sha256").unlink()
        self.reject()

    def test_mismatched_checksum_is_rejected(self):
        self.tar([("state.db", tarfile.REGTYPE, self.raw)])
        with self.path.open("ab") as handle:
            handle.write(b"tamper")
        self.reject()

    def test_checksum_cannot_reference_other_file(self):
        self.tar([("state.db", tarfile.REGTYPE, self.raw)])
        Path(str(self.path) + ".sha256").write_text("0" * 64 + "  ../elsewhere\n")
        self.reject()

    def test_links_devices_directories_and_fifo(self):
        for kind in (tarfile.SYMTYPE, tarfile.LNKTYPE, tarfile.FIFOTYPE,
                     tarfile.CHRTYPE, tarfile.BLKTYPE, tarfile.DIRTYPE, tarfile.XHDTYPE):
            with self.subTest(kind=kind):
                self.tar([("state.db", kind, b"")])
                self.reject()

    def test_duplicate_traversal_and_unknown_members(self):
        for names in [("state.db", "state.db"), ("../state.db",), ("/state.db",),
                      ("sub/state.db",), ("other.db",), ("users.db",), ("state.db", "vfs.db")]:
            with self.subTest(names=names):
                self.tar([(name, tarfile.REGTYPE, self.raw) for name in names])
                self.reject()

    def test_truncated_gzip(self):
        self.tar([("state.db", tarfile.REGTYPE, self.raw)])
        self.save(self.path.read_bytes()[:-6])
        self.reject()

    def test_invalid_tar_checksum(self):
        self.tar([("state.db", tarfile.REGTYPE, self.raw)])
        raw = bytearray(gzip.decompress(self.path.read_bytes()))
        raw[0] ^= 1
        self.save(gzip.compress(raw))
        self.reject()

    def test_excessive_declared_size(self):
        info = tarfile.TarInfo("state.db")
        info.size = archive.STATE_LIMIT + 1
        self.save(gzip.compress(info.tobuf(format=tarfile.USTAR_FORMAT) + bytes(1024)))
        self.reject()

    def test_bounded_inflation(self):
        # A tiny archive must not inflate into unlimited padding.
        self.tar([("state.db", tarfile.REGTYPE, self.raw)])
        original_limit = archive.EXPANDED_LIMIT
        try:
            archive.EXPANDED_LIMIT = 16384
            data = gzip.decompress(self.path.read_bytes()) + bytes(32768)
            self.save(gzip.compress(data))
            self.reject()
        finally:
            archive.EXPANDED_LIMIT = original_limit

    def test_destination_must_be_empty(self):
        self.tar([("state.db", tarfile.REGTYPE, self.raw)])
        sentinel = self.dest / "sentinel"
        sentinel.write_bytes(b"keep")
        with self.assertRaises(ValueError):
            archive.extract(self.path, self.dest)
        self.assertEqual(sentinel.read_bytes(), b"keep")
        self.assertFalse((self.dest / "state.db").exists())

    def test_destination_must_be_private_and_not_a_link(self):
        self.tar([("state.db", tarfile.REGTYPE, self.raw)])
        self.dest.chmod(0o755)
        self.reject()
        self.dest.chmod(0o700)
        link = self.root / "linked-destination"
        link.symlink_to(self.dest)
        with self.assertRaises(ValueError):
            archive.extract(self.path, link)
        self.assertEqual(list(self.dest.iterdir()), [])

    def test_create_validates_exact_captured_snapshot_and_never_replaces(self):
        data = self.root / "state"
        data.mkdir()
        (data / "state.db").write_bytes(self.raw)
        expected = archive.create(data, self.path, BIN)
        self.assertEqual(archive.summary(archive.archive_files(self.path)), expected)
        before = self.path.read_bytes()
        with self.assertRaises(FileExistsError):
            archive.create(data, self.path, BIN)
        self.assertEqual(self.path.read_bytes(), before)
        self.assertEqual(self.path.stat().st_mode & 0o777, 0o600)

    def test_invalid_native_state_never_publishes_backup(self):
        data = self.root / "state"
        data.mkdir()
        (data / "state.db").write_bytes(bundle(vfs(entry(), entry(b"/orphan", owner=b"alice")), users()))
        with self.assertRaises(subprocess.CalledProcessError):
            archive.create(data, self.path, BIN)
        self.assertFalse(self.path.exists())
        self.assertFalse(Path(str(self.path) + ".sha256").exists())


if __name__ == "__main__":
    unittest.main(verbosity=2)
