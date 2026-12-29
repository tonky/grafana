package enact

import (
	"list"
	"strings"
)

// Grafana's components mirror upstream CI (.github/workflows: backend-unit-tests,
// pr-test-integration, pr-frontend-unit-tests, frontend-lint, go-lint): one Go backend
// across the root module and apps/*, platform modules under pkg/ (`base`), database
// integration suites, workspace packages and app on the root jest project, and decoupled
// plugins with their own jest config. Non-task files belong to `repository`.

let baseModules = [
	"pkg/apimachinery", "pkg/apiserver", "pkg/build/wire", "pkg/codegen", "pkg/infra/features",
	"pkg/plugins", "pkg/plugins/codegen", "pkg/storage/unified/resource/kv",
	"pkg/storage/unified/resourcepb", "pkg/util/sqlite",
]

let backendSources = [
	"pkg/**", "apps/**", "embed.go", "kinds/**", "conf/**", "emails/**",
	"public/emails/**", "public/views/**", "public/dashboards/**", "public/maps/**", "public/app/plugins/**/plugin.json", "public/app/plugins/**/*.go",
	"devenv/dev-dashboards/**", "devenv/dev-dashboards-without-uid/**", "devenv/docker/blocks/{postgres,mysql}_tests/**", "devenv/jsonnet/**",
	"devenv/scopes/**", "devenv/secrets/**",
]
let backendTrees = [
	"pkg", "apps", "kinds", "conf", "emails", "public/emails", "public/views", "public/dashboards", "public/maps",
	"public/img/logo_transparent_400x.png",
	"public/app/plugins", "public/api-enterprise-spec.json", "public/api-merged.json",
	"packages/grafana-schema/src", "packages/grafana-data/src/types/featureToggles.gen.ts",
	"packages/grafana-runtime/src/internal/openFeature",
	"docs/sources/setup-grafana/configure-grafana/feature-toggles/index.md", "devenv", "hack",
]

let goRules = {
	_suite: string
	out: [
		{match: ["**/*.go", "**/go.mod", "**/go.sum", "pkg/**", "apps/**"], command: "helpers/go-packages.sh \(_suite) {changed_files}"},
		{match: ["**/*.md", "**/.golangci.yml", "**/.mockery.yaml", "**/.mockery.yml"], action: "ignore"},
	]
}

let goWorkspaceVerify = {
	_include: [...string]
	_lock:    *"" | string
	out: {
		name:    "go-workspace"
		command: "bash scripts/go-workspace/update-workspace.sh && git diff --exit-code -- go.mod go.sum '**/go.mod' '**/go.sum' go.work go.work.sum"
		filter:  {include: _include, on_empty: "skip"}
		if _lock != "" {lock: _lock}
		timeout: "10m"
	}
}

let shellcheckVerify = {
	out: {
		name:    "shellcheck"
		command: "find scripts/ -name '*.sh' -type f -exec shellcheck -e SC1071 -e SC2162 '{}' +"
		filter:  {include: ["scripts/**/*.sh"], on_empty: "skip"}
		timeout: "2m"
	}
}

let goLint = {
	_cpus:    *3 | int
	_mem_mb:  *3072 | int
	_exclude: *[] | [...string]
	_lock:    *"" | string
	_more:    *[] | [...{}]
	out: {
		direct:        true
		pr_pass_reuse: true
		resources:     {cpus: _cpus, memory_mb: _mem_mb}
		tasks:         list.Concat([[{command: "helpers/go-lint.sh pkg/tests/compat/securevalues/securevalues_test.go pkg/tests/compat/scopes/scopes_test.go pkg/tests/compat/iam/iam_test.go pkg/tests/compat/owners_test.go pkg/server/doc.go pkg/server/health.go pkg/server/initialize_oss.go pkg/server/instrumentation_service.go pkg/services/signingkeys/signingkeystore/store.go pkg/server/server.go", if _lock != "" {lock: _lock}, timeout: "20m"}], _more])
	}
}

let goldenTests = [
	"public/app/features/dashboard/api/ResponseTransformersToBackend.test.ts",
	"public/app/features/dashboard/state/DashboardMigratorSingleVersion.test.ts",
	"public/app/features/dashboard/state/DashboardMigratorToBackend.devDashboards.test.ts",
	"public/app/features/dashboard/state/DashboardMigratorToBackend.test.ts",
	"public/app/features/dashboard-scene/serialization/transformSaveModelV1ToV2.test.ts",
	"public/app/features/dashboard-scene/serialization/transformSaveModelV2ToV1.test.ts",
	"public/app/features/dashboard-scene/v2schema/dashboardV2Schema.corpus.test.ts",
]

let frontendTests = "public/app public/swagger public/test scripts/tests \(strings.Join([for t in goldenTests {"'!" + t + "'"}], " "))"

let databases = {
	sqlite:   {}
	postgres: {postgres: grafana.services.postgres}
	mysql:    {mysql: grafana.services.mysql}
}
let databaseSetup = {
	sqlite:   []
	postgres: ["devenv/docker/blocks/postgres_tests/**"]
	mysql:    ["devenv/docker/blocks/mysql_tests/**"]
}
let databaseDeps = {
	sqlite:   []
	postgres: ["pg-env"]
	mysql:    ["mysql-env"]
}

let jestTest = {
	_up: string
	out: {
		pr_pass_reuse: true
		tasks: [{command: "\(_up)helpers/jest.sh \(_up). {shard_index} {shard_total} . -- {relative_targets}", timeout: "30m"}]
	}
}
let jestResources = {cpus: 2, memory_mb: 3072}
let mediumJestResources = {cpus: 2, memory_mb: 2048}
let smallJestResources = {cpus: 2, memory_mb: 1024}

// What @swc/jest looks up while it transforms a file: a `.swcrc` in any parent folder and
// source maps. A transform taken from Jest's cache repeats none of these lookups, so
// recordings can lack them and no recorded read can be trusted to pick the tests.
let jestTransformInputs = ["**/.swcrc", "**/*.map"]
// The same files where Jest's sources live: `js-root` owns them, as every Jest suite depends
// on it. Go's own fixtures (pkg/**/*.map) stay with their packages.
let jestTransformInputsOwned = ["{.swcrc,*.map}", "{apps,packages,public,scripts}/**/{.swcrc,*.map}"]

// What every Jest suite runs through: a change here runs the suites whole.
let jestHarness = {
	match: list.Concat([jestTransformInputs, [
		"jest.config.*", "**/jest.config.js", "**/jest-setup.js", "**/setupFiles*", "**/__mocks__/**",
		"tsconfig*.json", "packages/**/{package.json,tsconfig*.json}", "public/test/**",
		"package.json", "pnpm-workspace.yaml", "patches/**", ".nvmrc",
		".enact/env/js/**", "helpers/jest*",
	]])
	action: "full_component"
}

// A lockfile bump runs the tests whose installed packages or links it changed. One that edits a
// manifest too runs them whole (`jestHarness`): its scripts and exports are the harness.
let jestLockfile = {match: ["pnpm-lock.yaml"], engine: "reach"}

// A package's Jest suite: recorded reads pick its tests, for its own sources and for those of
// the packages it imports. A file no rule names, or a suite without recordings, runs it whole.
let jestScope = {
	_root: string
	out: {
		fallback: "all"
		incidental_reads: ["packages/**/*.test.{ts,tsx}"]
		tests: ["\(_root)/**/*.test.{ts,tsx,js,jsx}"]
		rules: [
			jestHarness,
			jestLockfile,
			{match: ["\(_root)/{package.json,tsconfig*.json}"], action: "full_component"},
			{match: ["**/{project.json,rolldown.config.ts,webpack.config.ts,i18next.config.ts}"], action: "ignore"},
			{match: ["{packages,public}/**/*.{ts,tsx,js,jsx,mjs,cjs,json}"], engine: "reach"},
			jestIgnore,
		]
	}
}

// An e2e feature area: its paths select its playwright.config.ts suites' specs, as git
// lists them (on a sparse checkout too), the overlay's untracked specs included.
let e2eSuites = {
	match: [...string]
	_suites: [...string]
	out: {
		"match": match
		command: "git ls-files --cached --others --exclude-standard -- " + strings.Join([for suite in _suites {"'e2e-playwright/\(suite)/*.spec.ts'"}], " ")
	}
}

