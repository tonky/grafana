#!/usr/bin/env python3
"""Summarize a finished A2 3-scope run of measure-node-modules-pack.yml.

    python3 table.py <run id>                       # needs a logged-in `gh`
    python3 table.py --jobs jobs.json --records DIR # offline

Compares three arms across three scopes (frontend, ui, e2e):
  - today:     live `pnpm install` (current CI path)
  - plain-tar: one plain `tar+zstd` archive per scope (artifact + modeled R2 read)
  - v2-shared: ONE single shared bucketed v2 node_modules pack (artifact + modeled R2 read)

NOTE: For e2e, the timed verification is Playwright `--list` (explicitly labeled
**time to discovery**, not test execution), and this script asserts identical nonempty
spec lists across all 3 arms and all 3 rounds.
"""
import argparse
import json
import pathlib
import statistics
import subprocess
import sys
import tempfile
from datetime import datetime

REPO = "tonky/grafana"
SCOPES = ("frontend", "ui", "e2e")
ARMS = ("today", "plain-tar", "v2-shared")
ROUNDS = 3


def gh(*args):
    return subprocess.run(["gh", *args], check=True, stdout=subprocess.PIPE, text=True).stdout


def fetch(run_id, into):
    pages = gh("api", "--paginate", "--jq", ".jobs[]", f"repos/{REPO}/actions/runs/{run_id}/jobs?per_page=100")
    jobs = [json.loads(line) for line in pages.splitlines() if line.strip()]
    gh("run", "download", str(run_id), "-R", REPO, "-p", "measure-record-*", "-D", str(into))
    gh("run", "download", str(run_id), "-R", REPO, "-p", "measure-publish-*", "-D", str(into))
    return jobs


def epoch_ms(stamp):
    return datetime.fromisoformat(stamp.replace("Z", "+00:00")).timestamp() * 1000


def row(job, rec):
    artifact = rec["prepare_start_ms"] - rec["first_step_ms"]
    install = rec["install_end_ms"] - rec["install_start_ms"]
    out = {
        "name": job["name"],
        "started_at": job["started_at"],
        "scope": rec["scope"],
        "arm": rec["arm"],
        "round": rec["round"],
        "metric_kind": rec["metric_kind"],
        "artifact": artifact,
        "to_milestone": rec["first_test_ms"] - epoch_ms(job["started_at"]) - artifact,
        "install": install,
        "rx": rec["net_after"] - rec["net_before"],
        "e2e_specs_sha256": rec.get("e2e_specs_sha256"),
    }
    if rec["arm"] == "v2-shared":
        if rec["restore"]["outcome"] != "hit":
            raise ValueError(f"v2-shared outcome {rec['restore']['outcome']}")
        out["restore"] = rec["restore"]
        out["probe"] = rec["probe"]
        wall, probe = rec["restore"]["wall_ms"], rec["probe"]["wall_ms"]
        out["bytes"] = rec["restore"]["bytes_received"]
        out["added_low"], out["added_high"] = max(0, probe - wall), probe
    elif rec["arm"] == "plain-tar":
        if rec["plain"]["outcome"] != "hit":
            raise ValueError(f"plain-tar outcome {rec['plain']['outcome']}")
        out["plain"] = rec["plain"]
        out["probe"] = rec["probe"]
        wall, probe = rec["plain"]["wall_ms"], rec["probe"]["wall_ms"]
        out["bytes"] = rec["plain"]["bytes_received"]
        out["added_low"], out["added_high"] = max(0, probe - wall), probe
    else:
        out["bytes"] = None
        out["added_low"], out["added_high"] = 0, 0
    return out


def secs(ms):
    return "-" if ms is None else f"{ms / 1000:.1f}"


def mb(n):
    return "-" if n is None else f"{n / 1e6:.1f}"


