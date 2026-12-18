import type { WorkerMetrics } from "./worker-metrics.js";

/**
 * How often the heartbeat gauge is refreshed. The scan interval defaults to 5 s, and Prometheus
 * scrapes every 15 to 30 s, so a 5 s heartbeat is always fresh at scrape time while costing
 * almost nothing. An alert can then use a threshold of a minute or two.
 */
export const DEFAULT_HEARTBEAT_INTERVAL_MS = 5000;

export type Heartbeat = {
  /** Clears the timer. Safe to call more than once. */
  stop: () => void;
};

/**
 * Starts the worker heartbeat: records one immediately, then one every `intervalMs`.
 *
 * It is a timer of its own, independent of the scan loop, so it keeps ticking when there are
 * no targets and between scans. It proves that the process is running and its event loop is
 * responsive. It does NOT prove that scans are progressing: use the last-scan timestamps for
 * that (a heartbeat that keeps ticking while the scan loop is stuck is exactly the case in
 * which the two differ).
 *
 * The timer is unref()'d, so a forgotten heartbeat can never keep the process alive.
 */
export function startHeartbeat(
  metrics: Pick<WorkerMetrics, "recordHeartbeat">,
  intervalMs: number = DEFAULT_HEARTBEAT_INTERVAL_MS,
): Heartbeat {
  if (!Number.isFinite(intervalMs) || intervalMs <= 0) {
    throw new RangeError("Heartbeat interval must be a positive number of milliseconds");
  }

  metrics.recordHeartbeat();

  let timer: NodeJS.Timeout | undefined = setInterval(() => {
    metrics.recordHeartbeat();
  }, intervalMs);

  timer.unref();

  return {
    stop() {
      if (timer) {
        clearInterval(timer);
        timer = undefined;
      }
    },
  };
}
