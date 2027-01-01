#!/usr/bin/env bash
# Operate the existing lab from the normal libvirt user's account.
set -euo pipefail
export LC_ALL=C
case "$#:${1:-}:${2:-}" in
  1:start:|1:park:|1:status:) action=$1; target=$1 ;;
  2:verify:start|2:verify:park) action=verify; target=$2 ;;
  *) echo "Usage: bash lifecycle.sh {start|park|status|verify start|verify park}" >&2; exit 2 ;;
esac
source "$(dirname "${BASH_SOURCE[0]}")/verify.sh"
(( EUID != 0 )) || { echo "Run without sudo." >&2; exit 1; }
cd "$HOME/projects/cloud-lab"
source host/lab.sh
export OS_CLIENT_CONFIG_FILE="$PWD/private/clouds.yaml" OS_CLOUD=kolla-admin
export LIBVIRT_DEFAULT_URI=qemu:///system
conf=$PWD/private/sushy.conf
cli=$PWD/.venv/bin/openstack
bmc=$PWD/.venv-bmc/bin/sushy-emulator

# Keep concurrent start and park commands from racing. Do not pass the lock to Sushy.
exec 9<"$PWD"
flock -n 9 || die "Another lab operation is running."
# Bound the shared require_ours checks as well as local calls.
virsh() { timeout 30s virsh "$@"; }
for vm in cloud01 k8s01 bm01; do
  spec "$vm"
  require_ours
done
spec cloud01
cloud=lab@$address
spec k8s01
kube=lab@$address
if [[ $target == start ]]; then
  vip=$(.venv/bin/python -c '
import ipaddress, yaml
with open("kolla/globals.d/10-base.yml") as config:
    print(ipaddress.IPv4Address(yaml.safe_load(config)["kolla_internal_vip_address"]))
' 2>/dev/null) || die "Cannot read the internal IPv4 VIP. Check the cloud-lab venv and Kolla globals."
fi

state() { virsh domstate "$1"; }
os() { timeout 25s "$cli" "$@"; }
remote() { timeout 20s ssh -n -o BatchMode=yes -o StrictHostKeyChecking=yes -o ConnectTimeout=5 "$@"; }

wait_for() {
  local end=$((SECONDS + $1)) label=$2
  shift 2
  echo "Waiting for $label"
  until "$@"; do
    (( SECONDS < end )) || die "Timeout waiting for $label. Check status before retrying."
    sleep 5
  done
}

# Match the installed script and its exact configuration argument, including a
# previously started emulator. Never signal unrelated Python or Sushy processes.
emulators() {
  local pid pids rc=0
  local -a args
  pids=$(pgrep -u "$UID" -f '[/]sushy-emulator') || rc=$?
  case $rc in
    0) ;;
    1) return 0 ;;
    *) return 1 ;;
  esac
  for pid in $pids; do
    mapfile -d '' -t args < "/proc/$pid/cmdline" || return 1
    (( ${#args[@]} > 0 )) || return 1
    [[ ${args[0]:-} == */sushy-emulator ]] || args=("${args[@]:1}")
    [[ ${args[1]:-} == --config && ${args[2]:-} == "$conf" ]] || continue
    if [[ ${args[0]} != "$bmc" ]]; then
      [[ ${args[0]} == .venv-bmc/bin/sushy-emulator && /proc/$pid/cwd -ef . ]] || continue
    fi
    echo "$pid"
  done
}

bmc_stopped() {
  local matches
  matches=$(emulators) && [[ -z $matches ]]
}
bmc_state() {
  local matches
  if ! matches=$(emulators); then
    echo unknown
    return 1
  elif [[ -z $matches ]]; then
    echo stopped
  else
    echo running
  fi
}
powered_off() {
  local current
  current=$(state "$1") && [[ $current == 'shut off' ]]
}
shut_down() {
  local current
  current=$(state "$1") || die "Cannot read $1 state."
  case $current in
    'shut off') return 0 ;;
    running)
      virsh shutdown "$1"
      wait_for 180 "$1 to shut down" powered_off "$1"
      ;;
    *) die "Cannot confirm $1 is running." ;;
  esac
}
power_on() {
  local current
  current=$(state "$1") || die "Cannot read $1 state."
  case $current in
    running) ;;
    'shut off') virsh start "$1" ;;
    *) die "Cannot start $1 from its current state." ;;
  esac
}

