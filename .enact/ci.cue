package enact

import (
	"enact.dev/schema"
	"github.com/grafana/grafana:enve"
)

let J = pipeline.#jobs

_stages: [
	{name: "preflight", select: [J.lint, J.codegen], fail_fast: true, services: "disabled"},
	{name: "typecheck", select: [J.typecheck], fail_fast: true, services: "disabled"},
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
		min: {cpus: 1.0, memory_mb: 1024}
		// Cap at 6.0 CPUs so e2e:test / e2e:build never exceed ibp8's max.cpus=6 and trap 20 shards on l7 alone (#171).
		max: {cpus: 6.0, memory_mb: 16384}
	}
	env: {
		ENACT_PR_PASS_REUSE:      "on"
		ENACT_CACHE_PUBLIC_URL:   "https://grafana-cache.tonky.dev"
		ENACT_E2E_GO_TIA_DISABLE: "${{ vars.ENACT_E2E_GO_TIA_DISABLE || '' }}"
		// Gradual reach-map refresh budget (parent enact runner reads this before target admission):
		// raises per-shard trace budget from 20s -> 120s so aged integration-sqlite targets heal ~100-200/PR
		// (inherited by postgres/mysql via footprints_from) while keeping sqlite well off critical path.
		ENACT_TRACE_BUDGET_SECS:  "120"
	}
	workspace_scope: {
		include: [".enact", "cue.mod", "enve.cue", "enve.lock", "helpers"]
		// Per-revision generated integration test inventory: excluded from component change
		// matching so parent->child inventory diffs never trigger `root` in Detect.
		ignore: [".enact/go_integration_inventory.cue", "helpers/warm-go-cache.sh"]
	}
	services: grafana.services
	caches: "catalog-plugins-data": {
		name:    "Bundled catalog plugins data"
		paths:   ["data/plugins-bundled"]
		key:     ["package.json", "scripts/download-catalog-plugins.sh", "scripts/catalog-plugins-defaults", "Makefile"]
		version: "1"
		used_by: {
			components: ["e2e"]
			jobs:       ["build-catalog-plugins"]
		}
	}
	caches: "jest-transform-cache": {
		name:    "Jest transform cache"
		paths:   [".enact/state/jest-cache"]
		key:     ["jest.config.js", "tsconfig.json", "pnpm-lock.yaml"]
		version: "1"
		used_by: {
			components: ["frontend", "@grafana/ui", "@grafana/data"]
			jobs:       ["test"]
		}
	}
	// CI's matrix jobs install the pnpm workspace (pnpm-lock.yaml) before the frontend's tasks.
	toolchain: node: {
		package_manager: "pnpm"
		cache_pack:      true
	}
	ci: {
		gate:                true
		dev_mode:            true
		publish_environment: "enact-publisher"
		soft_placement: {fallback_seconds: 15, ranked_fallback: true, weight_by_planned_host: true}
		scheduler: {makespan_tolerance: 1.05, default_task_sec: 180, max_matrix_size: 128}
		history: {workflow: ".github/workflows/ci.yml"}
		diagnostic_paths: [
			".enact/state/diagnostics/grafana-e2e/*/results/**",
			".enact/state/diagnostics/grafana-e2e/*/grafana-server.log",
			".enact/state/diagnostics/grafana-e2e/cover-deltas/*.e2e-cover-delta.json",
		]
		rerun: {labels: ["rerun", "showcase"], branch_prefixes: ["showcase/"]}
		concurrency: max_parallel_jobs: 64
		remote_cache: {
			secrets: {
				endpoint:               "R2_ENDPOINT"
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
			// Hosted Go jobs read the Go build cache keyless through public_url; only the
			// protected warm-go-r2 writer (publish_environment) gets write credentials.
			go_cacheprog:             true
			go_cacheprog_canary_only: true
			go_cacheprog_packs:        true
			go_cacheprog_pack_base:    true
			go_cacheprog_pack_default: "protected-v2-clean"
			go_mod_pack:               true
			go_mod_pack_mode:          "download"
			go_cacheprog_pack_env_aliases: {
				".enact/env/pg/enve.cue":    ".enact/env/go/enve.cue"
				".enact/env/mysql/enve.cue": ".enact/env/go/enve.cue"
			}
			pr: {
				secrets: {
					bucket:            "R2_PR_BUCKET"
					access_key_id:     "R2_PR_ACCESS_KEY_ID"
					secret_access_key: "R2_PR_SECRET_ACCESS_KEY"
				}
				ttl_days: 14
			}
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
				// Calibrated from #168-#208 fleet runs (balanced self-hosted vs hosted overflow).
				throughput:      1.0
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
				throughput:      0.6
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
				labels: ["self-hosted", "Linux", "X64", "tonky-ci"], host_id: "l7", tier: "dedicated", available: 1, cost_per_min: 0.006, throughput: 1.0, timeout_minutes: 90
				pool: {
					cpus: 16, memory_mb: 12288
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
				pull_request: branches: ["enact", "opt/components"]
				warm_branches: ["enact"]
			}
			stages: _stages
		}
		local: {
			services: "on_demand"
			stages:   _stages
		}
	}
}
