#!/usr/bin/env node
import { spawn } from 'node:child_process';
import { resolve } from 'node:path';
import { setTimeout as delay } from 'node:timers/promises';
import { fileURLToPath } from 'node:url';
import { parseArgs } from 'node:util';
import { cleanAgentDiagnostic } from '../lib/agents/diagnostics.js';
import { callHost, findHost } from '../lib/instance.js';
import { startAgentHost, VERSION } from '../lib/server.js';

const USAGE = `usage: dsh-go-agents <command> [--data <dir>]
  serve   run here until interrupted [--host 127.0.0.1] [--port 0]
  start   run in the background, unless it already is [--host] [--port]
  status  say whether it is running; exits 1 when not
  stop    end it and the agents it runs`;
const log = message => console.error(cleanAgentDiagnostic(String(message)));
const signInUrl = instance => `${instance.url}/?token=${instance.token}`;

const commands = {
  async serve({ host, port, dataRoot }) {
    const service = await startAgentHost({ host, port, dataRoot, logger: { debug: log, warn: log } });
    const stop = () => { service.close().catch(failure => { log(failure.message); process.exitCode = 1; }); };
    process.on('SIGTERM', stop);
    process.on('SIGINT', stop);
    console.log(service.url);
  },

  async start({ args, dataRoot }) {
    let running = await findHost(dataRoot);
    if (!running) {
      const child = spawn(process.execPath, [fileURLToPath(import.meta.url), 'serve', ...args],
        { detached: true, stdio: 'ignore', windowsHide: true });
      let ended;
      child.once('error', failure => { ended = failure.message; });
      child.once('exit', code => { ended ??= `it exited with code ${code}`; });
      child.unref();
      for (const until = Date.now() + 30_000; !(running = await findHost(dataRoot)); await delay(100)) {
        if (ended || Date.now() > until) throw new Error(`the agent host did not start: ${ended ?? 'no answer'}; \`dsh-go-agents serve\` shows why`);
      }
    }
    console.log(signInUrl(running));
  },

  async status({ dataRoot }) {
    const running = await findHost(dataRoot);
    console.log(running ? `running: ${running.url} (pid ${running.pid}, version ${running.version})` : 'not running');
    if (!running) process.exitCode = 1;
  },

  async stop({ dataRoot }) {
    const running = await findHost(dataRoot);
    if (!running) return console.log('not running');
    await callHost(running, '/shutdown', { method: 'POST' });
    for (const until = Date.now() + 30_000; ; await delay(100)) {
      try { process.kill(running.pid, 0); } catch { break; }
      if (Date.now() > until) throw new Error(`the agent host is still closing (pid ${running.pid})`);
    }
    console.log('stopped');
  },
};

try {
  const { values, positionals } = parseArgs({
    allowPositionals: true,
    options: { host: { type: 'string' }, port: { type: 'string', default: '0' }, data: { type: 'string' }, version: { type: 'boolean' } },
  });
  if (values.version) {
    console.log(VERSION);
  } else {
    if (positionals.length !== 1 || !Object.hasOwn(commands, positionals[0])) throw new Error(USAGE);
    const port = Number(values.port);
    if (!/^\d+$/.test(values.port) || port > 65535) throw new Error('--port must be an integer from 0 to 65535');
    if (values.host === '' || values.data === '') throw new Error('--host and --data must not be empty');
    const dataRoot = values.data && resolve(values.data);
    const args = ['--port', values.port, ...values.host ? ['--host', values.host] : [], ...dataRoot ? ['--data', dataRoot] : []];
    await commands[positionals[0]]({ host: values.host, port, dataRoot, args });
  }
} catch (failure) {
  log(failure.message);
  process.exitCode = 1;
}
