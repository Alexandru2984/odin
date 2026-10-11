#!/usr/bin/env bash
set -euo pipefail

app_url="${WEBOS_APP_URL:-http://127.0.0.1:47271}"
public_url="${WEBOS_PUBLIC_URL:-https://odin.micutu.com}"
origin_ip="${WEBOS_ORIGIN_IP:-185.254.97.77}"
public_host="${public_url#https://}"
public_host="${public_host%%/*}"

[[ "$(curl -fsS --max-time 8 "${app_url}/healthz")" == $'ok' ]]

public_body="$(curl -fsS --max-time 15 "${public_url}/")"
grep -q '<title>WebOS' <<<"${public_body}"
if grep -Eq 'analytics\.micutu\.com|static\.cloudflareinsights\.com' <<<"${public_body}"; then
  echo "public HTML contains a third-party script" >&2
  exit 1
fi

headers="$(curl -fsSI --max-time 15 "${public_url}/")"
grep -qi "content-security-policy:.*script-src 'self';" <<<"${headers}"
if grep -Eqi 'content-security-policy:.*script-src[^;]*https:' <<<"${headers}"; then
  echo "CSP grants script execution to an HTTPS origin" >&2
  exit 1
fi

metrics_status="$(curl -sS -o /dev/null -w '%{http_code}' --max-time 8 "${public_url}/metrics")"
[[ "${metrics_status}" == "403" ]]
direct_status="$(curl -sS -o /dev/null -w '%{http_code}' --max-time 8 \
  --resolve "${public_host}:443:${origin_ip}" "${public_url}/")"
[[ "${direct_status}" == "403" ]]
trace_status="$(curl -sS -o /dev/null -w '%{http_code}' --max-time 8 -X TRACE "${public_url}/")"
[[ "${trace_status}" == "405" ]]

python3 scripts/ws_probe.py --host 127.0.0.1 --port 47271 \
  --origin "${public_url}" --expect 101
python3 scripts/ws_probe.py --host 127.0.0.1 --port 47271 \
  --origin https://evil.example --expect 403
python3 scripts/ws_probe.py --host 127.0.0.1 --port 47271 --expect 403
python3 scripts/ws_probe.py --host "${public_host}" --port 443 --tls \
  --origin "${public_url}" --expect 101

printf 'production_smoke=passed public=200 direct=%s metrics=%s trace=%s\n' \
  "${direct_status}" "${metrics_status}" "${trace_status}"
