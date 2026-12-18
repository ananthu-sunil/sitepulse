import { describe, expect, it } from "vitest";
import { createWorkerRegistry } from "./registry.js";
import {
  createWorkerMetrics,
  SCAN_DURATION_BUCKETS,
  SCAN_OUTCOMES,
  type ScanOutcome,
} from "./worker-metrics.js";
import { labelValues, parseExposition, sampleValue } from "../test/exposition.js";

/** Metrics on a fake clock (milliseconds since the epoch), without the default collectors. */
function createFixture(startMs = 1_700_000_000_000) {
  let clockMs = startMs;
  const metrics = createWorkerMetrics({
    registry: createWorkerRegistry({ collectDefaults: false }),
    now: () => clockMs,
  });

  return {
    metrics,
    setClock: (ms: number) => {
      clockMs = ms;
    },
    read: async () => parseExposition(await metrics.registry.metrics()),
  };
}

const LAST_SCAN = "sitepulse_worker_last_scan_timestamp_seconds";
const LAST_SUCCESS = "sitepulse_worker_last_successful_scan_timestamp_seconds";
const HEARTBEAT = "sitepulse_worker_last_heartbeat_timestamp_seconds";
const SCANS = "sitepulse_scans_total";
const DURATION = "sitepulse_scan_duration_seconds";

describe("worker metrics definitions", () => {
  it("registers the five documented metrics with the right types", async () => {
    const { read } = createFixture();
    const exposition = await read();

    expect(exposition.types.get(SCANS)).toBe("counter");
    expect(exposition.types.get(DURATION)).toBe("histogram");
    expect(exposition.types.get(LAST_SCAN)).toBe("gauge");
    expect(exposition.types.get(LAST_SUCCESS)).toBe("gauge");
    expect(exposition.types.get(HEARTBEAT)).toBe("gauge");
  });

  it("starts with both outcome series at 0 and the timestamps at 0", async () => {
    const { read } = createFixture();
    const exposition = await read();

    expect(sampleValue(exposition, SCANS, { outcome: "success" })).toBe(0);
    expect(sampleValue(exposition, SCANS, { outcome: "failure" })).toBe(0);
    expect(sampleValue(exposition, `${DURATION}_count`)).toBe(0);
    expect(sampleValue(exposition, LAST_SCAN)).toBe(0);
    expect(sampleValue(exposition, LAST_SUCCESS)).toBe(0);
    expect(sampleValue(exposition, HEARTBEAT)).toBe(0);
  });

  it("uses the documented duration buckets", () => {
    expect(SCAN_DURATION_BUCKETS).toEqual([0.05, 0.1, 0.25, 0.5, 1, 2.5, 5, 10]);
    expect(SCAN_OUTCOMES).toEqual(["success", "failure"]);
  });
});

