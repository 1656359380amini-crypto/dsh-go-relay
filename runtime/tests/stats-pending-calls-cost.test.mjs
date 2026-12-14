// Exercise the published projection registered by the plugin, without a Host or persistence adapter.
import test from 'node:test';
import assert from 'node:assert/strict';
import { createRequire } from 'node:module';
import { join, resolve } from 'node:path';
import { pathToFileURL } from 'node:url';

const require = createRequire(join(resolve(process.env.DSH_PREFIX), 'package.json'));
const load = name => import(pathToFileURL(require.resolve('@deepseek-ai/' + name)));
const { apply } = await load('dsh-session-stats');
const { createToolResultMessage } = await load('dsh-llm');
let definition;
await apply({ sessionProjections: { register(value) { definition = value; } } });

const call = (callId, time) => ({ type: 'tool/call', time,
  data: { turn: 1, step: 1, callId, name: 'read_file', arguments: '{}' } });
const result = (callId, time) => ({ type: 'tool/result', time,
  data: { turn: 1, step: 1, message: createToolResultMessage({
    callId, content: [{ type: 'text', text: 'done' }], isError: false,
  }) } });
const pending = calls => calls.reduce((state, [id, time]) => definition.apply(state, call(id, time)), definition.init());

test('tool results preserve earlier snapshots and remaining calls in their original order', () => {
  const original = pending([['call_alpha', 0], ['call_beta', 10], ['call_gamma', 15]]);
  const saved = JSON.stringify(original);
  // The ordinary cached state has the same plain JSON shape as the live fold.
  let state = definition.stateSchema.parse(JSON.parse(saved));
  for (const [id, time, remaining, total] of [
    ['call_beta', 25, ['call_alpha', 'call_gamma'], 15],
    ['call_alpha', 40, ['call_gamma'], 55],
    ['call_gamma', 50, [], 90],
  ]) {
    const previous = state, snapshot = JSON.stringify(previous);
    state = definition.apply(previous, result(id, time));
    assert.notEqual(state, previous);
    assert.notEqual(state.pendingCalls, previous.pendingCalls);
    assert.equal(JSON.stringify(previous), snapshot);
    assert.deepEqual(Object.keys(state.pendingCalls), remaining);
    assert.equal(state.toolMs, total);
    assert.deepEqual(definition.stateSchema.parse(state), state);
  }
  assert.equal(JSON.stringify(original), saved);
  assert.deepEqual(definition.wire.view(state), {
    turns: 0, steps: 0, llmMs: 0, toolMs: 90, ttftMs: 0,
    ttftSteps: 0, decodeMs: 0, decodeTokens: 0,
  });
});

test('unmatched results and clearing a turn retain their existing state semantics', () => {
  const state = pending([['call_alpha', 0], ['call_beta', 10]]);
  assert.equal(definition.apply(state, result('call_unknown', 20)), state);
  const end = { type: 'turn/end', time: 30, data: { turn: 1, reason: { kind: 'completed' } } };
  const cleared = definition.apply(state, end);
  assert.notEqual(cleared, state);
  assert.deepEqual(cleared.pendingCalls, {});
  assert.deepEqual(state.pendingCalls, { call_alpha: 0, call_beta: 10 });
  assert.equal(definition.apply(cleared, end), cleared);
  assert.equal(definition.apply(cleared, result('call_alpha', 40)), cleared);
});

test('settling one call avoids entry pairs and filter arrays', t => {
  const state = pending([['call_alpha', 0], ['call_beta', 10], ['call_gamma', 15], ['call_delta', 20]]);
  const event = result('call_beta', 25);
  const entries = Object.entries, filter = Array.prototype.filter;
  let observed, outerArrays = 0, entryPairs = 0, filterCallbacks = 0, next;
  Object.entries = function (value) {
    const output = entries(value);
    if (value === state.pendingCalls) {
      observed = output;
      outerArrays++;
      entryPairs += output.length;
    }
    return output;
  };
  Array.prototype.filter = function (callback, thisArg) {
    if (this !== observed) return filter.call(this, callback, thisArg);
    const output = filter.call(this, (value, index, source) => {
      filterCallbacks++;
      return callback.call(thisArg, value, index, source);
    });
    outerArrays++;
    return output;
  };
  try {
    next = definition.apply(state, event);
  } finally {
    Object.entries = entries;
    Array.prototype.filter = filter;
  }
  assert.deepEqual(next.pendingCalls, { call_alpha: 0, call_gamma: 15, call_delta: 20 });
  assert.equal(next.toolMs, 15);
  t.diagnostic(JSON.stringify({ pendingCalls: 4, outerArrays, entryPairs, filterCallbacks }));
  assert.equal(outerArrays, 0, 'settlement needs no intermediate entries or filter array');
  assert.equal(entryPairs, 0, 'settlement needs no key/value pair arrays');
  assert.equal(filterCallbacks, 0);
});
