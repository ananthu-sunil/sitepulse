#!/usr/bin/env python3
"""Regression checks for SitePulse alerting (Prometheus rules -> Alertmanager -> Slack).

promtool and amtool prove the files are valid. This script checks the decisions they cannot:

  * infra/helm/observability/rules/ has the ten SitePulse alerts, each with a severity
    (warning or critical), a component, a "for" duration, a summary, a description and a
    runbook_url that points at an existing section of the observability README;
  * every metric in every expression is one that exists (the SitePulse metrics registered in
    server/src/metrics and worker/src/metrics, the enabled kube-state-metrics series, `up`);
  * every ratio has a minimum-traffic guard (no alert on 1 failed request out of 1);
  * alertmanager.yml exists, routes critical and warning alerts to existing receivers, sets the
    grouping timers, inhibits warnings while a critical alert of the same component fires, and
    reads the Slack webhook only from a file (api_url_file), never inline (api_url);
  * no Slack webhook URL is committed anywhere in the repository.

The rendered chart (Secret mount, ClusterIP Service, Prometheus wiring) is checked by
check-argocd.py. Usage: check-alerting.py. Needs PyYAML. Never prints a webhook URL.
"""

import importlib.util
import pathlib
import re
import subprocess
import sys

import yaml

ROOT = pathlib.Path(__file__).resolve().parents[2]
CHART = ROOT / "infra" / "helm" / "observability"
RULES_DIR = CHART / "rules"
ALERTMANAGER_CONFIG = CHART / "alertmanager" / "alertmanager.yml"
README = CHART / "README.md"
RUNBOOK_BASE = "https://github.com/ananthu-sunil/sitepulse/blob/main/infra/helm/observability/README.md#"
WEBHOOK_FILE = "/etc/alertmanager-secrets/slack-webhook-url"

EXPECTED_ALERTS = {
    "PrometheusTargetMissing",
    "SitePulseAPIDown",
    "SitePulseWorkerMetricsDown",
    "SitePulseDeploymentReplicasUnavailable",
    "SitePulseContainerRestarting",
    "SitePulseHighAPIErrorRate",
    "SitePulseHighAPILatency",
    "SitePulseWorkerHeartbeatMissing",
    "SitePulseWorkerScanStalled",
    "SitePulseHighScanFailureRate",
}
# Ratio alerts: each needs a second condition with a minimum number of events.
RATIO_ALERTS = {"SitePulseHighAPIErrorRate", "SitePulseHighAPILatency", "SitePulseHighScanFailureRate"}
SEVERITIES = {"warning", "critical"}
# Anything that looks like a real Slack webhook (incoming webhooks, workflow triggers).
WEBHOOK_PATTERN = re.compile(r"hooks\.slack\.com/(services|workflows|triggers)/[A-Za-z0-9_-]+/[A-Za-z0-9_-]+")

failures = []


def check(condition, message):
    print(("ok   - " if condition else "FAIL - ") + message)
    if not condition:
        failures.append(message)


