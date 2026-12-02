# WebOS production contract

## Trust boundaries

- The interactive owner account keeps its explicit host sudo exception, but no
  WebOS network process runs as that account.
- `webos` is a non-login runtime identity. It can read the root-owned current
  release, write only `/var/lib/webos`, and open only loopback Internet sockets.
- `webos-backup` is a non-login backup identity. It can group-read live
  snapshots in the local backup unit, which writes only `/var/backups/webos`
  and has no network namespace. The separate offsite unit receives network
  access and a read-only backup mount, with live state hidden.
- Nginx is the only public ingress. Direct-origin traffic, public metrics,
  hostile/missing WebSocket origins and unsupported HTTP methods fail closed.
- Releases live below `/opt/webos/releases`; `/opt/webos/current` is an atomic
  symlink. The runtime verifies the release SHA-256 manifest before every start.

## Reproducible toolchain

Production uses the official `dev-2026-09` Linux amd64 Odin archive. Its
published and verified archive digest is:

`167c3e1d7056419dad2e04bb3bd98715b7ff286d4c125f3c5a5ee337c6254283`

It is installed root-owned below `/opt/odin/dev-2026-09`. The repository checks
the compiler version before every build. The host `clang` linker comes from the
configured Ubuntu repository.

## First isolation migration

The initial move from the checkout is a maintenance operation, not an ordinary
deployment. Before the switch:

1. Copy the active unit, binary, Nginx files and state into a root-only rollback
   directory and record SHA-256 hashes.
2. Build and test the exact commit in a detached or copied worktree; never write
   over the executable used by the running process.
3. Create the `webos` non-login identity and root-owned release directories.
4. Stop the legacy unit so its SIGTERM handler flushes state, copy only the
   validated snapshot files into `/var/lib/webos`, then preserve the source
   copies until the restore drill and continuity checks pass.
5. Install the tracked unit/Nginx files, atomically point `current` to the new
   release, start it and run `scripts/smoke_production.sh`.

Rollback restores the saved unit/configuration and executable path, then starts
the legacy unit against the preserved checkout state. If the isolated runtime
accepted writes before rollback, reconcile its newer state deliberately instead
of blindly overwriting either copy.

## Normal deployment

Use a clean worktree. The default branch is `main`; an isolated security branch
can be selected explicitly:

```sh
WEBOS_DEPLOY_DIR=/path/to/clean/worktree \
WEBOS_DEPLOY_BRANCH=security/recovery-20261202 ./scripts/deploy_vps.sh
```

The script locks concurrent deploys, tests the pinned compiler and exact commit,
runs unit/integration/recovery tests plus the security audit, checks
PIE/NX/RELRO/BIND_NOW, and installs a manifest-verified root-owned release.
Before switching it stops the local backup writer and application, preserves the
quiesced state and checksum under the printed root-only recovery directory,
and rehearses validation, startup, migration and clean shutdown on an isolated
copy. A semantic SHA-256 covers every account and VFS field, including private
content, credentials, permissions and timestamps; only its digest and aggregate
counts are printed. The initial production checkpoint must match that digest.

Health/security probe failures roll back only to a compatible binary. After a
format-2 checkpoint exists, a previous format-1 binary cannot read it. Such a
rollback is refused and the service stays stopped with the new release and
recovery copies retained. Repair forward with a format-2 release. Do not point
`current` manually to an October release or run the old deployment script.

## Checkpoint contract

`state.db` combines accounts and VFS in format 2 (`WEBOSST2`) with a SHA-256
integrity digest. The maximum file size is 64 MiB; account data is capped at
4 MiB. Both maps are captured under one lock order. A new exclusive temporary
inode is flushed, renamed and followed by a parent-directory fsync. Files are
`0640` for the runtime and read-only local backup group even with umask `0077`.

Every minute, dirty state is checkpointed. On failure it remains dirty for the
next attempt, `/healthz` returns `503`, and checkpoint counters expose the
failure. A final checkpoint holds both state locks until process exit;
unsuccessful durability confirmation exits nonzero. A crash can still lose up
to the snapshot interval. This is snapshot persistence, not a per-command WAL.

