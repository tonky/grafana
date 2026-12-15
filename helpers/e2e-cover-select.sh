#!/usr/bin/env bash
# Fail-closed active E2E Go-coverage selector for Grafana's `e2e.target_scope.rules`.
#
# Usage:
#   helpers/e2e-cover-select.sh <changed-file1> [changed-file2...]
#
# Delegates selection to `enact ci e2e-cover evaluate`, honoring:
#   - ENACT_E2E_GO_TIA_DISABLE (1-click kill switch via repo var -> full_component)
#   - ENACT_E2E_FULL_AUDIT     (nightly full E2E audit -> full_component)
#   - Protected R2 pointer fetch + SHA-256 verification in CI (ENACT_CACHE_PUBLIC_URL)
#   - Canonical `e2e.target_scope.not_run` & `e2eAreas` derived directly from `.enact/components.cue`
#   - `--expected-build-identity` derived from `.enact/env/go/enve.cue` (linux-amd64-go<ver>)
#   - Grafana harness spine globs (--spine-glob)
#   - Fail-closed behavior on missing/corrupt map, digest mismatch, unknown .go files, or CLI errors
set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/.." || exit 1

work="$(mktemp -d "${TMPDIR:-/tmp}/grafana-e2e-select.XXXXXX")"
cleanup() {
    rm -rf "${work}" || true
}
trap cleanup EXIT

# 1. Derive canonical declared E2E spec list (`not_run` subtracted) AND static `e2eAreas` proof
#    directly from `.enact/components.cue` (single source of truth shared with enact planning).
all_specs="${work}/all-specs.txt"
static_mapped_file="${work}/static-mapped.txt"
python3 - "${all_specs}" "${static_mapped_file}" "$@" <<'PY'
import fnmatch, re, subprocess, sys

all_specs_out, static_out = sys.argv[1], sys.argv[2]
diff_files = [a.lstrip("./") for a in sys.argv[3:] if a.strip()]

cue_src = open(".enact/components.cue", encoding="utf-8").read()

# Extract `e2e` component's `target_scope.not_run` tests directly from `.enact/components.cue`.
not_run = set()
e2e_idx = cue_src.find("\n\t\te2e: {")
if e2e_idx != -1:
    ts_idx = cue_src.find("target_scope: {", e2e_idx)
    nr_idx = cue_src.find("not_run: [", ts_idx) if ts_idx != -1 else -1
    if nr_idx != -1:
        # Match balanced [...] for not_run
        depth, i = 0, cue_src.find("[", nr_idx)
        start = i
        while i < len(cue_src):
            if cue_src[i] == "[":
                depth += 1
            elif cue_src[i] == "]":
                depth -= 1
                if depth == 0:
                    break
            i += 1
        nr_block = cue_src[start : i + 1]
        for m in re.finditer(r'tests:\s*\[([^\]]+)\]', nr_block, re.S):
            for s in re.findall(r'"([^"]+)"', m.group(1)):
                not_run.add(s)

# Canonical declared spec list from git ls-files minus `.enact/components.cue`'s `not_run`.
ls_out = subprocess.check_output(
    ["git", "ls-files", "--cached", "--others", "--exclude-standard", "--", "e2e-playwright/**/*.spec.ts"],
    text=True,
)
declared = sorted({line.strip() for line in ls_out.splitlines() if line.strip() and line.strip() not in not_run})
with open(all_specs_out, "w", encoding="utf-8") as fh:
    for s in declared:
        fh.write(s + "\n")

# Extract `let e2eAreas = [...]` globs directly from `.enact/components.cue` for `--static-mapped-file`.
area_globs = []
ea_idx = cue_src.find("let e2eAreas = [")
if ea_idx != -1:
    depth, i = 0, cue_src.find("[", ea_idx)
    start = i
    while i < len(cue_src):
        if cue_src[i] == "[":
            depth += 1
        elif cue_src[i] == "]":
            depth -= 1
            if depth == 0:
                break
        i += 1
    ea_block = cue_src[start : i + 1]
    # Static match: [...] arrays
    for m in re.finditer(r'match:\s*\[([^\]]+)\]', ea_block, re.S):
        body = m.group(1)
        if "for feature in" in body:
            continue
        for g in re.findall(r'"([^"]+)"', body):
            area_globs.append(g)
    # Comprehension: [for feature in [...] {"public/app/features/\(feature)/**"}]
    for m in re.finditer(r'for\s+feature\s+in\s*\[([^\]]+)\]\s*\{\s*"([^"]+)"\s*\}', ea_block, re.S):
        tmpl = m.group(2)
        for feat in re.findall(r'"([^"]+)"', m.group(1)):
            area_globs.append(tmpl.replace(r"\(feature)", feat))

def glob_matches(path: str, pattern: str) -> bool:
    if pattern.endswith("/**"):
        prefix = pattern[:-3]
        return path == prefix or path.startswith(prefix + "/")
    return fnmatch.fnmatchcase(path, pattern)

