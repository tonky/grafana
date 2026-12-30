#!/usr/bin/env python3
"""Fail-closed Playwright E2E spec selector for Grafana (`.enact/components.cue`).

Caps discretionary browser specs to 20 per pull_request while keeping mandatory
specs (changed specs, test-tree helpers/fixtures/plugins and their readers in
HEAD and base, and product files imported/reexported out of the test tree)
uncapped.

Fail-closed contract:
- Any git, JSON, missing-base, or unreadable PR event error exits non-zero so
  `enact` runs the full suite.
- Non-`pull_request` events select uncapped (no 20-spec cap).
- `pull_request` with label `enact:full` selects the full eligible suite.
- Unknown files inside `e2e-playwright/` force the full suite.
- Unresolved imports/reexports when walking out of the test tree force the full
  suite.
"""

from __future__ import annotations

import argparse
import collections
import dataclasses
import hashlib
import json
import os
import posixpath
import re
import subprocess
import sys
from pathlib import Path
from typing import Callable, Iterable

TEST_ROOT = "e2e-playwright/"
SPEC_SUFFIX = ".spec.ts"
DEFAULT_CAP = 20
DEFAULT_FULL_LABEL = "enact:full"
DEFAULT_SPEC_ORDER_REL = ".enact/e2e/spec_order.json"
DEFAULT_TRACE_MAP_REL = ".enact/e2e/trace_map.json"
DEFAULT_ROSTER_REL = ".enact/state/e2e-cap-roster.json"

# Pinned (spec -> sha256) skip list for specs skipped unconditionally by Grafana
# itself (see Board 302 `302-opus-skip-list-pinned`). Excluded ONLY from
# discretionary queues and shared top-up while the file SHA-256 matches HEAD.
# Direct edits and `enact:full` still select them; upstream edits re-admit them.
DEFAULT_PINNED_SKIP_SPECS: dict[str, str] = {
    "e2e-playwright/various-suite/frontend-sandbox-app.spec.ts": (
        "5abede53ac399d47b7f817e1c47058542929a45186e81bed694cb8b95c69de3a"
    ),
    "e2e-playwright/various-suite/frontend-sandbox-datasource.spec.ts": (
        "7b5da1a068ee9f5a29cd615b73434e92661ba28c9f55d2245bf038b6356116b6"
    ),
    "e2e-playwright/dashboard-cujs/dashboard-view.spec.ts": (
        "7e1bf375cff307167aa2f997416ad284c10af737278c48cda85288593b8b7822"
    ),
}

# Specs with partial trace recordings: may count as a known loader, NEVER evicted.
PARTIAL_TRACE_SPECS: frozenset[str] = frozenset(
    {
        "e2e-playwright/panels-suite/table-nested.spec.ts",
        "e2e-playwright/unauthenticated/login.spec.ts",
        "e2e-playwright/various-suite/verify-i18n.spec.ts",
    }
)

SETUP_SPEC_RE = re.compile(
    r"^e2e-playwright/dashboard-cujs/global-(?:setup|teardown)\.spec\.ts$"
)

# Exact match with `e2e.target_scope.not_run` in `.enact/components.cue`.
DEFAULT_NOT_RUN = frozenset(
    {
        "e2e-playwright/dashboards-search-suite/dashboards-search.spec.ts",
        "e2e-playwright/storybook/code-editor.spec.ts",
        "e2e-playwright/storybook/combobox.spec.ts",
        "e2e-playwright/storybook/panel-chrome.spec.ts",
        "e2e-playwright/storybook/table-cell-preview.spec.ts",
        "e2e-playwright/storybook/table-scrollbar.spec.ts",
        "e2e-playwright/storybook/tag.spec.ts",
        "e2e-playwright/storybook/time-range-input.spec.ts",
        "e2e-playwright/storybook/time-range-picker.spec.ts",
        "e2e-playwright/storybook/verify.spec.ts",
        "e2e-playwright/dashboard-cujs/global-setup.spec.ts",
        "e2e-playwright/dashboard-cujs/global-teardown.spec.ts",
    }
)

# Full-suite bypass classes (per 295-opus-design).
FULL_BYPASS_RULES: tuple[tuple[str, tuple[str, ...]], ...] = (
    (
        "config/runner/reporter",
        (
            "playwright.config.ts",
            "playwright.storybook.config.ts",
            "e2e-playwright/*.config.ts",
            "e2e-playwright/start-server",
            "scripts/grafana-server/**",
            "helpers/playwright*",
            "helpers/e2e-build*",
            "helpers/e2e-cover-select.sh",
            "e2e-playwright/fixtures/**",
            "e2e-playwright/utils/axe-a11y/reporter.ts",
            ".enact/**",
        ),
    ),
    (
        "selectors",
        ("packages/grafana-e2e-selectors/src/**",),
    ),
    (
        "test-dashboards/provisioning",
        (
            "devenv/dev-dashboards/**",
            "devenv/dev-dashboards-without-uid/**",
            "devenv/jsonnet/**",
            "devenv/scopes/**",
            "devenv/datasources.yaml",
            "devenv/dashboards.yaml",
            "devenv/alert_rules.yaml",
            "devenv/plugins.yaml",
            "conf/provisioning/**",
            "e2e-playwright/dashboards/**",
        ),
    ),
    (
        "server-settings",
        ("conf/*.ini",),
    ),
)

# Files under `.enact/**` that only reorder discretionary specs or carry shadow
# trace metadata and must not force full suite.
FULL_BYPASS_EXEMPT = frozenset({DEFAULT_SPEC_ORDER_REL, DEFAULT_TRACE_MAP_REL})

LOCKFILE_EXACT = frozenset(
    {"package.json", "pnpm-lock.yaml", "pnpm-workspace.yaml", ".npmrc"}
)
LOCKFILE_PREFIX = "patches/"
LOCKFILE_SENSITIVE_RE = re.compile(r"^[+-].*(playwright|plugin-e2e)", re.MULTILINE)

# Ignored files (docs, styles, non-e2e assets, unit tests, stories, lint config).
# Keep image/media fixtures under `e2e-playwright/**` un-ignored (295-codex-fixture-both-layers).
IGNORE_PATTERNS: tuple[str, ...] = (
    "**/*.{md,mdx,scss,css}",
    "{apps,packages,public,scripts}/**/*.{svg,png,jpg,gif}",
    "public/app/**/*.{html,txt}",
    "public/{boot,fonts,img,maps,sass}/**",
    "public/robots.txt",
    "public/{locales,gazetteer}/**",
    "{eslint.config.js,eslint-suppressions.json,.oxfmtrc.json,stylelint.config.js,knip.config.ts,.madgerc,.levignore.js}",
    "**/*_test.go",
    "**/*.test.{ts,tsx,js,jsx}",
    "**/*.stories.{ts,tsx}",
)

# Regexes for test-tree consumer lookup (imports and literal paths).
TEST_REF_RE = re.compile(
    r"""(?:from|import|require\(|import\()\s*\(?\s*['"](\.[^'"]+)['"]"""
    r"""|['"`](\.{1,2}/[^'"`\s]+|[\w./-]+\.(?:json|ya?ml|png|webm|tsx?))['"`]"""
)

# Linear-time regexes (no nested quantifiers, no DOTALL) for JS/TS import & reexport graph.
COMMENTS_RE = re.compile(r"/\*[\s\S]*?\*/|(?m:^[ \t]*//[^\n]*)")
IMPORT_EXPORT_RE = re.compile(
    r"""(?:^|[;\n}])[^\S\n]*(?:import|export)\s+(type\s+)?"""
    r"""(\{[^}]*\}|\*(?:\s+as\s+[\w$]+)?|[\w$]+(?:\s*,\s*(?:\{[^}]*\}|\*\s+as\s+[\w$]+))?)"""
    r"""\s*from\s*['"]([^'"]+)['"]"""
)
SIDE_EFFECT_IMPORT_RE = re.compile(
    r"""(?:^|[;\n])\s*import\s*['"]([^'"]+)['"]"""
    r"""|(?:\brequire|\bimport)\(\s*['"]([^'"]+)['"]\s*\)"""
)
# Runtime bundler entrypoints (e.g. `text-sandbox.spec.ts` calling esbuild on a `.fixture.tsx`).
RUNTIME_ENTRY_RE = re.compile(
    r"""path\.resolve\(\s*__dirname\s*,\s*['"]([^'"]+\.(?:tsx?|jsx?|mjs|cjs))['"]\s*\)"""
)

