#!/usr/bin/env bash
# Copyright (c) 2017-present SIGHUP s.r.l All rights reserved.
# Use of this source code is governed by a BSD-style
# license that can be found in the LICENSE file.

# Render the OnPremises furyctl config with fake VM IPs into a temporary state dir and check
# it: no VMs, no cluster, runs on any OS. Validates against the distribution schema with
# `furyctl validate config` (FURYCTL_DISTRO_LOCATION, if set, points it at a local checkout).
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_DIR="$(cd "$SCRIPT_DIR/../.." && pwd)"
ONPREM_DIR="$PROJECT_DIR/dev/onprem"

# furyctl resolves a relative --distro-location against --workdir (a temp dir here), so
# make it absolute while we are still in the caller's directory.
if [[ -n "${FURYCTL_DISTRO_LOCATION:-}" ]]; then
  FURYCTL_DISTRO_LOCATION="$(cd "$FURYCTL_DISTRO_LOCATION" && pwd)"
fi

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

FAILURES=0
pass() { echo "  PASS $*"; }
fail() {
  echo "  FAIL $*"
  FAILURES=$((FAILURES + 1))
}
expect_grep() {
  local desc="$1" pattern="$2" file="$3"
  if grep -qE -- "$pattern" "$file"; then pass "$desc"; else fail "$desc (pattern: $pattern)"; fi
}
expect_no_grep() {
  local desc="$1" pattern="$2" file="$3"
  if grep -qiE -- "$pattern" "$file"; then
    fail "$desc (found: $(grep -niE -- "$pattern" "$file" | head -3 | tr '\n' ' '))"
  else
    pass "$desc"
  fi
}
expect_count() {
  local desc="$1" pattern="$2" file="$3" want="$4" got
  got="$(grep -cE -- "$pattern" "$file" || true)"
  if [ "$got" = "$want" ]; then pass "$desc"; else fail "$desc (want $want, got $got)"; fi
}

# Fake network: load balancer .2, control planes .10+, workers .20+.
render_case() {
  local cps="$1" workers="$2" state="$TMP/state-$1-$2" i
  mkdir -p "$state"
  {
    echo "ONPREM_LB_IP=192.168.64.2"
    echo "ONPREM_LB_IFACE=ens3"
    for ((i = 0; i < cps; i++)); do echo "ONPREM_CP${i}_IP=192.168.64.$((10 + i))"; done
    for ((i = 0; i < workers; i++)); do echo "ONPREM_W${i}_IP=192.168.64.$((20 + i))"; done
    echo "ONPREM_HOST_IP=192.168.64.1"
  } > "$state/ips.env"
  "$PROJECT_DIR/dev/lib/generate-ca.sh" "$state/certs" "render-test-ca" >/dev/null
  ONPREM_STATE_DIR="$state" ONPREM_CONTROL_PLANES="$cps" ONPREM_WORKERS="$workers" \
    bash "$ONPREM_DIR/scripts/render.sh" >/dev/null
  echo "$state"
}

echo "== defaults (3 control planes, 3 workers)"
STATE="$(render_case 3 3)"
CFG="$STATE/furyctl.yaml"
expect_no_grep "no unrendered variables" '\$\{' "$CFG"
expect_grep "kind OnPremises" '^kind: OnPremises$' "$CFG"
expect_grep "controlPlaneAddress on the load balancer" 'controlPlaneAddress: sdui-lb0-192-168-64-2\.nip\.io:6443' "$CFG"
expect_grep "domain on the load balancer IP" 'baseDomain: 192-168-64-2\.nip\.io' "$CFG"
expect_grep "OIDC issuer" 'issuer_url: https://login\.192-168-64-2\.nip\.io' "$CFG"
expect_grep "OIDC client_id pomerium" 'client_id: pomerium' "$CFG"
expect_grep "OIDC empty username prefix" 'username_prefix: "-"' "$CFG"
if grep -A1 -E '^        headlamp:$' "$CFG" | grep -qE '^          type: sso$'; then
  pass "utilities headlamp sso"
