#!/usr/bin/env bash
# Copyright (c) 2017-present SIGHUP s.r.l All rights reserved.
# Use of this source code is governed by a BSD-style
# license that can be found in the LICENSE file.

# Build the multi-arch sd-ui image with docker buildx; push it only with PUSH=true.
#   REGISTRY   registry host           (default registry.sighup.io; required with PUSH=true)
#              the image is <REGISTRY>/fury/sd-ui
#   PLATFORMS  target platforms        (default linux/amd64,linux/arm64)
#   TAG        git tag being released  (default empty: a branch build)
#   SHA        commit of the build     (default git rev-parse HEAD)
#   PUSH       true to push            (default false; requires TAG and a registry login)
#   HEADLAMP_VERSION  Headlamp base image tag (required: the [env] of mise.toml, set by `mise run`)
#   CERT_MANAGER_PLUGIN_VERSION, CERT_MANAGER_PLUGIN_SHA256
#                     cert-manager plugin and its archive SHA-256 (required: the [env] of mise.toml)
#
# Without PUSH, a single-platform build (e.g. PLATFORMS=linux/arm64) is loaded into the local
# Docker; a multi-platform one only checks that the image builds.
#
# No QEMU needed: the Dockerfile compiles the plugins on $BUILDPLATFORM and the
# per-platform final stage only COPYs onto the Headlamp base image.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"

# A push goes only to an explicit REGISTRY (the REGISTRY secret in CI), never to the default.
[ "${PUSH:-false}" != "true" ] || [ -n "${REGISTRY:-}" ] || {
  echo "PUSH=true requires REGISTRY: the target registry host" >&2
  exit 1
}
IMAGE="${REGISTRY:-registry.sighup.io}/fury/sd-ui"
PLATFORMS="${PLATFORMS:-linux/amd64,linux/arm64}"
TAG="${TAG:-}"
SHA="${SHA:-$(git -C "$PROJECT_DIR" rev-parse HEAD)}"
PUSH="${PUSH:-false}"
HEADLAMP_VERSION="${HEADLAMP_VERSION:-}"

for var in HEADLAMP_VERSION CERT_MANAGER_PLUGIN_VERSION CERT_MANAGER_PLUGIN_SHA256; do
  if [ -z "${!var:-}" ]; then
    echo "$var not set: run through \`mise run image-build\` (the [env] of mise.toml)" >&2
    exit 1
  fi
done
if [ "$PUSH" = "true" ] && [ -z "$TAG" ]; then
  echo "PUSH=true requires TAG: only version tags are published" >&2
  exit 1
fi

args=(
  --platform "$PLATFORMS"
  --pull
  --build-arg "HEADLAMP_VERSION=$HEADLAMP_VERSION"
  --build-arg "CERT_MANAGER_PLUGIN_VERSION=$CERT_MANAGER_PLUGIN_VERSION"
  --build-arg "CERT_MANAGER_PLUGIN_SHA256=$CERT_MANAGER_PLUGIN_SHA256"
  --label "org.opencontainers.image.source=https://github.com/sighupio/sd-ui"
  --label "org.opencontainers.image.revision=$SHA"
)
[ -z "$TAG" ] || args+=(--label "org.opencontainers.image.version=$TAG")
while read -r ref; do
  args+=(--tag "$ref")
done < <("$SCRIPT_DIR/image-tags.sh" "$IMAGE" "$SHA" "$TAG")
if [ "$PUSH" = "true" ]; then
  args+=(--push)
elif [[ "$PLATFORMS" != *,* ]]; then
  args+=(--load)
fi

# A multi-platform build needs the docker-container driver. Use a throwaway builder, unique
# per run: several pipelines can share the same Docker daemon.
builder="sd-ui-${DRONE_BUILD_NUMBER:-local}-$$"
docker buildx create --name "$builder" --driver docker-container >/dev/null
trap 'docker buildx rm --force "$builder" >/dev/null 2>&1 || true' EXIT

echo "Building $IMAGE for $PLATFORMS on Headlamp $HEADLAMP_VERSION (push: $PUSH)"
docker buildx build --builder "$builder" "${args[@]}" "$PROJECT_DIR"
