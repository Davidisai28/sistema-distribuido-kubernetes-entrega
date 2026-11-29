# Supplemental runtime checks for controls that kube-bench could not observe in k3d.
cis_controls_lab() (
  set -euo pipefail
  local ns=parcial3-prod node ip ordinal
  local kube_flags controller_flags flag path mode
  local -a public_tls_flags=(kubelet-client-certificate kubelet-certificate-authority
    service-account-key-file tls-cert-file client-ca-file etcd-cafile)
  local -a private_tls_flags=(kubelet-client-key tls-private-key-file)
  trap 'kube get events -A -o wide > "$evidence/cis-control-events.txt" 2>&1 || true' EXIT

  flag_path() {
    local line=$1 flag=$2
    local pattern=" --$flag=([^[:space:]\"]+)"
    if [[ "$line" =~ $pattern ]]; then
      printf '%s\n' "${BASH_REMATCH[1]}"
    else
      printf 'Argumento ausente: %s\n' "$flag" >&2
      return 1
    fi
  }

  for ordinal in 0 1 2; do
    node="k3d-$cluster-server-$ordinal"
    kube_flags=$(docker logs "$node" 2>&1 | awk '/Running kube-apiserver / {line=$0} END {print line}')
    controller_flags=$(docker logs "$node" 2>&1 | awk '/Running kube-controller-manager / {line=$0} END {print line}')
    for flag in "${public_tls_flags[@]}"; do
      path=$(flag_path "$kube_flags" "$flag")
      [[ "$path" == /var/lib/rancher/k3s/server/tls/* ]]
      docker exec "$node" test -s "$path"
      printf '%s %s presente\n' "$node" "$flag"
    done
    for flag in "${private_tls_flags[@]}" service-account-private-key-file; do
      if [[ "$flag" == service-account-private-key-file ]]; then
        path=$(flag_path "$controller_flags" "$flag")
      else
        path=$(flag_path "$kube_flags" "$flag")
      fi
      [[ "$path" == /var/lib/rancher/k3s/server/tls/* ]]
      docker exec "$node" test -s "$path"
      mode=$(docker exec "$node" stat -c '%a:%u' "$path")
      printf '%s %s permisos=%s\n' "$node" "$flag" "$mode"
      [[ "$mode" == 600:0 || "$mode" == 400:0 ]]
    done
    path=$(flag_path "$controller_flags" root-ca-file)
    [[ "$path" == /var/lib/rancher/k3s/server/tls/* ]]
    docker exec "$node" test -s "$path"
    printf '%s root-ca-file presente\n' "$node"

    ip=$(kube get node "$node" -o json | jq -er '.status.addresses[] | select(.type=="InternalIP") | .address')
    docker exec "$node" cat /var/lib/rancher/k3s/server/tls/server-ca.crt > "$root/server-ca.crt"
    timeout 10 openssl s_client -connect "$ip:6443" -verify_ip "$ip" -verify_return_error \
      -CAfile "$root/server-ca.crt" < /dev/null > "$evidence/api-tls-$ordinal.txt" 2>&1
    grep -F 'Verify return code: 0 (ok)' "$evidence/api-tls-$ordinal.txt"
  done | tee "$evidence/cis-tls-controls.txt"

  kube apply -f clusters/prod/namespace.yaml
  kube -n "$ns" apply -f clusters/base/service-account.yaml
  local subject="system:serviceaccount:$ns:catalog-workload"
  local -a identity=(--as="$subject" --as-group=system:authenticated
    --as-group=system:serviceaccounts "--as-group=system:serviceaccounts:$ns")
  local operation denied
  while read -r operation resource; do
    [[ -n "$operation" ]]
    denied=$(kube -n "$ns" "${identity[@]}" auth can-i "$operation" "$resource" 2>/dev/null) && return 1
    [[ "$denied" == no ]]
    printf '%s %s: %s\n' "$operation" "$resource" "$denied"
  done > "$evidence/catalog-rbac.txt" <<'ACTIONS'
get secrets
list pods
create pods/exec
create rolebindings.rbac.authorization.k8s.io
create serviceaccounts/token
ACTIONS

  kube get clusterrolebindings -o json | jq '[.items[] | select(.roleRef.name=="cluster-admin") |
    {name:.metadata.name,subjects}]' > "$evidence/cluster-admin-bindings.json"
  kube get clusterroles -o json | jq '[.items[] | select(any(.rules[]?;
    ((.verbs // []) + (.resources // []) + (.apiGroups // [])) | index("*"))) |
    {name:.metadata.name, bootstrap:(.metadata.labels["kubernetes.io/bootstrapping"] // "")}]' \
    > "$evidence/wildcard-roles.json"
  jq -e --arg ns "$ns" 'all(.[]; all(.subjects[]?; .namespace != $ns))' \
    "$evidence/cluster-admin-bindings.json" >/dev/null
  kube -n "$ns" get roles,rolebindings -o json | jq -e '.items | length == 0' >/dev/null
  kube -n "$ns" get serviceaccount catalog-workload -o json | jq -e '.automountServiceAccountToken==false' >/dev/null

  if kube -n "$ns" run forbidden --image=busybox:1.37.0 --restart=Never --dry-run=server \
      --overrides='{"spec":{"hostPID":true}}' > "$evidence/psa-denied.txt" 2>&1; then
    return 1
  fi
  grep -F 'violates PodSecurity "restricted:' "$evidence/psa-denied.txt"
  kube -n "$ns" apply -f - <<'YAML'
apiVersion: v1
kind: Pod
metadata:
  name: catalog-controls
spec:
  restartPolicy: Never
  serviceAccountName: catalog-workload
  securityContext:
    runAsUser: 1000
    runAsNonRoot: true
    seccompProfile: {type: RuntimeDefault}
  containers:
  - name: probe
    image: busybox:1.37.0
    command: [sh, -ec, 'test "$(id -u)" -eq 1000; test ! -e /var/run/secrets/kubernetes.io/serviceaccount/token; if touch /parcial3-write; then exit 1; fi; echo "UID 1000, raíz de solo lectura, sin token"']
    securityContext:
      readOnlyRootFilesystem: true
      allowPrivilegeEscalation: false
      capabilities: {drop: [ALL]}
YAML
  kube -n "$ns" --request-timeout=125s wait --for='jsonpath={.status.phase}=Succeeded' \
    pod/catalog-controls --timeout=120s
  kube -n "$ns" logs catalog-controls | tee "$evidence/catalog-runtime.txt"
  printf '%s\n' 'PASS: controles TLS en tres servidores, admisión restringida y permisos mínimos del catálogo' |
    tee "$evidence/result.txt"
)
