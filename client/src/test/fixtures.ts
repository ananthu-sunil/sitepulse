import { vi } from "vitest";
import type { HealthSummary, MonitoredTarget, Scan } from "../types/api";

/** Test data in the exact shapes the API returns (dates as ISO strings). */
export function target(id: number, url: string, active = true): MonitoredTarget {
  return { id, url, active, createdAt: "2026-12-01T10:00:00.000Z", updatedAt: "2026-12-01T10:00:00.000Z" };
}

export function scan(id: number, targetId: number, overrides: Partial<Scan> = {}): Scan {
  return {
    id,
    targetId,
    statusCode: 200,
    responseTimeMs: 120,
    available: true,
    scannedAt: new Date(Date.now() - id * 5000).toISOString(),
    ...overrides,
  };
}

export function health(overrides: Partial<HealthSummary> = {}): HealthSummary {
  return { status: "up", uptimePercentage: 100, averageResponseTimeMs: 120, consecutiveFailures: 0, ...overrides };
}

type Handler = (url: URL, init: RequestInit) => { status: number; body?: unknown } | Promise<{ status: number; body?: unknown }>;

export type FetchCall = { method: string; path: string; body: unknown };

/**
 * Replaces fetch with a router of handlers keyed by "METHOD /path" (path without /api and
 * without the query string). Unknown requests answer 404, so a test never hits a network.
 */
export function mockApi(routes: Record<string, Handler | { status: number; body?: unknown }>) {
  const calls: FetchCall[] = [];
  const fetchMock = vi.fn(async (input: RequestInfo | URL, init: RequestInit = {}) => {
    const url = new URL(String(input), "http://localhost");
    const method = (init.method ?? "GET").toUpperCase();
    const path = url.pathname.replace(/^\/api/, "");
    const body = typeof init.body === "string" ? JSON.parse(init.body) : undefined;
    calls.push({ method, path: path + url.search, body });
    const route = routes[`${method} ${path}`];
    const result = typeof route === "function" ? await route(url, init) : route ?? { status: 404, body: { error: "Not found" } };
    return new Response(result.body === undefined ? "" : JSON.stringify(result.body), {
      status: result.status,
      headers: { "Content-Type": "application/json" },
    });
  });
  vi.stubGlobal("fetch", fetchMock);
  return { calls, fetchMock };
}