else
  fail "utilities headlamp sso"
fi
expect_grep "utilities oidcGroup" 'oidcGroup: sd-ui-users' "$CFG"
expect_grep "released image before any dev build" 'newTag: v0\.1\.1' "$CFG"
expect_grep "ingress issuer sd-ui-dev-ca" 'value: sd-ui-dev-ca' "$CFG"
expect_grep "registry on the VMs' gateway" '^          - registry: 192\.168\.64\.1:5001$' "$CFG"
expect_grep "registry mirror" 'http://192\.168\.64\.1:5001' "$CFG"
expect_grep "keepalived interface from the load balancer" '^        interface: ens3$' "$CFG"
# The furyctl preflight/kubernetes templates read these even with keepalived disabled
# (`furyctl validate config` doesn't catch their absence).
for field in interface ip virtualRouterId passphrase; do
  if grep -A8 -E '^      keepalived:$' "$CFG" | grep -qE "^        ${field}: "; then
    pass "keepalived.$field set"
  else
    fail "keepalived.$field missing"
  fi
done
expect_count "three control plane hosts" '^        - name: sdui-cp[0-9]+-192-168-64-1[0-9]$' "$CFG" 3
expect_grep "control plane IPs" '^          ip: 192\.168\.64\.12$' "$CFG"
expect_count "three worker hosts" '^          - name: sdui-w[0-9]+-' "$CFG" 3
expect_count "three HAProxy https backends" ':31443 check' "$STATE/haproxy-additional.cfg" 3
expect_no_grep "no Capsule" 'capsule' "$CFG"
expect_no_grep "no references to the default environment" 'kind-ca|host-ip|dev/kind' "$CFG"
expect_grep "LDAP demo group" '^cn: sd-ui-users$' "$STATE/plugins/ldap-server/users.ldif"
for secret in pomerium/cookie_secret.txt pomerium/shared_secret.txt pomerium/idp_client_secret.txt \
  pomerium/signing_key.txt minio-password.txt haproxy-stats-password.txt; do
  if [ -s "$STATE/secrets/$secret" ]; then pass "secret $secret"; else fail "secret $secret missing"; fi
done

echo "== secrets are kept across renders"
before="$(cat "$STATE/secrets/pomerium/cookie_secret.txt")"
ONPREM_STATE_DIR="$STATE" bash "$ONPREM_DIR/scripts/render.sh" >/dev/null
if [ "$before" = "$(cat "$STATE/secrets/pomerium/cookie_secret.txt")" ]; then pass "cookie secret unchanged"; else fail "cookie secret regenerated"; fi

echo "== dev image override"
printf 'SD_UI_IMAGE_REPO=192.168.64.1:5001/sd-ui\nSD_UI_IMAGE_TAG=dev-20260101000000\n' > "$STATE/image.env"
ONPREM_STATE_DIR="$STATE" bash "$ONPREM_DIR/scripts/render.sh" >/dev/null
expect_grep "dev image repo" 'newName: 192\.168\.64\.1:5001/sd-ui' "$CFG"
expect_grep "dev image tag" 'newTag: dev-20260101000000' "$CFG"

echo "== 1 control plane, 1 worker"
STATE2="$(render_case 1 1)"
expect_count "one control plane host" '^        - name: sdui-cp[0-9]+-' "$STATE2/furyctl.yaml" 1
expect_count "one worker host" '^          - name: sdui-w[0-9]+-' "$STATE2/furyctl.yaml" 1
expect_count "one HAProxy https backend" ':31443 check' "$STATE2/haproxy-additional.cfg" 1

