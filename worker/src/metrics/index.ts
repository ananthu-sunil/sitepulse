import { startHeartbeat } from "./heartbeat.js";
import { startMetricsServer, type MetricsServer } from "./metrics-server.js";
import { createWorkerMetrics, type WorkerMetrics } from "./worker-metrics.js";

export { DEFAULT_HEARTBEAT_INTERVAL_MS, startHeartbeat } from "./heartbeat.js";
export { DEFAULT_METRICS_PORT, resolveMetricsPort, startMetricsServer } from "./metrics-server.js";
export { createWorkerRegistry } from "./registry.js";
export { createWorkerMetrics, SCAN_OUTCOMES } from "./worker-metrics.js";
export type { ScanOutcome, WorkerMetrics } from "./worker-metrics.js";

export type WorkerMetricsOptions = {
  port: number;
  host?: string;
  heartbeatIntervalMs?: number;
  /** Use existing metrics instead of creating them. Used by tests. */
  metrics?: WorkerMetrics;
};

export type WorkerMetricsRuntime = {
  metrics: WorkerMetrics;
  /** The port the metrics server listens on, or undefined if it could not start. */
  port: MetricsServer["port"] | undefined;
  /** Clears the heartbeat timer and closes the HTTP server. Safe to call more than once. */
  stop: () => Promise<void>;
};

/**
 * Starts everything the worker needs for metrics: the metrics, the heartbeat timer and the HTTP
 * endpoint. Called once, from the worker's entry point.
 *
 * If the HTTP port cannot be bound, the error is logged and the worker carries on without the
 * endpoint: losing metrics must not stop websites from being monitored. The missing endpoint
 * is visible to Prometheus as a down target.
 */
export async function startWorkerMetrics(options: WorkerMetricsOptions): Promise<WorkerMetricsRuntime> {
  const metrics = options.metrics ?? createWorkerMetrics();
  const heartbeat = startHeartbeat(metrics, options.heartbeatIntervalMs);
  let server: MetricsServer | undefined;

  try {
    server = await startMetricsServer({
      registry: metrics.registry,
      port: options.port,
      host: options.host,
    });

    console.log(`Worker metrics listening on port ${server.port}`);
  } catch (error) {
    console.error("Worker metrics server could not start. Scanning continues without it:", error);
  }

  return {
    metrics,
    port: server?.port,
    async stop() {
      heartbeat.stop();
      await server?.close();
    },
  };
}
