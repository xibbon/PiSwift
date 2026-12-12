// Run fixtures against unmodified source from the v1.10.0 tag.
import { execFileSync, spawn } from 'node:child_process';
import { mkdir, symlink, writeFile } from 'node:fs/promises';
import { homedir } from 'node:os';
import { join } from 'node:path';
import { pipeline } from 'node:stream/promises';
import { cachedMirror } from './mirror-cache.mjs';

export const upstreamTag = 'v1.10.0';
const commit = '23b38e60d3506a7fefc2b31db65e680f4d7a8350';
const upstream = join(homedir(), 'cvs/pi/pi-mono');
const packages = ['chord', 'durable', 'ai', 'telemetry', 'schema', 'codemode'];
const defaultDependencies = ['typebox@1.3.27', 'partial-json@0.1.7', 'diff@8.0.4'];

function completion(child) {
  return new Promise((resolve, reject) => {
    child.on('error', reject);
    child.on('close', code => code === 0 ? resolve() : reject(new Error(`Mirror command exited ${code}`)));
  });
}

export function mirrorV1100({ dependencies = defaultDependencies } = {}) {
  const resolved = execFileSync('git', ['-C', upstream, 'rev-parse', 'refs/tags/' + upstreamTag + '^{commit}'],
    { encoding: 'utf8' }).trim();
  if (resolved !== commit) throw new Error('Unexpected commit for ' + upstreamTag + ': ' + resolved);
  return cachedMirror({
    tag: upstreamTag, generatorURL: import.meta.url, dependencies,
    build: async directory => {
      const archive = spawn('git', ['-C', upstream, 'archive', commit,
        ...packages.map(name => `packages/${name}/src`)], { stdio: ['ignore', 'pipe', 'inherit'] });
      const extract = spawn('tar', ['-x', '-C', directory], { stdio: ['pipe', 'inherit', 'inherit'] });
      await Promise.all([completion(archive), completion(extract),
        pipeline(archive.stdout, extract.stdin).catch(error => {
          if (error.code !== 'EPIPE') throw error;
        })]);
      execFileSync('npm', ['install', '--prefix', directory, '--no-audit', '--no-fund',
        '--ignore-scripts', '--offline', ...dependencies], { stdio: 'inherit' });
      await mkdir(join(directory, 'node_modules/@earendil-works'), { recursive: true });
      for (const name of packages) {
        const manifest = JSON.parse(execFileSync('git', ['-C', upstream, 'show',
          `${commit}:packages/${name}/package.json`], { encoding: 'utf8' }));
        const exports = {};
        for (const [key, value] of Object.entries(manifest.exports)) {
          if (value.source) exports[key] = value.source;
          else if (name === 'ai' && value.import?.startsWith('./dist/')) {
            exports[key] = value.import.replace('./dist/', './src/').replace(/\.js$/, '.ts');
          }
        }
        await writeFile(join(directory, `packages/${name}/package.json`), JSON.stringify({ type: 'module', exports }));
        await symlink(join('..', '..', 'packages', name), join(directory, 'node_modules', manifest.name));
      }
    },
  });
}
