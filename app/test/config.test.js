import { test } from 'node:test';
import assert from 'node:assert/strict';
import { loadConfig } from '../src/config.js';
import { createLogger } from '../src/logger.js';

test('defaults are applied when env is empty', () => {
  const c = loadConfig({});
  assert.equal(c.port, 8080);
  assert.equal(c.logLevel, 'info');
  assert.equal(c.environment, 'development');
  assert.match(c.version, /^\d+\.\d+\.\d+/);
  assert.equal(c.chaosToken, '');
});

test('values are read from environment variables', () => {
  const c = loadConfig({ PORT: '9000', LOG_LEVEL: 'WARN', APP_ENV: 'production', APP_VERSION: '2.0.0', SHUTDOWN_TIMEOUT_MS: '500' });
  assert.equal(c.port, 9000);
  assert.equal(c.logLevel, 'warn');
  assert.equal(c.environment, 'production');
  assert.equal(c.version, '2.0.0');
  assert.equal(c.shutdownTimeoutMs, 500);
});

test('invalid values fail fast', () => {
  assert.throws(() => loadConfig({ PORT: 'abc' }), /PORT must be an integer/);
  assert.throws(() => loadConfig({ PORT: '70000' }), /PORT must be an integer/);
  assert.throws(() => loadConfig({ LOG_LEVEL: 'verbose' }), /LOG_LEVEL must be one of/);
});

test('logger writes JSON lines and respects the level threshold', () => {
  const out = [];
  const log = createLogger({ level: 'warn', base: { service: 'x' }, write: (l) => out.push(l) });
  log.info('hidden');
  log.error('boom', { err: new Error('bad'), path: '/' });
  assert.equal(out.length, 1);
  assert.ok(out[0].endsWith('\n'));
  const entry = JSON.parse(out[0]);
  assert.equal(entry.level, 'error');
  assert.equal(entry.service, 'x');
  assert.equal(entry.err.message, 'bad');
});
