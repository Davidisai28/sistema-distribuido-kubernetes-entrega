# Sourced by k3s-ha-lab.sh on a GitHub-hosted runner.
cis_lab() {
  kube get nodes -o json | jq -e '
    .items | length == 3 and all(.[]; .status.nodeInfo.kubeletVersion | startswith("v1.29."))
  '
  local ordinal node
  for ordinal in 0 1 2; do
    node="k3d-$cluster-server-$ordinal"
    docker exec "$node" sh -ec 'chmod 600 /var/lib/rancher/k3s/server/tls/*.crt'
    docker exec "$node" k3s secrets-encrypt status | tee -a "$evidence/secrets-encryption.txt"
    docker exec "$node" test -s /var/lib/rancher/k3s/server/audit.log
  done
  [[ $(grep -c '^Encryption Status: Enabled$' "$evidence/secrets-encryption.txt") == 3 ]]
  [[ $(grep -c '^Server Encryption Hashes: All hashes match$' "$evidence/secrets-encryption.txt") == 3 ]]
  # k3d writes K3s startup records to container logs instead of journald.
  for ordinal in 0 1 2; do
    node="k3d-$cluster-server-$ordinal"
    docker logs "$node" 2>&1 | python3 -c '
import json
import re
import sys

wanted = {
    "kube-apiserver": {"anonymous-auth", "profiling", "authorization-mode", "enable-admission-plugins",
                       "tls-cipher-suites", "audit-policy-file", "audit-log-path"},
    "kube-controller-manager": {"profiling", "use-service-account-credentials"},
    "kube-scheduler": {"profiling", "bind-address"},
    "kubelet": {"read-only-port"},
}
observed = {}
for line in sys.stdin:
    match = re.search(r"Running (kube-[a-z-]+|kubelet) (.+)", line)
    if match and match[1] in wanted:
        observed[match[1]] = {flag: value for flag, value in re.findall(r"--([a-z-]+)=([^\s\"]+)", match[2])
                              if flag in wanted[match[1]]}
print(json.dumps({"node": sys.argv[1], "startup_flags": observed}))
' "$node"
  done > "$evidence/k3s-startup-flags.jsonl"
  kube get clusterrolebindings -o json | jq '
    [.items[] | select(.roleRef.name == "cluster-admin") |
     {name: .metadata.name, subjects}]
  ' > "$evidence/cluster-admin-bindings.json"
  kube get serviceaccounts -A --field-selector metadata.name=default -o json | jq '
    [.items[] | {namespace: .metadata.namespace, automountServiceAccountToken}]
  ' > "$evidence/default-serviceaccounts.json"
  kube get pods -A -o json | jq '
    [.items[] | {namespace: .metadata.namespace, name: .metadata.name,
     serviceAccountName: .spec.serviceAccountName, automountServiceAccountToken: .spec.automountServiceAccountToken}]
  ' > "$evidence/pod-serviceaccounts.json"
  kube create namespace security-monitoring
  kube label namespace security-monitoring pod-security.kubernetes.io/enforce=privileged \
    pod-security.kubernetes.io/audit=restricted pod-security.kubernetes.io/warn=restricted
  kube -n kube-system --request-timeout=100s rollout status deployment/coredns --timeout=90s
  local cni_node=''
  for ordinal in 0 1 2; do
    node="k3d-$cluster-server-$ordinal"
    if docker exec "$node" test -d /var/lib/cni/networks; then
      cni_node="$node"
      break
    fi
  done
  kubectl patch --local -f security/kube-bench-job.yaml --type merge -p '{}' -o json |
    jq --arg node "$cni_node" '
      if $node == "" then
        .spec.template.spec.volumes |= map(select(.name != "cni")) |
        .spec.template.spec.containers[0].volumeMounts |= map(select(.name != "cni"))
      else
        .spec.template.spec.nodeSelector["kubernetes.io/hostname"] = $node
      end
    ' > "$evidence/cis-job.json"
  printf 'Node with CNI directory: %s\n' "${cni_node:-none}" | tee "$evidence/cni-node.txt"
  kube apply -f "$evidence/cis-job.json"
  local status=0
  kube -n security-monitoring --request-timeout=190s wait --for=condition=Complete \
    job/parcial3-kube-bench --timeout=185s || status=$?
  kube -n security-monitoring get pods -o wide | tee "$evidence/cis-pod.txt"
  kube -n security-monitoring get events -o wide > "$evidence/cis-events.txt"
  kube -n security-monitoring logs job/parcial3-kube-bench > "$evidence/cis-raw.log"
  # kube-bench prints version-discovery warnings on stdout before its JSON.
  awk '/^\{/{print}' "$evidence/cis-raw.log" > "$evidence/cis.json"
  [[ "$status" == 0 ]]
  jq -e '
    [.Controls[].tests[].results[].status] | group_by(.) |
    map({key: .[0], value: length}) | from_entries |
    select(((.PASS // 0) + (.FAIL // 0)) > 0)
  ' "$evidence/cis.json" | tee "$evidence/cis-summary.json"
  jq -r '.Controls[].tests[].results[] |
    select(.status == "FAIL") | [.test_number, .test_desc] | @tsv' \
    "$evidence/cis.json" | tee "$evidence/cis-failures.tsv"
  echo 'PASS: benchmark executed on a K3s server; see CIS findings in cis-summary.json' |
    tee "$evidence/result.txt"
}
