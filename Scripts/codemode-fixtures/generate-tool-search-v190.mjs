// Run with Node 22.15+ and the tagged TypeBox package in the local npm cache.
import assert from 'node:assert/strict';
import { execFileSync } from 'node:child_process';
import { mkdir, mkdtemp, readFile, rm, writeFile } from 'node:fs/promises';
import { registerHooks } from 'node:module';
import { join } from 'node:path';
import { fileURLToPath, pathToFileURL } from 'node:url';

const repo = process.argv[2];
if (!repo) throw new Error('Usage: node generate-tool-search-v190.mjs <pi-mono repository>');

const tag = 'v1.9.0';
const root = fileURLToPath(new URL('../..', import.meta.url));
const fixtures = join(root, 'Tests/PiSwiftCodingAgentTests/fixtures');
const original = JSON.parse(await readFile(join(fixtures, 'codemode-cm-v152.json'), 'utf8'));
assert.equal(original.tag, 'v1.5.2');
const entry = 'packages/coding-agent/src/extensions/tool-search/tool.ts';
const discovery = 'packages/codemode/src/discovery.ts';
const inputSchema = 'packages/mcp/src/input-schema.ts';

await mkdir(join(root, '.build'), { recursive: true });
const directory = await mkdtemp(join(root, '.build/tool-search-v190-'));
try {
  const archive = execFileSync('git', ['-C', repo, 'archive', tag, entry,
    'packages/coding-agent/package.json', 'packages/codemode/src', inputSchema]);
  execFileSync('tar', ['-x', '-C', directory], { input: archive });
  const manifest = JSON.parse(await readFile(join(directory, 'packages/coding-agent/package.json'), 'utf8'));
  await writeFile(join(directory, 'package.json'), '{"private":true,"type":"module"}\n');
  execFileSync('npm', ['install', '--offline', '--ignore-scripts', '--no-audit', '--no-fund',
    '--prefix', directory, 'typebox@' + manifest.dependencies.typebox]);

  // Resolve the two workspace imports to the source files that export the tagged functions.
  const modules = new Map([
    ['@earendil-works/pi-codemode/discovery', discovery],
    ['@earendil-works/pi-mcp', inputSchema],
  ]);
  const hooks = registerHooks({
    resolve(specifier, context, nextResolve) {
      const source = modules.get(specifier);
      return source ? { url: pathToFileURL(join(directory, source)).href, shortCircuit: true }
                    : nextResolve(specifier, context);
    },
  });
  const { createToolSearchToolDefinition } = await import(pathToFileURL(join(directory, entry)));
  hooks.deregister();

  const ranking = [];
  for (const { query, limit } of original.ranking) {
    let active = [];
    const tools = {
      getAllTools: () => original.tools,
      getActiveTools: () => active,
      setActiveTools: names => { active = names; },
    };
    const result = await createToolSearchToolDefinition({ tools }).execute('fixture', { query, limit });
    assert.deepEqual(result.details.loaded, active);
    assert.equal(result.content.length, 1);
    assert.equal(result.content[0].type, 'text');
    ranking.push({ query, limit, names: active, text: result.content[0].text });
  }
  await writeFile(join(fixtures, 'tool-search-v190.json'), JSON.stringify({ tag, ranking }, null, 2) + '\n');
  console.log(`Generated ${ranking.length} rows from ${original.tools.length} tools at ${tag}.`);
} finally {
  await rm(directory, { recursive: true, force: true });
}