describe("recordScan", () => {
  it("counts a successful scan under outcome=success only", async () => {
    const { metrics, read } = createFixture();

    metrics.recordScan("success", 0.2);

    const exposition = await read();

    expect(sampleValue(exposition, SCANS, { outcome: "success" })).toBe(1);
    expect(sampleValue(exposition, SCANS, { outcome: "failure" })).toBe(0);
  });

  it("counts a failed scan under outcome=failure only", async () => {
    const { metrics, read } = createFixture();

    metrics.recordScan("failure", 0.2);

    const exposition = await read();

    expect(sampleValue(exposition, SCANS, { outcome: "failure" })).toBe(1);
    expect(sampleValue(exposition, SCANS, { outcome: "success" })).toBe(0);
  });

  it("records the duration of both outcomes in the same histogram", async () => {
    const { metrics, read } = createFixture();

    metrics.recordScan("success", 0.03);
    metrics.recordScan("failure", 0.3);
    metrics.recordScan("success", 12);

    const exposition = await read();

    expect(sampleValue(exposition, `${DURATION}_count`)).toBe(3);
    expect(sampleValue(exposition, `${DURATION}_sum`)).toBeCloseTo(12.33, 10);
    expect(sampleValue(exposition, `${DURATION}_bucket`, { le: "0.05" })).toBe(1);
    expect(sampleValue(exposition, `${DURATION}_bucket`, { le: "0.25" })).toBe(1);
    expect(sampleValue(exposition, `${DURATION}_bucket`, { le: "0.5" })).toBe(2);
    expect(sampleValue(exposition, `${DURATION}_bucket`, { le: "10" })).toBe(2);
    expect(sampleValue(exposition, `${DURATION}_bucket`, { le: "+Inf" })).toBe(3);
  });

  it("updates the last scan timestamp after every scan, whatever the outcome", async () => {
    const { metrics, setClock, read } = createFixture();

    setClock(1_700_000_010_000);
    metrics.recordScan("success", 0.1);
    expect(sampleValue(await read(), LAST_SCAN)).toBe(1_700_000_010);

    setClock(1_700_000_020_500);
    metrics.recordScan("failure", 0.1);
    expect(sampleValue(await read(), LAST_SCAN)).toBe(1_700_000_020.5);
  });

  it("updates the last successful scan timestamp only after successful scans", async () => {
    const { metrics, setClock, read } = createFixture();

    // A failure before any success leaves it at 0.
    setClock(1_700_000_005_000);
    metrics.recordScan("failure", 0.1);
    expect(sampleValue(await read(), LAST_SUCCESS)).toBe(0);

    setClock(1_700_000_010_000);
    metrics.recordScan("success", 0.1);
    expect(sampleValue(await read(), LAST_SUCCESS)).toBe(1_700_000_010);

    // A later failure moves the last-scan time but not the last-success time.
    setClock(1_700_000_020_000);
    metrics.recordScan("failure", 0.1);

    const exposition = await read();

    expect(sampleValue(exposition, LAST_SCAN)).toBe(1_700_000_020);
    expect(sampleValue(exposition, LAST_SUCCESS)).toBe(1_700_000_010);
  });

  it("reports timestamps in Unix seconds, not milliseconds", async () => {
    const { metrics, setClock, read } = createFixture();

    setClock(1_700_000_000_123);
    metrics.recordScan("success", 0.1);

    expect(sampleValue(await read(), LAST_SCAN)).toBeCloseTo(1_700_000_000.123, 6);
  });

  it("clamps a negative duration to 0 and rejects a non-finite one without recording anything", async () => {
    const { metrics, read } = createFixture();

    metrics.recordScan("success", -5);
    expect(sampleValue(await read(), `${DURATION}_sum`)).toBe(0);

    expect(() => metrics.recordScan("success", Number.NaN)).toThrow(TypeError);
    expect(() => metrics.recordScan("success", Number.POSITIVE_INFINITY)).toThrow(TypeError);

    const exposition = await read();

    expect(sampleValue(exposition, `${DURATION}_count`)).toBe(1);
    expect(sampleValue(exposition, SCANS, { outcome: "success" })).toBe(1);
  });

  it("only ever produces the two documented outcome label values", async () => {
    const { metrics, read } = createFixture();

    metrics.recordScan("success", 0.1);
    metrics.recordScan("failure", 0.1);

    expect(() => metrics.recordScan("https://example.com" as ScanOutcome, 0.1)).toThrow(TypeError);
    expect(() => metrics.recordScan("error: ECONNREFUSED" as ScanOutcome, 0.1)).toThrow(TypeError);

    const exposition = await read();

    expect(labelValues(exposition, SCANS, "outcome")).toEqual(["failure", "success"]);
    expect(sampleValue(exposition, `${DURATION}_count`)).toBe(2);
  });
});

describe("recordHeartbeat", () => {
  it("updates only the heartbeat gauge", async () => {
    const { metrics, setClock, read } = createFixture();

    setClock(1_700_000_030_000);
    metrics.recordHeartbeat();

    const exposition = await read();

    expect(sampleValue(exposition, HEARTBEAT)).toBe(1_700_000_030);
    expect(sampleValue(exposition, LAST_SCAN)).toBe(0);
    expect(sampleValue(exposition, LAST_SUCCESS)).toBe(0);
    expect(sampleValue(exposition, SCANS, { outcome: "success" })).toBe(0);
    expect(sampleValue(exposition, `${DURATION}_count`)).toBe(0);
  });

  it("is not changed by scans", async () => {
    const { metrics, setClock, read } = createFixture();

    setClock(1_700_000_030_000);
    metrics.recordHeartbeat();
    setClock(1_700_000_099_000);
    metrics.recordScan("success", 0.1);

    expect(sampleValue(await read(), HEARTBEAT)).toBe(1_700_000_030);
  });
});

describe("registries", () => {
  it("can be created repeatedly without duplicate-registration errors", () => {
    expect(() => {
      for (let i = 0; i < 5; i++) {
        createWorkerMetrics();
        createWorkerMetrics({ registry: createWorkerRegistry({ collectDefaults: false }) });
      }
    }).not.toThrow();
  });

  it("include the default Node.js process metrics by default", async () => {
    const exposition = parseExposition(await createWorkerMetrics().registry.metrics());

    for (const name of [
      "process_cpu_seconds_total",
      "process_resident_memory_bytes",
      "process_start_time_seconds",
      "nodejs_eventloop_lag_seconds",
      "nodejs_heap_size_used_bytes",
    ]) {
      expect(exposition.types.has(name), `${name} should be exposed`).toBe(true);
    }
  });

  it("are independent: one instance's scans do not appear in another's registry", async () => {
    const first = createFixture();
    const second = createFixture();

    first.metrics.recordScan("success", 0.1);

    expect(sampleValue(await second.read(), SCANS, { outcome: "success" })).toBe(0);
  });

  it("do not contain the server's HTTP metrics", async () => {
    const exposition = parseExposition(await createWorkerMetrics().registry.metrics());

    expect([...exposition.types.keys()].some((name) => name.startsWith("sitepulse_http_"))).toBe(false);
  });
});
