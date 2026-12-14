import { test } from 'node:test';
import assert from 'node:assert/strict';
import { EventEmitter, once } from 'node:events';
import { readFileSync } from 'node:fs';
import { createServer } from 'node:http';
import { setTimeout as delay } from 'node:timers/promises';
import vm from 'node:vm';
import { apply } from '../bridge/dsh-go-bridge/lib/index.js';

const client = readFileSync(new URL('../bridge/dsh-go-bridge/lib/client.js', import.meta.url), 'utf8');

async function bridgePage(t, { failFirst = true, realBridge = false } = {}) {
  const posts = [];
  let server;
  let stored;
  const routes = new Map();
  const nodeCleanups = [];
  const start = async (port = 0) => {
    stored = undefined;
    server = createServer(async (req, res) => {
      if (realBridge) {
        const path = new URL(req.url, 'http://fixture.invalid').pathname;
        const route = routes.get(path) ?? [...routes.values()].find(r => r.kind === 'prefix' && path.startsWith(r.path));
        if (route) await route.handler(req, res);
        else res.writeHead(404).end();
        return;
      }
      if (req.method === 'POST') {
        let body = '';
        for await (const chunk of req) body += chunk;
        posts.push(JSON.parse(body));
        if (failFirst && posts.length === 1) {
          req.socket.destroy();
          return;
        }
        stored = posts.at(-1);
      }
      res.writeHead(204).end();
    });
    server.listen(port, '127.0.0.1');
    await once(server, 'listening');
  };
  const close = () => new Promise((resolve) => {
    server.close(resolve);
    server.closeAllConnections();
  });
  await start();
  const port = server.address().port;
  const origin = `http://127.0.0.1:${port}/`;
  if (realBridge) {
    const webServer = {
      tapIndex: () => () => {},
      register(route) { routes.set(route.path, route); return () => routes.delete(route.path); },
      registerUpgrade: () => () => {},
      getOrigin: () => origin,
    };
    const services = new Map([
      ['webServer', webServer], ['connection', { requestRejection: () => undefined }],
      ['clientModules', { graph: () => ({ rev: 'unchanged-boot', entries: [] }) }],
    ]);
    const ctx = {
      webServer, logger: { warn(error) { throw error; } }, on() {},
      get: name => services.get(name), provide(name, value) { services.set(name, value); },
      effect(fn) { const off = fn(); if (typeof off === 'function') nodeCleanups.push(off); },
      inject(deps, fn) { if (deps.every(dep => services.has(dep))) fn(ctx); },
    };
    apply(ctx, { persist: false, guardRoutes: false });
  }
  const listeners = new Map();
  const cleanups = [];
  const pending = new Set();
  const reports = new Set();
  const gates = [];
  const completed = new EventEmitter();
  let failures = 0;
  let reportRuns = 0;
  let activePosts = 0;
  let peakPosts = 0;
  let nextGate;
  let disposed = false;
  let registered = true;
  let plugin;
  const entry = { options: { id: 'visible', name: 'shell.overlay' }, registrant: 'ordinary' };
  const slots = {
    _register() {},
    entries: () => registered ? [entry] : [],
    entriesOfSlot: () => registered ? [entry] : [],
    snapshot: () => [{ type: 'slot', name: 'shell.overlay' }],
  };
  const loader = {
    entries: () => [{ fiber: { name: 'ordinary' }, options: { name: 'ordinary-plugin/client' } }],
  };
  const window = {
    __DSH_BOOT__: { rev: 'unchanged-boot' },
    __ModuleLoader__: { load: (entry) => { plugin = entry.factory(() => {}); } },
  };
  const dispose = () => {
    if (disposed) return;
    disposed = true;
    for (const off of cleanups.reverse()) off();
  };
  t.after(async () => {
    dispose();
    for (const gate of gates) gate.release.resolve();
    await Promise.all([...reports]);
    for (const off of nodeCleanups.reverse()) await off();
    await close();
  });
  vm.runInNewContext(client, {
    window, location: { hash: '' }, document: { baseURI: origin }, URL, console, queueMicrotask,
    // Keep the real debounce timer; observe its completion even when lastSent suppresses fetch.
    setTimeout(fn, ms) {
      const timer = setTimeout(() => {
        pending.delete(timer);
        reportRuns++;
        const report = Promise.resolve(fn());
        reports.add(report);
        completed.emit('start');
        report.then(
          () => { reports.delete(report); completed.emit('report'); },
          (error) => { reports.delete(report); completed.emit('report', error); },
        );
      }, ms);
      pending.add(timer);
      return timer;
    },
    clearTimeout(timer) { pending.delete(timer); clearTimeout(timer); },
    async fetch(...args) {
      const gate = nextGate;
      nextGate = undefined;
      activePosts++;
      peakPosts = Math.max(peakPosts, activePosts);
      if (realBridge) posts.push(JSON.parse(args[1].body));
      try {
        const response = await fetch(...args);
        if (gate) {
          // The real bridge has accepted the body; delay only delivery to the page.
          gate.arrived.resolve();
          await gate.release.promise;
          if (gate.loseAck) throw new TypeError('HTTP acknowledgement lost');
        }
        return response;
      }
      catch (error) { failures++; throw error; }
      finally { activePosts--; }
    },
  });
  plugin.apply({
    get: (name) => name === 'slots' ? slots : name === 'loader' ? loader : undefined,
    on(event, fn) {
      const callbacks = listeners.get(event) || new Set();
      listeners.set(event, callbacks);
      callbacks.add(fn);
      cleanups.push(() => callbacks.delete(fn));
    },
    effect(fn) { const off = fn(); if (off) cleanups.push(off); },
  });
  return {
    origin, posts, pending, dispose, api: window.__dshGoBridge,
    get failures() { return failures; },
    get reportRuns() { return reportRuns; },
    get peakPosts() { return peakPosts; },
    get stored() { return stored; },
    reset: () => { for (const fn of listeners.get('connection/reset') || []) fn(); },
    slotsChanged: () => { for (const fn of listeners.get('slots/changed') || []) fn('shell.overlay'); },
    setRegistered(value) {
      registered = value;
      for (const fn of listeners.get('slots/changed') || []) fn('shell.overlay');
    },
    holdNextPost({ loseAck = false } = {}) {
      const gate = { arrived: Promise.withResolvers(), release: Promise.withResolvers(), loseAck };
      gates.push(gate); nextGate = gate;
      return { arrived: gate.arrived.promise, release: () => gate.release.resolve() };
    },
    async inventory() {
      const response = await fetch(new URL('dsh-go/v1/inventory', origin));
      assert.equal(response.status, 200);
      return response.json();
    },
    nextReportStart: () => once(completed, 'start', { signal: AbortSignal.timeout(6000) }),
    async waitReports() { while (reports.size) await Promise.all([...reports]); },
    // Replace the HTTP fixture's memory while retaining the actual browser client closure.
    async restart() { await close(); await start(port); },
    async nextReport() {
      const [error] = await once(completed, 'report', { signal: AbortSignal.timeout(6000) });
      if (error) throw error;
    },
  };
}

