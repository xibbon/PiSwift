// Run the tag's JavaScript and Harness. Exchange active tasks at three durable boundaries.
import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import { cp, mkdtemp, readFile, rm, writeFile } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { setImmediate } from 'node:timers/promises';
import { fileURLToPath } from 'node:url';
import { fixFixtureTiming } from './continuation-tag.mjs';
import { mirrorV1100, upstreamTag } from './mirror-v1100.mjs';
import { sqliteOptions } from './prefix-continuation.mjs';

const root = fileURLToPath(new URL('../../', import.meta.url));
const fixture = join(root, 'Tests/PiSwiftDurableTests/Fixtures/codemode-v1100.json');
const directory = await mkdtemp(join(tmpdir(), 'du1b-'));
const source = await mirrorV1100({
  dependencies: ['typebox@1.3.27', 'partial-json@0.1.7', 'diff@8.0.4', 'quickjs-wasi@3.6.2'],
});
const load = name => source.import('packages/' + name + '.ts');
const { BACKGROUND_CONTEXT: ctx } = await load('chord/src/context/index');
const { CodemodeSandbox } = await load('codemode/src/index');
const { createCodemodeTool, CodemodeRunDoc, CodemodeJournalDoc } = await load('durable/src/codemode/codemode');
const { Harness } = await load('durable/src/harness/harness');
const { createRegistry } = await load('durable/src/harness/registry');
const { AssistantEntry } = await load('durable/src/entries');
const { ToolTask } = await load('durable/src/harness/tool');
const { LiveDoc } = await load('durable/src/harness/live');
const { createModels } = await load('ai/src/models');
const { fauxAssistantMessage, fauxToolCall } = await load('ai/src/providers/faux');
const { openNodeSqliteStorage } = await load('durable/src/storage/sqlite/node');
const { openNodeJsonlStorage } = await load('durable/src/storage/jsonl/node');

const open = ({ path, backend }) => backend === 'jsonl' ? openNodeJsonlStorage(path, ctx)
  : openNodeSqliteStorage(path, sqliteOptions(backend));
const tasks = async store => (await store.scanTasks({ order: 'ascending' }, 10, undefined, ctx)).items;
const stages = { empty: 1000, live: 1000, pending: 1000, installed: 2000, resolved: 3000, missing: 4000 };
const code = 'const before = await api("docs"); const hit = await tools.Docs.Search({}); ' +
  'const after = await api("docs"); return [before, hit.id, after, await tools.docs__missing({}).catch(e => e.message)];';
const fingerprint = 'du1b-logical-v1';
let now;
const restore = fixFixtureTiming(() => now, true);

async function seed(harness, script) {
  const root = await harness.root(ctx, { agent: { model: { provider: 'faux', modelId: 'faux-1' } } });
  const assistant = fauxAssistantMessage([fauxToolCall('codemode', { code: script }, { id: 'script' })],
    { stopReason: 'toolUse', timestamp: now });
  await root.commit(async tx => {
    const entry = await tx.appendEntry(AssistantEntry, root.id, { model: [assistant] });
    const taskId = await tx.createTask(ToolTask, { kind: 'model', assistant: entry.id, callId: 'script' },
      { ownership: { kind: 'conversation' }, conversationId: root.id });
    (await tx.doc(LiveDoc, root.id)).tools = [{ callId: 'script', name: 'codemode', taskId, status: 'pending' }];
  }, ctx);
}

async function run(item, stage) {
  now = stages[stage];
  const store = await open(item);
  const engine = new CodemodeSandbox();
  const direct = stage === 'live';
  const terminal = direct || stage === 'empty' || stage === 'missing';
  const sandbox = direct ? engine : {
    start(script, options) {
      return engine.start(script, { ...options, onStarted: () => options.onStarted(fingerprint) });
    },
  };
  const registry = createRegistry();
  let final;
  const tool = createCodemodeTool({ sandbox, models: false });
  registry.install({ name: 'codemode', tools: [{ ...tool, async execute(args, api, context) {
    const result = await tool.execute(args, api, context);
    final = { run: await api.snapshot(CodemodeRunDoc, api.taskId, context),
      journal: await api.snapshot(CodemodeJournalDoc, api.taskId, context) };
    return result;
  } }] });
  const search = { name: 'docs__search', description: 'Search.', replay: 'safe',
    parameters: { type: 'object' },
    structuredOutputSchema: { type: 'object', properties: { id: { type: 'number' } } },
    async execute(_, api) {
      if (stage === 'installed') return { kind: 'sleep', until: 3000, checkpoint: 'resume' };
      if (stage === 'resolved') assert.equal(api.checkpoint, 'resume');
      return { structuredOutput: { id: 7 }, output: [{ type: 'text', text: 'preview' }] };
    } };
  function docs(pending, tools) {
    registry.install({ name: 'docs', namespace: { name: 'docs', description: 'Docs', pending }, tools });
  }
  docs(stage !== 'missing' && stage !== 'empty', ['pending', 'live'].includes(stage) ? [] : [search]);
  const harness = await Harness.open(store, { models: createModels(), registry, now: () => now, onWake() {} }, ctx);
  const timeout = AbortSignal.timeout(10000);
  async function until(test) {
    for (;;) {
      timeout.throwIfAborted();
      const records = await tasks(store);
      if (test(records)) return;
      await setImmediate();
    }
  }
  try {
    if (stage === 'empty') await seed(harness, 'return await tools.docs__search({});');
    if (stage === 'pending' || stage === 'live') await seed(harness, code);
    harness.resume();
    if (stage === 'live') {
      await until(r => r[1]?.state.status === 'sleeping');
      docs(true, [search]);
      await until(r => r[2]?.state.status === 'sleeping');
      docs(false, [search]);
    }
    if (terminal) {
      await until(r => r[0]?.state.status === 'terminal');
      assert.equal(final.run.result.isError, false);
    } else {
      const index = stage === 'resolved' ? 2 : 1;
      await until(r => r[index]?.state.status === 'sleeping' &&
        r[index].state.checkpoint.phase === (stage === 'installed' ? 'parked' : 'call'));
    }
  } finally {
    await harness.close(ctx);
    await engine.close();
  }
  return snapshot(item, final);
}

