package enve

import (
	"github.com/tonky/enve/schema/v1:schema"
	"github.com/tonky/enve/pkgs:pkgs"
)

profiles: dev: schema.#Profile & {
	name: "grafana-pg"
	tools: [
		pkgs.go & {version: "1.27.3"},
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
