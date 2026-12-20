// Request probe for check-nginx-metrics.sh. Runs inside the server image (Node.js 24, built-in
// fetch) on the same Docker network as the client (nginx) and server containers.
//
// Proves four things:
//   1. The server's own /metrics endpoint still works when called directly (Prometheus path).
//   2. No spelling of /api/metrics reaches it through nginx: nginx itself answers 404.
//   3. Ordinary /api/ routes and the frontend are still served exactly as before.
//   4. Client-side routes survive a refresh, hashed assets are cached, index.html is not, a
//      missing asset is a 404, and the security headers (CSP, nosniff, DENY) are present.

const CLIENT = process.env.CLIENT_URL ?? "http://client";
const SERVER = process.env.SERVER_URL ?? "http://server:3000";

let failures = 0;

function check(ok, message) {
  console.log(`${ok ? "ok  " : "FAIL"} - ${message}`);
  if (!ok) failures++;
}

async function get(url) {
  const response = await fetch(url, { redirect: "manual" });
  return { status: response.status, body: await response.text(), type: response.headers.get("content-type") ?? "" };
}

// nginx's built-in error page; Express never produces it.
const servedByNginx = (body) => body.includes("<center>nginx");

// 1. Direct access (inside the network) keeps working.
const direct = await get(`${SERVER}/metrics`);
check(direct.status === 200, `direct ${SERVER}/metrics answers 200 (got ${direct.status})`);
check(direct.type.startsWith("text/plain; version=0.0.4"), `direct /metrics has the Prometheus content type (${direct.type})`);
for (const name of [
  "sitepulse_http_requests_total",
  "sitepulse_http_request_duration_seconds",
  "sitepulse_http_requests_in_progress",
  "process_cpu_seconds_total",
]) {
  check(direct.body.includes(`# TYPE ${name} `), `direct /metrics exposes ${name}`);
}

// 2. Every way of spelling the path through nginx is refused by nginx itself.
const blocked = [
  "/api/metrics",
  "/api/metrics/",
  "/api/metrics?format=text",
  "/api/metrics/?x=1",
  "/api/METRICS",
  "/api/Metrics/",
  "/api//metrics",
  "/api/%6detrics",
  "/api/metrics%2F",
  "/api/./metrics",
  "/api/x/../metrics",
];

for (const path of blocked) {
  const response = await get(`${CLIENT}${path}`);
  check(
    response.status === 404 && servedByNginx(response.body) && !response.body.includes("sitepulse_"),
    `${path} -> 404 from nginx, no metrics (got ${response.status}${servedByNginx(response.body) ? ", nginx page" : ""})`,
  );
}

// 3. Everything else behaves as before.
const health = await get(`${CLIENT}/api/health`);
check(health.status === 200 && health.body === '{"status":"ok"}', `/api/health -> 200 {"status":"ok"} from the server (got ${health.status} ${health.body.slice(0, 40)})`);

// No database in this test: the server answers, but with its own JSON error. That proves the
// request was proxied to Express, which is all this check is about.
const ready = await get(`${CLIENT}/api/ready`);
check(ready.status === 503 && ready.body.includes("not_ready"), `/api/ready is proxied to the server (got ${ready.status} ${ready.body.slice(0, 40)})`);

const targets = await get(`${CLIENT}/api/targets/1/scans`);
check(targets.type.startsWith("application/json") && !servedByNginx(targets.body), `/api/targets/1/scans is proxied to the server (got ${targets.status}, ${targets.type})`);

// The block is anchored: paths that only start with "metrics" are still proxied.
const near = await get(`${CLIENT}/api/metricsx`);
check(near.status === 404 && !servedByNginx(near.body) && near.body.includes("Cannot GET /metricsx"), `/api/metricsx is still proxied (Express 404) (got ${near.status})`);

const spa = await get(`${CLIENT}/`);
check(spa.status === 200 && spa.body.includes("<title>SitePulse</title>"), `/ serves the frontend (got ${spa.status})`);

const deepLink = await get(`${CLIENT}/targets/1`);
check(deepLink.status === 200 && deepLink.body.includes("<title>SitePulse</title>"), `/targets/1 falls back to the frontend (got ${deepLink.status})`);