def load_dashboard_check():
    """Reuses the metric inventory of check-grafana-dashboard.py, so both checks agree."""
    path = pathlib.Path(__file__).with_name("check-grafana-dashboard.py")
    sys.dont_write_bytecode = True  # no __pycache__ in the working tree
    spec = importlib.util.spec_from_file_location("check_grafana_dashboard", path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def github_anchors(markdown):
    anchors = set()
    for line in markdown.splitlines():
        match = re.match(r"^#{1,6}\s+(.*)$", line)
        if match:
            text = re.sub(r"[^\w\- ]", "", match.group(1).strip().lower())
            anchors.add(text.replace(" ", "-"))
    return anchors


def check_rules(dashboards):
    files = sorted(RULES_DIR.glob("*.yml"))
    check(bool(files), f"{RULES_DIR.relative_to(ROOT)} contains rule files")

    allowed = dashboards.allowed_names()
    words = dashboards.PROMQL_WORDS | {"absent", "humanize"}
    anchors = github_anchors(README.read_text(encoding="utf-8")) if README.is_file() else set()
    seen = {}

    for path in files:
        rel = path.relative_to(ROOT)
        document = yaml.safe_load(path.read_text(encoding="utf-8")) or {}
        groups = document.get("groups") or []
        check(bool(groups), f"{rel} has rule groups")
        for group in groups:
            for rule in group.get("rules") or []:
                name = rule.get("alert")
                if not name:
                    check(False, f"{rel}: every rule is an alerting rule (found a recording rule)")
                    continue
                check(name not in seen, f"alert {name} is defined once")
                seen[name] = rule
                labels = rule.get("labels") or {}
                notes = rule.get("annotations") or {}
                check(labels.get("severity") in SEVERITIES, f"{name} has severity warning or critical ({labels.get('severity')})")
                check(bool(labels.get("component")), f"{name} has a component label (used by inhibition)")
                check(bool(rule.get("for")), f"{name} has a 'for' duration (no alert on a single bad evaluation)")
                check(bool(notes.get("summary")) and bool(notes.get("description")), f"{name} has a summary and a description")
                runbook = notes.get("runbook_url", "")
                check(runbook == RUNBOOK_BASE + name.lower() and name.lower() in anchors,
                      f"{name} runbook_url points at the README section #{name.lower()}")
                expr = rule.get("expr", "")
                unknown = sorted(dashboards.metric_names(expr) - allowed - words)
                check(not unknown, f"{name} uses only metrics that exist" + (f" (unknown: {', '.join(unknown)})" if unknown else ""))
                if name in RATIO_ALERTS:
                    check(re.search(r"\band\b[\s\S]*increase\([\s\S]*\)\s*>=\s*\d+", expr) is not None,
                          f"{name} has a minimum-traffic guard (and ... increase(...) >= N)")

    check(set(seen) == EXPECTED_ALERTS, "the rules define exactly the expected alerts: " + ", ".join(sorted(seen)))


def check_alertmanager():
    check(ALERTMANAGER_CONFIG.is_file(), f"{ALERTMANAGER_CONFIG.relative_to(ROOT)} exists")
    if not ALERTMANAGER_CONFIG.is_file():
        return
    config = yaml.safe_load(ALERTMANAGER_CONFIG.read_text(encoding="utf-8")) or {}
    route = config.get("route") or {}
    receivers = {r.get("name"): r for r in config.get("receivers") or []}

    def route_receivers(node):
        yield node.get("receiver")
        for child in node.get("routes") or []:
            yield from route_receivers(child)

    used = [r for r in route_receivers(route) if r]
    check(bool(route.get("receiver")), f"the route has a default receiver ({route.get('receiver')})")
    check(all(r in receivers for r in used), "every receiver used by the route exists: " + ", ".join(used))
    check(all(route.get(k) for k in ("group_by", "group_wait", "group_interval", "repeat_interval")),
          "the route sets group_by, group_wait, group_interval and repeat_interval")
    by_severity = {}
    for child in route.get("routes") or []:
        for matcher in child.get("matchers") or []:
            match = re.fullmatch(r'severity="(\w+)"', matcher.replace(" ", ""))
            if match:
                by_severity[match.group(1)] = child.get("receiver")
    check(set(by_severity) == SEVERITIES, "critical and warning alerts each have their own route")

    inhibit = config.get("inhibit_rules") or []
    check(any(r.get("source_matchers") == ['severity="critical"'] and r.get("target_matchers") == ['severity="warning"']
              and r.get("equal") == ["component"] for r in inhibit),
          "a critical alert inhibits the warnings of the same component")

    global_config = config.get("global") or {}
    check(not any(k in global_config for k in ("slack_api_url", "slack_api_url_file")),
          "no global Slack URL (each receiver reads the webhook from the Secret file)")
    slack = [s for r in receivers.values() for s in r.get("slack_configs") or []]
    check(bool(slack), f"there are Slack receivers ({len(slack)} slack_configs)")
    check(all("api_url" not in s for s in slack), "no slack_configs has an inline api_url")
    check(all(s.get("api_url_file") == WEBHOOK_FILE for s in slack),
          f"every slack_configs reads the webhook from {WEBHOOK_FILE} (the mounted Secret)")
    check(all(s.get("send_resolved") is True for s in slack), "every Slack receiver also reports resolved alerts")
    other = sorted({k for r in receivers.values() for k in r if k.endswith("_configs") and k != "slack_configs"})
    check(not other, "Slack is the only notification integration" + (f" (also: {', '.join(other)})" if other else ""))


def check_no_webhook_committed():
    try:
        tracked = subprocess.run(["git", "ls-files", "-z"], cwd=ROOT, capture_output=True, check=True).stdout.split(b"\0")
    except (OSError, subprocess.CalledProcessError) as error:
        check(False, f"git ls-files works ({error})")
        return
    offenders = []
    for name in filter(None, tracked):
        path = ROOT / name.decode()
        try:
            if path.is_file() and WEBHOOK_PATTERN.search(path.read_text(encoding="utf-8", errors="ignore")):
                offenders.append(name.decode())
        except OSError:
            continue
    # Only the file names are printed, never the matching text.
    check(not offenders, "no Slack webhook URL is committed" + (f" (found in: {', '.join(offenders)})" if offenders else ""))


def main():
    if len(sys.argv) != 1:
        sys.exit(__doc__)
    dashboards = load_dashboard_check()
    print("# Alert rules")
    check_rules(dashboards)
    print("\n# Alertmanager configuration")
    check_alertmanager()
    print("\n# Secrets")
    check_no_webhook_committed()

    print()
    if failures:
        print(f"{len(failures)} check(s) failed.")
        sys.exit(1)
    print("All alerting checks passed.")


if __name__ == "__main__":
    main()
