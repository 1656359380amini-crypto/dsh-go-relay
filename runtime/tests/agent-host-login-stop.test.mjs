// Host-owned login processes must finish when shutdown cancels them.
import assert from 'node:assert/strict';
import { existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, symlinkSync, watch, writeFileSync } from 'node:fs';
import { once } from 'node:events';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { test } from 'node:test';
import { setTimeout as delay } from 'node:timers/promises';
import { AgentHub as HostHub } from '../agent-host/lib/agents/hub.js';
import { AgentHub as BridgeHub } from '../bridge/dsh-go-bridge/lib/agents/hub.js';

async function appeared(root, name) {
  const changes = watch(root);
  try {
    const signal = AbortSignal.timeout(5000);
    while (!existsSync(join(root, name))) await once(changes, 'change', { signal });
  } finally { changes.close(); }
}

const running = pid => {
  try {
    if (process.platform === 'linux') {
      const stat = readFileSync(`/proc/${pid}/stat`, 'utf8');
      return stat[stat.lastIndexOf(')') + 2] !== 'Z';
    }
    process.kill(pid, 0);
    return true;
  } catch (error) {
    if (error.code === 'ENOENT' || error.code === 'ESRCH') return false;
    throw error;
  }
};

for (const [name, Hub] of [['host', HostHub], ['bridge', BridgeHub]]) for (const wrapped of [false, true]) {
  test(`${name}: disposal waits for ${wrapped ? 'wrapped' : 'direct'} login commands and their held status checks`, {
    timeout: 10_000,
  }, async () => {
    const root = mkdtempSync(join(tmpdir(), 'agent login stop-'));
    const saved = Object.fromEntries(['PATH', 'OPENAI_API_KEY', 'CODEX_API_KEY'].map(key => [key, process.env[key]]));
    const script = join(root, 'login.cjs');
    writeFileSync(script, `
const { writeFileSync, renameSync } = require('node:fs');
const { join } = require('node:path');
const root = ${JSON.stringify(root)};
const checking = process.argv[2] === 'login' && process.argv[3] === 'status';
// Windows terminates the direct process; POSIX reaches the grace-period kill.
process.on('SIGTERM', () => {});
const file = join(root, checking ? 'status.pid' : 'login.pid');
writeFileSync(file + '.tmp', String(process.pid));
renameSync(file + '.tmp', file);
if (!checking) process.stdout.write('https://claude.com/sign-in\\n');
setInterval(() => {}, 1000);
`, { mode: 0o755 });
    let command = script;
    if (wrapped) {
      command = join(root, 'wrapper.cjs');
      writeFileSync(command, `
const { writeFileSync, renameSync } = require('node:fs');
const { spawn } = require('node:child_process');
const { join } = require('node:path');
const root = ${JSON.stringify(root)};
const checking = process.argv[2] === 'login' && process.argv[3] === 'status';
const child = spawn(process.execPath, [${JSON.stringify(script)}, ...process.argv.slice(2)], { stdio: 'inherit' });
process.on('SIGTERM', () => child.kill('SIGTERM'));
child.once('exit', code => process.exit(code ?? 1));
const file = join(root, checking ? 'status-wrapper.pid' : 'login-wrapper.pid');
writeFileSync(file + '.tmp', String(process.pid));
renameSync(file + '.tmp', file);
`, { mode: 0o755 });
    }
    if (process.platform === 'win32') {
      // The real npm-shim lookup runs these JS entries through this Node binary.
      // No Windows symlink permission, shell, installed CLI or account is needed.
      for (const [name, parts] of [
        ['claude', ['@anthropic-ai', 'claude-code', 'cli.js']],
        ['codex', ['@openai', 'codex', 'bin', 'codex.js']],
      ]) {
        const directory = join(root, 'node_modules', ...parts.slice(0, -1));
        mkdirSync(directory, { recursive: true });
        writeFileSync(join(directory, parts.at(-1)), `require(${JSON.stringify(command)});\n`);
        writeFileSync(join(root, `${name}.cmd`), '@exit /b 95\r\n');
      }
    } else {
      symlinkSync(command, join(root, 'claude'));
      symlinkSync(command, join(root, 'codex'));
    }
    process.env.PATH = root;
    delete process.env.OPENAI_API_KEY;
    delete process.env.CODEX_API_KEY;
    const hub = new Hub({ dataRoot: join(root, 'data') });
    let checking, disposal, timer;
    const pids = [];
    try {
      checking = hub.authBackend('codex', 'status');
      await appeared(root, 'status.pid');
      pids.push(Number(readFileSync(join(root, 'status.pid'), 'utf8')));
      assert.equal((await hub.authBackend('claude', 'login')).state, 'waiting');
      pids.push(Number(readFileSync(join(root, 'login.pid'), 'utf8')));
      if (wrapped) for (const file of ['status-wrapper.pid', 'login-wrapper.pid']) {
        await appeared(root, file);
        pids.push(Number(readFileSync(join(root, file), 'utf8')));
      }
      disposal = hub.dispose();
      await Promise.race([
        disposal,
        new Promise((_, reject) => { timer = setTimeout(() => reject(new Error(`shutdown left owned login PIDs running: ${pids.filter(running).join(', ')}`)), 3000); }),
      ]);
      const direct = wrapped ? pids.slice(2) : pids;
      assert.deepEqual(direct.filter(running), [], 'dispose waited for its own child processes to exit');
      await checking;
      for (let i = 0; i < 100 && pids.some(running); i++) await delay(20);
      assert.deepEqual(pids.filter(running), [], 'the command and its inherited-pipe child have exited');
    } finally {
      clearTimeout(timer);
      for (const pid of pids) {
        try { process.kill(pid, 'SIGKILL'); } catch (error) { if (error.code !== 'ESRCH') throw error; }
      }
      await disposal;
      await checking;
      await hub.dispose();
      for (const [key, value] of Object.entries(saved)) {
        if (value === undefined) delete process.env[key]; else process.env[key] = value;
      }
      rmSync(root, { recursive: true, force: true });
    }
  });
}