def scope_table(scope, rows):
    milestone_col = "start→discovery s" if scope == "e2e" else "start→1st test s"
    head = [
        "job", "started (UTC)", milestone_col, "install s", "net MB",
        "local wall_ms", "pack/tar MB", "modeled R2 s",
        "install low–high s", f"{milestone_col} low–high",
    ]
    lines = [f"### Scope: `{scope}` ({'time to discovery (Playwright --list)' if scope == 'e2e' else 'time to first test (Jest)'})",
             "| " + " | ".join(head) + " |",
             "|" + " --- |" * len(head)]
    for r in rows:
        cells = [r["name"], r["started_at"][11:19], secs(r["to_milestone"]), secs(r["install"]), mb(r["rx"])]
        if r["arm"] in ("plain-tar", "v2-shared"):
            local_ms = r["restore"]["wall_ms"] if r["arm"] == "v2-shared" else r["plain"]["wall_ms"]
            cells += [
                str(local_ms),
                mb(r["bytes"]),
                secs(r["probe"]["wall_ms"]),
                f"{secs(r['install'] + r['added_low'])}–{secs(r['install'] + r['added_high'])}",
                f"{secs(r['to_milestone'] + r['added_low'])}–{secs(r['to_milestone'] + r['added_high'])}",
            ]
        else:
            cells += ["-"] * 5
        lines.append("| " + " | ".join(cells) + " |")
    return "\n".join(lines)


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("run_id", nargs="?")
    ap.add_argument("--jobs", type=pathlib.Path)
    ap.add_argument("--records", type=pathlib.Path)
    a = ap.parse_args()
    if a.jobs and a.records:
        jobs, records = json.loads(a.jobs.read_text()), a.records
    elif a.run_id:
        records = pathlib.Path(tempfile.mkdtemp(prefix="measure-a2-"))
        jobs = fetch(a.run_id, records)
    else:
        ap.error("pass a run id, or --jobs and --records")

    by_name = {j["name"]: j for j in jobs}
    recs = {}
    for p in sorted(records.rglob("record.json")):
        rec = json.loads(p.read_text())
        key = f"{rec['scope']} / {rec['arm']} r{rec['round']}"
        recs[key] = rec

    rows, bad = [], []
    for scope in SCOPES:
        for arm in ARMS:
            for rnd in range(1, ROUNDS + 1):
                name = f"{scope} / {arm} r{rnd}"
                job = by_name.get(name)
                if not job:
                    bad.append(f"{name}: job missing")
                    continue
                if job.get("conclusion") != "success":
                    bad.append(f"{name}: {job.get('conclusion') or job.get('status')}")
                    continue
                if name not in recs:
                    bad.append(f"{name}: record artifact missing")
                    continue
                try:
                    rows.append(row(job, recs[name]))
                except (KeyError, TypeError, ValueError) as e:
                    bad.append(f"{name}: incomplete record ({type(e).__name__}: {e})")

    # Verify identical nonempty e2e spec lists across all 3 arms x 3 rounds.
    e2e_hashes = {r["e2e_specs_sha256"] for r in rows if r["scope"] == "e2e"}
    if len(e2e_hashes) != 1 or None in e2e_hashes:
        bad.append(f"e2e spec list mismatch or empty across arms: {sorted(str(h) for h in e2e_hashes)}")

    # Print publish summary if present.
    pub_shared = next(records.rglob("publish-shared.json"), None)
    pub_plain = next(records.rglob("publish-plain.json"), None)
    if pub_shared and pub_plain:
        ps = json.loads(pub_shared.read_text())
        pp = json.loads(pub_plain.read_text())
        print("### Publish / Storage Summary (modeled R2 artifacts)")
        print(f"- **v2-shared (1 pack for all scopes):** pnpm={secs(ps['pnpm_install_ms'])}s, pack_warm={secs(ps['pack_warm_ms'])}s, total_warm={secs(ps['warm_wall_ms'])}s, stored={mb(ps['total_bytes'])} MB ({ps['bucket_count']} buckets = {mb(ps['bucket_bytes'])} MB + layout {mb(ps['layout_bytes'])} MB)")
        print(f"- **plain-tar (3 separate archives):** total_stored={mb(pp['total_archive_bytes'])} MB, total_archive_cpu={secs(pp['total_archive_ms'])}s, total_warm={secs(pp['total_warm_wall_ms'])}s")
        for s in SCOPES:
            sc = pp["scopes"][s]
            print(f"  - `{s}`: pnpm={secs(sc['pnpm_install_ms'])}s, tar+zstd={secs(sc['archive_ms'])}s, archive={mb(sc['archive_bytes'])} MB, nm_dirs={sc['node_modules_dirs']}")
        print()

    for scope in SCOPES:
        srows = sorted([r for r in rows if r["scope"] == scope], key=lambda r: r["started_at"])
        print(scope_table(scope, srows))
        print()
        for arm in ("plain-tar", "v2-shared"):
            today_med = statistics.median(r["install"] for r in srows if r["arm"] == "today")
            today_mile = statistics.median(r["to_milestone"] for r in srows if r["arm"] == "today")
            arows = [r for r in srows if r["arm"] == arm]
            if arows:
                inst_low = statistics.median(r["install"] + r["added_low"] for r in arows)
                inst_high = statistics.median(r["install"] + r["added_high"] for r in arows)
                mile_low = statistics.median(r["to_milestone"] + r["added_low"] for r in arows)
                mile_high = statistics.median(r["to_milestone"] + r["added_high"] for r in arows)
                print(f"  - `{scope}` `{arm}` median vs `today` ({secs(today_med)}s install / {secs(today_mile)}s milestone): install={secs(inst_low)}–{secs(inst_high)}s, milestone={secs(mile_low)}–{secs(mile_high)}s (modeled R2)")
        print()

    if len(e2e_hashes) == 1 and None not in e2e_hashes:
        print(f"e2e Playwright `--list` parity: PASS (all 9 jobs identical nonempty sha256={next(iter(e2e_hashes))[:16]})")

    if bad:
        print("\nISSUES:\n  " + "\n  ".join(bad))
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
