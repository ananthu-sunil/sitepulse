import { Link } from "react-router";
import { Icon } from "../../components/Icon";
import { PageHeader } from "../../components/PageHeader";
import { StatusBadge, StatusDot } from "../../components/StatusBadge";
import { EmptyState, ErrorState, RefreshControl, RelativeTime, Skeleton, SkeletonRows, StaleDataBanner } from "../../components/feedback";
import { averageResponseTime, averageUptime, countStatuses, recentActivity, type MonitorStatus, type MonitorSummary, type StatusCounts } from "../../services/monitors";
import { describeScan, displayUrl, formatMs, formatPercent } from "../../services/format";
import { STATUS_META, STATUS_ORDER } from "../../services/status-meta";
import { useMonitorSummaries } from "../monitors/use-monitor-summaries";

/**
 * One segment per status, proportional to its count. Drawn in SVG: the widths are SVG attributes
 * and the colours CSS classes (fill-up, ...), so no inline style is needed (see the CSP).
 */
function DistributionBar({ counts }: { counts: StatusCounts }) {
  const shown = STATUS_ORDER.filter((s) => counts[s] > 0);
  const widths = shown.map((s) => (counts[s] / counts.total) * 100);
  const segments = shown.map((status, i) => ({
    status,
    width: widths[i],
    // Each segment starts where the previous ones end.
    x: widths.slice(0, i).reduce((sum, w) => sum + w, 0),
  }));
  return (
    <svg
      className="distribution"
      viewBox="0 0 100 10"
      preserveAspectRatio="none"
      role="img"
      aria-label={STATUS_ORDER.map((s) => `${counts[s]} ${STATUS_META[s].label}`).join(", ")}
    >
      <rect className="distribution-track" x={0} y={0} width={100} height={10} />
      {segments.map((s) => (
        <rect key={s.status} className={`fill-${s.status}`} x={s.x} y={0} width={s.width} height={10} />
      ))}
    </svg>
  );
}

export function OverviewPage() {
  const { data, error, loading, refreshing, updatedAt, reload } = useMonitorSummaries();

  return (
    <>
      <PageHeader
        title="Overview"
        description="The health of every monitored website, from the latest checks."
        actions={data ? <RefreshControl updatedAt={updatedAt} refreshing={refreshing} onRefresh={reload} /> : undefined}
      />
      {error && data ? <StaleDataBanner error={error} onRetry={reload} /> : null}
      {loading || (!data && !error) ? <OverviewSkeleton /> : null}
      {!data && error ? <div className="card"><ErrorState error={error} title="Could not load your monitors" onRetry={reload} /></div> : null}
      {data && data.length === 0 ? (
        <div className="card">
          <EmptyState
            title="No websites are monitored yet"
            action={<Link className="btn btn-primary" to="/monitors?new=1"><Icon name="plus" size={14} /> Add your first monitor</Link>}
          >
            Add a website and SitePulse checks it every few seconds: availability, HTTP status and response time.
          </EmptyState>
        </div>
      ) : null}
      {data && data.length > 0 ? <OverviewContent monitors={data} /> : null}
    </>
  );
}

function OverviewSkeleton() {
  return (
    <div className="stack" aria-busy="true">
      <div className="grid grid-stats">
        {Array.from({ length: 5 }, (_, i) => (
          <div key={i} className="card stat"><Skeleton size="label" /><div className="stat-skeleton-value"><Skeleton size="stat" /></div></div>
        ))}
      </div>
      <div className="card"><SkeletonRows rows={5} label="Loading monitors" /></div>
    </div>
  );
}

function StatCard({ label, value, hint, status }: { label: string; value: string | number; hint?: string; status?: MonitorStatus }) {
  return (
    <div className="card stat">
      <div className="stat-label">{status ? <span className={`dot dot-${status}`} aria-hidden="true" /> : null}{label}</div>
      <div className="stat-value">{value}</div>
      {hint ? <div className="stat-hint">{hint}</div> : null}
    </div>
  );
}

