import express from "express";
import type { Pool } from "pg";
import { createTargetRouter } from "./targets/routes.js";
import { createHealthRouter } from "./health/routes.js";
import { createMetricsHandler, createServerMetrics, type ServerMetrics } from "./metrics/index.js";

export type AppOptions = {
  /** Metrics to use. By default every app gets its own, so tests can create many apps. */
  metrics?: ServerMetrics;
};

export function createApp(db: Pool, options: AppOptions = {}) {
  const metrics = options.metrics ?? createServerMetrics();
  const app = express();

  // Registered BEFORE the metrics middleware (and the body parser) on purpose: a Prometheus
  // scrape is not application traffic, so it must not show up in the HTTP metrics.
  app.get("/metrics", createMetricsHandler(metrics.registry));

  app.use(metrics.http.middleware);
  app.use(express.json());
  app.get("/health", (_req, res) => {
    res.json({
      status: "ok",
    });
  });

  app.get("/ready", async (_req, res) => {
    try {
      await db.query("SELECT 1");

      res.status(200).json({
        status: "ready",
      });
    } catch (error) {
      console.error("Readiness check failed:", error);

      res.status(503).json({
        status: "not_ready",
      });
    }
  });

  app.use("/targets", createTargetRouter(db));
  app.use("/targets", createHealthRouter(db));

  return app;
}
