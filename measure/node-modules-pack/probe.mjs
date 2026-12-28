// Read probe: how long does pulling as many bytes as the pack holds take from the fork's
// public cache, the path production restores read from?
//
//   node probe.mjs <bytes> <out.json>
//
// It reads, anonymously and with range requests, the head of shards that production already
// published (the go-build pack: 16 shards of about 80 MB, the same shard count as the v2
// pack), eight at a time over HTTP/1.1 as the restore does, and throws the bytes away.
// It writes nothing remotely.
import { execFile } from 'node:child_process';
import { writeFileSync } from 'node:fs';
import { promisify } from 'node:util';
import { zstdDecompressSync } from 'node:zlib';

const run = promisify(execFile);
const base = process.env.ENACT_CACHE_PUBLIC_URL;
const [wantArg, out] = process.argv.slice(2);
const want = Number(wantArg);
if (!base || !out || !Number.isFinite(want) || want <= 0) {
  throw new Error('usage: ENACT_CACHE_PUBLIC_URL=... node probe.mjs <bytes> <out.json>');
}
const NAMESPACE = 'indexed-pack/v1';
const SCOPE = 'go-build-enact-Linux-X64';
const CONCURRENCY = 8;
const MAX_RANGE = 24 * 1024 * 1024; // the restore's own range limit

async function get(key) {
  const res = await fetch(`${base}/${key}`);
  if (!res.ok) {
    throw new Error(`${key}: HTTP ${res.status}`);
  }
  return Buffer.from(await res.arrayBuffer());
}

const pointer = JSON.parse(await get(`${NAMESPACE}/pointers/${SCOPE}.json`));
const manifest = JSON.parse(zstdDecompressSync(await get(pointer.manifest_key)));
const shards = Object.values(manifest.shards)
  .map((s) => ({ hex: Buffer.from(s.sha256).toString('hex'), bytes: s.bytes }))
  .sort((a, b) => b.bytes - a.bytes)
  .slice(0, 16);
const share = Math.ceil(want / shards.length);
if (shards.some((s) => s.bytes < share)) {
  throw new Error(`the public shards are smaller than the ${share} bytes wanted from each`);
}

// One curl per shard, reading its ranges one after another on one connection.
async function readShard({ hex }) {
  const args = ['--http1.1', '-sS', '--fail'];
  for (let start = 0; start < share; start += MAX_RANGE) {
    const end = Math.min(start + MAX_RANGE, share) - 1;
    if (start > 0) {
      args.push('--next', '--http1.1', '-sS', '--fail');
    }
    args.push('-r', `${start}-${end}`, '-o', '/dev/null');
    args.push('-w', '%{http_code} %{size_download} %header{cf-cache-status}\\n');
    args.push(`${base}/${NAMESPACE}/shards/${hex}.engopak2`);
  }
  const { stdout } = await run('curl', args);
  return stdout.trim().split('\n').map((line) => line.split(' '));
}

const queue = [...shards];
const replies = [];
const t0 = performance.now();
await Promise.all(
  Array.from({ length: CONCURRENCY }, async () => {
    for (let s = queue.shift(); s; s = queue.shift()) {
      replies.push(...(await readShard(s)));
    }
  })
);
const wallMs = Math.round(performance.now() - t0);
const bytes = replies.reduce((sum, [, size]) => sum + Number(size), 0);
if (replies.some(([code]) => code !== '206') || bytes < want) {
  throw new Error(`short or unexpected replies: ${bytes} of ${want} bytes, ${JSON.stringify(replies)}`);
}
const cacheStatus = {};
for (const [, , status = 'none'] of replies) {
  cacheStatus[status] = (cacheStatus[status] ?? 0) + 1;
}
const result = { wall_ms: wallMs, bytes, requests: replies.length, concurrency: CONCURRENCY, cache_status: cacheStatus };
writeFileSync(out, `${JSON.stringify(result)}\n`);
console.log(result);
