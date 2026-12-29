// Measurement branch only: prints every step of the test under study, with its line, start and duration.
// Steps are reported to the runner in any case, so this adds no work in the browser or the worker.
const path = require('path');
const strip = (s) => String(s || '').replace(/\u001b\[[0-9;]*[A-Za-z]/g, '');

class I42Reporter {
  printsToStdio() {
    return false;
  }
  onTestEnd(test, result) {
    if (!test.title.startsWith('queries and expressions survive datasource switching')) {
      return;
    }
    const t0 = result.startTime.getTime();
    const head = `I42 worker=${result.workerIndex} retry=${result.retry} status=${result.status} ms=${result.duration}`;
    const out = [head];
    const walk = (steps, depth) => {
      for (const s of steps) {
        const at = s.location ? `${path.basename(s.location.file)}:${s.location.line}` : '-';
        const ms = s.duration < 0 ? 'UNFINISHED' : `${s.duration}ms`;
        out.push(`I42   ${'  '.repeat(depth)}+${s.startTime.getTime() - t0} ${ms} [${s.category}] ${strip(s.title).split('\n')[0].slice(0, 200)} (${at})${s.error ? ' ERROR' : ''}`);
        walk(s.steps, depth + 1);
      }
    };
    walk(result.steps, 0);
    for (const e of result.errors) {
      out.push(...strip(e.stack || e.message || e.value).split('\n').filter((l) => !l.includes('INFO:CONSOLE')).slice(0, 60).map((l) => `I42 err ${l}`));
    }
    console.log(out.join('\n'));
  }
}
module.exports = I42Reporter;
