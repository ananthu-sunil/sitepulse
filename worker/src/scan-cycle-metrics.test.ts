import { beforeEach, describe, expect, it, vi } from "vitest";
import { listActiveMonitoredTargets } from "@sitepulse/backend/db/monitored-targets.js";
import { performScan } from "@sitepulse/backend/scanner/perform-scan.js";
import { createWorkerRegistry } from "./metrics/registry.js";
import { createWorkerMetrics } from "./metrics/worker-metrics.js";
import { parseExposition, sampleValue } from "./test/exposition.js";
import { runScanCycle } from "./scan-cycle.js";

vi.mock("@sitepulse/backend/db/monitored-targets.js", () => ({ listActiveMonitoredTargets: vi.fn() }));
vi.mock("@sitepulse/backend/scanner/perform-scan.js", () => ({ performScan: vi.fn() }));

const mockedList = vi.mocked(listActiveMonitoredTargets);
const mockedPerformScan = vi.mocked(performScan);

function targets(count: number) {
  return Array.from({ length: count }, (_, index) => ({
    id: index + 1,
    url: `https://example.com/${index + 1}`,
    active: true,
    createdAt: new Date(),
    updatedAt: new Date(),
  }));
}

/** A clock that returns the given values in order (milliseconds). */
function sequenceClock(...values: number[]) {
  const queue = [...values];

  return () => {
    const next = queue.shift();

    if (next === undefined) throw new Error("clock exhausted");

    return next;
  };
}

beforeEach(() => {
  vi.clearAllMocks();
  vi.restoreAllMocks();
});

describe("runScanCycle scan observer", () => {
  const db = {} as never;

  it("reports one successful scan per target, with its duration in seconds", async () => {
    mockedList.mockResolvedValue(targets(2));
    mockedPerformScan.mockResolvedValue({} as never);
    const observer = vi.fn();

    // start/end pairs: 0 -> 1500 ms and 2000 -> 2250 ms
    await runScanCycle(db, observer, sequenceClock(0, 1500, 2000, 2250));

    expect(observer).toHaveBeenCalledTimes(2);
    expect(observer).toHaveBeenNthCalledWith(1, "success", 1.5);
    expect(observer).toHaveBeenNthCalledWith(2, "success", 0.25);
  });

  it("reports a failed scan, keeps the existing error handling and continues with the next target", async () => {
    mockedList.mockResolvedValue(targets(2));
    mockedPerformScan.mockRejectedValueOnce(new Error("Scan failed")).mockResolvedValueOnce({} as never);
    const errorLog = vi.spyOn(console, "error").mockImplementation(() => {});
    const observer = vi.fn();

    await runScanCycle(db, observer, sequenceClock(0, 300, 300, 400));

    expect(observer).toHaveBeenNthCalledWith(1, "failure", 0.3);
    expect(observer).toHaveBeenNthCalledWith(2, "success", 0.1);
    expect(mockedPerformScan).toHaveBeenCalledTimes(2);
    expect(errorLog).toHaveBeenCalledWith("Scan failed for target 1:", expect.any(Error));
  });

  it("counts a scan that found the website DOWN as a successful scan", async () => {
    mockedList.mockResolvedValue(targets(1));
    // performScan resolves with the recorded result; "available: false" is data, not an error.
    mockedPerformScan.mockResolvedValue({ available: false, statusCode: 503 } as never);
    const observer = vi.fn();

    await runScanCycle(db, observer, sequenceClock(0, 10));

    expect(observer).toHaveBeenCalledWith("success", 0.01);
  });

  it("does not report anything when there are no active targets", async () => {
    mockedList.mockResolvedValue([]);
    const observer = vi.fn();

    await runScanCycle(db, observer);

    expect(observer).not.toHaveBeenCalled();
  });

  it("keeps scanning when the observer throws", async () => {
    mockedList.mockResolvedValue(targets(2));
    mockedPerformScan.mockResolvedValue({} as never);
    const errorLog = vi.spyOn(console, "error").mockImplementation(() => {});
    const observer = vi.fn().mockImplementationOnce(() => {
      throw new Error("metrics broke");
    });

    await expect(runScanCycle(db, observer, sequenceClock(0, 1, 2, 3))).resolves.toBeUndefined();

    expect(mockedPerformScan).toHaveBeenCalledTimes(2);
    expect(observer).toHaveBeenCalledTimes(2);
    expect(errorLog).toHaveBeenCalledWith("Failed to record scan metrics:", expect.any(Error));
  });

  it("measures real elapsed time with the default clock", async () => {
    mockedList.mockResolvedValue(targets(1));
    mockedPerformScan.mockImplementation(() => new Promise((resolve) => setTimeout(() => resolve({} as never), 30)));
    const observer = vi.fn();

    await runScanCycle(db, observer);

    const [, seconds] = observer.mock.calls[0] as [string, number];

    expect(seconds).toBeGreaterThanOrEqual(0.02);
    expect(seconds).toBeLessThan(2);
  });
});

