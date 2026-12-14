// Real BrowserTerminal/TerminalRetention helper with controlled public services.
// No PTY, OS path resolution, Agent, account, or real Windows is exercised here.
import assert from 'node:assert/strict';
import {test} from 'node:test';
import {createHostTerminalManager} from '../bridge/dsh-go-bridge/lib/terminals/host-manager.js';

class Queue {
  items = [];
  waiters = [];
  ended = false;
  push(value) {
    assert.equal(this.ended, false);
    const next = this.waiters.shift();
    if (next) next({value, done: false}); else this.items.push(value);
  }
  end() {
    this.ended = true;
    for (const resolve of this.waiters.splice(0)) resolve({done: true});
  }
  next() {
    if (this.items.length) return Promise.resolve({value: this.items.shift(), done: false});
    if (this.ended) return Promise.resolve({done: true});
    return new Promise(resolve => this.waiters.push(resolve));
  }
  return() { this.end(); return Promise.resolve({done: true}); }
  [Symbol.asyncIterator]() { return this; }
}

const tick = () => new Promise(resolve => setImmediate(resolve));
async function until(check) {
  const end = performance.now() + 2000;
  while (!check()) {
    assert.ok(performance.now() < end, 'controlled lifecycle did not settle');
    await new Promise(resolve => setTimeout(resolve, 2));
  }
}

const config = {
  shell: {path: 'controlled-shell', name: 'controlled shell', args: ['-i']},
  shellCandidates: [], maxTerminals: 2, maxAgentTerminals: 1,
  maxCols: 120, maxRows: 60, scrollback: 100,
  maxInputBytes: 4096, maxBufferedBytes: 64 * 1024, disposeGraceMs: 50,
  unattendedTimeoutMs: 0, activityPollIntervalMs: 5, cleanupRetryMs: 10000,
};

function fixture(t, options = {}) {
  const handles = [], spawns = [], fsCalls = [], writes = [], resizes = [];
  const started = Promise.withResolvers();
  const cwd = options.processPath ?? '/controlled work';
  const target = {targetKey: 'opaque-controlled-target'};
  const subprocess = {
    async terminalEnvironment() { return {platform: 'posix', defaultShell: 'controlled-shell'}; },
    async resolveExecutable(path) { return path; },
    async spawnTerminal(spec) {
      spawns.push(spec);
      const ended = Promise.withResolvers(), output = new Queue();
      const handle = {
        pid: 200 + handles.length, output, done: ended.promise, attempts: 0,
        failure: undefined, termination: undefined, autoFinish: true,
        async write(data) { writes.push(data); await options.write?.(data, handle); },
        async resize(cols, rows) { resizes.push({cols, rows}); },
        async inspectActivity() { return {state: options.idle ? 'idle' : 'busy', revision: 1}; },
        async terminate() {
          this.attempts++;
          if (this.failure) throw this.failure;
          await this.termination;
          if (this.autoFinish) this.finish();
        },
        finish() { output.end(); ended.resolve({exitCode: 0, signal: null}); },
      };
      handles.push(handle);
      started.resolve(handle);
      await options.allocate;
      return handle;
    },
  };
  const fs = {
    async resolve(path, opts) { fsCalls.push({op: 'resolve', path, ...opts}); return target; },
    async stat(value, signal) { assert.strictEqual(value, target); fsCalls.push({op: 'stat', signal}); return {type: options.type ?? 'directory'}; },
    processPath(value) { assert.strictEqual(value, target); fsCalls.push({op: 'processPath'}); return cwd; },
  };
  const manager = createHostTerminalManager({subprocess, fs, workingDirectory: {defaultDirectory: '/default dir'}, config: {...config, ...options.config}});
  const attachments = [];
  t.after(async () => {
    for (const item of attachments) { item.abort.abort(); await item.stream.return?.().catch(() => {}); }
    for (const handle of handles) { handle.failure = undefined; handle.termination = undefined; handle.autoFinish = true; handle.finish(); }
    await manager.dispose();
  });
  function create(request = {}, signal) {
    const pending = manager.create({id: 'one', cols: 80, rows: 24, ...request}, signal);
    pending.catch(() => {});
    return pending;
  }
  async function start(request = {}, signal) {
    const pending = create(request, signal);
    const handle = await Promise.race([started.promise, pending.then(() => {
      assert.ok(handles.length, 'create succeeded without allocating its terminal');
      return handles[0];
    })]);
    return {pending, handle};
  }
  function attach(id = 'one') {
    const input = new Queue(), abort = new AbortController();
    const stream = manager.attach(id, input, abort.signal)[Symbol.asyncIterator]();
    const item = {input, abort, stream}; attachments.push(item); return item;
  }
  return {manager, create, start, attach, handles, spawns, fsCalls, writes, resizes, cwd};
}

