#!/usr/bin/env python3
"""Unit tests for Grafana E2E selector (Board 367 structured {required, optional}, pinned skip list, Rule B shadow)."""

from __future__ import annotations

import hashlib
import io
import json
import subprocess
import sys
import tempfile
import unittest
from contextlib import redirect_stderr, redirect_stdout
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

    def test_various_returns_all_22_runnable_uncapped_and_reports_skipped_by_grafana(self) -> None:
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
            # No capping inside select_e2e_specs.py: all 22 runnable specs are emitted in order.
            expected_runnable = [
                f"e2e-playwright/various-suite/runnable-{i:02d}.spec.ts" for i in range(22)
            ]
            self.assertEqual(result.mandatory, [])
            self.assertEqual(result.discretionary, expected_runnable)
            self.assertEqual(len(result.discretionary), 22)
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
            payload = sel.format_stdout_payload(result)
            self.assertEqual(payload["status"], "selected")
            self.assertEqual(payload["required"], [])
            self.assertEqual(payload["optional"], expected_runnable)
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
            self.assertEqual(result.discretionary, [])
            self.assertEqual(result.skipped_by_grafana, [])
            self.assertEqual(result.omitted, [])
            payload = sel.format_stdout_payload(result)
            self.assertEqual(payload["optional"], [])
            self.assertEqual(payload["required"], result.selected)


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


