#!/usr/bin/env python3
"""Policy checks for the Argo CD configuration and the Helm chart it deploys.

Schema validation (kubeconform) proves the manifests are well formed. This script checks the
decisions that keep the GitOps setup safe and that a schema cannot express:

  * the Application points at this repository, main, the chart and values-kind.yaml;
  * automated sync, self-heal and pruning are on, and the Application cannot cascade-delete;
  * the AppProject allows one repository, one namespace, no cluster-scoped resources and no
    Secrets, yet every kind the chart renders;
  * the rendered chart (with values-kind.yaml, as Argo CD renders it) has the sync waves
    ConfigMaps -1 < PostgreSQL 0 < migration hook 1 < server/worker 2 < client 3, the migration
    Job is a Sync hook that is recreated on every sync, the PVC can never be pruned or deleted,
    and no Secret is rendered.

The observability Application and AppProject (Prometheus + kube-state-metrics) are checked too:

  * the Application points at main, infra/helm/observability and only the observability
    namespace, through its own AppProject, without a cascading-delete finalizer;
  * that AppProject allows one repository and one namespace, exactly ClusterRole and
    ClusterRoleBinding as cluster-scoped kinds, only the namespaced kinds the chart needs, no
    Secrets and no wildcards; the original AppProject is unchanged;
  * the rendered observability chart contains exactly Prometheus, kube-state-metrics and Grafana (no
    other monitoring component), Grafana's provisioned datasource and dashboards, its admin Secret
    reference and protected PVC, ClusterIP Services only, pinned images, a protected Prometheus PVC,
    read-only kube-state-metrics RBAC without Secrets, bound only to its own ServiceAccount, a
    scrape configuration with the five expected jobs, the alert rules mounted and loaded, and
    Alertmanager wired to Prometheus, ClusterIP only, without a PVC, with the Slack webhook read
    only from the hand-made Secret alertmanager-slack.

Usage: check-argocd.py <rendered-sitepulse.yaml> <rendered-observability.yaml>
Needs PyYAML. Never prints Secret contents (the charts contain none; it fails if one appears).
"""

import pathlib
import re
import sys

import yaml

ROOT = pathlib.Path(__file__).resolve().parents[2]
ARGOCD_DIR = ROOT / "infra" / "argocd"
REPO_URL = "https://github.com/ananthu-sunil/sitepulse.git"
CHART_PATH = "infra/helm/sitepulse"
NAMESPACE = "sitepulse"
IN_CLUSTER = "https://kubernetes.default.svc"

APP_NAME = "sitepulse"
OBS_APP_NAME = "sitepulse-observability"
OBS_PROJECT_NAME = "sitepulse-observability"
OBS_CHART_PATH = "infra/helm/observability"
OBS_NAMESPACE = "observability"
OBS_CLUSTER_KINDS = {("rbac.authorization.k8s.io", "ClusterRole"), ("rbac.authorization.k8s.io", "ClusterRoleBinding")}
OBS_NAMESPACED_KINDS = {("", "ConfigMap"), ("", "PersistentVolumeClaim"), ("", "Service"), ("", "ServiceAccount"), ("apps", "Deployment")}
# Everything the observability chart may render: Prometheus (with its alert rules), kube-state-metrics,
# Grafana and Alertmanager, nothing else.
OBS_EXPECTED = {
    "ConfigMap/prometheus-config",
    "PersistentVolumeClaim/prometheus-data",
    "Service/prometheus",
    "Deployment/prometheus",
    "ServiceAccount/kube-state-metrics",
    "ClusterRole/sitepulse-kube-state-metrics",
    "ClusterRoleBinding/sitepulse-kube-state-metrics",
    "Service/kube-state-metrics",
    "Deployment/kube-state-metrics",
    "PersistentVolumeClaim/grafana-data",
    "Service/grafana",
    "Deployment/grafana",
    "ConfigMap/grafana-datasources",
    "ConfigMap/grafana-dashboard-providers",
    "ConfigMap/grafana-dashboards",
    "ConfigMap/prometheus-rules",
    "ConfigMap/alertmanager-config",
    "Service/alertmanager",
    "Deployment/alertmanager",
}
OBS_IMAGES = {
    "prometheus": "quay.io/prometheus/prometheus",
    "kube-state-metrics": "registry.k8s.io/kube-state-metrics/kube-state-metrics",
    "grafana": "grafana/grafana",
    "alertmanager": "quay.io/prometheus/alertmanager",
}
GRAFANA_DATASOURCE_UID = "sitepulse-prometheus"
GRAFANA_DATASOURCE_URL = "http://prometheus.observability.svc.cluster.local:9090"
GRAFANA_ADMIN_SECRET = ("grafana-admin", "admin-password")
OBS_SCRAPE_TARGETS = {
    "prometheus": "localhost:9090",
    "sitepulse-server": "server.sitepulse.svc.cluster.local:3000",
    "sitepulse-worker": "worker-metrics.sitepulse.svc.cluster.local:9464",
    "kube-state-metrics": "kube-state-metrics.observability.svc.cluster.local:8080",
    "alertmanager": "alertmanager.observability.svc.cluster.local:9093",
}
ALERTMANAGER_TARGET = "alertmanager.observability.svc.cluster.local:9093"
SLACK_SECRET = ("alertmanager-slack", "webhook-url")
SLACK_WEBHOOK_FILE = "/etc/alertmanager-secrets/slack-webhook-url"
READ_ONLY_VERBS = {"get", "list", "watch"}

