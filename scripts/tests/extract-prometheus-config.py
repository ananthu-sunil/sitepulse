#!/usr/bin/env python3
"""Writes prometheus.yml out of the rendered observability chart, for `promtool check config`.

Also fails if the chart deploys a different Prometheus image than the one whose promtool will
check the file, so the configuration is always validated by the release that runs it.

Usage: extract-prometheus-config.py <rendered-observability.yaml> <output prometheus.yml> <expected image>
Needs PyYAML.
"""

import sys

import yaml


def main():
    if len(sys.argv) != 4:
        sys.exit(__doc__)

    rendered, output, expected_image = sys.argv[1:]

    with open(rendered, encoding="utf-8-sig") as handle:
        docs = [doc for doc in yaml.safe_load_all(handle) if doc]

    configmaps = [d for d in docs if d.get("kind") == "ConfigMap" and d["metadata"]["name"] == "prometheus-config"]
    deployments = [d for d in docs if d.get("kind") == "Deployment" and d["metadata"]["name"] == "prometheus"]

    if len(configmaps) != 1 or len(deployments) != 1:
        sys.exit("expected exactly one ConfigMap/prometheus-config and one Deployment/prometheus")

    images = [c["image"] for c in deployments[0]["spec"]["template"]["spec"]["containers"]]

    if images != [expected_image]:
        sys.exit(f"the chart deploys {images}, but promtool would come from {expected_image}: keep them in step")

    with open(output, "w", encoding="utf-8", newline="\n") as handle:
        handle.write(configmaps[0]["data"]["prometheus.yml"])

    print(f"wrote {output} (Prometheus image {expected_image})")


if __name__ == "__main__":
    main()
