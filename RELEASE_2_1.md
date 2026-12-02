# WebOS 2.1.1 recovery release — 2026-12-02

## Production receipt

- Source commit: `55983cd47f6bfd9c042c70eae596eb2f7a1b31be`.
- Immutable release: `/opt/webos/releases/55983cd47f6b-20261202T182126Z`.
- `webos.service`: active, no automatic restarts after rollout; manifest check
  passed. The root-owned release remains separate from the owner's checkout.
- Public HTML/health: `200`; HTML includes `Cache-Control: no-cache,
  no-transform` and CSP `script-src 'self'`. Public metrics and direct-origin
  HTTPS: `403`; TRACE: `405`. Production-origin WebSocket: `101`;
  missing/foreign origins: `403`.
- Combined state: `/var/lib/webos/state.db`, `0640 webos:webos`, 574 bytes.
  Migration marker: `state-format`, `0640 webos:webos`, value `2`.
  Production requires existing state with `WEBOS_REQUIRE_STATE=1`.
  State directory remains `0750`. Aggregate state stayed at 8 entries,
  137 content bytes and 0 accounts through the cutovers.
- Full semantic identity before/after migration and private restore:
  `802beaba142550ed52fe2204269d59dfc8caafd24f88127fed9e84d236484509`.
- Checkpoint health: healthy, zero checkpoint failures at verification.

## Recovery evidence

The initial quiesced legacy state, service and Nginx configuration are retained
root-only under
`/home/micu/backups/service-migrations/webos-deploy-b52987783745-20261202T180231Z`.
The compatible-format cutovers have separate recovery copies under
`/home/micu/backups/service-migrations/webos-deploy-3348eea9d043-20261202T181306Z`
and `/home/micu/backups/service-migrations/webos-deploy-55983cd47f6b-20261202T182126Z`.
None of these operations overwrote a recovery copy with newer production state.

The local backup service completed successfully using its actual no-network
sandbox and backup identity. Its archive is
`/var/backups/webos/webos_20261202T182305335918063Z.tar.gz`, with a mandatory
SHA-256 sidecar. Checksum, bounded structure, native validation, private server
startup, health, clean shutdown and exact semantic identity all passed.

Archive SHA-256:
`ad496f14d06f9183fed1587fba76944b4545d3107aaa5c3d4c2be45bc5202c7b`.

The offsite service completed successfully in its actual sandbox. It uploaded
through `gdrive-vps-crypt:apps/webos/checkpoints`, ran cryptcheck, downloaded the
archive and sidecar, required exact byte equality, and natively validated the
downloaded state. Success was recorded at `2026-12-02T18:23:30.582302+00:00`;
`offsite.py --check` passed afterward. The observed job used 44.7M peak memory.
The existing daily local backup timer and new daily offsite timer are enabled.
Remote deletion is disabled in this release; independent alerts and second-host
recovery remain open work.

## Validation and release sequence

The complete 15 existing integration suites passed in the detached `b529877`
build, together with native/recovery/security gates. The private-destination
hardening in `3348eea` added archive coverage without changing native sources.
The final `55983cd` patch then closed accidental checkpoint deletion: a durable
migration marker rejects stale legacy fallback, and the production unit refuses
an entirely empty state directory. After that patch, all 46 native tests,
20 persistence tests, 17 archive tests, 7 offsite tests and the security audit
passed. These are 90 test functions plus the earlier 15 integration suites.

The final deployment rebuilt the binary, reran the security audit, rehearsed
restore and semantic identity, and passed all live probes. The bootstrap patch
used its focused persistence/restart regression tests; it did not repeat the
unchanged HTTP/WebSocket/shell integration suites. Both post-upgrade local
backup/restore and encrypted download/native validation were exercised in the
real service environments.

Invalid-state cases include overflow lengths, truncation, quotas, orphaned
private ownership, strict tails, a missing migrated checkpoint with stale
legacy data, unknown migration markers, an empty production directory and the
full 32 MiB legitimate content memory budget. No synthetic accounts or files
were created in production.

## Existing work preserved

The original `/home/micu/webos` checkout remains on its original `main` commit
with all 16 modified tracked files and 8 untracked game/application source files
unchanged. Its tracked patch and every untracked source were compared with the
pre-work backup. Implementation used the isolated
`security/recovery-20261202` worktree.

The original WIP patch, base commit and source archive were also encrypted to
`gdrive-vps-crypt:apps/webos/source-wip/20261202T173814Z`. Cryptcheck and
byte-for-byte download verification passed. That backup contains only the
selected source work, without rclone credentials or recovery keys.

The next scoped stage is HTTP/WebSocket and account-concurrency hardening,
followed by desktop/mobile UX and the separately preserved games work. See
`SECURITY_AUDIT.md` and `ROADMAP.md`; this release does not claim that all
security or product work is complete.
