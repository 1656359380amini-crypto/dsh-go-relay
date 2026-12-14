// Signing an agent CLI in from DSH Go before any session exists. Codex has a
// device-code flow: the hub runs `codex login --device-auth` and hands the App
// the link and one-time code it prints; the code never enters a session log.
// agy (`agy login --no-browser`) and Claude Code (`claude auth login`) print a
// sign-in link and read a code back: the App opens the link, and the code the
// user brings back goes to the CLI's stdin.
import { spawn } from 'node:child_process';
import { randomUUID } from 'node:crypto';
import { accessSync, constants, existsSync, realpathSync, statSync } from 'node:fs';
import { delimiter, join } from 'node:path';
import { stripVTControlCharacters } from 'node:util';
import { AgentError } from './errors.js';
import { cleanAgentDiagnostic } from './diagnostics.js';

const DEVICE_URL = 'https://auth.openai.com/codex/device';
const LOGIN_TIMEOUT_MS = 15 * 60_000; // how long Codex 0.177.4's device code lives
const MAX_OUTPUT = 64 * 1024;
const STOP_GRACE_MS = 1000;
const GROUPED = process.platform !== 'win32';
const CODEX = { backend: 'codex', method: 'device-code', command: 'codex login --device-auth', login: true };
const CLAUDE = { backend: 'claude', method: 'paste-code', command: 'claude auth login', login: true };
const AGY = { backend: 'acp:agy', method: 'paste-code', command: 'agy acp --login', login: true };
const VIEWS = { codex: CODEX, claude: CLAUDE, 'acp:agy': AGY };
// Where a paste-code CLI may send the user: its vendor's own sign-in pages.
const SIGN_IN_HOSTS = { claude: ['claude.com', 'claude.ai', 'platform.claude.com'], 'acp:agy': ['accounts.google.com'] };
const outputTail = output => output.split(/\r?\n/).map(cleanAgentDiagnostic)
  .filter(line => line.trim()).slice(-20);

// npm's CLI wrapper and its native child share a group, including inherited pipes.
function stopOnAbort(child, signal, timeoutMs) {
  let killTimer, closed = false, stopped = false, finish;
  const done = new Promise(resolve => { finish = resolve; });
  const terminate = name => {
    if (!child.pid) return;
    try {
      if (GROUPED) process.kill(-child.pid, name);
      else child.kill(name);
    } catch (error) { if (error.code !== 'ESRCH') child.emit('error', error); }
  };
  const groupAlive = () => {
    try { process.kill(-child.pid, 0); return true; }
    catch (error) { return error.code !== 'ESRCH'; }
  };
  const stop = () => {
    if (stopped) return;
    stopped = true;
    terminate('SIGTERM');
    killTimer = setTimeout(() => {
      killTimer = undefined;
      terminate('SIGKILL');
      if (closed) finish();
    }, STOP_GRACE_MS);
    killTimer.unref?.();
  };
  const timeout = setTimeout(stop, timeoutMs);
  timeout.unref?.();
  child.once('close', () => {
    closed = true;
    clearTimeout(timeout);
    signal.removeEventListener('abort', stop);
    // A wrapper can close its pipes before the rest of its group has stopped.
    if (killTimer && GROUPED && child.pid && groupAlive()) { killTimer.ref?.(); return; }
    clearTimeout(killTimer);
    finish();
  });
  if (signal.aborted) stop();
  else signal.addEventListener('abort', stop, { once: true });
  return { stop, done, get stopped() { return stopped; } };
}

/** A CLI's executable; npm's Windows shim runs through its JS entry, never a shell. */
function hostCommand(name, label, shimEntry) {
  const names = process.platform === 'win32' ? [`${name}.exe`, ...(shimEntry ? [`${name}.cmd`] : [])] : [name];
  for (const directory of (process.env.PATH ?? '').split(delimiter).filter(Boolean)) {
    for (const file of names.map(each => join(directory, each))) {
      try {
        if (!statSync(file).isFile()) continue;
        accessSync(file, process.platform === 'win32' ? constants.F_OK : constants.X_OK);
        if (file.endsWith('.cmd')) {
          const entry = join(directory, ...shimEntry);
          if (existsSync(entry)) return [process.execPath, entry];
          continue;
        }
        const target = realpathSync(file);
        return /\.[cm]?js$/.test(target) ? [process.execPath, target] : [file];
      } catch { /* Another PATH entry may contain the executable. */ }
    }
  }
  throw new AgentError('not-installed', `install ${label} on this host before signing in`);
}

