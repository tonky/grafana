// jest's --filter module for jest.sh: keeps the test files whose absolute path matches
// JEST_PATHS, the regex jest.sh builds of the component's test paths, and (when set)
// intersects with the exact paths listed in JEST_TARGETS_FILE so large shards never pass
// hundreds of positional paths on Jest's CLI argv. --testPathPattern would not do: jest
// drops it under --findRelatedTests and answers from the whole project.
const fs = require('node:fs');
const path = require('node:path');

const pattern = new RegExp(process.env.JEST_PATHS || '.');

let wantedFiles = null;
let wantedDirs = null;
if (process.env.JEST_TARGETS_FILE) {
  const projectRoot = process.env.JEST_PROJECT_ROOT || process.cwd();
  wantedFiles = new Map();
  wantedDirs = [];
  const missing = [];
  for (const line of fs.readFileSync(process.env.JEST_TARGETS_FILE, 'utf8').split(/\r?\n/)) {
    const trimmed = line.trim();
    if (!trimmed) {
      continue;
    }
    const abs = path.isAbsolute(trimmed) ? trimmed : path.resolve(projectRoot, trimmed);
    if (!fs.existsSync(abs)) {
      missing.push(trimmed);
      continue;
    }
    let real = abs;
    try {
      real = fs.realpathSync(abs);
    } catch {}
    let isDir = false;
    try {
      isDir = fs.statSync(real).isDirectory();
    } catch {}
    if (isDir) {
      const p1 = abs.endsWith(path.sep) ? abs : abs + path.sep;
      const p2 = real.endsWith(path.sep) ? real : real + path.sep;
      wantedDirs.push({ label: trimmed, prefixes: p1 === p2 ? [p1] : [p1, p2] });
    } else {
      wantedFiles.set(abs, trimmed);
      wantedFiles.set(real, trimmed);
    }
  }
  if (missing.length > 0) {
    throw new Error(`JEST_TARGETS_FILE contains missing target(s): ${missing.join(', ')}`);
  }
}

module.exports = async (paths) => {
  const candidatePaths = paths.filter((p) => pattern.test(p));
  if (!wantedFiles) {
    return { filtered: candidatePaths.map((test) => ({ test })) };
  }
  const allLabels = new Set([
    ...wantedFiles.values(),
    ...wantedDirs.map((d) => d.label),
  ]);
  const matchedLabels = new Set();
  const matchedPaths = new Set();

  if (wantedDirs.length > 0) {
    // When any directory is requested, canonicalize every candidate (including plain
    // matches) so symlinked siblings inside the directory and mixed file+directory labels
    // are all evaluated accurately.
    for (const p of candidatePaths) {
      let real = p;
      try {
        real = fs.realpathSync(p);
      } catch {}
      if (wantedFiles.has(p)) {
        matchedLabels.add(wantedFiles.get(p));
        matchedPaths.add(p);
      }
      if (wantedFiles.has(real)) {
        matchedLabels.add(wantedFiles.get(real));
        matchedPaths.add(p);
      }
      for (const dir of wantedDirs) {
        if (dir.prefixes.some((d) => p.startsWith(d) || real.startsWith(d))) {
          matchedLabels.add(dir.label);
          matchedPaths.add(p);
        }
      }
    }
  } else {
    // Pass 1 (file-only fast path): plain string matching without calling fs.realpathSync
    // so recording a test does not open/stat every unrelated test path discovered by Jest.
    for (const p of candidatePaths) {
      if (wantedFiles.has(p)) {
        matchedLabels.add(wantedFiles.get(p));
        matchedPaths.add(p);
      }
    }

    // Pass 2: fall back to fs.realpathSync only when a wanted file is still unmatched
    // (e.g. symlinked checkout or target alias).
    if (matchedLabels.size < allLabels.size) {
      for (const p of candidatePaths) {
        let real = p;
        try {
          real = fs.realpathSync(p);
        } catch {}
        if (wantedFiles.has(real)) {
          matchedLabels.add(wantedFiles.get(real));
          matchedPaths.add(p);
        }
      }
    }
  }

  const unmatched = [];
  for (const label of allLabels) {
    if (!matchedLabels.has(label)) {
      unmatched.push(label);
    }
  }
  if (unmatched.length > 0) {
    throw new Error(`JEST_TARGETS_FILE target(s) matched no Jest test suite: ${unmatched.join(', ')}`);
  }
  const filtered = candidatePaths
    .filter((p) => matchedPaths.has(p))
    .map((test) => ({ test }));
  return { filtered };
};