static_mapped = sorted({
    f for f in diff_files
    if not f.endswith(".go") and any(glob_matches(f, g) for g in area_globs)
})
with open(static_out, "w", encoding="utf-8") as fh:
    for f in static_mapped:
        fh.write(f + "\n")
PY

emit_all_specs() {
    local reason="$1"
    echo "[e2e-cover-select] fail-closed -> full ($(wc -l < "${all_specs}" | tr -d ' ') specs): ${reason}" >&2
    cat "${all_specs}"
}

if [[ $# -eq 0 ]]; then
    emit_all_specs "no changed files provided"
    exit 0
fi

# 2. Fetch and SHA-256 verify the protected R2 coverage map in CI (caching by digest in
#    ENACT_HOST_CACHE when available, re-verifying SHA-256 on every read). Reject local
#    ENACT_E2E_COVER_MAP overrides in CI unless ENACT_DEV_MODE is explicitly truthy
#    (`1322-codex-promotion-provenance`).
map_path=""
expected_coverpkg="${ENACT_E2E_COVERPKG:-./pkg/...,./apps/...}"

is_dev_mode() {
    case "$(printf '%s' "${ENACT_DEV_MODE:-}" | tr '[:upper:]' '[:lower:]')" in
        1|true|yes) return 0 ;;
        *) return 1 ;;
    esac
}

sha256_file() {
    python3 -c 'import hashlib,sys; print(hashlib.sha256(open(sys.argv[1],"rb").read()).hexdigest())' "$1"
}

fetch_verified_r2_map() {
    local base_url="${ENACT_CACHE_PUBLIC_URL:-https://grafana-cache.tonky.dev}"
    local branch="${ENACT_E2E_COVER_BRANCH:-enact}"
    base_url="${base_url%/}"
    local ptr_url="${base_url}/e2e-cover/v1/pointers/${branch}.json"
    local ptr_file="${work}/pointer.json"
    local map_file="${work}/r2-map.json"

    if ! curl -fsSL --connect-timeout 3 --max-time 10 "${ptr_url}" -o "${ptr_file}" 2>/dev/null; then
        echo "[e2e-cover-select] protected R2 pointer unavailable at ${ptr_url} (cold bootstrap -> fail closed)" >&2
        return 1
    fi
    local map_key expected_digest ptr_branch ptr_coverpkg
    read -r map_key expected_digest ptr_branch ptr_coverpkg < <(python3 - "${ptr_file}" <<'PY' 2>/dev/null || true
import json, sys
d = json.load(open(sys.argv[1], encoding="utf-8"))
print(
    d.get("map_key", ""),
    d.get("map_digest", ""),
    d.get("branch", ""),
    d.get("coverpkg", ""),
)
PY
    )
    if [[ -z "${map_key}" || -z "${expected_digest}" ]]; then
        echo "[e2e-cover-select] invalid R2 pointer JSON at ${ptr_url} -> fail closed" >&2
        return 1
    fi
    if [[ "${ptr_branch}" != "${branch}" ]]; then
        echo "[e2e-cover-select] R2 pointer branch mismatch: got=${ptr_branch} want=${branch} -> fail closed" >&2
        return 1
    fi
    if [[ -n "${ptr_coverpkg}" && "${ptr_coverpkg}" != "${expected_coverpkg}" ]]; then
        echo "[e2e-cover-select] R2 pointer coverpkg mismatch: got=${ptr_coverpkg} want=${expected_coverpkg} -> fail closed" >&2
        return 1
    fi

    # B0 host-cache lookup by content digest (always re-verifying SHA-256 on read).
    local host_cache_file=""
    if [[ -n "${ENACT_HOST_CACHE:-}" && -d "${ENACT_HOST_CACHE}" ]]; then
        host_cache_file="${ENACT_HOST_CACHE}/e2e-cover/maps/${expected_digest}.json"
        if [[ -f "${host_cache_file}" && ! -L "${host_cache_file}" ]]; then
            if [[ "$(sha256_file "${host_cache_file}")" == "${expected_digest}" ]]; then
                map_path="${host_cache_file}"
                return 0
            fi
            rm -f "${host_cache_file}" 2>/dev/null || true
        fi
    fi

    local map_url="${base_url}/${map_key#/}"
    if ! curl -fsSL --connect-timeout 3 --max-time 20 "${map_url}" -o "${map_file}" 2>/dev/null; then
        echo "[e2e-cover-select] failed to download R2 map ${map_url} -> fail closed" >&2
        return 1
    fi
    local actual_digest
    actual_digest="$(sha256_file "${map_file}")"
    if [[ "${actual_digest}" != "${expected_digest}" ]]; then
        echo "[e2e-cover-select] R2 map SHA-256 mismatch: got=${actual_digest} want=${expected_digest} -> fail closed" >&2
        rm -f "${map_file}"
        return 1
    fi
    if [[ -n "${host_cache_file}" ]]; then
        mkdir -p "$(dirname "${host_cache_file}")" 2>/dev/null || true
        cp "${map_file}" "${host_cache_file}.tmp.$$" 2>/dev/null && mv -f "${host_cache_file}.tmp.$$" "${host_cache_file}" 2>/dev/null || true
    fi
    map_path="${map_file}"
    return 0
}

