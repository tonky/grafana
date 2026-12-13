package enve

import (
	"github.com/tonky/enve/schema/v1:schema"
	"github.com/tonky/enve/pkgs:pkgs"
)

profiles: dev: schema.#Profile & {
	name: "grafana-mysql"
	tools: [
		pkgs.go & {version: "1.27.3"},
		pkgs.git, "gnumake", "bash", "coreutils", "findutils", "gnugrep", "gnused", "gawk", "diffutils",
		"flock", "curl", "jq", "python3", "unzip",
		pkgs.mysql & {version: "8.4"},
	]
	services: {
		mysql: {
			port:      3316
			// --performance-schema=OFF + --table-open-cache=256 cuts mysqld RSS by ~50% (475->232 MB idle, 725->365 MB active).
			// --innodb-redo-log-capacity=256M eliminates MY-014084/MY-014089 log_checkpointer stalls (2-4x faster integration packages).
			command:   "mysqld --no-defaults --datadir=\"$DATA_DIR\" --port=$PORT --socket=\"$SOCKET_DIR/mysql.sock\" --pid-file=\"$DATA_DIR/mysqld.pid\" --mysqlx=OFF --bind-address=127.0.0.1 --skip-name-resolve --max-connections=500 --performance-schema=OFF --table-open-cache=256 --innodb-buffer-pool-size=512M --innodb-redo-log-capacity=256M --innodb-flush-log-at-trx-commit=0 --innodb-doublewrite=0 --innodb-flush-method=nosync --innodb-file-per-table=0 --skip-log-bin"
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
