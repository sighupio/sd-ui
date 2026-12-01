#!/bin/bash
# Copyright (c) 2017-present SIGHUP s.r.l All rights reserved.
# Use of this source code is governed by a BSD-style
# license that can be found in the LICENSE file.

# Check that the machine can run the OnPremises dev environment, before any VM is created.
# Every check runs: all the errors are reported together, then the script exits 1.
# Usage: preflight.sh [vms|render]
#   vms    (default) full check: Linux or macOS + Multipass + Docker + CLI tools + registry
#          port + leftover state
#   render only the tools needed to render/validate the config (works on any OS)
set -e

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/../env.sh"

MODE="${1:-vms}"
# Availability zones (`launch --zone`) arrived with Multipass 1.17.
MULTIPASS_MIN_VERSION="1.17.0"

ERRORS=0
error() {
  echo "[preflight] ERROR: $*" >&2
  ERRORS=$((ERRORS + 1))
}
warn() {
  echo "[preflight] WARNING: $*" >&2
}
finish() {
  if [ "$ERRORS" -gt 0 ]; then
    echo "[preflight] $ERRORS error(s): fix them and run again" >&2
    exit 1
  fi
}

version_ge() {
  [ "$(printf '%s\n%s\n' "$2" "$1" | sort -V | head -1)" = "$2" ]
}

for tool in envsubst openssl ssh-keygen jq furyctl kubectl kustomize; do
  command -v "$tool" >/dev/null 2>&1 || error "'$tool' not found (run 'mise install'; envsubst comes with gettext)"
done

# etcd runs on the control planes: an even count adds no fault tolerance.
[[ "$ONPREM_CONTROL_PLANES" =~ ^[1-9][0-9]*$ ]] && [ $((ONPREM_CONTROL_PLANES % 2)) = 1 ] ||
  error "ONPREM_CONTROL_PLANES must be an odd number (got '$ONPREM_CONTROL_PLANES')"
[[ "$ONPREM_WORKERS" =~ ^[1-9][0-9]*$ ]] ||
  error "ONPREM_WORKERS must be a positive number (got '$ONPREM_WORKERS')"

if [ "$MODE" = "render" ]; then
  finish
  echo "[preflight] render tools OK"
  exit 0
fi
# The VM counts feed the checks below.
finish

# --- Host ---
case "$(uname -s)" in
  Linux)
    MULTIPASS_INSTALL="sudo snap install multipass"
    [ -e /dev/kvm ] || error "/dev/kvm not found: the Multipass VMs need KVM (enable virtualization, or nested virtualization on a cloud VM)"
    ;;
  Darwin)
    MULTIPASS_INSTALL="brew install --cask multipass"
    ;;
  *)
    error "the OnPremises VMs need Linux or macOS (got $(uname -s))"
    ;;
esac

# --- Leftover state ---
# Before 3 control planes, ips.env had a single ONPREM_CP_IP: that cluster can't be reused.
if [ -f "$STATE_DIR/ips.env" ] && grep -q '^ONPREM_CP_IP=' "$STATE_DIR/ips.env"; then
  error "$STATE_DIR is from an older single control plane environment: run 'mise run onprem:nuke'"
fi

# --- Multipass ---
MULTIPASS_VERSION=""
if ! command -v multipass >/dev/null 2>&1; then
  error "'multipass' not found: $MULTIPASS_INSTALL"
