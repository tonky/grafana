package schema

import "time"

// Accepts standard human-readable duration strings with explicit units (e.g. "5s", "500ms", "1m")
#Duration: time.Duration & !~"^-"

// Hardware resource requirements
#ResourceSpec: {
	// e.g. 2, 4, 8 cores
	cpus?: number
	// e.g. 4096 (4GB), 16384 (16GB)
	memory_mb?: int
	// shared memory tmpfs size in MB
	shm_mb?: int
	gpu?:    #GpuTierMode | *#GpuTier.None
}

// Runner specification: the platform and toolchain a component runs on, and the compute
// and CI labels it needs.
#RunnerSpec: {
	platform: #PlatformMode | *#Platform.LinuxAmd64
	// e.g. "go:1.22", "rust:1.85"
	toolchain?: string
	resources?: #ResourceSpec
	// CI runner labels; without them CI picks a `ci.workers` entry that fits `resources`.
	external?: labels?: [...string]
}

// enact's part of a service: how CI and the runner use it. enve's `#Service` is open to
// preset keys, so enact's own keys live in this one closed block.
#EnactService: close({
	// What the service is. Connection variables and database forking depend on it;
	// enact never infers it from a name, package or port. Readiness is enve's: its
	// supervisor runs the declared probes, in the service's own environment.
	kind?:      #ServiceKindMode
	// Optional explicit steady-state memory reservation (MB), overriding the
	// kind/name-based default table for multi-service runner sizing.
	memory_mb?: int & >=0
	// Optional explicit steady-state CPU reservation (cores) reserved once per container for
	// this service. Omitted, no additive CPU reserve is added (0.0). When declared on one or
	// more of a job's services, `resources.cpus` is the test-process budget and the container
	// reserves `resources.cpus + sum(declared service cpus)` (used for container quantization
	// and hosted `<= 4c` eligibility).
	cpus?: number & >=0
	mode?:      #ServiceTransportMode
	placement?: #ServicePlacementMode
	// The Redis service owning the unprefixed REDIS_* variables when a component uses several.
	primary?: bool
	// Postgres: the template database each shard forks from, and the command that builds it.
	template?:      string
	template_init?: string
	// Postgres: what template_init builds the template from besides the files its command
	// names (path patterns, see #WorkspaceScope): their content keys the template and its
	// dump, so a change to one rebuilds it, and only it.
	template_inputs?: close({
		include: [...string]
		exclude?: [...string]
	})
	// Postgres: pre-built dump CI downloads from the remote cache bucket
	// (`snapshots/<name>`) into `~/.cache/enact/snapshots/` before the tasks run.
	snapshot?: close({name: string})
	// Postgres: extra databases created next to `database`.
	databases?: [...string]
	// Object storage: buckets created before the tasks run.
	buckets?: [...string]
	// Environment variable templates evaluated and exported when the service is active
	// (`{port}`, `{host}`, and `{url}` expand to the running service's endpoint).
	export_env?: [string]: string
	// A Node service: a recording run starts its Node processes under enact's Node
	// recorder, so each test traced against it is credited the functions they ran while
	// it ran (its coverage window), not the whole service.
	node_functions?: bool
})

// A service a component needs: enve's service keys (what runs), plus the `enact` block.
//
// Deliberately not `enveschema.#Service & {...}`: enve validates the declarations it
// runs, enact's loader types every key it reads, and unifying enve's recursive,
// disjunction-heavy `#Service` again at each use made evaluation grow exponentially.
#ServiceSpec: {
	enact?: #EnactService
	...
}

// Presets: a kind with its well-known port and transport.
#PostgresService: #ServiceSpec & {
	port: *5432 | int
	enact: kind: #ServiceKind.Postgres
}

#RedisService: #ServiceSpec & {
	port: *6379 | int
	enact: kind: #ServiceKind.Redis
}

#ClickHouseService: #ServiceSpec & {
	port: *8123 | int
	enact: {kind: #ServiceKind.ClickHouse, mode: #ServiceTransport.Loopback}
}

#KafkaService: #ServiceSpec & {
	port: *9092 | int
	enact: {kind: #ServiceKind.Kafka, mode: #ServiceTransport.Loopback}
}

#TemporalService: #ServiceSpec & {
	port: *7233 | int
	enact: {kind: #ServiceKind.Temporal, mode: #ServiceTransport.Loopback}
}

#ObjectStorageService: #ServiceSpec & {
	port: *19000 | int
	enact: {kind: #ServiceKind.ObjectStorage, mode: #ServiceTransport.Loopback}
}

#HttpService: #ServiceSpec & {
	enact: {kind: #ServiceKind.Http, mode: #ServiceTransport.Loopback}
}