WAVE = "argocd.argoproj.io/sync-wave"
HOOK = "argocd.argoproj.io/hook"
HOOK_DELETE = "argocd.argoproj.io/hook-delete-policy"
SYNC_OPTIONS = "argocd.argoproj.io/sync-options"

# kind/name -> expected sync wave. The order is the migration safety contract.
EXPECTED_WAVES = {
    "ConfigMap/sitepulse-config": "-1",
    "ConfigMap/sitepulse-scripts": "-1",
    "PersistentVolumeClaim/postgres-data": "0",
    "Service/postgres": "0",
    "Deployment/postgres": "0",
    "Job/sitepulse-migrate-1": "1",
    "Service/server": "2",
    "Deployment/server": "2",
    "Deployment/worker": "2",
    "Service/worker-metrics": "2",
    "Service/client": "3",
    "Deployment/client": "3",
}

failures = []


def check(condition, message):
    print(("ok   - " if condition else "FAIL - ") + message)
    if not condition:
        failures.append(message)


def load_all(path):
    with open(path, encoding="utf-8-sig") as handle:
        return [doc for doc in yaml.safe_load_all(handle) if doc]


def annotations(doc):
    return (doc.get("metadata") or {}).get("annotations") or {}


def group_kind_set(entries):
    return {(entry.get("group", ""), entry.get("kind")) for entry in entries or []}


def no_finalizer(app):
    return not any("resources-finalizer" in f for f in app["metadata"].get("finalizers") or [])


