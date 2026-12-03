#!/usr/bin/env bash
# Copyright (c) 2017-present SIGHUP s.r.l All rights reserved.
# Use of this source code is governed by a BSD-style
# license that can be found in the LICENSE file.

# Build the Headlamp desktop app for Linux, Windows and macOS, with the plugins of the image:
# the SD plugins, headlamp-reevo-theme and the upstream cert-manager plugin.
#   DESKTOP_PLATFORMS  platforms to build, space separated  (default "linux win mac")
#   TAG                version in the file names            (default git describe of HEAD)
#   HEADLAMP_VERSION   Headlamp tag the app is built from (required: the [env] of mise.toml,
#                      set by `mise run`)
#   CERT_MANAGER_PLUGIN_VERSION, CERT_MANAGER_PLUGIN_SHA256
#                      cert-manager plugin and its archive SHA-256 (required: the [env] of mise.toml)
#
# Output, in .build/desktop/:
#   linux  sd-ui-desktop-<TAG>-linux-{x64,arm64}.{AppImage,tar.gz}, sd-ui-desktop-<TAG>-linux-x64.deb
#   win    sd-ui-desktop-<TAG>-win-x64.zip (the app inside a folder of the same name)
#   mac    sd-ui-desktop-<TAG>-mac-{x64,arm64}.zip
# Everything is cross-built on Linux x86_64 and unsigned: no dmg (it needs macOS), no Windows
# installer (it needs wine) and no code signing.
#
# Needs Go, Node.js, make and, for Windows, 7-Zip (7zz), and the plugins built
# (`mise run plugins-build`, a dependency of `desktop-build`). Headlamp is cloned into
# .build/headlamp-desktop/.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
HEADLAMP_DIR="$PROJECT_DIR/.build/headlamp-desktop"
OUTPUT_DIR="$PROJECT_DIR/.build/desktop"
MANIFEST="$PROJECT_DIR/.build/sd-ui-build-manifest.json"
DESKTOP_PLATFORMS="${DESKTOP_PLATFORMS:-linux win mac}"
TAG="${TAG:-$(git -C "$PROJECT_DIR" describe --tags --always --dirty)}"

for var in HEADLAMP_VERSION CERT_MANAGER_PLUGIN_VERSION CERT_MANAGER_PLUGIN_SHA256; do
  if [ -z "${!var:-}" ]; then
    echo "$var not set: run through \`mise run desktop-build\` (the [env] of mise.toml)" >&2
    exit 1
  fi
done
if [ -z "$TAG" ]; then
  echo "TAG is empty and git describe found no commit" >&2
  exit 1
fi

# The files each platform must produce, as named in .build/desktop/
builder_args=()
expected=()
for platform in $DESKTOP_PLATFORMS; do
  case "$platform" in
    linux) expected+=(linux-x64.AppImage linux-arm64.AppImage linux-x64.tar.gz linux-arm64.tar.gz linux-x64.deb) ;;
    win) expected+=(win-x64.zip) ;;
    mac) expected+=(mac-x64.zip mac-arm64.zip) ;;
    *)
      echo "unknown platform in DESKTOP_PLATFORMS: $platform (linux, win, mac)" >&2
      exit 1
      ;;
  esac
  builder_args+=("--$platform")
