#!/usr/bin/env python3
"""Render the pinned upstream Wazuh resources without upstream demo secrets."""
import re
import shutil
import subprocess
import sys
from pathlib import Path
from tempfile import TemporaryDirectory
from xml.etree import ElementTree
import yaml

HERE = Path(__file__).resolve().parent
NAMESPACE = "security-monitoring"
VERSION = "4.14.10"


def read(path):
    return yaml.safe_load(path.read_text())


def write(path, document):
    path.write_text(yaml.safe_dump(document, sort_keys=False))


def configure(base):
    kustomization = base / "kustomization.yml"
    config = read(kustomization)
    config["namespace"] = NAMESPACE
    config.pop("secretGenerator")
    config["resources"] = [
        path for path in config["resources"]
        if not path.startswith("secrets/") and path != "base/storage-class.yaml"
    ]
    for generator in config["configMapGenerator"]:
        generator["files"] = [p for p in generator["files"] if not p.endswith("internal_users.yml")]
        if generator["name"] == "wazuh-conf":
            generator["files"].append("local_rules.xml")
    shutil.copyfile(HERE / "local_rules.xml", base / "local_rules.xml")
    shutil.copyfile(HERE / "agent.yaml", base / "agent.yaml")
    shutil.copyfile(HERE / "network.yaml", base / "network.yaml")
    config["resources"] += ["agent.yaml", "network.yaml"]
    write(kustomization, config)

    ns_path = base / "base/wazuh-ns.yaml"
    ns = read(ns_path)
    ns["metadata"].update(name=NAMESPACE, labels={
        "pod-security.kubernetes.io/enforce": "privileged",
        "pod-security.kubernetes.io/audit": "restricted",
        "pod-security.kubernetes.io/warn": "restricted",
    })
    write(ns_path, ns)
    for path in base.rglob("*-svc.yaml"):
        service = read(path)
        spec = service["spec"]
        spec.pop("loadBalancerIP", None)
        spec.pop("loadBalancerSourceRanges", None)
        spec.pop("externalTrafficPolicy", None)
        if spec.get("type") in ("LoadBalancer", "NodePort"):
            spec["type"] = "ClusterIP"
        if service["metadata"]["name"] == "wazuh":
            spec["ports"].append(dict(name="agent-events", port=1514, targetPort=1514))
        write(path, service)

    for path in [*base.rglob("*-sts.yaml"), *base.rglob("*-deploy.yaml")]:
        workload = read(path)
        spec = workload["spec"]
        name = workload["metadata"]["name"]
        workload["metadata"].pop("namespace", None)
        spec["replicas"] = 0 if name == "wazuh-manager-worker" else 1
        for pvc in spec.get("volumeClaimTemplates", []):
            pvc["metadata"].pop("namespace", None)
            pvc["spec"].pop("storageClassName", None)
        pod = spec["template"]["spec"]
        pod["automountServiceAccountToken"] = False
        pod.setdefault("securityContext", {})["seccompProfile"] = {"type": "RuntimeDefault"}
        if name == "wazuh-indexer":
            # Disk access via fsGroup instead of privileged vendor bootstrap.
            pod.pop("initContainers", None)
            pod["securityContext"].update(fsGroup=1000, runAsNonRoot=True)
            pod["volumes"].append(dict(name="indexer-users", secret=dict(secretName="indexer-internal-users", defaultMode=288)))
            for volume in pod["volumes"]:
                if volume["name"] == "indexer-certs":
                    volume["secret"]["defaultMode"] = 288
            for container in pod["containers"]:
                for mount in container.get("volumeMounts", []):
                    if mount.get("subPath") == "internal_users.yml":
                        mount["name"] = "indexer-users"
                for env in container.get("env", []):
                    if env["name"] == "OPENSEARCH_JAVA_OPTS":
                        env["value"] = "-Xms768m -Xmx768m"
                container["resources"] = {
                    "requests": {"cpu": "250m", "memory": "1200Mi"},
                    "limits": {"cpu": "1", "memory": "1700Mi"},
                }
                container["securityContext"] = dict(runAsUser=1000, runAsGroup=1000,
                    allowPrivilegeEscalation=False, capabilities=dict(drop=["ALL"]))
        if name == "wazuh-manager-master":
            manager = pod["containers"][0]
            manager["volumeMounts"].append(dict(name="config", subPath="local_rules.xml",
                mountPath="/wazuh-config-mount/etc/rules/local_rules.xml", readOnly=True))
            manager["ports"].append(dict(name="agent-events", containerPort=1514))
            pod["volumes"].append(dict(name="enrollment-server", secret=dict(secretName="wazuh-enrollment-tls", defaultMode=256)))
            manager["volumeMounts"].append(dict(name="enrollment-server", mountPath="/enrollment-tls", readOnly=True))
            manager["resources"] = {
                "requests": {"cpu": "200m", "memory": "384Mi"},
                "limits": {"cpu": "750m", "memory": "768Mi"},
            }
            pod["containers"].append({
                "name": "wazuh-alert-export", "image": "busybox:1.37",
                "command": ["sh", "-ec", "while [ ! -r /alerts/alerts/alerts.json ]; do sleep 5; done; exec tail -n 0 -F /alerts/alerts/alerts.json"],
                "securityContext": {"runAsUser": 0, "allowPrivilegeEscalation": False,
                    "readOnlyRootFilesystem": True, "capabilities": {"drop": ["ALL"], "add": ["DAC_OVERRIDE"]}},
                "resources": {"requests": {"cpu": "10m", "memory": "16Mi"}, "limits": {"cpu": "50m", "memory": "32Mi"}},
                "volumeMounts": [{"name": name, "mountPath": "/alerts", "subPath": "wazuh/var/ossec/logs", "readOnly": True}],
            })
        write(path, workload)

    master = base / "wazuh_managers/wazuh_conf/master.conf"
    profile = master.read_text().replace("wazuh-cluster.wazuh", f"wazuh-cluster.{NAMESPACE}")
    profile, response_blocks = re.subn(
        r"<!--\s*<active-response>.*?</active-response>\s*-->",
        "<active-response><disabled>yes</disabled></active-response>",
        profile,
        flags=re.DOTALL,
    )
    if response_blocks != 1:
        raise ValueError("Expected one upstream active-response block")
    profile = profile.replace("<log_format>plain</log_format>", "<log_format>plain,json</log_format>")
    profile = profile.replace("/var/ossec/etc/sslmanager.cert", "/enrollment-tls/tls.crt")
    profile = profile.replace("/var/ossec/etc/sslmanager.key", "/enrollment-tls/tls.key")
    xml = ElementTree.fromstring(f"<configuration>{profile}</configuration>")
    if (xml.findtext(".//active-response/disabled"), xml.findtext(".//vulnerability-detection/enabled"),
            xml.findtext(".//ssl_manager_cert")) != ("yes", "yes", "/enrollment-tls/tls.crt"):
        raise ValueError("Wazuh security profile controls are missing")
    master.write_text(profile)


def main():
    source = Path(sys.argv[1]).resolve()
    if source.name != f"wazuh-kubernetes-{VERSION}":
        raise SystemExit(f"Expected extracted wazuh-kubernetes-{VERSION}")
    with TemporaryDirectory(prefix="parcial3-wazuh-") as temporary:
        base = Path(temporary) / "wazuh"
        shutil.copytree(source / "wazuh", base)
        configure(base)
        subprocess.run(["kustomize", "build", str(base)], check=True)


if __name__ == "__main__":
    main()
