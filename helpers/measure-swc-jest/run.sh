#!/usr/bin/env bash
# MEASUREMENT ONLY, never merge: does a reused Jest transform cache hide source reads with
# @swc/jest? It decides `analysis: jest_cache_keeps_reads` in .enact/components.cue.
# Reads caches only; writes under <out dir> and .enact/state/jest-cache-compare (removed on exit).
#
# Expected, written before the first run with @swc/jest:
#   control     hide-read.cjs makes the transformer read control.txt, a read only a cold transform
#               makes. It must be reported lost in `files` (compare.py exits 1). Anything else means
#               the comparison can't see a hidden read, and the run has no verdict (exit 2).
#   noise       0 in every field. Measured with ts-jest on the same jest 29.7.0, the same 7 test files.
#   comparison  lost=0 in files, dirs, loaded and functions: jest reads each source itself to key
#               its cache. `cache-writer` about 41 per test in `installed` and 1 in `probes` (as with
#               ts-jest): modules jest loads only to write an entry; not judged.
#   unsure      probes: swc may look for `.swcrc` beside each file it compiles. installed: @swc/core's
#               native package, if it is loaded at the first transform. Either one counts as lost.
# So: exit 0 -> the setting can become true. Exit 1 -> it stays false; the lost paths say why.
#
#   bash helpers/measure-swc-jest/run.sh <out dir outside the checkout> [test file...]
# Exit 0: a reused transform cache records what a cold one does. 1: it hides reads.
# 2: no verdict (a run failed or withheld tracing, or the control wasn't caught).
set -euo pipefail
out="${1:?out dir}"; shift
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
root="$(git rev-parse --show-toplevel)"; cd "${root}"
planted="${here#"${root}"/}/control.txt"
control_test="${SWC_CONTROL_TEST:-packages/grafana-data/src/dataframe/processDataFrame.test.ts}"

echo "=== control: the transformer also reads ${planted}"
rc=0
SWC_CONTROL_FILE="${here}/control.txt" NODE_OPTIONS="${NODE_OPTIONS:-} --require ${here}/hide-read.cjs" \
    bash "${here}/swc-cold-warm.sh" "${out}/control" "${control_test}" || rc=$?
if [[ "${rc}" -ne 1 ]] || ! grep -qxF "files"$'\t'"${planted}" "${out}/control/lost.txt"; then
    tail -n 60 "${out}"/control/*.log 2>/dev/null || true
    echo "RESULT no verdict: the control exited ${rc}, expected 1 with ${planted} lost"
    exit 2
fi
echo "control caught: ${planted} is reported as lost"

echo "=== comparison: the transformer as Grafana configures it"
rc=0
bash "${here}/swc-cold-warm.sh" "${out}/real" "$@" || rc=$?
case "${rc}" in
    0) echo "RESULT a reused transform cache records what a cold one does" ;;
    1) echo "RESULT a reused transform cache hides reads:"; cat "${out}/real/lost.txt" ;;
    *) tail -n 60 "${out}"/real/*.log 2>/dev/null || true; echo "RESULT no verdict (exit ${rc})"; rc=2 ;;
esac
exit "${rc}"
