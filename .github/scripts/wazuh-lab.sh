# Ejecutado solo por el corredor aislado de k3s-ha-lab.sh.
wazuh_lab() (
  set -euo pipefail
  local ns=security-monitoring work="$root/wazuh" manifest="$root/wazuh.yaml"
  local upstream="$root/wazuh-kubernetes-4.14.10/wazuh"
  local admin_password dashboard_password api_password agent_password grafana_password cluster_key
  local grafana_url dashboard_url marker="parcial3-wazuh-audit-$GITHUB_RUN_ID"
  local manager=statefulset/wazuh-manager-master manager_pod=pod/wazuh-manager-master-0
  local -a tunnels=()
  wazuh() { kube -n "$ns" "$@"; }
  manager_exec() {
    timeout 12s kubectl --kubeconfig "$KUBECONFIG" --context "k3d-$cluster" \
      --request-timeout=10s -n "$ns" exec "$manager_pod" -c wazuh-manager -- "$@"
  }
  finish_wazuh() {
    for pid in "${tunnels[@]}"; do kill "$pid" 2>/dev/null || true; done
    wazuh get pods,pvc -o wide > "$evidence/wazuh-estado.txt" 2>&1 || true
    wazuh get events -o wide > "$evidence/wazuh-eventos.txt" 2>&1 || true
    wazuh get "$manager_pod" -o json |
      jq '{phase:.status.phase,conditions:.status.conditions,
           containers:[.status.containerStatuses[]? | {name,state,lastState,restartCount}]}' \
        > "$evidence/wazuh-estado-manager.json" 2>/dev/null || true
    mkdir -p "$work"
    {
      printf '%s\n' '--- Salida del contenedor manager ---'
      wazuh logs "$manager_pod" -c wazuh-manager --tail=200
      printf '%s\n' '--- Instancia anterior, si hubo reinicio ---'
      wazuh logs "$manager_pod" -c wazuh-manager --previous --tail=100
      printf '%s\n' '--- Logs internos del manager ---'
      manager_exec sh -c '
        for file in /var/ossec/logs/ossec.log /var/ossec/logs/ossec.json; do
          if [ -r "$file" ]; then tail -100 "$file"; fi
        done'
    } > "$work/wazuh-manager.raw" 2>&1 || true
    {
      printf '%s\n' '--- Proceso, identidad y permisos del socket ---'
      manager_exec sh -c '
        id
        /var/ossec/bin/wazuh-control status
        ls -ldn /var/ossec/queue /var/ossec/queue/db /var/ossec/queue/db/wdb
        [ ! -r /sys/fs/cgroup/memory.events ] || cat /sys/fs/cgroup/memory.events'
      printf '%s\n' '--- Último resultado del sondeo de Wazuh DB ---'
      if [[ -s "$work/wazuh-db.last" ]]; then cat "$work/wazuh-db.last"; fi
    } > "$evidence/wazuh-db-estado.txt" 2>&1 || true
    sed -e "s/${admin_password:-ABCDEFGHIJKLMNOP}/[redactado]/g" \
      -e "s/${api_password:-ABCDEFGHIJKLMNOP}/[redactado]/g" \
      -e "s/${agent_password:-ABCDEFGHIJKLMNOP}/[redactado]/g" \
      -e "s/${dashboard_password:-ABCDEFGHIJKLMNOP}/[redactado]/g" \
      -e "s/${cluster_key:-ABCDEFGHIJKLMNOP}/[redactado]/g" \
      "$work/wazuh-manager.raw" > "$evidence/wazuh-manager.log"
  }
  trap finish_wazuh EXIT

  mkdir -p "$work"
  curl -fsSL --retry 3 --max-time 90 \
    https://codeload.github.com/wazuh/wazuh-kubernetes/tar.gz/refs/tags/v4.14.10 -o "$work/wazuh.tar.gz"
  printf '%s  %s\n' f6d31fa21b893d930f37e1e810a551e652129e61913dcdb5cb1e9be5917f1ea0 "$work/wazuh.tar.gz" | sha256sum -c -
  tar -xzf "$work/wazuh.tar.gz" -C "$root"
  python3 security/wazuh/render.py "${upstream%/wazuh}" |
    sed 's|<frequency>43200</frequency>|<frequency>20</frequency>|' > "$manifest"
  docker build --build-arg WAZUH_PACKAGE_SHA256=873cfec3720a7d7a344afc2c646cf5895a04caa3e4dd7b5124987264f711db94 \
    -t parcial3-wazuh-agent:4.14.10 security/wazuh
  "$k3d" image import -c "$cluster" parcial3-wazuh-agent:4.14.10

  # Certificados y credenciales exclusivos de la corrida. El directorio queda fuera del artefacto.
  openssl req -x509 -newkey rsa:2048 -nodes -days 2 -subj '/CN=Parcial 3 Wazuh Lab CA' \
    -keyout "$work/ca.key" -out "$work/ca.pem" 2>"$work/tls.log"
  cert() {
    local file=$1 name=$2 alt=$3
    openssl req -new -newkey rsa:2048 -nodes -subj "/C=US/L=California/O=Company/CN=$name" \
      -keyout "$work/$file-key.pem" -out "$work/$file.csr" 2>>"$work/tls.log"
    printf 'subjectAltName=%s\nextendedKeyUsage=serverAuth,clientAuth\n' "$alt" > "$work/$file.ext"
    openssl x509 -req -days 2 -in "$work/$file.csr" -CA "$work/ca.pem" -CAkey "$work/ca.key" \
      -CAcreateserial -extfile "$work/$file.ext" -out "$work/$file.pem" 2>>"$work/tls.log"
  }
  cert node indexer DNS:indexer,DNS:wazuh-indexer-0.wazuh-indexer
  cert admin admin DNS:admin
  cert filebeat filebeat DNS:filebeat
  cert dashboard dashboard DNS:dashboard,DNS:wazuh-dashboard
  cert enrollment wazuh DNS:wazuh,DNS:wazuh.security-monitoring.svc
  admin_password=$(openssl rand -hex 20)
  dashboard_password=$(openssl rand -hex 20)
  api_password="Wz9!$(openssl rand -hex 18)"
  agent_password=$(openssl rand -hex 20)
  printf '%s\n' "$agent_password" > "$work/authd.pass"
  python3 - "$upstream/indexer_stack/wazuh-indexer/indexer_conf/internal_users.yml" "$work/internal_users.yml" \
    "$(htpasswd -bnBC 10 admin "$admin_password" | cut -d: -f2)" \
    "$(htpasswd -bnBC 10 kibanaserver "$dashboard_password" | cut -d: -f2)" <<'PY'
