// Host settings are persisted before taking effect and read before admission.
import assert from 'node:assert/strict';
import { mkdirSync, mkdtempSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { test } from 'node:test';

const MINUTE = 60_000;
const settle = () => new Promise(resolve => setImmediate(resolve));
const markers = ['DSH_GO_RUNTIME_ROOT', 'DSH_GO_OHOS_NATIVE_LIBRARY_DIR', 'IS_SANDBOX'];
const open = hub => hub.start({ backendId: 'codex', target: { kind: 'create', cwd: '/settings-fixture' } });

function fixture(t, Hub, commandOf, { phone = false, status = 'running' } = {}) {
  const root = mkdtempSync(join(tmpdir(), 'agent-settings-'));
  const hubs = [], sessions = [];
  let loads = 0;
  const backend = {
    id: 'codex', async open() {
      const id = `s${sessions.length + 1}`;
      const session = {
        ref: { backendId: 'codex', sessionId: id }, cwd: '/settings-fixture', status, capabilities: {},
        history: async () => [], subscribe: () => () => {},
        async dispose() { session.status = 'disposed'; },
      };
      sessions.push(session);
      return session;
    },
  };
  const restart = () => {
    const saved = markers.map(name => process.env[name]);
    for (const name of markers) delete process.env[name];
    if (phone) process.env.DSH_GO_RUNTIME_ROOT = '/fixture-phone';
    let hub;
    try {
      hub = new Hub({ dataRoot: root, load: async () => {
        loads++;
        return { claudeBackend: { id: 'claude' }, codexBackend: backend, ACP_PRESETS: [] };
      } });
    } finally {
      markers.forEach((name, i) => {
        if (saved[i] === undefined) delete process.env[name]; else process.env[name] = saved[i];
      });
    }
    hubs.push(hub);
    const command = commandOf(hub);
    return { hub, call: update => command({ op: 'settings', ...update }) };
  };
  t.after(async () => { for (const hub of hubs) await hub.dispose(); rmSync(root, { recursive: true, force: true }); });
  return { ...restart(), restart, sessions, root, loads: () => loads };
}

function value(reply) {
  assert.equal(reply.ok, true, JSON.stringify(reply.error));
  return reply.result;
}

for (const [name, path] of [['host', '../agent-host/lib/agents/'], ['bridge', '../bridge/dsh-go-bridge/lib/agents/']]) {
  const [{ AgentHub }, { createAgentCommands, runAgentCommand }] = await Promise.all([
    import(new URL(`${path}hub.js`, import.meta.url)), import(new URL(`${path}commands.js`, import.meta.url)),
  ]);
  const commandOf = hub => {
    const commands = createAgentCommands(hub);
    return message => runAgentCommand(commands, message);
  };
  for (const phone of [false, true]) test(`${name}: settings expose ${phone ? 'phone' : 'computer'} defaults without loading a backend`, async t => {
    const f = fixture(t, AgentHub, commandOf, { phone });
    assert.deepEqual(value(await f.call()), { idleMinutes: phone ? 10 : 30, maxLive: phone ? 2 : 4, phone });
    assert.equal(f.loads(), 0);
  });

  test(`${name}: partial setting writes serialize and survive a new hub`, async t => {
    const f = fixture(t, AgentHub, commandOf);
    const [idle, limit] = await Promise.all([f.call({ idleMinutes: 5 }), f.call({ maxLive: 8 })]);
    assert.deepEqual(value(idle), { idleMinutes: 5, maxLive: 4, phone: false });
    assert.deepEqual(value(limit), { idleMinutes: 5, maxLive: 8, phone: false });
    for (const idleMinutes of [0, 10, 30, 60]) assert.deepEqual(value(await f.call({ idleMinutes })), { idleMinutes, maxLive: 8, phone: false });
    await f.hub.dispose();
    assert.deepEqual(value(await f.restart().call()), { idleMinutes: 60, maxLive: 8, phone: false });
    assert.equal(f.loads(), 0);
  });

  test(`${name}: settings reject invalid boundary values without partially changing the other field`, async t => {
    const f = fixture(t, AgentHub, commandOf);
    value(await f.call({ idleMinutes: 10, maxLive: 2 }));
    for (const idleMinutes of [-1, 1, 5.5, '5', null]) {
      assert.equal((await f.call({ idleMinutes, maxLive: 3 })).error?.code, 'bad-request');
    }
    for (const maxLive of [0, 9, 1.5, '2', null]) {
      assert.equal((await f.call({ idleMinutes: 30, maxLive })).error?.code, 'bad-request');
    }
    assert.deepEqual(value(await f.call()), { idleMinutes: 10, maxLive: 2, phone: false });
    assert.deepEqual(value(await f.restart().call()), { idleMinutes: 10, maxLive: 2, phone: false });
  });

  test(`${name}: admission loads a saved limit and changing it does not close existing busy sessions`, async t => {
    const f = fixture(t, AgentHub, commandOf);
    value(await f.call({ maxLive: 1 }));
    await f.hub.dispose();
    const next = f.restart();
    await open(next.hub);
    await assert.rejects(open(next.hub), { code: 'too-many-sessions' });
    value(await next.call({ maxLive: 2 }));
    await open(next.hub);
    value(await next.call({ maxLive: 1 }));
    assert.equal(next.hub.liveSessions().length, 2);
    assert(f.sessions.every(session => session.status === 'running'));
    await assert.rejects(open(next.hub), { code: 'too-many-sessions' });
  });

  test(`${name}: a changed idle interval applies to existing unobserved sessions`, async t => {
    t.mock.timers.enable({ apis: ['Date', 'setInterval'], now: 0 });
    const f = fixture(t, AgentHub, commandOf, { status: 'idle' });
    await open(f.hub);
    const watched = f.hub.attach(await open(f.hub), () => {});
    value(await f.call({ idleMinutes: 5 }));
    t.mock.timers.tick(4 * MINUTE);
    await settle();
    assert.equal(f.sessions[0].status, 'idle');
    t.mock.timers.tick(2 * MINUTE);
    await settle();
    assert.equal(f.sessions[0].status, 'disposed');
    assert.equal(f.sessions[1].status, 'idle');
    watched.detach();
    t.mock.timers.tick(6 * MINUTE);
    await settle();
    assert.equal(f.sessions[1].status, 'disposed');
  });

  test(`${name}: a failed settings save does not change the live policy and a later save can succeed`, async t => {
    const f = fixture(t, AgentHub, commandOf);
    assert.equal(value(await f.call()).maxLive, 4);
    rmSync(f.root, { recursive: true });
    writeFileSync(f.root, 'not a directory');
    try {
      assert.equal((await f.call({ maxLive: 1 })).ok, false);
      assert.equal(value(await f.call()).maxLive, 4);
    } finally {
      rmSync(f.root);
      mkdirSync(f.root);
    }
    assert.equal(value(await f.call({ maxLive: 1 })).maxLive, 1);
  });
}
