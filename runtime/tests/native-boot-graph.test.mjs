// Real bridge/core code with modeled Loader, ClientModules and injected lifetimes.
// This checks ordinary graph publication; it does not run a Host or a WebView.
import assert from 'node:assert/strict';
import { test } from 'node:test';
import { apply } from '../bridge/dsh-go-bridge/lib/index.js';
import { NativeCore } from '../bridge/dsh-go-bridge/lib/native/core.js';
import { LIMITS } from '../bridge/dsh-go-bridge/lib/native/limits.js';

const CAPS = { versions: [1], app: '0.10.0', locale: 'en', key: 'graph' };

test('graph-only changes notify contribution observers and unchanged graphs stay quiet', t => {
  t.mock.timers.enable({ apis: ['setTimeout'] });
  let graph = { rev: 'boot-a' };
  const services = { loader: { entries: () => [] }, clientModules: { graph: () => graph } };
  const core = new NativeCore({ get: name => services[name] }, LIMITS, 'test');
  t.after(() => core.dispose());
  const seen = [];
  core.onChanged(() => seen.push(core.contributions(CAPS)));
  core.markDirty();
  t.mock.timers.tick(300);
  assert.equal(seen.length, 1);
  assert.equal(seen[0].bootRev, 'boot-a');

  // A web-only package changes the boot graph without adding a dshGo declaration.
  graph = { rev: 'boot-b' };
  core.markDirty();
  t.mock.timers.tick(300);
  assert.equal(core.contributions(CAPS).bootRev, 'boot-b');
  assert.equal(seen.length, 2, 'the changed graph must reach contribution observers');
  assert.equal(seen[1].bootRev, 'boot-b');
  assert.notEqual(seen[1].rev, seen[0].rev);
  assert.deepEqual(seen[1].plugins, seen[0].plugins);

  core.markDirty();
  t.mock.timers.tick(300);
  assert.equal(seen.length, 2, 'an unchanged publication does not trigger another refresh');
});

function bridge(t, clientModules) {
  const routes = [], stops = [];
  const stop = callbacks => { while (callbacks.length) callbacks.pop()(); };
  const effect = callbacks => start => {
    const dispose = start();
    if (typeof dispose === 'function') callbacks.push(dispose);
  };
  const webServer = {
    tapIndex() { return () => {}; },
    register(route) { routes.push(route); return () => {}; },
    registerUpgrade() { return () => {}; },
  };
  const services = new Map([
    ['loader', { entries: () => [] }], ['webServer', webServer],
    ['connection', { requestRejection() {} }],
    ...(clientModules === undefined ? [] : [['clientModules', clientModules]]),
  ]);
  const ctx = {
    webServer, get: name => services.get(name), provide: (name, value) => services.set(name, value),
    on() { return () => {}; }, effect: effect(stops),
    inject(deps, mount) {
      if (!deps.every(name => services.has(name))) return;
      const childStops = [];
      mount({ ...ctx, effect: effect(childStops) });
      stops.push(() => stop(childStops));
    },
  };
  apply(ctx, { persist: false, guardRoutes: false });
  const dispose = () => stop(stops);
  t.after(dispose);
  return { dispose, async contributions() {
    const response = { writeHead(status) { this.status = status; }, end(text) { this.body = JSON.parse(text); } };
    const request = { method: 'GET', url: '/dsh-go/v1/contributions', headers: {} };
    await routes.find(route => route.path === '/dsh-go').handler(request, response);
    assert.equal(response.status, 200);
    return response.body;
  } };
}

test('public graph notifications invalidate the bridge cache and unsubscribe with their context', async t => {
  let graph = { rev: 'boot-a' };
  const listeners = new Set();
  const modules = {
    graph: () => graph,
    onGraphChanged(listener) { listeners.add(listener); return () => listeners.delete(listener); },
  };
  const host = bridge(t, modules);
  const before = await host.contributions();
  assert.equal(before.bootRev, 'boot-a');
  // The public service publishes its new graph before notifying, as rc.1 does.
  graph = { rev: 'boot-b' };
  for (const notify of listeners) notify();
  const after = await host.contributions();
  assert.equal(after.bootRev, 'boot-b', 'a graph event invalidates the still-fresh scan');
  assert.notEqual(after.rev, before.rev);
  assert.equal(listeners.size, 1);
  host.dispose();
  assert.equal(listeners.size, 0);
});

test('hosts without graph notifications or ClientModules still serve contributions', async t => {
  const oldHost = bridge(t, { graph: () => ({ rev: 'legacy' }) });
  assert.equal((await oldHost.contributions()).bootRev, 'legacy');
  const headless = bridge(t);
  assert.equal((await headless.contributions()).bootRev, null);
});
