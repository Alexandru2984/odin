# WebOS 2.1 recovery release — 2026-12-02

## Production receipt

- Source commit: `3348eea9d043391986de4772cb9663816ef185e4`.
- Immutable release: `/opt/webos/releases/3348eea9d043-20261202T181306Z`.
- `webos.service`: active, no automatic restarts after rollout; manifest check
  passed. The root-owned release remains separate from the owner's checkout.
- Public HTML/health: `200`; HTML includes `Cache-Control: no-cache,
  no-transform` and CSP `script-src 'self'`. Public metrics and direct-origin
  HTTPS: `403`; TRACE: `405`. Production-origin WebSocket: `101`;
  missing/foreign origins: `403`.
- Combined state: `/var/lib/webos/state.db`, `0640 webos:webos`, 574 bytes.
  State directory remains `0750`. Aggregate state stayed at 8 entries,
  137 content bytes and 0 accounts through both cutovers.
- Full semantic identity before/after migration and private restore:
  `802beaba142550ed52fe2204269d59dfc8caafd24f88127fed9e84d236484509`.
- Checkpoint health: healthy, zero checkpoint failures at verification.

## Recovery evidence

The initial quiesced legacy state, service and Nginx configuration are retained
root-only under
`/home/micu/backups/service-migrations/webos-deploy-b52987783745-20261202T180231Z`.
The final compatible-format cutover has its own recovery copy under
`/home/micu/backups/service-migrations/webos-deploy-3348eea9d043-20261202T181306Z`.
Neither operation overwrote a recovery copy with newer production state.

The local backup service completed successfully using its actual no-network
sandbox and backup identity. Its archive is
`/var/backups/webos/webos_20261202T181409813953590Z.tar.gz`, with a mandatory
SHA-256 sidecar. Checksum, bounded structure, native validation, private server
startup, health, clean shutdown and exact semantic identity all passed.

Archive SHA-256:
`ac92c96d8410f21545595ec8e321a8b11f8d70c24ec0bfbb9db072e04aa8e17a`.

The offsite service completed successfully in its actual sandbox. It uploaded
through `gdrive-vps-crypt:apps/webos/checkpoints`, ran cryptcheck, downloaded the
archive and sidecar, required exact byte equality, and natively validated the
downloaded state. Success was recorded at `2026-12-02T18:14:38.227827+00:00`;
`offsite.py --check` passed afterward. The observed job used 45.1 MiB peak memory.
The existing daily local backup timer and new daily offsite timer are enabled.
Remote deletion is disabled in this release; independent alerts and second-host
recovery remain open work.

## Validation and release sequence

All 46 native unit tests, 16 private-process persistence tests, 15 existing
integration suites, archive/offsite tests and the shell/security audit passed
in the detached `b529877` release build. The final change `3348eea` adds a
private-directory/symlink guard to archive extraction and its regression test;
its 16 archive tests and 7 offsite tests passed. Native sources are identical
between these two commits. The final deployment rebuilt the binary, reran the
security audit, rehearsed restore and semantic identity, and passed all live
probes. It did not repeat the unchanged native integration suite.

This gives 46 native tests plus 39 recovery/archive/offsite test functions and
15 integration suites. Invalid-state cases include overflow lengths, truncation,
quotas, orphaned private ownership, strict tails and the full 32 MiB legitimate
content memory budget. No synthetic accounts or files were created in production.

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
