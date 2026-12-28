"""Compares the footprints swc-cold-warm.sh recorded. Exit 1: the reused transform cache lost reads."""
import json, re, sys

out, n = sys.argv[1], int(sys.argv[2])
CACHE = "jest-cache-compare"
FIELDS = ("files", "dirs", "probes", "loaded", "functions", "installed", "ignored")
# What only writing a cache entry touches, whichever transformer runs: jest's own writer modules
# (measured with ts-jest on the same jest 29.7.0), and `.enact`, which holds the cache directory.
WRITER = re.compile(r"(^|[/@])(convert-source-map|imurmurhash|signal-exit|write-file-atomic)([@/.]|$)")


def excused(field, path):
    return path == ".enact" if field == "probes" else field == "installed" and bool(WRITER.search(path))


def join(at, name):
    return at if name in ("", ".") else f"{at}/{name}" if at else name


def paths(v, at=""):
    """The paths of a footprint field: {dir: {".": [names]}} trees, and [[dirs, names], ...] pairs."""
    if isinstance(v, (dict, list)) and not v:
        yield at
    elif isinstance(v, dict):
        for k, x in v.items():
            yield from paths(x, join(at, k))
    elif isinstance(v, list):
        if len(v) == 2 and all(isinstance(x, list) for x in v):
            names = list(paths(v[1]))
            yield from (join(d, name) for d in paths(v[0]) for name in names)
        else:
            for x in v:
                yield from paths(x, at)
    else:
        yield join(at, str(v))


def load(mode, i):
    try:
        targets = json.load(open(f"{out}/{mode}-{i}.json"))["targets"]
    except (OSError, KeyError, ValueError) as e:
        return None, f"{mode}-{i}: no map ({e})"
    if len(targets) != 1:
        return None, f"{mode}-{i}: {len(targets)} targets"
    (name, fp), = targets.items()
    unknown = sorted(k for k in fp if k not in FIELDS)
    return ({f: {x for x in paths(fp.get(f) or []) if x and CACHE not in x} for f in FIELDS}, fp.get("outcome"), unknown, name), None


lost = errors = 0
lost_paths = []
for i in range(n):
    got = {}
    for mode in ("cold", "cold2", "reused"):
        got[mode], why = load(mode, i)
        if why:
            print("ERROR", why); errors += 1
    if not all(got.values()):
        continue
    print(f"\n== {got['cold'][3]}  outcomes " + " ".join(f"{m}={g[1]}" for m, g in got.items()))
    if i == 0:
        print("   fields not compared:", got["cold"][2])
    # A passed run's map names no outcome.
    if any(g[1] not in (None, "passed", "Passed") for g in got.values()):
        errors += 1; print("   ERROR a run did not pass: see its .log")
    if not all(g[0]["files"] for g in got.values()):
        errors += 1; print("   ERROR a map names no file")
    for f in FIELDS:
        c, c2, r = (got[m][0][f] for m in ("cold", "cold2", "reused"))
        # Lost: read by both cold runs, not by the reused one.
        missing, more = (c & c2) - r, r - (c | c2)
        gone = {x for x in missing if not excused(f, x)}
        lost += len(gone)
        lost_paths += [f"{f}\t{x}" for x in sorted(gone)]
        print(f"   {f:9} cold={len(c):6} noise={len(c ^ c2):4} | reused lost={len(gone):4} "
              f"cache-writer={len(missing) - len(gone):4} added={len(more):4}")
        for label, s in (("lost", gone), ("added", more), ("noise", c ^ c2)):
            for x in sorted(s)[:40]:
                print(f"       {label}: {x[:200]}")
with open(f"{out}/lost.txt", "w") as fh:
    fh.writelines(f"{x}\n" for x in lost_paths)
print(f"\nverdict: the reused cache lost {lost} entries, {errors} error(s):",
      "INCOMPLETE" if errors else "a reused transform cache hides reads" if lost else "a reused transform cache records what a cold one does")
sys.exit(2 if errors else 1 if lost else 0)
