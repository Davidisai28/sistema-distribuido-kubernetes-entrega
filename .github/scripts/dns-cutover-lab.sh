# Sourced by the isolated GitHub-hosted K3s laboratory.
dns_cutover_lab() (
  set -euo pipefail
  local dns_name="parcial3-dns-$GITHUB_RUN_ID-$GITHUB_RUN_ATTEMPT"
  local dns_dir="$root/dns" project="$dns_name" host=catalog.cutover.test
  local compose_ip=127.0.0.2 k3s_ip=127.0.0.3 port=18880 ns=parcial3-dns-lab
  local nginx_image=nginx:1.28-alpine serial=2026112900
  mkdir -p "$dns_dir"
  chmod 755 "$dns_dir"
  install -m 644 web/site1/index.html "$dns_dir/index.html"
  cat > "$dns_dir/compose.yaml" <<YAML
services:
  catalog:
    image: $nginx_image
    ports:
    - "$compose_ip:$port:80"
    volumes:
    - ./index.html:/usr/share/nginx/html/index.html:ro
YAML
  trap 'docker logs "$dns_name" > "$evidence/coredns.log" 2>&1 || true
        docker rm -f "$dns_name" >/dev/null 2>&1 || true
        docker compose -p "$project" -f "$dns_dir/compose.yaml" down --timeout 5 || true' EXIT
  docker compose -p "$project" -f "$dns_dir/compose.yaml" up -d --wait --wait-timeout 70
  kube create namespace "$ns"
  kube -n "$ns" create configmap catalog-web --from-file="$dns_dir/index.html"
  kube -n "$ns" apply -f - <<YAML
apiVersion: apps/v1
kind: Deployment
metadata: {name: catalog}
spec:
  selector: {matchLabels: {app: catalog}}
  template:
    metadata: {labels: {app: catalog}}
    spec:
      containers:
      - name: web
        image: $nginx_image
        ports: [{containerPort: 80}]
        readinessProbe: {httpGet: {path: /, port: 80}}
        volumeMounts:
        - {name: web, mountPath: /usr/share/nginx/html, readOnly: true}
      volumes:
      - name: web
        configMap: {name: catalog-web}
---
apiVersion: v1
kind: Service
metadata: {name: catalog}
spec:
  type: NodePort
  selector: {app: catalog}
  ports: [{port: 80, targetPort: 80, nodePort: 30088}]
YAML
  kube -n "$ns" --request-timeout=110s rollout status deploy/catalog --timeout=100s
  expected_hash=$(sha256sum "$dns_dir/index.html" | cut -d' ' -f1)
  for ip in "$compose_ip" "$k3s_ip"; do
    actual_hash=$(curl -fsS --noproxy '*' --max-time 7 -H "Host: $host" "http://$ip:$port/" | sha256sum | cut -d' ' -f1)
    [[ "$actual_hash" == "$expected_hash" ]]
  done
  docker compose -p "$project" -f "$dns_dir/compose.yaml" ps > "$evidence/compose.txt"
  kube -n "$ns" get pods,svc -o wide > "$evidence/kubernetes.txt"

  cat > "$dns_dir/Corefile" <<'CONFIG'
cutover.test:1053 {
    errors
    file /dns/db.cutover.test {
        reload 1s
    }
    loadbalance weighted /dns/weights {
        reload 1s
    }
}
CONFIG
  chmod 644 "$dns_dir/Corefile"
  write_dns() {
    local weight=$1
    serial=$((serial + 1))
    {
      printf '$ORIGIN cutover.test.\n$TTL 1\n@ IN SOA ns.cutover.test. root.cutover.test. %s 1 1 60 1\n' "$serial"
      printf '@ IN NS ns.cutover.test.\nns IN A 127.0.0.1\n'
      if (( weight < 100 )); then printf 'catalog IN A %s\n' "$compose_ip"; fi
      if (( weight > 0 )); then printf 'catalog IN A %s\n' "$k3s_ip"; fi
    } > "$dns_dir/db.tmp"
    {
      printf '%s\n' "$host"
      if (( weight < 100 )); then printf '%s %s\n' "$compose_ip" "$((100-weight))"; fi
      if (( weight > 0 )); then printf '%s %s\n' "$k3s_ip" "$weight"; fi
    } > "$dns_dir/weights.tmp"
    chmod 644 "$dns_dir/db.tmp" "$dns_dir/weights.tmp"
    mv "$dns_dir/db.tmp" "$dns_dir/db.cutover.test"
    mv "$dns_dir/weights.tmp" "$dns_dir/weights"
  }

  write_dns 0
  docker run -d --name "$dns_name" -p 127.0.0.1:1053:1053/udp \
    -v "$dns_dir:/dns:ro" coredns/coredns:1.12.4 -conf /dns/Corefile
  for phase in 0 25 50 100 rollback; do
    weight=$phase
    if [[ "$phase" == rollback ]]; then weight=0; fi
    write_dns "$weight"
    sleep 4
    cp "$dns_dir/weights" "$evidence/weights-$phase.txt"
    cp "$dns_dir/db.cutover.test" "$evidence/zone-$phase.txt"
    python3 .github/scripts/dns-cutover-client.py "$host" "$port" "$compose_ip" "$k3s_ip" \
      "$expected_hash" "$weight" "$evidence/requests-$phase.tsv" | tee -a "$evidence/result.txt"
  done
)
