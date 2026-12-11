#!/usr/bin/env bash
# The frontend checks of upstream's frontend-lint.yml for the changed files: prettier
# (`npm run prettier:check`'s extensions) and eslint (`npm run lint`), with the
# repository's configs, from the repository root.
#
#   helpers/frontend-lint.sh [--base <rev>] <changed file>...
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
export pnpm_config_verify_deps_before_run=false
[[ -n "${ENACT_PNPM_STORE:-}" ]] && export pnpm_config_store_dir="${ENACT_PNPM_STORE}"

base_rev="${ENACT_BASE_REV:-}"
while [[ $# -gt 0 ]]; do
    case "$1" in
        --base)
            [[ $# -ge 2 ]] || { echo "::error::frontend-lint.sh: --base requires an argument" >&2; exit 1; }
            base_rev="$2"
            shift 2
            ;;
        --base=*)
            base_rev="${1#--base=}"
            shift
            ;;
        --)
            shift
            break
            ;;
        *)
            break
            ;;
    esac
done

resolve_suppression_base() {
    if [[ -n "${base_rev}" ]]; then
        printf '%s\n' "${base_rev}"
        return 0
    fi
    # In CI, require an explicit --base <sha> bound into the task key rather than inferring
    # a parent that would not be reflected in cached pass identity (074-codex).
    if [[ "${CI:-}" == "true" ]]; then
        echo "::error::frontend-lint.sh: eslint-suppressions.json changed in CI without an explicit --base <sha>" >&2
        return 1
    fi
    # Local uncached replay fallback: read the raw commit header so shallow checkouts still work (063-codex).
    local parent_sha
    parent_sha="$(git cat-file -p HEAD 2>/dev/null | awk '/^parent /{print $2; exit}')"
    if [[ -n "${parent_sha}" ]]; then
        printf '%s\n' "${parent_sha}"
        return 0
    fi
    return 1
}

diff_suppression_files() {
    local base="$1"
    if ! git cat-file -e "${base}^{commit}" 2>/dev/null; then
        echo "::error::frontend-lint.sh: eslint-suppressions.json changed but base commit '${base}' is unreadable in this checkout (pass --base <sha> or fetch base object)" >&2
        return 1
    fi
    local tmp_base
    tmp_base="$(mktemp)"
    trap 'rm -f "${tmp_base}"' RETURN
    if git cat-file -e "${base}:eslint-suppressions.json" 2>/dev/null; then
        git show "${base}:eslint-suppressions.json" >"${tmp_base}"
    else
        printf '{}\n' >"${tmp_base}"
    fi
    jq -rn \
        --slurpfile base "${tmp_base}" \
        --slurpfile head eslint-suppressions.json \
        '(($base[0] // {}) | keys) + (($head[0] // {}) | keys) | unique[] | select(($base[0][.] // null) != ($head[0][.] // null))'
}

prettier=()
eslint=()
while IFS= read -r file; do
    [[ -f "${file}" ]] || continue
    case "${file}" in
        *.ts | *.tsx | *.js | *.cjs) prettier+=("${file}"); eslint+=("${file}") ;;
        *.mjs | *.jsx) eslint+=("${file}") ;;
        *.scss | *.md | *.mdx | *.json) prettier+=("${file}") ;;
    esac
    # When eslint-suppressions.json changes, lint every file whose suppression entry changed
    # between base and head so lowering/removing a suppression fails if violations remain (060-opus, 063-codex).
    if [[ "${file}" == "eslint-suppressions.json" ]]; then
        resolved_base="$(resolve_suppression_base)" || {
            echo "::error::frontend-lint.sh: eslint-suppressions.json changed but no diff base could be resolved" >&2
            exit 1
        }
        changed_suppressions="$(diff_suppression_files "${resolved_base}")"
        if [[ -n "${changed_suppressions}" ]]; then
            while IFS= read -r sup_file; do
                [[ -n "${sup_file}" && -f "${sup_file}" ]] && eslint+=("${sup_file}")
            done <<< "${changed_suppressions}"
        fi
    fi
done < <(repo_paths "$@")
[[ ${#prettier[@]} -gt 0 ]] && pnpm exec prettier --check --log-level=warn --ignore-unknown "${prettier[@]}"
[[ ${#eslint[@]} -gt 0 ]] && pnpm exec eslint --no-error-on-unmatched-pattern "${eslint[@]}"
echo "✅ ${#prettier[@]} file(s) formatted, ${#eslint[@]} linted"