async function snapshot(item, final) {
  const store = await open(item);
  try {
    const records = await tasks(store);
    const scope = { kind: 'task', taskId: records[0].id };
    async function value(kind, key) {
      const record = await store.findDocument({ kind, scope, key }, 'current', ctx);
      return record && (await store.document(record.id, 'current', ctx)).value;
    }
    const entries = (await store.scanEntries({ conversationId: 1, order: 'ascending' }, 10, undefined, ctx)).items;
    const live = await store.findDocument({ kind: 'pi.live', scope: { kind: 'conversation', conversationId: 1 } }, 'current', ctx);
    const result = { tasks: records, entries, live: (await store.document(live.id, 'current', ctx)).value };
    if (records[0].state.status !== 'terminal') {
      result.run = await value('pi.codemode.run');
      result.journal = await value('pi.codemode.journal');
      result.nested = {};
      for (const task of records.slice(1)) result.nested[task.input.key] = await value('pi.tool.nested-call', task.input.key);
    }
    return JSON.parse(JSON.stringify({ ...result, ...final }));
  } finally { await store.close(ctx); }
}

try {
  const cases = {}, plan = [], continuations = [];
  for (const backend of ['sqlite', 'prefix', 'jsonl']) {
    const item = name => ({ backend, path: join(directory, backend + '-' + name) });
    const copy = (from, to) => cp(from.path, to.path, { recursive: backend === 'jsonl' });
    let previous;
    for (const stage of Object.keys(stages)) {
      const file = item(stage), swift = item('swift-' + stage);
      if (previous) {
        await copy(previous, file);
        await copy(previous, swift);
      }
      const expected = await run(file, stage);
      if (cases[stage]) assert.deepEqual(expected, cases[stage], backend + ' ' + stage);
      cases[stage] = expected;
      if (stage === 'live') continue;
      plan.push({ ...swift, stage, now: stages[stage], expected });
      continuations.push({ swift, stage });
      if (stage !== 'empty') previous = file;
    }
  }
  assert.deepEqual(cases.empty.run.start.pendingNamespaces, []);
  assert.ok(!('structured' in cases.empty.run.start.tools[0]));
  assert.deepEqual(cases.pending.run.start.pendingNamespaces, ['docs']);
  assert.equal(cases.pending.tasks[1].input.namespace, 'docs');
  assert.equal(cases.installed.tasks[1].state.checkpoint.tool, 'docs__search');
  assert.equal(cases.resolved.nested.c2.result.structured, true);
  assert.equal(cases.resolved.nested.c2.taskId, cases.pending.nested.c2.taskId);
  assert.match(cases.missing.run.result.output[1].text, /Tool docs__missing is not available/);
  // scheduler.ts:2790 caches the agent until another phase begins.
  const answer = (stage, index) => cases[stage].journal.entries[index].global.outcome.value;
  assert.match(answer('live', 0), /connecting:/);
  assert.equal(answer('live', 2), answer('live', 0));
  assert.equal(answer('missing', 0), answer('live', 0));
  assert.match(answer('missing', 2), /tools\.docs__search/);

  const data = '[\n' + Object.entries(cases).map(([stage, records]) =>
    JSON.stringify({ tag: upstreamTag, stage, ...records })).join(',\n') + '\n]\n';
  if (!process.argv.includes('--check')) await writeFile(fixture, data);
  else {
    assert.equal(await readFile(fixture, 'utf8'), data);
    const path = join(directory, 'plan.json');
    await writeFile(path, JSON.stringify(plan));
    const child = spawnSync('swift', ['test', '--skip-build', '--filter', 'CodemodeNamespaceFileTests.sharedFiles'],
      { cwd: root, env: { ...process.env, PI_DU1B_PLAN: path }, stdio: 'inherit' });
    if (child.error) throw child.error;
    assert.equal(child.status, 0);
    for (const { swift, stage } of continuations) {
      const actual = await snapshot(swift);
      const expected = structuredClone(cases[stage]);
      // The terminal task retires its private documents. Both writers also check them before retirement.
      if (!actual.run) {
        delete expected.run;
        delete expected.journal;
      }
      if (stage === 'pending') expected.run.start.seed = actual.run.start.seed;
      assert.deepEqual(actual, expected, swift.backend + ' Swift ' + stage);
      const next = { pending: 'installed', installed: 'resolved', resolved: 'missing' }[stage];
      if (next) {
        const continued = await run(swift, next);
        const reference = structuredClone(cases[next]);
        reference.run.start.seed = actual.run.start.seed;
        assert.deepEqual(continued, reference, swift.backend + ' Swift to Node ' + stage + ' -> ' + next);
      }
    }
    console.log('DU1b v1.10.0 codemode passed: SQLite, pi_ SQLite, JSONL, both directions.');
  }
} finally {
  restore();
  await source.close();
  await rm(directory, { recursive: true, force: true });
}
