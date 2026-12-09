import { execFileSync } from 'node:child_process';
import { mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { fileURLToPath, pathToFileURL } from 'node:url';
import { assertFixtureBudget } from './fixture-budget.mjs';

const repository = process.env.PI_MONO_ROOT ?? fileURLToPath(new URL('../../../pi-mono', import.meta.url));
const directory = mkdtempSync(join(tmpdir(), 'chord-op-at-'));
try {
  const source = execFileSync('git', ['-C', repository, 'archive', 'v1.8.0',
    'packages/chord/src/json.ts', 'packages/chord/src/delta']);
  execFileSync('tar', ['-xf', '-', '-C', directory], { input: source });
  const { opAt } = await import(pathToFileURL(join(directory, 'packages/chord/src/delta/index.ts')));
  const ops = [
    ['r', { n: 2 }], ['s', ['a', 1], null], ['d', ['a', 2]], ['a', ['text'], '😀'],
    ['t', ['text'], 2], ['p', [], 1, 2, ['x', 3]], ['m', [], [2, 0, 1]],
    ['p', ['rows', 0], 2, 1, [false]], ['m', ['rows', 1], [1, 0]],
  ];
  const rows = ops.map(op => ({ op, atMember: opAt(['root'], op), atNested: opAt(['docs', 3, 'body'], op) }));
  const content = '[\n' + rows.map(row => JSON.stringify(row)).join(',\n') + '\n]\n';
  const name = 'op-at-v180.json';
  const output = new URL('../../Tests/PiSwiftChordTests/Fixtures/' + name, import.meta.url);
  assertFixtureBudget({ [name]: content });
  if (process.argv.includes('--check')) {
    if (readFileSync(output, 'utf8') !== content) throw new Error('v1.8.0 opAt vectors differ');
  } else {
    writeFileSync(output, content);
  }
} finally {
  rmSync(directory, { recursive: true, force: true });
}
