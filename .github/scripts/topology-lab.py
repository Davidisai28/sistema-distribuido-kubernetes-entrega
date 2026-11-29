#!/usr/bin/env python3
"""Exercise production scheduling rules using lightweight stand-ins."""

import json
import os
from pathlib import Path
import subprocess
import sys

import yaml

NAMESPACE = "parcial3-topology-lab"
SCHEDULING_FIELDS = ("affinity", "topologySpreadConstraints", "nodeSelector", "tolerations")


def kube(*args, data=None):
    return subprocess.run(
        ["kubectl", "--kubeconfig", os.environ["KUBECONFIG"],
         "--context", "k3d-parcial3-ha-dev", "--request-timeout=120s", *args],
        input=data, text=True, stdout=subprocess.PIPE, check=True, timeout=130,
    ).stdout


def probes(documents):
    minimums = {
        doc["spec"]["scaleTargetRef"]["name"]: doc["spec"]["minReplicas"]
        for doc in documents if doc["kind"] == "HorizontalPodAutoscaler"
    }
    expected = {"api", "web", "worker", "galera", "mongo", "redis", "rabbitmq"}
    workloads = {}
    for doc in documents:
        name = doc["metadata"]["name"]
        kind = doc["kind"]
        if name not in expected or kind not in {"Deployment", "StatefulSet", "RabbitmqCluster"}:
            continue
        spec = doc["spec"]
        if kind == "RabbitmqCluster":
            labels = {"app.kubernetes.io/name": name}
            scheduling = {"affinity": spec["affinity"]}
        else:
            template = spec["template"]
            labels = dict(template["metadata"]["labels"])
            scheduling = {key: template["spec"][key] for key in SCHEDULING_FIELDS
                          if key in template["spec"]}
            if not scheduling.get("topologySpreadConstraints"):
                raise ValueError(f"{name} has no topology spread constraints")
        labels["parcial3.lab/workload"] = name
        replicas = minimums.get(name, spec.get("replicas", 1))
        if replicas not in (2, 3):
            raise ValueError(f"Unexpected replica count for {name}: {replicas}")
        workloads[name] = {
            "apiVersion": "apps/v1", "kind": "Deployment",
            "metadata": {"name": name, "namespace": NAMESPACE},
            "spec": {
                "replicas": replicas,
                "selector": {"matchLabels": {"parcial3.lab/workload": name}},
                "template": {"metadata": {"labels": labels}, "spec": {
                    **scheduling,
                    "automountServiceAccountToken": False,
                    "containers": [{"name": "scheduler-probe",
                                    "image": "registry.k8s.io/pause:3.10"}],
                }},
            },
        }
    if workloads.keys() != expected:
        raise ValueError(f"Missing workloads: {expected - workloads.keys()}")
    return workloads


def verify(workloads, nodes, pods):
    if len(nodes) != 3:
        raise ValueError(f"Expected three nodes, found {nodes}")
    for name, deployment in workloads.items():
        matching = [pod for pod in pods
                    if pod["metadata"]["labels"]["parcial3.lab/workload"] == name]
        placements = [pod["spec"].get("nodeName") for pod in matching
                      if any(condition["type"] == "Ready" and condition["status"] == "True"
                             for condition in pod["status"].get("conditions", []))]
        replicas = deployment["spec"]["replicas"]
        print(f"{name}: Ready placement {placements}", flush=True)
        if len(matching) != replicas or len(placements) != replicas or (
            len(set(placements)) != replicas or not set(placements) <= nodes
        ):
            raise ValueError(f"{name}: expected {replicas} Ready replicas on distinct nodes")


def run(evidence):
    if (os.getenv("GITHUB_ACTIONS"), os.getenv("RUNNER_ENVIRONMENT")) != ("true", "github-hosted"):
        raise RuntimeError("This lab requires an ephemeral GitHub-hosted runner")
    workloads = probes([doc for doc in yaml.safe_load_all(kube("kustomize", "clusters/prod")) if doc])
    manifest = json.dumps({"apiVersion": "v1", "kind": "List", "items": list(workloads.values())})
    (evidence / "topology-probes.json").write_text(manifest)
    kube("create", "namespace", NAMESPACE)
    try:
        kube("apply", "-f", "-", data=manifest)
        kube("-n", NAMESPACE, "wait", "--for=condition=Available", "deployment", "--all", "--timeout=100s")
    finally:
        (evidence / "topology-pods.json").write_text(kube("-n", NAMESPACE, "get", "pods", "-o", "json"))
        (evidence / "topology-events.txt").write_text(kube("-n", NAMESPACE, "get", "events"))
    nodes = json.loads(kube("get", "nodes", "-o", "json"))["items"]
    pods = json.loads((evidence / "topology-pods.json").read_text())["items"]
    verify(workloads, {node["metadata"]["name"] for node in nodes}, pods)


if __name__ == "__main__":
    run(Path(sys.argv[1]))
