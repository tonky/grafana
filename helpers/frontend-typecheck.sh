#!/usr/bin/env bash
# Root frontend typecheck (`pnpm exec tsc --noEmit`) with incremental `.tsbuildinfo` caching.
#
#   helpers/frontend-typecheck.sh
#
# TypeScript stores file paths inside `.tsbuildinfo` relative to the buildinfo file's directory,
# so we always pass a repo-local path (`.enact/state/tsc/frontend.tsbuildinfo`) to `tsc`. That
# keeps the buildinfo relocatable across different runner checkout paths on the same host.
# When `ENACT_HOST_CACHE` is set and writable, we copy the cached buildinfo in before `tsc` and
# atomically persist it back via a unique `mktemp` file on success so concurrent jobs (even across
# container PID namespaces with matching `$$`) never race on the shared file. The host cache file
# is keyed by a short SHA-256 of `tsconfig.json` + `pnpm-lock.yaml` so TypeScript or compiler
# config upgrades never reuse an incompatible `.tsbuildinfo` (`326-sol`).
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

local_dir="${GRAFANA_ROOT}/.enact/state/tsc"
local_file="${local_dir}/frontend.tsbuildinfo"
mkdir -p "${local_dir}"

host_dir=""
host_file=""
if [[ -n "${ENACT_HOST_CACHE:-}" && -d "${ENACT_HOST_CACHE}" && -w "${ENACT_HOST_CACHE}" ]]; then
    cache_key=""
    if [[ -f "${GRAFANA_ROOT}/tsconfig.json" && -f "${GRAFANA_ROOT}/pnpm-lock.yaml" ]]; then
        if command -v sha256sum >/dev/null 2>&1; then
            cache_key="$(cat "${GRAFANA_ROOT}/tsconfig.json" "${GRAFANA_ROOT}/pnpm-lock.yaml" | sha256sum | awk '{print substr($1, 1, 12)}')"
        elif command -v shasum >/dev/null 2>&1; then
            cache_key="$(cat "${GRAFANA_ROOT}/tsconfig.json" "${GRAFANA_ROOT}/pnpm-lock.yaml" | shasum -a 256 | awk '{print substr($1, 1, 12)}')"
        fi
    fi
    if [[ -n "${cache_key}" ]]; then
        host_dir="${ENACT_HOST_CACHE}/repo/tsc"
        if mkdir -p "${host_dir}" 2>/dev/null; then
            host_file="${host_dir}/frontend-${cache_key}.tsbuildinfo"
            if [[ -f "${host_file}" ]]; then
                if cp -f "${host_file}" "${local_file}" 2>/dev/null; then
                    echo "⚡ tsc buildinfo cache hit (${host_file})" >&2
                else
                    rm -f "${local_file}"
                fi
            fi
        fi
    fi
fi

echo "tsc compiler: $(pnpm exec tsc --version 2>&1 | tr '\n' ' ') (bin=$(readlink "${GRAFANA_ROOT}/node_modules/.bin/tsc" 2>/dev/null || echo n/a))" >&2
pnpm exec tsc --noEmit --incremental --tsBuildInfoFile "${local_file}"

if [[ -n "${host_file}" && -f "${local_file}" ]]; then
    if tmp_file="$(mktemp "${host_dir}/frontend.tsbuildinfo.tmp.XXXXXX" 2>/dev/null)"; then
        trap 'rm -f "${tmp_file}"' EXIT
        if cp -f "${local_file}" "${tmp_file}" 2>/dev/null; then
            chmod 0644 "${tmp_file}" 2>/dev/null || true
            mv -f "${tmp_file}" "${host_file}" 2>/dev/null || rm -f "${tmp_file}"
        else
            rm -f "${tmp_file}"
        fi
    fi
    # Keep at most 4 recent keyed buildinfo files to bound host cache growth.
    old_files="$(ls -1t "${host_dir}"/frontend-*.tsbuildinfo 2>/dev/null | tail -n +5 || true)"
    if [[ -n "${old_files}" ]]; then
        while IFS= read -r old; do
            [[ -n "${old}" && "${old}" != "${host_file}" ]] && rm -f "${old}" 2>/dev/null || true
        done <<< "${old_files}"
    fi
fi
