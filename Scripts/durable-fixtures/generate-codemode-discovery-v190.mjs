// Capture the start and journal written by the v1.9.0 Durable host during a QuickJS run.
import assert from 'node:assert/strict';
import { readFile, writeFile } from 'node:fs/promises';
import { mirrorV190, upstreamTag } from './mirror-v190.mjs';

const source = await mirrorV190({
  dependencies: ['typebox@1.3.27', 'partial-json@0.1.7', 'diff@8.0.4', 'quickjs-wasi@3.6.2'],
});
const { BACKGROUND_CONTEXT: context } = await source.import('packages/chord/src/context/index.ts');
const { CodemodeSandbox } = await source.import('packages/codemode/src/index.ts');
const { createCodemodeTool, CodemodeRunDoc, CodemodeJournalDoc } =
  await source.import('packages/durable/src/codemode/codemode.ts');
const { Harness } = await source.import('packages/durable/src/harness/harness.ts');
const { createRegistry } = await source.import('packages/durable/src/harness/registry.ts');
const { MemoryStorage } = await source.import('packages/durable/src/storage/memory.ts');
const { createModels } = await source.import('packages/ai/src/models.ts');
const { fauxProvider, fauxAssistantMessage, fauxText, fauxToolCall } =
  await source.import('packages/ai/src/providers/faux.ts');

const code = 'const lookup = await api("notes"); return [lookup, (await describeTool("missing")) === undefined];';
const clock = 1_700_000_000_000;
crypto.getRandomValues = values => values.fill(66);
const codemode = createCodemodeTool({ sandbox: new CodemodeSandbox(), models: false });
let documents;
const registry = createRegistry();
registry.install({ name: 'codemode', tools: [{
  ...codemode,
  async execute(args, api, callContext) {
    const result = await codemode.execute(args, api, callContext);
    assert.equal(result.isError, false);
    // Read both records before Durable retires the task that owns them.
    documents = {
      start: (await api.snapshot(CodemodeRunDoc, api.taskId, callContext)).start,
      journal: await api.snapshot(CodemodeJournalDoc, api.taskId, callContext),
    };
    return result;
  },
}] });
registry.install({ name: 'notes', namespace: { name: 'notes', description: 'Notes.' }, tools: [{
  name: 'notes__read', description: 'Read a note.', deferred: true,
  parameters: { type: 'object', properties: { id: { type: 'string' } }, required: ['id'] },
  execute: async () => ({ output: [] }),
}] });

const faux = fauxProvider();
const models = createModels();
models.setProvider(faux.provider);
const harness = await Harness.open(new MemoryStorage(), { models, registry, now: () => clock }, context);
try {
  const root = await harness.root(context, { agent: { model: { provider: 'faux', modelId: 'faux-1' } } });
  faux.setResponses([
    fauxAssistantMessage([fauxToolCall('codemode', { code }, { id: 'lookup' })], { stopReason: 'toolUse' }),
    fauxAssistantMessage([fauxText('done')]),
  ]);
  const submission = await root.submit({ type: 'input', content: 'Look up notes.' }, context);
  assert.equal((await submission.wait(context)).status, 'done');
  assert.ok(documents, 'The tagged tool must finish both discovery calls');
  const { start, journal } = documents;
  assert.ok(!Object.hasOwn(start, 'namespaces'));
  assert.deepEqual(journal.entries.map(entry => entry.global.name), ['api', 'describeTool']);
  assert.match(journal.entries[0].global.outcome.value, /tools\.notes__read/);
  assert.deepEqual(journal.entries[1].global.outcome, { ok: true });

  const fixture = new URL('../../Tests/PiSwiftDurableTests/Fixtures/codemode-v190.json', import.meta.url);
  const data = JSON.stringify({ tag: upstreamTag, runVersion: CodemodeRunDoc.definition.version,
    journalVersion: CodemodeJournalDoc.definition.version, code, start, journal }, null, 2) + '\n';
  if (process.argv.includes('--check')) assert.equal(await readFile(fixture, 'utf8'), data);
  else await writeFile(fixture, data);
  console.log('Tagged v1.9.0 codemode start and discovery journal verified.');
} finally {
  await harness.close(context);
  await source.close();
}
