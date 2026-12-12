// HTTP server built on node:http. No framework: four routes do not justify one,
// and fewer dependencies means a smaller image and a smaller CVE surface.
import http from 'node:http';
import { timingSafeEqual } from 'node:crypto';
import { createMetrics } from './metrics.js';

const MAX_BODY_BYTES = 1024;

function sendJson(res, status, body, headers = {}) {
  const payload = JSON.stringify(body);
  res.writeHead(status, {
    'content-type': 'application/json; charset=utf-8',
    'content-length': Buffer.byteLength(payload),
    'cache-control': 'no-store',
    'x-content-type-options': 'nosniff',
    ...headers,
  });
  res.end(payload);
}

function tokenMatches(header, expected) {
  if (!expected || typeof header !== 'string' || !header.startsWith('Bearer ')) return false;
  const given = Buffer.from(header.slice('Bearer '.length));
  const want = Buffer.from(expected);
  return given.length === want.length && timingSafeEqual(given, want);
}

function readBody(req) {
  return new Promise((resolve, reject) => {
    let size = 0;
    let tooLarge = false;
    const chunks = [];
    req.on('data', (chunk) => {
      size += chunk.length;
      if (tooLarge) return; // keep draining so the 413 response can still be written
      if (size > MAX_BODY_BYTES) {
        tooLarge = true;
        chunks.length = 0;
        reject(Object.assign(new Error('body too large'), { status: 413 }));
        return;
      }
      chunks.push(chunk);
    });
    req.on('end', () => resolve(Buffer.concat(chunks).toString('utf8')));
    req.on('error', reject);
  });
}

export function createApp({ config, logger }) {
  const metrics = createMetrics({ version: config.version, environment: config.environment });
  const state = {
    shuttingDown: false,
    // Fault injection for drills (see POST /chaos). Off by default.
    chaos: { errorRate: 0, latencyMs: 0 },
  };

  const routes = {
    'GET /': async (req, res) => {
      if (state.chaos.latencyMs > 0) {
        await new Promise((r) => setTimeout(r, state.chaos.latencyMs));
      }
      if (state.chaos.errorRate > 0 && Math.random() < state.chaos.errorRate) {
        throw Object.assign(new Error('injected failure (chaos mode)'), { status: 500, injected: true });
      }
      sendJson(res, 200, {
        message: 'Hello from DevOps Task!',
        status: 'running',
        version: config.version,
      });
    },

    // Liveness and readiness. During shutdown it reports 503 so load balancers
    // and Kubernetes stop routing new traffic here while in-flight requests drain.
    'GET /health': async (req, res) => {
      if (state.shuttingDown) {
        sendJson(res, 503, { status: 'shutting_down' });
        return;
      }
      sendJson(res, 200, {
        status: 'ok',
        version: config.version,
        uptime_seconds: Math.round(process.uptime()),
      });
    },

    'GET /metrics': async (req, res) => {
      const body = await metrics.register.metrics();
      res.writeHead(200, { 'content-type': metrics.register.contentType });
      res.end(body);
    },

    // Token-protected fault injection, used to rehearse the error-spike runbook
    // and to prove the alerts fire. Returns 404 unless CHAOS_TOKEN is configured.
    'POST /chaos': async (req, res) => {
      if (!config.chaosToken) {
        sendJson(res, 404, { error: 'not_found' });
        return;
      }
      if (!tokenMatches(req.headers.authorization, config.chaosToken)) {
        sendJson(res, 401, { error: 'unauthorized' }, { 'www-authenticate': 'Bearer' });
        return;
      }
      let body;
      try {
        body = JSON.parse((await readBody(req)) || '{}');
      } catch (err) {
        if (err.status) throw err;
        sendJson(res, 400, { error: 'invalid_json' });
        return;
      }
      const errorRate = Number(body.errorRate ?? 0);
      const latencyMs = Number(body.latencyMs ?? 0);
      if (!(errorRate >= 0 && errorRate <= 1) || !(latencyMs >= 0 && latencyMs <= 10000)) {
        sendJson(res, 400, { error: 'errorRate must be 0..1 and latencyMs 0..10000' });
        return;
      }
      state.chaos = { errorRate, latencyMs };
      logger.warn('chaos settings changed', { chaos: state.chaos });
      sendJson(res, 200, { chaos: state.chaos });
    },
  };

  const knownPaths = new Set(Object.keys(routes).map((k) => k.split(' ')[1]));

  const server = http.createServer(async (req, res) => {
    const start = process.hrtime.bigint();
    const path = (req.url || '/').split('?')[0];
    const key = `${req.method} ${path}`;
    const handler = routes[key];
    // Bounded label values: unknown paths collapse into one series.
    const route = knownPaths.has(path) ? path : 'unmatched';

    metrics.inFlight.inc();
    res.on('finish', () => {
      metrics.inFlight.dec();
      const seconds = Number(process.hrtime.bigint() - start) / 1e9;
      metrics.observe({ method: req.method, route, status: res.statusCode, seconds });
      // Probe and scrape traffic is high-volume and low-value: log it at debug.
      const noisy = route === '/health' || route === '/metrics';
      const level = res.statusCode >= 500 ? 'error' : res.statusCode >= 400 ? 'warn' : noisy ? 'debug' : 'info';
      logger[level]('request completed', {
        method: req.method,
        path: route,
        status: res.statusCode,
        duration_ms: Math.round(seconds * 1000 * 100) / 100,
        user_agent: req.headers['user-agent'],
      });
    });

    if (state.shuttingDown) res.setHeader('connection', 'close');

    try {
      if (handler) {
        await handler(req, res);
      } else if (knownPaths.has(path)) {
        sendJson(res, 405, { error: 'method_not_allowed' });
      } else {
        sendJson(res, 404, { error: 'not_found' });
      }
    } catch (err) {
      const status = err.status || 500;
      if (status >= 500 && !err.injected) logger.error('unhandled error', { err, path: route });
      if (!res.headersSent) sendJson(res, status, { error: status >= 500 ? 'internal_error' : err.message });
      else res.destroy();
    }
  });

  // Slightly above typical load balancer idle timeouts (ALB: 60s) to avoid 502s on reused connections.
  server.keepAliveTimeout = 65000;
  server.headersTimeout = 66000;

  async function shutdown(signal) {
    if (state.shuttingDown) return;
    state.shuttingDown = true;
    logger.info('shutdown started', { signal, timeout_ms: config.shutdownTimeoutMs });

    const forced = setTimeout(() => {
      logger.warn('shutdown timeout reached, closing remaining connections');
      server.closeAllConnections();
    }, config.shutdownTimeoutMs);
    forced.unref();

    // Stop accepting new connections, let in-flight requests finish, drop idle keep-alives.
    await new Promise((resolve) => {
      server.close(() => resolve());
      server.closeIdleConnections();
    });
    clearTimeout(forced);
    logger.info('shutdown complete');
  }

  return { server, metrics, state, shutdown };
}
