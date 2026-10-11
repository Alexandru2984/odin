#!/usr/bin/env bash
set -euo pipefail

state_dir="${WEBOS_STATE_DIR:-/var/lib/webos}"
backup_dir="${WEBOS_BACKUP_DIR:-/var/backups/webos}"
retention_days="${WEBOS_BACKUP_RETENTION_DAYS:-30}"

if [[ ! "${retention_days}" =~ ^[1-9][0-9]{0,2}$ ]]; then
  echo "WEBOS_BACKUP_RETENTION_DAYS must be between 1 and 999" >&2
  exit 1
fi
if [[ ! -d "${state_dir}" || ! -r "${state_dir}/vfs.db" ]]; then
  echo "WebOS VFS snapshot is not readable" >&2
  exit 1
fi

files=(vfs.db)
if [[ -f "${state_dir}/users.db" ]]; then
  [[ -r "${state_dir}/users.db" ]] || { echo "WebOS user snapshot is not readable" >&2; exit 1; }
  files+=(users.db)
fi

umask 077
timestamp="$(date -u +%Y%m%dT%H%M%SZ)"
final="${backup_dir}/webos_${timestamp}.tar.gz"
checksum="${final}.sha256"
temporary="$(mktemp "${backup_dir}/.webos_${timestamp}.XXXXXX")"
checksum_temporary="${checksum}.tmp"

cleanup() {
  [[ ! -f "${temporary}" ]] || rm -f -- "${temporary}"
  [[ ! -f "${checksum_temporary}" ]] || rm -f -- "${checksum_temporary}"
}
trap cleanup EXIT

tar -czf "${temporary}" -C "${state_dir}" -- "${files[@]}"
mapfile -t archived < <(tar -tzf "${temporary}" | sort)
mapfile -t expected < <(printf '%s\n' "${files[@]}" | sort)
[[ "${archived[*]}" == "${expected[*]}" ]]
chmod 0600 "${temporary}"
mv -- "${temporary}" "${final}"
(
  cd "${backup_dir}"
  sha256sum "$(basename "${final}")" >"$(basename "${checksum_temporary}")"
)
chmod 0600 "${checksum_temporary}"
mv -- "${checksum_temporary}" "${checksum}"

find "${backup_dir}" -maxdepth 1 -type f \
  \( -name 'webos_*.tar.gz' -o -name 'webos_*.tar.gz.sha256' \) \
  -mtime "+${retention_days}" -delete

printf 'backup=%s files=%d\n' "${final}" "${#files[@]}"
