#!/usr/bin/env python3
"""Check captured Kubernetes objects from an isolated single-member loss test."""

import argparse
import json
from pathlib import Path

# Select only the stateful data members. ProxySQL and Sentinels need
# their own client-side checks in addition to this storage check.
ENGINES = {
    "galera": ("parcial3-data-lab", "app.kubernetes.io/name", "catalog-galera"),
    "mongo": ("parcial3-data-lab", "app.kubernetes.io/name", "catalog-mongo"),
    "redis": ("parcial3-data-lab", "app", "catalog-redis"),
    "rabbitmq": ("parcial3-prod", "app.kubernetes.io/name", "rabbitmq"),
}


def require(condition, message):
    if not condition:
        raise ValueError(message)


def snapshot(path, engine):
    namespace, label, value = ENGINES[engine]
    members = {}
    claims = {}
    for item in json.loads(path.read_text())["items"]:
        metadata = item["metadata"]
        if metadata.get("namespace") != namespace:
            continue
        name = metadata["name"]
        if item["kind"] == "PersistentVolumeClaim":
            if item.get("status", {}).get("phase") == "Bound":
                claims[name] = (metadata["uid"], item["spec"].get("volumeName"))
        elif item["kind"] == "Pod" and metadata.get("labels", {}).get(label) == value:
            members[name] = item
    return members, claims


def ready(member):
    return not member["metadata"].get("deletionTimestamp") and any(
        c["type"] == "Ready" and c["status"] == "True"
        for c in member.get("status", {}).get("conditions", [])
    )


def identity(member):
    return member["metadata"]["uid"], member["spec"]["nodeName"]


def storage(members, claims):
    bindings = {}
    for name, member in members.items():
        mounted_claims = {
            volume["persistentVolumeClaim"]["claimName"]
            for volume in member["spec"].get("volumes", [])
            if "persistentVolumeClaim" in volume
        }
        require(mounted_claims, f"{name} has no PVC")
        for claim in sorted(mounted_claims):
            binding = claims.get(claim)
            require(binding and all(binding), f"{name}: {claim} has no Bound PV")
            bindings[name, claim] = binding
    require(len(set(bindings.values())) == len(bindings), "members share a PVC binding")
    require(len({pv for _, pv in bindings.values()}) == len(bindings), "multiple claims share a PV")
    return bindings


def verify(engine, failed, before, during, after):
    base, base_claims = snapshot(before, engine)
    degraded, _ = snapshot(during, engine)
    recovered, recovered_claims = snapshot(after, engine)

    for phase, members in (("baseline", base), ("recovered", recovered)):
        require(len(members) == 3 and all(map(ready, members.values())), f"{phase}: expected three Ready pods")
        require(len({identity(pod)[1] for pod in members.values()}) == 3,
                f"{phase}: expected three distinct nodes")
    require(failed in base and base.keys() == recovered.keys(), "member names changed")
    survivors = base.keys() - {failed}
    require({name for name, pod in degraded.items() if ready(pod)} == survivors,
            "during loss: exactly the two original survivors must be Ready")
    for name in survivors:
        require(identity(base[name]) == identity(degraded[name]) == identity(recovered[name]),
                f"{name}: survivor was replaced or moved")
    require(identity(base[failed])[0] != identity(recovered[failed])[0], "failed pod UID did not change")

    baseline = storage(base, base_claims)
    require(baseline == storage(recovered, recovered_claims), "PVC names, UIDs or PV bindings changed")
    print(f"{engine}: 3 → 2 → 3 Ready on distinct nodes; {failed} replaced; {len(baseline)} PVC bindings retained")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("engine", choices=ENGINES)
    parser.add_argument("failed_pod")
    parser.add_argument("before", type=Path)
    parser.add_argument("during", type=Path)
    parser.add_argument("after", type=Path)
    args = parser.parse_args()
    try:
        verify(args.engine, args.failed_pod, args.before, args.during, args.after)
    except (ValueError, KeyError, TypeError, OSError) as error:
        parser.exit(1, f"Recovery check failed: {error}\n")


if __name__ == "__main__":
    main()