function OverviewContent({ monitors }: { monitors: MonitorSummary[] }) {
  const counts = countStatuses(monitors);
  const avgResponse = averageResponseTime(monitors);
  const avgUptime = averageUptime(monitors);
  const attention = monitors.filter((m) => m.status === "down" || m.status === "unknown");
  const activity = recentActivity(monitors, 12);
  const active = counts.total - counts.paused;

  return (
    <div className="stack">
      <section className="grid grid-stats" aria-label="Summary">
        <StatCard label="Monitored websites" value={counts.total} hint={`${active} active · ${counts.paused} paused`} />
        <StatCard label="Operational" value={counts.up} status="up" hint={active ? `${Math.round((counts.up / active) * 100)}% of active monitors` : "No active monitors"} />
        <StatCard label="Down" value={counts.down} status="down" hint={counts.pending ? `${counts.pending} pending first check` : "Based on the latest check"} />
        <StatCard label="Avg. response time" value={formatMs(avgResponse)} hint="Last 24 h, successful checks" />
        <StatCard label="Avg. uptime" value={formatPercent(avgUptime)} hint="Last 24 h, across monitors" />
      </section>

      <div className="grid grid-2">
        <div className="stack">
          <section className="card" aria-labelledby="attention-title">
            <div className="card-header">
              <h2 id="attention-title">Needs attention</h2>
              <span className="muted">{attention.length ? `${attention.length} monitor${attention.length === 1 ? "" : "s"}` : ""}</span>
            </div>
            {attention.length === 0 ? (
              <div className="card-body ok-message">
                <Icon name="check" /> {active ? "All active monitors are operational." : "No active monitors."}
              </div>
            ) : (
              <ul className="list">
                {attention.map((m) => (
                  <li key={m.target.id}>
                    <StatusBadge status={m.status} />
                    <Link className="grow" to={`/monitors/${m.target.id}`}>{displayUrl(m.target.url)}</Link>
                    <span className="muted nowrap">
                      {m.status === "down" && m.latestScan ? describeScan(m.latestScan) : m.status === "unknown" ? "Status unavailable" : ""}
                    </span>
                    {m.health && m.health.consecutiveFailures > 0 ? (
                      <span className="muted nowrap">{m.health.consecutiveFailures} failed in a row</span>
                    ) : null}
                  </li>
                ))}
              </ul>
            )}
          </section>

          <section className="card" aria-labelledby="activity-title">
            <div className="card-header">
              <h2 id="activity-title">Recent checks</h2>
              <span className="muted">Across all monitors</span>
            </div>
            {activity.length === 0 ? (
              <EmptyState icon="clock" title="No checks yet">The worker has not checked any monitor yet.</EmptyState>
            ) : (
              <ul className="list">
                {activity.map(({ scan, target }) => (
                  <li key={scan.id}>
                    <StatusDot status={scan.available ? "up" : "down"} />
                    <Link className="grow" to={`/monitors/${target.id}`}>{displayUrl(target.url)}</Link>
                    <span className="mono muted nowrap">{describeScan(scan)}</span>
                    <span className="mono nowrap activity-cell">{formatMs(scan.responseTimeMs)}</span>
                    <span className="muted activity-cell"><RelativeTime iso={scan.scannedAt} /></span>
                  </li>
                ))}
              </ul>
            )}
          </section>
        </div>

        <div className="stack">
          <section className="card" aria-labelledby="distribution-title">
            <div className="card-header"><h2 id="distribution-title">Status distribution</h2></div>
            <div className="card-body">
              <DistributionBar counts={counts} />
              <div className="legend">
                {STATUS_ORDER.map((s) => (
                  <div key={s} className="legend-row">
                    <span className="legend-label"><span className={`dot dot-${s}`} aria-hidden="true" />{STATUS_META[s].label}</span>
                    <span className="mono">{counts[s]}</span>
                  </div>
                ))}
              </div>
            </div>
          </section>

          <section className="card" aria-labelledby="incidents-title">
            <div className="card-header">
              <h2 id="incidents-title">Incidents</h2>
              <span className="nav-tag">Not available</span>
            </div>
            <div className="card-body">
              <p className="muted">
                The API does not record incidents yet, so there is no incident history to show. Current outages are listed under
                “Needs attention”. <Link to="/incidents">Learn more</Link>
              </p>
            </div>
          </section>
        </div>
      </div>
    </div>
  );
}
