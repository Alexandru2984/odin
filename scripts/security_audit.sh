#!/usr/bin/env bash
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
cd "${root}"

shellcheck scripts/*.sh
python3 -m py_compile tests/*.py scripts/*.py

if rg -n '^\s*User=micu$|/home/micu/webos|^\s*sub_filter(?:_once)?\s' deploy; then
  echo "unsafe production identity/path/script injection remains" >&2
  exit 1
fi

for directive in \
  'User=webos' \
  'Environment=WEBOS_REQUIRE_STATE=1' \
  'ProtectHome=tmpfs' \
  'ProtectSystem=strict' \
  'IPAddressDeny=any' \
  'IPAddressAllow=localhost' \
  'CapabilityBoundingSet=' \
  'MemoryDenyWriteExecute=yes'; do
  grep -Fqx "${directive}" deploy/webos.service
done

for directive in \
  'User=webos-backup' \
  'Group=webos' \
  'PrivateNetwork=true' \
  'ProtectHome=tmpfs' \
  'ProtectSystem=strict' \
  'IPAddressDeny=any' \
  'CapabilityBoundingSet='; do
  grep -Fqx "${directive}" deploy/webos-backup.service
done

for directive in \
  'User=webos-backup' \
  'Group=webos-backup' \
  'ProtectSystem=strict' \
  'BindReadOnlyPaths=/var/backups/webos:/run/webos-offsite/backups' \
  'InaccessiblePaths=/var/lib/webos -/run/webos -/run/docker.sock -/run/containerd' \
  'CapabilityBoundingSet='; do
  grep -Fqx "${directive}" deploy/webos-offsite.service
done

grep -Fq "script-src 'self';" deploy/security-headers-webos.conf
if rg -n 'analytics\.micutu\.com|cloudflareinsights\.com' deploy; then
  echo "third-party analytics origin remains in the production boundary" >&2
  exit 1
fi

echo "security_audit=passed"
