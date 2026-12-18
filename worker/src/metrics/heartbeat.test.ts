import { afterEach, describe, expect, it, vi } from "vitest";
import { parseExposition, sampleValue } from "../test/exposition.js";
import { DEFAULT_HEARTBEAT_INTERVAL_MS, startHeartbeat } from "./heartbeat.js";
import { createWorkerRegistry } from "./registry.js";
import { createWorkerMetrics } from "./worker-metrics.js";

const HEARTBEAT = "sitepulse_worker_last_heartbeat_timestamp_seconds";

afterEach(() => {
  vi.useRealTimers();
});

function createFixture() {
  // Date.now is faked by vi.useFakeTimers(), so the metrics' default clock follows fake time.
  const metrics = createWorkerMetrics({ registry: createWorkerRegistry({ collectDefaults: false }) });

  return {
    metrics,
    read: async () => parseExposition(await metrics.registry.metrics()),
  };
}

describe("startHeartbeat", () => {
  it("records a heartbeat immediately", async () => {
    vi.useFakeTimers();
    vi.setSystemTime(new Date("2026-12-14T10:00:00Z"));
    const { metrics, read } = createFixture();

    startHeartbeat(metrics, 1000);

    expect(sampleValue(await read(), HEARTBEAT)).toBe(Date.parse("2026-12-14T10:00:00Z") / 1000);
  });

  it("keeps updating on every interval", async () => {
    vi.useFakeTimers();
    vi.setSystemTime(new Date("2026-12-14T10:00:00Z"));
    const { metrics, read } = createFixture();
    const start = Date.parse("2026-12-14T10:00:00Z") / 1000;

    startHeartbeat(metrics, 1000);
    await vi.advanceTimersByTimeAsync(1000);
    expect(sampleValue(await read(), HEARTBEAT)).toBe(start + 1);

    await vi.advanceTimersByTimeAsync(3000);
    expect(sampleValue(await read(), HEARTBEAT)).toBe(start + 4);
  });

  it("keeps updating while idle: no scans happen, the scan metrics do not move", async () => {
    vi.useFakeTimers();
    vi.setSystemTime(new Date("2026-12-14T10:00:00Z"));
    const { metrics, read } = createFixture();
    const start = Date.parse("2026-12-14T10:00:00Z") / 1000;

    startHeartbeat(metrics);
    await vi.advanceTimersByTimeAsync(60_000);

    const exposition = await read();

    expect(sampleValue(exposition, HEARTBEAT)).toBe(start + 60);
    expect(sampleValue(exposition, "sitepulse_worker_last_scan_timestamp_seconds")).toBe(0);
    expect(sampleValue(exposition, "sitepulse_worker_last_successful_scan_timestamp_seconds")).toBe(0);
    expect(sampleValue(exposition, "sitepulse_scans_total", { outcome: "success" })).toBe(0);
  });

  it("defaults to a 5 second interval", async () => {
    expect(DEFAULT_HEARTBEAT_INTERVAL_MS).toBe(5000);

    vi.useFakeTimers();
    vi.setSystemTime(new Date("2026-12-14T10:00:00Z"));
    const { metrics, read } = createFixture();
    const start = Date.parse("2026-12-14T10:00:00Z") / 1000;

    startHeartbeat(metrics);
    await vi.advanceTimersByTimeAsync(4999);
    expect(sampleValue(await read(), HEARTBEAT)).toBe(start);

    await vi.advanceTimersByTimeAsync(1);
    expect(sampleValue(await read(), HEARTBEAT)).toBe(start + 5);
  });

  it("stop() clears the timer and the heartbeat stops updating", async () => {
    vi.useFakeTimers();
    vi.setSystemTime(new Date("2026-12-14T10:00:00Z"));
    const { metrics, read } = createFixture();
    const start = Date.parse("2026-12-14T10:00:00Z") / 1000;

    const heartbeat = startHeartbeat(metrics, 1000);

    expect(vi.getTimerCount()).toBe(1);

    heartbeat.stop();

    expect(vi.getTimerCount()).toBe(0);

    await vi.advanceTimersByTimeAsync(10_000);
    expect(sampleValue(await read(), HEARTBEAT)).toBe(start);
  });

  it("stop() can be called more than once", () => {
    vi.useFakeTimers();
    const { metrics } = createFixture();
    const heartbeat = startHeartbeat(metrics, 1000);

    heartbeat.stop();

    expect(() => heartbeat.stop()).not.toThrow();
  });

  it("does not keep the process alive (the timer is unref'd)", () => {
    const { metrics } = createFixture();
    const unref = vi.spyOn(globalThis, "setInterval");
    const heartbeat = startHeartbeat(metrics, 1000);

    const timer = unref.mock.results[0]?.value as NodeJS.Timeout;

    expect(timer.hasRef()).toBe(false);

    heartbeat.stop();
    unref.mockRestore();
  });

  it.each([0, -1, Number.NaN, Number.POSITIVE_INFINITY])("rejects the invalid interval %s", (interval) => {
    const { metrics } = createFixture();

    expect(() => startHeartbeat(metrics, interval)).toThrow(RangeError);
  });
});
