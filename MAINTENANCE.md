# SIGHUP Distribution UI Maintenance Guide

This document is for the SIGHUP Distribution UI maintainers. Here you will find instructions on how to release a new version of the UI image.

## Releasing a new version

Releases are fully automated by the Drone pipelines in [`.drone.yml`](.drone.yml) and are triggered by pushing a version tag.

1. Be sure that the current state of the `main` branch is ready to be released.
2. Write the release notes in `docs/releases/vX.Y.Z.md` (for example `docs/releases/v1.2.3.md`) and merge them into `main`. The release candidates use the same file: `v1.2.3-rc.1` takes its notes from `docs/releases/v1.2.3.md`. They are required: a tag without them fails in the `lint` pipeline, before any image is pushed.
3. Tag `main` and push the tag:
   ```bash
   git tag v1.2.3
   git push origin v1.2.3
   ```

Tags must match `vX.Y.Z` (stable) or `vX.Y.Z-rc.N` (release candidate).

## What the pipeline does on a tag

Besides the `lint` and `image` pipelines that run on every push (see [`docs/CONTRIBUTING.md`](docs/CONTRIBUTING.md#ci-checks)), a tag also:

1. **Checks the release notes** (`lint` pipeline): `docs/releases/vX.Y.Z.md` must exist (`fury-release-notes-plugin`).
2. **Builds & pushes the image** (`mise run image-push`): assembles the Headlamp image with all plugins for `linux/amd64` and `linux/arm64` in a single multi-arch build and pushes it to `<REGISTRY>/fury/sd-ui`, where `REGISTRY` is the Drone secret (`registry.sighup.io`). CVE scanning and patching happen downstream in [container-image-sync](https://github.com/sighupio/container-image-sync), which publishes `registry.sighup.io/fury-secured/sd-ui`.
3. **Creates the GitHub Release** (`release` pipeline): created from the tag.

| You push        | Image tags                           | GitHub Release                          |
| --------------- | ------------------------------------ | --------------------------------------- |
| `v1.2.3`        | `v1.2.3`, `latest`, `<sha>`          | **Release v1.2.3**                      |
| `v1.2.3-rc.1`   | `v1.2.3-rc.1`, `<sha>` (no `latest`) | **Preview v1.2.3-rc.1** (pre-release)   |

Release notes: `docs/releases/vX.Y.Z.md` is the release body, as it is, for the release and its release candidates (`fury-release-notes-plugin`, as in the other SIGHUP repositories).

The pipelines need these Drone repository secrets:

- `REGISTRY`: the target registry host, `registry.sighup.io`. The image is pushed to `<REGISTRY>/fury/sd-ui`.
- `REGISTRY_USERNAME` and `REGISTRY_PASSWORD`: an account with push on `fury/sd-ui` in that registry.
- `GITHUB_TOKEN`: GitHub Release.

## Bumping Headlamp

Change `HEADLAMP_VERSION` in the `[env]` of `mise.toml`, nothing else: the `Dockerfile` base image tag (`image-build` and `image-push`, which Drone runs, Tilt, `onprem:image`) and the `desktop-build` tag are read from it. The tag must exist both as `registry.sighup.io/fury/headlamp:<version>` and in [kubernetes-sigs/headlamp](https://github.com/kubernetes-sigs/headlamp/tags).

## Bumping the cert-manager plugin

Change `CERT_MANAGER_PLUGIN_VERSION` and `CERT_MANAGER_PLUGIN_SHA256` together in the `[env]` of `mise.toml`: the image builds and `desktop-build` read them from there. The SHA-256 is the one of the release archive:

```bash
curl -fsSL "https://github.com/headlamp-k8s/plugins/releases/download/cert-manager-<version>/headlamp-k8s-cert-manager-<version>.tar.gz" | sha256sum
```

## Quick rules of thumb

- **Tag `vX.Y.Z-rc.N`**: an image and a pre-release "Preview" for testing. Does **not** move `latest`.
- **Tag `vX.Y.Z`**: a stable release; moves the `latest` image tag and publishes a GitHub Release.
