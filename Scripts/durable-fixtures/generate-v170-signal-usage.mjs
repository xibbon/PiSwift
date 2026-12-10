// Reopen the same durable files across Swift and the unmodified v1.7.0 tag.
import assert from 'node:assert/strict';
import { fixtureBackends, sqliteOptions } from './prefix-continuation.mjs';
import { spawnSync } from 'node:child_process';
import { cp, mkdtemp, readFile, rm, writeFile } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { DatabaseSync } from 'node:sqlite';
import { setTimeout as delay } from 'node:timers/promises';
import { fileURLToPath } from 'node:url';
import { mirrorV170, upstreamTag } from './mirror-v170.mjs';
import { schema3, schema3Mirror, schema3Tag } from './continuation-tag.mjs';
import { mirrorV190 } from './mirror-v190.mjs';

if (!process.execArgv.includes('--experimental-strip-types')) {
  const child = spawnSync(process.execPath,
    ['--experimental-strip-types', fileURLToPath(import.meta.url), ...process.argv.slice(2)], { stdio: 'inherit' });
  if (child.error) throw child.error;
  process.exit(child.status ?? 1);
}
if (!process.argv.includes('--check')) throw new Error('Use --check to run DV3 on temporary files');

const repository = fileURLToPath(new URL('../../', import.meta.url));
const directory = await mkdtemp(join(tmpdir(), 'piswift-v170-dv3-'));
const now = 1_000;
const usageKey = 'fixture/model';
const payload = { text: 'yes' };
const states = [{ kind: 'value', value: payload }, { kind: 'expired' }];
const initialUsage = {
  input: 1, output: 2, cacheRead: 0, cacheWrite: 0, imageOutput: 1, totalTokens: 3,
  cost: { input: 0, output: 1, cacheRead: 0, cacheWrite: 0, total: 1, totalFromProvider: true },
};
const addedUsage = {
  input: 4, output: 5, cacheRead: 0, cacheWrite: 0, imageOutput: 3, totalTokens: 9,
  cost: { input: 0, output: 2, cacheRead: 0, cacheWrite: 0, total: 2, totalFromProvider: false },
};
const finalUsage = {
  ...initialUsage, input: 5, output: 7, imageOutput: 4, totalTokens: 12,
  cost: { ...initialUsage.cost, output: 3, total: 3 },
};

