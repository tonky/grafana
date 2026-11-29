#!/usr/bin/env bash
# Runs upstream ./hack/update-codegen.sh with CODEGEN_PKG resolved via the hack module's
# GOMODCACHE when CODEGEN_PKG is unset and ./vendor/k8s.io/code-generator is absent
# (CI separates GOPATH from GOMODCACHE, whereas upstream update-codegen.sh falls back to
# $(go env GOPATH)/pkg/mod/k8s.io/code-generator@v0.37.0).
set -euo pipefail

if [[ -z "${CODEGEN_PKG:-}" && ! -d "./vendor/k8s.io/code-generator" ]]; then
    (cd hack && GO111MODULE=on go mod download k8s.io/code-generator)
    CODEGEN_PKG="$(cd hack && GO111MODULE=on go list -m -f '{{.Dir}}' k8s.io/code-generator)"
    if [[ -z "${CODEGEN_PKG}" || ! -f "${CODEGEN_PKG}/kube_codegen.sh" ]]; then
        echo "k8s-codegen.sh: resolved CODEGEN_PKG='${CODEGEN_PKG}' is missing kube_codegen.sh" >&2
        exit 1
    fi
    export CODEGEN_PKG
fi

pkgs="$(printf '%s\n' "$@" | sed -n 's|^pkg/apis/\([^/]*\)/.*|\1|p; s|^apps/\([^/]*\)/pkg/.*|\1|p; s|^apps/alerting/\([^/]*\)/pkg/.*|\1|p' | sort -u)"
if [[ -n "${pkgs}" ]]; then
    while IFS= read -r p; do
        [[ -n "${p}" ]] || continue
        ./hack/update-codegen.sh "${p}"
    done <<< "${pkgs}"
else
    ./hack/update-codegen.sh
fi
git diff --exit-code -- pkg/apis pkg/generated apps