if [[ "${GITHUB_ACTIONS:-}" == "true" ]]; then
    if [[ -n "${ENACT_E2E_COVER_MAP:-}" ]]; then
        if is_dev_mode && [[ -f "${ENACT_E2E_COVER_MAP}" ]]; then
            map_path="${ENACT_E2E_COVER_MAP}"
        else
            echo "[e2e-cover-select] rejecting CI local map override ENACT_E2E_COVER_MAP outside ENACT_DEV_MODE=1 -> using protected R2 pointer" >&2
            fetch_verified_r2_map || map_path=""
        fi
    else
        fetch_verified_r2_map || map_path=""
    fi
else
    for candidate in \
        "${ENACT_E2E_COVER_MAP:-}" \
        ".enact/state/e2e-cover/map.json" \
        "${HOME}/.cache/enact-lab/grafana-e2e-cover-map.json"
    do
        if [[ -n "${candidate}" && -f "${candidate}" ]]; then
            map_path="${candidate}"
            break
        fi
    done
fi

# 3. Derive expected build identity (`linux-amd64-go<version>`) from `.enact/env/go/enve.cue`.
#    Fail closed to full_component if build identity cannot be determined (`1322-codex-promotion-provenance`).
build_identity="${ENACT_E2E_BUILD_IDENTITY:-}"
if [[ -z "${build_identity}" && -f ".enact/env/go/enve.cue" ]]; then
    go_pin="$(sed -n 's/.*pkgs\.go[[:space:]]*&[[:space:]]*{version:[[:space:]]*"\([^"]*\)".*/\1/p' .enact/env/go/enve.cue | head -n 1 || true)"
    if [[ -n "${go_pin}" ]]; then
        build_identity="linux-amd64-go${go_pin}"
    fi
fi
if [[ -z "${build_identity}" ]]; then
    emit_all_specs "missing expected build_identity (fail closed)"
    exit 0
fi

diff_args=()
for raw in "$@"; do
    f="${raw#./}"
    [[ -z "${f}" ]] && continue
    diff_args+=(--diff-file "${f}")
done

if [[ ${#diff_args[@]} -eq 0 ]]; then
    emit_all_specs "empty diff args"
    exit 0
fi

eval_cmd=(
    enact ci e2e-cover evaluate
    --all-specs-file "${all_specs}"
    --static-mapped-files-file "${static_mapped_file}"
    --expected-coverpkg "${ENACT_E2E_COVERPKG:-./pkg/...,./apps/...}"
    --spine-glob "playwright.config.ts"
    --spine-glob "helpers/playwright.sh"
    --spine-glob "helpers/e2e-build.sh"
    --spine-glob "helpers/e2e-build-plugins.sh"
    --spine-glob "helpers/e2e-cover-select.sh"
    --spine-glob "e2e-playwright/fixtures/**"
    --spine-glob "embed.go"
)
if [[ -n "${build_identity}" ]]; then
    eval_cmd+=(--expected-build-identity "${build_identity}")
fi
if [[ -n "${map_path}" ]]; then
    eval_cmd+=(--map "${map_path}")
fi
eval_cmd+=("${diff_args[@]}")

decision_json="${work}/decision.json"
eval_cmd+=(--out "${decision_json}")

if ! "${eval_cmd[@]}" 2>"${work}/eval.err"; then
    err_tail="$(tail -n 3 "${work}/eval.err" 2>/dev/null | tr '\n' ' ' || true)"
    emit_all_specs "enact ci e2e-cover evaluate failed (${err_tail})"
    exit 0
fi

# 4. Emit selected specs (one per line). When pruned to 0 specs on an unreachable Go file,
#    emit the lightweight smoke canary so `fallback: "all"` does not re-expand to all 233 specs.
python3 - "${decision_json}" <<'PY'
import json, sys

d = json.load(open(sys.argv[1]))
mode = d.get("mode", "full_component")
selected = d.get("selected") or []
total = d.get("total_specs", len(selected))
pruned_pct = d.get("pruned_pct", 0.0)
reasons = ",".join(d.get("full_reasons") or [])
fail_open = len(d.get("fail_open_specs") or [])

print(
    f"[e2e-cover-select] mode={mode} selected={len(selected)}/{total} "
    f"pruned={pruned_pct:.1f}% fail_open={fail_open} reasons={reasons or 'none'}",
    file=sys.stderr,
)

if mode == "pruned" and not selected:
    print("e2e-playwright/smoke-tests-suite/smoketests.spec.ts")
else:
    for spec in selected:
        print(spec)
PY
