// Use the historical reader for frozen input and the v1.9 reader for schema 3.
import { spawnSync } from 'node:child_process';
import { readFile } from 'node:fs/promises';
import { DatabaseSync } from 'node:sqlite';
import { fileURLToPath } from 'node:url';
import { mirror } from './mirror.mjs';
import { mirrorV190 } from './mirror-v190.mjs';
import { mirrorV180 } from './mirror-v180.mjs';
import { readRecordedCalls, compareRecordedReads } from './sqlite-fixtures.mjs';

if (!process.execArgv.includes('--experimental-strip-types')) {
  const run = spawnSync(process.execPath, ['--experimental-strip-types', fileURLToPath(import.meta.url), ...process.argv.slice(2)], { stdio: 'inherit' });
  process.exit(run.status ?? 1);
}

const args = process.argv.slice(2);
const current = args.includes('--v190') || args.includes('--v180');
const [path, option, comparePath, ...extra] = args.filter(arg => arg !== '--v180' && arg !== '--v190');
if (!path || (option !== undefined && (option !== '--compare' || !comparePath)) || extra.length) {
  throw new Error('Usage: node read-sqlite.mjs <file> [--compare records.json] [--v180|--v190]');
}
const fixturePath = comparePath ?? fileURLToPath(new URL('../../Tests/PiSwiftDurableTests/Fixtures/records.json', import.meta.url));
const { reads } = JSON.parse(await readFile(fixturePath, 'utf8'));
function schemaVersion() {
  const db = new DatabaseSync(path, { readOnly: true });
  try { return db.prepare('SELECT version FROM durable_schema WHERE singleton = 1').get().version; }
  finally { db.close(); }
}
const version = schemaVersion();
if (current && version !== 3) throw new Error('Expected a current Swift export with schema 3, found ' + version);
const source = await (version < 3 ? mirror() : args.includes('--v180') ? mirrorV180() : mirrorV190());
try {
  const { openNodeSqliteStorage } = await source.import('packages/durable/src/storage/sqlite/node.ts');
  const { BACKGROUND_CONTEXT: context } = await source.import('packages/chord/src/context/index.ts');
  const storage = await openNodeSqliteStorage(path);
  let actual;
  try { actual = await readRecordedCalls(storage, reads, context); }
  finally { await storage.close(context); }
  if (option === '--compare') {
    compareRecordedReads(actual, reads);
    console.log(`Upstream SQLite reads match: ${actual.length} reads.`);
  } else {
    console.log(JSON.stringify(actual, null, 2));
  }
} finally { await source.close(); }
