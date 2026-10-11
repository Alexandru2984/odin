# WebOS security audit — 2026-10-11

## Decision

The application boundary is **YELLOW**: no open critical/high issue was found in
the reviewed service after remediation, but independent alert delivery,
encrypted off-host recovery, retention/privacy governance and vendored-browser
dependency provenance remain incomplete. The shared host remains under the
central **RED** verdict until every network/content service has left the
passwordless-sudo owner identity and the other central P0 gates are closed.

This audit covers the Odin HTTP/WebSocket/shell/VFS/authentication code, browser
assets, tests, Nginx/systemd configuration, build/deploy path, live process and
filesystem boundary, state continuity, backup and isolated restore behavior. It
does not claim provider-side Cloudflare settings, off-host recovery or alert
delivery that was not independently observed.

## Threat model

Protected assets are password hashes, private VFS paths, shared VFS integrity,
user-generated terminal/mail content, service availability, release integrity,
origin identity and the rest of the VPS. Entry points are the custom HTTP and
RFC 6455 parsers, WebSocket frames, 86 shell commands, scripts, glob/expansion,
file/editor operations, authentication prompts, static assets, Nginx proxy
headers, deployment inputs and backup archives.

Relevant attackers are an anonymous internet client, an authenticated or guest
participant attacking other users, a hostile website attempting cross-site
WebSocket access, a slow/malformed/load client, a compromised browser/vendor
script, a compromised neighboring VPS service and an operator mistake. Root is
an explicit trusted administrator; the owner's retained `NOPASSWD: ALL` policy
is compensated by removing network runtimes from that identity, not treated as
though it disappeared.

The current service-level blast radius is bounded to the `webos` process and
`/var/lib/webos`: the runtime has no capabilities, cannot see the checkout or
other homes, cannot write its root-owned release and can use only loopback IP.
The backup identity can group-read snapshots and write its private backup
directory, with no network namespace. A root or remaining `micu` service
compromise still defeats these controls, so host-wide isolation remains P0.

## Remediated findings

### W-01 — Critical — shared sudo-capable runtime and mutable executable

Previously, the public custom parser/shell ran as `micu` from a user-writable
checkout and shared the owner's unrestricted sudo authority. A remote memory,
parser or command-boundary failure therefore had a credible path to every
project and root.

Commits `505dffc` and `725b84c` move production to dedicated non-login `webos`
and `webos-backup` identities, root-owned manifest-verified releases, private
state/backup directories and `1.2 OK` / `0.6 SAFE` sandboxes. The runtime mount
namespace hides `/home/micu/webos`, effective capabilities are zero and the
release is not writable by `webos`. The owner sudo exception was not changed.

### W-02 — High — third-party JavaScript on a password terminal

Nginx injected Umami into the terminal page and CSP also authorized Umami and
Cloudflare analytics scripts. Code executing in that origin can observe DOM and
keyboard events, including account password entry.

Commit `71d2860` removes injection and limits `script-src` to `'self'`. The
production response contains no analytics script, CSP grants no HTTPS script
origin, all browser assets are local, and an integration test rejects future
production `sub_filter` or analytics allowlist regressions. Provider-injected
analytics are intentionally blocked by CSP even if re-enabled outside the repo.

### W-03 — Medium — originless WebSocket allowed contrary to policy

Foreign origins were denied, but a missing `Origin` returned `101`, leaving the
documented browser-only boundary fail-open for raw clients. Commit `cdf0770`
requires an exact allowlisted origin. Unit/integration/live probes now accept
the production origin and return `403` for missing and hostile origins.

### W-04 — High — non-atomic, non-reproducible deployment

The old Make target built over the path used by the live process, kept rollback
beside it and restarted without content verification. The compiler was absent,
so a fresh verified build was impossible.

The official Odin `dev-2026-09` archive was verified against its published
SHA-256 digest and installed root-owned with Ubuntu's packaged Clang linker.
Deployments now test a detached exact commit, require PIE/NX/RELRO/BIND_NOW,
create and verify a root-owned release manifest, switch atomically, run public
security probes and restore the prior release/configuration on failure. The
first rollout also successfully exercised rollback when an operator check
incorrectly tested writability as root.

### W-05 — High — no independent state backup/restore contract

State previously existed only in the checkout and there was no scheduled,
checksummed or restore-tested recovery path. Commit `725b84c` adds a no-network
backup identity, daily persistent timer, mode-`0600` archives/checksums,
retention and a hostile-archive-aware verifier. The verifier starts a private
loopback instance under `webos` and requires restore, health, metrics and clean
shutdown rather than trusting archive readability alone.

## Controls verified as effective

- HTTP request heads, headers, paths, frames, reassembly, output/input queues,
  connections, VFS entries/bytes/path depth, shell stages/commands/arguments,
  expansions, globs, scripts, jobs and password hashing concurrency are bounded.