On first upgrade, legacy `vfs.db`/`users.db` are strictly imported and retained.
A missing users file is accepted only when no VFS entry has an account owner.
Corrupt combined state never falls back to stale legacy data.
After the first durable checkpoint, a durable `state-format` marker prevents a
missing checkpoint from reimporting stale legacy files. Production also sets
`WEBOS_REQUIRE_STATE=1`: an accidentally emptied state directory cannot silently
initialize an empty application. Restore archives carry the checkpoint itself;
normal startup recreates its migration marker only after validating that state.

Invalid lengths,
counts, numeric fields, duplicate names/paths, noncanonical paths, missing
parents, quotas, orphan owners, invalid credential lengths and unexpected tails
abort startup without rewriting source data. Validation mode never writes or
opens a listener:

```sh
WEBOS_DATA_DIR=/path/to/disposable/copy WEBOS_VALIDATE_STATE=1 ./bin/webos_server
```

## Backup and restore

The existing `webos-backup.timer` runs daily. Its no-network service captures
one opened checkpoint inode, validates that exact copy with the native loader,
creates a bounded USTAR/gzip archive and mandatory SHA-256 sidecar, rechecks the
archive, then publishes without replacing any existing backup. Files stay
`0600`. Retention (30 days by default) runs only after successful publication.
SHA-256 detects damage; it is not an authenticity signature against someone
who can replace both archive and sidecar.

Run the verifier as root with an absolute archive path:

```sh
sudo /opt/webos/current/scripts/verify_state_backup.sh /var/backups/webos/webos_TIMESTAMP.tar.gz
```

Before writing any member it validates checksum, fixed headers, allowlisted
names, regular types, unique members, expanded/compressed size caps, gzip CRC,
padding and snapshot framing. Links, devices, FIFO, directories and GNU/PAX
extension records are rejected. Only `state.db`, or a legacy VFS/account pair,
is accepted. The verifier then validates with the native loader and starts the
binary on a private loopback port under `webos`. Health, clean shutdown and exact
semantic identity must pass. It never restores over production.

For an actual restore, stop the application and both backup jobs, preserve the
current state, validate the chosen archive with this drill, then install its
verified state into a fresh private directory with the runtime ownership. Keep
all displaced files until the repaired service and a fresh backup pass. Choose
and review the recovery point deliberately: never automate an overwrite of
newer production data as part of rollback.

## Encrypted Google Drive recovery

The optional `webos-offsite.service` runs as `webos-backup` with its own primary
group, private credentials under `/var/lib/webos-offsite`, a read-only bind of
completed backups, and no access to `/var/lib/webos` or the owner's home. It
cannot write the local backup mount. Unlike the local backup unit, this unit
can reach the network. Resource limits and the root-owned release apply.

An administrator installs the two tracked offsite units, runs
`scripts/configure_offsite.py` as root, then enables `webos-offsite.timer`.
Credential setup copies only the existing Drive and `gdrive-vps-crypt` remote
sections; encryption keys and the global rclone configuration are preserved.
No credential or recovery key is committed or included in the backup.

The daily 04:15 timer accepts local recovery points at most 36 hours old. It
requires encrypted content, filenames and directories; uploads only to
`gdrive-vps-crypt:apps/webos/checkpoints`; runs `cryptcheck`; downloads both
archive and checksum; compares their exact bytes; and natively validates the
downloaded state. Only then does it atomically update `status.json`. Failed
transfers preserve the previous success record. `offsite.py --check` fails when
that verification or recovery point is older than 36 hours. Offsite points are
kept without automatic remote deletion in this release.

The reused Drive authorization may cover other folders in the same account;
the script's dedicated path is not a provider-enforced credential boundary.
Independent key escrow, account-scoped credentials, external failure alerts and
a recovery drill on a second host remain operational follow-ups.
