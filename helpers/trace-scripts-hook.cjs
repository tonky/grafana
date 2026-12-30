'use strict';

// Board 302 Step 1: lightweight NODE_OPTIONS --require hook that records
// network-loaded .js/.mjs script URLs per Playwright test (zero HAR bodies,
// zero V8 coverage, zero upstream test edits).
//
// Activated only when GRAFANA_E2E_TRACE_SCRIPTS=1 (wired in helpers/playwright.sh).

const fs = require('fs');
const path = require('path');
const Module = require('module');

if (process.env.GRAFANA_E2E_TRACE_SCRIPTS !== '1') {
  return;
}

const HOOK_KEY = Symbol.for('grafana.enact.traceScriptsHook.installed');
if (globalThis[HOOK_KEY]) {
  return;
}
globalThis[HOOK_KEY] = true;

const SETUP_PROJECTS = new Set([
  'authenticate',
  'createUserAndAuthenticate',
  'dashboard-cujs-setup',
]);
const TEARDOWN_PROJECTS = new Set(['dashboard-cujs-teardown']);

const repoRoot = process.env.GRAFANA_E2E_TRACE_REPO_ROOT || process.cwd();
const outBase = process.env.GRAFANA_E2E_TRACE_SCRIPTS_OUT || '';
const workerIndex =
  process.env.TEST_WORKER_INDEX !== undefined ? String(process.env.TEST_WORKER_INDEX) : null;
const isWorker = workerIndex !== null;

const hookedProtos = new WeakSet();
const hookedContexts = new WeakSet();
const hookedPages = new WeakSet();
const pageMeta = new WeakMap();
const contextMeta = new WeakMap();

let playwrightTestApi = null;
let currentTestInfoFn = null;
let testInfoSource = 'none';
let lazyLookupAttempted = false;
let diagNotes = [];
let loadedSpecFromRequire = null;
let lastKnownTestInfo = null;
let activeRecord = null;
let flushed = false;
let recordSeq = 0;
let inNewPageDepth = 0;

/** @type {Map<string, any>} */
const records = new Map();

const PLAYWRIGHT_ENTRY_RE = /(?:^|[\\/])(?:@playwright[\\/]test|playwright|playwright-core)(?:[\\/]index\.[cm]?js|[\\/]test\.[cm]?js)?$/;
const PLAYWRIGHT_TEST_RE = /(?:@playwright[\\/]test|playwright[\\/]test|playwright[\\/]lib[\\/]common[\\/]globals|playwright[\\/]lib[\\/]index)/;

function isPlaywrightBrowserModule(request) {
  if (typeof request !== 'string') return false;
  return PLAYWRIGHT_ENTRY_RE.test(request) || request === '@playwright/test' || request === 'playwright' || request === 'playwright-core' || request === 'playwright/test';
}

function tryCaptureTestApi(exported, hint) {
  if (!exported || typeof exported !== 'object') return false;
  if (!playwrightTestApi && exported.test && typeof exported.test.info === 'function') {
    playwrightTestApi = exported.test;
    testInfoSource = `test.info:${hint}`;
    return true;
  }
  if (!currentTestInfoFn && typeof exported.currentTestInfo === 'function') {
    currentTestInfoFn = exported.currentTestInfo;
    if (testInfoSource === 'none') {
      testInfoSource = `currentTestInfo:${hint}`;
    }
    return true;
  }
  if (!playwrightTestApi && typeof exported.info === 'function' && exported.expect) {
    playwrightTestApi = exported;
    testInfoSource = `exported.info:${hint}`;
    return true;
  }
  return false;
}