/** `bundledClaude()`: the runtime an installed Claude SDK carries, for a host with no `claude` of its own. */
function commandOf(backend, bundledClaude) {
  if (backend === 'codex') return hostCommand('codex', 'Codex', ['node_modules', '@openai', 'codex', 'bin', 'codex.js']);
  if (backend === 'acp:agy') return hostCommand('agy', 'agy');
  try {
    return hostCommand('claude', 'Claude Code', ['node_modules', '@anthropic-ai', 'claude-code', 'cli.js']);
  } catch (error) {
    const file = bundledClaude?.();
    if (file) return [file];
    throw error;
  }
}

/** Runs a sign-in check; `job` holds its process so a cancel can stop it. */
async function checkStatus(backend, [file, ...args], signal, job) {
  // `login status` leaves out keys in the environment, which Codex uses too.
  if (backend === 'codex' && ['OPENAI_API_KEY', 'CODEX_API_KEY'].some(name => process.env[name]?.trim())) return 'ok';
  const argv = backend === 'codex' ? ['login', 'status'] : backend === 'claude' ? ['auth', 'status'] : ['login', '--status'];
  return new Promise(resolve => {
    const child = spawn(file, [...args, ...argv], { detached: GROUPED, stdio: ['ignore', 'pipe', 'pipe'], windowsHide: true });
    const stopping = stopOnAbort(child, signal, 10_000);
    if (job) { job.child = child; job.stop = stopping.stop; }
    let stdout = '', stderr = '', failed = false;
    for (const [name, stream] of [['stdout', child.stdout], ['stderr', child.stderr]]) {
      let bytes = 0;
      stream.setEncoding('utf8').on('data', text => {
        bytes += Buffer.byteLength(text);
        if (bytes > MAX_OUTPUT) { stopping.stop(); return; }
        if (name === 'stdout') stdout += text; else stderr += text;
      });
    }
    child.on('error', () => { failed = true; });
    child.once('close', async code => {
      await stopping.done;
      if (job) { delete job.child; delete job.stop; }
      let auth = 'unknown';
      if (!failed && !stopping.stopped) {
        if (code === 0) auth = 'ok';
        // agy and Claude Code exit 1 when signed out; a kill or spawn failure tells nothing.
        else if (backend === 'codex'
          ? code === 1 && stripVTControlCharacters(`${stdout}${stderr}`).trim() === 'Not logged in'
          : Number.isInteger(code)) auth = 'missing';
      }
      resolve(auth);
    });
  });
}

/** The link and code from Codex's device prompt, once both lines are complete. */
function deviceChallenge(output) {
  const text = stripVTControlCharacters(output);
  const url = /Open this link in your browser[^\n]*\n[ \t]+(\S+)[ \t]*\r?\n/.exec(text)?.[1];
  const code = /Enter this one-time code[^\n]*\n[ \t]+(\S+)[ \t]*\r?\n/.exec(text)?.[1];
  if (url === undefined || code === undefined) return undefined;
  // Only the official device page is ever shown to the user.
  return url === DEVICE_URL && /^[A-Za-z0-9-]{1,128}$/.test(code) ? { url, code } : null;
}

/** A paste-code CLI's first complete link, which must be one of its vendor's own sign-in pages. */
const linkChallenge = hosts => output => {
  const url = /(https?:\/\/\S+)[ \t]*\r?\n/.exec(stripVTControlCharacters(output))?.[1];
  if (url === undefined) return undefined;
  return url.startsWith('https://') && URL.canParse(url) && hosts.includes(new URL(url).hostname) ? { url, input: 'code' } : null;
};

