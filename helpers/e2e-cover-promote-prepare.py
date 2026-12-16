#!/usr/bin/env python3
"""Independently bind and verify PR e2e-cover delta artifacts before CAS promotion.

Hardening contract (`1322-codex-promotion-provenance`):
- NEVER copy `run_attempt` or `producing_job` from the downloaded ZIP payload into the
  attested-artifacts table.
- Derive every allowed `(artifact_name -> passing_attempt, expected_producing_job)` strictly
  from GitHub Actions Jobs API + `enact-gate-attestation.json` (`head_sha`, `run_id`,
  `run_attempt`).
- Verify each downloaded ZIP against GitHub's externally reported `artifact.digest` (when
  present) and bounded size / path-traversal checks.
- Reject unattested artifacts, wrong-attempt deltas, tampered `producing_job`, or
  `source_revision != pr_head_sha` (fail-closed -> exit non-zero, R2 pointer untouched).
"""

from __future__ import annotations

import argparse
import hashlib
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import zipfile

EXPECTED_PRODUCING_JOB = "entry"
SHARD_JOB_RE = re.compile(r"e2e:test\s+\[shard\s+(\d+)/(\d+)\]")
UNSHARDED_JOB_RE = re.compile(r"(?:^|/|\s)e2e:test(?:\s|$)")


def scope_artifact_name_from_job(job_name: str) -> str | None:
    m = SHARD_JOB_RE.search(job_name)
    if m:
        return f"telemetry-e2e-test-shard-{m.group(1)}-of-{m.group(2)}"
    if UNSHARDED_JOB_RE.search(job_name) and "shard" not in job_name:
        return "telemetry-e2e-test"
    return None


def build_passing_job_map(jobs_by_attempt: dict[int, list[dict]]) -> dict[str, int]:
    """Map telemetry artifact name -> actual passing run_attempt observed from Jobs API.

    Hardening invariants (`1348-codex-forecast-edge`):
    - Process EVERY matching job in ascending attempt order (including failures/cancellations).
    - On `gh run rerun --failed`, GitHub's `/attempts/{N}/jobs` endpoint re-lists reused passing
      jobs from earlier attempts with `conclusion == "success"` and the exact same
      `(started_at, completed_at)` timestamps. Keep the earlier attempt ONLY when BOTH timestamps
      are non-empty and match the earlier passing execution window.
    - If a previously passing shard genuinely re-executes in a later attempt and does NOT succeed,
      invalidate/remove the earlier passing entry so failed reruns cannot promote stale deltas.
    - Fail closed (`ValueError`) on missing timestamps for passing/re-executed jobs or duplicate
      ambiguous entries for the same shard within a single attempt.
    """
    passing: dict[str, int] = {}
    passing_window: dict[str, tuple[str, str]] = {}
    for attempt in sorted(jobs_by_attempt.keys()):
        seen_in_attempt: set[str] = set()
        for job in jobs_by_attempt[attempt]:
            art_name = scope_artifact_name_from_job(job.get("name") or "")
            if not art_name:
                continue
            if art_name in seen_in_attempt:
                raise ValueError(
                    f"ambiguous duplicate job entry for {art_name} in attempt {attempt}"
                )
            seen_in_attempt.add(art_name)

            conclusion = job.get("conclusion")
            started_at = (job.get("started_at") or "").strip()
            completed_at = (job.get("completed_at") or "").strip()
            window = (started_at, completed_at)

            if conclusion == "success":
                if not started_at or not completed_at:
                    raise ValueError(
                        f"missing started_at/completed_at for passing job {art_name} in attempt {attempt}"
                    )
                if art_name in passing and passing_window.get(art_name) == window:
                    # Reused `--failed` rerun job: keep the original attempt that executed it.
                    continue
                passing[art_name] = attempt
                passing_window[art_name] = window
            else:
                # Non-success in a later attempt: if timestamps are missing on a previously passing
                # shard, fail closed; otherwise invalidate the prior passing entry.
                if art_name in passing:
                    if not started_at or not completed_at:
                        raise ValueError(
                            f"missing started_at/completed_at for non-passing job {art_name} in attempt {attempt}"
                        )
                    passing.pop(art_name, None)
                    passing_window.pop(art_name, None)
    return passing


