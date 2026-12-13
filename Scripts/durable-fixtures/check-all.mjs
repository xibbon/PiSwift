// Run every durable fixture generator and shared-file export check in sequence.
// A failed command stops the entry point. No checked-in fixture is rewritten.
import { readdir, readFile } from 'node:fs/promises';
import { spawnSync } from 'node:child_process';
import { fileURLToPath } from 'node:url';

const directory = fileURLToPath(new URL('./', import.meta.url));
const repository = fileURLToPath(new URL('../../', import.meta.url));
const run = (label, executable, args, options = {}) => {
  console.log(`Checking ${label}`);
  const started = performance.now();
  const result = spawnSync(executable, args, { stdio: 'inherit', cwd: repository, ...options });
  if (result.error) throw result.error;
  if (result.status !== 0) process.exit(result.status ?? 1);
  console.log(`Checked ${label}: pass in ${((performance.now() - started) / 1000).toFixed(3)} s`);
};
const names = (await readdir(directory)).filter(name => name.startsWith('generate-') && name.endsWith('.mjs')).sort();
// Check the v5 records before the historical continuations.
names.sort((a, b) => Number(b.startsWith('generate-v1100-')) - Number(a.startsWith('generate-v1100-')));
names.push('run-w5-examples.mjs');
for (const name of names) {
  const path = fileURLToPath(new URL(name, import.meta.url));
  if (!(await readFile(path, 'utf8')).includes("'--check'")) throw new Error(`${name} has no check mode`);
  // This two-language chain must use the current tag after Swift's built-ins advance.
  // Its original v1.5.2 mode remains available on the generator itself.
  const args = name === 'generate-d12-migration-chains-v152.mjs'
    ? ['--experimental-strip-types', path, '--v190', '--check']
    : ['--experimental-strip-types', path, '--check'];
  run(name, process.execPath, args);
}
run('generate-read-fixtures.mjs --v160', process.execPath,
  ['--experimental-strip-types', fileURLToPath(new URL('generate-read-fixtures.mjs', import.meta.url)),
    '--v160', '--check']);
// v1.6.0 continuations reuse the checked-in older inputs and keep their old modes.
for (const name of ['generate-v152-fixtures.mjs', 'generate-d5b-phase-v152.mjs',
  'generate-d5b-endings-v152.mjs', 'generate-d5b-reverse-v152.mjs',
  'generate-d5b-restart-round1-v152.mjs',
  'generate-d6-resume-v152.mjs', 'generate-d5b-conversations-v152.mjs',
  'generate-d6-conversations-v152.mjs', 'generate-d12-codemode-image-v152.mjs']) {
  run(`${name} --v160`, process.execPath, ['--experimental-strip-types',
    fileURLToPath(new URL(name, import.meta.url)), '--v160', '--check']);
}
for (const name of ['generate-d5b-conversations-v152.mjs', 'generate-d12-harness-streams-v152.mjs',
  'generate-d12-codemode-image-v152.mjs']) {
  run(`${name} --v190`, process.execPath, ['--experimental-strip-types',
    fileURLToPath(new URL(name, import.meta.url)), '--v190', '--check']);
}
// Repeat the current continuation with a real pi_ namespace on each SQLite file.
const restartDrivers = ['d5b-phase', 'd5b-reverse', 'd5b-restart-round1', 'd5b-endings',
  'd6-resume', 'd6-conversations', 'restart-endings', 'd7-deferred'];