async function runtime(source) {
  const { BACKGROUND_CONTEXT: context, withAbortSignal } = await source.import('packages/chord/src/context/index.ts');
  const { Harness } = await source.import('packages/durable/src/harness/harness.ts');
  const { defineExtension } = await source.import('packages/durable/src/harness/define.ts');
  const { createRegistry } = await source.import('packages/durable/src/harness/registry.ts');
  const { recordUsage, UsageDoc } = await source.import('packages/durable/src/harness/usage.ts');
  const { defineSignal } = await source.import('packages/durable/src/signals.ts');
  const { defineTask } = await source.import('packages/durable/src/tasks.ts');
  const { createModels } = await source.import('packages/ai/src/models.ts');
  const { openNodeSqliteStorage } = await source.import('packages/durable/src/storage/sqlite/node.ts');
  const { openNodeJsonlStorage } = await source.import('packages/durable/src/storage/jsonl/node.ts');
  const { obj, str } = await source.import('packages/schema/src/index.ts');

  const signal = defineSignal({ name: 'fixture.dv3.answer', version: 1, schema: obj({ text: str() }) });
  const task = defineTask({
    name: 'fixture.dv3.signal',
    version: 1,
    initial: () => ({ phase: 'waitValue' }),
    phases: {
      waitValue: (_task, runtime, ctx) => runtime.commit(() => ({
        status: 'sleeping', checkpoint: { phase: 'waitExpiry' }, signals: [signal.key('value')],
      }), ctx),
      waitExpiry: (task, runtime, ctx) => runtime.commit(() => ({
        status: 'sleeping', checkpoint: { phase: task.input.previous === undefined ? 'finish' : 'pause' },
        until: now, signals: [signal.key('expiry')],
      }), ctx),
      pause: (_task, runtime, ctx) => runtime.commit(() => ({
        status: 'sleeping', checkpoint: { phase: 'finish' }, signals: [signal.key('continue')],
      }), ctx),
      finish: async (task, runtime, ctx) => {
        const value = await runtime.readSignal(signal, 'value', ctx);
        const expired = await runtime.readSignal(signal, 'expiry', ctx);
        assert.deepEqual([value, expired], states);
        const result = { states: [value, expired] };
        let usage = initialUsage;
        if (task.input.previous !== undefined) {
          const previous = await runtime.getTask(task.input.previous, ctx);
          assert.deepEqual(previous?.state, { status: 'terminal', outcome: { status: 'completed', result: { states } } });
          result.previous = previous.state.outcome.result.states;
          usage = addedUsage;
        }
        await runtime.commit(async tx => {
          await recordUsage(tx, runtime.conversationId, 'models', usageKey, usage);
          return { status: 'terminal', outcome: { status: 'completed', result } };
        }, ctx);
      },
    },
    abort: (_task, runtime, ctx) => runtime.commit(() => ({
      status: 'terminal', outcome: { status: 'aborted', reason: 'fixture' },
    }), ctx),
  });

  const open = item => item.backend !== 'jsonl' ? openNodeSqliteStorage(item.path, sqliteOptions(item.backend))
    : openNodeJsonlStorage(item.path, context);
  const readTasks = async store => (await store.scanTasks({ kind: task.definition.name, order: 'ascending' },
    3, undefined, context)).items;

  async function waitForSleep(harness, id, phase) {
    const deadline = performance.now() + 10_000;
    for (;;) {
      const { state } = await harness.getTask(id, context);
      if (state.status === 'sleeping' && state.checkpoint.phase === phase && !harness.wake().active) return;
      if (state.status === 'terminal' || performance.now() > deadline) {
        throw new Error(`DV3 task did not sleep at ${phase}: ${JSON.stringify(state)}`);
      }
      await delay(1);
    }
  }

  async function tagStep(item, step) {
    const storage = await open(item);
    const registry = createRegistry();
    registry.install(defineExtension({ name: 'fixture.dv3', tasks: [task] }));
    const reports = [];
    let harness;
    try {
      harness = await Harness.open(storage, {
        registry, models: createModels(), now: () => now,
        onWake: () => {}, onReport: report => reports.push(report.error),
      }, context);
      const wait = id => harness.waitForTask(id, withAbortSignal(AbortSignal.timeout(10_000), context));
      if (step === 'seed') {
        const root = await harness.root(context);
        const id = await root.commit(tx => tx.createTask(task, {}, { ownership: { kind: 'conversation' } }), context);
        assert.equal(await harness.commit(tx => tx.signal(id, signal, 'value', payload), context), 'delivered');
        const settled = await wait(id);
        assert.deepEqual(settled.state.outcome, { status: 'completed', result: { states } });
        const second = await root.commit(tx => tx.createTask(task, { previous: id },
          { ownership: { kind: 'conversation' } }), context);
        await waitForSleep(harness, second, 'waitExpiry');
        assert.equal(await harness.signal(second, signal, 'value', payload, context), 'delivered');
        await waitForSleep(harness, second, 'finish');
      } else {
        const [first, second] = await readTasks(storage);
        assert.deepEqual(first.state.outcome, { status: 'completed', result: { states } });
        assert.equal(second.state.status, 'sleeping');
        const before = await harness.snapshot(UsageDoc, 1, context);
        assert.deepEqual(before.models[usageKey], initialUsage);
        assert.equal(await harness.signal(second.id, signal, 'continue', payload, context), 'delivered');
        const settled = await wait(second.id);
        assert.deepEqual(settled.state.outcome, { status: 'completed', result: { states, previous: states } });
        const after = await harness.snapshot(UsageDoc, 1, context);
        assert.deepEqual(after.models[usageKey], finalUsage);
      }
      assert.deepEqual(reports, []);
    } finally {
      if (harness) await harness.close(context);
      else await storage.close(context);
    }
  }

  async function records(item) {
    const store = await open(item);
    try {
      const tasks = await readTasks(store);
      const address = { kind: UsageDoc.definition.kind, scope: { kind: 'conversation', conversationId: 1 } };
      const document = await store.findDocument(address, 'current', context);
      const usage = await store.document(document.id, 'current', context);
      return JSON.parse(JSON.stringify({ tasks, usage }));
    } finally {
      await store.close(context);
    }
  }

  return { tagStep, records, signal };
}
const reference = await mirrorV170();
const reader = await (schema3 ? schema3Mirror() : mirrorV190());
try {
  const legacy = await runtime(reference);
  const current = await runtime(reader);
  function sqliteSchema({ path, backend }) {
    const db = new DatabaseSync(path, { readOnly: true });
    try {
      return {
        schema: db.prepare('SELECT type, name, tbl_name, sql FROM sqlite_schema ORDER BY type, name').all(),
        versions: db.prepare(`SELECT * FROM ${sqliteOptions(backend).prefix ?? ''}durable_schema`).all(),
      };
    } finally {
      db.close();
    }
  }

  const mainMarkers = item => readFile(join(item.path, 'main.jsonl'), 'utf8');
  function compareMarkers(actual, expected, label) {
    const actualLines = actual.split('\n');
    const expectedLines = expected.split('\n');
    assert.equal(actualLines.length, expectedLines.length, `${label}: marker count`);
    for (const [index, line] of expectedLines.entries()) {
      assert.equal(actualLines[index], line, `${label}: marker ${index + 1} bytes`);
    }
  }
  async function parkedBytes(item, taskId) {
    if (item.backend !== 'jsonl') {
      const db = new DatabaseSync(item.path, { readOnly: true });
      try {
        return db.prepare(
          `SELECT json_extract(record, '$.state.checkpoint') AS checkpoint, json_extract(record, '$.memos') AS memos FROM ${sqliteOptions(item.backend).prefix ?? ''}tasks WHERE id = ?`
        ).get(taskId);
      } finally {
        db.close();
      }
    }
    const path = join(item.path, `task-${taskId}.jsonl`);
    const lines = (await readFile(path, 'utf8')).trimEnd().split('\n');
    const line = lines.at(-1);
    const record = JSON.parse(line);
    assert.equal(line, JSON.stringify(record), `${item.path}: compact JSON sidecar`);
    return { checkpoint: JSON.stringify(record.payload.value.state.checkpoint),
      memos: JSON.stringify(record.payload.value.memos) };
  }

  const cases = [];
  for (const backend of fixtureBackends) {
    const file = name => ({ backend, path: join(directory, `${backend}-${name}`) });
    const oracle = file('tag'), tagToSwift = file('tag-to-swift'), swiftToTag = file('swift-to-tag');
    await legacy.tagStep(oracle, 'seed');
    const before = await legacy.records(oracle);
    const pending = before.tasks[1];
    assert.deepEqual(pending.state, {
      status: 'sleeping', checkpoint: { phase: 'finish' }, signals: [legacy.signal.key('continue')],
    });
    assert.deepEqual(pending.memos, {
      'pi.signal.fixture.dv3.answer/value': { version: 1, value: payload, consumed: true },
      'pi.signal.fixture.dv3.answer/expiry': { expired: true },
    });
    const cut = await parkedBytes(oracle, pending.id);
    if (backend !== 'jsonl') assert.equal(sqliteSchema(oracle).versions[0].version, 2, 'v1.7.0 input schema');
    await cp(oracle.path, tagToSwift.path, { recursive: backend === 'jsonl' });
    // Migrate the oracle copy with the current tag before comparing its schema with Swift.
    await current.records(oracle);
    const wireBefore = backend === 'jsonl' ? await mainMarkers(oracle) : sqliteSchema(oracle);
    if (backend !== 'jsonl') assert.equal(wireBefore.versions[0].version, 3, 'v1.8.0 migrated schema');
    await current.tagStep(oracle, 'extend');
    const after = await current.records(oracle);
    const wireAfter = backend === 'jsonl' ? await mainMarkers(oracle) : sqliteSchema(oracle);
    cases.push({ backend, tagToSwift, swiftToTag, before, after, cut, wireBefore, wireAfter });
  }

  const plan = join(directory, 'swift-plan.json');
  await writeFile(plan, JSON.stringify(cases.flatMap(({ tagToSwift, swiftToTag }) => [
    { ...tagToSwift, step: 'extend' }, { ...swiftToTag, step: 'seed' },
  ])));
  const child = spawnSync('swift', ['test', '--skip-build', '--filter', 'DV3CrossLanguageFixtureTests.crossLanguageFiles'], {
    cwd: repository, env: { ...process.env, PISWIFT_DV3_PLAN: plan }, stdio: 'inherit', timeout: 120_000,
  });
  if (child.error) throw child.error;
  if (child.status !== 0) throw new Error(`Swift DV3 fixture checks exited ${child.status}`);

  for (const { backend, tagToSwift, swiftToTag, before, after, cut, wireBefore, wireAfter } of cases) {
    const swiftWireBefore = backend === 'jsonl' ? await mainMarkers(swiftToTag) : sqliteSchema(swiftToTag);
    if (backend !== 'jsonl') {
      assert.deepEqual(swiftWireBefore, wireBefore, 'Swift seed SQLite schema bytes');
      assert.deepEqual(sqliteSchema(tagToSwift), wireAfter, 'Swift continuation SQLite schema bytes');
    }
    assert.deepEqual(await current.records(swiftToTag), before, `${backend}: Swift seed records`);
    assert.deepEqual(await current.records(tagToSwift), after, `${backend}: tag to Swift records`);
    assert.deepEqual(await parkedBytes(swiftToTag, before.tasks[1].id), cut, `${backend}: checkpoint and memo bytes`);
    await current.tagStep(swiftToTag, 'extend');
    assert.deepEqual(await current.records(swiftToTag), after, `${backend}: Swift to tag records`);
    if (backend !== 'jsonl') {
      assert.deepEqual(wireAfter, wireBefore, 'Tag changed the SQLite schema');
      for (const item of [tagToSwift, swiftToTag]) {
        assert.deepEqual(sqliteSchema(item), wireBefore, `${item.path}: SQLite schema`);
      }
    } else {
      compareMarkers(swiftWireBefore, wireBefore, 'Swift seed JSONL');
      for (const item of [tagToSwift, swiftToTag]) {
        compareMarkers(await mainMarkers(item), wireAfter, item.path);
      }
    }
    console.log(`DV3 ${backend} before (both directions): ${JSON.stringify(before)}`);
    console.log(`DV3 ${backend} after (both directions): ${JSON.stringify(after)}`);
  }
  console.log(`DV3 fixtures passed: ${upstreamTag} seed, ${schema3 ? schema3Tag : 'v1.9.0'} and Swift, two directions on SQLite and JSONL.`);
} finally {
  await reference.close();
  await reader.close();
  await rm(directory, { recursive: true, force: true });
}
