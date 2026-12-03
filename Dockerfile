# syntax=docker/dockerfile:1

# Where the SD plugin bundles come from:
#   build (default) - compiled from plugins/*/src here, from the lockfiles: CI and releases
#   local           - the plugins/*/dist/main.js already built on the host (`npm run build`):
#                     the fast inner loop of Tilt and the OnPremises dev environment
ARG PLUGINS_SOURCE=build

# Headlamp base image tag. No default: the single source of truth is HEADLAMP_VERSION in the
# [env] of mise.toml, passed by `mise run image-build`, Tilt, the OnPremises image and CI.
ARG HEADLAMP_VERSION

# Download official Headlamp plugins from GitHub Releases. Version and archive SHA-256: no
# default, CERT_MANAGER_PLUGIN_* in the [env] of mise.toml (also bundled in the Desktop app).
FROM --platform=$BUILDPLATFORM alpine:3.21 AS plugins-downloader
ARG CERT_MANAGER_PLUGIN_VERSION
ARG CERT_MANAGER_PLUGIN_SHA256
RUN apk add --no-cache wget
RUN set -eu; \
    version="${CERT_MANAGER_PLUGIN_VERSION:?build-arg-required}"; \
    wget -qO /tmp/cert-manager.tar.gz \
      "https://github.com/headlamp-k8s/plugins/releases/download/cert-manager-$version/headlamp-k8s-cert-manager-$version.tar.gz"; \
    echo "${CERT_MANAGER_PLUGIN_SHA256:?build-arg-required}  /tmp/cert-manager.tar.gz" | sha256sum -c -; \
    mkdir -p /plugins; \
    tar xzf /tmp/cert-manager.tar.gz -C /plugins/; \
    rm /tmp/cert-manager.tar.gz

# The bundles are plain JavaScript, so both plugin stages run on the build platform
# (no QEMU) and every target platform reuses the same /out/<plugin>/{main.js,package.json}.
# Node version: keep in sync with mise.toml (also used by the Drone pipeline)
FROM --platform=$BUILDPLATFORM node:22.17.0-alpine AS plugins-build
WORKDIR /src
COPY plugins/ plugins/
RUN --mount=type=cache,target=/root/.npm \
    set -eu; \
    for dir in plugins/sd-*/; do \
      name=$(basename "$dir"); \
      echo "=== Building $name"; \
      (cd "$dir" && npm ci --no-audit --no-fund && npm run build); \
      mkdir -p "/out/$name"; \
      cp "$dir/dist/main.js" "$dir/package.json" "/out/$name/"; \
    done

FROM --platform=$BUILDPLATFORM alpine:3.21 AS plugins-local
WORKDIR /src
COPY plugins/ plugins/
RUN set -eu; \
    for dir in plugins/sd-*/; do \
      name=$(basename "$dir"); \
      if [ ! -f "$dir/dist/main.js" ]; then \
        echo "$name: dist/main.js missing, run 'mise run plugins-build' first" >&2; exit 1; \
      fi; \
      mkdir -p "/out/$name"; \
      cp "$dir/dist/main.js" "$dir/package.json" "/out/$name/"; \
    done

FROM plugins-${PLUGINS_SOURCE} AS plugins

FROM registry.sighup.io/fury/headlamp:${HEADLAMP_VERSION:?build-arg-required}

# Official plugins (from downloader stage)
COPY --from=plugins-downloader /plugins/cert-manager/ /headlamp/plugins/cert-manager/

# Theme plugin: third-party, vendored pre-built (flat structure, no sources here)
COPY plugins/headlamp-reevo-theme/main.js plugins/headlamp-reevo-theme/package.json /headlamp/plugins/headlamp-reevo-theme/

# SD plugins: every plugins/sd-* directory, no per-plugin list to keep in sync
COPY --from=plugins /out/ /headlamp/plugins/