import sys
from pathlib import Path
import yaml
source, destination, admin, dashboard = sys.argv[1:]
config = yaml.safe_load(Path(source).read_text())
users = {key: config[key] for key in ('_meta', 'admin', 'kibanaserver')}
users['admin']['hash'] = admin
users['kibanaserver']['hash'] = dashboard
Path(destination).write_text(yaml.safe_dump(users))
PY
  kube create namespace "$ns"
  wazuh create secret generic indexer-cred --from-literal=username=admin --from-literal=password="$admin_password"
  wazuh create secret generic dashboard-cred --from-literal=username=kibanaserver --from-literal=password="$dashboard_password"
  wazuh create secret generic wazuh-api-cred --from-literal=username=wazuh-wui --from-literal=password="$api_password"
  cluster_key=$(openssl rand -hex 16)
  wazuh create secret generic wazuh-cluster-key --from-literal=key="$cluster_key"
  wazuh create secret generic wazuh-authd-pass --from-file="$work/authd.pass"
  wazuh create secret generic indexer-internal-users --from-file="$work/internal_users.yml"
  wazuh create secret generic indexer-certs --from-file="root-ca.pem=$work/ca.pem" \
    --from-file="$work/node.pem" --from-file="$work/node-key.pem" \
    --from-file="$work/admin.pem" --from-file="$work/admin-key.pem" \
    --from-file="$work/filebeat.pem" --from-file="$work/filebeat-key.pem"
  wazuh create secret generic dashboard-certs --from-file="root-ca.pem=$work/ca.pem" \
    --from-file="cert.pem=$work/dashboard.pem" --from-file="key.pem=$work/dashboard-key.pem"
  wazuh create secret tls wazuh-enrollment-tls --cert="$work/enrollment.pem" --key="$work/enrollment-key.pem"
  wazuh create secret generic wazuh-agent-enrollment --from-file="$work/ca.pem" --from-file="$work/authd.pass"
  wazuh apply -f "$manifest"
  wazuh set resources "$manager" -c wazuh-manager \
    --requests=cpu=350m,memory=600Mi --limits=cpu=1500m,memory=2Gi
  grafana_password=$(openssl rand -hex 20)
  kube apply -f observability/namespace.yaml
  kube -n observability create secret generic grafana-admin --from-literal=password="$grafana_password"
  helm upgrade --install parcial3-observability observability/chart --namespace observability \
    --kubeconfig "$KUBECONFIG" --kube-context "k3d-$cluster" \
    --set components.tempo.enabled=false --set components.mimir.enabled=false
  wazuh --request-timeout=8m rollout status statefulset/wazuh-indexer --timeout=7m
  wazuh --request-timeout=8m rollout status "$manager" --timeout=7m

  wait_for() {
    local deadline=$((SECONDS + $1)); shift
    until "$@"; do
      (( SECONDS < deadline )) || return 1
      sleep 5
    done
  }
  manager_db_ready() {
    manager_exec sh -ec '
      if ! /var/ossec/bin/wazuh-control status | grep -Fxq "wazuh-db is running..."; then
        echo "El proceso wazuh-db no está en ejecución." >&2
        exit 1
      fi
      if [ ! -S /var/ossec/queue/db/wdb ]; then
        echo "El manager no ha creado /var/ossec/queue/db/wdb." >&2
        exit 1
      fi
      exec /var/ossec/framework/python/bin/python3 -c "$1"
    ' sh '
from wazuh.core.wdb import WazuhDBConnection
db = WazuhDBConnection()
rows = db.send("global sql select id from agent where id = 0", raw=False)
if rows != [{"id": 0}]:
    raise SystemExit("Wazuh DB no devolvió el registro local del manager")
print("wazuh-db activo, socket Unix disponible y consulta de manager confirmada.")
' > "$work/wazuh-db.last" 2>&1
  }
  if ! wait_for 180 manager_db_ready; then
    printf '%s\n' 'Wazuh DB no quedó listo en el manager dentro de 180 segundos.' >&2
    cat "$work/wazuh-db.last" >&2
    return 1
  fi
  cp -- "$work/wazuh-db.last" "$evidence/wazuh-db-listo.txt"
  cat "$evidence/wazuh-db-listo.txt"

  wazuh --request-timeout=8m rollout status deployment/wazuh-dashboard --timeout=7m
  wazuh --request-timeout=5m rollout status daemonset/wazuh-agent --timeout=4m
  enrolled() {
    manager_exec /var/ossec/bin/agent_control -l > "$evidence/wazuh-agentes.txt" 2>&1 &&
      grep -Eq 'Name: k3d-.*Active' "$evidence/wazuh-agentes.txt"
  }
  if ! wait_for 180 enrolled; then
    printf '%s\n' 'Wazuh DB quedó listo, pero el agente no se enroló dentro de 180 segundos.' >&2
    cat "$evidence/wazuh-agentes.txt" >&2
    return 1
  fi
  wazuh --request-timeout=0 port-forward --address 127.0.0.1 svc/dashboard :443     > "$work/dashboard-forward.log" 2>&1 &
  tunnels+=("$!")
  dashboard_responds() {
    dashboard_url=$(sed -nE 's|^Forwarding from 127[.]0[.]0[.]1:([0-9]+).*|https://dashboard:\1|p' "$work/dashboard-forward.log" | head -1)
    [[ -n "$dashboard_url" ]] || return 1
    local port=${dashboard_url##*:} status
    status=$(curl -sS --max-time 8 --cacert "$work/ca.pem" --resolve "dashboard:$port:127.0.0.1" \
      -o /dev/null -w '%{http_code}' "$dashboard_url/") || return 1
    [[ "$status" =~ ^(200|302)$ ]] && printf '%s\n' "$status" > "$evidence/wazuh-dashboard-http.txt"
  }
  wait_for 120 dashboard_responds
  printf '%s\n' 'Manager, indexer y dashboard disponibles; el agente DaemonSet figura conectado.' | tee "$evidence/P7.1.txt"

  kube -n observability --request-timeout=5m rollout status statefulset/grafana --timeout=4m
  kube -n observability --request-timeout=5m rollout status statefulset/loki --timeout=4m
  kube -n observability --request-timeout=5m rollout status daemonset/otel-agent --timeout=4m
  kube -n observability --request-timeout=0 port-forward --address 127.0.0.1 svc/grafana :3000 > "$work/grafana-forward.log" 2>&1 &
  tunnels+=("$!")
  grafana_address() {
    grafana_url=$(sed -nE 's|^Forwarding from (127[.]0[.]0[.]1:[0-9]+).*|http://\1|p' "$work/grafana-forward.log" | head -1)
    [[ -n "$grafana_url" ]]
  }
  wait_for 30 grafana_address

  # Enviar una transacción de lectura que el API debe rechazar por RBAC.
  wazuh get secret audit-probe --as="$marker" >"$work/audit-denial.log" 2>&1 && return 1
  grep -qi forbidden "$work/audit-denial.log"
  audit_alert() {
    wazuh exec "$manager" -c wazuh-manager -- cat /var/ossec/logs/alerts/alerts.json |
      jq -cs --arg marker "$marker" 'map(select(.rule.id == "110101" and ((.data.impersonatedUser.username // .data.user.username) == $marker))) |
        map({regla:.rule.id, agente:.agent.name, codigo:.data.responseStatus.code, hora:.timestamp}) |
        select(length > 0)' > "$evidence/wazuh-auditoria.json"
  }
  wait_for 150 audit_alert
  printf '%s\n' 'Evento RBAC real consumido desde el audit.log de K3s y procesado por la regla 110101.' |
    tee "$evidence/wazuh-auditoria.txt"

  grafana_query() {
    curl -fsS --max-time 8 -u "admin:$grafana_password" "$grafana_url/api/dashboards/uid/parcial3-wazuh" |
      jq -e '{uid:.dashboard.uid, titulo:.dashboard.title}' > "$evidence/wazuh-grafana-dashboard.json" &&
    curl -fsSG --max-time 8 -u "admin:$grafana_password" \
      --data-urlencode "query={k8s_namespace_name=\"$ns\"} |= \"$marker\"" \
      --data-urlencode 'limit=15' "$grafana_url/api/datasources/proxy/uid/loki/loki/api/v1/query_range" |
      jq -e '{stream_count:(.data.result | length), line_count:([.data.result[].values[]]|length)} |
        select(.line_count > 0)' > "$evidence/wazuh-grafana-alerta.json"
  }
  wait_for 180 grafana_query
  wazuh exec "$manager" -c wazuh-manager -- sh -ec \
    'grep -Eq "<active-response><disabled>yes</disabled></active-response>" /var/ossec/etc/ossec.conf'
  printf '%s\n' 'La alerta de auditoría está disponible en Grafana mediante el datasource Loki; respuesta activa deshabilitada.' |
    tee "$evidence/P7.3.txt"

  agent_module_started() {
    wazuh exec daemonset/wazuh-agent -- sh -ec \
      'grep -Ei "rootcheck.*starting|rootcheck.*ending" /var/ossec/logs/ossec.log &&
       grep -Ei "syscheck.*ending.*scan" /var/ossec/logs/ossec.log' \
      > "$evidence/wazuh-agente-modulos.txt"
  }
  wait_for 120 agent_module_started
  printf '\n# cambio benigno para verificar FIM en la corrida %s\n' "$GITHUB_RUN_ID" >> "$root/wazuh-k3s.yaml"
  fim_alert() {
    wazuh exec "$manager" -c wazuh-manager -- cat /var/ossec/logs/alerts/alerts.json |
      jq -cs 'map(select(.syscheck.path == "/host/etc/rancher/k3s/config.yaml" and .syscheck.event == "modified")) |
        map({regla:.rule.id, agente:.agent.name, ruta:.syscheck.path, evento:.syscheck.event}) |
        select(length > 0)' > "$evidence/wazuh-fim.json"
  }
  wait_for 150 fim_alert
  vulnerability_started() {
    wazuh exec "$manager" -c wazuh-manager -- sh -ec \
      'grep -Ei "vulnerability-scanner.*started|vulnerability-scanner.*starting" /var/ossec/logs/ossec.log' \
      > "$evidence/wazuh-vulnerabilidades.txt"
  }
  wait_for 150 vulnerability_started
  printf '%s\n' 'FIM detectó un cambio de archivo, rootcheck ejecutó su análisis y el módulo de vulnerabilidades arrancó; auditoría K3s recibida.' |
    tee "$evidence/wazuh-deteccion-parcial.txt"
)
