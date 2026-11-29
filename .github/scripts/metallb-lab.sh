# Sourced by the isolated GitHub-hosted K3s laboratory.
metallb_lab() (
  set -euo pipefail
  local vip=172.29.240.240 host=catalog.lab.invalid
  trap 'kube -n metallb-system get pods -o wide > "$evidence/metallb-pods.txt" 2>&1 || true
        kube get events -A > "$evidence/metallb-events.txt" 2>&1 || true' EXIT

  curl -fsSL --max-time 45 --retry 2     https://raw.githubusercontent.com/metallb/metallb/v0.16.2/config/manifests/metallb-native.yaml     -o "$root/metallb.yaml"
  kube apply -f "$root/metallb.yaml"
  kube -n metallb-system --request-timeout=130s rollout status deployment/controller --timeout=120s
  kube -n metallb-system --request-timeout=130s rollout status daemonset/speaker --timeout=120s
  sed "s/\${CATALOG_VIP_CIDR}/$vip\/32/" clusters/platform/metallb/catalog-l2.yaml.template |
    kube apply -f -
  kube apply -f clusters/platform/metallb/traefik.yaml
  kube -n kube-system --request-timeout=130s wait --for=create service/traefik --timeout=120s
  kube -n kube-system --request-timeout=130s wait "service/traefik"     --for="jsonpath={.status.loadBalancer.ingress[0].ip}=$vip" --timeout=120s

  kube create namespace parcial3-metallb-lab
  kube -n parcial3-metallb-lab apply -f - <<YAML
apiVersion: apps/v1
kind: Deployment
metadata: {name: catalog-probe}
spec:
  replicas: 2
  selector: {matchLabels: {app: catalog-probe}}
  template:
    metadata: {labels: {app: catalog-probe}}
    spec:
      containers:
      - name: web
        image: busybox:1.37.0
        command: [sh, -ec, 'mkdir -p /tmp/www; echo parcial3-metallb > /tmp/www/index.html; exec httpd -f -p 8080 -h /tmp/www']
---
apiVersion: v1
kind: Service
metadata: {name: catalog-probe}
spec:
  selector: {app: catalog-probe}
  ports: [{port: 80, targetPort: 8080}]
---
apiVersion: networking.k8s.io/v1
kind: Ingress
metadata: {name: catalog-probe}
spec:
  ingressClassName: traefik
  rules:
  - host: $host
    http:
      paths:
      - path: /
        pathType: Prefix
        backend:
          service: {name: catalog-probe, port: {number: 80}}
YAML
  kube -n parcial3-metallb-lab --request-timeout=100s rollout status deployment/catalog-probe --timeout=90s
  local attempt body=''
  for attempt in {1..15}; do
    if body=$(curl --noproxy '*' -fsS --max-time 3 --resolve "$host:80:$vip" "http://$host/") &&
        [[ "$body" == parcial3-metallb ]]; then
      break
    fi
    sleep 2
  done
  [[ "$body" == parcial3-metallb ]]
  ip -4 route get "$vip" | tee "$evidence/metallb-route.txt"
  ip -4 neigh show to "$vip" | tee "$evidence/metallb-neighbor.txt"
  grep -Eq 'lladdr ([0-9a-f]{2}:){5}[0-9a-f]{2}' "$evidence/metallb-neighbor.txt"
  kube -n kube-system get service traefik -o json > "$evidence/metallb-service.json"
  kube -n metallb-system get ipaddresspool,l2advertisement,servicel2status -o yaml > "$evidence/metallb-l2.yaml"
  printf 'PASS: cliente externo a Kubernetes recibió %s por VIP %s, Traefik y Service\n' "$body" "$vip" |
    tee "$evidence/result.txt"
)