SOURCE_EXT_RE = re.compile(r"\.(?:tsx?|jsx?|mjs|cjs)$")
RESOLVE_EXTS = (
    "",
    ".ts",
    ".tsx",
    ".js",
    ".jsx",
    ".mjs",
    ".cjs",
    ".json",
    ".d.ts",
    "/index.ts",
    "/index.tsx",
    "/index.js",
)


class SelectorError(RuntimeError):
    """Fail-closed error: caller must exit non-zero so enact runs full suite."""


class EventError(SelectorError):
    """Missing, unreadable, or corrupt GitHub pull_request event payload."""


@dataclasses.dataclass(frozen=True)
class EventDecision:
    event_name: str
    action: str
    pr_number: int | None
    pr_head_sha: str | None
    capped: bool
    force_full: bool
    label_decision: str


@dataclasses.dataclass
class Classification:
    must_run: set[str] = dataclasses.field(default_factory=set)
    full_reasons: list[str] = dataclasses.field(default_factory=list)
    notes: list[str] = dataclasses.field(default_factory=list)


@dataclasses.dataclass(frozen=True)
class TraceMap:
    frontend_build_key: str
    specs: tuple[str, ...]
    complete_specs: frozenset[str]
    partial_specs: frozenset[str]
    none_specs: frozenset[str]
    file_to_loaders: dict[str, frozenset[str]]
    no_loader_files: frozenset[str]
    durations_s: dict[str, float]

    def spec_state(self, spec: str) -> str:
        if spec in self.complete_specs:
            return "complete"
        if spec in self.partial_specs:
            return "partial"
        return "none"


@dataclasses.dataclass(frozen=True)
class ShadowComparison:
    today_discretionary: list[str]
    rule_b_discretionary: list[str]
    today_est_s: float
    rule_b_est_s: float
    today_missing_dur: int
    rule_b_missing_dur: int
    added: list[str]
    displaced: list[str]
    gained_files: list[str]
    lost_files: list[str]
    no_traced_loader_files: list[str]
    no_safe_swap_count: int
    loadable_file_count: int
    baseline_covered_count: int
    rule_b_covered_count: int
    changed: bool


@dataclasses.dataclass(frozen=True)
class SelectionResult:
    event: EventDecision
    head_sha: str
    base_ref: str
    mandatory: list[str]
    discretionary: list[str]
    selected: list[str]
    omitted: list[str]
    bypass_reasons: list[str]
    notes: list[str]
    skipped_by_grafana: list[str] = dataclasses.field(default_factory=list)
    shadow: ShadowComparison | None = None


def normalize_path(raw: str) -> str:
    p = raw.strip().replace("\\", "/")
    while p.startswith("./"):
        p = p[2:]
    return posixpath.normpath(p) if p else ""


def _expand_braces(pattern: str) -> list[str]:
    start = pattern.find("{")
    if start == -1:
        return [pattern]
    depth = 0
    end = -1
    for i in range(start, len(pattern)):
        if pattern[i] == "{":
            depth += 1
        elif pattern[i] == "}":
            depth -= 1
            if depth == 0:
                end = i
                break
    if end == -1:
        return [pattern]
    prefix = pattern[:start]
    suffix = pattern[end + 1 :]
    options: list[str] = []
    cur: list[str] = []
    inner_depth = 0
    for ch in pattern[start + 1 : end]:
        if ch == "," and inner_depth == 0:
            options.append("".join(cur))
            cur = []
        else:
            if ch == "{":
                inner_depth += 1
            elif ch == "}":
                inner_depth -= 1
            cur.append(ch)
    options.append("".join(cur))
    out: list[str] = []
    for opt in options:
        out.extend(_expand_braces(prefix + opt + suffix))
    return out


def _single_glob_to_regex(pattern: str) -> str:
    i = 0
    n = len(pattern)
    parts: list[str] = ["^"]
    while i < n:
        ch = pattern[i]
        if ch == "*":
            if i + 1 < n and pattern[i + 1] == "*":
                if i + 2 < n and pattern[i + 2] == "/":
                    parts.append("(?:.*/)?")
                    i += 3
                else:
                    parts.append(".*")
                    i += 2
            else:
                parts.append("[^/]*")
                i += 1
        elif ch == "?":
            parts.append("[^/]")
            i += 1
        else:
            parts.append(re.escape(ch))
            i += 1
    parts.append("$")
    return "".join(parts)


_GLOB_CACHE: dict[str, list[re.Pattern[str]]] = {}


def glob_match(pattern: str, path: str) -> bool:
    compiled = _GLOB_CACHE.get(pattern)
    if compiled is None:
        compiled = [re.compile(_single_glob_to_regex(p)) for p in _expand_braces(pattern)]
        _GLOB_CACHE[pattern] = compiled
    return any(rx.match(path) for rx in compiled)


def matches_any(patterns: Iterable[str], path: str) -> bool:
    return any(glob_match(pat, path) for pat in patterns)


def is_ignored(path: str) -> bool:
    return matches_any(IGNORE_PATTERNS, path)


def is_spec_file(path: str) -> bool:
    return path.startswith(TEST_ROOT) and path.endswith(SPEC_SUFFIX)


class GitTreeReader:
    """Read-only git ls-tree + persistent `cat-file --batch` reader for a single revision."""

    def __init__(self, repo_root: Path, rev: str) -> None:
        self.repo_root = repo_root
        self.rev = rev
        self._env = {**os.environ, "GIT_NO_LAZY_FETCH": "1"}
        self._trees: dict[tuple[str, ...], dict[str, str]] = {}
        self._blobs: dict[str, str] = {}
        self._cat_proc: subprocess.Popen[bytes] | None = None

    def __enter__(self) -> "GitTreeReader":
        return self

    def __exit__(self, _exc_type, _exc, _tb) -> None:
        self.close()

    def __del__(self) -> None:
        self.close()

    def close(self) -> None:
        proc = self._cat_proc
        self._cat_proc = None
        if proc is None:
            return
        try:
            if proc.stdin is not None and not proc.stdin.closed:
                proc.stdin.close()
        except OSError:
            pass
        try:
            if proc.stdout is not None and not proc.stdout.closed:
                proc.stdout.close()
        except OSError:
            pass
        try:
            if proc.stderr is not None and not proc.stderr.closed:
                proc.stderr.close()
        except OSError:
            pass
        try:
            proc.wait(timeout=5)
        except Exception:
            proc.kill()
            proc.wait()

    def _ensure_cat_proc(self) -> subprocess.Popen[bytes]:
        if self._cat_proc is None or self._cat_proc.poll() is not None:
            self._cat_proc = subprocess.Popen(
                ["git", "-C", str(self.repo_root), "cat-file", "--batch"],
                stdin=subprocess.PIPE,
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                env=self._env,
            )
        return self._cat_proc

    def list_tree(self, *prefixes: str) -> dict[str, str]:
        key = tuple(prefixes)
        cached = self._trees.get(key)
        if cached is not None:
            return cached
        cmd = ["git", "-C", str(self.repo_root), "ls-tree", "-r", self.rev]
        if prefixes:
            cmd.append("--")
            cmd.extend(prefixes)
        proc = subprocess.run(cmd, capture_output=True, text=True, env=self._env)
        if proc.returncode != 0:
            raise SelectorError(
                f"git ls-tree failed for {self.rev}: {proc.stderr.strip()}"
            )
        entries: dict[str, str] = {}
        for line in proc.stdout.splitlines():
            if not line or "\t" not in line:
                continue
            meta, rel = line.split("\t", 1)
            fields = meta.split()
            if len(fields) >= 3:
                entries[rel] = fields[2]
        self._trees[key] = entries
        return entries

    def load_blobs(self, oids: Iterable[str]) -> None:
        missing = [oid for oid in set(oids) if oid not in self._blobs]
        if not missing:
            return
        proc = self._ensure_cat_proc()
        assert proc.stdin is not None and proc.stdout is not None
        payload = ("\n".join(missing) + "\n").encode("utf-8")
        try:
            proc.stdin.write(payload)
            proc.stdin.flush()
        except OSError as exc:
            err = (
                proc.stderr.read().decode(errors="replace").strip()
                if proc.stderr is not None
                else ""
            )
            self.close()
            raise SelectorError(f"git cat-file --batch write failed: {err or exc}") from exc
        for oid in missing:
            header_line = proc.stdout.readline()
            if not header_line:
                err = (
                    proc.stderr.read().decode(errors="replace").strip()
                    if proc.stderr is not None
                    else ""
                )
                self.close()
                raise SelectorError(
                    f"git cat-file --batch exited unexpectedly for {oid}: {err}"
                )
            header = header_line.split()
            if len(header) >= 2 and header[1] == b"missing":
                self.close()
                raise SelectorError(
                    f"git cat-file --batch reported missing object {oid} at {self.rev}"
                )
            if len(header) < 3:
                self.close()
                raise SelectorError(f"unexpected git cat-file header for {oid}: {header!r}")
            size = int(header[2])
            data = proc.stdout.read(size)
            proc.stdout.read(1)  # trailing newline
            if len(data) != size:
                self.close()
                raise SelectorError(f"truncated git cat-file blob for {oid}")
            self._blobs[oid] = data.decode("utf-8", errors="replace")

    def read_blob(self, oid: str) -> str:
        if oid not in self._blobs:
            self.load_blobs([oid])
        if oid not in self._blobs:
            raise SelectorError(f"git blob {oid} missing at {self.rev}")
        return self._blobs[oid]


