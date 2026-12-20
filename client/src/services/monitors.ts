import { sitepulseApi } from "./sitepulse-api";
import type { HealthSummary, MonitoredTarget, Scan } from "../types/api";

/**
 * What the UI shows for a monitor. Derived only from API data:
 *   paused   the target is deactivated (active = false), so it is not scanned;
 *   pending  active, but the worker has not scanned it yet (health status "unknown");
 *   up/down  the result of the most recent scan;
 *   unknown  its health could not be loaded (the API call failed).
 */
export type MonitorStatus = "up" | "down" | "pending" | "paused" | "unknown";

export function deriveStatus(target: MonitoredTarget, health: HealthSummary | null): MonitorStatus {
  if (!target.active) return "paused";
  if (!health) return "unknown";
  if (health.status === "unknown") return "pending";
  return health.status;
}

export type MonitorSummary = {
  target: MonitoredTarget;
  status: MonitorStatus;
  health: HealthSummary | null;
  /** Newest first. Empty when there are no scans; null when they could not be loaded. */
  recentScans: Scan[] | null;
  latestScan: Scan | null;
  /** Set when the health or scan request of this monitor failed (the others still load). */
  detailError: unknown;
};

/** Scans fetched per monitor for the list and the overview (sparkline, latest result, activity). */
export const SUMMARY_SCAN_LIMIT = 30;
/** Parallel per-monitor requests, so a long list does not flood the API. */
const CONCURRENCY = 6;

export const MONITOR_SUMMARIES_KEY = "monitors:summaries";

/**
 * The API has no aggregate endpoint, so the list is GET /targets followed by GET /targets/:id/status
 * and GET /targets/:id/scans for each monitor (see README, "Missing backend contracts").
 */
export async function loadMonitorSummaries(): Promise<MonitorSummary[]> {
  const targets = await sitepulseApi.listTargets();
  return mapWithConcurrency(targets, CONCURRENCY, loadSummary);
}

export async function loadSummary(target: MonitoredTarget): Promise<MonitorSummary> {
  const [health, scans] = await Promise.allSettled([
    sitepulseApi.getHealth(target.id),
    sitepulseApi.listScans(target.id, SUMMARY_SCAN_LIMIT),
  ]);
  const healthValue = health.status === "fulfilled" ? health.value : null;
  const scansValue = scans.status === "fulfilled" ? scans.value : null;
  const failure = health.status === "rejected" ? health.reason : scans.status === "rejected" ? scans.reason : undefined;
  return {
    target,
    status: deriveStatus(target, healthValue),
    health: healthValue,
    recentScans: scansValue,
    latestScan: scansValue?.[0] ?? null,
    detailError: failure,
  };
}

async function mapWithConcurrency<T, R>(items: T[], limit: number, fn: (item: T) => Promise<R>): Promise<R[]> {
  const results = new Array<R>(items.length);
  let next = 0;
  const workers = Array.from({ length: Math.min(limit, items.length) }, async () => {
    while (next < items.length) {
      const index = next++;
      results[index] = await fn(items[index]);
    }
  });
  await Promise.all(workers);
  return results;
}

export type StatusCounts = Record<MonitorStatus, number> & { total: number };

export function countStatuses(monitors: MonitorSummary[]): StatusCounts {
  const counts: StatusCounts = { total: monitors.length, up: 0, down: 0, pending: 0, paused: 0, unknown: 0 };
  for (const monitor of monitors) counts[monitor.status]++;
  return counts;
}

/** Mean of the monitors' 24 h averages; null when no monitor has one. Not weighted by scan count. */
export function averageResponseTime(monitors: MonitorSummary[]): number | null {
  const values = monitors.map((m) => m.health?.averageResponseTimeMs).filter((v): v is number => typeof v === "number");
  return values.length ? values.reduce((a, b) => a + b, 0) / values.length : null;
}

/** Mean of the monitors' 24 h uptime percentages; null when no monitor has one. */
export function averageUptime(monitors: MonitorSummary[]): number | null {
  const values = monitors.map((m) => m.health?.uptimePercentage).filter((v): v is number => typeof v === "number");
  return values.length ? values.reduce((a, b) => a + b, 0) / values.length : null;
}

export type ActivityItem = { scan: Scan; target: MonitoredTarget };

/** The newest scans across all monitors (only from the scans already loaded per monitor). */
export function recentActivity(monitors: MonitorSummary[], limit: number): ActivityItem[] {
  return monitors
    .flatMap((m) => (m.recentScans ?? []).map((scan) => ({ scan, target: m.target })))
    .sort((a, b) => Date.parse(b.scan.scannedAt) - Date.parse(a.scan.scannedAt) || b.scan.id - a.scan.id)
    .slice(0, limit);
}
