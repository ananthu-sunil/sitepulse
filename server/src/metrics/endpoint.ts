import type { RequestHandler } from "express";
import type { Registry } from "@prometheus-io/client";

/**
 * GET /metrics handler: renders the registry in the Prometheus text exposition format.
 *
 * If collecting fails, it answers 500 with a fixed message. The error itself is only logged on
 * the server and never sent to the caller. The output contains numbers and bounded label
 * values only: no URLs, no target IDs, no configuration and no credentials.
 */
export function createMetricsHandler(registry: Registry): RequestHandler {
  return async (_req, res) => {
    try {
      const body = await registry.metrics();

      // end() instead of send(): send() rewrites the Content-Type parameters and adds an ETag,
      // and every scrape has a new body. This sends exactly the type @prometheus-io/client defines.
      res.status(200).set("Content-Type", registry.contentType).end(body);
    } catch (error) {
      console.error("Failed to collect metrics:", error);

      res
        .status(500)
        .set("Content-Type", "text/plain; charset=utf-8")
        .send("Failed to collect metrics\n");
    }
  };
}
