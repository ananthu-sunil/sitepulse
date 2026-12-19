import type { MonitorStatus } from "../services/monitors";
import { STATUS_META } from "../services/status-meta";

export function StatusBadge({ status }: { status: MonitorStatus }) {
  const meta = STATUS_META[status];
  return (
    <span className={`badge badge-${status}`} title={meta.description}>
      <span className={`dot dot-${status}`} aria-hidden="true" />
      {meta.label}
    </span>
  );
}

/** A coloured dot with an accessible label (the colour is never the only signal). */
export function StatusDot({ status, pulse = false }: { status: MonitorStatus; pulse?: boolean }) {
  return (
    <span
      className={`dot dot-${status}${pulse && (status === "up" || status === "down") ? " dot-pulse" : ""}`}
      role="img"
      aria-label={STATUS_META[status].label}
      title={STATUS_META[status].label}
    />
  );
}