def read_event_decision(
    env: dict[str, str] | None = None,
    full_label: str = DEFAULT_FULL_LABEL,
) -> EventDecision:
    environ = os.environ if env is None else env
    event_name = (environ.get("GITHUB_EVENT_NAME") or "").strip()
    env_full = (environ.get("ENACT_E2E_FULL") or "").strip() == "1"
    env_local_cap = (environ.get("ENACT_E2E_LOCAL_CAP") or "").strip() == "1"
    in_ci = bool(
        (environ.get("CI") or "").strip()
        or (environ.get("GITHUB_ACTIONS") or "").strip()
    )
    if event_name != "pull_request":
        if env_full:
            return EventDecision(
                event_name=event_name or "local",
                action=event_name or "local",
                pr_number=None,
                pr_head_sha=None,
                capped=False,
                force_full=True,
                label_decision="ENACT_E2E_FULL=1 -> full suite",
            )
        if not event_name and env_local_cap and not in_ci:
            return EventDecision(
                event_name="local",
                action="local",
                pr_number=None,
                pr_head_sha=None,
                capped=True,
                force_full=False,
                label_decision="ENACT_E2E_LOCAL_CAP=1 -> capped discretionary",
            )
        return EventDecision(
            event_name=event_name or "non-pr",
            action=event_name or "non-pr",
            pr_number=None,
            pr_head_sha=None,
            capped=False,
            force_full=False,
            label_decision="not-applicable (non-pull_request)",
        )

    event_path_raw = (environ.get("GITHUB_EVENT_PATH") or "").strip()
    if not event_path_raw:
        raise EventError("GITHUB_EVENT_PATH is empty on pull_request event")
    event_path = Path(event_path_raw)
    if not event_path.is_file():
        raise EventError(f"GITHUB_EVENT_PATH does not exist: {event_path}")
    try:
        payload = json.loads(event_path.read_text(encoding="utf-8"))
    except (OSError, ValueError) as exc:
        raise EventError(f"failed to parse GITHUB_EVENT_PATH ({event_path}): {exc}") from exc

    if not isinstance(payload, dict):
        raise EventError("GITHUB_EVENT_PATH JSON root is not an object")
    pr = payload.get("pull_request")
    if not isinstance(pr, dict):
        raise EventError("GITHUB_EVENT_PATH missing object 'pull_request'")
    labels = pr.get("labels")
    if not isinstance(labels, list):
        raise EventError("GITHUB_EVENT_PATH missing list 'pull_request.labels'")

    action = str(payload.get("action") or "unknown")
    raw_pr_num = pr.get("number")
    if raw_pr_num is None:
        raw_pr_num = payload.get("number")
    pr_number = (
        raw_pr_num
        if isinstance(raw_pr_num, int) and not isinstance(raw_pr_num, bool)
        else None
    )
    pr_head = pr.get("head")
    raw_head_sha = (
        pr_head.get("sha") if isinstance(pr_head, dict) else None
    ) or environ.get("GITHUB_HEAD_SHA")
    pr_head_sha = (
        str(raw_head_sha).strip()
        if isinstance(raw_head_sha, str) and raw_head_sha.strip()
        else None
    )
    label_names = {
        str(lbl.get("name"))
        for lbl in labels
        if isinstance(lbl, dict) and lbl.get("name") is not None
    }
    if env_full:
        return EventDecision(
            event_name=event_name,
            action=action,
            pr_number=pr_number,
            pr_head_sha=pr_head_sha,
            capped=True,
            force_full=True,
            label_decision="ENACT_E2E_FULL=1 -> full suite",
        )
    if full_label in label_names:
        return EventDecision(
            event_name=event_name,
            action=action,
            pr_number=pr_number,
            pr_head_sha=pr_head_sha,
            capped=True,
            force_full=True,
            label_decision=f"label '{full_label}' present -> full suite",
        )
    return EventDecision(
        event_name=event_name,
        action=action,
        pr_number=pr_number,
        pr_head_sha=pr_head_sha,
        capped=True,
        force_full=False,
        label_decision=f"label '{full_label}' absent -> capped discretionary",
    )


def git_rev_parse(repo_root: Path, ref: str) -> str:
    proc = subprocess.run(
        ["git", "-C", str(repo_root), "rev-parse", "--verify", ref],
        capture_output=True,
        text=True,
        env={**os.environ, "GIT_NO_LAZY_FETCH": "1"},
    )
    if proc.returncode != 0:
        raise SelectorError(f"git rev-parse failed for {ref}: {proc.stderr.strip()}")
    return proc.stdout.strip()


def collect_changed_files(
    repo_root: Path,
    base_ref: str,
    head_ref: str,
    explicit_changed: Iterable[str],
) -> tuple[set[str], set[str]]:
    if not base_ref.strip():
        raise SelectorError("missing --base ref (fail-closed -> full suite)")

    proc = subprocess.run(
        [
            "git",
            "-C",
            str(repo_root),
            "diff",
            "--name-status",
            "--no-renames",
            base_ref,
            head_ref,
        ],
        capture_output=True,
        text=True,
        env={**os.environ, "GIT_NO_LAZY_FETCH": "1"},
    )
    if proc.returncode != 0:
        raise SelectorError(
            f"git diff --name-status {base_ref} {head_ref} failed: {proc.stderr.strip()}"
        )

    changed: set[str] = set()
    deleted: set[str] = set()
    for line in proc.stdout.splitlines():
        if not line.strip():
            continue
        parts = line.split("\t", 1)
        if len(parts) != 2:
            continue
        status, raw_path = parts
        path = normalize_path(raw_path)
        if not path:
            continue
        changed.add(path)
        if status.startswith("D"):
            deleted.add(path)

    for raw in explicit_changed:
        path = normalize_path(raw)
        if path:
            changed.add(path)

    if not changed:
        raise SelectorError("empty changed-file set (fail-closed -> full suite)")

    return changed, deleted


def check_lockfile_bypass(
    repo_root: Path,
    base_ref: str,
    head_ref: str,
    changed_files: set[str],
) -> str | None:
    lockfiles = sorted(
        f
        for f in changed_files
        if f in LOCKFILE_EXACT or f.startswith(LOCKFILE_PREFIX)
    )
    if not lockfiles:
        return None

    proc = subprocess.run(
        [
            "git",
            "-C",
            str(repo_root),
            "diff",
            base_ref,
            head_ref,
            "--",
            *lockfiles,
        ],
        capture_output=True,
        text=True,
        env={**os.environ, "GIT_NO_LAZY_FETCH": "1"},
    )
    if proc.returncode != 0:
        raise SelectorError(
            f"git diff on lockfiles failed: {proc.stderr.strip()}"
        )
    if LOCKFILE_SENSITIVE_RE.search(proc.stdout):
        return f"lockfile-playwright-or-plugin-e2e ({lockfiles[0]})"
    return None


