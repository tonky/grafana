#!/usr/bin/env bash
# The tests a jest component's change selects (its target_scope rule command, run when enact
# plans): the component's tests jest relates to the changed files, by jest's own module
# graph (`jest --listTests --findRelatedTests`, through jest.sh, so the selection is what the
# run takes). A file no test imports selects none: no test of the component can tell its
# change, and the job is left out instead of failing on targets that test nothing (a core
# plugin's plugin.json, which the Go backend reads and its suites select; the API specs
# under public/, which the API docs page fetches by URL).
#
#   helpers/jest-related.sh <project> <tests>... -- <changed file>...
#
# <project> and <tests> are the component's jest.sh arguments, the changed files
# repository-relative (enact's {changed_files}). Prints one repository-relative test file
# per line.
#
# jest needs the pnpm workspace installed, so the components' target_scope selects in the
# job (`select_in_job`): enact runs this after the job's prepare, never in CI's detect job,
# which installs nothing. Without node_modules there is no graph to ask, and it fails (the
# job then runs its suite whole).
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

args=()
while [[ $# -gt 0 && "$1" != "--" ]]; do args+=("$1"); shift; done
[[ $# -gt 0 ]] && shift
[[ ${#args[@]} -ge 2 ]] || { echo "usage: jest-related.sh <project> <tests>... -- <changed file>..." >&2; exit 2; }
[[ $# -gt 0 ]] || exit 0

# Fast path: when every changed file is an existing test file, return those matching
# this component's <tests> roots (less `!`-excluded paths) without booting Jest or
# crawling haste-map (matches jest.sh's all_test_files exact-target path).
all_existing_tests=1
changed_rel=()
for arg in "$@"; do
    rel="${arg#./}"
    if [[ ! -f "${rel}" ]]; then
        rel="$(repo_paths "${arg}")"
        rel="${rel#./}"
    fi
    changed_rel+=("${rel}")
    case "${rel}" in
        *.test.ts | *.test.tsx | *.test.js | *.test.jsx | *.spec.ts | *.spec.tsx | *.spec.js | *.spec.jsx)
            [[ -f "${rel}" ]] || all_existing_tests=0
            ;;
        *)
            all_existing_tests=0
            ;;
    esac
done

if [[ "${all_existing_tests}" -eq 1 ]]; then
    included=()
    excluded=()
    for t in "${args[@]:1}"; do
        case "${t}" in '!'*) excluded+=("${t#!}") ;; *) included+=("${t}") ;; esac
    done
    inc_rel=()
    if [[ ${#included[@]} -gt 0 ]]; then
        while IFS= read -r p; do inc_rel+=("${p#./}"); done < <(repo_paths "${included[@]}")
    fi
    exc_rel=()
    if [[ ${#excluded[@]} -gt 0 ]]; then
        while IFS= read -r p; do exc_rel+=("${p#./}"); done < <(repo_paths "${excluded[@]}")
    fi
    matches_any() {
        local file="$1"; shift
        local root
        for root in "$@"; do
            if [[ "${root}" == "." || "${file}" == "${root}" || "${file}" == "${root}/"* ]]; then
                return 0
            fi
        done
        return 1
    }
    matched=()
    for rel in "${changed_rel[@]}"; do
        if [[ ${#inc_rel[@]} -gt 0 ]] && matches_any "${rel}" "${inc_rel[@]}"; then
            if [[ ${#exc_rel[@]} -eq 0 ]] || ! matches_any "${rel}" "${exc_rel[@]}"; then
                matched+=("${rel}")
            fi
        fi
    done
    if [[ ${#matched[@]} -gt 0 ]]; then
        printf '%s\n' "${matched[@]}" | sort -u
    fi
    exit 0
fi

if [[ ! -d node_modules/jest ]]; then
    echo "jest-related.sh: no node_modules/jest: install the pnpm workspace first" >&2
    exit 1
fi

# jest prints absolute paths, resolved (macOS's /tmp is /private/tmp); its warnings
# (jest-haste-map's) share stdout and start otherwise.
listed="$(JEST_LIST=1 enve run --locked -q -- helpers/jest.sh "${args[0]}" 1 1 "${args[@]:1}" -- "$@")"
logical="${GRAFANA_ROOT}/"
physical="$(pwd -P)/"
while IFS= read -r line; do
    case "${line}" in
        "${logical}"*) printf '%s\n' "${line#"${logical}"}" ;;
        "${physical}"*) printf '%s\n' "${line#"${physical}"}" ;;
        /*) echo "jest-related.sh: ${line} is outside ${GRAFANA_ROOT}" >&2; exit 1 ;;
    esac
done <<<"${listed}" | sort -u
