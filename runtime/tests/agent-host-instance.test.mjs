// One standalone host per data directory, and the commands that run it in the background.
import assert from 'node:assert/strict';
import { execFile } from 'node:child_process';
import { mkdtemp, readFile, readdir, rm, stat, writeFile } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { test } from 'node:test';
import { fileURLToPath } from 'node:url';
import { findHost } from '../agent-host/lib/instance.js';
import { startAgentHost } from '../agent-host/lib/server.js';

const cli = fileURLToPath(new URL('../agent-host/bin/dsh-go-agents.js', import.meta.url));

async function directory(t) {
  const dataRoot = await mkdtemp(join(tmpdir(), 'agent-host-instance-'));
  const hosts = [];
  const run = (command, ...args) => new Promise(resolve => {
    execFile(process.execPath, [cli, command, '--data', dataRoot, ...args],
      { timeout: 40_000, env: { ...process.env, DSH_HOME: join(dataRoot, 'missing-dsh') } },
      (failure, stdout, stderr) => resolve({ code: failure ? failure.code : 0, stdout: stdout.trim(), stderr }));
  });
  t.after(async () => {
    for (const host of hosts) await host.close();
    await run('stop');
    await rm(dataRoot, { recursive: true, force: true, maxRetries: 5, retryDelay: 100 });
  });
  return { dataRoot, run, start: async () => { const host = await startAgentHost({ dataRoot }); hosts.push(host); return host; } };
}
const hostFiles = async dataRoot => (await readdir(dataRoot)).filter(name => name.startsWith('host.json'));

test('a running host is found through its data directory until it closes', async t => {
  const { dataRoot, start } = await directory(t);
  assert.equal(await findHost(dataRoot), undefined);
  const host = await start();
  const found = await findHost(dataRoot);
  assert.equal(`${found.url}/?token=${found.token}`, host.url);
  assert.equal(found.pid, process.pid);
  if (process.platform !== 'win32') assert.equal((await stat(join(dataRoot, 'host.json'))).mode & 0o777, 0o600);
  await host.close();
  assert.deepEqual(await hostFiles(dataRoot), []);
});

test('a second host on the same data directory is refused and leaves the first alone', async t => {
  const { dataRoot, start } = await directory(t);
  const first = await start();
  await assert.rejects(start(), { code: 'already-running' });
  assert.equal((await findHost(dataRoot)).token, new URL(first.url).searchParams.get('token'));
});

test('what a crashed host left behind is taken over, by one of those starting', async t => {
  const { dataRoot, start } = await directory(t);
  for (const left of ['{"v":1,"url":"http://127.0.0.1:1","token":"old","pid":1}', '{"v":1,']) {
    await writeFile(join(dataRoot, 'host.json'), left);
    const starts = await Promise.allSettled(Array.from({ length: 6 }, start));
    const up = starts.filter(each => each.status === 'fulfilled');
    assert.equal(up.length, 1, String(starts.map(each => each.reason)));
    assert.equal((await findHost(dataRoot)).token, new URL(up[0].value.url).searchParams.get('token'));
    assert.deepEqual(await hostFiles(dataRoot), ['host.json']);
    await up[0].value.close();
  }
});

test('shutdown needs the token', async t => {
  const { dataRoot, start } = await directory(t);
  const url = new URL('/shutdown', (await start()).url);
  assert.equal((await fetch(url, { method: 'POST' })).status, 401);
  assert.ok(await findHost(dataRoot));
});

test('start runs it in the background once; status and stop follow it', { timeout: 90_000 }, async t => {
  const { dataRoot, run } = await directory(t);
  assert.deepEqual(await run('status').then(r => [r.code, r.stdout]), [1, 'not running']);
  const first = await run('start');
  assert.equal(first.code, 0, first.stderr);
  assert.match(first.stdout, /^http:\/\/127\.0\.0\.1:\d+\/\?token=/);
  assert.equal((await run('start')).stdout, first.stdout);
  const { pid } = JSON.parse(await readFile(join(dataRoot, 'host.json'), 'utf8'));
  const status = await run('status');
  assert.equal(status.code, 0);
  assert.ok(status.stdout.includes(`pid ${pid}`));
  assert.ok(!status.stdout.includes(new URL(first.stdout).searchParams.get('token')));
  assert.equal((await run('stop')).stdout, 'stopped');
  assert.throws(() => process.kill(pid, 0));
  assert.deepEqual(await hostFiles(dataRoot), []);
  assert.equal((await run('stop')).stdout, 'not running');
});

test('start says why when the host cannot come up', { timeout: 60_000 }, async t => {
  const { run } = await directory(t);
  const failed = await run('start', '--host', '192.0.2.1');
  assert.equal(failed.code, 1);
  assert.match(failed.stderr, /did not start/);
});
