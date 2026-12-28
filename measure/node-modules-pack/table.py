#!/usr/bin/env python3
"""One table from a finished run of measure-node-modules-pack.yml.

    python3 table.py <run id>                       # needs a logged-in `gh`
    python3 table.py --jobs jobs.json --records DIR # offline

The v2 jobs restored the pack from local files, so their install time lacks the network.
Each also timed a read of the same number of bytes from the public cache (`probe`). Two
estimates of the install with R2 behind it come from that:

    low  = install + max(0, probe - restore)   the read overlaps the unpacking completely
    high = install + probe                     the read doesn't overlap it at all

They are estimates, not bounds: the probe reads other objects, and only a run whose restore
reads R2 settles a case that falls between them.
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
ARMS = ("today", "v2")
ROUNDS = 3


def gh(*args):
    return subprocess.run(["gh", *args], check=True, stdout=subprocess.PIPE, text=True).stdout


def fetch(run_id, into):
    pages = gh("api", "--paginate", "--jq", ".jobs[]", f"repos/{REPO}/actions/runs/{run_id}/jobs?per_page=100")
    jobs = [json.loads(line) for line in pages.splitlines() if line.strip()]
    gh("run", "download", str(run_id), "-R", REPO, "-p", "measure-record-*", "-D", str(into))
    return jobs


def epoch_ms(stamp):
    return datetime.fromisoformat(stamp.replace("Z", "+00:00")).timestamp() * 1000


def row(job, rec):
    """One measured job. Raises KeyError/TypeError when the record lacks a measured value."""
    artifact = rec["prepare_start_ms"] - rec["first_step_ms"]
    install = rec["install_end_ms"] - rec["install_start_ms"]
    out = {
        "name": job["name"],
        "started_at": job["started_at"],
        "arm": rec["arm"],
        "artifact": artifact,
        "to_test": rec["first_test_ms"] - epoch_ms(job["started_at"]) - artifact,
        "install": install,
        "rx": rec["net_after"] - rec["net_before"],
    }
    if rec["arm"] == "v2":
        if rec["restore"]["outcome"] != "hit":
            raise ValueError(f"restore outcome {rec['restore']['outcome']}")
        out["restore"] = rec["restore"]
        out["probe"] = rec["probe"]
        wall, probe = rec["restore"]["wall_ms"], rec["probe"]["wall_ms"]
        out["added_low"], out["added_high"] = max(0, probe - wall), probe
    return out


def secs(ms):
    return "-" if ms is None else f"{ms / 1000:.1f}"


def mb(n):
    return "-" if n is None else f"{n / 1e6:.0f}"


def table(rows):
    head = ["job", "started (UTC)", "start→1st test s", "install s", "net MB", "wall_ms", "metadata", "shards", "promote",
            "pack MB", "probe s", "install low–high s", "start→1st test low–high s"]
    lines = ["| " + " | ".join(head) + " |", "|" + " --- |" * len(head)]
    for r in rows:
        cells = [r["name"], r["started_at"][11:19], secs(r["to_test"]), secs(r["install"]), mb(r["rx"])]
        if r["arm"] == "v2":
            t = r["restore"]
            cells += [str(t[k]) for k in ("wall_ms", "metadata_wall_ms", "shard_restore_wall_ms", "promote_wall_ms")]
            cells += [mb(t["bytes_received"]), secs(r["probe"]["wall_ms"])]
            cells += [f"{secs(r[k] + r['added_low'])}–{secs(r[k] + r['added_high'])}" for k in ("install", "to_test")]
        else:
            cells += ["-"] * 8
        lines.append("| " + " | ".join(cells) + " |")
    return "\n".join(lines)


def verdict(rows, key):
    """The rule agreed beforehand: v2's slowest job must beat today's median job."""
    today = statistics.median(r[key] for r in rows if r["arm"] == "today")
    v2 = [r for r in rows if r["arm"] == "v2"]
    low, high = (max(r[key] + r[k] for r in v2) for k in ("added_low", "added_high"))
    if high < today:
        word = "v2 wins on both estimates"
    elif low >= today:
        word = "v2 loses on both estimates"
    else:
        word = "undecided: the estimates straddle today's median, so it needs a run that restores from R2"
    return f"today's median {secs(today)} s, v2's slowest {secs(low)}–{secs(high)} s: {word}"


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("run_id", nargs="?")
    ap.add_argument("--jobs", type=pathlib.Path)
    ap.add_argument("--records", type=pathlib.Path)
    a = ap.parse_args()
    if a.jobs and a.records:
        jobs, records = json.loads(a.jobs.read_text()), a.records
    elif a.run_id:
        records = pathlib.Path(tempfile.mkdtemp(prefix="measure-records-"))
        jobs = fetch(a.run_id, records)
    else:
        ap.error("give a run id, or --jobs and --records")

    recs = {}
    for path in records.rglob("record.json"):
        rec = json.loads(path.read_text())
        recs[f"{rec['arm']} {rec['round']}"] = rec
    rows, bad = [], []
    for name in (f"{arm} {n}" for n in range(1, ROUNDS + 1) for arm in ARMS):
        job = next((j for j in jobs if j["name"] == name), None)
        if job is None or job["conclusion"] != "success" or name not in recs:
            bad.append(f"{name}: job {job['conclusion'] if job else 'missing'}, record {'present' if name in recs else 'missing'}")
            continue
        try:
            rows.append(row(job, recs[name]))
        except (KeyError, TypeError, ValueError) as e:
            bad.append(f"{name}: incomplete record ({type(e).__name__}: {e})")
    rows.sort(key=lambda r: r["started_at"])
    print(table(rows))
    print("\nv2's start→1st test leaves out its artifact download "
          f"({', '.join(secs(r['artifact']) + ' s' for r in rows if r['arm'] == 'v2') or 'none'}). "
          "Its wall_ms and phases read local files; net MB is what the machine received during the install step.")
    if bad:
        print("\nNO VERDICT, the measurement failed for:\n  " + "\n  ".join(bad))
        return 1
    order = [r["arm"] for r in rows]
    if order != list(ARMS) * ROUNDS:
        print(f"\nWarning: the jobs did not alternate, they ran as {order}")
    print(f"\ninstall step: {verdict(rows, 'install')}")
    print(f"job start → first test: {verdict(rows, 'to_test')}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
