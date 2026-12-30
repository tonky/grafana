package enact

import (
	"enact.dev/schema"
	"github.com/grafana/grafana:enve"
)

let J = pipeline.#jobs

_stages: [
	{name: "preflight", select: [J.lint, J.codegen], fail_fast: true, services: "disabled"},
	{name: "tests", matrix: true, select: [J.typecheck, J.test], fail_fast: false, services: "on_demand"},
]

// Services from enve.cue at the repository root, typed for enact.
grafana: services: enve.profiles.dev.services & {
	postgres: enact: kind: "postgres"
	mysql: enact: kind:    "mysql"
}

pipeline: schema.#Pipeline & {
	name:        "grafana"
	description: "Grafana: Go backend, pnpm-workspace frontend, database integration suites"
	reach: {
		ignore_paths: [".enact/ci.cue"]
	}
	resource_forecast: {
		mode:          "bounded"
		memory_margin: 1.10
		cpu_margin:    1.25
		min_attempts:  3
		min: {cpus: 1.0, memory_mb: 1024}
		// Keep at 6.0 CPUs for the first Grafana comparison (note: e2e:test and e2e:build-catalog-plugins
		// use worker: "github", and ax102 is the sole active dedicated host; re-check ax102 placement on DB shards).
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
		// Building a package, `go` reads the test files of the packages it imports. Record
		// those apart from real reads: a change to such a file's body doesn't rerun its tests.
		ENACT_GO_DRIVER_DISCOVERY: "1"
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
	// `ci.remote_cache.indexed_packs: true` supersedes legacy `toolchain.node.cache_pack` (and avoids
	// dev.39's enact-gha `install.rs:203` emitting a dangling `steps.node_l1_cache` reference).
	toolchain: node: {
		package_manager: "pnpm"
	}
	ci: {
		gate:                true
		dev_mode:            true
		plan_artifact:       true
		git_seed:            true
		base_branch:         "enact"
		publish_environment: "enact-publisher"
		detect:              {cpus: 4, memory_mb: 6144, prefer: "ax102"}
		soft_placement: {fallback_seconds: 15, ranked_fallback: true, weight_by_planned_host: true}
		scheduler: {makespan_tolerance: 1.05, default_task_sec: 180, max_matrix_size: 128, max_queue_wait_s: 120}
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
			// Skip direct primary R2 result probes (Board 326: 736/736 misses on Grafana baseline).
			primary_result_reads: false
			// Unified indexed streaming pack cache (Go, pnpm) replacing legacy go_cacheprog*/go_mod_pack.
			indexed_packs: true
			// Hosted jobs installed from the registry in 11-13 s; restoring the pack took 15 s (one run).
			indexed_pnpm: false
			// Restores one shared packed node_modules tree; on for the measurement, kept only if a full run saves enough.
			indexed_node_modules: true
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
		// Start waiting hosted jobs longest first, as many at once as we get hosted machines.
		// Jobs for ax102 are never held back: its dispatcher picks the longest itself.
		matrix_window: 20
		// Every self-hosted job gets a label of its own, so that GitHub hands it to the machine
		// the dispatcher started for it. Without it any job of the same size can take that machine.
		row_fleet_label: "tonky-ci-row"
		// Runner pools calibrated from measured Grafana/PostHog/n8n runs (agentic/KNOWLEDGE.md tonky-ci).
		workers: {
			github: {
				// Standard x86_64 public capacity (20-VM quota_group). Public spill uses x64 only;
				// self-hosted keeps ax102 x64 (mac1/ibp8/l7 offline; avoids noisy ubuntu-24.04-arm VMs).
				preset: "github-public", labels: ["ubuntu-26.04"], quota_group: "github-public"
				tier: "on_demand", available: 20, cost_per_min: 0
				// Initial values carried over from PostHog (Grafana's own hosted prep measured 58-87 s);
				// recalibrate from the first dev.72 Grafana runs.
				setup_overhead_sec: 61
				throughput:         1.0
				timeout_minutes:    90
			}
			"mac1": {
				// Kept off CI per 24 Dec decision (CI uses ax102 + GitHub-hosted only so the Mac stays free).
				labels:          ["self-hosted", "Linux", "ARM64", "tonky-ci"]
				host_id:         "mac1"
				tier:            "dedicated"
				available:       0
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
				available:       0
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
				// Offline alongside ibp8; kept declared with available: 0 until back in rotation.
				labels: ["self-hosted", "Linux", "X64", "tonky-ci"], host_id: "l7", tier: "dedicated", available: 0, cost_per_min: 0.006, throughput: 1.0, timeout_minutes: 90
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
			ax102: {
				labels:             ["self-hosted", "Linux", "X64", "tonky-ci"]
				host_id:            "ax102"
				tier:               "dedicated"
				available:          1
				cost_per_min:       0.008
				// 70 s with the 2 s warm start, the median of its test jobs.
				setup_overhead_sec: 68
				// Measured 1.28 over 1,611 test files; 1.35 to 1.45 plan a large PR best.
				throughput:         1.4
				timeout_minutes:    90
				pool: {
					cpus:      28
					memory_mb: 114688
					quantization: {
						label_prefix:       "tonky-ci"
						cpu_step:           1
						memory_step_mb:     1024
						runtime_reserve_mb: 1024
						min: {cpus: 1, memory_mb: 2048}
						max: {cpus: 16, memory_mb: 32768}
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
				// No weekly cron in enact-warm.yml: pushes to `enact` and manual runs only.
				warm_schedule: false
			}
			stages: _stages
		}
		local: {
			services: "on_demand"
			stages:   _stages
		}
	}
}
