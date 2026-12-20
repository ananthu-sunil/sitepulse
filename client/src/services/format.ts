import type { Scan } from "../types/api";

/** "12s ago", "5m ago", "3h ago", "2d ago"; "just now" under 5 s. */
export function formatRelative(iso: string, now: number = Date.now()): string {
  const time = Date.parse(iso);
  if (Number.isNaN(time)) return "—";
  const seconds = Math.max(0, Math.round((now - time) / 1000));
  if (seconds < 5) return "just now";
  if (seconds < 60) return `${seconds}s ago`;
  const minutes = Math.floor(seconds / 60);
  if (minutes < 60) return `${minutes}m ago`;
  const hours = Math.floor(minutes / 60);
  if (hours < 48) return `${hours}h ago`;
  return `${Math.floor(hours / 24)}d ago`;
}

const dateTime = new Intl.DateTimeFormat(undefined, { dateStyle: "medium", timeStyle: "medium" });

export function formatDateTime(iso: string): string {
  const time = Date.parse(iso);
  return Number.isNaN(time) ? "—" : dateTime.format(time);
}

export function formatMs(value: number | null | undefined): string {
  if (value === null || value === undefined || Number.isNaN(value)) return "—";
  if (value >= 10_000) return `${(value / 1000).toFixed(1)} s`;
  return `${Math.round(value)} ms`;
}

export function formatPercent(value: number | null | undefined): string {
  if (value === null || value === undefined || Number.isNaN(value)) return "—";
  if (value === 100) return "100%";
  return `${value.toFixed(value >= 99 ? 2 : 1)}%`;
}

/** Host and path for display; the raw string if it is not a valid URL. */
export function displayUrl(url: string): string {
  try {
    const parsed = new URL(url);
    const path = parsed.pathname === "/" ? "" : parsed.pathname;
    return `${parsed.host}${path}${parsed.search}`;
  } catch {
    return url;
  }
}

/** Only http(s) URLs are ever used as a link target (the API enforces this too). */
export function safeHref(url: string): string | undefined {
  try {
    const parsed = new URL(url);
    return parsed.protocol === "http:" || parsed.protocol === "https:" ? parsed.href : undefined;
  } catch {
    return undefined;
  }
}

const ERROR_LABELS: Record<string, string> = {
  timeout: "Timed out",
  network_error: "Network error",
  unsafe_target: "Blocked (private or reserved address)",
};

/** A short description of a scan's outcome. */
export function describeScan(scan: Scan): string {
  if (scan.error) return ERROR_LABELS[scan.error] ?? scan.error;
  if (scan.statusCode !== null) return `HTTP ${scan.statusCode}`;
  return scan.available ? "Available" : "Unavailable";
}
