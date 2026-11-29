#!/usr/bin/env bash
set -euo pipefail

namespace=${1:?namespace requerido}
name=${2:?nombre del Secret requerido}
source_file=${3:?archivo de variables requerido}
recipient=${4:?destinatario público age requerido}
if [[ "$recipient" != age1* ]]; then
  printf '%s\n' 'Se requiere la clave pública age.' >&2
  exit 1
fi

kubectl --namespace "$namespace" create secret generic "$name" \
  --from-env-file="$source_file" --dry-run=client -o yaml |
  sops encrypt --age "$recipient" --encrypted-regex '^(data|stringData)$' \
    --input-type yaml --output-type yaml /dev/stdin