def _check_full_bypasses(
    repo_root: Path,
    base_ref: str,
    head_ref: str,
    changed_files: set[str],
) -> list[str]:
    reasons: list[str] = []
    for path in sorted(changed_files):
        if is_ignored(path) or path in FULL_BYPASS_EXEMPT:
            continue
        for reason, patterns in FULL_BYPASS_RULES:
            if matches_any(patterns, path):
                reasons.append(f"{reason}: {path}")
                break
    lock_reason = check_lockfile_bypass(repo_root, base_ref, head_ref, changed_files)
    if lock_reason:
        reasons.append(lock_reason)
    return reasons


def _extract_plugin_ids(reader: GitTreeReader, fs: dict[str, str]) -> dict[str, str]:
    """Map plugin_dir (`e2e-playwright/test-plugins/<name>/`) -> plugin id."""
    plugin_json_paths = [
        p
        for p in fs
        if re.match(r"^e2e-playwright/test-plugins/[^/]+/(?:src/)?plugin\.json$", p)
    ]
    if not plugin_json_paths:
        return {}
    reader.load_blobs(fs[p] for p in plugin_json_paths)
    out: dict[str, str] = {}
    for p in sorted(plugin_json_paths):
        raw = reader.read_blob(fs[p])
        if not raw:
            continue
        try:
            data = json.loads(raw)
        except ValueError:
            continue
        pid = data.get("id")
        if isinstance(pid, str) and pid:
            m = re.match(r"^(e2e-playwright/test-plugins/[^/]+/)", p)
            if m:
                out[m.group(1)] = pid
    return out


def _find_test_tree_consumers(
    reader: GitTreeReader,
    targets: set[str],
) -> dict[str, set[str]]:
    """Return mapping target -> set of specs that reach it by import, literal path, or plugin ID."""
    if not targets:
        return {}
    fs = reader.list_tree(TEST_ROOT)
    src_files = [p for p in fs if SOURCE_EXT_RE.search(p)]
    reader.load_blobs(fs[p] for p in src_files)

    rev_edges: dict[str, set[str]] = collections.defaultdict(set)
    by_basename: dict[str, set[str]] = collections.defaultdict(set)
    for p in fs:
        by_basename[posixpath.basename(p)].add(p)

    plugin_ids = _extract_plugin_ids(reader, fs)

    for src in src_files:
        text = reader.read_blob(fs[src])
        for rel_imp, lit in TEST_REF_RE.findall(text):
            ref = rel_imp or lit
            norm = posixpath.normpath(posixpath.join(posixpath.dirname(src), ref))
            hits = [
                cand
                for cand in (
                    norm,
                    norm + ".ts",
                    norm + ".tsx",
                    norm + "/index.ts",
                    norm + "/index.tsx",
                    norm + ".js",
                    norm + ".json",
                )
                if cand in fs
            ]
            if not hits and not rel_imp:
                hits = list(by_basename.get(posixpath.basename(ref), ()))
            for hit in hits:
                rev_edges[hit].add(src)
        # External plugin-ID readers (e.g. `as-admin-user/appPage.spec.ts` -> `grafana-extensionstest-app`).
        for plugin_dir, pid in plugin_ids.items():
            if pid in text:
                for p in fs:
                    if p.startswith(plugin_dir):
                        rev_edges[p].add(src)

    result: dict[str, set[str]] = {}
    for target in targets:
        if target not in fs:
            continue
        seen = {target}
        stack = [target]
        while stack:
            cur = stack.pop()
            for nxt in rev_edges.get(cur, ()):
                if nxt not in seen:
                    seen.add(nxt)
                    stack.append(nxt)
        specs = {s for s in seen if s.endswith(SPEC_SUFFIX)}
        # Include plugin-local specs when a plugin directory file is touched.
        m = re.match(r"^(e2e-playwright/test-plugins/[^/]+/)", target)
        if m:
            specs |= {
                p
                for p in fs
                if p.startswith(m.group(1)) and p.endswith(SPEC_SUFFIX)
            }
        result[target] = specs
    return result


def _extract_js_imports(text: str) -> set[str]:
    stripped = COMMENTS_RE.sub("", text)
    out: set[str] = set()
    for is_type, clause, mod in IMPORT_EXPORT_RE.findall(stripped):
        if is_type:
            continue
        clause_s = clause.strip()
        if clause_s.startswith("{") and clause_s.endswith("}"):
            specs = [part.strip() for part in clause_s[1:-1].split(",") if part.strip()]
            if specs and all(s.startswith("type ") for s in specs):
                continue
        out.add(mod)
    for a, b in SIDE_EFFECT_IMPORT_RE.findall(stripped):
        out.add(a or b)
    for entry in RUNTIME_ENTRY_RE.findall(stripped):
        if entry.startswith("."):
            out.add(entry)
        else:
            out.add("./" + entry)
    return out


def _load_workspace_packages(
    reader: GitTreeReader,
    fs: dict[str, str],
) -> dict[str, tuple[str, dict]]:
    pkg_files = [
        p
        for p in fs
        if p.startswith("packages/") and p.count("/") == 2 and p.endswith("/package.json")
    ]
    if not pkg_files:
        return {}
    reader.load_blobs(fs[p] for p in pkg_files)
    packages: dict[str, tuple[str, dict]] = {}
    for p in pkg_files:
        raw = reader.read_blob(fs[p])
        if not raw:
            continue
        try:
            data = json.loads(raw)
        except ValueError:
            continue
        name = data.get("name")
        if isinstance(name, str) and name:
            packages[name] = (p[: -len("/package.json")], data)
    return packages


def _find_existing_with_ext(fs: dict[str, str], base: str) -> str | None:
    for ext in RESOLVE_EXTS:
        cand = base + ext
        if cand in fs:
            return cand
    return None


def _resolve_import(
    fs: dict[str, str],
    packages: dict[str, tuple[str, dict]],
    src: str,
    specifier: str,
) -> str | None | bool:
    """Return resolved path, None for external npm pkg, or False if unresolved."""
    clean = specifier.split("?", 1)[0].split("#", 1)[0]
    if clean.startswith("."):
        base = posixpath.normpath(posixpath.join(posixpath.dirname(src), clean))
        hit = _find_existing_with_ext(fs, base)
        return hit if hit is not None else False
    if clean.startswith(("app/", "test/")):
        hit = _find_existing_with_ext(fs, "public/" + clean)
        return hit if hit is not None else False

    m = re.match(r"^(@[^/]+/[^/]+|[^/]+)(/.*)?$", clean)
    if m and m.group(1) in packages:
        pkg_dir, pkg_json = packages[m.group(1)]
        sub = "." + (m.group(2) or "")
        exports = pkg_json.get("exports") or {}
        if isinstance(exports, dict):
            for key, val in exports.items():
                rx = "^" + re.escape(key).replace(r"\*", "(.+)") + "$"
                mt = re.match(rx, sub)
                if not mt:
                    continue
                target = (
                    val
                    if isinstance(val, str)
                    else val.get("@grafana-app/source")
                    or val.get("default")
                    or val.get("import")
                    if isinstance(val, dict)
                    else None
                )
                if isinstance(target, dict):
                    target = target.get("default") or target.get("types")
                if isinstance(target, str):
                    for grp in mt.groups():
                        target = target.replace("*", grp)
                    hit = _find_existing_with_ext(
                        fs, posixpath.normpath(pkg_dir + "/" + target)
                    )
                    if hit is not None:
                        return hit
        if sub == ".":
            hit = _find_existing_with_ext(fs, pkg_dir + "/src/index")
            return hit if hit is not None else False
        raw_sub = sub[2:]  # strip leading "./"
        joined = posixpath.normpath(pkg_dir + "/" + raw_sub)
        src_mapped = re.sub(r"/dist/(?:esm|cjs)/", "/src/", joined)
        hit = (
            _find_existing_with_ext(fs, joined)
            or _find_existing_with_ext(fs, pkg_dir + "/src/" + raw_sub)
            or _find_existing_with_ext(fs, src_mapped)
        )
        return hit if hit is not None else False
    return None