let e2eAreas = [
	{match: ["pkg/services/ngalert/**", "apps/alerting/**", "public/app/features/alerting/**", "packages/grafana-alerting/**"], _suites: ["alerting-suite"]},
	{
		match: ["apps/dashboard/**", "pkg/services/dashboards/**", "pkg/registry/apis/dashboard/**", "public/app/features/dashboard/**", "public/app/features/dashboard-scene/**", "public/app/features/browse-dashboards/**"]
		_suites: ["dashboards-suite", "dashboard-cujs", "dashboard-new-layouts"]
	},
	// Canvas has no suite of its own at the pin (playwright.config.ts names `canvas`, whose
	// directory doesn't exist): its panel and feature run the panels suite.
	{match: ["public/app/plugins/panel/**", "public/app/features/panel/**", "public/app/features/dashboard-scene/panel-edit/**", "public/app/features/inspector/**", "public/app/features/visualization/**", "public/app/features/canvas/**"], _suites: ["panels-suite"]},
	{match: ["public/app/features/explore/**", "public/app/features/correlations/**", "public/app/features/notebook/**"], _suites: ["notebooks-suite"]},
	{match: ["packages/grafana-flamegraph/**"], _suites: ["notebooks-suite", "panels-suite"]},
	{match: ["packages/grafana-sql/**"], _suites: ["notebooks-suite", "various-suite"]},
	{match: ["public/app/features/plugins/admin/**", "pkg/services/pluginsintegration/**", "packages/grafana-runtime/src/services/pluginMeta/**"], _suites: ["plugin-catalog-suite"]},
	{match: ["pkg/tsdb/graphite/**", "public/app/plugins/datasource/graphite/**"], _suites: ["plugin-e2e/graphite"]},
	{
		match: ["e2e-playwright/test-plugins/**", "packages/grafana-runtime/src/services/pluginExtensions/**", "public/app/features/plugins/extensions/**", "packages/grafana-e2e-selectors/**"]
		_suites: ["test-plugins", "plugin-e2e/plugin-e2e-api-tests"]
	},
	{match: ["public/app/core/journeys/**"], _suites: ["journey-tracking"]},
	{match: ["pkg/services/hooks/**", "public/app/features/admin/**"], _suites: ["diagnostics-suite"]},
	{match: ["apps/provisioning/**", "pkg/registry/apis/provisioning/**"], _suites: ["various-suite", "smoke-tests-suite", "dashboard-new-layouts"]},
	{
		match: [for feature in ["annotations", "commandPalette", "connections", "datasources", "expressions", "folders", "library-panels", "live", "logs", "manage-dashboards", "org", "playlist", "profile", "provisioning", "query", "scopes", "search", "serviceaccounts", "support-bundles", "teams", "templating", "transformers", "trails", "users", "variables"] {"public/app/features/\(feature)/**"}]
		_suites: ["various-suite"]
	},
]

// `ignore` beats every other rule of its scope, wherever it stands: leave out what a test may read.
let jestIgnore = {
	match: [
		"**/*.{md,mdx,scss,css,svg,png,jpg,gif}", "public/app/**/*.{html,txt}",
		"public/{boot,fonts,img,maps,sass}/**", "public/robots.txt",
		"{eslint.config.js,eslint-suppressions.json,.oxfmtrc.json,stylelint.config.js,knip.config.ts,.madgerc,.levignore.js}",
	]
	action: "ignore"
}
let buildIgnore = {match: ["public/{locales,gazetteer}/**"], action: "ignore"}

// Root eslint.config.js loads @grafana/eslint-plugin (packages/grafana-eslint-rules, which
// depends on html-tags) and @grafana/i18n/eslint-plugin (packages/grafana-i18n); including
// both in workspace_scope ensures pnpm --filter installs their dependencies during Preflight.
let eslintLintIncludes = ["packages/grafana-eslint-rules", "packages/grafana-i18n"]

let frontendLint = {
	_up:        string
	_mem_mb:    *6144 | int
	_more:      *[] | [...{}]
	_base_flag: *"" | string
	_lock:      *"" | string
	_direct:    *true | bool
	_dotfiles:  *[] | [...string]
	out: {
		if _direct {direct: true}
		pr_pass_reuse: true
		resources:     {cpus: 2, memory_mb: _mem_mb}
		tasks:         list.Concat([[{command: "\(_up)helpers/frontend-lint.sh \(_base_flag){relative_changed_files}", filter: {include: list.Concat([["**/*.{ts,tsx,js,jsx,mjs,cjs,json,scss,md,mdx}"], _dotfiles]), on_empty: "skip"}, if _lock != "" {lock: _lock}}], _more])
	}
}

let themesVerify = {
	_cwd:     *"" | string
	_up:      *"" | string
	_include: [...string]
	_lock:    *"" | string
	out: {
		name:    "themes-generate"
		command: "pnpm\(_cwd) run themes-generate && git diff --exit-code -- \(_up)public/sass/grafana.dark.css \(_up)public/sass/grafana.light.css \(_up)packages/grafana-data/src/themes/schema.generated.json"
		filter:  {include: _include, on_empty: "skip"}
		if _lock != "" {lock: _lock}
	}
}

let rootI18nVerify = {
	_cwd:     *"" | string
	_include: [...string]
	_exclude: *[] | [...string]
	out: {
		name:    "i18n-verify"
		command: "LANG=en_US.UTF-8 pnpm\(_cwd) exec i18next-cli extract --sync-primary --ci --dry-run"
		filter:  {include: _include, exclude: list.Concat([["**/*.{test,spec}.{ts,tsx}"], _exclude]), on_empty: "skip"}
	}
}

let workspaceI18nVerify = {
	_root:    string
	_catalog: string
	out: {
		name:    "i18n-verify"
		command: "LANG=en_US.UTF-8 pnpm run i18n-extract --ci --dry-run"
		filter:  {include: ["\(_root)/i18next.config.ts", "\(_root)/**/*.{ts,tsx}", "\(_root)/\(_catalog)"], exclude: ["**/*.{test,spec}.{ts,tsx}"], on_empty: "skip"}
	}
}

let npmPackTar = "tar --exclude=public/api-spec.json --exclude=public/api-merged.json -cf - package.json pnpm-lock.yaml pnpm-workspace.yaml tsconfig.json nx.json project.json .browserslistrc patches packages public scripts node_modules"

let packedPackageVerify = {
	_dir:  string
	_lock: *"" | string
	out: {
		name:    "packed-\(_dir)"
		command: "bash -c 'export GRAFANA_COMMIT=\"$(git rev-parse HEAD)\"; tmp=$(mktemp -d \"${RUNNER_TEMP:-/tmp}/enact-pack.XXXXXX\"); trap \"rm -rf \\\"$tmp\\\"\" EXIT; \(npmPackTar) | tar -xf - -C \"$tmp\"; cd \"$tmp/packages/\(_dir)\" && pnpm run build && pnpm_config_pnpmfile=\"$tmp/scripts/pnpm-pack-hooks.cjs\" pnpm pack --out package.tgz && NODE_OPTIONS=\"-C @grafana-app/source\" pnpm exec attw package.tgz --ignore-rules \"false-cjs\" --profile \"node16\" && pnpm exec publint package.tgz'"
		filter:  {include: ["packages/\(_dir)/package.json", "packages/\(_dir)/tsconfig*.json", "packages/\(_dir)/rolldown.config.ts", "packages/\(_dir)/src/index.ts"], on_empty: "skip"}
		if _lock != "" {lock: _lock}
		timeout: "10m"
	}
}

let circularDepsVerify = {
	_include: [...string]
	_exclude: *["**/*.{test,spec}.{ts,tsx}"] | [...string]
	_max:     *0 | int
	_lock:    *"" | string
	out: {
		name: "circular-dependencies"
		if _max == 0 {command: "pnpm exec madge --circular --extensions ts,tsx --no-count --no-spinner ."}
		if _max > 0 {command: "bash -c 'out=$(pnpm exec madge --circular --extensions ts,tsx --no-count --no-spinner . 2>&1) || { count=$(printf \"%s\\n\" \"$out\" | sed -n \"s/.*Found \\([0-9]*\\) circular.*/\\1/p\"); printf \"%s\\n\" \"$out\"; [ -n \"$count\" ] && [ \"$count\" -le \(_max) ]; }'"}
		filter:  {include: _include, exclude: _exclude, on_empty: "skip"}
		if _lock != "" {lock: _lock}
		timeout: "10m"
	}
}

let tscJob = {
	_command:      string
	_mem_mb:       *6144 | int
	pr_pass_reuse: true
	parallel_safe: true
	resources:     {cpus: 2, memory_mb: _mem_mb}
	tasks:         [{command: _command, filter: {exclude: ["**/*.md"], on_empty: "skip"}, timeout: "20m"}]
}

