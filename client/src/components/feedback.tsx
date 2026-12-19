import type { ReactNode } from "react";
import { Icon, type IconName } from "./Icon";
import { errorMessage } from "../services/api-client";
import { formatDateTime, formatRelative } from "../services/format";
import { useNow } from "../services/time";

export function Skeleton({ width = "100%", height = 14 }: { width?: number | string; height?: number }) {
  return <span className="skeleton" style={{ width, height }} aria-hidden="true" />;
}

/** Skeleton rows for a table or list while it loads. */
export function SkeletonRows({ rows = 4, label = "Loading" }: { rows?: number; label?: string }) {
  return (
    <div role="status" aria-label={label} className="stack" style={{ gap: 0 }}>
      {Array.from({ length: rows }, (_, i) => (
        <div key={i} style={{ display: "flex", gap: 16, padding: "14px 18px", borderBottom: "1px solid var(--border)" }}>
          <Skeleton width={70} height={20} />
          <Skeleton width="40%" />
          <Skeleton width="15%" />
          <Skeleton width="10%" />
        </div>
      ))}
    </div>
  );
}

export function EmptyState({ icon = "monitors", title, children, action }: { icon?: IconName; title: string; children?: ReactNode; action?: ReactNode }) {
  return (
    <div className="state">
      <div className="state-icon"><Icon name={icon} size={20} /></div>
      <h3>{title}</h3>
      {children ? <p>{children}</p> : null}
      {action}
    </div>
  );
}

export function ErrorState({ error, title = "Could not load data", onRetry }: { error: unknown; title?: string; onRetry?: () => void }) {
  return (
    <div className="state state-error" role="alert">
      <div className="state-icon"><Icon name="alert" size={20} /></div>
      <h3>{title}</h3>
      <p>{errorMessage(error)}</p>
      {onRetry ? (
        <button type="button" className="btn btn-sm" onClick={onRetry}>
          <Icon name="refresh" size={14} /> Try again
        </button>
      ) : null}
    </div>
  );
}

/** Shown above existing data when a background refresh fails. */
export function StaleDataBanner({ error, onRetry }: { error: unknown; onRetry: () => void }) {
  return (
    <div className="banner banner-warning" role="status" style={{ marginBottom: 16 }}>
      <Icon name="alert" />
      <span style={{ flex: 1 }}>Showing the last loaded data. Refreshing failed: {errorMessage(error)}</span>
      <button type="button" className="btn btn-sm" onClick={onRetry}>Retry</button>
    </div>
  );
}

export function Spinner({ label }: { label?: string }) {
  return <span className="spinner" role={label ? "status" : undefined} aria-label={label} aria-hidden={label ? undefined : true} />;
}

export function RelativeTime({ iso }: { iso: string | null | undefined }) {
  const now = useNow();
  if (!iso) return <span className="muted">—</span>;
  return (
    <time dateTime={iso} title={formatDateTime(iso)} className="nowrap">
      {formatRelative(iso, now)}
    </time>
  );
}

/** "Updated 12s ago" with a refresh button, for page headers. */
export function RefreshControl({ updatedAt, refreshing, onRefresh }: { updatedAt: number; refreshing: boolean; onRefresh: () => void }) {
  const now = useNow(5000);
  return (
    <div className="page-actions">
      <span className="muted" style={{ fontSize: 12 }} aria-live="polite">
        {refreshing ? "Refreshing…" : updatedAt ? `Updated ${formatRelative(new Date(updatedAt).toISOString(), now)}` : ""}
      </span>
      <button type="button" className="btn btn-sm" onClick={onRefresh} disabled={refreshing} aria-label="Refresh now">
        {refreshing ? <Spinner /> : <Icon name="refresh" size={14} />} Refresh
      </button>
    </div>
  );
}
