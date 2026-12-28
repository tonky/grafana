package enve

import (
	"github.com/tonky/enve/schema/v1:schema"
	"github.com/tonky/enve/pkgs:pkgs"
)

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

profiles: dev: schema.#Profile & {
	name: "grafana-e2e"
	tools: [
		go,
		pkgs.nodejs & {version: "26"},
		pnpm,
		"gnumake", "bash", "coreutils", "findutils", "gnugrep", "gnused", "gawk", "diffutils",
		"flock", "curl", "jq", "unzip",
		pkgs.#PlaywrightBrowsers & {version: "1.65.2", features: ["chromium-headless-shell"]},
	]
	environment: {
		GOTOOLCHAIN:                          "local"
		CGO_ENABLED:                          "0"
		TZ:                                   "UTC"
		COREPACK_ENABLE_DOWNLOAD_PROMPT:      "0"
		PNPM_MANAGE_PACKAGE_MANAGER_VERSIONS: "false"
	}
}
