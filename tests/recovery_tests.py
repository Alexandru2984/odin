"""Strict state loading and crash/restart contracts on disposable instances."""
import hashlib
import os
from pathlib import Path
import socket
import subprocess
import tempfile
import time
import unittest
import urllib.request

from wsclient import WS, strip_ansi

ROOT = Path(__file__).resolve().parents[1]
BIN = ROOT / "bin/webos_server"


def field(value):
    return str(len(value)).encode() + b"\n" + value + b"\n"


def entry(path=b"/", owner=b"", content=b"", kind=1, perm=1, header=None):
    return (header or f"{kind} {perm} 1 1".encode()) + b"\n" + field(path) + field(owner) + field(content)


def vfs(*entries):
    return b"WEBOSVFS1\n" + str(len(entries)).encode() + b"\n" + b"".join(entries)


def user(name=b"alice", display=b"Alice", salt=b"s" * 16, digest=b"h" * 32, header=b"1 1 1"):
    return header + b"\n" + field(name) + field(display) + field(salt) + field(digest)


def users(*records):
    return b"WEBOSUSR1\n" + str(len(records)).encode() + b"\n" + b"".join(records)


def bundle(vfs_data, user_data):
    payload = field(vfs_data) + field(user_data)
    return b"WEBOSST2\n" + hashlib.sha256(payload).hexdigest().encode() + b"\n" + payload


def unbundle(raw):
    magic, digest, payload = raw.split(b"\n", 2)
    assert magic == b"WEBOSST2" and hashlib.sha256(payload).hexdigest().encode() == digest
    result = []
    for _ in range(2):
        length, payload = payload.split(b"\n", 1)
        n = int(length)
        result.append(payload[:n])
        assert payload[n:n + 1] == b"\n"
        payload = payload[n + 1:]
    assert not payload
    return result


class StateTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(prefix="webos-state-test-")
        self.data = Path(self.tmp.name)
        self.process = None
        self.log = None

    def tearDown(self):
        if self.process is not None and self.process.poll() is None:
            self.process.kill()
            self.process.wait(timeout=5)
        if self.log:
            self.log.close()
        self.tmp.cleanup()

    def env(self, **extra):
        return {**os.environ, "WEBOS_DATA_DIR": str(self.data), "WEBOS_BIND": "127.0.0.1", **extra}

    def validate(self, good):
        before = {p.name: p.read_bytes() for p in self.data.iterdir() if p.is_file()}
        result = subprocess.run([BIN], env=self.env(WEBOS_VALIDATE_STATE="1"), cwd=ROOT,
                                stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=5)
        self.assertEqual(result.returncode == 0, good, result.stderr.decode())
        self.assertEqual(before, {p.name: p.read_bytes() for p in self.data.iterdir() if p.is_file()})
        self.assertEqual(b"state_validation=passed" in result.stdout, good)

    def put(self, vfs_data, user_data=None):
        (self.data / "vfs.db").write_bytes(vfs_data)
        if user_data is not None:
            (self.data / "users.db").write_bytes(user_data)

    def start(self):
        with socket.socket() as reserve:
            reserve.bind(("127.0.0.1", 0))
            self.port = reserve.getsockname()[1]
        self.log = (self.data / "server.log").open("wb")
        self.process = subprocess.Popen([BIN], env=self.env(WEBOS_PORT=str(self.port)), cwd=ROOT,
                                        stdout=self.log, stderr=subprocess.STDOUT)
        for _ in range(100):
            self.assertIsNone(self.process.poll(), (self.data / "server.log").read_text())
            try:
                with urllib.request.urlopen(f"http://127.0.0.1:{self.port}/healthz", timeout=.1) as response:
                    if response.status == 200:
                        return
            except OSError:
                time.sleep(.025)
        self.fail("private server failed to start")

    def stop(self, expected=0):
        self.process.terminate()
        self.assertEqual(self.process.wait(timeout=10), expected)
        self.process = None

    def test_guest_legacy_without_users_is_valid(self):
        self.put(vfs(entry()))
        self.validate(True)

    def test_valid_private_account_pair(self):
        self.put(vfs(entry(), entry(b"/secret", b"alice", b"private", kind=0, perm=2)), users(user()))
        self.validate(True)

    def test_orphan_private_owner_rejected(self):
        self.put(vfs(entry(), entry(b"/secret", b"alice", b"private", kind=0, perm=2)))
        self.validate(False)

    def test_missing_vfs_rejected(self):
        (self.data / "users.db").write_bytes(users())
        self.validate(False)

    def test_missing_migrated_checkpoint_cannot_reimport_legacy(self):
        self.put(vfs(entry()))
        (self.data / "state-format").write_bytes(b"2\n")
        self.validate(False)

    def test_missing_migrated_checkpoint_cannot_seed_empty_state(self):
        (self.data / "state-format").write_bytes(b"2\n")
        self.validate(False)

    def test_unknown_migration_marker_is_rejected(self):
        (self.data / "state.db").write_bytes(bundle(vfs(entry()), users()))
        for marker in (b"", b"3\n", b"2\njunk"):
            (self.data / "state-format").write_bytes(marker)
            self.validate(False)

    def test_empty_production_state_is_rejected(self):
        result = subprocess.run([BIN], env=self.env(WEBOS_REQUIRE_STATE="1", WEBOS_VALIDATE_STATE="1"),
                                stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=5)
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(list(self.data.iterdir()), [])

    def test_strict_vfs(self):
        invalid = [b"", b"WEBOSVFS1\n-1\n", b"WEBOSVFS1\n20001\n", vfs(entry())[:-1],
                   vfs(entry()) + b"junk", vfs(entry(), entry()),
                   vfs(entry(), entry(b"/a/../b")), vfs(entry(), entry(b"/missing/child")),
                   vfs(entry(header=b"1 1 nope 1")), vfs(entry(header=b"2 1 1 1")),
                   vfs(entry(header=b"1 3 1 1")), vfs(entry(header=b"1 1 -1 1")),
                   vfs(entry(perm=0)), vfs(entry(content=b"directory content")),
                   vfs(entry(), entry(b"/big", content=b"x" * 65537, kind=0)),
                   b"WEBOSVFS1\n1\n1 1 1 1\n9223372036854775807\n",
                   b"WEBOSVFS1\n1\n1 1 1 1\n-1\n"]
        for data in invalid:
            with self.subTest(prefix=data[:60]):
                self.put(data)
                self.validate(False)

    def test_strict_users(self):
        invalid = [users(user())[:-1], users() + b"junk", users(user(), user()),
                   users(user(name=b"Alice")), users(user(display=b"Bob")),
                   users(user(salt=b"s")), users(user(digest=b"short")),
                   users(user(header=b"1 nope 1")), users(user(header=b"1 1 -1")),
                   b"WEBOSUSR1\n5001\n", b"WEBOSUSR1\n-1\n"]
        for data in invalid:
            with self.subTest(prefix=data[:50]):
                self.put(vfs(entry()), data)
                self.validate(False)

    def test_guest_entry_quota(self):
        self.put(vfs(entry(), *(entry(f"/f{i}".encode(), kind=0) for i in range(4000))))
        self.validate(False)

    def test_per_account_entry_quota(self):
        self.put(vfs(entry(), *(entry(f"/f{i}".encode(), owner=b"alice", kind=0) for i in range(2001))), users(user()))
        self.validate(False)

    def test_bundle_integrity_and_exact_tail(self):
        raw = bundle(vfs(entry()), users())
        for data, good in [(raw, True), (raw[:-1], False), (raw + b"x", False),
                           (raw.replace(b"WEBOSVFS1", b"WEBOSVFS2"), False)]:
            (self.data / "state.db").write_bytes(data)
            self.validate(good)

    def test_corrupt_bundle_never_falls_back_to_legacy(self):
        self.put(vfs(entry()))
        (self.data / "state.db").write_bytes(b"corrupt")
        self.validate(False)

    def test_symlink_state_rejected(self):
        self.put(vfs(entry()))
        (self.data / "state.db").symlink_to(self.data / "missing")
        self.validate(False)

    def test_oversize_sparse_snapshot(self):
        with (self.data / "state.db").open("wb") as handle:
            handle.truncate(64 * 1024 * 1024 + 1)
        # Avoid reading the sparse file into the test process in validate().
        result = subprocess.run([BIN], env=self.env(WEBOS_VALIDATE_STATE="1"),
                                stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=5)
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual((self.data / "state.db").stat().st_size, 64 * 1024 * 1024 + 1)

    def test_account_and_private_file_survive_restart(self):
        self.start()
        session = WS(port=self.port)
        session.drain(.1)
        out, _ = session.cmd("register alice persist-pass123", 1)
        self.assertIn("welcome, alice", strip_ansi(out))
        out, _ = session.cmd("echo private-marker > /home/alice/secret", .2)
        session.close()
        self.stop()
        raw = (self.data / "state.db").read_bytes()
        vf, us = unbundle(raw)
        self.assertIn(b"private-marker", vf)
        self.assertIn(b"alice", us)
        self.log.close()
        self.start()
        session = WS(port=self.port)
        session.drain(.1)
        out, _ = session.cmd("login alice persist-pass123", 1)
        self.assertIn("logged in as alice", strip_ansi(out))
        out, _ = session.cmd("cat /home/alice/secret", .2)
        self.assertIn("private-marker", strip_ansi(out))
        session.close()
        self.stop()

    def test_failed_flush_reports_error_and_retains_previous_state(self):
        self.start()
        prior = (self.data / "state.db").read_bytes()
        # An existing directory cannot be atomically replaced by a file, even
        # when this test runs as root. The prior checkpoint remains recoverable.
        (self.data / "state.db").rename(self.data / "saved.db")
        (self.data / "state.db").mkdir()
        self.stop(expected=1)
        self.assertEqual((self.data / "saved.db").read_bytes(), prior)
        self.assertIn("checkpoint failed", (self.data / "server.log").read_text())
        self.assertNotIn("state flushed", (self.data / "server.log").read_text())
        self.assertFalse(list(self.data.glob("state.db.tmp.*")))

    def test_stale_temporary_file_does_not_prevent_recovery(self):
        self.put(vfs(entry()))
        (self.data / "state.db.tmp").write_bytes(b"interrupted write")
        self.start()
        self.stop()
        self.assertEqual((self.data / "state.db.tmp").read_bytes(), b"interrupted write")
        self.assertEqual((self.data / "state-format").read_bytes(), b"2\n")
        unbundle((self.data / "state.db").read_bytes())

    def test_full_content_quota_checkpoint_stays_inside_memory_budget(self):
        # 32 MiB legitimate content, distributed within every owner's quota.
        # Leave room for two concurrent 64 MiB Argon2 hashes in the 512 MiB unit.
        content = b"x" * 65536
        entries = [entry()]
        for owner_index in range(6):
            owner = f"owner{owner_index}".encode()
            entries.extend(entry(f"/f{owner_index}-{i}".encode(), owner, content, kind=0, perm=2)
                           for i in range(64))
        entries.extend(entry(f"/guest{i}".encode(), content=content, kind=0, perm=0) for i in range(128))
        self.put(vfs(*entries), users(*(user(f"owner{i}".encode(), f"owner{i}".encode()) for i in range(6))))
        self.start()
        status = Path(f"/proc/{self.process.pid}/status").read_text()
        peak_kib = int(next(line.split()[1] for line in status.splitlines() if line.startswith("VmHWM:")))
        self.assertLess(peak_kib, 384 * 1024, f"startup peak {peak_kib} KiB leaves insufficient hash headroom")
        self.stop()


if __name__ == "__main__":
    unittest.main(verbosity=2)
