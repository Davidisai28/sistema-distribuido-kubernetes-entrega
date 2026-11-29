#!/usr/bin/env bash
set -euo pipefail

for directory in application web clusters observability security .github; do
  trivy fs --scanners secret --exit-code 1 --no-progress --parallel 2 \
    --skip-dirs node_modules --skip-dirs dist "$directory"
done
