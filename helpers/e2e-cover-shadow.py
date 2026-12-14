#!/usr/bin/env python3
"""Lever 1 E2E Coverage TIA — Shadow Map Builder & Fail-Closed Evaluator.

Implements the soundness contract in impl/e2e-coverage-tia.md:
- Boot coverage set unioned into every spec (and promoted to shared spine).
- Background goroutine promotion: any file observed in >80% of recorded specs
  is promoted to shared_spine_files (forces full_component).
- Always-full spine glob patterns (bootstrap, routing, migrations, build roots,
  E2E harness/lifecycle).
- Unknown-means-all: any changed Go file absent from the recorded universe
  forces full_component.
- Union with static rules: dynamic selection never overrides static selections.
- Recall audit: reports recall_misses against actual failed specs.
"""

from __future__ import annotations

import argparse
import fnmatch
import json
import sys
from collections import Counter
from pathlib import Path
from typing import Any

MODULE_PREFIX = "github.com/grafana/grafana/"

ALWAYS_FULL_SPINE_GLOBS = (
    "go.mod",
    "go.sum",
    "go.work",
    "go.work.sum",
    "Makefile",
    "Dockerfile",
    "Dockerfile.*",
    "pkg/cmd/*",
    "pkg/cmd/**",
    "pkg/server/*",
    "pkg/server/**",
    "pkg/middleware/*",
    "pkg/middleware/**",
    "pkg/api/routing/*",
    "pkg/api/routing/**",
    "pkg/setting/*",
    "pkg/setting/**",
    "pkg/services/featuremgmt/*",
    "pkg/services/featuremgmt/**",
    "pkg/services/sqlstore/migrations/*",
    "pkg/services/sqlstore/migrations/**",
    "playwright.config.ts",
    "helpers/playwright.sh",
    "helpers/e2e-build*.sh",
    "e2e-playwright/**/global-setup.spec.ts",
    "e2e-playwright/**/global-teardown.spec.ts",
    "e2e-playwright/fixtures/**",
)


def parse_covdata_textfmt(text: str, module_prefix: str = MODULE_PREFIX) -> list[str]:
    """Extract sorted repo-relative file paths with count > 0 from `covdata textfmt`."""
    files: set[str] = set()
    for raw_line in text.splitlines():
        line = raw_line.strip()
        if not line or line.startswith("mode:"):
            continue
        # Format: <file>:<startLine>.<startCol>,<endLine>.<endCol> <numStmt> <count>
        parts = line.rsplit(" ", 2)
        if len(parts) != 3:
            continue
        loc, _stmts, count_str = parts
        try:
            if int(count_str) <= 0:
                continue
        except ValueError:
            continue
        file_path = loc.split(":", 1)[0]
        if file_path.startswith(module_prefix):
            file_path = file_path[len(module_prefix) :]
        files.add(file_path)
    return sorted(files)


def matches_any_glob(path: str, patterns: tuple[str, ...]) -> bool:
    norm = path.lstrip("./")
    for pat in patterns:
        if fnmatch.fnmatch(norm, pat):
            return True
        # Handle ** matching nested directories cleanly
        if "**" in pat:
            prefix = pat.split("**", 1)[0]
            suffix = pat.split("**", 1)[1].lstrip("/")
            if norm.startswith(prefix) and (not suffix or fnmatch.fnmatch(norm, "*" + suffix)):
                return True
    return False


def build_shadow_map(
    *,
    source_revision: str,
    coverpkg: str,
    boot_files: list[str],
    spec_records: dict[str, dict[str, Any]],
    background_threshold: float = 0.80,
) -> dict[str, Any]:
    """Assemble versioned shadow reach map with boot-set union and >80% spine promotion."""
    boot_set = set(boot_files)
    n_specs = len(spec_records)
    file_spec_counts: Counter[str] = Counter()
    all_known_go_files: set[str] = set(boot_set)

    normalized_specs: dict[str, dict[str, Any]] = {}
    for spec_id, rec in sorted(spec_records.items()):
        go_files = sorted(set(rec.get("go_files", [])) | boot_set)
        js_files = sorted(set(rec.get("js_files", [])))
        for f in go_files:
            file_spec_counts[f] += 1
            all_known_go_files.add(f)
        normalized_specs[spec_id] = {
            "go_files": go_files,
            "js_files": js_files,
            "duration_s": rec.get("duration_s", 0),
            "status": rec.get("status", "ok"),
        }

    shared_spine: set[str] = set(boot_set)
    if n_specs > 0:
        for f, count in file_spec_counts.items():
            if (count / n_specs) > background_threshold:
                shared_spine.add(f)

    # Reverse index: non-spine file -> specs that executed it
    file_to_specs: dict[str, list[str]] = {}
    for spec_id, rec in normalized_specs.items():
        for f in rec["go_files"] + rec["js_files"]:
            if f in shared_spine:
                continue
            file_to_specs.setdefault(f, []).append(spec_id)
    for f in file_to_specs:
        file_to_specs[f].sort()

    return {
        "schema_version": 1,
        "source_revision": source_revision,
        "coverpkg": coverpkg,
        "background_threshold": background_threshold,
        "spec_count": n_specs,
        "boot_files": sorted(boot_set),
        "shared_spine_files": sorted(shared_spine),
        "known_go_files": sorted(all_known_go_files),
        "file_to_specs": dict(sorted(file_to_specs.items())),
        "specs": normalized_specs,
    }


