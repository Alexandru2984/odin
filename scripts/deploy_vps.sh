#!/usr/bin/env bash
set -euo pipefail

root="${WEBOS_DEPLOY_DIR:-/home/micu/webos}"
branch="${WEBOS_DEPLOY_BRANCH:-main}"
service="${WEBOS_SERVICE:-webos.service}"
release_root="${WEBOS_RELEASE_ROOT:-/opt/webos}"
odin_bin="${WEBOS_ODIN_BIN:-/opt/odin/dev-2026-09/odin}"
lock_dir="${XDG_STATE_HOME:-${HOME}/.local/state}/webos"
lock_file="${WEBOS_DEPLOY_LOCK:-${lock_dir}/deploy.lock}"
run_tests="${WEBOS_RUN_TESTS:-true}"

cd "${root}"
install -d -m 0700 "${lock_dir}"
exec 9>"${lock_file}"
flock -n 9 || { echo "another WebOS deployment is active" >&2; exit 1; }

for command in git make curl sudo systemctl nginx sha256sum readelf python3 file; do
  command -v "${command}" >/dev/null || { echo "missing command: ${command}" >&2; exit 1; }
done
sudo -n true
./scripts/toolchain_check.sh "${odin_bin}"

[[ "${branch}" =~ ^[A-Za-z0-9._/-]+$ && "${branch}" != *..* && "${branch}" != /* ]] || {
  echo "invalid deployment branch" >&2
  exit 1
}
[[ "$(git branch --show-current)" == "${branch}" ]] || {
  echo "deployment requires branch ${branch}" >&2
  exit 1
}
[[ -z "$(git status --porcelain)" ]] || {
  echo "deployment requires a clean worktree" >&2
  git status --short >&2
  exit 1
}
id webos >/dev/null 2>&1 || { echo "missing dedicated webos identity" >&2; exit 1; }
sudo -n test -d /var/lib/webos
sudo -n test -L "${release_root}/current"

commit="$(git rev-parse --verify 'HEAD^{commit}')"
release_id="${commit:0:12}-$(date -u +%Y%m%dT%H%M%SZ)"
[[ "${release_id}" =~ ^[0-9a-f]{12}-[0-9]{8}T[0-9]{6}Z$ ]]
release="${release_root}/releases/${release_id}"
previous="$(readlink -f "${release_root}/current")"
worktree="$(mktemp -d /tmp/webos-deploy.XXXXXX)"
rollback_dir="/home/micu/backups/service-migrations/webos-deploy-${release_id}"
switched=false
configs_installed=false
service_stopped=false
backup_timer_active=false
state_preflight_passed=false

on_exit() {
  rc=$?
  set +e
  rollback_safe=true
  if [[ ${rc} -ne 0 ]] && sudo -n test -e /var/lib/webos/state-format && ! sudo -n test -f /var/lib/webos/state.db; then
    rollback_safe=false
    echo "rollback refused: migrated checkpoint is missing; recovery required" >&2
  fi
  if [[ ${rc} -ne 0 && "${service_stopped}" == true && "${state_preflight_passed}" == false ]]; then
    rollback_safe=false
    echo "state recovery preflight failed; service remains stopped and source data retained at ${rollback_dir}" >&2
  fi
  if [[ ${rc} -ne 0 && "${switched}" == true ]]; then
    sudo -n systemctl stop "${service}"
    previous_format="$(sudo -n cat "${previous}/state-format" 2>/dev/null || printf '1')"
    if { sudo -n test -e /var/lib/webos/state.db || sudo -n test -L /var/lib/webos/state.db; } && [[ "${previous_format}" != 2 ]]; then
      rollback_safe=false
      echo "rollback refused: previous binary cannot read format 2; service stopped, current release and recovery backup retained at ${rollback_dir}" >&2
    fi
  fi
  if [[ ${rc} -ne 0 && "${configs_installed}" == true && "${rollback_safe}" == true ]]; then
    echo "deployment failed; restoring production configuration" >&2
    sudo -n install -o root -g root -m 0644 "${rollback_dir}/webos.service" /etc/systemd/system/webos.service
    sudo -n install -o root -g root -m 0644 "${rollback_dir}/nginx-webos.conf" /etc/nginx/sites-available/webos
    sudo -n install -o root -g root -m 0644 "${rollback_dir}/security-headers-webos.conf" /etc/nginx/snippets/security-headers-webos.conf
    sudo -n install -o root -g root -m 0644 "${rollback_dir}/webos-rate-limit.conf" /etc/nginx/conf.d/webos-rate-limit.conf
    sudo -n systemctl daemon-reload
    sudo -n nginx -t >/dev/null 2>&1 && sudo -n systemctl reload nginx
  fi
  if [[ ${rc} -ne 0 && "${switched}" == true && "${rollback_safe}" == true ]]; then
    echo "deployment failed; restoring compatible release ${previous}" >&2
    sudo -n ln -s "${previous}" "${release_root}/.rollback-${release_id}"
    sudo -n mv -Tf "${release_root}/.rollback-${release_id}" "${release_root}/current"
  fi
  if [[ ${rc} -ne 0 && "${service_stopped}" == true && "${rollback_safe}" == true ]]; then
    sudo -n systemctl start "${service}"
  fi
  if [[ "${backup_timer_active}" == true ]]; then
    sudo -n systemctl start webos-backup.timer
  fi
  git -C "${root}" worktree remove --force "${worktree}" >/dev/null 2>&1 || true
  exit "${rc}"
}
trap on_exit EXIT

git worktree add --detach "${worktree}" "${commit}" >/dev/null
if [[ "${run_tests}" == true ]]; then
  make -C "${worktree}" ODIN="${odin_bin}" check
  make -C "${worktree}" ODIN="${odin_bin}" test
  make -C "${worktree}" ODIN="${odin_bin}" test-integration
  make -C "${worktree}" ODIN="${odin_bin}" test-recovery
else
  make -C "${worktree}" ODIN="${odin_bin}" build
fi
"${worktree}/scripts/security_audit.sh"

binary="${worktree}/bin/webos_server"
binary_info="$(file "${binary}")"
program_headers="$(readelf -lW "${binary}")"
dynamic_flags="$(readelf -dW "${binary}")"
grep -q 'pie executable' <<<"${binary_info}"
grep -q 'GNU_RELRO' <<<"${program_headers}"
grep -Eq 'GNU_STACK.*RW ' <<<"${program_headers}"
grep -q 'BIND_NOW' <<<"${dynamic_flags}"

sudo -n test ! -e "${release}"
sudo -n install -d -o root -g root -m 0755 "${release_root}/releases" "${release}"
sudo -n install -o root -g root -m 0755 "${binary}" "${release}/webos_server"
sudo -n cp -a "${worktree}/public" "${release}/public"
sudo -n install -d -o root -g root -m 0755 "${release}/scripts"
sudo -n install -o root -g root -m 0755 \
  "${worktree}/scripts/backup_state.sh" \
  "${worktree}/scripts/verify_state_backup.sh" \
  "${worktree}/scripts/state_archive.py" \
  "${worktree}/scripts/offsite.py" \
  "${worktree}/scripts/configure_offsite.py" \
  "${release}/scripts/"
sudo -n install -o root -g root -m 0644 "${worktree}/deploy/state-format" "${release}/state-format"
[[ "$(cat "${worktree}/deploy/state-format")" == 2 ]]
sudo -n chown -R root:root "${release}"
sudo -n find "${release}" -type d -exec chmod 0755 {} +
sudo -n find "${release}" -type f -exec chmod 0644 {} +
sudo -n chmod 0755 "${release}/webos_server" "${release}/scripts/"*.sh
sudo -n bash -c 'cd "$1" && find . -type f ! -name .release-manifest.sha256 -print0 | sort -z | xargs -0 sha256sum > .release-manifest.sha256' -- "${release}"
sudo -n chmod 0444 "${release}/.release-manifest.sha256"
sudo -n bash -c 'cd "$1" && sha256sum --check --strict --quiet .release-manifest.sha256' -- "${release}"

sudo -n install -d -o root -g root -m 0700 "${rollback_dir}"
sudo -n cp -a /etc/systemd/system/webos.service "${rollback_dir}/webos.service"
sudo -n cp -a /etc/nginx/sites-available/webos "${rollback_dir}/nginx-webos.conf"
sudo -n cp -a /etc/nginx/snippets/security-headers-webos.conf "${rollback_dir}/security-headers-webos.conf"
sudo -n cp -a /etc/nginx/conf.d/webos-rate-limit.conf "${rollback_dir}/webos-rate-limit.conf"

configs_installed=true
sudo -n install -o root -g root -m 0644 "${worktree}/deploy/webos.service" /etc/systemd/system/webos.service
sudo -n install -o root -g root -m 0644 "${worktree}/deploy/nginx-webos.conf" /etc/nginx/sites-available/webos
sudo -n install -o root -g root -m 0644 "${worktree}/deploy/security-headers-webos.conf" /etc/nginx/snippets/security-headers-webos.conf
sudo -n install -o root -g root -m 0644 "${worktree}/deploy/webos-rate-limit.conf" /etc/nginx/conf.d/webos-rate-limit.conf
sudo -n nginx -t
sudo -n systemctl daemon-reload

# Quiesce both writers before capturing the migration source. Preserve bytes
# and a semantic digest, then rehearse the candidate on the exact archived data.
if sudo -n systemctl is-active --quiet webos-backup.timer; then
  backup_timer_active=true
  sudo -n systemctl stop webos-backup.timer
fi
sudo -n systemctl stop webos-backup.service
sudo -n systemctl stop "${service}"
service_stopped=true
sudo -n install -d -o root -g root -m 0700 "${rollback_dir}/state-before"
state_files=()
for state_file in state.db vfs.db users.db state-format; do
  if sudo -n test -e "/var/lib/webos/${state_file}" || sudo -n test -L "/var/lib/webos/${state_file}"; then
    sudo -n cp -a -- "/var/lib/webos/${state_file}" "${rollback_dir}/state-before/"
    if [[ "${state_file}" != state-format ]]; then state_files+=("${state_file}"); fi
  fi
done
expected_state="$(sudo -n python3 "${release}/scripts/state_archive.py" summary "${rollback_dir}/state-before")"
printf '%s\n' "${expected_state}" | sudo -n tee "${rollback_dir}/state-before.json" >/dev/null
# A combined checkpoint supersedes the retained legacy files in archives too.
if sudo -n test -f "${rollback_dir}/state-before/state.db"; then
  state_files=(state.db)
fi
sudo -n tar --format=ustar -czf "${rollback_dir}/state-before.tar.gz" \
  -C "${rollback_dir}/state-before" -- "${state_files[@]}"
sudo -n bash -c 'cd "$1" && sha256sum state-before.tar.gz > state-before.tar.gz.sha256 && chmod 0600 state-before.tar.gz* state-before.json' -- "${rollback_dir}"
sudo -n env WEBOS_RESTORE_BINARY="${release}/webos_server" \
  "${release}/scripts/verify_state_backup.sh" "${rollback_dir}/state-before.tar.gz"
state_preflight_passed=true

sudo -n ln -s "${release}" "${release_root}/.next-${release_id}"
sudo -n mv -Tf "${release_root}/.next-${release_id}" "${release_root}/current"
switched=true
sudo -n systemctl reload nginx
sudo -n systemctl start "${service}"

for _ in {1..80}; do
  curl -fsS --max-time 2 http://127.0.0.1:47271/healthz >/dev/null 2>&1 && break
  sleep 0.25
done

actual_state="$(sudo -n python3 "${release}/scripts/state_archive.py" summary /var/lib/webos)"
[[ "${actual_state}" == "${expected_state}" ]] || { echo "post-migration state differs; retained backup requires investigation" >&2; exit 1; }
echo "migration_semantic_identity=passed"
cd "${worktree}"
./scripts/smoke_production.sh
sudo -n systemctl --no-pager --plain status "${service}" | sed -n '1,16p'
printf 'release=%s rollback=%s status=healthy\n' "${release_id}" "${rollback_dir}"
