// Exercise both tagged harness writers and both typed readers on physical stores.
import assert from 'node:assert/strict';
import { mkdtemp, readFile, rm, writeFile } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { mirrorV180 } from './mirror-v180.mjs';
import { mirrorV190 } from './mirror-v190.mjs';

const [mode, suppliedDirectory] = process.argv.slice(2);
if (![undefined, '--check', '--prepare', '--verify'].includes(mode)) throw new Error('Unknown mode');
const crossOpen = mode === '--prepare' || mode === '--verify';
if (crossOpen && !suppliedDirectory) throw new Error('A cross-open requires a working directory');
process.env.npm_config_offline = 'true';
const directory = crossOpen ? suppliedDirectory : await mkdtemp(join(tmpdir(), 'piswift-live-retry-'));
const fixture = new URL('./live-retry-v190.json', import.meta.url);
const decision = 1000, delay = 60_000;
Date.now = () => decision;
Object.defineProperty(performance, 'now', { configurable: true, value: () => 0 });
Math.random = () => 0.5;
crypto.getRandomValues = value => value.fill(0x42);

async function load(mirror) {
  const source = await mirror();
  const modules = {};
  for (const path of ['chord/src/context/index', 'ai/src/models', 'ai/src/providers/faux',
    'durable/src/harness/harness', 'durable/src/harness/live', 'durable/src/harness/registry',
    'durable/src/storage/sqlite/node', 'durable/src/storage/jsonl/node', 'durable/src/session/session']) {
    Object.assign(modules, await source.import('packages/' + path + '.ts'));
  }
  return { ...modules, context: modules.BACKGROUND_CONTEXT, source };
}

async function open(tag, backend, path) {
  if (backend === 'jsonl') return tag.openNodeJsonlStorage(path, tag.context);
  return tag.openNodeSqliteStorage(path, backend === 'prefix' ? { prefix: 'pi_' } : {});
}

async function stored(store, context) {
  const address = { kind: 'pi.live', scope: { kind: 'conversation', conversationId: 1 } };
  const { id } = await store.findDocument(address, 'current', context);
  const { version, value } = await store.document(id, 'current', context);
  return { version, value };
}

// Wait for the committed retry. Use a real timeout while the harness clock is fixed.
async function generate(tag, backend, file, kind) {
  const store = await open(tag, backend, file);
  const faux = tag.fauxProvider(), models = tag.createModels();
  models.setProvider(faux.provider);
  const harness = await tag.Harness.open(store, { models, registry: tag.createRegistry(), now: Date.now,
    settings: { retry: { enabled: true, maxRetries: 2, baseDelayMs: delay },
      compaction: { enabled: false, keepRecentTokens: 1 } } }, tag.context);
  try {
    const conversation = await harness.root(tag.context, { agent: { model: { provider: 'faux', modelId: 'faux-1' } } });
    assert.equal(conversation.id, 1);
    harness.resume();
    const failure = tag.fauxAssistantMessage([], { stopReason: 'error',
      errorMessage: kind === 'generation' ? '503 Service Unavailable' : 'overloaded' });
    if (kind === 'generation') {
      faux.setResponses([failure]);
      await conversation.submit({ type: 'input', content: 'hi' }, tag.context);
    } else {
      faux.setResponses([tag.fauxAssistantMessage('one'), tag.fauxAssistantMessage('two'), failure]);
      for (const content of ['first turn', 'second turn']) {
        const receipt = await (await conversation.submit({ type: 'input', content }, tag.context)).wait(tag.context);
        assert.equal(receipt.status, 'done');
      }
      await conversation.compact(undefined, tag.context);
    }
    const timeout = AbortSignal.timeout(10_000);
    while (true) {
      timeout.throwIfAborted();
      const record = await stored(store, tag.context);
      const retry = kind === 'generation' ? record.value.generation?.retry : record.value.compactions?.[0]?.retry;
      if (retry) {
        assert.equal(retry.at, decision + delay);
        assert.equal(retry.from, record.version === 4 ? decision : undefined);
        assert.deepEqual(Object.keys(retry), record.version === 4 ? ['from', 'at', 'error'] : ['at', 'error']);
        return record;
      }
      await new Promise(resolve => setTimeout(resolve, 1));
    }
  } finally { await harness.close(tag.context); }
}

async function read(tag, backend, file, expected, draft = false) {
  const store = await open(tag, backend, file);
  const session = tag.createSession(store, { now: Date.now });
  try {
    const raw = await stored(store, tag.context);
    assert.equal(raw.version, expected.version);
    assert.equal(JSON.stringify(raw.value), JSON.stringify(expected.value));
    const snapshot = () => session.snapshot(tag.LiveDoc, 1, tag.context);
    if (expected.version > tag.LiveDoc.definition.version) {
      const record = await store.findDocument({ kind: 'pi.live', scope: { kind: 'conversation', conversationId: 1 } },
        'current', tag.context);
      await assert.rejects(snapshot, { message: `Document ${record.id} (pi.live) has newer version 4 than 3` });
      return;
    }
    const value = await snapshot();
    assert.deepEqual(await stored(store, tag.context), expected);
    if (draft) {
      await session.commit(async tx => { await tx.doc(tag.LiveDoc, 1); }, tag.context);
      assert.deepEqual(await stored(store, tag.context), { version: 4, value });
    }
    return value;
  } finally { await session.close(tag.context); }
}

const oldTag = await load(mirrorV180), newTag = await load(mirrorV190);
try {
  const frozen = mode ? JSON.parse(await readFile(fixture, 'utf8')) : undefined;
  const result = {};
  for (const kind of ['generation', 'compaction']) {
    for (const backend of ['sqlite', 'prefix', 'jsonl']) {
      const file = stage => join(directory, [backend, stage, kind].join('-'));
      if (mode === '--verify') {
        const { old, migrated, new: fresh } = frozen[kind];
        await read(oldTag, backend, file('swift-old'), old);
        assert.deepEqual(await read(newTag, backend, file('swift-old'), old, true), migrated.value);
        for (const [stage, expected] of [['swift', fresh], ['old', migrated], ['swift-old', migrated]]) {
          assert.deepEqual(await read(newTag, backend, file(stage), expected), expected.value);
          await read(oldTag, backend, file(stage), expected);
        }
      } else {
        const old = await generate(oldTag, backend, file('old'), kind);
        const fresh = await generate(newTag, backend, file('new'), kind);
        const migrated = { version: 4, value: await read(newTag, backend, file('old'), old) };
        assert.deepEqual(await read(newTag, backend, file('new'), fresh), fresh.value);
        await read(oldTag, backend, file('new'), fresh);
        const sample = { old, migrated, new: fresh };
        if (result[kind]) assert.equal(JSON.stringify(sample), JSON.stringify(result[kind]));
        result[kind] = sample;
      }
    }
  }
  if (mode !== '--verify') {
    const bytes = JSON.stringify(result) + '\n';
    if (mode) assert.equal(bytes, await readFile(fixture, 'utf8'));
    else await writeFile(fixture, bytes);
  }
  console.log(`Live retry fixtures ${mode ?? 'generated'} on SQLite, pi_ SQLite and JSONL.`);
} finally {
  await oldTag.source.close();
  await newTag.source.close();
  if (!crossOpen) await rm(directory, { recursive: true, force: true });
}
