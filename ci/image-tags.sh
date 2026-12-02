#!/usr/bin/env bash
# Copyright (c) 2017-present SIGHUP s.r.l All rights reserved.
# Use of this source code is governed by a BSD-style
# license that can be found in the LICENSE file.

# Print the image references of a build, one per line.
#   image-tags.sh <image> <commit-sha> [<git-tag>]
# Always <image>:<commit-sha>. With a git tag also <image>:<git-tag>, plus <image>:latest
# for stable releases (vX.Y.Z): release candidates (vX.Y.Z-rc.N) never move `latest`.
set -euo pipefail

if [ "$#" -lt 2 ] || [ "$#" -gt 3 ] || [ -z "$1" ] || [ -z "$2" ]; then
  echo "usage: $0 <image> <commit-sha> [<git-tag>]" >&2
  exit 1
fi

image="$1" sha="$2" tag="${3:-}"

if [ -n "$tag" ]; then
  echo "$image:$tag"
  [[ "$tag" == *-rc* ]] || echo "$image:latest"
fi
echo "$image:$sha"
