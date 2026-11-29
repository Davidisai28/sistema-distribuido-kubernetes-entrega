#!/usr/bin/env python3
"""Check rendered manifests without access to a Kubernetes API."""
import re
import subprocess
import sys
import unittest
from pathlib import Path
from xml.etree import ElementTree

import yaml

ROOT = Path(__file__).resolve().parents[1]
APP_NAMESPACES = ("parcial3-dev", "parcial3-prod")
WORKLOADS = {"Deployment", "StatefulSet", "DaemonSet", "Job"}


def render(command):
    completed = subprocess.run(command, cwd=ROOT, check=True, text=True, capture_output=True)
    return {(doc["kind"], doc["metadata"]["name"]): doc
            for doc in yaml.safe_load_all(completed.stdout) if doc}


def selectors_match(selector, labels):
    return all(labels.get(key) == value for key, value in selector.get("matchLabels", {}).items()) and all(
        expr["operator"] == "In" and labels.get(expr["key"]) in expr["values"]
        for expr in selector.get("matchExpressions", [])
    )


def connection_allowed(manifests, direction, local, peer, peer_ns, own_ns, port, protocol="TCP"):
    local = {"app.kubernetes.io/name": local} if isinstance(local, str) else local
    peer = {"app.kubernetes.io/name": peer} if isinstance(peer, str) else peer
    policies = [d["spec"] for (kind, _), d in manifests.items() if kind == "NetworkPolicy"
                and direction.capitalize() in d["spec"]["policyTypes"]
                and selectors_match(d["spec"]["podSelector"], local)]
    if not policies:
        return True
    for policy in policies:
        for rule in policy.get(direction, []):
            if not any(p.get("port") == port and p.get("protocol", "TCP") == protocol for p in rule.get("ports", [])):
                continue
            for match in rule.get("from" if direction == "ingress" else "to", []):
                if "ipBlock" in match:
                    continue
                if "namespaceSelector" not in match and peer_ns != own_ns:
                    continue
                if "namespaceSelector" in match and not selectors_match(
                    match["namespaceSelector"], {"kubernetes.io/metadata.name": peer_ns}
                ):
                    continue
                if selectors_match(match.get("podSelector", {}), peer):
                    return True
    return False


