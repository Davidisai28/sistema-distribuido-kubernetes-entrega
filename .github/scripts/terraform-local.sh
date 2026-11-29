#!/usr/bin/env bash
set -euo pipefail

mode=${1:?Expected plan, render or apply}
profile=${2:?Expected dev or prod}
case "$mode" in plan|render|apply) ;; *) exit 2 ;; esac
case "$profile" in dev|prod) ;; *) exit 2 ;; esac

# Use only the tracked, provider-free local root. Isolate state even on a developer machine.
source_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../../infra/terraform/local" && pwd)
work=$(mktemp -d)
trap 'rm -r -- "$work"' EXIT
cp -- "$source_dir/main.tf" "$work/main.tf"
export TF_DATA_DIR="$work/data"
unset TF_WORKSPACE

tf=${TERRAFORM_BIN:-terraform}
create_plan() {
  "$tf" -chdir="$work" init -backend=false -input=false
  "$tf" -chdir="$work" validate
  "$tf" -chdir="$work" workspace new "$profile"
  "$tf" -chdir="$work" plan -input=false -no-color -var="environment=$profile" -out=local.tfplan
}
if [[ $mode == render ]]; then
  create_plan >&2
else
  create_plan
fi

plan_json=$("$tf" -chdir="$work" show -json local.tfplan)
jq -e '(.resource_changes // [] | length == 0)
    and (.planned_values.root_module.resources // [] | length == 0)
    and (.planned_values.root_module.child_modules // [] | length == 0)
    and (.planned_values.outputs.k3d_config.value | type == "string")' <<< "$plan_json" >/dev/null
if [[ $mode == apply ]]; then
  "$tf" -chdir="$work" apply -input=false -no-color local.tfplan
elif [[ $mode == render ]]; then
  jq -er '.planned_values.outputs.k3d_config.value' <<< "$plan_json"
fi
