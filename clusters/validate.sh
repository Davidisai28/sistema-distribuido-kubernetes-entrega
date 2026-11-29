#!/usr/bin/env bash
set -euo pipefail

clusters=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
default_schema='https://raw.githubusercontent.com/datreeio/CRDs-catalog/main/{{.Group}}/{{.ResourceKind}}_{{.ResourceAPIVersion}}.json'

for tool in kustomize kubeconform; do
  command -v "$tool" >/dev/null || {
    printf 'Falta %s en PATH.\n' "$tool" >&2
    exit 1
  }
done

for environment in dev prod; do
  printf 'Validando %s\n' "$environment"
  kustomize build "$clusters/$environment" |
    kubeconform -strict -kubernetes-version "${KUBERNETES_SCHEMA_VERSION:-1.32.0}" -summary \
      -schema-location default \
      -schema-location "${RABBITMQ_SCHEMA_LOCATION:-$default_schema}"
done
