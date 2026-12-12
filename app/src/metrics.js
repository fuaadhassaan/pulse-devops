// Prometheus metrics. Each app instance gets its own registry so tests stay isolated.
//
// Label cardinality is kept bounded on purpose: `route` is the matched route
// template (or "unmatched"), never the raw URL, so a scanner hitting random paths
// cannot create unbounded time series.
import client from 'prom-client';

export function createMetrics({ version, environment }) {
  const register = new client.Registry();
  register.setDefaultLabels({ app: 'pulse' });
  client.collectDefaultMetrics({ register });

  const info = new client.Gauge({
    name: 'app_build_info',
    help: 'Build information; value is always 1.',
    labelNames: ['version', 'environment'],
    registers: [register],
  });
  info.set({ version, environment }, 1);

  const requests = new client.Counter({
    name: 'http_requests_total',
    help: 'Total HTTP requests handled.',
    labelNames: ['method', 'route', 'status'],
    registers: [register],
  });

  const errors = new client.Counter({
    name: 'http_request_errors_total',
    help: 'HTTP requests that ended in a 5xx response.',
    labelNames: ['method', 'route', 'status'],
    registers: [register],
  });

  const duration = new client.Histogram({
    name: 'http_request_duration_seconds',
    help: 'HTTP request latency in seconds.',
    labelNames: ['method', 'route'],
    // Tuned for a fast JSON service: fine resolution below 100ms, coarse tail up to 5s.
    buckets: [0.005, 0.01, 0.025, 0.05, 0.1, 0.25, 0.5, 1, 2.5, 5],
    registers: [register],
  });

  const inFlight = new client.Gauge({
    name: 'http_requests_in_flight',
    help: 'HTTP requests currently being served.',
    registers: [register],
  });

  return {
    register,
    inFlight,
    observe({ method, route, status, seconds }) {
      const labels = { method, route, status: String(status) };
      requests.inc(labels);
      if (status >= 500) errors.inc(labels);
      duration.observe({ method, route }, seconds);
    },
  };
}
