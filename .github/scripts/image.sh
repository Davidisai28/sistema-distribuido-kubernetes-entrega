#!/usr/bin/env bash
set -euo pipefail

component=${1:?Indica web, api o worker}
output=${2:?Indica el directorio de reportes}
owner=${CI_IMAGE_OWNER:-${GITHUB_REPOSITORY_OWNER:-parcial3-local}}
owner=${owner,,}
revision=$(git rev-parse HEAD)
if [[ ! $owner =~ ^[a-z0-9][a-z0-9-]*$ ]]; then
  printf 'Nombre de propietario GHCR inválido: %s\n' "$owner" >&2
  exit 1
fi

target=()
case "$component" in
  web) context=web ;;
  api|worker)
    context=application
    target=(--target "$component")
    ;;
  *) printf 'Componente desconocido: %s\n' "$component" >&2; exit 1 ;;
esac

name="parcial3-catalog-$component"
repository="ghcr.io/$owner/$name"
tag="sha-$revision"
image="$repository:$tag"
source_url="${GITHUB_SERVER_URL:-https://github.com}/${GITHUB_REPOSITORY:-$owner/parcial3-kubernetes}"

mkdir -p "$output"
docker build --pull --platform linux/amd64 --tag "$image" "${target[@]}" \
  --label "org.opencontainers.image.source=$source_url" \
  --label "org.opencontainers.image.revision=$revision" "$context"

docker image inspect --format '{{.Id}}' "$image" > "$output/image-id.txt"
jq -n --arg name "$name" --arg repository "$repository" --arg tag "$tag" --arg revision "$revision" \
  '{image: ($repository + ":" + $tag), revision: $revision, platform: "linux/amd64",
    kustomizeImage: {name: $name, newName: $repository, newTag: $tag}}' > "$output/image.json"

trivy image --image-src docker --parallel 2 --no-progress \
  --format cyclonedx --output "$output/sbom.cdx.json" "$image"
trivy image --image-src docker --parallel 2 --no-progress --scanners vuln \
  --format json --output "$output/vulnerabilities.json" "$image"
trivy image --image-src docker --parallel 2 --no-progress --scanners vuln \
  --severity HIGH,CRITICAL --ignore-unfixed --exit-code 1 "$image"
trivy image --image-src docker --parallel 2 --no-progress --scanners secret \
  --exit-code 1 "$image"
