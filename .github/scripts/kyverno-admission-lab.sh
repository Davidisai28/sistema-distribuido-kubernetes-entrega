#!/usr/bin/env bash
set -euo pipefail
umask 077
[[ "${RUNNER_ENVIRONMENT:-}" == github-hosted && "${LAB_NAME:-}" =~ ^p3-kyverno-[0-9]+-[0-9]+$ ]]
root="${RUNNER_TEMP:?}/parcial3-kyverno"
evidence="$root/evidence"
mkdir -p "$evidence"
export DOCKER_HOST=unix:///var/run/docker.sock
unset DOCKER_CONTEXT
export KUBECONFIG="$root/kubeconfig"
context="k3d-$LAB_NAME"
registry="$LAB_NAME-registry"
namespace=parcial3-dev
owner=davidisai28
repository=Davidisai28/sistema-distribuido-kubernetes
name=parcial3-catalog-web
digest=sha256:6f9cbc950871d1d9279a95a299a9adb6f2624a03f522f99f275db38502d65149
source="ghcr.io/$owner/$name@$digest"
identity="https://github.com/$repository/.github/workflows/release.yml@refs/heads/main"
issuer=https://token.actions.githubusercontent.com
policy=security/policies/verify-catalog-images.yaml.example
k() { kubectl --context "$context" --kubeconfig "$KUBECONFIG" --request-timeout=30s "$@"; }
note() { printf '%s %s\n' "$(date -u +%FT%TZ)" "$*" | tee -a "$evidence/results.txt"; }

cleanup() {
  local rc=0 remaining network
  if [[ -f "$root/registry-attempted" ]]; then
    docker rm -f "$registry" >> "$evidence/cleanup.log" 2>&1 || true
    if ! remaining=$(docker ps -aq --filter "name=^/${registry}$") || [[ -n "$remaining" ]]; then
      rc=1
    else
      rm -f -- "$root/registry-attempted"
    fi
  fi
  if [[ -f "$root/cluster-attempted" ]]; then
    timeout 40 "$root/bin/k3d" cluster delete "$LAB_NAME" >> "$evidence/cleanup.log" 2>&1 || true
    if ! remaining=$(docker ps -aq --filter "label=k3d.cluster=$LAB_NAME") ||
       ! network=$(docker network ls -q --filter "name=^k3d-${LAB_NAME}$") ||
       [[ -n "$remaining" || -n "$network" ]]; then
      rc=1
    else
      rm -f -- "$root/cluster-attempted"
    fi
  fi
  rm -rf -- "$root/auth" "$root/oras-auth" "$root/image" "$root/sigstore-cache"
  if (( rc != 0 )); then
    note 'FAIL: lab cleanup incomplete'
    return 1
  fi
  note 'Cleanup verified: no lab containers or network remain'
}

finish() {
  local rc=$?
  trap - EXIT
  if [[ -s "$KUBECONFIG" ]]; then
    k -n kyverno logs deployment/kyverno-admission-controller --tail=80 --request-timeout=6s \
      > "$evidence/kyverno.log" 2>&1 || true
  fi
  if [[ -f "$root/registry-attempted" ]]; then
    docker logs "$registry" --tail=100 > "$evidence/registry.log" 2>&1 || true
    docker inspect --format '{{.State.Status}} {{.State.ExitCode}} {{.State.OOMKilled}} {{.State.Error}}' \
      "$registry" > "$evidence/registry-state.txt" 2>&1 || true
  fi
  cleanup || rc=1
  if (( rc != 0 )); then note "FAIL: lab exited with code $rc"; fi
  exit "$rc"
}

preflight() {
  local cpu memory disk
  cpu=$(nproc)
  memory=$(awk '/MemAvailable:/ {print int($2/1024)}' /proc/meminfo)
  disk=$(df -Pm "$(docker info --format '{{.DockerRootDir}}')" | awk 'NR==2 {print $4}')
  printf 'cpu=%s memory_mib=%s disk_mib=%s run=%s commit=%s\n' \
    "$cpu" "$memory" "$disk" "$GITHUB_RUN_ID" "$GITHUB_SHA" > "$evidence/preflight.txt"
  if [[ $(uname -m) != x86_64 ]] || ! command -v kubectl >/dev/null ||
      (( cpu < 2 || memory < 4500 || disk < 12000 )); then
    note 'SKIPPED: insufficient runner resources; no cluster created'
    return 1
  fi
}

