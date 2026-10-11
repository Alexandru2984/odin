#!/usr/bin/env bash
set -euo pipefail

odin_bin="${1:-${ODIN:-/opt/odin/dev-2026-09/odin}}"
required="${ODIN_REQUIRED_VERSION:-dev-2026-09}"

if [[ ! -x "${odin_bin}" ]]; then
  echo "missing Odin compiler: ${odin_bin}" >&2
  exit 1
fi

version="$("${odin_bin}" version)"
if [[ "${version}" != *"${required}"* ]]; then
  echo "unsupported Odin compiler; required ${required}" >&2
  exit 1
fi

printf 'toolchain=ok version=%s\n' "${required}"