let packages = {
	[string]: {dir: string, deps: [...string], shards: *1 | int, heavy: *false | bool, medium: *false | bool, tests: *true | bool, typecheck: *true | bool, packed: *true | bool, max_circular: *0 | int, lint_more: *[] | [...{}]}
	"@grafana/i18n":          {dir: "grafana-i18n", deps: []}
	"@grafana/schema":        {dir: "grafana-schema", deps: [], tests: false}
	"@grafana/e2e-selectors": {dir: "grafana-e2e-selectors", deps: []}
	"@grafana/data": {
		dir: "grafana-data", deps: ["@grafana/i18n", "@grafana/schema"], shards: 2, heavy: true
		lint_more: [
			(rootI18nVerify & {_cwd: " -C ../..", _include: ["packages/grafana-data/**/*.{ts,tsx}"]}).out,
		]
	}
	// Its tests import @grafana/test-utils (a dev dependency), which imports
	// @grafana/runtime, which depends on @grafana/ui: adding that edge would close a cycle.
	"@grafana/ui": {
		dir: "grafana-ui", deps: ["@grafana/data", "@grafana/e2e-selectors", "@grafana/i18n", "@grafana/schema"], shards: 4, heavy: true, max_circular: 5
		lint_more: [(rootI18nVerify & {_cwd: " -C ../..", _include: ["packages/grafana-ui/**/*.{ts,tsx}"]}).out]
	}
	"@grafana/runtime": {dir: "grafana-runtime", deps: ["@grafana/data", "@grafana/schema", "@grafana/ui"], medium: true}
	"@grafana/api-clients": {dir: "grafana-api-clients", deps: ["@grafana/runtime"]}
	"@grafana/alerting": {
		dir: "grafana-alerting", deps: ["@grafana/api-clients", "@grafana/data", "@grafana/i18n", "@grafana/runtime", "@grafana/test-utils", "@grafana/ui"], medium: true
		lint_more: [(workspaceI18nVerify & {_root: "packages/grafana-alerting", _catalog: "src/locales/en-US/grafana-alerting.json"}).out]
	}
	"@grafana/flamegraph":       {dir: "grafana-flamegraph", deps: ["@grafana/data", "@grafana/test-utils", "@grafana/ui"]}
	"@grafana/o11y-ds-frontend": {dir: "grafana-o11y-ds-frontend", deps: ["@grafana/data", "@grafana/e2e-selectors", "@grafana/plugin-compat", "@grafana/runtime", "@grafana/ui"]}
	"@grafana/openapi": {dir: "grafana-openapi", deps: [], typecheck: false}
	"@grafana/plugin-compat": {dir: "grafana-plugin-compat", deps: ["@grafana/data", "@grafana/runtime", "@grafana/schema"], packed: false, medium: true}
	"@grafana/sql": {
		dir: "grafana-sql", deps: ["@grafana/data", "@grafana/e2e-selectors", "@grafana/i18n", "@grafana/runtime", "@grafana/ui"]
		lint_more: [(workspaceI18nVerify & {_root: "packages/grafana-sql", _catalog: "src/locales/en-US/grafana-sql.json"}).out]
	}
	"@grafana/eslint-plugin": {dir: "grafana-eslint-rules", deps: [], packed: false}
}

let plugins = {
	[string]: {dir: string, deps: [...string], shards: *1 | int, resources: *smallJestResources | {cpus: number, memory_mb: int}, lint_more: *[] | [...{}]}
	"@grafana-plugins/grafana-testdata-datasource": {dir: "grafana-testdata-datasource", deps: ["@grafana/data", "@grafana/e2e-selectors", "@grafana/plugin-configs", "@grafana/runtime", "@grafana/schema", "@grafana/ui"]}
	"@grafana-plugins/graphite":                    {dir: "graphite", deps: ["@grafana/data", "@grafana/plugin-configs", "@grafana/runtime", "@grafana/schema", "@grafana/ui"]}
}