def verify_and_extract_deltas(
    *,
    work_dir: str,
    artifacts: list[dict],
    passing_jobs: dict[str, int],
    zip_fetcher,
    run_id: int,
    max_attempt: int,
    pr_head_sha: str,
    expected_producing_job: str = EXPECTED_PRODUCING_JOB,
) -> dict:
    """Bind each artifact strictly to external API metadata + passing job table and extract."""
    os.makedirs(os.path.join(work_dir, "zips"), exist_ok=True)
    os.makedirs(os.path.join(work_dir, "deltas"), exist_ok=True)

    by_attempt: dict[int, list[dict]] = {}
    total_deltas = 0

    for art in artifacts:
        art_id = int(art["id"])
        art_name = art["name"]
        size = int(art.get("size_in_bytes") or 0)
        if art.get("expired"):
            raise ValueError(f"expired artifact {art_name} ({art_id}) refused")
        if size <= 0 or size > 128 * 1024 * 1024:
            raise ValueError(f"artifact {art_name} ({art_id}) size {size} out of bounds")
        if art_name not in passing_jobs:
            raise ValueError(
                f"unattested artifact {art_name} ({art_id}): no passing e2e:test job in run {run_id}"
            )
        attested_attempt = passing_jobs[art_name]
        if attested_attempt < 1 or attested_attempt > max_attempt:
            raise ValueError(
                f"attested attempt {attested_attempt} out of bounds (1..={max_attempt}) for {art_name}"
            )

        zip_path = os.path.join(work_dir, "zips", f"{art_id}.zip")
        zip_fetcher(art_id, zip_path)

        # Strictly require a valid sha256: GitHub API artifact digest (fail-closed; never conditional).
        api_digest = (art.get("digest") or "").strip()
        if not api_digest.startswith("sha256:") or len(api_digest.split(":", 1)[1]) != 64:
            raise ValueError(
                f"artifact {art_name} ({art_id}) missing required 64-char sha256 API digest (got '{api_digest}')"
            )
        want_zip_sha = api_digest.split(":", 1)[1].lower()
        actual_zip_sha = hashlib.sha256(open(zip_path, "rb").read()).hexdigest().lower()
        if actual_zip_sha != want_zip_sha:
            raise ValueError(
                f"artifact {art_name} ({art_id}) zip SHA-256 mismatch: "
                f"got {actual_zip_sha}, API attested {want_zip_sha}"
            )

        with zipfile.ZipFile(zip_path) as zf:
            for info in zf.infolist():
                name = info.filename
                if not name.endswith(".e2e-cover-delta.json"):
                    continue
                if name.startswith("/") or ".." in name.split("/"):
                    raise ValueError(f"unsafe zip entry {name} in artifact {art_id}")
                if info.file_size <= 0 or info.file_size > 16 * 1024 * 1024:
                    raise ValueError(f"delta size out of bounds: {name} ({info.file_size})")
                data = zf.read(info)
                parsed = json.loads(data)
                ev = parsed.get("evidence") or {}
                ev_run_id = int(ev.get("run_id") or 0)
                ev_attempt = int(ev.get("run_attempt") or 0)
                ev_job = ev.get("producing_job") or ""
                ev_rev = ev.get("source_revision") or ""

                # Strictly compare ZIP evidence against EXTERNALLY attested metadata!
                if ev_run_id != run_id:
                    raise ValueError(
                        f"delta run_id mismatch in {art_name}/{name}: got {ev_run_id}, expected {run_id}"
                    )
                if ev_attempt != attested_attempt:
                    raise ValueError(
                        f"delta run_attempt mismatch in {art_name}/{name}: "
                        f"ZIP claims attempt {ev_attempt}, passing job ran on attempt {attested_attempt}"
                    )
                if ev_job != expected_producing_job:
                    raise ValueError(
                        f"delta producing_job mismatch in {art_name}/{name}: "
                        f"ZIP claims '{ev_job}', expected '{expected_producing_job}'"
                    )
                if ev_rev != pr_head_sha:
                    raise ValueError(
                        f"delta source_revision mismatch in {art_name}/{name}: "
                        f"ZIP claims '{ev_rev}', expected pr_head_sha '{pr_head_sha}'"
                    )

                sha = hashlib.sha256(data).hexdigest()
                att_dir = os.path.join(work_dir, "deltas", f"attempt-{attested_attempt}")
                os.makedirs(att_dir, exist_ok=True)
                out_name = f"art-{art_id}-{os.path.basename(name)}"
                with open(os.path.join(att_dir, out_name), "wb") as out_fh:
                    out_fh.write(data)
                # Build attested record strictly from EXTERNAL API values (never ZIP claims!).
                by_attempt.setdefault(attested_attempt, []).append({
                    "artifact_id": art_id,
                    "sha256": sha,
                    "producing_job": expected_producing_job,
                    "run_id": run_id,
                    "run_attempt": attested_attempt,
                })
                total_deltas += 1

    manifest = {"total_deltas": total_deltas, "attempts": sorted(by_attempt.keys())}
    for att, records in by_attempt.items():
        with open(
            os.path.join(work_dir, "deltas", f"attested-attempt-{att}.json"),
            "w",
            encoding="utf-8",
        ) as fh:
            json.dump(records, fh, indent=2)
    with open(os.path.join(work_dir, "manifest.json"), "w", encoding="utf-8") as fh:
        json.dump(manifest, fh, indent=2)
    return manifest