// The SPA path "/metrics" (not under /api/) is not proxied at all and stays the frontend.
const spaMetrics = await get(`${CLIENT}/metrics`);
check(spaMetrics.status === 200 && !spaMetrics.body.includes("sitepulse_"), `/metrics on the client is the frontend, not server metrics (got ${spaMetrics.status})`);

// 4. Frontend serving: client-side routes, caching and security headers.
for (const route of ["/monitors", "/monitors/1", "/incidents", "/settings", "/some/unknown/route"]) {
  const page = await get(`${CLIENT}${route}`);
  check(page.status === 200 && page.body.includes('<div id="root">'), `${route} (a refresh on a client-side route) serves the application shell (got ${page.status})`);
}

const shell = await fetch(`${CLIENT}/monitors/1`);
const shellHtml = await shell.text();
const csp = shell.headers.get("content-security-policy") ?? "";
// The exact policy the frontend is built for: styles only from the stylesheet (the components use
// no inline styles; scripts/tests/check-client-csp.sh proves it renders under this policy in a
// real browser), scripts only from the bundle, no inline or eval anything, no framing.
const directives = Object.fromEntries(csp.split(";").map((d) => d.trim()).filter(Boolean).map((d) => {
  const [name, ...values] = d.split(/\s+/);
  return [name, values.join(" ")];
}));
const EXPECTED_CSP = {
  "default-src": "'self'",
  "script-src": "'self'",
  "style-src": "'self'",
  "img-src": "'self' data:",
  "font-src": "'self'",
  "connect-src": "'self'",
  "object-src": "'none'",
  "base-uri": "'self'",
  "form-action": "'self'",
  "frame-ancestors": "'none'",
};
check(JSON.stringify(directives) === JSON.stringify(EXPECTED_CSP),
  `the Content-Security-Policy is exactly the documented policy (got: ${csp})`);
check(!/unsafe-inline|unsafe-eval|unsafe-hashes|style-src-attr|style-src-elem|script-src-attr/.test(csp),
  "the CSP has no 'unsafe-inline', 'unsafe-eval', 'unsafe-hashes' or attribute/element-level exceptions");
check(shell.headers.get("x-content-type-options") === "nosniff" && shell.headers.get("x-frame-options") === "DENY",
  "the shell has X-Content-Type-Options and X-Frame-Options");
check((shell.headers.get("cache-control") ?? "").includes("no-cache"), `the shell is revalidated on every load (Cache-Control: ${shell.headers.get("cache-control")})`);
check(!/<script(?![^>]*\bsrc=)[^>]*>/i.test(shellHtml) && !/<style/i.test(shellHtml), "the shell has no inline scripts or styles (the CSP would block them)");

const asset = shellHtml.match(/src="(\/assets\/[^"]+\.js)"/)?.[1];
check(Boolean(asset), `the shell references a hashed JavaScript bundle (${asset})`);
if (asset) {
  const js = await fetch(`${CLIENT}${asset}`);
  await js.text();
  check(js.status === 200 && (js.headers.get("content-type") ?? "").includes("javascript"), `${asset} is served as JavaScript (got ${js.status} ${js.headers.get("content-type")})`);
  check(/max-age=31536000/.test(js.headers.get("cache-control") ?? ""), `${asset} is cached for a year (Cache-Control: ${js.headers.get("cache-control")})`);
  check(js.headers.get("x-content-type-options") === "nosniff", `${asset} keeps the security headers`);
}

const missing = await get(`${CLIENT}/assets/does-not-exist.js`);
check(missing.status === 404 && !missing.body.includes('<div id="root">'), `a missing asset is a 404, not the application shell (got ${missing.status})`);

const apiHeaders = await fetch(`${CLIENT}/api/health`);
await apiHeaders.text();
check(apiHeaders.headers.get("x-content-type-options") === "nosniff", "proxied API responses also carry the security headers");

console.log(failures === 0 ? "\nAll nginx metrics checks passed." : `\n${failures} check(s) failed.`);
process.exit(failures === 0 ? 0 : 1);
