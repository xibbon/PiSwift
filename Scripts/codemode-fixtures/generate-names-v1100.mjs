// node --experimental-strip-types Scripts/codemode-fixtures/generate-names-v1100.mjs ../pi-mono
import assert from 'node:assert/strict';
import { execFileSync } from 'node:child_process';
import { mkdir, mkdtemp, rm, writeFile } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { pathToFileURL } from 'node:url';

const tag = 'v1.10.0';
const commit = '23b38e60d3506a7fefc2b31db65e680f4d7a8350';
const source = 'packages/codemode/src/names.ts';
const seed = 0xd3a56cf9;
const git = (...args) => execFileSync('git', ['-C', process.argv[2], ...args], { encoding: 'utf8' });
assert.equal(git('rev-parse', tag + '^{commit}').trim(), commit);
assert.equal(git('show', tag + ':' + source), git('show', 'd3a56cf94:' + source));

let state = seed;
function pick(items) {
  state = (Math.imul(state, 1664525) + 1013904223) >>> 0;
  return items[Math.floor(state / 2 ** 32 * items.length)];
}

const alphabet = [...'abZQxT079_$-:./ !\n"é中😀Kİß', 'e\u0301', '__', '___', '____', ''];
function part() {
  return Array.from({ length: pick([0, 1, 2, 4, 6, 9]) }, () => pick(alphabet)).join('');
}

const directory = await mkdtemp(join(tmpdir(), 'codemode-names-'));
try {
  const file = join(directory, 'names.ts');
  await writeFile(file, git('show', tag + ':' + source));
  const { toCodemodeIdentifier, comparableName, findToolNamed, pendingNamespaceOf } =
    await import(pathToFileURL(file));
  const rows = [];
  const distinct = new Set();
  while (distinct.size < 5000) {
    const first = part();
    const second = first + '__' + part();
    const name = pick([first, second, second + '__' + part(), part()]);
    if (distinct.has(name)) continue;
    distinct.add(name);
    const namespaces = [first, second, part(), name.normalize('NFC'), name];
    if (pick([true, false])) namespaces.reverse();
    const variant = name.toUpperCase() + '-';
    const candidates = pick([[part()], [variant], [variant, name + '.'], [variant, name, name],
      [name.normalize('NFC'), name.normalize('NFD')], [part(), name]]);
    const tools = candidates.map((name, index) => ({ name, index }));
    rows.push(JSON.stringify({
      name, candidates, namespaces, identifier: toCodemodeIdentifier(name), comparable: comparableName(name),
      match: findToolNamed(tools, name)?.index ?? null, pending: pendingNamespaceOf(name, namespaces) ?? null,
    }));
  }
  assert.ok(distinct.has(''));
  const output = new URL('../../Tests/PiSwiftCodemodeDiscoveryTests/Fixtures/', import.meta.url);
  await mkdir(output, { recursive: true });
  const header = JSON.stringify({ tag, commit, source, seed }).slice(0, -1);
  await writeFile(new URL('names-v1100.json', output), header + ',"rows":[\n' + rows.join(',\n') + '\n]}\n');
  console.log(tag, commit, seed, rows.length, 'distinct names');
} finally {
  await rm(directory, { recursive: true, force: true });
}
