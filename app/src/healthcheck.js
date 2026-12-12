// Used by the Docker HEALTHCHECK. The distroless runtime has no shell or curl,
// so the check is a tiny Node script: exit 0 when /health answers 200, else 1.
const port = process.env.PORT || 8080;

try {
  const res = await fetch(`http://127.0.0.1:${port}/health`, { signal: AbortSignal.timeout(2000) });
  process.exit(res.ok ? 0 : 1);
} catch {
  process.exit(1);
}
