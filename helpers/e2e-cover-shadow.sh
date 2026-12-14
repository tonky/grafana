#!/usr/bin/env bash
# Lever 1 E2E Coverage TIA — Phase 0/1 Shadow Collector (Go -cover + isolated boot & per-spec flush).
#
# Usage:
#   helpers/e2e-cover-shadow.sh --out <shadow-map.json> [--rebuild] <spec1> [spec2...]
#
# Soundness guarantees (impl/e2e-coverage-tia.md):
#   1. Dedicated GOCOVERDIR + 1 isolated grafana-server process per spec (PLAYWRIGHT_WORKERS=1).
#   2. Captures a boot-only coverage snapshot immediately after /api/health turns ready and
#      unions it into every spec's footprint.
#   3. Graceful SIGTERM + wait so Go runtime/coverage flushes covcounters.* before covdata parse.
set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/.." || exit 1

out_path=""
rebuild=0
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
        --coverpkg)
            coverpkg="$2"
            shift 2
            ;;
        *)
            arg="${1#./}"
            case "${arg}" in
                e2e-playwright/*) specs+=("${arg}") ;;
                *) specs+=("e2e-playwright/${arg}") ;;
            esac
            shift
            ;;
    esac
done

if [[ -z "${out_path}" || ${#specs[@]} -eq 0 ]]; then
    echo "usage: helpers/e2e-cover-shadow.sh --out <shadow-map.json> [--rebuild] <spec1> [spec2...]" >&2
    exit 2
fi

work="$(mktemp -d "${TMPDIR:-/tmp}/grafana-e2e-cover.XXXXXX")"
trap 'rm -rf "${work}" || true' EXIT

goos="$(go env GOOS)"
goarch="$(go env GOARCH)"
cover_bin="./bin/${goos}/${goarch}/grafana-cover"

if [[ "${rebuild}" -eq 1 || ! -x "${cover_bin}" ]]; then
    t0="$(date +%s)"
    echo "[e2e-cover-shadow] building instrumented grafana-cover (-cover -coverpkg=${coverpkg})..." >&2
    mkdir -p "$(dirname "${cover_bin}")"
    go build -buildvcs=false -trimpath -cover -coverpkg="${coverpkg}" -o "${cover_bin}" ./pkg/cmd/grafana
    t1="$(date +%s)"
    sz="$(wc -c < "${cover_bin}" | tr -d ' ')"
    echo "[e2e-cover-shadow] built ${cover_bin} in $((t1 - t0))s (${sz} bytes)" >&2
fi

allocate_port() {
    node -e 'const s = require("net").createServer(); s.listen(0, "127.0.0.1", () => { console.log(s.address().port); s.close(); });'
}

run_isolated_server() {
    local label="$1"
    local covdir="$2"
    local port="$3"
    local rundir="${work}/rundir-${label}"
    mkdir -p "${covdir}" "${rundir}/bin/${goos}/${goarch}" "${rundir}/conf" \
        "${rundir}/data/plugins" "${rundir}/provisioning/datasources" \
        "${rundir}/provisioning/dashboards" "${rundir}/provisioning/alerting" \
        "${rundir}/provisioning/plugins"

    cp "${cover_bin}" "${rundir}/bin/${goos}/${goarch}/grafana"
    ln -s "$(realpath ./public)" "${rundir}/public"
    cp ./scripts/grafana-server/custom.ini "${rundir}/conf/custom.ini"
    cp ./conf/defaults.ini "${rundir}/conf/defaults.ini"
    [[ -d ./e2e-playwright/test-plugins ]] && ln -s "$(realpath ./e2e-playwright/test-plugins/*)" "${rundir}/data/plugins/" 2>/dev/null || true
    [[ -f ./devenv/datasources.yaml ]] && cp ./devenv/datasources.yaml "${rundir}/provisioning/datasources/"
    [[ -f ./devenv/dashboards.yaml ]] && cp ./devenv/dashboards.yaml "${rundir}/provisioning/dashboards/"
    [[ -f ./devenv/alert_rules.yaml ]] && cp ./devenv/alert_rules.yaml "${rundir}/provisioning/alerting/"
    [[ -f ./devenv/plugins.yaml ]] && cp ./devenv/plugins.yaml "${rundir}/provisioning/plugins/"

    GOCOVERDIR="${covdir}" \
        GF_SERVER_HTTP_PORT="${port}" \
        GF_SERVER_ROOT_URL="http://127.0.0.1:${port}/" \
        "${rundir}/bin/${goos}/${goarch}/grafana" server \
        --homepath="${rundir}" \
        --pidfile="${rundir}/pid" \
        "cfg:server.http_port=${port}" \
        >"${work}/server-${label}.log" 2>&1 &
    local pid=$!

    local deadline=$(( $(date +%s) + 90 ))
    while [[ "$(date +%s)" -lt "${deadline}" ]]; do
        if ! kill -0 "${pid}" 2>/dev/null; then
            echo "[e2e-cover-shadow] server ${label} exited early" >&2
            tail -n 40 "${work}/server-${label}.log" >&2 || true
            return 1
        fi
        if curl -fsS --connect-timeout 2 --max-time 2 "http://127.0.0.1:${port}/api/health" >/dev/null 2>&1; then
            echo "${pid}"
            return 0
        fi
        sleep 1
    done
    kill -TERM "${pid}" 2>/dev/null || true
    echo "[e2e-cover-shadow] server ${label} health timeout" >&2
    return 1
}

stop_and_flush_server() {
    local pid="$1"
    kill -TERM "${pid}" 2>/dev/null || true
    local i
    for i in $(seq 1 20); do
        kill -0 "${pid}" 2>/dev/null || break
        sleep 1
    done
    if kill -0 "${pid}" 2>/dev/null; then
        kill -KILL "${pid}" 2>/dev/null || true
    fi
    wait "${pid}" 2>/dev/null || true
}

# 1. Capture boot-only coverage snapshot
boot_cov="${work}/cov-boot"
boot_port="$(allocate_port)"
echo "[e2e-cover-shadow] capturing boot snapshot on port ${boot_port}..." >&2
boot_pid="$(run_isolated_server boot "${boot_cov}" "${boot_port}")"
stop_and_flush_server "${boot_pid}"
boot_json="${work}/boot.json"
go tool covdata textfmt -i="${boot_cov}" -o="${work}/boot.cov.txt"
python3 helpers/e2e-cover-shadow.py parse --input "${work}/boot.cov.txt" >"${boot_json}"

# 2. Record each spec in isolation (1 worker, dedicated server + GOCOVERDIR)
spec_jsons=()
idx=0
for spec in "${specs[@]}"; do
    idx=$((idx + 1))
    scov="${work}/cov-spec-${idx}"
    sport="$(allocate_port)"
    t0="$(date +%s)"
    echo "[e2e-cover-shadow] [${idx}/${#specs[@]}] recording ${spec} on port ${sport}..." >&2
    spid="$(run_isolated_server "spec-${idx}" "${scov}" "${sport}")"
    rc=0
    GRAFANA_URL="http://127.0.0.1:${sport}" PLAYWRIGHT_WORKERS=1 \
        node_modules/.bin/playwright test --workers=1 "${spec}" || rc=$?
    stop_and_flush_server "${spid}"
    t1="$(date +%s)"
    sgo="${work}/spec-${idx}.go.json"
    go tool covdata textfmt -i="${scov}" -o="${work}/spec-${idx}.cov.txt"
    python3 helpers/e2e-cover-shadow.py parse --input "${work}/spec-${idx}.cov.txt" >"${sgo}"
    srec="${work}/spec-${idx}.json"
    python3 - "${spec}" "${sgo}" "$((t1 - t0))" "${rc}" "${srec}" <<'PY'
import json, sys
spec, go_p, dur, rc, out_p = sys.argv[1:]
rec = {
    "spec_id": spec,
    "go_files": json.loads(open(go_p).read()),
    "js_files": [],
    "duration_s": int(dur),
    "status": "ok" if int(rc) == 0 else f"exit_{rc}",
}
open(out_p, "w").write(json.dumps(rec))
PY
    spec_jsons+=("${srec}")
done

rev="$(git rev-parse HEAD 2>/dev/null || echo unknown)"
python3 helpers/e2e-cover-shadow.py merge \
    --revision "${rev}" \
    --coverpkg "${coverpkg}" \
    --boot-json "${boot_json}" \
    --output "${out_path}" \
    "${spec_jsons[@]}"
