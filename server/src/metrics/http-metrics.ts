import type { NextFunction, Request, RequestHandler, Response } from "express";
import { Counter, Gauge, Histogram, type Registry } from "@prometheus-io/client";

/** Request duration buckets in seconds: 50 ms up to 5 s. */
export const HTTP_DURATION_BUCKETS = [0.05, 0.1, 0.25, 0.5, 1, 2, 5];

/** Route label for requests that did not match any route (404s, body-parser errors, ...). */
export const UNMATCHED_ROUTE = "unmatched";

/** Status label for requests where the client went away before the response was finished. */
export const ABORTED_STATUS_CODE = "499";

const HTTP_METHODS = new Set([
  "GET",
  "HEAD",
  "POST",
  "PUT",
  "PATCH",
  "DELETE",
  "OPTIONS",
]);

const labelNames = ["method", "route", "status_code"] as const;

export type HttpMetricsOptions = {
  /** Monotonic clock in seconds. Injected by tests; defaults to process.hrtime. */
  now?: () => number;
};

export type HttpMetrics = {
  requestsTotal: Counter<(typeof labelNames)[number]>;
  requestDuration: Histogram<(typeof labelNames)[number]>;
  requestsInProgress: Gauge;
  /** Express middleware that records the three HTTP metrics. */
  middleware: RequestHandler;
};

/**
 * Keeps the `method` label bounded: anything that is not a standard HTTP method becomes "OTHER".
 */
export function normalizeMethod(method: string): string {
  const upper = method.toUpperCase();
  return HTTP_METHODS.has(upper) ? upper : "OTHER";
}

/**
 * Returns the route TEMPLATE of a request ("/targets/:id/scans"), never the raw URL.
 *
 * Express stores the matched route on req.route and the mount path of the router on
 * req.baseUrl. Together they give the template, for example baseUrl "/targets" +
 * route.path "/:id/scans". The query string is not part of either. A request that matched no
 * route has no req.route and gets the fixed value "unmatched", so a scanner probing random URLs
 * cannot create new label values.
 *
 * Caveat: if a router were ever mounted on a path with a parameter (app.use("/t/:org", ...)),
 * req.baseUrl would contain the real value. No router is mounted that way today.
 */
export function routeLabel(req: Pick<Request, "baseUrl" | "route">): string {
  const routePath: unknown = req.route?.path;

  if (typeof routePath !== "string") {
    return UNMATCHED_ROUTE;
  }

  const full = `${req.baseUrl ?? ""}${routePath}`;
  const trimmed = full.replace(/\/+$/, "");

  return trimmed === "" ? "/" : trimmed;
}

function hrtimeSeconds(): number {
  return Number(process.hrtime.bigint()) / 1e9;
}

/**
 * Creates the HTTP metrics on the given registry.
 *
 *  - sitepulse_http_requests_total              counter, labels method/route/status_code
 *  - sitepulse_http_request_duration_seconds    histogram, same labels
 *  - sitepulse_http_requests_in_progress        gauge, no labels
 */
export function createHttpMetrics(
  registry: Registry,
  options: HttpMetricsOptions = {},
): HttpMetrics {
  const now = options.now ?? hrtimeSeconds;

  const requestsTotal = new Counter({
    name: "sitepulse_http_requests_total",
    help: "Total number of completed HTTP requests.",
    labelNames,
    registers: [registry],
  });

  const requestDuration = new Histogram({
    name: "sitepulse_http_request_duration_seconds",
    help: "Duration of HTTP requests in seconds.",
    labelNames,
    buckets: HTTP_DURATION_BUCKETS,
    registers: [registry],
  });

  const requestsInProgress = new Gauge({
    name: "sitepulse_http_requests_in_progress",
    help: "Number of HTTP requests currently being processed.",
    registers: [registry],
  });

  const middleware: RequestHandler = (
    req: Request,
    res: Response,
    next: NextFunction,
  ) => {
    const startedAt = now();
    let completed = false;

    requestsInProgress.inc();

    // "finish" fires when the response was sent, "close" fires when the connection ends, also
    // when the client disconnects early. Whichever comes first completes the request, once.
    const complete = (aborted: boolean): void => {
      if (completed) {
        return;
      }

      completed = true;
      requestsInProgress.dec();

      // A metrics problem must never take the API down: this runs inside an event handler.
      try {
        const labels = {
          method: normalizeMethod(req.method),
          route: routeLabel(req),
          status_code: aborted ? ABORTED_STATUS_CODE : String(res.statusCode),
        };

        requestsTotal.inc(labels);
        requestDuration.observe(labels, Math.max(0, now() - startedAt));
      } catch (error) {
        console.error("Failed to record HTTP metrics:", error);
      }
    };

    res.once("finish", () => complete(false));
    res.once("close", () => complete(!res.writableFinished));

    next();
  };

  return { requestsTotal, requestDuration, requestsInProgress, middleware };
}
