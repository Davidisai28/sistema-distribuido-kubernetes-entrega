#!/usr/bin/env bash
set -euo pipefail

release_dir=${1:?release report directory required}
overlay=${2:?overlay directory required}
owner=${3:?registry owner required}
revision=${4:?source revision required}
owner=${owner,,}
[[ $owner =~ ^[a-z0-9-]+$ && $revision =~ ^[a-f0-9]{40}$ ]]
images=()
for component in api web worker; do
  name="parcial3-catalog-$component"
  remote="ghcr.io/$owner/$name"
  digest=$(jq -er --arg name "$name" --arg remote "$remote" --arg revision "$revision" '
    select(.revision == $revision and .kustomizeImage.name == $name and .kustomizeImage.newName == $remote)
    | select(.reference == ($remote + "@" + .kustomizeImage.digest))
    | .kustomizeImage.digest | select(test("^sha256:[a-f0-9]{64}$"))
  ' "$release_dir/$component/release.json")
  images+=("$name=$remote@$digest")
done

cd -- "$overlay"
kustomize edit set image "${images[@]}"