test('connection reset restores unchanged occupancy after failed fetch or lost server memory', async (t) => {
  const page = await bridgePage(t);
  await page.nextReport();
  assert.equal(page.failures, 1);
  assert.equal(page.posts.length, 1);

  const recovered = page.nextReport();
  page.reset();
  await recovered;
  assert.equal(page.posts.length, 2);
  assert.equal(page.failures, 1);
  assert.deepEqual(page.posts[1], page.posts[0]);
  assert.equal(page.posts[1].slots['shell.overlay'][0].package, 'ordinary-plugin');

  const deduped = page.nextReport();
  page.slotsChanged();
  await deduped;
  assert.equal(page.reportRuns, 3);
  assert.equal(page.posts.length, 2);

  // Explicit report is a force-report API; ordinary slot notifications remain deduped.
  await page.api.report();
  assert.equal(page.posts.length, 3);
  assert.deepEqual(page.posts[2], page.posts[1]);

  await page.restart();
  assert.equal(page.stored, undefined);
  const restarted = page.nextReport();
  page.reset();
  await restarted;
  assert.equal(page.posts.length, 4);
  assert.deepEqual(page.stored, page.posts[1]);
  assert.equal(page.failures, 1);

  const currentConnection = page.nextReport();
  page.slotsChanged();
  await currentConnection;
  assert.equal(page.reportRuns, 5);
  assert.equal(page.posts.length, 4);
});

test('disposing the page clears its pending report and removes the reset subscription', async (t) => {
  const page = await bridgePage(t, { failFirst: false });
  page.reset();
  assert.equal(page.pending.size, 1);
  page.dispose();
  assert.equal(page.pending.size, 0);
  page.reset();
  assert.equal(page.pending.size, 0);
  await delay(1350);
  assert.equal(page.reportRuns, 0);
  assert.equal(page.posts.length, 0);
});

for (const loseAck of [false, true]) test(`occupancy returning to an acknowledged body reaches the bridge after the intervening POST (${loseAck ? 'lost' : 'delivered'} ACK)`, { timeout: 15000 }, async t => {
  const page = await bridgePage(t, { failFirst: false, realBridge: true });
  await page.nextReport();
  const first = page.posts[0];
  const gate = page.holdNextPost({ loseAck });
  page.setRegistered(false);
  await gate.arrived;
  assert.deepEqual((await page.inventory()).slots, {});
  const started = page.nextReportStart();
  page.setRegistered(true);
  await started;
  gate.release();
  await page.waitReports();
  const current = await page.inventory();
  assert.equal(current.slots['shell.overlay']?.[0]?.package, 'ordinary-plugin',
    'the current table must include the restored live occupant without another page event');
  assert.equal(current.occupancy.stale, false);
  assert.equal(page.posts.length, 3);
  assert.deepEqual(page.posts[2], first);
  assert.equal(page.peakPosts, 1);
  assert.equal(page.failures, loseAck ? 1 : 0);
});

test('an explicit force report waits behind an in-flight identical report and covers its refresh', { timeout: 15000 }, async t => {
  const page = await bridgePage(t, { failFirst: false, realBridge: true });
  await page.nextReport();
  const gate = page.holdNextPost();
  const firstForce = page.api.report();
  await gate.arrived;
  const secondForce = page.api.report();
  assert.equal(page.posts.length, 2, 'only the first forced report may be in flight');
  gate.release();
  await Promise.all([firstForce, secondForce]);
  assert.equal(page.posts.length, 3);
  assert.deepEqual(page.posts[2], page.posts[0]);
  assert.equal(page.peakPosts, 1);
});

test('disposing with a queued occupancy change does not start another POST after the old one settles', { timeout: 15000 }, async t => {
  const page = await bridgePage(t, { failFirst: false, realBridge: true });
  await page.nextReport();
  const gate = page.holdNextPost();
  page.setRegistered(false);
  await gate.arrived;
  const started = page.nextReportStart();
  page.setRegistered(true);
  await started;
  page.dispose();
  gate.release();
  await page.waitReports();
  assert.equal(page.posts.length, 2);
  assert.equal(page.pending.size, 0);
  assert.deepEqual((await page.inventory()).slots, {});
});
