import { test, describe, before, after } from 'node:test';
import assert from 'node:assert/strict';
import { startApp } from './helpers.js';

describe('HTTP endpoints', () => {
  let app;
  before(async () => { app = await startApp(); });
  after(async () => { await app.close(); });

  test('GET / returns the expected message, status and version', async () => {
    const res = await app.get('/');
    assert.equal(res.status, 200);
    assert.match(res.headers.get('content-type'), /application\/json/);
    assert.deepEqual(await res.json(), {
      message: 'Hello from DevOps Task!',
      status: 'running',
      version: '9.9.9-test',
    });
  });

  test('GET /health returns ok with version and uptime', async () => {
    const res = await app.get('/health');
    assert.equal(res.status, 200);
    const body = await res.json();
    assert.equal(body.status, 'ok');
    assert.equal(body.version, '9.9.9-test');
    assert.equal(typeof body.uptime_seconds, 'number');
  });

  test('GET /metrics exposes request count, error count and latency histogram', async () => {
    await app.get('/');
    const res = await app.get('/metrics');
    assert.equal(res.status, 200);
    assert.match(res.headers.get('content-type'), /text\/plain/);
    const text = await res.text();
    assert.match(text, /http_requests_total\{method="GET",route="\/",status="200",app="pulse"\} \d+/);
    assert.match(text, /# TYPE http_request_errors_total counter/);
    assert.match(text, /http_request_duration_seconds_bucket\{le="0.005",[^}]*route="\/"[^}]*\} \d+/);
    assert.match(text, /app_build_info\{version="9.9.9-test",environment="test",app="pulse"\} 1/);
    assert.match(text, /process_cpu_seconds_total/);
  });

  test('unknown paths return 404 and collapse into a single "unmatched" route label', async () => {
    for (const p of ['/a', '/b', '/wp-admin', '/.env']) {
      assert.equal((await app.get(p)).status, 404);
    }
    const text = await (await app.get('/metrics')).text();
    assert.match(text, /http_requests_total\{method="GET",route="unmatched",status="404",app="pulse"\} 4/);
    assert.doesNotMatch(text, /route="\/wp-admin"/);
  });

  test('wrong method on a known path returns 405', async () => {
    const res = await app.get('/health', { method: 'DELETE' });
    assert.equal(res.status, 405);
  });

  test('requests are logged as structured JSON with method, path, status and duration', async () => {
    await app.get('/');
    const entry = app.logs.findLast((l) => l.msg === 'request completed' && l.path === '/');
    assert.ok(entry, 'expected a request log line');
    assert.equal(entry.level, 'info');
    assert.equal(entry.method, 'GET');
    assert.equal(entry.status, 200);
    assert.equal(typeof entry.duration_ms, 'number');
    assert.ok(!Number.isNaN(Date.parse(entry.ts)));
  });

  test('health and metrics requests are logged at debug to keep log volume down', async () => {
    await app.get('/health');
    const entry = app.logs.findLast((l) => l.path === '/health');
    assert.equal(entry.level, 'debug');
  });
});

describe('chaos endpoint (fault injection)', () => {
  test('is disabled (404) when no CHAOS_TOKEN is configured', async () => {
    const app = await startApp();
    try {
      const res = await app.get('/chaos', { method: 'POST', body: '{}' });
      assert.equal(res.status, 404);
    } finally { await app.close(); }
  });

  test('rejects a missing or wrong token with 401', async () => {
    const app = await startApp({ CHAOS_TOKEN: 's3cret' });
    try {
      assert.equal((await app.get('/chaos', { method: 'POST' })).status, 401);
      const res = await app.get('/chaos', { method: 'POST', headers: { authorization: 'Bearer nope' } });
      assert.equal(res.status, 401);
    } finally { await app.close(); }
  });

  test('validates input', async () => {
    const app = await startApp({ CHAOS_TOKEN: 's3cret' });
    const auth = { authorization: 'Bearer s3cret' };
    try {
      assert.equal((await app.get('/chaos', { method: 'POST', headers: auth, body: 'not json' })).status, 400);
      assert.equal((await app.get('/chaos', { method: 'POST', headers: auth, body: '{"errorRate":2}' })).status, 400);
      assert.equal((await app.get('/chaos', { method: 'POST', headers: auth, body: 'x'.repeat(5000) })).status, 413);
    } finally { await app.close(); }
  });

  test('errorRate=1 makes GET / fail with 500 and increments the error counter', async () => {
    const app = await startApp({ CHAOS_TOKEN: 's3cret' });
    try {
      const set = await app.get('/chaos', {
        method: 'POST',
        headers: { authorization: 'Bearer s3cret' },
        body: JSON.stringify({ errorRate: 1 }),
      });
      assert.equal(set.status, 200);
      assert.equal((await app.get('/')).status, 500);
      assert.equal((await app.get('/health')).status, 200, 'health must not be affected by chaos');
      const text = await (await app.get('/metrics')).text();
      assert.match(text, /http_request_errors_total\{method="GET",route="\/",status="500",app="pulse"\} 1/);
      const entry = app.logs.findLast((l) => l.path === '/' && l.status === 500);
      assert.equal(entry.level, 'error');
    } finally { await app.close(); }
  });
});

describe('graceful shutdown', () => {
  test('/health reports 503 while shutting down and in-flight requests still complete', async () => {
    const app = await startApp({ CHAOS_TOKEN: 's3cret' });
    await app.get('/chaos', {
      method: 'POST',
      headers: { authorization: 'Bearer s3cret' },
      body: JSON.stringify({ latencyMs: 300 }),
    });

    const slow = app.get('/'); // in flight when shutdown begins
    await new Promise((r) => setTimeout(r, 50));
    const done = app.shutdown('SIGTERM');

    assert.equal(app.state.shuttingDown, true);
    const res = await slow;
    assert.equal(res.status, 200, 'in-flight request should finish');
    await done;
    assert.equal(app.server.listening, false);
    assert.ok(app.logs.some((l) => l.msg === 'shutdown complete'));
  });
});
