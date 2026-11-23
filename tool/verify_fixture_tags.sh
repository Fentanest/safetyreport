#!/usr/bin/env bash
set -euo pipefail

# P2StartupObservationTest reads the original v2.7.5 sources with git show.
fixture_tags=(v2.7.5)
refs=()
for tag in "${fixture_tags[@]}"; do
  ref="refs/tags/$tag"
  refs+=("$ref:$ref")
done
git fetch --depth=1 --no-tags origin "${refs[@]}"
