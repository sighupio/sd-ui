#!/usr/bin/env bats
# Copyright (c) 2017-present SIGHUP s.r.l All rights reserved.
# Use of this source code is governed by a BSD-style
# license that can be found in the LICENSE file.

# Unit tests of ci/build-desktop.sh. The script runs in a throwaway copy of the project
# (it builds into <project>/.build/) with git and npm replaced by stubs that log their
# arguments; `npm run package` writes empty packages named from the build manifest, like
# electron-builder. No network, Go or Headlamp checkout is needed; node writes the manifest.

bats_require_minimum_version 1.5.0

setup() {
  PROJECT="$BATS_TEST_TMPDIR/project"
  mkdir -p "$PROJECT/ci"
  cp "$BATS_TEST_DIRNAME/../../ci/build-desktop.sh" "$PROJECT/ci/"
  HEADLAMP_DIR="$PROJECT/.build/headlamp-desktop"
  OUTPUT_DIR="$PROJECT/.build/desktop"
  CALLS="$BATS_TEST_TMPDIR/calls"

  for name in sd-core sd-logs; do
    mkdir -p "$PROJECT/plugins/$name/dist"
    echo "// $name" > "$PROJECT/plugins/$name/dist/main.js"
    echo "{\"name\": \"$name\"}" > "$PROJECT/plugins/$name/package.json"
  done
  mkdir -p "$PROJECT/plugins/headlamp-reevo-theme"
  echo "// theme" > "$PROJECT/plugins/headlamp-reevo-theme/main.js"
  echo '{"name": "headlamp-reevo-theme"}' > "$PROJECT/plugins/headlamp-reevo-theme/package.json"

  STUBS="$BATS_TEST_TMPDIR/bin"
  mkdir -p "$STUBS"
  # git clone creates a checkout with Headlamp's manifest; git describe --exact-match prints
  # $STUB_DESCRIBE (the tag of the checkout), any other describe the sd-ui version
  cat > "$STUBS/git" <<'EOF'
#!/usr/bin/env bash
echo "git $*" >> "$CALLS"
case " $* " in
  *" clone "*)
    dest="${*: -1}"
    mkdir -p "$dest/app" "$dest/frontend"
    echo '{"plugins": [{"name": "app-catalog"}], "commandSets": {"minikube": []}}' > "$dest/app/app-build-manifest.json"
    ;;
  *" --exact-match "*) [ -n "${STUB_DESCRIBE:-}" ] && echo "$STUB_DESCRIBE" ;;
  *" describe "*) echo "v9.9.9-1-gabcdef0" ;;
esac
exit 0
EOF
  # npm run package writes the packages of the requested platforms (except $STUB_SKIP), plus
  # what electron-builder writes next to them
  cat > "$STUBS/npm" <<'EOF'
#!/usr/bin/env bash
echo "npm $* (in ${PWD##*/})" >> "$CALLS"
[ "$1 $2" = "run package" ] || exit 0
echo "HEADLAMP_BUILD_MANIFEST=$HEADLAMP_BUILD_MANIFEST" >> "$CALLS"
pattern=$(node -p "require('$HEADLAMP_BUILD_MANIFEST').product.artifactName")
package() {
  local name="${pattern//\$\{os\}/$1}"
  name="${name//\$\{arch\}/$2}"
  name="${name//\$\{ext\}/$3}"
  [ "$1-$2.$3" = "${STUB_SKIP:-}" ] || touch "dist/$name"
}
mkdir -p dist/linux-unpacked
touch dist/latest-linux.yml dist/builder-debug.yml
for arg in "$@"; do
  case "$arg" in
    --linux)
      package linux x86_64 AppImage; package linux arm64 AppImage
      package linux x64 tar.gz; package linux arm64 tar.gz
      touch dist/headlamp_0.0.0-1_amd64.deb
      ;;
    --win) package win x64 zip; package win x64 zip.blockmap ;;
    --mac) package mac x64 zip; package mac arm64 zip ;;
  esac
