#!/usr/bin/env bash
# Runs one Go suite's packages as upstream CI does (backend-unit-tests.yml,
# pr-test-integration.yml), from the repository root in workspace mode.
#
#   helpers/go-test.sh <base|backend|integration> <shard index> <shard total> [target...]
#
# Targets are import paths (go-packages.sh selects them), changed _test.go files, which
# stand for their package, or single tests: `<dir>::<Test>`, or `<file>_test.go::<Test>` when
# enact splits a slow file. enact has already split them across the shards. With none (a
# whole-suite run) this shard takes its share of every package of the suite.
#
# integration runs `-run ^TestIntegration` against GRAFANA_TEST_DB (sqlite by default). The
# suites' databases have fixed names (grafanatest, grafana_tests), so shards on one host
# take turns at a database server; CI's shards each have their own. Each runs with
# -count=1: the suites read their database from the environment, which Go's test cache
# doesn't key on, so a cached result of one database would stand in for another's. Tests
# that start containers themselves (the remote-Alertmanager scenarios, grafana/e2e) are
# skipped by name and named on stderr: nothing here runs Docker. Packages whose every test
# shares a container go-packages.sh leaves out.
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
source "$(dirname "${BASH_SOURCE[0]}")/flake-retry.sh"

# Never export a global GOMEMLIMIT into `go` / `go tool link` (linking Grafana's ~327 MB
# integration binaries needs ~1.4-1.6 GiB live heap and enters a GC death spiral under tight
# GOMEMLIMIT). Instead, capture any explicit caller override, unset global GOMEMLIMIT, and pass
# per-worker `GOMEMLIMIT = (memory.max - 768 MiB) * 0.8 / workers` ONLY to `.test` binaries via
# `go test -exec "env GOMEMLIMIT=..."` (and direct `env GOMEMLIMIT=...` for prebuilt monoliths).
CALLER_GOMEMLIMIT="${GOMEMLIMIT:-}"
unset GOMEMLIMIT

detect_worker_gomemlimit() {
    local workers="${1:-1}"
    (( workers < 1 )) && workers=1
    if [[ -n "${CALLER_GOMEMLIMIT}" ]]; then
        echo "${CALLER_GOMEMLIMIT}"
        return 0
    fi
    if [[ -r /sys/fs/cgroup/memory.max ]]; then
        local cg_mem_max
        cg_mem_max="$(cat /sys/fs/cgroup/memory.max 2>/dev/null || true)"
        if [[ "${cg_mem_max}" =~ ^[0-9]+$ ]] && (( cg_mem_max >= 1073741824 )); then
            local reserve_bytes=$(( 768 * 1048576 ))
            local avail_bytes=$(( cg_mem_max - reserve_bytes ))
            (( avail_bytes < 536870912 )) && avail_bytes=536870912
            local per_worker_mib=$(( avail_bytes * 80 / 100 / workers / 1048576 ))
            (( per_worker_mib < 512 )) && per_worker_mib=512
            echo "${per_worker_mib}MiB"
            return 0
        fi
    fi
}

# Opt-in R2-backed GOCACHEPROG for GitHub-hosted runners only (never self-hosted, where
# /cache/repo/go/build is already local & warmed; gated off by default until canary-proven).
if [[ -z "${ENACT_HOST_CACHE:-}" && "${ENACT_GO_CACHEPROG_ENABLED:-0}" == "1" ]] && command -v enact >/dev/null 2>&1; then
    export GOCACHEPROG="enact ci go-cacheprog"
fi

