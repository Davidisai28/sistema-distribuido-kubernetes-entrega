#!/usr/bin/env python3
"""Read-only deployment gate for the existing Parcial 3 dev cluster."""

import argparse
from collections import Counter
import json
import math
from pathlib import Path
import subprocess
from time import sleep


def kubectl(args, *command):
    result = subprocess.check_output([
        "kubectl", "--kubeconfig", args.kubeconfig, "--context", args.context,
        "--namespace", "parcial3-dev", "--request-timeout=6s", *command, "-o", "json",
    ], timeout=10, text=True)
    return json.loads(result)["items"]


def volumes(args):
    return {item["metadata"]["name"]: (
        item["metadata"]["uid"], item["spec"].get("volumeName"), item["status"]["phase"]
    ) for item in kubectl(args, "get", "pvc")}


def not_ready(args):
    expected = {
        "Deployment": {"web", "api", "worker"},
        "StatefulSet": {"galera", "mongo", "redis", "rabbitmq-server"},
    }
    pending = {(kind, name) for kind, names in expected.items() for name in names}
    for item in kubectl(args, "get", "deployments,statefulsets"):
        meta, status = item["metadata"], item["status"]
        desired = item["spec"].get("replicas", 1)
        ready = status.get("readyReplicas", 0)
        available = status.get("availableReplicas", 0) if item["kind"] == "Deployment" else ready
        observed = status.get("observedGeneration", 0)
        if desired > 0 and ready == available == desired and observed >= meta["generation"]:
            pending.discard((item["kind"], meta["name"]))
    return sorted(f"{kind}/{name}" for kind, name in pending)


def sample(ca):
    result = subprocess.run([
        "curl", "--noproxy", "*", "--silent", "--show-error", "--max-time", "4",
        "--resolve", "catalog.dev.parcial3.test:18083:127.0.0.1", "--cacert", str(ca),
        "--output", "/dev/null", "--write-out", "%{http_code} %{time_total}",
        "https://catalog.dev.parcial3.test:18083/api/readyz",
    ], capture_output=True, text=True, timeout=6)
    code, elapsed = result.stdout.split()
    return (int(code) if result.returncode == 0 else 0), float(elapsed)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--kubeconfig", required=True)
    parser.add_argument("--context", required=True, choices=["k3d-parcial3-dev"])
    parser.add_argument("--ca", type=Path, required=True)
    args = parser.parse_args()

    before = volumes(args)
    pending = set(not_ready(args))
    samples = []
    for i in range(5):
        if i:
            sleep(1)
        samples.append(sample(args.ca))
    after = volumes(args)
    pending.update(not_ready(args))

    statuses = Counter(code for code, _ in samples)
    elapsed = sorted(seconds * 1000 for _, seconds in samples)
    p95 = elapsed[math.ceil(0.95 * len(elapsed)) - 1]
    names = {"data-galera-0", "data-mongo-0", "data-redis-0", "persistence-rabbitmq-server-0"}
    unchanged = names <= before.keys() and before == after and all(
        before[name][1] and before[name][2] == "Bound" for name in names
    )
    print(f"HTTPS readiness (5 muestras; 0=error de transporte/TLS): {dict(sorted(statuses.items()))}")
    print(f"p95 observado: {p95:.1f} ms (sonda de disponibilidad, excluida del SLO de aplicación)")
    print(f"PVC esperados Bound, UID y PV estables: {unchanged}")
    print("Controladores sin todas sus réplicas listas:", ", ".join(sorted(pending)) or "ninguno")
    if statuses != {200: 5} or not unchanged or pending:
        raise SystemExit("Gate detenido. Revisar el runbook antes de promover tráfico.")
    print("Gate de lectura aprobado. No certifica un SLO de 30 días.")


if __name__ == "__main__":
    main()
