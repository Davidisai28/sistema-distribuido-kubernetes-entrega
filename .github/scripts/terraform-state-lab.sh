#!/usr/bin/env bash
set -euo pipefail
umask 077

source_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../../infra/terraform/local" && pwd)
work=$(mktemp -d)
container="parcial3-tf-state-$(openssl rand -hex 5)"
trap 'docker rm -f "$container" >/dev/null 2>&1 || true; rm -r -- "$work"' EXIT
export POSTGRES_PASSWORD
POSTGRES_PASSWORD=$(openssl rand -hex 24)
docker run --rm -d --name "$container" --memory 256m --cpus .5 \
  --tmpfs /var/lib/postgresql/data:rw,nosuid,nodev,size=96m \
  --publish 127.0.0.1::5432 --env POSTGRES_PASSWORD --env POSTGRES_DB=terraform \
  postgres:16-alpine@sha256:f2f98726820d0342055351c6e9d36e705f5bfffb3dd53ff556325114b08afb6d >/dev/null
port=$(docker port "$container" 5432/tcp)
[[ $port =~ ^127[.]0[.]0[.]1:[0-9]+$ ]]
sql() { docker exec "$container" psql -X -U postgres -d terraform -At -v ON_ERROR_STOP=1 -c "$1"; }
for _ in {1..30}; do
  if docker exec "$container" pg_isready -h 127.0.0.1 -U postgres -d terraform >/dev/null; then break; fi
  sleep 1
done
docker exec "$container" pg_isready -h 127.0.0.1 -U postgres -d terraform >/dev/null
export PG_CONN_STR="postgres://postgres:$POSTGRES_PASSWORD@$port/terraform?sslmode=disable"
export PG_SCHEMA_NAME=parcial3_smoke
unset TF_WORKSPACE TF_DATA_DIR TF_CLI_ARGS TF_CLI_ARGS_init TF_CLI_ARGS_plan
tf=${TERRAFORM_BIN:-terraform}

for location in writer reader; do
  mkdir "$work/$location"
  cp "$source_dir/main.tf" "$work/$location/main.tf"
  cp "$source_dir/backend.pg.tf.example" "$work/$location/backend.tf"
  "$tf" -chdir="$work/$location" init -input=false -no-color >/dev/null
done
writer=("$tf" "-chdir=$work/writer")
reader=("$tf" "-chdir=$work/reader")
for profile in dev prod; do
  "${writer[@]}" workspace new "$profile" >/dev/null
  "${reader[@]}" workspace select "$profile" >/dev/null
  "${reader[@]}" state pull | jq -er '
    select(.resources == [] and .outputs == {}) | .lineage | select(length > 0)
  ' >"$work/$profile.lineage"
  "${reader[@]}" plan -input=false -no-color -var="environment=$profile" -out="$profile.plan" >/dev/null
  "${reader[@]}" show -json "$profile.plan" | jq -e --arg profile "$profile" '
    ((.resource_changes // []) | length) == 0
    and (.planned_values.outputs.k3d_config.value | contains("parcial3-ha-" + $profile))
  ' >/dev/null
  printf 'El cliente independiente leyó el estado remoto de %s y verificó su plan sin recursos\n' "$profile"
done
if cmp -s "$work/dev.lineage" "$work/prod.lineage"; then
  printf '%s\n' 'Los estados dev y prod comparten el mismo linaje.' >&2
  exit 1
fi

dev_id=$(sql "SELECT id FROM parcial3_smoke.states WHERE name = 'dev'")
[[ $dev_id =~ ^[0-9]+$ ]]
sql "SELECT pg_advisory_lock($dev_id); SELECT pg_sleep(15)" >"$work/lock.log" &
lock_pid=$!
"${reader[@]}" workspace select dev >/dev/null
for _ in {1..20}; do
  if [[ $(sql "SELECT count(*) FROM pg_locks WHERE locktype='advisory' AND objid=$dev_id AND granted") == 1 ]]; then break; fi
  sleep .25
done
if "${reader[@]}" plan -input=false -no-color -lock-timeout=1s -var=environment=dev >"$work/contender.log" 2>&1; then
  printf '%s\n' 'Unexpected success while dev state was locked.' >&2
  exit 1
fi
grep -Fq 'Error acquiring the state lock' "$work/contender.log"
"${reader[@]}" workspace select prod >/dev/null
"${reader[@]}" plan -input=false -no-color -lock-timeout=1s -var=environment=prod >/dev/null
wait "$lock_pid"
"${reader[@]}" workspace select dev >/dev/null
"${reader[@]}" plan -input=false -no-color -lock-timeout=1s -var=environment=dev >/dev/null
printf '%s\n' 'PostgreSQL rechazó la contención en dev, permitió planificar prod y liberó dev al terminar la sesión'