test('one Host id resolves provider cwd verbatim and prefills once after complete UTF-8 reaches the real screen', async t => {
  let f, observedScreen;
  f = fixture(t, {
    processPath: 'C:\\Work Space\\项目',
    async write() {
      const view = f.attach();
      observedScreen = (await view.stream.next()).value.screen;
      view.abort.abort(); await view.stream.return();
    },
  });
  const {pending, handle} = await f.start({cwd: '.\\child folder', initialInput: 'printf %s 你好'});
  const retry = f.create({cwd: '/ignored retry', initialInput: 'must never be sent'});
  await until(() => f.manager.list().length === 1);
  const view = f.attach(), empty = (await view.stream.next()).value;
  assert.equal(empty.type, 'snapshot'); assert.equal(empty.screen, '');
  assert.deepEqual(f.writes, []);
  handle.output.push(Buffer.from([0xe2, 0x82]));
  await tick(); assert.deepEqual(f.writes, []);
  handle.output.push(Buffer.from([0xac, 0x3e, 0x20]));
  const info = await pending;
  assert.deepEqual(await retry, info);
  assert.match(observedScreen, /€> /u);
  assert.deepEqual(f.writes, ['printf %s 你好']);
  assert.equal(f.spawns.length, 1);
  assert.equal(f.spawns[0].cwd, 'C:\\Work Space\\项目');
  assert.equal(Object.hasOwn(f.spawns[0], 'env'), false);
  assert.equal(f.fsCalls[0].path, '.\\child folder');
  assert.equal(f.fsCalls[0].cwd, '/default dir');
  assert.deepEqual(f.fsCalls.map(row => row.op), ['resolve', 'stat', 'processPath']);
  await f.create({initialInput: 'no repeat'});
  assert.deepEqual(f.writes, ['printf %s 你好']);
});

test('cancelled create wait and reattachment share prefill; its slow write does not stop output and precedes user commands', async t => {
  const writing = Promise.withResolvers(), accept = Promise.withResolvers();
  const f = fixture(t, {async write(data) {
    if (data === 'prefill') { writing.resolve(); await accept.promise; }
  }});
  t.after(() => accept.resolve());
  const connection = new AbortController();
  const {pending, handle} = await f.start({initialInput: 'prefill'}, connection.signal);
  await until(() => f.manager.list().length === 1);
  const view = f.attach(); await view.stream.next();
  handle.output.push(Buffer.from('ready> '));
  await writing.promise;
  connection.abort(new Error('connection ended'));
  await assert.rejects(pending, /connection ended/u);
  const retry = f.create({initialInput: 'different retry'});
  view.input.push({type: 'write', sequence: 1, data: 'typed', typed: true});
  view.input.push({type: 'resize', sequence: 2, cols: 90, rows: 30});
  handle.output.push(Buffer.from('echo while writing'));
  let output = '';
  while (!output.includes('echo while writing')) {
    const frame = (await view.stream.next()).value;
    if (frame.type === 'output') output += frame.data;
  }
  assert.deepEqual(f.writes, ['prefill']); assert.deepEqual(f.resizes, []);
  assert.equal(handle.attempts, 0);
  accept.resolve(); await retry;
  const acks = [];
  while (acks.length < 2) {
    const frame = (await view.stream.next()).value;
    if (frame.type === 'ack') acks.push(frame.sequence);
  }
  assert.deepEqual(acks, [1, 2]);
  assert.deepEqual(f.writes, ['prefill', 'typed']);
  assert.deepEqual(f.resizes, [{cols: 90, rows: 30}]);
  assert.equal(f.spawns.length, 1);
});

