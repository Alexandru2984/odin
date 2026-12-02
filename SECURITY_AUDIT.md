# WebOS security review — 2026-12-02

## Scope and limits

This review covers the Odin persistence/restore path, backup archives, production
release/rollback controls and encrypted offsite copies. It also checked the
existing HTTP/WebSocket/authentication/browser boundary and the relationship
between the repository and deployed binary. A completed security stage does not
mean the full application or shared VPS has no vulnerabilities.

Assets include account hashes, private VFS content and ownership, shared state,
availability, release integrity, recovery keys and neighboring projects.
Relevant attackers are anonymous WebSocket clients, authenticated users attacking
other users, hostile websites, a compromised runtime, hostile archive content,
a compromised neighboring service and operator error. Root remains a trusted
administrator. Other projects and the owner's sudo policy are outside this
change; host-wide isolation and shared credentials remain distinct risks.

## Findings addressed by release 2.1

- **High — lost writes reported as success.** Previous save routines cleared
  dirty flags before I/O, ignored write failures and claimed a clean shutdown.
  Failed checkpoints now re-arm both maps, report unhealthy status, retry and
  cause nonzero shutdown when durability cannot be confirmed.
- **High — split account/VFS recovery.** Separate snapshots could restore
  ownership without its account, enabling subsequent account-name reuse to gain
  old private data. One combined checkpoint captures both maps together, and
  strict import rejects orphan owners or incomplete account records.
- **High — damaged state accepted and replaced.** The previous loader tolerated
  partial/nonnumeric records, skipped errors and could seed over invalid data.
  Strict bounded parsing validates counts, lengths, numeric fields, topology,
  canonical names/paths, permissions, credential sizes, quotas and exact tails.
  Invalid saved state stops startup before any listener or write. A durable
  migration marker refuses missing-checkpoint fallback to stale legacy files;
  production also rejects a completely empty state directory.
- **High — unsafe archive extraction.** The old root verifier extracted before
  checking member types, missed FIFO/devices and accepted absent checksums.
  Fixed-header parsing now validates the complete bounded input before any
  extraction and uses exclusive regular-file writes in a private directory.
- **High — incompatible automatic rollback.** A pre-format-2 binary cannot read
  the combined checkpoint. Releases declare their format; automatic rollback
  refuses such a downgrade after migration and retains data for forward repair.
- **Medium — inconsistent backup capture and weak restore evidence.** Backups
  capture one inode and validate that exact copy; restore compares every field
  semantically rather than merely checking that counts are nonnegative.
- **Medium — incomplete offsite recovery evidence.** The new optional offsite
  path requires an encrypted crypt remote, immutable uploads, cryptcheck,
  download, byte equality and native validation before recording success.

The deployment also carries the previously committed November fixes into the
release: credential history/process redaction, ancestor privacy enforcement,
control-string stripping, cross-connection auth/signup budgets, per-owner VFS
quotas, expired temporary-file cleanup, registered-name protection and HTML
`no-transform`/network-first service-worker behavior. They existed in repository
HEAD while the running October release did not contain them.

## Validation

The native unit suite covers write failure and retry. Private-process recovery
tests cover malformed snapshots, overflow-sized lengths, truncated/duplicate
records, missing owners/parents, quotas, checksum damage, migration, account/file
restart continuity, failed shutdown and the full 32 MiB content quota memory
budget. Archive tests cover malicious types/paths, excessive sizes/inflation,
gzip truncation, checksum substitution and preservation of existing files.
Offsite tests inject provider/cryptcheck/download failures and tampering; no
failure is allowed to replace a prior success record. Existing WebSocket,
authentication, control-string, shell, editor, metrics, fuzz and load suites
remain deployment gates. Production checks and actual recovery receipts belong
in `RELEASE_2_1.md`; test fixtures never target production state.

## Open follow-ups

1. Strict HTTP header parsing and an absolute receive deadline; reject duplicate
   sensitive headers, excess counts and malformed WebSocket upgrade/key fields.
2. Recheck account capacity after hashing; prevent stale-password login races
   and implement a deliberate active-session revocation policy.
3. Make browser/mobile interaction suites reliable deployment gates and record
   vendored xterm provenance. CI/SEO work follows the product UX stages.
4. Independent external alerts for unhealthy checkpoints, stale backups,
   offsite failures and release/configuration drift. Logs and local status are
   evidence, not delivered alerts.
5. Independently escrow encryption keys, narrow Drive credentials at provider
   level and rehearse a second-host restore. The reused account authorization
   is broader than the WebOS remote path.
6. The 60-second snapshot interval is a crash recovery window. Consider a WAL
   if the product needs per-command durability.
7. Complete the separate games/achievements WIP with persistence failure
   handling, protocol/browser integration, mobile controls and useful tests
   before merging it into the released branch.

Earlier isolation work remains in commits `505dffc`/`725b84c`: dedicated runtime
identity, root-owned immutable releases, hidden homes, no capabilities, strict
write paths and loopback ingress. These controls limit a WebOS process compromise;
they do not protect from host root or a sudo-capable neighboring service.
