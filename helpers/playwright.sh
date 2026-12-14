#!/usr/bin/env bash
# Runs the Playwright E2E suite (or selected specs) from the repository root.
#
#   helpers/playwright.sh <shard index> <shard total> [target...]
#
# When all targets are under e2e-playwright/unauthenticated/ (such as the store browser
# readiness probe) or GRAFANA_E2E_SKIP_SERVER=1 is set, Playwright runs directly without
# starting grafana-server. Otherwise, if GRAFANA_URL is not already set, this helper
# launches grafana-server from what e2e:build built (helpers/e2e-build.sh, the job's
# outputs) on an ephemeral localhost port, in a run directory of its own, and waits for
# /api/health before invoking Playwright.
set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/.." || exit 1

script_start="$(date +%s)"

log_phase() {
    local phase="$1" event="$2"
    shift 2
    local now
    now="$(date +%s)"
    if [[ $# -gt 0 ]]; then
        echo "[playwright] phase=${phase} event=${event} ts=${now} elapsed_s=$((now - script_start)) $*" >&2
    else
        echo "[playwright] phase=${phase} event=${event} ts=${now} elapsed_s=$((now - script_start))" >&2
    fi
}

shard_index="${1:-1}"
shard_total="${2:-1}"
shift 2 || true

targets=()
for arg in "$@"; do
    arg="${arg#./}"
    arg="${arg#../}"
    case "${arg}" in
        e2e-playwright/*) targets+=("${arg}") ;;
        *) targets+=("e2e-playwright/${arg}") ;;
    esac
done

all_unauthenticated=0
if [[ ${#targets[@]} -gt 0 ]]; then
    all_unauthenticated=1
    for t in "${targets[@]}"; do
        if [[ "${t}" != e2e-playwright/unauthenticated/* ]]; then
            all_unauthenticated=0
            break
        fi
    done
fi

work="$(mktemp -d "${TMPDIR:-/tmp}/grafana-e2e.XXXXXX")"
TMPDIR="${work}"
export TMPDIR
# start-server's run directory (RUNDIR, relative to the repository root: it is also its
# HOME_PATH under $PWD), one per shard: its default, scripts/grafana-server/tmp, is one
# directory every shard on the host would share, each start wiping the others' server.
rundir=".enact/state/grafana-e2e/server-${shard_index}-$$"
server_pid=""
managed_server=0
built_verified=0

stop_server() {
    if [[ -f "${rundir}/pid" ]]; then
        kill "$(cat "${rundir}/pid")" 2>/dev/null || true
    fi
    if [[ -n "${server_pid}" ]]; then
        kill "${server_pid}" 2>/dev/null || true
        wait "${server_pid}" 2>/dev/null || true
        server_pid=""
    fi
    rm -rf "${rundir}" || true
}

# Keep only browser evidence and the server log, never its data, copied binaries,
# plugins or browser profiles. Each invocation owns its shard directory.
preserve_diagnostics() {
    local destination=".enact/state/diagnostics/grafana-e2e/shard-${shard_index}-$$"
    [[ -d "${work}/results" || -f "${work}/grafana-server.log" ]] || return 0
    mkdir -p "${destination}" || return
    if [[ -d "${work}/results" ]]; then
        cp -R "${work}/results" "${destination}/" || return
    fi
    if [[ -f "${work}/grafana-server.log" ]]; then
        cp "${work}/grafana-server.log" "${destination}/" || return
    fi
    echo "playwright.sh: failure diagnostics: ${destination}" >&2
}

cleanup() {
    local status=$?
    trap - EXIT
    stop_server
    if [[ "${status}" -ne 0 ]]; then
        if ! preserve_diagnostics; then
            echo "playwright.sh: could not preserve failure diagnostics" >&2
        fi
    fi
    rm -rf "${work}" || true
    exit "${status}"
}
trap cleanup EXIT

# An outer step timeout kills the helper with a signal: bash would then run the EXIT trap
# with status 0 and drop the diagnostics. Print the server log tail and exit non-zero, so
# cleanup preserves it.
on_signal() {
    local signal="$1" code="$2"
    trap - INT TERM HUP
    echo "playwright.sh: received SIG${signal}" >&2
    if [[ -f "${work}/grafana-server.log" ]]; then
        echo "playwright.sh: last 100 lines of grafana-server.log:" >&2
        tail -n 100 "${work}/grafana-server.log" >&2 || true
    fi
    exit "${code}"
}
trap 'on_signal INT 130' INT
trap 'on_signal TERM 143' TERM
trap 'on_signal HUP 129' HUP

allocate_port() {
    node -e '
        const s = require("net").createServer();
        s.listen(0, "127.0.0.1", () => {
            console.log(s.address().port);
            s.close();
        });
    '
}

# What e2e:build builds (this component's `build` job, which `test` needs): enact builds it
# once per run, or restores it in CI, before any shard starts.
require_built() {
    # data/plugins-bundled is packaged in e2e:build outputs (with catalog-plugins-data
    # caching it for e2e:build). Verify the exact host OS/arch stamp; if missed or evicted,
    # rebuild cleanly here.
    local goos goarch platform_stamp
    goos="$(go env GOOS)"
    goarch="$(go env GOARCH)"
    platform_stamp="data/plugins-bundled/.platform-${goos}-${goarch}.stamp"
    if [[ ! -f "${platform_stamp}" ]]; then
        echo "playwright.sh: data/plugins-bundled missing ${platform_stamp}; running make build-catalog-plugins-data" >&2
        make build-catalog-plugins-data
    fi
    local missing=()
    for path in bin/grafana public/build public/build-swagger/assets-manifest.json data/plugins-bundled; do
        [[ -e "${path}" ]] || missing+=("${path}")
    done
    # pnpm build also builds these standalone core plugins. Without their dist
    # metadata Grafana advertises a legacy core:plugin module the bundle lacks.
    local plugin artifact
    for plugin in azuremonitor grafana-testdata-datasource graphite; do
        for artifact in plugin.json module.js; do
            path="public/app/plugins/datasource/${plugin}/dist/${artifact}"
            [[ -f "${path}" ]] || missing+=("${path}")
        done
    done
    if [[ ${#missing[@]} -gt 0 ]]; then
        echo "playwright.sh: not built: ${missing[*]}; run e2e:build (helpers/e2e-build.sh) first" >&2
        return 1
    fi
    # start-server runs `make build-catalog-plugins-data`, whose stamp is older than the
    # Makefile and the scripts it depends on in a checkout made after the build (a restore):
    # make would download the plugins again, under every shard's running server.
    touch "${platform_stamp}"
}

# Opt-in Lever 1 E2E coverage shadow collection (dev-mode / shadow capture only).
# Runs AFTER require_built so plugins-bundled stamps and built artifacts are verified identically
# to normal playwright.sh, and writes under .enact/state/diagnostics/grafana-e2e/*/results/
# so CI's existing `Upload Telemetry` step uploads each shard's shadow map cleanly.
if [[ "${ENACT_E2E_COVER_SHADOW:-0}" == "1" && ${#targets[@]} -gt 0 ]]; then
    require_built
    exec helpers/e2e-cover-shadow.sh --use-existing-bin \
        --out ".enact/state/diagnostics/grafana-e2e/cover-shadow/results/shard-${shard_index}.json" \
        "${targets[@]}"
fi

ensure_server() {
    local port build_start build_end server_start server_end
    port="$(allocate_port)"
    if [[ "${built_verified}" -eq 0 ]]; then
        build_start="$(date +%s)"
        require_built
        build_end="$(date +%s)"
        built_verified=1
        log_phase require_built done "duration_s=$((build_end - build_start))"
    fi
    rm -rf "${rundir}"
    mkdir -p "$(dirname "${rundir}")"
    server_start="$(date +%s)"
    log_phase server_ready start "port=${port}"
    # start-server stops an image-renderer container with the host's docker: a missing socket
    # fails it at once, where an unresponsive daemon would hang the start.
    DOCKER_HOST="unix://${work}/no-docker.sock" PORT="${port}" GF_SERVER_HTTP_PORT="${port}" \
        GF_SERVER_ROOT_URL="http://127.0.0.1:${port}/" \
        RUNDIR="${rundir}" ./scripts/grafana-server/start-server >"${work}/grafana-server.log" 2>&1 &
    server_pid=$!
    local server_status ready_timeout="${ENACT_GRAFANA_READY_TIMEOUT_S:-90}"
    if [[ ! "${ready_timeout}" =~ ^[0-9]+$ ]]; then
        echo "playwright.sh: invalid ENACT_GRAFANA_READY_TIMEOUT_S=${ready_timeout}" >&2
        return 2
    fi
    # One overall deadline, and a bounded probe: a server that accepts the connection but
    # holds the response must not block the early-exit check or the timeout.
    local deadline=$((server_start + ready_timeout))
    while [[ "$(date +%s)" -lt "${deadline}" ]]; do
        if ! kill -0 "${server_pid}" 2>/dev/null; then
            server_status=0
            wait "${server_pid}" || server_status=$?
            server_pid=""
            server_end="$(date +%s)"
            log_phase server_ready exited "port=${port} status=${server_status} duration_s=$((server_end - server_start))"
            cat "${work}/grafana-server.log" >&2 || true
            echo "playwright.sh: grafana-server exited with status ${server_status} before readiness on port ${port}" >&2
            return 1
        fi
        if curl -fsS --connect-timeout 2 --max-time 2 "http://127.0.0.1:${port}/api/health" >/dev/null 2>&1; then
            server_end="$(date +%s)"
            log_phase server_ready done "port=${port} duration_s=$((server_end - server_start))"
            export GRAFANA_URL="http://127.0.0.1:${port}"
            return 0
        fi
        sleep 1
    done
    server_end="$(date +%s)"
    log_phase server_ready timeout "port=${port} timeout_s=${ready_timeout} duration_s=$((server_end - server_start))"
    cat "${work}/grafana-server.log" >&2 || true
    echo "playwright.sh: timed out waiting for grafana-server on port ${port}" >&2
    return 1
}

modules_yaml="missing"
if [[ -f node_modules/.modules.yaml ]]; then
    modules_yaml="present"
fi

# Direct invocation requires a prepared node install with all three:
#   1. ENACT_PREPARED names `node` (comma-separated token match, matching enact-core),
#   2. staged Playwright binary, package metadata, and pnpm .modules.yaml exist, and
#   3. installed @playwright/test version matches root package.json and .modules.yaml is
#      not older than package.json or pnpm-lock.yaml.
playwright_mode="pnpm-exec"
playwright_reason="unprepared"
check_direct_playwright() {
    local prepared_norm="${ENACT_PREPARED:-}"
    prepared_norm="${prepared_norm//[[:space:]]/}"
    if [[ ",${prepared_norm}," != *",node,"* ]]; then
        playwright_reason="unprepared"
        return 1
    fi
    if [[ ! -x node_modules/.bin/playwright || ! -f node_modules/@playwright/test/package.json || ! -f node_modules/.modules.yaml ]]; then
        playwright_reason="missing_artifacts"
        return 1
    fi
    if [[ ! -f package.json ]]; then
        playwright_reason="missing_package_json"
        return 1
    fi
    if [[ package.json -nt node_modules/.modules.yaml ]] || { [[ -f pnpm-lock.yaml ]] && [[ pnpm-lock.yaml -nt node_modules/.modules.yaml ]]; }; then
        playwright_reason="stale_modules_yaml"
        return 1
    fi
    local want_pw got_pw
    want_pw="$(jq -r '.devDependencies["@playwright/test"] // .dependencies["@playwright/test"] // empty' package.json 2>/dev/null || true)"
    got_pw="$(jq -r '.version // empty' node_modules/@playwright/test/package.json 2>/dev/null || true)"
    if [[ -z "${want_pw}" || -z "${got_pw}" || "${want_pw}" != "${got_pw}" ]]; then
        playwright_reason="version_mismatch"
        return 1
    fi
    playwright_reason="verified"
    return 0
}
if check_direct_playwright; then
    playwright_mode="direct"
fi
log_phase install_check done "prepared=${ENACT_PREPARED:-none} modules_yaml=${modules_yaml} mode=${playwright_mode} reason=${playwright_reason}"

if [[ -z "${GRAFANA_URL:-}" ]]; then
    if [[ "${all_unauthenticated}" -eq 1 || "${GRAFANA_E2E_SKIP_SERVER:-}" == "1" ]]; then
        export GRAFANA_URL="http://127.0.0.1:3001"
        log_phase server_ready skipped "reason=unauthenticated_or_skip_env"
    else
        managed_server=1
        ensure_server
    fi
else
    log_phase server_ready skipped "reason=external_grafana_url"
fi

live_cpus() {
    local cpus
    cpus="$(nproc 2>/dev/null || getconf _NPROCESSORS_ONLN 2>/dev/null || echo 4)"
    if [[ -r /sys/fs/cgroup/cpu.max ]]; then
        local quota period
        read -r quota period < /sys/fs/cgroup/cpu.max || true
        if [[ "${quota:-max}" != "max" && -n "${period:-}" && "${period}" -gt 0 ]]; then
            local cg_cpus=$(( (quota + period - 1) / period ))
            if [[ "${cg_cpus}" -gt 0 && "${cg_cpus}" -lt "${cpus}" ]]; then
                cpus="${cg_cpus}"
            fi
        fi
    fi
    echo "${cpus}"
}

pw_live_cpus="$(live_cpus)"
pw_reserved_cpus="${ENACT_WORKER_CPUS:-}"
pw_effective_cpus="${pw_live_cpus}"
if [[ "${pw_reserved_cpus}" =~ ^[0-9]+([.][0-9]+)?$ ]]; then
    pw_reserved_int="${pw_reserved_cpus%%.*}"
    if [[ "${pw_reserved_int}" -gt 0 && "${pw_reserved_int}" -lt "${pw_effective_cpus}" ]]; then
        pw_effective_cpus="${pw_reserved_int}"
    fi
fi

pw_workers="${PLAYWRIGHT_WORKERS:-}"
if [[ -z "${pw_workers}" ]]; then
    if [[ "${pw_effective_cpus}" -le 4 ]]; then
        if [[ -n "${ENACT_HOST_CACHE:-}" || "${RUNNER_ENVIRONMENT:-}" == "self-hosted" ]]; then
            pw_workers=1
        else
            pw_workers=2
        fi
    fi
fi

base_args=(
    test
    --grep-invert @cloud-plugins
    --reporter=list
)
if [[ -n "${pw_workers}" ]]; then
    base_args+=("--workers=${pw_workers}")
fi
if [[ ${#targets[@]} -eq 0 && "${shard_total}" -gt 1 ]]; then
    base_args+=("--shard=${shard_index}/${shard_total}")
fi
if [[ "${all_unauthenticated}" -eq 1 ]]; then
    base_args+=(--project=unauthenticated)
fi

run_playwright_cmd() {
    if [[ "${playwright_mode}" == "direct" ]]; then
        # Use the staged root Playwright binary directly so pnpm never triggers a
        # redundant workspace install when node_modules is already linked.
        PATH="${PWD}/node_modules/.bin:${PATH}" \
            NODE_OPTIONS="${NODE_OPTIONS:+$NODE_OPTIONS }-C @grafana-app/source" \
            ./node_modules/.bin/playwright "$@"
    else
        NODE_OPTIONS="${NODE_OPTIONS:+$NODE_OPTIONS }-C @grafana-app/source" \
            pnpm exec playwright "$@"
    fi
}

# Authenticated shards share one playwright/.auth/<user>.json storageState per Playwright
# invocation. Grafana's default token_rotation_interval_minutes is 10m; once a long shard
# crosses that boundary, the first worker to rotate invalidates the shared cookie for other
# contexts still loading the stale file (302 -> /login, 401 on writes). Splitting large
# authenticated target lists by both spec count and estimated case count (board 098/099)
# makes Playwright re-run its `authenticate` setup project (~42ms) before the 10m boundary
# without altering server auth config, and isolates heavy specs (e.g. 52-case accessibility).
batch_size="${GRAFANA_E2E_BATCH_SIZE:-8}"
max_cases="${GRAFANA_E2E_MAX_CASES_PER_BATCH:-45}"
if [[ ! "${batch_size}" =~ ^[0-9]+$ ]]; then
    echo "playwright.sh: invalid GRAFANA_E2E_BATCH_SIZE=${batch_size}" >&2
    exit 2
fi
if [[ ! "${max_cases}" =~ ^[0-9]+$ ]]; then
    echo "playwright.sh: invalid GRAFANA_E2E_MAX_CASES_PER_BATCH=${max_cases}" >&2
    exit 2
fi

spec_case_count_static() {
    local f="${1%%:*}"
    if [[ -f "${f}" ]]; then
        local c
        c="$(awk '/^[[:space:]]*(test|it)([.](only|fixme|skip|slow))?[[:space:]]*\(/ { n++ } END { print (n > 0 ? n : 1) }' "${f}")"
        echo "${c}"
    else
        echo 1
    fi
}

# Use `playwright test --list` (<1s, no browser launch) so dynamically generated suites
# (e.g. `.forEach` loops like 52-case accessibility.spec.ts, board 103) report exact case
# counts; fall back to static awk count if listing fails.
pw_list_file=""
if [[ "${all_unauthenticated}" -eq 0 && "${batch_size}" -gt 0 && "${max_cases}" -gt 0 && ${#targets[@]} -gt 1 ]]; then
    pw_list_candidate="${work}/playwright-list.txt"
    if run_playwright_cmd "${base_args[@]}" --list "${targets[@]}" > "${pw_list_candidate}" 2>/dev/null; then
        pw_list_file="${pw_list_candidate}"
    else
        rm -f "${pw_list_candidate}"
    fi
fi

spec_case_count() {
    local f="${1%%:*}"
    if [[ -n "${pw_list_file}" && -f "${pw_list_file}" ]]; then
        local c
        c="$(awk -v target="${f}" '
            index($0, "› " target ":") || index($0, "> " target ":") { n++ }
            END { print n + 0 }
        ' "${pw_list_file}")"
        if [[ "${c}" -gt 0 ]]; then
            echo "${c}"
            return 0
        fi
    fi
    spec_case_count_static "${f}"
}

batch_starts=()
batch_lengths=()
batch_cases_list=()
if [[ "${all_unauthenticated}" -eq 0 && "${batch_size}" -gt 0 && ${#targets[@]} -gt 1 ]]; then
    cur_start=0
    cur_len=0
    cur_cases=0
    for ((i = 0; i < ${#targets[@]}; i++)); do
        c="$(spec_case_count "${targets[$i]}")"
        if [[ "${cur_len}" -gt 0 ]] && {
            [[ "${cur_len}" -ge "${batch_size}" ]] ||
            [[ "${max_cases}" -gt 0 && $((cur_cases + c)) -gt "${max_cases}" ]]
        }; then
            batch_starts+=("${cur_start}")
            batch_lengths+=("${cur_len}")
            batch_cases_list+=("${cur_cases}")
            cur_start="${i}"
            cur_len=0
            cur_cases=0
        fi
        cur_len=$((cur_len + 1))
        cur_cases=$((cur_cases + c))
    done
    if [[ "${cur_len}" -gt 0 ]]; then
        batch_starts+=("${cur_start}")
        batch_lengths+=("${cur_len}")
        batch_cases_list+=("${cur_cases}")
    fi
fi

batch_count="${#batch_starts[@]}"
if [[ "${batch_count}" -eq 0 ]]; then
    batch_count=1
fi

pw_start="$(date +%s)"
log_phase playwright_test start "mode=${playwright_mode} shard=${shard_index}/${shard_total} targets=${#targets[@]} batches=${batch_count} auth_refreshes=${batch_count} max_cases=${max_cases} workers=${pw_workers:-config} reserved_cpus=${pw_reserved_cpus:-none} live_cpus=${pw_live_cpus} effective_cpus=${pw_effective_cpus}"
pw_rc=0
if [[ "${batch_count}" -eq 1 ]]; then
    args=("${base_args[@]}" "--output=${work}/results")
    if [[ ${#targets[@]} -gt 0 ]]; then
        args+=("${targets[@]}")
    fi
    run_playwright_cmd "${args[@]}" || pw_rc=$?
else
    for ((b = 0; b < batch_count; b++)); do
        batch_idx=$((b + 1))
        # Restart the managed grafana-server with a fresh RUNDIR before each subsequent
        # batch so dashboards/folders created by earlier batches (e.g. dashboard-new-layouts)
        # cannot leak into later suites (e.g. dashboards-suite/dashboard-restore-v1).
        if [[ "${b}" -gt 0 && "${managed_server}" -eq 1 ]]; then
            stop_server
            ensure_server
        fi
        batch_targets=("${targets[@]:batch_starts[$b]:batch_lengths[$b]}")
        batch_cases="${batch_cases_list[$b]}"
        batch_out="${work}/batch-${batch_idx}-results"
        batch_start="$(date +%s)"
        log_phase playwright_batch start "batch=${batch_idx}/${batch_count} targets=${#batch_targets[@]} cases=${batch_cases}"
        batch_rc=0
        run_playwright_cmd "${base_args[@]}" "--output=${batch_out}" "${batch_targets[@]}" || batch_rc=$?
        batch_end="$(date +%s)"
        log_phase playwright_batch done "batch=${batch_idx}/${batch_count} status=${batch_rc} cases=${batch_cases} duration_s=$((batch_end - batch_start))"
        if [[ "${batch_rc}" -ne 0 ]]; then
            if [[ "${pw_rc}" -eq 0 ]]; then
                pw_rc="${batch_rc}"
            fi
            # Preserve failing batch artifacts under ${work}/results/batch-<n> so later
            # passing batches never overwrite or discard earlier failure diagnostics.
            mkdir -p "${work}/results/batch-${batch_idx}"
            if [[ -d "${batch_out}" ]]; then
                mv "${batch_out}"/* "${work}/results/batch-${batch_idx}/" 2>/dev/null || true
                rm -rf "${batch_out}"
            fi
            if [[ -f "${work}/grafana-server.log" ]]; then
                cp "${work}/grafana-server.log" "${work}/results/batch-${batch_idx}/grafana-server.log" || true
            fi
        else
            rm -rf "${batch_out}"
        fi
    done
fi
pw_end="$(date +%s)"
log_phase playwright_test done "mode=${playwright_mode} status=${pw_rc} batches=${batch_count} auth_refreshes=${batch_count} duration_s=$((pw_end - pw_start))"
exit "${pw_rc}"
