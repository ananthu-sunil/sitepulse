import { describe, expect, it } from "vitest";
import { averageResponseTime, countStatuses, deriveStatus, recentActivity, type MonitorSummary } from "./monitors";
import { describeScan, formatPercent, formatRelative, safeHref } from "./format";
import { validateMonitorUrl } from "./validation";
import { health, scan, target } from "../test/fixtures";

describe("deriveStatus", () => {
  it("maps API data to the displayed status", () => {
    expect(deriveStatus(target(1, "https://a.test", false), health())).toBe("paused");
    expect(deriveStatus(target(1, "https://a.test"), null)).toBe("unknown");
    expect(deriveStatus(target(1, "https://a.test"), health({ status: "unknown" }))).toBe("pending");
    expect(deriveStatus(target(1, "https://a.test"), health({ status: "down" }))).toBe("down");
    expect(deriveStatus(target(1, "https://a.test"), health())).toBe("up");
  });
});

describe("aggregates", () => {
  const summary = (id: number, status: MonitorSummary["status"], avg: number | null): MonitorSummary => ({
    target: target(id, `https://${id}.test`),
    status,
    health: health({ averageResponseTimeMs: avg }),
    recentScans: [scan(id * 10, id), scan(id * 10 + 1, id)],
    latestScan: null,
    detailError: undefined,
  });

  it("counts statuses and averages only monitors that have data", () => {
    const monitors = [summary(1, "up", 100), summary(2, "down", null), summary(3, "up", 300)];
    expect(countStatuses(monitors)).toMatchObject({ total: 3, up: 2, down: 1, pending: 0 });
    expect(averageResponseTime(monitors)).toBe(200);
    expect(averageResponseTime([])).toBeNull();
  });

  it("merges recent checks newest first", () => {
    const items = recentActivity([summary(1, "up", 1), summary(2, "up", 1)], 3);
    expect(items.map((i) => i.scan.id)).toEqual([10, 11, 20]);
  });
});

describe("validateMonitorUrl", () => {
  it.each([
    ["", "Enter the URL"],
    ["example.com", "must start with http"],
    ["ftp://example.com", "must start with http"],
    ["https://", "not a valid URL"],
  ])("rejects %j", (input, message) => {
    expect(validateMonitorUrl(input)).toContain(message);
  });

  it("accepts http and https URLs", () => {
    expect(validateMonitorUrl(" https://example.com/health ")).toBeNull();
    expect(validateMonitorUrl("http://example.com")).toBeNull();
  });
});

describe("format helpers", () => {
  it("only links http(s) URLs", () => {
    expect(safeHref("javascript:alert(1)")).toBeUndefined();
    expect(safeHref("https://example.com")).toBe("https://example.com/");
  });

  it("describes scan outcomes", () => {
    expect(describeScan(scan(1, 1, { statusCode: 503, available: false }))).toBe("HTTP 503");
    expect(describeScan(scan(1, 1, { statusCode: null, available: false, error: "timeout" }))).toBe("Timed out");
    expect(describeScan(scan(1, 1, { statusCode: null, available: false, error: "unsafe_target" }))).toContain("Blocked");
  });

  it("formats relative times and percentages", () => {
    const now = Date.parse("2026-12-01T10:10:00Z");
    expect(formatRelative("2026-12-01T10:09:30Z", now)).toBe("30s ago");
    expect(formatRelative("2026-12-01T09:10:00Z", now)).toBe("1h ago");
    expect(formatPercent(99.5)).toBe("99.50%");
    expect(formatPercent(null)).toBe("—");
  });
});
