// Generate the schema-3 expectations with v1.8.0 on a second copy of each input.
import assert from 'node:assert/strict';
import { copyFile, cp, mkdtemp, readFile, rm, writeFile } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { mirrorV170 } from './mirror-v170.mjs';
import { mirrorV180 } from './mirror-v180.mjs';
import { mirrorV190 } from './mirror-v190.mjs';
import { mirrorV1100 } from './mirror-v1100.mjs';
import { readRecordedCalls } from './sqlite-fixtures.mjs';
import { calls, checkIdentities, compareWriters, corruptions, damage, snapshot, writes } from './schema3-case.mjs';
import { buildLegacySwift } from './schema3-legacy.mjs';
import { prepareCodemodeRuns, prepareStoredResults, verifyCodemodeRuns, verifyStoredResults } from './schema3-stored-results.mjs';

const [request, supplied] = process.argv.slice(2);
const v1100 = ['--prepare-codemode-v1100', '--verify-codemode-v1100'].includes(request);
const mode = v1100 ? request.slice(0, -'-v1100'.length) : request;
const verifySwiftV4 = mode === '--verify-codemode-v190';
if (!verifySwiftV4 && !['--check', '--prepare', '--verify', '--prepare-codemode', '--verify-codemode'].includes(mode)) {
  throw new Error('Unknown schema-3 fixture mode: ' + mode);
}
const directory = mode === '--check' ? await mkdtemp(join(tmpdir(), 'piswift-schema3-')) : supplied;
const path = (name, prefix) => join(directory, prefix === undefined ? name : (prefix || 'default') + '-' + name);
const prefixes = ['', 'app_'];
const other = prefix => prefix ? '' : 'app_';
const plan = [];
const guard = 'CHECK constraint failed: an indexed string holds a lone surrogate or NUL, which plain text cannot keep';
const newer = 'SQLite schema version 3 is newer than supported version 2';
const oldSource = await mirrorV170();
const newSource = v1100 ? await mirrorV1100() : verifySwiftV4 ? await mirrorV190() : await mirrorV180();

async function tagged(source) {
  const { BACKGROUND_CONTEXT: context } = await source.import('packages/chord/src/context/index.ts');
  const { openNodeSqliteStorage } = await source.import('packages/durable/src/storage/sqlite/node.ts');
  const { openNodeJsonlStorage } = await source.import('packages/durable/src/storage/jsonl/node.ts');
  const { commitWrites } = await source.import('packages/durable/src/testing/commit-writes.ts');
  return async (file, prefix, batch, selected = calls, more = []) => {
    const store = prefix === null ? await openNodeJsonlStorage(file, context, { fsync: true })
      : await openNodeSqliteStorage(file, prefix ? { prefix } : {});
    try {
      if (batch) {
        let sequence = 1;
        for (const writes of [batch, ...more]) assert.equal(await commitWrites(store, writes, context), sequence++);
      }
      return await readRecordedCalls(store, selected, context);
    } finally { await store.close(context); }
  };
}

function step(file, prefix, action, reads, batches) {
  plan.push({ file, prefix, action, reads, batches });
}

