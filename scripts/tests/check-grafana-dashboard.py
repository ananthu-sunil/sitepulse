#!/usr/bin/env python3
"""Checks the Git-managed Grafana dashboards in infra/helm/observability/dashboards.

  * every file is valid JSON with a fixed uid, title, refresh and time range;
  * every panel and query uses the provisioned datasource uid "sitepulse-prometheus";
  * every metric name in every query is one that exists: the SitePulse metrics implemented in
    server/src/metrics and worker/src/metrics, the enabled kube-state-metrics series, or `up`
    (no invented metrics, no CPU/memory metrics that nothing here exports);
  * the dashboard covers the expected API, worker and Kubernetes metrics;
  * with --prometheus-url, every query is parsed by a real Prometheus (/api/v1/query), so PromQL
    syntax errors fail the check. An empty result is fine: no data is needed, only valid queries.

Usage: check-grafana-dashboard.py [--prometheus-url http://127.0.0.1:9090]
Standard library only.
"""

import json
import pathlib
import re
import sys
import urllib.error
import urllib.parse
import urllib.request

ROOT = pathlib.Path(__file__).resolve().parents[2]
DASHBOARD_DIR = ROOT / "infra" / "helm" / "observability" / "dashboards"
DATASOURCE_UID = "sitepulse-prometheus"

# Histograms expose _bucket/_sum/_count series.
APP_METRICS = {
    "sitepulse_http_requests_total": "counter",
    "sitepulse_http_request_duration_seconds": "histogram",
    "sitepulse_http_requests_in_progress": "gauge",
    "sitepulse_scans_total": "counter",
    "sitepulse_scan_duration_seconds": "histogram",
    "sitepulse_worker_last_scan_timestamp_seconds": "gauge",
    "sitepulse_worker_last_successful_scan_timestamp_seconds": "gauge",
    "sitepulse_worker_last_heartbeat_timestamp_seconds": "gauge",
}
KSM_METRICS = {
    "kube_pod_status_phase",
    "kube_pod_container_status_restarts_total",
    "kube_deployment_spec_replicas",
    "kube_deployment_status_replicas_available",
    "kube_persistentvolumeclaim_status_phase",
}
OTHER_METRICS = {"up"}

REQUIRED = {
    "sitepulse_http_requests_total",
    "sitepulse_http_request_duration_seconds_bucket",
    "sitepulse_http_requests_in_progress",
    "sitepulse_scans_total",
    "sitepulse_scan_duration_seconds_bucket",
    "sitepulse_worker_last_scan_timestamp_seconds",
    "sitepulse_worker_last_successful_scan_timestamp_seconds",
    "sitepulse_worker_last_heartbeat_timestamp_seconds",
    "kube_pod_status_phase",
    "kube_deployment_spec_replicas",
    "kube_deployment_status_replicas_available",
    "kube_pod_container_status_restarts_total",
    "kube_persistentvolumeclaim_status_phase",
    "up",
}

PROMQL_WORDS = {
    "sum", "max", "min", "avg", "count", "rate", "increase", "irate", "by", "without", "on", "ignoring",
    "group_left", "group_right", "histogram_quantile", "time", "vector", "clamp_min", "clamp_max", "and",
    "or", "unless", "bool", "offset", "le", "abs", "topk", "bottomk", "label_replace", "sort", "sort_desc",
}

failures = []


def check(condition, message):
    print(("ok   - " if condition else "FAIL - ") + message)
    if not condition:
        failures.append(message)


def allowed_names():
    names = set(OTHER_METRICS) | KSM_METRICS
    for name, kind in APP_METRICS.items():
        names |= {name, f"{name}_bucket", f"{name}_sum", f"{name}_count"} if kind == "histogram" else {name}
    return names


def metric_names(expr):
    # Remove strings and label matchers/grouping, then take identifiers that are not PromQL words.
    stripped = re.sub(r'"[^"]*"', "", expr)
    stripped = re.sub(r"\{[^}]*\}", "", stripped)
    stripped = re.sub(r"\b(by|without|on|ignoring)\s*\([^)]*\)", "", stripped)
    stripped = re.sub(r"\[[^\]]*\]", "", stripped)
    tokens = re.findall(r"[a-zA-Z_:][a-zA-Z0-9_:]*", stripped)
    return {t for t in tokens if t not in PROMQL_WORDS and not re.fullmatch(r"e\d*", t)}