done
EOF
  chmod +x "$STUBS"/*
  export PATH="$STUBS:$PATH" CALLS
}

# A checkout of the current Headlamp version, with its manifest
reuse_checkout() {
  mkdir -p "$HEADLAMP_DIR/app" "$HEADLAMP_DIR/frontend"
  echo '{"plugins": [], "commandSets": {}}' > "$HEADLAMP_DIR/app/app-build-manifest.json"
  export STUB_DESCRIBE=v1.2.3
}

build() {
  run env HEADLAMP_VERSION=v1.2.3 TAG=v2.0.0 "$@" "$PROJECT/ci/build-desktop.sh"
}

@test "missing HEADLAMP_VERSION is refused" {
  run env -u HEADLAMP_VERSION "$PROJECT/ci/build-desktop.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"HEADLAMP_VERSION not set"* ]]
}

@test "empty HEADLAMP_VERSION is refused" {
  run env HEADLAMP_VERSION= "$PROJECT/ci/build-desktop.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"HEADLAMP_VERSION not set"* ]]
}

@test "an unknown platform is refused" {
  build DESKTOP_PLATFORMS="linux darwin"
  [ "$status" -eq 1 ]
  [[ "$output" == *"unknown platform in DESKTOP_PLATFORMS: darwin"* ]]
  [ ! -e "$CALLS" ]
}

@test "an empty DESKTOP_PLATFORMS is refused" {
  build DESKTOP_PLATFORMS=" "
  [ "$status" -eq 1 ]
  [[ "$output" == *"DESKTOP_PLATFORMS is empty"* ]]
}

@test "a missing checkout is cloned at HEADLAMP_VERSION" {
  build DESKTOP_PLATFORMS=linux
  [ "$status" -eq 0 ]
  grep -qx "git clone --depth 1 --branch v1.2.3 https://github.com/kubernetes-sigs/headlamp.git $HEADLAMP_DIR" "$CALLS"
}

@test "a checkout of HEADLAMP_VERSION is reused, without local changes" {
  reuse_checkout
  touch "$HEADLAMP_DIR/marker"
  build DESKTOP_PLATFORMS=linux
  [ "$status" -eq 0 ]
  run ! grep -q "git clone" "$CALLS"
  grep -qx "git -C $HEADLAMP_DIR reset --hard --quiet" "$CALLS"
  [ -f "$HEADLAMP_DIR/marker" ]
}

@test "a checkout of another Headlamp version is removed and cloned again" {
  reuse_checkout
  touch "$HEADLAMP_DIR/marker"
  build DESKTOP_PLATFORMS=linux STUB_DESCRIBE=v1.0.0
  [ "$status" -eq 0 ]
  [[ "$output" == *"is not Headlamp v1.2.3, removing it"* ]]
  grep -q "git clone .* --branch v1.2.3 " "$CALLS"
  [ ! -f "$HEADLAMP_DIR/marker" ]
}

@test "only the SD plugins and the theme are bundled" {
  reuse_checkout
  mkdir -p "$HEADLAMP_DIR/.plugins/app-catalog"
  build DESKTOP_PLATFORMS=linux
  [ "$status" -eq 0 ]
  [ "$(ls "$HEADLAMP_DIR/.plugins")" = "$(printf '%s\n' headlamp-reevo-theme sd-core sd-logs)" ]
  for name in sd-core sd-logs headlamp-reevo-theme; do
    [ -f "$HEADLAMP_DIR/.plugins/$name/main.js" ]
    [ -f "$HEADLAMP_DIR/.plugins/$name/package.json" ]
  done
  [ "$(cat "$HEADLAMP_DIR/.plugins/sd-core/main.js")" = "// sd-core" ]
  [ "$(cat "$HEADLAMP_DIR/.plugins/headlamp-reevo-theme/main.js")" = "// theme" ]
  # Headlamp's plugin setup (app:prepare) would replace them
  run ! grep -q "app:prepare" "$CALLS"
}

@test "a plugin that was not built fails the build before packaging" {
  rm "$PROJECT/plugins/sd-logs/dist/main.js"
  build DESKTOP_PLATFORMS=linux
  [ "$status" -ne 0 ]
  run ! grep -q "npm run package" "$CALLS"
}

@test "the manifest is Headlamp's one with our targets and names, no plugins, no update check" {
  build DESKTOP_PLATFORMS=linux
  [ "$status" -eq 0 ]
  manifest="$PROJECT/.build/sd-ui-build-manifest.json"
  grep -qx "HEADLAMP_BUILD_MANIFEST=$manifest" "$CALLS"
  m() { node -p "JSON.stringify(require('$manifest')$1)"; }
  [ "$(m .plugins)" = '[]' ]
  [ "$(m .checkForUpdates)" = 'false' ]
  # electron-builder macros, not shell variables
  # shellcheck disable=SC2016
  [ "$(m .product.artifactName)" = '"sd-ui-desktop-v2.0.0-${os}-${arch}.${ext}"' ]
  [ "$(m .commandSets)" = '{"minikube":[]}' ]
  [ "$(m .targets.linux)" = '[{"target":"AppImage","arch":["x64","arm64"]},{"target":"tar.gz","arch":["x64","arm64"]},{"target":"deb","arch":["x64"]}]' ]
  [ "$(m .targets.win)" = '[{"target":"zip","arch":["x64"]}]' ]
  [ "$(m .targets.mac)" = '[{"target":"zip","arch":["x64","arm64"]}]' ]
}

@test "TAG defaults to git describe of the project" {
  run env HEADLAMP_VERSION=v1.2.3 DESKTOP_PLATFORMS=mac "$PROJECT/ci/build-desktop.sh"
  [ "$status" -eq 0 ]
  grep -qx "git -C $PROJECT describe --tags --always --dirty" "$CALLS"
  [ -f "$OUTPUT_DIR/sd-ui-desktop-v9.9.9-1-gabcdef0-mac-arm64.zip" ]
}

@test "the frontend is built, then the requested platforms are packaged" {
  build DESKTOP_PLATFORMS="mac linux"
  [ "$status" -eq 0 ]
  [ "$(grep '^npm ' "$CALLS")" = "$(printf '%s\n' \
    'npm ci (in headlamp-desktop)' 'npm ci (in frontend)' 'npm ci (in app)' \
    'npm run frontend:build (in headlamp-desktop)' 'npm run package -- --mac --linux (in app)')" ]
}

@test "every platform: only the packages, under our names, in .build/desktop" {
  mkdir -p "$OUTPUT_DIR"
  touch "$OUTPUT_DIR/sd-ui-desktop-v1.0.0-mac-x64.zip"
  build
  [ "$status" -eq 0 ]
  [ "$(ls "$OUTPUT_DIR")" = "$(printf 'sd-ui-desktop-v2.0.0-%s\n' \
    linux-arm64.AppImage linux-arm64.tar.gz linux-x64.AppImage linux-x64.deb linux-x64.tar.gz \
    mac-arm64.zip mac-x64.zip win-x64.zip)" ]
  grep -qx "npm run package -- --linux --win --mac (in app)" "$CALLS"
}

@test "a missing package fails the build" {
  build DESKTOP_PLATFORMS=mac STUB_SKIP=mac-arm64.zip
  [ "$status" -eq 1 ]
  [[ "$output" == *"missing package: sd-ui-desktop-v2.0.0-mac-arm64.zip"* ]]
}

@test "a missing deb fails the build" {
  sed -i '/headlamp_0.0.0-1_amd64.deb/d' "$STUBS/npm"
  build DESKTOP_PLATFORMS=linux
  [ "$status" -eq 1 ]
  [[ "$output" == *"missing package: sd-ui-desktop-v2.0.0-linux-x64.deb"* ]]
}