// Declarative cache: what to keep between runs, what invalidates it and who uses it.
// CI derives the key `<id>[-<version>]-<os>[-<task>]-<hash of key files>` and restores the
// newest entry with the same prefix on a miss; a rolling cache adds `-<commit>`.
#Cache: {
	host:              *false | bool
	optional:          *false | bool
	arch_independent?: bool | *false
	// Opt-in streaming R2 directory packfile cache (`enact ci cache-pack`).
	cache_pack?:          bool | *false
	cache_pack_symlinks?: "none" | "relative-within-root"
	name?:                string
	// Failure retention is opt-in and requires a complete-publication verifier.
	save: *{when: "success"} | {
		when: "validated_failure"
		command: string & =~"[^[:space:]]"
	}
	paths: [...string]
	// globs whose content hash invalidates the cache
	key?: [...string]
	// Explicit compatible history prefixes; no broader generated fallback is added.
	restore_keys?: [...string]
	// bump to drop every existing entry
	version?: string
	// Optional expected lowercase hex SHA-256 digests keyed by relative file path.
	// Pinned caches include the pin digest in the key, use exact-key-only restore,
	// verify digests before accepting restored/host copies, and restore in Detect.
	pin_sha256?: [string]: string
	// `task`: each CI task (matrix entry or stage) keeps its own entry.
	scope:     *"shared" | "task"
	tier:      *#CacheTier.Tiered | #CacheStorageTierMode
	mode:      *#CacheMode.ReadWrite | #CacheModeValue
	// Tasks that read or write the cache; absent means every task. Both lists narrow the match.
	used_by?: {
		components?: [...string]
		// job names, e.g. [pipeline.#jobs.typecheck]
		jobs?: [...string]
	}
	// How the entry follows the code. "on_miss" (the default with `key` files): written once
	// per hash of the key files, by the first run missing it; for content the key files
	// decide (a package store). "rolling" (the default without): an incremental tool's state
	// (mypy's cache, tsc buildinfo, a build cache) that every run moves forward: one entry per
	// commit, restored from the newest of the same key files, else the newest at all;
	// default-branch runs save after each pass, other runs only when no entry of their key
	// files existed, so pull requests don't evict the default branch's entries.
	refresh?: "on_miss" | "rolling"
	// Its users (`used_by.jobs`) never start cold, e.g. a whole-program check: a run that
	// restores no entry fails, saying a seed is needed. A seed job per user, run only by a
	// `workflow_dispatch` with `seed_caches` (on the default branch) or by `schedule`, runs
	// it cold and saves the cache.
	seed?: #CacheSeed
}

// Trusted default-branch cache seeding configuration shared by `#Cache`, `#PackageCache`,
// `#BuildCachePack`, and `#BuildCacheCas`.
#CacheSeed: {
	// cron
	schedule?: string
	// Trusted default-branch producer command run in `enact-warm.yml` on push/schedule/dispatch
	command?: string & =~"[^[:space:]]"
	// Optional worker name for the `warm-cache-<id>` producer job
	worker?: string & =~"[^[:space:]]"
	// Fail users closed on a cache miss outside a seed run (default: true without command, false with command)
	required?: bool
	// Ecosystem toolchains to restore & install before running `seed.command`
	install?: [...("python" | "node" | "go")]
	// Declared service names to boot via `enve run --locked --wait=10m --no-deps --with-services=<csv>`
	services?: [...string & =~"^[A-Za-z0-9][A-Za-z0-9._-]*$"]
	// Declared cache IDs to restore read-only before running `seed.command`
	restore_caches?: [...string & =~"[^[:space:]]"]
	// Published `#Job.outputs` (`component:job`) to restore before running `seed.command`; a
	// missing or invalid one leaves the command to start without it
	needs_outputs?: [...string & =~"^[^[:space:]:]+:[^[:space:]:]+$"]
	// Optional enve.cue path for component-scoped dependency pull and seed execution
	environment_file?: string & =~"[^[:space:]]"
}

// A component inside a larger Cargo workspace, or building elsewhere (repository-relative,
// absolute or `~/` paths). `enact check` checks them against the checkout's manifests.
#Cargo: {
	// The directory of the `[workspace]` Cargo.toml (or standalone package) it builds in.
	workspace?: string
	// CARGO_TARGET_DIR or `.cargo/config.toml`'s `build.target-dir`; default `<workspace>/target`.
	target_dir?: string
	// Optional declarative warm build command for `warm-indexed-rust` in this workspace.
	warm_command?: string
}

// Browsers a component's tests drive. CI restores `path` from a cache keyed on
// engine, version and `key` files, optionally hydrating a miss from `artifact`
// (a `.tar.zst` of `path` in the remote cache bucket), and exports `path` as `env`.
#Browsers: {
	engine:   "chromium" | "firefox" | "webkit" | string
	path:     string
	env?:     string
	version?: string
	key?: [...string]
	artifact?: string
}
