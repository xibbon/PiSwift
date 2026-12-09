// Migrate a second copy of each frozen input with the tagged Node implementation.
import { copyFile, mkdtemp, readFile, rm, writeFile } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { DatabaseSync } from 'node:sqlite';
import { compareRecordedReads, readRecordedCalls } from './sqlite-fixtures.mjs';
import { mirrorV180 } from './mirror-v180.mjs';

const fixtures = new URL('../../Tests/PiSwiftDurableTests/Fixtures/', import.meta.url);
const inputs = [
  ...['tool-task', 'nested-tool', 'restart', 'prefix'].map(input => ({ name: input + '-upstream-v130', version: 1 })),
  ...['migration', 'harness', 'combined'].map(input => ({ name: input + '-upstream-v152', version: 2 })),
];
const output = new URL('v180-migrated-indexes.json', fixtures);
const directory = await mkdtemp(join(tmpdir(), 'piswift-v180-frozen-'));
const source = await mirrorV180();

function indexes(path, prefix, version) {
  const db = new DatabaseSync(path, { readOnly: true });
  try {
    if (db.prepare(`SELECT version FROM ${prefix}durable_schema`).get().version !== version) {
      throw new Error(`Expected version ${version} in ${path}`);
    }
    const result = {};
    for (const [table, fields] of [['tasks', 'kind'], ['submissions', 'request_id'], ['documents', 'kind, key_value']]) {
      result[prefix + table] = db.prepare(`SELECT id, ${fields} FROM ${prefix}${table} ORDER BY id`).all();
    }
    return result;
  } finally { db.close(); }
}

try {
  const { BACKGROUND_CONTEXT } = await source.import('packages/chord/src/context/index.ts');
  const { openNodeSqliteStorage } = await source.import('packages/durable/src/storage/sqlite/node.ts');
  const { createSqliteMigrations } = await source.import('packages/durable/src/storage/sqlite/migrations.ts');
  const { createSqliteSchema } = await source.import('packages/durable/src/storage/sqlite/schema.ts');
  const statements = Object.fromEntries(['', 'pi_'].map(prefix => [prefix,
    createSqliteMigrations(createSqliteSchema(prefix || undefined)).find(m => m.version === 3).statements]));
  const expected = { statements };
  for (const { name, version } of inputs) {
    const prefix = name === 'prefix-upstream-v130' ? 'pi_' : '';
    const path = join(directory, name + '.sqlite');
    await copyFile(new URL(name + '.sqlite', fixtures), path);
    const before = indexes(path, prefix, version);
    if (prefix) {
      // Document 33 has an encoded NUL in its family key. Both pending migrations roll back.
      let refusal;
      try { await (await openNodeSqliteStorage(path, { prefix })).close(BACKGROUND_CONTEXT); }
      catch (error) { refusal = error.message; }
      if (refusal !== 'CHECK constraint failed: an indexed string holds a lone surrogate or NUL, which plain text cannot keep') {
        throw new Error(`Expected the tagged refusal, received ${refusal}`);
      }
      expected[name] = { before, refusal, after: indexes(path, prefix, version) };
      continue;
    }
    const store = await openNodeSqliteStorage(path);
    await store.close(BACKGROUND_CONTEXT);
    expected[name] = { before, after: indexes(path, prefix, 3) };
  }
  // Verify every historical read after fixing document 33 on a separate legacy copy.
  const original = await readFile(new URL('records.json', fixtures), 'utf8');
  const { reads } = JSON.parse(original.replaceAll(String.raw`"key\u0000session"`, '"key-session"'));
  for (const [name, prefix] of [['upstream', ''], ['prefix-upstream-v130', 'pi_'], ['prefix-upstream-v140', 'pi_']]) {
    const path = join(directory, name + '-valid.sqlite');
    await copyFile(new URL(name + '.sqlite', fixtures), path);
    const db = new DatabaseSync(path);
    try {
      db.prepare(`UPDATE ${prefix}documents SET key_value = ?, record = json_set(record, '$.key', ?) WHERE id = 33`)
        .run(JSON.stringify('key-session'), 'key-session');
    } finally { db.close(); }
    const store = await openNodeSqliteStorage(path, prefix ? { prefix } : {});
    try { compareRecordedReads(await readRecordedCalls(store, reads, BACKGROUND_CONTEXT), reads, name); }
    finally { await store.close(BACKGROUND_CONTEXT); }
  }

  const json = JSON.stringify(expected, null, 2) + '\n';
  if (process.argv.includes('--check')) {
    if (json !== await readFile(output, 'utf8')) throw new Error('Frozen-file index expectation differs');
  } else { await writeFile(output, json); }
} finally {
  await source.close();
  await rm(directory, { recursive: true, force: true });
}
