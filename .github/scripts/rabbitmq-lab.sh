# Sourced by k3s-ha-lab.sh on a GitHub-hosted runner.
rabbit_setup() {
  local operator=https://github.com/rabbitmq/cluster-operator/releases/download/v2.19.0/cluster-operator.yml
  kube apply --server-side -f "$operator"
  kube wait --for=condition=Established crd/rabbitmqclusters.rabbitmq.com --timeout=90s
  kube -n rabbitmq-system --request-timeout=130s rollout status deployment/rabbitmq-cluster-operator --timeout=120s
  kubectl kustomize clusters/prod | python3 -c '
import sys
import yaml

selected = {"Namespace", "RabbitmqCluster"}
manifests = [doc for doc in yaml.safe_load_all(sys.stdin) if doc and doc["kind"] in selected]
assert {doc["kind"] for doc in manifests} == selected and len(manifests) == 2
for doc in manifests:
    if doc["kind"] == "RabbitmqCluster":
        assert doc["spec"]["persistence"]["storageClassName"] == "parcial3-replicated"
        doc["spec"]["persistence"]["storageClassName"] = "local-path"
yaml.safe_dump_all(manifests, sys.stdout)
' > "$evidence/rabbitmq-manifests.yaml"
  kube apply -f "$evidence/rabbitmq-manifests.yaml"
  for attempt in {1..60}; do
    if kube -n "$ns" get statefulset rabbitmq-server >/dev/null 2>&1; then break; fi
    sleep 2
  done
  kube -n "$ns" --request-timeout=250s rollout status statefulset/rabbitmq-server --timeout=240s
}

rabbit_snapshot() { kube -n "$ns" get pods,pvc -o json > "$evidence/$1.json"; }
rabbit_forward() {
  if [[ -n "$forward_pid" ]]; then
    kill "$forward_pid" 2>/dev/null || true
    wait "$forward_pid" 2>/dev/null || true
  fi
  kubectl --kubeconfig "$KUBECONFIG" --context "k3d-$cluster" -n "$ns" \
    port-forward --address 127.0.0.1 "pod/$1" 15672:15672 5672:5672 \
    > "$evidence/port-forward-$1.log" 2>&1 &
  forward_pid=$!
  for attempt in {1..30}; do
    kill -0 "$forward_pid"
    if grep -Fq 'Forwarding from 127.0.0.1:5672' "$evidence/port-forward-$1.log"; then return; fi
    sleep 1
  done
  return 1
}
rabbit_client() { timeout 120 node .github/scripts/rabbitmq-lab.cjs "$@"; }

rabbit_credentials() {
  export RABBIT_USER RABBIT_PASSWORD LAB_RUN_ID="$GITHUB_RUN_ID-$GITHUB_RUN_ATTEMPT"
  RABBIT_USER=$(kube -n "$ns" get secret rabbitmq-default-user -o jsonpath='{.data.username}' | base64 -d)
  RABBIT_PASSWORD=$(kube -n "$ns" get secret rabbitmq-default-user -o jsonpath='{.data.password}' | base64 -d)
}

rabbitmq_lab() (
  set -euo pipefail
  local ns=parcial3-prod forward_pid='' leader failed_node pod
  trap 'if [[ -n "$forward_pid" ]]; then kill "$forward_pid" 2>/dev/null || true; wait "$forward_pid" 2>/dev/null || true; fi' EXIT
  rabbit_setup
  rabbit_credentials
  rabbit_snapshot before
  rabbit_forward rabbitmq-server-0
  rabbit_client seed | tee -a "$evidence/messages.txt"
  rabbit_client status 3 > "$evidence/quorum-before.json"
  leader=$(jq -er '.leader | split("@")[1] | split(".")[0] | select(test("^rabbitmq-server-[012]$"))' "$evidence/quorum-before.json")
  failed_node=$(kube -n "$ns" get pod "$leader" -o jsonpath='{.spec.nodeName}')
  pod=rabbitmq-server-0
  if [[ "$leader" == "$pod" ]]; then pod=rabbitmq-server-1; fi
  rabbit_forward "$pod"
  kube cordon "$failed_node"
  kube -n "$ns" --request-timeout=130s delete pod "$leader" --timeout=120s
  rabbit_client status 2 "$leader" > "$evidence/quorum-during.json"
  rabbit_snapshot during
  rabbit_client consume before | tee -a "$evidence/messages.txt"
  rabbit_client publish during | tee -a "$evidence/messages.txt"
  kube uncordon "$failed_node"
  kube -n "$ns" --request-timeout=190s rollout status statefulset/rabbitmq-server --timeout=180s
  rabbit_client status 3 > "$evidence/quorum-after.json"
  rabbit_client consume during | tee -a "$evidence/messages.txt"
  rabbit_snapshot after
  python3 clusters/platform/data-operators/check-recovery.py rabbitmq "$leader" \
    "$evidence/before.json" "$evidence/during.json" "$evidence/after.json" |
    tee "$evidence/result.txt"
)
