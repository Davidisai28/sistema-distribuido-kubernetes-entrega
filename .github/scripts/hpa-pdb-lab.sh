#!/usr/bin/env bash
set -euo pipefail
umask 077
: "${RUNNER_TEMP:?}" "${LAB_NAME:?}"
LAB_ROOT="$RUNNER_TEMP/parcial3-hpa-pdb"
[[ "${RUNNER_ENVIRONMENT:-}" == github-hosted && "$LAB_NAME" =~ ^p3-hpa-[0-9]+-[0-9]+$ ]]
export DOCKER_HOST=unix:///var/run/docker.sock
unset DOCKER_CONTEXT
export KUBECONFIG="$LAB_ROOT/kubeconfig"
context="k3d-$LAB_NAME"
namespace=parcial3-hpa-pdb-lab
image=docker.io/library/busybox:1.37.0
evidence="$LAB_ROOT/evidence"
mkdir -p "$evidence"
cluster() { kubectl --kubeconfig "$KUBECONFIG" --context "$context" --request-timeout=8s "$@"; }
lab() { cluster -n "$namespace" "$@"; }
capacity() {
  awk '/MemAvailable:/ {print int($2/1024)}' /proc/meminfo
}
note() { printf '%s %s\n' "$(date -u '+%FT%TZ')" "$*" | tee -a "$evidence/result.txt"; }

preflight() {
  local cpu ram disk docker_root
  cpu=$(nproc)
  ram=$(capacity)
  docker_root=$(docker info --format '{{.DockerRootDir}}') || docker_root=
  disk=0
  if [[ -n "$docker_root" ]]; then
    disk=$(df -Pm "$docker_root" | awk 'NR==2 {print $4}') || disk=0
  fi
  printf 'run=%s attempt=%s commit=%s cpu=%s ram_available_mib=%s docker_free_mib=%s\n' \
    "$GITHUB_RUN_ID" "$GITHUB_RUN_ATTEMPT" "$GITHUB_SHA" "$cpu" "$ram" "$disk" > "$evidence/preflight.txt"
  if [[ $(uname -m) != x86_64 ]] || ! command -v kubectl >/dev/null ||
      (( cpu < 2 || ram < 4500 || disk < 12000 )); then
    note 'SKIPPED: runner capacity or prerequisites insufficient; no cluster created'
    echo 'eligible=false' >> "$GITHUB_OUTPUT"
    return
  fi
  echo 'eligible=true' >> "$GITHUB_OUTPUT"
}

cleanup() {
  [[ -f "$LAB_ROOT/creation-attempted" ]] || return 0
  timeout 55 "$LAB_ROOT/k3d" cluster delete "$LAB_NAME" >> "$evidence/cleanup.log" 2>&1
  if docker ps -aq --filter "label=k3d.cluster=$LAB_NAME" | grep -q .; then
    note 'FAIL: lab containers remain after cleanup'
    return 1
  fi
  rm -- "$LAB_ROOT/creation-attempted"
  note 'Cleanup verified: no lab containers remain'
}

capture() {
  [[ -s "$KUBECONFIG" ]] || return 0
  lab get events -o json > "$evidence/events.json" 2> "$evidence/events.stderr" || true
  lab get deployments,hpa,pdb,pods -o json > "$evidence/objects.json" 2> "$evidence/objects.stderr" || true
  cluster -n kube-system logs deployment/metrics-server --tail=100 > "$evidence/metrics-server.log" 2>&1 || true
}

finish() {
  local rc=$?
  trap - EXIT
  if [[ -n "$burner" ]]; then kill "$burner" 2>/dev/null || true; fi
  (( rc == 0 )) || note "FAIL: experiment exited $rc"
  capture
  cleanup || rc=1
  exit "$rc"
}

