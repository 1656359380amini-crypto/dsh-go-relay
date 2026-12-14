// Actual bridge registration with modeled Cordis events and public subprocess
// handles. These cases measure the new shared allocation gate, not a PTY or a
// complete Host terminal: provider cleanup, retained screens and bootstrap have
// separate lifetimes in the engine.
import assert from 'node:assert/strict';
import {test} from 'node:test';
import {apply} from '../bridge/dsh-go-bridge/lib/index.js';

class Handle {
  exited = Promise.withResolvers();
  done = this.exited.promise;
  attempts = 0;
  failure;
  async terminate() {
    this.attempts++;
    if (this.failure) throw this.failure;
  }
}

class Runtime {
  calls = [];
  handles = new Set();
  constructor(create = () => new Handle()) { this.create = create; }
  async spawnTerminal(spec) {
    this.calls.push({receiver: this, spec});
    const handle = await this.create(spec);
    this.handles.add(handle);
    return handle;
  }
  async dispose() {
    // The real local provider keeps the original handle, not the view returned
    // by an outer wrapper; cleanup must still release the same allocation.
    for (const handle of this.handles) await handle.terminate();
  }
}

function fixture(t, maxTerminals = 1, beforeApply) {
  const hooks = new Map(), stops = [], services = new Map();
  const controller = {}, label = Symbol('terminalController');
  const configuration = {maxTerminals, unattendedTimeoutMs: 1234, activityPollIntervalMs: 17, cleanupRetryMs: 19};
  const fiber = {state: 2, provisions: new Set(), effectiveConfig: configuration, config: {maxTerminals: 99}};
  const provision = {name: 'terminalController', value: controller, ctx: {fiber}};
  fiber.provisions.add(provision);
  const entries = [
    {fiber: {state: 2, provisions: new Set(), effectiveConfig: {maxTerminals: 99}}},
    {fiber},
  ];
  services.set('terminalController', controller);
  services.set('loader', {entries: () => entries});
  const ctx = {
    [Symbol.for('cordis.isolate')]: {terminalController: label},
    reflect: {store: {[label]: provision}},
    on(name, callback, options = {}) {
      const row = {callback, options}, rows = hooks.get(name) ?? [];
      if (options.prepend) rows.unshift(row); else rows.push(row);
      hooks.set(name, rows);
      return () => { const index = rows.indexOf(row); if (index !== -1) rows.splice(index, 1); };
    },
    get(name) { return services.get(name); },
    provide(name, value) { services.set(name, value); },
    inject(names, callback) { if (names.every(name => services.has(name))) callback(ctx); },
    effect(start) { const stop = start(); if (typeof stop === 'function') stops.push(stop); },
  };
  async function dispose() { while (stops.length) await stops.pop()(); }
  t.after(dispose);
  beforeApply?.({ctx, register});
  apply(ctx, {persist: false, guardRoutes: false});
  function register(runtime) {
    ctx.reflect.store[Symbol()] = {name: 'subprocess', value: runtime};
    // Distinct execution worlds: only a global listener receives these events.
    for (const {callback, options} of hooks.get('internal/service') ?? []) {
      if (options.global) callback('subprocess', runtime);
    }
    return runtime;
  }
  return {register, dispose, ctx, fiber, configuration};
}

const limitReached = error => error.code === 'terminal/limit-reached' &&
  error.isDSHRemoteError === true && error.details?.limit === 1;

test('pending allocation reserves one shared slot before either execution world can spawn again', async t => {
  const f = fixture(t), allocation = Promise.withResolvers(), handle = new Handle();
  const a = f.register(new Runtime(() => allocation.promise)), b = f.register(new Runtime());
  f.register(a); // A duplicate service notification must not install a second gate.
  const caller = Object.create(a), spec = {argv: ['shell'], cwd: '/controlled path', shellActivity: true};
  const pending = a.spawnTerminal.call(caller, spec);
  t.after(async () => { allocation.resolve(handle); await pending; });
  await assert.rejects(b.spawnTerminal(spec), limitReached);
  assert.equal(b.calls.length, 0);
  assert.strictEqual(a.calls[0].receiver, caller);
  assert.strictEqual(a.calls[0].spec, spec);
  allocation.resolve(handle);
  assert.strictEqual(await pending, handle);
  await handle.terminate();
  const next = await b.spawnTerminal(spec);
  await next.terminate();
});

