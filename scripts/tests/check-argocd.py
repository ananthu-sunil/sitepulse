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

Usage: check-argocd.py <rendered-chart.yaml>
Needs PyYAML. Never prints Secret contents (the chart contains none; it fails if one appears).
"""

import pathlib
import sys

import yaml

ROOT = pathlib.Path(__file__).resolve().parents[2]
ARGOCD_DIR = ROOT / "infra" / "argocd"
REPO_URL = "https://github.com/ananthu-sunil/sitepulse.git"
CHART_PATH = "infra/helm/sitepulse"
NAMESPACE = "sitepulse"
IN_CLUSTER = "https://kubernetes.default.svc"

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


def main():
    if len(sys.argv) != 2:
        sys.exit(__doc__)

    argocd_docs = []
    for path in sorted(ARGOCD_DIR.glob("*.yaml")):
        argocd_docs.extend(load_all(path))
    rendered = load_all(sys.argv[1])

    apps = [d for d in argocd_docs if d.get("kind") == "Application"]
    projects = [d for d in argocd_docs if d.get("kind") == "AppProject"]
    check(len(apps) == 1 and len(projects) == 1, "infra/argocd has exactly one Application and one AppProject")
    if not apps or not projects:
        sys.exit(1)
    app, project = apps[0], projects[0]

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

    print()
    if failures:
        print(f"{len(failures)} check(s) failed.")
        sys.exit(1)
    print("All Argo CD policy checks passed.")


if __name__ == "__main__":
    main()
