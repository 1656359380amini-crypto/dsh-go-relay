// Offline synthetic Claude history through the installed SDK and unchanged adapter.
// No CLI login, model, download or user history. Run --help for the explicit large preset.
import assert from 'node:assert/strict';
import { execFileSync } from 'node:child_process';
import { randomUUID } from 'node:crypto';
import { readFileSync, realpathSync, statSync } from 'node:fs';
import { mkdir, mkdtemp, open, rm, utimes } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { dirname, join, resolve } from 'node:path';
import { fileURLToPath, pathToFileURL } from 'node:url';
import { parseArgs } from 'node:util';

const MiB = 1024 * 1024;
const PRESETS = {
  quick: { sessions: 40, projects: 4, normalBytes: 64 * 1024, largeSessions: 1, largeBytes: 2 * MiB },
  representative: { sessions: 256, projects: 8, normalBytes: 2 * MiB, largeSessions: 16, largeBytes: 24 * MiB },
};
const script = fileURLToPath(import.meta.url);
const vendorUrl = new URL('../agent-host/lib/vendor/agent-backends/agent-backends.mjs', import.meta.url);

async function generate(root, preset) {
  const home = join(root, 'home'), config = join(home, '.claude');
  const projects = Array.from({ length: preset.projects }, (_, i) => join(root, `project ${i}`));
  await Promise.all([home, ...projects].map(path => mkdir(path, { recursive: true })));
  const files = [];
  const payload = 'x'.repeat(4096);
  for (let index = 0; index < preset.sessions; index++) {
    const cwd = projects[index % projects.length];
    // The SDK transcript layout encodes ordinary project paths this way.
    // Longer keys use an SDK-private hash; fail rather than benchmark empty results.
    const key = cwd.replace(/[^a-zA-Z0-9]/g, '-');
    assert.ok(key.length <= 200, 'use a shorter TEMP/TMPDIR: the encoded project path exceeds 200 characters');
    const directory = join(config, 'projects', key);
    await mkdir(directory, { recursive: true });
    const id = randomUUID(), path = join(directory, `${id}.jsonl`);
    const target = index < preset.largeSessions ? preset.largeBytes : preset.normalBytes;
    const file = await open(path, 'wx');
    let bytes = 0, messages = 0, previous = null, first, buffer = '';
    try {
      for (let turn = 0; bytes < target; turn++) {
        for (const role of ['user', 'assistant']) {
          const uuid = randomUUID();
          first ??= uuid;
          const text = `Synthetic ${role} session ${index} turn ${turn} ${payload}`;
          const message = role === 'user' ? { role, content: text } : {
            role, id: `msg_synthetic_${index}_${turn}`, type: 'message', model: 'synthetic-model',
            content: [{ type: 'text', text }], stop_reason: 'end_turn',
            usage: { input_tokens: 1, output_tokens: 1 },
          };
          const line = JSON.stringify({
            parentUuid: previous, isSidechain: false, userType: 'external', cwd, sessionId: id,
            version: '2.1.346', gitBranch: 'synthetic', type: role, message, uuid,
            timestamp: new Date(1_700_000_000_000 + messages * 1000).toISOString(),
          }) + '\n';
          bytes += Buffer.byteLength(line);
          buffer += line;
          messages++;
          previous = uuid;
          if (buffer.length >= 256 * 1024) { await file.writeFile(buffer); buffer = ''; }
        }
      }
      if (buffer) await file.writeFile(buffer);
    } finally { await file.close(); }
    await utimes(path, 1_700_000_000 + index, 1_700_000_000 + index);
    const actualBytes = statSync(path).size;
    assert.equal(actualBytes, bytes);
    files.push({ id, cwd, bytes: actualBytes, messages, first, last: previous });
  }
  return { home, config, projects, files };
}