def find_product_file_consumers(
    reader: GitTreeReader,
    product_targets: set[str],
    eligible_specs: set[str] | None = None,
) -> tuple[dict[str, set[str]], list[tuple[str, str]]]:
    """Walk TS/JS imports + reexports out of `e2e-playwright/` into product code.

    Modular seam: designed so opus's corrected transitive product-file table
    can replace or augment this function without touching event/cap/summary logic.

    Returns:
      (product_file -> set of spec paths that transitively import it,
       list of (source_file, unresolved_specifier) edges)
    """
    if not product_targets:
        return {}, []
    fs = reader.list_tree(TEST_ROOT, "packages", "public/app", "public/test", "apps")
    if not any(t in fs for t in product_targets):
        return {}, []

    packages = _load_workspace_packages(reader, fs)
    starts = [
        p
        for p in fs
        if p.startswith(TEST_ROOT)
        and p.endswith(SPEC_SUFFIX)
        and (p in eligible_specs if eligible_specs is not None else p not in DEFAULT_NOT_RUN)
    ]

    visited_files: set[str] = set()
    edges_cache: dict[str, set[str]] = {}
    unresolved: list[tuple[str, str]] = []
    product_to_specs: dict[str, set[str]] = collections.defaultdict(set)

    def get_edges(path: str) -> set[str]:
        cached = edges_cache.get(path)
        if cached is not None:
            return cached
        out: set[str] = set()
        if SOURCE_EXT_RE.search(path) and path in fs:
            text = reader.read_blob(fs[path])
            for mod in _extract_js_imports(text):
                res = _resolve_import(fs, packages, path, mod)
                if res is False:
                    unresolved.append((path, mod))
                elif isinstance(res, str):
                    out.add(res)
        edges_cache[path] = out
        return out

    # Pre-warm only files reachable from specs via BFS.
    for spec in starts:
        seen = {spec}
        queue = [spec]
        while queue:
            cur = queue.pop()
            visited_files.add(cur)
            for nxt in get_edges(cur):
                if nxt not in seen:
                    seen.add(nxt)
                    queue.append(nxt)
        for f in seen:
            if f in product_targets:
                product_to_specs[f].add(spec)

    return dict(product_to_specs), unresolved


def classify_must_run_and_full(
    *,
    repo_root: Path,
    base_ref: str,
    head_ref: str,
    changed_files: set[str],
    eligible_specs: set[str],
    head_reader: GitTreeReader,
    base_reader: GitTreeReader,
    product_consumer_fn: Callable[
        [GitTreeReader, set[str], set[str] | None],
        tuple[dict[str, set[str]], list[tuple[str, str]]],
    ] = find_product_file_consumers,
) -> Classification:
    """Classify changed files into mandatory specs and full-suite bypass reasons."""
    result = Classification()

    # 1. Explicit full-suite bypasses (config/runner, selectors, provisioning, conf/*.ini, lockfile).
    result.full_reasons.extend(
        _check_full_bypasses(repo_root, base_ref, head_ref, changed_files)
    )
    if result.full_reasons:
        return result

    test_files = {
        f for f in changed_files if f.startswith(TEST_ROOT) and not is_ignored(f)
    }
    product_files = {
        f for f in changed_files if not f.startswith(TEST_ROOT) and not is_ignored(f)
    }

    # 2. Changed spec files.
    changed_specs = {f for f in test_files if is_spec_file(f)}
    for spec in sorted(changed_specs):
        if SETUP_SPEC_RE.match(spec):
            cujs = {
                s
                for s in eligible_specs
                if s.startswith("e2e-playwright/dashboard-cujs/")
            }
            result.must_run |= cujs
            result.notes.append(f"cujs setup/teardown changed: {spec}")
        elif spec in eligible_specs:
            result.must_run.add(spec)

    # 3. Changed test-tree helpers, page objects, fixtures, data files, plugins.
    helpers = {f for f in test_files if not is_spec_file(f)}
    if helpers:
        head_consumers = _find_test_tree_consumers(head_reader, helpers)
        base_consumers = _find_test_tree_consumers(base_reader, helpers)
        for h in sorted(helpers):
            readers = head_consumers.get(h, set()) | base_consumers.get(h, set())
            if not readers:
                result.full_reasons.append(f"unknown-test-tree-file: {h}")
                continue
            if any(SETUP_SPEC_RE.match(r) for r in readers):
                result.must_run |= {
                    s
                    for s in eligible_specs
                    if s.startswith("e2e-playwright/dashboard-cujs/")
                }
                result.notes.append(f"helper read by cujs setup/teardown: {h}")
            valid_readers = {r for r in readers if r in eligible_specs}
            result.must_run |= valid_readers

    if result.full_reasons:
        return result

    # 4. Product files imported/reexported out of the test tree (HEAD & base).
    if product_files:
        for label, reader in (("HEAD", head_reader), ("base", base_reader)):
            prod_map, unresolved = product_consumer_fn(
                reader, product_files, eligible_specs
            )
            if unresolved:
                first_src, first_mod = unresolved[0]
                result.full_reasons.append(
                    f"unresolved-product-import ({label}): {first_src} -> {first_mod}"
                )
                return result
            for prod_file, specs in prod_map.items():
                valid_specs = {s for s in specs if s in eligible_specs}
                if valid_specs:
                    result.must_run |= valid_specs
                    result.notes.append(
                        f"product-import ({label}): {prod_file} -> {len(valid_specs)} spec(s)"
                    )

    return result


def load_spec_order(path: Path) -> list[str]:
    if not path.is_file():
        raise SelectorError(f"spec_order.json not found: {path}")
    try:
        data = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, ValueError) as exc:
        raise SelectorError(f"failed to parse spec_order.json ({path}): {exc}") from exc
    if not isinstance(data, list) or not all(isinstance(x, str) for x in data):
        raise SelectorError("spec_order.json must be a JSON array of strings")
    return [normalize_path(x) for x in data if normalize_path(x)]


def load_trace_map(path: Path) -> TraceMap | None:
    """Load compact spec->source trace map for Rule B shadow comparison.

    Missing or corrupt files return None so default selection is never blocked.
    """
    if not path.is_file():
        return None
    try:
        raw = json.loads(path.read_text(encoding="utf-8"))
        if not isinstance(raw, dict):
            return None
        specs_raw = raw.get("specs")
        groups_raw = raw.get("groups")
        if not isinstance(specs_raw, list) or not isinstance(groups_raw, list):
            return None

        specs = tuple(str(s) for s in specs_raw)
        partial_raw = raw.get("partial_specs")
        if partial_raw is None:
            raise TypeError("partial_specs must be a list")
        partial_specs = frozenset(str(s) for s in partial_raw)
        none_raw = raw.get("none_specs", ())
        if not isinstance(none_raw, list):
            raise TypeError("none_specs must be a list")
        none_specs = frozenset(str(s) for s in none_raw)
        complete_specs = frozenset(s for s in specs if s not in partial_specs)

        file_to_loaders: dict[str, frozenset[str]] = {}
        for entry in groups_raw:
            if not isinstance(entry, list) or len(entry) != 2:
                continue
            hex_mask, files = entry
            if not isinstance(hex_mask, str) or not isinstance(files, list):
                continue
            try:
                mask = int(hex_mask, 16)
            except ValueError:
                continue
            loaders = frozenset(
                specs[i] for i in range(len(specs)) if (mask & (1 << i)) != 0
            )
            if not loaders:
                continue
            for fpath in files:
                if isinstance(fpath, str):
                    file_to_loaders[fpath] = loaders

        no_loader_raw = raw.get("no_loader_files", ())
        if not isinstance(no_loader_raw, list):
            raise TypeError("no_loader_files must be a list")
        no_loader_files = frozenset(
            str(p) for p in no_loader_raw if isinstance(p, str)
        )
        durations_raw = raw.get("durations_s", {})
        if not isinstance(durations_raw, dict):
            raise TypeError("durations_s must be an object")
        durations_s = {
            str(k): float(v)
            for k, v in durations_raw.items()
            if isinstance(k, str) and isinstance(v, (int, float))
        }
        return TraceMap(
            frontend_build_key=str(raw.get("frontend_build_key") or ""),
            specs=specs,
            complete_specs=complete_specs,
            partial_specs=partial_specs,
            none_specs=none_specs,
            file_to_loaders=file_to_loaders,
            no_loader_files=no_loader_files,
            durations_s=durations_s,
        )
    except Exception as exc:
        sys.stderr.write(
            f"select_e2e_specs.py: warning: shadow trace map ignored ({path}): {exc}\n"
        )
        return None