class Controls(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.app = {ns: render(["kustomize", "build", f"clusters/{ns.rsplit('-', 1)[1]}"]) for ns in APP_NAMESPACES}

    def test_pss_and_no_workload_tokens(self):
        for ns, manifests in self.app.items():
            with self.subTest(namespace=ns):
                self.assertEqual(manifests["Namespace", ns]["metadata"]["labels"]["pod-security.kubernetes.io/enforce"], "restricted")
                for (kind, name), role in manifests.items():
                    self.assertNotIn(kind, {"RoleBinding", "ClusterRoleBinding"})
                    if kind not in WORKLOADS:
                        continue
                    pod = role["spec"]["template"]["spec"]
                    self.assertEqual(pod["serviceAccountName"], "catalog-workload", name)
                    self.assertIs(pod["automountServiceAccountToken"], False, name)
                    self.assertIs(pod["securityContext"]["runAsNonRoot"], True, name)
                    self.assertGreater(pod["securityContext"]["runAsUser"], 0, name)
                    self.assertEqual(pod["securityContext"]["seccompProfile"]["type"], "RuntimeDefault", name)
                    for container in pod["containers"] + pod.get("initContainers", []):
                        context = container["securityContext"]
                        self.assertEqual(context["capabilities"], {"drop": ["ALL"]}, name)
                        self.assertIs(context["allowPrivilegeEscalation"], False, name)
                        self.assertIs(context["readOnlyRootFilesystem"], name != "galera", name)

    def test_rabbitmq_operator_workloads(self):
        for ns, manifests in self.app.items():
            with self.subTest(namespace=ns):
                cluster = manifests["RabbitmqCluster", "rabbitmq"]["spec"]
                pod = cluster["override"]["statefulSet"]["spec"]["template"]["spec"]
                context = pod["securityContext"]
                self.assertIs(context["runAsNonRoot"], True)
                self.assertGreater(context["runAsUser"], 0)
                self.assertEqual(context["seccompProfile"]["type"], "RuntimeDefault")
                for container in pod["containers"] + pod["initContainers"]:
                    context = container["securityContext"]
                    self.assertIs(context["allowPrivilegeEscalation"], False)
                    self.assertEqual(context["capabilities"], {"drop": ["ALL"]})

    def test_cis_job_limits_host_access(self):
        job = yaml.safe_load((ROOT / "security/kube-bench-job.yaml").read_text())
        self.assertEqual(job["metadata"]["namespace"], "security-monitoring")
        pod = job["spec"]["template"]["spec"]
        self.assertTrue(pod["hostPID"])
        self.assertIs(pod["automountServiceAccountToken"], False)
        self.assertEqual(pod["securityContext"]["seccompProfile"]["type"], "RuntimeDefault")
        scanner, = pod["containers"]
        self.assertIn("k3s-cis-1.9", scanner["args"])
        context = scanner["securityContext"]
        self.assertEqual(context["runAsUser"], 0)
        self.assertIs(context["readOnlyRootFilesystem"], True)
        self.assertIs(context["allowPrivilegeEscalation"], False)
        self.assertEqual(context["capabilities"], {"drop": ["ALL"], "add": ["DAC_OVERRIDE"]})
        self.assertTrue(all(mount["readOnly"] for mount in scanner["volumeMounts"]))
        self.assertEqual({volume["hostPath"]["path"] for volume in pod["volumes"]},
                         {"/etc/rancher/k3s", "/var/lib/rancher/k3s", "/var/lib/cni/networks"})

    def test_network_allows_only_expected_paths(self):
        for ns, manifests in self.app.items():
            with self.subTest(namespace=ns):
                deny = manifests["NetworkPolicy", "deny-by-default"]["spec"]
                self.assertEqual(set(deny["policyTypes"]), {"Ingress", "Egress"})
                self.assertEqual(deny["podSelector"], {})
                allowed = lambda direction, local, peer, port, namespace=ns, protocol="TCP": connection_allowed(
                    manifests, direction, local, peer, namespace, ns, port, protocol)
                self.assertTrue(allowed("ingress", "web", "traefik", 8080, "kube-system"))
                self.assertTrue(allowed("egress", "web", "api", 8080))
                self.assertTrue(allowed("ingress", "api", "web", 8080))
                self.assertFalse(allowed("ingress", "api", "traefik", 8080, "kube-system"))
                self.assertFalse(allowed("egress", "web", "mongo", 27017))
                self.assertFalse(allowed("ingress", "mongo", "web", 27017))
                self.assertTrue(allowed("ingress", "galera", "galera", 4567, ns, "UDP"))
                self.assertTrue(allowed("egress", "worker", "rabbitmq", 5672))
                self.assertTrue(allowed("ingress", "rabbitmq", "otel-gateway", 15692, "observability"))
                self.assertFalse(allowed("ingress", "rabbitmq", "api", 15672))
                self.assertTrue(allowed("ingress", "rabbitmq", "rabbitmq-init", 15672))
                self.assertFalse(allowed("ingress", "mongo", "api", 27017, "default"))
                self.assertTrue(allowed("egress", "api", "otel-agent", 4318, "observability"))

    def test_tls_auth_rate_limit_and_health_exception(self):
        for ns, manifests in self.app.items():
            ingress = manifests["Ingress", "catalog"]
            health = manifests["Ingress", "catalog-health"]
            certificate = manifests["Certificate", "catalog-tls"]["spec"]
            for resource in (ingress, health):
                annotations = resource["metadata"]["annotations"]
                self.assertEqual(annotations["traefik.ingress.kubernetes.io/router.entrypoints"], "websecure")
                self.assertIn(f"{ns}-catalog-rate@", annotations["traefik.ingress.kubernetes.io/router.middlewares"])
                self.assertEqual(resource["spec"]["tls"][0]["hosts"], certificate["dnsNames"])
            self.assertIn(f"{ns}-catalog-auth@", ingress["metadata"]["annotations"]["traefik.ingress.kubernetes.io/router.middlewares"])
            self.assertNotIn("catalog-auth", health["metadata"]["annotations"]["traefik.ingress.kubernetes.io/router.middlewares"])
            self.assertEqual([(p["path"], p["pathType"]) for p in health["spec"]["rules"][0]["http"]["paths"]], [("/api/readyz", "Exact")])
            self.assertEqual(certificate["privateKey"]["rotationPolicy"], "Always")

    def test_no_embedded_secret_objects_and_limited_admin(self):
        for manifests in self.app.values():
            self.assertFalse(any(kind == "Secret" for kind, _ in manifests))
            for (kind, name), workload in manifests.items():
                if kind not in WORKLOADS:
                    continue
                for container in workload["spec"]["template"]["spec"]["containers"]:
                    for entry in container.get("env", []):
                        if any(key in entry["name"] for key in ("PASSWORD", "ADMIN_USER", "AMQP_USER")):
                            secret = entry["valueFrom"]["secretKeyRef"]["name"]
                            if secret == "rabbitmq-default-user":
                                self.assertEqual(name, "rabbitmq-init")
            for name in ("api", "worker"):
                env = {e["name"]: e for e in manifests["Deployment", name]["spec"]["template"]["spec"]["containers"][0]["env"]}
                self.assertEqual(env["DB_PASSWORD"]["valueFrom"]["secretKeyRef"]["key"], "DB_READ_PASSWORD")
                self.assertEqual(env["MONGO_PASSWORD"]["valueFrom"]["secretKeyRef"]["key"],
                                 "MONGO_READ_PASSWORD" if name == "api" else "MONGO_WRITE_PASSWORD")

    def test_audit_logs_metadata_only_and_wazuh_rules(self):
        audit = yaml.safe_load((ROOT / "security/k3s-audit-policy.yaml").read_text())
        self.assertTrue(all(r["level"] in {"None", "Metadata"} for r in audit["rules"]))
        rules = ElementTree.parse(ROOT / "security/wazuh/local_rules.xml").getroot()
        self.assertEqual({r.attrib["id"] for r in rules}, {"110101", "110102"})
        agent = next(yaml.safe_load_all((ROOT / "security/wazuh/agent.yaml").read_text()))
        profile = ElementTree.fromstring(agent["data"]["ossec.conf"])
        self.assertEqual(profile.findtext("./active-response/disabled"), "yes")

    def test_wazuh_internal_ports_and_fim_scope(self):
        ns = "security-monitoring"
        policies = {(doc["kind"], doc["metadata"]["name"]): doc for doc in yaml.safe_load_all(
            (ROOT / "security/wazuh/network.yaml").read_text())}
        manager = {"app": "wazuh-manager"}
        indexer = {"app": "wazuh-indexer"}
        dashboard = {"app": "wazuh-dashboard"}
        agent = {"app.kubernetes.io/name": "wazuh-agent"}
        for local, peer, port, expected in (
            (manager, agent, 1514, True), (manager, agent, 1515, True),
            (manager, manager, 1516, True), (manager, dashboard, 55000, True),
            (indexer, manager, 9200, True), (indexer, dashboard, 9200, True),
            (indexer, indexer, 9300, True), (indexer, agent, 9200, False),
            (manager, agent, 55000, False), (dashboard, agent, 5601, False),
            (manager, {}, 1515, False),
        ):
            self.assertEqual(connection_allowed(policies, "ingress", local, peer, ns, ns, port),
                             expected, (local, peer, port))
        self.assertFalse(connection_allowed(policies, "ingress", manager, agent, "default", ns, 1515))
        config, agent = yaml.safe_load_all((ROOT / "security/wazuh/agent.yaml").read_text())
        mounts = agent["spec"]["template"]["spec"]["volumes"]
        self.assertEqual({m["hostPath"]["path"] for m in mounts if "hostPath" in m}, {
            "/etc/rancher/k3s/config.yaml", "/etc/rancher/k3s/audit-policy.yaml",
            "/var/log/k3s", "/var/log/pods",
        })
        watch = ElementTree.fromstring(config["data"]["ossec.conf"]).find("./syscheck/directories")
        self.assertEqual(watch.attrib["report_changes"], "no")

    def test_wazuh_rule_filters_with_synthetic_audit_events(self):
        rules = ElementTree.parse(ROOT / "security/wazuh/local_rules.xml").getroot()
        base = {"apiVersion": "audit.k8s.io/v1", "stage": "ResponseComplete"}
        for fields, expected in (
            ({"responseStatus.code": 403, "verb": "get", "objectRef.resource": "pods"}, {"110101"}),
            ({"responseStatus.code": 201, "verb": "create", "objectRef.resource": "rolebindings"}, {"110102"}),
            ({"responseStatus.code": 200, "verb": "deletecollection", "objectRef.resource": "secrets"}, {"110102"}),
            ({"responseStatus.code": 200, "verb": "list", "objectRef.resource": "secrets"}, set()),
            ({"responseStatus.code": 201, "verb": "create", "objectRef.resource": "configmaps"}, set()),
            ({"responseStatus.code": 403, "stage": "ResponseStarted"}, set()),
            ({"responseStatus.code": 403, "apiVersion": "v1"}, set()),
        ):
            event = base | fields
            found = {rule.attrib["id"] for rule in rules if all(
                re.search(f.text, str(event.get(f.attrib["name"], ""))) for f in rule.findall("field")
            )}
            self.assertEqual(found, expected, event)

    def test_release_policy_uses_exact_oidc_workflow_and_digest(self):
        config, source = yaml.safe_load_all((ROOT / "security/policies/verify-catalog-images.yaml.example").read_text())
        rule = config["spec"]["rules"][0]["verifyImages"][0]
        self.assertTrue(rule["required"] and rule["verifyDigest"])
        self.assertFalse(rule["mutateDigest"])
        validate = source["spec"]["rules"][0]["validate"]
        self.assertEqual(validate["failureAction"], "Enforce")
        self.assertEqual(validate["foreach"][0]["list"], "request.object.spec.[containers, initContainers, ephemeralContainers][]")
        attestor = rule["attestors"][0]["entries"][0]["keyless"]
        self.assertEqual(attestor["issuer"], "https://token.actions.githubusercontent.com")
        self.assertTrue(attestor["subject"].endswith("/.github/workflows/release.yml@refs/heads/main"))
        self.assertNotIn("*", attestor["subject"])


if __name__ == "__main__":
    sys.exit(not unittest.main(exit=False).result.wasSuccessful())
