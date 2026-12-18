import { EventEmitter } from "node:events";
import type { Request, Response } from "express";
import express from "express";
import request from "supertest";
import { afterEach, describe, expect, it, vi } from "vitest";
import { Registry } from "@prometheus-io/client";
import { parseExposition, sampleValue } from "../test/exposition.js";
import {
  ABORTED_STATUS_CODE,
  createHttpMetrics,
  HTTP_DURATION_BUCKETS,
  normalizeMethod,
  routeLabel,
  UNMATCHED_ROUTE,
} from "./http-metrics.js";

afterEach(() => {
  vi.restoreAllMocks();
});

function createFixture() {
  const registry = new Registry();
  let clock = 100;
  const http = createHttpMetrics(registry, { now: () => clock });

  return {
    registry,
    http,
    advance: (seconds: number) => {
      clock += seconds;
    },
    read: async () => parseExposition(await registry.metrics()),
  };
}

/** A minimal stand-in for an Express request/response pair. */
function fakeExchange(method: string, statusCode: number, route?: string, baseUrl = "") {
  const req = { method, baseUrl, route: route === undefined ? undefined : { path: route } };
  const res = Object.assign(new EventEmitter(), { statusCode, writableFinished: false });

  return { req: req as unknown as Request, res: res as unknown as Response & EventEmitter };
}

function finishResponse(res: EventEmitter & { writableFinished?: boolean }) {
  res.writableFinished = true;
  res.emit("finish");
  res.emit("close");
}

describe("routeLabel", () => {
  it.each([
    ["/health", "", "/health"],
    ["/", "/targets", "/targets"],
    ["/:id", "/targets", "/targets/:id"],
    ["/:id/scans", "/targets", "/targets/:id/scans"],
    ["/:id/status", "/targets", "/targets/:id/status"],
    ["/", "", "/"],
  ])("route %s mounted at %s is labelled %s", (path, baseUrl, expected) => {
    expect(routeLabel({ baseUrl, route: { path } } as unknown as Request)).toBe(expected);
  });

  it.each([
    ["no route", undefined],
    ["a regular-expression route", { path: /^\/x$/ }],
    ["an array route", { path: ["/a", "/b"] }],
  ])("returns the fixed 'unmatched' value for %s", (_name, route) => {
    expect(routeLabel({ baseUrl: "/targets", route } as unknown as Request)).toBe(UNMATCHED_ROUTE);
  });
});

describe("normalizeMethod", () => {
  it("upper-cases standard methods and maps everything else to OTHER", () => {
    expect(normalizeMethod("get")).toBe("GET");
    expect(normalizeMethod("PATCH")).toBe("PATCH");
    expect(normalizeMethod("PROPFIND")).toBe("OTHER");
    expect(normalizeMethod("x".repeat(500))).toBe("OTHER");
  });
});

