#!/usr/bin/env bash
set -euo pipefail
umask 077

script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
namespace=sops-smoke
if [[ $# == 2 && $2 == sops-smoke-* ]]; then
  namespace=$2
elif [[ $# != 0 ]]; then
  printf 'Uso: %s [contexto namespace-sops-smoke-*]\n' "$0" >&2
  exit 2
fi
work=$(mktemp -d)
trap 'rm -r -- "$work"' EXIT
export SOPS_AGE_KEY_FILE="$work/age.txt"

for tool in age-keygen kubectl openssl sops; do
  command -v "$tool" >/dev/null || { printf 'Falta %s\n' "$tool" >&2; exit 1; }
done

age-keygen -o "$SOPS_AGE_KEY_FILE" 2>"$work/age.log"
recipient=$(age-keygen -y "$SOPS_AGE_KEY_FILE")
sample=$(openssl rand -hex 32)
printf 'sample=%s\n' "$sample" >"$work/input.env"
expected=$(printf '%s' "$sample" | sha256sum | cut -d ' ' -f 1)
bash "$script_dir/encrypt-secret.sh" "$namespace" sops-smoke "$work/input.env" "$recipient" >"$work/secret.yaml"
grep -Eq 'sample: ENC\[' "$work/secret.yaml"
actual=$(sops decrypt --extract '["data"]["sample"]' "$work/secret.yaml" | base64 --decode | sha256sum | cut -d ' ' -f 1)
[[ "$actual" == "$expected" ]]
printf 'SOPS local OK · artefacto cifrado SHA-256 %s\n' "$(sha256sum "$work/secret.yaml" | cut -d ' ' -f 1)"

[[ $# == 2 ]] || exit 0
context=$1
namespace=$2
kube=(kubectl --context "$context" --namespace "$namespace")
cleanup() {
  "${kube[@]}" delete secret sops-smoke --ignore-not-found --wait=false >/dev/null || true
  rm -r -- "$work"
}
"${kube[@]}" get namespace "$namespace" -o name >/dev/null
sops decrypt "$work/secret.yaml" | "${kube[@]}" create -f -
trap cleanup EXIT
job=$("${kube[@]}" create -o name -f - <<JOB
apiVersion: batch/v1
kind: Job
metadata:
  generateName: sops-smoke-
  namespace: $namespace
spec:
  backoffLimit: 0
  activeDeadlineSeconds: 75
  ttlSecondsAfterFinished: 300
  template:
    spec:
      restartPolicy: Never
      automountServiceAccountToken: false
      securityContext:
        runAsNonRoot: true
        runAsUser: 65534
        seccompProfile: {type: RuntimeDefault}
      containers:
      - name: verify
        image: busybox:1.37
        command: [sh, -ec, 'test "\$(sha256sum /sample/sample | cut -d " " -f 1)" = "$expected"']
        securityContext:
          allowPrivilegeEscalation: false
          readOnlyRootFilesystem: true
          capabilities: {drop: [ALL]}
        resources:
          requests: {cpu: 5m, memory: 8Mi}
          limits: {cpu: 50m, memory: 16Mi}
        volumeMounts:
        - {name: sample, mountPath: /sample, readOnly: true}
      volumes:
      - name: sample
        secret: {secretName: sops-smoke}
JOB
)
"${kube[@]}" wait --for=condition=complete --timeout=85s "$job"
printf 'SOPS Kubernetes OK · %s/%s · %s\n' "$context" "$namespace" "$job"