try {
  const old = await tagged(oldSource);
  const current = await tagged(newSource);

  async function prepare(prefix) {
    const file = name => path(name, prefix);
    // Leave a populated namespace at version 2 in every database.
    const siblingWrites = structuredClone(writes);
    siblingWrites[1].value.kind = 'other.task';
    siblingWrites[2].value.requestId = 'other.request';
    siblingWrites[4].record.kind = 'other.singleton';
    siblingWrites[5].record.key = 'other.key';
    await old(file('sibling'), other(prefix), siblingWrites);
    for (const name of ['v2', 'v3', 'swift-write']) await copyFile(file('sibling'), file(name));
    const oldReads = await old(file('v2'), prefix, writes);
    const before = snapshot(file('v2'), prefix);
    checkIdentities(before, 2);
    const reads = await current(file('v3'), prefix, writes);
    assert.deepEqual(reads, oldReads);
    for (const { method, result } of reads) {
      assert.ok(result, `${method} missed its record`);
      if (method.startsWith('scan')) assert.equal(result.items.length, 1);
    }
    checkIdentities(snapshot(file('v3'), prefix), 3);
    await copyFile(file('v2'), file('tag-migrated'));
    assert.deepEqual(await current(file('tag-migrated'), prefix), reads);
    assert.deepEqual(snapshot(file('tag-migrated'), prefix), snapshot(file('v3'), prefix));
    assert.deepEqual(snapshot(file('sibling'), other(prefix)), snapshot(file('tag-migrated'), other(prefix)));
    await copyFile(file('v2'), file('swift-migrate'));
    step(file('swift-migrate'), prefix, 'read', reads);
    step(file('v3'), prefix, 'read', reads);
    step(file('swift-write'), prefix, 'write', reads);

    for (const corruption of corruptions) {
      const broken = file(corruption.name);
      await copyFile(file('v2'), broken);
      damage(broken, prefix, corruption);
      const unchanged = snapshot(broken, prefix);
      await assert.rejects(current(broken, prefix), { message: guard });
      assert.deepEqual(snapshot(broken, prefix), unchanged);
      await writeFile(broken + '.json', JSON.stringify(unchanged));
      step(broken, prefix, 'refuse', []);
    }
    const schema3 = snapshot(file('v3'), prefix);
    await assert.rejects(old(file('v3'), prefix), { message: newer });
    assert.deepEqual(snapshot(file('v3'), prefix), schema3);
  }

  if (mode === '--prepare-codemode') {
    await prepareCodemodeRuns(directory, oldSource, newSource, current);
  } else if (verifySwiftV4 || mode === '--verify-codemode') {
    await verifyCodemodeRuns(directory, newSource);
  } else if (mode !== '--verify') {
    for (const prefix of prefixes) await prepare(prefix);
    const reads = await current(path('tag-jsonl'), null, writes);
    await cp(path('tag-jsonl'), path('tag-to-swift-jsonl'), { recursive: true });
    step(path('tag-to-swift-jsonl'), null, 'read', reads);
    step(path('swift-to-tag-jsonl'), null, 'write', reads);
    await prepareStoredResults(directory, oldSource, newSource, current, step);
    await writeFile(path('plan.json'), JSON.stringify({ writes, cases: plan }));
    await writeFile(path('writes.json'), JSON.stringify(writes));
  } else {
    await verifyStoredResults(directory, newSource, current);
    const legacy = await buildLegacySwift(path('legacy-package'));
    for (const prefix of prefixes) {
      const file = name => path(name, prefix);
      const expected = snapshot(file('tag-migrated'), prefix);
      const sibling = snapshot(file('sibling'), other(prefix));
      const wanted = await current(file('tag-migrated'), prefix);

      // Take a raw snapshot before the current Node reader can migrate a Swift output.
      assert.deepEqual(snapshot(file('swift-migrate'), prefix), expected);
      for (const name of ['swift-migrate', 'swift-write', 'v3']) {
        const raw = snapshot(file(name), prefix);
        checkIdentities(raw, 3);
        compareWriters(raw, expected);
        assert.deepEqual(await current(file(name), prefix), wanted);
        legacy('refuse', file(name), prefix);
        await assert.rejects(old(file(name), prefix), { message: newer });
        assert.deepEqual(snapshot(file(name), prefix), raw);
        assert.deepEqual(snapshot(file(name), other(prefix)), sibling);
      }
      // Use the public storage from the v1.7 Swift source to create an actual schema-2 export.
      const oldFile = file('swift-v2');
      await copyFile(file('sibling'), oldFile);
      legacy('write', oldFile, prefix, path('writes.json'));
      const oldRaw = snapshot(oldFile, prefix);
      checkIdentities(oldRaw, 2);
      compareWriters(oldRaw, snapshot(file('v2'), prefix));
      assert.deepEqual(await current(oldFile, prefix), wanted);
      const migrated = snapshot(oldFile, prefix);
      compareWriters(migrated, expected);
      for (const table of ['conversations', 'tasks', 'submissions', 'documents']) {
        assert.deepEqual(migrated.rows[table].map(r => r.record), oldRaw.rows[table].map(r => r.record));
      }
      assert.deepEqual(migrated.rows.document_revisions, oldRaw.rows.document_revisions);
      assert.deepEqual(snapshot(oldFile, other(prefix)), sibling);
      for (const { name } of corruptions) {
        assert.deepEqual(snapshot(file(name), prefix), JSON.parse(await readFile(file(name) + '.json', 'utf8')));
        assert.deepEqual(snapshot(file(name), other(prefix)), sibling);
      }
    }
    const reads = await current(path('tag-jsonl'), null);
    for (const name of ['tag-to-swift-jsonl', 'swift-to-tag-jsonl']) {
      assert.deepEqual(await current(path(name), null), reads);
    }
  }
  console.log(`Schema 3 ${mode} passed for default SQLite, prefixed SQLite and format-1 JSONL`);
} finally {
  await newSource.close();
  await oldSource.close();
  if (mode === '--check') await rm(directory, { recursive: true, force: true });
}
