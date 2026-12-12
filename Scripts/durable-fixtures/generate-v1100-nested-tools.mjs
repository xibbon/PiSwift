// Real Harness continuations. Keep the parent asleep after settlement so its result document is readable.
import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import { cp, mkdtemp, readFile, rm, writeFile } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { fileURLToPath } from 'node:url';
import { setImmediate } from 'node:timers/promises';
import { mirrorV1100 } from './mirror-v1100.mjs';
import { mirrorV190 } from './mirror-v190.mjs';
import { sqliteOptions } from './prefix-continuation.mjs';
import { fixFixtureTiming } from './continuation-tag.mjs';

const check = process.argv.includes('--check');
const root = fileURLToPath(new URL('../../', import.meta.url));
const fixture = join(root, 'Tests/PiSwiftDurableTests/Fixtures/nested-tools-v1100.json');
const directory = await mkdtemp(join(tmpdir(), 'du1a-'));
const stages = { pending: 1000, installed: 2000, missing: 2000, expired: 61000, finished: 3000, legacy: 1000 };
const current = await mirrorV1100(), previous = await mirrorV190();
let now = 1000;
const restore = fixFixtureTiming(() => now, true);

async function runtime(source) {
  const load = name => source.import('packages/' + name + '.ts');
  const { BACKGROUND_CONTEXT: context } = await load('chord/src/context/index');
  const { Harness } = await load('durable/src/harness/harness');
  const { createRegistry } = await load('durable/src/harness/registry');
  const { defineExtension, defineTool } = await load('durable/src/harness/define');
  const { AssistantEntry } = await load('durable/src/entries');
  const { ToolTask } = await load('durable/src/harness/tool');
  const { LiveDoc } = await load('durable/src/harness/live');
  const { createModels } = await load('ai/src/models');
  const { fauxAssistantMessage, fauxToolCall } = await load('ai/src/providers/faux');
  const { openNodeSqliteStorage } = await load('durable/src/storage/sqlite/node');
  const { openNodeJsonlStorage } = await load('durable/src/storage/jsonl/node');
  const { obj, str } = await load('schema/src/index');
  const open = ({ path, backend }) => backend === 'jsonl' ? openNodeJsonlStorage(path, context)
    : openNodeSqliteStorage(path, sqliteOptions(backend));
  const tasks = async store => (await store.scanTasks({ order: 'ascending' }, 10, undefined, context)).items;
  const assistant = fauxAssistantMessage([fauxToolCall('parent', {}, { id: 'c1' })],
    { stopReason: 'toolUse', timestamp: 1000 });
  function registryFor(stage) {
    const registry = createRegistry();
    const legacy = stage === 'legacy';
    const parent = defineTool({ name: 'parent', description: 'parent', parameters: obj({}), replay: 'safe',
      async execute(_, api, ctx) {
        if (api.wake) return { kind: 'sleep', until: 100000 };
        const child = await api.executeTool(legacy ? 'docs__search' : 'docs__Search', {}, ctx,
          { key: 'q', wait: false, ...(!legacy && { namespace: 'docs' }) });
        return { kind: 'wait', on: [child.taskId], policy: 'allSettled' };
      } });
    const search = defineTool({ name: 'docs__search', description: 'search', replay: 'safe', parameters: obj({}),
      structuredOutputSchema: str(), async execute(_, api) {
        if (!api.wake) return { kind: 'sleep', until: 3000, checkpoint: 'resume' };
        return { structuredOutput: 'found' };
      } });
    const installed = ['installed', 'finished', 'legacy'].includes(stage);
    registry.install(defineExtension({ name: 'tools', tools: installed ? [parent, search] : [parent],
      namespaces: [{ name: 'docs', description: 'Docs', pending: stage !== 'missing' }] }));
    return registry;
  }
  async function run(item, stage) {
    now = stages[stage];
    const store = await open(item);
    const harness = await Harness.open(store, { models: createModels(), registry: registryFor(stage),
      now: () => now, onWake() {} }, context);
    try {
      if (stage === 'pending' || stage === 'legacy') {
        const root = await harness.root(context, { agent: { model: { provider: 'faux', modelId: 'faux-1' } } });
        await root.commit(async tx => {
          const entry = await tx.appendEntry(AssistantEntry, root.id, { model: [assistant] });
          const taskId = await tx.createTask(ToolTask, { kind: 'model', assistant: entry.id, callId: 'c1' },
            { ownership: { kind: 'conversation' }, conversationId: root.id });
          (await tx.doc(LiveDoc, root.id)).tools = [{ callId: 'c1', name: 'parent', taskId, status: 'pending' }];
        }, context);
      }
      harness.resume();
      const timeout = AbortSignal.timeout(10000);
      for (;;) {
        timeout.throwIfAborted();
        const [parent, child] = await tasks(store);
        const waiting = ['pending', 'installed', 'legacy'].includes(stage);
        if (parent?.state.status === (waiting ? 'waiting' : 'sleeping') &&
            child?.state.status === (waiting ? 'sleeping' : 'terminal') &&
            (stage !== 'installed' || child.state.checkpoint.phase === 'parked') && !harness.wake().active) break;
        await setImmediate();
      }
    } finally { await harness.close(context); }
    return snapshot(item);
  }
  async function checkOldReader(item) {
    const harness = await Harness.open(await open(item), {
      models: createModels(), registry: registryFor('installed'), now: () => 2000, onWake() {},
    }, context);
    try {
      const graph = await harness.watchTaskGraph(context);
      graph.start(async () => {});
      try {
        assert.deepEqual(Object.values(graph.value.tasks).map(node => node.blocked),
          ['task_too_old', 'task_too_old']);
      } finally { await graph.stop(); }
    } finally { await harness.close(context); }
  }
  async function snapshot(item) {
    const store = await open(item);
    try {
      async function value(address) {
        const record = await store.findDocument(address, 'current', context);
        return (await store.document(record.id, 'current', context)).value;
      }
      const records = await tasks(store);
      const entries = (await store.scanEntries({ conversationId: 1, order: 'ascending' }, 10, undefined, context)).items;
      const live = await value({ kind: 'pi.live', scope: { kind: 'conversation', conversationId: 1 } });
      const nested = await value({ kind: 'pi.tool.nested-call', scope: { kind: 'task', taskId: records[0].id }, key: 'q' });
      return JSON.parse(JSON.stringify({ tasks: records, entries, live, nested }));
    } finally { await store.close(context); }
  }
  // Same pending task and SQLite rewrite as harness-nested-tools.test.ts:1258–1348.
  async function reserveVersion(version, interrupted) {
    const { commitWrites } = await load('durable/src/testing/commit-writes');
    const file = { backend: 'sqlite', path: join(directory, 'model-' + version + '-' + interrupted) };
    const registry = createRegistry();
    let runs = 0;
    registry.install(defineExtension({ name: 'echo', tools: [defineTool({
      name: 'echo', description: 'echo', parameters: obj({ text: str() }),
      execute: async ({ text }) => {
        runs++;
        return { output: [{ type: 'text', text: 'echo ' + text }] };
      },
    })] }));
    const start = async () => Harness.open(await open(file), { registry, models: createModels(), now: () => now }, context);
    const seed = await start();
    const root = await seed.root(context, { agent: { model: { provider: 'faux', modelId: 'faux-1' } } });
    const id = await root.commit(async tx => {
      const model = [fauxAssistantMessage([fauxToolCall('echo', { text: 'old' }, { id: 'c1' })],
        { stopReason: 'toolUse', timestamp: now })];
      const entry = await tx.appendEntry(AssistantEntry, root.id, { model });
      return tx.createTask(ToolTask, { kind: 'model', assistant: entry.id, callId: 'c1' },
        { ownership: { kind: 'conversation' } });
    }, context);
    await seed.close(context);
    const store = await open(file);
    const record = await store.task(id, context);
    assert.equal(record.version, 5);
    const input = { ...record.input };
    if (version === 1) delete input.kind;
    const checkpoint = interrupted ? { phase: 'execute', arguments: { text: 'old' }, replay: 'unsafe' } : { phase: 'call' };
    const state = { ...record.state, checkpoint };
    await commitWrites(store, [{ type: 'task', value: { ...record, version, input, state } }], context);
    await store.close(context);
    const harness = await start();
    try {
      assert.equal((await harness.getTask(id, context)).version, version);
      harness.resume();
      const receipt = await harness.waitForTask(id, context);
      assert.equal(receipt.version, 5);
      assert.deepEqual(receipt.input, record.input);
      assert.equal(receipt.state.outcome.status, interrupted ? 'failed' : 'completed');
      assert.equal(receipt.state.outcome.result.kind, 'model');
      assert.equal(runs, interrupted ? 0 : 1);
    } finally { await harness.close(context); }
  }
  return { run, snapshot, reserveVersion, checkOldReader };
}

