// Complete bridge apply/HTTP/activation/store code; Context and storage are peers.
// Only the first storage open is held or fails. No Host, disk, model or device run.
import assert from 'node:assert/strict';
import { once } from 'node:events';
import { mkdtemp, rm } from 'node:fs/promises';
import { createServer } from 'node:http';
import { registerHooks } from 'node:module';
import { tmpdir } from 'node:os';
import { join, resolve } from 'node:path';
import { after, test } from 'node:test';
import { pathToFileURL } from 'node:url';
import { apply } from '../bridge/dsh-go-bridge/lib/index.js';

assert.ok(process.env.COMPANION_TASK_HARNESS, 'Set COMPANION_TASK_HARNESS to the task dependency prefix');
const dependencyAnchor = pathToFileURL(resolve(process.env.COMPANION_TASK_HARNESS, 'package.json')).href;
// The controlled facility only needs the public declaration shapes. Schema
// construction still uses the real zod and Temporal dependencies from the prefix.
const declarations = 'data:text/javascript,' + encodeURIComponent(
  'export const defineDomain = spec => spec; export const domainTable = valueSchema => ({valueSchema});');
const imports = registerHooks({ resolve(specifier, context, next) {
  if (specifier === '@deepseek-ai/dsh-storage-domain') return { url: declarations, shortCircuit: true };
  if (specifier === 'zod' || specifier === '@js-temporal/polyfill') {
    return next(specifier, { ...context, parentURL: dependencyAnchor });
  }
  return next(specifier, context);
} });
after(() => imports.deregister());

async function fixture(t, { failFirst = false } = {}) {
  const home = await mkdtemp(join(tmpdir(), 'dsh-go-task-activation-'));
  const routes = [], disposals = [], warnings = [];
  const opened = Promise.withResolvers(), release = Promise.withResolvers();
  let opens = 0, mounts = 0, active = true, received = 0;
  const arrivals = [];
  const facility = {
    // An absent task file keeps the production startup probe lazy.
    config: { backend: 'tasks' }, ctx: { storage: { backend: { get: () => ({ root: home }) } } },
    async dshGoOpenCompanionTasks(spec) {
      assert.equal(spec.name, 'companion_tasks');
      assert.equal(spec.layout, 'single');
      opens++;
      if (opens === 1) {
        opened.resolve();
        await release.promise;
        if (failFirst) throw Object.assign(new Error('Controlled temporary storage open failure'), { code: 'EIO' });
      }
      const tables = new Map(Object.keys(spec.tables).map(name => [name, new Map()]));
      let stop;
      return {
        global: { get: () => ({ v: 1, hostStoreId: 'existing-task-store', createdAtMs: 1 }),
          set: () => assert.fail('Opening an existing store cannot replace its identity') },
        table: name => tables.get(name),
        dshGoBindCompanionTaskOwner(owner) { stop = owner; },
        async close() { await stop(); },
      };
    },
  };
  const fs = Object.fromEntries(['dshGoListNotes', 'dshGoReadNote', 'dshGoNotesPublicationSupport',
    'dshGoStageNotesFile', 'dshGoPublishNotesFile', 'dshGoInspectNotesPublication',
    'dshGoReadNotesArtifact', 'dshGoReleaseNotesStage'].map(name =>
    [name, () => assert.fail('An empty task store has no file work to resume')]));
  const values = new Map([
    ['storageDomain', facility], ['fs', fs], ['agents', new Map()], ['sessions', {}], ['sessionPersistence', {}],
    ['connection', { admit: () => ({ peer: { principal: { kind: 'owner' } } }) }],
  ]);
  const webServer = {
    tapIndex: () => () => {}, registerUpgrade: () => () => {},
    register(route) { routes.push(route); return () => routes.splice(routes.indexOf(route), 1); },
  };
  values.set('webServer', webServer);
  const ctx = {
    webServer, logger: { warn: message => warnings.push(message) }, on() {},
    fiber: { assertActive() { assert.equal(active, true); } },
    get: name => values.get(name),
    provide(name, value) { values.set(name, value); if (name === 'dshGoCompanionTasks') mounts++; },
    inject(deps, callback) { if (deps.every(name => values.has(name))) callback(ctx); },
    effect(setup) { const dispose = setup(); if (typeof dispose === 'function') disposals.push(dispose); },
  };
  assert.equal(apply(ctx, { persist: false, guardRoutes: false }), undefined);
  const server = createServer((req, res) => {
    const path = new URL(req.url, 'http://local').pathname;
    const route = routes.find(row => row.kind === 'prefix' && path.startsWith(row.path));
    const handled = route.handler(req, res);
    received++;
    for (const arrival of arrivals) if (received >= arrival.count) arrival.resolve();
    void handled.catch(error => { t.diagnostic(String(error)); res.writeHead(500); res.end(); });
  });
  t.after(async () => {
    release.resolve();
    server.closeAllConnections();
    await new Promise(resolve => server.close(resolve));
    for (const dispose of disposals.reverse()) await dispose();
    active = false;
    await rm(home, { recursive: true, force: true });
  });
  server.listen(0, '127.0.0.1');
  await once(server, 'listening');
  const root = `http://127.0.0.1:${server.address().port}/dsh-go/v1/companion/tasks`;
  return {
    opened: opened.promise, release: release.resolve, warnings,
    opens: () => opens, mounts: () => mounts,
    seen(count) {
      if (received >= count) return Promise.resolve();
      return new Promise(resolve => arrivals.push({ count, resolve }));
    },
    async capabilities() {
      const response = await fetch(`${root}/capabilities`, { signal: t.signal });
      assert.equal(response.status, 200);
      return response.json();
    },
  };
}

test('a failed task activation is shared, then the next normal request retries it', { timeout: 5000 }, async t => {
  const f = await fixture(t, { failFirst: true });
  const first = f.capabilities(), concurrent = f.capabilities();
  await f.opened; await f.seen(2);
  assert.equal(f.opens(), 1, 'concurrent requests share the pending activation');
  f.release();
  for (const result of await Promise.all([first, concurrent])) {
    assert.equal(result.durableAcceptance, false);
    assert.equal(result.reason, 'task_service_unavailable');
  }
  assert.equal(f.opens(), 1);
  assert.equal(f.mounts(), 0);
  assert.equal(f.warnings.length, 1);
  assert.match(f.warnings[0], /EIO/);
  const recovered = await f.capabilities();
  assert.equal(recovered.durableAcceptance, true, 'a recovered store can activate in the same service context');
  assert.equal(recovered.hostStoreId, 'existing-task-store');
  assert.deepEqual(recovered.kinds, ['host.notes_to_todo']);
  for (const result of await Promise.all([f.capabilities(), f.capabilities()])) {
    assert.deepEqual(result, recovered);
  }
  assert.equal(f.opens(), 2);
  assert.equal(f.mounts(), 1, 'successful activation remains mounted once');
});

test('a successful first task activation stays shared and is not opened again', { timeout: 5000 }, async t => {
  const f = await fixture(t);
  const first = f.capabilities(), concurrent = f.capabilities();
  await f.opened; await f.seen(2);
  assert.equal(f.opens(), 1);
  f.release();
  const results = await Promise.all([first, concurrent]);
  assert.equal(results[0].durableAcceptance, true);
  assert.deepEqual(results[1], results[0]);
  assert.deepEqual(await f.capabilities(), results[0]);
  assert.equal(f.opens(), 1);
  assert.equal(f.mounts(), 1);
  assert.deepEqual(f.warnings, []);
});
