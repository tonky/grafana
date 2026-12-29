#!/usr/bin/env bash
# Runs one component's jest tests as upstream CI does (pr-frontend-unit-tests.yml): the
# root jest project (jest.config.js: public/app, packages/*, ...) or a decoupled plugin's
# own (`npm run test:ci` in public/app/plugins/datasource/*).
#
#   helpers/jest.sh <project> <shard index> <shard total> <tests>... -- [target...]
#
# <project> is the directory holding the jest config, <tests> the directories or test files
# that are the component's; a `!`-prefixed one is another component's and left out.
# Targets are the change's files: jest runs the component's tests
# that import them (`--findRelatedTests`, jest's own module graph), and a changed test
# file is its own. enact has split them across the shards already. With none (a
# whole-suite run) this shard takes its share of the component's tests (`--shard`).
#
# jest's graph stops at a workspace package (`@grafana/data` resolves through
# node_modules), so a change in another component's package must not reach here as a
# target: the components' target rules match their own files only, and a dependency's
# change runs the suite whole.
#
# A run that tests nothing fails (jest's default): targets no test relates to, or a component
# with no test. Only a whole-suite shard past the first may draw no file (more shards than
# test files; jest's first shard always draws one) and passes, saying so.
#
# JEST_LIST=1 prints the test files the run would take instead of running them.
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
source "${GRAFANA_ROOT}/helpers/flake-retry.sh"
export pnpm_config_verify_deps_before_run=false
[[ -n "${ENACT_PNPM_STORE:-}" ]] && export pnpm_config_store_dir="${ENACT_PNPM_STORE}"

# Prefer direct node_modules/.bin/jest over `pnpm exec jest` (saves ~440ms/invocation).
jest_bin=""
if [[ -x "${GRAFANA_ROOT}/node_modules/.bin/jest" ]]; then
    jest_bin="${GRAFANA_ROOT}/node_modules/.bin/jest"
fi
run_jest() {
    if [[ -n "${jest_bin}" ]]; then
        "${jest_bin}" "$@"
    elif [[ -x "./node_modules/.bin/jest" ]]; then
        ./node_modules/.bin/jest "$@"
    else
        pnpm exec jest "$@"
    fi
}

