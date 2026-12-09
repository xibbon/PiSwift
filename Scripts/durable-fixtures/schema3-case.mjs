// The tagged writer creates both formats from these public writes.
import assert from 'node:assert/strict';
import { DatabaseSync } from 'node:sqlite';

const scope = { kind: 'session' };
const taskKind = '"pi.tool\\ud800🙂';
const requestId = 'owner:1';
const singleton = { kind: 'pi.live', scope };
const member = { kind: 'pi.cache', key: 'c12', scope };
export const writes = [
  { type: 'conversation', value: { id: 1 } },
  { type: 'task', value: { id: 2, conversationId: 1, kind: taskKind, version: 1, input: { label: 'first' },
    state: { status: 'pending', checkpoint: { phase: 'run' } }, background: false, abortRequested: false } },
  { type: 'submission', value: { id: 3, conversationId: 1, type: 'input', status: 'queued', requestId } },
  { type: 'submission', value: { id: 4, conversationId: 1, type: 'input', status: 'queued' } },
  ...[singleton, member].map((address, i) => ({ type: 'document.create', record: { id: 5 + i, ...address },
    content: { kind: 'base', version: 1, value: { number: i + 1 } } })),
];

export const calls = [
  ['conversation', [1]], ['task', [2]], ['scanTasks', [{ kind: taskKind }, 10, null]],
  ['submission', [3]], ['submission', [4]], ['submissionByRequest', [1, requestId]],
  ['findDocument', [singleton, 'current']], ['findDocument', [member, 'current']],
  ['scanDocuments', [{ scope, kind: member.kind, at: 'current' }, 10, null]],
  ['document', [5, 'current']], ['document', [6, 'current']],
].map(([method, args]) => ({ method, arguments: args }));

const tables = ['durable_schema', 'durable_metadata', 'record_ids', 'conversations', 'entries', 'tasks',
  'submissions', 'documents', 'document_revisions'];

// Keep record and revision JSON as stored text. This detects a rewrite during migration.
export function snapshot(path, prefix) {
  const db = new DatabaseSync(path, { readOnly: true });
  try {
    const names = tables.map(name => prefix + name);
    names.push(prefix + 'durable_schema_v3_check');
    const ddl = db.prepare(`SELECT type, name, tbl_name, sql FROM sqlite_schema
      WHERE tbl_name IN (${names.map(() => '?').join(',')}) ORDER BY type, name`).all(...names);
    const rows = Object.fromEntries(tables.map(table => [table,
      db.prepare(`SELECT * FROM ${prefix}${table} ORDER BY 1, 2`).all()]));
    const fields = { tasks: ['kind'], submissions: ['request_id'], documents: ['kind', 'key_value'] };
    const identities = Object.fromEntries(Object.entries(fields).map(([table, columns]) => {
      const values = columns.map(c => `${c}, typeof(${c}) AS ${c}_type, hex(${c}) AS ${c}_hex`).join(', ');
      return [table, db.prepare(`SELECT id, ${values} FROM ${prefix}${table} ORDER BY id`).all()];
    }));
    return JSON.parse(JSON.stringify({ rows, ddl, identities }));
  } finally { db.close(); }
}

export function checkIdentities(state, version) {
  const { rows, identities } = state;
  assert.deepEqual(rows.durable_schema, [{ singleton: 1, version }]);
  assert.deepEqual(rows.durable_metadata, [{ singleton: 1, next_id: '7', next_seq: 2 }]);
  const indexed = value => version === 2 ? JSON.stringify(value) : value;
  for (const [row, column, value] of [
    [identities.tasks[0], 'kind', taskKind], [identities.submissions[0], 'request_id', requestId],
    [identities.documents[0], 'kind', singleton.kind], [identities.documents[0], 'key_value', ''],
    [identities.documents[1], 'kind', member.kind], [identities.documents[1], 'key_value', member.key],
  ]) {
    assert.equal(row[column], indexed(value));
    assert.equal(row[column + '_type'], 'text');
    assert.equal(row[column + '_hex'], Buffer.from(indexed(value)).toString('hex').toUpperCase());
  }
  assert.equal(identities.submissions[1].request_id, null);
  assert.equal(identities.submissions[1].request_id_type, 'null');
  assert.deepEqual(rows.documents.map(row => row.family), [0, 1]);
}

// Swift and TypeScript can serialize equivalent record objects with different member order.
export function compareWriters(actual, expected) {
  function parseJSON(state) {
    const copy = structuredClone(state);
    for (const rows of Object.values(copy.rows)) for (const row of rows) {
      for (const column of ['record', 'content']) if (column in row) row[column] = JSON.parse(row[column]);
    }
    return copy;
  }
  assert.deepEqual(parseJSON(actual), parseJSON(expected));
}

export const corruptions = [
  ['tasks', 'kind', 2], ['submissions', 'request_id', 3],
  ['documents', 'kind', 5], ['documents', 'key_value', 6],
].flatMap(([table, column, id]) => [['surrogate', '\ud800'], ['nul', '\0']].map(([name, value]) =>
  ({ table, column, id, value, name: `${table}-${column}-${name}` })));

export function damage(path, prefix, { table, column, id, value }) {
  const db = new DatabaseSync(path);
  try {
    db.prepare(`UPDATE ${prefix}${table} SET ${column} = ? WHERE id = ?`).run(JSON.stringify(value), id);
    if (table === 'documents') db.prepare(`UPDATE ${prefix}${table} SET retired_at = 2 WHERE id = ?`).run(id);
  } finally { db.close(); }
}