function scanRequireCache() {
  try {
    const cache = require.cache || Module._cache || {};
    const keys = Object.keys(cache);
    for (const k of keys) {
      if (!/playwright/i.test(k)) continue;
      const mod = cache[k];
      const exp = mod && mod.exports;
      if (!exp || (typeof exp !== 'object' && typeof exp !== 'function')) continue;
      if (typeof exp.currentTestInfo === 'function') {
        currentTestInfoFn = exp.currentTestInfo;
        testInfoSource = `currentTestInfo:cache:${path.basename(k)}`;
        return true;
      }
      if (exp.test && typeof exp.test.info === 'function') {
        playwrightTestApi = exp.test;
        testInfoSource = `test.info:cache:${path.basename(k)}`;
        return true;
      }
      if (typeof exp.info === 'function' && exp.expect) {
        playwrightTestApi = exp;
        testInfoSource = `exported.info:cache:${path.basename(k)}`;
        return true;
      }
    }
    const pwKeys = keys.filter((k) => /playwright/i.test(k)).map((k) => path.basename(k));
    diagNotes.push(`cache_pw=${pwKeys.slice(0, 12).join(',')}`);
  } catch (err) {
    diagNotes.push(`cache_err=${err && err.message}`);
  }
  return false;
}

function lazyLookupTestApi() {
  if (playwrightTestApi || currentTestInfoFn) return;
  if (scanRequireCache()) return;
  if (lazyLookupAttempted) return;
  lazyLookupAttempted = true;
  try {
    const req = Module.createRequire(path.join(repoRoot, 'package.json'));
    const candidates = ['@playwright/test', 'playwright/test'];
    for (const id of candidates) {
      try {
        const mod = req(id);
        if (tryCaptureTestApi(mod, `lazy:${id}`)) return;
        const keys = mod && typeof mod === 'object' ? Object.keys(mod).slice(0, 10).join(',') : typeof mod;
        diagNotes.push(`mod_${id}_keys=${keys}`);
      } catch (err) {
        diagNotes.push(`req_${id}_err=${err && err.code || err && err.message}`);
      }
    }
  } catch (err) {
    diagNotes.push(`createReq_err=${err && err.message}`);
  }
}

function relPath(absOrRel) {
  if (!absOrRel || typeof absOrRel !== 'string') return '';
  if (!path.isAbsolute(absOrRel)) return absOrRel.replace(/\\/g, '/');
  return path.relative(repoRoot, absOrRel).replace(/\\/g, '/');
}

function safeTestInfo() {
  if (!playwrightTestApi && !currentTestInfoFn) {
    lazyLookupTestApi();
  }
  if (currentTestInfoFn) {
    try {
      const info = currentTestInfoFn();
      if (info) {
        lastKnownTestInfo = info;
        return info;
      }
    } catch (_) {
      // Outside a test/hook context.
    }
  }
  if (playwrightTestApi && typeof playwrightTestApi.info === 'function') {
    try {
      const info = playwrightTestApi.info();
      if (info) {
        lastKnownTestInfo = info;
        return info;
      }
    } catch (_) {
      // Outside a test/hook context.
    }
  }
  return null;
}

function extractEntrySpec(info) {
  // 1. Walk Playwright's internal FileSuite parent chain (always the loaded entry spec file).
  try {
    let suite = info._test && info._test.parent;
    while (suite && suite.parent && suite.parent.parent) {
      suite = suite.parent;
    }
    if (suite && suite.location && typeof suite.location.file === 'string' && suite.location.file) {
      return { spec: relPath(suite.location.file), source: 'file_suite' };
    }
  } catch (_) {
    // Fall through to titlePath / other strategies.
  }

  // 2. titlePath[0] in Playwright is the file suite title (relative to project.testDir).
  try {
    if (
      Array.isArray(info.titlePath) &&
      typeof info.titlePath[0] === 'string' &&
      /\.spec\.[cm]?[jt]s$/.test(info.titlePath[0]) &&
      info.project &&
      typeof info.project.testDir === 'string'
    ) {
      const candidate = path.resolve(info.project.testDir, info.titlePath[0]);
      return { spec: relPath(candidate), source: 'title_path' };
    }
  } catch (_) {
    // Fall through.
  }

  // 3. Most recently loaded .spec.{ts,js} file via require/worker loader.
  if (loadedSpecFromRequire) {
    return { spec: relPath(loadedSpecFromRequire), source: 'module_load' };
  }

  // 4. Fallback: testInfo.file (note: may be a helper like dashboard-navigation-cuj.ts).
  if (info.file) {
    return { spec: relPath(info.file), source: 'test_info_file' };
  }

  return { spec: '', source: 'none' };
}