prepare_images() {
  local address="$1" reference="$2"
  mkdir -p "$root/auth" "$root/image"
  export DOCKER_CONFIG="$root/auth" XDG_CACHE_HOME="$root/sigstore-cache"
  cat > "$root/bin/docker-credential-ghcr-read" <<'SH'
#!/bin/sh
set -eu
test "$#" = 1 && test "$1" = get
case "$(cat)" in ghcr.io|https://ghcr.io|https://ghcr.io/v1/) ;; *) exit 1;; esac
exec python3 -B -c 'import json, os; print(json.dumps({"Username": os.environ["GITHUB_ACTOR"], "Secret": os.environ["GHCR_READ_TOKEN"], "ServerURL": "ghcr.io"}))'
SH
  chmod 700 "$root/bin/docker-credential-ghcr-read"
  printf '%s\n' '{"credHelpers":{"ghcr.io":"ghcr-read"}}' > "$DOCKER_CONFIG/config.json"
  local oras_archive="$root/oras_1.4.0_linux_amd64.tar.gz"
  local oras_checksums="$root/oras_1.4.0_checksums.txt"
  mkdir -p "$root/bin"
  timeout 35 curl -fsSL --max-time 30 \
    https://github.com/oras-project/oras/releases/download/v1.4.0/oras_1.4.0_checksums.txt \
    -o "$oras_checksums"
  printf '%s  %s\n' 64a3d1beff798f350115543f35316d80c8ec47d7a69bf3edda49fd5018849fe3 "$oras_checksums" \
    | sha256sum -c > "$evidence/oras-checksum.log"
  cp "$oras_checksums" "$evidence/oras-checksums.txt"
  timeout 35 curl -fsSL --max-time 30 \
    https://github.com/oras-project/oras/releases/download/v1.4.0/oras_1.4.0_linux_amd64.tar.gz \
    -o "$oras_archive"
  grep 'oras_1.4.0_linux_amd64.tar.gz$' "$oras_checksums" \
    | (cd "$root" && sha256sum -c) >> "$evidence/oras-checksum.log"
  timeout 20 tar -xzf "$oras_archive" -C "$root/bin" oras
  "$root/bin/oras" version > "$evidence/oras-version.txt"
  printf 'source=%s\nmirror=%s\nidentity=%s\nissuer=%s\n' "$source" "$reference@$digest" "$identity" "$issuer" > "$evidence/identity.txt"
  local flags=(--certificate-identity "$identity" --certificate-oidc-issuer "$issuer")
  timeout 50 cosign verify "${flags[@]}" "$source" > "$evidence/ghcr-signature.json" 2> "$evidence/ghcr-signature.log"
  mkdir -m 700 "$root/oras-auth"
  printf '{}\n' > "$root/oras-auth/config.json"
  printf '%s' "$GHCR_READ_TOKEN" | timeout 30 "$root/bin/oras" login ghcr.io \
    --registry-config "$root/oras-auth/config.json" --username "$GITHUB_ACTOR" \
    --password-stdin > "$evidence/registry-login.log" 2>&1
  timeout 120 "$root/bin/oras" cp -r \
    --to-distribution-spec v1.1-referrers-tag --to-plain-http \
    --from-registry-config "$root/oras-auth/config.json" \
    "$source" "$reference:signed" > "$evidence/mirror-copy.log" 2>&1
  unset GHCR_READ_TOKEN
  rm -rf -- "$root/oras-auth"
  printf '{}\n' > "$DOCKER_CONFIG/config.json"
  timeout 50 cosign verify --allow-http-registry "${flags[@]}" "$reference@$digest" \
    > "$evidence/mirror-signature.json" 2> "$evidence/mirror-signature.log"
  jq -e --arg digest "$digest" 'length>0 and all(.[]; .critical.image["docker-manifest-digest"]==$digest)' \
    "$evidence/mirror-signature.json" >/dev/null
  note "Signed release digest verified and mirrored unchanged: $digest"
  python3 -B - "$address" "$owner/$name" "$digest" <<'PY' > "$evidence/unsigned-digest.txt"
import hashlib
import json
import secrets
import sys
import urllib.error
import urllib.parse
import urllib.request

address, repo, signed = sys.argv[1:]
base = f"http://{address}"
prefix = f"/v2/{repo}"
accept = ", ".join((
    "application/vnd.oci.image.manifest.v1+json",
    "application/vnd.oci.image.index.v1+json",
    "application/vnd.docker.distribution.manifest.v2+json",
    "application/vnd.docker.distribution.manifest.list.v2+json",
))
opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))

