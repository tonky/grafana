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
    if [[ ! -e bin/grafana && -x bin/grafana-cover ]]; then
        ln -sf grafana-cover bin/grafana
    fi
    local missing=()
    for path in bin/grafana public/build public/build-swagger/assets-manifest.json data/plugins-bundled; do
        [[ -e "${path}" ]] || missing+=("${path}")
    done
    # pnpm build also builds these standalone core plugins. Without their dist
    # metadata Grafana advertises a legacy core:plugin module the bundle lacks.
    local plugin artifact
    for plugin in grafana-testdata-datasource graphite; do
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
        GF_NEWS_NEWS_FEED_ENABLED="false" \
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

# ENACT_PLAYWRIGHT_SPECS tells helpers/playwright-enact.config.ts which specs this one
# invocation was given: Playwright does not filter the projects it adds as dependencies, so
# the config has to. An environment variable, because Playwright's workers load the config
# again without the command line.
run_playwright_cmd() {
    local arg specs="" is_list=0
    for arg in "$@"; do
        if [[ "${arg}" == e2e-playwright/* ]]; then
            specs+="${arg}"$'\n'
        elif [[ "${arg}" == "--list" ]]; then
            is_list=1
        fi
    done
    local -x ENACT_PLAYWRIGHT_SPECS="${specs}"
    local node_opts="${NODE_OPTIONS:+$NODE_OPTIONS }-C @grafana-app/source"
    local -a trace_env=()
    if [[ "${GRAFANA_E2E_TRACE_SCRIPTS:-0}" == "1" && "${is_list}" -eq 0 ]]; then
        local hook_path="${PWD}/helpers/trace-scripts-hook.cjs"
        if [[ -f "${hook_path}" ]]; then
            local trace_dir=".enact/state/diagnostics/grafana-e2e/script-trace/results"
            mkdir -p "${trace_dir}"
            node_opts="--require ${hook_path} ${node_opts}"
            trace_env=(
                "GRAFANA_E2E_TRACE_SCRIPTS_OUT=${PWD}/${trace_dir}/shard-${shard_index}-b${trace_batch_tag:-0}.jsonl"
                "GRAFANA_E2E_TRACE_REPO_ROOT=${PWD}"
            )
        fi
    fi
    if [[ "${playwright_mode}" == "direct" ]]; then
        # Use the staged root Playwright binary directly so pnpm never triggers a
        # redundant workspace install when node_modules is already linked.
        PATH="${PWD}/node_modules/.bin:${PATH}" \
            NODE_OPTIONS="${node_opts}" \
            env ${trace_env[@]+"${trace_env[@]}"} \
            ./node_modules/.bin/playwright "$@"
    else
        NODE_OPTIONS="${node_opts}" \
            env ${trace_env[@]+"${trace_env[@]}"} \
            pnpm exec playwright "$@"
    fi
}

# Opt-in incremental per-shard E2E Go-coverage recording (`enact ci e2e-cover plan-owed` + `record-delta`).
# Runs ONLY 1–2 owed specs per shard (<= 10% cap) serially against a dedicated `-cover` server with
# isolated GOCOVERDIR + explicit boot baseline, writing compact `*.e2e-cover-delta.json` artifacts
# under `.enact/state/diagnostics/grafana-e2e/cover-deltas/` (ZERO stdout base64 dumps).
# Remaining ~90% of shard specs continue through the normal batched `playwright.sh` path untouched.
is_truthy_env() {
    case "$(printf '%s' "${1:-}" | tr '[:upper:]' '[:lower:]')" in
        1|true|yes) return 0 ;;
        *) return 1 ;;
    esac
}

run_owed_cover_recording() {
    local rev coverpkg goos goarch go_ver map_path candidate
    rev=""
    if [[ "${GITHUB_EVENT_NAME:-}" == "pull_request" && -n "${GITHUB_EVENT_PATH:-}" && -f "${GITHUB_EVENT_PATH}" ]]; then
        rev="$(jq -r '.pull_request.head.sha // empty' "${GITHUB_EVENT_PATH}" 2>/dev/null || true)"
    fi
    if [[ -z "${rev}" ]]; then
        rev="${GITHUB_SHA:-$(git rev-parse HEAD 2>/dev/null || echo unknown)}"
    fi
    coverpkg="${ENACT_E2E_COVERPKG:-./pkg/...,./apps/...}"
    goos="$(go env GOOS)"
    goarch="$(go env GOARCH)"
    go_ver="$(go env GOVERSION 2>/dev/null || echo go-unknown)"

    local shard_specs_file="${work}/e2e-cover-shard-specs.txt"
    local owed_specs_file="${work}/e2e-cover-owed-specs.txt"
    local normal_specs_file="${work}/e2e-cover-normal-specs.txt"
    printf '%s\n' "${targets[@]}" > "${shard_specs_file}"

    map_path=""
    if [[ "${GITHUB_ACTIONS:-}" == "true" ]]; then
        if [[ -n "${ENACT_E2E_COVER_MAP:-}" && -f "${ENACT_E2E_COVER_MAP}" ]]; then
            map_path="${ENACT_E2E_COVER_MAP}"
        else
            local base_url="${ENACT_CACHE_PUBLIC_URL:-https://grafana-cache.tonky.dev}"
            local branch="${ENACT_E2E_COVER_BRANCH:-enact}"
            base_url="${base_url%/}"
            local ptr_file="${work}/e2e-cover-pointer.json"
            local r2_map_file="${work}/e2e-cover-r2-map.json"
            if curl -fsSL --connect-timeout 3 --max-time 10 "${base_url}/e2e-cover/v1/pointers/${branch}.json" -o "${ptr_file}" 2>/dev/null; then
                local map_key expected_digest actual_digest
                map_key="$(jq -r '.map_key // empty' "${ptr_file}" 2>/dev/null || true)"
                expected_digest="$(jq -r '.map_digest // empty' "${ptr_file}" 2>/dev/null || true)"
                if [[ -n "${map_key}" && -n "${expected_digest}" ]] && curl -fsSL --connect-timeout 3 --max-time 20 "${base_url}/${map_key#/}" -o "${r2_map_file}" 2>/dev/null; then
                    actual_digest="$(sha256sum "${r2_map_file}" | awk '{print $1}')"
                    if [[ "${actual_digest}" == "${expected_digest}" ]]; then
                        map_path="${r2_map_file}"
                    else
                        echo "playwright.sh: [e2e-cover] R2 map SHA-256 mismatch (got=${actual_digest} want=${expected_digest}); treating as cold" >&2
                        rm -f "${r2_map_file}"
                    fi
                fi
            fi
        fi
    else
        for candidate in \
            "${ENACT_E2E_COVER_MAP:-}" \
            ".enact/state/e2e-cover/map.json" \
            "${HOME}/.cache/enact-lab/grafana-e2e-cover-map.json"
        do
            if [[ -n "${candidate}" && -f "${candidate}" ]]; then
                map_path="${candidate}"
                break
            fi
        done
    fi

    local plan_cmd=(
        enact ci e2e-cover plan-owed
        --shard-specs-file "${shard_specs_file}"
        --expected-coverpkg "${coverpkg}"
        --expected-build-identity "${goos}-${goarch}-${go_ver}"
        --max-fraction "${ENACT_E2E_COVER_MAX_FRACTION:-0.10}"
        --max-per-shard "${ENACT_E2E_COVER_MAX_PER_SHARD:-2}"
        --owed-out "${owed_specs_file}"
        --normal-out "${normal_specs_file}"
    )
    if [[ -n "${map_path}" ]]; then
        plan_cmd+=(--map "${map_path}")
    fi

    if ! "${plan_cmd[@]}"; then
        echo "playwright.sh: [e2e-cover] plan-owed failed; continuing with normal execution" >&2
        return 0
    fi

    local owed_specs=()
    local line
    while IFS= read -r line; do
        [[ -n "${line}" ]] && owed_specs+=("${line}")
    done < "${owed_specs_file}"

    if [[ ${#owed_specs[@]} -eq 0 ]]; then
        log_phase e2e_cover_record skipped "reason=no_owed_specs"
        return 0
    fi

    if [[ "${built_verified}" -eq 0 ]]; then
        require_built
        built_verified=1
    fi

    # Reuse pre-built `./bin/grafana-cover` from `backend:build` outputs (0s extra cost per shard),
    # falling back to building it locally with exact Makefile ldflags only if absent.
    local cover_bin="./bin/grafana-cover"
    if [[ ! -x "${cover_bin}" ]]; then
        cover_bin="./bin/${goos}/${goarch}/grafana-cover"
        if [[ ! -x "${cover_bin}" ]]; then
            local b0 b1
            b0="$(date +%s)"
            log_phase e2e_cover_build start "coverpkg=${coverpkg}"
            helpers/e2e-build-cover.sh "${cover_bin}"
            b1="$(date +%s)"
            log_phase e2e_cover_build done "duration_s=$((b1 - b0))"
        fi
    else
        log_phase e2e_cover_build skipped "reason=prebuilt_backend_output"
    fi

    local orig_bin_backup="${work}/orig-grafana-bin"
    local swapped_cover_bin=0
    if [[ ! ./bin/grafana -ef "${cover_bin}" ]]; then
        cp -p ./bin/grafana "${orig_bin_backup}"
        swapped_cover_bin=1
    fi
    restore_normal_bin() {
        if [[ "${swapped_cover_bin}" -eq 1 && -f "${orig_bin_backup}" ]]; then
            mv -f "${orig_bin_backup}" ./bin/grafana 2>/dev/null || true
        fi
    }

    local cover_rundir="" cover_wrapper_pid=""
    start_cover_server() {
        local label="$1" covdir="$2" port="$3"
        cover_rundir=".enact/state/grafana-e2e/cover-${shard_index}-${label}-$$"
        rm -rf "${cover_rundir}"
        mkdir -p "${covdir}" "$(dirname "${cover_rundir}")"
        DOCKER_HOST="unix://${work}/no-docker.sock" \
            GOCOVERDIR="${covdir}" \
            PORT="${port}" \
            GF_SERVER_HTTP_PORT="${port}" \
            GF_SERVER_ROOT_URL="http://127.0.0.1:${port}/" \
            GF_NEWS_NEWS_FEED_ENABLED="false" \
            RUNDIR="${cover_rundir}" \
            ./scripts/grafana-server/start-server >"${work}/cover-server-${label}.log" 2>&1 &
        cover_wrapper_pid=$!
        local deadline=$(( $(date +%s) + ${ENACT_GRAFANA_READY_TIMEOUT_S:-90} ))
        while [[ "$(date +%s)" -lt "${deadline}" ]]; do
            if ! kill -0 "${cover_wrapper_pid}" 2>/dev/null; then
                tail -n 40 "${work}/cover-server-${label}.log" >&2 || true
                return 1
            fi
            if curl -fsS --connect-timeout 2 --max-time 2 "http://127.0.0.1:${port}/api/health" >/dev/null 2>&1; then
                return 0
            fi
            sleep 1
        done
        tail -n 40 "${work}/cover-server-${label}.log" >&2 || true
        return 1
    }

    stop_and_flush_cover_server() {
        local gpid=""
        if [[ -n "${cover_rundir}" && -f "${cover_rundir}/pid" ]]; then
            gpid="$(cat "${cover_rundir}/pid" 2>/dev/null || true)"
        fi
        if [[ -n "${gpid}" ]]; then
            kill -TERM "${gpid}" 2>/dev/null || true
            local i
            for i in $(seq 1 30); do
                kill -0 "${gpid}" 2>/dev/null || break
                sleep 1
            done
            kill -0 "${gpid}" 2>/dev/null && kill -KILL "${gpid}" 2>/dev/null || true
        fi
        if [[ -n "${cover_wrapper_pid}" ]]; then
            kill -TERM "${cover_wrapper_pid}" 2>/dev/null || true
            wait "${cover_wrapper_pid}" 2>/dev/null || true
            cover_wrapper_pid=""
        fi
        [[ -n "${cover_rundir}" ]] && rm -rf "${cover_rundir}" || true
        cover_rundir=""
    }

    if [[ "${swapped_cover_bin}" -eq 1 ]]; then
        cp -f "${cover_bin}" ./bin/grafana
    fi

    # 1. Capture explicit boot-only baseline GOCOVERDIR.
    local boot_cov="${work}/e2e-cover-boot"
    local boot_port
    boot_port="$(allocate_port)"
    log_phase e2e_cover_boot start "port=${boot_port}"
    if ! start_cover_server boot "${boot_cov}" "${boot_port}"; then
        stop_and_flush_cover_server
        restore_normal_bin
        echo "playwright.sh: [e2e-cover] boot server failed to start" >&2
        return 1
    fi
    stop_and_flush_cover_server
    log_phase e2e_cover_boot done

    # 2. Run each owed spec serially with isolated GOCOVERDIR + record-delta.
    local delta_dir=".enact/state/diagnostics/grafana-e2e/cover-deltas"
    mkdir -p "${delta_dir}"
    local idx=0 spec scov sport s0 s1 s_rc s_status delta_out
    owed_rc=0
    for spec in "${owed_specs[@]}"; do
        idx=$((idx + 1))
        scov="${work}/e2e-cover-spec-${idx}"
        sport="$(allocate_port)"
        s0="$(date +%s)"
        log_phase e2e_cover_spec start "idx=${idx}/${#owed_specs[@]} spec=${spec} port=${sport}"
        if ! start_cover_server "spec-${idx}" "${scov}" "${sport}"; then
            stop_and_flush_cover_server
            restore_normal_bin
            return 1
        fi
        s_rc=0
        local cover_pw_cfg=()
        [[ -f helpers/playwright-enact.config.ts ]] && cover_pw_cfg=(--config helpers/playwright-enact.config.ts)
        GRAFANA_URL="http://127.0.0.1:${sport}" PLAYWRIGHT_WORKERS=1 \
            run_playwright_cmd test ${cover_pw_cfg[@]+"${cover_pw_cfg[@]}"} --grep-invert @cloud-plugins --reporter=list --workers=1 \
                "--output=${work}/owed-${idx}-results" "${spec}" || s_rc=$?
        stop_and_flush_cover_server
        s1="$(date +%s)"
        if [[ "${s_rc}" -eq 0 ]]; then
            s_status="ok"
            rm -rf "${work}/owed-${idx}-results"
        else
            s_status="exit_${s_rc}"
            (( owed_rc == 0 )) && owed_rc="${s_rc}"
            mkdir -p "${work}/results/owed-${idx}"
            if [[ -d "${work}/owed-${idx}-results" ]]; then
                mv "${work}/owed-${idx}-results"/* "${work}/results/owed-${idx}/" 2>/dev/null || true
                rm -rf "${work}/owed-${idx}-results"
            fi
        fi
        delta_out="${delta_dir}/shard-${shard_index}-spec-${idx}.e2e-cover-delta.json"
        enact ci e2e-cover record-delta \
            --cov-dir "${scov}" \
            --boot-cov-dir "${boot_cov}" \
            --spec "${spec}" \
            --out "${delta_out}" \
            --module-prefix "github.com/grafana/grafana/" \
            --revision "${rev}" \
            --coverpkg "${coverpkg}" \
            --build-identity "${goos}-${goarch}-${go_ver}" \
            --shard-id "shard-${shard_index}-of-${shard_total}" \
            --producing-job "${GITHUB_JOB:-e2e:test}" \
            --run-id "${GITHUB_RUN_ID:-0}" \
            --run-attempt "${GITHUB_RUN_ATTEMPT:-1}" \
            --duration-s "$((s1 - s0))" \
            --status "${s_status}" || echo "playwright.sh: [e2e-cover] record-delta failed for ${spec}" >&2
        log_phase e2e_cover_spec done "idx=${idx}/${#owed_specs[@]} spec=${spec} status=${s_status} duration_s=$((s1 - s0))"
    done

    restore_normal_bin

    # 3. Replace targets with remaining normal specs (zero `-cover` overhead).
    targets=()
    while IFS= read -r line; do
        [[ -n "${line}" ]] && targets+=("${line}")
    done < "${normal_specs_file}"
    if [[ ${#targets[@]} -eq 0 ]]; then
        exit "${owed_rc}"
    fi
}

owed_rc=0
if is_truthy_env "${ENACT_E2E_COVER_RECORD:-}" && [[ "${GITHUB_ACTIONS:-}" == "true" || "${ENACT_E2E_COVER_RECORD_LOCAL:-}" == "1" ]] && [[ ${#targets[@]} -gt 0 && "${all_unauthenticated}" -eq 0 ]]; then
    run_owed_cover_recording
fi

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
if [[ -f helpers/playwright-enact.config.ts ]]; then
    base_args+=(--config helpers/playwright-enact.config.ts)
fi
if [[ -n "${pw_workers}" ]]; then
    base_args+=("--workers=${pw_workers}")
fi
if [[ ${#targets[@]} -eq 0 && "${shard_total}" -gt 1 ]]; then
    base_args+=("--shard=${shard_index}/${shard_total}")
fi
if [[ "${all_unauthenticated}" -eq 1 ]]; then
    base_args+=(--project=unauthenticated)
fi

# Authenticated shards share one playwright/.auth/<user>.json storageState per Playwright
# invocation. Grafana's default token_rotation_interval_minutes is 10m; once a long shard
# crosses that boundary, the first worker to rotate invalidates the shared cookie for other
# contexts still loading the stale file (302 -> /login, 401 on writes). Splitting large
# authenticated target lists by both spec count and estimated case count (board 098/099)
# makes Playwright re-run its `authenticate` setup project (~42ms) before the 10m boundary
# without altering server auth config, and isolates heavy specs (e.g. 52-case accessibility).
batch_size="${GRAFANA_E2E_BATCH_SIZE:-20}"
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
if [[ "${GRAFANA_E2E_REVERSE_TARGETS:-0}" == "1" && ${#targets[@]} -gt 1 ]]; then
    _rev=()
    for ((_ri=${#targets[@]}-1; _ri>=0; _ri--)); do _rev+=("${targets[$_ri]}"); done
    targets=("${_rev[@]}")
    log_phase reverse_targets done "count=${#targets[@]} reverse_targets=1"
fi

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
trace_batch_tag=0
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
        trace_batch_tag="${batch_idx}"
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
if [[ "${GRAFANA_E2E_TRACE_SCRIPTS:-0}" == "1" ]]; then
    trace_dir=".enact/state/diagnostics/grafana-e2e/script-trace/results"
    merged_trace="${trace_dir}/shard-${shard_index}-scripts.jsonl"
    rm -f "${merged_trace}"
    shopt -s nullglob
    trace_parts=("${trace_dir}/shard-${shard_index}-b"*.w*.jsonl)
    shopt -u nullglob
    if [[ ${#trace_parts[@]} -gt 0 ]]; then
        cat "${trace_parts[@]}" > "${merged_trace}"
        rm -f "${trace_parts[@]}"
        log_phase script_trace done "shard=${shard_index} records=$(wc -l < "${merged_trace}" | tr -d ' ') file=${merged_trace}"
        while IFS= read -r tline; do
            echo "[script-trace] ${tline}"
        done < "${merged_trace}"
        # Fail-closed guard: any passed browser test with unknown attribution or missing spec path fails the trial.
        if ! node -e '
            const fs = require("fs");
            const file = process.argv[1];
            const bad = [];
            for (const line of fs.readFileSync(file, "utf8").split(/\r?\n/)) {
                if (!line.trim()) continue;
                const r = JSON.parse(line);
                if (r.status === "passed" && r.script_count > 0) {
                    const missing = [];
                    if (!r.project || r.project === "unknown") missing.push("project");
                    if (!r.spec || r.spec === "unknown" || !fs.existsSync(r.spec)) missing.push("spec");
                    if (!r.phase || r.phase === "unknown" || r.phase === "unattributed") missing.push("phase");
                    if (!r.status || r.status === "unknown") missing.push("status");
                    if (!r.title) missing.push("title");
                    if (missing.length > 0) {
                        bad.push({ spec: r.spec, title: r.title, missing });
                    }
                }
            }
            if (bad.length > 0) {
                console.error("[script-trace] fail-closed attribution check failed:", JSON.stringify(bad));
                process.exit(1);
            }
        ' "${merged_trace}"; then
            log_phase script_trace attribution_failed "shard=${shard_index} file=${merged_trace}"
            if [[ "${pw_rc}" -eq 0 ]]; then
                pw_rc=1
            fi
        fi
    else
        log_phase script_trace empty "shard=${shard_index} reason=no_worker_jsonl"
    fi
fi
if [[ "${pw_rc}" -eq 0 && "${owed_rc}" -ne 0 ]]; then
    pw_rc="${owed_rc}"
fi
log_phase playwright_test done "mode=${playwright_mode} status=${pw_rc} batches=${batch_count} auth_refreshes=${batch_count} duration_s=$((pw_end - pw_start))"
exit "${pw_rc}"
