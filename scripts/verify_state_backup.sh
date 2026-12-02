#!/usr/bin/env bash
set -euo pipefail

if [[ "$(id -u)" -ne 0 ]]; then
  echo "run the restore drill as root" >&2
  exit 1
fi
command -v setpriv >/dev/null || { echo "setpriv is required" >&2; exit 1; }
script_dir="$(cd "$(dirname "$0")" && pwd)"
binary="${WEBOS_RESTORE_BINARY:-/opt/webos/current/webos_server}"
archive="${1:-}"
if [[ -z "${archive}" || "${archive}" != /* ]]; then
  echo "usage: $0 /absolute/path/to/webos_TIMESTAMP.tar.gz" >&2
  exit 1
fi

umask 077
work="$(mktemp -d /tmp/webos-restore.XXXXXX)"
server_pid=""
cleanup() {
  if [[ -n "${server_pid}" ]]; then
    kill -TERM "${server_pid}" >/dev/null 2>&1 || true
    wait "${server_pid}" >/dev/null 2>&1 || true
  fi
  rm -rf -- "${work}"
}
trap cleanup EXIT
mkdir "${work}/data"
expected="$(python3 "${script_dir}/state_archive.py" extract "${archive}" "${work}/data")"
echo "backup_checksum=passed archive_structure=passed"
chown -R webos:webos "${work}"
setpriv --reuid=webos --regid=webos --init-groups env \
  WEBOS_DATA_DIR="${work}/data" WEBOS_VALIDATE_STATE=1 "${binary}"

port="${WEBOS_RESTORE_PORT:-47891}"
[[ "${port}" =~ ^[0-9]{4,5}$ && "${port}" -le 65535 ]]
if ss -ltnH "sport = :${port}" | grep -q .; then
  echo "restore probe port is already in use" >&2
  exit 1
fi
(
  cd "$(dirname "${binary}")"
  exec setpriv --reuid=webos --regid=webos --init-groups env \
    WEBOS_PORT="${port}" WEBOS_BIND=127.0.0.1 \
    WEBOS_DATA_DIR="${work}/data" WEBOS_VALIDATE_STATE=0 \
    WEBOS_ALLOWED_ORIGINS=https://restore.invalid "${binary}"
) >"${work}/restore.log" 2>&1 &
server_pid=$!
for _ in {1..80}; do
  kill -0 "${server_pid}" || { cat "${work}/restore.log" >&2; exit 1; }
  curl -fsS --max-time 2 "http://127.0.0.1:${port}/healthz" >/dev/null 2>&1 && break
  sleep 0.25
done
curl -fsS --max-time 2 "http://127.0.0.1:${port}/healthz" >/dev/null
kill -TERM "${server_pid}"
wait "${server_pid}"
server_pid=""
grep -q '^shutdown: state flushed$' "${work}/restore.log"
actual="$(python3 "${script_dir}/state_archive.py" summary "${work}/data")"
[[ "${actual}" == "${expected}" ]] || { echo "restored state differs from archive" >&2; exit 1; }
printf 'backup_restore=passed semantic_identity=passed state=%s\n' "${actual}"