def resolve_active_pinned_skips(
    repo_root: Path,
    head_sha: str,
    head_test_tree: dict[str, str],
    pinned_skips: dict[str, str] | None,
) -> frozenset[str]:
    """Return pinned specs whose exact file SHA-256 at HEAD matches."""
    if not pinned_skips:
        return frozenset()
    active: set[str] = set()
    env = {**os.environ, "GIT_NO_LAZY_FETCH": "1"}
    for spec, expected_sha256 in pinned_skips.items():
        oid = head_test_tree.get(spec)
        if not oid:
            continue
        proc = subprocess.run(
            ["git", "-C", str(repo_root), "cat-file", "blob", oid],
            capture_output=True,
            env=env,
        )
        if proc.returncode != 0:
            sys.stderr.write(
                f"select_e2e_specs.py: note: pinned skip blob absent locally for {spec}; keeping eligible\n"
            )
            continue
        actual = hashlib.sha256(proc.stdout).hexdigest()
        if actual == expected_sha256:
            active.add(spec)
    return frozenset(active)


def _estimate_duration_s(specs: Iterable[str], durations_s: dict[str, float]) -> tuple[float, int]:
    total = 0.0
    missing = 0
    for s in specs:
        d = durations_s.get(s)
        if d is None:
            missing += 1
        else:
            total += d
    return round(total, 1), missing


def _greedy_cover_candidates(
    uncovered_sets: list[set[str]],
    max_add: int,
    rank: dict[str, int],
) -> list[str]:
    remaining = [s for s in uncovered_sets if s]
    chosen: list[str] = []
    while remaining and len(chosen) < max_add:
        universe = set().union(*remaining)
        if not universe:
            break
        best = max(
            universe,
            key=lambda q: (
                sum(1 for s in remaining if q in s),
                -rank.get(q, 9999),
                q,
            ),
        )
        chosen.append(best)
        remaining = [s for s in remaining if best not in s]
    return chosen


def compute_rule_b_shadow(
    changed_files: set[str],
    mandatory: list[str],
    discretionary: list[str],
    omitted: list[str],
    eligible_specs: set[str],
    trace_map: TraceMap,
    *,
    cap: int = DEFAULT_CAP,
    max_add: int = 5,
    pinned_skips: frozenset[str] = frozenset(),
) -> ShadowComparison | None:
    """Compute Board 302 Step 4 Rule B shadow list without altering selection.

    Trace states:
    - `complete`: may be added and may be evicted if removal loses no known file.
    - `partial`: may count as a known loader, NEVER evicted, never added.
    - `none`: unknown, NEVER evicted, never added.
    """
    frontend_changed = sorted(
        p
        for p in changed_files
        if p.startswith(("public/app/", "packages/"))
        and re.search(r"\.[tj]sx?$", p)
        and not is_ignored(p)
    )
    no_traced_loader = sorted(
        p for p in frontend_changed if p in trace_map.no_loader_files
    )
    loadable: dict[str, frozenset[str]] = {}
    for p in frontend_changed:
        loaders = trace_map.file_to_loaders.get(p)
        if not loaders:
            continue
        eligible_loaders = loaders & eligible_specs
        if eligible_loaders:
            loadable[p] = eligible_loaders

    if not loadable and not no_traced_loader:
        return None

    man_set = set(mandatory)
    cur = list(discretionary)
    base_list = list(discretionary)

    # Order for tie-breaking mirrors replay swap.py: today's picks first, then omitted.
    order = base_list + [o for o in omitted if o not in base_list]
    rank = {q: i for i, q in enumerate(order)}

    # Only `complete`-traced eligible non-pinned specs are candidates to add.
    addable_pool = (
        eligible_specs & trace_map.complete_specs
    ) - man_set - pinned_skips

    def covered_files(picks: Iterable[str]) -> set[str]:
        active = man_set | set(picks)
        return {p for p, loaders in loadable.items() if loaders & active}

    base_cov = covered_files(base_list)
    uncovered_sets = [
        set(loaders & addable_pool)
        for p, loaders in loadable.items()
        if p not in base_cov
    ]
    candidates = [
        q
        for q in _greedy_cover_candidates(uncovered_sets, max_add, rank)
        if q not in base_list
    ]

    added: list[str] = []
    displaced: list[str] = []
    no_safe_swap = 0

    for q in candidates:
        if len(cur) >= cap:
            keep = covered_files(cur + [q])
            victim = next(
                (
                    d
                    for d in reversed(cur)
                    if d not in added
                    and d in trace_map.complete_specs
                    and covered_files([c for c in cur if c != d] + [q]) == keep
                ),
                None,
            )
            if victim is None:
                no_safe_swap += 1
                continue
            cur.remove(victim)
            displaced.append(victim)
        cur.append(q)
        added.append(q)

    rule_b_cov = covered_files(cur)
    today_est_s, today_missing = _estimate_duration_s(base_list, trace_map.durations_s)
    rule_b_est_s, rule_b_missing = _estimate_duration_s(cur, trace_map.durations_s)

    return ShadowComparison(
        today_discretionary=base_list,
        rule_b_discretionary=cur,
        today_est_s=today_est_s,
        rule_b_est_s=rule_b_est_s,
        today_missing_dur=today_missing,
        rule_b_missing_dur=rule_b_missing,
        added=added,
        displaced=displaced,
        gained_files=sorted(rule_b_cov - base_cov),
        lost_files=sorted(base_cov - rule_b_cov),
        no_traced_loader_files=no_traced_loader,
        no_safe_swap_count=no_safe_swap,
        loadable_file_count=len(loadable),
        baseline_covered_count=len(base_cov),
        rule_b_covered_count=len(rule_b_cov),
        changed=set(cur) != set(base_list),
    )


def has_unmatched_product_file(changed_files: set[str], areas: list[dict]) -> bool:
    """Return True if any non-ignored file outside `e2e-playwright/` matches no area."""
    for path in sorted(changed_files):
        if is_ignored(path) or path.startswith(TEST_ROOT):
            continue
        if not any(matches_any(area.get("match") or [], path) for area in areas):
            return True
    return False


def pick_discretionary(
    changed_files: set[str],
    areas: list[dict],
    spec_order: list[str],
    eligible_specs: set[str],
    must_run: set[str],
    *,
    capped: bool,
    cap: int = DEFAULT_CAP,
    pinned_skips: frozenset[str] = frozenset(),
) -> list[str]:
    """Round-robin across matched `e2eAreas`; top up from `spec_order` only for shared code.

    `pinned_skips` are excluded ONLY from discretionary queues and shared top-up.
    """
    rank = {spec: idx for idx, spec in enumerate(spec_order)}
    default_rank = len(spec_order)
    discretionary_pool = eligible_specs - must_run - pinned_skips

    matched_suites: list[str] = []
    unmatched_product = has_unmatched_product_file(changed_files, areas)
    for path in sorted(changed_files):
        if is_ignored(path):
            continue
        for area in areas:
            patterns = area.get("match") or []
            suites = area.get("suites") or []
            if matches_any(patterns, path):
                for suite in suites:
                    if suite not in matched_suites:
                        matched_suites.append(suite)

    if not capped and unmatched_product:
        return sorted(
            discretionary_pool,
            key=lambda s: (rank.get(s, default_rank), s),
        )

    queues: list[list[str]] = []
    for suite in matched_suites:
        prefix = f"{TEST_ROOT}{suite}/"
        suite_specs = [
            s
            for s in discretionary_pool
            if s.startswith(prefix)
        ]
        suite_specs.sort(key=lambda s: (rank.get(s, default_rank), s))
        if suite_specs:
            queues.append(suite_specs)

    if not capped:
        out_set: set[str] = set()
        for q in queues:
            out_set.update(q)
        return sorted(out_set, key=lambda s: (rank.get(s, default_rank), s))

    picked: list[str] = []
    seen: set[str] = set()
    while len(picked) < cap and any(queues):
        for q in queues:
            while q and q[0] in seen:
                q.pop(0)
            if q and len(picked) < cap:
                item = q.pop(0)
                picked.append(item)
                seen.add(item)

    if unmatched_product and len(picked) < cap:
        for spec in spec_order:
            if len(picked) >= cap:
                break
            if spec in discretionary_pool and spec not in seen:
                picked.append(spec)
                seen.add(spec)
    return picked


