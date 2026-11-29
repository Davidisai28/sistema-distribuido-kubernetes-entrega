#!/usr/bin/env bash
# First installation in a dedicated, empty three-node cluster.
set -euo pipefail
umask 077
: "${lab_kubeconfig:?Set the explicit kubeconfig of the isolated lab}"
: "${lab_context:?Set the context of the isolated lab}"
case "$lab_context" in k3d-parcial3-dev|k3d-parcial3-k8s-dev) exit 2 ;; esac
repo=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)
namespace=parcial3-prod
work=$(mktemp -d)
config_uid=
k() { kubectl --kubeconfig "$lab_kubeconfig" --context "$lab_context" "$@"; }

finish() {
  local status=$?
  trap - EXIT
  if [[ -n "$config_uid" ]] &&
     ! k -n "$namespace" patch configmap catalog-config --type json \
       -p "$(jq -nc --arg uid "$config_uid" '[
         {op:"test",path:"/metadata/uid",value:$uid},
         {op:"replace",path:"/data/GALERA_BOOTSTRAP_FRESH",value:"no"}
       ]')"; then
    printf 'Failed to clear GALERA_BOOTSTRAP_FRESH in context %s. Check it before retrying.\n' "$lab_context" >&2
    status=1
  fi
  rm -rf -- "$work"
  exit "$status"
}
trap finish EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

check_empty() {
  local current_uid existing retained
  current_uid=$(k get namespace "$namespace" -o jsonpath='{.metadata.uid}')
  [[ -n "$namespace_uid" && "$current_uid" == "$namespace_uid" ]]
  k get nodes -o json | jq -e '[.items[] | select(any(.status.conditions[];
    .type == "Ready" and .status == "True"))] | length == 3' >/dev/null
  existing=$(k -n "$namespace" get statefulsets,persistentvolumeclaims -o name)
  retained=$(k get pv -o json | jq -r --arg ns "$namespace" \
    '.items[] | select(.spec.claimRef.namespace == $ns) | .metadata.name')
  if [[ -n "$existing$retained" ]]; then
    printf 'Refusing Galera bootstrap: existing StatefulSets, PVCs or retained PVs.\n' >&2
    return 1
  fi
}

namespace_uid=$(k get namespace "$namespace" -o jsonpath='{.metadata.uid}')
check_empty
kubectl kustomize "$repo/clusters/prod" > "$work/normal.yaml"
python3 - "$work" <<'PY'
from pathlib import Path
import sys

import yaml

work = Path(sys.argv[1])
objects = list(yaml.safe_load_all((work / "normal.yaml").read_text()))
config, = (item for item in objects if item and item.get("kind") == "ConfigMap"
           and item["metadata"].get("namespace") == "parcial3-prod"
           and item["metadata"]["name"] == "catalog-config")
if config["data"].get("GALERA_BOOTSTRAP_FRESH") != "no":
    raise SystemExit("The normal production overlay must keep bootstrap disabled")
(work / "bootstrap-config.yaml").write_text(yaml.safe_dump(config, sort_keys=False))
config["data"]["GALERA_BOOTSTRAP_FRESH"] = "yes"
(work / "bootstrap.yaml").write_text(yaml.safe_dump_all(objects, sort_keys=False))
PY
k apply --dry-run=server -f "$work/bootstrap.yaml"
check_empty
# Creation, rather than apply, rejects an existing catalog-config and serializes
# concurrent invocations of this helper.
config_uid=$(k create -f "$work/bootstrap-config.yaml" -o jsonpath='{.metadata.uid}')
[[ -n "$config_uid" ]]
check_empty
k apply -f "$work/bootstrap.yaml"
k -n "$namespace" rollout status statefulset/galera --timeout=10m
