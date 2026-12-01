#!/usr/bin/env bash
# Copyright (c) 2017-present SIGHUP s.r.l All rights reserved.
# Use of this source code is governed by a BSD-style
# license that can be found in the LICENSE file.

# TEMPORARY: checks the Multipass lifecycle scripts without VMs, until the migration from the
# previous VM backend is verified on real Linux and macOS hosts; then this file is removed.
#
# Runs vms-up.sh, registry.sh, image.sh, startup.sh and teardown.sh from a copy of dev/ with
# fake multipass, docker, ssh, uname, sleep, furyctl and kubectl on PATH, and checks the
# commands they run and the state they write.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_DIR="$(cd "$SCRIPT_DIR/../.." && pwd)"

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
  if grep -qE -- "$pattern" "$file"; then fail "$desc (found: $(grep -E -- "$pattern" "$file" | head -2 | tr '\n' ' '))"; else pass "$desc"; fi
}
expect_count() {
  local desc="$1" pattern="$2" file="$3" want="$4" got
  got="$(grep -cE -- "$pattern" "$file" || true)"
  if [ "$got" = "$want" ]; then pass "$desc"; else fail "$desc (want $want, got $got)"; fi
}

# --- Isolated project copy: env.sh derives PROJECT_DIR from its own location ---
PROJ="$TMP/project"
mkdir -p "$PROJ/plugins/sd-fake/dist"
cp -R "$PROJECT_DIR/dev" "$PROJ/dev"
rm -rf "$PROJ/dev/onprem/state"
echo "// fake" > "$PROJ/plugins/sd-fake/dist/main.js"
SCRIPTS="$PROJ/dev/onprem/scripts"
STATE="$PROJ/dev/onprem/state"

# --- Fakes ---
FAKE="$TMP/fake"
BIN="$FAKE/bin"
mkdir -p "$BIN" "$FAKE/vms" "$FAKE/docker"
CALLS="$FAKE/calls.log"

cat > "$BIN/multipass" <<'EOF'
#!/usr/bin/env bash
# Fake multipass: one directory per instance under $FAKE/vms (state, ip, zone, cloud-init).
echo "multipass $*" >> "$FAKE/calls.log"
vms="$FAKE/vms"
gateway_of() { case "$1" in zone1) echo 192.168.64.1 ;; zone2) echo 192.168.65.1 ;; *) echo 192.168.66.1 ;; esac; }
missing() { echo "info failed: instance \"$1\" does not exist" >&2; exit 2; }
case "$1" in
  version)
    printf 'multipass   %s\n' "${FAKE_MP_VERSION:-1.17.0}"
    [ "${FAKE_MP_DAEMON:-1}" = 1 ] && printf 'multipassd  %s\n' "${FAKE_MP_VERSION:-1.17.0}"
    ;;
  zones)
    # FAKE_ZONES_FORMAT: map (default), list, broken. FAKE_DISABLED_ZONE: one disabled zone.
    available() { [ "$1" = "${FAKE_DISABLED_ZONE:-}" ] && echo false || echo true; }
    case "${FAKE_ZONES_FORMAT:-map}" in
      map) printf '{"zone1":{"available":%s},"zone2":{"available":%s},"zone3":{"available":%s}}\n' "$(available zone1)" "$(available zone2)" "$(available zone3)" ;;
      list) printf '{"zones":[{"name":"zone1","available":%s},{"name":"zone2","available":%s}]}\n' "$(available zone1)" "$(available zone2)" ;;
      *) echo "not json" ;;
    esac
    ;;
  info)
    [ -d "$vms/$2" ] || missing "$2"
    if [ "${3:-}" = "--format" ]; then
      if [ "${FAKE_INFO_NO_ZONE:-0}" = 1 ]; then zone=""; else zone=",\"zone\":{\"name\":\"$(cat "$vms/$2/zone")\",\"available\":true}"; fi
      printf '{"errors":[],"info":{"%s":{"state":"%s","ipv4":["%s"]%s}}}\n' "$2" "$(cat "$vms/$2/state")" "$(cat "$vms/$2/ip")" "$zone"
    else
      echo "Name: $2"
    fi
    ;;
  launch)
    shift 2
    name="" zone=""
    while [ $# -gt 0 ]; do
      case "$1" in
        --name) name="$2"; shift ;;
        --zone) zone="$2"; shift ;;
      esac
      shift
    done
    mkdir -p "$vms/$name"
    cat > "$vms/$name/cloud-init.yaml"
    n="$(find "$vms" -mindepth 1 -maxdepth 1 -type d | wc -l | tr -d ' ')"
    echo Running > "$vms/$name/state"
    echo "${zone:-zone1}" > "$vms/$name/zone"
    echo "$(gateway_of "${zone:-zone1}" | sed 's/\.1$//').$((10 + n))" > "$vms/$name/ip"
    ;;
  start) echo Running > "$vms/$2/state" ;;
  stop) echo Stopped > "$vms/$2/state" ;;
  delete) [ "$2" = "--purge" ] && rm -rf "${vms:?}/$3" ;;
  exec)
    vm="$2"
    shift 3
    [ "$(cat "$vms/$vm/state")" = Running ] || { echo "exec failed: $vm is not running" >&2; exit 2; }
    case "$1" in
      ip) echo "1.1.1.1 via $(gateway_of "$(cat "$vms/$vm/zone")") dev ens3 src $(cat "$vms/$vm/ip") uid 1000" ;;
      curl) exit "${FAKE_CURL_RC:-0}" ;;
    esac
    ;;
