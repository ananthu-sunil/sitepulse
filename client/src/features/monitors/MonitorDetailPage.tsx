import { useState, type ReactNode } from "react";
import { Link, useParams } from "react-router";
import { ConfirmDialog } from "../../components/Dialog";
import { Icon } from "../../components/Icon";
import { PageHeader } from "../../components/PageHeader";
import { StatusBadge, StatusDot } from "../../components/StatusBadge";
import { CheckBar, ResponseTimeChart } from "../../components/charts";
import { EmptyState, ErrorState, RefreshControl, RelativeTime, Skeleton, StaleDataBanner } from "../../components/feedback";
import { ApiError, errorMessage } from "../../services/api-client";
import { deriveStatus } from "../../services/monitors";
import { describeScan, displayUrl, formatDateTime, formatMs, formatPercent, safeHref } from "../../services/format";
import { invalidateResources, setResourceData, useResource } from "../../services/resource";
import { MAX_SCAN_LIMIT, sitepulseApi } from "../../services/sitepulse-api";
import type { HealthSummary, MonitoredTarget, Scan } from "../../types/api";

const DETAIL_REFRESH_MS = 15_000;
const TABLE_PREVIEW = 20;

function parseId(raw: string | undefined): number | null {
  if (!raw || !/^\d+$/.test(raw)) return null;
  const id = Number(raw);
  return Number.isSafeInteger(id) && id > 0 ? id : null;
}

export function MonitorDetailPage() {
  const id = parseId(useParams().id);
  const target = useResource(id ? `monitor:${id}` : null, () => sitepulseApi.getTarget(id!), { refreshMs: DETAIL_REFRESH_MS });
  const health = useResource(id ? `monitor:${id}:health` : null, () => sitepulseApi.getHealth(id!), { refreshMs: DETAIL_REFRESH_MS });
  const scans = useResource(id ? `monitor:${id}:scans` : null, () => sitepulseApi.listScans(id!, MAX_SCAN_LIMIT), { refreshMs: DETAIL_REFRESH_MS });

  const notFound = id === null || (target.error instanceof ApiError && target.error.status === 404);
  if (notFound) {
    return (
      <>
        <Breadcrumb label="Not found" />
        <div className="card">
          <EmptyState icon="search" title="Monitor not found" action={<Link className="btn" to="/monitors">Back to monitors</Link>}>
            There is no monitor with this ID. It may have been created on another SitePulse instance.
          </EmptyState>
        </div>
      </>
    );
  }

  if (!target.data) {
    return (
      <>
        <Breadcrumb label="Loading…" />
        {target.error ? (
          <div className="card"><ErrorState error={target.error} title="Could not load this monitor" onRetry={target.reload} /></div>
        ) : (
          <DetailSkeleton />
        )}
      </>
    );
  }

  const reloadAll = () => {
    target.reload();
    health.reload();
    scans.reload();
  };
  const refreshing = target.refreshing || health.refreshing || scans.refreshing;
  const updatedAt = Math.min(...[target.updatedAt, health.updatedAt, scans.updatedAt].filter((t) => t > 0));
  const backgroundError = health.data && scans.data ? health.error ?? scans.error ?? target.error : target.error;

  return (
    <MonitorDetail
      target={target.data}
      health={health.data ?? null}
      healthError={health.data ? undefined : health.error}
      scans={scans.data ?? null}
      scansError={scans.data ? undefined : scans.error}
      loadingDetails={health.loading || scans.loading}
      refreshing={refreshing}
      updatedAt={Number.isFinite(updatedAt) ? updatedAt : 0}
      backgroundError={backgroundError}
      onReload={reloadAll}
    />
  );
}

function Breadcrumb({ label }: { label: string }) {
  return (
    <nav className="breadcrumb" aria-label="Breadcrumb">
      <Link to="/monitors">Monitors</Link>
      <span aria-hidden="true">/</span>
      <span aria-current="page">{label}</span>
    </nav>
  );
}

function DetailSkeleton() {
  return (
    <div className="stack" aria-busy="true" role="status" aria-label="Loading monitor">
      <Skeleton width="40%" height={24} />
      <div className="card card-body"><Skeleton height={48} /></div>
      <div className="card card-body"><Skeleton height={160} /></div>
    </div>
  );
}

type DetailProps = {
  target: MonitoredTarget;
  health: HealthSummary | null;
  healthError: unknown;
  scans: Scan[] | null;
  scansError: unknown;
  loadingDetails: boolean;
  refreshing: boolean;
  updatedAt: number;
  backgroundError: unknown;
  onReload: () => void;
};

