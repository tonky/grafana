#!/usr/bin/env bash
# The frontend checks of upstream's frontend-lint.yml for the changed files: oxfmt
# (`npm run format:check`'s extensions) and eslint (`npm run lint`), with the
# repository's configs, from the repository root.
#
#   helpers/frontend-lint.sh [--tree] [--base <rev>] <changed file or directory>...
#
# enact passes a component's directory for "the whole component": a full run, or a change of
# something every component depends on. js-lint-config:lint runs in each of these cases and,
# with --tree, checks every tracked file once; the other components leave it to that job.
# A change of the lint configuration itself means the whole tree too.
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
export pnpm_config_verify_deps_before_run=false
[[ -n "${ENACT_PNPM_STORE:-}" ]] && export pnpm_config_store_dir="${ENACT_PNPM_STORE}"

base_rev="${ENACT_BASE_REV:-}"
tree=0
while [[ $# -gt 0 ]]; do
    case "$1" in
        --tree)
            tree=1
            shift
            ;;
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

format=()
eslint=()
# Tracked files that .gitignore covers (public/vendor). oxfmt skips them when it searches by
# itself, as upstream's format:check does, but checks them when they are named, as here.
declare -A unformatted=()
while IFS= read -r -d '' file; do unformatted["${file}"]=1; done < <(git ls-files -z -ci --exclude-standard)
whole=0
while IFS= read -r file; do
    case "${file}" in
        eslint.config.js | .oxfmtrc.json) whole=1 ;;
    esac
    if [[ -d "${file}" ]]; then
        whole=1
        continue
    fi
    # A symbolic link is left out: the formatter checks its target under its own name.
    [[ -f "${file}" && ! -L "${file}" ]] || continue
    case "${file}" in
        *.ts | *.tsx | *.js | *.cjs) [[ -n "${unformatted[${file}]:-}" ]] || format+=("${file}"); eslint+=("${file}") ;;
        *.mjs | *.jsx) eslint+=("${file}") ;;
        *.scss | *.md | *.mdx | *.json) [[ -n "${unformatted[${file}]:-}" ]] || format+=("${file}") ;;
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

if [[ "${whole}" -eq 1 && "${tree}" -eq 0 ]]; then
    echo "whole component: js-lint-config:lint checks the whole tree; nothing linted here"
    exit 0
fi
if [[ "${whole}" -eq 1 ]]; then
    # Tracked files only, so nothing a job or enact itself wrote is judged; a sparse
    # checkout's absent files are left out.
    list="$(mktemp)"
    trap 'rm -f "${list}"' EXIT
    git ls-files -z -- '*.ts' '*.tsx' '*.js' '*.cjs' '*.scss' '*.md' '*.mdx' '*.json' |
        while IFS= read -r -d '' file; do
            if [[ -f "${file}" && ! -L "${file}" && -z "${unformatted[${file}]:-}" ]]; then printf '%s\0' "${file}"; fi
        done >"${list}"
    count="$(tr -cd '\0' <"${list}" | wc -c | tr -d ' ')"
    if [[ "${count}" -eq 0 ]]; then
        echo "::error::frontend-lint.sh: the whole tree has no file to check" >&2
        exit 1
    fi
    rc=0
    if ! xargs -0 pnpm exec oxfmt --check --no-error-on-unmatched-pattern <"${list}"; then
        [[ -n "${CI:-}" ]] && exit 1
        rc=1
    fi
    pnpm exec eslint . || rc=1
    [[ "${rc}" -eq 0 ]] && echo "✅ whole tree: ${count} tracked file(s) formatted, everything linted"
    exit "${rc}"
fi
[[ ${#format[@]} -gt 0 ]] && pnpm exec oxfmt --check --no-error-on-unmatched-pattern "${format[@]}"
[[ ${#eslint[@]} -gt 0 ]] && pnpm exec eslint --no-error-on-unmatched-pattern "${eslint[@]}"
echo "✅ ${#format[@]} file(s) formatted, ${#eslint[@]} linted"