test('failed close keeps cleanup ownership and the closed id; retry waits for provider and final output drainage', async t => {
  const f = fixture(t), {pending, handle} = await f.start(); await pending;
  const view = f.attach(); await view.stream.next();
  handle.failure = new Error('controlled cleanup failure');
  await assert.rejects(f.manager.close('one'), /controlled cleanup failure/u);
  assert.equal(f.manager.list().length, 1);
  await assert.rejects(f.create(), error => error.code === 'terminal/unavailable');
  handle.failure = undefined; handle.autoFinish = false;
  const termination = Promise.withResolvers(); handle.termination = termination.promise;
  let closed = false;
  const closing = f.manager.close('one').then(() => { closed = true; });
  await tick(); assert.equal(closed, false);
  termination.resolve(); await tick(); assert.equal(closed, false);
  handle.output.push(Buffer.from('final output')); handle.finish();
  await closing;
  const frames = [];
  for await (const frame of view.stream) frames.push(frame);
  assert.ok(frames.some(frame => frame.type === 'output' && frame.data === 'final output'));
  assert.equal(f.manager.list().length, 0);
  await f.manager.close('one');
  await assert.rejects(f.create(), error => error.code === 'terminal/unavailable');
  assert.equal(f.spawns.length, 1); assert.equal(handle.attempts, 2);
});

test('Host dispose joins a late owned allocation, preserves failed cleanup, and can be retried', async t => {
  const allocated = Promise.withResolvers();
  const f = fixture(t, {allocate: allocated.promise});
  const {pending, handle} = await f.start();
  handle.failure = new Error('controlled late cleanup failure');
  let disposed = false;
  const disposal = f.manager.dispose().then(() => { disposed = true; });
  disposal.catch(() => {});
  await tick(); assert.equal(disposed, false);
  allocated.resolve();
  await assert.rejects(pending);
  await assert.rejects(disposal, /cleanup/u);
  assert.equal(disposed, false);
  handle.failure = undefined;
  await f.manager.dispose();
  assert.ok(handle.attempts >= 2);
  await assert.rejects(f.create({id: 'later'}), error => error.code === 'terminal/unavailable');
  assert.equal(f.spawns.length, 1);
});

test('quiet exit and rejected initial write never authorize another attempt for the same id', async t => {
  const quiet = fixture(t), {pending, handle} = await quiet.start({initialInput: 'never'});
  handle.finish();
  await assert.rejects(pending, /initial input/u);
  await assert.rejects(quiet.create({initialInput: 'retry'}), /initial input/u);
  assert.deepEqual(quiet.writes, []); assert.equal(quiet.spawns.length, 1);
  const failed = fixture(t, {write() { throw new Error('controlled rejected write'); }});
  const active = await failed.start({initialInput: 'once'});
  active.handle.output.push(Buffer.from('ready> '));
  await assert.rejects(active.pending, /initial input/u);
  await assert.rejects(failed.create({initialInput: 'retry'}), /initial input/u);
  assert.deepEqual(failed.writes, ['once']); assert.equal(failed.spawns.length, 1);
});

test('public hold retains an idle Host terminal; release uses existing retention policy, and invalid launch data never spawns', async t => {
  const invalid = fixture(t, {type: 'file'});
  await assert.rejects(invalid.create({initialInput: 'run\n'}), /single line/u);
  assert.equal(invalid.fsCalls.length, 0);
  await assert.rejects(invalid.create(), /directory/u);
  assert.equal(invalid.spawns.length, 0);
  const f = fixture(t, {idle: true, config: {unattendedTimeoutMs: 15}});
  const {pending, handle} = await f.start(); await pending;
  const window = new AbortController(), hold = f.manager.retain('one', window.signal)[Symbol.asyncIterator]();
  assert.deepEqual((await hold.next()).value, {type: 'retained'});
  await new Promise(resolve => setTimeout(resolve, 35));
  assert.equal(handle.attempts, 0);
  window.abort(); await hold.return();
  await until(() => f.manager.list().length === 0);
  assert.equal(handle.attempts, 1);
  await assert.rejects(f.create(), error => error.code === 'terminal/unavailable');
});
