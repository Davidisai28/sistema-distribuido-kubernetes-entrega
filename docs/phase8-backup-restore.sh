#!/usr/bin/env bash
set -euo pipefail
umask 077

state="${PHASE8_STATE_DIR:-$HOME/.local/state/parcial3-dev/security-recovery}"
repo=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)
state=$(realpath -m -- "$state")
case "$state/" in
  "$repo/"*) printf 'El directorio de respaldos debe estar fuera del repositorio.\n' >&2; exit 1 ;;
esac
export KUBECONFIG="${PHASE8_KUBECONFIG:-$HOME/.local/state/parcial3-dev/kubeconfig}"
test "$(kubectl config current-context)" = k3d-parcial3-dev
test "$(kubectl get nodes -o name)" = node/k3d-parcial3-dev-server-0
mkdir -p "$state"
artifacts=$(mktemp -d "$state/backup.XXXXXX")
suffix=$(date -u +%Y%m%d%H%M%S)
target="phase8_restore_$suffix"
redis_pod="phase8-redis-restore-$suffix"
namespace=parcial3-dev
base=https://catalog.dev.parcial3.test:18083
k() { kubectl -n "$namespace" "$@"; }
resources() {
  free -h
  df -h "$artifacts"
  awk '/MemAvailable/ {exit ($2 < 2621440)}' /proc/meminfo
  test "$(df -Pk "$artifacts" | awk 'NR==2 {print $4}')" -gt 8388608
}
resources

# Galera. The dump contains only the products table and no DROP statements.
k exec galera-0 -- sh -ec '
  export MYSQL_PWD="$MARIADB_ROOT_PASSWORD"
  exec mariadb-dump --protocol=socket -uroot --single-transaction --skip-add-drop-table --skip-triggers catalog products
' > "$artifacts/products.sql"
test -s "$artifacts/products.sql"
k exec galera-0 -- sh -ec '
  export MYSQL_PWD="$MARIADB_ROOT_PASSWORD"
  exec mariadb --protocol=socket -uroot -e "CREATE DATABASE $1"
' sh "$target"
k exec -i galera-0 -- sh -ec '
  export MYSQL_PWD="$MARIADB_ROOT_PASSWORD"
  exec mariadb --protocol=socket -uroot "$1"
' sh "$target" < "$artifacts/products.sql"
for schema in catalog "$target"; do
  k exec galera-0 -- sh -ec '
    export MYSQL_PWD="$MARIADB_ROOT_PASSWORD"
    exec mariadb --protocol=socket -uroot -BN "$1" -e "SELECT * FROM products ORDER BY id"
  ' sh "$schema" > "$artifacts/sql-$schema.tsv"
done
cmp "$artifacts/sql-catalog.tsv" "$artifacts/sql-$target.tsv"
printf 'Galera %s: %s filas verificadas.\n' "$target" "$(wc -l < "$artifacts/sql-$target.tsv")"
resources

# MongoDB. Restore into an unused database with an explicit namespace mapping.
k exec mongo-0 -c mongo -- sh -ec '
  exec mongodump --host 127.0.0.1 --authenticationDatabase admin \
    --username "$MONGO_INITDB_ROOT_USERNAME" --password "$MONGO_INITDB_ROOT_PASSWORD" \
    --db catalog --collection product_reviews --archive --gzip
' > "$artifacts/reviews.archive.gz"
k exec mongo-0 -c mongo -- env TARGET_DB="$target" mongosh --quiet --eval '
  const admin=db.getSiblingDB("admin");
  admin.auth(process.env.MONGO_INITDB_ROOT_USERNAME,process.env.MONGO_INITDB_ROOT_PASSWORD);
  if (admin.runCommand({listDatabases:1,nameOnly:true}).databases.some(x=>x.name===process.env.TARGET_DB)) quit(1);
'
k exec -i mongo-0 -c mongo -- sh -ec '
  exec mongorestore --host 127.0.0.1 --authenticationDatabase admin \
    --username "$MONGO_INITDB_ROOT_USERNAME" --password "$MONGO_INITDB_ROOT_PASSWORD" \
    --archive --gzip --nsInclude=catalog.product_reviews \
    --nsFrom=catalog.product_reviews --nsTo="$1.product_reviews" --stopOnError
' sh "$target" < "$artifacts/reviews.archive.gz"
for schema in catalog "$target"; do
  k exec mongo-0 -c mongo -- env TARGET_DB="$schema" mongosh --quiet --eval '
    const admin=db.getSiblingDB("admin");
    admin.auth(process.env.MONGO_INITDB_ROOT_USERNAME,process.env.MONGO_INITDB_ROOT_PASSWORD);
    const c=db.getSiblingDB(process.env.TARGET_DB).product_reviews;
    print(EJSON.stringify(c.find().sort({_id:1}).toArray()));
    print(EJSON.stringify(c.getIndexes()));
  ' > "$artifacts/mongo-$schema.jsonl"
