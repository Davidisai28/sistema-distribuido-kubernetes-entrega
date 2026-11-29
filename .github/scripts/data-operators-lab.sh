# Sourced by the GitHub-hosted K3s laboratory.
data_operators_lab() (
  set -euo pipefail
  local engine=$1 verification=${2:-datos} ns=parcial3-data-lab dir=clusters/platform/data-operators
  local chart_ns=default selector='' client_image leader failed_node='' new_leader
  local marker="p24-${GITHUB_RUN_ID}-${GITHUB_RUN_ATTEMPT}"
  local root_pass reader_pass monitor_pass proxy_pass writer_pass restore_pass
  local redis_pass sentinel_pass app_pass
  [[ "$marker" =~ ^p24-[0-9]+-[0-9]+$ ]]
  lab() { kube -n "$ns" "$@"; }
  chart() {
    timeout 300 helm --kubeconfig "$KUBECONFIG" --kube-context "k3d-$cluster" \
      upgrade --install "$@" -n "$chart_ns" --create-namespace --wait --timeout 270s
  }
  trap '
    if [[ -n "$failed_node" ]]; then kube uncordon "$failed_node" || true; fi
    lab get pods,pvc,sts,svc -o wide > "$evidence/data-objects.txt" 2>&1 || true
    lab get events -o wide > "$evidence/data-events.txt" 2>&1 || true
    kube -n "$chart_ns" get pods,events -o wide > "$evidence/operator-events.txt" 2>&1 || true
    for deployment in $(kube -n "$chart_ns" get deployments -o name); do
      kube -n "$chart_ns" logs "$deployment" --all-containers --tail=80 --prefix || true
    done > "$evidence/operator.log" 2>&1
    for pod in $(lab get pods -o name | grep -Ex "pod/catalog-$engine-[0-2]" || true); do
      lab logs "$pod" --all-containers --tail=60 --prefix || true
      if [[ "$engine" == galera ]]; then
        lab logs "$pod" -c mariadb --previous --tail=60 --prefix || true
      fi
    done > "$evidence/data-members.log" 2>&1
    df -h /var/lib/docker > "$evidence/disk-after.txt"
  ' EXIT

  retry() {
    local deadline=$((SECONDS + $1)); shift
    while (( SECONDS < deadline )); do
      if "$@"; then return; fi
      sleep 3
    done
    printf 'Tiempo agotado en %s\n' "$1" >&2
    return 1
  }
  random_password() { openssl rand -hex 24; }
  digest() { printf '%s' "$1" | sha256sum | cut -d' ' -f1; }
  snapshot() { lab get pods,pvc -o json > "$evidence/$1.json"; }
  sql() {
    lab exec data-client -- sh -ec '
      export MYSQL_PWD="$1"; shift
      exec mariadb --connect-timeout=4 --batch --skip-column-names "$@"
    ' sh "$@"
  }
  galera_sql() {
    local member=$1; shift
    lab exec "$member" -c mariadb -- sh -ec '
      export MYSQL_PWD="$1"; shift
      exec mariadb --connect-timeout=4 --batch --skip-column-names -uroot "$@"
    ' sh "$root_pass" "$@"
  }
  proxy_read() {
    sql "$reader_pass" --ssl-ca=/tmp/proxysql-ca.pem --ssl-verify-server-cert \
      -h catalog-proxysql -u catalog_reader catalog -e "$1"
  }
  mongo() {
    local user=$1 password=$2 script=$3
    lab exec data-client -- mongosh \
      'mongodb://catalog-mongo-0.catalog-mongo-svc:27017,catalog-mongo-1.catalog-mongo-svc:27017,catalog-mongo-2.catalog-mongo-svc:27017/catalog?replicaSet=catalog-mongo&authSource=admin&serverSelectionTimeoutMS=4000&w=majority' \
      --quiet --username "$user" --password "$password" --eval "$script"
  }
  redis_cli() {
    local password=$1 host=$2 port=$3; shift 3
    lab exec data-client -- sh -ec '
      export REDISCLI_AUTH="$1"; shift
      exec timeout 5 redis-cli -e --raw "$@"
    ' sh "$password" -h "$host" -p "$port" "$@"
  }
  sentinel_hosts() { lab get pods -l role=sentinel -o json | jq -er '.items[].status.podIP'; }
  sentinel() {
    local sentinel_host=$1; shift
    redis_cli "$sentinel_pass" "$sentinel_host" 26379 SENTINEL "$@"
  }
  redis_primary() {
    local hosts host primary expected='' count=0
    hosts=$(sentinel_hosts) || return
    for host in $hosts; do
      sentinel "$host" ckquorum "$redis_group" | grep -q '^OK ' || continue
      primary=$(sentinel "$host" get-master-addr-by-name "$redis_group" | head -1) || continue
      [[ -n "$primary" ]] || continue
      if [[ -z "$expected" ]]; then expected=$primary; fi
      if [[ "$primary" == "$expected" ]]; then count=$((count + 1)); fi
    done
    (( count >= 2 )) || return 1
    printf '%s\n' "$expected"
  }
  member_for_host() {
    local host=$1 pods
    pods=$(lab get pods -l "$selector" -o json) || return
    jq -er --arg host "$host" '[.items[] |
      select(.status.podIP == $host or .metadata.name == ($host | split(".")[0])) |
      .metadata.name] | select(length == 1) | .[0]' <<< "$pods"
  }
  create_data_secret() {
    if [[ "$verification" == roles ]]; then
      create_sops_data_secret "$@"
    else
      lab create secret generic "$@"
    fi
  }
  redis_app() { redis_cli "$app_pass" "$1" 6379 --user catalog "${@:2}"; }

  if [[ "$verification" == roles ]]; then
    source .github/scripts/data-roles-lab.sh
    prepare_lab_sops
  fi

  kube apply -f "$dir/namespace.yaml"
  lab apply -f "$dir/network-policy.yaml"
  case "$engine" in
    galera)
      chart_ns=mariadb-operator
      selector=parcial3.lab/data-engine=galera
      client_image=mariadb:11.4.8
      chart mariadb-operator-crds oci://ghcr.io/mariadb-operator/charts/mariadb-operator-crds --version 26.10.2
      chart mariadb-operator oci://ghcr.io/mariadb-operator/charts/mariadb-operator --version 26.10.2
      root_pass=$(random_password); reader_pass=$(random_password)
      monitor_pass=$(random_password); proxy_pass=$(random_password)
      create_data_secret catalog-galera-credentials --from-literal=root-password="$root_pass" \
        --from-literal=reader-password="$reader_pass" --from-literal=monitor-password="$monitor_pass"
      PROXYSQL_ADMIN_PASSWORD="$proxy_pass" PROXYSQL_MONITOR_PASSWORD="$monitor_pass" \
        GALERA_READER_PASSWORD="$reader_pass" envsubst < "$dir/proxysql.cnf.template" > "$root/proxysql.cnf"
      openssl req -new -x509 -newkey rsa:2048 -nodes -days 2 -sha256 \
        -subj '/CN=Parcial 3 ProxySQL Lab CA' -keyout "$root/proxysql-ca.key" \
        -out "$root/proxysql-ca.pem" 2> "$root/proxysql-pki.log"
      openssl req -new -newkey rsa:2048 -nodes -subj '/CN=catalog-proxysql' \
        -keyout "$root/proxysql-key.pem" -out "$root/proxysql.csr" 2>> "$root/proxysql-pki.log"
      printf '%s\n' 'subjectAltName=DNS:catalog-proxysql,DNS:catalog-proxysql.parcial3-data-lab.svc' \
        'extendedKeyUsage=serverAuth' > "$root/proxysql-cert.ext"
      openssl x509 -req -in "$root/proxysql.csr" -CA "$root/proxysql-ca.pem" \
        -CAkey "$root/proxysql-ca.key" -CAcreateserial -days 2 -sha256 \
        -extfile "$root/proxysql-cert.ext" -out "$root/proxysql-cert.pem" 2>> "$root/proxysql-pki.log"
      openssl verify -CAfile "$root/proxysql-ca.pem" -verify_hostname catalog-proxysql \
        "$root/proxysql-cert.pem" > "$evidence/proxysql-tls.txt"
      lab create secret generic catalog-proxysql-config --from-file="proxysql.cnf=$root/proxysql.cnf" \
        --from-file="$root/proxysql-ca.pem" --from-file="$root/proxysql-cert.pem" \
        --from-file="$root/proxysql-key.pem"
      ;;
    mongo)
      chart_ns=mongodb-operator
      selector=parcial3.lab/data-engine=mongo
      client_image=mongo:8.0.15
      kube apply --server-side -f https://raw.githubusercontent.com/mongodb/mongodb-kubernetes/1.16.0/public/crds.yaml
      chart mongodb-kubernetes-operator oci://quay.io/mongodb/helm-charts/mongodb-kubernetes --version 1.16.0 \
        --set "operator.watchNamespace=$ns" --set 'operator.watchedResources={mongodbcommunity}'
      reader_pass=$(random_password); writer_pass=$(random_password); restore_pass=$(random_password)
      create_data_secret catalog-mongo-reader --from-literal=password="$reader_pass"
      create_data_secret catalog-mongo-writer --from-literal=password="$writer_pass"
      create_data_secret catalog-mongo-restore --from-literal=password="$restore_pass"
      ;;
    redis)
      chart_ns=redis-operator
      selector=app=catalog-redis
      client_image=redis:7.2.16
      kube apply --server-side -f https://raw.githubusercontent.com/OT-CONTAINER-KIT/redis-operator/v0.27.0/charts/redis-operator/crds/crds.yaml
      chart redis-operator redis-operator --repo https://ot-container-kit.github.io/helm-charts/ --version 0.27.0 \
        --skip-crds --set "redisOperator.watchNamespace=$ns"
      redis_pass=$(random_password); sentinel_pass=$(random_password); app_pass=$(random_password)
      create_data_secret catalog-redis-password --from-literal=password="$redis_pass"
      create_data_secret catalog-redis-sentinel-password --from-literal=password="$sentinel_pass"
      REDIS_NODE_PASSWORD_SHA256="$(digest "$redis_pass")" REDIS_APP_PASSWORD_SHA256="$(digest "$app_pass")" \
        envsubst < "$dir/redis-user.acl.template" > "$root/user.acl"
      if [[ "$verification" == roles ]]; then
        create_sops_data_secret catalog-redis-acl "--from-literal=user.acl=$(cat "$root/user.acl")"
      else
        lab create secret generic catalog-redis-acl --from-file="user.acl=$root/user.acl"
      fi
      ;;
  esac

  kube get storageclass local-path -o json > "$evidence/storageclass.json"
  jq -e '.provisioner == "rancher.io/local-path" and .volumeBindingMode == "WaitForFirstConsumer"' \
    "$evidence/storageclass.json" >/dev/null
  printf '%s\n' 'local-path: persistencia de Pod en el mismo nodo; sin replicación ni reanexión CSI.' \
    > "$evidence/storage-scope.txt"
  sed 's/storageClassName: parcial3-replicated/storageClassName: local-path/g' "$dir/$engine.yaml" \
    > "$evidence/data-manifest.yaml"
  lab apply -f "$evidence/data-manifest.yaml"
  lab run data-client --image="$client_image" --restart=Never \
    --labels=app.kubernetes.io/name=data-lab-client --command -- sleep 1200
  lab --request-timeout=130s wait --for=condition=Ready pod/data-client --timeout=120s

  data_ready() {
    lab get pods -l "$selector" -o json | jq -e '.items | length == 3 and
      all(.[]; any(.status.conditions[]?; .type == "Ready" and .status == "True"))' >/dev/null
  }
  local ready_timeout=240
  # MongoDBCommunity starts members serially. Cold pulls took nearly five minutes.
  if [[ "$engine" == mongo ]]; then ready_timeout=420; fi
  retry "$ready_timeout" data_ready
  case "$engine" in
    galera)
      lab exec -i data-client -- sh -ec 'cat > /tmp/proxysql-ca.pem' < "$root/proxysql-ca.pem"
      python3 - "$dir/proxysql.yaml" <<'PYTHON' | lab apply -f -
