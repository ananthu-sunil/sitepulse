import request from "supertest";
import { afterAll, describe, expect, it, vi } from "vitest";
import { createApp } from "../app.js";
import { testPool } from "../db/test-database.js";
import { labelValues, parseExposition, sampleValue } from "../test/exposition.js";
import { createServerMetrics } from "./index.js";

afterAll(async () => {
  await testPool.end();
});

async function scrape(app: ReturnType<typeof createApp>) {
  const response = await request(app).get("/metrics");

  return { response, exposition: parseExposition(response.text) };
}

describe("GET /metrics", () => {
  it("returns Prometheus exposition text with the correct content type", async () => {
    const app = createApp(testPool);
    const { response, exposition } = await scrape(app);

    expect(response.status).toBe(200);
    expect(response.headers["content-type"]).toBe("text/plain; version=0.0.4; charset=utf-8");
    // parseExposition() throws on anything a Prometheus server would reject.
    expect(exposition.types.get("sitepulse_http_requests_total")).toBe("counter");
    expect(exposition.types.get("sitepulse_http_request_duration_seconds")).toBe("histogram");
    expect(exposition.types.get("sitepulse_http_requests_in_progress")).toBe("gauge");
  });

  it("includes the default Node.js process metrics", async () => {
    const { exposition } = await scrape(createApp(testPool));

    for (const name of [
      "process_cpu_seconds_total",
      "process_resident_memory_bytes",
      "process_start_time_seconds",
      "nodejs_eventloop_lag_seconds",
      "nodejs_heap_size_used_bytes",
      "nodejs_version_info",
    ]) {
      expect(exposition.types.has(name), `${name} should be exposed`).toBe(true);
    }

    expect(sampleValue(exposition, "process_resident_memory_bytes")).toBeGreaterThan(0);
  });

  it("does not count its own scrapes", async () => {
    const app = createApp(testPool);

    await request(app).get("/metrics");
    await request(app).get("/metrics");
    const { exposition } = await scrape(app);

    expect(labelValues(exposition, "sitepulse_http_requests_total", "route")).toEqual([]);
    expect(sampleValue(exposition, "sitepulse_http_requests_in_progress")).toBe(0);
    expect(exposition.samples.some((sample) => sample.labels.route === "/metrics")).toBe(false);
  });

  it("returns 500 with a fixed message when collection fails, and keeps working afterwards", async () => {
    const metrics = createServerMetrics();
    const app = createApp(testPool, { metrics });
    const errorLog = vi.spyOn(console, "error").mockImplementation(() => {});

    vi.spyOn(metrics.registry, "metrics").mockRejectedValueOnce(new Error("secret internals"));

    const failed = await request(app).get("/metrics");

    expect(failed.status).toBe(500);
    expect(failed.text).toBe("Failed to collect metrics\n");
    expect(failed.text).not.toContain("secret internals");
    expect(errorLog).toHaveBeenCalled();

    const recovered = await request(app).get("/metrics");

    expect(recovered.status).toBe(200);
    errorLog.mockRestore();
  });

  it("does not expose credentials or configuration", async () => {
    const { response } = await scrape(createApp(testPool));
    const text = response.text;

    for (const secret of [process.env.DATABASE_TEST_URL, process.env.DATABASE_URL, process.env.POSTGRES_PASSWORD]) {
      if (secret) {
        expect(text).not.toContain(secret);
      }
    }

    expect(text).not.toMatch(/postgres(ql)?:\/\//i);
  });
});

describe("HTTP metrics on the real app", () => {
  it("counts completed requests and records their duration", async () => {
    const app = createApp(testPool);

    await request(app).get("/health");
    await request(app).get("/health");
    await request(app).get("/ready");

    const { exposition } = await scrape(app);
    const health = { method: "GET", route: "/health", status_code: "200" };

    expect(sampleValue(exposition, "sitepulse_http_requests_total", health)).toBe(2);
    expect(sampleValue(exposition, "sitepulse_http_requests_total", { ...health, route: "/ready" })).toBe(1);
    expect(sampleValue(exposition, "sitepulse_http_request_duration_seconds_count", health)).toBe(2);
    expect(sampleValue(exposition, "sitepulse_http_request_duration_seconds_sum", health)).toBeGreaterThanOrEqual(0);
    expect(sampleValue(exposition, "sitepulse_http_request_duration_seconds_bucket", { ...health, le: "5" })).toBe(2);
    expect(sampleValue(exposition, "sitepulse_http_requests_in_progress")).toBe(0);
  });

  it("measures failed requests too (503 from /ready when the database is down)", async () => {
    const failingDb = {
      query: async () => {
        throw new Error("Database unavailable");
      },
    } as unknown as typeof testPool;
    const errorLog = vi.spyOn(console, "error").mockImplementation(() => {});
    const app = createApp(failingDb);

    const response = await request(app).get("/ready");
    const { exposition } = await scrape(app);
    const labels = { method: "GET", route: "/ready", status_code: "503" };

    errorLog.mockRestore();

    expect(response.status).toBe(503);
    expect(sampleValue(exposition, "sitepulse_http_requests_total", labels)).toBe(1);
    expect(sampleValue(exposition, "sitepulse_http_request_duration_seconds_count", labels)).toBe(1);
    expect(sampleValue(exposition, "sitepulse_http_requests_in_progress")).toBe(0);
  });

  it("labels routes with templates, never with raw IDs, query strings or unknown URLs", async () => {
    const app = createApp(testPool);

    await request(app).get("/targets");
    await request(app).get("/targets?limit=5&secret=abc");
    await request(app).get("/targets/123");
    await request(app).get("/targets/456/scans");
    await request(app).get("/targets/789/scans?limit=1");
    await request(app).get("/targets/987654/status");
    await request(app).patch("/targets/42").send({ active: false });
    await request(app).get("/no/such/path/1234");
    await request(app).get("/targets/1/2/3");

    const { exposition } = await scrape(app);
    const routes = labelValues(exposition, "sitepulse_http_requests_total", "route");

    expect(routes).toEqual([
      "/targets",
      "/targets/:id",
      "/targets/:id/scans",
      "/targets/:id/status",
      "unmatched",
    ]);

    const everyLabelValue = exposition.samples.flatMap((sample) => Object.values(sample.labels));

    for (const raw of ["123", "456", "789", "987654", "1234", "limit", "secret", "abc"]) {
      expect(everyLabelValue.some((value) => value.includes(raw)), `label values must not contain "${raw}"`).toBe(false);
    }

    expect(
      sampleValue(exposition, "sitepulse_http_requests_total", {
        method: "GET",
        route: "/targets",
        status_code: "200",
      }),
    ).toBe(2);
    expect(
      sampleValue(exposition, "sitepulse_http_requests_total", {
        method: "GET",
        route: "unmatched",
        status_code: "404",
      }),
    ).toBe(2);
  });

  it("keeps the method label bounded", async () => {
    const app = createApp(testPool);

    await request(app).get("/health");
    await request(app).post("/health");
    await request(app).options("/health");

    const { exposition } = await scrape(app);
    const methods = labelValues(exposition, "sitepulse_http_requests_total", "method");

    expect(methods.every((method) => ["GET", "POST", "PATCH", "HEAD", "OPTIONS", "PUT", "DELETE", "OTHER"].includes(method))).toBe(true);
  });
});

describe("registries", () => {
  it("can be created many times without duplicate-registration errors", () => {
    expect(() => {
      for (let i = 0; i < 5; i++) {
        createApp(testPool);
        createServerMetrics();
      }
    }).not.toThrow();
  });

  it("are independent: one app's traffic does not appear in another's metrics", async () => {
    const first = createApp(testPool);
    const second = createApp(testPool);

    await request(first).get("/health");

    const { exposition } = await scrape(second);

    expect(labelValues(exposition, "sitepulse_http_requests_total", "route")).toEqual([]);
  });

  it("can be created without the default collectors", async () => {
    const metrics = createServerMetrics({ collectDefaults: false });
    const text = await metrics.registry.metrics();

    expect(text).not.toContain("process_cpu_seconds_total");
    expect(text).toContain("sitepulse_http_requests_total");
  });
});