class StructuredOptionalContractTests(unittest.TestCase):
    def _build_multi_suite_repo(self, tmp: Path) -> tuple[Path, str, list[str]]:
        repo = tmp / "repo"
        repo.mkdir()
        files: dict[str, str] = {
            "public/app/features/alpha/a.ts": "export const a = 1;\n",
            "public/app/features/beta/b.ts": "export const b = 1;\n",
            "public/app/core/shared.ts": "export const s = 1;\n",
        }
        spec_order: list[str] = []
        for i in range(15):
            sa = f"e2e-playwright/alpha-suite/a-{i:02d}.spec.ts"
            sb = f"e2e-playwright/beta-suite/b-{i:02d}.spec.ts"
            files[sa] = f"test('a{i}', () => {{}});\n"
            files[sb] = f"test('b{i}', () => {{}});\n"
            spec_order.append(sa)
            spec_order.append(sb)
        for i in range(4):
            sc = f"e2e-playwright/gamma-suite/g-{i:02d}.spec.ts"
            files[sc] = f"test('g{i}', () => {{}});\n"
            if i < 2:
                spec_order.append(sc)
        base_sha, _ = _init_mini_repo(repo, files)
        return repo, base_sha, spec_order

    def _areas(self) -> list[dict]:
        return [
            {"match": ["public/app/features/alpha/**"], "suites": ["alpha-suite"]},
            {"match": ["public/app/features/beta/**"], "suites": ["beta-suite"]},
        ]

    def test_round_robin_ranking_and_unmatched_top_up_uncapped(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            repo, base_sha, spec_order = self._build_multi_suite_repo(tmp)
            head_sha = _commit_changes(
                repo,
                {
                    "public/app/features/alpha/a.ts": "export const a = 2;\n",
                    "public/app/features/beta/b.ts": "export const b = 2;\n",
                    "public/app/core/shared.ts": "export const s = 2;\n",
                },
            )
            result_pr = sel.select_specs(
                repo,
                [],
                base_ref=base_sha,
                head_ref=head_sha,
                areas=self._areas(),
                spec_order=spec_order,
                cap=20,
                pinned_skips={},
                env=_pr_env(tmp),
                product_consumer_fn=_noop_product_consumers,
            )
            result_local = sel.select_specs(
                repo,
                [],
                base_ref=base_sha,
                head_ref=head_sha,
                areas=self._areas(),
                spec_order=spec_order,
                cap=20,
                pinned_skips={},
                env={},
                product_consumer_fn=_noop_product_consumers,
            )
            expected_rr = []
            for i in range(15):
                expected_rr.append(f"e2e-playwright/alpha-suite/a-{i:02d}.spec.ts")
                expected_rr.append(f"e2e-playwright/beta-suite/b-{i:02d}.spec.ts")
            expected_tail = [
                "e2e-playwright/gamma-suite/g-00.spec.ts",
                "e2e-playwright/gamma-suite/g-01.spec.ts",
                "e2e-playwright/gamma-suite/g-02.spec.ts",
                "e2e-playwright/gamma-suite/g-03.spec.ts",
            ]
            expected_optional = expected_rr + expected_tail
            self.assertEqual(result_pr.mandatory, [])
            self.assertEqual(result_pr.discretionary, expected_optional)
            self.assertEqual(result_local.mandatory, [])
            self.assertEqual(result_local.discretionary, expected_optional)
            self.assertEqual(result_pr.omitted, [])
            self.assertEqual(result_local.omitted, [])
            self.assertFalse(result_pr.event.capped)
            self.assertFalse(result_local.event.capped)

    def test_enact_e2e_local_cap_removed_and_ignored(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            repo, base_sha, spec_order = self._build_multi_suite_repo(tmp)
            head_sha = _commit_changes(
                repo,
                {"public/app/features/alpha/a.ts": "export const a = 2;\n"},
            )
            decision = sel.read_event_decision(env={"ENACT_E2E_LOCAL_CAP": "1"})
            self.assertFalse(decision.capped)
            self.assertFalse(decision.force_full)
            self.assertEqual(decision.event_name, "non-pr")
            self.assertNotIn("ENACT_E2E_LOCAL_CAP", decision.label_decision)

            res_with_env = sel.select_specs(
                repo,
                [],
                base_ref=base_sha,
                head_ref=head_sha,
                areas=self._areas(),
                spec_order=spec_order,
                cap=5,
                pinned_skips={},
                env={"ENACT_E2E_LOCAL_CAP": "1"},
                product_consumer_fn=_noop_product_consumers,
            )
            self.assertEqual(len(res_with_env.discretionary), 15)
            stderr = sel.format_stderr_summary(res_with_env)
            self.assertIn("required=0 optional=15", stderr)
            self.assertNotIn("ENACT_E2E_FULL=1", stderr)
            self.assertNotIn("capped=", stderr)

    def test_no_overlap_and_deduplication_between_required_and_optional(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            repo, base_sha, spec_order = self._build_multi_suite_repo(tmp)
            direct_spec = "e2e-playwright/alpha-suite/a-00.spec.ts"
            head_sha = _commit_changes(
                repo,
                {
                    "public/app/features/alpha/a.ts": "export const a = 2;\n",
                    direct_spec: "test('a0 edited', () => {});\n",
                },
            )
            result = sel.select_specs(
                repo,
                [],
                base_ref=base_sha,
                head_ref=head_sha,
                areas=self._areas(),
                spec_order=spec_order,
                cap=20,
                pinned_skips={},
                env=_pr_env(tmp),
                product_consumer_fn=_noop_product_consumers,
            )
            payload = sel.format_stdout_payload(result)
            self.assertEqual(payload["status"], "selected")
            self.assertEqual(payload["required"], [direct_spec])
            self.assertNotIn(direct_spec, payload["optional"])
            self.assertEqual(len(payload["optional"]), 14)

        # Also verify format_stdout_payload deduplicates and removes overlap defensively.
        synthetic = sel.SelectionResult(
            event=sel.EventDecision("local", "local", None, None, False, False, "n/a"),
            head_sha="abc",
            base_ref="base",
            mandatory=["s1", "s2", "s1"],
            discretionary=["s2", "s3", "s4", "s3", "s1"],
            selected=["s1", "s2", "s3", "s4"],
            omitted=[],
            bypass_reasons=[],
            notes=[],
        )
        self.assertEqual(
            sel.format_stdout_payload(synthetic),
            {"status": "selected", "required": ["s1", "s2"], "optional": ["s3", "s4"]},
        )

    def test_main_emits_structured_json_and_accepts_cap_flag(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            repo, base_sha, spec_order = self._build_multi_suite_repo(tmp)
            order_path = tmp / "spec_order.json"
            order_path.write_text(json.dumps(spec_order), encoding="utf-8")
            head_sha = _commit_changes(
                repo,
                {
                    "public/app/features/alpha/a.ts": "export const a = 2;\n",
                    "public/app/features/beta/b.ts": "export const b = 2;\n",
                },
            )
            out = io.StringIO()
            err = io.StringIO()
            with redirect_stdout(out), redirect_stderr(err):
                rc = sel.main(
                    [
                        f"--repo-root={repo}",
                        f"--base={base_sha}",
                        f"--head={head_sha}",
                        f"--spec-order={order_path}",
                        f"--trace-map={tmp / 'absent-trace.json'}",
                        "--cap=3",
                        "--areas-json=" + json.dumps(self._areas()),
                        "--",
                        "public/app/features/alpha/a.ts",
                        "public/app/features/beta/b.ts",
                    ]
                )
            self.assertEqual(rc, 0)
            payload = json.loads(out.getvalue())
            self.assertEqual(set(payload.keys()), {"status", "required", "optional"})
            self.assertEqual(payload["status"], "selected")
            self.assertEqual(payload["required"], [])
            # --cap=3 must NOT truncate optional; all 30 specs from alpha+beta appear.
            self.assertEqual(len(payload["optional"]), 30)
            self.assertEqual(
                payload["optional"][:4],
                [
                    "e2e-playwright/alpha-suite/a-00.spec.ts",
                    "e2e-playwright/beta-suite/b-00.spec.ts",
                    "e2e-playwright/alpha-suite/a-01.spec.ts",
                    "e2e-playwright/beta-suite/b-01.spec.ts",
                ],
            )
            roster = json.loads(
                (repo / sel.DEFAULT_ROSTER_REL).read_text(encoding="utf-8")
            )
            self.assertNotIn("capped", roster)
            self.assertTrue(roster["engine_managed_optional_cap"])
            self.assertEqual(roster["required"], payload["required"])
            self.assertEqual(roster["optional"], payload["optional"])

    def test_step_summary_and_roster_match_ranked_stdout_payload(self) -> None:
        synthetic = sel.SelectionResult(
            event=sel.EventDecision("pull_request", "synchronize", 7, "abc", False, False, "absent"),
            head_sha="abc",
            base_ref="base",
            mandatory=["req-b.spec.ts", "req-a.spec.ts", "req-b.spec.ts"],
            discretionary=["opt-z.spec.ts", "req-a.spec.ts", "opt-a.spec.ts", "opt-z.spec.ts"],
            selected=["opt-a.spec.ts", "opt-z.spec.ts", "req-a.spec.ts", "req-b.spec.ts"],
            omitted=["other-1.spec.ts", "other-2.spec.ts"],
            bypass_reasons=[],
            notes=[],
        )
        summary = sel.format_step_summary(synthetic)
        self.assertIn("- **Required:** 2 spec(s)", summary)
        self.assertIn(
            "- **Optional (ranked):** 2 spec(s) (capped by engine `max_optional_targets` on PRs / `--smoke`)",
            summary,
        )
        self.assertIn("- **Outside matched areas (unselected):** 2 spec(s)", summary)
        self.assertNotIn("**Selected:**", summary)
        self.assertNotIn("**Omitted:**", summary)
        self.assertIn("<details><summary>Required specs (2)</summary>", summary)
        self.assertIn("<details><summary>Optional specs, ranked (2)</summary>", summary)
        # Preserve exact ranked order in the optional section (opt-z before opt-a).
        opt_section = summary.split("Optional specs, ranked (2)", 1)[1].split("</details>", 1)[0]
        self.assertLess(opt_section.index("opt-z.spec.ts"), opt_section.index("opt-a.spec.ts"))
        self.assertNotIn("req-a.spec.ts", opt_section)

        roster = sel.format_roster_json(synthetic, env={})
        self.assertNotIn("capped", roster)
        self.assertTrue(roster["engine_managed_optional_cap"])
        self.assertEqual(roster["required"], ["req-b.spec.ts", "req-a.spec.ts"])
        self.assertEqual(roster["optional"], ["opt-z.spec.ts", "opt-a.spec.ts"])

    def test_force_full_and_bypasses_put_all_specs_in_required(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            repo, base_sha, spec_order = self._build_multi_suite_repo(tmp)
            _commit_changes(repo, {"playwright.config.ts": "export default {};\n"})
            bypass_head = _git(repo, "rev-parse", "HEAD")

            # Bypass case (playwright.config.ts).
            bypass_res = sel.select_specs(
                repo,
                [],
                base_ref=base_sha,
                head_ref=bypass_head,
                areas=self._areas(),
                spec_order=spec_order,
                pinned_skips={},
                env=_pr_env(tmp),
                product_consumer_fn=_noop_product_consumers,
            )
            bypass_payload = sel.format_stdout_payload(bypass_res)
            self.assertEqual(len(bypass_payload["required"]), 34)
            self.assertEqual(bypass_payload["optional"], [])
            bypass_roster = sel.format_roster_json(bypass_res, env={})
            self.assertFalse(bypass_roster["engine_managed_optional_cap"])

            # ENACT_E2E_FULL=1 case (both local and PR).
            normal_head = _commit_changes(
                repo,
                {"public/app/features/alpha/a.ts": "export const a = 2;\n"},
            )
            for label, env in (
                ("local", {"ENACT_E2E_FULL": "1"}),
                ("pr", _pr_env(tmp) | {"ENACT_E2E_FULL": "1"}),
            ):
                with self.subTest(case=label):
                    res = sel.select_specs(
                        repo,
                        [],
                        base_ref=bypass_head,
                        head_ref=normal_head,
                        areas=self._areas(),
                        spec_order=spec_order,
                        pinned_skips={},
                        env=env,
                        product_consumer_fn=_noop_product_consumers,
                    )
                    payload = sel.format_stdout_payload(res)
                    self.assertEqual(len(payload["required"]), 34)
                    self.assertEqual(payload["optional"], [])
                    full_roster = sel.format_roster_json(res, env=env)
                    self.assertFalse(full_roster["engine_managed_optional_cap"])

    def test_shadow_runs_on_pr_against_top_cap_prefix_without_truncating_optional(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            repo, base_sha, spec_order = self._build_multi_suite_repo(tmp)
            head_sha = _commit_changes(
                repo,
                {"public/app/features/alpha/a.ts": "export const a = 2;\n"},
            )
            a0 = "e2e-playwright/alpha-suite/a-00.spec.ts"
            a14 = "e2e-playwright/alpha-suite/a-14.spec.ts"
            tmap = sel.TraceMap(
                frontend_build_key="k",
                specs=(a0, a14),
                complete_specs=frozenset({a0, a14}),
                partial_specs=frozenset(),
                none_specs=frozenset(),
                file_to_loaders={"public/app/features/alpha/a.ts": frozenset({a14})},
                no_loader_files=frozenset(),
                durations_s={a0: 5.0, a14: 6.0},
            )
            res = sel.select_specs(
                repo,
                [],
                base_ref=base_sha,
                head_ref=head_sha,
                areas=self._areas(),
                spec_order=spec_order,
                cap=5,
                pinned_skips={},
                trace_map=tmap,
                env=_pr_env(tmp),
                product_consumer_fn=_noop_product_consumers,
            )
            self.assertEqual(len(res.discretionary), 15)
            self.assertIsNotNone(res.shadow)
            assert res.shadow is not None
            self.assertEqual(len(res.shadow.today_discretionary), 5)
            self.assertEqual(res.shadow.added, [a14])

    def test_main_fail_closed_exits_nonzero_with_no_stdout(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            repo, _base_sha, spec_order = self._build_multi_suite_repo(tmp)
            order_path = tmp / "spec_order.json"
            order_path.write_text(json.dumps(spec_order), encoding="utf-8")
            out = io.StringIO()
            err = io.StringIO()
            with redirect_stdout(out), redirect_stderr(err):
                rc = sel.main(
                    [
                        f"--repo-root={repo}",
                        f"--spec-order={order_path}",
                        "--areas-json=[]",
                    ]
                )
            self.assertEqual(rc, 1)
            self.assertEqual(out.getvalue(), "")
            self.assertIn("fail-closed -> full suite", err.getvalue())


if __name__ == "__main__":
    unittest.main()