done
if [ ${#builder_args[@]} -eq 0 ]; then
  echo "DESKTOP_PLATFORMS is empty (linux, win, mac)" >&2
  exit 1
fi
if [[ " ${builder_args[*]} " == *" --win "* ]] && ! command -v 7zz >/dev/null; then
  echo "7zz not found: the Windows package needs 7-Zip (7zip in mise.toml)" >&2
  exit 1
fi

# A clone of another Headlamp version (HEADLAMP_VERSION bumped since the last build): re-clone
if [ -d "$HEADLAMP_DIR" ] && [ "$(git -C "$HEADLAMP_DIR" describe --tags --exact-match 2>/dev/null)" != "$HEADLAMP_VERSION" ]; then
  echo "=== $HEADLAMP_DIR is not Headlamp $HEADLAMP_VERSION, removing it ==="
  rm -rf "$HEADLAMP_DIR"
fi

if [ ! -d "$HEADLAMP_DIR" ]; then
  echo "=== Cloning Headlamp $HEADLAMP_VERSION ==="
  mkdir -p "$(dirname "$HEADLAMP_DIR")"
  git clone --depth 1 --branch "$HEADLAMP_VERSION" https://github.com/kubernetes-sigs/headlamp.git "$HEADLAMP_DIR"
else
  # Build from the pristine tag: drop local changes to tracked files (e.g. older builds patched them)
  git -C "$HEADLAMP_DIR" reset --hard --quiet
fi

# Our build manifest (HEADLAMP_BUILD_MANIFEST): Headlamp's own one with our package targets and
# file names, the upstream plugins of the image (instead of Headlamp's catalog ones) and no
# update check (it points at the upstream releases).
echo "=== Writing the build manifest ==="
node - "$HEADLAMP_DIR/app/app-build-manifest.json" "$MANIFEST" "$TAG" \
  "$CERT_MANAGER_PLUGIN_VERSION" "$CERT_MANAGER_PLUGIN_SHA256" <<'EOF'
const fs = require('fs');
const [source, destination, tag, certManagerVersion, certManagerSha256] = process.argv.slice(2);
const manifest = JSON.parse(fs.readFileSync(source, 'utf8'));
delete manifest.$schema;
manifest.plugins = [
  {
    name: 'cert-manager',
    packageName: '@headlamp-k8s/cert-manager',
    archive: `https://github.com/headlamp-k8s/plugins/releases/download/cert-manager-${certManagerVersion}/headlamp-k8s-cert-manager-${certManagerVersion}.tar.gz`,
    sha256: certManagerSha256,
  },
];
manifest.checkForUpdates = false;
manifest.product = { ...manifest.product, artifactName: `sd-ui-desktop-${tag}-\${os}-\${arch}.\${ext}` };
manifest.targets = {
  linux: [
    { target: 'AppImage', arch: ['x64', 'arm64'] },
    { target: 'tar.gz', arch: ['x64', 'arm64'] },
    { target: 'deb', arch: ['x64'] },
  ],
  // A plain folder: zipped below, inside a folder (electron-builder zips it without one)
  win: [{ target: 'dir', arch: ['x64'] }],
  mac: [{ target: 'zip', arch: ['x64', 'arm64'] }],
};
fs.writeFileSync(destination, JSON.stringify(manifest, null, 2) + '\n');
EOF

echo "=== Installing Headlamp dependencies ==="
cd "$HEADLAMP_DIR"
npm ci
(cd frontend && npm ci)
(cd app && npm ci)

# Headlamp's plugin setup (the second half of app:prepare) replaces .plugins/ with the plugins
# of the manifest, checking each archive against its SHA-256; then the SD plugins are added.
echo "=== Downloading the upstream plugins ==="
(cd app && HEADLAMP_BUILD_MANIFEST="$MANIFEST" ../node_modules/.bin/tsx ./scripts/setup-plugins.ts)

echo "=== Copying SD plugins ==="
for dir in "$PROJECT_DIR"/plugins/sd-*/ "$PROJECT_DIR/plugins/headlamp-reevo-theme/"; do
  name=$(basename "$dir")
  main="$dir/dist/main.js"
  # headlamp-reevo-theme is pre-built, with a flat structure
  [ "$name" != headlamp-reevo-theme ] || main="$dir/main.js"
  mkdir -p ".plugins/$name"
  cp "$main" ".plugins/$name/main.js"
  cp "$dir/package.json" ".plugins/$name/package.json"
done

echo "=== Building the Headlamp frontend ==="
npm run frontend:build

# Headlamp's beforeBuild hook (app/scripts/build-backend.js) builds headlamp-server with
# `make backend` for each target OS and architecture.
echo "=== Packaging Headlamp Desktop (${builder_args[*]}) ==="
rm -rf app/dist
(cd app && HEADLAMP_BUILD_MANIFEST="$MANIFEST" npm run package -- "${builder_args[@]}")

# Keep only the packages: not the unpacked apps, blockmaps and auto-update metadata. The deb is
# named by Headlamp's own deb.artifactName, which the manifest cannot override, and the x64
# AppImage by its x86_64 architecture name.
echo "=== Collecting the packages into $OUTPUT_DIR ==="
rm -rf "$OUTPUT_DIR"
mkdir -p "$OUTPUT_DIR"
for suffix in "${expected[@]}"; do
  file="sd-ui-desktop-$TAG-$suffix"
  source="app/dist/$file"
  case "$suffix" in
    win-x64.zip)
      rm -rf "app/dist/${file%.zip}"
      mv app/dist/win-unpacked "app/dist/${file%.zip}"
      (cd app/dist && 7zz a -tzip -mx=7 -bso0 -bsp0 "$OUTPUT_DIR/$file" "${file%.zip}")
      continue
      ;;
    linux-x64.deb) source=$(find app/dist -maxdepth 1 -name '*_amd64.deb' | head -n 1) ;;
    linux-x64.AppImage) source="app/dist/sd-ui-desktop-$TAG-linux-x86_64.AppImage" ;;
  esac
  if [ -z "$source" ] || [ ! -f "$source" ]; then
    echo "missing package: $file" >&2
    exit 1
  fi
  cp "$source" "$OUTPUT_DIR/$file"
done

echo "=== Done ==="
ls -lh "$OUTPUT_DIR"