const FLOWS = {
  codex: { args: ['login', '--device-auth'], stdin: 'ignore', challenge: deviceChallenge },
  claude: { args: ['auth', 'login'], stdin: 'pipe', challenge: linkChallenge(SIGN_IN_HOSTS.claude) },
  'acp:agy': { args: ['login', '--no-browser'], stdin: 'pipe', challenge: linkChallenge(SIGN_IN_HOSTS['acp:agy']) },
};

/** What the CLI reads back: the code (for agy also the whole callback URL), one printable line. */
function pastedCode(value) {
  const code = typeof value === 'string' ? value.trim() : '';
  if (!/^[\x20-\x7e]+$/.test(code) || code.length >= 4096) {
    throw new AgentError('bad-request', 'code must be one printable line under 4 KB');
  }
  return code;
}

const view = job => ({ ...VIEWS[job.backend], loginId: job.id, state: job.state, ...job.challenge,
  ...(job.error ? { error: job.error } : {}), ...(job.tail ? { tail: job.tail } : {}) });
const unfinished = job => job?.state === 'starting' || job?.state === 'waiting';

export class AgentLogin {
  #jobs = new Map(); // backend -> its latest login
  #checks = new Set();
  #onComplete;
  #bundledClaude;
  #stop = new AbortController();

  constructor({ onComplete, bundledClaude } = {}) {
    this.#onComplete = onComplete;
    this.#bundledClaude = bundledClaude;
  }

