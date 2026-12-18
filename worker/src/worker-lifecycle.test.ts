import { spawn, spawnSync } from "node:child_process";
import net from "node:net";
import path from "node:path";
import { describe, expect, it } from "vitest";
import { parseExposition, sampleValue } from "./test/exposition.js";

const workerPath = path.resolve(import.meta.dirname, "worker.ts");
const workerRoot = path.resolve(import.meta.dirname, "..");

function freePort(): Promise<number> {
  return new Promise((resolve, reject) => {
    const server = net.createServer();

    server.on("error", reject);
    server.listen(0, "127.0.0.1", () => {
      const { port } = server.address() as net.AddressInfo;

      server.close(() => resolve(port));
    });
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

async function waitFor(condition: () => boolean, what: string, timeoutMs = 20_000) {
  const deadline = Date.now() + timeoutMs;

  while (!condition()) {
    if (Date.now() > deadline) throw new Error(`Timed out waiting for ${what}`);

    await new Promise((resolve) => setTimeout(resolve, 50));
  }
}

describe("importing the metrics modules", () => {
  it("starts nothing: no server, no timer, so the process exits by itself", () => {
    const result = spawnSync(
      process.execPath,
      [
        "--import",
        "tsx/esm",
        "--input-type=module",
        "-e",
        'const m = await import("./src/metrics/index.js"); m.createWorkerMetrics(); console.log("imported")',
      ],
      { cwd: workerRoot, encoding: "utf8", timeout: 30_000 },
    );

    // A listening server or a running interval would keep the process alive until the timeout.
    expect(result.error).toBeUndefined();
    expect(result.signal).toBeNull();
    expect(result.status).toBe(0);
    expect(result.stdout).toContain("imported");
    expect(result.stdout).not.toContain("listening");
  }, 40_000);
});

// Signal handlers cannot be exercised on Windows: child.kill("SIGTERM") ends a Windows process
// without running its handlers. The same behaviour is what `docker stop` and Kubernetes use.
describe.skipIf(process.platform === "win32")("worker process lifecycle", () => {
  it("serves metrics while running and shuts down cleanly on SIGTERM", async () => {
    const port = await freePort();
    let output = "";

    const child = spawn(process.execPath, ["--import", "tsx/esm", workerPath], {
      cwd: workerRoot,
      env: {
        PATH: process.env.PATH ?? "",
        NODE_ENV: "production",
        SCAN_INTERVAL_MS: "1000",
        // Nothing listens on port 1: the scan cycle fails and is logged, which is fine here.
        DATABASE_URL: "postgresql://lifecycle_user:lifecycle-s3cret@127.0.0.1:1/app",
        WORKER_METRICS_PORT: String(port),
      },
    });

    child.stdout.on("data", (chunk: Buffer) => (output += chunk.toString()));
    child.stderr.on("data", (chunk: Buffer) => (output += chunk.toString()));

    const exited = new Promise<{ code: number | null; signal: NodeJS.Signals | null }>((resolve) => {
      child.on("exit", (code, signal) => resolve({ code, signal }));
    });

    try {
      await waitFor(() => output.includes(`Worker metrics listening on port ${port}`), "the metrics server");

      const response = await fetch(`http://127.0.0.1:${port}/metrics`);
      const body = await response.text();
      const exposition = parseExposition(body);

      expect(response.status).toBe(200);
      expect(sampleValue(exposition, "sitepulse_worker_last_heartbeat_timestamp_seconds")).toBeGreaterThan(1_700_000_000);
      expect(sampleValue(exposition, "sitepulse_scans_total", { outcome: "success" })).toBe(0);
      expect(body).not.toContain("lifecycle-s3cret");

      child.kill("SIGTERM");

      const { code, signal } = await exited;

      expect(signal).toBeNull();
      expect(code).toBe(0);
      expect(output).toContain("Received SIGTERM. Shutting down worker...");
      expect(output).toContain("SitePulse worker stopped.");
      expect(await canConnect(port)).toBe(false);
    } finally {
      child.kill("SIGKILL");
    }
  }, 40_000);

  it("keeps running without the endpoint when the metrics port is taken", async () => {
    const blocker = net.createServer();

    await new Promise<void>((resolve) => blocker.listen(0, "127.0.0.1", resolve));

    const takenPort = (blocker.address() as net.AddressInfo).port;
    let output = "";

    // The worker binds 0.0.0.0, so an occupied port on 127.0.0.1 can still be shared on some
    // systems. Occupy it on 0.0.0.0 as well to make the conflict certain.
    const wildcardBlocker = net.createServer();
    const wildcardReady = new Promise<boolean>((resolve) => {
      wildcardBlocker.once("error", () => resolve(false));
      wildcardBlocker.listen(takenPort, "0.0.0.0", () => resolve(true));
    });

    const child = spawn(process.execPath, ["--import", "tsx/esm", workerPath], {
      cwd: workerRoot,
      env: {
        PATH: process.env.PATH ?? "",
        NODE_ENV: "production",
        SCAN_INTERVAL_MS: "1000",
        DATABASE_URL: "postgresql://lifecycle_user:lifecycle-s3cret@127.0.0.1:1/app",
        WORKER_METRICS_PORT: String(takenPort),
      },
    });

    child.stdout.on("data", (chunk: Buffer) => (output += chunk.toString()));
    child.stderr.on("data", (chunk: Buffer) => (output += chunk.toString()));

    const exited = new Promise<number | null>((resolve) => child.on("exit", (code) => resolve(code)));

    try {
      await wildcardReady;
      await waitFor(() => output.includes("SitePulse worker starting..."), "the worker to start");

      expect(output).toContain("Worker metrics server could not start");
      // It is still alive and still running scan cycles (which fail here: there is no database).
      await waitFor(() => output.includes("Scheduled task failed"), "a scan cycle");

      child.kill("SIGTERM");

      expect(await exited).toBe(0);
      expect(output).toContain("SitePulse worker stopped.");
    } finally {
      child.kill("SIGKILL");
      await Promise.all([
        new Promise((resolve) => blocker.close(resolve)),
        new Promise((resolve) => wildcardBlocker.close(resolve)),
      ]);
    }
  }, 40_000);
});
