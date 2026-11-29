#!/usr/bin/env bash
# Verifies both Grafana App SDK codegen (`CODEGEN_VERIFY=1 make gen-apps app=<app>`) and
# k8s code-generator (`./hack/update-codegen.sh <api_pkg>`) for changed API/kind files.
#
# - Resolves CODEGEN_PKG via hack's GOMODCACHE when CODEGEN_PKG is unset and
#   ./vendor/k8s.io/code-generator is absent (CI separates GOPATH from GOMODCACHE).
# - Routes any apps/<app>/... path whose app dir has a Makefile to `CODEGEN_VERIFY=1 make gen-apps app=<app>`.
# - Routes any k8s-codegen root (`pkg/apis/...`, `pkg/apimachinery/apis/...`, or an
#   `apps/.../pkg` root listed in `hack/update-codegen.sh`) to `./hack/update-codegen.sh <api_pkg>`.
# - Fails closed on any `apps/**/pkg/apis/**` path claimed by neither generator (`210-sol`).
set -euo pipefail

resolve_codegen_pkg() {
    if [[ -z "${CODEGEN_PKG:-}" && ! -d "./vendor/k8s.io/code-generator" ]]; then
        (cd hack && GO111MODULE=on go mod download k8s.io/code-generator)
        CODEGEN_PKG="$(cd hack && GO111MODULE=on go list -m -f '{{.Dir}}' k8s.io/code-generator)"
        if [[ -z "${CODEGEN_PKG}" || ! -f "${CODEGEN_PKG}/kube_codegen.sh" ]]; then
            echo "k8s-codegen.sh: resolved CODEGEN_PKG='${CODEGEN_PKG}' is missing kube_codegen.sh" >&2
            exit 1
        fi
        export CODEGEN_PKG
    fi
}

# Parse the exact `grafana::codegen:run <root>` list from hack/update-codegen.sh so we never drift.
declare -A k8s_roots=()
while IFS= read -r root; do
    [[ -n "${root}" ]] && k8s_roots["${root}"]=1
done < <(sed -n 's/^[[:space:]]*grafana::codegen:run[[:space:]]\+\([^[:space:]]\+\).*$/\1/p' hack/update-codegen.sh)

if [[ $# -eq 0 ]]; then
    resolve_codegen_pkg
    CODEGEN_VERIFY=1 make gen-apps
    ./hack/update-codegen.sh
    git diff --exit-code -- pkg/apis pkg/apimachinery/apis pkg/apimachinery/generated pkg/generated apps
    exit 0
fi

if [[ "${1:-}" == "--common" || "${1:-}" == "common" ]]; then
    resolve_codegen_pkg
    ./hack/update-codegen.sh common
    git diff --exit-code -- pkg/apimachinery/apis pkg/apimachinery/generated
    exit 0
fi

declare -A gen_apps=()
declare -A k8s_pkgs=()
unclaimed=()

for f in "$@"; do
    [[ -n "${f}" ]] || continue
    matched=0

    # 1. Check App SDK app (apps/<app>/Makefile or apps/<group>/<app>/Makefile)
    if [[ "${f}" == apps/* ]]; then
        app_candidate=""
        if [[ "${f}" =~ ^apps/([^/]+/[^/]+)/ && -f "apps/${BASH_REMATCH[1]}/Makefile" ]]; then
            app_candidate="${BASH_REMATCH[1]}"
        elif [[ "${f}" =~ ^apps/([^/]+)/ && -f "apps/${BASH_REMATCH[1]}/Makefile" ]]; then
            app_candidate="${BASH_REMATCH[1]}"
        fi
        if [[ -n "${app_candidate}" ]]; then
            gen_apps["${app_candidate}"]=1
            matched=1
        fi
    fi

    # 2. Check k8s-codegen root
    if [[ "${f}" =~ ^pkg/apis/([^/]+)/ ]]; then
        k8s_pkgs["${BASH_REMATCH[1]}"]=1
        matched=1
    elif [[ "${f}" =~ ^pkg/apimachinery/apis/([^/]+)/ ]]; then
        k8s_pkgs["${BASH_REMATCH[1]}"]=1
        matched=1
    elif [[ "${f}" =~ ^pkg/generated/ ]]; then
        k8s_pkgs["__ALL__"]=1
        matched=1
    elif [[ "${f}" =~ ^(apps/[^/]+/[^/]+/pkg)/apis/([^/]+)/ ]]; then
        if [[ -n "${k8s_roots[${BASH_REMATCH[1]}]:-}" ]]; then
            k8s_pkgs["${BASH_REMATCH[2]}"]=1
            matched=1
        fi
    elif [[ "${f}" =~ ^(apps/[^/]+/pkg)/apis/([^/]+)/ ]]; then
        if [[ -n "${k8s_roots[${BASH_REMATCH[1]}]:-}" ]]; then
            k8s_pkgs["${BASH_REMATCH[2]}"]=1
            matched=1
        fi
    elif [[ "${f}" =~ ^(apps/[^/]+/[^/]+/pkg)/generated/ || "${f}" =~ ^(apps/[^/]+/pkg)/generated/ ]]; then
        if [[ -n "${k8s_roots[${BASH_REMATCH[1]}]:-}" ]]; then
            k8s_pkgs["__ALL__"]=1
            matched=1
        fi
    fi

    # Fail closed on any apps/**/pkg/apis/** path claimed by neither generator.
    if [[ "${matched}" -eq 0 && "${f}" == apps/*/pkg/apis/* ]]; then
        unclaimed+=("${f}")
    fi
done

if [[ ${#unclaimed[@]} -gt 0 ]]; then
    echo "k8s-codegen.sh: unclaimed apps/**/pkg/apis/** path(s) (neither apps/<app>/Makefile nor hack/update-codegen.sh):" >&2
    printf '  %s\n' "${unclaimed[@]}" >&2
    exit 1
fi

if [[ ${#gen_apps[@]} -gt 0 ]]; then
    while IFS= read -r app; do
        [[ -n "${app}" ]] || continue
        echo "k8s-codegen.sh: verifying App SDK codegen for app=${app}..."
        CODEGEN_VERIFY=1 make gen-apps "app=${app}"
    done < <(printf '%s\n' "${!gen_apps[@]}" | sort)
fi

if [[ ${#k8s_pkgs[@]} -gt 0 ]]; then
    resolve_codegen_pkg
    if [[ -n "${k8s_pkgs[__ALL__]:-}" ]]; then
        ./hack/update-codegen.sh
    else
        while IFS= read -r p; do
            [[ -n "${p}" ]] || continue
            ./hack/update-codegen.sh "${p}"
        done < <(printf '%s\n' "${!k8s_pkgs[@]}" | sort)
    fi
fi

git diff --exit-code -- pkg/apis pkg/apimachinery/apis pkg/apimachinery/generated pkg/generated apps