import sys
import yaml

with open(sys.argv[1]) as stream:
    documents = list(yaml.safe_load_all(stream))
deployment = next(doc for doc in documents if doc["kind"] == "Deployment")
deployment["spec"]["template"]["spec"]["initContainers"] = [{
    "name": "install-proxysql-tls",
    "image": "busybox:1.37.0",
    "command": ["sh", "-ec", "umask 077; cp /etc/proxy/proxysql-*.pem /var/lib/proxysql/; "
                "chmod 600 /var/lib/proxysql/proxysql-key.pem"],
    "volumeMounts": [
        {"name": "config", "mountPath": "/etc/proxy", "readOnly": True},
        {"name": "runtime", "mountPath": "/var/lib/proxysql"},
    ],
}]
yaml.safe_dump_all(documents, sys.stdout)
PYTHON
      lab --request-timeout=135s rollout status deploy/catalog-proxysql --timeout=125s
      galera_sync() {
        local output
        output=$(galera_sql "$1" -e "SHOW GLOBAL STATUS WHERE Variable_name IN ('wsrep_cluster_size','wsrep_cluster_status','wsrep_local_state_comment');") || return
        grep -Fxq $'wsrep_cluster_size\t'"$2" <<< "$output" &&
          grep -Fxq $'wsrep_cluster_status\tPrimary' <<< "$output" &&
          grep -Fxq $'wsrep_local_state_comment\tSynced' <<< "$output" || return 1
        printf '%s\n' "$output"
      }
      retry 120 galera_sync catalog-galera-0 3 > "$evidence/native-before.txt"
      galera_sql catalog-galera-0 catalog -e "CREATE TABLE p24 (id VARCHAR(64) PRIMARY KEY); INSERT INTO p24 VALUES ('$marker');"
      proxy_marker() { [[ $(proxy_read "SELECT id FROM p24 WHERE id='$1';") == "$1" ]]; }
      retry 90 proxy_marker "$marker"
      leader=$(proxy_read 'SELECT @@hostname;')
      ;;
    mongo)
      mongo_primary() {
        mongo catalog_reader "$reader_pass" 'const h=db.hello(); if(!h.isWritablePrimary) quit(1); print(h.me.split(".")[0])'
      }
      leader=$(retry 90 mongo_primary)
      mongo catalog_review_writer "$writer_pass" \
        "const r=db.product_reviews.insertOne({_id:'$marker'}); if(!r.acknowledged) quit(1); print('majority write acknowledged');" > "$evidence/native-before.txt"
      ;;
    redis)
      local redis_group redis_host hosts
      discover_group() {
        local sentinel_ips host
        sentinel_ips=$(sentinel_hosts) || return
        for host in $sentinel_ips; do
          local info
          info=$(sentinel "$host" masters) || continue
          [[ $(awk 'x=="name"{print} {x=$0}' <<< "$info" | wc -l) == 1 ]] || continue
          awk 'x=="name"{print} {x=$0}' <<< "$info"
          return
        done
        return 1
      }
      redis_group=$(retry 150 discover_group)
      redis_host=$(retry 150 redis_primary)
      leader=$(member_for_host "$redis_host")
      [[ $(redis_app "$redis_host" SET store:products:cheapest "$marker") == OK ]]
      printf 'group=%s primary=%s\n' "$redis_group" "$leader" > "$evidence/native-before.txt"
      hosts=$(lab get pods -l "$selector" -o json | jq -er '.items[].status.podIP')
      redis_marker() { [[ $(redis_app "$1" GET "$2") == "$3" ]]; }
      for host in $hosts; do retry 35 redis_marker "$host" store:products:cheapest "$marker"; done
      ;;
  esac

  if [[ "$verification" == roles ]]; then
    verify_data_roles > "$evidence/result.txt"
    cat "$evidence/result.txt"
    return
  fi

  [[ "$leader" =~ ^catalog-(galera|mongo|redis)-[0-2]$ ]]
  snapshot before
  failed_node=$(lab get pod "$leader" -o jsonpath='{.spec.nodeName}')
  printf 'removed=%s node=%s utc=%s\n' "$leader" "$failed_node" "$(date -u +%FT%TZ)" | tee "$evidence/fault.txt"
  kube cordon "$failed_node"
  lab --request-timeout=100s delete pod "$leader" --grace-period=1 --timeout=90s
  snapshot during

  case "$engine" in
    galera)
      new_proxy_writer() {
        local pod
        pod=$(proxy_read 'SELECT @@hostname;') || return
        [[ -n "$pod" && "$pod" != "$leader" ]] || return 1
        printf '%s\n' "$pod"
      }
      new_leader=$(retry 120 new_proxy_writer)
      retry 60 galera_sync "$new_leader" 2 > "$evidence/native-during.txt"
      retry 45 proxy_marker "$marker"
      galera_sql "$new_leader" catalog -e "INSERT INTO p24 VALUES ('$marker-during');"
      retry 45 proxy_marker "$marker-during"
      ;;
    mongo)
      new_mongo_primary() {
        local pod
        pod=$(mongo_primary) || return
        [[ -n "$pod" && "$pod" != "$leader" ]] || return 1
        printf '%s\n' "$pod"
      }
      new_leader=$(retry 120 new_mongo_primary)
      mongo catalog_reader "$reader_pass" \
        "if (!db.product_reviews.findOne({_id:'$marker'})) quit(1); print('original present');" > "$evidence/native-during.txt"
      mongo catalog_review_writer "$writer_pass" \
        "const r=db.product_reviews.insertOne({_id:'$marker-during'}); if(!r.acknowledged) quit(1); print('majority write during loss');" >> "$evidence/native-during.txt"
      ;;
    redis)
      new_sentinel_primary() {
        local host pod
        host=$(redis_primary) || return
        pod=$(member_for_host "$host") || return
        [[ "$pod" != "$leader" ]] || return 1
        printf '%s\n' "$host"
      }
      redis_host=$(retry 150 new_sentinel_primary)
      new_leader=$(member_for_host "$redis_host")
      retry 30 redis_marker "$redis_host" store:products:cheapest "$marker"
      [[ $(redis_app "$redis_host" SET store:products:cheapest:refresh "$marker-during") == OK ]]
      retry 30 redis_marker "$redis_host" store:products:cheapest:refresh "$marker-during"
      printf 'sentinel quorum promoted %s; reads and writes confirmed\n' "$new_leader" > "$evidence/native-during.txt"
      ;;
  esac
  printf 'before=%s during=%s\n' "$leader" "$new_leader" | tee -a "$evidence/fault.txt"
  kube uncordon "$failed_node"
  failed_node=''
  retry 240 data_ready
  case "$engine" in
    galera)
      retry 90 galera_sync "$leader" 3 > "$evidence/native-after.txt"
      [[ $(galera_sql "$leader" catalog -e "SELECT COUNT(*) FROM p24 WHERE id IN ('$marker','$marker-during');") == 2 ]]
      retry 45 proxy_marker "$marker-during"
      ;;
    mongo)
      mongo catalog_reader "$reader_pass" \
        "if (db.product_reviews.countDocuments({_id:{\$in:['$marker','$marker-during']}})!==2) quit(1); print('both documents present');" > "$evidence/native-after.txt"
      mongo catalog_reader "$reader_pass" \
        'const seats=db.hello().hosts; if(seats.length!==3) quit(1); printjson(seats);' >> "$evidence/native-after.txt"
      ;;
    redis)
      local returned
      returned=$(lab get pod "$leader" -o jsonpath='{.status.podIP}')
      redis_replica() { [[ $(redis_cli "$redis_pass" "$returned" 6379 ROLE | head -1) == slave ]]; }
      retry 100 redis_replica
      retry 60 redis_marker "$returned" store:products:cheapest "$marker"
      retry 60 redis_marker "$returned" store:products:cheapest:refresh "$marker-during"
      redis_cli "$redis_pass" "$returned" 6379 INFO persistence | tr -d '\r' > "$evidence/native-after.txt"
      grep -Fxq aof_enabled:1 "$evidence/native-after.txt"
      grep -Fxq aof_last_write_status:ok "$evidence/native-after.txt"
      ;;
  esac
  snapshot after
  python3 "$dir/check-recovery.py" "$engine" "$leader" \
    "$evidence/before.json" "$evidence/during.json" "$evidence/after.json" | tee "$evidence/result.txt"
)
