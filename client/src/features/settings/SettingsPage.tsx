import { useState } from "react";
import { PageHeader } from "../../components/PageHeader";
import { Icon } from "../../components/Icon";
import { Spinner } from "../../components/feedback";
import { useThemeContext } from "../../app/theme-context";
import { API_BASE_URL, ApiError, errorMessage } from "../../services/api-client";
import { sitepulseApi } from "../../services/sitepulse-api";
import type { ThemePreference } from "../../services/theme";

type CheckResult = { ok: boolean; message: string };

const THEMES: { value: ThemePreference; label: string }[] = [
  { value: "system", label: "System" },
  { value: "light", label: "Light" },
  { value: "dark", label: "Dark" },
];

export function SettingsPage() {
  const { preference, setPreference } = useThemeContext();
  const [checking, setChecking] = useState(false);
  const [results, setResults] = useState<{ liveness: CheckResult; readiness: CheckResult } | null>(null);

  const runChecks = async () => {
    setChecking(true);
    const [liveness, readiness] = await Promise.allSettled([sitepulseApi.getLiveness(), sitepulseApi.getReadiness()]);
    setResults({
      liveness: liveness.status === "fulfilled" ? { ok: true, message: "The API process is running." } : { ok: false, message: errorMessage(liveness.reason) },
      readiness:
        readiness.status === "fulfilled"
          ? { ok: true, message: "The API can reach its PostgreSQL database." }
          : {
              ok: false,
              message: readiness.reason instanceof ApiError && readiness.reason.status === 503 ? "The API is running but cannot reach its database." : errorMessage(readiness.reason),
            },
    });
    setChecking(false);
  };

  return (
    <>
      <PageHeader title="Settings" description="Preferences of this browser and the connection to the SitePulse API." />
      <div className="stack" style={{ maxWidth: 760 }}>
        <section className="card" aria-labelledby="appearance-title">
          <div className="card-header"><h2 id="appearance-title">Appearance</h2></div>
          <div className="card-body" style={{ display: "flex", justifyContent: "space-between", gap: 16, alignItems: "center", flexWrap: "wrap" }}>
            <div>
              <div style={{ fontWeight: 550 }}>Theme</div>
              <div className="muted" style={{ fontSize: 13 }}>Stored in this browser only.</div>
            </div>
            <div className="segmented" role="group" aria-label="Theme">
              {THEMES.map((t) => (
                <button key={t.value} type="button" aria-pressed={preference === t.value} onClick={() => setPreference(t.value)}>{t.label}</button>
              ))}
            </div>
          </div>
        </section>

        <section className="card" aria-labelledby="api-title">
          <div className="card-header">
            <h2 id="api-title">API connection</h2>
            <button type="button" className="btn btn-sm" onClick={runChecks} disabled={checking}>
              {checking ? <Spinner /> : <Icon name="refresh" size={14} />} Run checks
            </button>
          </div>
          <div className="card-body stack" style={{ gap: 12 }}>
            <div>
              <div className="muted" style={{ fontSize: 12 }}>API base URL (set at build time with <code>VITE_API_BASE_URL</code>)</div>
              <div className="mono">{API_BASE_URL}</div>
            </div>
            {results ? (
              <ul className="notice-list" aria-live="polite" style={{ listStyle: "none", paddingLeft: 0 }}>
                <CheckLine name="GET /health" result={results.liveness} />
                <CheckLine name="GET /ready" result={results.readiness} />
              </ul>
            ) : (
              <p className="muted">Run the checks to test the API and its database connection from this browser.</p>
            )}
            <p className="muted" style={{ fontSize: 13 }}>Lists refresh every 15 seconds while the page is visible.</p>
          </div>
        </section>

        <section className="card" aria-labelledby="unavailable-title">
          <div className="card-header"><h2 id="unavailable-title">Not available in this version</h2></div>
          <div className="card-body">
            <ul className="notice-list">
              <li>
                <strong>Authentication and users.</strong> The API has no authentication. Anyone who can reach this dashboard can add and
                pause monitors, so expose it only on trusted networks.
              </li>
              <li>
                <strong>Notification channels.</strong> Alerts are configured in the infrastructure (Prometheus rules, Alertmanager and
                Slack), not in this application.
              </li>
              <li><strong>Check interval and timeout per monitor.</strong> The worker uses one interval and a 5 s timeout for every monitor.</li>
            </ul>
          </div>
        </section>
      </div>
    </>
  );
}

function CheckLine({ name, result }: { name: string; result: CheckResult }) {
  return (
    <li style={{ display: "flex", gap: 10, alignItems: "center" }}>
      <span className={`dot dot-${result.ok ? "up" : "down"}`} aria-hidden="true" />
      <span className="mono" style={{ minWidth: 100 }}>{name}</span>
      <span>{result.ok ? "OK" : "Failed"}: {result.message}</span>
    </li>
  );
}
