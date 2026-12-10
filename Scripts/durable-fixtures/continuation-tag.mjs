// Select the reader for a schema-3 continuation. Historical generation uses its original mirror.
import { mirrorV180 } from './mirror-v180.mjs';
import { mirrorV190 } from './mirror-v190.mjs';

export const v190 = process.argv.includes('--v190');
export const schema3 = v190 || process.argv.includes('--v180');
export const schema3Tag = v190 ? 'v1.9.0' : 'v1.8.0';
export const schema3Version = v190 ? 'v190' : 'v180';
export const schema3Mirror = v190 ? mirrorV190 : mirrorV180;

// The runtime also records time spent in tools. Keep those samples reproducible
// while each driver's harness clock controls retry scheduling.
export function fixFixtureTiming(now) {
  const date = Date.now, random = Math.random, randomValues = crypto.getRandomValues;
  const monotonic = Object.getOwnPropertyDescriptor(performance, 'now');
  Date.now = now;
  if (!v190) return () => { Date.now = date; };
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
