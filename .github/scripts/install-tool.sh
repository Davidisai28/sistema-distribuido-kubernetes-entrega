#!/usr/bin/env bash
set -euo pipefail

tool=${1:?Indica la herramienta}
destination=${2:?Indica el directorio de destino}
case "$tool" in
  actionlint)
    url=https://github.com/rhysd/actionlint/releases/download/v1.7.11/actionlint_1.7.11_linux_amd64.tar.gz
    checksum=900919a84f2229bac68ca9cd4103ea297abc35e9689ebb842c6e34a3d1b01b0a
    ;;
  kustomize)
    url=https://github.com/kubernetes-sigs/kustomize/releases/download/kustomize%2Fv5.7.1/kustomize_v5.7.1_linux_amd64.tar.gz
    checksum=ea375e7372f9aa029129d4b2d16c66b7750b7f1213c4f66f910d981c895818d8
    ;;
  kubeconform)
    url=https://github.com/yannh/kubeconform/releases/download/v0.6.7/kubeconform-linux-amd64.tar.gz
    checksum=95f14e87aa28c09d5941f11bd024c1d02fdc0303ccaa23f61cef67bc92619d73
    ;;
  helm)
    url=https://get.helm.sh/helm-v3.19.0-linux-amd64.tar.gz
    checksum=a7f81ce08007091b86d8bd696eb4d86b8d0f2e1b9f6c714be62f82f96a594496
    ;;
  trivy)
    url=https://github.com/aquasecurity/trivy/releases/download/v0.76.2/trivy_0.76.2_Linux-64bit.tar.gz
    checksum=bc0fc726e017b8927a62b2d3531d7a84ee01769daf5c99ed866dced54089fdbf
    ;;
  sops)
    url=https://github.com/getsops/sops/releases/download/v3.10.2/sops-v3.10.2.linux.amd64
    checksum=79b0f844237bd4b0446e4dc884dbc1765fc7dedc3968f743d5949c6f2e701739
    ;;
  cosign)
    url=https://github.com/sigstore/cosign/releases/download/v3.0.5/cosign-linux-amd64
    checksum=db15cc99e6e4837daabab023742aaddc3841ce57f193d11b7c3e06c8003642b2
    ;;
  *)
    printf 'Herramienta desconocida: %s\n' "$tool" >&2
    exit 1
    ;;
esac

mkdir -p "$destination"
download="$destination/$tool.download"
curl --fail --silent --show-error --location --retry 3 --max-time 180 "$url" -o "$download"
printf '%s  %s\n' "$checksum" "$download" | sha256sum --check --status
if [[ $tool == cosign || $tool == sops ]]; then
  install -m 0755 "$download" "$destination/$tool"
elif [[ $tool == helm ]]; then
  tar -xzf "$download" -C "$destination" --strip-components=1 linux-amd64/helm
else
  tar -xzf "$download" -C "$destination" "$tool"
fi
