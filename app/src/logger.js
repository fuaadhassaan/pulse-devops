// Minimal structured logger: one JSON object per line on stdout.
// Deliberately dependency-free; the log shipper (Grafana Alloy / CloudWatch) does the rest.
import { LOG_LEVELS } from './config.js';

export function createLogger({ level = 'info', base = {}, write = (line) => process.stdout.write(line) } = {}) {
  const threshold = LOG_LEVELS.indexOf(level);

  const log = (lvl, msg, fields = {}) => {
    if (LOG_LEVELS.indexOf(lvl) < threshold) return;
    const entry = { ts: new Date().toISOString(), level: lvl, msg, ...base, ...fields };
    if (fields.err instanceof Error) {
      entry.err = { name: fields.err.name, message: fields.err.message, stack: fields.err.stack };
    }
    write(`${JSON.stringify(entry)}\n`);
  };

  return {
    debug: (msg, fields) => log('debug', msg, fields),
    info: (msg, fields) => log('info', msg, fields),
    warn: (msg, fields) => log('warn', msg, fields),
    error: (msg, fields) => log('error', msg, fields),
  };
}