describe("runScanCycle with the real worker metrics", () => {
  it("records counters, durations and timestamps for a mixed cycle", async () => {
    let wallClockMs = 1_700_000_000_000;
    const metrics = createWorkerMetrics({
      registry: createWorkerRegistry({ collectDefaults: false }),
      now: () => wallClockMs,
    });

    mockedList.mockResolvedValue(targets(3));
    mockedPerformScan
      .mockImplementationOnce(async () => {
        wallClockMs += 1000;
        return {} as never;
      })
      .mockImplementationOnce(async () => {
        wallClockMs += 1000;
        throw new Error("Target not found");
      })
      .mockImplementationOnce(async () => {
        wallClockMs += 1000;
        return {} as never;
      });
    vi.spyOn(console, "error").mockImplementation(() => {});

    await runScanCycle({} as never, metrics.recordScan, sequenceClock(0, 100, 100, 600, 600, 2600));

    const exposition = parseExposition(await metrics.registry.metrics());

    expect(sampleValue(exposition, "sitepulse_scans_total", { outcome: "success" })).toBe(2);
    expect(sampleValue(exposition, "sitepulse_scans_total", { outcome: "failure" })).toBe(1);
    expect(sampleValue(exposition, "sitepulse_scan_duration_seconds_count")).toBe(3);
    expect(sampleValue(exposition, "sitepulse_scan_duration_seconds_sum")).toBeCloseTo(0.1 + 0.5 + 2, 10);
    // The last scan of the cycle succeeded, so both timestamps point at it.
    expect(sampleValue(exposition, "sitepulse_worker_last_scan_timestamp_seconds")).toBe(1_700_000_003);
    expect(sampleValue(exposition, "sitepulse_worker_last_successful_scan_timestamp_seconds")).toBe(1_700_000_003);
  });

  it("a failing last scan moves the last-scan timestamp but not the last-successful one", async () => {
    let wallClockMs = 1_700_000_000_000;
    const metrics = createWorkerMetrics({
      registry: createWorkerRegistry({ collectDefaults: false }),
      now: () => wallClockMs,
    });

    mockedList.mockResolvedValue(targets(2));
    mockedPerformScan
      .mockImplementationOnce(async () => {
        wallClockMs += 1000;
        return {} as never;
      })
      .mockImplementationOnce(async () => {
        wallClockMs += 1000;
        throw new Error("boom");
      });
    vi.spyOn(console, "error").mockImplementation(() => {});

    await runScanCycle({} as never, metrics.recordScan);

    const exposition = parseExposition(await metrics.registry.metrics());

    expect(sampleValue(exposition, "sitepulse_worker_last_scan_timestamp_seconds")).toBe(1_700_000_002);
    expect(sampleValue(exposition, "sitepulse_worker_last_successful_scan_timestamp_seconds")).toBe(1_700_000_001);
  });

  it("does not change the existing behaviour when no observer is given", async () => {
    mockedList.mockResolvedValue(targets(2));
    mockedPerformScan.mockResolvedValue({} as never);

    await runScanCycle({} as never);

    expect(mockedPerformScan).toHaveBeenCalledTimes(2);
  });
});
