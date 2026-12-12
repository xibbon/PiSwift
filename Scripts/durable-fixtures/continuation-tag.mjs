// Select the reader for a schema-3 continuation. Historical generation uses its original mirror.
import assert from 'node:assert/strict';
import { mirrorV180 } from './mirror-v180.mjs';
import { mirrorV190 } from './mirror-v190.mjs';
import { mirrorV1100 } from './mirror-v1100.mjs';

export const v1100 = process.argv.includes('--v1100');
export const v190 = process.argv.includes('--v190');
export const schema3 = v1100 || v190 || process.argv.includes('--v180');
export const schema3Tag = v1100 ? 'v1.10.0' : v190 ? 'v1.9.0' : 'v1.8.0';
export const schema3Version = v1100 ? 'v1100' : v190 ? 'v190' : 'v180';
export const schema3Mirror = v1100 ? mirrorV1100 : v190 ? mirrorV190 : mirrorV180;

// The runtime also records time spent in tools. Keep those samples reproducible
// while each driver's harness clock controls retry scheduling.
export function fixFixtureTiming(now, deterministic = v190 || v1100) {
  const date = Date.now, random = Math.random, randomValues = crypto.getRandomValues;
  const monotonic = Object.getOwnPropertyDescriptor(performance, 'now');
  Date.now = now;
  if (!deterministic) return () => { Date.now = date; };
  Math.random = () => 0.5;
  crypto.getRandomValues = array => array.fill(0x42);
  Object.defineProperty(performance, 'now', { configurable: true, value: () => 0 });
  return () => {
    Date.now = date;
    Math.random = random;
    crypto.getRandomValues = randomValues;
    if (monotonic) Object.defineProperty(performance, 'now', monotonic);
    else delete performance.now;
  };
}

// Confirm that the historical and release runs differ only in the tool version.
// Swift is compared separately against the full, unmodified release snapshot.
export function checkHistoricalTools(old, current) {
  const expected = structuredClone(old);
  for (const task of expected.tasks) {
    if (task.kind === 'pi.tool' && task.version === 4) task.version = 5;
  }
  assert.deepEqual(current, expected);
}
