#!/usr/bin/env bash
# The Go checks of upstream's go-lint.yml for the changed files: `gofmt -s`, then
# golangci-lint at the version .citools/src/golangci-lint pins (`go tool`, built with the
# environment's Go: a linter built with an older Go refuses go.mod's) with upstream's
# .golangci.yml, on the changed files' packages.
#
#   helpers/go-lint.sh <changed file>...
#
# go.work's modules other than the root are linted by directory (`./pkg/apiserver/...`
# is not part of `./...`), so each package is named by its directory. Files of modules
# go.work leaves out, of modules holding a .nolint file (pkg/build/wire) and generators
# (`//go:build ignore`) are skipped, as upstream's go-lint does.
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

config_verify=0
if [[ "${1:-}" == "--config-verify" ]]; then
    config_verify=1
    shift
fi

if [[ "${config_verify}" -eq 0 ]]; then
    # Upstream lints `go list -m`'s modules but those holding a .nolint file.
    nolint="$(for m in $(go_workspace_modules); do if [[ -f "${m}/.nolint" ]]; then printf '%s ' "${m}"; fi; done)"
    skipped=" $(go_foreign_modules) ${nolint}"
    files=()
    while IFS= read -r file; do
        [[ "${file}" == *.go && -f "${file}" ]] || continue
        [[ "${file}" == */testdata/* ]] && continue
        outside=""
        for dir in ${skipped}; do [[ "${file}" == "${dir}/"* ]] && outside=1; done
        [[ -n "${outside}" ]] && continue
        head -n 3 "${file}" | grep -qE '^//go:build .*ignore' && continue
        files+=("${file}")
    done < <(repo_paths "$@")
    [[ ${#files[@]} -gt 0 ]] || { echo "No Go file to lint"; exit 0; }

    unformatted="$(gofmt -s -l "${files[@]}")"
    if [[ -n "${unformatted}" ]]; then
        echo "Not gofmt -s formatted (run 'gofmt -s -w'):" >&2
        echo "${unformatted}" >&2
        exit 1
    fi

    # shellcheck disable=SC2207
    dirs=($(for f in "${files[@]}"; do echo "./$(dirname "${f}")"; done | sort -u))

    # golangci-lint fails on a named package whose every Go file a build constraint leaves
    # out (`//go:build enterprise`); upstream's `./...` passes over it, and so does this.
    excluded="$(cd -P . && go list -e -f '{{if and .IgnoredGoFiles (not (or .GoFiles .CgoFiles .TestGoFiles .XTestGoFiles))}}{{.Dir}}{{end}}' "${dirs[@]}")"
    if [[ -n "${excluded}" ]]; then
        kept=()
        for dir in "${dirs[@]}"; do
            if grep -qxF "$(cd "${dir}" && pwd -P)" <<<"${excluded}"; then
                echo "⏭️  ${dir}: build constraints exclude every Go file"
            else
                kept+=("${dir}")
            fi
        done
        [[ ${#kept[@]} -gt 0 ]] || { echo "No Go package to lint"; exit 0; }
        dirs=("${kept[@]}")
    fi
fi

tool=github.com/golangci/golangci-lint/v2/cmd/golangci-lint
if [[ -n "${ENACT_HOST_CACHE:-}" && -d "${ENACT_HOST_CACHE}" ]]; then
    lint_cache="${ENACT_HOST_CACHE}/repo/golangci-lint"
    mkdir -p "${lint_cache}"
    export GOLANGCI_LINT_CACHE="${lint_cache}"
    cache_dir="${ENACT_HOST_CACHE}/repo/go/bin"
    mkdir -p "${cache_dir}"
    key="$((printf '%s\n%s-%s\n' "$(go version)" "$(uname -s)" "$(uname -m)"; cat .citools/src/golangci-lint/go.mod .citools/src/golangci-lint/go.sum) | sha256sum | awk '{print substr($1, 1, 16)}')"
    cached_bin="${cache_dir}/golangci-lint-${key}"
    if [[ ! -x "${cached_bin}" ]]; then
        (
            flock -x 9
            if [[ ! -x "${cached_bin}" ]]; then
                echo "🔨 building golangci-lint (${key}) into host cache" >&2
                (cd .citools/src/golangci-lint && GOWORK=off go build -o "${cached_bin}.tmp.$$" "${tool}")
                mv -f "${cached_bin}.tmp.$$" "${cached_bin}"
            fi
        ) 9>"${cache_dir}/.golangci-lint-${key}.lock"
    else
        echo "⚡ golangci-lint cache hit (${key})" >&2
    fi
    lint="${cached_bin}"
else
    # The Makefile asks twice: the first `go tool -n` may name a temporary build directory.
    lint="$(cd .citools/src/golangci-lint && GOWORK=off go tool -n "${tool}" >/dev/null && GOWORK=off go tool -n "${tool}")"
fi
if [[ "${config_verify}" -eq 1 ]]; then
    echo "🔎 golangci-lint config verify"
    exec "${lint}" config verify --config .golangci.yml
fi
echo "🔎 golangci-lint: ${#dirs[@]} package(s)"
exec "${lint}" run --config .golangci.yml "${dirs[@]}"