def run_self_test() -> int:
    """Negative and positive unit tests proving fail-closed independent attestation binding."""
    tmp = tempfile.mkdtemp(prefix="e2e-cover-promote-test-")
    try:
        def make_zip(path: str, delta_obj: dict) -> str:
            raw = json.dumps(delta_obj).encode("utf-8")
            with zipfile.ZipFile(path, "w") as zf:
                zf.writestr("diagnostics/grafana-e2e/cover-deltas/shard-1-spec-1.e2e-cover-delta.json", raw)
            return "sha256:" + hashlib.sha256(open(path, "rb").read()).hexdigest()

        base_delta = {
            "schema_version": 1,
            "coverpkg": "./pkg/...,./apps/...",
            "shard_id": "shard-1-of-20",
            "evidence": {
                "source_revision": "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
                "build_identity": "linux-amd64-go1.27.3",
                "producing_job": "entry",
                "run_id": 100,
                "run_attempt": 1,
                "artifact_digest": "deadbeef",
            },
            "boot_files": [],
            "specs": [],
        }

        passing = build_passing_job_map({
            1: [{"name": "Run Tests / e2e:test [shard 1/20]", "conclusion": "success", "started_at": "2026-12-15T20:51:37Z", "completed_at": "2026-12-15T20:59:27Z"}]
        })
        assert passing == {"telemetry-e2e-test-shard-1-of-20": 1}, passing

        # 0b. `--failed` rerun reuse preserves attempt 1 when timestamps match, while rerun shard advances to attempt 2.
        rerun_passing = build_passing_job_map({
            1: [
                {"name": "Run Tests / e2e:test [shard 4/14]", "conclusion": "success", "started_at": "2026-12-15T20:51:37Z", "completed_at": "2026-12-15T20:59:27Z"},
                {"name": "Run Tests / e2e:test [shard 8/14]", "conclusion": "failure", "started_at": "2026-12-15T20:51:39Z", "completed_at": "2026-12-15T20:58:11Z"},
            ],
            2: [
                {"name": "Run Tests / e2e:test [shard 4/14]", "conclusion": "success", "started_at": "2026-12-15T20:51:37Z", "completed_at": "2026-12-15T20:59:27Z"},
                {"name": "Run Tests / e2e:test [shard 8/14]", "conclusion": "success", "started_at": "2026-12-15T21:08:07Z", "completed_at": "2026-12-15T21:14:12Z"},
            ],
        })
        assert rerun_passing == {
            "telemetry-e2e-test-shard-4-of-14": 1,
            "telemetry-e2e-test-shard-8-of-14": 2,
        }, rerun_passing

        # 0c. Full rerun (different timestamps) advances to attempt 2.
        full_rerun_passing = build_passing_job_map({
            1: [{"name": "Run Tests / e2e:test [shard 4/14]", "conclusion": "success", "started_at": "2026-12-15T20:51:37Z", "completed_at": "2026-12-15T20:59:27Z"}],
            2: [{"name": "Run Tests / e2e:test [shard 4/14]", "conclusion": "success", "started_at": "2026-12-15T21:30:00Z", "completed_at": "2026-12-15T21:37:00Z"}],
        })
        assert full_rerun_passing == {"telemetry-e2e-test-shard-4-of-14": 2}, full_rerun_passing

        # 0d. Later-attempt genuine re-execution failure invalidates older pass.
        invalidated = build_passing_job_map({
            1: [{"name": "Run Tests / e2e:test [shard 4/14]", "conclusion": "success", "started_at": "2026-12-15T20:51:37Z", "completed_at": "2026-12-15T20:59:27Z"}],
            2: [{"name": "Run Tests / e2e:test [shard 4/14]", "conclusion": "failure", "started_at": "2026-12-15T21:30:00Z", "completed_at": "2026-12-15T21:35:00Z"}],
        })
        assert invalidated == {}, invalidated

        # 0e. Missing timestamps on a passing job fail closed.
        try:
            build_passing_job_map({
                1: [{"name": "Run Tests / e2e:test [shard 4/14]", "conclusion": "success"}],
            })
            raise AssertionError("expected missing timestamps to fail closed")
        except ValueError as e:
            assert "missing started_at/completed_at" in str(e), e

        # 0f. Ambiguous duplicate shard entries in the same attempt fail closed.
        try:
            build_passing_job_map({
                1: [
                    {"name": "Run Tests / e2e:test [shard 4/14]", "conclusion": "success", "started_at": "2026-12-15T20:51:37Z", "completed_at": "2026-12-15T20:59:27Z"},
                    {"name": "Run Tests / e2e:test [shard 4/14]", "conclusion": "success", "started_at": "2026-12-15T20:52:00Z", "completed_at": "2026-12-15T21:00:00Z"},
                ],
            })
            raise AssertionError("expected ambiguous duplicate shard entry to fail closed")
        except ValueError as e:
            assert "ambiguous duplicate job entry" in str(e), e

        # 1. Positive case: matching attempt, job, head_sha, and zip digest.
        z_ok = os.path.join(tmp, "ok.zip")
        d_ok = make_zip(z_ok, base_delta)
        res = verify_and_extract_deltas(
            work_dir=os.path.join(tmp, "w1"),
            artifacts=[{"id": 1, "name": "telemetry-e2e-test-shard-1-of-20", "size_in_bytes": 100, "expired": False, "digest": d_ok}],
            passing_jobs=passing,
            zip_fetcher=lambda _id, dst: shutil.copyfile(z_ok, dst),
            run_id=100,
            max_attempt=1,
            pr_head_sha="aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
        )
        assert res["total_deltas"] == 1 and res["attempts"] == [1], res

        # 2. Negative case: wrong-attempt delta (ZIP claims attempt 2, passing job ran on attempt 1).
        bad_att = json.loads(json.dumps(base_delta))
        bad_att["evidence"]["run_attempt"] = 2
        z_bad_att = os.path.join(tmp, "bad_att.zip")
        d_bad_att = make_zip(z_bad_att, bad_att)
        try:
            verify_and_extract_deltas(
                work_dir=os.path.join(tmp, "w2"),
                artifacts=[{"id": 2, "name": "telemetry-e2e-test-shard-1-of-20", "size_in_bytes": 100, "expired": False, "digest": d_bad_att}],
                passing_jobs=passing,
                zip_fetcher=lambda _id, dst: shutil.copyfile(z_bad_att, dst),
                run_id=100,
                max_attempt=2,
                pr_head_sha="aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
            )
            raise AssertionError("expected wrong-attempt delta to fail")
        except ValueError as e:
            assert "run_attempt mismatch" in str(e), e

        # 3. Negative case: unattested artifact (shard 2/20 never passed).
        try:
            verify_and_extract_deltas(
                work_dir=os.path.join(tmp, "w3"),
                artifacts=[{"id": 3, "name": "telemetry-e2e-test-shard-2-of-20", "size_in_bytes": 100, "expired": False, "digest": d_ok}],
                passing_jobs=passing,
                zip_fetcher=lambda _id, dst: shutil.copyfile(z_ok, dst),
                run_id=100,
                max_attempt=1,
                pr_head_sha="aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
            )
            raise AssertionError("expected unattested artifact to fail")
        except ValueError as e:
            assert "unattested artifact" in str(e), e

        # 4. Negative case: tampered producing_job in ZIP.
        bad_job = json.loads(json.dumps(base_delta))
        bad_job["evidence"]["producing_job"] = "forged-job"
        z_bad_job = os.path.join(tmp, "bad_job.zip")
        d_bad_job = make_zip(z_bad_job, bad_job)
        try:
            verify_and_extract_deltas(
                work_dir=os.path.join(tmp, "w4"),
                artifacts=[{"id": 4, "name": "telemetry-e2e-test-shard-1-of-20", "size_in_bytes": 100, "expired": False, "digest": d_bad_job}],
                passing_jobs=passing,
                zip_fetcher=lambda _id, dst: shutil.copyfile(z_bad_job, dst),
                run_id=100,
                max_attempt=1,
                pr_head_sha="aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
            )
            raise AssertionError("expected tampered producing_job to fail")
        except ValueError as e:
            assert "producing_job mismatch" in str(e), e

        # 5. Negative case: ZIP digest mismatch vs GitHub API attested digest.
        try:
            verify_and_extract_deltas(
                work_dir=os.path.join(tmp, "w5"),
                artifacts=[{"id": 5, "name": "telemetry-e2e-test-shard-1-of-20", "size_in_bytes": 100, "expired": False, "digest": "sha256:" + "0" * 64}],
                passing_jobs=passing,
                zip_fetcher=lambda _id, dst: shutil.copyfile(z_ok, dst),
                run_id=100,
                max_attempt=1,
                pr_head_sha="aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
            )
            raise AssertionError("expected zip digest mismatch to fail")
        except ValueError as e:
            assert "zip SHA-256 mismatch" in str(e), e

        # 6. Negative case: missing/empty API digest must fail closed.
        try:
            verify_and_extract_deltas(
                work_dir=os.path.join(tmp, "w6"),
                artifacts=[{"id": 6, "name": "telemetry-e2e-test-shard-1-of-20", "size_in_bytes": 100, "expired": False, "digest": ""}],
                passing_jobs=passing,
                zip_fetcher=lambda _id, dst: shutil.copyfile(z_ok, dst),
                run_id=100,
                max_attempt=1,
                pr_head_sha="aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
            )
            raise AssertionError("expected missing API digest to fail")
        except ValueError as e:
            assert "missing required 64-char sha256 API digest" in str(e), e

        print("e2e-cover-promote-prepare.py --self-test: ALL 6 CASES PASSED")
        return 0
    finally:
        shutil.rmtree(tmp, ignore_errors=True)


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--self-test", action="store_true")
    ap.add_argument("--work-dir")
    ap.add_argument("--artifacts-json")
    ap.add_argument("--jobs-by-attempt-json")
    ap.add_argument("--repo")
    ap.add_argument("--run-id", type=int)
    ap.add_argument("--max-attempt", type=int)
    ap.add_argument("--pr-head-sha")
    args = ap.parse_args()

    if args.self_test:
        return run_self_test()

    artifacts = json.load(open(args.artifacts_json, encoding="utf-8"))
    raw_jobs = json.load(open(args.jobs_by_attempt_json, encoding="utf-8"))
    jobs_by_attempt = {int(k): v for k, v in raw_jobs.items()}
    passing_jobs = build_passing_job_map(jobs_by_attempt)

    def fetch_zip(art_id: int, dst: str) -> None:
        with open(dst, "wb") as fh:
            subprocess.run(
                ["gh", "api", f"repos/{args.repo}/actions/artifacts/{art_id}/zip"],
                check=True,
                stdout=fh,
            )

    manifest = verify_and_extract_deltas(
        work_dir=args.work_dir,
        artifacts=artifacts,
        passing_jobs=passing_jobs,
        zip_fetcher=fetch_zip,
        run_id=args.run_id,
        max_attempt=args.max_attempt,
        pr_head_sha=args.pr_head_sha,
    )
    print(f"Extracted {manifest['total_deltas']} independently attested e2e-cover delta(s) across attempts {manifest['attempts']}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
