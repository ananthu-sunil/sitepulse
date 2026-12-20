import type { ReactNode } from "react";
import { Icon, type IconName } from "./Icon";
import { errorMessage } from "../services/api-client";
import { formatDateTime, formatRelative } from "../services/format";
import { useNow } from "../services/time";

/** Sizes are CSS classes (styles/global.css, "Skeleton sizes"): no inline styles, see the CSP. */
export type SkeletonSize = "text" | "badge" | "w40" | "w15" | "w10" | "label" | "stat" | "value" | "title" | "block-sm" | "block" | "block-lg";

export function Skeleton({ size = "text" }: { size?: SkeletonSize }) {
  return <span className={`skeleton sk-${size}`} aria-hidden="true" />;
}

/** Skeleton rows for a table or list while it loads. */
export function SkeletonRows({ rows = 4, label = "Loading" }: { rows?: number; label?: string }) {
  return (
    <div role="status" aria-label={label} className="skeleton-rows">
      {Array.from({ length: rows }, (_, i) => (
        <div key={i} className="skeleton-row">
          <Skeleton size="badge" />
          <Skeleton size="w40" />
          <Skeleton size="w15" />
          <Skeleton size="w10" />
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
    <div className="banner banner-warning page-banner" role="status">
      <Icon name="alert" />
      <span className="banner-text">Showing the last loaded data. Refreshing failed: {errorMessage(error)}</span>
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
      <span className="muted text-xs" aria-live="polite">
        {refreshing ? "Refreshing…" : updatedAt ? `Updated ${formatRelative(new Date(updatedAt).toISOString(), now)}` : ""}
      </span>
      <button type="button" className="btn btn-sm" onClick={onRefresh} disabled={refreshing} aria-label="Refresh now">
        {refreshing ? <Spinner /> : <Icon name="refresh" size={14} />} Refresh
      </button>
    </div>
  );
}
