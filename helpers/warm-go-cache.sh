#!/usr/bin/env bash
# Warms a self-hosted runner's shared Go module and build caches (/cache/repo/go/{mod,build})
# using the exact toolchain and flags as helpers/go-test.sh (-vet=off -short).
set -euo pipefail

host_label="${1:-$(hostname -s)}"
enve_bin="${2:?usage: warm-go-cache.sh <host-label> <enve-bin>}"
cache_root="${ENACT_HOST_CACHE:-/cache}"

export GOMODCACHE="${cache_root}/repo/go/mod"
export GOCACHE="${cache_root}/repo/go/build"
mkdir -p "${GOMODCACHE}" "${GOCACHE}"

echo "🔥 Warming Go caches on ${host_label} (GOMODCACHE=${GOMODCACHE}, GOCACHE=${GOCACHE})"
du -sh "${GOMODCACHE}" "${GOCACHE}" 2>/dev/null || true
t0="$(date +%s)"

"${enve_bin}" run --locked --isolation host -f .enact/env/go -- bash -euo pipefail -c '
    _sum_files=()
    for _sf in go.work.sum go.sum; do [[ -f "${_sf}" ]] && _sum_files+=("${_sf}"); done
    _mod_hash="$(sha256sum "${_sum_files[@]}" 2>/dev/null | sha256sum | awk "{print \$1}")"
    _mod_marker="${GOMODCACHE}/.enact-mod-warm-${_mod_hash}"
    (
        flock -x 8
        if [[ ! -f "${_mod_marker}" ]]; then
            echo ">>> Warming GOMODCACHE (go mod download)..."
            go mod download && touch "${_mod_marker}"
        else
            echo ">>> GOMODCACHE already warm for ${_mod_hash:0:12}"
        fi
    ) 8>"${GOMODCACHE}/.enact-mod-download.lock"

    echo ">>> Pre-compiling backend Go test binaries into GOCACHE (go test -vet=off -short -exec=true)..."
    pkgs="$(helpers/go-packages.sh backend)"
    echo ">>> Backend packages: $(printf "%s\n" "${pkgs}" | wc -l | tr -d " ")"
    printf "%s\n" "${pkgs}" | xargs -n 128 go test -vet=off -short -exec=true
'

t1="$(date +%s)"
echo "✅ Go cache warm on ${host_label} complete in $((t1 - t0))s"
du -sh "${GOMODCACHE}" "${GOCACHE}" 2>/dev/null || true