project="$(repo_paths "${1:?usage: jest.sh <project> <shard index> <shard total> <tests>... -- [target...]}")"
shard_index="${2:?shard index}"
shard_total="${3:?shard total}"
shift 3
tests=()
while [[ $# -gt 0 && "$1" != "--" ]]; do tests+=("$1"); shift; done
[[ $# -gt 0 ]] && shift
[[ ${#tests[@]} -gt 0 ]] || { echo "jest.sh: no test directory" >&2; exit 2; }

# Paths from the project's directory, where jest runs.
from_project() {
    repo_paths "$@" | awk -v p="${project}" '
        p == "." { print; next }
        index($0, p "/") == 1 { print substr($0, length(p) + 2); next }
        $0 == p { print "."; next }
        { print "<outside>" $0 }'
}

included=()
excluded=()
for t in "${tests[@]}"; do
    case "${t}" in '!'*) excluded+=("${t#!}") ;; *) included+=("${t}") ;; esac
done
[[ ${#included[@]} -gt 0 ]] || { echo "jest.sh: no test directory" >&2; exit 2; }

included_rel=()
while IFS= read -r path; do
    [[ "${path}" == "<outside>"* ]] && { echo "jest.sh: ${path#<outside>} is outside ${project}" >&2; exit 2; }
    included_rel+=("${path}")
done < <(from_project "${included[@]}")

excluded_rel=()
if [[ ${#excluded[@]} -gt 0 ]]; then
    while IFS= read -r path; do
        [[ "${path}" == "<outside>"* ]] && { echo "jest.sh: ${path#<outside>} is outside ${project}" >&2; exit 2; }
        excluded_rel+=("${path}")
    done < <(from_project "${excluded[@]}")
fi

if [[ $# -eq 1 && "$1" == @* ]]; then
    targets_file="${1#@}"
    shift
    if [[ -n "${targets_file}" ]]; then
        file_targets=()
        while IFS= read -r t || [[ -n "${t}" ]]; do
            if [[ "${t}" =~ [^[:space:]] ]]; then
                [[ "${t}" == /* ]] && file_targets+=("${t}") || file_targets+=("${GRAFANA_ROOT}/${t}")
            fi
        done < "${targets_file}"
        set -- ${file_targets[@]+"${file_targets[@]}"}
    fi
fi

targets=()
if [[ $# -gt 0 ]]; then
    while IFS= read -r target; do
        [[ "${target}" == "<outside>"* ]] && { echo "jest.sh: ${target#<outside>} is outside ${project}" >&2; exit 2; }
        targets+=("${target}")
    done < <(from_project "$@")
fi

jest_tmp_targets=""
cleanup_jest_tmp() {
    [[ -n "${jest_tmp_targets}" ]] && rm -f "${jest_tmp_targets}" || true
}
trap cleanup_jest_tmp EXIT

retry_quarantined_jest_batch() {
    local log_file="$1" orig_rc="$2"
    local candidates=""
    candidates="$(flake_check_jest_failures "${log_file}")" || return "${orig_rc}"
    [[ -n "${candidates}" ]] || return "${orig_rc}"
    local all_passed=1 fpath tid r_start r_end r_rc
    while IFS=$'\t' read -r fpath tid; do
        [[ -n "${fpath}" && -n "${tid}" ]] || continue
        r_start="$(date +%s)"
        r_rc=0
        run_jest "${args[@]}" "${workers}" --runTestsByPath "${fpath}" || r_rc=$?
        r_end="$(date +%s)"
        if (( r_rc == 0 )); then
            flake_log_retry_outcome passed "${tid}" "${orig_rc}" "${r_rc}" "$((r_end - r_start))"
        else
            flake_log_retry_outcome failed "${tid}" "${orig_rc}" "${r_rc}" "$((r_end - r_start))"
            all_passed=0
        fi
    done <<< "${candidates}"
    (( all_passed == 1 )) && return 0
    return "${orig_rc}"
}

run_jest_batch() {
    if [[ "${JEST_LIST:-}" == 1 ]]; then
        if all_test_files "$@"; then
            jest_tmp_targets="$(mktemp "${TMPDIR:-/tmp}/enact-grafana-jest-targets.XXXXXX")"
            printf '%s\n' "$@" > "${jest_tmp_targets}"
            JEST_TARGETS_FILE="${jest_tmp_targets}" JEST_PROJECT_ROOT="$(pwd -P)" \
                run_jest "${args[@]}" "${workers}"
        else
            run_jest "${args[@]}" "${workers}" --findRelatedTests "$@"
        fi
        return $?
    fi
    local jest_log rc=0
    jest_log="$(mktemp "${TMPDIR:-/tmp}/enact-jest-log.XXXXXX")"
    set +e
    if all_test_files "$@"; then
        jest_tmp_targets="$(mktemp "${TMPDIR:-/tmp}/enact-grafana-jest-targets.XXXXXX")"
        printf '%s\n' "$@" > "${jest_tmp_targets}"
        JEST_TARGETS_FILE="${jest_tmp_targets}" JEST_PROJECT_ROOT="$(pwd -P)" \
            run_jest "${args[@]}" "${workers}" ${reporter_args[@]+"${reporter_args[@]}"} 2>&1 | tee "${jest_log}"
        rc="${PIPESTATUS[0]}"
    else
        run_jest "${args[@]}" "${workers}" ${reporter_args[@]+"${reporter_args[@]}"} --findRelatedTests "$@" 2>&1 | tee "${jest_log}"
        rc="${PIPESTATUS[0]}"
    fi
    set -e
    if (( rc != 0 )); then
        retry_quarantined_jest_batch "${jest_log}" "${rc}" && rc=0 || true
    fi
    rm -f "${jest_log}"
    return "${rc}"
}

cd "${project}"

# The regex jest-filter.cjs matches jest's absolute (resolved) test paths with: the project's
# directory, then one alternative per test path (a directory matches what lies under it, a
# file itself), less the excluded ones. `.`, the project's own directory (a decoupled
# project's whole suite), matches every path under it.
escape() { sed -e 's|[.[\*^$()+?{}|]|\\&|g'; }
alternatives() {
    local path alts=()
    for path in "$@"; do
        path="${path#./}"
        case "${path}" in
            .) return 0 ;;
            *.ts | *.tsx | *.js | *.jsx) alts+=("$(escape <<<"${path}")\$") ;;
            *) alts+=("$(escape <<<"${path}")/") ;;
        esac
    done
    local IFS='|'
    echo "(${alts[*]})"
}
base="$(pwd -P | escape)/"
pattern="${base}$(alternatives "${included_rel[@]}")"
if [[ ${#excluded_rel[@]} -gt 0 ]]; then
    pattern="(?!${base}$(alternatives "${excluded_rel[@]}"))${pattern}"
fi
export JEST_PATHS="^${pattern}"
args=(--ci "--filter=${GRAFANA_ROOT}/helpers/jest-filter.cjs")
# Persistent Jest transform cache. Its reuse hides from recordings what @swc/jest looks up beside
# a source (`.swcrc` files, source maps): `jestTransformInputs` in .enact/components.cue covers them.
# Priority: explicit ENACT_JEST_CACHE_DIR -> self-hosted /cache/repo/jest-cache -> .enact/state/jest-cache.
jest_cache_dir=""
if [[ "${ENACT_JEST_NO_PERSIST_CACHE:-0}" != "1" ]]; then
    if [[ -n "${ENACT_JEST_CACHE_DIR:-}" ]]; then
        jest_cache_dir="${ENACT_JEST_CACHE_DIR}"
    elif [[ -d "/cache/repo" && -w "/cache/repo" ]]; then
        jest_cache_dir="/cache/repo/jest-cache"
    else
        jest_cache_dir="${GRAFANA_ROOT}/.enact/state/jest-cache"
    fi
    mkdir -p "${jest_cache_dir}" 2>/dev/null || jest_cache_dir=""
fi
# Jest's cache key covers none of those files either, so a transform made before one was added,
# edited or deleted would be reused. A checkout that has any gets a folder named by their paths
# and content; one that has none keeps the shared folder. pkg/ holds only Go's fixtures.
jest_transform_inputs() {
    local file specs=(':(glob)**/.swcrc' ':(glob)**/*.map' ':(exclude)pkg')
    local list=(git -C "${GRAFANA_ROOT}" -c "safe.directory=${GRAFANA_ROOT}" ls-files)
    "${list[@]}" -s -- "${specs[@]}" || return 1
    "${list[@]}" -mo --exclude-standard -- "${specs[@]}" | LC_ALL=C sort -u \
        | while IFS= read -r file; do
            printf '%s\t%s\n' "$(git hash-object "${GRAFANA_ROOT}/${file}" 2>/dev/null || echo deleted)" "${file}"
        done
}
if [[ -n "${jest_cache_dir}" ]]; then
    if ! transform_inputs="$(jest_transform_inputs)"; then
        echo "jest.sh: warning: can't list .swcrc files and source maps; using a new Jest cache" >&2
        jest_cache_dir="$(mktemp -d "${TMPDIR:-/tmp}/enact-jest-cache.XXXXXX")"
    elif [[ -n "${transform_inputs}" ]]; then
        jest_cache_dir="${jest_cache_dir}/inputs-$(git hash-object --stdin <<<"${transform_inputs}")"
        mkdir -p "${jest_cache_dir}"
    fi
fi
[[ -n "${jest_cache_dir}" ]] && args+=("--cacheDirectory=${jest_cache_dir}")
# Narrow jest-haste-map to the single package directory when running a packages/* component
# under the root jest.config.js, avoiding crawling all 1,030 dirs / 25,728 files in public/app.
# Also include tracked, checked-out `packages/**/__mocks__` directories outside the tested
# package root so Jest discovers node-module automocks declared by workspace dependencies
# (e.g. `packages/grafana-ui/src/components/Table/TableNG/__mocks__/uwrap.ts`).
if [[ "${project}" == "." && "${#included_rel[@]}" -eq 1 && "${#excluded_rel[@]}" -eq 0 ]]; then
    if [[ "${included_rel[0]}" == packages/* && -d "${included_rel[0]}" ]]; then
        pkg_root="${included_rel[0]%/}"
        jest_roots=("<rootDir>/${pkg_root}")
        while IFS= read -r mock_dir; do
            [[ -n "${mock_dir}" && -d "${mock_dir}" ]] || continue
            [[ "${mock_dir}" == "${pkg_root}" || "${mock_dir}" == "${pkg_root}/"* ]] && continue
            jest_roots+=("<rootDir>/${mock_dir}")
        done < <(
            git ls-files 'packages/**/__mocks__/**' 2>/dev/null \
                | awk -F'/__mocks__/' 'NF >= 2 { print $1 "/__mocks__" }' \
                | LC_ALL=C sort -u
        )
        args+=(--roots "${jest_roots[@]}")
    fi
fi
[[ "${JEST_LIST:-}" == 1 ]] && args+=(--listTests)
# Retry-aware Jest reporter for clean_first_attempt / pr_pass_reuse (`__ENACT_JEST_REPORT__`).
# Only enabled on execution runs (never `--listTests`) when the engine-embedded recorder exists.
reporter_args=()
trace_reporter="${GRAFANA_ROOT}/helpers/jest-attribution.cjs"
if [[ "${JEST_LIST:-}" != 1 && -n "${ENACT_RECORDERS_DIR:-}" && -f "${ENACT_RECORDERS_DIR}/js/jest-attribution.cjs" ]]; then
    trace_reporter="${ENACT_RECORDERS_DIR}/js/jest-attribution.cjs"
    reporter_args=(--reporters=default "--reporters=${trace_reporter}")
fi
# jest refuses --maxWorkers beside the traced runs' --runInBand.
# Leave 1 vCPU headroom for Jest's coordinator/GC when >=2 workers are admitted so 1000ms
# RTL findByRole / 30s user-interaction deadlines do not flake under 100% CPU saturation.
jest_workers="${ENACT_SHARD_WORKERS:-50%}"
if [[ "${jest_workers}" =~ ^[0-9]+$ && "${jest_workers}" -ge 2 ]]; then
    jest_workers="$(( jest_workers - 1 ))"
fi
workers="--maxWorkers=${jest_workers}"
# Exact execution (--runTestsByPath) when every target is already a materialized test file;
# preserve --findRelatedTests whenever any source file is present (e.g. @grafana/alerting).
all_test_files() {
    local t
    for t in "$@"; do
        case "${t}" in
            *.test.ts | *.test.tsx | *.test.js | *.test.jsx | *.spec.ts | *.spec.tsx | *.spec.js | *.spec.jsx) ;;
            *) return 1 ;;
        esac
    done
    return 0
}

# Jest writes its haste-map cache either directly under TMPDIR or inside TMPDIR/jest_<uid>/.
has_haste_cache() {
    (
        shopt -s nullglob
        local f
        for f in "$1"/haste-map-* "$1"/*/haste-map-*; do
            [[ -s "${f}" ]] && exit 0
        done
        exit 1
    )
}

# Writes the wanted targets the trace cap deferred as an attested DeferredTargetsManifest v1
# (`{"version":1,"deferred_targets":[...]}`, repo-relative paths) beside the runner's deltas in
# .enact/state/cache/trace-reach.d/, which the footprint artifact uploads whole; the promoter
# unions every `*.deferred.json` member and refuses any entry outside the scope's attested
# roster. CI only, like the runner's record_deferred_targets, and only once this helper's
# traces left at least one map with a footprint (the runner turns those into the scope's .bin
# after the task): a sidecar with no native map is an artifact promotion refuses. Node
# serializes (any byte a path holds); the file is built outside the deltas dir and moved in,
# so no non-.bin/.deferred.json member is ever uploaded.
#   record_deferred_targets <traced map>... -- <deferred target>...
record_deferred_targets() {
    [[ -n "${ENACT_FOOTPRINT_TARGETS:-}" && -f "${ENACT_FOOTPRINT_TARGETS}" ]] || return 0
    [[ "${CI:-}" == true || "${CI:-}" == 1 || "${GITHUB_ACTIONS:-}" == true || "${GITHUB_ACTIONS:-}" == 1 ]] || return 0
    local maps=() deltas="${GRAFANA_ROOT}/.enact/state/cache/trace-reach.d" name tmp rc=0
    while [[ $# -gt 0 && "$1" != "--" ]]; do maps+=("$1"); shift; done
    [[ $# -gt 0 ]] && shift
    [[ $# -gt 0 && ${#maps[@]} -gt 0 ]] || return 0
    name="jest-$(printf '%s' "${ENACT_FOOTPRINT_DIR##*/}" | tr -c 'A-Za-z0-9._-' '_')-$$"
    tmp="$(mktemp "${ENACT_FOOTPRINT_DIR}/.deferred.XXXXXX")" || return 0
    node -e '
        const fs = require("fs");
        const [out, n, ...rest] = process.argv.slice(1);
        const maps = rest.slice(0, Number(n)), deferred = rest.slice(Number(n));
        const landed = maps.some((m) => {
            try {
                const t = JSON.parse(fs.readFileSync(m, "utf8")).targets;
                return t !== null && typeof t === "object" && Object.keys(t).length > 0;
            } catch { return false; }
        });
        if (!landed) process.exit(3);
        fs.writeFileSync(out, JSON.stringify({ version: 1, deferred_targets: deferred }) + "\n");
    ' -- "${tmp}" "${#maps[@]}" "${maps[@]}" "$@" || rc=$?
    if [[ "${rc}" -eq 0 ]] && mkdir -p "${deltas}" && mv -f "${tmp}" "${deltas}/${name}.deferred.json"; then
        echo "jest.sh: trace cap ${max_trace} deferred $# wanted target(s); recorded ${deltas}/${name}.deferred.json" >&2
    elif [[ "${rc}" -eq 3 ]]; then
        echo "jest.sh: warning: no traced map holds a footprint; not recording $# trace-cap-deferred target(s)" >&2
    else
        echo "jest.sh: warning: failed to record deferred targets sidecar" >&2
    fi
    rm -f "${tmp}"
}

if [[ ${#targets[@]} -eq 0 && -n "${ENACT_FOOTPRINT_DIR:-}" && "$(uname -s)" == Linux && "${JEST_LIST:-}" != 1 ]]; then
    list_args=("${args[@]}" "${workers}" "--shard=${shard_index}/${shard_total}")
    [[ "${shard_index}" -gt 1 ]] && list_args+=(--passWithNoTests)
    # Checked command substitution (set -e): a failing `jest --listTests` must fail the shard,
    # never masquerade as an empty shard via process substitution.
    listed="$(run_jest "${list_args[@]}" --listTests)"
    project_pwd="$(pwd -P)"
    while IFS= read -r listed_file; do
        [[ -n "${listed_file}" ]] || continue
        listed_file="${listed_file#"${project_pwd}/"}"
        [[ -f "${listed_file}" ]] && targets+=("${listed_file}")
    done <<< "${listed}"
    if [[ ${#targets[@]} -eq 0 ]]; then
        if [[ "${shard_index}" -gt 1 ]]; then
            echo "jest.sh: shard ${shard_index}/${shard_total} drew no test file (more shards than files): ran nothing" >&2
            exit 0
        fi
        echo "jest.sh: shard ${shard_index}/${shard_total} listed no test files" >&2
        exit 1
    fi
fi

if [[ ${#targets[@]} -gt 0 ]]; then
    echo "🧪 jest (${project}): tests related to ${#targets[@]} file(s)" >&2
    # Recording: each wanted target traced alone; jest-attribution.cjs tells enact the tests
    # it skipped (the trace can't), so their footprints land marked as skipped here. Non-wanted
    # (already fresh or related source) targets run through ordinary --findRelatedTests.
    if [[ -n "${ENACT_FOOTPRINT_DIR:-}" && "$(uname -s)" == Linux ]]; then
        wanted_targets=()
        plain_targets=()
        # Wanted targets past the cap: still run (in the untraced batch) and, once the traced
        # pass is admitted, reported as budget-deferred so promotion doesn't count them as
        # unexplained omissions (the runner's record_deferred_targets sidecar, Gate 199b).
        deferred_targets=()
        # Mirror enact-runner's TRACED_PER_SHARD=4 cap on ordinary PR runs so broad aging
        # (e.g. conf/defaults.ini) never forces 280+ cold per-file Jest boots per shard.
        # Full warm/bootstrap runs set ENACT_RECORD=every (or ENACT_JEST_MAX_TRACE=0).
        max_trace="${ENACT_JEST_MAX_TRACE:-4}"
        [[ "${ENACT_RECORD:-}" == "every" ]] && max_trace=0
        for target in "${targets[@]}"; do
            rel_target="${target#./}"
            [[ "${project}" == "." ]] || rel_target="${project}/${rel_target}"
            is_wanted=0
            if [[ -z "${ENACT_FOOTPRINT_TARGETS:-}" ]]; then
                is_wanted=1
            elif [[ -f "${ENACT_FOOTPRINT_TARGETS}" ]]; then
                while IFS= read -r line; do
                    if [[ "${line}" == "${rel_target}" ]]; then
                        is_wanted=1
                        break
                    fi
                done <"${ENACT_FOOTPRINT_TARGETS}"
            fi
            if [[ "${is_wanted}" -eq 1 && ( "${max_trace}" -eq 0 || "${#wanted_targets[@]}" -lt "${max_trace}" ) ]]; then
                wanted_targets+=("${target}")
            else
                plain_targets+=("${target}")
                [[ "${is_wanted}" -eq 1 && -n "${ENACT_FOOTPRINT_TARGETS:-}" ]] && deferred_targets+=("${rel_target}")
            fi
        done
        status=0
        if [[ ${#wanted_targets[@]} -gt 0 ]]; then
            # Use persistent jest_cache_dir when enabled; fall back to ephemeral footprint cache dir.
            trace_cache_dir="${jest_cache_dir:-${ENACT_FOOTPRINT_DIR}/jest-cache}"
            mkdir -p "${trace_cache_dir}"
            if [[ -z "${jest_cache_dir}" ]]; then
                export TMPDIR="${trace_cache_dir}"
            fi
            # Require a warm haste-map cache before tracing; a cold crawl reads ~9.7k files
            # directly and poisons the recorded footprint. If pre-warm fails or leaves no
            # haste-map-* cache in trace_cache_dir, withhold recording and run the tests untraced so
            # the real test verdict remains visible.
            prewarm_status=0
            run_jest "${args[@]}" "${workers}" --listTests >/dev/null || prewarm_status=$?
            if [[ "${prewarm_status}" -ne 0 ]]; then
                echo "jest.sh: warning: haste-map pre-warm failed (exit ${prewarm_status}); withholding recording for ${#wanted_targets[@]} target(s) and running untraced" >&2
                plain_targets+=("${wanted_targets[@]}")
            elif ! has_haste_cache "${trace_cache_dir}"; then
                echo "jest.sh: warning: haste-map pre-warm did not populate haste-map-* in ${trace_cache_dir}; withholding recording for ${#wanted_targets[@]} target(s) and running untraced" >&2
                plain_targets+=("${wanted_targets[@]}")
            else
                # Concurrent eBPF trace workers (P = max(1, cpus / 2), leaving headroom for 1000ms
                # RTL/Observable deadlines since each trace+jest pair bursts to ~1.4c;
                # ENACT_JEST_RECORD_SERIAL=1 forces 1; ENACT_JEST_RECORD_JOBS overrides).
                trace_jobs=1
                if [[ "${ENACT_JEST_RECORD_SERIAL:-0}" != "1" ]]; then
                    if [[ "${ENACT_JEST_RECORD_JOBS:-}" =~ ^[0-9]+$ && "${ENACT_JEST_RECORD_JOBS}" -ge 1 ]]; then
                        trace_jobs="${ENACT_JEST_RECORD_JOBS}"
                    elif [[ "${ENACT_SHARD_WORKERS:-}" =~ ^[0-9]+$ && "${ENACT_SHARD_WORKERS}" -ge 2 ]]; then
                        trace_jobs=$(( ENACT_SHARD_WORKERS / 2 ))
                    else
                        local_cpus="$(nproc 2>/dev/null || echo 2)"
                        trace_jobs=$(( local_cpus >= 2 ? local_cpus / 2 : 1 ))
                        (( trace_jobs > 2 )) && trace_jobs=2
                    fi
                fi
                (( trace_jobs > ${#wanted_targets[@]} )) && trace_jobs="${#wanted_targets[@]}"
                (( trace_jobs < 1 )) && trace_jobs=1
                trace_run_dir="$(mktemp -d "${TMPDIR:-/tmp}/enact-jest-trace-pool.XXXXXX")"
                echo "jest.sh: recording ${#wanted_targets[@]} target(s) with concurrency=${trace_jobs} (cache=${trace_cache_dir})" >&2
                jest_cmd_prefix=()
                if [[ -n "${jest_bin}" ]]; then
                    jest_cmd_prefix=("${jest_bin}")
                elif [[ -x "./node_modules/.bin/jest" ]]; then
                    jest_cmd_prefix=("./node_modules/.bin/jest")
                else
                    jest_cmd_prefix=(pnpm exec jest)
                fi
                trace_target() {
                    "${ENACT_EXE:-enact}" trace run --outcomes --shared-tmpdir --no-fingerprint --node-functions \
                        --reach-file "${ENACT_FOOTPRINT_DIR}/jest-traced-${1}.json" \
                        -t "${3}" -- \
                        "${jest_cmd_prefix[@]}" "${args[@]}" --runInBand --reporters=default "--reporters=${trace_reporter}" \
                        --passWithNoTests --runTestsByPath "${2}"
                }
                # A failed target goes to `failed`, which decides the status once all have run; any
                # other error here is the caller's. Each failed target runs at most twice: a full
                # recording run (ENACT_RECORD=every) repeats it later, alone; others here (Policy A).
                trace_one_target() {
                    local idx="$1" target="$2" rel_target="$3"
                    local t_log="${trace_run_dir}/trace-${idx}.log"
                    local t_rc=0 t_tests=0 t_candidates=""
                    trace_target "${idx}" "${target}" "${rel_target}" >"${t_log}" 2>&1 || t_rc=$?
                    if (( t_rc != 0 )); then
                        t_candidates="$(flake_check_jest_failures "${t_log}")" || t_candidates=""
                        if [[ "${ENACT_RECORD:-}" == "every" ]]; then
                            t_tests="$(flake_jest_repeatable "${t_log}" "${rel_target}" ${t_candidates:+quarantined})" || t_tests=0
                        elif [[ -n "${t_candidates}" ]]; then
                            local t_tid r_start r_rc=0
                            t_tid="$(printf '%s\n' "${t_candidates}" | head -n 1 | cut -f2)"
                            r_start="${SECONDS}"
                            trace_target "${idx}" "${target}" "${rel_target}" >>"${t_log}" 2>&1 || r_rc=$?
                            if (( r_rc == 0 )); then
                                flake_log_retry_outcome passed "${t_tid}" "${t_rc}" "${r_rc}" "$((SECONDS - r_start))" >>"${t_log}" 2>&1
                                t_rc=0
                            else
                                flake_log_retry_outcome failed "${t_tid}" "${t_rc}" "${r_rc}" "$((SECONDS - r_start))" >>"${t_log}" 2>&1
                            fi
                        fi
                    fi
                    cat "${t_log}"
                    rm -f "${t_log}"
                    if (( t_rc != 0 )); then
                        printf '%s\t%s\t%s\t%s\t%s\n' "${idx}" "${t_rc}" "${t_tests}" "${target}" "${rel_target}" >>"${trace_run_dir}/failed"
                    fi
                }
                # Tracing slows a test down and the others share its CPUs, so some miss a deadline of
                # 1 or 2 s; one failed test then keeps every shard's recordings from being published.
                # A target that only missed deadlines is recorded once more, alone: all its tests
                # must pass. Any other failure, or a second one, fails the shard.
                record_failed_targets_alone() {
                    local idx t_rc t_tests target rel_target r_start r_rc
                    local failed="${trace_run_dir}/failed" r_log="${trace_run_dir}/alone.log"
                    mv "${failed}" "${failed}.first"
                    while IFS=$'\t' read -r idx t_rc t_tests target rel_target <&3; do
                        r_rc="${t_rc}"
                        if (( t_tests > 0 )); then
                            echo "jest.sh: recording ${rel_target} once more, alone (exit ${t_rc})" >&2
                            r_start="${SECONDS}"
                            r_rc=0
                            rm -f "${ENACT_FOOTPRINT_DIR}/jest-traced-${idx}.json"
                            trace_target "${idx}" "${target}" "${rel_target}" >"${r_log}" 2>&1 3<&- || r_rc=$?
                            cat "${r_log}"
                            if (( r_rc == 0 )) && ! flake_jest_all_passed "${r_log}" "${rel_target}" "${t_tests}"; then
                                echo "jest.sh: ${rel_target} didn't pass all ${t_tests} tests again" >&2
                                r_rc=1
                            fi
                            if (( r_rc == 0 )); then
                                flake_log_retry_outcome passed "${rel_target}" "${t_rc}" 0 "$((SECONDS - r_start))"
                            else
                                flake_log_retry_outcome failed "${rel_target}" "${t_rc}" "${r_rc}" "$((SECONDS - r_start))"
                            fi
                        fi
                        (( r_rc == 0 )) || echo "${rel_target}" >>"${failed}"
                    done 3<"${failed}.first"
                }
                n=0
                traced_maps=()
                active_pids=()
                for target in "${wanted_targets[@]}"; do
                    n=$((n + 1))
                    rel_target="${target#./}"
                    [[ "${project}" == "." ]] || rel_target="${project}/${rel_target}"
                    traced_maps+=("${ENACT_FOOTPRINT_DIR}/jest-traced-${n}.json")
                    if (( trace_jobs == 1 )); then
                        trace_one_target "${n}" "${target}" "${rel_target}" || status=1
                    else
                        while (( ${#active_pids[@]} >= trace_jobs )); do
                            next_pids=()
                            for pid in "${active_pids[@]}"; do
                                if kill -0 "${pid}" 2>/dev/null; then
                                    next_pids+=("${pid}")
                                else
                                    wait "${pid}" || status=1
                                fi
                            done
                            active_pids=(${next_pids[@]+"${next_pids[@]}"})
                            (( ${#active_pids[@]} >= trace_jobs )) && sleep 0.1
                        done
                        trace_one_target "${n}" "${target}" "${rel_target}" &
                        active_pids+=($!)
                    fi
                done
                for pid in ${active_pids[@]+"${active_pids[@]}"}; do
                    wait "${pid}" || status=1
                done
                if [[ "${ENACT_RECORD:-}" == "every" && -s "${trace_run_dir}/failed" ]]; then
                    record_failed_targets_alone
                fi
                [[ -s "${trace_run_dir}/failed" ]] && status=1
                rm -rf "${trace_run_dir}"
                if [[ ${#deferred_targets[@]} -gt 0 ]]; then
                    record_deferred_targets "${traced_maps[@]}" -- "${deferred_targets[@]}"
                fi
            fi
        fi
        if [[ ${#plain_targets[@]} -gt 0 ]]; then
            run_jest_batch "${plain_targets[@]}" || status=1
        fi
        exit "${status}"
    fi
    run_jest_batch "${targets[@]}"
    exit $?
fi
echo "🧪 jest (${project}): ${tests[*]}, shard ${shard_index}/${shard_total}" >&2
if [[ "${shard_index}" -gt 1 ]]; then
    echo "jest.sh: shard ${shard_index}/${shard_total} may draw no test file (more shards than files): jest then passes it, running nothing" >&2
    args+=(--passWithNoTests)
fi
if [[ "${JEST_LIST:-}" == 1 ]]; then
    exec run_jest "${args[@]}" "${workers}" "--shard=${shard_index}/${shard_total}"
fi
whole_log="$(mktemp "${TMPDIR:-/tmp}/enact-jest-whole-log.XXXXXX")"
whole_rc=0
set +e
run_jest "${args[@]}" "${workers}" ${reporter_args[@]+"${reporter_args[@]}"} "--shard=${shard_index}/${shard_total}" 2>&1 | tee "${whole_log}"
whole_rc="${PIPESTATUS[0]}"
set -e
if (( whole_rc != 0 )); then
    retry_quarantined_jest_batch "${whole_log}" "${whole_rc}" && whole_rc=0 || true
fi
rm -f "${whole_log}"
exit "${whole_rc}"
