#!/usr/bin/env bash
set -euo pipefail
umask 077
[[ "${GITHUB_ACTIONS:-}" == true && "${RUNNER_ENVIRONMENT:-}" == github-hosted ]]
root="${RUNNER_TEMP:?}/parcial3-vm-ha"
mkdir -p "$root/evidence"
evidence="$root/evidence"
bridge=p3ha0
subnet=192.168.241
image=ubuntu-24.04-minimal-cloudimg-amd64.img
image_url=https://cloud-images.ubuntu.com/minimal/releases/noble/release-20261124
etcd_url=https://github.com/etcd-io/etcd/releases/download/v3.5.21
k3s_url=https://github.com/k3s-io/k3s/releases/download/v1.32.13%2Bk3s1
# Full KVM guests were denied on GitHub-hosted runners despite a successful probe.
accel=tcg
cpu=max
printf 'sha=%s run=%s acceleration=%s\n' "$GITHUB_SHA" "$GITHUB_RUN_ID" "$accel" > "$evidence/preflight.txt"
ssh-keygen -q -t ed25519 -N '' -f "$root/key"
ssh_opts=(-o BatchMode=yes -o ConnectTimeout=10 -o StrictHostKeyChecking=accept-new
  -o "UserKnownHostsFile=$root/known-hosts" -i "$root/key")

