import { useId, useMemo, useState } from "react";
import { Link, useNavigate, useSearchParams } from "react-router";
import { Icon } from "../../components/Icon";
import { PageHeader } from "../../components/PageHeader";
import { StatusBadge } from "../../components/StatusBadge";
import { Sparkline } from "../../components/charts";
import { EmptyState, ErrorState, RefreshControl, RelativeTime, SkeletonRows, StaleDataBanner } from "../../components/feedback";
import { countStatuses, type MonitorStatus, type MonitorSummary } from "../../services/monitors";
import { displayUrl, formatMs, formatPercent } from "../../services/format";
import { STATUS_META } from "../../services/status-meta";
import { AddMonitorDialog } from "./AddMonitorDialog";
import { useMonitorSummaries } from "./use-monitor-summaries";

type Filter = "all" | MonitorStatus;
const FILTERS: Filter[] = ["all", "up", "down", "pending", "paused"];

export function MonitorsPage() {
  const { data, error, loading, refreshing, updatedAt, reload } = useMonitorSummaries();
  const [params, setParams] = useSearchParams();
  const [query, setQuery] = useState("");
  const [filter, setFilter] = useState<Filter>("all");
  const searchId = useId();
  const adding = params.get("new") === "1";

  const setAdding = (open: boolean) => {
    const next = new URLSearchParams(params);
    if (open) next.set("new", "1");
    else next.delete("new");
    setParams(next, { replace: true });
  };

  const visible = useMemo(() => {
    const q = query.trim().toLowerCase();
    return (data ?? []).filter((m) => (filter === "all" || m.status === filter) && (!q || m.target.url.toLowerCase().includes(q)));
  }, [data, query, filter]);

  const counts = data ? countStatuses(data) : null;

  return (
    <>
      <PageHeader
        title="Monitors"
        description="Every website SitePulse checks, with its latest result."
        actions={
          <>
            {data ? <RefreshControl updatedAt={updatedAt} refreshing={refreshing} onRefresh={reload} /> : null}
            <button type="button" className="btn btn-primary" onClick={() => setAdding(true)}>
              <Icon name="plus" size={14} /> Add monitor
            </button>
          </>
        }
      />
      {error && data ? <StaleDataBanner error={error} onRetry={reload} /> : null}

      <section className="card" aria-label="Monitors">
        {loading || (!data && !error) ? <SkeletonRows rows={6} label="Loading monitors" /> : null}
        {!data && error ? <ErrorState error={error} title="Could not load your monitors" onRetry={reload} /> : null}
        {data && data.length === 0 ? (
          <EmptyState
            title="No monitors yet"
            action={<button type="button" className="btn btn-primary" onClick={() => setAdding(true)}><Icon name="plus" size={14} /> Add monitor</button>}
          >
            Add the URL of a website to start checking its availability and response time.
          </EmptyState>
        ) : null}

        {data && data.length > 0 && counts ? (
          <>
            <div className="toolbar">
              <label htmlFor={searchId} className="visually-hidden">Search monitors by URL</label>
              <input
                id={searchId}
                className="input input-sm"
                type="search"
                placeholder="Search by URL…"
                value={query}
                onChange={(e) => setQuery(e.target.value)}
              />
              <div className="segmented" role="group" aria-label="Filter by status">
                {FILTERS.map((f) => (
                  <button key={f} type="button" aria-pressed={filter === f} onClick={() => setFilter(f)}>
                    {f === "all" ? "All" : STATUS_META[f].label} <span className="muted mono">{f === "all" ? counts.total : counts[f]}</span>
                  </button>
                ))}
              </div>
            </div>
            {visible.length === 0 ? (
              <EmptyState icon="search" title="No matching monitors">Change the search or the status filter.</EmptyState>
            ) : (
              <>
                <MonitorTable monitors={visible} />
                <MonitorCards monitors={visible} />
              </>
            )}
          </>
        ) : null}
      </section>

      <AddMonitorDialog open={adding} onClose={() => setAdding(false)} />
    </>
  );
}

function MonitorTable({ monitors }: { monitors: MonitorSummary[] }) {
  const navigate = useNavigate();
  return (
    <div className="table-wrap monitor-table">
      <table className="table">
        <thead>
          <tr>
            <th scope="col">Status</th>
            <th scope="col">Monitor</th>
            <th scope="col" className="num">Response</th>
            <th scope="col">Trend</th>
            <th scope="col" className="num">Uptime 24 h</th>
            <th scope="col">Last check</th>
          </tr>
        </thead>
        <tbody>
          {monitors.map((m) => (
            // The row is clickable for mouse users; the link in the name cell is the keyboard path.
            <tr key={m.target.id} className="clickable" onClick={() => navigate(`/monitors/${m.target.id}`)}>
              <td><StatusBadge status={m.status} /></td>
              <td>
                <div className="monitor-name">
                  <div style={{ minWidth: 0 }}>
                    <Link to={`/monitors/${m.target.id}`} onClick={(e) => e.stopPropagation()}>{displayUrl(m.target.url)}</Link>
                    <div className="monitor-url">{m.target.url}</div>
                  </div>
                </div>
              </td>
              <td className="num">{formatMs(m.latestScan?.responseTimeMs)}</td>
              <td><Sparkline scans={m.recentScans ?? []} /></td>
              <td className="num">{formatPercent(m.health?.uptimePercentage)}</td>
              <td className="muted">{m.latestScan ? <RelativeTime iso={m.latestScan.scannedAt} /> : m.status === "unknown" ? "Unavailable" : "Never"}</td>
            </tr>
          ))}
        </tbody>
      </table>
    </div>
  );
}

function MonitorCards({ monitors }: { monitors: MonitorSummary[] }) {
  return (
    <ul className="list monitor-cards">
      {monitors.map((m) => (
        <li key={m.target.id}>
          <StatusBadge status={m.status} />
          <Link className="grow" to={`/monitors/${m.target.id}`}>{displayUrl(m.target.url)}</Link>
          <span className="mono">{formatMs(m.latestScan?.responseTimeMs)}</span>
          <span className="muted" style={{ width: "100%", fontSize: 12 }}>
            Uptime 24 h {formatPercent(m.health?.uptimePercentage)} · Last check {m.latestScan ? <RelativeTime iso={m.latestScan.scannedAt} /> : "never"}
          </span>
        </li>
      ))}
    </ul>
  );
}