def request(path, method="GET", payload=None, content_type=None):
    url = urllib.parse.urljoin(base, path)
    if urllib.parse.urlsplit(url).netloc != address:
        raise RuntimeError("Upload URL escaped the lab registry")
    headers = {"Accept": accept}
    if content_type:
        headers["Content-Type"] = content_type
    with opener.open(urllib.request.Request(url, data=payload, headers=headers, method=method), timeout=10) as r:
        return r.headers, r.read()

def encode(value):
    return json.dumps(value, separators=(",", ":"), sort_keys=True).encode()

def digest(data):
    return "sha256:" + hashlib.sha256(data).hexdigest()

def manifest(ref):
    headers, body = request(f"{prefix}/manifests/{ref}")
    if digest(body) != ref:
        raise RuntimeError("Unexpected manifest digest")
    return headers.get_content_type(), json.loads(body)

media_type, image = manifest(signed)
if "manifests" in image:
    platforms = (x for x in image["manifests"] if x.get("platform", {}).get("os") == "linux"
                 and x["platform"].get("architecture") == "amd64")
    media_type, image = manifest(next(platforms)["digest"])
assert image["schemaVersion"] == 2 and image.get("layers")
_, config_bytes = request(f"{prefix}/blobs/{image['config']['digest']}")
assert digest(config_bytes) == image["config"]["digest"]
config = json.loads(config_bytes)
container = config.get("config") or {}
labels = container.get("Labels") or {}
labels["io.parcial3.unsigned-fixture"] = secrets.token_hex(16)
container["Labels"] = labels
config["config"] = container
payload = encode(config)
config_digest = digest(payload)
headers, _ = request(f"{prefix}/blobs/uploads/", "POST", b"")
location = urllib.parse.urlsplit(headers["Location"])
query = urllib.parse.parse_qsl(location.query) + [("digest", config_digest)]
upload = location._replace(query=urllib.parse.urlencode(query)).geturl()
request(upload, "PUT", payload, "application/octet-stream")
image["config"].update(digest=config_digest, size=len(payload))
encoded = encode(image)
unsigned = digest(encoded)
assert unsigned != signed
request(f"{prefix}/manifests/unsigned", "PUT", encoded, media_type)
manifest(unsigned)
try:
    request(f"{prefix}/manifests/{unsigned.replace(':', '-')}.sig", "HEAD")
except urllib.error.HTTPError as error:
    if error.code != 404:
        raise
else:
    raise RuntimeError("The unsigned fixture unexpectedly has a signature")
print(unsigned)
PY
}

render_policy() {
  python3 -B - "$policy" "$1" "$owner" "$repository" "$evidence" <<'PY'
import re
import sys
from pathlib import Path
original, registry, owner, repository, dest = sys.argv[1:]
dest = Path(dest)
text = Path(original).read_text()
host_regex = registry.replace(".", "[.]")
text = (text.replace("ghcr.io/EXAMPLE_REGISTRY_OWNER", f"{registry}/{owner}")
            .replace("ghcr[.]io/EXAMPLE_REGISTRY_OWNER", f"{host_regex}/{owner}")
            .replace("EXAMPLE_REPOSITORY", repository))
assert "EXAMPLE_" not in text
signature, source = text.split("\n---\n")
assert signature.count("failureAction: Enforce") == source.count("failureAction: Enforce") == 1
assert re.search(r"(?m)^  failurePolicy: Fail$", signature)
(dest / "signature-policy.yaml").write_text(signature + "\n")
(dest / "source-policy.yaml").write_text(source)
PY
}

