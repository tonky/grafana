package schema

import "list"

// Lockfile-verifiable package/dependency cache (`trust: "verified"`).
// Streaming R2 directory pack populated by a trusted default-branch `seed` producer
// and restored keyless by consumers (`impl/cache-schema.md`).
#PackageCache: {
	kind:             #CacheKind.Package
	id:               string & =~"^[A-Za-z0-9][A-Za-z0-9._-]*$"
	ecosystem:        #PackageEcosystemMode
	trust:            #CacheTrust.Verified
	arch_independent: *false | bool
	version?:         string & =~"[^[:space:]]"
	lockfiles:        [...string] & [_, ...]
	path:             string & =~"[^[:space:]]"
	symlinks:         *#SymlinkPolicy.None | #SymlinkPolicyMode
	seed:             #CacheSeed
	// Optional disjoint role splits emitted by one producer (max 3).
	roles?: [...#CacheRoleMode] & list.MaxItems(3)
}

// Compiled intermediate build cache: streaming R2 directory pack or per-object remote CAS.
#BuildCache: #BuildCachePack | #BuildCacheCas

// Streaming R2 directory packfile build cache (e.g. ENGOPAK2, pre-built artifact packs).
#BuildCachePack: {
	kind:             #CacheKind.Build
	id:               string & =~"^[A-Za-z0-9][A-Za-z0-9._-]*$"
	driver:           #CacheDriver.Pack
	trust:            *#CacheTrust.Protected | #CacheTrust.PrIsolated
	arch_independent: *false | bool
	version?:         string & =~"[^[:space:]]"
	path:             string & =~"[^[:space:]]"
	key:              [...string] & [_, ...]
	symlinks:         *#SymlinkPolicy.None | #SymlinkPolicyMode
	seed:             #CacheSeed
	// Optional disjoint role splits emitted by one producer (max 3).
	roles?: [...#CacheRoleMode] & list.MaxItems(3)
	// Orthogonal incremental seed axis across commits.
	prior_pack: *false | bool
}

// Per-object remote CAS build cache (e.g. sccache, GOCACHEPROG, Turbo).
#BuildCacheCas: {
	kind:             #CacheKind.Build
	id:               string & =~"^[A-Za-z0-9][A-Za-z0-9._-]*$"
	driver:           #CacheDriver.Cas
	tool:             #CasToolMode
	trust:            *#CacheTrust.Protected | #CacheTrust.PrIsolated
	// Protected prefix: `<tool>/<namespace>/`; PR-isolated prefix: `<tool>/<namespace>/pr-<N>/`.
	namespace:        string & =~"^[A-Za-z0-9][A-Za-z0-9._/-]*$"
	environment_file: #EnvironmentFile
	seed?:            #CacheSeed
}

// Union of all typed cache primitives.
#CacheEntry: #PackageCache | #BuildCache

// Typed job-level cache reference. References an actual CUE cache value (`target`)
// so typos fail at CUE evaluation time.
#CacheRef: {
	target: #CacheEntry
	// Validated against `target.roles`; forbidden on `#BuildCacheCas`.
	roles?: [...#CacheRoleMode]
	mode: *"read" | "read_write"
}

// ── Thin CUE Language Presets ────────────────────────────────────────────────
// Presets lower directly to `#PackageCache` and `#BuildCache` with zero
// language-specific branching in the Rust engine.

// Rust caches: Cargo registry pack, auto-detected Cargo git pack (no manual
// `include_git` flag — `enact` auto-detects `source = "git+..."` entries in the
// declared `Cargo.lock` files), and sccache remote CAS (`trust: Protected` by default).
#RustCaches: {
	lockfiles:        *["Cargo.lock"] | ([...string] & [_, ...])
	environment_file: #EnvironmentFile
	namespace:        *"rust" | (string & =~"^[A-Za-z0-9][A-Za-z0-9._/-]*$")
	registry_id:      *"rust-cargo-registry" | (string & =~"^[A-Za-z0-9][A-Za-z0-9._-]*$")
	git_id:           *"rust-cargo-git" | (string & =~"^[A-Za-z0-9][A-Za-z0-9._-]*$")
	cas_id:           *"sccache" | (string & =~"^[A-Za-z0-9][A-Za-z0-9._-]*$")
	trust:            *#CacheTrust.Protected | #CacheTrust.PrIsolated
	registry_seed:    #CacheSeed

	let _lockfiles = lockfiles
	let _trust = trust
	let _namespace = namespace
	let _env_file = environment_file

	registry: #PackageCache & {
		kind:             #CacheKind.Package
		id:               registry_id
		ecosystem:        #PackageEcosystem.CargoRegistry
		trust:            #CacheTrust.Verified
		arch_independent: true
		lockfiles:        _lockfiles
		path:             "~/.cargo/registry"
		symlinks:         #SymlinkPolicy.None
		seed:             registry_seed
	}

	git: #PackageCache & {
		kind:             #CacheKind.Package
		id:               git_id
		ecosystem:        #PackageEcosystem.CargoGit
		trust:            #CacheTrust.Verified
		arch_independent: true
		lockfiles:        _lockfiles
		path:             "~/.cargo/git"
		symlinks:         #SymlinkPolicy.None
		seed:             registry_seed
	}

	cas: #BuildCacheCas & {
		kind:             #CacheKind.Build
		id:               cas_id
		driver:           #CacheDriver.Cas
		tool:             #CasTool.Sccache
		trust:            _trust
		namespace:        _namespace
		environment_file: _env_file
	}
}

