// Put a disposable legacy seed under the same prefix as its continuation.
// A fresh database and a schema-3 export must use the prefix from their first open.
import { existsSync, realpathSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { sep } from 'node:path';
import { DatabaseSync } from 'node:sqlite';
import { pathToFileURL } from 'node:url';

export const fixtureBackends = (process.argv.includes('--v1100') || process.argv.includes('--v190') || process.argv.includes('--v180')) ? ['sqlite', 'prefix', 'jsonl'] : ['sqlite', 'jsonl'];
export const sqliteOptions = backend => backend === 'prefix' ? { prefix: 'pi_' } : {};

export function prefixLegacyCopy(path) {
  if (!existsSync(path)) return;
  if (!realpathSync(path).startsWith(realpathSync(tmpdir()) + sep)) {
    throw new Error(`Expected a temporary SQLite copy: ${path}`);
  }
  const db = new DatabaseSync(path);
  try {
    const hasDefault = db.prepare("SELECT 1 FROM sqlite_schema WHERE name = 'durable_schema'").get();
    if (!hasDefault) return;
    const { version } = db.prepare('SELECT version FROM durable_schema').get();
    if (version > 2) throw new Error(`Current fixture writer omitted pi_ in ${path}`);
    const tables = db.prepare("SELECT name FROM sqlite_schema WHERE type = 'table' AND name NOT LIKE 'sqlite_%'").all();
    const indexes = db.prepare("SELECT name, sql FROM sqlite_schema WHERE type = 'index' AND sql IS NOT NULL").all();
    db.exec('BEGIN IMMEDIATE');
    for (const { name } of indexes) db.exec(`DROP INDEX "${name}"`);
    for (const { name } of tables) db.exec(`ALTER TABLE "${name}" RENAME TO "pi_${name}"`);
    for (const { sql } of indexes) {
      db.exec(sql.replace(/(CREATE INDEX\s+)"?(\w+)"?(\s+ON\s+)"?(\w+)"?/i, '$1pi_$2$3pi_$4'));
    }
    db.exec('COMMIT');
  } finally { db.close(); }
}

export function openContinuationSqlite(open, path) {
  if (process.env.PI_DU2_PREFIX !== '1') return open(path);
  prefixLegacyCopy(path);
  return open(path, { prefix: 'pi_' });
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  prefixLegacyCopy(process.argv[2]);
}