done
cmp "$artifacts/mongo-catalog.jsonl" "$artifacts/mongo-$target.jsonl"
python3 - "$artifacts/mongo-$target.jsonl" "$target" <<'PY'
import json
import sys
with open(sys.argv[1]) as source:
    documents, indexes = map(json.loads, source)
assert documents and indexes
print(f"MongoDB {sys.argv[2]}: {len(documents)} documentos y {len(indexes)} índices verificados.")
PY
resources

# Redis. The restore pod has its own volume, network identity and local listener.
cat <<YAML | k create -f -
apiVersion: v1
kind: Pod
metadata:
  name: $redis_pod
  labels:
    app.kubernetes.io/name: phase8-redis-restore
spec:
  serviceAccountName: catalog-workload
  automountServiceAccountToken: false
  securityContext:
    runAsNonRoot: true
    runAsUser: 999
    runAsGroup: 999
    fsGroup: 999
    seccompProfile: {type: RuntimeDefault}
  containers:
  - name: redis
    image: redis:7-alpine
    imagePullPolicy: IfNotPresent
    command: [sh, -ec]
    args:
    - |
      until test -s /data/dump.rdb; do sleep 1; done
      exec redis-server --bind 127.0.0.1 --dir /data --appendonly no --save ""
    readinessProbe:
      exec: {command: [redis-cli, ping]}
      periodSeconds: 2
    resources:
      requests: {cpu: 25m, memory: 32Mi}
      limits: {cpu: 150m, memory: 96Mi}
    securityContext:
      allowPrivilegeEscalation: false
      readOnlyRootFilesystem: true
      capabilities: {drop: [ALL]}
    volumeMounts:
    - {name: restore, mountPath: /data}
  volumes:
  - name: restore
    emptyDir: {sizeLimit: 32Mi}
YAML
k wait --for=jsonpath='{.status.phase}'=Running "pod/$redis_pod" --timeout=90s
for attempt in $(seq 1 25); do
  curl --silent --show-error --max-time 10 --cacert "$state/ca.crt" --netrc-file "$state/auth.netrc" \
    --resolve catalog.dev.parcial3.test:18083:127.0.0.1 "$base/api/products/cheapest" > /dev/null
  if k exec redis-0 -- sh -ec '
    export REDISCLI_AUTH="$REDIS_PASSWORD"
    value=$(redis-cli --user catalog --raw GET store:products:cheapest)
    test -n "$value"
    printf "%s" "$value" | sha256sum
  ' > "$artifacts/redis-source.sha256"; then break; fi
  test "$attempt" -lt 25
  sleep 1
done
# redis-cli --rdb uses legacy SYNC. Use PSYNC, which the replica ACL permits.
python3 - "$artifacts/dump.rdb" <<'PY'
import base64
import json
from pathlib import Path
import re
import socket
import subprocess
import sys

kubectl = ["kubectl", "-n", "parcial3-dev"]
secret = json.loads(subprocess.check_output(
    kubectl + ["get", "secret", "catalog-secrets", "-o", "json"]
))["data"]
password = base64.b64decode(secret["REDIS_REPLICATION_PASSWORD"])
forward = subprocess.Popen(
    kubectl + ["port-forward", "--address", "127.0.0.1", "svc/redis", ":6379"],
    stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True,
)
limit = 32 * 1024 * 1024
try:
    local = re.search(r"127\.0\.0\.1:(\d+)", forward.stdout.readline())
    assert local, "port-forward Redis no disponible"
    with socket.create_connection(("127.0.0.1", int(local[1])), timeout=45) as conn:
        with conn.makefile("rb") as response:
            def send(*parts):
                command = f"*{len(parts)}\r\n".encode()
                for part in parts:
                    command += f"${len(part)}\r\n".encode() + part + b"\r\n"
                conn.sendall(command)

            def line():
                while True:
                    value = response.readline(256)
                    if not value:
                        raise EOFError("Redis cerró la conexión durante PSYNC")
                    if value not in (b"\n", b"\r\n"):
                        return value.rstrip(b"\r\n")

            send(b"AUTH", b"replication", password)
            assert line() == b"+OK", "Redis rechazó la identidad de réplica"
            send(b"REPLCONF", b"capa", b"eof")
            assert line() == b"+OK"
            send(b"PSYNC", b"?", b"-1")
            assert line().startswith(b"+FULLRESYNC "), "Redis no inició sincronización completa"
            frame = line()
            if frame.startswith(b"$EOF:"):
                marker = frame[5:]
                assert len(marker) == 40
                data = bytearray()
                while len(data) <= limit + len(marker):
                    chunk = response.read1(65536)
                    if not chunk:
                        raise EOFError("RDB incompleto")
                    search_start = max(0, len(data) - len(marker) + 1)
                    data.extend(chunk)
                    end = data.find(marker, search_start)
                    if end >= 0:
                        del data[end:]
                        break
            else:
                assert frame.startswith(b"$")
                size = int(frame[1:])
                assert 0 < size <= limit
                data = response.read(size)
                assert len(data) == size
            assert 0 < len(data) <= limit and data.startswith(b"REDIS")
            Path(sys.argv[1]).write_bytes(data)
