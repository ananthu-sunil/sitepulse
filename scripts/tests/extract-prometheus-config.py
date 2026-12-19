#!/usr/bin/env python3
"""Writes prometheus.yml (and the alert rule files) out of the rendered observability chart, for
`promtool check config`, which also checks every rule file that rule_files references.

Also fails if the chart deploys a different Prometheus image than the one whose promtool will
check the file, so the configuration is always validated by the release that runs it.

Usage: extract-prometheus-config.py <rendered-observability.yaml> <output prometheus.yml> <expected image> [<rules dir>]

With <rules dir>, every key of the ConfigMap prometheus-rules is written there as a file. Mount
that directory where the chart mounts the ConfigMap (prometheus.rulesPath), so the rule_files
glob in prometheus.yml finds them.
Needs PyYAML.
"""

import pathlib
import sys

import yaml


def one(docs, kind, name):
    found = [d for d in docs if d.get("kind") == kind and d["metadata"]["name"] == name]
    if len(found) != 1:
        sys.exit(f"expected exactly one {kind}/{name} in the rendered chart, found {len(found)}")
    return found[0]


def main():
    if len(sys.argv) not in (4, 5):
        sys.exit(__doc__)

    rendered, output, expected_image = sys.argv[1:4]
    rules_dir = sys.argv[4] if len(sys.argv) == 5 else None

    with open(rendered, encoding="utf-8-sig") as handle:
        docs = [doc for doc in yaml.safe_load_all(handle) if doc]

    configmap = one(docs, "ConfigMap", "prometheus-config")
    deployment = one(docs, "Deployment", "prometheus")

    images = [c["image"] for c in deployment["spec"]["template"]["spec"]["containers"]]

    if images != [expected_image]:
        sys.exit(f"the chart deploys {images}, but promtool would come from {expected_image}: keep them in step")

    with open(output, "w", encoding="utf-8", newline="\n") as handle:
        handle.write(configmap["data"]["prometheus.yml"])

    print(f"wrote {output} (Prometheus image {expected_image})")

    if rules_dir:
        rules = one(docs, "ConfigMap", "prometheus-rules").get("data") or {}
        if not rules:
            sys.exit("ConfigMap/prometheus-rules has no rule files")
        directory = pathlib.Path(rules_dir)
        directory.mkdir(parents=True, exist_ok=True)
        for name, body in sorted(rules.items()):
            (directory / name).write_text(body + "\n", encoding="utf-8", newline="\n")
            print(f"wrote {directory / name}")


if __name__ == "__main__":
    main()
