#!/usr/bin/env python3
"""Bounded snapshot/archive operations. Never invokes tar to extract input."""
import argparse
import gzip
import hashlib
import io
import json
import os
from pathlib import Path
import re
import stat
import struct
import subprocess
import tarfile
import tempfile

STATE_LIMIT = 64 * 1024 * 1024
USERS_LIMIT = 4 * 1024 * 1024
EXPANDED_LIMIT = STATE_LIMIT + USERS_LIMIT + 32768
COMPRESSED_LIMIT = EXPANDED_LIMIT + 1024 * 1024
MEMBERS = {"state.db": STATE_LIMIT, "vfs.db": STATE_LIMIT, "users.db": USERS_LIMIT}


def read_regular(path, limit):
    fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    with os.fdopen(fd, "rb") as handle:
        info = os.fstat(handle.fileno())
        if not stat.S_ISREG(info.st_mode) or info.st_size > limit:
            raise ValueError("unexpected file type or size")
        raw = handle.read(limit + 1)
        if len(raw) != info.st_size or len(raw) > limit:
            raise ValueError("file changed or exceeds size limit")
        return raw


class Reader:
    def __init__(self, data):
        self.data, self.pos = data, 0

    def line(self):
        end = self.data.find(b"\n", self.pos)
        if end < 0:
            raise ValueError("unterminated snapshot field")
        value, self.pos = self.data[self.pos:end], end + 1
        return value

    def number(self):
        value = self.line()
        if len(value) > 20 or not re.fullmatch(rb"[0-9]+", value):
            raise ValueError("invalid snapshot number")
        return int(value)

    def field(self):
        length = self.number()
        end = self.pos + length
        if end >= len(self.data) or self.data[end:end + 1] != b"\n":
            raise ValueError("invalid snapshot length")
        value, self.pos = self.data[self.pos:end], end + 1
        return value

    def finish(self):
        if self.pos != len(self.data):
            raise ValueError("unexpected snapshot tail")


def sections(files):
    if "state.db" in files:
        reader = Reader(files["state.db"])
        if reader.line() != b"WEBOSST2":
            raise ValueError("unknown combined state format")
        digest = reader.line()
        if hashlib.sha256(reader.data[reader.pos:]).hexdigest().encode() != digest:
            raise ValueError("combined state digest mismatch")
        vfs_data, user_data = reader.field(), reader.field()
        reader.finish()
        if len(user_data) > USERS_LIMIT:
            raise ValueError("account snapshot exceeds limit")
        return vfs_data, user_data
    return files["vfs.db"], files.get("users.db", b"WEBOSUSR1\n0\n")


def records(data, magic, cap, numbers, fields):
    reader = Reader(data)
    if reader.line() != magic:
        raise ValueError("unknown section format")
    count = reader.number()
    if count > cap:
        raise ValueError("record count exceeds limit")
    result = {}
    for _ in range(count):
        header = reader.line().split()
        if len(header) != numbers or any(not re.fullmatch(rb"[0-9]{1,19}", n) for n in header):
            raise ValueError("invalid record header")
        values = [reader.field() for _ in range(fields)]
        if values[0] in result:
            raise ValueError("duplicate record")
        result[values[0]] = ([str(int(n)).encode() for n in header], values)
    reader.finish()
    return result


def summary(files):
    """Semantic digest covers every field, including credentials and private data.

    Only the digest and aggregate counts leave this process. This normalizes map
    order so an unchanged legacy pair and its combined checkpoint compare equal.
    The native validation mode remains the authoritative semantic/quota check.
    """
    vf, us = sections(files)
    entries = records(vf, b"WEBOSVFS1", 20000, 4, 3)
    accounts = records(us, b"WEBOSUSR1", 5000, 3, 4)
    digest = hashlib.sha256()
    for label, data in [(b"vfs", entries), (b"users", accounts)]:
        digest.update(label)
        digest.update(struct.pack(">Q", len(data)))
        for key in sorted(data):
            header, values = data[key]
            for value in header + values:
                digest.update(struct.pack(">Q", len(value)))
                digest.update(value)
    return {"accounts": len(accounts), "bytes": sum(len(v[1][2]) for v in entries.values()),
            "entries": len(entries), "semantic_sha256": digest.hexdigest()}


def directory_files(directory):
    directory = Path(directory)
    marker = directory / "state-format"
    migrated = marker.exists() or marker.is_symlink()
    if migrated and read_regular(marker, 16) != b"2\n":
        raise ValueError("unknown migration marker")
    if (directory / "state.db").exists() or (directory / "state.db").is_symlink():
        return {"state.db": read_regular(directory / "state.db", STATE_LIMIT)}
    if migrated:
        raise ValueError("migrated checkpoint is missing; stale import refused")
    files = {"vfs.db": read_regular(directory / "vfs.db", STATE_LIMIT)}
    if (directory / "users.db").exists() or (directory / "users.db").is_symlink():
        files["users.db"] = read_regular(directory / "users.db", USERS_LIMIT)
    return files


