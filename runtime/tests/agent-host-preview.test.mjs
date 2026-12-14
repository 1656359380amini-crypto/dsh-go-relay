// Preview reads a catalog without allocating a live session; adapters own the history.
import assert from 'node:assert/strict';
import { mkdtempSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { test } from 'node:test';
import { setImmediate as turn } from 'node:timers/promises';
import { AgentHub as HostHub } from '../agent-host/lib/agents/hub.js';
import { createAgentCommands as hostCommands, runAgentCommand as hostRun } from '../agent-host/lib/agents/commands.js';
import { AgentHub as BridgeHub } from '../bridge/dsh-go-bridge/lib/agents/hub.js';
import { createAgentCommands as bridgeCommands, runAgentCommand as bridgeRun } from '../bridge/dsh-go-bridge/lib/agents/commands.js';

const implementations = [
  ['host', HostHub, hostCommands, hostRun], ['bridge', BridgeHub, bridgeCommands, bridgeRun],
];

function fixture(t, [, Hub, commands, run], { preview, holdLoad = false } = {}) {
  const root = mkdtempSync(join(tmpdir(), 'agent-preview-'));
  const loading = Promise.withResolvers(), loaded = Promise.withResolvers();
  const calls = [];
  let sharedClosed = false;
  if (!holdLoad) loaded.resolve();
  const backend = id => ({ id,
    async detect() { calls.push(['detect', id]); throw new Error('preview must not detect'); },
    async open() { calls.push(['open', id]); throw new Error('preview must not open a session'); },
  });
  const codex = backend('codex');
  if (preview) codex.catalog = { async preview(...args) { calls.push(['preview', ...args]); return preview(...args); } };
  const hub = new Hub({ dataRoot: root, load: async () => {
    loading.resolve(); await loaded.promise;
    return { claudeBackend: backend('claude'), codexBackend: codex, ACP_PRESETS: [],
      async closeAllCodexHubs() { sharedClosed = true; },
    };
  } });
  t.after(async () => { loaded.resolve(); await hub.dispose(); rmSync(root, { recursive: true, force: true }); });
  const ops = commands(hub);
  return { hub, calls, loading, loaded, get sharedClosed() { return sharedClosed; },
    request: message => run(ops, { op: 'preview', backend: 'codex', sessionId: 'saved', ...message }),
  };
}

for (const implementation of implementations) {
  const [name] = implementation;
  test(`${name}: preview forwards the requested page without detecting or opening`, async t => {
    const page = { events: [
      { type: 'user.message', id: 'u1', anchor: 'u1', source: 'user', text: 'hello', blocks: [], seq: 4, time: 1 },
      { type: 'assistant.message', attemptId: 'a1', seq: 5, blocks: [{ type: 'text', text: 'hello back' }], canonical: true },
    ], hasEarlier: true };
    const f = fixture(t, implementation, { preview: async () => page });
    assert.deepEqual(await f.request({ limit: 2 }), { ok: true, result: page });
    assert.deepEqual(f.calls, [['preview', 'saved', { limit: 2 }]]);
    assert.deepEqual(f.hub.liveSessions(), []);
  });

  test(`${name}: preview distinguishes a missing capability from an unknown backend`, async t => {
    const f = fixture(t, implementation);
    assert.equal((await f.request()).error?.code, 'unsupported');
    assert.equal((await f.request({ backend: 'missing' })).error?.code, 'unknown-backend');
    assert.deepEqual(f.calls, []);
  });

  test(`${name}: an unavailable preview stays distinct from empty history`, async t => {
    const f = fixture(t, implementation, { preview: async () => undefined });
    assert.deepEqual(await f.request(), { ok: true, result: { events: null } });
    assert.deepEqual(f.calls, [['preview', 'saved', undefined]]);
  });

  test(`${name}: malformed preview requests never reach the catalog`, async t => {
    const f = fixture(t, implementation, { preview: async () => ({ events: [], hasEarlier: false }) });
    for (const message of [{ backend: '' }, { sessionId: '' }, { sessionId: 2 }, { limit: 0 }, { limit: 1.5 }, { limit: '2' }, { limit: null }]) {
      assert.equal((await f.request(message)).error?.code, 'bad-request');
    }
    assert.deepEqual(f.calls, []);
  });

  test(`${name}: disposal waits for a pending preview before shared cleanup`, async t => {
    const entered = Promise.withResolvers(), released = Promise.withResolvers();
    const page = { events: [], hasEarlier: false };
    const f = fixture(t, implementation, { preview: async () => { entered.resolve(); await released.promise; return page; } });
    const request = f.request();
    try {
      await Promise.race([entered.promise, request.then(result => assert.fail(`preview returned before reading: ${JSON.stringify(result)}`))]);
      let closed = false;
      const closing = f.hub.dispose().then(() => { closed = true; });
      await turn();
      assert.equal(closed, false);
      assert.equal(f.sharedClosed, false);
      released.resolve();
      assert.deepEqual(await request, { ok: true, result: page });
      await closing;
      assert.equal(f.sharedClosed, true);
    } finally { released.resolve(); await request; }
  });

  test(`${name}: a preview awaiting cold load cannot read after disposal starts`, async t => {
    const f = fixture(t, implementation, { preview: async () => ({ events: [], hasEarlier: false }), holdLoad: true });
    const request = f.request();
    try {
      await Promise.race([f.loading.promise, request.then(result => assert.fail(`preview returned before load: ${JSON.stringify(result)}`))]);
      const closing = f.hub.dispose();
      f.loaded.resolve();
      assert.equal((await request).error?.code, 'disposed');
      await closing;
      assert.deepEqual(f.calls, []);
    } finally { f.loaded.resolve(); await request; }
  });

  test(`${name}: a preview read failure is reported once and does not block cleanup`, async t => {
    const f = fixture(t, implementation, { preview: async () => { throw new Error('history unavailable'); } });
    assert.deepEqual(await f.request(), { ok: false, error: { code: 'failed', message: 'history unavailable' } });
    assert.deepEqual(f.calls, [['preview', 'saved', undefined]]);
    await f.hub.dispose();
    assert.equal(f.sharedClosed, true);
  });
}