// Go caches: module pack (`GOMODCACHE`), streaming build pack, and GOCACHEPROG CAS.
#GoCaches: {
	lockfiles:        *["go.sum", "go.mod"] | ([...string] & [_, ...])
	environment_file: #EnvironmentFile
	namespace:        *"go" | (string & =~"^[A-Za-z0-9][A-Za-z0-9._/-]*$")
	mod_id:           *"go-mod" | (string & =~"^[A-Za-z0-9][A-Za-z0-9._-]*$")
	build_id:         *"go-build" | (string & =~"^[A-Za-z0-9][A-Za-z0-9._-]*$")
	cas_id:           *"go-cacheprog" | (string & =~"^[A-Za-z0-9][A-Za-z0-9._-]*$")
	trust:            *#CacheTrust.Protected | #CacheTrust.PrIsolated
	mod_seed:         #CacheSeed

	let _lockfiles = lockfiles
	let _trust = trust
	let _namespace = namespace
	let _env_file = environment_file

	mod: #PackageCache & {
		kind:             #CacheKind.Package
		id:               mod_id
		ecosystem:        #PackageEcosystem.GoMod
		trust:            #CacheTrust.Verified
		arch_independent: true
		lockfiles:        _lockfiles
		path:             "~/go/pkg/mod"
		symlinks:         #SymlinkPolicy.None
		seed:             mod_seed
	}

	build: #BuildCachePack & {
		kind:             #CacheKind.Build
		id:               build_id
		driver:           #CacheDriver.Pack
		trust:            _trust
		arch_independent: false
		path:             "~/.cache/go-build"
		key:              _lockfiles
		symlinks:         #SymlinkPolicy.None
		prior_pack:       true
	}

	cas: #BuildCacheCas & {
		kind:             #CacheKind.Build
		id:               cas_id
		driver:           #CacheDriver.Cas
		tool:             #CasTool.GoCacheProg
		trust:            _trust
		namespace:        _namespace
		environment_file: _env_file
	}
}

// Node caches: pnpm content-addressable store pack + optional Turborepo remote CAS.
#NodeCaches: {
	lockfiles:        *["pnpm-lock.yaml"] | ([...string] & [_, ...])
	environment_file: *"enve.cue" | #EnvironmentFile
	namespace:        *"node" | (string & =~"^[A-Za-z0-9][A-Za-z0-9._/-]*$")
	store_id:         *"node-cache" | (string & =~"^[A-Za-z0-9][A-Za-z0-9._-]*$")
	turbo_id:         *"turbo-cas" | (string & =~"^[A-Za-z0-9][A-Za-z0-9._-]*$")
	trust:            *#CacheTrust.Protected | #CacheTrust.PrIsolated
	store_path:       *"~/.local/share/pnpm/store" | (string & =~"[^[:space:]]")
	store_seed:       #CacheSeed

	let _lockfiles = lockfiles
	let _trust = trust
	let _namespace = namespace
	let _env_file = environment_file

	store: #PackageCache & {
		kind:             #CacheKind.Package
		id:               store_id
		ecosystem:        #PackageEcosystem.Pnpm
		trust:            #CacheTrust.Verified
		arch_independent: false
		lockfiles:        _lockfiles
		path:             store_path
		symlinks:         #SymlinkPolicy.RelativeWithinRoot
		seed:             store_seed
	}

	turbo: #BuildCacheCas & {
		kind:             #CacheKind.Build
		id:               turbo_id
		driver:           #CacheDriver.Cas
		tool:             #CasTool.Turbo
		trust:            _trust
		namespace:        _namespace
		environment_file: _env_file
	}
}

// Python caches: uv virtualenv/wheel pack (`symlinks: RelativeWithinRoot`).
#PythonCaches: {
	lockfiles: *["uv.lock", "pyproject.toml"] | ([...string] & [_, ...])
	venv_id:   *"python-venv-seed" | (string & =~"^[A-Za-z0-9][A-Za-z0-9._-]*$")
	venv_path: *".venv" | (string & =~"[^[:space:]]")
	venv_seed: #CacheSeed

	let _lockfiles = lockfiles

	venv: #PackageCache & {
		kind:             #CacheKind.Package
		id:               venv_id
		ecosystem:        #PackageEcosystem.Uv
		trust:            #CacheTrust.Verified
		arch_independent: false
		lockfiles:        _lockfiles
		path:             venv_path
		symlinks:         #SymlinkPolicy.RelativeWithinRoot
		seed:             venv_seed
	}
}
