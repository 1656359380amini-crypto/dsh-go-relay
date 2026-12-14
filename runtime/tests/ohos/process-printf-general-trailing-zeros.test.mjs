import test, { before, after } from 'node:test';
import assert from 'node:assert/strict';
import { mkdtemp, mkdir, rm } from 'node:fs/promises';
import { join } from 'node:path';
import { tmpdir } from 'node:os';
import { VirtualSubprocessRuntime } from '../../ohos/process/runtime.mjs';

let root, work, runtime;
before(async () => {
  root = await mkdtemp(join(tmpdir(), 'ohos-printf-general-'));
  work = join(root, 'work');
  const temporary = join(root, 'temporary');
  await mkdir(work); await mkdir(temporary);
  runtime = new VirtualSubprocessRuntime({ workspaceRoots: [work], temporaryRoot: temporary });
});
after(async () => {
  try { await runtime?.dispose(); }
  finally { await rm(root, { recursive: true, force: true }); }
});

// %g trims fractional zeros only; integer and exponent zeros carry value.
for (const [label, command, expected] of [
  ['integer zeros', "printf '%g|%G\\n' 100000 100000", '100000|100000\n'],
  ['positive exponent zeros', "printf '%g|%G\\n' 1e10 1e10", '1e+10|1E+10\n'],
  ['negative exponent zeros', "printf '%g|%G\\n' 1e-10 1e-10", '1e-10|1E-10\n'],
  ['fractional and alternate form control', "printf '%g|%G|%#g|%#G\\n' 1.23 1.23 1.23 1.23", '1.23|1.23|1.23000|1.23000\n'],
]) {
  test(`printf general trailing zeros: ${label}`, async t => {
    const handle = runtime.spawn({ argv: ['bash', '-c', command], cwd: work, graceMs: 200,
      stdio: { stdin: 'ignore', stdout: { maxBytes: 4096 }, stderr: { maxBytes: 4096 } } });
    const outcome = await handle.done;
    const stdout = handle.collected.stdout.readFrom(0).text;
    const stderr = handle.collected.stderr.readFrom(0).text;
    t.diagnostic(JSON.stringify({ command, outcome, stdout, stderr }));
    assert.ok(await handle.waitForExit());
    assert.deepEqual(outcome, { exitCode: 0, signal: null });
    assert.equal(stderr, '');
    assert.equal(stdout, expected);
  });
}