admit() {
  local case_name="$1" image="$2"
  jq -cn --arg name "$case_name" --arg ns "$namespace" --arg image "$image" '
    {apiVersion:"v1",kind:"Pod",metadata:{name:$name,namespace:$ns,labels:{"app.kubernetes.io/name":"web"}},
      spec:{automountServiceAccountToken:false,restartPolicy:"Never",containers:[{name:"fixture",image:$image}]}}
  ' | k create --dry-run=server -f - -o json > "$evidence/$case_name.json" 2> "$evidence/$case_name.log"
}

run() {
  preflight || return 0
  trap finish EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM
  mkdir -p "$root/bin"
  export PATH="$root/bin:$PATH"
  curl -fsSL --max-time 45 https://github.com/k3d-io/k3d/releases/download/v5.8.3/k3d-linux-amd64 -o "$root/bin/k3d"
  printf '%s  %s\n' dbaa79a76ace7f4ca230a1ff41dc7d8a5036a8ad0309e9c54f9bf3836dbe853e "$root/bin/k3d" | sha256sum -c -
  chmod 700 "$root/bin/k3d"
  bash .github/scripts/install-tool.sh cosign "$root/bin"
  bash .github/scripts/install-tool.sh helm "$root/bin"
  helm pull kyverno --repo https://kyverno.github.io/kyverno/ --version 3.9.2 --destination "$root"
  printf '%s  %s\n' f6fe7184544d5e2ee33a77808c09e67aa603ce6560cc197038fde31d727c861e "$root/kyverno-3.9.2.tgz" | sha256sum -c -
  test ! -e "$KUBECONFIG"
  if k3d cluster list -o json | jq -e --arg n "$LAB_NAME" 'any(.[]; .name==$n)' >/dev/null; then
    note 'FAIL: lab name already exists'
    return 1
  fi
  touch "$root/cluster-attempted"
  timeout 160 k3d cluster create "$LAB_NAME" --servers 1 --agents 0 --servers-memory 2560m \
    --image rancher/k3s:v1.34.1-k3s1 --api-port 127.0.0.1:16443 \
    --k3s-arg '--disable=traefik,servicelb,metrics-server@server:*' \
    --kubeconfig-update-default=false --kubeconfig-switch-context=false --wait > "$evidence/cluster.log" 2>&1
  docker update --cpus 1.5 --memory-swap 2560m "k3d-$LAB_NAME-server-0" >> "$evidence/cluster.log"
  docker update --cpus .25 --memory 128m --memory-swap 128m "k3d-$LAB_NAME-serverlb" >> "$evidence/cluster.log"
  k3d kubeconfig get "$LAB_NAME" > "$KUBECONFIG"
  [[ $(k config view --minify -o 'jsonpath={.clusters[0].cluster.server}') == https://127.0.0.1:16443 ]]
  cat > "$root/zot-config.json" <<'JSON'
{"distSpecVersion":"1.1.1","storage":{"rootDirectory":"/tmp/zot"},"http":{"address":"0.0.0.0","port":"5000","compat":["docker2s2"]},"log":{"level":"error"}}
JSON
  # The container drops DAC_OVERRIDE and the runner owns this public config.
  chmod 0644 "$root/zot-config.json"
  touch "$root/registry-attempted"
  note 'Starting registry on the lab network with a runner-only loopback port'
  timeout 90 docker run -d --name "$registry" --network "k3d-$LAB_NAME" --cpus .25 \
    --publish 127.0.0.1::5000 \
    --memory 256m --memory-swap 256m --pids-limit 64 --cap-drop ALL --security-opt no-new-privileges \
    --tmpfs /tmp/zot:size=256m -v "$root/zot-config.json:/etc/zot/config.json:ro" \
    ghcr.io/project-zot/zot-linux-amd64@sha256:b68f727fe35c1eb45b2ae91519dfb0e33192d69b5104882c3e7809b7146c4a02 > "$evidence/registry-start.log" 2>&1
  ip=$(docker inspect "$registry" | jq -er --arg n "k3d-$LAB_NAME" '.[0].NetworkSettings.Networks[$n].IPAddress')
  [[ "$ip" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]
  address="$ip:5000"
  runner_address=$(docker port "$registry" 5000/tcp)
  [[ "$runner_address" =~ ^127[.]0[.]0[.]1:[0-9]+$ ]]
  for _ in $(seq 1 25); do
    if curl --noproxy '*' -fsS --max-time 2 "http://$runner_address/v2/" \
      >/dev/null 2>>"$evidence/registry-readiness.log"; then break; fi
    if [[ $(docker inspect --format '{{.State.Running}}' "$registry") != true ]]; then
      note 'FAIL: registry exited before it became ready'
      return 1
    fi
    sleep 1
  done
  curl --noproxy '*' -fsS --max-time 3 "http://$runner_address/v2/" \
    >/dev/null 2>>"$evidence/registry-readiness.log"
  reference="$address/$owner/$name"
  prepare_images "$runner_address" "$runner_address/$owner/$name"
  unsigned=$(cat "$evidence/unsigned-digest.txt")
  [[ "$unsigned" =~ ^sha256:[a-f0-9]{64}$ && "$unsigned" != "$digest" ]]
  note "Accessible unsigned fixture in the same repository: $reference@$unsigned"
  render_policy "$address"
  helm --kubeconfig "$KUBECONFIG" --kube-context "$context" upgrade --install kyverno "$root/kyverno-3.9.2.tgz" \
    --namespace kyverno --create-namespace --wait --timeout 140s \
    --set backgroundController.enabled=false --set cleanupController.enabled=false --set reportsController.enabled=false \
    --set admissionController.replicas=1 --set admissionController.container.extraArgs.allowInsecureRegistry=true \
    --set admissionController.container.resources.limits.cpu=500m --set admissionController.container.resources.limits.memory=512Mi \
    > "$evidence/kyverno-install.log" 2>&1
  k create namespace "$namespace"
  k apply -f "$evidence/source-policy.yaml"
  k wait clusterpolicy/parcial3-catalog-image-source --for=condition=Ready --timeout=55s --request-timeout=0
  admit unsigned-source-control "$reference@$unsigned"
  k apply -f "$evidence/signature-policy.yaml"
  k wait clusterpolicy/parcial3-verify-catalog-images --for=condition=Ready --timeout=55s --request-timeout=0
  k get clusterpolicy parcial3-verify-catalog-images parcial3-catalog-image-source -o json > "$evidence/active-policies.json"
  jq -e 'all(.items[]; any(.status.conditions[]; .type=="Ready" and .status=="True")) and
     any(.items[]; .metadata.name=="parcial3-verify-catalog-images" and
       .spec.rules[0].verifyImages[0].failureAction=="Enforce" and .spec.rules[0].verifyImages[0].required==true)' \
     "$evidence/active-policies.json" >/dev/null
  k get validatingwebhookconfigurations,mutatingwebhookconfigurations -l app.kubernetes.io/part-of=kyverno -o name > "$evidence/webhooks.txt"
  admit signed "$reference@$digest"
  jq -e --arg image "$reference@$digest" '.spec.containers[0].image==$image' "$evidence/signed.json" >/dev/null
  if admit unsigned "$reference@$unsigned"; then
    note 'FAIL: signature Enforce accepted the unsigned fixture'
    return 1
  fi
  grep -F 'verify-signed-catalog' "$evidence/unsigned.log"
  grep -Eiq 'no (matching |valid )?(signatures?|attestations?|bundles?) (found|are found)|no matching signatures|no signature verified' "$evidence/unsigned.log"
  grep -F "$unsigned" "$evidence/unsigned.log"
  k -n "$namespace" get pods -o json | jq -e '.items | length==0' >/dev/null
  note 'PASS: source rule accepted unsigned fixture; signature Enforce admitted the signed digest and rejected the unsigned digest; no Pods persisted'
}

case "${1:-}" in
  run) run ;;
  cleanup) cleanup ;;
  *) exit 2 ;;
esac
