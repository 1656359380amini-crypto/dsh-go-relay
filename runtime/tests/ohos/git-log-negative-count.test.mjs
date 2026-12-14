import assert from 'node:assert/strict';
import test from 'node:test';
import * as fs from 'node:fs/promises';
import { join } from 'node:path';
import { fixture, executeGit } from './git-owned-fixture.mjs';

async function seed(f) {
  await f.run(['init']);
  for (const message of ['one', 'two', 'three']) {
    await fs.writeFile(join(f.dir, 'tracked.txt'), message + '\n');
    await f.run(['add', '--all']);
    await f.run(['commit', '-m', message]);
  }
}

test('named negative log counts are unlimited while shorthand and positive counts stay bounded', async t => {
  const f = await fixture(t); await seed(f);
  const history = (await f.run(['log', '--oneline'])).stdout;
  const lines = history.trimEnd().split('\n');
  assert.deepEqual(lines.map(line => line.slice(8)), ['three', 'two', 'one']);
  const cases = [
    { args: ['-n', '-1'], stdout: history },
    { args: ['--max-count', '-2'], stdout: history },
    { args: ['-n', '-2147483648'], stdout: history },
    { args: ['--max-count', ' \t-02'], stdout: history },
    { args: ['-1'], stdout: lines[0] + '\n' },
    { args: ['-n', '1'], stdout: lines[0] + '\n' },
  ];
  const actual = [];
  for (const { args } of cases) {
    const result = await executeGit(['log', '--oneline', ...args], f.ctx);
    actual.push({ args, ...result });
  }
  const missing = await executeGit(['log', '-n', '-1', 'missing-ref'], f.ctx);
  assert.equal(missing.exitCode, 128);
  assert.equal(missing.stdout, '');
  assert.notEqual(missing.stderr, '');
  assert.deepEqual(actual, cases.map(({ args, stdout }) => ({ args, exitCode: 0, stdout, stderr: '' })));
  assert.equal(f.owner.resourceCount, 0);
  assert.deepEqual(await f.records(), []);
});

test('negative log counts require a complete decimal integer in the supported range', async t => {
  const f = await fixture(t); await seed(f);
  for (const count of ['-1e0', '-1.0', '-1\n', '-2147483649']) {
    const result = await executeGit(['log', '-n', count], f.ctx);
    assert.equal(result.exitCode, 128, JSON.stringify(count));
    assert.equal(result.stdout, '');
    assert.match(result.stderr, /Invalid log count/);
  }
  assert.equal(f.owner.resourceCount, 0);
  assert.deepEqual(await f.records(), []);
});
