"""Exercise offsite verification and failure handling without a cloud account."""
import datetime as dt
import json
from pathlib import Path
import sys
import tempfile
import unittest

from recovery_tests import BIN, ROOT, bundle, entry, users, vfs
sys.path.insert(0, str(ROOT / "scripts"))
import offsite
import state_archive as archive

CONFIG = """[drive]
type = drive
[gdrive-vps-crypt]
type = crypt
remote = drive:backups
password = synthetic-encryption-parameter
"""


class FakeRclone:
    def __init__(self, fail=None):
        self.fail, self.files, self.calls = fail, {}, []

    def __call__(self, command, source, target, *flags):
        self.calls.append(command)
        if command == self.fail:
            raise RuntimeError("synthetic provider failure")
        if command == "copy":
            self.files = {p.name: p.read_bytes() for p in Path(source).iterdir()}
        elif command == "copyto":
            raw = self.files[source.rsplit("/", 1)[1]]
            if self.fail == "tamper":
                raw += b"changed"
            Path(target).write_bytes(raw)


class OffsiteTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(prefix="webos-offsite-test-")
        self.root = Path(self.tmp.name)
        self.backups, self.state, data = (self.root / n for n in ("backups", "offsite", "data"))
        for directory in (self.backups, self.state, data):
            directory.mkdir(mode=0o700)
        (self.state / "rclone.conf").write_text(CONFIG)
        (self.state / "rclone.conf").chmod(0o600)
        (self.backups / ".backup.lock").touch()
        (data / "state.db").write_bytes(bundle(vfs(entry()), users()))
        stamp = offsite.now().strftime("%Y%m%dT%H%M%SZ")
        self.archive = self.backups / f"webos_{stamp}.tar.gz"
        archive.create(data, self.archive, BIN)

    def tearDown(self):
        self.tmp.cleanup()

    def test_upload_download_validation(self):
        remote = FakeRclone()
        status = offsite.upload(self.backups, self.state, BIN, remote)
        self.assertEqual(remote.calls, ["copy", "cryptcheck", "copyto", "copyto"])
        self.assertTrue(status["download_validation"])
        self.assertEqual(status["state"]["entries"], 1)
        self.assertEqual(offsite.check_status(self.state), status)
        self.assertEqual(list(self.state.glob("verify-*")), [])

    def test_failed_or_tampered_transfer_preserves_last_success(self):
        prior = offsite.upload(self.backups, self.state, BIN, FakeRclone())
        for failure in ("copy", "cryptcheck", "copyto", "tamper"):
            with self.subTest(failure=failure):
                with self.assertRaises((RuntimeError, ValueError)):
                    offsite.upload(self.backups, self.state, BIN, FakeRclone(failure))
                self.assertEqual(offsite.check_status(self.state), prior)
                self.assertEqual(list(self.state.glob("verify-*")), [])

    def test_plaintext_remote_refused(self):
        (self.state / "rclone.conf").write_text(CONFIG.replace("type = crypt", "type = drive"))
        with self.assertRaises(ValueError):
            offsite.upload(self.backups, self.state, BIN, FakeRclone())
        self.assertFalse((self.state / "status.json").exists())

    def test_disabled_encryption_refused(self):
        for option in ("no_data_encryption = true", "filename_encryption = off", "directory_name_encryption = false"):
            (self.state / "rclone.conf").write_text(CONFIG + option + "\n")
            with self.assertRaises(ValueError):
                offsite.upload(self.backups, self.state, BIN, FakeRclone())

    def test_public_credentials_refused(self):
        (self.state / "rclone.conf").chmod(0o644)
        with self.assertRaises(ValueError):
            offsite.upload(self.backups, self.state, BIN, FakeRclone())

    def test_stale_local_backup_refused(self):
        self.archive.rename(self.backups / "webos_20000101T000000Z.tar.gz")
        with self.assertRaises(ValueError):
            offsite.upload(self.backups, self.state, BIN, FakeRclone())

    def test_stale_success_does_not_count_as_current(self):
        status = offsite.upload(self.backups, self.state, BIN, FakeRclone())
        status["verified_at"] = (offsite.now() - dt.timedelta(days=2)).isoformat()
        (self.state / "status.json").write_text(json.dumps(status))
        with self.assertRaises(ValueError):
            offsite.check_status(self.state)


if __name__ == "__main__":
    unittest.main(verbosity=2)
