#!/usr/bin/env bats
# Copyright (c) 2017-present SIGHUP s.r.l All rights reserved.
# Use of this source code is governed by a BSD-style
# license that can be found in the LICENSE file.

# Unit tests of ci/image-tags.sh: the image references of a build, per git ref.

setup() {
  SCRIPT="$BATS_TEST_DIRNAME/../../ci/image-tags.sh"
  IMAGE="registry.example.com/sd-ui"
  SHA="0123456789abcdef0123456789abcdef01234567"
}

@test "branch build: commit only" {
  run "$SCRIPT" "$IMAGE" "$SHA"
  [ "$status" -eq 0 ]
  [ "$output" = "$IMAGE:$SHA" ]
}

@test "stable tag: tag, latest, commit" {
  run "$SCRIPT" "$IMAGE" "$SHA" v1.2.3
  [ "$status" -eq 0 ]
  [ "$output" = "$(printf '%s\n' "$IMAGE:v1.2.3" "$IMAGE:latest" "$IMAGE:$SHA")" ]
}

@test "rc tag: tag, commit, no latest" {
  run "$SCRIPT" "$IMAGE" "$SHA" v1.2.3-rc.1
  [ "$status" -eq 0 ]
  [ "$output" = "$(printf '%s\n' "$IMAGE:v1.2.3-rc.1" "$IMAGE:$SHA")" ]
}

@test "missing commit is refused" {
  run "$SCRIPT" "$IMAGE"
  [ "$status" -ne 0 ]
}

@test "empty image is refused" {
  run "$SCRIPT" "" "$SHA"
  [ "$status" -ne 0 ]
}
