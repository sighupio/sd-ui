#!/usr/bin/env bats
# Copyright (c) 2017-present SIGHUP s.r.l All rights reserved.
# Use of this source code is governed by a BSD-style
# license that can be found in the LICENSE file.

# Unit tests of ci/build-image.sh: the argument checks that run before any docker call, so
# no Docker or registry is needed.

setup() {
  SCRIPT="$BATS_TEST_DIRNAME/../../ci/build-image.sh"
  SHA="0123456789abcdef0123456789abcdef01234567"
  export CERT_MANAGER_PLUGIN_VERSION=0.0.0 CERT_MANAGER_PLUGIN_SHA256=0000
}

@test "PUSH=true without REGISTRY is refused" {
  run env -u REGISTRY PUSH=true TAG=v1.2.3 SHA="$SHA" HEADLAMP_VERSION=v0.0.0 "$SCRIPT"
  [ "$status" -eq 1 ]
  [[ "$output" == *"PUSH=true requires REGISTRY"* ]]
}

@test "PUSH=true without TAG is refused" {
  run env PUSH=true TAG= REGISTRY=registry.example.com SHA="$SHA" HEADLAMP_VERSION=v0.0.0 "$SCRIPT"
  [ "$status" -eq 1 ]
  [[ "$output" == *"PUSH=true requires TAG"* ]]
}

@test "missing HEADLAMP_VERSION is refused" {
  run env -u HEADLAMP_VERSION SHA="$SHA" "$SCRIPT"
  [ "$status" -eq 1 ]
  [[ "$output" == *"HEADLAMP_VERSION not set"* ]]
}

@test "empty HEADLAMP_VERSION is refused" {
  run env HEADLAMP_VERSION= SHA="$SHA" "$SCRIPT"
  [ "$status" -eq 1 ]
  [[ "$output" == *"HEADLAMP_VERSION not set"* ]]
}

@test "missing CERT_MANAGER_PLUGIN_VERSION is refused" {
  run env -u CERT_MANAGER_PLUGIN_VERSION HEADLAMP_VERSION=v0.0.0 SHA="$SHA" "$SCRIPT"
  [ "$status" -eq 1 ]
  [[ "$output" == *"CERT_MANAGER_PLUGIN_VERSION not set"* ]]
}

@test "empty CERT_MANAGER_PLUGIN_SHA256 is refused" {
  run env CERT_MANAGER_PLUGIN_SHA256= HEADLAMP_VERSION=v0.0.0 SHA="$SHA" "$SCRIPT"
  [ "$status" -eq 1 ]
  [[ "$output" == *"CERT_MANAGER_PLUGIN_SHA256 not set"* ]]
}