const prefixEnvironment = { env: { ...process.env, PI_DU2_PREFIX: '1' } };
for (const driver of restartDrivers) {
  const name = `generate-${driver}-v152.mjs`;
  const args = ['--experimental-strip-types', fileURLToPath(new URL(name, import.meta.url)), '--check'];
  run(`${name} --v190`, process.execPath, [...args, '--v190']);
  run(`${name} --v190 (prefixed)`, process.execPath, [...args, '--v190'], prefixEnvironment);

}
for (const driver of ['v160-signals', 'v160-tool-parks', 'v160-d3b-children',
  'v160-d4-gate', 'v160-d4-input', 'v160-d5-hooks', 'v170-signal-usage']) {
  const name = `generate-${driver}.mjs`;
  run(`${name} --v190`, process.execPath, ['--experimental-strip-types',
    fileURLToPath(new URL(name, import.meta.url)), '--v190', '--check']);
}
// The v5 writer and reader use the same release for fresh records.
for (const driver of ['d12-migration-chains', 'd12-codemode-image', 'd5b-conversations', 'd5b-restart-round1', 'd5b-reverse',
  'd6-resume', 'd6-conversations']) {
  const name = 'generate-' + driver + '-v152.mjs';
  const args = ['--experimental-strip-types', fileURLToPath(new URL(name, import.meta.url)), '--v1100', '--check'];
  run(name + ' --v1100', process.execPath, args);
  if (restartDrivers.includes(driver)) run(name + ' --v1100 (prefixed)', process.execPath, args, prefixEnvironment);
}
for (const driver of ['tool-parks', 'd3b-children', 'd4-gate', 'd4-input', 'd5-hooks']) {
  const name = 'generate-v160-' + driver + '.mjs';
  run(name + ' --v1100', process.execPath, ['--experimental-strip-types',
    fileURLToPath(new URL(name, import.meta.url)), '--v1100', '--check']);
}
for (const name of ['retrySleep', 'pollSleep', 'legacyRunningRetry']) {
  run(`generate-v152-resume-oracle.mjs --v160 --case ${name}`, process.execPath,
    ['--experimental-strip-types', fileURLToPath(new URL('generate-v152-resume-oracle.mjs', import.meta.url)),
      '--v160', '--case', name, '--check']);
}
// The default search check is pinned to v1.4.0. Check the second tagged output too.
run('generate-search-fixtures.mjs --v152', process.execPath,
  ['--experimental-strip-types', fileURLToPath(new URL('generate-search-fixtures.mjs', import.meta.url)), '--v152', '--check']);
const checks = (await readdir(directory)).filter(name => /^check-.*-exports\.mjs$/.test(name)).sort();
for (const name of checks) {
  run(name, process.execPath, ['--experimental-strip-types', fileURLToPath(new URL(name, import.meta.url))]);
}
const chordDirectory = fileURLToPath(new URL('../chord-fixtures/', import.meta.url));
const chordNames = (await readdir(chordDirectory)).filter(name => name.startsWith('generate-') && name.endsWith('.mjs')).sort();
for (const name of chordNames) {
  const path = fileURLToPath(new URL(`../chord-fixtures/${name}`, import.meta.url));
  run(`chord/${name}`, process.execPath, ['--experimental-strip-types', path, '--check']);
  if (['generate-delta-fixtures.mjs', 'generate-json-fixtures.mjs', 'generate-tracker-fixtures.mjs'].includes(name)) {
    run(`chord/${name} --v152`, process.execPath, ['--experimental-strip-types', path, '--v152', '--check']);
  }
}
// One Swift invocation keeps the shared-file proof and every tagged v1.5.2
// cross-language fixture in the same result. The full durable suite is still
// run separately by the release proof command.
const suites = [
  'HarnessPendingNamespaceTests', 'PendingNamespaceFileTests',
  'CodemodeNamespaceFileTests', 'PendingCodemodeTests', 'CodemodeFixtureTests', 'CodemodeDurableTests',
  'LiveRetryFileTests', 'D1SqliteMigrationTests', 'DU2SqliteMigrationTests', 'Schema3CrossLanguageTests', 'CodemodeWarningFileTests',
  'D3aBaselineProbeTests.sequentialBytes', 'SqliteStorageTests', 'SqliteFacadeTests',
  'D2SignalFixtureTests', 'D3aToolParkFixtureTests', 'D3bCrossLanguageFixtureTests', 'D5HookFixtureTests',
  'SharedFileCloseoutTests', 'D4SharedFileCloseoutTests', 'D4SharedFileResumeTests',
  'D1V160FixtureTests', 'D2TaggedBatchFixtureTests',
  'HarnessSignalsTests', 'UpstreamSignalExamplesTests', 'D5aRestartFixtureTests',
  'D5bConversationFixtureTests', 'D5bEndingFixtureTests', 'D5bRestartMatrixTests',
  'D5bReverseFixtureTests', 'D5bTaggedPhaseFixtureTests', 'D6ConversationFixtureTests',
  'D6ResumeFixtureTests', 'D7CrossLanguageFixtureTests', 'D8SchemaVectorsTests',
  'D9ConcurrentWriterTests', 'HarnessReadOnlyD9Tests', 'FixtureV130CompatibilityTests',
  'D9DurableViewerTests', 'CodemodeAdapterTests', 'HarnessDeferredProgressD7Tests',
  'D12SqliteReadOnlyTests', 'D12PrefixRecordTests', 'D12MigrationChainTests', 'D12HarnessStreamTests',
  'HarnessStateWatchTests', 'HarnessViewMeasurementsD4Tests',
  'SessionCacheReadCountsD3bTests', 'SessionCacheMeasurementsD3bTests',
  'D6ToolHookTests', 'D6HookReadsTests', 'SearchFixtureTests',
  'StructuredToolSchemaFixtureTests', 'ToolReadDifferentialTests',
  'HarnessToolGateTests', 'HarnessInputEntryTests', 'DV3CrossLanguageFixtureTests',
];
// Record the migration result separately so a failed raw-row assertion is visible
// in its matrix cell. The process still exits with a failure after printing the matrix.
const recordChecks = spawnSync('swift', ['test', '--skip-build', '--filter', 'D1V152FixtureTests'],
  { cwd: repository, stdio: 'inherit' });
