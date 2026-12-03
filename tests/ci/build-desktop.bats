#!/usr/bin/env bats
# Copyright (c) 2017-present SIGHUP s.r.l All rights reserved.
# Use of this source code is governed by a BSD-style
# license that can be found in the LICENSE file.

# Unit tests of ci/build-desktop.sh. The script runs in a throwaway copy of the project
# (it builds into <project>/.build/) with git, npm and go replaced by stubs that log their
# arguments, so no network, Node.js or Go is needed.

bats_require_minimum_version 1.5.0

setup() {
  PROJECT="$BATS_TEST_TMPDIR/project"
  mkdir -p "$PROJECT/ci"
  cp "$BATS_TEST_DIRNAME/../../ci/build-desktop.sh" "$PROJECT/ci/"
  HEADLAMP_DIR="$PROJECT/.build/headlamp-desktop"
  CALLS="$BATS_TEST_TMPDIR/calls"

  for name in sd-core sd-logs; do
    mkdir -p "$PROJECT/plugins/$name/dist"
    echo "// $name" > "$PROJECT/plugins/$name/dist/main.js"
    echo "{\"name\": \"$name\"}" > "$PROJECT/plugins/$name/package.json"
  done
  mkdir -p "$PROJECT/plugins/headlamp-reevo-theme"
  echo "// theme" > "$PROJECT/plugins/headlamp-reevo-theme/main.js"
  echo '{"name": "headlamp-reevo-theme"}' > "$PROJECT/plugins/headlamp-reevo-theme/package.json"

  # git clone creates the checkout; git describe prints $STUB_DESCRIBE (the cloned tag)
  STUBS="$BATS_TEST_TMPDIR/bin"
  mkdir -p "$STUBS"
  cat > "$STUBS/git" <<'EOF'
#!/usr/bin/env bash
echo "git $*" >> "$CALLS"
case " $* " in
  *" clone "*) dest="${*: -1}"; mkdir -p "$dest/app/scripts" "$dest/backend" ;;
  *" describe "*) [ -n "${STUB_DESCRIBE:-}" ] && echo "$STUB_DESCRIBE" ;;
esac
EOF
  # npm run app:package:mac writes a dmg, like electron-builder
  cat > "$STUBS/npm" <<'EOF'
#!/usr/bin/env bash
echo "npm $*" >> "$CALLS"
if [ "$*" = "run app:package:mac" ]; then mkdir -p app/dist && touch app/dist/Headlamp-mac-arm64.dmg; fi
EOF
  cat > "$STUBS/go" <<'EOF'
#!/usr/bin/env bash
echo "go $* (in $(basename "$PWD"))" >> "$CALLS"
EOF
  chmod +x "$STUBS"/*
  export PATH="$STUBS:$PATH" CALLS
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

@test "a missing checkout is cloned at HEADLAMP_VERSION" {
  run env HEADLAMP_VERSION=v1.2.3 "$PROJECT/ci/build-desktop.sh"
  [ "$status" -eq 0 ]
  grep -qx "git clone --depth 1 --branch v1.2.3 https://github.com/kubernetes-sigs/headlamp.git $HEADLAMP_DIR" "$CALLS"
}

@test "a checkout of HEADLAMP_VERSION is reused" {
  mkdir -p "$HEADLAMP_DIR/app/scripts" "$HEADLAMP_DIR/backend"
  touch "$HEADLAMP_DIR/marker"
  run env HEADLAMP_VERSION=v1.2.3 STUB_DESCRIBE=v1.2.3 "$PROJECT/ci/build-desktop.sh"
  [ "$status" -eq 0 ]
  run ! grep -q "git clone" "$CALLS"
  [ -f "$HEADLAMP_DIR/marker" ]
}

@test "a checkout of another Headlamp version is removed and cloned again" {
  mkdir -p "$HEADLAMP_DIR/app/scripts" "$HEADLAMP_DIR/backend"
  touch "$HEADLAMP_DIR/marker"
  run env HEADLAMP_VERSION=v1.2.3 STUB_DESCRIBE=v1.0.0 "$PROJECT/ci/build-desktop.sh"
  [ "$status" -eq 0 ]
  [[ "$output" == *"is not Headlamp v1.2.3, removing it"* ]]
  grep -q "git clone .* --branch v1.2.3 " "$CALLS"
  [ ! -f "$HEADLAMP_DIR/marker" ]
}

@test "the SD plugins and the theme replace the content of .plugins/" {
  mkdir -p "$HEADLAMP_DIR/app/scripts" "$HEADLAMP_DIR/backend" "$HEADLAMP_DIR/.plugins/stale"
  run env HEADLAMP_VERSION=v1.2.3 STUB_DESCRIBE=v1.2.3 "$PROJECT/ci/build-desktop.sh"
  [ "$status" -eq 0 ]
  [ "$(ls "$HEADLAMP_DIR/.plugins")" = "$(printf '%s\n' headlamp-reevo-theme sd-core sd-logs)" ]
  for name in sd-core sd-logs headlamp-reevo-theme; do
    [ -f "$HEADLAMP_DIR/.plugins/$name/main.js" ]
    [ -f "$HEADLAMP_DIR/.plugins/$name/package.json" ]
  done
  [ "$(cat "$HEADLAMP_DIR/.plugins/sd-core/main.js")" = "// sd-core" ]
}

@test "a plugin that was not built fails the build" {
  rm "$PROJECT/plugins/sd-logs/dist/main.js"
  run env HEADLAMP_VERSION=v1.2.3 "$PROJECT/ci/build-desktop.sh"
  [ "$status" -ne 0 ]
  run ! grep -q "npm run app:package:mac" "$CALLS"
}

@test "the backend is built, then the macOS app is packaged" {
  run env HEADLAMP_VERSION=v1.2.3 "$PROJECT/ci/build-desktop.sh"
  [ "$status" -eq 0 ]
  grep -qx "go build -o ./headlamp-server ./cmd (in backend)" "$CALLS"
  [ "$(grep '^npm ' "$CALLS")" = "$(printf '%s\n' 'npm install' 'npm run frontend:install' 'npm run app:install' 'npm run app:package:mac')" ]
  grep -q "Backend already built, skipping" "$HEADLAMP_DIR/app/scripts/build-backend.js"
  [[ "$output" == *"Headlamp-mac-arm64.dmg"* ]]
}