wait_state() {
  local expected="$1" budget="$2" require_metric="$3" h d p m ready
  local until=$((SECONDS + ${4:-150}))
  while (( SECONDS < until )); do
    (( $(capacity) >= 1024 )) || { note 'FAIL: runner memory below 1024 MiB'; return 1; }
    h=$(lab get hpa hpa-probe -o json)
    d=$(lab get deployment hpa-probe -o json)
    p=$(lab get pdb hpa-probe -o json)
    m=$(cluster get --raw "/apis/metrics.k8s.io/v1beta1/namespaces/$namespace/pods")
    ready=$(jq -r '.status.readyReplicas // 0' <<< "$d")
    jq -cn --arg utc "$(date -u +%FT%TZ)" --argjson hpa "$h" --argjson dep "$d" --argjson pdb "$p" --argjson metrics "$m" \
      '{utc:$utc,hpa:$hpa.status,deployment:$dep.status,pdb:$pdb.status,metrics:$metrics.items}' >> "$evidence/samples.jsonl"
    if [[ "$ready" == "$expected" ]] &&
        jq -e --argjson n "$expected" --argjson need "$require_metric" '
          .status.currentReplicas==$n and .status.desiredReplicas==$n and
          (if $need then (.status.currentMetrics // []) != [] else true end)
        ' <<< "$h" >/dev/null &&
        jq -e --argjson n "$expected" --argjson b "$budget" '
          .status.observedGeneration==.metadata.generation and .status.currentHealthy==$n and
          .status.disruptionsAllowed==$b
        ' <<< "$p" >/dev/null; then
      return 0
    fi
    sleep 5
  done
  note "FAIL: timed out waiting for replicas=$expected and disruptionsAllowed=$budget"
  return 1
}

eviction() {
  local expected="$1" pod before after path rc=0
  before=$(lab get pod -l app=hpa-probe -o json | jq -c '[.items[] | {name:.metadata.name,uid:.metadata.uid,deletion:.metadata.deletionTimestamp}] | sort_by(.name)')
  pod=$(jq -er '.[0].name' <<< "$before")
  path="/api/v1/namespaces/$namespace/pods/$pod/eviction?dryRun=All"
  jq -cn --arg name "$pod" --arg ns "$namespace" '
    {apiVersion:"policy/v1",kind:"Eviction",metadata:{name:$name,namespace:$ns},deleteOptions:{dryRun:["All"]}}
  ' | lab create --raw "$path" -f - > "$evidence/pdb-$expected.log" 2>&1 || rc=$?
  if [[ "$expected" == denied ]]; then
    (( rc != 0 ))
    grep -qi 'TooManyRequests' "$evidence/pdb-denied.log"
    grep -qi 'disruption budget' "$evidence/pdb-denied.log"
  else
    (( rc == 0 ))
  fi
  after=$(lab get pod -l app=hpa-probe -o json | jq -c '[.items[] | {name:.metadata.name,uid:.metadata.uid,deletion:.metadata.deletionTimestamp}] | sort_by(.name)')
  [[ "$before" == "$after" ]]
  printf '%s\n' "$after" > "$evidence/pdb-$expected-pod-uids.json"
  note "PDB dry-run $expected; Pod UIDs unchanged"
}

run() {
  local pod rc=0
  burner=
  trap finish EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM
  trap 'exit 129' HUP
  curl -fsSL --retry 2 --max-time 60 https://github.com/k3d-io/k3d/releases/download/v5.8.3/k3d-linux-amd64 -o "$LAB_ROOT/k3d"
  printf '%s  %s\n' dbaa79a76ace7f4ca230a1ff41dc7d8a5036a8ad0309e9c54f9bf3836dbe853e "$LAB_ROOT/k3d" | sha256sum -c -
  chmod 700 "$LAB_ROOT/k3d"
  "$LAB_ROOT/k3d" version > "$evidence/tool-versions.txt"
  test ! -e "$KUBECONFIG"
  if "$LAB_ROOT/k3d" cluster list -o json | jq -e --arg n "$LAB_NAME" 'any(.[]; .name==$n)' >/dev/null; then
    note 'FAIL: lab name already exists'
    return 1
  fi
  touch "$LAB_ROOT/creation-attempted"
  timeout 160 "$LAB_ROOT/k3d" cluster create "$LAB_NAME" --image rancher/k3s:v1.32.13-k3s1 \
    --servers 1 --agents 0 --servers-memory 2560m --api-port 127.0.0.1:16443 \
    --k3s-arg '--disable=traefik@server:*' --k3s-arg '--disable=servicelb@server:*' \
    --kubeconfig-update-default=false --kubeconfig-switch-context=false --wait \
    > "$evidence/cluster-create.log" 2>&1
  docker update --cpus 1.5 "k3d-$LAB_NAME-server-0" >> "$evidence/cluster-create.log"
  docker update --cpus .25 --memory 128m --memory-swap 128m "k3d-$LAB_NAME-serverlb" >> "$evidence/cluster-create.log"
  "$LAB_ROOT/k3d" kubeconfig get "$LAB_NAME" > "$KUBECONFIG"
  [[ $(cluster config view --minify -o 'jsonpath={.clusters[0].cluster.server}') == https://127.0.0.1:16443 ]]
  cluster version -o json >> "$evidence/tool-versions.txt"
  cluster -n kube-system rollout status deployment/metrics-server --timeout=100s --request-timeout=0
  cluster wait apiservice/v1beta1.metrics.k8s.io --for=condition=Available --timeout=90s --request-timeout=0
  timeout 60 docker pull "$image"
  timeout 50 "$LAB_ROOT/k3d" image import "$image" -c "$LAB_NAME"
  cluster apply -f clusters/lab/hpa-pdb.yaml
  wait_state 1 0 true
  note 'HPA: 1 replica Ready with CPU metric available'
  eviction denied
  pod=$(lab get pods -l app=hpa-probe -o 'jsonpath={.items[0].metadata.name}')
  timeout 130 kubectl --kubeconfig "$KUBECONFIG" --context "$context" -n "$namespace" exec "$pod" -- \
    timeout 110 sh -c 'while :; do :; done' > "$evidence/load.log" 2>&1 &
  burner=$!
  wait_state 2 1 true 95
  note 'HPA: 2 replicas Ready after bounded CPU stimulus'
  eviction allowed
  wait "$burner" || rc=$?
  burner=
  if (( rc != 124 && rc != 143 )); then
    note "FAIL: CPU stimulus ended with unexpected exit $rc"
    return 1
  fi
  wait_state 1 0 true
  note 'PASS: HPA 1 -> 2 -> 1 and both PDB dry-runs'
}

case "${1:-}" in
  preflight) preflight ;;
  run) run ;;
  cleanup) cleanup ;;
  *) exit 2 ;;
esac
