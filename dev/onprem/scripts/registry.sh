#!/bin/bash
# Copyright (c) 2017-present SIGHUP s.r.l All rights reserved.
# Use of this source code is governed by a BSD-style
# license that can be found in the LICENSE file.

# Local image registry for the OnPremises dev environment.
# Usage: registry.sh up|down
#
# Published on the host's 127.0.0.1 (pushes, no insecure-registry setting needed) and on the
# VMs' gateway IP ONPREM_HOST_IP (pulls from the nodes, plain HTTP): never on every
# interface. The gateway IP comes from vms-up.sh, so the VMs must exist first.
set -e

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/../env.sh"

case "${1:-}" in
  up)
    if [ -z "${ONPREM_HOST_IP:-}" ]; then
      echo "[registry] ERROR: VM gateway IP unknown ($STATE_DIR/ips.env): run 'mise run onprem:vms-up' first" >&2
      exit 1
    fi
    WHERE="127.0.0.1:$ONPREM_REGISTRY_PORT and $ONPREM_HOST_IP:$ONPREM_REGISTRY_PORT"
    # A registry published on another gateway IP (environment recreated) is replaced.
    if [ -n "$(docker ps -aq -f "name=^${ONPREM_REGISTRY_NAME}$")" ] &&
      ! docker inspect -f '{{json .HostConfig.PortBindings}}' "$ONPREM_REGISTRY_NAME" |
        grep -qF "\"HostIp\":\"$ONPREM_HOST_IP\""; then
      docker rm -f "$ONPREM_REGISTRY_NAME" >/dev/null
      echo "[registry] removed $ONPREM_REGISTRY_NAME (published on another gateway IP)"
    fi
    if [ -n "$(docker ps -q -f "name=^${ONPREM_REGISTRY_NAME}$")" ]; then
      echo "[registry] $ONPREM_REGISTRY_NAME already running on $WHERE"
    elif [ -n "$(docker ps -aq -f "name=^${ONPREM_REGISTRY_NAME}$")" ]; then
      docker start "$ONPREM_REGISTRY_NAME" >/dev/null
      echo "[registry] started $ONPREM_REGISTRY_NAME on $WHERE"
    else
      for host in 127.0.0.1 "$ONPREM_HOST_IP"; do
        if onprem_port_in_use "$host" "$ONPREM_REGISTRY_PORT"; then
          echo "[registry] ERROR: $host:$ONPREM_REGISTRY_PORT is already in use (by another process, or a container in another Docker context: 'docker context ls'): stop it or set ONPREM_REGISTRY_PORT" >&2
          exit 1
        fi
      done
      docker run -d --restart unless-stopped --name "$ONPREM_REGISTRY_NAME" \
        -p "127.0.0.1:${ONPREM_REGISTRY_PORT}:5000" \
        -p "${ONPREM_HOST_IP}:${ONPREM_REGISTRY_PORT}:5000" registry:2 >/dev/null
      echo "[registry] created $ONPREM_REGISTRY_NAME on $WHERE"
    fi
    ;;
  down)
    docker rm -f "$ONPREM_REGISTRY_NAME" >/dev/null 2>&1 || true
    echo "[registry] removed $ONPREM_REGISTRY_NAME"
    ;;
  check)
    # The nodes pull from ONPREM_HOST_IP: catches a host firewall or a Docker setup that
    # doesn't publish on the gateway IP before furyctl runs.
    for vm in $(onprem_all_vms); do
      multipass exec "$vm" -- curl -fsS -o /dev/null --max-time 10 \
        "http://${ONPREM_HOST_IP}:${ONPREM_REGISTRY_PORT}/v2/" ||
        { echo "[registry] ERROR: $vm can't reach the registry at http://${ONPREM_HOST_IP}:${ONPREM_REGISTRY_PORT}" >&2; exit 1; }
    done
    echo "[registry] reachable from every VM at ${ONPREM_HOST_IP}:${ONPREM_REGISTRY_PORT}"
    ;;
  *)
    echo "Usage: $0 up|down|check" >&2
    exit 1
    ;;
esac
