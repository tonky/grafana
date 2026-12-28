"""Times the two Go restores side by side, as a CI job runs them, at several request limits.
usage: restore.py <enact> <out dir> <first arm index> <reps>"""
import json, os, re, resource, shutil, subprocess, sys, time

ENACT, OUT, FIRST, REPS = sys.argv[1], sys.argv[2], int(sys.argv[3]), int(sys.argv[4])
HERE = os.path.dirname(os.path.abspath(__file__))
ARMS = [(8, 8), (32, 8), (32, 16), (32, 32)]
FORKS = {
    "grafana": ("https://grafana-cache.tonky.dev", "enact", os.path.join(HERE, "grafana/go.mod")),
    "posthog": ("https://posthog-cache.tonky.dev", "onboard", os.path.join(HERE, "posthog/livestream/go.mod")),
}

def child(cmd, env, log):
    """Forks a waiter per restore: its own rusage gives that restore's peak memory."""
    pid = os.fork()
    if pid:
        return pid
    t = time.monotonic()
    with open(log + ".out", "wb") as o, open(log + ".err", "wb") as e:
        rc = subprocess.call(cmd, env=env, stdin=subprocess.DEVNULL, stdout=o, stderr=e)
    ru = resource.getrusage(resource.RUSAGE_CHILDREN)
    mb = ru.ru_maxrss / (1024 if sys.platform == "linux" else 1024 * 1024)
    with open(log + ".time", "w") as f:
        json.dump({"rc": rc, "s": round(time.monotonic() - t, 2), "rss_mb": round(mb), "cpu_s": round(ru.ru_utime + ru.ru_stime, 1)}, f)
    os._exit(0)

def tree(root):
    n = b = 0
    for d, _, names in os.walk(root):
        for x in names:
            n += 1
            b += os.lstat(os.path.join(d, x)).st_size
    return n, b

def last_json(path):
    text = open(path, encoding="utf-8", errors="replace").read()
    at = text.find("{")
    try:
        return json.JSONDecoder().raw_decode(text[at:])[0] if at >= 0 else None
    except ValueError:
        return None

for rep in range(REPS):
    for k in range(len(ARMS)):
        mod, build = ARMS[(FIRST + rep + k) % len(ARMS)]
        for fork, (url, branch, gomod) in FORKS.items():
            d = os.path.join(OUT, f"{fork}-{rep}-{k}")
            os.makedirs(d)
            env = {k2: v for k2, v in os.environ.items() if not re.match(r"AWS_|R2_|ENACT_", k2)}
            env["ENACT_CACHE_PUBLIC_URL"] = url
            base = [ENACT, "ci", "indexed-pack"]
            t = time.monotonic()
            pids = [
                child(base + ["go-mod-restore", "--scope", f"go-mod-{branch}-Linux-X64", "--go-mod", gomod, "--gomodcache", d + "/mod", "--max-concurrency", str(mod), "--json"], env, d + "/mod-log"),
                child(base + ["go-build-restore", "--scope", f"go-build-{branch}-Linux-X64", "--target", d + "/build", "--max-concurrency", str(build), "--json"], env, d + "/build-log"),
            ]
            for p in pids:
                os.waitpid(p, 0)
            both = round(time.monotonic() - t, 2)
            row = {"fork": fork, "arm": f"{mod}/{build}", "place": k, "both_s": both}
            for part in ("mod", "build"):
                row[part] = json.load(open(f"{d}/{part}-log.time"))
                row[part]["files"], row[part]["bytes"] = tree(d + "/" + part)
                row[part]["summary"] = last_json(f"{d}/{part}-log.out")
                if row[part]["rc"]:
                    row[part]["err"] = open(f"{d}/{part}-log.err", errors="replace").read()[-300:]
            print("ROW " + json.dumps(row), flush=True)
            os.sync()
            shutil.rmtree(d, ignore_errors=True)
