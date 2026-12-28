package enve

import (
	"github.com/tonky/enve/schema/v1:schema"
	"github.com/tonky/enve/pkgs:pkgs"
)

// package.json's `packageManager` pnpm, exactly (corepack never runs; checked by
// tests/conformance/env_conformance.rs).
let pnpm = schema.#ArchiveBuildSpec & {
	pname:   "pnpm"
	version: "12.29.0"
	src: {
		"x86_64-linux":   "https://registry.npmjs.org/@pnpm/exe.linux-x64/-/exe.linux-x64-12.29.0.tgz"
		"aarch64-linux":  "https://registry.npmjs.org/@pnpm/exe.linux-arm64/-/exe.linux-arm64-12.29.0.tgz"
		"x86_64-darwin":  "https://registry.npmjs.org/@pnpm/exe.darwin-x64/-/exe.darwin-x64-12.29.0.tgz"
		"aarch64-darwin": "https://registry.npmjs.org/@pnpm/exe.darwin-arm64/-/exe.darwin-arm64-12.29.0.tgz"
	}
	sha256: {
		"x86_64-linux":   "55813b04f78ed8baf7ab572cf998ab7707399a1a64cf53accb231455108d05e9"
		"aarch64-linux":  "a392d3421b185f5c4eb08b19a6e80db6be94152da546136fa90581878efb6943"
		"x86_64-darwin":  "6d546e6621e24000ba1b28f7fd1b994f09db2516a8bf5415364ae25cfc85fcdd"
		"aarch64-darwin": "c58d50178a9a784386902d19a0ce879281f332bdd0771f2d7bd6042d13f52bd9"
	}
	installPhase: "mkdir -p \"$out/bin\" && cp pnpm \"$out/bin/\" && chmod +x \"$out/bin/pnpm\""
}

// Go 1.27.5 (go.mod) as the official archive: the nixpkgs snapshot has 1.27.3. sha256 from
// go.dev/dl/?mode=json. Drop for `pkgs.go` once a snapshot carries it.
let go = schema.#ArchiveBuildSpec & {
	pname:   "go"
	version: "1.27.5"
	src: {
		"x86_64-linux":   "https://dl.google.com/go/go1.27.5.linux-amd64.tar.gz"
		"aarch64-linux":  "https://dl.google.com/go/go1.27.5.linux-arm64.tar.gz"
		"x86_64-darwin":  "https://dl.google.com/go/go1.27.5.darwin-amd64.tar.gz"
		"aarch64-darwin": "https://dl.google.com/go/go1.27.5.darwin-arm64.tar.gz"
	}
	sha256: {
		"x86_64-linux":   "174b28eaedab04ef98bf14ee72d24122d14f66fcde618c76028b61d9f88fff91"
		"aarch64-linux":  "6646f0fca41f88090aef3ebbfc2b93a80b33c329f16f8a140302809eea0ebbdb"
		"x86_64-darwin":  "830cfc7aa9cac957f03908131bee2a0e0e5d5b22f1596e2b5dcdd8740e1ee597"
		"aarch64-darwin": "fc3e42ad253316ca380b8c79650e5949a2070035240bcba14020400eef19d2b0"
	}
	installPhase: "mkdir -p \"$out\" && cp -R ./. \"$out/\" && \"$out/bin/go\" version"
}

// Toolchain from Makefile and GitHub Actions: Go from go.mod (CGO off), Node from .nvmrc
// (major 26), pnpm above, PostgreSQL 17 + pgvector, MySQL 8.4 LTS (nixpkgs dropped mysql80
// before go 1.27), and Playwright's headless shell from the store. Checked by
// tests/conformance/env_conformance.rs.
profiles: dev: schema.#Profile & {
	name: "grafana-dev"
	tools: [
		go,
		pkgs.nodejs & {version: "26"},
		pnpm,
		pkgs.git, "gnumake", "bash", "coreutils", "findutils", "gnugrep", "gnused", "gawk", "diffutils",
		"flock", "curl", "jq", "python3", "shellcheck", "unzip",
		pkgs.postgresql_17,
		pkgs.mysql & {version: "8.4"},
		pkgs.#PlaywrightBrowsers & {version: "1.65.2", features: ["chromium-headless-shell"]},
	]
	services: {
		// devenv/docker/blocks/postgres_tests + pgvector; port 5442 default, per-run $PORT in enact.
		postgres: {
			package: pkgs.postgresql_17
			extensions: [{pname: "pgvector", attr: "postgresql17Packages.pgvector"}]
			port:    5442
			command: "postgres -D \"$DATA_DIR\" -k \"$SOCKET_DIR\" -p $PORT -c max_connections=500 -c fsync=off -c full_page_writes=off -c synchronous_commit=off -c autovacuum=off -c shared_buffers=256MB -c wal_level=minimal -c max_wal_senders=0"
			lifecycle: postStart: "helpers/postgres-setup.sh $PORT"
		}
		// devenv/docker/blocks/mysql_tests; shared tablespace + nosync avoids per-table DDL fsyncs.
		// --max-connections=500 absorbs transient close+redial spikes in unified/testing benchmarks
		// (SetMaxOpenConns(50) with default MaxIdleConn=2 spikes Threads_connected past 151 on 2c).
		// --performance-schema=OFF + --table-open-cache=256 cuts mysqld RSS by ~50% (475->232 MB idle, 725->365 MB active).
		// --innodb-redo-log-capacity=256M eliminates MY-014084/MY-014089 log_checkpointer stalls (2-4x faster integration packages).
		mysql: {
			port:    3316
			command: "mysqld --no-defaults --datadir=\"$DATA_DIR\" --port=$PORT --socket=\"$SOCKET_DIR/mysql.sock\" --pid-file=\"$DATA_DIR/mysqld.pid\" --mysqlx=OFF --bind-address=127.0.0.1 --max-connections=500 --performance-schema=OFF --table-open-cache=256 --innodb-buffer-pool-size=512M --innodb-redo-log-capacity=256M --innodb-flush-log-at-trx-commit=0 --innodb-doublewrite=0 --innodb-flush-method=nosync --innodb-file-per-table=0 --skip-log-bin"
			lifecycle: postStart: "helpers/mysql-setup.sh $PORT"
		}
	}
	environment: {
		GOTOOLCHAIN:                          "local"
		CGO_ENABLED:                          "0"
		TZ:                                   "UTC"
		POSTGRES_HOST:                        "127.0.0.1"
		POSTGRES_PORT:                        "${ENVE_SERVICE_POSTGRES_PORT}"
		PGVECTOR_TEST_DB:                     "host=127.0.0.1 port=${ENVE_SERVICE_POSTGRES_PORT} dbname=grafana_vectors user=grafanatest password=grafanatest sslmode=disable"
		MYSQL_HOST:                           "127.0.0.1"
		MYSQL_PORT:                           "${ENVE_SERVICE_MYSQL_PORT}"
		COREPACK_ENABLE_DOWNLOAD_PROMPT:      "0"
		PNPM_MANAGE_PACKAGE_MANAGER_VERSIONS: "false"
	}
}