finally:
    forward.terminate()
    forward.wait(timeout=10)
PY
k exec -i "$redis_pod" -- sh -ec '
  cat > /data/incoming.rdb
  redis-check-rdb /data/incoming.rdb
  mv /data/incoming.rdb /data/dump.rdb
' < "$artifacts/dump.rdb"
k wait --for=condition=Ready "pod/$redis_pod" --timeout=50s
k exec "$redis_pod" -- sh -ec '
  value=$(redis-cli --raw GET store:products:cheapest)
  test -n "$value"
  printf "%s" "$value" | sha256sum
' > "$artifacts/redis-restored.sha256"
cmp "$artifacts/redis-source.sha256" "$artifacts/redis-restored.sha256"
printf 'Redis %s: valor restaurado SHA-256 %s\n' "$redis_pod" "$(cut -d' ' -f1 "$artifacts/redis-restored.sha256")"
resources

# RabbitMQ. Scope the definition import to a fresh vhost and omit identities.
python3 - "$artifacts" "$target" <<'PY'
import base64
import json
from pathlib import Path
import re
import subprocess
import sys
import time
from urllib.parse import quote
from urllib.request import Request, urlopen

artifacts = Path(sys.argv[1])
target = sys.argv[2]
kubectl = ["kubectl", "-n", "parcial3-dev"]
secret = json.loads(subprocess.check_output(
    kubectl + ["get", "secret", "rabbitmq-default-user", "-o", "json"]
))["data"]
authorization = "Basic " + base64.b64encode(b":".join(
    base64.b64decode(secret[key]) for key in ("username", "password")
)).decode()
forward = subprocess.Popen(
    kubectl + ["port-forward", "--address", "127.0.0.1", "svc/rabbitmq", ":15672"],
    stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True,
)
try:
    local = re.search(r"127\.0\.0\.1:\d+", forward.stdout.readline())
    assert local, "port-forward no disponible"
    base = f"http://{local[0]}/api/"

    def request(path, method="GET", data=None):
        req = Request(base + path, data=None if data is None else json.dumps(data).encode(),
                      headers={"Authorization": authorization, "Content-Type": "application/json"},
                      method=method)
        with urlopen(req, timeout=40) as response:
            return json.load(response) if method == "GET" else response.status

    vhosts = request("vhosts")
    assert all(vhost["name"] != target for vhost in vhosts)
    source = request("definitions/%2F")
    fields = ("queues", "exchanges", "bindings")
    definitions = {key: source[key] for key in fields}
    (artifacts / "rabbitmq-definitions.json").write_text(json.dumps(definitions, indent=2))
    assert request("vhosts/" + quote(target), "PUT", {}) in (201, 204)
    for items in definitions.values():
        for item in items:
            item["vhost"] = target
    request("definitions/" + quote(target), "POST", definitions)
    def comparable(items):
        return sorted(json.dumps({key: value for key, value in item.items() if key != "vhost"},
                                 sort_keys=True) for item in items)

    deadline = time.monotonic() + 45
    while True:
        restored = request("definitions/" + quote(target))
        pending = [key for key in fields if comparable(definitions[key]) != comparable(restored[key])]
        if not pending:
            break
        if time.monotonic() >= deadline:
            raise RuntimeError("Definiciones sin reconciliar: " + ", ".join(pending))
        time.sleep(1)
    print(f"RabbitMQ {target}: " + ", ".join(f"{key}={len(restored[key])}" for key in fields))
finally:
    forward.terminate()
    forward.wait(timeout=10)
PY
resources
sha256sum "$artifacts/products.sql" "$artifacts/reviews.archive.gz" "$artifacts/dump.rdb" "$artifacts/rabbitmq-definitions.json"
printf 'Respaldos privados en %s\n' "$artifacts"
