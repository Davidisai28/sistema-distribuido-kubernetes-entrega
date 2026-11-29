#!/usr/bin/env bash
set -euo pipefail
umask 077
: "${RUNNER_TEMP:?}"
[[ "${GITHUB_ACTIONS:-}" == true && "${RUNNER_ENVIRONMENT:-}" == github-hosted ]]
unset DOCKER_CONTEXT
export DOCKER_HOST=unix:///var/run/docker.sock

root="$RUNNER_TEMP/parcial3-k3s-ha"
evidence="$root/evidence"
k3d="$root/k3d"
cluster=parcial3-ha-dev
export KUBECONFIG="$root/kubeconfig"
mkdir -p "$evidence"

kube() {
  kubectl --kubeconfig "$KUBECONFIG" --context "k3d-$cluster" --request-timeout=8s "$@"
}

cleanup() {
  [[ -f "$root/creation-attempted" ]] || return 0
  local containers networks volumes
  timeout 55 "$k3d" cluster delete "$cluster" >> "$evidence/cleanup.log" 2>&1 || return 1
  containers=$(timeout 10 docker ps -aq --filter "label=k3d.cluster=$cluster") || return 1
  networks=$(timeout 10 docker network ls -q --filter "name=^k3d-$cluster$") || return 1
  volumes=$(timeout 10 docker volume ls -q --filter "name=^k3d-$cluster-images$") || return 1
  [[ -z "$containers$networks$volumes" ]] || return 1
  rm -f -- "$KUBECONFIG" "$root/creation-attempted" || return 1
  echo 'Cleanup verified: no lab containers, network or image volume remain' >> "$evidence/cleanup.log"
}

finish() {
  local status=$?
  trap - EXIT
  cleanup || { echo 'FAIL: cleanup could not be verified' >> "$evidence/cleanup.log"; status=1; }
  if (( status != 0 )); then
    echo "FAIL: lab exited with status $status" >> "$evidence/result.txt"
  fi
  exit "$status"
}

preflight() {
  local cpu memory docker_root disk
  cpu=$(nproc)
  memory=$(awk '/^MemAvailable:/ {print int($2/1024)}' /proc/meminfo)
  docker_root=$(timeout 10 docker info --format '{{.DockerRootDir}}') || return 1
  disk=$(df -Pm "$docker_root" | awk 'NR==2 {print $4}') || return 1
  printf 'utc=%s run=%s attempt=%s sha=%s cpu=%s available_mib=%s disk_mib=%s\n' \
    "$(date -u +%FT%TZ)" "$GITHUB_RUN_ID" "$GITHUB_RUN_ATTEMPT" "$GITHUB_SHA" \
    "$cpu" "$memory" "$disk" | tee "$evidence/preflight.txt"
  [[ $(uname -m) == x86_64 ]] && (( cpu >= 2 && memory >= 6500 && disk >= 10000 ))
}

download_tools() {
  local etcd_release=https://github.com/etcd-io/etcd/releases/download/v3.5.21
  local etcd_archive=etcd-v3.5.21-linux-amd64.tar.gz
  curl -fsSL --retry 2 --max-time 60 https://github.com/k3d-io/k3d/releases/download/v5.8.3/k3d-linux-amd64 -o "$k3d"
  printf '%s  %s\n' dbaa79a76ace7f4ca230a1ff41dc7d8a5036a8ad0309e9c54f9bf3836dbe853e "$k3d" | sha256sum -c -
  chmod 700 "$k3d"
  "$k3d" version
  [[ "$scenario" == quorum ]] || return 0
  curl -fsSL --retry 2 --max-time 60 "$etcd_release/$etcd_archive" -o "$root/$etcd_archive"
  printf '%s  %s\n' adddda4b06718e68671ffabff2f8cee48488ba61ad82900e639d108f2148501c "$root/$etcd_archive" | sha256sum -c -
  tar -xzf "$root/$etcd_archive" -C "$root" --strip-components=1 "${etcd_archive%.tar.gz}/etcdctl"
  "$root/etcdctl" version
}