esac
EOF

cat > "$BIN/docker" <<'EOF'
#!/usr/bin/env bash
# Fake docker: containers are files under $FAKE/docker (state + port bindings).
echo "docker $*" >> "$FAKE/calls.log"
dir="$FAKE/docker"
case "$1" in
  info) exit 0 ;;
  ps)
    all=0 name=""
    for a in "$@"; do
      case "$a" in -aq) all=1 ;; name=*) name="${a#name=^}"; name="${name%\$}" ;; esac
    done
    [ -f "$dir/$name.state" ] || exit 0
    if [ "$all" = 1 ] || [ "$(cat "$dir/$name.state")" = running ]; then echo "id-$name"; fi
    ;;
  run)
    name="" bindings=""
    shift
    while [ $# -gt 0 ]; do
      case "$1" in
        --name) name="$2"; shift ;;
        -p)
          ip="${2%%:*}"
          port="${2#*:}"
          port="${port%%:*}"
          bindings+="${bindings:+,}{\"HostIp\":\"$ip\",\"HostPort\":\"$port\"}"
          shift
          ;;
      esac
      shift
    done
    echo running > "$dir/$name.state"
    echo "{\"5000/tcp\":[$bindings]}" > "$dir/$name.bindings"
    ;;
  inspect) cat "$dir/${*: -1}.bindings" ;;
  start) echo running > "$dir/$2.state" ;;
  rm) rm -f "$dir/$3.state" "$dir/$3.bindings" ;;
  buildx) [ "$2" = version ] && [ "${FAKE_NO_BUILDX:-0}" = 1 ] && exit 1; exit 0 ;;
esac
EOF

cat > "$BIN/uname" <<'EOF'
#!/usr/bin/env bash
case "${1:-}" in
  -m) echo "${FAKE_UNAME_M:-arm64}" ;;
  *) echo "${FAKE_UNAME_S:-Darwin}" ;;
esac
EOF

