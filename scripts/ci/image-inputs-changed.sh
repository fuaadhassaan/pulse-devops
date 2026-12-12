#!/usr/bin/env bash
#
# image-inputs-changed.sh BASE_REF [HEAD_REF]
#
# Exit 0 if anything that ends up in the container image differs between the
# two git refs, exit 1 if not. "In the image" means app/src, the Dockerfile,
# .dockerignore and the *production* dependency tree in app/package-lock.json
# (plus the app version). Dev-only dependency updates (ESLint, test tools) do
# not change the image, so they need neither a version bump nor a release.
#
# Used by ci.yml (version-bump check) and release.yml (skip no-op releases).
set -euo pipefail

base="${1:?usage: image-inputs-changed.sh BASE_REF [HEAD_REF]}"
head="${2:-HEAD}"

# Production packages from a package-lock.json: {"path": "version", ...}
prod_tree() {
  jq -S '[.packages | to_entries[] | select(.value.dev != true) | {(.key): .value.version}] | add'
}

if ! git cat-file -e "${base}^{commit}" 2>/dev/null; then
  echo "base ${base} not found: treating the image as changed"
  exit 0
fi

if ! git diff --quiet "${base}" "${head}" -- app/src Dockerfile .dockerignore; then
  echo "image inputs changed: source or Dockerfile"
  exit 0
fi

old_tree="$(git show "${base}:app/package-lock.json" 2>/dev/null | prod_tree || echo null)"
new_tree="$(git show "${head}:app/package-lock.json" | prod_tree)"
if [[ "${old_tree}" != "${new_tree}" ]]; then
  echo "image inputs changed: production dependencies or app version"
  exit 0
fi

echo "image inputs unchanged (dev-only or non-app changes)"
exit 1
