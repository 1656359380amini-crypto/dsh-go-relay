// Real loopback channels replace a snapshot, then append only its later events.
// The backend and its settled messages are synthetic; no CLI or account is used.
import assert from 'node:assert/strict';
import { mkdtempSync, rmSync } from 'node:fs';
import { createServer } from 'node:http';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { test } from 'node:test';

async function observer(port) {
  const socket = new WebSocket(`ws://127.0.0.1:${port}/dsh-go/v1/agent-backends/channel`);
  const ready = Promise.withResolvers(), ended = Promise.withResolvers();
  const pending = new Map();
  let id = 0, view, liveEvents = 0, earlyEvents = 0;
  socket.addEventListener('message', ({ data }) => {
    const message = JSON.parse(data);
    if (message.op === 'ready') { ready.resolve(); return; }
    if (message.op === 'events') {
      liveEvents += message.events.length;
      if (view) view.events.push(...message.events);
      else earlyEvents += message.events.length;
      return;
    }
    const call = pending.get(message.id);
    if (!call) return;
    pending.delete(message.id);
    if (!message.ok) {
      call.reject(Object.assign(new Error(message.error.message), { code: message.error.code }));
      return;
    }
    if (call.op === 'attach') view = message.result;
    call.resolve(message.result);
  });
  socket.addEventListener('error', () => ready.reject(new Error('observer connection failed')));
  socket.addEventListener('close', () => {
    const error = new Error('observer connection closed');
    ready.reject(error);
    for (const call of pending.values()) call.reject(error);
    pending.clear();
    ended.resolve();
  });
  await ready.promise;
  return {
    get view() { return view; },
    get liveEvents() { return liveEvents; },
    get earlyEvents() { return earlyEvents; },
    request(message) {
      const request = Promise.withResolvers();
      const requestId = ++id;
      pending.set(requestId, { ...request, op: message.op });
      socket.send(JSON.stringify({ id: requestId, ...message }));
      return request.promise;
    },
    async close() { socket.close(); await ended.promise; },
  };
}

for (const [name, directory] of [
  ['host', '../agent-host/lib/agents/'], ['bridge', '../bridge/dsh-go-bridge/lib/agents/'],
]) {
  const [{ AgentHub }, { createAgentRoutes }] = await Promise.all(
    ['hub.js', 'routes.js'].map(file => import(new URL(directory + file, import.meta.url))),
  );
  test(`${name}: long-session observers recover the exact settled history across disconnects`, { timeout: 15_000 }, async () => {
    const root = mkdtempSync(join(tmpdir(), 'agent long history-'));
    const listeners = new Set(), clients = [];
    const expected = [{ type: 'session.ready', sessionId: 's1', cwd: root, model: 'fixture' }];
    let opens = 0, disposals = 0, submits = 0, gate;
    const models = { current: () => ({ model: 'fixture' }), list: async () => [] };
    const session = {
      ref: { backendId: 'codex', sessionId: 's1' }, cwd: root, status: 'idle', capabilities: { models },
      history: async () => structuredClone(expected),
      subscribe(listener) { listeners.add(listener); return () => listeners.delete(listener); },
      async submit() { submits++; throw new Error('observation must not submit input'); },
      async dispose() { disposals++; session.status = 'disposed'; },
    };
    const hub = new AgentHub({ dataRoot: root, load: async () => ({
      claudeBackend: { id: 'claude' }, ACP_PRESETS: [],
      codexBackend: { id: 'codex', open: async () => { opens++; return session; } },
    }) });
    const routes = createAgentRoutes({ getHub: () => hub });
    const server = createServer();
    server.on('upgrade', (request, socket, head) => routes.upgrade(request, socket, head));
    await new Promise(resolve => server.listen(0, '127.0.0.1', resolve));
    const connect = async () => {
      const client = await observer(server.address().port);
      clients.push(client);
      return client;
    };
    const emit = count => {
      const batch = Array.from({ length: count }, (_, offset) => {
        const seq = expected.length + offset;
        return { type: 'assistant.message', seq, anchor: `a${seq}`, attemptId: `a${seq}`, time: seq,
          canonical: true, blocks: [{ type: 'text', text: `settled message ${seq}` }] };
      });
      expected.push(...structuredClone(batch));
      for (const listener of listeners) listener(batch);
    };
    const pause = () => {
      const entered = Promise.withResolvers();
      gate = Promise.withResolvers();
      models.list = () => { entered.resolve(); return gate.promise; };
      return entered.promise;
    };
    const release = () => { gate?.resolve([]); gate = undefined; models.list = async () => []; };
    try {
      const key = await hub.start({ backendId: 'codex', target: { kind: 'create', cwd: root } });
      const active = [await connect(), await connect()];
      await Promise.all(active.map(client => client.request({ op: 'attach', key })));
      const check = async () => {
        // A reply on each ordered socket is a wire barrier for earlier pushes.
        await Promise.all(active.filter(Boolean).map(client => client.request({ op: 'capabilities', key })));
        for (const client of active.filter(Boolean)) {
          assert.deepEqual(client.view.events, expected);
          assert.equal(client.earlyEvents, 0, 'initial snapshot precedes this observer\'s events');
        }
      };
      for (let round = 0; round < 12; round++) {
        emit(30);
        await check();
        const index = round % 2, other = 1 - index;
        const previous = active[index];
        await previous.close();
        active[index] = undefined;
        const previousCount = previous.liveEvents;
        emit(20);
        await check();
        assert.equal(previous.liveEvents, previousCount, 'closed observer stays detached');
        if (round % 3 === 0) {
          await active[other].close();
          active[other] = undefined;
          emit(20);
          assert.equal(hub.liveSessions().length, 1, 'no observers does not end the session');
        }
        const next = await connect();
        const entered = pause();
        const attaching = next.request({ op: 'attach', key });
        await entered;
        emit(10);
        release();
        await attaching;
        active[index] = next;
        if (!active[other]) {
          active[other] = await connect();
          await active[other].request({ op: 'attach', key });
        }
        emit(40);
        await check();
        await next.request({ op: 'attach', key });
        emit(1);
        await check();
      }
      const abandoned = await connect();
      const entered = pause();
      const cancelled = assert.rejects(abandoned.request({ op: 'attach', key }), /observer connection closed/);
      await entered;
      emit(5);
      await abandoned.close();
      await cancelled;
      release();
      emit(5);
      await check();
      assert.equal(expected.length, 1303);
      assert.deepEqual([opens, disposals, submits], [1, 0, 0]);
      assert.equal(active[0].view.instanceId, active[1].view.instanceId);
      await Promise.all(active.map(client => client.close()));
      assert.equal(hub.liveSessions().length, 1);
    } finally {
      release();
      await Promise.all(clients.map(client => client.close()));
      routes.dispose();
      await new Promise(resolve => server.close(resolve));
      await hub.dispose();
      rmSync(root, { recursive: true, force: true });
    }
    assert.equal(disposals, 1);
    assert.equal(listeners.size, 0);
  });
}
