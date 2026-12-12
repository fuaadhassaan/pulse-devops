// All runtime configuration comes from environment variables (12-factor).
// Invalid values fail fast at startup instead of surfacing as odd behaviour later.
import { readFileSync } from 'node:fs';

const LOG_LEVELS = ['debug', 'info', 'warn', 'error'];

const pkg = JSON.parse(readFileSync(new URL('../package.json', import.meta.url), 'utf8'));

function intFromEnv(env, name, fallback, { min, max }) {
  const raw = env[name];
  if (raw === undefined || raw === '') return fallback;
  const value = Number(raw);
  if (!Number.isInteger(value) || value < min || value > max) {
    throw new Error(`${name} must be an integer between ${min} and ${max}, got "${raw}"`);
  }
  return value;
}

export function loadConfig(env = process.env) {
  const logLevel = (env.LOG_LEVEL || 'info').toLowerCase();
  if (!LOG_LEVELS.includes(logLevel)) {
    throw new Error(`LOG_LEVEL must be one of ${LOG_LEVELS.join(', ')}, got "${env.LOG_LEVEL}"`);
  }

  return Object.freeze({
    port: intFromEnv(env, 'PORT', 8080, { min: 0, max: 65535 }),
    host: env.HOST || '0.0.0.0',
    logLevel,
    environment: env.APP_ENV || 'development',
    // Baked into the image at build time (Dockerfile ARG -> ENV); falls back to package.json.
    version: env.APP_VERSION || pkg.version,
    // How long in-flight requests get to finish after SIGTERM before we force exit.
    shutdownTimeoutMs: intFromEnv(env, 'SHUTDOWN_TIMEOUT_MS', 10000, { min: 0, max: 120000 }),
    // Optional secret. When set, POST /chaos is enabled for fault-injection drills.
    chaosToken: env.CHAOS_TOKEN || '',
  });
}

export { LOG_LEVELS };