def archive_files(archive):
    archive = Path(archive)
    if not re.fullmatch(r"[A-Za-z0-9._-]+", archive.name):
        raise ValueError("unsafe archive name")
    expected = read_regular(str(archive) + ".sha256", 256)
    raw = read_regular(archive, COMPRESSED_LIMIT)
    actual = f"{hashlib.sha256(raw).hexdigest()}  {archive.name}\n".encode()
    if actual != expected:
        raise ValueError("missing or mismatched archive checksum")
    files, expanded = {}, 0
    with gzip.GzipFile(fileobj=io.BytesIO(raw)) as stream:
        def read(size):
            nonlocal expanded
            if size > EXPANDED_LIMIT - expanded:
                raise ValueError("expanded archive exceeds limit")
            data = stream.read(size)
            expanded += len(data)
            if len(data) != size:
                raise ValueError("truncated archive")
            return data

        while True:
            block = read(512)
            if block == bytes(512):
                if read(512) != bytes(512):
                    raise ValueError("invalid archive terminator")
                # Read through gzip EOF to validate CRC/truncation. Padding is
                # bounded and must be zero; concatenated hidden payloads fail.
                while True:
                    tail = stream.read(4096)
                    expanded += len(tail)
                    if expanded > EXPANDED_LIMIT or any(tail):
                        raise ValueError("invalid archive padding")
                    if not tail:
                        break
                break
            # Parse one fixed-size header, never GNU/PAX extension payloads.
            info = tarfile.TarInfo.frombuf(block, "utf-8", "strict")
            if (info.type not in (tarfile.REGTYPE, tarfile.AREGTYPE) or info.linkname
                    or info.name not in MEMBERS or info.name in files
                    or len(files) >= 2 or info.size < 0 or info.size > MEMBERS[info.name]):
                raise ValueError("unexpected archive member, type, duplicate or size")
            files[info.name] = read(info.size)
            if any(read((-info.size) % 512)):
                raise ValueError("invalid member padding")
    if set(files) not in ({"state.db"}, {"vfs.db"}, {"vfs.db", "users.db"}):
        raise ValueError("incomplete or mixed snapshot archive")
    summary(files)
    return files


def write_exclusive(path, raw):
    fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o600)
    with os.fdopen(fd, "wb") as handle:
        handle.write(raw)
        handle.flush()
        os.fsync(handle.fileno())


def extract(archive, destination):
    files = archive_files(archive)  # Validate the entire input before any write.
    destination = Path(destination)
    info = destination.lstat()
    if (not stat.S_ISDIR(info.st_mode) or info.st_mode & 0o077
            or info.st_uid != os.geteuid() or any(destination.iterdir())):
        raise ValueError("destination must be an empty private directory")
    for name, raw in files.items():
        write_exclusive(destination / name, raw)
    return summary(files)


def create(directory, archive, binary):
    archive = Path(archive)
    # One opened immutable inode: concurrent rename cannot split the pair.
    files = {"state.db": read_regular(Path(directory) / "state.db", STATE_LIMIT)}
    expected = summary(files)
    with tempfile.TemporaryDirectory(prefix=".webos-copy-", dir=archive.parent) as tmp:
        tmp = Path(tmp)
        write_exclusive(tmp / "state.db", files["state.db"])
        subprocess.run([str(Path(binary).resolve())], check=True, stdout=subprocess.PIPE,
                       stderr=subprocess.PIPE, timeout=30,
                       env={**os.environ, "WEBOS_DATA_DIR": str(tmp), "WEBOS_VALIDATE_STATE": "1"})
        staged = tmp / "archive.tar.gz"
        with tarfile.open(staged, "w:gz", format=tarfile.USTAR_FORMAT) as output:
            info = tarfile.TarInfo("state.db")
            info.size, info.mode = len(files["state.db"]), 0o640
            output.addfile(info, io.BytesIO(files["state.db"]))
        raw = read_regular(staged, COMPRESSED_LIMIT)
        os.chmod(staged, 0o600)
        with staged.open("rb") as handle:
            os.fsync(handle.fileno())
        staged_checksum = tmp / "archive.tar.gz.sha256"
        write_exclusive(staged_checksum, f"{hashlib.sha256(raw).hexdigest()}  {staged.name}\n".encode())
        if summary(archive_files(staged)) != expected:
            raise ValueError("archive round trip changed state")
        staged_checksum.unlink()
        write_exclusive(staged_checksum, f"{hashlib.sha256(raw).hexdigest()}  {archive.name}\n".encode())
        os.link(staged, archive)  # Fail on collision; never replace a backup.
        try:
            os.link(staged_checksum, str(archive) + ".sha256")
        except BaseException:
            archive.unlink()
            raise
        fd = os.open(archive.parent, os.O_RDONLY | os.O_DIRECTORY)
        try:
            os.fsync(fd)
        finally:
            os.close(fd)
    return expected


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest="command", required=True)
    p = commands.add_parser("summary")
    p.add_argument("directory")
    p = commands.add_parser("inspect")
    p.add_argument("archive")
    p = commands.add_parser("extract")
    p.add_argument("archive")
    p.add_argument("destination")
    p = commands.add_parser("create")
    p.add_argument("directory")
    p.add_argument("archive")
    p.add_argument("--binary", required=True)
    args = parser.parse_args()
    if args.command == "summary":
        result = summary(directory_files(args.directory))
    elif args.command == "inspect":
        result = summary(archive_files(args.archive))
    elif args.command == "extract":
        result = extract(args.archive, args.destination)
    else:
        result = create(args.directory, args.archive, args.binary)
    print(json.dumps(result, sort_keys=True))


if __name__ == "__main__":
    try:
        main()
    except (OSError, ValueError, tarfile.TarError, EOFError, subprocess.SubprocessError) as error:
        raise SystemExit(f"state_operation=failed reason={type(error).__name__}") from None
