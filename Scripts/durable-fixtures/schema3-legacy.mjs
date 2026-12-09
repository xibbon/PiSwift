// Build the actual v1.7 Swift reader and writer without package dependencies.
import { execFileSync } from 'node:child_process';
import { copyFile, mkdir } from 'node:fs/promises';
import { join } from 'node:path';
import { fileURLToPath } from 'node:url';

const revision = '749eeef2eba0abffd4ad071f81e387da5a0ffac3';
const repository = fileURLToPath(new URL('../../', import.meta.url));
const durable = ['Documents', 'DurableStorage', 'Errors', 'IDs', 'MemoryTables', 'Queries', 'RecordCoding',
  'Records', 'SessionErrors', 'SqliteDatabase', 'SqliteMigrations', 'SqliteSchema', 'SqliteStorage',
  'SqliteStorageCommit', 'SqliteStorageCommitChecks', 'SqliteStorageCommitState', 'SqliteStoragePendingWrites',
  'SqliteStorageStatements'];

export async function buildLegacySwift(directory) {
  const probe = join(directory, 'Sources/Schema2Proof');
  await mkdir(probe, { recursive: true });
  const archive = execFileSync('git', ['-C', repository, 'archive', revision, 'Sources/PiSwiftChord',
    'Sources/PiSwiftTelemetry', ...durable.map(name => `Sources/PiSwiftDurable/${name}.swift`)]);
  execFileSync('tar', ['-xf', '-', '-C', directory], { input: archive });
  await copyFile(new URL('./schema3-legacy/Package.swift', import.meta.url), join(directory, 'Package.swift'));
  await copyFile(new URL('./schema3-legacy/main.swift', import.meta.url), join(probe, 'main.swift'));
  execFileSync('swift', ['build', '--package-path', directory, '--product', 'Schema2Proof'], { stdio: 'inherit' });
  const bin = execFileSync('swift', ['build', '--package-path', directory, '--show-bin-path'],
    { encoding: 'utf8' }).trim();
  return (...args) => execFileSync(join(bin, 'Schema2Proof'), args, { stdio: 'inherit' });
}
