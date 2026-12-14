import assert from 'node:assert/strict';
import { spawn } from 'node:child_process';
import { chmod, mkdtemp, readdir, rm } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { test } from 'node:test';

// Isolate TMPDIR in a child so every permission change belongs to this test.
// The backend is controlled, but staging and its EACCES are real filesystem I/O.
async function exercise() {
  const { chmod, readdir, stat, writeFile } = await import('node:fs/promises');
  const { tmpdir } = await import('node:os');
  const { join } = await import('node:path');
  const { AgentHub } = await import(process.argv[1]);
  const root = tmpdir();
  const png = 'iVBORw0KGgoAAAANSUhEUgAAAAIAAAADCAYAAAC56t6BAAAAFklEQVR4nGP8z8Dwn4GBgYGJAQrgDAAxOwIE7x6DkQAAAABJRU5ErkJggg==';
  let inputImage, backendDisposals = 0, directory;
  const warnings = [];
  const session = {
    ref: { backendId: 'codex', sessionId: 'owned' }, cwd: root, status: 'idle',
    capabilities: { images: { limits: {
      mediaTypes: ['image/png'], maxImageBytes: 1024, maxImagesPerMessage: 1,
      maxMessageImageBytes: 1024, maxImageDimension: 10, maxImagePixels: 100,
    } } },
    history: async () => [], subscribe: () => () => {},
    async submit(input) { inputImage = input.images[0]; return { accepted: true }; },
    async dispose() { backendDisposals++; session.status = 'disposed'; },
  };
  const hub = new AgentHub({
    dataRoot: join(root, 'hub-data'), logger: { warn: message => warnings.push(message) },
    load: async () => ({ claudeBackend: { id: 'claude' }, codexBackend: { id: 'codex', open: async () => session }, ACP_PRESETS: [] }),
  });
  try {
    const key = await hub.start({ backendId: 'codex', target: { kind: 'resume', sessionId: 'owned', cwd: root } });
    await hub.submit(key, { text: 'owned image', clientMessageId: 'once', images: [{ mediaType: 'image/png', base64: png }] });
    const directories = (await readdir(root)).filter(name => name.startsWith('dsh-agent-images-'));
    if (directories.length !== 1) throw new Error(`expected one staged directory, got ${directories.length}`);
    directory = join(root, directories[0]);
    await chmod(directory, 0o500);
    // Some Unix filesystems ignore these mode bits; do not call that a passing run.
    const denial = await writeFile(join(directory, 'permission-check'), '', { flag: 'wx' }).then(() => undefined, error => error.code);
    if (denial !== 'EACCES') return { skip: `filesystem did not enforce directory write permission (${denial ?? 'write succeeded'})` };
    const closeError = await hub.close(key).then(() => undefined, error => ({ code: error.code, errno: error.errno, syscall: error.syscall }));
    const readableAfterFailedClose = Buffer.from(await inputImage.read()).equals(Buffer.from(png, 'base64'));
    await chmod(directory, 0o700);
    const disposeError = await hub.dispose().then(() => undefined, error => ({ code: error.code, errno: error.errno, syscall: error.syscall }));
    const directoryAfterRetry = await stat(directory).then(() => true, error => {
      if (error.code === 'ENOENT') return false;
      throw error;
    });
    return { closeError, readableAfterFailedClose, disposeError, directoryAfterRetry, backendDisposals, warnings };
  } finally {
    if (directory) await chmod(directory, 0o700).catch(error => { if (error.code !== 'ENOENT') throw error; });
    await hub.dispose();
  }
}

for (const [name, path] of [
  ['host', '../agent-host/lib/agents/hub.js'],
  ['bridge', '../bridge/dsh-go-bridge/lib/agents/hub.js'],
]) {
  test(`${name}: failed retirement keeps image ownership until a later dispose succeeds`, {
    skip: process.platform === 'win32' || process.getuid?.() === 0
      ? 'requires Unix directory permissions enforced for a non-root process' : false,
  }, async t => {
    const root = await mkdtemp(join(tmpdir(), 'agent-retirement-cleanup-'));
    try {
      const child = spawn(process.execPath, ['--input-type=module', '--eval',
        `console.log(JSON.stringify(await (${exercise.toString()})()));`, new URL(path, import.meta.url).href], {
        cwd: root, env: { ...process.env, TMPDIR: root }, stdio: ['ignore', 'pipe', 'pipe'],
      });
      let stdout = '', stderr = '';
      child.stdout.setEncoding('utf8').on('data', value => { stdout += value; });
      child.stderr.setEncoding('utf8').on('data', value => { stderr += value; });
      const outcome = await new Promise((resolve, reject) => {
        child.once('error', reject);
        child.once('close', (code, signal) => resolve({ code, signal }));
      });
      assert.deepEqual(outcome, { code: 0, signal: null }, stderr);
      assert.equal(stderr, '');
      const report = JSON.parse(stdout);
      if (report.skip) { t.skip(report.skip); return; }
      t.diagnostic(JSON.stringify(report));
      assert.deepEqual({
        close: report.closeError?.code ?? 'fulfilled',
        readableAfterFailedClose: report.readableAfterFailedClose,
        retry: report.disposeError?.code ?? 'fulfilled',
        directoryAfterRetry: report.directoryAfterRetry,
        backendDisposals: report.backendDisposals,
      }, {
        close: 'EACCES', readableAfterFailedClose: true, retry: 'fulfilled',
        directoryAfterRetry: false, backendDisposals: 1,
      });
    } finally {
      // The child has closed; repair and remove only this invocation's owned paths.
      for (const name of await readdir(root)) {
        if (name.startsWith('dsh-agent-images-')) await chmod(join(root, name), 0o700);
      }
      await rm(root, { recursive: true, force: true });
    }
  });
}