run() {
  local scenario=${LAB_SCENARIO:-quorum}
  local image=rancher/k3s:v1.32.13-k3s1
  local servers=3 memory=2g
  local disabled=traefik,servicelb,metrics-server,local-storage
  local -a scenario_args=()
  case "$scenario" in
    quorum|topology) ;;
    flux) servers=1; memory=3g ;;
    corte-dns)
      scenario_args=(--port "127.0.0.3:18880:30088@server:0")
      ;;
    metallb)
      disabled=servicelb,metrics-server,local-storage
      scenario_args=(--subnet 172.29.240.0/24)
      ;;
    datos-galera|datos-mongo|datos-redis|roles-galera|roles-mongo|roles-redis) disabled=traefik,servicelb,metrics-server ;;
    wazuh)
      servers=1
      memory=10g
      disabled=traefik,servicelb,metrics-server
      printf '%s\n' '# Perfil temporal del laboratorio Wazuh' > "$root/wazuh-k3s.yaml"
      cp security/k3s-audit-policy.yaml "$root/wazuh-audit.yaml"
      mkdir -p "$root/wazuh-audit"
      scenario_args=(
        --volume "$root/wazuh-k3s.yaml:/etc/rancher/k3s/config.yaml@server:*"
        --volume "$root/wazuh-audit.yaml:/etc/rancher/k3s/audit-policy.yaml:ro@server:*"
        --volume "$root/wazuh-audit:/var/log/k3s@server:*"
        --k3s-arg '--kube-apiserver-arg=audit-policy-file=/etc/rancher/k3s/audit-policy.yaml@server:*'
        --k3s-arg '--kube-apiserver-arg=audit-log-path=/var/log/k3s/audit.log@server:*'
      )
      ;;
    rabbitmq) disabled=traefik,servicelb,metrics-server ;;
    resilience)
      disabled=traefik,servicelb,metrics-server
      scenario_args=(--port '127.0.0.1:18084:30084@server:0')
      ;;
    cis|cis-controles)
      image=rancher/k3s:v1.29.15-k3s1
      scenario_args=(
        --volume "$PWD/security/k3s-audit-policy.yaml:/etc/rancher/k3s/audit-policy.yaml:ro@server:*"
        --k3s-arg '--secrets-encryption@server:*'
        --k3s-arg '--kube-apiserver-arg=anonymous-auth=false@server:*'
        --k3s-arg '--kube-apiserver-arg=profiling=false@server:*'
        --k3s-arg '--kube-controller-manager-arg=profiling=false@server:*'
        --k3s-arg '--kube-scheduler-arg=profiling=false@server:*'
        --k3s-arg '--kubelet-arg=read-only-port=0@server:*'
        --k3s-arg '--kube-apiserver-arg=audit-policy-file=/etc/rancher/k3s/audit-policy.yaml@server:*'
        --k3s-arg '--kube-apiserver-arg=audit-log-path=/var/lib/rancher/k3s/server/audit.log@server:*'
        --k3s-arg '--kube-apiserver-arg=audit-log-maxage=7@server:*'
        --k3s-arg '--kube-apiserver-arg=audit-log-maxbackup=3@server:*'
        --k3s-arg '--kube-apiserver-arg=audit-log-maxsize=20@server:*'
      )
      ;;
    *) return 2 ;;
  esac
  trap finish EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM
  preflight || { echo 'Insufficient runner capacity for the control plane'; exit 1; }
  python3 -c 'import yaml'
  download_tools
  timeout 10 "$k3d" cluster list -o json |
    jq -e --arg cluster "$cluster" 'all(.[]; .name != $cluster)' >/dev/null
  kubectl version --client
  touch "$root/creation-attempted"
  timeout 300 "$k3d" cluster create "$cluster" --servers "$servers" --agents 0 \
    --image "$image" --servers-memory "$memory" \
    --api-port 127.0.0.1:19443 --timeout 240s \
    --kubeconfig-update-default=false --kubeconfig-switch-context=false \
    --k3s-arg "--disable=$disabled@server:*" "${scenario_args[@]}"
  "$k3d" kubeconfig get "$cluster" > "$KUBECONFIG"
  kube wait --for=condition=Ready nodes --all --timeout=150s
  kube get nodes -o wide | tee "$evidence/nodes-before.txt"
  if [[ "$scenario" == flux ]]; then
    source .github/scripts/flux-bootstrap-lab.sh
    flux_bootstrap_lab
    return
  fi
  if [[ "$scenario" == wazuh ]]; then
    source .github/scripts/wazuh-lab.sh
    wazuh_lab
    return
  fi
  if [[ "$scenario" == cis-controles ]]; then
    source .github/scripts/cis-controls-lab.sh
    cis_controls_lab
    return
  fi
  if [[ "$scenario" == corte-dns ]]; then
    source .github/scripts/dns-cutover-lab.sh
    dns_cutover_lab
    return
  fi
  if [[ "$scenario" == datos-* || "$scenario" == roles-* ]]; then
    source .github/scripts/data-operators-lab.sh
    data_operators_lab "${scenario#*-}" "${scenario%%-*}"
    return
  fi
  if [[ "$scenario" == rabbitmq || "$scenario" == cis || "$scenario" == resilience || "$scenario" == metallb ]]; then
    source ".github/scripts/$scenario-lab.sh"
    "${scenario}_lab"
    return
  fi
  if [[ "$scenario" == topology ]]; then
    timeout 240 python3 -u .github/scripts/topology-lab.py "$evidence"
    echo 'PASS: production scheduling rules distributed lightweight replicas across three nodes' |
      tee "$evidence/result.txt"
    return
  fi
  kube create namespace parcial3-ha-smoke
  kube label namespace parcial3-ha-smoke parcial3.lab/quorum=isolated
  PATH="$root:$PATH" python3 -u docs/phase-ha-lab.py quorum \
    --kubeconfig "$KUBECONFIG" --etcdctl "$root/etcdctl" --inject-failure | tee "$evidence/quorum.txt"
  kube get nodes -o wide | tee "$evidence/nodes-after.txt"
  echo 'PASS: three voting members, API read/write during leader loss and member recovery' \
    | tee "$evidence/result.txt"
}

case "${1:-}" in
  run) run ;;
  cleanup) cleanup ;;
  *) exit 2 ;;
esac