def main():
    if len(sys.argv) != 3:
        sys.exit(__doc__)

    argocd_docs = []
    for path in sorted(ARGOCD_DIR.glob("*.yaml")):
        argocd_docs.extend(load_all(path))
    rendered = load_all(sys.argv[1])
    obs_rendered = load_all(sys.argv[2])

    apps = {d["metadata"]["name"]: d for d in argocd_docs if d.get("kind") == "Application"}
    projects = {d["metadata"]["name"]: d for d in argocd_docs if d.get("kind") == "AppProject"}
    other = sorted({d.get("kind") for d in argocd_docs} - {"Application", "AppProject"})
    check(set(apps) == {APP_NAME, OBS_APP_NAME},
          f"infra/argocd has exactly the Applications {APP_NAME} and {OBS_APP_NAME} (found: {', '.join(sorted(apps))})")
    check(set(projects) == {APP_NAME, OBS_PROJECT_NAME},
          f"infra/argocd has exactly the AppProjects {APP_NAME} and {OBS_PROJECT_NAME} (found: {', '.join(sorted(projects))})")
    check(not other, "infra/argocd contains only Applications and AppProjects" + (f" (also: {', '.join(other)})" if other else ""))
    if APP_NAME not in apps or APP_NAME not in projects:
        sys.exit(1)
    app, project = apps[APP_NAME], projects[APP_NAME]

    print("\n# SitePulse application")

    # --- Application ---------------------------------------------------------------------
    spec = app.get("spec") or {}
    source = spec.get("source") or {}
    helm = source.get("helm") or {}
    sync = spec.get("syncPolicy") or {}
    automated = sync.get("automated") or {}

    check(app["metadata"].get("namespace") == "argocd", "Application lives in the argocd namespace")
    check(spec.get("project") == project["metadata"]["name"], "Application uses the SitePulse AppProject")
    check(source.get("repoURL") == REPO_URL, f"Application source is {REPO_URL}")
    check(source.get("targetRevision") == "main", "Application tracks the main branch")
    check(source.get("path") == CHART_PATH, f"Application path is {CHART_PATH}")
    check((ROOT / CHART_PATH / "Chart.yaml").is_file(), "the chart path exists in the repository")
    check(helm.get("valueFiles") == ["values-kind.yaml"], "Application uses exactly values-kind.yaml")
    check((ROOT / CHART_PATH / "values-kind.yaml").is_file(), "values-kind.yaml exists next to the chart")
    check(helm.get("releaseName") == "sitepulse", "Helm release name is sitepulse (matches existing selectors)")
    check(not any(k in helm for k in ("parameters", "values", "valuesObject", "fileParameters")),
          "Application sets no inline Helm values (all configuration comes from Git files)")
    check(spec.get("destination") == {"server": IN_CLUSTER, "namespace": NAMESPACE},
          f"Application destination is {IN_CLUSTER}, namespace {NAMESPACE}")
    check(automated.get("prune") is True, "automated sync with prune")
    check(automated.get("selfHeal") is True, "automated sync with self-heal")
    check("CreateNamespace=true" not in (sync.get("syncOptions") or []),
          "Application does not create the namespace (the Secret must exist first)")
    check(not any("resources-finalizer" in f for f in app["metadata"].get("finalizers") or []),
          "Application has no cascading-delete finalizer")

    # --- AppProject ----------------------------------------------------------------------
    pspec = project.get("spec") or {}
    whitelist = {(r.get("group", ""), r.get("kind")) for r in pspec.get("namespaceResourceWhitelist") or []}

    check(pspec.get("sourceRepos") == [REPO_URL], "AppProject allows only this repository")
    check(pspec.get("destinations") == [{"server": IN_CLUSTER, "namespace": NAMESPACE}],
          f"AppProject allows only namespace {NAMESPACE} on the local cluster")
    check(pspec.get("clusterResourceWhitelist") == [], "AppProject allows no cluster-scoped resources")
    check(not any(kind in ("*", "Secret") or group == "*" for group, kind in whitelist),
          "AppProject whitelist has no wildcard and no Secret")

    # --- Rendered chart ------------------------------------------------------------------
    by_key = {f"{d['kind']}/{d['metadata']['name']}": d for d in rendered}

    check(not any(d.get("kind") == "Secret" for d in rendered), "the chart renders no Secret")
    rendered_kinds = {(d["apiVersion"].split("/")[0] if "/" in d["apiVersion"] else "", d["kind"]) for d in rendered}
    missing = sorted(f"{g or 'core'}/{k}" for g, k in rendered_kinds - whitelist)
    check(not missing, "AppProject whitelist covers every rendered kind" + (f" (missing: {', '.join(missing)})" if missing else ""))
    check(set(by_key) == set(EXPECTED_WAVES), "rendered resources are exactly the expected set: " + ", ".join(sorted(by_key)))

    for key, wave in EXPECTED_WAVES.items():
        doc = by_key.get(key)
        check(doc is not None and annotations(doc).get(WAVE) == wave, f"{key} is in sync wave {wave}")

    job = by_key.get("Job/sitepulse-migrate-1") or {}
    check(annotations(job).get(HOOK) == "Sync", "migration Job is an Argo CD Sync hook (runs on every sync)")
    check(annotations(job).get(HOOK_DELETE) == "BeforeHookCreation",
          "migration Job is deleted before the next one is created (no immutable-field errors)")
    check("ttlSecondsAfterFinished" not in (job.get("spec") or {}),
          "migration Job has no ttlSecondsAfterFinished (Argo CD must be able to read its result)")
    check(not any(a.startswith("helm.sh/hook") for a in annotations(job)),
          "migration Job is not a Helm hook (keeps plain Helm ordering unchanged)")

    worker_service = (by_key.get("Service/worker-metrics") or {}).get("spec") or {}
    worker_dep = (by_key.get("Deployment/worker") or {}).get("spec") or {}
    worker_pod = (worker_dep.get("template") or {}).get("spec") or {}
    worker_ports = {p.get("name"): p.get("containerPort") for p in ((worker_pod.get("containers") or [{}])[0]).get("ports") or []}
    worker_env = {e.get("name"): e.get("value") for e in ((worker_pod.get("containers") or [{}])[0]).get("env") or []}
    check(worker_service.get("type") == "ClusterIP" and not any("nodePort" in p for p in worker_service.get("ports") or []),
          "Service/worker-metrics is ClusterIP only")
    check(worker_service.get("selector") == (worker_dep.get("selector") or {}).get("matchLabels"),
          "Service/worker-metrics selects exactly the worker Deployment's Pods")
    check(worker_service.get("ports") == [{"name": "metrics", "port": 9464, "targetPort": "metrics"}]
          and worker_ports.get("metrics") == 9464 and worker_env.get("WORKER_METRICS_PORT") == "9464",
          "worker metrics port 9464 agrees in the Service, the container port and WORKER_METRICS_PORT")

    pvc_options = annotations(by_key.get("PersistentVolumeClaim/postgres-data") or {}).get(SYNC_OPTIONS, "")
    check({"Prune=false", "Delete=false"} <= set(pvc_options.split(",")),
          "PostgreSQL PVC has Prune=false and Delete=false")

    for name, init in (("server", "wait-for-migrations"), ("worker", "wait-for-migrations"), ("client", "wait-for-server")):
        dep = by_key.get(f"Deployment/{name}") or {}
        pod = ((dep.get("spec") or {}).get("template") or {}).get("spec") or {}
        names = [c.get("name") for c in pod.get("initContainers") or []]
        check(init in names, f"Deployment/{name} keeps its {init} init container")
        selector = ((dep.get("spec") or {}).get("selector") or {}).get("matchLabels") or {}
        check(selector.get("app.kubernetes.io/instance") == helm.get("releaseName"),
              f"Deployment/{name} selector uses the Application release name")

    check_observability(apps.get(OBS_APP_NAME), projects.get(OBS_PROJECT_NAME), obs_rendered)

    print()
    if failures:
        print(f"{len(failures)} check(s) failed.")
        sys.exit(1)
    print("All Argo CD policy checks passed.")