function detectPhase(info, via) {
  const project = (info && info.project && info.project.name) || '';
  if (SETUP_PROJECTS.has(project)) return 'setup';
  if (TEARDOWN_PROJECTS.has(project)) return 'teardown';
  if (info) {
    const desc = String(info._runnableDescription || info._currentHookType || '');
    if (/beforeAll/i.test(desc)) return 'beforeAll';
    if (/afterAll/i.test(desc)) return 'afterAll';
    // In Playwright, inside test.beforeAll, testInfo.title may be empty or a hook name.
    if (typeof info.status === 'undefined' && via === 'browser.newPage') {
      return 'beforeAll';
    }
  }
  return 'test';
}

function detectHookTypeFromStack() {
  try {
    const stack = new Error().stack || '';
    if (stack.includes('beforeAll')) return 'beforeAll';
    if (stack.includes('afterAll')) return 'afterAll';
    if (stack.includes('beforeEach')) return 'beforeEach';
    if (stack.includes('afterEach')) return 'afterEach';
  } catch (_) {
    // Ignore.
  }
  return '';
}

function makeRecordKey(info, phase, extraSuffix) {
  const project = (info && info.project && info.project.name) || 'unknown';
  const entry = info ? extractEntrySpec(info) : { spec: relPath(loadedSpecFromRequire || ''), source: 'none' };
  const titlePath = info && Array.isArray(info.titlePath) ? info.titlePath.slice(1).join(' > ') : '';
  const title = (info && info.title) || titlePath || '';
  const retry = info && typeof info.retry === 'number' ? info.retry : 0;
  const suffix = extraSuffix ? `::${extraSuffix}` : '';
  return `${project}::${entry.spec}::${phase}::${title}::r${retry}${suffix}`;
}

function getOrCreateRecord(info, phase, via) {
  const project = (info && info.project && info.project.name) || 'unknown';
  const entry = info ? extractEntrySpec(info) : { spec: relPath(loadedSpecFromRequire || ''), source: 'none' };
  const defFile = info && info.file ? relPath(info.file) : '';
  const titlePath = info && Array.isArray(info.titlePath) ? info.titlePath.slice(1).join(' > ') : '';
  const title = (info && info.title) || titlePath || '';
  const retry = info && typeof info.retry === 'number' ? info.retry : 0;
  const key = makeRecordKey(info, phase, '');

  let rec = records.get(key);
  if (!rec) {
    rec = {
      seq: ++recordSeq,
      worker: workerIndex,
      project,
      phase,
      spec: entry.spec,
      spec_source: entry.source,
      def_file: defFile,
      title,
      retry,
      test_info: info || null,
      status: 'unknown',
      recording_status: 'not_recorded',
      scripts: new Set(),
      script_types: {},
      page_sources: new Set(),
      extra_page_scripts: new Set(),
      default_page_scripts: new Set(),
    };
    records.set(key, rec);
  }
  if (via) {
    rec.page_sources.add(via);
  }
  // Keep latest test_info reference so we read final status on flush.
  if (info) {
    rec.test_info = info;
  }
  activeRecord = rec;
  return rec;
}

function snapshotStatus(rec) {
  if (!rec || !rec.test_info) return rec ? rec.status : 'unknown';
  try {
    const s = rec.test_info.status;
    if (s) return String(s);
  } catch (_) {
    // Ignore.
  }
  return rec.status || 'unknown';
}

