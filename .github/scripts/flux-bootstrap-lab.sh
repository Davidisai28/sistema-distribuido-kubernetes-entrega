# Solo se invoca desde el runner desechable de k3s-ha-lab.sh.
flux_bootstrap_lab() (
  set -euo pipefail
  local work="$root/flux" git_root="$root/flux/git" gateway server_pid
  local tf_root="$root/flux/terraform/flux"
  mkdir -p "$git_root" "$tf_root" "$work/terraform/modules"
  cp infra/terraform/flux/{main.tf,.terraform.lock.hcl} "$tf_root/"
  cp -r infra/terraform/modules/flux-bootstrap "$work/terraform/modules/"
  python3 - "$tf_root/main.tf" <<'PY'
from pathlib import Path
import sys
path = Path(sys.argv[1])
text = path.read_text()
backend = '\n  backend "s3" {\n    encrypt      = true\n    use_lockfile = true\n  }\n'
assert text.count(backend) == 1
text = text.replace(backend, '')
needle = '      password = var.git_token'
assert text.count(needle) == 1
text = text.replace(needle, needle + '\n      certificate_authority = file(var.git_ca_path)')
path.write_text(text + '\nvariable "git_ca_path" {\n  type = string\n}\n')
PY

  gateway=$(docker network inspect "k3d-$cluster" | jq -er '.[0].IPAM.Config[0].Gateway')
  [[ "$gateway" =~ ^[0-9.]+$ ]]
  openssl req -new -x509 -newkey rsa:2048 -nodes -days 1 -subj "/CN=$gateway" \
    -addext "subjectAltName=IP:$gateway" -keyout "$git_root/server-key.pem" \
    -out "$git_root/server.pem" 2>"$work/certificado.log"
  openssl rand -hex 24 > "$git_root/password"
  local -a fixture=(git --git-dir="$git_root/gitops.git")
  git init --bare --initial-branch=main "$git_root/gitops.git" >/dev/null
  local tree initial
  tree=$("${fixture[@]}" mktree </dev/null)
  initial=$("${fixture[@]}" -c user.name='Laboratorio Flux' -c user.email='flux@localhost' \
    commit-tree "$tree" -m "Inicializar el repositorio desechable de Flux")
  "${fixture[@]}" update-ref refs/heads/main "$initial"

  python3 .github/scripts/flux-git-lab.py "$git_root" "$gateway" > "$evidence/flux-git.log" 2>&1 &
  server_pid=$!
  trap 'kill "$server_pid" 2>/dev/null || true' EXIT
  for _ in {1..20}; do
    [[ -s "$git_root/port" ]] && break
    kill -0 "$server_pid"
    sleep .25
  done

  export TF_IN_AUTOMATION=true TF_INPUT=false TF_WORKSPACE=dev
  export TF_VAR_kubeconfig_path="$KUBECONFIG"
  export TF_VAR_git_url="https://$gateway:$(cat "$git_root/port")/gitops.git"
  export TF_VAR_git_branch=main TF_VAR_git_username=flux
  export TF_VAR_git_token="$(cat "$git_root/password")"
  export TF_VAR_git_ca_path="$git_root/server.pem"
  local -a tf=(terraform "-chdir=$tf_root")
  unset TF_WORKSPACE
  "${tf[@]}" init -input=false -lockfile=readonly
  "${tf[@]}" workspace new dev
  "${tf[@]}" validate
  "${tf[@]}" plan -input=false -out="$work/bootstrap.plan"
  "${tf[@]}" show -json "$work/bootstrap.plan" | jq -e '
    [.resource_changes[] | {address, actions:.change.actions}] ==
    [{"address":"module.flux_bootstrap.flux_bootstrap_git.cluster","actions":["create"]}]
  ' > "$evidence/flux-plan-verificado.txt"
  "${tf[@]}" apply -input=false "$work/bootstrap.plan"
  "${tf[@]}" state list > "$evidence/flux-estado.txt"
  grep -Fxq 'module.flux_bootstrap.flux_bootstrap_git.cluster' "$evidence/flux-estado.txt"

  local revision
  revision=$("${fixture[@]}" rev-parse refs/heads/main)
  [[ "$revision" != "$initial" ]]
  for artifact in gotk-components.yaml gotk-sync.yaml; do
    "${fixture[@]}" cat-file -e "$revision:clusters/dev/flux-system/$artifact"
  done
  kube -n flux-system --request-timeout=125s wait --for=condition=Ready \
    gitrepository/flux-system kustomization/flux-system --timeout=120s
  kube -n flux-system get gitrepository/flux-system -o json |
    jq -e --arg revision "$revision" '
      {revision:.status.artifact.revision, listo:any(.status.conditions[]; .type=="Ready" and .status=="True")}
      | select(.listo and (.revision | endswith($revision)))
    ' > "$evidence/flux-revision.json"
  kube -n flux-system get deployments -o wide > "$evidence/flux-controladores.txt"
  printf '%s\n' 'Flux creó sus manifiestos y reconcilió la revisión exacta del Git desechable.' |
    tee "$evidence/result.txt"
)
