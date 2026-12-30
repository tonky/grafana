#!/usr/bin/env bash
# Builds the Grafana frontend bundle (public/build), swagger (public/build-swagger,
# included in rspack.prod.ts), and standalone core datasource plugin distributions
# (public/app/plugins/datasource/*/dist) for e2e:test shards.
set -euo pipefail
export pnpm_config_verify_deps_before_run=false
[[ -n "${ENACT_PNPM_STORE:-}" ]] && export pnpm_config_store_dir="${ENACT_PNPM_STORE}"
cd "$(dirname "${BASH_SOURCE[0]}")/.." || exit 1

pnpm run build