# Single-flight Go module download per host when GOMODCACHE is shared across concurrent
# containers (prevents 3+ cold shards on one host from duplicating hundreds of downloads).
if [[ -n "${GOMODCACHE:-}" && -w "${GOMODCACHE}" ]] && command -v flock >/dev/null 2>&1; then
    _sum_files=()
    for _sf in go.work.sum go.sum; do [[ -f "${_sf}" ]] && _sum_files+=("${_sf}"); done
    if [[ ${#_sum_files[@]} -gt 0 ]]; then
        _mod_hash="$(sha256sum "${_sum_files[@]}" 2>/dev/null | sha256sum | awk '{print $1}')"
        _mod_marker="${GOMODCACHE}/.enact-mod-warm-${_mod_hash}"
        if [[ -n "${_mod_hash}" && ! -f "${_mod_marker}" ]]; then
            (
                flock -x 8
                if [[ ! -f "${_mod_marker}" ]]; then
                    echo "📦 go-test.sh: warming shared GOMODCACHE (single-flight lock)..." >&2
                    go mod download && touch "${_mod_marker}" || true
                fi
            ) 8>"${GOMODCACHE}/.enact-mod-download.lock"
        fi
    fi
fi

suite="${1:?usage: go-test.sh <base|backend|integration> <shard index> <shard total> [target...]}"
shard_index="${2:?shard index}"
shard_total="${3:?shard total}"
shift 3

if [[ $# -eq 1 && "$1" == @* ]]; then
    targets_file="${1#@}"
    shift
    if [[ -n "${targets_file}" ]]; then
        file_targets=()
        while IFS= read -r t || [[ -n "${t}" ]]; do
            [[ "${t}" =~ [^[:space:]] ]] && file_targets+=("${t}")
        done < "${targets_file}"
        set -- ${file_targets[@]+"${file_targets[@]}"}
    fi
fi

module="$(awk '$1 == "module" {print $2; exit}' go.mod)"
packages=()
# Packages a target names whole (an import path, a _test.go file): they run every test. A
# package named only through `<dir>::<Test>` or `<file>::<Test>` targets runs those tests alone.
whole=()
declare -A pkg_tests=()
has_named=0
no_arg_whole=0
if [[ $# -gt 0 ]]; then
    while IFS= read -r target; do
        case "${target}" in
            *::*)
                dir="${target%%::*}"
                dir="${dir#./}"
                [[ "${dir}" == *_test.go ]] && dir="$(dirname "${dir}")"
                [[ "${dir}" == "." || -z "${dir}" ]] && pkg="${module}" || pkg="${module}/${dir}"
                packages+=("${pkg}")
                tname="${target#*::}"
                tname="${tname%%/*}"
                pkg_tests["${pkg}"]+="${tname}"$'\n'
                has_named=1
                ;;
            *.go)
                dir="$(dirname "${target}")"
                [[ "${dir}" == "." ]] && pkg="${module}" || pkg="${module}/${dir}"
                packages+=("${pkg}")
                whole+=("${pkg}")
                ;;
            *) packages+=("${target}"); whole+=("${target}") ;;
        esac
    done < <(for t in "$@"; do case "${t}" in *.go) repo_paths "${t}" ;; *) echo "${t}" ;; esac; done | sort -u)
else
    # The suite's packages, listed in full first: a listing that fails or finds nothing fails
    # the shard (read through `< <(...)`, its failure once left an empty list that passed).
    suite_packages="$(helpers/go-packages.sh "${suite}")"
    if [[ -z "${suite_packages}" ]]; then
        echo "go-test.sh: go-packages.sh listed no ${suite} package" >&2
        exit 1
    fi
    while IFS= read -r pkg; do packages+=("${pkg}"); done < <(echo "${suite_packages}" \
        | awk -v shard="${shard_index}" -v total="${shard_total}" '(NR - 1) % total == shard - 1')
    if [[ ${#packages[@]} -eq 0 ]]; then
        # More shards than packages: partitioning left this one none. It ran nothing.
        echo "go-test.sh: shard ${shard_index}/${shard_total}: no ${suite} package after partitioning $(echo "${suite_packages}" | wc -l | tr -d ' ') (ran nothing)"
        exit 0
    fi
    no_arg_whole=1
fi
# shellcheck disable=SC2207
packages=($(printf '%s\n' "${packages[@]}" | sort -u))
declare -A in_whole=()
if [[ ${#whole[@]} -gt 0 ]]; then
    # shellcheck disable=SC2207
    whole=($(printf '%s\n' "${whole[@]}" | sort -u))
    for pkg in "${whole[@]}"; do
        in_whole["${pkg}"]=1
        echo "# [enact:go-whole-package] ${pkg}"
    done
fi
partial=()
for pkg in "${packages[@]}"; do
    [[ -n "${in_whole[${pkg}]:-}" ]] || partial+=("${pkg}")
done

# Linux caps any single argv string at MAX_ARG_STRLEN (131072 bytes). Large collapsed shards
# can carry thousands of `<dir>::<Test>` targets whose combined `-run` regex exceeds 128 KiB
# (`E2BIG`). Group named tests by partial package and chunk invocations under 60 KiB.
MAX_RUN_ARG_BYTES="${GRAFANA_GO_MAX_RUN_ARG_BYTES:-60000}"

run_named_chunks() {
    local lock_fd="${1}"
    shift
    local base_cmd=()
    while [[ $# -gt 0 && "$1" != "--" ]]; do
        base_cmd+=("$1")
        shift
    done
    shift # consume "--"
    local chunk_pkgs=()
    local chunk_names=""
    local chunk_bytes=4 # "^()$"
    local overall_status=0

    flush_chunk() {
        [[ ${#chunk_pkgs[@]} -gt 0 ]] || return 0
        local pat
        pat="^($(printf '%s' "${chunk_names}" | sort -u | paste -sd '|' -))\$"
        if [[ "${lock_fd}" == "9" ]]; then
            "${base_cmd[@]}" -run "${pat}" "${chunk_pkgs[@]}" 9>&- || overall_status=$?
        else
            "${base_cmd[@]}" -run "${pat}" "${chunk_pkgs[@]}" || overall_status=$?
        fi
        chunk_pkgs=()
        chunk_names=""
        chunk_bytes=4
    }

    local pkg raw uniq_names name add_bytes
    for pkg in "$@"; do
        raw="${pkg_tests[${pkg}]:-}"
        [[ -n "${raw}" ]] || continue
        uniq_names="$(printf '%s' "${raw}" | sort -u)"
        add_bytes=$(( ${#uniq_names} + 1 ))
        if [[ ${add_bytes} -gt ${MAX_RUN_ARG_BYTES} ]]; then
            # Single package exceeds budget: split its test names into separate `-run` chunks.
            flush_chunk
            local sub_names="" sub_bytes=4
            while IFS= read -r name; do
                [[ -n "${name}" ]] || continue
                if [[ -n "${sub_names}" && $(( sub_bytes + ${#name} + 1 )) -gt ${MAX_RUN_ARG_BYTES} ]]; then
                    chunk_pkgs=("${pkg}")
                    chunk_names="${sub_names}"
                    flush_chunk
                    sub_names=""
                    sub_bytes=4
                fi
                sub_names+="${name}"$'\n'
                sub_bytes=$(( sub_bytes + ${#name} + 1 ))
            done <<< "${uniq_names}"
            if [[ -n "${sub_names}" ]]; then
                chunk_pkgs=("${pkg}")
                chunk_names="${sub_names}"
                flush_chunk
            fi
            continue
        fi
        if [[ ${#chunk_pkgs[@]} -gt 0 && $(( chunk_bytes + add_bytes )) -gt ${MAX_RUN_ARG_BYTES} ]]; then
            flush_chunk
        fi
        chunk_pkgs+=("${pkg}")
        chunk_names+="${uniq_names}"$'\n'
        chunk_bytes=$(( chunk_bytes + add_bytes ))
    done
    flush_chunk
    return "${overall_status}"
}

label="${suite}"
[[ "${suite}" == integration ]] && label="${suite} on ${GRAFANA_TEST_DB:-sqlite}"
echo "🧪 ${label}: ${#packages[@]} package(s), shard ${shard_index}/${shard_total}"

# The TestIntegration functions whose own body starts a container scenario (grafana/e2e's
# NewScenario, through the alerting suite's NewAlertmanagerScenario).
docker_tests() {
    local pkg dir f files=()
    for pkg in "${packages[@]}"; do
        dir="${pkg#"${module}"}"
        dir="${dir#/}"
        dir="${dir:-.}"
        for f in "${dir}"/*_test.go; do
            [[ -f "${f}" ]] && files+=("${f}")
        done
    done
    [[ ${#files[@]} -gt 0 ]] || return 0
    { grep -lsE 'NewAlertmanagerScenario|e2e\.NewScenario|StartPublicGitRemote' "${files[@]}" 2>/dev/null || true; } | while IFS= read -r file; do
        awk '
            /^func / { name = ($0 ~ /^func TestIntegration[A-Za-z0-9_]*\(/) ? $2 : ""; sub(/\(.*/, "", name) }
            name != "" && /NewAlertmanagerScenario|e2e\.NewScenario|StartPublicGitRemote/ { print name; name = "" }
        ' "${file}"
    done | sort -u
}

# When ENACT_EXECUTED_TARGETS_FILE is set on a no-arg whole-suite shard, run `go test -json`
# and stream each event's Output verbatim to stdout while recording ONLY passing top-level
# executed tests (`Action == "pass"`, non-empty `Test` with no `/`) as `<repo-dir>::<Test>`.
# On non-zero exit, clear the manifest so failed runs never land complete evidence.
run_whole_go_test() {
    local lock_fd="${1}"
    shift
    if [[ "${no_arg_whole}" -eq 1 && -n "${ENACT_EXECUTED_TARGETS_FILE:-}" ]]; then
        mkdir -p "$(dirname "${ENACT_EXECUTED_TARGETS_FILE}")"
        rm -f "${ENACT_EXECUTED_TARGETS_FILE}"
        local go_status=0 filter_status=0
        set +e
        if [[ "${lock_fd}" == "9" ]]; then
            go test -json "$@" 9>&-
        else
            go test -json "$@"
        fi | python3 -u -c '
import json, os, sys
module = sys.argv[1]
out_path = sys.argv[2]
emit_json = bool(os.environ.get("ENACT_PR_UNIT_BINDINGS"))
passed = set()
for line in sys.stdin:
    try:
        ev = json.loads(line)
    except Exception:
        sys.stdout.write(line)
        sys.stdout.flush()
        continue
    if emit_json:
        sys.stdout.write(line)
        sys.stdout.flush()
    else:
        out = ev.get("Output")
        if out is not None:
            sys.stdout.write(out)
            sys.stdout.flush()
    if ev.get("Action") == "pass":
        test = ev.get("Test") or ""
        pkg = ev.get("Package") or ""
        if test and "/" not in test and pkg:
            if pkg == module:
                rel = "."
            elif pkg.startswith(module + "/"):
                rel = pkg[len(module) + 1:]
            else:
                rel = pkg
            passed.add(f"{rel}::{test}")
if passed:
    with open(out_path, "w", encoding="utf-8") as f:
        for item in sorted(passed):
            f.write(item + "\n")
' "${module}" "${ENACT_EXECUTED_TARGETS_FILE}"
        local ps=("${PIPESTATUS[@]}")
        go_status="${ps[0]}"
        filter_status="${ps[1]}"
        set -e
        if [[ "${go_status}" -ne 0 ]]; then
            rm -f "${ENACT_EXECUTED_TARGETS_FILE}"
            return "${go_status}"
        fi
        if [[ "${filter_status}" -ne 0 ]]; then
            rm -f "${ENACT_EXECUTED_TARGETS_FILE}"
            return "${filter_status}"
        fi
        return 0
    fi
    if [[ "${lock_fd}" == "9" ]]; then
        go test ${go_json_flag[@]+"${go_json_flag[@]}"} "$@" 9>&-
    else
        exec go test ${go_json_flag[@]+"${go_json_flag[@]}"} "$@"
    fi
}

# Gate 81+ exact-cover PR receipt binding (`GoObservedFileIndex`) requires per-test
# outcomes with Package hints (`go test -json`) so multi-package shards disambiguate cleanly.
# Gate 108 package-level monolith sub-sharding also consumes per-test durations from
# `go test -json` on push/CI runs (skip when ENACT_TEST_VERBOSE expects plain `--- PASS:`).
go_json_flag=()
[[ -z "${ENACT_TEST_VERBOSE:-}" && ( -n "${ENACT_PR_UNIT_BINDINGS:-}" || -n "${CI:-}" ) ]] && go_json_flag=(-json)

case "${suite}" in
    base | backend)
        extra=()
        # TestFeatureToggleFiles rewrites tracked pkg/services/featuremgmt/toggles_gen.json
        # without a trailing LF, unsettling recorded backend footprints (272-codex/273-opus).
        # It already runs in backend:codegen (feature-toggles) with a restore trap.
        [[ "${suite}" == backend ]] && extra+=(-skip '^TestFeatureToggleFiles$')
        [[ -n "${ENACT_FOOTPRINT_DIR:-}" || "${has_named}" -eq 1 ]] && extra+=(-count=1)
        # The recall harness reads each test's own outcome (`--- PASS: TestX`).
        [[ -n "${ENACT_TEST_VERBOSE:-}" ]] && extra+=(-v)
        if [[ "${has_named}" -eq 1 ]]; then
            # A shard with named targets (possibly mixed with whole-package targets): run
            # whole-selected packages without `-run`, and run named-only packages in argv-safe
            # chunks so `-run` never exceeds Linux's 128 KiB MAX_ARG_STRLEN.
            status=0
            if [[ ${#whole[@]} -gt 0 ]]; then
                go test -vet=off -short -timeout=30m ${go_json_flag[@]+"${go_json_flag[@]}"} ${extra[@]+"${extra[@]}"} "${whole[@]}" || status=$?
            fi
            if [[ ${#partial[@]} -gt 0 ]]; then
                run_named_chunks "" go test -vet=off -short -timeout=30m ${go_json_flag[@]+"${go_json_flag[@]}"} ${extra[@]+"${extra[@]}"} -- "${partial[@]}" || status=$?
            fi
            exit "${status}"
        fi
        run_whole_go_test "" -vet=off -short -timeout=30m ${extra[@]+"${extra[@]}"} "${packages[@]}"
        ;;
    integration)
        db="${GRAFANA_TEST_DB:-sqlite}"
        # enve.cue's PGVECTOR_TEST_DB names the postgres service's vector database, which only
        # the postgres suite starts: elsewhere the pgvector tests (resource's shared vector
        # store) would dial a server that isn't there instead of skipping.
        [[ "${db}" == postgres ]] || unset PGVECTOR_TEST_DB
        skip="$(docker_tests)"
        if [[ -n "${skip}" ]]; then
            echo "go-test.sh: $(echo "${skip}" | wc -l | tr -d ' ') integration test(s) start a Docker container, skipped: $(echo "${skip}" | paste -sd ' ' -)" >&2
            skip="^($(echo "${skip}" | paste -sd '|' -))\$"
        else
            skip='^$'
        fi
        run_integration() {
            local lock_fd="${1}"
            shift
            if [[ "${has_named}" -eq 1 ]]; then
                # A shard with named targets (possibly mixed with whole-package targets): run
                # whole-selected packages with `^TestIntegration` and named-only packages in
                # argv-safe chunks so `-run` never exceeds Linux's 128 KiB MAX_ARG_STRLEN.
                local status=0
                if [[ ${#whole[@]} -gt 0 ]]; then
                    if [[ "${lock_fd}" == "9" ]]; then
                        go test -vet=off -count=1 "$@" ${go_json_flag[@]+"${go_json_flag[@]}"} ${ENACT_TEST_VERBOSE:+-v} -timeout=12m -run '^TestIntegration' -skip "${skip}" "${whole[@]}" 9>&- || status=$?
                    else
                        go test -vet=off -count=1 "$@" ${go_json_flag[@]+"${go_json_flag[@]}"} ${ENACT_TEST_VERBOSE:+-v} -timeout=12m -run '^TestIntegration' -skip "${skip}" "${whole[@]}" || status=$?
                    fi
                fi
                if [[ ${#partial[@]} -gt 0 ]]; then
                    run_named_chunks "${lock_fd}" go test -vet=off -count=1 "$@" ${go_json_flag[@]+"${go_json_flag[@]}"} ${ENACT_TEST_VERBOSE:+-v} -timeout=12m -skip "${skip}" -- "${partial[@]}" || status=$?
                fi
                return "${status}"
            fi
            run_whole_go_test "${lock_fd}" -vet=off -count=1 "$@" ${ENACT_TEST_VERBOSE:+-v} -timeout=12m -run '^TestIntegration' -skip "${skip}" "${packages[@]}"
        }
        run_integration_with_flake_retry() {
            local lock_fd="${1}"
            shift
            local retry_log rc=0
            retry_log="$(mktemp "${TMPDIR:-/tmp}/enact-go-int-log.XXXXXX")"
            set +e
            run_integration "${lock_fd}" "$@" 2>&1 | tee "${retry_log}"
            rc="${PIPESTATUS[0]}"
            set -e
            if (( rc != 0 )); then
                local candidates=""
                if candidates="$(flake_check_go_failures "${retry_log}")" && [[ -n "${candidates}" ]]; then
                    local all_passed=1 pkg tname r_start r_end r_rc
                    while IFS=$'\t' read -r pkg tname; do
                        [[ -n "${pkg}" && -n "${tname}" ]] || continue
                        r_start="$(date +%s)"
                        r_rc=0
                        if [[ "${lock_fd}" == "9" ]]; then
                            go test -vet=off -count=1 -p=1 ${go_json_flag[@]+"${go_json_flag[@]}"} ${ENACT_TEST_VERBOSE:+-v} -timeout=12m -run "^${tname}\$" -skip "${skip}" "${pkg}" 9>&- || r_rc=$?
                        else
                            go test -vet=off -count=1 -p=1 ${go_json_flag[@]+"${go_json_flag[@]}"} ${ENACT_TEST_VERBOSE:+-v} -timeout=12m -run "^${tname}\$" -skip "${skip}" "${pkg}" || r_rc=$?
                        fi
                        r_end="$(date +%s)"
                        if (( r_rc == 0 )); then
                            flake_log_retry_outcome passed "${tname}" "${rc}" "${r_rc}" "$((r_end - r_start))"
                        else
                            flake_log_retry_outcome failed "${tname}" "${rc}" "${r_rc}" "$((r_end - r_start))"
                            all_passed=0
                        fi
                    done <<< "${candidates}"
                    (( all_passed == 1 )) && rc=0
                fi
            fi
            rm -f "${retry_log}"
            return "${rc}"
        }
        if [[ "${db}" == sqlite ]]; then
            # Cap package parallelism to max(1, nproc - 1) to reduce CPU/IO contention
            # and SQLITE_BUSY races during concurrent Grafana test server migrations.
            sqlite_cpus="$(nproc 2>/dev/null || sysctl -n hw.ncpu 2>/dev/null || echo 2)"
            sqlite_p=$(( sqlite_cpus > 1 ? sqlite_cpus - 1 : 1 ))
            run_integration_with_flake_retry "" "-p=${sqlite_p}"
            exit $?
        fi
        t_compile="$(date +%s)"
        # Compile first, as upstream does, so the turn at the database is the tests' alone, and
        # a package that doesn't compile fails the shard before it takes the server. Compile
        # only: `go test -run='^$'` also linked every test binary and threw it away (go caches
        # no linked test binary), so each package was linked here and again by its worker.
        go list -export -test "${packages[@]}" >/dev/null
        # One lock per database server (its port), host-wide. /tmp, not TMPDIR: callers export
        # different ones. The kernel releases a flock with its holder, however it dies: a killed
        # Linux job is SIGKILLed (bwrap's --die-with-parent), so no cleanup trap runs, and a
        # lock directory's stale-pid takeover trusts a pid the host may have reused. flock is
        # the env's.
        locks="/tmp/grafana-locks-$(id -u)"
        mkdir -p "${locks}"
        case "${db}" in
            postgres) port="${POSTGRES_PORT:-}" ;;
            mysql) port="${MYSQL_PORT:-}" ;;
            *) port="" ;;
        esac
        exec 9>>"${locks}/${db}-tests-${port}.flock"
        t_wait="$(date +%s)"
        flock 9
        t_held="$(date +%s)"
        echo "go-test.sh: ${db} compile=$((t_wait - t_compile))s lock_wait=$((t_held - t_wait))s lock_acquired=${t_held}" >&2
        # Held by this script alone: a process the tests leave running doesn't keep it.
        # Run DB-aware parallel streams (2w on 2c, 4w PG / 3w MySQL on 4c+) against isolated
        # per-worker databases using a dynamic flock work queue ordered heaviest-first (LPT).
        db_workers="$(detect_db_workers "${db}")"
        if [[ "${no_arg_whole}" -eq 1 && -n "${ENACT_EXECUTED_TARGETS_FILE:-}" ]]; then
            db_workers=1
        fi
        if [[ "${has_named}" -eq 1 ]]; then
            _total_units=$(( ${#whole[@]} + ${#partial[@]} ))
        else
            _total_units="${#packages[@]}"
        fi
        _is_monolith_pkg() {
            case "$1" in
                *pkg/tests/apis/iam/user|*pkg/tests/api/alerting|*pkg/tests/apis/dashboard/integration|*pkg/services/authz/zanzana/server|*pkg/storage/unified/testing|*pkg/storage/unified/resource) return 0 ;;
                *) return 1 ;;
            esac
        }
        _has_monolith=0
        if [[ "${has_named}" -eq 1 ]]; then
            for _u in "${whole[@]}"; do _is_monolith_pkg "${_u}" && _has_monolith=1 && break; done
        else
            for _u in "${packages[@]}"; do _is_monolith_pkg "${_u}" && _has_monolith=1 && break; done
        fi
        if (( _has_monolith == 0 && db_workers > _total_units )); then
            db_workers="${_total_units}"
        fi
        if (( db_workers <= 1 )); then
            run_integration_with_flake_retry "9" -p=1
            exit $?
        fi
        worker_gmp="$(detect_worker_gomaxprocs "${db_workers}")"
        worker_gomemlimit="$(detect_worker_gomemlimit "${db_workers}")"
        go_exec_flag=()
        bin_env_prefix=()
        if [[ -n "${worker_gomemlimit}" ]]; then
            go_exec_flag=(-exec "env GOMEMLIMIT=${worker_gomemlimit}")
            bin_env_prefix=(env "GOMEMLIMIT=${worker_gomemlimit}")
        fi
        echo "go-test.sh: running ${db} integration suite across ${db_workers} dynamic-queue DB worker(s) (${_total_units} unit(s), worker GOMAXPROCS=${worker_gmp}, test GOMEMLIMIT=${worker_gomemlimit:-unset})" >&2
        multi_tmp="$(mktemp -d "${TMPDIR:-/tmp}/enact-db-workers.XXXXXX")"
        trap 'rm -rf "${multi_tmp}"' EXIT
        # Order known heaviest packages first (LPT) so they launch at t=0 instead of at the tail.
        _unit_prio() {
            case "$1" in
                *pkg/tests/apis/iam/user*) echo 0 ;;
                *pkg/tests/apis/dashboard/integration*) echo 1 ;;
                *pkg/storage/unified/testing*) echo 2 ;;
                *pkg/storage/unified/resource*) echo 3 ;;
                *pkg/tests/api/alerting*|*pkg/tests/apis/alerting*) echo 4 ;;
                *pkg/services/ngalert*) echo 5 ;;
                *pkg/api|*pkg/api/*) echo 6 ;;
                *) echo 9 ;;
            esac
        }
        _enqueue_whole() {
            local item="$1" prio="$2" rel_dir slug bin_path tname count=0
            if _is_monolith_pkg "${item}"; then
                rel_dir="${item#github.com/grafana/grafana/}"
                rel_dir="${rel_dir#./}"
                slug="$(printf '%s' "${rel_dir}" | tr '/.' '__')"
                bin_path="${multi_tmp}/${slug}.test"
                if [[ -d "${rel_dir}" ]] && go test -vet=off -c -o "${bin_path}" "${item}" 9>&- >&2; then
                    while IFS= read -r tname; do
                        [[ "${tname}" == TestIntegration* ]] || continue
                        printf '%s\tT\t%s\t%s\t%s\t%s\n' "${prio}" "${bin_path}" "${rel_dir}" "${item}" "${tname}" >>"${multi_tmp}/queue.raw"
                        count=$((count + 1))
                    done < <("${bin_path}" -test.list '^TestIntegration' 2>/dev/null)
                fi
                if (( count > 0 )); then
                    echo "go-test.sh: split monolith ${item} into ${count} per-test queue units" >&2
                    return 0
                fi
            fi
            printf '%s\tW\t%s\n' "${prio}" "${item}" >>"${multi_tmp}/queue.raw"
        }
        : >"${multi_tmp}/queue.raw"
        if [[ "${has_named}" -eq 1 ]]; then
            for item in "${whole[@]}"; do _enqueue_whole "${item}" "$(_unit_prio "${item}")"; done
            for item in "${partial[@]}"; do printf '%s\tP\t%s\n' "$(_unit_prio "${item}")" "${item}" >>"${multi_tmp}/queue.raw"; done
        else
            for item in "${packages[@]}"; do _enqueue_whole "${item}" "$(_unit_prio "${item}")"; done
        fi
        LC_ALL=C sort -s -t $'\t' -k1,1n "${multi_tmp}/queue.raw" | cut -f2- >"${multi_tmp}/queue.txt"
        echo 0 >"${multi_tmp}/queue.idx"
        w_pids=()
        for (( w = 1; w <= db_workers; w++ )); do
            (
                export GOMAXPROCS="${worker_gmp}"
                w_start="$(date +%s)"
                w_count=0
                if [[ "${db}" == postgres ]]; then
                    export POSTGRES_DB="grafanatest_${w}"
                    export PGVECTOR_TEST_DB="host=${POSTGRES_HOST:-127.0.0.1} port=${POSTGRES_PORT} dbname=grafana_vectors_${w} user=grafanatest password=grafanatest sslmode=disable"
                else
                    export MYSQL_DB="grafana_tests_${w}"
                fi
                w_rc=0
                while true; do
                    line="$(
                        exec 8>>"${multi_tmp}/queue.lock"
                        flock 8
                        idx="$(cat "${multi_tmp}/queue.idx")"
                        next=$((idx + 1))
                        echo "${next}" >"${multi_tmp}/queue.idx"
                        sed -n "${next}p" "${multi_tmp}/queue.txt"
                    )"
                    [[ -n "${line}" ]] || break
                    kind="${line%%$'\t'*}"
                    rest="${line#*$'\t'}"
                    u_start="$(date +%s)"
                    u_rc=0
                    u_log="${multi_tmp}/w${w}_u.out"
                    : >"${u_log}"
                    u_fallback_pkg=""
                    if [[ "${kind}" == T ]]; then
                        IFS=$'\t' read -r bin_path rel_dir pkg_import tname <<< "${rest}"
                        item="${pkg_import}::${tname}"
                        u_fallback_pkg="${pkg_import}"
                        if [[ ${#go_json_flag[@]} -gt 0 ]]; then
                            ( set -o pipefail; cd "${rel_dir}" && ${bin_env_prefix[@]+"${bin_env_prefix[@]}"} "${bin_path}" -test.v -test.count=1 -test.timeout=12m -test.run "^${tname}\$" -test.skip "${skip}" 9>&- 2>&1 | go tool test2json -t -p "${pkg_import}" ) >"${u_log}" || u_rc=$?
                        else
                            ( cd "${rel_dir}" && ${bin_env_prefix[@]+"${bin_env_prefix[@]}"} "${bin_path}" ${ENACT_TEST_VERBOSE:+-test.v} -test.count=1 -test.timeout=12m -test.run "^${tname}\$" -test.skip "${skip}" 9>&- ) >"${u_log}" 2>&1 || u_rc=$?
                        fi
                    elif [[ "${kind}" == W ]]; then
                        item="${rest}"
                        u_fallback_pkg="${item}"
                        go test -vet=off -count=1 -p=1 ${go_exec_flag[@]+"${go_exec_flag[@]}"} ${go_json_flag[@]+"${go_json_flag[@]}"} ${ENACT_TEST_VERBOSE:+-v} -timeout=12m -run '^TestIntegration' -skip "${skip}" "${item}" 9>&- >"${u_log}" 2>&1 || u_rc=$?
                    else
                        item="${rest}"
                        u_fallback_pkg="${item}"
                        run_named_chunks "9" go test -vet=off -count=1 -p=1 ${go_exec_flag[@]+"${go_exec_flag[@]}"} ${go_json_flag[@]+"${go_json_flag[@]}"} ${ENACT_TEST_VERBOSE:+-v} -timeout=12m -skip "${skip}" -- "${item}" >"${u_log}" 2>&1 || u_rc=$?
                    fi
                    cat "${u_log}"
                    if (( u_rc != 0 )); then
                        u_candidates=""
                        if u_candidates="$(flake_check_go_failures "${u_log}" "${u_fallback_pkg}")" && [[ -n "${u_candidates}" ]]; then
                            u_all_passed=1
                            while IFS=$'\t' read -r r_pkg r_tname; do
                                [[ -n "${r_pkg}" && -n "${r_tname}" ]] || continue
                                r_start="$(date +%s)"
                                r_rc=0
                                if [[ "${kind}" == T ]]; then
                                    if [[ ${#go_json_flag[@]} -gt 0 ]]; then
                                        ( set -o pipefail; cd "${rel_dir}" && ${bin_env_prefix[@]+"${bin_env_prefix[@]}"} "${bin_path}" -test.v -test.count=1 -test.timeout=12m -test.run "^${r_tname}\$" -test.skip "${skip}" 9>&- 2>&1 | go tool test2json -t -p "${r_pkg}" ) || r_rc=$?
                                    else
                                        ( cd "${rel_dir}" && ${bin_env_prefix[@]+"${bin_env_prefix[@]}"} "${bin_path}" ${ENACT_TEST_VERBOSE:+-test.v} -test.count=1 -test.timeout=12m -test.run "^${r_tname}\$" -test.skip "${skip}" 9>&- ) || r_rc=$?
                                    fi
                                else
                                    go test -vet=off -count=1 -p=1 ${go_exec_flag[@]+"${go_exec_flag[@]}"} ${go_json_flag[@]+"${go_json_flag[@]}"} ${ENACT_TEST_VERBOSE:+-v} -timeout=12m -run "^${r_tname}\$" -skip "${skip}" "${r_pkg}" 9>&- || r_rc=$?
                                fi
                                r_end="$(date +%s)"
                                if (( r_rc == 0 )); then
                                    flake_log_retry_outcome passed "${r_tname}" "${u_rc}" "${r_rc}" "$((r_end - r_start))"
                                else
                                    flake_log_retry_outcome failed "${r_tname}" "${u_rc}" "${r_rc}" "$((r_end - r_start))"
                                    u_all_passed=0
                                fi
                            done <<< "${u_candidates}"
                            (( u_all_passed == 1 )) && u_rc=0
                        fi
                    fi
                    u_end="$(date +%s)"
                    w_count=$((w_count + 1))
                    (( u_rc != 0 )) && w_rc="${u_rc}"
                    echo "[db-worker ${w}/${db_workers}] unit=${item} rc=${u_rc} dur=$((u_end - u_start))s" >&2
                done
                w_end="$(date +%s)"
                echo "[db-worker ${w}/${db_workers}] done (units=${w_count}, rc=${w_rc}, $((w_end - w_start))s)" >&2
                exit "${w_rc}"
            ) >"${multi_tmp}/w${w}.out" &
            w_pids+=("$!")
        done
        multi_rc=0
        for (( idx = 0; idx < ${#w_pids[@]}; idx++ )); do
            wait "${w_pids[idx]}" || multi_rc=$?
        done
        for (( w = 1; w <= db_workers; w++ )); do
            [[ -f "${multi_tmp}/w${w}.out" ]] && cat "${multi_tmp}/w${w}.out"
        done
        exit "${multi_rc}"
        ;;
    *)
        echo "unknown suite: ${suite}" >&2
        exit 2
        ;;
esac
