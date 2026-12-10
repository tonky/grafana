package enact

import (
	"enact.dev/schema"
	"github.com/grafana/grafana:enve"
)

let J = pipeline.#jobs

_stages: [
	{name: "preflight", select: [J.lint, J.codegen, J.typecheck], fail_fast: true, services: "disabled"},
	{name: "tests", matrix: true, select: [J.test], fail_fast: false, services: "on_demand"},
]

// Services from enve.cue at the repository root, typed for enact.
grafana: services: enve.profiles.dev.services & {
	postgres: enact: kind: "postgres"
	mysql: enact: kind:    "mysql"
}

pipeline: schema.#Pipeline & {
	name:        "grafana"
	description: "Grafana: Go backend, pnpm-workspace frontend, database integration suites"
	resource_forecast: {
		mode:          "bounded"
		memory_margin: 1.10
		cpu_margin:    1.25
		min_attempts:  3
		min: {cpus: 1.0, memory_mb: 2048}
		max: {cpus: 8.0, memory_mb: 16384}
	}
	env: {
		ENACT_PR_PASS_REUSE: "on"
	}
	workspace_scope: {
		include: [".enact", "cue.mod", "enve.cue", "enve.lock", "helpers"]
		// Per-revision generated integration test inventory: excluded from component change
		// matching so parent->child inventory diffs never trigger `root` in Detect.
		ignore: [".enact/go_integration_inventory.cue"]
	}
	services: grafana.services
	caches: "catalog-plugins-data": {
		name:    "Bundled catalog plugins data"
		paths:   ["data/plugins-bundled"]
		key:     ["package.json", "scripts/download-catalog-plugins.sh", "scripts/catalog-plugins-defaults", "Makefile"]
		version: "1"
		used_by: {
			components: ["e2e"]
			jobs:       [J.build]
		}
	}
	// CI's matrix jobs install the pnpm workspace (pnpm-lock.yaml) before the frontend's tasks.
	toolchain: node: package_manager: "pnpm"
	ci: {
		gate:                true
		publish_environment: "enact-publisher"
		soft_placement: {fallback_seconds: 15, ranked_fallback: true, weight_by_planned_host: true}
		scheduler: {makespan_tolerance: 1.05, default_task_sec: 180, max_matrix_size: 128}
		history: {workflow: ".github/workflows/ci.yml"}
		diagnostic_paths: [
			".enact/state/diagnostics/grafana-e2e/*/results/**",
			".enact/state/diagnostics/grafana-e2e/*/grafana-server.log",
		]
		rerun: {labels: ["rerun", "showcase"], branch_prefixes: ["showcase/"]}
		concurrency: max_parallel_jobs: 64
		remote_cache: {
			secrets: {
				bucket:                 "R2_BUCKET"
				access_key_id:          "R2_ACCESS_KEY_ID"
				secret_access_key:      "R2_SECRET_ACCESS_KEY"
				read_access_key_id:     "R2_READ_ACCESS_KEY_ID"
				read_secret_access_key: "R2_READ_SECRET_ACCESS_KEY"
			}
			public_url: "https://grafana-cache.tonky.dev"
			public_key: "enve-r2-1:ckHPTeWVef6mba+1AwWHjKYCsUWKPfP9IXPm5YXNoHg="
			repo:       "tonky/grafana"
			branch:     "enact"
		}
		binaries: {
			dest:   "job_local"
			inputs: []
			fetch: """
				set -euo pipefail
				case "$(uname -m)" in
				  aarch64|arm64) P=linux-aarch64; S_enact="19f0b1297b51aabcc5d85f45686364e560833e59085ded1a2f0f617f4be76c22"; S_enve="9dbb6bac081c80b786738bc586142969dfbca34e7d073487386f75ff862dcf1e"; S_loader="f5a4c34f27e066a056091a6b46093d5fc12070c2b7ec8308efda526a61327374" ;;
				  *) P=linux-x86_64; S_enact="0be9255b6aca1df065215565c1a614d294e509f6830a4518c0b9eadd635dbaf9"; S_enve="485f6451b6ebdeed4fc5fb977aba43df036553cb8581bdac00072f9493a2bfb4"; S_loader="f1cf72cd7ab267c0cc767c19bcb466815df725f6e2c8ebbd503c04ac2fb6f356" ;;
				esac
				tag="enact-bin-355a8c8ddd49bef3-cb-e21ae1a1dc65"
				base="https://github.com/tonky/grafana/releases/download/$tag"
				dest="${ENACT_BINARIES_DIR:?}/$P"
				mkdir -p "$dest"
				bins=(enact enve enact-ebpf-loader)
				verify_bins() { local s="${2:-}"; printf '%s  %s\\n%s  %s\\n%s  %s\\n' "$S_enact" "$1/enact$s" "$S_enve" "$1/enve$s" "$S_loader" "$1/enact-ebpf-loader$s" | sha256sum -c --quiet -; }
				dl() { for b in "${bins[@]}"; do curl -fsSL --retry 4 --retry-all-errors --retry-delay 2 --connect-timeout 20 --max-time 120 "$base/$b-$P" -o "$1/$b$2"; done; }
				if [ -n "${ENACT_HOST_CACHE:-}" ] && [ -d "$ENACT_HOST_CACHE" ]; then
				  cdir="$ENACT_HOST_CACHE/shared/enact-bin/$tag/$P"
				  mkdir -p "$cdir"
				  ( flock -x 9
				    trap 'rm -f "$cdir"/*.tmp.$$' EXIT
				    if [ ! -f "$cdir/.complete" ] || ! verify_bins "$cdir"; then
				      rm -f "$cdir/.complete"
				      dl "$cdir" ".tmp.$$"
				      verify_bins "$cdir" ".tmp.$$"
				      for b in "${bins[@]}"; do chmod +x "$cdir/$b.tmp.$$" && mv -f "$cdir/$b.tmp.$$" "$cdir/$b"; done
				      touch "$cdir/.complete"
				    fi
				    cp -p "$cdir/enact" "$cdir/enve" "$cdir/enact-ebpf-loader" "$dest/"
				  ) 9>"$cdir/.lock"
				else
				  dl "$dest" "" && chmod +x "$dest/enact" "$dest/enve" "$dest/enact-ebpf-loader"
				fi
				verify_bins "$dest"
				"""
		}
		allow_broad: branch_prefixes: ["mirror-broad/"]
		budget: {enforce: false, untraced_tests: 100, wall_minutes: 30}
		// Runner pools calibrated from measured Grafana/PostHog/n8n runs (agentic/KNOWLEDGE.md tonky-ci).
		workers: {
			github: {
				// Standard x86_64 public capacity (20-VM quota_group). Public spill uses x64 only;
				// self-hosted keeps mac1 ARM64 + ibp8/l7 x64 (avoids noisy ubuntu-24.04-arm VMs).
				preset: "github-public", labels: ["ubuntu-26.04"], quota_group: "github-public"
				tier: "on_demand", available: 20, cost_per_min: 0
				// Calibrated from measured 58-87s cold preparation on ubuntu-24.04.
				setup_overhead_sec: 80
				throughput:         0.75
				timeout_minutes:    90
			}
			"mac1": {
				labels:          ["self-hosted", "Linux", "ARM64", "tonky-ci"]
				host_id:         "mac1"
				tier:            "dedicated"
				available:       1
				cost_per_min:    0.010
				throughput:      1.6
				timeout_minutes: 90
				pool: {
					cpus:      16
					memory_mb: 36864
					quantization: {
						label_prefix:       "tonky-ci"
						cpu_step:           1
						memory_step_mb:     1024
						runtime_reserve_mb: 1024
						min: {cpus: 1, memory_mb: 2048}
						max: {cpus: 6, memory_mb: 13312}
						control: {cpus: 2, memory_mb: 6144}
					}
				}
			}
			"standard": {
				labels:          ["self-hosted", "Linux", "X64", "tonky-ci"]
				host_id:         "ibp8"
				tier:            "dedicated"
				available:       1
				cost_per_min:    0.010
				timeout_minutes: 90
				pool: {
					cpus:      14
					memory_mb: 28672
					quantization: {
						label_prefix:       "tonky-ci"
						cpu_step:           1
						memory_step_mb:     1024
						runtime_reserve_mb: 1024
						min: {cpus: 1, memory_mb: 2048}
						max: {cpus: 6, memory_mb: 13312}
						control: {cpus: 2, memory_mb: 6144}
					}
				}
			}
			l7: {
				// A second X64 host (16t, ~13 GiB free), up to 8c/8G allocations when idle.
				// A gate lane holding l7 drains its dispatcher to zero.
				labels: ["self-hosted", "Linux", "X64", "tonky-ci"], host_id: "l7", tier: "dedicated", available: 1, cost_per_min: 0.006, throughput: 1.35, timeout_minutes: 90
				pool: {
					cpus: 16, memory_mb: 13312
					quantization: {
						label_prefix:       "tonky-ci"
						cpu_step:           1
						memory_step_mb:     1024
						runtime_reserve_mb: 1024
						min: {cpus: 1, memory_mb: 2048}
						max: {cpus: 8, memory_mb: 8192}
						control: {cpus: 2, memory_mb: 6144}
					}
				}
			}
		}
	}
	workflows: {
		ci: {
			layout:      "staged"
			services:    "on_demand"
			concurrency: {scope: "branch", cancel_in_progress: true}
			triggers: {
				pull_request: branches: ["enact"]
			}
			stages: _stages
		}
		local: {
			services: "on_demand"
			stages:   _stages
		}
	}
}
