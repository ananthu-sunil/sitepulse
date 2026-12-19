import type { ApiErrorBody } from "../types/api";

/**
 * Base URL of the API. Same-origin "/api" by default: in every deployment (Docker Compose,
 * Kubernetes, EC2) the client's nginx proxies /api/ to the server, so the browser never needs to
 * know where the server runs. VITE_API_BASE_URL overrides it at build time.
 */
export const API_BASE_URL = normalizeBaseUrl(import.meta.env.VITE_API_BASE_URL);

export const DEFAULT_TIMEOUT_MS = 10_000;

function normalizeBaseUrl(value: string | undefined): string {
  const base = (value ?? "").trim() || "/api";
  return base.replace(/\/+$/, "");
}

export type ApiErrorKind = "http" | "timeout" | "network" | "parse";

/** Every failure of an API call, with a message that is safe to show to the user. */
export class ApiError extends Error {
  readonly kind: ApiErrorKind;
  readonly status: number | null;
  readonly body: ApiErrorBody | null;

  constructor(kind: ApiErrorKind, message: string, status: number | null = null, body: ApiErrorBody | null = null) {
    super(message);
    this.name = "ApiError";
    this.kind = kind;
    this.status = status;
    this.body = body;
  }

  /** Worth retrying automatically: the request may succeed a moment later. */
  get transient(): boolean {
    return this.kind === "timeout" || this.kind === "network" || this.status === 502 || this.status === 503 || this.status === 504;
  }
}

export type RequestOptions = {
  method?: "GET" | "POST" | "PATCH";
  body?: unknown;
  timeoutMs?: number;
  /** Aborts the request (for example when the component unmounts). */
  signal?: AbortSignal;
  /** Extra attempts for GET requests that fail transiently. Never used for writes. */
  retries?: number;
};

const RETRY_DELAY_MS = 600;

/**
 * Calls the API and returns the parsed JSON body. Throws ApiError for timeouts, network errors,
 * non-2xx responses and invalid JSON. GET requests are retried once by default on transient
 * failures; POST/PATCH are never retried, so a write is never sent twice.
 */
export async function apiRequest<T>(path: string, options: RequestOptions = {}): Promise<T> {
  const method = options.method ?? "GET";
  const retries = method === "GET" ? (options.retries ?? 1) : 0;

  for (let attempt = 0; ; attempt++) {
    try {
      return await requestOnce<T>(path, method, options);
    } catch (error) {
      const retryable = error instanceof ApiError && error.transient && !options.signal?.aborted;
      if (!retryable || attempt >= retries) {
        throw error;
      }
      await delay(RETRY_DELAY_MS * (attempt + 1), options.signal);
    }
  }
}

async function requestOnce<T>(path: string, method: string, options: RequestOptions): Promise<T> {
  const controller = new AbortController();
  const timeoutMs = options.timeoutMs ?? DEFAULT_TIMEOUT_MS;
  let timedOut = false;
  const timer = setTimeout(() => {
    timedOut = true;
    controller.abort();
  }, timeoutMs);
  const onAbort = () => controller.abort();
  options.signal?.addEventListener("abort", onAbort, { once: true });

  let response: Response;
  try {
    response = await fetch(`${API_BASE_URL}${path}`, {
      method,
      headers: {
        Accept: "application/json",
        ...(options.body !== undefined ? { "Content-Type": "application/json" } : {}),
      },
      body: options.body !== undefined ? JSON.stringify(options.body) : undefined,
      signal: controller.signal,
      // Same-origin API, no cookies or tokens are involved.
      credentials: "same-origin",
    });
  } catch (error) {
    if (timedOut) {
      throw new ApiError("timeout", `The API did not answer within ${Math.round(timeoutMs / 1000)} seconds.`);
    }
    if (options.signal?.aborted) {
      throw error;
    }
    throw new ApiError("network", "Cannot reach the SitePulse API. Check your connection and that the server is running.");
  } finally {
    clearTimeout(timer);
    options.signal?.removeEventListener("abort", onAbort);
  }

  const text = await response.text();
  let body: unknown = null;
  if (text) {
    try {
      body = JSON.parse(text);
    } catch {
      if (response.ok) {
        throw new ApiError("parse", "The API returned an unexpected response.", response.status);
      }
    }
  }

  if (!response.ok) {
    const errorBody = isErrorBody(body) ? body : null;
    throw new ApiError("http", httpErrorMessage(response.status, errorBody), response.status, errorBody);
  }

  return body as T;
}

function isErrorBody(value: unknown): value is ApiErrorBody {
  return typeof value === "object" && value !== null;
}

/** The server's own message when it sends one (they are short, fixed strings), else a generic one. */
function httpErrorMessage(status: number, body: ApiErrorBody | null): string {
  if (typeof body?.error === "string" && body.error.length > 0 && body.error.length < 200) {
    return body.error;
  }
  if (status === 404) return "Not found.";
  if (status === 502 || status === 503 || status === 504) return "The SitePulse API is temporarily unavailable.";
  if (status >= 500) return "The SitePulse API had an internal error.";
  return `The request failed (HTTP ${status}).`;
}

function delay(ms: number, signal?: AbortSignal): Promise<void> {
  return new Promise((resolve) => {
    const timer = setTimeout(resolve, ms);
    signal?.addEventListener("abort", () => {
      clearTimeout(timer);
      resolve();
    }, { once: true });
  });
}

/** A message for any thrown value, for display. */
export function errorMessage(error: unknown): string {
  if (error instanceof ApiError) return error.message;
  return "Something went wrong.";
}