show_status() {
  local guest guest_state cloud_state="" redfish_state server_state rc=0
  for guest in cloud01 k8s01 bm01; do
    if guest_state=$(state "$guest"); then
      printf '%-12s %s\n' "$guest" "$guest_state"
      if [[ $guest == cloud01 ]]; then cloud_state=$guest_state; fi
    else
      printf '%-12s unknown\n' "$guest"
      rc=1
    fi
  done
  if redfish_state=$(bmc_state); then
    printf 'Redfish     %s\n' "$redfish_state"
  else
    printf 'Redfish     %s\n' "${redfish_state:-unknown}"
    rc=1
  fi
  if [[ $cloud_state == running ]]; then
    if server_state=$(os server show first-vm -f value -c status); then
      printf 'first-vm    %s\n' "$server_state"
    else
      rc=1
    fi
  fi
  return "$rc"
}

# Only accept the completed, single-instance lab. Avoid powering down a
# controller that is running another workload or cleaning an Ironic node.
check_cloud() {
  local servers provision
  servers=$(os server list --all-projects -f value -c ID -c Name -c Status)
  [[ $servers =~ ^([0-9a-f-]{36})[[:space:]]first-vm[[:space:]](ACTIVE|SHUTOFF)$ ]] ||
    die "Expected only first-vm (ACTIVE or SHUTOFF). Inspect openstack server list --all-projects."
  server=${BASH_REMATCH[1]}
  current=${BASH_REMATCH[2]}
  provision=$(os --os-cloud kolla-admin-system baremetal node show bm01 -f value -c provision_state) ||
    die "Cannot read bm01 provision state. Check Ironic before continuing."
  [[ $provision == available ]] ||
    die "bm01 must be available. Check Ironic before continuing."
}

server_is() {
  local status
  status=$(os server show "$server" -f value -c status) || return 1
  [[ $status != ERROR ]] || die "first-vm entered ERROR."
  [[ $status == "$1" ]]
}

park() {
  local cloud_state pid pids
  emulators >/dev/null || die "Cannot inspect Redfish emulator processes."
  cloud_state=$(state cloud01) || die "Cannot read cloud01 state."
  case $cloud_state in
    'shut off') ;;
    running)
      check_cloud
      if [[ $current == ACTIVE ]]; then
        os server stop "$server"
        wait_for 180 "first-vm SHUTOFF" server_is SHUTOFF
      fi
      nested_off=yes
      shut_down cloud01
      ;;
    *) die "Check the state of cloud01 before continuing." ;;
  esac
  shut_down k8s01
  pids=$(emulators) || die "Cannot inspect Redfish emulator processes."
  for pid in $pids; do kill -TERM "$pid"; done
  wait_for 20 "Redfish to stop" bmc_stopped
}

management_address() {
  ip -4 -o addr show dev virbr-lab | awk '{split($4,a,"/");print a[1];exit}'
}

redfish_ready() {
  curl --noproxy '*' -fs --max-time 4 "$systems" 2>/dev/null | only_target "$uuid"
}

only_target() {
  python3 -c 'import json,sys
data = sys.stdin.read()
if not data: sys.exit(1)
members = json.loads(data)["Members"]
sys.exit([m["@odata.id"].rstrip("/") for m in members] != ["/redfish/v1/Systems/" + sys.argv[1]])' "$1"
}