cleanup() {
  for i in 1 2 3; do
    if [[ -s "$root/vm-$i.pid" ]]; then kill "$(cat "$root/vm-$i.pid")" 2>/dev/null || true; fi
    sudo ip link delete "p3tap$i" 2>/dev/null || true
  done
  sudo ip link delete "$bridge" 2>/dev/null || true
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

download() { curl -fsSL --retry 2 --max-time 150 "$1" -o "$2"; }
download "$image_url/$image" "$root/$image"
download "$image_url/SHA256SUMS" "$root/ubuntu-sha256"
(cd "$root" && awk -v name="$image" '$2==name || $2=="*"name' ubuntu-sha256 | sha256sum -c -)
download "$k3s_url/k3s" "$root/k3s"
download "$k3s_url/sha256sum-amd64.txt" "$root/k3s-sha256"
(cd "$root" && awk '$2=="k3s" || $2=="*k3s"' k3s-sha256 | sha256sum -c -)
download "$etcd_url/etcd-v3.5.21-linux-amd64.tar.gz" "$root/etcd.tar.gz"
printf '%s  %s\n' adddda4b06718e68671ffabff2f8cee48488ba61ad82900e639d108f2148501c "$root/etcd.tar.gz" | sha256sum -c -
tar -xzf "$root/etcd.tar.gz" -C "$root" --strip-components=1 etcd-v3.5.21-linux-amd64/etcdctl

sudo ip link add "$bridge" type bridge
sudo ip addr add "$subnet.1/24" dev "$bridge"
sudo ip link set "$bridge" up

guest_ip() { printf '%s.%s' "$subnet" "$((10+$1))"; }
guest() {
  local id=$1; shift
  timeout 20 ssh "${ssh_opts[@]}" "ubuntu@$(guest_ip "$id")" "$@"
}
start() {
  local i=$1 mac="52:54:00:33:00:0$1"
  qemu-system-x86_64 -machine "q35,accel=$accel" -cpu "$cpu" -smp 1 -m 1792 \
    -name "parcial3-ha-$i" -daemonize -display none -pidfile "$root/vm-$i.pid" \
    -serial "file:$evidence/vm-$i-console.log" \
    -drive "file=$root/vm-$i.qcow2,if=virtio,format=qcow2" \
    -drive "file=$root/vm-$i-seed.img,if=virtio,format=raw,readonly=on" \
    -netdev "tap,id=eth,ifname=p3tap$i,script=no,downscript=no" \
    -device "virtio-net-pci,netdev=eth,mac=$mac"
}
await() {
  local deadline=$((SECONDS + $1)); shift
  while (( SECONDS < deadline )); do
    if "$@"; then return; fi
    sleep 3
  done
  printf 'Tiempo agotado en %s\n' "$1" >&2
  return 1
}
for i in 1 2 3; do
  sudo ip tuntap add "p3tap$i" mode tap user "$USER"
  sudo ip link set "p3tap$i" master "$bridge"
  sudo ip link set "p3tap$i" up
  qemu-img create -q -f qcow2 -F qcow2 -b "$root/$image" "$root/vm-$i.qcow2" 5G
  cat > "$root/user-data" <<YAML
#cloud-config
ssh_pwauth: false
bootcmd:
- [systemctl, mask, --runtime, pollinate.service, snapd.service, snapd.socket, snapd.seeded.service]
ssh_authorized_keys:
- $(cat "$root/key.pub")
YAML
  printf 'instance-id: parcial3-ha-%s\nlocal-hostname: parcial3-ha-%s\n' "$i" "$i" > "$root/meta-data"
  cat > "$root/network-data" <<YAML
version: 2
ethernets:
  local:
    match:
      macaddress: '52:54:00:33:00:0$i'
    addresses: [$(guest_ip "$i")/24]
    routes:
    - to: default
      via: $subnet.1
YAML
  cloud-localds --network-config="$root/network-data" "$root/vm-$i-seed.img" "$root/user-data" "$root/meta-data"
done

token=$(openssl rand -hex 24)
for i in 1 2 3; do
  printf 'Iniciando VM %s con los miembros anteriores ya aprovisionados\n' "$i" | tee -a "$evidence/vm-progress.txt"
  start "$i"
  await 275 guest "$i" true
  printf 'SSH disponible en VM %s\n' "$i" | tee -a "$evidence/vm-progress.txt"
  timeout 100 scp "${ssh_opts[@]}" "$root/k3s" "$root/etcdctl" "ubuntu@$(guest_ip "$i"):/tmp/"
  guest "$i" 'sudo install -m 755 /tmp/k3s /tmp/etcdctl /usr/local/bin; sudo mkdir -p /etc/rancher/k3s'
  {
    printf 'token: "%s"\nnode-ip: "%s"\ntls-san: ["%s"]\n' "$token" "$(guest_ip "$i")" "$(guest_ip "$i")"
    if [[ "$i" == 1 ]]; then printf 'cluster-init: true\n'; else printf 'server: "https://%s:6443"\n' "$(guest_ip 1)"; fi
    # El ensayo cubre el plano de control. Flannel provocó el cierre de K3s
    # en la segunda VM emulada al vencer su lease durante el arranque.
    printf '%s\n' 'disable-agent: true' 'egress-selector-mode: cluster' \
      'disable: [traefik, servicelb, metrics-server, local-storage, coredns]' 'write-kubeconfig-mode: "0600"'
  } | guest "$i" 'sudo install -m 600 /dev/stdin /etc/rancher/k3s/config.yaml'
  guest "$i" 'sudo tee /etc/systemd/system/k3s.service >/dev/null; sudo systemctl enable --now k3s.service' <<'UNIT'
[Unit]
After=network-online.target
[Service]
ExecStart=/usr/local/bin/k3s server
Restart=on-failure
StandardOutput=journal+console
StandardError=journal+console
Delegate=yes
KillMode=process
[Install]
WantedBy=multi-user.target
UNIT
  await 220 guest "$i" 'sudo k3s kubectl --request-timeout=8s get --raw=/readyz'
  printf 'K3s disponible en VM %s\n' "$i" | tee -a "$evidence/vm-progress.txt"
  guest "$i" 'cat /proc/sys/kernel/random/boot_id; cat /etc/hostname; systemd-detect-virt' > "$evidence/identity-$i.txt"
done
[[ $(awk 'FNR==1 {print}' "$evidence"/identity-*.txt | sort -u | wc -l) == 3 ]]
for i in 1 2 3; do grep -Ex 'kvm|qemu' "$evidence/identity-$i.txt"; done

kube() {
  local i=$1; shift
  kubectl --kubeconfig "$root/kube-$i.yaml" --request-timeout=8s "$@"
}
for i in 1 2 3; do
  guest "$i" 'sudo cat /etc/rancher/k3s/k3s.yaml' |
    sed "s/127.0.0.1:6443/$(guest_ip "$i"):6443/" > "$root/kube-$i.yaml"
done
for i in 1 2 3; do
  kube "$i" get --raw=/readyz > "$evidence/api-readiness-before-$i.txt"
done
etcd() {
  local i=$1; shift
  local tls=/var/lib/rancher/k3s/server/tls/etcd
  guest "$i" sudo etcdctl --endpoints=https://127.0.0.1:2379 --dial-timeout=4s --command-timeout=6s \
    "--cacert=$tls/server-ca.crt" "--cert=$tls/client.crt" "--key=$tls/client.key" "$@"
}
for i in 1 2 3; do etcd "$i" endpoint status -w json > "$evidence/etcd-before-$i.json"; done
etcd 1 member list -w json > "$evidence/etcd-members-before.json"
leader=$(python3 - "$evidence" <<'PY'
import json
from pathlib import Path
import sys
root = Path(sys.argv[1])
records = {i: json.loads((root / f"etcd-before-{i}.json").read_text())[0]["Status"] for i in (1,2,3)}
members = json.loads((root / "etcd-members-before.json").read_text())["members"]
assert len(members) == 3 and all(not m.get("isLearner") for m in members)
assert len({r["leader"] for r in records.values()}) == 1
print(next(i for i,r in records.items() if r["leader"] == r["header"]["member_id"]))
PY
)
survivor=1
if [[ "$leader" == 1 ]]; then survivor=2; fi
kube "$survivor" create namespace parcial3-quorum
kube "$survivor" -n parcial3-quorum create configmap evidence --from-literal=before=present
kill "$(cat "$root/vm-$leader.pid")"
await 30 bash -c '! kill -0 "$1" 2>/dev/null' sh "$(cat "$root/vm-$leader.pid")"
printf 'vm_interrumpida=%s api_superviviente=%s\n' "$leader" "$survivor" > "$evidence/failure.txt"
patch_during() { kube "$survivor" -n parcial3-quorum patch configmap evidence --type merge -p '{"data":{"during":"present"}}'; }
await 90 patch_during
kube "$survivor" -n parcial3-quorum get configmap evidence -o json > "$evidence/api-during.json"
etcd "$survivor" endpoint status -w json > "$evidence/etcd-during.json"
start "$leader"
await 300 guest "$leader" true
await 180 kube "$leader" get --raw=/readyz
for i in 1 2 3; do
  await 90 kube "$i" get --raw=/readyz > "$evidence/api-readiness-after-$i.txt"
done
kube "$leader" -n parcial3-quorum get configmap evidence -o json | tee "$evidence/api-after.json" |
  jq -e '.data.before=="present" and .data.during=="present"'
etcd "$leader" member list -w json > "$evidence/etcd-members-after.json"
etcd "$leader" endpoint status -w json > "$evidence/etcd-after.json"
python3 - "$evidence" <<'PY'
import json
from pathlib import Path
import sys
root = Path(sys.argv[1])
def read(name):
    return json.loads((root / name).read_text())
before, after = [read(f"etcd-members-{phase}.json") for phase in ("before","after")]
assert before["header"]["cluster_id"] == after["header"]["cluster_id"]
assert sorted(m["ID"] for m in before["members"]) == sorted(m["ID"] for m in after["members"])
during = read("etcd-during.json")[0]["Status"]
original = read("etcd-before-1.json")[0]["Status"]
assert during["leader"] and during["leader"] != original["leader"]
PY
kube "$survivor" get nodes -o wide > "$evidence/nodes-after.txt"
printf '%s\n' 'PASS: tres VM, quórum durante la pérdida del líder y persistencia tras su retorno' | tee "$evidence/result.txt"
