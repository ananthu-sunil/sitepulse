import { afterEach, describe, expect, it, vi } from "vitest";
import { ApiError, apiRequest } from "./api-client";

afterEach(() => {
  vi.useRealTimers();
  vi.unstubAllGlobals();
});

function respond(status: number, body?: unknown) {
  return new Response(body === undefined ? "" : JSON.stringify(body), { status, headers: { "Content-Type": "application/json" } });
}

describe("apiRequest", () => {
  it("calls the same-origin /api base URL and parses JSON", async () => {
    const fetchMock = vi.fn(async () => respond(200, [{ id: 1 }]));
    vi.stubGlobal("fetch", fetchMock);
    await expect(apiRequest("/targets")).resolves.toEqual([{ id: 1 }]);
    expect(fetchMock).toHaveBeenCalledWith("/api/targets", expect.objectContaining({ method: "GET" }));
  });

  it("sends JSON bodies for writes", async () => {
    const fetchMock = vi.fn<typeof fetch>(async () => respond(201, { id: 7 }));
    vi.stubGlobal("fetch", fetchMock);
    await apiRequest("/targets", { method: "POST", body: { url: "https://example.com" } });
    const init = fetchMock.mock.calls[0][1]!;
    expect(init.body).toBe('{"url":"https://example.com"}');
    expect((init.headers as Record<string, string>)["Content-Type"]).toBe("application/json");
  });

  it("turns error responses into ApiError with the server's message and body", async () => {
    vi.stubGlobal("fetch", vi.fn(async () => respond(409, { error: "Target URL already exists" })));
    const error = await apiRequest("/targets", { method: "POST", body: {} }).catch((e: unknown) => e);
    expect(error).toBeInstanceOf(ApiError);
    expect(error).toMatchObject({ kind: "http", status: 409, message: "Target URL already exists" });
  });

  it("uses a generic message when the server sends none", async () => {
    vi.stubGlobal("fetch", vi.fn(async () => respond(500)));
    await expect(apiRequest("/targets", { retries: 0 })).rejects.toMatchObject({ status: 500, message: "The SitePulse API had an internal error." });
  });

  it("reports network failures without leaking the raw error", async () => {
    vi.stubGlobal("fetch", vi.fn(async () => { throw new TypeError("Failed to fetch"); }));
    await expect(apiRequest("/targets", { retries: 0 })).rejects.toMatchObject({ kind: "network", message: expect.stringContaining("Cannot reach") });
  });

  it("retries a GET once on a transient failure", async () => {
    const fetchMock = vi.fn().mockResolvedValueOnce(respond(503)).mockResolvedValueOnce(respond(200, { ok: true }));
    vi.stubGlobal("fetch", fetchMock);
    await expect(apiRequest("/ready")).resolves.toEqual({ ok: true });
    expect(fetchMock).toHaveBeenCalledTimes(2);
  });

  it("never retries a write", async () => {
    const fetchMock = vi.fn(async () => respond(503));
    vi.stubGlobal("fetch", fetchMock);
    await expect(apiRequest("/targets", { method: "POST", body: {}, retries: 3 })).rejects.toBeInstanceOf(ApiError);
    expect(fetchMock).toHaveBeenCalledTimes(1);
  });

  it("times out a request that does not answer", async () => {
    vi.useFakeTimers();
    vi.stubGlobal("fetch", vi.fn((_url: string, init: RequestInit) => new Promise<Response>((_resolve, reject) => {
      init.signal?.addEventListener("abort", () => reject(new DOMException("Aborted", "AbortError")));
    })));
    const pending = apiRequest("/targets", { timeoutMs: 2000, retries: 0 }).catch((e: unknown) => e);
    await vi.advanceTimersByTimeAsync(2000);
    expect(await pending).toMatchObject({ kind: "timeout", message: expect.stringContaining("2 seconds") });
  });
});