if (recordChecks.error) throw recordChecks.error;
run('two-language Swift matrix', 'swift', ['test', '--skip-build', '--filter', suites.join('|')]);
const prefixSuites = ['D5aRestartFixtureTests', 'D5bEndingFixtureTests', 'D5bTaggedPhaseFixtureTests',
  'D5bRestartMatrixTests', 'D5bReverseFixtureTests', 'D6ConversationFixtureTests', 'D6ResumeFixtureTests'];
run('prefixed Swift continuations', 'swift', ['test', '--skip-build', '--filter', prefixSuites.join('|')], prefixEnvironment);
const rows = [
  ['v1.10.0 codemode start v3, pending call, resolved tool and journal replay', 'FILE',
    'DU1b reopen', 'DU1b continue', 'DU1b reopen pi_', 'DU1b continue pi_', 'DU1b reopen', 'DU1b continue'],
  ['v1.10.0 pending namespaces, rename, timeout, result and v4 migration', 'FILE',
    'DU1a reopen', 'DU1a continue', 'DU1a reopen pi_', 'DU1a continue pi_', 'DU1a reopen', 'DU1a continue'],
  ['B1–B3 record reads', 'FILE', 'D1', 'D12', 'D12', 'D12', 'D1', 'D12'],
  ['v1.8.0 schema 3 indexed identities, rollback and older readers', 'FILE',
    'DU2 TS v2 migration and TS v3 reads', 'DU2 Swift v2 migration and Swift v3 reads',
    'DU2 app_ TS v2/v3; other namespace checked', 'DU2 app_ Swift v2/v3; other namespace checked',
    'DU2 format-1 indexed records', 'DU2 format-1 indexed records'],
  ['v1.8.0 codemode terminal diagnostics, live nested results and old terminal results', 'FILE',
    'DU6 Swift reopen', 'DU6 tagged reopen', 'DU6 Swift reopen app_', 'DU6 tagged reopen app_',
    'DU6 Swift reopen', 'DU6 tagged reopen'],
  ['JSONL first sidecar and first append after reclaim', 'FILE',
    'N/A (JSONL format)', 'N/A (JSONL format)', 'N/A (JSONL format)', 'N/A (JSONL format)',
    'DU2 markers and sidecar records', 'DU2 markers and sidecar records'],
  ...['v3 generation retry', 'v3 compaction retry', 'new v4 retry'].map(feature =>
    [feature, 'FILE', 'LiveRetryFileTests', 'LiveRetryFileTests', 'LiveRetryFileTests pi_',
      'LiveRetryFileTests pi_', 'LiveRetryFileTests', 'LiveRetryFileTests']),
  ['B4 batch and torn cut', 'FILE', 'D2', 'D2', 'D2', 'D2', 'D2', 'D2'],
  ['v1.6.0 signal sleep, delivery, and expiry', 'FILE', 'D2 parked, early delivery, expiry',
    'D2 parked', 'prefixed v1.9 continuation', 'prefixed v1.9 continuation', 'D2 parked, early delivery, expiry', 'D2 parked'],
  ['v1.7.0 SignalState task result and continuation', 'FILE', 'DV3', 'DV3', 'DV3 pi_', 'DV3 pi_', 'DV3', 'DV3'],
  ['v1.7.0 pi.usage imageOutput and cost.totalFromProvider', 'FILE', 'DV3', 'DV3', 'DV3 pi_', 'DV3 pi_', 'DV3', 'DV3'],
  ['v1.6.0 tool parks, any wait, cancel, and duration across reopen', 'FILE', 'D3a all four cases',
    'D3a all four cases', 'prefixed v1.9 continuation', 'prefixed v1.9 continuation', 'D3a all four cases', 'D3a all four cases'],
  ['v1.6.0 keyed nested calls, notify settlement, and parked-child restart', 'FILE', 'D3b three cases',
    'D3b three cases', 'prefixed v1.9 continuation', 'prefixed v1.9 continuation', 'D3b three cases', 'D3b three cases'],
  ['v1.6.0 beforeTool gated call', 'FILE', 'D4 gate', 'D4 gate', 'D4 gate pi_', 'D4 gate pi_', 'D4 gate', 'D4 gate'],
  ['v1.6.0 kept input after abort', 'FILE', 'D4 kept input', 'D4 kept input', 'D4 kept input pi_', 'D4 kept input pi_', 'D4 kept input', 'D4 kept input'],
  ['B5 live read-only refresh', 'FILE', 'D12', 'D12', 'D12', 'D12', 'D9', 'D9'],
  ['watches and views', 'N/A', 'HarnessStateWatch/HarnessViewMeasurementsD4', 'HarnessStateWatch/HarnessViewMeasurementsD4', 'HarnessStateWatch/HarnessViewMeasurementsD4', 'HarnessStateWatch/HarnessViewMeasurementsD4', 'HarnessStateWatch/HarnessViewMeasurementsD4', 'HarnessStateWatch/HarnessViewMeasurementsD4'],
  ['Session writer/group commit', 'SCRIPT', 'D7', 'D7', 'D7 pi_', 'D7 pi_', 'D7', 'D7'],
  ['cached reads', 'N/A', 'SessionCacheReadCountsD3b/SessionCacheMeasurementsD3b', 'SessionCacheReadCountsD3b/SessionCacheMeasurementsD3b', 'SessionCacheReadCountsD3b/SessionCacheMeasurementsD3b', 'SessionCacheReadCountsD3b/SessionCacheMeasurementsD3b', 'SessionCacheReadCountsD3b/SessionCacheMeasurementsD3b', 'SessionCacheReadCountsD3b/SessionCacheMeasurementsD3b'],
  ['held Session commits/crash/close', 'FILE', 'D12 D7 cross-open', 'D12 D7 cross-open', 'D12 D7 cross-open pi_', 'D12 D7 cross-open pi_', 'D12 D7 cross-open', 'D12 D7 cross-open'],
  ['six Harness provider streams', 'SCRIPT', 'D12 Harness streams', 'D12 Harness streams', 'N/A (logical script)', 'N/A (logical script)', 'D12 Harness streams', 'D12 Harness streams'],
  ['restart finish/drain', 'FILE', 'D5b', 'D5b', 'D5b pi_', 'D5b pi_', 'D5b', 'D5b'],
  ['all restart phases', 'FILE', 'D5a/D5b/D6', 'D12 reverse phases', 'D5a/D5b/D6 pi_', 'D12 reverse phases pi_', 'D5a/D5b/D6', 'D12 reverse phases'],
  ['all restart endings', 'FILE', 'D5b', 'D12 endings reverse', 'D5b pi_', 'D12 endings reverse pi_', 'D5b', 'D12 endings reverse'],
  ['continue and turn limit', 'FILE', 'D12 tagged pre-events', 'D5b', 'D12 tagged pre-events pi_', 'D5b pi_', 'D12 tagged pre-events', 'D5b'],
  ['run failure ×10', 'FILE', 'D5b', 'D12 endings reverse', 'D5b pi_', 'D12 endings reverse pi_', 'D5b', 'D12 endings reverse'],
  ['handoff', 'FILE', 'D12 tagged pre-events', 'D5b', 'D12 tagged pre-events pi_', 'D5b pi_', 'D12 tagged pre-events', 'D5b'],
  ['tool v3 resume cases', 'FILE', 'D6', 'D6', 'D6 pi_', 'D6 pi_', 'D6', 'D6'],
  ['afterRun task in flight', 'FILE', 'D6', 'D6', 'D6 pi_', 'D6 pi_', 'D6', 'D6'],
  ['stored atomic submit', 'FILE', 'D12 D6 atomic cross-open', 'D12 D6 atomic cross-open', 'D12 D6 atomic cross-open pi_', 'D12 D6 atomic cross-open pi_', 'D12 D6 atomic cross-open', 'D12 D6 atomic cross-open'],
  ['hooks', 'SCRIPT', 'D6', 'D6', 'N/A (logical script)', 'N/A (logical script)', 'D6', 'D6'],
  ['validation and coercion', 'SCRIPT', 'D8', 'D8', 'N/A (logical script)', 'N/A (logical script)', 'D8', 'D8'],
  ['structured read/image', 'SCRIPT', 'D4/D8', 'D4/D8', 'N/A (logical script)', 'N/A (logical script)', 'D4/D8', 'D4/D8'],
  ['persisted codemode read image', 'SCRIPT', 'D12 JSC image', 'D12 JSC image', 'N/A (logical script)', 'N/A (logical script)', 'D12 JSC image', 'D12 JSC image'],
  ['search', 'SCRIPT', 'D8', 'D8', 'N/A (logical script)', 'N/A (logical script)', 'D8', 'D8'],
  ['compaction policy', 'SCRIPT', 'D12 D5b seeds 30–31', 'D12 D5b seeds 30–31', 'N/A (logical script)', 'N/A (logical script)', 'D12 D5b seeds 30–31', 'D12 D5b seeds 30–31'],
  ['v1.3.0/v1.4.0 migration chain', 'FILE', 'D12 migration chains', 'D12 migration chains', 'D12 migration chains pi_', 'D12 migration chains pi_', 'D12 migration chains', 'D12 migration chains'],
];
const phaseRows = [
  ...['request-retry', 'request-backoff', 'request-exhausted', 'sleeping-retry',
    'waiting-tools', 'prepare-limit', 'poll-retry', 'poll-cancel',
    'poll-clock-backward', 'crash-clean-close', 'charge-limit', 'drop-partial',
    'abort-limit'].map(phase => [phase, 'D5bRestartMatrix/D12']),
  ...['extension-run', 'extension-abort', 'compaction', 'nested-extension']
    .map(phase => [phase, 'D5aRestartFixtures/D12']),
  ...['unoffered', 'missing', 'invalid', 'blocked', 'safe-replay', 'unsafe-replay',
    'restart-limit', 'afterRun-cutoff', 'nested-restart']
    .map(phase => [phase, 'D6ResumeFixtures']),
  ...['afterTools', 'yield'].map(phase => [phase, 'D5HookFixtureTests']),
];
rows.splice(rows.findIndex(row => row[0] === 'all restart phases') + 1, 0,
  ...phaseRows.map(([phase, proof]) => [`phase: ${phase}`, 'FILE', proof, proof,
    proof + ' pi_', proof + ' pi_', proof, proof]));
