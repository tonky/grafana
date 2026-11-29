package enve

import (
	"github.com/tonky/enve/schema/v1:schema"
	"github.com/tonky/enve/pkgs:pkgs"
)

profiles: dev: schema.#Profile & {
	name: "grafana-go"
	tools: [
		pkgs.go & {version: "1.27.3"},
		pkgs.git, "gnumake", "bash", "coreutils", "findutils", "gnugrep", "gnused", "gawk", "diffutils",
		"flock", "curl", "jq", "python3", "shellcheck", "unzip",
	]
	environment: {
		GOTOOLCHAIN: "local"
		CGO_ENABLED: "0"
		TZ:          "UTC"
	}
}
