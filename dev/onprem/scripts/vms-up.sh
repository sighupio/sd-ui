#!/bin/bash
# Copyright (c) 2017-present SIGHUP s.r.l All rights reserved.
# Use of this source code is governed by a BSD-style
# license that can be found in the LICENSE file.

# Create/start the Multipass VMs of the OnPremises dev environment (idempotent) and record
# their network in dev/onprem/state/ips.env.
set -e

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/../env.sh"

"$SCRIPT_DIR/preflight.sh" vms

mkdir -p "$STATE_DIR/ssh"

# Dedicated SSH key: furyctl/Ansible log into the nodes by IP with it.
if [ ! -f "$ONPREM_SSH_KEY" ]; then
  ssh-keygen -q -t ed25519 -N "" -C "sd-ui-onprem" -f "$ONPREM_SSH_KEY"
  echo "[vms] generated SSH key $ONPREM_SSH_KEY"
fi

# The environment's own CA: installed on the nodes (API server trusts Dex with it) and used
# by cert-manager to sign every ingress certificate.
"$PROJECT_DIR/dev/lib/generate-ca.sh" "$ONPREM_CA_DIR" "sd-ui-onprem-dev-ca"

export ONPREM_SSH_PUBKEY
ONPREM_SSH_PUBKEY="$(cat "$ONPREM_SSH_KEY.pub")"
export CA_B64
CA_B64="$(base64 < "$ONPREM_CA_DIR/ca.crt" | tr -d '\n')"

# Same user-data for every VM.
# shellcheck disable=SC2016 # envsubst variable list, not a shell expansion
envsubst '$ONPREM_SSH_USER $ONPREM_SSH_PUBKEY $CA_B64' \
  < "$ONPREM_DIR/multipass/cloud-init.yaml.tpl" > "$STATE_DIR/cloud-init.yaml"

# Instance state (Running, Stopped, Suspended, Deleted...), empty if the VM doesn't exist.
vm_status() {
  multipass info "$1" --format json 2>/dev/null |
    jq -r --arg vm "$1" '.info[$vm] | if type == "array" then .[0] else . end | .state // empty' 2>/dev/null || true
}

for vm in $(onprem_all_vms); do
  case "$vm" in
    *-lb0) cpus=$ONPREM_LB_CPUS memory=$ONPREM_LB_MEMORY_GIB disk=$ONPREM_LB_DISK_GIB ;;
    *-cp[0-9]*) cpus=$ONPREM_CP_CPUS memory=$ONPREM_CP_MEMORY_GIB disk=$ONPREM_CP_DISK_GIB ;;
    *) cpus=$ONPREM_WORKER_CPUS memory=$ONPREM_WORKER_MEMORY_GIB disk=$ONPREM_WORKER_DISK_GIB ;;
  esac

  status="$(vm_status "$vm")"
  case "$status" in
    Running)
      echo "[vms] $vm already running"
      ;;
    Stopped | Suspended)
      echo "[vms] starting $vm..."
      multipass start "$vm"
      ;;
    "")
      echo "[vms] creating $vm (${cpus} vCPU, ${memory} GiB RAM, ${disk} GiB disk, $ONPREM_ZONE)..."
      multipass launch 24.04 --name "$vm" --zone "$ONPREM_ZONE" \
        --cpus "$cpus" --memory "${memory}G" --disk "${disk}G" \
        --timeout 600 --cloud-init - < "$STATE_DIR/cloud-init.yaml"
      ;;
    *)
      echo "[vms] ERROR: $vm is in state '$status'; inspect it with 'multipass list' or run 'mise run onprem:nuke'" >&2
      exit 1
      ;;
  esac
done

# The VM's default route: "<src-ip> <gateway-ip> <interface>". The source IP is the address
# the host and the other VMs use, the gateway is the host itself. Retried: right after a
# start the network may not be configured yet.
vm_route() {
  local route="" try
  for try in $(seq 1 30); do
    route="$(multipass exec "$1" -- ip -4 -o route get 1.1.1.1 2>/dev/null |
      awk '{for (i = 1; i < NF; i++) {if ($i == "src") s = $(i + 1); if ($i == "via") g = $(i + 1); if ($i == "dev") d = $(i + 1)}} END {if (s && g && d) print s, g, d}')" || true
    [ -n "$route" ] && break
    [ "$try" -lt 30 ] && sleep 2
  done
  echo "$route"
}

NEW_IPS="$STATE_DIR/ips.env.new"
: > "$NEW_IPS"
gateways=""
cp=0
w=0
for vm in $(onprem_all_vms); do
  read -r ip gateway iface <<< "$(vm_route "$vm")"
  if [ -z "${iface:-}" ]; then
    echo "[vms] ERROR: could not read the default route of $vm ('multipass shell $vm', then 'ip route')" >&2
    rm -f "$NEW_IPS"
    exit 1
  fi
  gateways+="$gateway"$'\n'
  case "$vm" in
    *-lb0)
      echo "ONPREM_LB_IP=$ip" >> "$NEW_IPS"
      echo "ONPREM_LB_IFACE=$iface" >> "$NEW_IPS"
      ;;
    *-cp[0-9]*)
      echo "ONPREM_CP${cp}_IP=$ip" >> "$NEW_IPS"
      cp=$((cp + 1))
      ;;
    *)
      echo "ONPREM_W${w}_IP=$ip" >> "$NEW_IPS"
      w=$((w + 1))
      ;;
  esac
done

# One zone, one subnet: every VM must reach the host (and its registry) at the same address.
if [ "$(printf '%s' "$gateways" | sort -u | wc -l | tr -d ' ')" != 1 ]; then
  echo "[vms] ERROR: the VMs have different gateways (are they in different zones?):" >&2
  printf '%s' "$gateways" >&2
  rm -f "$NEW_IPS"
  exit 1
fi
echo "ONPREM_HOST_IP=$(printf '%s' "$gateways" | head -1)" >> "$NEW_IPS"

# Node names, controlPlaneAddress, the domain and the registry address all embed these
# values: if they changed, the cluster can't be reused.
if [ -f "$STATE_DIR/ips.env" ] && ! diff -q "$STATE_DIR/ips.env" "$NEW_IPS" >/dev/null; then
  echo "[vms] ERROR: VM network changed since the cluster was created (IP drift):" >&2
  diff "$STATE_DIR/ips.env" "$NEW_IPS" >&2 || true
  echo "[vms] Recreate the environment: mise run onprem:nuke && mise run onprem:up" >&2
  rm -f "$NEW_IPS"
  exit 1
fi
mv "$NEW_IPS" "$STATE_DIR/ips.env"
set -a
# shellcheck disable=SC1091
source "$STATE_DIR/ips.env"
set +a

# Check: plain SSH by IP with the dedicated key, what furyctl does.
for vm in $(onprem_all_vms); do
  ip="$(vm_route "$vm" | awk '{print $1}')"
  ssh -i "$ONPREM_SSH_KEY" -o BatchMode=yes -o StrictHostKeyChecking=no \
    -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR -o ConnectTimeout=10 \
    "$ONPREM_SSH_USER@$ip" true ||
    { echo "[vms] ERROR: SSH to $ONPREM_SSH_USER@$ip ($vm) failed" >&2; exit 1; }
  echo "[vms] $vm: $ip (SSH OK)"
done
echo "[vms] host (registry) as seen from the VMs: $ONPREM_HOST_IP"
