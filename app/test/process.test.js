// End-to-end check of the real entrypoint: starts src/index.js as a child
// process, waits for it to listen, sends SIGTERM and expects a clean exit.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { spawn } from 'node:child_process';
import { fileURLToPath } from 'node:url';

const entry = fileURLToPath(new URL('../src/index.js', import.meta.url));

function waitForLog(child, predicate) {
  return new Promise((resolve, reject) => {
    let buf = '';
    const onData = (d) => {
      buf += d;
      for (const line of buf.split('\n').slice(0, -1)) {
        const entry = JSON.parse(line);
        if (predicate(entry)) { child.stdout.off('data', onData); resolve(entry); return; }
      }
    };
    child.stdout.on('data', onData);
    child.once('exit', (code) => reject(new Error(`exited early with ${code}`)));
  });
}

test('process exits 0 after SIGTERM (graceful shutdown)', { skip: process.platform === 'win32' && 'POSIX signals' }, async () => {
  const child = spawn(process.execPath, [entry], { env: { ...process.env, PORT: '0', HOST: '127.0.0.1' } });
  const started = await waitForLog(child, (e) => e.msg === 'server started');
  assert.equal(started.service, 'pulse');
  const res = await fetch(`http://127.0.0.1:${started.port}/health`);
  assert.equal(res.status, 200);

  const exited = new Promise((resolve) => child.once('exit', (code, signal) => resolve({ code, signal })));
  child.kill('SIGTERM');
  assert.deepEqual(await exited, { code: 0, signal: null });
});

test('process exits 78 on invalid configuration', async () => {
  const child = spawn(process.execPath, [entry], { env: { ...process.env, PORT: 'nope' } });
  const code = await new Promise((resolve) => child.once('exit', resolve));
  assert.equal(code, 78);
});