try {
  const tag = await runtime(current), old = await runtime(previous);
  await tag.reserveVersion(1, false);
  await tag.reserveVersion(1, true);
  await tag.reserveVersion(2, false);
  const cases = {}, plan = [], continuations = [];
  for (const backend of ['sqlite', 'prefix', 'jsonl']) {
    const item = name => ({ backend, path: join(directory, backend + '-' + name) });
    const copy = async (from, to) => cp(from.path, to.path, { recursive: backend === 'jsonl' });
    const files = {};
    for (const [stage, from, next] of [
      ['pending', null, 'installed'], ['installed', 'pending', 'finished'], ['finished', 'installed'],
      ['missing', 'pending'], ['expired', 'pending'], ['legacy', null, 'finished'], ['migrated', 'legacy'],
    ]) {
      const action = stage === 'migrated' ? 'finished' : stage;
      const reference = files[stage] = item(stage);
      const swift = item('swift-' + stage);
      if (from) {
        await copy(files[from], reference);
        await copy(files[from], swift);
      }
      const expected = await (stage === 'legacy' ? old : tag).run(reference, action);
      if (cases[stage]) assert.deepEqual(expected, cases[stage], backend + ' ' + stage);
      cases[stage] = expected;
      plan.push({ ...swift, stage, action, now: stages[action], expected });
      continuations.push({ swift, stage, next });
      if (stage === 'pending') {
        for (const end of ['missing', 'expired']) {
          const fresh = item('swift-for-' + end);
          plan.push({ ...fresh, stage, action, now: stages[action], expected });
          continuations.push({ swift: fresh, stage, next: end });
        }
      }
    }
  }
  assert.equal(cases.pending.tasks[1].memos['pi.tool.pendingUntil'], 61000);
  assert.equal(cases.installed.tasks[1].state.checkpoint.tool, 'docs__search');
  assert.equal(cases.installed.live.nestedTools[0].name, 'docs__search');
  assert.equal(cases.finished.nested.result.structured, true);
  assert.equal(cases.legacy.tasks[1].version, 4);
  assert.equal(cases.migrated.tasks[1].version, 5);
  const data = '[\n' + Object.entries(cases).map(([stage, value]) => JSON.stringify({ stage, ...value })).join(',\n') + '\n]\n';
  if (!check) await writeFile(fixture, data);
  else {
    assert.equal(await readFile(fixture, 'utf8'), data);
    const path = join(directory, 'plan.json');
    await writeFile(path, JSON.stringify(plan));
    const child = spawnSync('swift', ['test', '--skip-build', '--filter', 'PendingNamespaceFileTests.sharedFiles'],
      { cwd: root, env: { ...process.env, PI_DU1A_PLAN: path }, stdio: 'inherit' });
    if (child.error) throw child.error;
    assert.equal(child.status, 0);
    for (const { swift, stage, next } of continuations) {
      assert.deepEqual(await tag.snapshot(swift), cases[stage], swift.backend + ' Swift ' + stage);
      if (stage === 'pending' && next === 'installed') {
        const copy = { ...swift, path: swift.path + '-older-reader' };
        await cp(swift.path, copy.path, { recursive: swift.backend === 'jsonl' });
        await old.checkOldReader(copy);
      }
      if (next) assert.deepEqual(await tag.run(swift, next), cases[stage === 'legacy' ? 'migrated' : next],
        swift.backend + ' Swift to Node ' + stage + ' → ' + next);
    }
    console.log('DU1a v1.10.0 nested tools passed: SQLite, pi_ SQLite, JSONL, both directions.');
  }
} finally {
  restore();
  await current.close();
  await previous.close();
  await rm(directory, { recursive: true, force: true });
}
