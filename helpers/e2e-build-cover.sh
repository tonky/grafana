#!/usr/bin/env bash
# Builds the `-cover` instrumented Grafana binary (`./bin/grafana-cover`) using the exact
# `main.version` / `main.commit` / `main.buildBranch` / `main.buildstamp` ldflags from Makefile
# so `@grafana/plugin-e2e` sees the real Grafana version (not fallback `5.0.0`).
set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/.." || exit 1

coverpkg="${ENACT_E2E_COVERPKG:-./pkg/...,./apps/...}"
build_ver="$(sed -n 's/.*"version": *"\(.*\)".*/\1/p' package.json | head -n 1 | sed 's/-pre/-local/')"
build_commit="$(git rev-parse HEAD 2>/dev/null || echo unknown)"
build_branch="$(git rev-parse --abbrev-ref HEAD 2>/dev/null || echo main)"
build_stamp="$(git log -1 --format=%ct 2>/dev/null || date +%s)"
ldflags="-X main.version=${build_ver} -X main.commit=${build_commit} -X main.buildBranch=${build_branch} -X main.buildstamp=${build_stamp}"

out="${1:-./bin/grafana-cover}"
mkdir -p "$(dirname "${out}")"
t0="$(date +%s)"
echo "[e2e-build-cover] building ${out} (version=${build_ver}, coverpkg=${coverpkg})..." >&2
go build -buildvcs=false -cover -coverpkg="${coverpkg}" -ldflags "${ldflags}" -o "${out}" ./pkg/cmd/grafana
t1="$(date +%s)"
echo "[e2e-build-cover] built ${out} in $((t1 - t0))s ($(wc -c < "${out}" | tr -d ' ') bytes)" >&2
