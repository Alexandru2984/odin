#!/usr/bin/env bash
set -euo pipefail

if [[ "$(id -u)" -ne 0 ]]; then
  echo "run the restore drill as root" >&2
  exit 1
fi
command -v setpriv >/dev/null || { echo "setpriv is required" >&2; exit 1; }

archive="${1:-}"
if [[ -z "${archive}" || "${archive}" != /* || ! -f "${archive}" ]]; then
  echo "usage: $0 /absolute/path/to/webos_TIMESTAMP.tar.gz" >&2
  exit 1
fi
if [[ -f "${archive}.sha256" ]]; then
  (
    cd "$(dirname "${archive}")"
    sha256sum --check --status "$(basename "${archive}.sha256")"
  )
  echo "backup_checksum=passed"
fi

mapfile -t entries < <(tar -tzf "${archive}")
[[ ${#entries[@]} -ge 1 && ${#entries[@]} -le 2 ]]
[[ "$(printf '%s\n' "${entries[@]}" | sort -u | wc -l)" -eq "${#entries[@]}" ]]
for entry in "${entries[@]}"; do
  [[ "${entry}" == vfs.db || "${entry}" == users.db ]] || {
    echo "unexpected backup member" >&2
    exit 1
  }
done
printf '%s\n' "${entries[@]}" | grep -Fxq vfs.db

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

tar -xzf "${archive}" --no-same-owner --no-same-permissions -C "${work}"
if find "${work}" -mindepth 1 \( -type l -o -type d \) -print -quit | grep -q .; then
  echo "backup contains a non-regular member" >&2
  exit 1
fi
[[ "$(head -c 9 "${work}/vfs.db")" == WEBOSVFS1 ]]
if [[ -f "${work}/users.db" ]]; then
  [[ "$(head -c 9 "${work}/users.db")" == WEBOSUSR1 ]]
fi

port="${WEBOS_RESTORE_PORT:-47891}"
[[ "${port}" =~ ^[0-9]{4,5}$ && "${port}" -le 65535 ]]
if ss -ltnH "sport = :${port}" | grep -q .; then
  echo "restore probe port is already in use" >&2
  exit 1
fi

chown -R webos:webos "${work}"
(
  cd /opt/webos/current
  exec setpriv --reuid=webos --regid=webos --init-groups env \
    WEBOS_PORT="${port}" \
    WEBOS_BIND=127.0.0.1 \
    WEBOS_DATA_DIR="${work}" \
    WEBOS_ALLOWED_ORIGINS=https://restore.invalid \
    ./webos_server
) >"${work}/restore.log" 2>&1 &
server_pid=$!

for _ in {1..80}; do
  curl -fsS --max-time 2 "http://127.0.0.1:${port}/healthz" >/dev/null 2>&1 && break
  sleep 0.25
done
curl -fsS --max-time 2 "http://127.0.0.1:${port}/healthz" >/dev/null
grep -q '^restored VFS:' "${work}/restore.log"
metrics="$(curl -fsS --max-time 2 "http://127.0.0.1:${port}/metrics")"
entries_count="$(awk '$1=="webos_vfs_entries" {print $2}' <<<"${metrics}")"
bytes_count="$(awk '$1=="webos_vfs_bytes" {print $2}' <<<"${metrics}")"
accounts_count="$(awk '$1=="webos_accounts" {print $2}' <<<"${metrics}")"
[[ "${entries_count}" =~ ^[0-9]+$ && "${bytes_count}" =~ ^[0-9]+$ && "${accounts_count}" =~ ^[0-9]+$ ]]

kill -TERM "${server_pid}"
wait "${server_pid}"
server_pid=""
grep -q '^shutdown: state flushed$' "${work}/restore.log"
printf 'backup_restore=passed entries=%s bytes=%s accounts=%s\n' \
  "${entries_count}" "${bytes_count}" "${accounts_count}"
