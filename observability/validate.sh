#!/usr/bin/env bash
set -euo pipefail
observability=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)

helm lint --strict "$observability/chart"
helm template parcial3-observability "$observability/chart" --namespace observability |
  kubeconform -strict -kubernetes-version "${KUBERNETES_SCHEMA_VERSION:-1.32.0}" -summary