cat > "$BIN/furyctl" <<'EOF'
#!/usr/bin/env bash
echo "furyctl $*" >> "$FAKE/calls.log"
if [ "$1" = create ]; then
  while [ $# -gt 0 ]; do [ "$1" = --path ] && mkdir -p "$2"; shift; done
fi
EOF

for tool in ssh kubectl kustomize; do
  # shellcheck disable=SC2016 # written into the fake, expanded when it runs
  printf '#!/usr/bin/env bash\necho "%s $*" >> "$FAKE/calls.log"\n' "$tool" > "$BIN/$tool"
done
# Whole seconds (vm_route retries) are skipped; fractions (port checks) really sleep.
# shellcheck disable=SC2016 # written into the fake, expanded when it runs
printf '#!/usr/bin/env bash\ncase "$1" in *.*) exec %s "$1" ;; esac\n' "$(command -v sleep)" > "$BIN/sleep"
# shellcheck disable=SC2016 # written into the fake, expanded when it runs
printf '#!/usr/bin/env bash\necho "${FAKE_MEMSIZE:-68719476736}"\n' > "$BIN/sysctl"
chmod +x "$BIN"/*

export FAKE PATH="$BIN:$PATH"
# A free port: the default 5001 may be taken on the machine running the test.
free_port() { python3 -c 'import socket; s = socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1])'; }
ONPREM_REGISTRY_PORT="$(free_port)"
export ONPREM_REGISTRY_PORT
P="$ONPREM_REGISTRY_PORT"

reset_calls() { : > "$CALLS"; }
run() { "$@" > "$TMP/out.log" 2>&1; }

# --- vms-up: first run ---
echo "== vms-up creates the VMs (macOS arm64, defaults: 3 control planes, 3 workers)"
reset_calls
if run bash "$SCRIPTS/vms-up.sh"; then pass "vms-up succeeded"; else fail "vms-up failed: $(tail -3 "$TMP/out.log")"; fi
expect_count "seven VMs launched" '^multipass launch ' "$CALLS" 7
expect_grep "lb launch flags" '^multipass launch 24\.04 --name sdui-lb0 --zone zone1 --cpus 1 --memory 1G --disk 10G --timeout 600 --cloud-init -$' "$CALLS"
expect_grep "cp launch flags" '^multipass launch 24\.04 --name sdui-cp2 --zone zone1 --cpus 2 --memory 4G --disk 30G --timeout 600 --cloud-init -$' "$CALLS"
expect_grep "worker launch flags" '^multipass launch 24\.04 --name sdui-w2 --zone zone1 --cpus 6 --memory 10G --disk 80G --timeout 600 --cloud-init -$' "$CALLS"
if grep -qF -- "$(awk '{print $2}' "$STATE/ssh/id_ed25519.pub")" "$FAKE/vms/sdui-w0/cloud-init.yaml"; then
  pass "cloud-init on stdin carries the dedicated key"
else
  fail "cloud-init on stdin carries the dedicated key"
fi
expect_no_grep "cloud-init fully rendered" '\$\{' "$FAKE/vms/sdui-w0/cloud-init.yaml"
printf 'ONPREM_LB_IP=192.168.64.11\nONPREM_LB_IFACE=ens3\nONPREM_CP0_IP=192.168.64.12\nONPREM_CP1_IP=192.168.64.13\nONPREM_CP2_IP=192.168.64.14\nONPREM_W0_IP=192.168.64.15\nONPREM_W1_IP=192.168.64.16\nONPREM_W2_IP=192.168.64.17\nONPREM_HOST_IP=192.168.64.1\n' > "$TMP/want-ips.env"
if diff -u "$TMP/want-ips.env" "$STATE/ips.env" > "$TMP/diff.log"; then pass "ips.env"; else fail "ips.env: $(cat "$TMP/diff.log")"; fi
expect_count "SSH check per VM" '^ssh -i .*/id_ed25519 .* sdui@192\.168\.64\.1[1-7] true$' "$CALLS" 7

echo "== vms-up is idempotent"
reset_calls
if run bash "$SCRIPTS/vms-up.sh"; then pass "second vms-up succeeded"; else fail "second vms-up failed: $(tail -3 "$TMP/out.log")"; fi
expect_no_grep "no launch or start" '^multipass (launch|start) ' "$CALLS"

echo "== vms-up starts stopped VMs"
echo Stopped > "$FAKE/vms/sdui-cp0/state"
echo Suspended > "$FAKE/vms/sdui-w0/state"
reset_calls
if run bash "$SCRIPTS/vms-up.sh"; then pass "vms-up succeeded"; else fail "vms-up failed: $(tail -3 "$TMP/out.log")"; fi
expect_grep "stopped VM started" '^multipass start sdui-cp0$' "$CALLS"
expect_grep "suspended VM started" '^multipass start sdui-w0$' "$CALLS"

echo "== vms-up refuses IP drift"
cp "$STATE/ips.env" "$TMP/ips.before"
echo 192.168.64.99 > "$FAKE/vms/sdui-w0/ip"
if run bash "$SCRIPTS/vms-up.sh"; then fail "vms-up accepted a changed IP"; else pass "vms-up failed"; fi
expect_grep "IP drift reported" 'IP drift' "$TMP/out.log"
if diff -q "$TMP/ips.before" "$STATE/ips.env" >/dev/null; then pass "ips.env unchanged"; else fail "ips.env overwritten"; fi
echo 192.168.64.15 > "$FAKE/vms/sdui-w0/ip"

echo "== vms-up refuses unexpected states"
echo Deleted > "$FAKE/vms/sdui-w0/state"
if run bash "$SCRIPTS/vms-up.sh"; then fail "vms-up accepted a Deleted VM"; else pass "vms-up failed"; fi
expect_grep "state reported" "sdui-w0 is in state 'Deleted'" "$TMP/out.log"
echo Running > "$FAKE/vms/sdui-w0/state"

# --- registry ---
echo "== registry up publishes on loopback and the VMs' gateway"
reset_calls
if run bash "$SCRIPTS/registry.sh" up; then pass "registry up succeeded"; else fail "registry up failed: $(tail -3 "$TMP/out.log")"; fi
expect_grep "both bindings" "^docker run .* -p 127\\.0\\.0\\.1:$P:5000 -p 192\\.168\\.64\\.1:$P:5000 registry:2\$" "$CALLS"
reset_calls
run bash "$SCRIPTS/registry.sh" up
expect_no_grep "running registry reused" '^docker (run|rm) ' "$CALLS"

echo "== registry up replaces a registry on another gateway IP"
sed -i.bak 's/^ONPREM_HOST_IP=.*/ONPREM_HOST_IP=192.168.70.1/' "$STATE/ips.env"
reset_calls
run bash "$SCRIPTS/registry.sh" up
expect_grep "old registry removed" '^docker rm -f sd-ui-onprem-registry$' "$CALLS"
expect_grep "new binding" "^docker run .* -p 192\\.168\\.70\\.1:$P:5000 registry:2\$" "$CALLS"
mv "$STATE/ips.env.bak" "$STATE/ips.env"
run bash "$SCRIPTS/registry.sh" up

echo "== registry check"
reset_calls
if run bash "$SCRIPTS/registry.sh" check; then pass "check succeeded"; else fail "check failed: $(tail -3 "$TMP/out.log")"; fi
expect_count "curl from every VM" "^multipass exec sdui-[a-z0-9]+ -- curl .* http://192\\.168\\.64\\.1:$P/v2/\$" "$CALLS" 7
if FAKE_CURL_RC=7 run bash "$SCRIPTS/registry.sh" check; then fail "check ignored an unreachable registry"; else pass "unreachable registry reported"; fi

echo "== registry up needs the VM network"
mv "$STATE/ips.env" "$TMP/ips.saved"
if run bash "$SCRIPTS/registry.sh" up; then fail "registry up without ips.env"; else pass "registry up refused"; fi
mv "$TMP/ips.saved" "$STATE/ips.env"

# --- image ---
echo "== image builds for the host architecture"
for arch in arm64:linux/arm64 x86_64:linux/amd64; do
  reset_calls
  if FAKE_UNAME_M="${arch%%:*}" run bash "$SCRIPTS/image.sh"; then pass "image.sh (${arch%%:*}) succeeded"; else fail "image.sh (${arch%%:*}) failed: $(tail -3 "$TMP/out.log")"; fi
  expect_grep "platform ${arch#*:}" "^docker buildx build --platform ${arch#*:} " "$CALLS"
done
expect_grep "image repo on the gateway IP" "^SD_UI_IMAGE_REPO=192\\.168\\.64\\.1:$P/sd-ui\$" "$STATE/image.env"
expect_grep "config re-rendered with the dev image" "newName: 192\\.168\\.64\\.1:$P/sd-ui" "$STATE/furyctl.yaml"

# --- startup ordering ---
echo "== startup.sh all: VMs before the registry, checks before furyctl"
reset_calls
if run bash "$SCRIPTS/startup.sh" all; then pass "startup succeeded"; else fail "startup failed: $(tail -3 "$TMP/out.log")"; fi
line_of() { grep -nE -- "$1" "$CALLS" | head -1 | cut -d: -f1; }
first_route="$(line_of '^multipass exec .* ip -4 -o route get')"
first_registry="$(line_of '^docker ps ')"
first_curl="$(line_of '^multipass exec .* curl ')"
first_furyctl="$(line_of '^furyctl apply ')"
if [ -n "$first_route" ] && [ -n "$first_registry" ] && [ -n "$first_curl" ] && [ -n "$first_furyctl" ] &&
  [ "$first_route" -lt "$first_registry" ] && [ "$first_registry" -lt "$first_curl" ] && [ "$first_curl" -lt "$first_furyctl" ]; then
  pass "order: VMs, registry, registry check, furyctl"
else
  fail "order (route=$first_route registry=$first_registry curl=$first_curl furyctl=$first_furyctl)"
fi
expect_count "three furyctl phases" '^furyctl apply .* --phase (kubernetes|distribution|plugins)$' "$CALLS" 3

# --- teardown ---
echo "== teardown stops, nuke deletes"
reset_calls
run bash "$SCRIPTS/teardown.sh"
expect_count "every VM stopped" '^multipass stop sdui-' "$CALLS" 7
reset_calls
run bash "$SCRIPTS/teardown.sh" --nuke
expect_count "every VM purged" '^multipass delete --purge sdui-' "$CALLS" 7
expect_grep "registry removed" '^docker rm -f sd-ui-onprem-registry$' "$CALLS"
if [ ! -d "$STATE" ]; then pass "state dir removed"; else fail "state dir still there"; fi
reset_calls
run bash "$SCRIPTS/teardown.sh" --nuke
expect_no_grep "nuke without VMs deletes nothing" '^multipass delete' "$CALLS"

# --- zones and preflight ---
echo "== preflight refuses existing VMs in another zone"
mkdir -p "$FAKE/vms/sdui-lb0"
echo Running > "$FAKE/vms/sdui-lb0/state"
echo zone2 > "$FAKE/vms/sdui-lb0/zone"
echo 192.168.65.10 > "$FAKE/vms/sdui-lb0/ip"
reset_calls
if run bash "$SCRIPTS/vms-up.sh"; then fail "vms-up accepted a VM in another zone"; else pass "vms-up failed"; fi
expect_grep "zone reported" "sdui-lb0 exists in zone 'zone2', not 'zone1'" "$TMP/out.log"
expect_no_grep "nothing launched" '^multipass launch ' "$CALLS"

echo "== vms-up still refuses VMs on different gateways when zones can't be read"
if FAKE_INFO_NO_ZONE=1 run bash "$SCRIPTS/vms-up.sh"; then fail "vms-up accepted mixed zones"; else pass "vms-up failed"; fi
expect_grep "zone check skipped with a warning" 'WARNING: could not read the zone of sdui-lb0' "$TMP/out.log"
expect_grep "different gateways reported" 'different gateways' "$TMP/out.log"
run bash "$SCRIPTS/teardown.sh" --nuke

echo "== preflight"
if FAKE_MP_VERSION=1.16.2 run bash "$SCRIPTS/preflight.sh" vms; then fail "old Multipass accepted"; else pass "old Multipass refused"; fi
expect_grep "too old" 'Multipass 1\.16\.2 is too old' "$TMP/out.log"
if FAKE_MP_VERSION=1.17.1+mac run bash "$SCRIPTS/preflight.sh" vms; then pass "suffixed version accepted"; else fail "suffixed version: $(tail -1 "$TMP/out.log")"; fi
for count in "ONPREM_CONTROL_PLANES=2" "ONPREM_CONTROL_PLANES=0" "ONPREM_WORKERS=0" "ONPREM_WORKERS=x"; do
  if env "$count" bash "$SCRIPTS/preflight.sh" render >/dev/null 2>&1; then fail "$count accepted"; else pass "$count refused"; fi
done
for count in "ONPREM_CONTROL_PLANES=1" "ONPREM_CONTROL_PLANES=5" "ONPREM_WORKERS=1" "ONPREM_WORKERS=12"; do
  if env "$count" bash "$SCRIPTS/preflight.sh" render >/dev/null 2>&1; then pass "$count accepted"; else fail "$count refused"; fi
done
run bash "$SCRIPTS/preflight.sh" vms
expect_grep "default totals" 'VMs: 25 vCPU, 43 GiB RAM in total' "$TMP/out.log"
expect_no_grep "no memory warning on a 64 GiB host" 'WARNING' "$TMP/out.log"
if FAKE_MEMSIZE=34359738368 run bash "$SCRIPTS/preflight.sh" vms; then pass "memory overcommit is not fatal"; else fail "memory overcommit failed preflight"; fi
expect_grep "memory warning on a 32 GiB host" 'WARNING: the VMs get 43 GiB RAM, the host has 32 GiB' "$TMP/out.log"
echo "== preflight: Multipass zones and daemon"
if run bash "$SCRIPTS/preflight.sh" vms; then pass "map-shaped zones accepted"; else fail "zones (map): $(tail -2 "$TMP/out.log")"; fi
if FAKE_ZONES_FORMAT=list run bash "$SCRIPTS/preflight.sh" vms; then pass "list-shaped zones accepted"; else fail "zones (list): $(tail -2 "$TMP/out.log")"; fi
if FAKE_ZONES_FORMAT=broken run bash "$SCRIPTS/preflight.sh" vms; then pass "unreadable zones are not fatal"; else fail "unreadable zones failed preflight"; fi
expect_grep "unreadable zones warned" "WARNING: could not read 'multipass zones'" "$TMP/out.log"
if ONPREM_ZONE=zone9 run bash "$SCRIPTS/preflight.sh" vms; then fail "unknown zone accepted"; else pass "unknown zone refused"; fi
expect_grep "unknown zone reported" "zone 'zone9' not found" "$TMP/out.log"
if FAKE_DISABLED_ZONE=zone1 run bash "$SCRIPTS/preflight.sh" vms; then fail "disabled zone accepted"; else pass "disabled zone refused"; fi
expect_grep "disabled zone reported" "zone 'zone1' is disabled" "$TMP/out.log"
if FAKE_MP_DAEMON=0 run bash "$SCRIPTS/preflight.sh" vms; then fail "missing daemon accepted"; else pass "missing daemon refused"; fi
expect_grep "daemon reported" 'Multipass daemon is not reachable' "$TMP/out.log"

echo "== preflight: Docker buildx and leftover state"
if FAKE_NO_BUILDX=1 run bash "$SCRIPTS/preflight.sh" vms; then fail "missing buildx accepted"; else pass "missing buildx refused"; fi
mkdir -p "$STATE"
printf 'ONPREM_LB_IP=192.168.64.11\nONPREM_CP_IP=192.168.64.12\n' > "$STATE/ips.env"
if run bash "$SCRIPTS/preflight.sh" vms; then fail "old state accepted"; else pass "old state refused"; fi
expect_grep "old state reported" "older single control plane environment: run 'mise run onprem:nuke'" "$TMP/out.log"
rm -rf "$STATE"

echo "== preflight and registry: port already in use"
TEST_PORT="$(free_port)"
python3 -c 'import socket, sys, time
s = socket.socket(); s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
s.bind(("127.0.0.1", int(sys.argv[1]))); s.listen(); time.sleep(120)' "$TEST_PORT" &
LISTENER=$!
for _ in $(seq 1 50); do (exec 3<>"/dev/tcp/127.0.0.1/$TEST_PORT") 2>/dev/null && break; /bin/sleep 0.1; done
if ONPREM_REGISTRY_PORT="$TEST_PORT" run bash "$SCRIPTS/preflight.sh" vms; then fail "busy port accepted"; else pass "busy port refused"; fi
expect_grep "busy port reported" "127\.0\.0\.1:$TEST_PORT is already in use" "$TMP/out.log"
# All the errors are reported in one run.
if ONPREM_REGISTRY_PORT="$TEST_PORT" FAKE_MP_VERSION=1.16.2 FAKE_NO_BUILDX=1 run bash "$SCRIPTS/preflight.sh" vms; then fail "three errors accepted"; else pass "three errors refused"; fi
expect_grep "every error reported" '3 error\(s\)' "$TMP/out.log"
expect_grep "version error among them" 'Multipass 1\.16\.2 is too old' "$TMP/out.log"
# Our own registry holding the port is fine.
echo running > "$FAKE/docker/sd-ui-onprem-registry.state"
echo "{\"5000/tcp\":[{\"HostIp\":\"127.0.0.1\",\"HostPort\":\"$TEST_PORT\"}]}" > "$FAKE/docker/sd-ui-onprem-registry.bindings"
if ONPREM_REGISTRY_PORT="$TEST_PORT" run bash "$SCRIPTS/preflight.sh" vms; then pass "port held by our registry accepted"; else fail "port held by our registry: $(tail -2 "$TMP/out.log")"; fi
rm -f "$FAKE/docker/sd-ui-onprem-registry."*
# registry.sh up checks again right before docker run.
mkdir -p "$STATE"
printf 'ONPREM_HOST_IP=192.168.64.1\n' > "$STATE/ips.env"
reset_calls
if ONPREM_REGISTRY_PORT="$TEST_PORT" run bash "$SCRIPTS/registry.sh" up; then fail "registry up on a busy port"; else pass "registry up refused"; fi
expect_grep "registry reports the busy port" "127\.0\.0\.1:$TEST_PORT is already in use" "$TMP/out.log"
expect_no_grep "no docker run" '^docker run ' "$CALLS"
rm -rf "$STATE"
kill "$LISTENER" 2>/dev/null || true
wait "$LISTENER" 2>/dev/null || true

if FAKE_UNAME_S=FreeBSD run bash "$SCRIPTS/preflight.sh" vms; then fail "unsupported OS accepted"; else pass "unsupported OS refused"; fi
if [ ! -e /dev/kvm ]; then
  if FAKE_UNAME_S=Linux FAKE_UNAME_M=x86_64 run bash "$SCRIPTS/preflight.sh" vms; then fail "Linux without /dev/kvm accepted"; else pass "Linux without /dev/kvm refused"; fi
else
  if FAKE_UNAME_S=Linux FAKE_UNAME_M=x86_64 run bash "$SCRIPTS/preflight.sh" vms; then pass "Linux with /dev/kvm accepted"; else fail "Linux with /dev/kvm: $(tail -1 "$TMP/out.log")"; fi
fi

echo
if [ "$FAILURES" -gt 0 ]; then
  echo "vms-test: $FAILURES failure(s)"
  exit 1
fi
echo "vms-test: all checks passed"