pipeline: {
	// Off: this only says whether recordings made by an older recorder stay valid. All recorded
	// tests of a shard share one Jest transform cache whatever it says. Measured with @swc/jest on
	// 7 tests: over a reused cache a recording keeps every file it read, but loses the lookups of
	// `.swcrc` files and source maps. `jestTransformInputs` covers those.
	analysis: jest_cache_keeps_reads: false
	// Static prepare-time audit (048-agy): integration-{sqlite,mysql,postgres} never materialize
	// public/build via checkout cone, actions/cache, enve prepare/fixture, or helpers/go-*.sh.
	analysis: producer_absence_narrowing: ["public/build"]
	analysis: derived: list.Concat([[
		{
			outputs: ["apps/dashboard/pkg/migration/testdata/output/**", "apps/dashboard/pkg/migration/testdata/dev-dashboards-output/**", "apps/dashboard/pkg/migration/conversion/testdata/output/**", "apps/dashboard/pkg/migration/conversion/testdata/migrated_dashboards_output/**"]
			inputs:  ["apps/dashboard/Makefile", "apps/dashboard/go.mod", "apps/dashboard/go.sum", "apps/dashboard/pkg/apis/**", "apps/dashboard/pkg/migration/**"]
			exclude: ["apps/dashboard/pkg/migration/testdata/output/**", "apps/dashboard/pkg/migration/testdata/dev-dashboards-output/**", "apps/dashboard/pkg/migration/conversion/testdata/output/**", "apps/dashboard/pkg/migration/conversion/testdata/migrated_dashboards_output/**"]
		},
		{
			outputs: ["data", "data/**"]
			inputs:  ["conf/defaults.ini"]
		},
		{
			outputs: ["bin", "bin/**"]
			inputs:  [".enact/ci.cue"]
		},
	], [
		for _, p in plugins {
			outputs: ["public/app/plugins/datasource/\(p.dir)/dist/**"]
			inputs: [
				"public/app/plugins/datasource/\(p.dir)/**",
				"packages/grafana-plugin-configs/**",
				"packages/grafana-i18n/**",
				"packages/grafana-sql/src/utils/raqbMomentCompat.ts",
				"LICENSE",
				"package.json",
				"pnpm-lock.yaml",
				"tsconfig.json",
			]
			exclude: [
				"public/app/plugins/datasource/\(p.dir)/dist/**",
				"public/app/plugins/datasource/\(p.dir)/**/*.{test,spec}.{ts,tsx,js,jsx}",
			]
		},
	]])
	// Jest setup (`public/test/setupTests.ts` -> `scripts/cli/env-util.ts`) reads
	// `conf/defaults.ini` and exposes only `[frontend_dev]`. Projecting to `[frontend_dev]`
	// prevents backend-only INI edits (e.g. `[provisioning]`) from aging or selecting Jest
	// suites while keeping backend, integration, dashboard-golden, and e2e whole-file.
	analysis: projected_inputs: [
		{
			path:        "conf/defaults.ini"
			ini_section: "frontend_dev"
			suites: list.Concat([
				["frontend:test", "@grafana/test-utils:test"],
				[for name, p in packages if p.tests {"\(name):test"}],
				[for name, _ in plugins {"\(name):test"}],
			])
		},
	]

	components: {
		root: {
			title: "Environment, pipeline and CI"
			root:  "."
			watch_paths: [
				"enve.cue", "enve.lock", ".enact/{ci,components,tests_not_run}.cue",
				"helpers/lib.sh", "helpers/flake-retry.sh", "helpers/flake-quarantine.json",
			]
		}

		// Temporary user-authorized component-optimization phase isolation (093-agy, 094-opus, 095-codex):
		// binary pins, schema pins, and generated workflows do not invalidate `root` until
		// AX102 + semantic binary diff land. `ci.cue` and component CUE files remain on `root`
		// via brace glob so structural CUE diffing selects changed components and global policy edits fan out.
		"ci-infra": {
			title: "CI binary pins and generated workflows"
			root:  "."
			watch_paths: [
				".enact/ci_binaries.cue",
				"helpers/install-enact.sh",
				"helpers/e2e-cover-promote-prepare.py",
				"cue.mod/**",
				".github/workflows/ci.yml",
				".github/workflows/ci-matrix.yml",
				".github/workflows/enact-warm.yml",
				".github/workflows/enact-promote.yml",
				".github/workflows/enact-e2e-cover-promote.yml",
				".github/workflows/enact-e2e-nightly-audit.yml",
				".github/workflows/enact-pr-cleanup.yml",
			]
		}

		"go-root": {
			title: "Go workspace and tooling", technology: "go", root: "."
			environment_file: ".enact/env/go/enve.cue"
			watch_paths: [
				".enact/env/go/**", ".enact/go_test_scopes.cue",
				"go.mod", "go.sum", "go.work", "go.work.sum", "Makefile", ".air.toml",
				".citools/**", "hack/**", "tools/**",
				"scripts/ci/backend-tests/**", "scripts/go-workspace/**", "scripts/openapi3/**",
				"helpers/go-packages.sh", "helpers/go-test.sh", "helpers/go-lint.sh", "helpers/k8s-codegen.sh",
			]
			depends_on:      ["root"]
			workspace_scope: include: [
				"pkg", "apps", "kinds", "conf/defaults.ini", "devenv", "public/app/plugins", "public/views",
				"public/dashboards/default.json", "public/img/logo_transparent_400x.png",
				"packages/grafana-data/src/types/featureToggles.gen.ts",
				"packages/grafana-runtime/src/internal/openFeature",
				"docs/sources/setup-grafana/configure-grafana/feature-toggles/index.md",
				"hack", "tools", "scripts", ".citools", "embed.go",
			]
			jobs: lint: {
				direct: true, pr_pass_reuse: true, resources: {cpus: 4, memory_mb: 2048}
				tasks: [
					{name: "modowners", command: "go run scripts/modowners/modowners.go check go.mod", filter: {include: ["go.mod"], on_empty: "skip"}, timeout: "5m"},
					(goWorkspaceVerify & {_include: ["go.mod", "go.sum", "go.work", "go.work.sum", "scripts/go-workspace/**"]}).out,
					{name: "k8s-codegen", command: "helpers/k8s-codegen.sh --common", filter: {include: ["hack/**"], on_empty: "skip"}, timeout: "10m"},
					(shellcheckVerify).out,
				]
			}
		}

		// Lint-only Go config files isolated from `go-root` so linter rule / modowners edits
		// do not fan out across all 48 Go unit and MySQL/Postgres/SQLite integration shards.
		"go-lint-config": {
			title: "Go lint and modowners config", technology: "go", root: "."
			environment_file: ".enact/env/go/enve.cue"
			watch_paths:      [".golangci.yml", "pkg/ruleguard.rules.go", "scripts/modowners/**"]
			depends_on:       ["root", "go-root"]
			workspace_scope: include: [".citools", "scripts/modowners", "pkg", "public/views", ".golangci.yml", "go.mod", "go.sum", "go.work", "go.work.sum"]
			jobs: lint: (goLint & {
				_lock: "grafana-go-checkout"
				_more: [
					{name: "golangci-config", command: "helpers/go-lint.sh --config-verify", filter: {include: [".golangci.yml"], on_empty: "skip"}, lock: "grafana-go-checkout", timeout: "2m"},
					{name: "modowners", command: "go run scripts/modowners/modowners.go check go.mod", filter: {include: ["scripts/modowners/**"], on_empty: "skip"}, lock: "grafana-go-checkout", timeout: "5m"},
				]
			}).out & {parallel_safe: true}
		}

		"js-root": {
			title: "pnpm workspace and frontend tooling", technology: "typescript", root: "."
			environment_file: ".enact/env/js/enve.cue"
			watch_paths: list.Concat([jestTransformInputsOwned, [
				".enact/env/js/**",
				"package.json", "pnpm-lock.yaml", "pnpm-workspace.yaml", "patches/**",
				"nx.json", "project.json", ".nvmrc", ".browserslistrc",
				"tsconfig.json", "tsconfig.smoke.json", "jest.config.js", "jest.config.codeowner.js",
				"i18next.config.ts", ".nxignore",
				"scripts/tsconfig.base.json", "scripts/webpack/**", "scripts/rspack/**", "scripts/release/**",
				"scripts/cli/**", "scripts/codemods/**", "scripts/codeowners-manifest/**",
				"scripts/*.js", "scripts/*.cjs", "scripts/*.mjs", "scripts/*.ts", "scripts/validate-npm-packages.sh", "scripts/docs/**",
				"packages/README.md", "packages/rolldown.config.parts.ts",
				"packages/get-document/**", "packages/mapbox-jsonlint-lines-primitives/**",
				"public/test/**",
				"helpers/jest.sh", "helpers/jest-related.sh", "helpers/jest-filter.cjs",
				"helpers/jest-attribution.cjs", "helpers/frontend-lint.sh", "helpers/plugin-typecheck.sh",
			]])
			depends_on:      ["root"]
			workspace_scope: include: ["conf", "patches", "scripts", "public", "apps/shorturl/plugin/src", "apps/dashboard/pkg/migration/conversion/testdata/input", "pkg/tests/apis/openapi_snapshots", "packages", "e2e-playwright/test-plugins"]
			jobs: lint: (frontendLint & {
				_up:     ""
				_mem_mb: 2048
				_more: [
					{name: "pnpm-dedupe", command: "bash -c 'out=$(pnpm dedupe --check 2>&1) || { printf \"%s\\n\" \"$out\"; printf \"%s\\n\" \"$out\" | grep -Fq \"The lockfile would be rewritten, but no dependency resolution would change.\" || exit 1; }'", filter: {include: ["package.json", "pnpm-lock.yaml", "pnpm-workspace.yaml"], on_empty: "skip"}, timeout: "5m"},
					(rootI18nVerify & {_include: ["i18next.config.ts"]}).out,
					{name: "test:rspack", command: "pnpm run test:rspack", filter: {include: ["scripts/rspack/**", "package.json", "pnpm-lock.yaml"], on_empty: "skip"}, timeout: "5m"},
					{name: "test:release", command: "pnpm run test:release", filter: {include: ["scripts/release/**", "package.json", "pnpm-lock.yaml"], on_empty: "skip"}, timeout: "5m"},
				]
			}).out & {parallel_safe: true}
			jobs: typecheck: {
				pr_pass_reuse: true, parallel_safe: true, resources: {cpus: 2, memory_mb: 6144}
				tasks: [
					{name: "typecheck:smoke", command: "pnpm run typecheck:smoke", filter: {include: ["tsconfig.smoke.json", "scripts/tsconfig.base.json", "scripts/cuj-smoke.ts"], on_empty: "skip"}, timeout: "5m"},
					{name: "typecheck:rspack", command: "pnpm exec tsc --noEmit -p scripts/rspack/tsconfig.json", filter: {include: ["scripts/rspack/**", "scripts/tsconfig.base.json", "tsconfig.json"], on_empty: "skip"}, timeout: "5m"},
					{name: "typecheck:release", command: "pnpm exec tsc --noEmit -p scripts/release/tsconfig.json", filter: {include: ["scripts/release/**", "scripts/tsconfig.base.json", "tsconfig.json"], on_empty: "skip"}, timeout: "5m"},
				]
			}
		}

		// Lint-only config files (ESLint, oxfmt, Stylelint, Knip, Madge, suppressions) that
		// do not affect JS builds, typechecks, or Jest suites — isolated from `js-root` so
		// lint/formatting config edits do not fan out across all 25 JS components.
		"js-lint-config": {
			title: "Frontend lint and formatting config", technology: "typescript", root: "."
			environment_file: ".enact/env/js/enve.cue"
			watch_paths: [
				"eslint-suppressions.json", "eslint.config.js", ".oxfmtrc.json",
				"stylelint.config.js", "knip.config.ts", ".madgerc", ".levignore.js",
			]
			// The lint tools' versions and the repository's ESLint plugins: a change of any of
			// them lints the whole tree here, once, instead of in every component.
			depends_on: ["root", "js-root", "@grafana/eslint-plugin", "@grafana/i18n"]
			// Every directory with a file ESLint or oxfmt checks.
			workspace_scope: include: list.Concat([eslintLintIncludes, [
				"public", "packages", "docs", "apps", "e2e-playwright", "devenv", "scripts", "contribute", "conf", "emails",
				"helpers", "packaging", "grafana-mixin", "hack", ".changelog-archive", ".claude", ".citools",
			]])
			jobs: lint: (frontendLint & {
				_up:        ""
				_mem_mb:    4096
				_direct:    false
				_dotfiles: [".oxfmtrc.json"]
				_base_flag: "--tree --base={diff_base} "
				_lock:      "grafana-js-checkout"
				_more: [
					(circularDepsVerify & {_include: [".madgerc"], _max: 254, _lock: "grafana-js-checkout"}).out,
					{name: "stylelint-config", command: "node -e 'require(\"./stylelint.config.js\")'", filter: {include: ["stylelint.config.js"], on_empty: "skip"}, timeout: "1m"},
					{name: "knip-config", command: "pnpm exec knip --config knip.config.ts --no-exit-code --workspace packages/grafana-i18n", filter: {include: ["knip.config.ts"], on_empty: "skip"}, timeout: "3m"},
					{name: "levignore-config", command: "node -e 'require(\"./.levignore.js\")'", filter: {include: [".levignore.js"], on_empty: "skip"}, timeout: "1m"},
				]
			}).out & {parallel_safe: true}
		}

		base: {
			title: "Go platform modules", kind: "library", domain: "backend", technology: "go", root: "."
			environment_file: ".enact/env/go/enve.cue"
			watch_paths: [for m in baseModules {"\(m)/**"}]
			depends_on:  ["go-root"]
			resources:        {cpus: 2, memory_mb: 2048}
			shards:           2
			recorder:         "trace"
			record_resources: {cpus: 2, memory_mb: 2048}
			jobs: lint: (goLint & {
				_lock: "grafana-go-checkout"
				_more: [
					(goWorkspaceVerify & {_include: [for m in baseModules {"\(m)/go.{mod,sum}"}], _lock: "grafana-go-checkout"}).out,
				]
			}).out
			// Apart from lint: it deletes and recreates files that lint and tests read.
			jobs: codegen: {
				direct:          true
				pr_pass_reuse:   true
				writes_checkout: true
				resources: {cpus: 2, memory_mb: 2048}
				tasks: [
					{name: "k8s-codegen", command: "helpers/k8s-codegen.sh --common", filter: {include: ["pkg/apimachinery/apis/**", "pkg/apimachinery/generated/**"], on_empty: "skip"}, lock: "grafana-go-checkout", timeout: "10m"},
				]
			}
			jobs: test: {pr_pass_reuse: true, tasks: [{command: "helpers/go-test.sh base {shard_index} {shard_total} @{targets_file}", timeout: "30m"}]}
			target_scope: {
				fallback:           "none"
				tests:              [for m in baseModules {"\(m)/**/*_test.go"}]
				exclude_test_names: "^TestIntegration"
				rules:              (goRules & {_suite: "base"}).out
			}
		}

		backend: {
			title: "Go backend (root module and apps)", kind: "service", domain: "backend", technology: "go", root: "."
			environment_file: ".enact/env/go/enve.cue"
			uses: [{protocol: "ipc", target: "base", title: "Uses apimachinery, apiserver & unified storage"}]
			watch_paths:      backendSources
			depends_on:       ["go-root", "base"]
			// pkg/tests/compat reads the real CODEOWNERS. Not watched: that would run every browser test.
			workspace_scope:  include: list.Concat([backendTrees, [".github/CODEOWNERS"]])
			resources:        {cpus: 4, memory_mb: 5120}
			shards:           8
			recorder:         "trace"
			record_resources: {cpus: 4, memory_mb: 5120}
			// Serialize Go preflight checkout writers/linters in the same checkout (ReadySet orders
			// components, not sibling jobs or unrelated components) without coupling cache keys.
			jobs: lint: (goLint & {
				_cpus:    4
				_mem_mb:  7168
				_exclude: [for m in baseModules {"\(m)/**"}]
				_lock:    "grafana-go-checkout"
			}).out & {parallel_safe: true}
			jobs: codegen: {
				direct:        true
				pr_pass_reuse: true
				// Generators delete and recreate tracked files that lint and type checks read.
				writes_checkout: true
				resources: {cpus: 3, memory_mb: 7168}
				tasks: [
					(goWorkspaceVerify & {_include: ["{pkg,apps}/**/go.{mod,sum}"], _lock: "grafana-go-checkout"}).out,
					{name: "wire", command: "make gen-go && git diff --exit-code -- pkg/server/wire_gen.go pkg/server/bootstrap/wire/", filter: {include: ["pkg/build/wire/**", "pkg/server/**", "pkg/services/**", "pkg/api/**"], exclude: ["**/*_test.go"], on_empty: "skip"}, lock: "grafana-go-checkout", timeout: "10m"},
					{
						name:    "codegen"
						command: "make fix-cue && git diff --exit-code -- '**/*.cue' && CODEGEN_VERIFY=1 make gen-cue && git diff --exit-code -- apps/dashboard/pkg/apis/dashboard/ && CODEGEN_VERIFY=1 make gen-jsonnet && git diff --exit-code -- devenv/ && CODEGEN_VERIFY=1 make gen-app-manifests-unistore"
						filter: {
							include: ["kinds/**", "pkg/codegen/**", "pkg/kindsys/**", "pkg/plugins/codegen/**", "public/app/plugins/gen.go", "public/app/plugins/**/plugin.json", "apps/**/*.cue", "devenv/jsonnet/**", "devenv/dev-dashboards/**", "pkg/storage/unified/resource/**"]
							exclude: ["**/*_test.go"]
							on_empty: "skip"
						}
						lock:    "grafana-go-checkout"
						timeout: "15m"
					},
					{name: "swagger", command: "bash -c 'trap \"git checkout -- public/api-merged.json 2>/dev/null || true; rm -f public/api-spec.json\" EXIT; make swagger-gen'", filter: {include: ["pkg/api/**", "pkg/server/**", "pkg/services/ngalert/api/**"], exclude: ["**/*_test.go"], on_empty: "skip"}, lock: "grafana-go-checkout", timeout: "15m"},
					{name: "k8s-codegen", command: "helpers/k8s-codegen.sh {changed_files}", filter: {include: ["pkg/apis/**", "pkg/apimachinery/apis/**", "pkg/generated/**", "apps/*/pkg/{apis,generated}/**", "apps/alerting/*/pkg/{apis,generated}/**", "apps/*/kinds/**", "apps/alerting/*/kinds/**"], on_empty: "skip"}, lock: "grafana-go-checkout", timeout: "15m"},
				]
			}
			jobs: "build-cover": {
				worker:      "github"
				arch:        "x86_64"
				arch_reason: "share x86_64 bin/grafana-cover across hosted e2e:test shards without cross-arch cache misses"
				services:    false
				resources:   {cpus: 4, memory_mb: 6144}
				outputs: {
					paths:   ["bin/grafana-cover"]
					key:     ["go.mod", "go.sum", "go.work", "go.work.sum", "Makefile", "embed.go", "apps/**", "cue.mod/**", "kinds/**", "pkg/**", "public/app/plugins/gen.go", "public/app/plugins/**/plugin.json", "helpers/e2e-build-cover.sh"]
					exclude: ["**/*_test.go"]
				}
				tasks: [{command: "helpers/e2e-build-cover.sh ./bin/grafana-cover", timeout: "30m"}]
			}
			jobs: test: {pr_pass_reuse: true, tasks: [{command: "helpers/go-test.sh backend {shard_index} {shard_total} @{targets_file}", timeout: "45m"}]}
			target_scope: {
				fallback:           "none"
				tests:              ["{pkg,apps}/**/*_test.go"]
				exclude:            list.Concat([_backendExclude, [for m in baseModules if m != "pkg/plugins/codegen" {"\(m)/**/*_test.go"}]])
				exclude_test_names: "^(TestIntegration|TestFeatureToggleFiles$)"
				not_run:            _backendNotRun
				rules:              (goRules & {_suite: "backend"}).out
			}
		}

		"pg-env": {
			title: "PostgreSQL test environment", root: "."
			watch_paths: [".enact/env/pg/**", "helpers/postgres-setup.sh"]
			depends_on:  ["root"]
		}

		"mysql-env": {
			title: "MySQL test environment", root: "."
			watch_paths: [".enact/env/mysql/**", "helpers/mysql-setup.sh"]
			depends_on:  ["root"]
		}

		for db, dbServices in databases {
			"integration-\(db)": {
				title: "Integration tests (\(db))", kind: "verification", domain: "verification", technology: "go", root: "."
				environment_file: [if db == "postgres" {".enact/env/pg/enve.cue"}, if db == "mysql" {".enact/env/mysql/enve.cue"}, ".enact/env/go/enve.cue"][0]
				watch_paths:     list.Concat([backendSources, databaseSetup[db]])
				depends_on:      list.Concat([["go-root", "base"], databaseDeps[db]])
				workspace_scope: include: backendTrees
				// Measured 2c vs 4c benchmark (linux2, 11 PG pkgs) + Mirror #42/#43 live telemetry:
				// - postgres/mysql run 4c (4w x GMP=1 / 3w x GMP=1) at 6 shards each (12 x 4c = 48c on ~36c dedicated fleet, cutting 2 queue waves vs 12 shards).
				// - postgres & mysql both use 7168M (c4m8g): postgres dropped memory.max events 99x (117k -> 1,236) on c4m8g, while mysql hit 101k on c4m7g; sqlite stays 4c / 7168M + 16 shards.
				resources:       {cpus: 4, memory_mb: 7168}
				shards:          [if db == "sqlite" {16}, 6][0]
				if db == "sqlite" {
					max_shards:       16
					recorder:         "trace"
					record_resources: {cpus: 4, memory_mb: 7168}
				}
				services: dbServices
				jobs: test: {
					pr_pass_reuse: true
					if db != "sqlite" {
						// Keep c4m8g (7168M + 1024M reserve = 8192M) in advisory mode so 1-shot peaks (7.34 GiB MySQL / 6.55 GiB PG)
						// never upsize to c4m10g/c4m11g (which excludes l7's 8192M cap and cuts fleet DB concurrency 8 -> 5, #45 q=910s),
						// while avoiding Bounded mode's hard error when proposed > policy.max and retaining shadow forecast telemetry.
						resource_forecast: mode: "advisory"
					}
					tasks: [{command: "helpers/go-test.sh integration {shard_index} {shard_total} @{targets_file}", timeout: "60m", if db != "sqlite" {env: GRAFANA_TEST_DB: db}}]
				}
				target_scope: {
					fallback:   "none"
					tests:      _integrationTests
					test_names:         "^TestIntegration"
					exclude_test_names: "^(TestIntegrationRemoteAlertmanagerConfigUpload|TestIntegrationRemoteAlertmanagerHistoricalConfigActivation|TestIntegrationProvisioning_GitRepositoryWritePermissions|TestIntegrationProvisioning_CreatingAndGetting|TestIntegrationProvisioning_ReadOnlyRepositoryNoWebhook)$"
					if db != "sqlite" {footprints_from: "integration-sqlite:test"}
					incidental_reads: [
						"public/app/plugins/**/*.ts",
						"public/app/plugins/**/*.tsx",
						"public/app/plugins/**/*.js",
						"public/app/plugins/**/*.jsx",
					]
					rules: list.Concat([
						[{match: [
							"public/app/plugins/**/*.ts",
							"public/app/plugins/**/*.tsx",
							"public/app/plugins/**/*.js",
							"public/app/plugins/**/*.jsx",
						], action: "ignore"}],
						(goRules & {_suite: "integration"}).out,
					])
				}
			}
		}

		for name, p in packages {
			let _pkgLintMem = [if p.heavy {3072}, if p.medium {2048}, 1792][0]
			let _pkgTscMem = [if p.heavy {3072}, 2048][0]
			let _pkgJestRes = [if p.heavy {jestResources}, if p.medium {mediumJestResources}, smallJestResources][0]
			(name): {
				title: "\(name) package", kind: "library", domain: "packages", technology: "typescript", root: "packages/\(p.dir)"
				environment_file: ".enact/env/js/enve.cue"
				depends_on: list.Concat([["js-root"], p.deps])
				if p.typecheck {jobs: typecheck: tscJob & {_command: "pnpm run typecheck", _mem_mb: _pkgTscMem}}
				jobs: lint: (frontendLint & {
					_up:     "../../"
					_mem_mb: _pkgLintMem
					_more: list.Concat([
						p.lint_more,
						[
							(circularDepsVerify & {_include: ["packages/\(p.dir)/**/*.{ts,tsx}"], _max: p.max_circular}).out,
						],
					])
				}).out & {parallel_safe: true}
				resources: _pkgJestRes
				// Root eslint.config.js loads @grafana/eslint-plugin & @grafana/i18n/eslint-plugin.
				// Root jest.config.js loads public/test/setupTests.ts -> @grafana/test-utils
				// (which cannot be in depends_on for lower packages like @grafana/data without
				// closing a cycle through @grafana/runtime).
				workspace_scope: include: list.Concat([
					eslintLintIncludes,
					[if p.tests {"packages/grafana-test-utils"}],
				])
				if p.tests {
					recorder:         "own_linux"
					recorded_by:      ["enact-node"]
					record_resources: [if p.heavy {{cpus: 4, memory_mb: 4096}}, _pkgJestRes][0]
					jobs: test:       (jestTest & {_up: "../../"}).out
					shards:           p.shards
					target_scope:     (jestScope & {_root: "packages/\(p.dir)"}).out
				}
			}
		}

		"@grafana/test-utils": {
			title: "@grafana/test-utils package", technology: "typescript", root: "packages/grafana-test-utils"
			environment_file: ".enact/env/js/enve.cue"
			depends_on:       ["js-root", "@grafana/api-clients", "@grafana/runtime"]
			workspace_scope:  include: eslintLintIncludes
			resources:        smallJestResources
			record_resources: smallJestResources
			jobs: typecheck: tscJob & {_command: "pnpm run typecheck", _mem_mb: 2048}
			jobs: lint: (frontendLint & {
				_up:     "../../"
				_mem_mb: 2048
				_more: [
					(circularDepsVerify & {_include: ["packages/grafana-test-utils/**/*.{ts,tsx}"]}).out,
				]
			}).out & {parallel_safe: true}
			jobs: test: {pr_pass_reuse: true, tasks: [{command: "../../helpers/jest.sh . {shard_index} {shard_total} . -- {relative_targets}", timeout: "20m"}]}
			recorder:     "own_linux"
			recorded_by:  ["enact-node"]
			target_scope: (jestScope & {_root: "packages/grafana-test-utils"}).out
		}

		"@grafana/plugin-configs": {
			title: "@grafana/plugin-configs package", technology: "typescript", root: "packages/grafana-plugin-configs"
			environment_file: ".enact/env/js/enve.cue"
			depends_on:       ["js-root"]
			workspace_scope:  include: eslintLintIncludes
			jobs: lint: (frontendLint & {
				_up:     "../../"
				_mem_mb: 2048
				_more: [
					(circularDepsVerify & {_include: ["packages/grafana-plugin-configs/**/*.{ts,tsx}"]}).out,
				]
			}).out & {parallel_safe: true}
		}

		for name, p in plugins {
			(name): {
				title: "\(name) (decoupled plugin)", kind: "addon", domain: "plugins", technology: "typescript", root: "public/app/plugins/datasource/\(p.dir)"
				environment_file: ".enact/env/js/enve.cue"
				depends_on: list.Concat([["js-root"], p.deps])
				jobs: typecheck: tscJob & {_command: "../../../../../helpers/plugin-typecheck.sh .", _mem_mb: 1536}
				jobs: lint: (frontendLint & {
					_up:     "../../../../../"
					_mem_mb: 512
					_more: list.Concat([
						p.lint_more,
						[
							(circularDepsVerify & {_include: ["public/app/plugins/datasource/\(p.dir)/**/*.{ts,tsx}"]}).out,
						],
					])
				}).out & {parallel_safe: true}
				shards:           p.shards
				resources:        p.resources
				record_resources: p.resources
				workspace_scope: include: list.Concat([eslintLintIncludes, ["packages/grafana-test-utils"]])
				jobs: test: {pr_pass_reuse: true, tasks: [{command: "../../../../../helpers/jest.sh . {shard_index} {shard_total} . -- {relative_targets}", timeout: "20m"}]}
				recorder:     "own_linux"
				recorded_by:  ["enact-node"]
				target_scope: (jestScope & {_root: "public/app/plugins/datasource/\(p.dir)"}).out
			}
		}

		frontend: {
			title: "Frontend app", kind: "app", domain: "frontend", technology: "typescript", root: "."
			environment_file: ".enact/env/js/enve.cue"
			uses: [{protocol: "http", target: "backend", title: "Queries dashboards, alerting & datasource APIs"}]
			watch_paths: [
				"public/app/{api,core,extensions,features,routes,store,types}/**",
				"public/app/plugins/panel/**",
				"public/app/plugins/datasource/{alertmanager,dashboard,grafana,mixed}/**",
				"public/app/{AppWrapper.tsx,app.ts,dev-utils.ts,dev.ts,index.ts,initApp.ts,initPreferences.ts,initPreferences.test.ts,legacyAPIHandling.ts,legacyAPIHandling.test.ts,polyfills.ts}",
				"public/{boot,fonts,img,lib,locales,maps,gazetteer,sass,swagger,vendor}/**",
				"public/{api-enterprise-spec.json,api-merged.json,openapi3.json,mockServiceWorker.js,robots.txt}",
				"public/test/**/*.test.{ts,tsx,js,jsx}",
				"scripts/tests/**",
				"apps/shorturl/plugin/src/**",
				"helpers/frontend-lint-all.sh",
				"helpers/frontend-typecheck.sh",
				"helpers/e2e-build-frontend.sh",
			]
			depends_on: ["js-root", "@grafana/alerting", "@grafana/api-clients", "@grafana/data", "@grafana/e2e-selectors", "@grafana/flamegraph", "@grafana/i18n", "@grafana/o11y-ds-frontend", "@grafana/runtime", "@grafana/schema", "@grafana/sql", "@grafana/ui", "@grafana/test-utils"]
			workspace_scope: include: list.Concat([eslintLintIncludes, [
				"docs/sources/visualizations/panels-visualizations/query-transform-data/transform-data/index.md",
			]])
			resources:  {cpus: 4, memory_mb: 5120}
			shards:     12
			jobs: lint: {
				direct:        true
				pr_pass_reuse: true
				parallel_safe: true
				resources:     {cpus: 4, memory_mb: 5120}
				tasks: [{command: "helpers/frontend-lint-all.sh {relative_changed_files}", filter: {include: ["**/*.{ts,tsx,js,jsx,mjs,cjs,json,scss,md,mdx}"], on_empty: "skip"}, timeout: "15m"}]
			}
			jobs: typecheck: {
				direct: true, pr_pass_reuse: true, parallel_safe: true, resources: {cpus: 4, memory_mb: 8192}
				tasks: [
					{command: "helpers/frontend-typecheck.sh", filter: {exclude: ["**/*.md"], on_empty: "skip"}, timeout: "30m"},
					{name: "typecheck:smoke", command: "pnpm run typecheck:smoke", filter: {include: ["public/app/core/journeys/__smoke__/**/*.ts", "public/app/core/journeys/*.smoke.ts"], on_empty: "skip"}, timeout: "5m"},
				]
			}
			jobs: build: {
				worker:      "github"
				arch:        "x86_64"
				arch_reason: "share x86_64 frontend bundles across hosted e2e:test shards without cross-arch cache misses"
				services:    false
				resources:   {cpus: 4, memory_mb: 7168}
				outputs: {
					paths:   ["public/build", "public/build-swagger", "public/app/plugins/datasource/*/dist"]
					key:     ["package.json", "pnpm-lock.yaml", "pnpm-workspace.yaml", "tsconfig.json", "nx.json", "project.json", ".browserslistrc", "LICENSE", "patches/**", "packages/**", "public/**", "scripts/**", "helpers/e2e-build-frontend.sh"]
					exclude: ["**/*.test.{ts,tsx,js,jsx}", "**/*.stories.{ts,tsx}"]
				}
				tasks: [{command: "helpers/e2e-build-frontend.sh", timeout: "30m"}]
			}
			jobs: test:       {pr_pass_reuse: true, tasks: [{command: "helpers/jest.sh . {shard_index} {shard_total} \(frontendTests) -- @{targets_file}", timeout: "45m"}]}
			recorder:         "own_linux"
			recorded_by:      ["enact-node"]
			// 4c/5120M (c4m6g) on recording shards matches resources ({cpus: 4, memory_mb: 5120}) so
			// mixed 4-traced + ordinary 3-worker Jest shards never starve on 2c (c2m6g) or OOM on 4 GiB (c4m4g).
			record_resources: {cpus: 4, memory_mb: 5120}
			target_scope: {
				fallback:         "all"
				incidental_reads: ["packages/**/*.test.{ts,tsx}"]
				tests: [
					"public/app/{api,core,extensions,features,routes,store,types}/**/*.test.{ts,tsx,js,jsx}",
					"public/app/plugins/panel/**/*.test.{ts,tsx,js,jsx}",
					"public/app/plugins/datasource/{alertmanager,dashboard,grafana,mixed}/**/*.test.{ts,tsx,js,jsx}",
					"public/app/{initPreferences,legacyAPIHandling}.test.ts",
					"public/swagger/**/*.test.{ts,tsx,js,jsx}",
					"public/test/**/*.test.{ts,tsx,js,jsx}",
					"scripts/tests/**/*.test.{ts,tsx,js,jsx}",
				]
				exclude: goldenTests
				rules: [
					{match: goldenTests, action: "ignore"},
					jestHarness,
					jestLockfile,
					{match: ["public/*.json", "public/{app,dashboards}/**/*.json", "public/mockServiceWorker.js", "public/{vendor,lib}/**"], action: "full_component"},
					{match: ["packages/**/*.{ts,tsx,js,jsx,mjs,cjs}", "public/**/*.{ts,tsx,js,jsx,mjs,cjs}", "public/{locales,gazetteer}/**/*.{json,geojson}", "scripts/tests/**/*.{ts,tsx,js,jsx}", "apps/shorturl/plugin/src/**/*.{ts,tsx,js,jsx}"], engine: "reach"},
					jestIgnore,
				]
			}
		}

		"dashboard-golden": {
			title: "Dashboard migration golden files", technology: ["go", "typescript"], root: "."
			environment_file: ".enact/env/go-js/enve.cue"
			watch_paths: list.Concat([[".enact/env/go-js/**", "apps/dashboard/Makefile", "apps/dashboard/go.mod", "apps/dashboard/go.sum", "apps/dashboard/pkg/apis/**", "apps/dashboard/pkg/migration/**", "public/app/features/dashboard/**", "public/app/features/dashboard-scene/**", "helpers/dashboard-golden.sh"], goldenTests])
			depends_on:       ["js-root", "go-root", "base", "@grafana/data", "@grafana/schema"]
			resources:        {cpus: 2, memory_mb: 3072}
			recorder:         "own_linux"
			recorded_by:      ["enact-node"]
			record_resources: {cpus: 2, memory_mb: 3072}
			jobs: test:       {pr_pass_reuse: true, tasks: [{command: "helpers/dashboard-golden.sh {targets}", timeout: "20m"}]}
			target_scope: {
				fallback: "none", tests: goldenTests
				rules: [
					// A golden-test-only edit selects only those changed golden test(s); any
					// non-golden-test edit under apps/dashboard or dashboard(-scene) selects
					// all golden tests safely.
					{match: ["apps/dashboard/**", "public/app/features/dashboard/**", "public/app/features/dashboard-scene/**"], command: "bash -c 'all=($1); shift; for f in \"$@\"; do case \" ${all[*]} \" in *\" $f \"*) printf \"%s\\n\" \"$f\";; *) printf \"%s\\n\" \"${all[@]}\"; exit 0;; esac; done' _ '\(strings.Join(goldenTests, " "))' {changed_files}"},
					{match: list.Concat([jestTransformInputs, ["helpers/dashboard-golden.sh", ".enact/env/go-js/**"]]), action: "full_component"},
					jestIgnore, buildIgnore,
				]
			}
		}

		e2e: {
			title: "End-to-end tests (Playwright)", kind: "verification", domain: "verification", root: "e2e-playwright"
			environment_file: ".enact/env/e2e/enve.cue"
			watch_paths: [".enact/env/e2e/**", "e2e-playwright/**", "playwright.config.ts", "playwright.storybook.config.ts", "helpers/playwright.sh", "helpers/playwright-enact.config.ts", "helpers/e2e-build.sh", "helpers/e2e-build-cover.sh", "helpers/e2e-build-plugins.sh", "helpers/e2e-cover-shadow.sh", "helpers/e2e-cover-shadow.py", "helpers/e2e-cover-select.sh"]
			depends_on:  ["backend", "frontend", "@grafana-plugins/grafana-testdata-datasource", "@grafana-plugins/graphite"]
			resources:   {cpus: 4, memory_mb: 4608}
			shards:      20
			// Floor dynamic subcritical collapse at 14 shards (~16-17 specs = 2 batches of 8, <= 420s)
			// so medium/full E2E selections never collapse to 9 shards x 708s (#22), while small
			// e2eAreas selections (#19/#23) still adapt down to 1-3 shards before collapse runs.
			min_shards:  14
			jobs: {
				lint: (frontendLint & {_up: "../", _mem_mb: 1024}).out
				"build-catalog-plugins": {
					technology:       "typescript"
					environment_file: ".enact/env/go-js/enve.cue"
					worker:           "github"
					arch:             "x86_64"
					arch_reason:      "share x86_64 catalog and test plugins across hosted e2e:test shards without cross-arch cache misses"
					services:         false
					resources:        {cpus: 4, memory_mb: 4096}
					outputs: {
						paths:   ["e2e-playwright/test-plugins/*/dist", "data/plugins-bundled"]
						key:     ["package.json", "pnpm-lock.yaml", "pnpm-workspace.yaml", "Makefile", "scripts/download-catalog-plugins.sh", "scripts/catalog-plugins-defaults", "e2e-playwright/test-plugins/**", "helpers/e2e-build-plugins.sh", "tsconfig.json", "packages/grafana-plugin-configs/**", "packages/grafana-i18n/**", "packages/grafana-schema/**"]
						exclude: ["**/*.test.{ts,tsx,js,jsx}", "**/*.stories.{ts,tsx}"]
					}
					tasks: [{command: "../helpers/e2e-build-plugins.sh", timeout: "20m"}]
				}
				test: {technology: "typescript", worker: "github", needs: ["backend:build-cover", "frontend:build", "build-catalog-plugins"], pr_pass_reuse: true, tasks: [{command: "../helpers/playwright.sh {shard_index} {shard_total} {relative_targets}", env: {ENACT_E2E_COVER_RECORD: "1"}, timeout: "45m"}]}
			}
			workspace_scope: {
				include:              ["e2e-playwright", "playwright.config.ts", "playwright.storybook.config.ts", "conf", "devenv", "emails", "public", "packages", "scripts", "pkg", "apps", "kinds", "embed.go", "Makefile", "go.mod", "go.sum", "go.work", "go.work.sum"]
				include_dependencies: true
			}
			target_scope: {
				fallback: "all", tests: ["e2e-playwright/**/*.spec.ts"]
				not_run: [{
					tests:  [
						"e2e-playwright/dashboards-search-suite/dashboards-search.spec.ts",
						"e2e-playwright/storybook/code-editor.spec.ts",
						"e2e-playwright/storybook/combobox.spec.ts",
						"e2e-playwright/storybook/panel-chrome.spec.ts",
						"e2e-playwright/storybook/table-cell-preview.spec.ts",
						"e2e-playwright/storybook/table-scrollbar.spec.ts",
						"e2e-playwright/storybook/tag.spec.ts",
						"e2e-playwright/storybook/time-range-input.spec.ts",
						"e2e-playwright/storybook/time-range-picker.spec.ts",
						"e2e-playwright/storybook/verify.spec.ts",
					]
					reason: "Specs outside playwright.config.ts or not run by it (storybook/*.spec.ts run under playwright.storybook.config.ts; dashboards-search-suite has no project in playwright.config.ts)"
				}, {
					tests:  ["e2e-playwright/dashboard-cujs/global-setup.spec.ts", "e2e-playwright/dashboard-cujs/global-teardown.spec.ts"]
					reason: "Project lifecycle setup/teardown specs for dashboard-cujs: global-setup.spec.ts runs automatically via Playwright dependencies: ['dashboard-cujs-setup'] whenever any dashboard-cujs spec runs, while scheduling global-teardown.spec.ts as a standalone target triggers dependencies: ['dashboard-cujs'] and re-runs all 34 dashboard-cujs tests (4.1m duplicate work) inside its shard; each shard tears down its own ephemeral grafana-server"
				}]
				// A change whose every file lies in a feature area runs that area's suites
				// (impl/08); any other file, shared server plumbing included, keeps the suite
				// whole (`fallback: "all"`).
				rules: list.Concat([[
					{match: ["e2e-playwright/**/*.ts"], engine: "typescript"},
					jestIgnore, buildIgnore,
					// Go and jest tests and stories build into no server or bundle a spec runs against.
					{match: ["**/*_test.go", "**/*.test.{ts,tsx,js,jsx}", "**/*.stories.{ts,tsx}"], action: "ignore"},
					// The harness every spec runs under.
					{match: ["playwright.config.ts", "helpers/playwright.sh", "helpers/playwright-enact.config.ts", "helpers/e2e-build.sh", "helpers/e2e-build-plugins.sh", "helpers/e2e-cover-select.sh", "e2e-playwright/fixtures/**"], action: "full_component"},
				], [for area in e2eAreas {(e2eSuites & area).out}], [
					// Fail-closed active E2E Go-coverage selector (`enact ci e2e-cover evaluate`).
					// Honors ENACT_E2E_GO_TIA_DISABLE kill switch, spine globs, and fails closed
					// to full_component when the promoted coverage map is missing or stale.
					{match: ["pkg/**/*.go", "apps/**/*.go"], command: "helpers/e2e-cover-select.sh {changed_files}"},
				]])
			}
		}

		// Dedicated feature-toggles verification component (285-opus, 286-codex): runs
		// TestFeatureToggleFiles in a private writable temp copy so its JSON/CSV writes
		// never mutate the shared checkout.
		"feature-toggles": {
			title: "Feature toggles codegen verification", technology: "go", root: "."
			environment_file: ".enact/env/go/enve.cue"
			watch_paths: [
				"pkg/services/featuremgmt/**",
				"packages/grafana-data/src/types/featureToggles.gen.ts",
				"packages/grafana-runtime/src/internal/openFeature/**",
				"docs/sources/setup-grafana/configure-grafana/feature-toggles/index.md",
			]
			// Compiles ./pkg/services/featuremgmt/ via symlinks to pkg/* and apps; order after
			// base:lint and backend:codegen so k8s-codegen / wire / update-workspace never race.
			depends_on: ["root", "go-root", "base", "backend"]
			workspace_scope: include: [
				"pkg", "apps", "go.mod", "go.sum", "go.work", "go.work.sum",
				"packages/grafana-data/src/types/featureToggles.gen.ts",
				"packages/grafana-runtime/src/internal/openFeature",
				"docs/sources/setup-grafana/configure-grafana/feature-toggles/index.md",
			]
			jobs: codegen: {
				direct: true, pr_pass_reuse: true, parallel_safe: true, resources: {cpus: 2, memory_mb: 2048}
				tasks: [{
					name:    "feature-toggles"
					command: "bash -c 'tmp=$(mktemp -d \"${RUNNER_TEMP:-/tmp}/enact-toggles.XXXXXX\"); trap \"rm -rf \\\"$tmp\\\"\" EXIT; mkdir -p \"$tmp/pkg/services\" \"$tmp/packages/grafana-data/src/types\" \"$tmp/packages/grafana-runtime/src/internal\" \"$tmp/docs/sources/setup-grafana/configure-grafana/feature-toggles\"; cp -a go.mod go.sum go.work go.work.sum \"$tmp/\"; ln -s \"$PWD/apps\" \"$tmp/apps\"; ln -s \"$PWD/pkg\" \"$tmp/.pkg_orig\"; mkdir -p \"$tmp/pkg/services\"; for d in pkg/*; do b=$(basename \"$d\"); [ \"$b\" = services ] || ln -s \"$PWD/$d\" \"$tmp/pkg/$b\"; done; for d in pkg/services/*; do b=$(basename \"$d\"); [ \"$b\" = featuremgmt ] || ln -s \"$PWD/$d\" \"$tmp/pkg/services/$b\"; done; cp -a pkg/services/featuremgmt \"$tmp/pkg/services/featuremgmt\"; cp -a packages/grafana-data/src/types/featureToggles.gen.ts \"$tmp/packages/grafana-data/src/types/\"; cp -a packages/grafana-runtime/src/internal/openFeature \"$tmp/packages/grafana-runtime/src/internal/\"; cp -a docs/sources/setup-grafana/configure-grafana/feature-toggles/index.md \"$tmp/docs/sources/setup-grafana/configure-grafana/feature-toggles/\"; cd \"$tmp\" && go test -v -run ^TestFeatureToggleFiles$ ./pkg/services/featuremgmt/'"
					filter:  {include: ["pkg/services/featuremgmt/**", "packages/grafana-data/src/types/featureToggles.gen.ts", "packages/grafana-runtime/src/internal/openFeature/**", "docs/sources/setup-grafana/configure-grafana/feature-toggles/index.md"], on_empty: "skip"}
					timeout: "5m"
				}]
			}
		}

		// Dedicated preflight codegen/packaging components (269-opus, 270-codex) so all package,
		// js-root, and frontend lint/typecheck jobs are 100% read-only (`parallel_safe: true`).
		"openapi-codegen": {
			title: "OpenAPI and API-clients codegen verification", technology: "typescript", root: "."
			environment_file: ".enact/env/js/enve.cue"
			watch_paths: [
				"public/openapi3.json",
				"packages/grafana-openapi/src/**",
				"packages/grafana-api-clients/src/scripts/**",
				"packages/grafana-api-clients/src/clients/rtkq/**",
			]
			depends_on: ["js-root", "@grafana/openapi", "@grafana/api-clients", "frontend"]
			jobs: codegen: {
				direct: true, pr_pass_reuse: true, writes_checkout: true, resources: {cpus: 2, memory_mb: 3072}
				tasks: [
					{name: "openapi", command: "pnpm -C packages/grafana-openapi run process-specs && git diff --exit-code -- packages/grafana-openapi/src/api packages/grafana-openapi/src/apis", filter: {include: ["public/openapi3.json", "packages/grafana-openapi/src/**"], exclude: ["**/*.{test,spec}.{ts,tsx}"], on_empty: "skip"}, lock: "grafana-js-checkout", timeout: "5m"},
					{name: "api-clients", command: "pnpm run generate-apis && git diff --exit-code -- packages/grafana-api-clients/src/clients/rtkq packages/grafana-openapi/src", filter: {include: ["public/openapi3.json", "packages/grafana-openapi/src/apis/**", "packages/grafana-api-clients/src/scripts/**", "packages/grafana-api-clients/src/clients/rtkq/**"], exclude: ["**/*.{test,spec}.{ts,tsx}"], on_empty: "skip"}, lock: "grafana-js-checkout", timeout: "5m"},
				]
			}
		}

		"themes-codegen": {
			title: "Themes generation verification", technology: "typescript", root: "."
			environment_file: ".enact/env/js/enve.cue"
			watch_paths: [
				"scripts/cli/generateSassVariableFiles.ts",
				"scripts/cli/themeTemplates/**",
				"packages/grafana-data/src/themes/**",
				"packages/grafana-data/scripts/generateSchema.ts",
				"public/sass/**",
			]
			depends_on: ["js-root", "@grafana/data", "frontend"]
			jobs: codegen: {
				direct: true, pr_pass_reuse: true, writes_checkout: true, resources: {cpus: 2, memory_mb: 2048}
				tasks: [
					(themesVerify & {_include: ["scripts/cli/generateSassVariableFiles.ts", "scripts/cli/themeTemplates/**", "packages/grafana-data/src/themes/**", "packages/grafana-data/scripts/generateSchema.ts", "public/sass/**"], _lock: "grafana-js-checkout"}).out,
				]
			}
		}

		"npm-packaging": {
			title: "Workspace NPM package build/pack/attw/publint verification", technology: "typescript", root: "."
			environment_file: ".enact/env/js/enve.cue"
			watch_paths: list.Concat([
				["packages/rolldown.config.parts.ts", "scripts/pnpm-pack-hooks.cjs", "scripts/pack-npm-packages.mjs", "scripts/validate-npm-packages.sh"],
				[for _, p in packages if p.packed {"packages/\(p.dir)/package.json"}],
				[for _, p in packages if p.packed {"packages/\(p.dir)/tsconfig*.json"}],
				[for _, p in packages if p.packed {"packages/\(p.dir)/rolldown.config.ts"}],
				[for _, p in packages if p.packed {"packages/\(p.dir)/src/index.ts"}],
			])
			depends_on: list.Concat([["js-root"], [for name, p in packages if p.packed {name}]])
			jobs: codegen: {
				direct: true, pr_pass_reuse: true, resources: {cpus: 4, memory_mb: 6144}
				tasks: list.Concat([
					[{
						name:    "packed-packages-root"
						command: "bash -c 'export GRAFANA_COMMIT=\"$(git rev-parse HEAD)\"; tmp=$(mktemp -d \"${RUNNER_TEMP:-/tmp}/enact-pack-root.XXXXXX\"); trap \"rm -rf \\\"$tmp\\\"\" EXIT; \(npmPackTar) | tar -xf - -C \"$tmp\"; cd \"$tmp\" && pnpm run packages:build && pnpm run packages:pack && for f in ./npm-artifacts/*.tgz; do NODE_OPTIONS=\"-C @grafana-app/source\" pnpm exec attw \"$f\" --ignore-rules \"false-cjs\" --profile \"node16\" && pnpm exec publint \"$f\" || exit 1; done'"
						filter:  {include: ["packages/rolldown.config.parts.ts", "scripts/pnpm-pack-hooks.cjs", "scripts/pack-npm-packages.mjs", "scripts/validate-npm-packages.sh"], on_empty: "skip"}
						lock:    "grafana-js-checkout"
						timeout: "15m"
					}],
					[for _, p in packages if p.packed {(packedPackageVerify & {_dir: p.dir, _lock: "grafana-js-checkout"}).out}],
				])
			}
		}

		repository: {
			title: "Docs, packaging, upstream CI and dev setups", root: "."
			environment_file: ".enact/env/go/enve.cue"
			watch_paths: [
				".enact/env/go/**",
				"*.md", "LICENSE", "docs/**", "contribute/**", ".changelog-archive/**",
				".github/**", ".claude/**", ".vscode/**", ".zed/**", ".vim/**",
				"local/**", "devenv/**", "packaging/**", "grafana-mixin/**",
				"scripts/*.sh", "scripts/*.py", "scripts/catalog-plugins-defaults",
				"scripts/build/**", "scripts/grafana-server/**", "scripts/helpers/**",
				"scripts/verify-repo-update/**", "scripts/ci/**",
				"Dockerfile", ".dockerignore", ".policy.yml", ".policy.yml.tmpl",
				".vale.ini", "crowdin.yml", "relyance.yaml", "latest.json",
				"lefthook.yml", "lefthook.rc", "mise.toml",
				".gitattributes", ".gitignore", ".ignore", ".editorconfig",
			]
			depends_on: ["root"]
			jobs: lint: {
				direct: true, pr_pass_reuse: true, parallel_safe: true, resources: {cpus: 1, memory_mb: 2048}
				tasks: [(shellcheckVerify).out]
			}
		}
	}
}
