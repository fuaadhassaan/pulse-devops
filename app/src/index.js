// Process entrypoint: load config, start the server, handle signals.
import { loadConfig } from './config.js';
import { createLogger } from './logger.js';
import { createApp } from './server.js';

let config;
try {
  config = loadConfig();
} catch (err) {
  process.stderr.write(`${JSON.stringify({ ts: new Date().toISOString(), level: 'error', msg: 'invalid configuration', error: err.message })}\n`);
  process.exit(78); // EX_CONFIG
}

const logger = createLogger({
  level: config.logLevel,
  base: { service: 'pulse', env: config.environment, version: config.version },
});

const { server, shutdown } = createApp({ config, logger });

server.listen(config.port, config.host, () => {
  logger.info('server started', { port: server.address().port, log_level: config.logLevel });
});

for (const signal of ['SIGTERM', 'SIGINT']) {
  process.once(signal, async () => {
    await shutdown(signal);
    process.exit(0);
  });
}

process.on('unhandledRejection', (reason) => {
  logger.error('unhandled promise rejection', { err: reason instanceof Error ? reason : new Error(String(reason)) });
});
