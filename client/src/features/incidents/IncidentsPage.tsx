import { Link } from "react-router";
import { Icon } from "../../components/Icon";
import { PageHeader } from "../../components/PageHeader";
import { StatusBadge } from "../../components/StatusBadge";
import { ErrorState, SkeletonRows } from "../../components/feedback";
import { describeScan, displayUrl } from "../../services/format";
import { useMonitorSummaries } from "../monitors/use-monitor-summaries";

/**
 * The API has no incident model (no table, no endpoint), so there is no incident history,
 * resolution time or timeline to show. This page says so, and lists the monitors that are down
 * right now, which is real data from their latest checks.
 */
export function IncidentsPage() {
  const { data, error, loading, reload } = useMonitorSummaries();
  const down = (data ?? []).filter((m) => m.status === "down");

  return (
    <>
      <PageHeader title="Incidents" description="Outages, when they started and when they were resolved." />
      <div className="stack">
        <div className="banner banner-info" role="note">
          <Icon name="incidents" />
          <div>
            <strong>Incident history is not available yet.</strong> The SitePulse API records individual checks but does not group
            failures into incidents, so start times, resolution times and incident details cannot be shown without inventing them.
            Alerts for outages are already sent by Prometheus and Alertmanager to Slack (see the observability documentation).
          </div>
        </div>

        <section className="card" aria-labelledby="outages-title">
          <div className="card-header">
            <h2 id="outages-title">Current outages</h2>
            <span className="muted">From each monitor’s latest check</span>
          </div>
          {loading || (!data && !error) ? <SkeletonRows rows={3} label="Loading monitors" /> : null}
          {!data && error ? <ErrorState error={error} onRetry={reload} /> : null}
          {data && down.length === 0 ? (
            <div className="card-body" style={{ display: "flex", gap: 10, alignItems: "center", color: "var(--up-text)" }}>
              <Icon name="check" /> No monitor is down right now.
            </div>
          ) : null}
          {down.length > 0 ? (
            <ul className="list">
              {down.map((m) => (
                <li key={m.target.id}>
                  <StatusBadge status="down" />
                  <Link className="grow" to={`/monitors/${m.target.id}`}>{displayUrl(m.target.url)}</Link>
                  <span className="muted nowrap">{m.latestScan ? describeScan(m.latestScan) : ""}</span>
                  <span className="muted nowrap">{m.health?.consecutiveFailures ?? 0} failed check{m.health?.consecutiveFailures === 1 ? "" : "s"} in a row</span>
                </li>
              ))}
            </ul>
          ) : null}
        </section>

        <section className="card" aria-labelledby="needed-title">
          <div className="card-header"><h2 id="needed-title">What the backend needs for incidents</h2></div>
          <div className="card-body">
            <ul className="notice-list">
              <li>An <code>incidents</code> table: monitor, start time (first failed check), resolution time (first successful check after it), cause.</li>
              <li>The worker opening and closing incidents when a monitor changes between up and down.</li>
              <li><code>GET /targets/:id/incidents</code> and a paginated <code>GET /incidents</code>.</li>
            </ul>
          </div>
        </section>
      </div>
    </>
  );
}
