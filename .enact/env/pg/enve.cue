package enve

import (
	"github.com/tonky/enve/schema/v1:schema"
	"github.com/tonky/enve/pkgs:pkgs"
)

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

profiles: dev: schema.#Profile & {
	name: "grafana-pg"
	tools: [
		go,
		pkgs.git, "gnumake", "bash", "coreutils", "findutils", "gnugrep", "gnused", "gawk", "diffutils",
		"flock", "curl", "jq", "python3", "unzip",
		pkgs.postgresql_17,
	]
	services: {
		postgres: {
			package:    pkgs.postgresql_17
			extensions: [{pname: "pgvector", attr: "postgresql17Packages.pgvector"}]
			port:       5442
			command:    "postgres -D \"$DATA_DIR\" -k \"$SOCKET_DIR\" -p $PORT -c max_connections=500 -c fsync=off -c full_page_writes=off -c synchronous_commit=off -c autovacuum=off -c shared_buffers=256MB -c wal_level=minimal -c max_wal_senders=0"
			lifecycle: postStart: "../../../helpers/postgres-setup.sh $PORT"
		}
	}
	environment: {
		GOTOOLCHAIN:      "local"
		CGO_ENABLED:      "0"
		TZ:               "UTC"
		POSTGRES_HOST:    "127.0.0.1"
		POSTGRES_PORT:    "${ENVE_SERVICE_POSTGRES_PORT}"
		PGVECTOR_TEST_DB: "host=127.0.0.1 port=${ENVE_SERVICE_POSTGRES_PORT} dbname=grafana_vectors user=grafanatest password=grafanatest sslmode=disable"
	}
}
