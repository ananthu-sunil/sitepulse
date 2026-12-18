import net from "node:net";
import { afterEach, describe, expect, it, vi } from "vitest";
import { parseExposition, sampleValue } from "../test/exposition.js";
import { startWorkerMetrics, type WorkerMetricsRuntime } from "./index.js";
import { createWorkerRegistry } from "./registry.js";
import { createWorkerMetrics } from "./worker-metrics.js";

const runtimes: WorkerMetricsRuntime[] = [];
const blockers: net.Server[] = [];

afterEach(async () => {
  vi.restoreAllMocks();
  vi.useRealTimers();
  await Promise.all(runtimes.splice(0).map((runtime) => runtime.stop()));
  await Promise.all(blockers.splice(0).map((server) => new Promise((resolve) => server.close(resolve))));
});

async function scrape(port: number) {
  const response = await fetch(`http://127.0.0.1:${port}/metrics`);

  return parseExposition(await response.text());
}

function fixtureMetrics() {
  return createWorkerMetrics({ registry: createWorkerRegistry({ collectDefaults: false }) });
}

describe("startWorkerMetrics", () => {
  it("starts the heartbeat and the HTTP endpoint together", async () => {
    const runtime = await startWorkerMetrics({ port: 0, host: "127.0.0.1", metrics: fixtureMetrics() });

    runtimes.push(runtime);

    expect(runtime.port).toBeGreaterThan(0);

    const exposition = await scrape(runtime.port!);

    // The heartbeat is recorded right at startup, before any scan has happened.
    expect(sampleValue(exposition, "sitepulse_worker_last_heartbeat_timestamp_seconds")).toBeGreaterThan(1_700_000_000);
    expect(sampleValue(exposition, "sitepulse_worker_last_scan_timestamp_seconds")).toBe(0);
  });

  it("stop() clears the heartbeat timer and closes the server", async () => {
    vi.useFakeTimers({ toFake: ["setInterval", "clearInterval", "Date"] });

    const runtime = await startWorkerMetrics({ port: 0, host: "127.0.0.1", metrics: fixtureMetrics() });
    const port = runtime.port!;

    expect(vi.getTimerCount()).toBe(1);

    await runtime.stop();

    expect(vi.getTimerCount()).toBe(0);
    await expect(fetch(`http://127.0.0.1:${port}/metrics`)).rejects.toThrow();
  });

  it("stop() is safe to call more than once", async () => {
    const runtime = await startWorkerMetrics({ port: 0, host: "127.0.0.1", metrics: fixtureMetrics() });

    await runtime.stop();

    await expect(runtime.stop()).resolves.toBeUndefined();
  });

  it("keeps the worker running when the port is taken, and logs why", async () => {
    const errorLog = vi.spyOn(console, "error").mockImplementation(() => {});
    const blocker = net.createServer();

    blockers.push(blocker);
    await new Promise<void>((resolve) => blocker.listen(0, "127.0.0.1", resolve));

    const takenPort = (blocker.address() as net.AddressInfo).port;
    const metrics = fixtureMetrics();
    const runtime = await startWorkerMetrics({ port: takenPort, host: "127.0.0.1", metrics });

    runtimes.push(runtime);

    // No throw, no endpoint, but the metrics keep working and the error was logged.
    expect(runtime.port).toBeUndefined();
    expect(errorLog).toHaveBeenCalled();

    metrics.recordScan("success", 0.1);
    expect(sampleValue(parseExposition(await metrics.registry.metrics()), "sitepulse_scans_total", { outcome: "success" })).toBe(1);

    await expect(runtime.stop()).resolves.toBeUndefined();
  });
});
