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
	name: "grafana-mysql"
	tools: [
		go,
		pkgs.git, "gnumake", "bash", "coreutils", "findutils", "gnugrep", "gnused", "gawk", "diffutils",
		"flock", "curl", "jq", "python3", "unzip",
		pkgs.mysql & {version: "8.4"},
	]
	services: {
		mysql: {
			port:      3316
			// --performance-schema=OFF + --table-open-cache=256 cuts mysqld RSS by ~50% (475->232 MB idle, 725->365 MB active).
			// --innodb-redo-log-capacity=256M eliminates MY-014084/MY-014089 log_checkpointer stalls (2-4x faster integration packages).
			command:   "mysqld --no-defaults --datadir=\"$DATA_DIR\" --port=$PORT --socket=\"$SOCKET_DIR/mysql.sock\" --pid-file=\"$DATA_DIR/mysqld.pid\" --mysqlx=OFF --bind-address=127.0.0.1 --max-connections=500 --performance-schema=OFF --table-open-cache=256 --innodb-buffer-pool-size=512M --innodb-redo-log-capacity=256M --innodb-flush-log-at-trx-commit=0 --innodb-doublewrite=0 --innodb-flush-method=nosync --innodb-file-per-table=0 --skip-log-bin"
			lifecycle: postStart: "../../../helpers/mysql-setup.sh $PORT"
		}
	}
	environment: {
		GOTOOLCHAIN: "local"
		CGO_ENABLED: "0"
		TZ:          "UTC"
		MYSQL_HOST:  "127.0.0.1"
		MYSQL_PORT:  "${ENVE_SERVICE_MYSQL_PORT}"
	}
}
