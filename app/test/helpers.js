import { loadConfig } from '../src/config.js';
import { createLogger } from '../src/logger.js';
import { createApp } from '../src/server.js';

// Starts an isolated app instance on an ephemeral port and captures its logs.
export async function startApp(env = {}) {
  const config = loadConfig({ PORT: '0', HOST: '127.0.0.1', LOG_LEVEL: 'debug', APP_ENV: 'test', APP_VERSION: '9.9.9-test', ...env });
  const lines = [];
  const logger = createLogger({ level: config.logLevel, base: { service: 'pulse' }, write: (l) => lines.push(JSON.parse(l)) });
  const app = createApp({ config, logger });
  await new Promise((resolve) => app.server.listen(0, '127.0.0.1', resolve));
  const base = `http://127.0.0.1:${app.server.address().port}`;
  return {
    ...app,
    base,
    logs: lines,
    get: (path, init) => fetch(`${base}${path}`, init),
    async close() {
      if (app.server.listening) await new Promise((r) => app.server.close(r));
    },
  };
}