def evaluate_shadow_selection(
    shadow_map: dict[str, Any],
    diff_files: list[str],
    static_selected: list[str] | None = None,
    actual_failed: list[str] | None = None,
) -> dict[str, Any]:
    """Compute fail-closed shadow selection and recall audit against actual failures."""
    all_specs = sorted(shadow_map.get("specs", {}).keys())
    shared_spine = set(shadow_map.get("shared_spine_files", []))
    known_go = set(shadow_map.get("known_go_files", []))
    file_to_specs: dict[str, list[str]] = shadow_map.get("file_to_specs", {})

    static_set = set(static_selected or [])
    failed_set = set(actual_failed or [])

    full_reasons: list[str] = []
    dynamic_selected: set[str] = set()

    for raw in diff_files:
        f = raw.lstrip("./")
        if matches_any_glob(f, ALWAYS_FULL_SPINE_GLOBS):
            full_reasons.append(f"always_full_spine:{f}")
            continue
        if f in shared_spine:
            full_reasons.append(f"shared_spine:{f}")
            continue
        if f in file_to_specs:
            dynamic_selected.update(file_to_specs[f])
            continue
        if f.endswith(".go") and f not in known_go:
            full_reasons.append(f"unknown_go_file:{f}")
            continue
        # Non-code / unmapped frontend asset without static mapping: fail-closed if no static rule
        if not static_set and not f.endswith((".md", ".txt")):
            full_reasons.append(f"unmapped_non_go:{f}")

    if full_reasons:
        would_select = list(all_specs)
        mode = "full_component"
    else:
        would_select = sorted((dynamic_selected | static_set) & set(all_specs)) if all_specs else sorted(dynamic_selected | static_set)
        mode = "pruned"

    would_select_set = set(would_select)
    recall_misses = sorted(failed_set - would_select_set)
    pruned_count = max(0, len(all_specs) - len(would_select))
    would_prune_pct = round((pruned_count / len(all_specs)) * 100.0, 1) if all_specs else 0.0

    return {
        "mode": mode,
        "full_reasons": full_reasons,
        "total_specs": len(all_specs),
        "would_select_count": len(would_select),
        "would_prune_pct": would_prune_pct,
        "would_select": would_select,
        "recall_misses": recall_misses,
        "recall_ok": len(recall_misses) == 0,
    }


def cmd_parse(args: argparse.Namespace) -> int:
    text = Path(args.input).read_text(encoding="utf-8") if args.input != "-" else sys.stdin.read()
    files = parse_covdata_textfmt(text, args.module_prefix)
    print(json.dumps(files))
    return 0


def cmd_merge(args: argparse.Namespace) -> int:
    boot_files = json.loads(Path(args.boot_json).read_text(encoding="utf-8")) if args.boot_json else []
    spec_records: dict[str, dict[str, Any]] = {}
    for p in args.spec_json:
        rec = json.loads(Path(p).read_text(encoding="utf-8"))
        spec_records[rec["spec_id"]] = rec
    out = build_shadow_map(
        source_revision=args.revision,
        coverpkg=args.coverpkg,
        boot_files=boot_files,
        spec_records=spec_records,
        background_threshold=args.background_threshold,
    )
    Path(args.output).write_text(json.dumps(out, indent=2) + "\n", encoding="utf-8")
    print(
        f"[e2e-cover-shadow] wrote {args.output}: specs={out['spec_count']} "
        f"boot={len(out['boot_files'])} shared_spine={len(out['shared_spine_files'])} "
        f"known_go={len(out['known_go_files'])} indexed_files={len(out['file_to_specs'])}",
        file=sys.stderr,
    )
    return 0


def cmd_evaluate(args: argparse.Namespace) -> int:
    shadow_map = json.loads(Path(args.map).read_text(encoding="utf-8"))
    res = evaluate_shadow_selection(
        shadow_map,
        diff_files=args.diff_file or [],
        static_selected=args.static_selected or [],
        actual_failed=args.actual_failed or [],
    )
    print(json.dumps(res, indent=2))
    return 0 if res["recall_ok"] else 2


def main() -> int:
    ap = argparse.ArgumentParser(description="Lever 1 E2E Coverage TIA shadow builder & evaluator")
    sub = ap.add_subparsers(dest="cmd", required=True)

    p_parse = sub.add_parser("parse", help="Parse `go tool covdata textfmt` into JSON file list")
    p_parse.add_argument("--input", default="-")
    p_parse.add_argument("--module-prefix", default=MODULE_PREFIX)
    p_parse.set_defaults(func=cmd_parse)

    p_merge = sub.add_parser("merge", help="Merge boot + per-spec records into shadow map JSON")
    p_merge.add_argument("--revision", required=True)
    p_merge.add_argument("--coverpkg", default="./pkg/...,./apps/...")
    p_merge.add_argument("--boot-json", default="")
    p_merge.add_argument("--background-threshold", type=float, default=0.80)
    p_merge.add_argument("--output", required=True)
    p_merge.add_argument("spec_json", nargs="*")
    p_merge.set_defaults(func=cmd_merge)

    p_eval = sub.add_parser("evaluate", help="Evaluate shadow selection & recall against a diff")
    p_eval.add_argument("--map", required=True)
    p_eval.add_argument("--diff-file", action="append", default=[])
    p_eval.add_argument("--static-selected", action="append", default=[])
    p_eval.add_argument("--actual-failed", action="append", default=[])
    p_eval.set_defaults(func=cmd_evaluate)

    args = ap.parse_args()
    return args.func(args)


if __name__ == "__main__":
    raise SystemExit(main())