function MonitorDetail({ target, health, healthError, scans, scansError, loadingDetails, refreshing, updatedAt, backgroundError, onReload }: DetailProps) {
  const status = deriveStatus(target, healthError ? null : health);
  const latest = scans?.[0] ?? null;
  const lastSuccess = scans?.find((s) => s.available) ?? null;
  const href = safeHref(target.url);

  return (
    <>
      <PageHeader
        breadcrumb={<><Link to="/monitors">Monitors</Link><span aria-hidden="true">/</span><span aria-current="page">{displayUrl(target.url)}</span></>}
        title={
          <span style={{ display: "inline-flex", alignItems: "center", gap: 12, flexWrap: "wrap" }}>
            <span style={{ overflowWrap: "anywhere" }}>{displayUrl(target.url)}</span>
            <StatusBadge status={status} />
          </span>
        }
        description={
          href ? (
            <a href={href} target="_blank" rel="noopener noreferrer" style={{ display: "inline-flex", gap: 4, alignItems: "center", overflowWrap: "anywhere" }}>
              {target.url} <Icon name="external" size={12} /><span className="visually-hidden">(opens in a new tab)</span>
            </a>
          ) : target.url
        }
        actions={
          <>
            <RefreshControl updatedAt={updatedAt} refreshing={refreshing} onRefresh={onReload} />
            <ActiveToggle target={target} />
          </>
        }
      />

      {backgroundError ? <StaleDataBanner error={backgroundError} onRetry={onReload} /> : null}
      {!target.active ? (
        <div className="banner banner-info" role="status" style={{ marginBottom: 16 }}>
          <Icon name="pause" />
          <span>Monitoring is paused since <RelativeTime iso={target.updatedAt} />. The worker does not check this website until you resume it. Its history is kept.</span>
        </div>
      ) : null}

      <div className="stack">
        <section className="card" aria-label="Current state">
          <dl className="kv kv-4" style={{ margin: 0 }}>
            <Metric label="Response time" hint="Latest check" loading={loadingDetails}>{formatMs(latest?.responseTimeMs)}</Metric>
            <Metric label="HTTP status" hint="Latest check" loading={loadingDetails}>
              {latest ? (latest.statusCode !== null ? <span className="mono">{latest.statusCode}</span> : describeScan(latest)) : "—"}
            </Metric>
            <Metric label="Uptime" hint="Last 24 h" loading={loadingDetails}>{healthError ? "—" : formatPercent(health?.uptimePercentage)}</Metric>
            <Metric label="Avg. response" hint="Last 24 h, successful" loading={loadingDetails}>{healthError ? "—" : formatMs(health?.averageResponseTimeMs)}</Metric>
            <Metric label="Failures in a row" loading={loadingDetails}>{healthError || !health ? "—" : health.consecutiveFailures}</Metric>
            <Metric label="Last check" loading={loadingDetails}>{latest ? <RelativeTime iso={latest.scannedAt} /> : "Never"}</Metric>
            <Metric label="Last successful check" loading={loadingDetails}>
              {lastSuccess ? <RelativeTime iso={lastSuccess.scannedAt} /> : scans && scans.length > 0 ? <span className="muted" style={{ fontSize: 13 }}>Not in the last {scans.length} checks</span> : "—"}
            </Metric>
            <Metric label="Monitoring since">
              <time dateTime={target.createdAt} title={formatDateTime(target.createdAt)}>{new Date(target.createdAt).toLocaleDateString()}</time>
            </Metric>
          </dl>
        </section>

        {healthError ? <div className="banner banner-error" role="alert"><Icon name="alert" />Health summary unavailable: {errorMessage(healthError)}</div> : null}

        {scansError ? (
          <div className="card"><ErrorState error={scansError} title="Could not load the check history" onRetry={onReload} /></div>
        ) : scans === null ? (
          <div className="card card-body"><Skeleton height={120} /></div>
        ) : scans.length === 0 ? (
          <div className="card">
            <EmptyState icon="clock" title={target.active ? "Waiting for the first check" : "No checks recorded"}>
              {target.active ? "The worker checks every active monitor every few seconds. This page refreshes by itself." : "Resume monitoring to start checking this website."}
            </EmptyState>
          </div>
        ) : (
          <>
            <section className="card" aria-labelledby="history-title">
              <div className="card-header">
                <h2 id="history-title">Check history</h2>
                <span className="muted">Last {scans.length} checks</span>
              </div>
              <div className="card-body"><CheckBar scans={scans} slots={MAX_SCAN_LIMIT} /></div>
            </section>
            <section className="card" aria-labelledby="chart-title">
              <div className="card-header">
                <h2 id="chart-title">Response time</h2>
                <span className="muted">Red points are failed checks</span>
              </div>
              <div className="card-body"><ResponseTimeChart scans={scans} /></div>
            </section>
            <ChecksTable scans={scans} />
          </>
        )}

        <section className="card" aria-labelledby="danger-title">
          <div className="card-header"><h2 id="danger-title">Delete monitor</h2><span className="nav-tag">Not available</span></div>
          <div className="card-body">
            <p className="muted">
              The SitePulse API has no endpoint to delete a monitor yet. To stop checking this website, pause it: the worker skips it
              and its history is kept.
            </p>
          </div>
        </section>
      </div>
    </>
  );
}

