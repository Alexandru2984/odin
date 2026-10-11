# WebOS production contract

## Trust boundaries

- The interactive owner account keeps its explicit host sudo exception, but no
  WebOS network process runs as that account.
- `webos` is a non-login runtime identity. It can read the root-owned current
  release, write only `/var/lib/webos`, and open only loopback Internet sockets.
- `webos-backup` is a non-login backup identity. It can group-read live
  snapshots, write only `/var/backups/webos`, and has no network namespace.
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

Run `make deploy` only from a clean `main` worktree after the first migration.
The deployment script:

1. locks concurrent deploys and validates the pinned compiler;
2. builds and runs unit/integration/security tests in a detached worktree;
3. requires PIE, NX stack, RELRO and immediate binding on the output;
4. installs a root-owned release and verifies its manifest;
5. backs up the active service/Nginx configuration;
6. validates Nginx, switches the release symlink atomically and restarts;
7. restores the previous release and configuration if any production probe
   fails.

The rollback copy path and release identifier are printed only after a healthy
deployment. Independent alert delivery and off-host encrypted recovery remain
separate operational controls; successful journald logging is not alerting.

## Backup and restore

`webos-backup.timer` creates a mode-`0600` gzip archive and SHA-256 sidecar
daily, retaining 30 days by default. Snapshot writes are atomic, and the two
state files have no cross-file transaction invariant, so each archived inode is
a valid independent snapshot even if the runtime rotates one during the copy.

Run the verifier as root with an absolute archive path. It validates the
checksum and allowlisted archive members, rejects links/directories, checks file
magic, starts the current binary on a private loopback port under `webos`, and
requires successful restore, health, metrics and graceful shutdown. Same-host
backups do not satisfy the separate encrypted off-host recovery requirement.