echo "== 5 control planes, 12 workers"
STATE3="$(render_case 5 12)"
expect_count "five control plane hosts" '^        - name: sdui-cp[0-9]+-' "$STATE3/furyctl.yaml" 5
expect_count "twelve worker hosts" '^          - name: sdui-w[0-9]+-' "$STATE3/furyctl.yaml" 12
expect_grep "two-digit worker name" '^          - name: sdui-w11-192-168-64-31$' "$STATE3/furyctl.yaml"

echo "== render refuses a missing control plane IP"
if ONPREM_STATE_DIR="$STATE2" ONPREM_CONTROL_PLANES=3 bash "$ONPREM_DIR/scripts/render.sh" >/dev/null 2>&1; then
  fail "render accepted 3 control planes with 1 IP"
else
  pass "render refused"
fi

echo "== cloud-init template"
CA_PEM="$(cat "$STATE/certs/ca.crt")"
# shellcheck disable=SC2016 # envsubst variable list, not a shell expansion
ONPREM_SSH_USER=sdui ONPREM_SSH_PUBKEY="ssh-ed25519 AAAA render-test" \
  CA_B64="$(base64 < "$STATE/certs/ca.crt" | tr -d '\n')" \
  envsubst '$ONPREM_SSH_USER $ONPREM_SSH_PUBKEY $CA_B64' \
  < "$ONPREM_DIR/multipass/cloud-init.yaml.tpl" > "$TMP/cloud-init.yaml"
expect_no_grep "no unrendered variables" '\$\{' "$TMP/cloud-init.yaml"
if [ "$(head -1 "$TMP/cloud-init.yaml")" = "#cloud-config" ]; then pass "#cloud-config header"; else fail "#cloud-config header not on the first line"; fi
if yq -e '.users[0] == "default"' "$TMP/cloud-init.yaml" >/dev/null 2>&1; then
  pass "Multipass default user kept (multipass shell/exec)"
else
  fail "users[0] is not 'default'"
fi
if [ "$(yq '.users[1].name' "$TMP/cloud-init.yaml")" = "sdui" ] &&
  [ "$(yq '.users[1].ssh_authorized_keys[0]' "$TMP/cloud-init.yaml")" = "ssh-ed25519 AAAA render-test" ]; then
  pass "login user with the dedicated key"
else
  fail "login user or key wrong"
fi
if [ "$(yq '.write_files[0].content' "$TMP/cloud-init.yaml" | base64 -d)" = "$CA_PEM" ]; then
  pass "dev CA decodes to ca.crt"
else
  fail "dev CA content"
fi
expect_grep "CA at the path of oidc.ca_file" "^  - path: $(grep -E '^ +ca_file: ' "$CFG" | awk '{print $2}')$" "$TMP/cloud-init.yaml"

echo "== kustomize build"
for dir in "$ONPREM_DIR/manifests/dev-ca-issuer" "$ONPREM_DIR/manifests/local-path" "$STATE/plugins/ldap-server"; do
  if kustomize build "$dir" >/dev/null 2>"$TMP/kustomize.err"; then
    pass "kustomize build ${dir#"$PROJECT_DIR"/}"
  else
    fail "kustomize build $dir: $(tail -1 "$TMP/kustomize.err")"
  fi
done

echo "== furyctl validate config"
furyctl create pki --disable-analytics --path "$STATE/pki" >/dev/null 2>&1
if furyctl validate config --disable-analytics --workdir "$TMP" --outdir "$TMP" -c "$CFG" \
  ${FURYCTL_DISTRO_LOCATION:+--distro-location "$FURYCTL_DISTRO_LOCATION"} >"$TMP/validate.log" 2>&1; then
  pass "furyctl validate config"
else
  fail "furyctl validate config: $(grep -E 'ERRO' "$TMP/validate.log" | head -2 | tr '\n' ' ')"
  echo "       (unreleased distribution? set FURYCTL_DISTRO_LOCATION to a local checkout)"
fi

echo
if [ "$FAILURES" -gt 0 ]; then
  echo "render-test: $FAILURES failure(s)"
  exit 1
fi
echo "render-test: all checks passed"