def check_observability(app, project, rendered):
    print("\n# Observability (Prometheus, kube-state-metrics, Grafana, Alertmanager)")

    if app is None or project is None:
        check(False, "the observability Application and AppProject exist")
        return

    # --- Application ---------------------------------------------------------------------
    spec = app.get("spec") or {}
    source = spec.get("source") or {}
    helm = source.get("helm") or {}
    sync = spec.get("syncPolicy") or {}
    automated = sync.get("automated") or {}

    check(app["metadata"].get("namespace") == "argocd", "observability Application lives in the argocd namespace")
    check(spec.get("project") == OBS_PROJECT_NAME, f"observability Application uses its own AppProject {OBS_PROJECT_NAME}")
    check(source.get("repoURL") == REPO_URL, f"observability Application source is {REPO_URL}")
    check(source.get("targetRevision") == "main", "observability Application tracks the main branch")
    check(source.get("path") == OBS_CHART_PATH, f"observability Application path is {OBS_CHART_PATH}")
    check((ROOT / OBS_CHART_PATH / "Chart.yaml").is_file(), "the observability chart path exists in the repository")
    check(not any(k in helm for k in ("parameters", "values", "valuesObject", "fileParameters", "valueFiles")),
          "observability Application sets no Helm overrides (the chart's values.yaml is the configuration)")
    check(spec.get("destination") == {"server": IN_CLUSTER, "namespace": OBS_NAMESPACE},
          f"observability Application destination is {IN_CLUSTER}, namespace {OBS_NAMESPACE}")
    check(automated.get("prune") is True and automated.get("selfHeal") is True,
          "observability Application syncs automatically with prune and self-heal")
    check("CreateNamespace=true" not in (sync.get("syncOptions") or []),
          "observability Application does not create its namespace (manual prerequisite)")
    check(no_finalizer(app), "observability Application has no cascading-delete finalizer")

    # --- AppProject ----------------------------------------------------------------------
    pspec = project.get("spec") or {}
    namespaced = group_kind_set(pspec.get("namespaceResourceWhitelist"))
    cluster = group_kind_set(pspec.get("clusterResourceWhitelist"))

    check(pspec.get("sourceRepos") == [REPO_URL], "observability AppProject allows only this repository")
    check(pspec.get("destinations") == [{"server": IN_CLUSTER, "namespace": OBS_NAMESPACE}],
          f"observability AppProject allows only namespace {OBS_NAMESPACE} on the local cluster")
    check(cluster == OBS_CLUSTER_KINDS and len(pspec.get("clusterResourceWhitelist")) == 2,
          "observability AppProject allows exactly ClusterRole and ClusterRoleBinding as cluster-scoped kinds")
    check(namespaced == OBS_NAMESPACED_KINDS,
          "observability AppProject allows exactly ConfigMap, PersistentVolumeClaim, Service, ServiceAccount and Deployment")
    check(not any("*" in (group or "") or "*" in (kind or "") or kind == "Secret" for group, kind in namespaced | cluster),
          "observability AppProject has no wildcard and no Secret")
    for field in ("namespaceResourceBlacklist", "clusterResourceBlacklist", "roles", "sourceNamespaces"):
        check(field not in pspec, f"observability AppProject sets no {field}")

    # --- Rendered chart ------------------------------------------------------------------
    by_key = {f"{d['kind']}/{d['metadata']['name']}": d for d in rendered}
    rendered_kinds = {(d["apiVersion"].split("/")[0] if "/" in d["apiVersion"] else "", d["kind"]) for d in rendered}

    check(not any(d.get("kind") == "Secret" for d in rendered), "the observability chart renders no Secret")
    check(set(by_key) == OBS_EXPECTED,
          "the observability chart renders exactly Prometheus, kube-state-metrics, Grafana and Alertmanager: " + ", ".join(sorted(by_key)))
    check(rendered_kinds <= OBS_NAMESPACED_KINDS | OBS_CLUSTER_KINDS,
          "the observability AppProject allows every kind the chart renders")

    for name in ("prometheus", "kube-state-metrics", "grafana", "alertmanager"):
        service = (by_key.get(f"Service/{name}") or {}).get("spec") or {}
        check(service.get("type") == "ClusterIP" and not any("nodePort" in p for p in service.get("ports") or []),
              f"Service/{name} is ClusterIP only")

    all_images = []
    for doc in rendered:
        pod = (((doc.get("spec") or {}).get("template") or {}).get("spec")) or {}
        for container in (pod.get("containers") or []) + (pod.get("initContainers") or []):
            all_images.append(container.get("image", ""))
    for name, repository in OBS_IMAGES.items():
        pod = (((by_key.get(f"Deployment/{name}") or {}).get("spec") or {}).get("template") or {}).get("spec") or {}
        images = [c.get("image", "") for c in pod.get("containers") or []]
        tag = images[0].rsplit(":", 1)[1] if len(images) == 1 and ":" in images[0] else ""
        check(len(images) == 1 and images[0].startswith(repository + ":")
              and re.fullmatch(r"v?\d+\.\d+\.\d+", tag) is not None,
              f"Deployment/{name} runs the official image pinned to an exact release ({', '.join(images)})")
    check(len(all_images) == 4, "no other containers run in the observability chart (" + ", ".join(all_images) + ")")

    pvc = by_key.get("PersistentVolumeClaim/prometheus-data") or {}
    pvc_options = set(annotations(pvc).get(SYNC_OPTIONS, "").split(","))
    check({"Prune=false", "Delete=false"} <= pvc_options, "Prometheus PVC has Prune=false and Delete=false")

    prom = (((by_key.get("Deployment/prometheus") or {}).get("spec") or {}).get("template") or {})
    prom_pod = prom.get("spec") or {}
    prom_args = ((prom_pod.get("containers") or [{}])[0]).get("args") or []
    check("--storage.tsdb.retention.time=7d" in prom_args, "Prometheus keeps 7 days of data")
    check(any(v.get("persistentVolumeClaim", {}).get("claimName") == "prometheus-data" for v in prom_pod.get("volumes") or []),
          "Prometheus stores its data on the prometheus-data PVC")
    check(prom_pod.get("automountServiceAccountToken") is False, "Prometheus does not mount a ServiceAccount token")
    check("checksum/config" in ((prom.get("metadata") or {}).get("annotations") or {}),
          "Prometheus Pod template has a config checksum (config changes roll the Pod)")

    check_grafana(by_key)
    check_alerting(by_key)

    # Scrape configuration.
    config = yaml.safe_load(((by_key.get("ConfigMap/prometheus-config") or {}).get("data") or {}).get("prometheus.yml") or "{}")
    jobs = {}
    for job in config.get("scrape_configs") or []:
        targets = [t for sc in job.get("static_configs") or [] for t in sc.get("targets") or []]
        jobs[job.get("job_name")] = (job.get("metrics_path", "/metrics"), targets)
    check(set(jobs) == set(OBS_SCRAPE_TARGETS), "Prometheus has exactly the jobs " + ", ".join(sorted(OBS_SCRAPE_TARGETS)))
    for job, target in OBS_SCRAPE_TARGETS.items():
        check(jobs.get(job) == ("/metrics", [target]), f"job {job} scrapes {target}/metrics")
    check(not any(":8080/api" in t or t.startswith("client.") for _, ts in jobs.values() for t in ts),
          "no job scrapes the SitePulse server through the client's nginx")

    # kube-state-metrics RBAC.
    role = by_key.get("ClusterRole/sitepulse-kube-state-metrics") or {}
    rules = role.get("rules") or []
    granted = {(group, resource) for rule in rules for group in rule.get("apiGroups") or [] for resource in rule.get("resources") or []}
    verbs = {verb for rule in rules for verb in rule.get("verbs") or []}
    check(bool(rules) and verbs <= READ_ONLY_VERBS, f"kube-state-metrics ClusterRole is read-only (verbs: {', '.join(sorted(verbs))})")
    check(not any(rule.get("nonResourceURLs") or rule.get("resourceNames") for rule in rules),
          "kube-state-metrics ClusterRole has no nonResourceURLs or resourceNames rules")
    check(not any("*" in group or "*" in resource for group, resource in granted), "kube-state-metrics ClusterRole has no wildcards")
    check(not any(resource in ("secrets", "configmaps") for _, resource in granted),
          "kube-state-metrics ClusterRole grants no Secret (or ConfigMap) access")

    ksm_pod = (((by_key.get("Deployment/kube-state-metrics") or {}).get("spec") or {}).get("template") or {}).get("spec") or {}
    ksm_container = (ksm_pod.get("containers") or [{}])[0]
    collectors = next((a.split("=", 1)[1].split(",") for a in ksm_container.get("args") or [] if a.startswith("--resources=")), [])
    check(bool(collectors) and {resource for _, resource in granted} == set(collectors),
          "kube-state-metrics ClusterRole covers exactly its enabled collectors (--resources=" + ",".join(collectors) + ")")
    check(not any(a.startswith("--auth-filter") for a in ksm_container.get("args") or []),
          "kube-state-metrics runs without --auth-filter (so it needs no tokenreviews/subjectaccessreviews)")
    check(ksm_pod.get("serviceAccountName") == "kube-state-metrics", "kube-state-metrics runs as its dedicated ServiceAccount")
    check(((ksm_pod.get("securityContext") or {}).get("runAsNonRoot")) is True, "kube-state-metrics runs as non-root")

    binding = by_key.get("ClusterRoleBinding/sitepulse-kube-state-metrics") or {}
    check((binding.get("roleRef") or {}) == {"apiGroup": "rbac.authorization.k8s.io", "kind": "ClusterRole", "name": "sitepulse-kube-state-metrics"},
          "kube-state-metrics ClusterRoleBinding references its own ClusterRole")
    check(binding.get("subjects") == [{"kind": "ServiceAccount", "name": "kube-state-metrics", "namespace": OBS_NAMESPACE}],
          "kube-state-metrics ClusterRoleBinding binds only the kube-state-metrics ServiceAccount in observability")


