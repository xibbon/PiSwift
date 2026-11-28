#!/usr/bin/env node
import { readFileSync, readdirSync } from 'node:fs';
import { resolve } from 'node:path';
import { isDeepStrictEqual } from 'node:util';

const root = resolve(import.meta.dirname, '..');
const data = resolve(root, '../pi-mono/packages/ai/src/providers/data');
const fixtures = resolve(root, 'Tests/PiSwiftAITests/Resources');
const actual = { chat: {}, image: {}, classifier: {} };

for (const file of readdirSync(data)) {
  if (file.startsWith('.') || !file.endsWith('.json') || file === 'radius.json') continue;
  const groups = JSON.parse(readFileSync(resolve(data, file), 'utf8'));
  for (const group of Object.values(groups)) {
    for (const model of Object.values(group)) {
      if (!actual[model.type]) throw new Error(`Unknown type: ${model.type}`);
      (actual[model.type][model.provider] ??= {})[model.id] = model;
    }
  }
}

for (const [type, fixture] of Object.entries({
  chat: 'upstream-models.generated.json',
  image: 'upstream-image-models.generated.json',
  classifier: 'upstream-classifier-models.generated.json',
})) {
  const expected = JSON.parse(readFileSync(resolve(fixtures, fixture), 'utf8'));
  if (!isDeepStrictEqual(actual[type], expected)) {
    const providers = new Set([...Object.keys(actual[type]), ...Object.keys(expected)]);
    for (const provider of providers) {
      const ids = new Set([...Object.keys(actual[type][provider] ?? {}), ...Object.keys(expected[provider] ?? {})]);
      for (const id of ids) {
        if (!isDeepStrictEqual(actual[type][provider]?.[id], expected[provider]?.[id])) {
          throw new Error(`${type}/${provider}/${id} differs from hydrated data`);
        }
      }
    }
  }
  const count = Object.values(actual[type]).reduce((total, models) => total + Object.keys(models).length, 0);
  console.log(`${type}: ${count} entries, zero differences`);
}
