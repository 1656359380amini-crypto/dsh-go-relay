import assert from 'node:assert/strict';
import { readFile } from 'node:fs/promises';
import { join, resolve } from 'node:path';
import test from 'node:test';
import { runInNewContext } from 'node:vm';

const prefix = process.env.DSH_TEST_PREFIX ?? process.env.DSH_PREFIX;
assert.ok(prefix, 'Set DSH_PREFIX to an isolated patched runtime prefix');
const filename = join(resolve(prefix), 'node_modules/@deepseek-ai/dsh-llm-deepseek/lib/index.js');
const source = await readFile(filename, 'utf8');
const start = source.indexOf('const LISTED_MODALITIES =');
const end = source.indexOf('async function requestModelListing(', start);
assert.ok(start >= 0 && end > start, 'Actual bundled listing section must be present');
assert.equal(source.indexOf('const LISTED_MODALITIES =', start + 1), -1);
const listing = source.slice(start, end);

// Execute the actual patched listing functions; only identity, errors and Intl
// are fixtures. No native Segmenter is read or invoked by these tests.
function loadListing(icuSmall, segment) {
  const calls = { reads: 0, constructed: 0, segmented: 0 };
  const intl = { get Segmenter() {
    calls.reads++;
    return class {
      constructor(locales, options) {
        calls.constructed++;
        assert.equal(locales, undefined);
        assert.equal(options.granularity, 'grapheme');
      }
      segment(text) { calls.segmented++; return segment(text); }
    };
  } };
  const context = { Intl: intl, process: { config: { variables: { icu_small: icuSmall } } },
    APP_IDENTITY: { product: 'badge-fixture' }, LlmError: Error };
  runInNewContext(listing + '\nglobalThis.listingFixture = { badgeText, parseModelListing };',
    context, { filename, timeout: 1000 });
  return { ...context.listingFixture, calls };
}

const modelWithBadge = text => ({ data: [{ id: 'retained-model', input_modalities: ['text'],
  api_capabilities: { anthropic_messages: {} },
  client_metadata: { 'badge-fixture': { badge: { text } } } }] });

test('small-ICU badges use code points without constructing or calling Segmenter', t => {
  const fixture = loadListing(true, () => { throw new Error('Segmenter fixture is unavailable'); });
  const text = '🧭'.repeat(12);
  let result, failure;
  try { result = fixture.parseModelListing(modelWithBadge(` ${text} `)); }
  catch (error) { failure = error; }
  t.diagnostic(JSON.stringify({ calls: fixture.calls, failure: failure?.message,
    badge: result?.entries[0]?.badge, model: result?.entries[0]?.id }));
  assert.ifError(failure);
  assert.equal(result.entries[0].badge.kind, 'badge');
  assert.equal(result.entries[0].badge.badge.text, text);
  assert.equal(result.entries[0].id, 'retained-model');
  const rejected = fixture.parseModelListing(modelWithBadge('🧭'.repeat(13)));
  assert.equal(rejected.entries.length, 1);
  assert.equal(rejected.entries[0].id, 'retained-model');
  assert.equal(rejected.entries[0].badge.kind, 'invalid');
  assert.equal(fixture.badgeText(' \u200d '), undefined);
  assert.equal(fixture.badgeText('a\nb'), undefined);
  assert.equal(fixture.badgeText(null), undefined);
  assert.deepEqual(fixture.calls, { reads: 0, constructed: 0, segmented: 0 });
});

test('full-ICU badges retain grapheme validation for combining characters', t => {
  const text = 'e\u0301'.repeat(12), overlong = 'e\u0301'.repeat(13);
  const fixture = loadListing(false, value => {
    assert.ok(value === text || value === overlong);
    return Array.from({ length: value === text ? 12 : 13 }, () => ({ segment: 'e\u0301' }));
  });
  const accepted = fixture.badgeText(` ${text} `), rejected = fixture.badgeText(overlong);
  t.diagnostic(JSON.stringify({ calls: fixture.calls, accepted, rejected,
    acceptedCodePoints: Array.from(text).length }));
  assert.equal(accepted, text);
  assert.equal(rejected, undefined);
  assert.deepEqual(fixture.calls, { reads: 1, constructed: 1, segmented: 2 });
});