- WebSocket masking/opcodes/fragmentation/UTF-8/close behavior, slowloris and
  idle/write deadlines, server/per-IP connection caps and application/Nginx
  rate limits have unit, socket, fuzz and legitimate-load coverage.
- Passwords use Argon2id with random salts and constant-time comparison.
  Unknown-user login performs a dummy hash, prompts mask input, credential
  command history is redacted and private VFS access avoids existence oracles.
- Browser assets are self-hosted. Static path decoding is lexical and rejects
  malformed escapes, NUL/control bytes and traversal. No dangerous HTML sink
  was found; the sole `innerHTML` assignment clears an element.
- Public metrics return `403`; the backend also returns `404` when proxy headers
  are present. Direct-origin HTTPS returns `403`, TRACE returns `405`, and the
  Cloudflare peer guard fails closed.
- Production state preserved `8` VFS entries and `137` bytes across migration
  and clean restarts. No accounts existed at rollout. Legacy binary/state were
  moved without deletion into the root-only rollback tree.
- The production backup checksum and isolated restore passed with `8` entries,
  `137` bytes and `0` accounts. The timer is enabled/active and the backup unit
  completed without warning-level journal events.

## Residual findings and required actions

### P0 — central shared-host boundary

Continue the risk-ordered migration of every remaining network/content process
from `micu`. Until that reaches zero, compromise of one legacy service can use
the retained sudo exception to bypass WebOS isolation. Do not represent the
`1.2` service score as protection from host root.

### P1 — detection and incident response

Journald contains structured reject/auth/abuse events and the release manifest
blocks modified files at restart, but no independent destination currently
alerts on service failure, manifest/config drift, unusual auth/rate events,
backup age/failure or owner/sudo activity. Install and synthetically test an
off-host alert route with a named responder, escalation window and evidence
retention. Logs are evidence, not alert delivery.

Containment is to disable the Nginx vhost, stop `webos.service`, preserve the
state/release/journal/edge evidence and revoke any affected user credentials.
Recovery must use a checksum-verified archive and the isolated verifier before
traffic is restored. A timed tabletop has not yet been recorded.

### P1 — same-host-only recovery

The new backup survives application/release corruption but not VPS destruction
or root compromise. Encrypt before transfer using a separately held key, retain
an immutable off-host copy, define RPO/RTO, alert on age/transfer/restore
failure, and execute a timed restore from the off-host artifact.

### P1 — privacy, retention and account expectations

VFS/mail content, usernames, timestamps and IP-bearing security logs can be
personal data. Publish the shared/public nature of the environment, prohibited
content, deletion/retention behavior, incident contact and provider roles;
define account/VFS/log retention and deletion jobs. If a breach risks people,
the controller must assess notification duties, including the GDPR Article 33
72-hour rule: <https://eur-lex.europa.eu/eli/reg/2016/679/oj>.

There is no MFA, password recovery or durable login session; authentication is
per live terminal connection. This can be acceptable for the low-value demo
only if users are explicitly told not to reuse passwords and no privileged
operator capability is added to ordinary accounts. Any future admin role must
introduce MFA, recovery, revocation and audit controls first.

### P2 — browser supply chain and policy tightening

The xterm.js/addon assets are vendored and self-hosted but lack a machine-
readable version/provenance/hash update record or SBOM. Record upstream version,
license and reviewed source digest, then automate advisory review. CSP still
needs `'unsafe-inline'` for dynamic terminal styles; remove it only after a
browser regression proves a nonce/hash-compatible xterm integration.

## Verification evidence

- Odin `dev-2026-09`, 37 unit tests: passed.
- Fourteen isolated integration suites covering assets, control, editor, extra
  commands, filters, fuzz, interrupt, 128-session load, metrics, pipelines,
  processes, scripts, security and shell: passed on each production release.
- ShellCheck, Python syntax, tracked production-boundary audit: passed.
- Nginx syntax and reload: passed. Public HTTP `200`; direct origin `403`;
  metrics `403`; TRACE `405`; production/missing/hostile/public WebSocket cases
  returned `101/403/403/101`.
- Runtime: `User=webos`, zero `CapEff`, checkout hidden, release manifest valid,
  `systemd-analyze security` `1.2 OK`, clean restart.
- Backup: `User=webos-backup`, no network, `0.6 SAFE`, mode-`0600` artifact and
  checksum, isolated restore passed, daily timer active.
- Production release: `725b84cf2555-20261011T120923Z`.
- Initial rollback:
  `/home/micu/backups/service-migrations/webos-20261011T120455Z`.
- Current deploy rollback:
  `/home/micu/backups/service-migrations/webos-deploy-725b84cf2555-20261011T120923Z`.
