# Sourced only by the GitHub-hosted K3s laboratory.
resilience_lab() (
  set -euo pipefail
  source .github/scripts/rabbitmq-lab.sh
  local ns=parcial3-prod app_ns=parcial3-resilience-lab forward_pid='' load_pid=''
  local stable="k3d-$cluster-server-0" target="k3d-$cluster-server-1"
  local jmeter="$root/apache-jmeter-5.6.3" chaosd="$root/chaosd-v1.6.0-linux-amd64"
  local baseline_start baseline_end pod_start pod_end pod_after_end node_start node_end node_after_end
  local pod broker survivor broker_gone node status=0
  trap '
    if (( $? != 0 )); then
      kube -n "$app_ns" get pods,pvc -o wide > "$evidence/failure-pods.txt" 2>&1 || true
      kube -n "$app_ns" get events -o json > "$evidence/failure-events.json" 2>&1 || true
    fi
    for pid in "$forward_pid" "$load_pid"; do
      if [[ -n "$pid" ]]; then kill "$pid" 2>/dev/null || true; wait "$pid" 2>/dev/null || true; fi
    done
    if [[ $(docker inspect -f "{{.State.Running}}" "$target" 2>/dev/null) == false ]]; then
      docker start "$target" >> "$evidence/emergency-recovery.log" 2>&1 || true
    fi
  ' EXIT

  local archive=apache-jmeter-5.6.3.tgz
  curl -fsSL --retry 2 --max-time 120 "https://archive.apache.org/dist/jmeter/binaries/$archive" -o "$root/$archive"
  printf '%s  %s\n' 5978a1a35edb5a7d428e270564ff49d2b1b257a65e17a759d259a9283fc17093e522fe46f474a043864aea6910683486340706d745fcdf3db1505fd71e689083 "$root/$archive" | sha512sum -c -
  tar -xzf "$root/$archive" -C "$root"
  archive=chaosd-v1.6.0-linux-amd64.tar.gz
  curl -fsSL --retry 2 --max-time 90 "https://mirrors.chaos-mesh.org/$archive" -o "$root/$archive"
  printf '%s  %s\n' 54141e37114615e92693415fb08d3c6aa2a61118af0059e9a009be5fe1da44fb "$root/$archive" | sha256sum -c -
  tar -xzf "$root/$archive" -C "$root"
  docker build -t parcial3-resilience-chaosd:lab -f - "$chaosd" <<'DOCKERFILE'
FROM ubuntu:24.04
COPY . /chaosd/
DOCKERFILE

  helm --kubeconfig "$KUBECONFIG" --kube-context "k3d-$cluster" upgrade --install chaos-mesh chaos-mesh \
    --repo https://charts.chaos-mesh.org --version 2.8.9 -n chaos-mesh --create-namespace \
    --set chaosDaemon.runtime=containerd --set chaosDaemon.socketPath=/run/k3s/containerd/containerd.sock \
    --set controllerManager.replicaCount=1 --set dashboard.create=false --wait --timeout 240s
  kube wait --for=condition=Established crd/podchaos.chaos-mesh.org --timeout=45s

  rabbit_setup
  rabbit_credentials
  broker=$(kube -n "$ns" get pods -l app.kubernetes.io/name=rabbitmq -o json |
    jq -er --arg node "$target" '.items[] | select(.spec.nodeName == $node) | .metadata.name')
  survivor=$(kube -n "$ns" get pods -l app.kubernetes.io/name=rabbitmq -o json |
    jq -er --arg node "$stable" '.items[] | select(.spec.nodeName == $node) | .metadata.name')
  rabbit_forward "$broker"
  rabbit_client seed | tee "$evidence/messages.txt"
  rabbit_client status 3 > "$evidence/quorum-before.json"
  broker_gone=$(jq -er --arg broker "$broker" '.members[] | select(startswith("rabbit@" + $broker + "."))' "$evidence/quorum-before.json")
  rabbit_forward "$survivor"

  docker build --target api -t parcial3-resilience-api:lab application > "$evidence/build-api.log" 2>&1
  docker save parcial3-resilience-api:lab -o "$root/resilience-api.tar"
  for node in "$stable" "$target" "k3d-$cluster-server-2"; do
    docker exec -i "$node" ctr --address /run/k3s/containerd/containerd.sock --namespace k8s.io \
      images import - < "$root/resilience-api.tar"
    docker exec "$node" ctr --address /run/k3s/containerd/containerd.sock --namespace k8s.io \
      images list --quiet | grep -Fx 'docker.io/library/parcial3-resilience-api:lab'
    printf 'Imagen verificada en %s\n' "$node"
  done | tee "$evidence/imported-images.txt"
  kube create namespace "$app_ns"
  kube -n "$app_ns" create secret generic catalog-lab \
    --from-literal=DB_PASSWORD="$(openssl rand -hex 24)" \
    --from-literal=MARIADB_ROOT_PASSWORD="$(openssl rand -hex 24)" \
    --from-literal=AMQP_USER="$RABBIT_USER" --from-literal=AMQP_PASSWORD="$RABBIT_PASSWORD"
  kube -n "$app_ns" create configmap catalog-schema --from-file=database/catalog.sql
  sed "s/@STABLE_NODE@/$stable/g" clusters/lab/resilience.yaml | kube -n "$app_ns" apply -f -
  kube -n "$app_ns" --request-timeout=190s rollout status sts/catalog-sql --timeout=180s
  kube -n "$app_ns" --request-timeout=190s rollout status deployment/catalog-api --timeout=180s
  kube -n "$app_ns" get pods -l app=catalog-api -o json | jq -e '
    [.items[] | select(any(.status.conditions[]; .type == "Ready" and .status == "True")) |
      .spec.nodeName] | unique | length == 3
  '

  snapshot() {
    kube get nodes -o json > "$evidence/nodes-$1.json"
    kube -n "$app_ns" get pods,pvc -o json > "$evidence/catalog-$1.json"
    rabbit_snapshot "rabbitmq-$1"
  }
  sql() {
    kube -n "$app_ns" exec catalog-sql-0 -- sh -ec '
      export MYSQL_PWD="$MARIADB_PASSWORD"
      exec mariadb --user=catalog --batch --skip-column-names catalog --execute "$1"
    ' sh "$1"
  }
  catalog() {
    curl -fsS --max-time 8 http://127.0.0.1:18084/api/products/cheapest |
      jq -eSc 'select(length == 10 and any(.[]; .sku == "ST-001"))' > "$evidence/products-$1.json"
  }
  bindings() {
    jq -r '.items[] | select(.kind == "PersistentVolumeClaim" and .status.phase == "Bound") |
      [.metadata.name,.metadata.uid,.spec.volumeName] | @tsv' "$1" | sort
  }
  now() { date -u +%s%3N; }

  local marker="P8.2 ${GITHUB_RUN_ID}-${GITHUB_RUN_ATTEMPT}"
  [[ "$marker" =~ ^P8[.]2\ [0-9]+-[0-9]+$ ]]
  sql "UPDATE products SET description='$marker' WHERE sku='ST-001';"
  snapshot before
  catalog before
  jq -e --arg marker "$marker" 'any(.[]; .sku == "ST-001" and .description == $marker)' \
    "$evidence/products-before.json"
  python3 docs/phase8-resilience-slo.py prepare "$root/resilience.jmx" --seconds 480 --interval-ms 100
  "$jmeter/bin/jmeter" -n -t "$root/resilience.jmx" -Jport=18084 \
    -Jjmeter.save.saveservice.output_format=csv -Jjmeter.save.saveservice.timestamp_format=ms \
    -Jjmeter.save.saveservice.print_field_names=true -Jjmeterengine.nongui.port=4459 \
    -Jjmeterengine.nongui.maxport=4459 -l "$evidence/resilience.jtl" \
    -j "$evidence/jmeter.log" > "$evidence/jmeter-console.log" 2>&1 &
  load_pid=$!
  for attempt in {1..30}; do
    kill -0 "$load_pid"
    if [[ -s "$evidence/resilience.jtl" ]]; then break; fi
    sleep 1
  done
  [[ -s "$evidence/resilience.jtl" ]]
  sleep 6
  baseline_start=$(now)
  sleep 20
  baseline_end=$(now)
  printf 'baseline %s %s\n' "$baseline_start" "$baseline_end" > "$evidence/windows.tsv"

  pod=$(kube -n "$app_ns" get pods -l app=catalog-api -o json |
    jq -er --arg node "$target" '.items[] | select(.spec.nodeName == $node) | .metadata.name')
  pod_start=$(now)
  cat <<YAML | kube apply -f -
apiVersion: chaos-mesh.org/v1alpha1
kind: PodChaos
metadata:
  name: p82-api-kill
  namespace: $app_ns
spec:
  action: pod-kill
  mode: one
  selector:
    pods:
      $app_ns: [$pod]
YAML
  kube -n "$app_ns" --request-timeout=65s wait --for=delete "pod/$pod" --timeout=60s
  kube -n "$app_ns" --request-timeout=95s rollout status deployment/catalog-api --timeout=90s
  printf 'pod_replaced_ms=%s pod=%s\n' "$(( $(now) - pod_start ))" "$pod" |
    tee -a "$evidence/recovery.txt"
  kube -n "$app_ns" get podchaos p82-api-kill -o json > "$evidence/podchaos.json"
  jq -e 'any(.status.experiment.containerRecords[]?; .phase == "Injected")' "$evidence/podchaos.json"
  kube -n "$app_ns" --request-timeout=50s delete podchaos p82-api-kill --timeout=45s
  # Keep enough samples even when the controller replaces the Pod immediately.
  sleep 10
  pod_end=$(now)
  catalog after-pod
  snapshot after-pod
  sleep 15
  pod_after_end=$(now)
  printf 'pod %s %s\npod_recovery %s %s\n' \
    "$pod_start" "$pod_end" "$pod_end" "$pod_after_end" >> "$evidence/windows.tsv"

  docker inspect "$target" | jq -e --arg cluster "$cluster" '.[0].Config.Labels["k3d.cluster"] == $cluster'
  docker update --restart=no "$target" >/dev/null
  node_start=$(now)
  # Join only this disposable node PID namespace. Chaosd never sees the host PID namespace.
  # The k3d node is unconfined. Match its AppArmor signal domain without
  # granting the injector any capability other than the signal capability.
  docker run --rm --network none --pid="container:$target" \
    --security-opt apparmor=unconfined --security-opt no-new-privileges \
    --cap-drop ALL --cap-add KILL parcial3-resilience-chaosd:lab sh -ec '
    set -- $(for item in /proc/[0-9]*/comm; do
      case "$(cat "$item" 2>/dev/null || true)" in
        k3s|k3s-server)
          pid=${item#/proc/}
          printf "%s\n" "${pid%/comm}"
          ;;
      esac
    done)
    test "$#" = 1
    echo "Chaosd targets k3s PID $1"
    exec /chaosd/chaosd attack process kill --process "$1"
  ' > "$evidence/chaosd.log" 2>&1 || status=$?
  printf 'chaosd_exit=%s\n' "$status" >> "$evidence/chaosd.log"
  grep -Eq '^Chaosd targets k3s PID [0-9]+$' "$evidence/chaosd.log"
  for attempt in {1..15}; do
    if [[ $(docker inspect -f '{{.State.Running}}' "$target") == false ]]; then break; fi
    sleep 1
  done
  docker inspect "$target" | jq -e '.[0].State | select(.Running == false) | {ExitCode, FinishedAt}' > "$evidence/node-stopped.json"
  kube --request-timeout=80s wait --for=condition=Ready=Unknown "node/$target" --timeout=75s
  snapshot during-node
  rabbit_client status 2 > "$evidence/quorum-during.json"
  jq -e --arg broker "$broker_gone" '.online | index($broker) == null' "$evidence/quorum-during.json"
  rabbit_client consume before | tee -a "$evidence/messages.txt"
  rabbit_client publish during | tee -a "$evidence/messages.txt"
  catalog during-node
  docker start "$target" > "$evidence/node-started.txt"
  kube --request-timeout=130s wait --for=condition=Ready "node/$target" --timeout=120s
  kube -n "$app_ns" --request-timeout=95s rollout status deployment/catalog-api --timeout=90s
  rabbit_client status 3 > "$evidence/quorum-after.json"
  node_end=$(now)
  printf 'node_recovered_ms=%s node=%s\n' "$(( node_end - node_start ))" "$target" |
    tee -a "$evidence/recovery.txt"
  rabbit_client consume during | tee -a "$evidence/messages.txt"
  snapshot after
  catalog after
  sleep 15
  node_after_end=$(now)
  printf 'node %s %s\nnode_recovery %s %s\n' \
    "$node_start" "$node_end" "$node_end" "$node_after_end" >> "$evidence/windows.tsv"
  kill -0 "$load_pid"
  "$jmeter/bin/shutdown.sh" 4459 >> "$evidence/jmeter-console.log" 2>&1
  wait "$load_pid"
  load_pid=''

  # Record the SLO verdict even when the isolated persistence check fails.
  kube -n "$app_ns" get events -o json > "$evidence/events.json"
  local slo_status=0
  python3 docs/phase8-resilience-slo.py report "$evidence/resilience.jtl" \
    --baseline "$baseline_start" "$baseline_end" --pod "$pod_start" "$pod_end" \
    --pod-recovery "$pod_end" "$pod_after_end" --node "$node_start" "$node_end" \
    --node-recovery "$node_end" "$node_after_end" | tee "$evidence/slo.json" || slo_status=$?

  sql_storage_identity() {
    local pod_json claim pvc_json volume
    pod_json=$(kube -n "$app_ns" get pod catalog-sql-0 -o json) || return
    claim=$(jq -er '[.spec.volumes[] | .persistentVolumeClaim.claimName // empty] |
      select(length == 1) | .[0]' <<< "$pod_json") || return
    pvc_json=$(kube -n "$app_ns" get pvc "$claim" -o json) || return
    volume=$(jq -er 'select(.status.phase == "Bound") | .spec.volumeName' <<< "$pvc_json") || return
    kube get pv "$volume" -o json | jq -ec --argjson pvc "$pvc_json" '
      select(.status.phase == "Bound" and .spec.claimRef.uid == $pvc.metadata.uid) |
      {claim: $pvc.metadata.name, claim_uid: $pvc.metadata.uid,
       volume: .metadata.name, volume_uid: .metadata.uid}
    '
  }

  capture_sql_recovery() {
    kube -n "$app_ns" logs catalog-sql-0 --tail=100 --timestamps \
      > "$evidence/mariadb-after-restart.log" 2>&1 || true
    kube -n "$app_ns" logs -l app=catalog-api --all-containers --tail=100 --timestamps --prefix \
      > "$evidence/api-after-sql-restart.log" 2>&1 || true
  }

  wait_catalog_recovery() {
    local deadline=$((SECONDS + 60)) attempt=0 code=0
    local response="$root/catalog-after-sql.json"
    while (( SECONDS + 5 <= deadline )); do
      attempt=$((attempt + 1))
      code=0
      curl --fail --silent --show-error --connect-timeout 2 --max-time 5 \
        --output "$response" http://127.0.0.1:18084/api/products/cheapest || code=$?
      printf '%s intento=%s curl=%s\n' "$(now)" "$attempt" "$code"
      if (( code == 0 )) &&
          jq -eSc 'select(length == 10)' "$response" > "$evidence/products-after-sql-restart.json" &&
          cmp -s "$evidence/products-before.json" "$evidence/products-after-sql-restart.json"; then
        return 0
      fi
      sleep 2
    done
    echo 'La API no recuperó el catálogo original en 60 segundos'
    return 1
  }

  local sql_uid recovery_status=0
  sql_uid=$(kube -n "$app_ns" get pod catalog-sql-0 -o jsonpath='{.metadata.uid}')
  sql_storage_identity > "$evidence/sql-storage-before.json"
  kube -n "$app_ns" --request-timeout=95s delete pod catalog-sql-0 --timeout=90s
  kube -n "$app_ns" --request-timeout=125s rollout status statefulset/catalog-sql --timeout=120s
  [[ $(kube -n "$app_ns" get pod catalog-sql-0 -o jsonpath='{.metadata.uid}') != "$sql_uid" ]]
  sql "SELECT description FROM products WHERE sku='ST-001';" > "$evidence/sql-after-restart.txt"
  [[ $(cat "$evidence/sql-after-restart.txt") == "$marker" ]]
  sql_storage_identity > "$evidence/sql-storage-after.json"
  cmp "$evidence/sql-storage-before.json" "$evidence/sql-storage-after.json"

  # JMeter is already stopped. This measures recovery outside the SLO windows.
  wait_catalog_recovery > "$evidence/sql-api-reconnect.log" 2>&1 || recovery_status=$?
  capture_sql_recovery
  cat "$evidence/sql-api-reconnect.log"
  (( recovery_status == 0 ))
  snapshot after-sql-restart
  for phase in after-pod during-node after after-sql-restart; do
    cmp "$evidence/products-before.json" "$evidence/products-$phase.json"
  done
  for component in rabbitmq catalog; do
    bindings "$evidence/$component-before.json" > "$evidence/$component-pv-before.tsv"
    bindings "$evidence/$component-after-sql-restart.json" > "$evidence/$component-pv-after.tsv"
    cmp "$evidence/$component-pv-before.tsv" "$evidence/$component-pv-after.tsv"
  done
  [[ $(wc -l < "$evidence/rabbitmq-pv-before.tsv") == 3 ]]
  [[ $(wc -l < "$evidence/catalog-pv-before.tsv") == 1 ]]
  echo 'Datos de MariaDB y mensajes RabbitMQ recuperados; vínculos PVC/PV intactos' |
    tee "$evidence/persistence.txt"
  [[ "$slo_status" == 0 ]]
  echo 'PASS: Pod y nodo recuperados, datos y mensajes verificados, umbrales de las ventanas satisfechos' |
    tee "$evidence/result.txt"
)