function isolatedEnvironment(root, fixture) {
  const env = {};
  // Keep only OS executable lookup/locale, not credentials, Node preload flags or CLI config.
  for (const [name, value] of Object.entries(process.env)) {
    if (['PATH', 'PATHEXT', 'SYSTEMROOT', 'WINDIR', 'COMSPEC', 'LANG', 'LC_ALL', 'TZ'].includes(name.toUpperCase())) env[name] = value;
  }
  return Object.assign(env, {
    HOME: fixture.home, USERPROFILE: fixture.home,
    APPDATA: join(fixture.home, 'AppData', 'Roaming'), LOCALAPPDATA: join(fixture.home, 'AppData', 'Local'),
    XDG_CONFIG_HOME: join(fixture.home, '.config'), XDG_DATA_HOME: join(fixture.home, '.local', 'share'),
    XDG_STATE_HOME: join(fixture.home, '.local', 'state'),
    CLAUDE_CONFIG_DIR: fixture.config, CODEX_HOME: join(fixture.home, '.codex'),
    TEMP: root, TMP: root, TMPDIR: root,
    ANTHROPIC_TELEMETRY_DISABLED: '1', CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC: '1',
  });
}

async function worker({ sdkEntry, version, mode, fixture }) {
  const importStart = performance.now();
  const vendor = await import(vendorUrl);
  vendor.useClaudeSdkModule(pathToFileURL(sdkEntry).href, version);
  const sdk = await import(pathToFileURL(sdkEntry));
  const importMs = performance.now() - importStart;
  const samples = [];
  const expected = mode === 'catalog-cwd' ? fixture.files.filter(file => file.cwd === fixture.projects[0]) : fixture.files;
  const expectedIds = new Set(expected.map(file => file.id));
  const largest = fixture.files.reduce((a, b) => a.bytes >= b.bytes ? a : b);
  for (let attempt = 0; attempt < 3; attempt++) {
    const rssBeforeBytes = process.memoryUsage().rss;
    const start = performance.now();
    if (mode === 'sdk-messages') {
      // This is SDK transcript parsing, not adapter preview or a resumed agent.
      const messages = await sdk.getSessionMessages(largest.id, { dir: largest.cwd });
      const totalMs = performance.now() - start;
      const rssAfterBytes = process.memoryUsage().rss;
      assert.equal(messages.length, largest.messages);
      assert.equal(new Set(messages.map(message => message.uuid)).size, largest.messages);
      assert.equal(messages[0].uuid, largest.first);
      assert.equal(messages.at(-1).uuid, largest.last);
      assert.ok(messages.every((message, i) => message.type === (i % 2 ? 'assistant' : 'user')));
      samples.push({ attempt, processCold: attempt === 0, totalMs, messages: messages.length,
        fileBytes: largest.bytes, correct: true, rssBeforeBytes, rssAfterBytes });
    } else {
      const partials = [];
      const scope = mode === 'catalog-all' ? { allProjects: true } : { cwd: fixture.projects[0] };
      const rows = await vendor.claudeBackend.catalog.list(scope, first => partials.push({
        elapsedMs: performance.now() - start, count: first.length, ids: first.map(row => row.id),
        rssBytes: process.memoryUsage().rss,
      }));
      const totalMs = performance.now() - start;
      const rssAfterBytes = process.memoryUsage().rss;
      assert.deepEqual(rows.map(row => row.id).sort(), [...expectedIds].sort());
      assert.ok(rows.every((row, i) => i === 0 || rows[i - 1].updatedAt >= row.updatedAt));
      const byId = new Map(expected.map(file => [file.id, file]));
      for (const row of rows) {
        assert.equal(row.backendId, 'claude');
        assert.equal(row.cwd, byId.get(row.id).cwd);
        assert.equal(row.bytes, byId.get(row.id).bytes);
      }
      assert.ok(partials.length > 0);
      for (const partial of partials) {
        assert.ok(partial.count > 0 && new Set(partial.ids).size === partial.count);
        assert.ok(partial.ids.every(id => expectedIds.has(id)));
      }
      samples.push({ attempt, processCold: attempt === 0, totalMs, sessions: rows.length, correct: true,
        partials: partials.map(({ ids, ...partial }) => partial), rssBeforeBytes, rssAfterBytes });
    }
  }
  return { mode, importMs, samples };
}