else
  # One "<name>  <version>" line for the client and one for the daemon, when it answers.
  # Any "+build" or "-pre" suffix is dropped.
  MULTIPASS_VERSIONS="$(multipass version 2>/dev/null || true)"
  MULTIPASS_VERSION="$(echo "$MULTIPASS_VERSIONS" | awk '$1 == "multipass" {print $2}' | sed 's/[+-].*//')"
  if [ -z "$MULTIPASS_VERSION" ]; then
    error "could not read the Multipass version ('multipass version')"
  elif ! version_ge "$MULTIPASS_VERSION" "$MULTIPASS_MIN_VERSION"; then
    error "Multipass $MULTIPASS_VERSION is too old, need >= $MULTIPASS_MIN_VERSION"
  elif ! echo "$MULTIPASS_VERSIONS" | grep -q '^multipassd '; then
    error "the Multipass daemon is not reachable (Linux: 'sudo snap restart multipass'; macOS: restart the Multipass app)"
  else
    # Zone: exists and is available. The output format is parsed defensively: if it can't be
    # read, the check is skipped (vms-up.sh still refuses VMs on different gateways).
    zones_json="$(multipass zones --format json 2>/dev/null || true)"
    zone_names="$(echo "$zones_json" | jq -r '
      (if type == "object" and has("zones") then .zones else . end) as $z
      | if ($z | type) == "array" then $z[] | .name // empty
        elif ($z | type) == "object" then $z | keys[] | select(. != "errors")
        else empty end' 2>/dev/null || true)"
    if [ -z "$zone_names" ]; then
      warn "could not read 'multipass zones': not checking that $ONPREM_ZONE exists"
    elif ! echo "$zone_names" | grep -qxF "$ONPREM_ZONE"; then
      error "Multipass zone '$ONPREM_ZONE' not found (zones: $(echo "$zone_names" | tr '\n' ' ')): set ONPREM_ZONE"
    else
      zone_available="$(echo "$zones_json" | jq -r --arg zone "$ONPREM_ZONE" '
        (if type == "object" and has("zones") then .zones else . end) as $z
        | if ($z | type) == "array" then $z[] | select(.name == $zone) | .available
          else $z[$zone].available end | tostring' 2>/dev/null || true)"
      if [ "$zone_available" = "false" ]; then
        error "Multipass zone '$ONPREM_ZONE' is disabled: 'multipass enable-zones $ONPREM_ZONE' or set ONPREM_ZONE"
      fi
    fi

    # Existing VMs: in ONPREM_ZONE, or they'd sit on another subnet.
    for vm in $(onprem_all_vms); do
      info="$(multipass info "$vm" --format json 2>/dev/null)" || continue
      vm_zone="$(echo "$info" | jq -r --arg vm "$vm" '
        .info[$vm] | if type == "array" then .[0] else . end
        | .zone | if type == "object" then .name else . end // empty' 2>/dev/null || true)"
      if [ -z "$vm_zone" ]; then
        warn "could not read the zone of $vm from 'multipass info': not checking it"
      elif [ "$vm_zone" != "$ONPREM_ZONE" ]; then
        error "$vm exists in zone '$vm_zone', not '$ONPREM_ZONE': run 'mise run onprem:nuke' or set ONPREM_ZONE=$vm_zone"
      fi
    done
  fi
fi

# --- Resources ---
# Memory is not a hard limit (QEMU allocates it on use), but the distribution uses most of
# it: past the host's RAM the host swaps or kills a VM. CPU and disk can be overcommitted.
VMS_MEMORY_GIB=$((ONPREM_LB_MEMORY_GIB + ONPREM_CONTROL_PLANES * ONPREM_CP_MEMORY_GIB + ONPREM_WORKERS * ONPREM_WORKER_MEMORY_GIB))
VMS_CPUS=$((ONPREM_LB_CPUS + ONPREM_CONTROL_PLANES * ONPREM_CP_CPUS + ONPREM_WORKERS * ONPREM_WORKER_CPUS))
case "$(uname -s)" in
  Linux) HOST_MEMORY_GIB=$(($(awk '/^MemTotal:/ {print $2}' /proc/meminfo 2>/dev/null || echo 0) / 1024 / 1024)) ;;
  Darwin) HOST_MEMORY_GIB=$(($(sysctl -n hw.memsize 2>/dev/null || echo 0) / 1024 / 1024 / 1024)) ;;
esac
echo "[preflight] VMs: ${VMS_CPUS} vCPU, ${VMS_MEMORY_GIB} GiB RAM in total"
if [ "${HOST_MEMORY_GIB:-0}" -gt 0 ] && [ "$VMS_MEMORY_GIB" -gt "$HOST_MEMORY_GIB" ]; then
  warn "the VMs get ${VMS_MEMORY_GIB} GiB RAM, the host has ${HOST_MEMORY_GIB} GiB: lower ONPREM_WORKERS, ONPREM_CONTROL_PLANES or the *_MEMORY_GIB sizes if the host starts swapping"
fi

# --- Docker and the registry port ---
if ! command -v docker >/dev/null 2>&1; then
  error "'docker' not found"
elif ! docker info >/dev/null 2>&1; then
  error "the Docker daemon is not reachable"
else
  docker buildx version >/dev/null 2>&1 || error "'docker buildx' not available: the dev image is built with it"
  # The registry is published on 127.0.0.1 (the gateway IP is only known once the VMs exist:
  # registry.sh checks it). Fine if our own registry holds it.
  if onprem_port_in_use 127.0.0.1 "$ONPREM_REGISTRY_PORT" &&
    ! onprem_registry_publishes 127.0.0.1 "$ONPREM_REGISTRY_PORT"; then
    error "127.0.0.1:$ONPREM_REGISTRY_PORT is already in use (by another process, or a container in another Docker context: 'docker context ls'): stop it or set ONPREM_REGISTRY_PORT"
  fi
fi

finish
echo "[preflight] OK: Multipass $MULTIPASS_VERSION, $ONPREM_CONTROL_PLANES control plane(s), $ONPREM_WORKERS worker(s) in $ONPREM_ZONE"
