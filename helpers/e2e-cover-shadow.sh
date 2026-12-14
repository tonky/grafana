#!/usr/bin/env bash
# Lever 1 E2E Coverage TIA — Phase 0/1 Shadow Collector (Go -cover + isolated boot & per-spec flush).
#
# Usage:
#   helpers/e2e-cover-shadow.sh --out <shadow-map.json> [--rebuild | --use-existing-bin] <spec1> [spec2...]
#
# Soundness guarantees (impl/e2e-coverage-tia.md):
#   1. Dedicated GOCOVERDIR + 1 isolated grafana-server process per spec (PLAYWRIGHT_WORKERS=1).
#   2. Captures a boot-only coverage snapshot immediately after /api/health turns ready and
#      unions it into every spec's footprint.
#   3. Graceful SIGTERM to the real grafana PID ($rundir/pid) + wait so Go runtime/coverage
#      flushes covcounters.* before `go tool covdata textfmt`.
set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/.." || exit 1

out_path=""
rebuild=0
use_existing_bin=0
coverpkg="${ENACT_E2E_COVERPKG:-./pkg/...,./apps/...}"
specs=()

while [[ $# -gt 0 ]]; do
    case "$1" in
        --out)
            out_path="$2"
            shift 2
            ;;
        --rebuild)
            rebuild=1
            shift
            ;;
        --use-existing-bin)
            use_existing_bin=1
            shift
            ;;
        --coverpkg)
            coverpkg="$2"
            shift 2
            ;;
        *)
            arg="${1#./}"
            arg="${arg#../}"
            case "${arg}" in
                e2e-playwright/*) specs+=("${arg}") ;;
                *) specs+=("e2e-playwright/${arg}") ;;
            esac
            shift
            ;;
    esac
done

if [[ -z "${out_path}" || ${#specs[@]} -eq 0 ]]; then
    echo "usage: helpers/e2e-cover-shadow.sh --out <shadow-map.json> [--rebuild|--use-existing-bin] <spec1> [spec2...]" >&2
    exit 2
fi

work="$(mktemp -d "${TMPDIR:-/tmp}/grafana-e2e-cover.XXXXXX")"
orig_bin_backup=""
cleanup() {
    if [[ -n "${orig_bin_backup}" && -f "${orig_bin_backup}" ]]; then
        mv -f "${orig_bin_backup}" ./bin/grafana 2>/dev/null || true
    fi
    rm -rf "${work}" || true
}
trap cleanup EXIT

goos="$(go env GOOS)"
goarch="$(go env GOARCH)"
cover_bin="./bin/${goos}/${goarch}/grafana-cover"

if [[ "${use_existing_bin}" -eq 1 ]]; then
    if [[ ! -x ./bin/grafana ]]; then
        echo "[e2e-cover-shadow] --use-existing-bin requested but ./bin/grafana is missing" >&2
        exit 1
    fi
    echo "[e2e-cover-shadow] using pre-built instrumented ./bin/grafana ($(wc -c < ./bin/grafana | tr -d ' ') bytes)" >&2
else
    if [[ "${rebuild}" -eq 1 || ! -x "${cover_bin}" ]]; then
        t0="$(date +%s)"
        echo "[e2e-cover-shadow] building instrumented grafana-cover (-cover -coverpkg=${coverpkg})..." >&2
        mkdir -p "$(dirname "${cover_bin}")"
        go build -buildvcs=false -cover -coverpkg="${coverpkg}" -o "${cover_bin}" ./pkg/cmd/grafana
        t1="$(date +%s)"
        sz="$(wc -c < "${cover_bin}" | tr -d ' ')"
        echo "[e2e-cover-shadow] built ${cover_bin} in $((t1 - t0))s (${sz} bytes)" >&2
    fi
    if [[ -e ./bin/grafana ]]; then
        orig_bin_backup="${work}/orig-grafana"
        cp -p ./bin/grafana "${orig_bin_backup}"
    fi
    cp -f "${cover_bin}" ./bin/grafana
fi

# Touch bundled plugins stamp if present so start-server does not re-download catalog plugins.
platform_stamp="data/plugins-bundled/.platform-${goos}-${goarch}.stamp"
[[ -f "${platform_stamp}" ]] && touch "${platform_stamp}"

allocate_port() {
    node -e 'const s = require("net").createServer(); s.listen(0, "127.0.0.1", () => { console.log(s.address().port); s.close(); });'
}

active_rundir=""
active_wrapper_pid=""

run_isolated_server() {
    local label="$1"
    local covdir="$2"
    local port="$3"
    local rundir=".enact/state/grafana-e2e/cover-${label}-$$"
    rm -rf "${rundir}"
    mkdir -p "${covdir}" "$(dirname "${rundir}")"
    active_rundir="${rundir}"

    DOCKER_HOST="unix://${work}/no-docker.sock" \
        GOCOVERDIR="${covdir}" \
        PORT="${port}" \
        GF_SERVER_HTTP_PORT="${port}" \
        GF_SERVER_ROOT_URL="http://127.0.0.1:${port}/" \
        RUNDIR="${rundir}" \
        ./scripts/grafana-server/start-server >"${work}/server-${label}.log" 2>&1 &
    active_wrapper_pid=$!

    local deadline=$(( $(date +%s) + 90 ))
    while [[ "$(date +%s)" -lt "${deadline}" ]]; do
        if ! kill -0 "${active_wrapper_pid}" 2>/dev/null; then
            echo "[e2e-cover-shadow] server ${label} exited early" >&2
            tail -n 40 "${work}/server-${label}.log" >&2 || true
            return 1
        fi
        if curl -fsS --connect-timeout 2 --max-time 2 "http://127.0.0.1:${port}/api/health" >/dev/null 2>&1; then
            return 0
        fi
        sleep 1
    done
    echo "[e2e-cover-shadow] server ${label} health timeout" >&2
    tail -n 40 "${work}/server-${label}.log" >&2 || true
    return 1
}

stop_and_flush_server() {
    local gpid=""
    if [[ -n "${active_rundir}" && -f "${active_rundir}/pid" ]]; then
        gpid="$(cat "${active_rundir}/pid" 2>/dev/null || true)"
    fi
    if [[ -n "${gpid}" ]]; then
        kill -TERM "${gpid}" 2>/dev/null || true
        local i
        for i in $(seq 1 30); do
            kill -0 "${gpid}" 2>/dev/null || break
            sleep 1
        done
        if kill -0 "${gpid}" 2>/dev/null; then
            kill -KILL "${gpid}" 2>/dev/null || true
        fi
    fi
    if [[ -n "${active_wrapper_pid}" ]]; then
        kill -TERM "${active_wrapper_pid}" 2>/dev/null || true
        wait "${active_wrapper_pid}" 2>/dev/null || true
        active_wrapper_pid=""
    fi
    [[ -n "${active_rundir}" ]] && rm -rf "${active_rundir}" || true
    active_rundir=""
}

run_playwright() {
    if [[ -x ./node_modules/.bin/playwright ]]; then
        PATH="${PWD}/node_modules/.bin:${PATH}" \
            NODE_OPTIONS="${NODE_OPTIONS:+$NODE_OPTIONS }-C @grafana-app/source" \
            ./node_modules/.bin/playwright test --reporter=list "$@"
    else
        NODE_OPTIONS="${NODE_OPTIONS:+$NODE_OPTIONS }-C @grafana-app/source" \
            pnpm exec playwright test --reporter=list "$@"
    fi
}

# 1. Capture boot-only coverage snapshot
boot_cov="${work}/cov-boot"
boot_port="$(allocate_port)"
t_boot0="$(date +%s)"
echo "[e2e-cover-shadow] capturing boot snapshot on port ${boot_port}..." >&2
run_isolated_server boot "${boot_cov}" "${boot_port}"
stop_and_flush_server
t_boot1="$(date +%s)"
boot_json="${work}/boot.json"
go tool covdata textfmt -i="${boot_cov}" -o="${work}/boot.cov.txt"
python3 helpers/e2e-cover-shadow.py parse --input "${work}/boot.cov.txt" >"${boot_json}"
boot_n="$(python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1]))))' "${boot_json}")"
echo "[e2e-cover-shadow] boot snapshot: ${boot_n} Go files in $((t_boot1 - t_boot0))s" >&2

# 2. Record each spec in isolation (1 worker, dedicated server + GOCOVERDIR)
spec_jsons=()
idx=0
overall_rc=0
for spec in "${specs[@]}"; do
    idx=$((idx + 1))
    scov="${work}/cov-spec-${idx}"
    sport="$(allocate_port)"
    t0="$(date +%s)"
    echo "[e2e-cover-shadow] [${idx}/${#specs[@]}] recording ${spec} on port ${sport}..." >&2
    run_isolated_server "spec-${idx}" "${scov}" "${sport}"
    rc=0
    pw_extra=()
    [[ "${spec}" == e2e-playwright/unauthenticated/* ]] && pw_extra+=(--project=unauthenticated)
    GRAFANA_URL="http://127.0.0.1:${sport}" PLAYWRIGHT_WORKERS=1 \
        run_playwright --workers=1 --grep-invert '@cloud-plugins' ${pw_extra[@]+"${pw_extra[@]}"} "${spec}" || rc=$?
    stop_and_flush_server
    t1="$(date +%s)"
    (( rc != 0 )) && overall_rc="${rc}"
    sgo="${work}/spec-${idx}.go.json"
    go tool covdata textfmt -i="${scov}" -o="${work}/spec-${idx}.cov.txt"
    python3 helpers/e2e-cover-shadow.py parse --input "${work}/spec-${idx}.cov.txt" >"${sgo}"
    srec="${work}/spec-${idx}.json"
    python3 - "${spec}" "${sgo}" "${boot_json}" "$((t1 - t0))" "${rc}" "${srec}" <<'PY'
import json, sys
spec, go_p, boot_p, dur, rc, out_p = sys.argv[1:]
go_files = json.loads(open(go_p).read())
boot_set = set(json.loads(open(boot_p).read()))
delta = [f for f in go_files if f not in boot_set]
rec = {
    "spec_id": spec,
    "go_files": go_files,
    "js_files": [],
    "duration_s": int(dur),
    "status": "ok" if int(rc) == 0 else f"exit_{rc}",
}
open(out_p, "w").write(json.dumps(rec))
print(f"[e2e-cover-shadow] spec={spec} go_files={len(go_files)} delta_over_boot={len(delta)} dur={dur}s rc={rc}", file=sys.stderr)
PY
    spec_jsons+=("${srec}")
done

mkdir -p "$(dirname "${out_path}")"
rev="$(git rev-parse HEAD 2>/dev/null || echo unknown)"
python3 helpers/e2e-cover-shadow.py merge \
    --revision "${rev}" \
    --coverpkg "${coverpkg}" \
    --boot-json "${boot_json}" \
    --output "${out_path}" \
    "${spec_jsons[@]}"

# The caller writes --out under .enact/state/diagnostics/grafana-e2e/cover-shadow/results/
# so CI's existing `Upload Telemetry` artifact step collects every shard JSON cleanly
# without dumping base64 to stdout.
exit "${overall_rc}"
