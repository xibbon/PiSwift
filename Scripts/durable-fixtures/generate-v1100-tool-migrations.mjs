// Apply the release definition to the original frozen inputs.
import assert from 'node:assert/strict';
import { readFile, writeFile } from 'node:fs/promises';
import { mirrorV1100, upstreamTag } from './mirror-v1100.mjs';

const directory = new URL('../../Tests/PiSwiftDurableTests/Fixtures/', import.meta.url);
const read = async name => JSON.parse(await readFile(new URL(name + '.json', directory), 'utf8'));
const source = await mirrorV1100();
try {
  const { ToolTask: { definition } } = await source.import('packages/durable/src/harness/tool.ts');
  const migrations = [];
  function migrate(sourceTag, fromVersion, input, checkpoint, recordId) {
    const result = definition.migrate(input, checkpoint, fromVersion);
    migrations.push({ sourceTag, recordId, fromVersion, input, checkpoint, toVersion: definition.version, result });
    return result;
  }
  for (const name of ['tool-task-records-v130', 'migration-records-v152']) {
    const frozen = await read(name);
    for (const item of frozen.taskMigrations ?? frozen.migrations) {
      if (item.kind && item.kind !== 'pi.tool') continue;
      const id = item.recordId ?? item.taskId;
      const raw = frozen.reads.find(call => call.method === 'task' && call.arguments[0] === id).result;
      const result = migrate(frozen.tag, raw.version, raw.input, raw.state.checkpoint, id);
      if (item.taskId) assert.deepEqual(result, { input: item.input, checkpoint: item.checkpoint });
    }
  }
  const frozen = await read('v160-record-records-v160');
  for (const item of frozen.migrations.filter(item => item.kind === 'pi.tool')) {
    assert.deepEqual(migrate(frozen.tag, item.fromVersion, item.input, item.checkpoint), item.result);
  }
  for (const call of frozen.reads.filter(call => call.method === 'task')) {
    const raw = call.result;
    if (raw?.kind === 'pi.tool' && raw.version === 4 && raw.state.checkpoint) {
      migrate(frozen.tag, 4, raw.input, raw.state.checkpoint, raw.id);
    }
  }
  // The opaque state can be explicitly null. This differs from an omitted checkpoint.
  migrate('v1.9.0', 4, { kind: 'nested', parent: 8, parentCallId: 'c1', key: 'q',
    call: { type: 'toolCall', id: 'c1/q', name: 'docs__search', arguments: {} } },
    { phase: 'parked', arguments: {}, replay: 'safe', checkpoint: null });
  const path = new URL('tool-migrations-v1100.json', directory);
  const data = '{"tag":"' + upstreamTag + '","migrations":[\n' +
    migrations.map(item => JSON.stringify(item)).join(',\n') + '\n]}\n';
  if (process.argv.includes('--check')) assert.equal(await readFile(path, 'utf8'), data);
  else await writeFile(path, data);
  console.log(upstreamTag, 'pi.tool migrations:', migrations.length);
} finally { await source.close(); }