if (recordChecks.status !== 0) {
  rows.find(row => row[0] === 'B1–B3 record reads')[2] = 'FAIL (D1V152FixtureTests; see Swift test output)';
  process.exitCode = 1;
}
console.log('Feature | Kind | TS→Swift SQLite | Swift→TS SQLite | TS→Swift prefix | Swift→TS prefix | TS→Swift JSONL | Swift→TS JSONL');
console.log('--- | --- | --- | --- | --- | --- | --- | ---');
for (const [feature, kind, ...tests] of rows) console.log(`${feature} | ${kind} | ${tests.map(test =>
  /^(?:N\/A|FAIL)/.test(test) ? test : kind === 'N/A' ? `N/A (${test})` : `${kind} pass (${test})`).join(' | ')}`);
const gaps = rows.flatMap(([, , ...cells]) => cells).filter(cell => cell === 'GAP').length;
const limits = [
  'iOS simulator JavaScriptCore test: PiSwift-Package scheme builds PiReviewExtensionTests/ReviewCommandTests.swift, which uses unavailable iOS Process and macOS-only PiReview.isReviewActive; the image sandbox runs on macOS and both iOS library targets build.',
];
console.log('LIMIT list:');
for (const limit of limits) console.log(`LIMIT: ${limit}`);
console.log(`Durable fixture checks ${process.exitCode ? 'failed' : 'passed'}: ${names.length} durable generators, ${checks.length} export checks, ${chordNames.length} chord generators; matrix has ${gaps} GAP cells.`);
if (gaps) process.exitCode = 2;