start_redfish() {
  local bind uuid allowlist systems pids pid lines
  bind=$(management_address)
  [[ -n $bind ]] || die "Management bridge has no address."
  uuid=$(virsh domuuid bm01 | tr -d '[:space:]')
  [[ -n $uuid ]] && allowlist=$(cat "$conf") &&
    [[ $allowlist == "SUSHY_EMULATOR_ALLOWED_INSTANCES = ['$uuid']" ]] ||
    die "Expected a single bm01 allowlist entry in private/sushy.conf. See Project 3."
  pids=$(emulators) || die "Cannot inspect Redfish emulator processes."
  if [[ -z $pids ]]; then
    [[ -x $bmc ]] || die "Missing Sushy. See Project 3."
    nohup env -u OS_CLOUD "$bmc" --config "$conf" --interface "$bind" --port 8000 \
      --libvirt-uri qemu:///system </dev/null >>private/sushy.log 2>&1 9>&- &
  elif [[ ! $pids =~ ^[0-9]+$ ]]; then
    die "Multiple matching Redfish emulator processes found."
  fi
  systems=http://$bind:8000/redfish/v1/Systems
  wait_for 30 "Redfish to list only bm01" redfish_ready
  pid=$(emulators) || die "Cannot inspect Redfish emulator processes."
  [[ $pid =~ ^[0-9]+$ ]] || die "Expected exactly one matching Redfish emulator process. Check private/sushy.log."
  # A wildcard listener can also answer requests to the management address.
  lines=$(timeout 10s ss -H -ltnp 'sport = :8000' | awk -v addr="$bind:8000" '
    $4==addr || $4=="*:8000" || $4=="0.0.0.0:8000" || $4=="[::]:8000"') ||
    die "Cannot inspect the management listener."
  [[ $lines != *$'\n'* && $lines == *" $bind:8000 "* && $lines == *"pid=$pid,"* && ${lines//pid=$pid,/} != *pid=* ]] ||
    die "Expected Redfish only on the management address."
}

cloud_ready() {
  local compute
  # Recheck dependencies on every attempt. The VIP can disappear during startup.
  waiting_for="database on the VIP (TCP 3306)"
  database_ready || return 1
  waiting_for="Keystone discovery"
  keystone_ready || return 1
  waiting_for="Nova compute and first-vm"
  compute=$(os compute service list --service nova-compute --host cloud01 -f value -c State) || return 1
  [[ $compute == up ]] || return 1
  os server show first-vm -f value -c status || return 1
  waiting_for="Ironic"
  os --os-cloud kolla-admin-system baremetal node show bm01 -f value -c uuid || return 1
  waiting_for="br-ex on cloud01"
  remote "$cloud" 'host=$(hostname -s) && [ "$host" = cloud01 ] && ip link show br-ex' || return 1
  waiting_for="healthy Kolla containers"
  kolla_ready
}

wait_cloud() {
  local end=$((SECONDS + 420)) waiting_for last= units
  while true; do
    # SSH may still be coming up. Only a confirmed failed unit stops the wait.
    if units=$(failed_kolla 2>/dev/null) && [[ -n $units ]]; then
      die "Failed Kolla units: $units"
    fi
    if cloud_ready >/dev/null 2>&1; then return 0; fi
    (( SECONDS < end )) || die "Timeout waiting for $waiting_for. Check status before retrying."
    if [[ $last != "$waiting_for" ]]; then
      echo "Waiting for $waiting_for"
      last=$waiting_for
    fi
    sleep 5
  done
}

kube_ready() {
  remote "$kube" 'host=$(hostname -s) && [ "$host" = k8s01 ] && sudo -n k3s kubectl wait --for=condition=Ready node/k8s01 --timeout=10s'
}
start() {
  local network gateway active pids
  [[ -n ${PROVIDER_PREFIX:-} ]] || die "Update cloud-lab before starting the lab."
  pids=$(emulators) || die "Cannot inspect Redfish emulator processes."
  [[ -z $pids || $pids =~ ^[0-9]+$ ]] || die "Multiple matching Redfish emulator processes found."
  active=$(virsh net-list --name)
  for network in lab-mgmt lab-provider; do
    grep -Fxq "$network" <<< "$active" || virsh net-start "$network"
  done
  start_redfish
  power_on cloud01
  power_on k8s01
  wait_cloud
  check_cloud
  gateway=$(os subnet show baremetal -f value -c gateway_ip)
  [[ $gateway == "$PROVIDER_PREFIX.1" ]] || die "Unexpected provisioning gateway."
  remote "$cloud" 'host=$(hostname -s) && [ "$host" = cloud01 ] && br=$(sudo -n docker exec openvswitch_vswitchd ovs-vsctl port-to-br prov0) && [ "$br" = br-ex ]' ||
    die "Cannot confirm prov0 is on br-ex."
  remote "$cloud" "sudo -n ip link set br-ex up && sudo -n ip address replace $gateway/24 dev br-ex"
  if [[ $current == SHUTOFF ]]; then
    os server start "$server"
    wait_for 180 "first-vm ACTIVE" server_is ACTIVE
  fi
  wait_for 300 "K3s Ready" kube_ready
}

if [[ $action == status ]]; then
  show_status
  exit 0
fi

nested_off=no
before=
if [[ $action == verify ]]; then
  verify_final 0
  exit 0
fi

# Preserve errexit in the transition. A failed transition must never turn green.
finish() {
  local rc=$?
  trap - EXIT
  if verify_final "$rc"; then exit 0; else exit 1; fi
}
trap finish EXIT
if usage=$(lab_qemu); then
  read -r count rss cpu <<< "$usage"
  echo "INFO  Before $action: visible lab QEMU processes $count, RSS $rss MiB, lifetime CPU $cpu%"
fi
before=$(awk '/^MemAvailable:/ {print $2}' /proc/meminfo)
powered_off bm01 || die "bm01 is not off. Inspect Ironic before continuing."
for vm in cloud01 k8s01; do
  vm_state=$(state "$vm") || die "Cannot read $vm state."
  case $vm_state in
    running|'shut off') ;;
    *) die "Check the state of $vm before continuing." ;;
  esac
done
emulators >/dev/null || die "Cannot inspect Redfish emulator processes."
"$action"