describe("createHttpMetrics", () => {
  it("uses the documented buckets", () => {
    expect(HTTP_DURATION_BUCKETS).toEqual([0.05, 0.1, 0.25, 0.5, 1, 2, 5]);
  });

  it("counts a completed request once, with route template and status", async () => {
    const { http, read } = createFixture();
    const { req, res } = fakeExchange("get", 200, "/:id", "/targets");

    http.middleware(req, res, () => {});
    finishResponse(res);

    const exposition = await read();
    const labels = { method: "GET", route: "/targets/:id", status_code: "200" };

    expect(sampleValue(exposition, "sitepulse_http_requests_total", labels)).toBe(1);
  });

  it("measures the duration in seconds and puts it in the right buckets", async () => {
    const { http, advance, read } = createFixture();
    const { req, res } = fakeExchange("GET", 200, "/health");

    http.middleware(req, res, () => {});
    advance(1.5);
    finishResponse(res);

    const exposition = await read();
    const labels = { method: "GET", route: "/health", status_code: "200" };
    const name = "sitepulse_http_request_duration_seconds";

    expect(sampleValue(exposition, `${name}_count`, labels)).toBe(1);
    expect(sampleValue(exposition, `${name}_sum`, labels)).toBe(1.5);
    expect(sampleValue(exposition, `${name}_bucket`, { ...labels, le: "1" })).toBe(0);
    expect(sampleValue(exposition, `${name}_bucket`, { ...labels, le: "2" })).toBe(1);
    expect(sampleValue(exposition, `${name}_bucket`, { ...labels, le: "+Inf" })).toBe(1);
  });

  it("increments the in-progress gauge on start and decrements it exactly once", async () => {
    const { http, read } = createFixture();
    const { req, res } = fakeExchange("GET", 200, "/health");

    http.middleware(req, res, () => {});
    expect(sampleValue(await read(), "sitepulse_http_requests_in_progress")).toBe(1);

    // Real servers emit both events; the request must still be completed only once.
    finishResponse(res);
    res.emit("finish");
    res.emit("close");

    const exposition = await read();

    expect(sampleValue(exposition, "sitepulse_http_requests_in_progress")).toBe(0);
    expect(
      sampleValue(exposition, "sitepulse_http_requests_total", {
        method: "GET",
        route: "/health",
        status_code: "200",
      }),
    ).toBe(1);
  });

  it("completes a request whose client disconnected, labelled 499", async () => {
    const { http, read } = createFixture();
    const { req, res } = fakeExchange("GET", 200, "/targets", "");

    http.middleware(req, res, () => {});
    res.emit("close"); // closed without "finish": the response was never completed

    const exposition = await read();

    expect(sampleValue(exposition, "sitepulse_http_requests_in_progress")).toBe(0);
    expect(
      sampleValue(exposition, "sitepulse_http_requests_total", {
        method: "GET",
        route: "/targets",
        status_code: ABORTED_STATUS_CODE,
      }),
    ).toBe(1);
  });

  it("never throws into the request when recording fails, and still decrements the gauge", async () => {
    const { http, read } = createFixture();
    const errorLog = vi.spyOn(console, "error").mockImplementation(() => {});
    vi.spyOn(http.requestsTotal, "inc").mockImplementation(() => {
      throw new Error("boom");
    });
    const { req, res } = fakeExchange("GET", 200, "/health");

    http.middleware(req, res, () => {});

    expect(() => finishResponse(res)).not.toThrow();
    expect(errorLog).toHaveBeenCalled();
    expect(sampleValue(await read(), "sitepulse_http_requests_in_progress")).toBe(0);
  });

  describe("with a real Express app", () => {
    it("shows an in-flight request in the gauge, and returns to 0 afterwards", async () => {
      const { http, read } = createFixture();
      let release!: () => void;
      let entered!: () => void;
      const gate = new Promise<void>((resolve) => (release = resolve));
      const inHandler = new Promise<void>((resolve) => (entered = resolve));

      const app = express();
      app.use(http.middleware);
      app.get("/slow", async (_req, res) => {
        entered();
        await gate;
        res.json({ ok: true });
      });

      const pending = request(app).get("/slow").then((response) => response);

      await inHandler;
      expect(sampleValue(await read(), "sitepulse_http_requests_in_progress")).toBe(1);

      release();
      const response = await pending;

      expect(response.status).toBe(200);
      expect(sampleValue(await read(), "sitepulse_http_requests_in_progress")).toBe(0);
    });

    it("measures failed requests too (500 from a throwing handler)", async () => {
      const { http, read } = createFixture();
      vi.spyOn(console, "error").mockImplementation(() => {});

      const app = express();
      app.use(http.middleware);
      app.get("/boom", () => {
        throw new Error("handler failed");
      });

      const response = await request(app).get("/boom");
      const exposition = await read();
      const labels = { method: "GET", route: "/boom", status_code: "500" };

      expect(response.status).toBe(500);
      expect(sampleValue(exposition, "sitepulse_http_requests_total", labels)).toBe(1);
      expect(sampleValue(exposition, "sitepulse_http_request_duration_seconds_count", labels)).toBe(1);
      expect(sampleValue(exposition, "sitepulse_http_requests_in_progress")).toBe(0);
    });
  });
});
