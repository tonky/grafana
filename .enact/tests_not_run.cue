package enact

// Tracked JS/TS files matching test-file naming conventions that no `target_scope` test
// suite claims (`enact check --strict` flags any unlisted file as TEST_OWNERSHIP_GAP).
pipeline: tests_not_run: [
	{
		reason: "Vitest suites executed in js-root:lint (pnpm run test:rspack, pnpm run test:release) via preflight task filters rather than a target_scope test suite"
		tests: [
			"scripts/rspack/**/*.test.ts",
			"scripts/release/**/*.test.ts",
		]
	},
	{
		reason: "node --test checks for pr-bundle-size.yml (waived in IMPROVEMENTS.md) and local bundle-metrics scripts"
		tests: [
			"scripts/cli/checkBundleSize.test.mjs",
			"scripts/cli/reportBundleMetrics.test.mjs",
			"scripts/cli/bundleMetrics/*.test.mjs",
			"scripts/meticulous-coverage.test.mjs",
		]
	},
	{
		reason: "node --test check for local analytics docs generator, not run in upstream PR CI"
		tests: [
			"scripts/cli/analytics/silent.test.mts",
		]
	},
	{
		reason: "k6 load-testing scripts for Docker devenv, not unit tests or upstream PR CI"
		tests: [
			"devenv/docker/loadtest/*_test.js",
		]
	},
	{
		reason: "Dashboard v2 fixture data modules named *-spec.ts (DashboardV2Spec), imported by Playwright *.spec.ts suites"
		tests: [
			"e2e-playwright/dashboard-new-layouts/{auto-grid,conditional-rendering,drag-and-drop}/fixtures/*-spec.ts",
		]
	},
	{
		reason: "non-test OpenAPI generator script and shared Jest helper/fixture modules matching default test-file heuristics"
		tests: [
			"packages/grafana-openapi/src/scripts/process-spec.ts",
			"public/app/features/dashboard/state/__tests__/migrationTestUtils.ts",
			"public/app/features/variables/state/__tests__/fixtures.ts",
		]
	},
]
