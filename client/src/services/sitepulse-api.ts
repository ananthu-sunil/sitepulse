import { apiRequest } from "./api-client";
import type { HealthSummary, MonitoredTarget, ReadinessResponse, Scan } from "../types/api";

/** The scan-history limits enforced by GET /targets/:id/scans. */
export const MAX_SCAN_LIMIT = 100;

/**
 * Typed wrappers around the existing endpoints in server/src. Nothing else is called: there are
 * no DELETE, incident or authentication endpoints (see client/README.md, "Known limitations").
 */
export const sitepulseApi = {
  listTargets: (signal?: AbortSignal) => apiRequest<MonitoredTarget[]>("/targets", { signal }),

  getTarget: (id: number, signal?: AbortSignal) => apiRequest<MonitoredTarget>(`/targets/${id}`, { signal }),

  createTarget: (url: string) => apiRequest<MonitoredTarget>("/targets", { method: "POST", body: { url } }),

  setTargetActive: (id: number, active: boolean) =>
    apiRequest<MonitoredTarget>(`/targets/${id}`, { method: "PATCH", body: { active } }),

  listScans: (id: number, limit: number, signal?: AbortSignal) => {
    const safeLimit = Math.min(Math.max(Math.trunc(limit), 1), MAX_SCAN_LIMIT);
    return apiRequest<Scan[]>(`/targets/${id}/scans?limit=${safeLimit}`, { signal });
  },

  getHealth: (id: number, signal?: AbortSignal) => apiRequest<HealthSummary>(`/targets/${id}/status`, { signal }),

  /** Liveness of the API process (no database). */
  getLiveness: (signal?: AbortSignal) => apiRequest<{ status: string }>("/health", { signal, retries: 0, timeoutMs: 5000 }),

  /** Readiness: the API can reach PostgreSQL. 503 with {status: "not_ready"} otherwise. */
  getReadiness: (signal?: AbortSignal) => apiRequest<ReadinessResponse>("/ready", { signal, retries: 0, timeoutMs: 5000 }),
};
