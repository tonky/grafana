package enve

import (
	"github.com/tonky/enve/schema/v1:schema"
	"github.com/tonky/enve/pkgs:pkgs"
)

let pnpm = schema.#ArchiveBuildSpec & {
	pname:   "pnpm"
	version: "12.15.0"
	src: {
		"x86_64-linux":   "https://registry.npmjs.org/@pnpm/exe.linux-x64/-/exe.linux-x64-12.15.0.tgz"
		"aarch64-linux":  "https://registry.npmjs.org/@pnpm/exe.linux-arm64/-/exe.linux-arm64-12.15.0.tgz"
		"x86_64-darwin":  "https://registry.npmjs.org/@pnpm/exe.darwin-x64/-/exe.darwin-x64-12.15.0.tgz"
		"aarch64-darwin": "https://registry.npmjs.org/@pnpm/exe.darwin-arm64/-/exe.darwin-arm64-12.15.0.tgz"
	}
	sha256: {
		"x86_64-linux":   "402f7045b1e0587acb1542f18d38afbccb6babf3c7451394e6fb3d9f0160c6ca"
		"aarch64-linux":  "8117d65f28e627e949d5fc65d63342266326826a56fa374317bf13fe1166a50e"
		"x86_64-darwin":  "22ed4197d26923300ccda62b12a3d4b27ed00cd7996cde416883c6b81359eda6"
		"aarch64-darwin": "fab38e479012776fa3810313bd8c7e1fd39f883f915c111ca980112f0695515e"
	}
	installPhase: "mkdir -p \"$out/bin\" && cp pnpm \"$out/bin/\" && chmod +x \"$out/bin/pnpm\""
}

profiles: dev: schema.#Profile & {
	name: "grafana-e2e"
	tools: [
		pkgs.go & {version: "1.27.3"},
		pkgs.nodejs & {version: "26"},
		pnpm,
		pkgs.git, "gnumake", "bash", "coreutils", "findutils", "gnugrep", "gnused", "gawk", "diffutils",
		"flock", "curl", "jq", "python3", "unzip",
		pkgs.#PlaywrightBrowsers & {version: "1.64.1", features: ["chromium-headless-shell"]},
	]
	environment: {
		GOTOOLCHAIN:                          "local"
		CGO_ENABLED:                          "0"
		TZ:                                   "UTC"
		COREPACK_ENABLE_DOWNLOAD_PROMPT:      "0"
		PNPM_MANAGE_PACKAGE_MANAGER_VERSIONS: "false"
	}
}