async function main() {
  const { values } = parseArgs({ options: {
    sdk: { type: 'string' }, preset: { type: 'string', default: 'quick' }, help: { type: 'boolean' },
  } });
  if (values.help) {
    console.log(`Usage: node runtime/tools/synthetic-session-benchmark.mjs --sdk <installed SDK directory or sdk.mjs> [--preset quick|representative]

quick (default): 40 JSONL files / 4 projects; one >=2 MiB, the rest >=64 KiB.
representative (explicit): 256 files / 8 projects; 16 >=24 MiB, the rest >=2 MiB; about 864 MiB.
Actual bytes are reported; complete user/assistant pairs can exceed each target slightly.
The SDK must already be installed. Nothing is downloaded or installed.

Each catalog scope and the largest-file SDK message read run in a fresh Node process,
followed by two reads in that same process. Fresh process does NOT mean cold OS cache.
Catalog timings use onPartial: the current adapter reads limit:32, then reads the full list.
RSS is sampled before/after each call and at partial delivery; it is not peak memory.
All data/config live in one temporary directory, removed after completion or failure.
JSON goes to stdout. Codex disk scanning, actual resume and preview are NOT_RUN.`);
    return;
  }
  const preset = PRESETS[values.preset];
  if (!preset) throw new Error('preset must be quick or representative');
  if (!values.sdk) throw new Error('pass --sdk pointing to an existing @anthropic-ai/claude-agent-sdk directory or sdk.mjs; no SDK is downloaded');
  let sdkEntry = realpathSync(resolve(values.sdk));
  if (statSync(sdkEntry).isDirectory()) sdkEntry = join(sdkEntry, 'sdk.mjs');
  assert.ok(statSync(sdkEntry).isFile(), 'SDK entry must be a file');
  const manifest = JSON.parse(readFileSync(join(dirname(sdkEntry), 'package.json'), 'utf8'));
  assert.equal(manifest.name, '@anthropic-ai/claude-agent-sdk');
  const root = realpathSync(await mkdtemp(join(tmpdir(), 'dsh-session-bench-')));
  try {
    const targetBytes = preset.normalBytes * (preset.sessions - preset.largeSessions) + preset.largeBytes * preset.largeSessions;
    console.error(`Generating ${values.preset}: ${preset.sessions} synthetic JSONL files, target ${targetBytes} bytes.`);
    const generationStart = performance.now();
    const fixture = await generate(root, preset);
    const generationMs = performance.now() - generationStart;
    const results = [];
    for (const mode of ['catalog-all', 'catalog-cwd', 'sdk-messages']) {
      const start = performance.now();
      const output = execFileSync(process.execPath, [script, '--worker'], {
        cwd: fixture.projects[0], env: isolatedEnvironment(root, fixture),
        input: JSON.stringify({ sdkEntry, version: manifest.version, mode, fixture }),
        encoding: 'utf8', maxBuffer: 1024 * 1024, timeout: 180_000, windowsHide: true,
      });
      results.push({ ...JSON.parse(output), processElapsedMs: performance.now() - start });
    }
    console.log(JSON.stringify({
      node: process.version, platform: process.platform, arch: process.arch, sdkVersion: manifest.version,
      preset: values.preset, generatedDataOnly: true, osCache: 'uncontrolled; generation and earlier workers can warm it',
      catalogCall: 'claudeBackend.catalog.list(scope, onPartial): SDK limit:32 read, then full read',
      rss: 'observed bytes at stated points, not peak',
      fixture: { sessions: fixture.files.length, projects: fixture.projects.length, targetBytes,
        actualBytes: fixture.files.reduce((n, file) => n + file.bytes, 0),
        smallestFileBytes: Math.min(...fixture.files.map(file => file.bytes)),
        largestFileBytes: Math.max(...fixture.files.map(file => file.bytes)),
        messages: fixture.files.reduce((n, file) => n + file.messages, 0), generationMs },
      results,
      notRun: ['Codex disk scanning (catalog requires app-server)', 'real agent resume', 'adapter preview', 'model calls'],
    }, null, 2));
  } finally { await rm(root, { recursive: true, force: true }); }
}

try {
  if (process.argv[2] === '--worker') {
    console.log(JSON.stringify(await worker(JSON.parse(readFileSync(0, 'utf8')))));
  } else await main();
} catch (error) {
  console.error(error.stack ?? String(error));
  process.exitCode = 1;
}
