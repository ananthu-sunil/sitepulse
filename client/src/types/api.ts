/**
 * Response shapes of the SitePulse API (server/src). Dates arrive as ISO 8601 strings.
 *
 * Keep in step with:
 *   - backend/src/db/monitored-targets.ts  (MonitoredTarget)
 *   - backend/src/db/scans.ts              (Scan)
 *   - backend/src/health/health.ts         (HealthSummary)
 *   - server/src/targets/routes.ts         (error bodies)
 */

/** GET /targets, GET /targets/:id, POST /targets, PATCH /targets/:id */
export type MonitoredTarget = {
  id: number;
  url: string;
  /** false = paused: the worker does not scan it. */
  active: boolean;
  createdAt: string;
  updatedAt: string;
};

/**
 * Why a scan could not get an HTTP response. The worker stores "timeout", "network_error" and
 * "unsafe_target" today; any other string is shown as-is.
 */
export type ScanError = "timeout" | "network_error" | "unsafe_target" | (string & {});

/** GET /targets/:id/scans?limit=1..100, newest first. */
export type Scan = {
  id: number;
  targetId: number;
  /** null when no HTTP response was received (see error). */
  statusCode: number | null;
  responseTimeMs: number;
  /** true when the website answered with a 2xx status. */
  available: boolean;
  error?: ScanError;
  scannedAt: string;
};

export type HealthStatus = "up" | "down" | "unknown";

/** GET /targets/:id/status: computed by the server over the last 24 hours. */
export type HealthSummary = {
  /** From the most recent scan. "unknown" = never scanned. */
  status: HealthStatus;
  /** Share of available scans in the last 24 h, 0-100. null without scans in that window. */
  uptimePercentage: number | null;
  /** Mean response time of the available scans in the last 24 h. */
  averageResponseTimeMs: number | null;
  /** Unavailable scans in a row, counted from the newest one (within 24 h). */
  consecutiveFailures: number;
};

/** GET /ready */
export type ReadinessResponse = { status: "ready" | "not_ready" };

/** Error body of every 4xx/5xx response. `details` are zod issues on 400 validation errors. */
export type ApiErrorBody = {
  error?: string;
  status?: string;
  details?: { message?: string; path?: (string | number)[] }[];
};
