#!/usr/bin/env python3
"""Unit tests for Board 302 pinned skip list and Step 4 Rule B shadow mode."""

from __future__ import annotations

import hashlib
import json
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

HERE = Path(__file__).resolve().parent
if str(HERE) not in sys.path:
    sys.path.insert(0, str(HERE))

import select_e2e_specs as sel  # noqa: E402


PINNED_APP = "e2e-playwright/various-suite/frontend-sandbox-app.spec.ts"
PINNED_DS = "e2e-playwright/various-suite/frontend-sandbox-datasource.spec.ts"
PINNED_VIEW = "e2e-playwright/dashboard-cujs/dashboard-view.spec.ts"

PARTIAL_TABLE = "e2e-playwright/panels-suite/table-nested.spec.ts"
PARTIAL_LOGIN = "e2e-playwright/unauthenticated/login.spec.ts"
PARTIAL_I18N = "e2e-playwright/various-suite/verify-i18n.spec.ts"


def _git(repo: Path, *args: str) -> str:
    proc = subprocess.run(
        ["git", "-C", str(repo), *args],
        capture_output=True,
        text=True,
        check=True,
    )
    return proc.stdout.strip()


def _init_mini_repo(root: Path, files: dict[str, str]) -> tuple[str, str]:
    _git(root, "init", "-b", "main")
    _git(root, "config", "user.email", "test@example.com")
    _git(root, "config", "user.name", "Test User")
    for rel, content in files.items():
        path = root / rel
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(content, encoding="utf-8")
    _git(root, "add", ".")
    _git(root, "commit", "-m", "base")
    base_sha = _git(root, "rev-parse", "HEAD")
    return base_sha, base_sha


def _commit_changes(root: Path, files: dict[str, str], msg: str = "head") -> str:
    for rel, content in files.items():
        path = root / rel
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(content, encoding="utf-8")
    _git(root, "add", ".")
    _git(root, "commit", "-m", msg)
    return _git(root, "rev-parse", "HEAD")


def _pr_env(tmp: Path, labels: list[str] | None = None) -> dict[str, str]:
    event_path = tmp / "event.json"
    event_path.write_text(
        json.dumps(
            {
                "action": "synchronize",
                "number": 42,
                "pull_request": {
                    "number": 42,
                    "head": {"sha": "deadbeef"},
                    "labels": [{"name": lbl} for lbl in (labels or [])],
                },
            }
        ),
        encoding="utf-8",
    )
    return {
        "GITHUB_EVENT_NAME": "pull_request",
        "GITHUB_EVENT_PATH": str(event_path),
    }


def _noop_product_consumers(_reader, _targets, _eligible):
    return {}, []


