#!/usr/bin/env bash
# Copyright (c) 2017-present SIGHUP s.r.l All rights reserved.
# Use of this source code is governed by a BSD-style
# license that can be found in the LICENSE file.

# Build the Headlamp desktop app for macOS with the SD plugins bundled.
#   HEADLAMP_VERSION  Headlamp tag the app is built from (required: the [env] of mise.toml,
#                     set by `mise run`)
#
# Needs Go (headlamp-server backend) and Node.js, both managed by mise, and the plugins built
# (`mise run plugins-build`, a dependency of `desktop-build`). Headlamp is cloned into
# .build/headlamp-desktop/; the first run clones it and installs its dependencies (~15 min),
# the next ones take ~5 min. Output: .build/headlamp-desktop/app/dist/
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
HEADLAMP_DIR="$PROJECT_DIR/.build/headlamp-desktop"
HEADLAMP_VERSION="${HEADLAMP_VERSION:-}"

if [ -z "$HEADLAMP_VERSION" ]; then
  echo "HEADLAMP_VERSION not set: run through \`mise run desktop-build\` (the [env] of mise.toml)" >&2
  exit 1
fi

# A clone of another Headlamp version (HEADLAMP_VERSION bumped since the last build): re-clone
if [ -d "$HEADLAMP_DIR" ] && [ "$(git -C "$HEADLAMP_DIR" describe --tags --exact-match 2>/dev/null)" != "$HEADLAMP_VERSION" ]; then
  echo "=== $HEADLAMP_DIR is not Headlamp $HEADLAMP_VERSION, removing it ==="
  rm -rf "$HEADLAMP_DIR"
fi

# Clone headlamp (shallow, single branch)
if [ ! -d "$HEADLAMP_DIR" ]; then
  echo "=== Cloning Headlamp $HEADLAMP_VERSION ==="
  mkdir -p "$(dirname "$HEADLAMP_DIR")"
  git clone --depth 1 --branch "$HEADLAMP_VERSION" https://github.com/kubernetes-sigs/headlamp.git "$HEADLAMP_DIR"
fi

# Copy SD plugins to .plugins/ (where Headlamp loads them from)
echo "=== Copying SD plugins ==="
rm -rf "$HEADLAMP_DIR/.plugins"
mkdir -p "$HEADLAMP_DIR/.plugins"

for dir in "$PROJECT_DIR"/plugins/sd-*/; do
  name=$(basename "$dir")
  mkdir -p "$HEADLAMP_DIR/.plugins/$name"
  cp "$dir/dist/main.js" "$HEADLAMP_DIR/.plugins/$name/main.js"
  cp "$dir/package.json" "$HEADLAMP_DIR/.plugins/$name/package.json"
done

# headlamp-reevo-theme (pre-built, flat structure)
mkdir -p "$HEADLAMP_DIR/.plugins/headlamp-reevo-theme"
cp "$PROJECT_DIR/plugins/headlamp-reevo-theme/main.js" "$HEADLAMP_DIR/.plugins/headlamp-reevo-theme/main.js"
cp "$PROJECT_DIR/plugins/headlamp-reevo-theme/package.json" "$HEADLAMP_DIR/.plugins/headlamp-reevo-theme/package.json"

# Install deps and build
echo "=== Installing Headlamp dependencies ==="
cd "$HEADLAMP_DIR"
npm install
npm run frontend:install
npm run app:install

# Build Go backend (needs mise-managed Go in PATH)
echo "=== Building Go backend ==="
(cd backend && go build -o ./headlamp-server ./cmd)

# Patch build-backend.js to skip Go rebuild (already built above, Go not in npm PATH)
cat > app/scripts/build-backend.js << 'PATCH'
'use strict';
const fs = require('fs');
const path = require('path');
exports.default = async () => {
  const p = path.join('..', 'backend', 'headlamp-server');
  if (fs.existsSync(p)) { console.log('Backend already built, skipping...'); return; }
  throw new Error('Backend not found. Build it first with: cd backend && go build -o ./headlamp-server ./cmd');
};
PATCH

# Build desktop app for macOS
echo "=== Building Headlamp Desktop ==="
npm run app:package:mac

echo "=== Done ==="
echo "Output:"
ls -la app/dist/*.dmg 2>/dev/null || ls -d app/dist/mac*/ 2>/dev/null
