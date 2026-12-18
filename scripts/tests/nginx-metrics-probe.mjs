// Request probe for check-nginx-metrics.sh. Runs inside the server image (Node.js 24, built-in
// fetch) on the same Docker network as the client (nginx) and server containers.
//
// Proves three things:
//   1. The server's own /metrics endpoint still works when called directly (Prometheus path).
//   2. No spelling of /api/metrics reaches it through nginx: nginx itself answers 404.
//   3. Ordinary /api/ routes and the frontend are still served exactly as before.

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

console.log(failures === 0 ? "\nAll nginx metrics checks passed." : `\n${failures} check(s) failed.`);
process.exit(failures === 0 ? 0 : 1);
