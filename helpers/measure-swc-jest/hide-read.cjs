// Control for swc-cold-warm.sh, loaded with NODE_OPTIONS=--require. Makes Jest's transformer read
// $SWC_CONTROL_FILE whenever it transforms a file: a read that only a cold transform makes. A
// comparison that works must report exactly this file as lost by the reused cache.
const fs = require('node:fs');
const Module = require('node:module');
const file = process.env.SWC_CONTROL_FILE;
const load = Module._load;
const wrapped = new WeakMap();
const isTransformer = (name) => /[\\/](@swc[\\/]jest|ts-jest)[\\/]/.test(name);

function wrapInstance(t) {
  for (const name of ['process', 'processAsync']) {
    const inner = t && t[name];
    if (typeof inner === 'function') {
      t[name] = function (...args) {
        fs.readFileSync(file);
        return inner.apply(this, args);
      };
    }
  }
  return t;
}
function wrapExports(m) {
  if (wrapped.has(m)) return wrapped.get(m);
  const from = (o) => (...args) => {
    const t = o.createTransformer(...args);
    return typeof t?.then === 'function' ? t.then(wrapInstance) : wrapInstance(t);
  };
  // A new object: the module's own exports may be getters that can't be replaced.
  const out = Object.assign(Object.create(null), m);
  if (m.__esModule) Object.defineProperty(out, '__esModule', { value: true });
  if (typeof m.createTransformer === 'function') out.createTransformer = from(m);
  if (typeof m.default?.createTransformer === 'function') out.default = { ...m.default, createTransformer: from(m.default) };
  wrapped.set(m, out);
  return out;
}
Module._load = function (request, parent, isMain) {
  const m = load.apply(this, arguments);
  if (!file || !m || !/requireOrImportModule/.test(parent?.filename ?? '') || !isTransformer(request)) return m;
  return wrapExports(m);
};
