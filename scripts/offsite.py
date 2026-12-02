#!/usr/bin/env python3
"""Upload encrypted WebOS checkpoints, then download and validate the same bytes."""
import configparser
import datetime as dt
import fcntl
import json
import os
from pathlib import Path
import re
import subprocess
import tarfile
import tempfile

import state_archive as archive

STATE = Path("/var/lib/webos-offsite")
REMOTE = "gdrive-vps-crypt:apps/webos/checkpoints"
NAME = re.compile(r"webos_(\d{8}T\d{6})(?:\d{9})?Z\.tar\.gz")


def now():
    return dt.datetime.now(dt.timezone.utc)


def encrypted_config(path):
    if path.is_symlink() or path.stat().st_mode & 0o077:
        raise ValueError("rclone credentials must be private")
    config = configparser.ConfigParser(interpolation=None)
    config.read_string(archive.read_regular(path, 1024 * 1024).decode())
    crypt = config[REMOTE.split(":", 1)[0]]
    if (crypt.get("type") != "crypt" or not crypt.get("password")
            or crypt.getboolean("no_data_encryption", fallback=False)
            or crypt.get("filename_encryption", "standard") != "standard"
            or not crypt.getboolean("directory_name_encryption", fallback=True)):
        raise ValueError("content, filenames and directories must be encrypted")
    drive_name = crypt["remote"].split(":", 1)[0]
    if config[drive_name].get("type") != "drive":
        raise ValueError("encrypted remote must wrap Google Drive")
    return config, drive_name


class Rclone:
    def __init__(self, config):
        self.config = config

    def __call__(self, *arguments):
        result = subprocess.run([
            "rclone", "--config", str(self.config), "--log-level", "ERROR", "--stats", "0",
            "--retries", "3", "--low-level-retries", "3", "--contimeout", "15s", "--timeout", "1m",
            "--transfers", "2", "--checkers", "2", "--buffer-size", "4M", *map(str, arguments),
        ], stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=600,
            env={k: v for k, v in os.environ.items() if not k.startswith("RCLONE_")})
        if result.returncode:
            # Provider output may contain credentials; only the exit code is logged.
            raise RuntimeError(f"rclone {arguments[0]} failed with exit {result.returncode}")


def native_validate(binary, directory):
    subprocess.run([str(Path(binary).resolve())], check=True, stdout=subprocess.PIPE,
                   stderr=subprocess.PIPE, timeout=30,
                   env={**os.environ, "WEBOS_DATA_DIR": str(directory), "WEBOS_VALIDATE_STATE": "1"})


def upload(backups, state=STATE, binary=Path("/opt/webos/current/webos_server"), rclone=None):
    if state.is_symlink() or state.stat().st_mode & 0o077 or state.stat().st_uid != os.geteuid():
        raise ValueError("offsite state directory must be private and owned by this service")
    config = state / "rclone.conf"
    encrypted_config(config)
    rclone = rclone or Rclone(config)
    with (state / "upload.lock").open("a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        with tempfile.TemporaryDirectory(prefix="verify-", dir=state) as work:
            work = Path(work)
            staged, downloaded, restored = (work / n for n in ("staged", "downloaded", "restored"))
            for directory in (staged, downloaded, restored):
                directory.mkdir(mode=0o700)
            # The backup service holds this lock through publication/retention.
            with (backups / ".backup.lock").open("rb") as source_lock:
                fcntl.flock(source_lock, fcntl.LOCK_SH)
                candidates = sorted(p for p in backups.iterdir() if NAME.fullmatch(p.name))
                if not candidates:
                    raise ValueError("no completed local backup")
                latest = candidates[-1]
                stamp = dt.datetime.strptime(NAME.fullmatch(latest.name)[1], "%Y%m%dT%H%M%S").replace(tzinfo=dt.timezone.utc)
                if not -dt.timedelta(minutes=5) <= now() - stamp <= dt.timedelta(hours=36):
                    raise ValueError("local checkpoint is stale or in the future")
                for suffix, limit in [("", archive.COMPRESSED_LIMIT), (".sha256", 256)]:
                    archive.write_exclusive(staged / (latest.name + suffix), archive.read_regular(str(latest) + suffix, limit))
            expected = archive.extract(staged / latest.name, restored)
            native_validate(binary, restored)
            rclone("copy", staged, REMOTE, "--immutable", "--size-only", "--no-update-modtime")
            rclone("cryptcheck", staged, REMOTE, "--one-way")
            for suffix in ("", ".sha256"):
                rclone("copyto", REMOTE + "/" + latest.name + suffix, downloaded / (latest.name + suffix), "--ignore-times")
                local = archive.read_regular(staged / (latest.name + suffix), archive.COMPRESSED_LIMIT)
                remote = archive.read_regular(downloaded / (latest.name + suffix), archive.COMPRESSED_LIMIT)
                if local != remote:
                    raise ValueError("download differs from local recovery point")
            restored_download = work / "restored-download"
            restored_download.mkdir(mode=0o700)
            if archive.extract(downloaded / latest.name, restored_download) != expected:
                raise ValueError("downloaded state differs from original")
            native_validate(binary, restored_download)
            status = {"verified_at": now().isoformat(), "checkpoint_at": stamp.isoformat(),
                      "archive": latest.name, "sha256": hashlib_digest(staged / latest.name),
                      "state": expected, "encrypted_upload": True, "download_validation": True}
            pending = state / "status.pending"
            # The directory is private; atomic replacement preserves the previous
            # successful verification if upload, download or validation fails.
            pending.unlink(missing_ok=True)
            archive.write_exclusive(pending, (json.dumps(status, sort_keys=True) + "\n").encode())
            os.replace(pending, state / "status.json")
            fd = os.open(state, os.O_RDONLY | os.O_DIRECTORY)
            try:
                os.fsync(fd)
            finally:
                os.close(fd)
            return status


def hashlib_digest(path):
    import hashlib
    return hashlib.sha256(archive.read_regular(path, archive.COMPRESSED_LIMIT)).hexdigest()


def check_status(state=STATE):
    status = json.loads(archive.read_regular(state / "status.json", 16384))
    for key in ("verified_at", "checkpoint_at"):
        stamp = dt.datetime.fromisoformat(status[key])
        if stamp.tzinfo is None or not -dt.timedelta(minutes=5) <= now() - stamp <= dt.timedelta(hours=36):
            raise ValueError("offsite recovery point or verification is stale")
    if status.get("encrypted_upload") is not True or status.get("download_validation") is not True:
        raise ValueError("offsite verification is incomplete")
    return status


if __name__ == "__main__":
    import argparse
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--backups", type=Path, default=Path("/run/webos-offsite/backups"))
    parser.add_argument("--check", action="store_true", help="fail if the last verified recovery point is older than 36 hours")
    args = parser.parse_args()
    try:
        print(json.dumps(check_status() if args.check else upload(args.backups), sort_keys=True))
    except (OSError, ValueError, RuntimeError, KeyError, configparser.Error,
            subprocess.SubprocessError, tarfile.TarError, EOFError) as error:
        raise SystemExit(f"webos_offsite=failed reason={type(error).__name__}") from None
