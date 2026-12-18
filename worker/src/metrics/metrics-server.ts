import { createServer, type IncomingMessage, type ServerResponse } from "node:http";
import type { AddressInfo } from "node:net";
import type { Registry } from "@prometheus-io/client";

/** Port the worker's metrics endpoint listens on by default. */
export const DEFAULT_METRICS_PORT = 9464;

/** After close(): how long an in-flight scrape may take before its connection is cut. */
const CLOSE_GRACE_MS = 2000;

export type MetricsServerOptions = {
  registry: Pick<Registry, "metrics" | "contentType">;
  /** Port to listen on. 0 picks a free port (used by tests). */
  port: number;
  /**
   * Interface to bind. Default 0.0.0.0, because Prometheus reaches a Pod over the Pod IP. The
   * port is not published anywhere: it is reachable inside the cluster/network only.
   */
  host?: string;
};

export type MetricsServer = {
  /** The port actually bound. */
  port: number;
  /** Stops accepting connections and resolves when the server is closed. Safe to call twice. */
  close: () => Promise<void>;
};

/**
 * Reads WORKER_METRICS_PORT (default 9464). Throws on an invalid value, like the worker's other
 * settings, so a typo fails at startup instead of silently using another port.
 */
export function resolveMetricsPort(env: NodeJS.ProcessEnv = process.env): number {
  const raw = env.WORKER_METRICS_PORT;

  if (raw === undefined || raw.trim() === "") {
    return DEFAULT_METRICS_PORT;
  }

  const port = Number(raw);

  if (!Number.isInteger(port) || port < 1 || port > 65535) {
    throw new Error("WORKER_METRICS_PORT must be an integer between 1 and 65535");
  }

  return port;
}

function sendText(res: ServerResponse, status: number, body: string, headers: Record<string, string> = {}) {
  res.writeHead(status, {
    "Content-Type": "text/plain; charset=utf-8",
    "Content-Length": Buffer.byteLength(body),
    ...headers,
  });
  res.end(body);
}

async function handle(
  registry: MetricsServerOptions["registry"],
  req: IncomingMessage,
  res: ServerResponse,
): Promise<void> {
  let pathname: string;

  try {
    pathname = new URL(req.url ?? "/", "http://localhost").pathname;
  } catch {
    sendText(res, 400, "Bad Request\n");
    return;
  }

  if (pathname !== "/metrics") {
    sendText(res, 404, "Not Found\n");
    return;
  }

  if (req.method !== "GET" && req.method !== "HEAD") {
    sendText(res, 405, "Method Not Allowed\n", { Allow: "GET, HEAD" });
    return;
  }

  try {
    const body = await registry.metrics();

    res.writeHead(200, {
      "Content-Type": registry.contentType,
      "Content-Length": Buffer.byteLength(body),
    });
    res.end(body);
  } catch (error) {
    // The error is logged here and never sent to the caller.
    console.error("Failed to collect worker metrics:", error);
    sendText(res, 500, "Failed to collect metrics\n");
  }
}

/**
 * Starts the worker's tiny HTTP server: GET /metrics and nothing else. It runs on the worker's
 * event loop but does no scanning work and shares nothing with the scan loop except the metrics
 * registry. Nothing starts at import time: it only listens when this function is called.
 *
 * Rejects if the port cannot be bound (for example EADDRINUSE).
 */
export function startMetricsServer(options: MetricsServerOptions): Promise<MetricsServer> {
  const { registry, port, host = "0.0.0.0" } = options;
  const server = createServer((req, res) => {
    void handle(registry, req, res);
  });

  return new Promise<MetricsServer>((resolve, reject) => {
    server.once("error", reject);

    server.listen(port, host, () => {
      server.off("error", reject);
      // After startup, errors on the listening socket are logged, never thrown.
      server.on("error", (error) => {
        console.error("Worker metrics server error:", error);
      });

      let closing: Promise<void> | undefined;

      resolve({
        port: (server.address() as AddressInfo).port,

        close() {
          closing ??= new Promise<void>((resolveClose) => {
            const forceTimer = setTimeout(() => server.closeAllConnections(), CLOSE_GRACE_MS);

            forceTimer.unref();

            // Stop accepting new connections; idle keep-alive connections are closed at once,
            // a scrape that is in flight gets CLOSE_GRACE_MS to finish.
            server.close(() => {
              clearTimeout(forceTimer);
              resolveClose();
            });
            server.closeIdleConnections();
          });

          return closing;
        },
      });
    });
  });
}
