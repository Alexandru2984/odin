#!/usr/bin/env bash
set -euo pipefail

state_dir="${WEBOS_STATE_DIR:-/var/lib/webos}"
backup_dir="${WEBOS_BACKUP_DIR:-/var/backups/webos}"
retention_days="${WEBOS_BACKUP_RETENTION_DAYS:-30}"
script_dir="$(cd "$(dirname "$0")" && pwd)"
binary="${WEBOS_BACKUP_BINARY:-${script_dir}/../webos_server}"

if [[ ! "${retention_days}" =~ ^[1-9][0-9]{0,2}$ ]]; then
  echo "WEBOS_BACKUP_RETENTION_DAYS must be between 1 and 999" >&2
  exit 1
fi
[[ -d "${backup_dir}" && -x "${binary}" ]]
umask 077
exec 9>"${backup_dir}/.backup.lock"
flock -n 9 || { echo "another backup is active" >&2; exit 1; }
archive="${backup_dir}/webos_$(date -u +%Y%m%dT%H%M%S%NZ).tar.gz"
python3 "${script_dir}/state_archive.py" create "${state_dir}" "${archive}" --binary "${binary}"

# Retention runs only after a fully validated, durable archive/checksum pair.
find "${backup_dir}" -maxdepth 1 -type f \
  \( -name 'webos_*.tar.gz' -o -name 'webos_*.tar.gz.sha256' \) \
  -mtime "+${retention_days}" -delete
printf 'backup=%s format=2 validation=passed\n' "${archive}"
