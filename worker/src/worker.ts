import { Pool } from "pg";
import { resolveDatabaseUrl } from "@sitepulse/backend/config/database-url.js";
import { runScanCycle } from "./scan-cycle.js";
import { startScheduler } from "./scheduler.js";
import { resolveMetricsPort, startWorkerMetrics } from "./metrics/index.js";

const databaseUrl = resolveDatabaseUrl();
const scanIntervalMs = Number(process.env.SCAN_INTERVAL_MS);

if (!Number.isFinite(scanIntervalMs) || scanIntervalMs <= 0) {throw new Error("SCAN_INTERVAL_MS must be a positive number");}
const metricsPort = resolveMetricsPort();

const pool = new Pool({connectionString: databaseUrl,});

// Metrics endpoint (GET /metrics), heartbeat timer and scan metrics. Started once, here, and only
// after the configuration above has been validated.
const workerMetrics = await startWorkerMetrics({ port: metricsPort });

let scheduler: ReturnType<typeof startScheduler> | undefined;
let shuttingDown = false;

const shutdown = async (signal: string): Promise<void> => {
  if (shuttingDown) {return;}
  shuttingDown = true;
  console.log(`Received ${signal}. Shutting down worker...`);

  // Stop scheduling new scans first. Then, concurrently: let an in-flight scan finish (as before)
  // and shut the metrics down (clear the heartbeat timer, stop accepting scrapes). The two do not
  // wait for each other, so a slow scrape cannot delay the drain.
  scheduler?.stop();
  await Promise.all([scheduler?.done, workerMetrics.stop()]);
  await pool.end();

  console.log("SitePulse worker stopped.");
};

process.once("SIGINT", () => {void shutdown("SIGINT");});
process.once("SIGTERM", () => {void shutdown("SIGTERM");});

console.log("SitePulse worker starting...");

scheduler = startScheduler(
  async () => {
    await runScanCycle(pool, workerMetrics.metrics.recordScan);
    console.log("Scan cycle completed.");
  },
  scanIntervalMs,
);
