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
			command:   "mysqld --no-defaults --datadir=\"$DATA_DIR\" --port=$PORT --socket=\"$SOCKET_DIR/mysql.sock\" --pid-file=\"$DATA_DIR/mysqld.pid\" --mysqlx=OFF --bind-address=127.0.0.1 --max-connections=500 --innodb-flush-log-at-trx-commit=0 --innodb-doublewrite=0 --innodb-flush-method=nosync --innodb-file-per-table=0 --skip-log-bin"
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