  async auth(backend, action, loginId, force = false, code = undefined) {
    if (!VIEWS[backend]) throw new AgentError('unsupported', 'this backend has no host login');
    if (loginId !== undefined || action === 'cancel' || action === 'submit') {
      const job = this.#jobs.get(backend);
      if (job === undefined || job.id !== loginId) throw new AgentError('auth-flow-not-found', 'this login is no longer current');
      if (action === 'submit') return this.#submit(job, code);
      if (action === 'cancel' && unfinished(job)) {
        job.cancelled = true;
        job.stop?.();
        await job.checking;
        await job.done;
      }
      return view(job);
    }
    const current = this.#jobs.get(backend);
    if (action === 'status') {
      let auth = 'unknown';
      if (!unfinished(current)) {
        const check = checkStatus(backend, commandOf(backend, this.#bundledClaude), this.#stop.signal);
        this.#checks.add(check);
        auth = await check;
        this.#checks.delete(check);
      }
      // A login may start while a standalone status check is still running.
      const active = this.#jobs.get(backend);
      return unfinished(active) ? { ...view(active), auth: 'unknown' } : { ...VIEWS[backend], auth };
    }
    const command = commandOf(backend, this.#bundledClaude);
    if (unfinished(current)) throw new AgentError('auth-busy', `${backend} is already signing in`);
    const job = { id: randomUUID(), backend, state: 'starting' };
    this.#jobs.set(backend, job);
    if (FLOWS[backend].stdin === 'pipe') {
      // The link is printed at once: answer with it rather than have the App poll for it.
      this.#start(job, command);
      await Promise.race([job.prompted, job.done]);
      return view(job);
    }
    // A device login drops Codex's current sign-in first.
    job.checking = checkStatus(backend, command, this.#stop.signal, job);
    const auth = await job.checking;
    if (this.#stop.signal.aborted) throw new AgentError('disposed', 'agent login is closed');
    if (job.cancelled) { job.state = 'cancelled'; return view(job); }
    if (auth === 'ok') {
      if (!force) {
        this.#jobs.delete(backend);
        throw new AgentError('auth-already-signed-in', 'Codex is already signed in on this host');
      }
      job.checking = this.#logout(job, command);
      const result = await job.checking;
      if (this.#stop.signal.aborted) throw new AgentError('disposed', 'agent login is closed');
      if (job.cancelled) { job.state = 'cancelled'; return view(job); }
      if (result.code !== 0) {
        job.state = 'failed';
        job.error = 'auth-command-failed';
        job.tail = result.tail;
        return view(job);
      }
    }
    this.#start(job, command);
    return view(job);
  }

  /** Hands the CLI the pasted code once, then reports how its login ended. */
  async #submit(job, value) {
    if (FLOWS[job.backend].stdin !== 'pipe') throw new AgentError('unsupported', 'this login takes no code');
    const code = pastedCode(value);
    if (job.state !== 'waiting') return view(job);
    // A second submit waits for the first code's answer.
    if (!job.submitted) {
      job.submitted = true;
      // The CLI may repeat a rejected code in its error; the tail never carries it.
      let param = null;
      try { param = new URL(code).searchParams.get('code'); } catch { /* A bare code. */ }
      job.secrets = [code, param].filter(Boolean);
      job.child.stdin.end(`${code}\n`);
    }
    await job.done;
    return view(job);
  }

  #logout(job, [file, ...args]) {
    const child = spawn(file, [...args, 'logout'], { detached: GROUPED, stdio: ['ignore', 'pipe', 'pipe'], windowsHide: true });
    job.child = child;
    const stopping = stopOnAbort(child, this.#stop.signal, 10_000);
    job.stop = stopping.stop;
    let output = '';
    const read = text => { output = (output + text).slice(-MAX_OUTPUT); };
    for (const stream of [child.stdout, child.stderr]) stream.setEncoding('utf8').on('data', read);
    return new Promise(resolve => {
      child.on('error', error => read(`\n${error.message}`));
      child.on('close', async code => {
        await stopping.done;
        delete job.child;
        delete job.stop;
        resolve({ code: stopping.stopped ? null : code, tail: outputTail(output) });
      });
    });
  }

  #start(job, [file, ...args]) {
    const flow = FLOWS[job.backend];
    const child = spawn(file, [...args, ...flow.args], { detached: GROUPED, stdio: [flow.stdin, 'pipe', 'pipe'], windowsHide: true });
    job.child = child;
    const stopping = stopOnAbort(child, this.#stop.signal, LOGIN_TIMEOUT_MS);
    job.stop = stopping.stop;
    // A code written after the CLI has exited fails here; its exit reports the login.
    child.stdin?.on('error', () => {});
    let output = '';
    let prompted;
    job.prompted = new Promise(resolve => { prompted = resolve; });
    const read = text => {
      output = (output + text).slice(-MAX_OUTPUT);
      if (job.state !== 'starting') return;
      const found = flow.challenge(output);
      if (found === null) {
        job.error = 'auth-output-unsupported';
        job.stop();
      } else if (found) {
        job.challenge = found;
        if (found.code) job.secrets = [found.code];
        job.state = 'waiting';
        prompted();
      }
    };
    for (const stream of [child.stdout, child.stderr]) stream.setEncoding('utf8').on('data', read);
    job.done = new Promise(resolve => {
      child.on('error', error => { job.error ??= 'auth-command-failed'; output = `${output}\n${error.message}`.slice(-MAX_OUTPUT); });
      child.on('close', async (exitCode, signal) => {
        await stopping.done;
        delete job.child;
        delete job.stop;
        delete job.challenge;
        job.state = job.cancelled ? 'cancelled'
          : stopping.stopped ? (job.error ? 'failed' : 'timed-out')
          : exitCode === 0 ? 'completed'
          : signal && !job.error ? 'timed-out'
          : 'failed';
        if (job.state === 'failed') {
          job.error ??= 'auth-command-failed';
          job.tail = outputTail(job.secrets?.reduce((text, secret) => text.replaceAll(secret, '[redacted]'), output) ?? output);
        }
        delete job.secrets;
        if (job.state === 'completed') this.#onComplete?.(job.backend);
        resolve();
      });
    });
  }

  async dispose() {
    const jobs = [...this.#jobs.values()];
    for (const job of jobs) job.cancelled = true;
    this.#stop.abort();
    await Promise.all([
      ...this.#checks,
      ...jobs.map(async job => { await job.checking; await job.done; }),
    ]);
  }
}
