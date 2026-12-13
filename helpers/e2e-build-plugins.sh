#!/usr/bin/env bash
# Builds e2e test plugins (e2e-playwright/test-plugins/*/dist) and downloads
# bundled catalog plugins (data/plugins-bundled) for e2e:test shards.
set -euo pipefail
export pnpm_config_verify_deps_before_run=false
[[ -n "${ENACT_PNPM_STORE:-}" ]] && export pnpm_config_store_dir="${ENACT_PNPM_STORE}"
cd "$(dirname "${BASH_SOURCE[0]}")/.." || exit 1

catalog_plugins_digest() {
    local goos="$1" goarch="$2"
    {
        printf 'os=%s\narch=%s\nbuild_version=%s\n' "${goos}" "${goarch}" "${BUILD_VERSION:-}"
        cat package.json scripts/download-catalog-plugins.sh scripts/catalog-plugins-defaults
    } | python3 -c 'import hashlib, sys; print(hashlib.sha256(sys.stdin.buffer.read()).hexdigest())'
}

goos="$(uname -s | tr '[:upper:]' '[:lower:]')"
case "$(uname -m)" in
    x86_64|amd64) goarch="amd64" ;;
    aarch64|arm64) goarch="arm64" ;;
    *) goarch="$(uname -m)" ;;
esac
platform_stamp="data/plugins-bundled/.platform-${goos}-${goarch}.stamp"
digest_stamp="data/plugins-bundled/.enact-catalog-digest"
expected_digest="$(catalog_plugins_digest "${goos}" "${goarch}")"

pnpm run e2e:plugin:build &
pid_tp=$!

if [[ -f "${platform_stamp}" && -f "${digest_stamp}" && "$(cat "${digest_stamp}")" == "${expected_digest}" ]]; then
    touch "${platform_stamp}"
    pid_cat=""
else
    (
        make build-catalog-plugins-data
        printf '%s\n' "${expected_digest}" > "${digest_stamp}"
    ) &
    pid_cat=$!
fi

rc=0
wait "${pid_tp}" || rc=$?
if [[ -n "${pid_cat}" ]]; then
    wait "${pid_cat}" || rc=$?
fi
exit "${rc}"
