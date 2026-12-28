#!/usr/bin/env bash
# Does a reused Jest transform cache hide source reads with @swc/jest?
# Needs Linux with eBPF tracing. Run from a Grafana checkout with node_modules installed, inside the js
# environment (node on PATH):
#   ENACT_EXE=<enact> bash swc-cold-warm.sh <out dir> [test file...]
# Every run is the real helpers/jest.sh, which warms the haste map before it traces, so the
# haste map is warm in both arms. Only the transform cache differs:
#   cold    ENACT_JEST_NO_PERSIST_CACHE=1, a fresh footprint directory: an empty transform cache
#   cold2   the same again: the noise between two equal runs
#   prime   ENACT_JEST_CACHE_DIR=<own directory>, first run: fills it (not compared)
#   reused  the same directory again: every transform comes from the cache
# One target per call: targets of one call share a transform cache, so a second is not cold.
# Exit 0: reused reads what cold reads. 1: reused lost reads. 2: a run withheld tracing, failed,
# left no map, or the reused cache was empty: no verdict.
set -euo pipefail
out="$(mkdir -p "${1:?out dir}" && cd "$1" && pwd -P)"; shift
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
root="$(git rev-parse --show-toplevel)"; cd "${root}"
[[ "$(uname -s)" == Linux ]] || { echo "tracing needs Linux" >&2; exit 2; }
case "${out}/" in "${root}"/*) echo "the out dir must lie outside the checkout: its logs would be traced" >&2; exit 2 ;; esac
[[ -x node_modules/.bin/jest ]] || { echo "no node_modules/.bin/jest: install node_modules first" >&2; exit 2; }
targets=("$@")
[[ ${#targets[@]} -gt 0 ]] || targets=(
    public/app/features/alerting/unified/api/annotations.test.ts
    public/app/features/dashboard/api/v1.test.ts
    public/app/core/components/AppChrome/AppChrome.test.tsx
    public/app/core/assistant/useAddToAssistant.test.tsx
    packages/grafana-data/src/dataframe/processDataFrame.test.ts
    packages/grafana-ui/src/components/Button/Button.test.tsx
    packages/grafana-runtime/src/analytics/utils.test.ts
)
work="${root}/.enact/state/jest-cache-compare"
[[ ! -e "${work}" ]] || { echo "${work} exists: left from an earlier run, remove it first" >&2; exit 2; }
mkdir -p "${work}"
trap 'rm -rf "${work:?}"' EXIT
fail() { echo "ERROR $*: see its log in ${out}" >&2; exit 2; }
transforms() { find "$1" -type f -path '*jest-transform-cache*' 2>/dev/null | wc -l | tr -d ' '; }
run() { # <arm> <index> <target> <VAR=value for the cache>
    local arm="$1" i="$2" t="$3" fp="${work}/fp-$1-$2" log="${out}/$1-$2.log" tests=. rc=0 t0
    # A package's component is traced with its own directory, which narrows jest's roots.
    [[ "$t" == packages/*/* ]] && tests="$(cut -d/ -f1-2 <<<"$t")"
    mkdir -p "${fp}"; t0="$(date +%s%N)"
    env -u CI -u GITHUB_ACTIONS -u ENACT_FOOTPRINT_TARGETS -u ENACT_RECORD -u ENACT_JEST_CACHE_DIR \
        -u ENACT_JEST_NO_PERSIST_CACHE ENACT_FOOTPRINT_DIR="${fp}" ENACT_JEST_MAX_TRACE=0 \
        ENACT_JEST_RECORD_SERIAL=1 ENACT_SHARD_WORKERS=2 "$4" \
        helpers/jest.sh . 1 1 "${tests}" -- "$t" >"${log}" 2>&1 || rc=$?
    # jest.sh runs the test untraced and still exits 0 when it withholds.
    ! grep -q 'withholding recording' "${log}" || fail "${arm}-$i withheld tracing ($t)"
    grep -q 'jest.sh: recording 1 target(s)' "${log}" || fail "${arm}-$i never started tracing ($t)"
    [[ "${rc}" -eq 0 ]] || fail "${arm}-$i exited ${rc} ($t)"
    [[ -s "${fp}/jest-traced-1.json" ]] || fail "${arm}-$i left no map ($t)"
    cp "${fp}/jest-traced-1.json" "${out}/${arm}-$i.json"
    echo "${arm} $i $(( ($(date +%s%N) - t0) / 1000000 ))ms $t"
}
rm -f "${out}"/{cold,cold2,prime,reused}-*.{json,log}
i=0
for t in "${targets[@]}"; do
    [[ -f "$t" ]] || { echo "missing $t" >&2; exit 2; }
    cache="${work}/persist-$i"
    run cold "$i" "$t" ENACT_JEST_NO_PERSIST_CACHE=1
    run cold2 "$i" "$t" ENACT_JEST_NO_PERSIST_CACHE=1
    run prime "$i" "$t" "ENACT_JEST_CACHE_DIR=${cache}"
    before="$(transforms "${cache}")"
    [[ "${before}" -gt 0 ]] || fail "prime-$i left no transform cache"
    run reused "$i" "$t" "ENACT_JEST_CACHE_DIR=${cache}"
    echo "  transform cache: ${before} files reused, $(( $(transforms "${cache}") - before )) added by the reused run"
    i=$((i + 1))
done
python3 -I "${here}/compare.py" "${out}" "${#targets[@]}"
