# Sourced by the job helpers. enact runs a job from its component's directory and may
# rewrite a repository path in the command to reach it from there (`packages/x` becomes
# `../../packages/x`); the helpers take paths either way and work from the repository root.
#
#   source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"   # sets GRAFANA_ROOT, cds there
#   repo_paths <path>...                              # one repository-relative path per line
#   go_workspace_modules                              # go.work's `use` directories, space-separated
#   go_foreign_modules                                # directories of the go.mod files go.work leaves out
#   tree_find <find expression>                       # find . <expression>, files vanishing mid-walk tolerated

caller_dir="${PWD}"
GRAFANA_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "${GRAFANA_ROOT}"

# Pure string normalisation: a changed file may no longer exist, and macOS has no
# `realpath -m`.
repo_paths() {
    [[ $# -gt 0 ]] || return 0
    printf '%s\n' "$@" | awk -v here="${caller_dir}" -v root="${GRAFANA_ROOT}" '
        {
            p = ($0 ~ /^\//) ? $0 : here "/" $0
            n = split(p, part, "/"); k = 0
            for (i = 1; i <= n; i++) {
                if (part[i] == "" || part[i] == ".") continue
                if (part[i] == "..") { if (k > 0) k--; continue }
                seg[++k] = part[i]
            }
            out = ""
            for (i = 1; i <= k; i++) out = out "/" seg[i]
            if (out == root) print "."
            else if (index(out, root "/") == 1) print substr(out, length(root) + 2)
            else print out
        }'
}

go_workspace_modules() {
    awk '
        /^use[ \t]*\(/ {block = 1; next}
        block && /^\)/ {block = 0}
        block || /^use[ \t]/ {
            sub(/\/\/.*/, ""); sub(/^use[ \t]*/, "")
            gsub(/[ \t]/, ""); sub(/^\.\//, "")
            if ($0 != "") printf "%s ", $0
        }' go.work
}

# `find . <expression>`. A file can vanish while find walks the tree (another process's
# scratch directory, a test's tempdir): only that error passes, any other fails it.
tree_find() {
    local errors status=0
    errors="$(mktemp)"
    find . "$@" 2>"${errors}" || status=$?
    if [[ ${status} -ne 0 ]] && grep -qv 'No such file or directory' "${errors}"; then
        cat "${errors}" >&2
        rm -f "${errors}"
        return "${status}"
    fi
    rm -f "${errors}"
}

# Candidate non-Go frontend, docs, and E2E roots for `find .` discovery pruning.
# Each candidate is ONLY pruned when `git ls-files` (which reads `.git/index` without
# walking directory trees) and `go.work` confirm zero eligible `*.go` or `go.mod` files
# under it (explicitly allowing only the known `//go:build ignore` generator
# `public/app/plugins/gen.go`). Outside a git worktree, nothing is pruned (fail-open).
GO_DISCOVERY_PRUNE_CANDIDATES=(
    public
    packages
    docs
    e2e-playwright
    conf
    contribute
    emails
    grafana-mixin
    packaging
    patches
)

# Populates `GO_DISCOVERY_PRUNE_ARGS` with `-path ./<dir> -o ...` for safe roots only.
# Fast path runs only in tracked CI checkouts (`CI=true`, `GITHUB_ACTIONS=true`, or
# `ENACT_GO_DISCOVERY_FAST=1`); local working trees keep full unpruned discovery so
# untracked/generated Go files are always found.
go_discovery_prune_args() {
    GO_DISCOVERY_PRUNE_ARGS=()
    case "${CI:-}:${GITHUB_ACTIONS:-}:${ENACT_GO_DISCOVERY_FAST:-}" in
        true:* | *:true:* | *:*:1) ;;
        *) return 0 ;;
    esac
    git rev-parse --is-inside-work-tree >/dev/null 2>&1 || return 0
    local workspace allow_public_gen=0 safe_roots root
    workspace="$(go_workspace_modules)"
    # Allow skipping `public/app/plugins/gen.go` ONLY when the file itself still carries
    # `//go:build ignore` (verified via git index + clean working-tree check, zero dir walk).
    if git diff --quiet -- public/app/plugins/gen.go 2>/dev/null \
        && git show :public/app/plugins/gen.go 2>/dev/null \
            | tr -d '\r' | grep -Fqx '//go:build ignore'; then
        allow_public_gen=1
    fi
    safe_roots="$(git ls-files -z -- '*.go' 'go.mod' '*/go.mod' 2>/dev/null \
        | tr '\0' '\n' \
        | awk -v ws="${workspace}" -v allow_gen="${allow_public_gen}" \
            -v cands="${GO_DISCOVERY_PRUNE_CANDIDATES[*]}" '
            BEGIN {
                n = split(cands, c, " ")
                for (i = 1; i <= n; i++) ok[c[i]] = 1
                m = split(ws, w, " ")
                for (i = 1; i <= m; i++) {
                    split(w[i], seg, "/")
                    if (seg[1] in ok) ok[seg[1]] = 0
                }
            }
            {
                if (allow_gen == 1 && $0 == "public/app/plugins/gen.go") next
                split($0, seg, "/")
                if (seg[1] in ok) ok[seg[1]] = 0
            }
            END {
                for (i = 1; i <= n; i++) if (ok[c[i]]) print c[i]
            }')"
    while IFS= read -r root; do
        [[ -n "${root}" ]] || continue
        [[ ${#GO_DISCOVERY_PRUNE_ARGS[@]} -gt 0 ]] && GO_DISCOVERY_PRUNE_ARGS+=(-o)
        GO_DISCOVERY_PRUNE_ARGS+=(-path "./${root}")
    done <<< "${safe_roots}"
}

# Tools pinned in their own modules (.citools/src/*), devenv's, hack, scripts/*, the wire
# fork: no suite's and no lint's (upstream's go-lint lints `go list -m`).
go_foreign_modules() {
    local workspace
    workspace="$(go_workspace_modules)"
    go_discovery_prune_args
    local prune=(-name node_modules -o -name testdata -o \( -name '.?*' -a ! -name .citools \))
    if [[ ${#GO_DISCOVERY_PRUNE_ARGS[@]} -gt 0 ]]; then
        prune+=(-o "${GO_DISCOVERY_PRUNE_ARGS[@]}")
    fi
    tree_find \( "${prune[@]}" \) -prune -o -name go.mod -print \
        | sed -e 's|^\./||' -e 's|/\{0,1\}go\.mod$||' \
        | awk -v ws="${workspace}" 'BEGIN {n = split(ws, w, " "); for (i = 1; i <= n; i++) in_ws[w[i]] = 1}
            $0 != "" && !($0 in in_ws)' | tr '\n' ' '
}

# Dynamic isolated DB worker count for Postgres/MySQL integration shards:
# - 1 vCPU: 1 worker
# Resolve effective container CPU budget (cgroup v2 cpu.max, ENACT_WORKER_CPUS, or nproc).
detect_effective_cpus() {
    local host_cpus cg_cpus quota period env_cpus
    host_cpus="$(nproc 2>/dev/null || sysctl -n hw.ncpu 2>/dev/null || echo 2)"
    cg_cpus="${host_cpus}"
    if [[ -r /sys/fs/cgroup/cpu.max ]]; then
        read -r quota period < /sys/fs/cgroup/cpu.max 2>/dev/null || true
        if [[ "${quota:-}" =~ ^[0-9]+$ && "${period:-}" =~ ^[0-9]+$ && "${period}" -gt 0 ]]; then
            cg_cpus=$(( (quota + period - 1) / period ))
            (( cg_cpus < 1 )) && cg_cpus=1
            (( cg_cpus > host_cpus )) && cg_cpus="${host_cpus}"
        fi
    fi
    if [[ -n "${ENACT_HOST_CACHE:-}" && -n "${ENACT_WORKER_CPUS:-}" && "${ENACT_WORKER_CPUS}" =~ ^[0-9]+(\.[0-9]+)?$ ]]; then
        env_cpus="${ENACT_WORKER_CPUS%%.*}"
        (( env_cpus >= 1 && env_cpus < cg_cpus )) && cg_cpus="${env_cpus}"
    fi
    echo "${cg_cpus}"
}

# Per-DB-worker GOMAXPROCS = max(1, cpus / db_workers).
# Applied strictly inside DB test-execution worker subshells so line 428 pre-compile/link
# keeps full container CPUs while concurrent DB workers never oversubscribe the host.
detect_worker_gomaxprocs() {
    local workers="${1:-1}" cpus gmp
    cpus="${ENACT_EFFECTIVE_CPUS_OVERRIDE:-$(detect_effective_cpus)}"
    if [[ ! "${workers}" =~ ^[0-9]+$ ]] || (( workers < 1 )); then
        workers=1
    fi
    gmp=$(( cpus / workers ))
    (( gmp < 1 )) && gmp=1
    echo "${gmp}"
}

# - 2 vCPU (self-hosted c2m6g): 2 workers (Postgres & MySQL)
# - 4+ vCPU (e.g. hosted ubuntu-26.04): 4 workers for Postgres (5w doubles PG RSS & spikes conns),
#   3 workers for MySQL (mysqld hits single-server lock/CPU ceiling above 3w).
# Respects cgroup v2 cpu.max and ENACT_WORKER_CPUS; overridable via ENACT_DB_WORKERS.
detect_db_workers() {
    local db="${1:-}"
    if [[ -n "${ENACT_DB_WORKERS:-}" && "${ENACT_DB_WORKERS}" =~ ^[0-9]+$ && "${ENACT_DB_WORKERS}" -ge 1 ]]; then
        echo "${ENACT_DB_WORKERS}"
        return 0
    fi
    local cg_cpus n max_w
    cg_cpus="$(detect_effective_cpus)"
    if (( cg_cpus <= 1 )); then
        echo 1
        return 0
    fi
    if [[ "${db}" == mysql ]]; then
        max_w=3
        n=$(( cg_cpus - 1 ))
    else
        max_w=4
        n="${cg_cpus}"
    fi
    (( n < 2 )) && n=2
    (( n > max_w )) && n="${max_w}"
    echo "${n}"
}

