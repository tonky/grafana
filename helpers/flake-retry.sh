#!/usr/bin/env bash
# Policy A targeted in-job flake retry (quarantined allowlist).
# Sourced by helpers/go-test.sh and helpers/jest.sh.
#
# Strict contract:
# - Never retries if ANY failed test is outside the allowlist, or if 0 test failures
#   could be parsed (e.g. build error, panic, OOM, or harness crash).
# - Re-runs ONLY the exact failed test ID(s) at most ONCE while workspace/DB are hot.
# - Emits a structured diagnostic line on stderr:
#     [enact-flake-retry] passed_on_retry=<test_id> original_rc=<rc> retry_dur_s=<sec>
#     [enact-flake-retry] failed_on_retry=<test_id> original_rc=<rc> retry_rc=<rc> retry_dur_s=<sec>

_flake_quarantine_path() {
    if [[ -n "${ENACT_FLAKE_QUARANTINE_FILE:-}" ]]; then
        printf '%s\n' "${ENACT_FLAKE_QUARANTINE_FILE}"
    else
        printf '%s/helpers/flake-quarantine.json\n' "${GRAFANA_ROOT:-.}"
    fi
}

# flake_log_retry_outcome <passed|failed> <test_id> <original_rc> <retry_rc> <retry_dur_s>
flake_log_retry_outcome() {
    local outcome="$1" tid="$2" orig_rc="$3" retry_rc="$4" dur="$5"
    if [[ "${outcome}" == "passed" ]]; then
        printf '[enact-flake-retry] passed_on_retry=%s original_rc=%s retry_dur_s=%s\n' "${tid}" "${orig_rc}" "${dur}" >&2
    else
        printf '[enact-flake-retry] failed_on_retry=%s original_rc=%s retry_rc=%s retry_dur_s=%s\n' "${tid}" "${orig_rc}" "${retry_rc}" "${dur}" >&2
    fi
}

# flake_check_go_failures <log_file> [fallback_pkg]
# Prints "<pkg>\t<TestName>" lines for every failed top-level test if and only if:
#   1) At least one failed top-level test was parsed, AND
#   2) No package failed without a parsed test (e.g. build/setup failure or panic), AND
#   3) Every failed top-level test is listed in flake-quarantine.json under runner=="go-integration".
# Exits 0 if eligible for targeted retry, 1 otherwise.
flake_check_go_failures() {
    local log_file="$1"
    local fallback_pkg="${2:-}"
    local qfile
    qfile="$(_flake_quarantine_path)"
    [[ -f "${log_file}" && -f "${qfile}" ]] || return 1
    python3 - "${qfile}" "${log_file}" "${fallback_pkg}" <<'PY'
import json, re, sys

qfile, log_file, fallback_pkg = sys.argv[1], sys.argv[2], sys.argv[3]
try:
    with open(qfile, "r", encoding="utf-8") as f:
        data = json.load(f)
except Exception:
    sys.exit(1)

allowed = {
    e["test_id"]
    for e in data.get("entries", [])
    if e.get("runner") == "go-integration" and e.get("test_id")
}
if not allowed:
    sys.exit(1)

failed_tests = {}   # (pkg, top_test) -> True
failed_pkgs = set() # pkgs that reported package-level fail
test_pkgs = set()   # pkgs that reported at least one test-level fail
saw_build_or_fatal = False

re_plain_fail = re.compile(r"---\s+FAIL:\s+([A-Za-z0-9_./-]+)\s+\(")
re_plain_pkg_fail = re.compile(r"^FAIL\t(\S+)\s+")

with open(log_file, "r", encoding="utf-8", errors="replace") as f:
    for raw in f:
        line = raw.strip()
        if not line:
            continue
        if line.startswith("{"):
            try:
                ev = json.loads(line)
            except Exception:
                continue
            action = ev.get("Action")
            pkg = ev.get("Package") or fallback_pkg
            test = ev.get("Test") or ""
            if action == "fail":
                if test:
                    top = test.split("/", 1)[0]
                    if pkg:
                        failed_tests[(pkg, top)] = True
                        test_pkgs.add(pkg)
                    else:
                        saw_build_or_fatal = True
                elif pkg:
                    failed_pkgs.add(pkg)
            elif action == "output":
                out = ev.get("Output") or ""
                if "[build failed]" in out or "[setup failed]" in out:
                    saw_build_or_fatal = True
        else:
            if "[build failed]" in line or "[setup failed]" in line:
                saw_build_or_fatal = True
            m = re_plain_fail.search(line)
            if m:
                top = m.group(1).split("/", 1)[0]
                if fallback_pkg:
                    failed_tests[(fallback_pkg, top)] = True
                    test_pkgs.add(fallback_pkg)
                else:
                    saw_build_or_fatal = True
            mp = re_plain_pkg_fail.match(line)
            if mp:
                failed_pkgs.add(mp.group(1))

# Refuse retry on build/setup errors or packages that failed without any named test failure (e.g. panic/timeout outside test).
if saw_build_or_fatal or not failed_tests:
    sys.exit(1)
if failed_pkgs - test_pkgs:
    sys.exit(1)

# Require EVERY failed test to be in the quarantined allowlist.
for pkg, top in sorted(failed_tests):
    if top not in allowed:
        sys.exit(1)

for pkg, top in sorted(failed_tests):
    print(f"{pkg}\t{top}")
PY
}

