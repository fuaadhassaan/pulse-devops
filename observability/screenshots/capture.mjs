// Captures each provisioned Grafana dashboard as a PNG (used in the README).
// Run against a live stack:  node observability/screenshots/capture.mjs docs/screenshots
// Needs: npm i --no-save playwright && npx playwright install chromium
import { mkdirSync } from 'node:fs';
import { chromium } from 'playwright';

const outDir = process.argv[2] || 'docs/screenshots';
const base = process.env.GRAFANA_URL || 'http://localhost:3000';
const user = process.env.GRAFANA_ADMIN_USER || 'admin';
const password = process.env.GRAFANA_ADMIN_PASSWORD;
if (!password) throw new Error('GRAFANA_ADMIN_PASSWORD is required');

const pages = [
  { file: 'dashboard-application.png', path: '/d/pulse-app/?orgId=1&from=now-20m&to=now&kiosk', height: 1900 },
  { file: 'dashboard-host.png', path: '/d/pulse-host/?orgId=1&from=now-20m&to=now&kiosk', height: 1500 },
  { file: 'dashboard-containers.png', path: '/d/pulse-containers/?orgId=1&from=now-20m&to=now&kiosk', height: 1400 },
  { file: 'alert-rules.png', path: '/alerting/list?view=list&search=datasource:Prometheus', height: 1100 },
];

mkdirSync(outDir, { recursive: true });
const browser = await chromium.launch();
const context = await browser.newContext({ viewport: { width: 1680, height: 1000 }, colorScheme: 'dark', deviceScaleFactor: 1 });
const page = await context.newPage();

await page.goto(`${base}/login`);
await page.fill('input[name="user"]', user);
await page.fill('input[name="password"]', password);
await page.click('button[type="submit"]');
await page.waitForURL((url) => !url.pathname.startsWith('/login'), { timeout: 30000 });

for (const p of pages) {
  await page.setViewportSize({ width: 1680, height: p.height });
  await page.goto(`${base}${p.path}`, { waitUntil: 'networkidle', timeout: 60000 });
  // Let panels finish their queries and animations.
  await page.waitForTimeout(8000);
  await page.screenshot({ path: `${outDir}/${p.file}`, fullPage: true });
  console.log(`captured ${p.file}`);
}

await browser.close();