def check_grafana(by_key):
    pvc = by_key.get("PersistentVolumeClaim/grafana-data") or {}
    check({"Prune=false", "Delete=false"} <= set(annotations(pvc).get(SYNC_OPTIONS, "").split(",")),
          "Grafana PVC has Prune=false and Delete=false")

    template = ((by_key.get("Deployment/grafana") or {}).get("spec") or {}).get("template") or {}
    pod = template.get("spec") or {}
    container = (pod.get("containers") or [{}])[0]
    security = pod.get("securityContext") or {}
    csecurity = container.get("securityContext") or {}
    check(pod.get("automountServiceAccountToken") is False and "serviceAccountName" not in pod,
          "Grafana mounts no ServiceAccount token and uses no dedicated ServiceAccount")
    check(security.get("runAsNonRoot") is True and security.get("runAsUser") == 472
          and (security.get("seccompProfile") or {}).get("type") == "RuntimeDefault",
          "Grafana runs as non-root uid 472 with the RuntimeDefault seccomp profile")
    check(csecurity.get("allowPrivilegeEscalation") is False and (csecurity.get("capabilities") or {}).get("drop") == ["ALL"],
          "Grafana disallows privilege escalation and drops all capabilities")
    check(any(v.get("persistentVolumeClaim", {}).get("claimName") == "grafana-data" for v in pod.get("volumes") or []),
          "Grafana stores its data on the grafana-data PVC")
    check("checksum/provisioning" in ((template.get("metadata") or {}).get("annotations") or {}),
          "Grafana Pod template has a provisioning checksum (Git changes roll the Pod)")
    check(all(k in container for k in ("startupProbe", "readinessProbe", "livenessProbe")),
          "Grafana has startup, readiness and liveness probes")

    env = {e.get("name"): e for e in container.get("env") or []}
    password = env.get("GF_SECURITY_ADMIN_PASSWORD") or {}
    ref = (password.get("valueFrom") or {}).get("secretKeyRef") or {}
    check((ref.get("name"), ref.get("key")) == GRAFANA_ADMIN_SECRET and "value" not in password,
          "Grafana admin password comes only from Secret grafana-admin, key admin-password")
    check((env.get("GF_AUTH_ANONYMOUS_ENABLED") or {}).get("value") == "false"
          and (env.get("GF_USERS_ALLOW_SIGN_UP") or {}).get("value") == "false",
          "Grafana disables anonymous access and sign-up")
    check((env.get("GF_PLUGINS_PREINSTALL_DISABLED") or {}).get("value") == "true",
          "Grafana disables default plugin preinstallation (SitePulse only needs the built-in Prometheus datasource)")

    def configmap(name, key):
        return ((by_key.get(f"ConfigMap/{name}") or {}).get("data") or {}).get(key)

    datasources = (yaml.safe_load(configmap("grafana-datasources", "datasources.yaml") or "{}") or {}).get("datasources") or []
    check(len(datasources) == 1, "Grafana provisions exactly one datasource")
    ds = datasources[0] if datasources else {}
    check(ds.get("type") == "prometheus" and ds.get("uid") == GRAFANA_DATASOURCE_UID and ds.get("url") == GRAFANA_DATASOURCE_URL,
          f"Grafana datasource is Prometheus, uid {GRAFANA_DATASOURCE_UID}, at {GRAFANA_DATASOURCE_URL}")
    check(ds.get("isDefault") is True and ds.get("editable") is False and ds.get("access") == "proxy",
          "Grafana datasource is the default, read-only and queried server-side (proxy)")

    providers = (yaml.safe_load(configmap("grafana-dashboard-providers", "dashboards.yaml") or "{}") or {}).get("providers") or []
    provider = providers[0] if len(providers) == 1 else {}
    mounts = {m.get("name"): m.get("mountPath") for m in container.get("volumeMounts") or []}
    volumes = {v.get("name"): (v.get("configMap") or {}).get("name") for v in pod.get("volumes") or []}
    dashboards_mount = next((mounts[n] for n, cm in volumes.items() if cm == "grafana-dashboards" and n in mounts), None)
    check(provider.get("type") == "file" and provider.get("allowUiUpdates") is False and provider.get("disableDeletion") is True,
          "Grafana has one file dashboard provider that the UI cannot change or delete")
    check(bool(dashboards_mount) and (provider.get("options") or {}).get("path") == dashboards_mount,
          f"the dashboard provider reads the mounted grafana-dashboards ConfigMap ({dashboards_mount})")
    check(mounts.get("datasources") == "/etc/grafana/provisioning/datasources"
          and mounts.get("dashboard-providers") == "/etc/grafana/provisioning/dashboards",
          "datasource and provider files are mounted in Grafana's provisioning directories")

    rendered = ((by_key.get("ConfigMap/grafana-dashboards") or {}).get("data")) or {}
    in_git = {p.name: p.read_text(encoding="utf-8") for p in sorted((ROOT / OBS_CHART_PATH / "dashboards").glob("*.json"))}
    check(bool(in_git) and set(rendered) == set(in_git),
          "every dashboard JSON in Git is rendered into grafana-dashboards: " + ", ".join(sorted(rendered)))
    check(all(rendered.get(name, "").strip() == body.strip() for name, body in in_git.items()),
          "rendered dashboards are identical to the files in Git")


