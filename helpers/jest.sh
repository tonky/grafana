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
source "$(dirname "${BASH_SOURCE[0]}")/flake-retry.sh"
export pnpm_config_verify_deps_before_run=false
[[ -n "${ENACT_PNPM_STORE:-}" ]] && export pnpm_config_store_dir="${ENACT_PNPM_STORE}"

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
        pnpm exec jest "${args[@]}" "${workers}" --runTestsByPath "${fpath}" || r_rc=$?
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
                pnpm exec jest "${args[@]}" "${workers}"
        else
            pnpm exec jest "${args[@]}" "${workers}" --findRelatedTests "$@"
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
            pnpm exec jest "${args[@]}" "${workers}" 2>&1 | tee "${jest_log}"
        rc="${PIPESTATUS[0]}"
    else
        pnpm exec jest "${args[@]}" "${workers}" --findRelatedTests "$@" 2>&1 | tee "${jest_log}"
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
    listed="$(pnpm exec jest "${list_args[@]}" --listTests)"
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
            export TMPDIR="${ENACT_FOOTPRINT_DIR}/jest-cache"
            mkdir -p "${TMPDIR}"
            # Require a warm haste-map cache before tracing; a cold crawl reads ~9.7k files
            # directly and poisons the recorded footprint. If pre-warm fails or leaves no
            # haste-map-* cache in TMPDIR, withhold recording and run the tests untraced so
            # the real test verdict remains visible.
            prewarm_status=0
            pnpm exec jest "${args[@]}" "${workers}" --listTests >/dev/null || prewarm_status=$?
            if [[ "${prewarm_status}" -ne 0 ]]; then
                echo "jest.sh: warning: haste-map pre-warm failed (exit ${prewarm_status}); withholding recording for ${#wanted_targets[@]} target(s) and running untraced" >&2
                plain_targets+=("${wanted_targets[@]}")
            elif ! has_haste_cache "${TMPDIR}"; then
                echo "jest.sh: warning: haste-map pre-warm did not populate haste-map-* in ${TMPDIR}; withholding recording for ${#wanted_targets[@]} target(s) and running untraced" >&2
                plain_targets+=("${wanted_targets[@]}")
            else
                n=0
                traced_maps=()
                for target in "${wanted_targets[@]}"; do
                    n=$((n + 1))
                    rel_target="${target#./}"
                    [[ "${project}" == "." ]] || rel_target="${project}/${rel_target}"
                    traced_maps+=("${ENACT_FOOTPRINT_DIR}/jest-traced-${n}.json")
                    t_log="$(mktemp "${TMPDIR:-/tmp}/enact-jest-trace-log.XXXXXX")"
                    t_rc=0
                    set +e
                    "${ENACT_EXE:-enact}" trace run --outcomes --shared-tmpdir --no-fingerprint --node-functions \
                        --reach-file "${ENACT_FOOTPRINT_DIR}/jest-traced-${n}.json" \
                        -t "${rel_target}" -- \
                        pnpm exec jest "${args[@]}" --runInBand --reporters=default "--reporters=${GRAFANA_ROOT}/helpers/jest-attribution.cjs" \
                        --passWithNoTests --runTestsByPath "${target}" 2>&1 | tee "${t_log}"
                    t_rc="${PIPESTATUS[0]}"
                    set -e
                    if (( t_rc != 0 )); then
                        t_candidates=""
                        if t_candidates="$(flake_check_jest_failures "${t_log}")" && [[ -n "${t_candidates}" ]]; then
                            t_tid="$(printf '%s\n' "${t_candidates}" | head -n 1 | cut -f2)"
                            r_start="$(date +%s)"
                            r_rc=0
                            "${ENACT_EXE:-enact}" trace run --outcomes --shared-tmpdir --no-fingerprint --node-functions \
                                --reach-file "${ENACT_FOOTPRINT_DIR}/jest-traced-${n}.json" \
                                -t "${rel_target}" -- \
                                pnpm exec jest "${args[@]}" --runInBand --reporters=default "--reporters=${GRAFANA_ROOT}/helpers/jest-attribution.cjs" \
                                --passWithNoTests --runTestsByPath "${target}" || r_rc=$?
                            r_end="$(date +%s)"
                            if (( r_rc == 0 )); then
                                flake_log_retry_outcome passed "${t_tid}" "${t_rc}" "${r_rc}" "$((r_end - r_start))"
                                t_rc=0
                            else
                                flake_log_retry_outcome failed "${t_tid}" "${t_rc}" "${r_rc}" "$((r_end - r_start))"
                            fi
                        fi
                    fi
                    rm -f "${t_log}"
                    (( t_rc != 0 )) && status=1
                done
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
    exec pnpm exec jest "${args[@]}" "${workers}" "--shard=${shard_index}/${shard_total}"
fi
whole_log="$(mktemp "${TMPDIR:-/tmp}/enact-jest-whole-log.XXXXXX")"
whole_rc=0
set +e
pnpm exec jest "${args[@]}" "${workers}" "--shard=${shard_index}/${shard_total}" 2>&1 | tee "${whole_log}"
whole_rc="${PIPESTATUS[0]}"
set -e
if (( whole_rc != 0 )); then
    retry_quarantined_jest_batch "${whole_log}" "${whole_rc}" && whole_rc=0 || true
fi
rm -f "${whole_log}"
exit "${whole_rc}"
