import { Counter, Gauge, Histogram, type Registry } from "@prometheus-io/client";
import { createWorkerRegistry } from "./registry.js";

/**
 * The only two values the `outcome` label can have (this keeps the metric's cardinality fixed).
 *
 *  - success: the scan ran and its result was recorded in the database. The monitored website
 *             may well have been DOWN; that is a successful scan with a "down" result, which
 *             the API reports. It is not a worker failure.
 *  - failure: the scan itself did not complete: performScan() threw (database error, target
 *             deleted or deactivated between listing and scanning, ...).
 */
export type ScanOutcome = "success" | "failure";

export const SCAN_OUTCOMES: readonly ScanOutcome[] = ["success", "failure"];

/**
 * Scan duration buckets in seconds. A scan is a website request (the scanner times out after
 * 5 s) plus two short database queries, so most scans are well under a second.
 */
export const SCAN_DURATION_BUCKETS = [0.05, 0.1, 0.25, 0.5, 1, 2.5, 5, 10];

export type WorkerMetricsOptions = {
  /** Registry to register on. Default: a new registry with the default Node.js collectors. */
  registry?: Registry;
  /** Wall clock in milliseconds since the Unix epoch. Injected by tests; default Date.now. */
  now?: () => number;
};

export type WorkerMetrics = {
  registry: Registry;
  /** Records one completed scan. Call exactly once per scan. */
  recordScan(outcome: ScanOutcome, durationSeconds: number): void;
  /** Records "the worker process is alive right now". */
  recordHeartbeat(): void;
};

/**
 * Creates the worker's scan and heartbeat metrics:
 *
 *  - sitepulse_scans_total{outcome}                                counter
 *  - sitepulse_scan_duration_seconds                               histogram
 *  - sitepulse_worker_last_scan_timestamp_seconds                  gauge (0 until the first scan)
 *  - sitepulse_worker_last_successful_scan_timestamp_seconds       gauge (0 until the first success)
 *  - sitepulse_worker_last_heartbeat_timestamp_seconds             gauge
 *
 * All timestamps are Unix time in seconds, all durations are in seconds.
 */
export function createWorkerMetrics(options: WorkerMetricsOptions = {}): WorkerMetrics {
  const registry = options.registry ?? createWorkerRegistry();
  const now = options.now ?? Date.now;
  const registers = [registry];

  const scansTotal = new Counter({
    name: "sitepulse_scans_total",
    help: "Total number of completed scans by outcome (success: recorded, failure: scan did not complete).",
    labelNames: ["outcome"] as const,
    registers,
  });

  const scanDuration = new Histogram({
    name: "sitepulse_scan_duration_seconds",
    help: "Duration of a scan in seconds, for both outcomes.",
    buckets: SCAN_DURATION_BUCKETS,
    registers,
  });

  const lastScan = new Gauge({
    name: "sitepulse_worker_last_scan_timestamp_seconds",
    help: "Unix timestamp in seconds of the most recently completed scan, whatever its outcome.",
    registers,
  });

  const lastSuccessfulScan = new Gauge({
    name: "sitepulse_worker_last_successful_scan_timestamp_seconds",
    help: "Unix timestamp in seconds of the most recent successful scan.",
    registers,
  });

  const lastHeartbeat = new Gauge({
    name: "sitepulse_worker_last_heartbeat_timestamp_seconds",
    help: "Unix timestamp in seconds of the worker's latest heartbeat (updated while idle too).",
    registers,
  });

  // Create both outcome series now, so rate() and increase() work from the first scrape on.
  for (const outcome of SCAN_OUTCOMES) {
    scansTotal.inc({ outcome }, 0);
  }

  const seconds = (): number => now() / 1000;

  return {
    registry,

    recordScan(outcome, durationSeconds) {
      // Runtime guard for the cardinality promise: TypeScript callers cannot get here with
      // another value, but a bad cast must not create an unbounded label.
      if (!SCAN_OUTCOMES.includes(outcome)) {
        throw new TypeError(`Invalid scan outcome: ${String(outcome)}`);
      }

      if (!Number.isFinite(durationSeconds)) {
        throw new TypeError(`Invalid scan duration: ${String(durationSeconds)}`);
      }

      scansTotal.inc({ outcome });
      scanDuration.observe(Math.max(0, durationSeconds));

      const completedAt = seconds();

      lastScan.set(completedAt);

      if (outcome === "success") {
        lastSuccessfulScan.set(completedAt);
      }
    },

    recordHeartbeat() {
      lastHeartbeat.set(seconds());
    },
  };
}
