#!/usr/bin/env bash
# Runs Grafana frontend's 3 independent lint checks in parallel with exact per-check
# file filters (matching components.cue's previous sequential tasks):
#   1. eslint / prettier / stylelint (helpers/frontend-lint.sh)
#   2. root i18n-verify (i18next-cli extract --sync-primary --ci --dry-run)
#   3. circular-dependencies (madge --circular <= 254)
set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/.." || exit 1

changed=("$@")
run_eslint=0
run_i18n=0
run_madge=0
eslint_files=()

if [[ ${#changed[@]} -eq 0 || " ${changed[*]} " == *" . "* ]]; then
    # No changed-file list: run all 3 checks on everything.
    eslint_files=(.)
    run_eslint=1
    run_i18n=1
    run_madge=1
else
    for f in "${changed[@]}"; do
        case "${f}" in
            *.ts|*.tsx|*.js|*.jsx|*.mjs|*.cjs|*.json|*.scss|*.md|*.mdx)
                run_eslint=1
                eslint_files+=("${f}")
                ;;
        esac

        # i18n-verify: include public/locales/en-US/grafana.json, public/**/*.{ts,tsx}
        # exclude **/*.{test,spec}.{ts,tsx}, public/lib/monaco/**, public/app/extensions/**, public/app/plugins/datasource/**
        case "${f}" in
            public/locales/en-US/grafana.json)
                run_i18n=1
                ;;
            public/*.ts|public/*.tsx)
                case "${f}" in
                    *.test.ts|*.test.tsx|*.spec.ts|*.spec.tsx|public/lib/monaco/*|public/app/extensions/*|public/app/plugins/datasource/*) ;;
                    *) run_i18n=1 ;;
                esac
                ;;
        esac

        # circular-dependencies: include public/app/**/*.{ts,tsx}
        # exclude public/app/plugins/datasource/{azuremonitor,grafana-testdata-datasource,graphite}/**, **/*.{test,spec}.{ts,tsx}
        case "${f}" in
            public/app/*.ts|public/app/*.tsx)
                case "${f}" in
                    *.test.ts|*.test.tsx|*.spec.ts|*.spec.tsx|public/app/plugins/datasource/azuremonitor/*|public/app/plugins/datasource/grafana-testdata-datasource/*|public/app/plugins/datasource/graphite/*) ;;
                    *) run_madge=1 ;;
                esac
                ;;
        esac
    done
fi

if [[ "${run_eslint}" -eq 0 && "${run_i18n}" -eq 0 && "${run_madge}" -eq 0 ]]; then
    echo "[frontend-lint-all] no matching files for eslint, i18n-verify, or circular-dependencies; skipping" >&2
    exit 0
fi

tmp_dir="$(mktemp -d "${RUNNER_TEMP:-/tmp}/frontend-lint-all.XXXXXX")"
trap 'rm -rf "${tmp_dir}"' EXIT

pids=()
names=()
logs=()

launch() {
    local name="$1"
    shift
    local log="${tmp_dir}/${name}.log"
    names+=("${name}")
    logs+=("${log}")
    (
        t0="$(date +%s)"
        rc=0
        "$@" >"${log}" 2>&1 || rc=$?
        t1="$(date +%s)"
        printf '[frontend-lint-all] %s finished in %ds (rc=%d)\n' "${name}" "$((t1 - t0))" "${rc}" >>"${log}"
        exit "${rc}"
    ) &
    pids+=("$!")
}

if [[ "${run_eslint}" -eq 1 ]]; then
    launch "eslint" helpers/frontend-lint.sh "${eslint_files[@]}"
fi

if [[ "${run_i18n}" -eq 1 ]]; then
    launch "i18n-verify" env LANG=en_US.UTF-8 pnpm exec i18next-cli extract --sync-primary --ci --dry-run
fi

if [[ "${run_madge}" -eq 1 ]]; then
    run_madge_cmd() {
        local out count
        out="$(pnpm exec madge --circular --extensions ts,tsx --no-count --no-spinner . 2>&1)" && return 0
        count="$(printf '%s\n' "${out}" | sed -n 's/.*Found \([0-9]*\) circular.*/\1/p')"
        printf '%s\n' "${out}"
        [[ -n "${count}" && "${count}" -le 254 ]]
    }
    launch "circular-dependencies" run_madge_cmd
fi

overall_rc=0
for i in "${!pids[@]}"; do
    rc=0
    wait "${pids[$i]}" || rc=$?
    echo "=== [frontend-lint-all] ${names[$i]} (rc=${rc}) ==="
    cat "${logs[$i]}"
    if [[ "${rc}" -ne 0 ]]; then
        overall_rc=1
    fi
done

exit "${overall_rc}"
