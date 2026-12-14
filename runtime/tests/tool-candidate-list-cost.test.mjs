import test from 'node:test';
import assert from 'node:assert/strict';
import { createRequire } from 'node:module';
import { join, resolve } from 'node:path';
import { pathToFileURL } from 'node:url';

const require = createRequire(join(resolve(process.env.DSH_PREFIX), 'package.json'));
const { NativeToolRegistry } = await import(pathToFileURL(require.resolve('@deepseek-ai/dsh-tools/pipeline')));

const tool = name => ({
  name,
  description: name,
  parameters: { type: 'object', properties: {} },
  output: { schema: { type: 'string' }, render: value => [{ type: 'text', text: value }] },
  async execute() { throw new Error('directory queries must not execute tools'); },
});

function sameEntries(actual, expected) {
  assert.equal(actual.length, expected.length);
  expected.forEach((definition, index) => assert.equal(actual[index], definition));
}

test('native tool listing avoids one intermediate array per ordinary definition', t => {
  const registry = new NativeToolRegistry();
  const definitions = ['read_file', 'list_files', 'search_text', 'finish_plan'].map(tool);
  definitions.forEach(definition => registry.register(definition));
  const known = new Set(definitions), intermediates = new Set();
  const flatMap = Array.prototype.flatMap;
  let matchedCallbacks = 0;
  Array.prototype.flatMap = function (callback, thisArg) {
    return flatMap.call(this, function (candidate, index, source) {
      const mapped = callback.call(this, candidate, index, source);
      if (known.has(candidate) && Array.isArray(mapped) && mapped.length === 1 && mapped[0] === candidate) {
        matchedCallbacks++;
        intermediates.add(mapped);
      }
      return mapped;
    }, thisArg);
  };
  let result;
  try {
    result = registry.getAll();
  } finally {
    Array.prototype.flatMap = flatMap;
  }
  sameEntries(result, definitions);
  t.diagnostic(JSON.stringify({ definitions: definitions.length, matchedCallbacks, intermediateArrays: intermediates.size }));
  assert.equal(intermediates.size, 0, 'ordinary entries need no per-definition singleton array');
});

test('directory results are fresh and mutable while registrations stay live', () => {
  const registry = new NativeToolRegistry();
  const empty = registry.getAll();
  assert.notEqual(empty, registry.getAll());
  empty.push(tool('unregistered'));
  sameEntries(registry.getAll(), []);
  const alpha = tool('alpha'), beta = tool('beta'), gamma = tool('gamma');
  const removeAlpha = registry.register(alpha);
  const removeBeta = registry.register(beta);
  const first = registry.getAll();
  sameEntries(first, [alpha, beta]);
  first.reverse();
  first.pop();
  const next = registry.getAll();
  assert.notEqual(next, first);
  sameEntries(next, [alpha, beta]);
  removeAlpha();
  removeAlpha();
  sameEntries(registry.getAll(), [beta]);
  const removeGamma = registry.register(gamma);
  sameEntries(registry.getAll(), [beta, gamma]);
  removeGamma();
  removeBeta();
  sameEntries(registry.getAll(), []);
});

test('live inclusions preserve identity, source order, and same-name candidate groups', () => {
  const registry = new NativeToolRegistry();
  const firstSource = new NativeToolRegistry(), secondSource = new NativeToolRegistry();
  const alpha = tool('alpha'), beta = tool('beta'), shared = tool('shared');
  registry.register(alpha);
  firstSource.register(beta);
  firstSource.register(shared);
  secondSource.register(shared);
  const removeFirst = registry.include(firstSource);
  const removeSecond = registry.include(secondSource);
  sameEntries(registry.getAll(), [alpha, beta, shared]);

  const firstAlpha = tool('alpha'), secondAlpha = tool('alpha');
  const removeFirstAlpha = firstSource.register(firstAlpha);
  secondSource.register(secondAlpha);
  const grouped = registry.getAll();
  sameEntries(grouped, [alpha, firstAlpha, secondAlpha, beta, shared]);
  grouped.length = 0;
  sameEntries(registry.getAll(), [alpha, firstAlpha, secondAlpha, beta, shared]);
  removeSecond();
  sameEntries(registry.getAll(), [alpha, firstAlpha, beta, shared]);
  removeFirstAlpha();
  sameEntries(registry.getAll(), [alpha, beta, shared]);
  removeFirst();
  sameEntries(registry.getAll(), [alpha]);
});