# flake_check_jest_failures <log_file>
# Prints "<test_path>\t<matched_id>" lines for every failed Jest test file if and only if:
#   1) At least one failed Jest test file ("FAIL <path>") was parsed, AND
#   2) Every failed Jest test file matches an entry in flake-quarantine.json under runner=="jest"
#      (matched by exact path or basename).
# Exits 0 if eligible for targeted retry, 1 otherwise.
flake_check_jest_failures() {
    local log_file="$1"
    local qfile
    qfile="$(_flake_quarantine_path)"
    [[ -f "${log_file}" && -f "${qfile}" ]] || return 1
    python3 - "${qfile}" "${log_file}" <<'PY'
import json, os, re, sys

qfile, log_file = sys.argv[1], sys.argv[2]
try:
    with open(qfile, "r", encoding="utf-8") as f:
        data = json.load(f)
except Exception:
    sys.exit(1)

allowed = [
    e["test_id"]
    for e in data.get("entries", [])
    if e.get("runner") == "jest" and e.get("test_id")
]
if not allowed:
    sys.exit(1)

# Strip ANSI escape codes before matching Jest's `FAIL path/to/file.test.tsx`.
re_ansi = re.compile(r"\x1b\[[0-9;]*[A-Za-z]")
re_fail = re.compile(r"^\s*FAIL\s+(\S+\.(?:test|spec)\.[A-Za-z0-9]+)(?:\s|$)")

failed_files = []
seen = set()
with open(log_file, "r", encoding="utf-8", errors="replace") as f:
    for raw in f:
        line = re_ansi.sub("", raw).rstrip("\r\n")
        m = re_fail.match(line)
        if m:
            path = m.group(1)
            if path not in seen:
                seen.add(path)
                failed_files.append(path)

if not failed_files:
    sys.exit(1)

matched = []
for path in failed_files:
    base = os.path.basename(path)
    hit = None
    for aid in allowed:
        if path == aid or base == aid or path.endswith("/" + aid):
            hit = aid
            break
    if hit is None:
        sys.exit(1)
    matched.append((path, hit))

for path, hit in matched:
    print(f"{path}\t{hit}")
PY
}

# flake_jest_repeatable <log of one test file's run> <test file> [quarantined]
# Prints how many tests ran if and only if the run is worth repeating alone:
#   1) Jest finished and reported failed tests in that file, which it could load, AND
#   2) every failure is a missed deadline (or the caller found all of them quarantined).
flake_jest_repeatable() {
    python3 - "$@" <<'PY'
import json, re, sys

text = re.sub(r"\x1b\[[0-9;]*[A-Za-z]", "", open(sys.argv[1], encoding="utf-8", errors="replace").read())
reports = re.findall(r"^\s*__ENACT_JEST_REPORT__(\{.*\})\s*$", text, re.M)
if len(reports) != 1:
    sys.exit(1)
r = json.loads(reports[0])
if r["wasInterrupted"] or r["numRuntimeErrorTestSuites"] or not r["numFailedTests"]:
    sys.exit(1)
if len(r["reportedFiles"]) != 1 or not r["reportedFiles"][0].endswith("/" + sys.argv[2]):
    sys.exit(1)
if sys.argv[3:] != ["quarantined"]:
    # What each failure's message starts with, right after its title: a deadline's own words, or
    # an element that never came (`waitForWrapper` alone is also in the stack of a wrong value
    # inside waitFor). An unknown block makes the counts differ.
    deadline = re.compile(
        r'[^\n]*\n\s*(?:'
        r'expect\(received\)\.toEmitValues\w*\(expected\)\s+Expected "Observable" to be "completed within \d+ms" but it did not'
        r'|(?:thrown: ")?Exceeded timeout of \d+ ms for a (?:test|hook)'
        r"|Timed out in waitFor\."
        r"|Unable to find an? .*^\s+at waitForWrapper \()",
        re.M | re.S,
    )
    failures = re.split(r"^\s*● ", text.split("__ENACT_JEST_REPORT__")[0], flags=re.M)[1:]
    if len(failures) != r["numFailedTests"] or not all(map(deadline.match, failures)):
        sys.exit(1)
print(r["numFailedTests"] + r["numPassedTests"])
PY
}

# flake_jest_all_passed <log file> <test file> <tests>: Jest reported exactly that many tests of
# that file, all passed.
flake_jest_all_passed() {
    python3 - "$@" <<'PY'
import json, re, sys

reports = re.findall(r"^\s*__ENACT_JEST_REPORT__(\{.*\})\s*$", open(sys.argv[1], encoding="utf-8", errors="replace").read(), re.M)
if len(reports) != 1:
    sys.exit(1)
r = json.loads(reports[0])
same_file = len(r["reportedFiles"]) == 1 and r["reportedFiles"][0].endswith("/" + sys.argv[2])
sys.exit(0 if same_file and r["success"] and not r["numFailedTests"] and r["numPassedTests"] == int(sys.argv[3]) else 1)
PY
}