test('spawn failure releases its slot, but exit and failed provider cleanup keep the old allocation occupied', async t => {
  const f = fixture(t), failedSpawn = new Error('controlled spawn failure');
  const a = f.register(new Runtime(() => { throw failedSpawn; }));
  await assert.rejects(a.spawnTerminal({}), error => error === failedSpawn);
  const b = f.register(new Runtime()), handle = await b.spawnTerminal({});
  const replacement = f.register(new Runtime());
  handle.exited.resolve({exitCode: 0});
  await handle.done;
  await assert.rejects(replacement.spawnTerminal({}), limitReached);
  const failedCleanup = new Error('controlled cleanup failure');
  handle.failure = failedCleanup;
  await assert.rejects(b.dispose(), error => error === failedCleanup);
  await assert.rejects(replacement.spawnTerminal({}), limitReached);
  handle.failure = undefined;
  await b.dispose();
  const next = await replacement.spawnTerminal({});
  await handle.terminate();
  await assert.rejects(replacement.spawnTerminal({}), limitReached);
  await next.terminate();
});

test('unload restores only the methods owned by this bridge and leaves live handle cleanup observable', async t => {
  const f = fixture(t), a = new Runtime(), original = a.spawnTerminal;
  f.register(a);
  assert.notStrictEqual(a.spawnTerminal, original);
  const handle = await a.spawnTerminal({}), originalTerminate = Handle.prototype.terminate;
  assert.notStrictEqual(handle.terminate, originalTerminate);
  const b = f.register(new Runtime()), foreign = async function () { return new Handle(); };
  b.spawnTerminal = foreign;
  await f.dispose();
  assert.strictEqual(a.spawnTerminal, original);
  assert.equal(Object.hasOwn(a, 'spawnTerminal'), false);
  assert.strictEqual(b.spawnTerminal, foreign);
  await handle.terminate();
  assert.equal(handle.attempts, 1);
  assert.strictEqual(handle.terminate, originalTerminate);
  assert.equal(Object.hasOwn(handle, 'terminate'), false);
});

test('the admission dependency becomes available only after the shared hook can cover a new provider', async t => {
  const runtime = new Runtime();
  let first;
  fixture(t, 1, ({ctx, register}) => {
    const provide = ctx.provide;
    ctx.provide = function (name, value) {
      provide.call(this, name, value);
      if (name !== 'dshGoTerminalAdmission') return;
      // A dependency consumer starts as soon as admission is published. This
      // models the provider's mandatory inject, not YAML entry ordering.
      register(runtime);
      first = runtime.spawnTerminal({});
    };
  });
  assert.ok(first, 'the bridge must publish admission for dependent providers');
  const handle = await first;
  await assert.rejects(runtime.spawnTerminal({}), limitReached);
  await handle.terminate();
});

test('a ready controller consumer observes its effective limit before the bridge injection callback runs', async t => {
  let resume;
  const f = fixture(t, 1, ({ctx}) => {
    const inject = ctx.inject;
    ctx.inject = function (names, callback) {
      if (!names.includes('terminalController')) return inject.call(this, names, callback);
      resume = () => inject.call(this, names, callback);
    };
    ctx.reflect.store[Symbol('another-world')] = {
      name: 'terminalController', value: {}, ctx: {fiber: {state: 2, effectiveConfig: {maxTerminals: 99}}},
    };
  });
  const runtime = f.register(new Runtime()), handle = await runtime.spawnTerminal({});
  t.after(() => handle.terminate());
  try { await assert.rejects(runtime.spawnTerminal({}), limitReached); }
  finally { resume?.(); }
  const admission = f.ctx.get('dshGoTerminalAdmission');
  assert.strictEqual(admission.configuration, f.configuration);
  assert.equal(admission.configuration.unattendedTimeoutMs, 1234);
  assert.throws(() => { admission.configuration = {}; }, TypeError);
  f.fiber.state = 5;
  assert.equal(admission.configuration, undefined, 'unloading config must not remain current');
  f.fiber.state = 2;
  await f.dispose();
  assert.equal(admission.configuration, undefined, 'disposed admission must not expose a live configuration');
});
