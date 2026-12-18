import http from "node:http";
import net from "node:net";
import { afterEach, describe, expect, it, vi } from "vitest";
import { parseExposition, sampleValue } from "../test/exposition.js";
import { DEFAULT_METRICS_PORT, resolveMetricsPort, startMetricsServer, type MetricsServer } from "./metrics-server.js";
import { createWorkerMetrics } from "./worker-metrics.js";

const started: MetricsServer[] = [];

afterEach(async () => {
  vi.restoreAllMocks();
  await Promise.all(started.splice(0).map((server) => server.close()));
});

async function start(registry = createWorkerMetrics().registry) {
  const server = await startMetricsServer({ registry, port: 0, host: "127.0.0.1" });

  started.push(server);

  return server;
}

type Reply = { status: number; headers: http.IncomingHttpHeaders; body: string };

function call(port: number, path: string, method = "GET", agent?: http.Agent): Promise<Reply> {
  return new Promise((resolve, reject) => {
    const req = http.request({ host: "127.0.0.1", port, path, method, agent }, (res) => {
      const chunks: Buffer[] = [];

      res.on("data", (chunk: Buffer) => chunks.push(chunk));
      res.on("end", () => resolve({ status: res.statusCode ?? 0, headers: res.headers, body: Buffer.concat(chunks).toString("utf8") }));
    });

    req.on("error", reject);
    req.end();
  });
}

function canConnect(port: number): Promise<boolean> {
  return new Promise((resolve) => {
    const socket = net.connect({ host: "127.0.0.1", port }, () => {
      socket.destroy();
      resolve(true);
    });

    socket.on("error", () => resolve(false));
  });
}


describe("GET /metrics", () => {
  it("returns valid Prometheus exposition text with the correct content type", async () => {
    const metrics = createWorkerMetrics();
    const server = await start(metrics.registry);

    metrics.recordScan("success", 0.2);
    metrics.recordScan("failure", 0.4);
    metrics.recordHeartbeat();

    const reply = await call(server.port, "/metrics");
    const exposition = parseExposition(reply.body);

    expect(reply.status).toBe(200);
    expect(reply.headers["content-type"]).toBe("text/plain; version=0.0.4; charset=utf-8");
    expect(sampleValue(exposition, "sitepulse_scans_total", { outcome: "success" })).toBe(1);
    expect(sampleValue(exposition, "sitepulse_scans_total", { outcome: "failure" })).toBe(1);
    expect(sampleValue(exposition, "sitepulse_scan_duration_seconds_count")).toBe(2);
    expect(sampleValue(exposition, "sitepulse_worker_last_heartbeat_timestamp_seconds")).toBeGreaterThan(1_700_000_000);
    expect(exposition.types.has("process_cpu_seconds_total")).toBe(true);
    expect(exposition.types.has("nodejs_eventloop_lag_seconds")).toBe(true);
  });

  it("shows new values on every scrape", async () => {
    const metrics = createWorkerMetrics();
    const server = await start(metrics.registry);

    const before = parseExposition((await call(server.port, "/metrics")).body);

    metrics.recordScan("success", 0.1);

    const after = parseExposition((await call(server.port, "/metrics")).body);

    expect(sampleValue(before, "sitepulse_scans_total", { outcome: "success" })).toBe(0);
    expect(sampleValue(after, "sitepulse_scans_total", { outcome: "success" })).toBe(1);
  });

  it("ignores a query string and answers HEAD without a body", async () => {
    const server = await start();

    const withQuery = await call(server.port, "/metrics?name[]=x");
    const head = await call(server.port, "/metrics", "HEAD");

    expect(withQuery.status).toBe(200);
    expect(head.status).toBe(200);
    expect(head.body).toBe("");
  });

  it("answers 404 for other paths and 405 for other methods, exposing nothing", async () => {
    const server = await start();

    expect((await call(server.port, "/")).status).toBe(404);
    expect((await call(server.port, "/health")).status).toBe(404);
    expect((await call(server.port, "/metrics/extra")).status).toBe(404);

    const post = await call(server.port, "/metrics", "POST");

    expect(post.status).toBe(405);
    expect(post.headers.allow).toBe("GET, HEAD");
    expect(post.body).not.toContain("sitepulse_");
  });

  it("answers 500 with a fixed message when collection fails, and keeps serving", async () => {
    const metrics = createWorkerMetrics();
    const errorLog = vi.spyOn(console, "error").mockImplementation(() => {});
    const server = await start(metrics.registry);

    vi.spyOn(metrics.registry, "metrics").mockRejectedValueOnce(new Error("secret internals"));

    const failed = await call(server.port, "/metrics");

    expect(failed.status).toBe(500);
    expect(failed.body).toBe("Failed to collect metrics\n");
    expect(failed.body).not.toContain("secret internals");
    expect(errorLog).toHaveBeenCalled();
    expect((await call(server.port, "/metrics")).status).toBe(200);
  });
});

describe("server lifecycle", () => {
  it("accepts connections once started and refuses them after close()", async () => {
    const server = await startMetricsServer({ registry: createWorkerMetrics().registry, port: 0, host: "127.0.0.1" });

    expect(await canConnect(server.port)).toBe(true);

    await server.close();

    expect(await canConnect(server.port)).toBe(false);
  });

  it("close() is safe to call more than once", async () => {
    const server = await startMetricsServer({ registry: createWorkerMetrics().registry, port: 0, host: "127.0.0.1" });

    await server.close();

    await expect(server.close()).resolves.toBeUndefined();
  });

  it("close() finishes even while a keep-alive connection is idle, and frees the port", async () => {
    const server = await startMetricsServer({ registry: createWorkerMetrics().registry, port: 0, host: "127.0.0.1" });
    const agent = new http.Agent({ keepAlive: true });

    expect((await call(server.port, "/metrics", "GET", agent)).status).toBe(200);

    await server.close();
    agent.destroy();

    const again = await startMetricsServer({ registry: createWorkerMetrics().registry, port: server.port, host: "127.0.0.1" });

    started.push(again);
    expect(again.port).toBe(server.port);
  });

  it("rejects when the port is already in use", async () => {
    const first = await start();

    await expect(
      startMetricsServer({ registry: createWorkerMetrics().registry, port: first.port, host: "127.0.0.1" }),
    ).rejects.toMatchObject({ code: "EADDRINUSE" });
  });
});

describe("resolveMetricsPort", () => {
  it("defaults to 9464", () => {
    expect(DEFAULT_METRICS_PORT).toBe(9464);
    expect(resolveMetricsPort({})).toBe(9464);
    expect(resolveMetricsPort({ WORKER_METRICS_PORT: "" })).toBe(9464);
  });

  it("reads WORKER_METRICS_PORT", () => {
    expect(resolveMetricsPort({ WORKER_METRICS_PORT: "9999" })).toBe(9999);
  });

  it.each(["abc", "0", "-1", "65536", "9464.5", "9464abc"])("rejects %s", (value) => {
    expect(() => resolveMetricsPort({ WORKER_METRICS_PORT: value })).toThrow(
      "WORKER_METRICS_PORT must be an integer between 1 and 65535",
    );
  });
});