class PinnedSkipListTests(unittest.TestCase):
    def _build_various_repo(self, tmp: Path) -> tuple[Path, str, dict[str, str], list[str]]:
        repo = tmp / "repo"
        repo.mkdir()
        # 22 runnable various specs + 2 pinned various specs + 1 pinned dashboard-cujs spec
        files: dict[str, str] = {
            "public/app/features/annotations/index.ts": "export const a = 1;\n",
        }
        spec_order: list[str] = []
        # Put the pinned specs early so a naive queue would pick them!
        pinned_contents = {
            PINNED_APP: "describe.skip('sandbox app', () => {});\n",
            PINNED_DS: "describe.skip('sandbox ds', () => {});\n",
            PINNED_VIEW: "describe.skip('dashboard view', () => {});\n",
        }
        pinned_hashes = {
            spec: hashlib.sha256(body.encode("utf-8")).hexdigest()
            for spec, body in pinned_contents.items()
        }
        files.update(pinned_contents)
        spec_order.extend([PINNED_APP, PINNED_DS, PINNED_VIEW])
        for i in range(22):
            sp = f"e2e-playwright/various-suite/runnable-{i:02d}.spec.ts"
            files[sp] = f"test('r{i}', () => {{}});\n"
            spec_order.append(sp)
        base_sha, _ = _init_mini_repo(repo, files)
        return repo, base_sha, pinned_hashes, spec_order

    def test_various_only_fills_20_runnable_and_reports_skipped_by_grafana(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            repo, base_sha, pinned_hashes, spec_order = self._build_various_repo(tmp)
            head_sha = _commit_changes(
                repo,
                {"public/app/features/annotations/index.ts": "export const a = 2;\n"},
            )
            areas = [
                {
                    "match": ["public/app/features/annotations/**"],
                    "suites": ["various-suite"],
                }
            ]
            result = sel.select_specs(
                repo,
                [],
                base_ref=base_sha,
                head_ref=head_sha,
                areas=areas,
                spec_order=spec_order,
                cap=20,
                pinned_skips=pinned_hashes,
                env=_pr_env(tmp),
                product_consumer_fn=_noop_product_consumers,
            )
            self.assertEqual(len(result.discretionary), 20)
            self.assertNotIn(PINNED_APP, result.selected)
            self.assertNotIn(PINNED_DS, result.selected)
            self.assertNotIn(PINNED_VIEW, result.selected)
            # Reported as skipped by Grafana, never in omitted.
            self.assertEqual(
                result.skipped_by_grafana,
                sorted([PINNED_APP, PINNED_DS, PINNED_VIEW]),
            )
            for sp in (PINNED_APP, PINNED_DS, PINNED_VIEW):
                self.assertNotIn(sp, result.omitted)
            summary = sel.format_step_summary(result)
            self.assertIn("Skipped by Grafana", summary)
            self.assertIn("skipped by Grafana", summary)

    def test_direct_edit_of_pinned_spec_still_selects_it(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            repo, base_sha, pinned_hashes, spec_order = self._build_various_repo(tmp)
            # Compute expected hash for the *new* content only if we want to prove
            # even a matching-hash direct edit is still selected via must_run.
            new_body = "describe.skip('sandbox app edited', () => {});\n"
            head_sha = _commit_changes(repo, {PINNED_APP: new_body})
            matching_after_edit = dict(pinned_hashes)
            matching_after_edit[PINNED_APP] = hashlib.sha256(
                new_body.encode("utf-8")
            ).hexdigest()

            result = sel.select_specs(
                repo,
                [],
                base_ref=base_sha,
                head_ref=head_sha,
                areas=[],
                spec_order=spec_order,
                cap=20,
                pinned_skips=matching_after_edit,
                env=_pr_env(tmp),
                product_consumer_fn=_noop_product_consumers,
            )
            self.assertIn(PINNED_APP, result.mandatory)
            self.assertIn(PINNED_APP, result.selected)
            self.assertNotIn(PINNED_APP, result.skipped_by_grafana)

    def test_sha256_mismatch_readmits_pinned_spec(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            repo, base_sha, pinned_hashes, spec_order = self._build_various_repo(tmp)
            # Edit a pinned spec (hash no longer matches), then test a later PR changing annotations.
            _commit_changes(
                repo,
                {PINNED_APP: "test('now enabled', () => {});\n"},
                msg="upstream enables spec",
            )
            new_base = _git(repo, "rev-parse", "HEAD")
            head_sha = _commit_changes(
                repo,
                {"public/app/features/annotations/index.ts": "export const a = 3;\n"},
            )
            areas = [
                {
                    "match": ["public/app/features/annotations/**"],
                    "suites": ["various-suite"],
                }
            ]
            result = sel.select_specs(
                repo,
                [],
                base_ref=new_base,
                head_ref=head_sha,
                areas=areas,
                spec_order=spec_order,
                cap=20,
                pinned_skips=pinned_hashes,
                env=_pr_env(tmp),
                product_consumer_fn=_noop_product_consumers,
            )
            self.assertIn(PINNED_APP, result.discretionary)
            self.assertNotIn(PINNED_APP, result.skipped_by_grafana)
            # The other two still match their pinned hash and remain skipped.
            self.assertNotIn(PINNED_DS, result.selected)
            self.assertEqual(result.skipped_by_grafana, sorted([PINNED_DS, PINNED_VIEW]))

    def test_enact_full_unchanged_includes_pinned_specs(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            repo, base_sha, pinned_hashes, spec_order = self._build_various_repo(tmp)
            head_sha = _commit_changes(
                repo,
                {"public/app/features/annotations/index.ts": "export const a = 2;\n"},
            )
            result = sel.select_specs(
                repo,
                [],
                base_ref=base_sha,
                head_ref=head_sha,
                areas=[],
                spec_order=spec_order,
                cap=20,
                pinned_skips=pinned_hashes,
                env=_pr_env(tmp, labels=["enact:full"]),
                product_consumer_fn=_noop_product_consumers,
            )
            self.assertIn(PINNED_APP, result.selected)
            self.assertIn(PINNED_DS, result.selected)
            self.assertIn(PINNED_VIEW, result.selected)
            self.assertEqual(result.skipped_by_grafana, [])
            self.assertEqual(result.omitted, [])


class RuleBShadowTests(unittest.TestCase):
    def _make_trace_map(
        self,
        *,
        complete: set[str],
        partial: set[str],
        none: set[str],
        file_to_loaders: dict[str, set[str]],
        no_loader_files: set[str] | None = None,
        durations_s: dict[str, float] | None = None,
    ) -> sel.TraceMap:
        all_traced = tuple(sorted(complete | partial))
        return sel.TraceMap(
            frontend_build_key="test-key",
            specs=all_traced,
            complete_specs=frozenset(complete),
            partial_specs=frozenset(partial),
            none_specs=frozenset(none),
            file_to_loaders={k: frozenset(v) for k, v in file_to_loaders.items()},
            no_loader_files=frozenset(no_loader_files or ()),
            durations_s=dict(durations_s or {}),
        )

    def test_codex_sole_loader_protection(self) -> None:
        """Low-ranked complete pick is sole loader of B; new spec loads A -> B stays covered."""
        # Full list of 20 baseline specs: spec_00 .. spec_19 (spec_19 is lowest-ranked).
        baseline = [f"e2e-playwright/suite/spec-{i:02d}.spec.ts" for i in range(20)]
        cand_a = "e2e-playwright/suite/cand-a.spec.ts"
        sole_b = baseline[19]
        redundant = baseline[18]
        all_specs = set(baseline) | {cand_a}
        file_a = "public/app/features/a/A.tsx"
        file_b = "public/app/features/b/B.tsx"

        tmap = self._make_trace_map(
            complete=all_specs,
            partial=set(),
            none=set(),
            file_to_loaders={
                file_a: {cand_a},
                file_b: {sole_b},
            },
            durations_s={s: 10.0 for s in all_specs} | {cand_a: 12.0},
        )
        sh = sel.compute_rule_b_shadow(
            {file_a, file_b},
            mandatory=[],
            discretionary=baseline,
            omitted=[cand_a],
            eligible_specs=all_specs,
            trace_map=tmap,
            cap=20,
        )
        self.assertIsNotNone(sh)
        assert sh is not None
        # B's sole loader must stay in Rule B, so the next lowest redundant complete pick is evicted.
        self.assertIn(cand_a, sh.rule_b_discretionary)
        self.assertIn(sole_b, sh.rule_b_discretionary)
        self.assertNotIn(redundant, sh.rule_b_discretionary)
        self.assertEqual(sh.displaced, [redundant])
        self.assertEqual(sh.gained_files, [file_a])
        self.assertEqual(sh.lost_files, [])
        self.assertEqual(sh.today_est_s, 200.0)
        self.assertEqual(sh.rule_b_est_s, 202.0)

    def test_eviction_eligibility_matrix(self) -> None:
        """Table-driven check: partial and none picks are NEVER evicted even when full."""
        cand_a = "e2e-playwright/suite/cand-a.spec.ts"
        file_a = "public/app/features/a/A.tsx"
        cases = [
            ("complete_evictable", "complete", True),
            ("partial_protected", "partial", False),
            ("none_protected", "none", False),
        ]
        for name, tail_state, expect_swap in cases:
            with self.subTest(name=name):
                baseline = [f"e2e-playwright/suite/s-{i:02d}.spec.ts" for i in range(19)]
                tail = "e2e-playwright/suite/tail.spec.ts"
                baseline.append(tail)
                all_specs = set(baseline) | {cand_a}
                # Make every earlier pick partial so only `tail` could possibly be considered.
                partial = set(baseline[:-1])
                complete = {cand_a}
                none = set()
                if tail_state == "complete":
                    complete.add(tail)
                elif tail_state == "partial":
                    partial.add(tail)
                else:
                    none.add(tail)
                tmap = self._make_trace_map(
                    complete=complete,
                    partial=partial,
                    none=none,
                    file_to_loaders={file_a: {cand_a}},
                )
                sh = sel.compute_rule_b_shadow(
                    {file_a},
                    mandatory=[],
                    discretionary=baseline,
                    omitted=[cand_a],
                    eligible_specs=all_specs,
                    trace_map=tmap,
                    cap=20,
                )
                self.assertIsNotNone(sh)
                assert sh is not None
                if expect_swap:
                    self.assertEqual(sh.added, [cand_a])
                    self.assertEqual(sh.displaced, [tail])
                    self.assertEqual(sh.gained_files, [file_a])
                else:
                    self.assertEqual(sh.added, [])
                    self.assertEqual(sh.displaced, [])
                    self.assertIn(tail, sh.rule_b_discretionary)
                    self.assertEqual(sh.no_safe_swap_count, 1)

    def test_partial_spec_counts_as_loader_and_prevents_unnecessary_swap(self) -> None:
        """Partial spec counts as a known loader of file A and is never evicted."""
        baseline = [PARTIAL_I18N, "e2e-playwright/suite/other.spec.ts"]
        cand_a = "e2e-playwright/suite/cand-a.spec.ts"
        file_a = "public/app/features/a/A.tsx"
        tmap = self._make_trace_map(
            complete={cand_a, "e2e-playwright/suite/other.spec.ts"},
            partial={PARTIAL_I18N},
            none=set(),
            file_to_loaders={file_a: {PARTIAL_I18N, cand_a}},
        )
        sh = sel.compute_rule_b_shadow(
            {file_a},
            mandatory=[],
            discretionary=baseline,
            omitted=[cand_a],
            eligible_specs=set(baseline) | {cand_a},
            trace_map=tmap,
            cap=2,
        )
        self.assertIsNotNone(sh)
        assert sh is not None
        self.assertFalse(sh.changed)
        self.assertEqual(sh.added, [])
        self.assertEqual(sh.displaced, [])
        self.assertIn(PARTIAL_I18N, sh.rule_b_discretionary)

    def test_underfilled_list_grows_and_reports_untraced_loader_message(self) -> None:
        baseline = ["e2e-playwright/suite/s-00.spec.ts", "e2e-playwright/suite/s-01.spec.ts"]
        cand_a = "e2e-playwright/suite/cand-a.spec.ts"
        file_a = "public/app/features/a/A.tsx"
        file_gap = "public/app/features/alerting/unified/Gap.tsx"
        tmap = self._make_trace_map(
            complete=set(baseline) | {cand_a},
            partial=set(),
            none=set(),
            file_to_loaders={file_a: {cand_a}},
            no_loader_files={file_gap},
            durations_s={baseline[0]: 10.0, baseline[1]: 15.0, cand_a: 20.0},
        )
        sh = sel.compute_rule_b_shadow(
            {file_a, file_gap},
            mandatory=[],
            discretionary=baseline,
            omitted=[cand_a],
            eligible_specs=set(baseline) | {cand_a},
            trace_map=tmap,
            cap=20,
        )
        self.assertIsNotNone(sh)
        assert sh is not None
        self.assertEqual(len(sh.today_discretionary), 2)
        self.assertEqual(len(sh.rule_b_discretionary), 3)
        self.assertEqual(sh.added, [cand_a])
        self.assertEqual(sh.displaced, [])
        self.assertEqual(sh.today_est_s, 25.0)
        self.assertEqual(sh.rule_b_est_s, 45.0)
        self.assertEqual(sh.no_traced_loader_files, [file_gap])

        dummy = sel.SelectionResult(
            event=sel.EventDecision("pull_request", "synchronize", 1, "abc", True, False, "absent"),
            head_sha="abc",
            base_ref="base",
            mandatory=[],
            discretionary=baseline,
            selected=baseline,
            omitted=[cand_a],
            bypass_reasons=[],
            notes=[],
            shadow=sh,
        )
        summary = sel.format_step_summary(dummy)
        self.assertIn("no traced browser test loads these files", summary)
        self.assertIn("25.0s", summary)
        self.assertIn("45.0s", summary)

    def test_shipped_trace_map_and_pinned_hashes_match_repo(self) -> None:
        repo_root = HERE.parents[1]
        trace_path = HERE / "trace_map.json"
        self.assertTrue(trace_path.is_file(), "trace_map.json must exist")
        raw_text = trace_path.read_text(encoding="utf-8")
        # Never store chunk hashes in trace_map.json.
        self.assertNotIn("public/build/", raw_text)

        tmap = sel.load_trace_map(trace_path)
        self.assertIsNotNone(tmap)
        assert tmap is not None
        self.assertEqual(len(tmap.specs), 228)
        self.assertEqual(len(tmap.complete_specs), 225)
        self.assertEqual(tmap.partial_specs, frozenset({PARTIAL_TABLE, PARTIAL_LOGIN, PARTIAL_I18N}))
        self.assertEqual(len(tmap.none_specs), 16)
        self.assertGreater(len(tmap.file_to_loaders), 3000)

        for spec, expected_sha in sel.DEFAULT_PINNED_SKIP_SPECS.items():
            actual = hashlib.sha256((repo_root / spec).read_bytes()).hexdigest()
            self.assertEqual(actual, expected_sha, f"SHA-256 mismatch for {spec}")

        # FULL_BYPASS_EXEMPT includes trace_map.json so updates never force full suite.
        self.assertIn(sel.DEFAULT_TRACE_MAP_REL, sel.FULL_BYPASS_EXEMPT)

    def test_corrupt_trace_map_shapes_preserve_selection(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            bad_cases = [
                ("not-json", "{broken"),
                ("partial-null", json.dumps({"specs": [], "groups": [], "partial_specs": None})),
                ("durations-list", json.dumps({"specs": [], "groups": [], "partial_specs": [], "durations_s": [1, 2]})),
                ("none-dict", json.dumps({"specs": [], "groups": [], "partial_specs": [], "none_specs": {}})),
                ("no-loader-int", json.dumps({"specs": [], "groups": [], "partial_specs": [], "no_loader_files": 42})),
            ]
            for name, payload in bad_cases:
                p = Path(td) / f"{name}.json"
                p.write_text(payload, encoding="utf-8")
                self.assertIsNone(sel.load_trace_map(p), f"{name} must return None, not raise")


if __name__ == "__main__":
    unittest.main()
