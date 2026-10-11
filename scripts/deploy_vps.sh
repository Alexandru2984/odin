#!/usr/bin/env bash
set -euo pipefail

root="${WEBOS_DEPLOY_DIR:-/home/micu/webos}"
branch="${WEBOS_DEPLOY_BRANCH:-main}"
service="${WEBOS_SERVICE:-webos.service}"
release_root="${WEBOS_RELEASE_ROOT:-/opt/webos}"
odin_bin="${WEBOS_ODIN_BIN:-/opt/odin/dev-2026-09/odin}"
lock_file="${WEBOS_DEPLOY_LOCK:-/tmp/webos-deploy.lock}"
run_tests="${WEBOS_RUN_TESTS:-true}"

cd "${root}"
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

on_exit() {
  rc=$?
  set +e
  if [[ ${rc} -ne 0 && "${configs_installed}" == true ]]; then
    echo "deployment failed; restoring production configuration" >&2
    sudo -n install -o root -g root -m 0644 "${rollback_dir}/webos.service" /etc/systemd/system/webos.service
    sudo -n install -o root -g root -m 0644 "${rollback_dir}/nginx-webos.conf" /etc/nginx/sites-available/webos
    sudo -n install -o root -g root -m 0644 "${rollback_dir}/security-headers-webos.conf" /etc/nginx/snippets/security-headers-webos.conf
    sudo -n install -o root -g root -m 0644 "${rollback_dir}/webos-rate-limit.conf" /etc/nginx/conf.d/webos-rate-limit.conf
    sudo -n systemctl daemon-reload
    sudo -n nginx -t >/dev/null 2>&1 && sudo -n systemctl reload nginx
  fi
  if [[ ${rc} -ne 0 && "${switched}" == true ]]; then
    echo "deployment failed; restoring ${previous}" >&2
    sudo -n ln -s "${previous}" "${release_root}/.rollback-${release_id}"
    sudo -n mv -Tf "${release_root}/.rollback-${release_id}" "${release_root}/current"
    sudo -n systemctl restart "${service}"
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
else
  make -C "${worktree}" ODIN="${odin_bin}" build
  "${worktree}/scripts/security_audit.sh"
fi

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
  "${release}/scripts/"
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

sudo -n install -o root -g root -m 0644 "${worktree}/deploy/webos.service" /etc/systemd/system/webos.service
sudo -n install -o root -g root -m 0644 "${worktree}/deploy/nginx-webos.conf" /etc/nginx/sites-available/webos
sudo -n install -o root -g root -m 0644 "${worktree}/deploy/security-headers-webos.conf" /etc/nginx/snippets/security-headers-webos.conf
sudo -n install -o root -g root -m 0644 "${worktree}/deploy/webos-rate-limit.conf" /etc/nginx/conf.d/webos-rate-limit.conf
configs_installed=true
sudo -n nginx -t
sudo -n systemctl daemon-reload

sudo -n ln -s "${release}" "${release_root}/.next-${release_id}"
sudo -n mv -Tf "${release_root}/.next-${release_id}" "${release_root}/current"
switched=true
sudo -n systemctl reload nginx
sudo -n systemctl restart "${service}"

for _ in {1..80}; do
  curl -fsS --max-time 2 http://127.0.0.1:47271/healthz >/dev/null 2>&1 && break
  sleep 0.25
done

cd "${worktree}"
./scripts/smoke_production.sh
sudo -n systemctl --no-pager --plain status "${service}" | sed -n '1,16p'
printf 'release=%s rollback=%s status=healthy\n' "${release_id}" "${rollback_dir}"
