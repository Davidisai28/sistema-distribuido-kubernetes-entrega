# Ejecutado solo por el corredor aislado de k3s-ha-lab.sh.
wazuh_lab() (
  set -euo pipefail
  local ns=security-monitoring work="$root/wazuh" manifest="$root/wazuh.yaml"
  local upstream="$root/wazuh-kubernetes-4.14.10/wazuh"
  local admin_password dashboard_password api_password agent_password
  local manager=statefulset/wazuh-manager-master
  local -a tunnels=()
  wazuh() { kube -n "$ns" "$@"; }
  finish_wazuh() {
    for pid in "${tunnels[@]}"; do kill "$pid" 2>/dev/null || true; done
    wazuh get pods,pvc -o wide > "$evidence/wazuh-estado.txt" 2>&1 || true
    wazuh get events -o wide > "$evidence/wazuh-eventos.txt" 2>&1 || true
  }
  trap finish_wazuh EXIT

  mkdir -p "$work"
  curl -fsSL --retry 3 --max-time 90 \
    https://codeload.github.com/wazuh/wazuh-kubernetes/tar.gz/refs/tags/v4.14.10 -o "$work/wazuh.tar.gz"
  printf '%s  %s\n' f6d31fa21b893d930f37e1e810a551e652129e61913dcdb5cb1e9be5917f1ea0 "$work/wazuh.tar.gz" | sha256sum -c -
  tar -xzf "$work/wazuh.tar.gz" -C "$root"
  python3 security/wazuh/render.py "${upstream%/wazuh}" > "$manifest"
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
  wazuh create secret generic wazuh-cluster-key --from-literal=key="$(openssl rand -hex 16)"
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
  wazuh --request-timeout=8m rollout status statefulset/wazuh-indexer --timeout=7m
  wazuh --request-timeout=8m rollout status "$manager" --timeout=7m
  wazuh --request-timeout=8m rollout status deployment/wazuh-dashboard --timeout=7m
  wazuh --request-timeout=5m rollout status daemonset/wazuh-agent --timeout=4m

  wait_for() {
    local deadline=$((SECONDS + $1)); shift
    until "$@"; do
      (( SECONDS < deadline )) || return 1
      sleep 5
    done
  }
  enrolled() {
    wazuh exec "$manager" -c wazuh-manager -- /var/ossec/bin/agent_control -l > "$evidence/wazuh-agentes.txt" &&
      grep -Eq 'Name: k3d-.*Active' "$evidence/wazuh-agentes.txt"
  }
  wait_for 180 enrolled
  printf '%s\n' 'Manager, indexer y dashboard disponibles; el agente DaemonSet figura conectado.' | tee "$evidence/P7.1.txt"

  # Enviar una transacción de lectura que el API debe rechazar por RBAC.
  wazuh get secret audit-probe --as=parcial3-wazuh-audit >"$work/audit-denial.log" 2>&1 && return 1
  grep -qi forbidden "$work/audit-denial.log"
  audit_alert() {
    wazuh exec "$manager" -c wazuh-manager -- cat /var/ossec/logs/alerts/alerts.json |
      jq -cs 'map(select(.rule.id == "110101" and .data.user.username == "parcial3-wazuh-audit")) |
        map({regla:.rule.id, agente:.agent.name, codigo:.data.responseStatus.code, hora:.timestamp}) |
        select(length > 0)' > "$evidence/wazuh-auditoria.json"
  }
  wait_for 150 audit_alert
  printf '%s\n' 'Evento RBAC real consumido desde el audit.log de K3s y procesado por la regla 110101.' |
    tee "$evidence/wazuh-auditoria.txt"
)
