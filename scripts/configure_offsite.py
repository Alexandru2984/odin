#!/usr/bin/env python3
"""Install only the existing Drive/crypt remotes into private WebOS credentials."""
import argparse
import configparser
import os
from pathlib import Path
import pwd

from offsite import STATE, REMOTE, encrypted_config


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--source-config", type=Path, default=Path("/home/micu/.config/rclone/rclone.conf"))
    args = parser.parse_args()
    if os.geteuid() != 0:
        raise SystemExit("credential setup requires root")
    os.umask(0o077)
    account = pwd.getpwnam("webos-backup")
    source, drive = encrypted_config(args.source_config)
    STATE.mkdir(mode=0o700, exist_ok=True)
    if STATE.is_symlink() or STATE.stat().st_mode & 0o077:
        raise ValueError("offsite state directory must be private")
    os.chown(STATE, account.pw_uid, account.pw_gid)
    destination = STATE / "rclone.conf"
    if destination.exists():
        existing, _ = encrypted_config(destination)
        if dict(existing[REMOTE.split(":", 1)[0]]) != dict(source[REMOTE.split(":", 1)[0]]):
            raise ValueError("encryption parameters differ; existing keys retained")
        print("existing WebOS offsite credentials preserved")
        return
    selected = configparser.ConfigParser(interpolation=None)
    for name in (drive, REMOTE.split(":", 1)[0]):
        selected[name] = dict(source[name])
    fd = os.open(destination, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o600)
    with os.fdopen(fd, "w") as stream:
        selected.write(stream)
        stream.flush()
        os.fsync(stream.fileno())
        os.fchown(stream.fileno(), account.pw_uid, account.pw_gid)
    print("private WebOS Drive/crypt credentials installed; other remotes excluded")


if __name__ == "__main__":
    try:
        main()
    except (OSError, ValueError, KeyError, configparser.Error) as error:
        raise SystemExit(f"credential_setup=failed reason={type(error).__name__}") from None
