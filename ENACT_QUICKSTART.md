# Grafana Local Dev Quickstart (`enact` + `enve`)

Run the exact same scoped tests, toolchains, and rootless services locally that run in CI — zero Docker, zero manual Go/Node/Postgres/MySQL installs.

Supported hosts: **macOS (Apple Silicon `arm64`)**, **Linux (`x86_64` and `aarch64`)**.

---

## 1. Clone (bounded history on the `enact` branch)

```bash
git clone --branch enact --depth=50 https://github.com/tonky/grafana.git && cd grafana
```

*(If a published reach map is more than 50 commits behind `HEAD`, `enact setup` / `enact doctor` will print the conservative fallback and exact `git fetch --deepen=50` recovery command.)*

## 2. One-command local setup

```bash
./helpers/install-enact.sh && export PATH="$HOME/.local/bin:$PATH" && enact setup --fix --skip-prepare
```

What this does:
- Downloads and verifies `enact` and `enve` into `~/.local/bin` before replacing any existing binaries (and exports `PATH` so the chained `enact setup` uses the freshly installed binary even on a clean shell).
- **Linux:** runs 100% rootless via bubblewrap user-namespace remap (no `sudo`).
- **macOS:** if `/nix/store` is not yet configured, prints `enve setup --dry-run` and asks for interactive confirmation before delegating to the installed `enve setup` (never runs unattended `sudo` without a TTY unless `--fix --yes` is passed explicitly).
- Pulls the locked `enve` toolchain & service closure (`Go 1.27`, `Node 26`, `pnpm`, `PostgreSQL 17 + pgvector`, `MySQL 8.4`) and the latest promoted reach map from public R2 **in parallel**.

*(Optional: omit `--skip-prepare` if you want `pnpm install --frozen-lockfile` upfront; otherwise `enact run` prepares each ecosystem only when a change actually selects it.)*

## 3. Edit a couple of lines of source code

For example, make a small edit in a Go backend file:

```bash
# e.g. add a harmless comment or tweak a function in:
# pkg/services/ngalert/schedule/schedule.go
```

## 4. Verify exact scoping (read-only)

`enact explain`, `enact plan`, and `enact run` default to your local worktree diff against `HEAD`:

```bash
enact explain
# or:
enact plan
```

You'll see exactly which components and traced tests are affected (e.g. `backend`, `integration-*`) and which are pruned (`0` frontend/JS/base jobs).

## 5. Run the exact CI-equivalent local tests

```bash
enact run
# or narrow to one component:
enact run -c backend -j test
```

- Runs the exact same commands, `enve` locks, and helpers as CI.
- Spins up rootless PostgreSQL 17 / MySQL 8.4 on ephemeral loopback ports on demand whenever DB tests are selected, and tears them down cleanly on exit.
- Go's local module and build caches stay warm across subsequent runs.
- On macOS, local MySQL runs default to 1 shard to avoid macOS's 16,384 TCP ephemeral-port limit (pass `--shards N` to override).

### Agentic / machine-readable commands

```bash
enact doctor --json
enact plan --json
enact run --events
enact run --rerun-failed
```