def _fmt_est_time(est_s: float, missing: int) -> str:
    suffix = f" ({missing} without timing)" if missing else ""
    return f"{est_s:.1f}s{suffix}"


def format_step_summary(result: SelectionResult) -> str:
    lines = [
        "### Grafana E2E Browser Spec Selection",
        "",
        f"- **Head SHA:** `{result.head_sha}`",
        f"- **Base ref:** `{result.base_ref}`",
        f"- **Event:** `{result.event.event_name}` (action: `{result.event.action}`)",
        f"- **Label decision:** {result.event.label_decision}",
        f"- **Selected:** {len(result.selected)} spec(s) "
        f"({len(result.mandatory)} mandatory, {len(result.discretionary)} discretionary)",
        f"- **Omitted:** {len(result.omitted)} spec(s)",
    ]
    if result.skipped_by_grafana:
        lines.append(
            f"- **Skipped by Grafana:** {len(result.skipped_by_grafana)} spec(s)"
        )
    if result.bypass_reasons:
        lines.append(f"- **Bypass reason:** {'; '.join(result.bypass_reasons)}")
    if result.notes:
        lines.append("- **Notes:** " + "; ".join(result.notes))
    lines.append("")
    if result.mandatory:
        lines.append(f"<details><summary>Mandatory specs ({len(result.mandatory)})</summary>\n")
        for s in result.mandatory:
            lines.append(f"- `{s}`")
        lines.append("\n</details>\n")
    if result.discretionary:
        lines.append(f"<details><summary>Discretionary specs ({len(result.discretionary)})</summary>\n")
        for s in result.discretionary:
            lines.append(f"- `{s}`")
        lines.append("\n</details>\n")
    if result.skipped_by_grafana:
        lines.append(
            f"<details><summary>Skipped by Grafana ({len(result.skipped_by_grafana)})</summary>\n"
        )
        for s in result.skipped_by_grafana:
            lines.append(f"- `{s}` (skipped by Grafana; pinned hash matched)")
        lines.append("\n</details>\n")
    if result.omitted:
        lines.append(f"<details><summary>Omitted specs ({len(result.omitted)})</summary>\n")
        for s in result.omitted:
            lines.append(f"- `{s}`")
        lines.append("\n</details>\n")
    if result.shadow is not None:
        sh = result.shadow
        lines.append("#### Step 4 Rule B Shadow Comparison (default selection unchanged)")
        lines.append("")
        lines.append(
            f"- **Today's discretionary:** {len(sh.today_discretionary)} spec(s), "
            f"est. test time {_fmt_est_time(sh.today_est_s, sh.today_missing_dur)}"
        )
        lines.append(
            f"- **Rule B discretionary:** {len(sh.rule_b_discretionary)} spec(s), "
            f"est. test time {_fmt_est_time(sh.rule_b_est_s, sh.rule_b_missing_dur)}"
        )
        lines.append(
            f"- **Loadable on-demand files covered:** "
            f"{sh.baseline_covered_count} -> {sh.rule_b_covered_count} of {sh.loadable_file_count}"
        )
        if sh.added:
            lines.append("- **Added by Rule B:** " + ", ".join(f"`{s}`" for s in sh.added))
        if sh.displaced:
            lines.append("- **Displaced by Rule B:** " + ", ".join(f"`{s}`" for s in sh.displaced))
        if sh.gained_files:
            lines.append("- **Newly covered files:** " + ", ".join(f"`{p}`" for p in sh.gained_files))
        if sh.lost_files:
            lines.append("- **Lost files:** " + ", ".join(f"`{p}`" for p in sh.lost_files))
        if sh.no_safe_swap_count:
            lines.append(
                f"- **Candidates skipped (no safe eviction):** {sh.no_safe_swap_count}"
            )
        if sh.no_traced_loader_files:
            lines.append(
                "- **Changed files (no traced browser test loads these files):** "
                + ", ".join(f"`{p}`" for p in sh.no_traced_loader_files)
            )
        lines.append("")
        lines.append(
            f"<details><summary>Shadow lists: today ({len(sh.today_discretionary)}) vs "
            f"Rule B ({len(sh.rule_b_discretionary)})</summary>\n"
        )
        lines.append("**Today:**")
        for s in sh.today_discretionary:
            lines.append(f"- `{s}`")
        lines.append("")
        lines.append("**Rule B:**")
        for s in sh.rule_b_discretionary:
            lines.append(f"- `{s}`")
        lines.append("\n</details>\n")
    return "\n".join(lines) + "\n"


def format_roster_json(
    result: SelectionResult,
    env: dict[str, str] | None = None,
) -> dict:
    environ = os.environ if env is None else env
    run_id = (environ.get("GITHUB_RUN_ID") or "").strip() or None
    run_attempt = (environ.get("GITHUB_RUN_ATTEMPT") or "").strip() or None
    out = {
        "event_name": result.event.event_name,
        "event_action": result.event.action,
        "pr_number": result.event.pr_number,
        "tested_sha": result.head_sha,
        "pr_head_sha": result.event.pr_head_sha,
        "base_ref": result.base_ref,
        "run_id": run_id,
        "run_attempt": run_attempt,
        "label_full": result.event.force_full,
        "capped": result.event.capped and not result.event.force_full and not result.bypass_reasons,
        "bypass_reason": "; ".join(result.bypass_reasons) if result.bypass_reasons else None,
        "mandatory": sorted(result.mandatory),
        "discretionary": sorted(result.discretionary),
        "selected": sorted(result.selected),
        "skipped_by_grafana": sorted(result.skipped_by_grafana),
        "omitted": sorted(result.omitted),
    }
    if result.shadow is not None:
        sh = result.shadow
        out["shadow"] = {
            "today_discretionary": sh.today_discretionary,
            "rule_b_discretionary": sh.rule_b_discretionary,
            "today_est_s": sh.today_est_s,
            "rule_b_est_s": sh.rule_b_est_s,
            "added": sh.added,
            "displaced": sh.displaced,
            "gained_files": sh.gained_files,
            "lost_files": sh.lost_files,
            "no_traced_loader_files": sh.no_traced_loader_files,
            "loadable_file_count": sh.loadable_file_count,
            "baseline_covered_count": sh.baseline_covered_count,
            "rule_b_covered_count": sh.rule_b_covered_count,
            "changed": sh.changed,
        }
    return out


def write_roster_json(
    result: SelectionResult,
    repo_root: Path,
    env: dict[str, str] | None = None,
) -> None:
    environ = os.environ if env is None else env
    raw_path = (environ.get("ENACT_E2E_ROSTER_PATH") or "").strip()
    roster_path = Path(raw_path) if raw_path else repo_root / DEFAULT_ROSTER_REL
    try:
        roster_path.parent.mkdir(parents=True, exist_ok=True)
        roster_path.write_text(
            json.dumps(format_roster_json(result, env=environ), indent=2) + "\n",
            encoding="utf-8",
        )
    except OSError as exc:
        sys.stderr.write(
            f"select_e2e_specs.py: warning: failed to write roster JSON ({roster_path}): {exc}\n"
        )


