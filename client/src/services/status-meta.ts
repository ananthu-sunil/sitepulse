import type { MonitorStatus } from "./monitors";

/** Label and explanation of each status; the CSS uses the status name itself (badge-up, dot-up, ...). */
export const STATUS_META: Record<MonitorStatus, { label: string; description: string }> = {
  up: { label: "Up", description: "The most recent check got a 2xx response." },
  down: { label: "Down", description: "The most recent check failed: a non-2xx status, a timeout or a network error." },
  pending: { label: "Pending", description: "Active, but not checked yet. The worker checks every active monitor every few seconds." },
  paused: { label: "Paused", description: "Deactivated: the worker does not check it until it is resumed." },
  unknown: { label: "Unknown", description: "Its status could not be loaded from the API." },
};

export const STATUS_ORDER: MonitorStatus[] = ["down", "unknown", "pending", "up", "paused"];
