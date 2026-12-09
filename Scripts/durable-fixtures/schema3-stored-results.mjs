import assert from 'node:assert/strict';
import { readFile, writeFile } from 'node:fs/promises';
import { join } from 'node:path';
import { codemodeDocuments, replayCodemode } from './schema3-codemode.mjs';

const backends = [['sqlite', ''], ['prefix', 'app_'], ['jsonl', null]];
const documentCall = id => ({ method: 'document', arguments: [id, 'current'] });

function documentWrites(docs) {
  return docs.map(({ record: { id, kind, scope, key }, version, value }) => ({
    type: 'document.create', record: { id, kind, scope, ...(key === undefined ? {} : { key }) },
    content: { kind: 'base', version, value },
  }));
}

const sidecarBatches = [
  [{ type: 'document.create', record: { id: 2, kind: 'first', scope: { kind: 'session' } },
    content: { kind: 'base', version: 1, value: { count: 1 } } }],
  [{ type: 'document.change', id: 2, content: { kind: 'base', version: 1, value: { count: 2 } } }],
  [{ type: 'document.change', id: 2, content: { kind: 'delta', version: 1, ops: [['s', ['count'], 3]] } }],
];

async function jsonlLines(file) {
  const text = await readFile(file, 'utf8');
  assert.ok(text.endsWith('\n'));
  const rows = text.trimEnd().split('\n').map(line => JSON.parse(line));
  assert.ok(rows.every(row => row.format === 1));
  return rows;
}

async function sidecarState(file, count) {
  const main = await jsonlLines(join(file, 'main.jsonl'));
  const sidecar = await jsonlLines(join(file, 'doc-2.jsonl'));
  assert.deepEqual(main.map(row => row.seq), count === 1 ? [1] : [1, 2, 3]);
  // After reclaim the first base is gone. The next append follows the new base.
  assert.deepEqual(sidecar.map(row => row.seq), count === 1 ? [1] : [2, 3]);
  return { main, sidecar };
}

export async function prepareStoredResults(directory, oldSource, newSource, current, step) {
  const modern = await codemodeDocuments(newSource, true);
  const old = await codemodeDocuments(oldSource, false);
  const cases = [];
  for (const [stage, docs, expected] of [
    ['terminal', modern.terminal, modern.expected], ['interrupted', modern.interrupted, modern.expected],
    ['legacy-terminal', old.terminal, old.expected],
  ]) {
    const batch = documentWrites(docs);
    const calls = docs.map(d => documentCall(d.record.id));
    for (const [backend, prefix] of backends) {
      const src = join(directory, `tag-${backend}-${stage}`), dest = join(directory, `swift-${backend}-${stage}`);
      const reads = await current(src, prefix, batch, calls);
      await replayCodemode(newSource, reads.map(r => r.result), expected);
      step(src, prefix, 'read', reads);
      step(dest, prefix, 'write', reads, [batch]);
      cases.push({ src, dest, prefix, calls, expected });
    }
  }
  for (const count of [1, 3]) {
    const src = join(directory, 'tag-sidecar-' + count), dest = join(directory, 'swift-sidecar-' + count);
    const batches = sidecarBatches.slice(0, count);
    const calls = [documentCall(2)];
    const reads = await current(src, null, batches[0], calls, batches.slice(1));
    assert.equal(reads[0].result.value.count, count);
    await sidecarState(src, count);
    step(src, null, 'read', reads);
    step(dest, null, 'write', reads, batches);
    cases.push({ src, dest, prefix: null, calls, count });
  }
  await writeFile(join(directory, 'stored-results.json'), JSON.stringify(cases));
}

export async function verifyStoredResults(directory, newSource, current) {
  const cases = JSON.parse(await readFile(join(directory, 'stored-results.json'), 'utf8'));
  for (const { src, dest, prefix, calls, expected, count } of cases) {
    const reference = await current(src, prefix, undefined, calls);
    const actual = await current(dest, prefix, undefined, calls);
    assert.deepEqual(actual, reference);
    if (count) assert.deepEqual(await sidecarState(dest, count), await sidecarState(src, count));
    else await replayCodemode(newSource, actual.map(r => r.result), expected);
  }
}