def implemented_in_code():
    """Metric names that the application code really registers (guards against renames)."""
    found = set()
    for path in list((ROOT / "server" / "src" / "metrics").glob("*.ts")) + list((ROOT / "worker" / "src" / "metrics").glob("*.ts")):
        if path.name.endswith(".test.ts"):
            continue
        found |= set(re.findall(r'name:\s*"(sitepulse_[a-z0-9_]+)"', path.read_text(encoding="utf-8")))
    return found


def walk_panels(panels):
    for panel in panels:
        yield panel
        yield from walk_panels(panel.get("panels") or [])


def query_prometheus(base, expr):
    data = urllib.parse.urlencode({"query": expr}).encode()
    try:
        with urllib.request.urlopen(base.rstrip("/") + "/api/v1/query", data=data, timeout=10) as response:
            return json.load(response).get("status") == "success", ""
    except urllib.error.HTTPError as error:
        body = json.loads(error.read() or b"{}")
        return False, body.get("error", str(error))


def main():
    args = sys.argv[1:]
    prometheus_url = None
    if args[:1] == ["--prometheus-url"] and len(args) == 2:
        prometheus_url = args[1]
    elif args:
        sys.exit(__doc__)

    code_metrics = implemented_in_code()
    check(set(APP_METRICS) == code_metrics,
          "the SitePulse metrics known to this check are exactly the ones registered in server/ and worker/ ("
          + ", ".join(sorted(code_metrics)) + ")")

    files = sorted(DASHBOARD_DIR.glob("*.json"))
    check(bool(files), f"{DASHBOARD_DIR.relative_to(ROOT)} contains dashboards")
    allowed = allowed_names()
    used = set()
    uids = set()

    for path in files:
        rel = path.relative_to(ROOT)
        try:
            dashboard = json.loads(path.read_text(encoding="utf-8"))
        except json.JSONDecodeError as error:
            check(False, f"{rel} is valid JSON ({error})")
            continue
        check(True, f"{rel} is valid JSON")
        uid = dashboard.get("uid")
        check(bool(uid) and uid not in uids, f"{rel} has a unique fixed uid ({uid})")
        uids.add(uid)
        check(bool(dashboard.get("title")), f"{rel} has a title ({dashboard.get('title')})")
        check(dashboard.get("refresh") == "30s" and dashboard.get("time", {}).get("from") == "now-1h",
              f"{rel} refreshes every 30s and defaults to the last hour")
        check("id" not in dashboard or dashboard["id"] is None, f"{rel} has no instance-specific numeric id")

        panels = [p for p in walk_panels(dashboard.get("panels") or []) if p.get("type") != "row"]
        check(bool(panels), f"{rel} has panels ({len(panels)})")
        ids = [p.get("id") for p in panels]
        check(len(ids) == len(set(ids)), f"{rel} panel ids are unique")

        for panel in panels:
            title = panel.get("title", "?")
            check((panel.get("datasource") or {}).get("uid") == DATASOURCE_UID,
                  f"panel '{title}' uses datasource {DATASOURCE_UID}")
            check(bool(panel.get("description")), f"panel '{title}' has a description")
            check(bool((panel.get("fieldConfig") or {}).get("defaults", {}).get("unit")), f"panel '{title}' has a unit")
            targets = panel.get("targets") or []
            check(bool(targets), f"panel '{title}' has queries")
            for target in targets:
                expr = target.get("expr", "")
                check((target.get("datasource") or {}).get("uid") == DATASOURCE_UID and bool(expr),
                      f"panel '{title}' query {target.get('refId')} uses {DATASOURCE_UID}")
                names = metric_names(expr)
                unknown = sorted(names - allowed)
                check(not unknown, f"panel '{title}' query {target.get('refId')} uses only known metrics"
                      + (f" (unknown: {', '.join(unknown)})" if unknown else ""))
                used |= names
                if prometheus_url:
                    # Grafana's interval variables are not PromQL; substitute a real duration.
                    promql = expr.replace("$__rate_interval", "1m").replace("$__interval", "15s")
                    ok, error = query_prometheus(prometheus_url, promql)
                    check(ok, f"panel '{title}' query {target.get('refId')} is valid PromQL" + (f": {error}" if error else ""))

    missing = sorted(REQUIRED - used)
    check(not missing, "the dashboards use every expected API, worker and Kubernetes metric"
          + (f" (missing: {', '.join(missing)})" if missing else ""))
    check(not any(n.startswith(("node_", "container_cpu", "container_memory")) for n in used),
          "no node/container CPU or memory metrics (Node Exporter and cAdvisor are not deployed)")

    print()
    if failures:
        print(f"{len(failures)} check(s) failed.")
        sys.exit(1)
    print("All Grafana dashboard checks passed.")


if __name__ == "__main__":
    main()