def format_stderr_summary(result: SelectionResult) -> str:
    is_capped = (
        result.event.capped
        and not result.event.force_full
        and not result.bypass_reasons
    )
    omitted_part = f"omitted={len(result.omitted)}"
    if is_capped and result.event.event_name == "local" and result.omitted:
        omitted_part += " (set ENACT_E2E_FULL=1 for full suite)"
    skipped_part = (
        f" skipped_by_grafana={len(result.skipped_by_grafana)}"
        if result.skipped_by_grafana
        else ""
    )
    shadow_part = ""
    if result.shadow is not None:
        sh = result.shadow
        shadow_part = (
            f" shadow_rule_b_changed={sh.changed}"
            f" (+{len(sh.added)}/-{len(sh.displaced)})"
        )
    return (
        f"[e2e-select] selected={len(result.selected)} "
        f"(mandatory={len(result.mandatory)}, discretionary={len(result.discretionary)}) "
        f"{omitted_part}{skipped_part} capped={is_capped}{shadow_part}\n"
    )


def write_step_summary(result: SelectionResult, env: dict[str, str] | None = None) -> None:
    environ = os.environ if env is None else env
    summary_path = (environ.get("GITHUB_STEP_SUMMARY") or "").strip()
    if not summary_path:
        return
    try:
        with open(summary_path, "a", encoding="utf-8") as fh:
            fh.write(format_step_summary(result))
    except OSError as exc:
        sys.stderr.write(
            f"select_e2e_specs.py: warning: failed to write GITHUB_STEP_SUMMARY: {exc}\n"
        )


def select_specs(
    repo_root: Path,
    changed_args: Iterable[str],
    *,
    base_ref: str,
    head_ref: str = "HEAD",
    areas: list[dict],
    spec_order: list[str],
    cap: int = DEFAULT_CAP,
    not_run: frozenset[str] = DEFAULT_NOT_RUN,
    pinned_skips: dict[str, str] | None = None,
    trace_map: TraceMap | None = None,
    env: dict[str, str] | None = None,
    product_consumer_fn: Callable[
        [GitTreeReader, set[str], set[str] | None],
        tuple[dict[str, set[str]], list[tuple[str, str]]],
    ] = find_product_file_consumers,
) -> SelectionResult:
    effective_pinned = DEFAULT_PINNED_SKIP_SPECS if pinned_skips is None else pinned_skips
    event = read_event_decision(env=env)
    head_sha = git_rev_parse(repo_root, head_ref)
    base_sha = git_rev_parse(repo_root, base_ref) if base_ref.strip() else ""
    changed_files, _deleted = collect_changed_files(
        repo_root, base_sha, head_sha, changed_args
    )

    with GitTreeReader(repo_root, head_sha) as head_reader, GitTreeReader(
        repo_root, base_sha
    ) as base_reader:
        head_test_tree = head_reader.list_tree(TEST_ROOT)
        eligible_specs = {
            p
            for p in head_test_tree
            if is_spec_file(p) and p not in not_run
        }
        if not eligible_specs:
            raise SelectorError("no eligible specs discovered under e2e-playwright/")

        if event.force_full:
            selected = sorted(eligible_specs)
            return SelectionResult(
                event=event,
                head_sha=head_sha,
                base_ref=base_sha,
                mandatory=selected,
                discretionary=[],
                selected=selected,
                omitted=[],
                bypass_reasons=[event.label_decision],
                notes=[],
            )

        classification = classify_must_run_and_full(
            repo_root=repo_root,
            base_ref=base_sha,
            head_ref=head_sha,
            changed_files=changed_files,
            eligible_specs=eligible_specs,
            head_reader=head_reader,
            base_reader=base_reader,
            product_consumer_fn=product_consumer_fn,
        )

    if classification.full_reasons:
        selected = sorted(eligible_specs)
        return SelectionResult(
            event=event,
            head_sha=head_sha,
            base_ref=base_sha,
            mandatory=selected,
            discretionary=[],
            selected=selected,
            omitted=[],
            bypass_reasons=classification.full_reasons,
            notes=classification.notes,
        )

    if not event.capped and has_unmatched_product_file(changed_files, areas):
        selected = sorted(eligible_specs)
        return SelectionResult(
            event=event,
            head_sha=head_sha,
            base_ref=base_sha,
            mandatory=selected,
            discretionary=[],
            selected=selected,
            omitted=[],
            bypass_reasons=["shared-code-outside-areas (non-pull_request)"],
            notes=classification.notes,
        )

    active_skips = resolve_active_pinned_skips(
        repo_root, head_sha, head_test_tree, effective_pinned
    )
    mandatory = sorted(classification.must_run & eligible_specs)
    discretionary = pick_discretionary(
        changed_files,
        areas,
        spec_order,
        eligible_specs,
        set(mandatory),
        capped=event.capped,
        cap=cap,
        pinned_skips=active_skips,
    )
    selected_set = set(mandatory) | set(discretionary)
    selected = sorted(selected_set)
    skipped_by_grafana = sorted((active_skips & eligible_specs) - selected_set)
    omitted = sorted(eligible_specs - selected_set - set(skipped_by_grafana))

    shadow: ShadowComparison | None = None
    if trace_map is not None and event.capped:
        try:
            shadow = compute_rule_b_shadow(
                changed_files,
                mandatory,
                discretionary,
                omitted,
                eligible_specs,
                trace_map,
                cap=cap,
                pinned_skips=active_skips,
            )
        except Exception as exc:
            sys.stderr.write(
                f"select_e2e_specs.py: warning: shadow trace map ignored: {exc}\n"
            )
            shadow = None

    return SelectionResult(
        event=event,
        head_sha=head_sha,
        base_ref=base_sha,
        mandatory=mandatory,
        discretionary=discretionary,
        selected=selected,
        omitted=omitted,
        bypass_reasons=[],
        notes=classification.notes,
        skipped_by_grafana=skipped_by_grafana,
        shadow=shadow,
    )


def parse_areas_arg(raw: str) -> list[dict]:
    if not raw.strip():
        raise SelectorError("missing --areas-json")
    try:
        data = json.loads(raw)
    except ValueError as exc:
        raise SelectorError(f"invalid --areas-json: {exc}") from exc
    if not isinstance(data, list):
        raise SelectorError("--areas-json must be a JSON array")
    return data


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--repo-root", default="", help="Repository root")
    parser.add_argument("--base", default="", help="Git base ref/SHA ({diff_base})")
    parser.add_argument("--head", default="HEAD", help="Git head ref/SHA")
    parser.add_argument("--areas-json", default="", help="JSON array of {match, suites}")
    parser.add_argument("--spec-order", default="", help="Path to spec_order.json")
    parser.add_argument("--trace-map", default="", help="Path to trace_map.json (shadow)")
    parser.add_argument("--cap", type=int, default=DEFAULT_CAP, help="Discretionary spec cap")
    parser.add_argument("changed_files", nargs="*", help="Changed paths ({changed_files})")
    args = parser.parse_args(argv)

    repo_root = (
        Path(args.repo_root).resolve()
        if args.repo_root
        else Path(__file__).resolve().parents[2]
    )
    spec_order_path = (
        Path(args.spec_order)
        if args.spec_order
        else repo_root / DEFAULT_SPEC_ORDER_REL
    )
    trace_map_path = (
        Path(args.trace_map)
        if args.trace_map
        else repo_root / DEFAULT_TRACE_MAP_REL
    )

    try:
        areas = parse_areas_arg(args.areas_json)
        spec_order = load_spec_order(spec_order_path)
        try:
            trace_map = load_trace_map(trace_map_path)
        except Exception as exc:
            sys.stderr.write(
                f"select_e2e_specs.py: warning: shadow trace map ignored ({trace_map_path}): {exc}\n"
            )
            trace_map = None
        result = select_specs(
            repo_root,
            args.changed_files,
            base_ref=args.base,
            head_ref=args.head,
            areas=areas,
            spec_order=spec_order,
            cap=args.cap,
            trace_map=trace_map,
        )
    except Exception as exc:
        sys.stderr.write(f"select_e2e_specs.py: fail-closed -> full suite: {exc}\n")
        return 1

    write_step_summary(result)
    write_roster_json(result, repo_root)
    sys.stderr.write(format_stderr_summary(result))
    sys.stdout.write(json.dumps({"status": "selected", "targets": result.selected}) + "\n")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