function Metric({ label, hint, loading = false, children }: { label: string; hint?: string; loading?: boolean; children: ReactNode }) {
  return (
    <div>
      <dt>{label}</dt>
      <dd>{loading ? <Skeleton width={70} height={18} /> : children}</dd>
      {hint ? <dd className="stat-hint" style={{ margin: 0 }}>{hint}</dd> : null}
    </div>
  );
}

function ChecksTable({ scans }: { scans: Scan[] }) {
  const [showAll, setShowAll] = useState(false);
  const rows = showAll ? scans : scans.slice(0, TABLE_PREVIEW);
  return (
    <section className="card" aria-labelledby="checks-title">
      <div className="card-header">
        <h2 id="checks-title">Recent checks</h2>
        {scans.length > TABLE_PREVIEW ? (
          <button type="button" className="btn btn-sm" onClick={() => setShowAll((v) => !v)} aria-expanded={showAll}>
            {showAll ? `Show latest ${TABLE_PREVIEW}` : `Show all ${scans.length}`}
          </button>
        ) : null}
      </div>
      <div className="table-wrap">
        <table className="table">
          <thead>
            <tr>
              <th scope="col">Time</th>
              <th scope="col">Result</th>
              <th scope="col">Details</th>
              <th scope="col" className="num">Response time</th>
            </tr>
          </thead>
          <tbody>
            {rows.map((scan) => (
              <tr key={scan.id}>
                <td className="nowrap"><time dateTime={scan.scannedAt}>{formatDateTime(scan.scannedAt)}</time></td>
                <td>
                  <span style={{ display: "inline-flex", gap: 8, alignItems: "center" }}>
                    <StatusDot status={scan.available ? "up" : "down"} />
                    {scan.available ? "Available" : "Failed"}
                  </span>
                </td>
                <td className="mono">{describeScan(scan)}</td>
                <td className="num">{formatMs(scan.responseTimeMs)}</td>
              </tr>
            ))}
          </tbody>
        </table>
      </div>
    </section>
  );
}

/** Pause (with confirmation) or resume monitoring with PATCH /targets/:id {active}. */
function ActiveToggle({ target }: { target: MonitoredTarget }) {
  const [confirming, setConfirming] = useState(false);
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState<string | null>(null);

  const apply = async (active: boolean) => {
    setBusy(true);
    setError(null);
    try {
      const updated = await sitepulseApi.setTargetActive(target.id, active);
      setResourceData(`monitor:${target.id}`, updated);
      invalidateResources("monitor");
      setConfirming(false);
    } catch (err) {
      setError(errorMessage(err));
    } finally {
      setBusy(false);
    }
  };

  if (!target.active) {
    return (
      <>
        <button type="button" className="btn btn-primary" onClick={() => apply(true)} disabled={busy}>
          <Icon name="play" size={14} /> {busy ? "Resuming…" : "Resume monitoring"}
        </button>
        {error ? <span className="field-error" role="alert">{error}</span> : null}
      </>
    );
  }

  return (
    <>
      <button type="button" className="btn" onClick={() => { setError(null); setConfirming(true); }}>
        <Icon name="pause" size={14} /> Pause
      </button>
      <ConfirmDialog
        open={confirming}
        title="Pause monitoring?"
        description={<>SitePulse stops checking <strong>{displayUrl(target.url)}</strong> until you resume it. Its check history is kept.</>}
        confirmLabel="Pause monitoring"
        busy={busy}
        error={error}
        onConfirm={() => apply(false)}
        onCancel={() => setConfirming(false)}
      />
    </>
  );
}
