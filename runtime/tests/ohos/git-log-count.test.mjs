import assert from 'node:assert/strict';
import test from 'node:test';
import { readFile, writeFile } from 'node:fs/promises';
import { join } from 'node:path';
import { fixture, executeGit } from './git-owned-fixture.mjs';

test('Git log zero count returns no commits and preserves validation', async t => {
  const f = await fixture(t);
  await f.run(['init', '-b', 'main']);
  const sample = join(f.dir, 'sample.txt');
  await writeFile(sample, 'sample\n');
  await f.run(['add', 'sample.txt']);
  await f.run(['commit', '-m', 'first']);
  await f.run(['commit', '--allow-empty', '-m', 'second']);
  const head = (await f.run(['rev-parse', 'HEAD'])).stdout.trim();
  const index = await readFile(join(f.dir, '.git/index'));
  const queries = [
    ['log', '--oneline', '-n', '0'],
    ['log', '--oneline', '-0'],
    ['log', '--oneline', '--max-count', '0'],
    ['log', '--oneline', '-n', '1'],
    ['log', '--oneline', '-n', '0', 'missing-ref'],
  ];
  const results = [];
  for (const args of queries) results.push(await executeGit(args, { ...f.ctx }));
  t.diagnostic(JSON.stringify({ queries, results }));
  assert.equal(await readFile(sample, 'utf8'), 'sample\n');
  assert.deepEqual(await readFile(join(f.dir, '.git/index')), index);
  assert.equal(f.owner.resourceCount, 0);
  assert.deepEqual(await f.records(), []);
  assert.deepEqual(results[3], { stdout: `${head.slice(0, 7)} second\n`, stderr: '', exitCode: 0 });
  assert.equal(results[4].exitCode, 128);
  assert.equal(results[4].stdout, '');
  assert.notEqual(results[4].stderr, '');
  for (const result of results.slice(0, 3)) {
    assert.deepEqual(result, { stdout: '', stderr: '', exitCode: 0 });
  }
});

test('Git log zero count rejects empty and non-integer spellings', async t => {
  const f = await fixture(t);
  await f.run(['init', '-b', 'main']);
  const sample = join(f.dir, 'sample.txt');
  await writeFile(sample, 'sample\n');
  await f.run(['add', 'sample.txt']);
  await f.run(['commit', '-m', 'fixture']);
  const index = await readFile(join(f.dir, '.git/index'));
  const queries = [
    ['log', '--oneline', '-n', ''],
    ['log', '--oneline', '--max-count', ' \t'],
    ['log', '--oneline', '-n', '0.0'],
    ['log', '--oneline', '--max-count', '0e0'],
    ['log', '--oneline', '-n', '0\n'],
    ['log', '--oneline', '-n', '+00'],
    ['log', '--oneline', '--max-count', ' 0'],
  ];
  const results = [];
  for (const args of queries) results.push(await executeGit(args, { ...f.ctx }));
  t.diagnostic(JSON.stringify({ queries, results }));
  assert.equal(await readFile(sample, 'utf8'), 'sample\n');
  assert.deepEqual(await readFile(join(f.dir, '.git/index')), index);
  assert.equal(f.owner.resourceCount, 0);
  assert.deepEqual(await f.records(), []);
  for (const result of results.slice(5)) {
    assert.deepEqual(result, { stdout: '', stderr: '', exitCode: 0 });
  }
  for (const result of results.slice(0, 5)) {
    assert.deepEqual(result, { stdout: '', stderr: 'git: Invalid log count\n', exitCode: 128 });
  }
});