function normalizeScriptUrl(rawUrl) {
  if (!rawUrl || typeof rawUrl !== 'string') return '';
  try {
    const u = new URL(rawUrl);
    if (u.hostname === '127.0.0.1' || u.hostname === 'localhost') {
      return u.pathname.replace(/^\//, '');
    }
    return `${u.origin}${u.pathname}`;
  } catch (_) {
    return rawUrl.split('?')[0].split('#')[0];
  }
}

function isScriptResponse(res) {
  try {
    const req = res.request();
    const rtype = req && typeof req.resourceType === 'function' ? req.resourceType() : '';
    if (rtype === 'script') return true;
    const rawUrl = res.url();
    const clean = rawUrl.split('?')[0].split('#')[0];
    return clean.endsWith('.js') || clean.endsWith('.mjs');
  } catch (_) {
    return false;
  }
}

function handleResponse(res, sourceObj, sourceKind) {
  try {
    if (!isScriptResponse(res)) return;
    const rawUrl = res.url();
    const norm = normalizeScriptUrl(rawUrl);
    if (!norm) return;

    const meta =
      (sourceKind === 'page' ? pageMeta.get(sourceObj) : contextMeta.get(sourceObj)) || {};

    let info = safeTestInfo();
    let rec = null;

    const isClosedPage =
      sourceKind === 'page' &&
      typeof sourceObj.isClosed === 'function' &&
      sourceObj.isClosed();

    if (isClosedPage && meta.ownerRecord) {
      // Closed page: never leak late responses into a subsequent test.
      rec = meta.ownerRecord;
    } else if (meta.via === 'browser.newPage' && meta.originPhase === 'beforeAll' && meta.ownerRecord) {
      // Extra page opened via browser.newPage() in beforeAll: keep pinned to that record.
      rec = meta.ownerRecord;
    } else if (info) {
      const phase = detectPhase(info, meta.via);
      rec = getOrCreateRecord(info, phase, meta.via || sourceKind);
      meta.ownerRecord = rec;
    } else if (meta.ownerRecord) {
      rec = meta.ownerRecord;
    } else if (lastKnownTestInfo) {
      const phase = detectPhase(lastKnownTestInfo, meta.via);
      rec = getOrCreateRecord(lastKnownTestInfo, phase, meta.via || sourceKind);
      meta.ownerRecord = rec;
    } else if (activeRecord) {
      rec = activeRecord;
    } else {
      rec = getOrCreateRecord(null, 'unattributed', meta.via || sourceKind);
    }

    rec.scripts.add(norm);
    if (meta.via === 'browser.newPage') {
      rec.extra_page_scripts.add(norm);
    } else if (meta.via === 'default' || meta.via === 'browser.newContext' || meta.via === 'context.page') {
      rec.default_page_scripts.add(norm);
    }
    try {
      const rtype = res.request().resourceType();
      rec.script_types[rtype] = (rec.script_types[rtype] || 0) + 1;
    } catch (_) {
      // Ignore.
    }
  } catch (_) {
    // Never break tests from the hook.
  }
}

function attachPage(page, via, originInfo, originPhase, originRecord) {
  if (!page || typeof page !== 'object') return;
  if (hookedPages.has(page)) {
    // If context.on('page') attached first during browser.newPage(), upgrade the tag.
    if (via === 'browser.newPage') {
      const existing = pageMeta.get(page);
      if (existing) {
        existing.via = 'browser.newPage';
        if (originPhase) existing.originPhase = originPhase;
        if (originRecord) existing.ownerRecord = originRecord;
      }
    }
    return;
  }
  hookedPages.add(page);

  const meta = {
    via: via || 'page',
    originInfo: originInfo || null,
    originPhase: originPhase || '',
    ownerRecord: originRecord || null,
  };
  pageMeta.set(page, meta);

  if (typeof page.on === 'function') {
    page.on('response', (res) => handleResponse(res, page, 'page'));
  }
}

function attachContext(ctx, via, originInfo, originPhase, originRecord) {
  if (!ctx || typeof ctx !== 'object') return;
  if (hookedContexts.has(ctx)) return;
  hookedContexts.add(ctx);

  const meta = {
    via: via || 'browser.newContext',
    originInfo: originInfo || null,
    originPhase: originPhase || '',
    ownerRecord: originRecord || null,
  };
  contextMeta.set(ctx, meta);

  if (typeof ctx.on === 'function') {
    // Capture page-less / service-worker / iframe responses at context level too.
    ctx.on('response', (res) => handleResponse(res, ctx, 'context'));
    ctx.on('page', (page) => {
      const pInfo = safeTestInfo() || meta.originInfo;
      const pPhase = pInfo ? detectPhase(pInfo, via) : meta.originPhase;
      attachPage(page, via === 'browser.newPage' ? 'browser.newPage' : 'context.page', pInfo, pPhase, meta.ownerRecord);
    });
  }

  if (typeof ctx.pages === 'function') {
    try {
      for (const p of ctx.pages()) {
        attachPage(p, via === 'browser.newPage' ? 'browser.newPage' : 'context.page', meta.originInfo, meta.originPhase, meta.ownerRecord);
      }
    } catch (_) {
      // Ignore.
    }
  }
}

function wrapBrowserProto(proto) {
  if (!proto || typeof proto !== 'object' || hookedProtos.has(proto)) return;
  hookedProtos.add(proto);

  if (typeof proto.newContext === 'function') {
    const origNewContext = proto.newContext;
    proto.newContext = async function wrappedNewContext(...args) {
      const via = inNewPageDepth > 0 ? 'browser.newPage' : 'browser.newContext';
      const originInfo = safeTestInfo();
      const stackHook = detectHookTypeFromStack();
      const originPhase = stackHook || detectPhase(originInfo, via);
      const originRecord = originInfo ? getOrCreateRecord(originInfo, originPhase, via) : null;
      const ctx = await origNewContext.apply(this, args);
      attachContext(ctx, via, originInfo, originPhase, originRecord);
      return ctx;
    };
  }

  if (typeof proto.newPage === 'function') {
    const origNewPage = proto.newPage;
    proto.newPage = async function wrappedNewPage(...args) {
      const originInfo = safeTestInfo();
      const stackHook = detectHookTypeFromStack();
      const originPhase = stackHook || detectPhase(originInfo, 'browser.newPage');
      const originRecord = originInfo ? getOrCreateRecord(originInfo, originPhase, 'browser.newPage') : null;
      inNewPageDepth++;
      let page;
      try {
        page = await origNewPage.apply(this, args);
      } finally {
        inNewPageDepth--;
      }
      try {
        const ctx = typeof page.context === 'function' ? page.context() : null;
        if (ctx) {
          attachContext(ctx, 'browser.newPage', originInfo, originPhase, originRecord);
        }
      } catch (_) {
        // Ignore.
      }
      attachPage(page, 'browser.newPage', originInfo, originPhase, originRecord);
      return page;
    };
  }
}

function wrapBrowserType(browserType) {
  if (!browserType || typeof browserType !== 'object') return;
  const proto = Object.getPrototypeOf(browserType);
  if (!proto || hookedProtos.has(proto)) return;
  hookedProtos.add(proto);

  if (typeof proto.launch === 'function') {
    const origLaunch = proto.launch;
    proto.launch = async function wrappedLaunch(...args) {
      const browser = await origLaunch.apply(this, args);
      if (browser && typeof browser === 'object') {
        wrapBrowserProto(Object.getPrototypeOf(browser));
      }
      return browser;
    };
  }

  if (typeof proto.launchPersistentContext === 'function') {
    const origLaunchPersistent = proto.launchPersistentContext;
    proto.launchPersistentContext = async function wrappedLaunchPersistent(...args) {
      const originInfo = safeTestInfo();
      const stackHook = detectHookTypeFromStack();
      const originPhase = stackHook || detectPhase(originInfo, 'persistent');
      const originRecord = originInfo ? getOrCreateRecord(originInfo, originPhase, 'persistent') : null;
      const ctx = await origLaunchPersistent.apply(this, args);
      attachContext(ctx, 'persistent', originInfo, originPhase, originRecord);
      return ctx;
    };
  }
}

function serializeRecord(rec) {
  const status = snapshotStatus(rec);
  const scripts = Array.from(rec.scripts).sort();
  let recordingStatus = 'ok';
  if (scripts.length === 0) {
    recordingStatus = 'not_recorded';
  } else if (rec.retry > 0 || status === 'skipped' || status === 'timedOut' || status === 'failed' || status === 'interrupted') {
    recordingStatus = 'incomplete';
  }
  const hasMainBundle = scripts.some((s) => s.startsWith('public/build/'));
  return {
    seq: rec.seq,
    pid: process.pid,
    worker: rec.worker,
    test_info_source: testInfoSource,
    ...(testInfoSource === 'none' && diagNotes.length > 0 ? { diag: diagNotes.slice(0, 4) } : {}),
    project: rec.project,
    phase: rec.phase,
    spec: rec.spec,
    spec_source: rec.spec_source,
    def_file: rec.def_file,
    title: rec.title,
    retry: rec.retry,
    status,
    recording_status: recordingStatus,
    has_main_bundle: hasMainBundle,
    script_count: scripts.length,
    page_sources: Array.from(rec.page_sources).sort(),
    default_page_script_count: rec.default_page_scripts.size,
    extra_page_script_count: rec.extra_page_scripts.size,
    script_types: rec.script_types,
    scripts,
  };
}

function flush() {
  if (flushed) return;
  flushed = true;
  if (!isWorker || records.size === 0) return;

  const lines = [];
  for (const rec of records.values()) {
    lines.push(JSON.stringify(serializeRecord(rec)));
  }

  if (outBase) {
    try {
      const target = outBase.endsWith('.jsonl')
        ? `${outBase.slice(0, -6)}.w${workerIndex}.jsonl`
        : `${outBase}.w${workerIndex}.jsonl`;
      fs.mkdirSync(path.dirname(target), { recursive: true });
      fs.appendFileSync(target, lines.join('\n') + '\n', 'utf8');
    } catch (err) {
      process.stderr.write(`[script-trace] write failed: ${err && err.message ? err.message : err}\n`);
    }
  } else {
    for (const line of lines) {
      process.stderr.write(`[script-trace] ${line}\n`);
    }
  }
}

if (isWorker) {
  process.on('beforeExit', flush);
  process.on('exit', flush);
}

const origLoad = Module._load;
Module._load = function wrappedLoad(request, parent, isMain) {
  if (typeof request === 'string' && /\.spec\.[cm]?[jt]s$/.test(request)) {
    try {
      const resolved = Module._resolveFilename(request, parent, isMain);
      loadedSpecFromRequire = resolved;
    } catch (_) {
      loadedSpecFromRequire = request;
    }
  }
  const exported = origLoad.apply(this, arguments);
  try {
    if (exported && typeof exported === 'object' && typeof request === 'string') {
      if (isPlaywrightBrowserModule(request) && exported && typeof exported === 'object') {
        if (exported.chromium) wrapBrowserType(exported.chromium);
        if (exported.firefox) wrapBrowserType(exported.firefox);
        if (exported.webkit) wrapBrowserType(exported.webkit);
      }
      if (!playwrightTestApi && !currentTestInfoFn && (typeof request === 'string' && /playwright/i.test(request))) {
        tryCaptureTestApi(exported, `load:${path.basename(request)}`);
      }
    }
  } catch (_) {
    // Ignore inspection errors.
  }
  return exported;
};