def check_alerting(by_key):
    # --- Prometheus: rules mounted and loaded, alerts sent to Alertmanager -----------------
    config = yaml.safe_load(((by_key.get("ConfigMap/prometheus-config") or {}).get("data") or {}).get("prometheus.yml") or "{}")
    prom = ((by_key.get("Deployment/prometheus") or {}).get("spec") or {}).get("template") or {}
    prom_pod = prom.get("spec") or {}
    prom_mounts = {m.get("name"): m.get("mountPath") for m in ((prom_pod.get("containers") or [{}])[0]).get("volumeMounts") or []}
    prom_volumes = {v.get("name"): (v.get("configMap") or {}).get("name") for v in prom_pod.get("volumes") or []}
    rules_mount = next((prom_mounts[n] for n, cm in prom_volumes.items() if cm == "prometheus-rules" and n in prom_mounts), None)
    check(bool(rules_mount) and config.get("rule_files") == [f"{rules_mount}/*.yml"],
          f"Prometheus mounts prometheus-rules and loads it through rule_files ({config.get('rule_files')})")
    check("checksum/rules" in ((prom.get("metadata") or {}).get("annotations") or {}),
          "Prometheus Pod template has a rules checksum (rule changes roll the Pod)")
    targets = [t for am in (config.get("alerting") or {}).get("alertmanagers") or []
               for sc in am.get("static_configs") or [] for t in sc.get("targets") or []]
    check(targets == [ALERTMANAGER_TARGET], f"Prometheus sends alerts only to {ALERTMANAGER_TARGET}")

    rendered_rules = ((by_key.get("ConfigMap/prometheus-rules") or {}).get("data")) or {}
    in_git = {p.name: p.read_text(encoding="utf-8") for p in sorted((ROOT / OBS_CHART_PATH / "rules").glob("*.yml"))}
    check(bool(in_git) and set(rendered_rules) == set(in_git)
          and all(rendered_rules[n].strip() == body.strip() for n, body in in_git.items()),
          "every rule file in Git is rendered unchanged into prometheus-rules: " + ", ".join(sorted(rendered_rules)))

    # --- Alertmanager ----------------------------------------------------------------------
    rendered_config = ((by_key.get("ConfigMap/alertmanager-config") or {}).get("data") or {}).get("alertmanager.yml", "")
    git_config = (ROOT / OBS_CHART_PATH / "alertmanager" / "alertmanager.yml").read_text(encoding="utf-8")
    check(bool(rendered_config) and rendered_config.strip() == git_config.strip(),
          "alertmanager-config is alertmanager/alertmanager.yml from Git, unchanged")
    am_config = yaml.safe_load(rendered_config or "{}") or {}
    slack = [s for r in am_config.get("receivers") or [] for s in r.get("slack_configs") or []]
    check(bool(slack) and all(s.get("api_url_file") == SLACK_WEBHOOK_FILE and "api_url" not in s for s in slack),
          f"Alertmanager reads the Slack webhook only from {SLACK_WEBHOOK_FILE}, never inline")

    template = ((by_key.get("Deployment/alertmanager") or {}).get("spec") or {}).get("template") or {}
    spec = (by_key.get("Deployment/alertmanager") or {}).get("spec") or {}
    pod = template.get("spec") or {}
    container = (pod.get("containers") or [{}])[0]
    security = pod.get("securityContext") or {}
    csecurity = container.get("securityContext") or {}
    args = container.get("args") or []
    mounts = {m.get("name"): m for m in container.get("volumeMounts") or []}
    volumes = {v.get("name"): v for v in pod.get("volumes") or []}

    check(spec.get("replicas") == 1 and (spec.get("strategy") or {}).get("type") == "Recreate"
          and "--cluster.listen-address=" in args,
          "Alertmanager is one unclustered replica, replaced with Recreate (never two notifying at once)")
    check(pod.get("automountServiceAccountToken") is False and "serviceAccountName" not in pod,
          "Alertmanager mounts no ServiceAccount token and uses no dedicated ServiceAccount")
    check(security.get("runAsNonRoot") is True and security.get("runAsUser") == 65534
          and (security.get("seccompProfile") or {}).get("type") == "RuntimeDefault",
          "Alertmanager runs as non-root uid 65534 with the RuntimeDefault seccomp profile")
    check(csecurity.get("allowPrivilegeEscalation") is False and csecurity.get("readOnlyRootFilesystem") is True
          and (csecurity.get("capabilities") or {}).get("drop") == ["ALL"],
          "Alertmanager has a read-only root filesystem, no privilege escalation and no capabilities")
    check(all(k in container for k in ("readinessProbe", "livenessProbe", "resources")),
          "Alertmanager has readiness and liveness probes and resource requests/limits")
    check("checksum/config" in ((template.get("metadata") or {}).get("annotations") or {}),
          "Alertmanager Pod template has a config checksum (config changes roll the Pod)")
    check(not any("persistentVolumeClaim" in v for v in volumes.values())
          and "emptyDir" in (volumes.get("data") or {}),
          "Alertmanager uses an emptyDir for its data, no PVC")
    check("--config.file=" + (mounts.get("config") or {}).get("mountPath", "?") + "/alertmanager.yml" in args
          and ((volumes.get("config") or {}).get("configMap") or {}).get("name") == "alertmanager-config",
          "Alertmanager loads alertmanager.yml from the alertmanager-config ConfigMap")

    secret = (volumes.get("slack-webhook") or {}).get("secret") or {}
    items = secret.get("items") or []
    mount = mounts.get("slack-webhook") or {}
    mounted_file = f"{mount.get('mountPath')}/{items[0].get('path')}" if len(items) == 1 else None
    check(secret.get("secretName") == SLACK_SECRET[0] and len(items) == 1 and items[0].get("key") == SLACK_SECRET[1],
          f"Alertmanager mounts only key {SLACK_SECRET[1]} of the hand-made Secret {SLACK_SECRET[0]}")
    check(secret.get("optional") is not True, "the Slack Secret is required (no silent start without notifications)")
    check(mount.get("readOnly") is True and mounted_file == SLACK_WEBHOOK_FILE,
          f"the Secret is mounted read-only exactly where api_url_file reads it ({mounted_file})")
    check(not any(e.get("valueFrom", {}).get("secretKeyRef") or "SLACK" in (e.get("name") or "").upper()
                  for e in container.get("env") or []),
          "the webhook is not passed through environment variables (it could leak in `kubectl describe` or crash dumps)")

    # Not exposed: nothing but ClusterIP Services and no Ingress / Route kinds at all.
    exposed = sorted(k for k, d in by_key.items()
                     if d.get("kind") in ("Ingress", "Gateway", "HTTPRoute")
                     or (d.get("kind") == "Service" and (d.get("spec") or {}).get("type", "ClusterIP") != "ClusterIP"))
    check(not exposed, "nothing in the observability chart is exposed outside the cluster" + (f" ({', '.join(exposed)})" if exposed else ""))


if __name__ == "__main__":
    main()
