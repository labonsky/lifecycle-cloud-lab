# Sourced by lifecycle.sh. All probes are read-only.
result() {
  case $1 in
    PASS) ((passed+=1)) ;;
    WARN) ((warnings+=1)) ;;
    FAIL) ((failed+=1)) ;;
  esac
  printf '%-4s  %s\n' "$1" "$2"
}

probe() {
  local severity=$1 label=$2
  shift 2
  if "$@" >/dev/null 2>&1; then result PASS "$label"; else result "$severity" "$label"; fi
}

# Use exact libvirt guest names. Other QEMU jobs on the host are unrelated.
lab_qemu() {
  timeout 10s ps -ww -eo comm=,rss=,pcpu=,args= | awk '
    $1 ~ /^(qemu-system|qemu-kvm|kvm)/ && / -name guest=(cloud01|k8s01|bm01)[, ]/ {
      n++; rss+=$2; cpu+=$3
    }
    END {printf "%d %.1f %.1f", n, rss/1024, cpu}'
}

resources() {
  local now count rss cpu stats
  now=$(awk '/^MemAvailable:/ {print $2}' /proc/meminfo)
  if [[ $now =~ ^[0-9]+$ ]]; then
    awk -v after="$now" -v before="$before" 'BEGIN {
      printf "INFO  Host MemAvailable %.2f GiB", after/1048576
      if (before != "") printf " (change %+.2f GiB)", (after-before)/1048576
      print ""
    }'
  else
    result WARN "Host memory measurement unavailable"
  fi
  if ! stats=$(lab_qemu); then
    result FAIL "Could not inspect lab QEMU processes"
    return
  fi
  read -r count rss cpu <<< "$stats"
  echo "INFO  Visible lab QEMU processes $count, RSS $rss MiB, lifetime CPU $cpu%"
  if [[ $target == park && $count != 0 ]]; then
    result FAIL "A lab QEMU process remains after park"
  elif grep -Eq ' /proc proc [^ ]*hidepid=' /proc/mounts || [[ $target == start && $count != 2 ]]; then
    result WARN "Check process visibility and lab QEMU count"
  else
    result PASS "Expected lab QEMU process count"
  fi
}

# Check the management listener without touching other users of port 8000.
listener() {
  local bind lines pid
  bind=$(management_address) || return 1
  [[ -n $bind ]] || return 1
  lines=$(timeout 10s ss -H -ltnp 'sport = :8000' | awk -v addr="$bind:8000" '
    $4==addr || $4=="*:8000" || $4=="0.0.0.0:8000" || $4=="[::]:8000"') || return 1
  if [[ $target == park ]]; then
    [[ -z $lines ]]
  else
    pid=$(emulators) || return 1
    [[ $pid =~ ^[0-9]+$ && $lines != *$'\n'* && $lines == *" $bind:8000 "* && $lines == *"pid=$pid,"* && ${lines//pid=$pid,/} != *pid=* ]]
  fi
}

controller_redfish() {
  local bind uuid
  bind=$(management_address) || return 1
  uuid=$(virsh domuuid bm01 | tr -d '[:space:]') || return 1
  [[ $bind =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ && -n $uuid ]] || return 1
  remote "$cloud" "curl --noproxy '*' -fsS --max-time 5 http://$bind:8000/redfish/v1/Systems" |
    only_target "$uuid"
}

check_bridge() {
  local gateway
  gateway=$(os subnet show baremetal -f value -c gateway_ip) || return 1
  [[ -n ${PROVIDER_PREFIX:-} && $gateway == "$PROVIDER_PREFIX.1" ]] || return 1
  remote "$cloud" 'host=$(hostname -s) && [ "$host" = cloud01 ] &&
    br=$(sudo -n docker exec openvswitch_vswitchd ovs-vsctl port-to-br prov0) && [ "$br" = br-ex ] &&
    ip -4 -o addr show dev br-ex up' | awk -v expected="$gateway/24" '$4==expected {ok=1} END{exit !ok}'
}

compute_services() {
  os compute service list -f json | python3 -c '
import json, sys
services = json.load(sys.stdin)
healthy = {(s["Binary"], s["Host"]) for s in services
           if s["Status"] == "enabled" and s["State"] == "up"}
required = {("nova-compute", "cloud01"), ("nova-compute", "cloud01-ironic"),
            ("nova-scheduler", "cloud01"), ("nova-conductor", "cloud01")}
sys.exit(not required.issubset(healthy))'
}

network_agents() {
  os network agent list -f json | python3 -c '
import json, sys
agents = json.load(sys.stdin)
types = {a["Agent Type"] for a in agents}
ok = {"DHCP agent", "Open vSwitch agent", "L3 agent", "Metadata agent"} <= types
sys.exit(not (ok and all(a["Alive"] in (True, "True", ":-)") and
                         a["State"] in (True, "UP") for a in agents)))'
}

ironic_available() {
  os --os-cloud kolla-admin-system baremetal node show bm01 -f json \
    -c provision_state -c instance_uuid -c maintenance -c last_error -c power_state |
    python3 -c '
import json, sys
n = json.load(sys.stdin)
sys.exit(not (n["provision_state"] == "available" and n["maintenance"] is False
              and not n["instance_uuid"] and not n["last_error"] and n["power_state"] == "power off"))'
}

placement_ready() {
  local node
  node=$(os --os-cloud kolla-admin-system baremetal node show bm01 -f value -c uuid) || return 1
  timeout 25s .venv/bin/python - "$node" <<'PY'
import openstack, sys
session = openstack.connect(cloud="kolla-admin").session
url = session.get_endpoint(service_type="placement").rstrip("/")
res = session.get(url + "/allocation_candidates?resources=CUSTOM_LAB:1",
                  headers={"OpenStack-API-Version": "placement 1.17"}, timeout=10)
sys.exit(not any(sys.argv[1] in r["allocations"] for r in res.json()["allocation_requests"]))
PY
}

# ProxySQL's admin health check can pass without a client listener.
database_ready() {
  timeout 3s bash -c 'exec 3<>"/dev/tcp/$1/3306"' _ "$vip"
}

keystone_ready() {
  local code
  code=$(curl -q --noproxy '*' -s --max-time 5 -o /dev/null -w '%{http_code}' "http://$vip:5000/v3") &&
    [[ $code == 200 ]]
}

failed_kolla() {
  remote "$cloud" 'host=$(hostname -s) && [ "$host" = cloud01 ] &&
    systemctl list-units --plain --no-legend --no-pager --state=failed "kolla-*-container.service"' |
    awk '$1 ~ /^kolla-[-_a-zA-Z0-9]+-container[.]service$/ {print $1}'
}

controller_summary() {
  local units
  echo "INFO  Controller diagnostics"
  if units=$(failed_kolla 2>/dev/null); then
    echo "INFO  Failed Kolla units: ${units:-none}"
  else
    echo "INFO  Cannot query failed units on cloud01"
  fi
  # Never dump container logs, configuration or credentials.
  remote "$cloud" 'host=$(hostname -s) && [ "$host" = cloud01 ] &&
    cat /proc/sys/net/ipv4/ip_nonlocal_bind &&
    ip -4 -o addr show dev mgmt0 &&
    sudo -n docker ps -a --format "{{.Names}} {{.Status}}"' 2>/dev/null |
    awk -v vip="$vip" '
      /^[01]$/ {print "INFO  IPv4 nonlocal bind: " $1}
      $2=="mgmt0" && $3=="inet" {mgmt=1; split($4,a,"/"); if (a[1]==vip) found=1}
      $2 ~ /^(Created|Restarting|Exited|Dead|Removing)$/ || /\((unhealthy|health: starting|Paused)\)/ {print "INFO  " $0}
      END {if (mgmt) print "INFO  VIP on mgmt0: " (found ? "present" : "missing")}' ||
    echo "INFO  Controller status unavailable"
}

kolla_ready() {
  remote "$cloud" 'sudo -n docker ps --format "{{.Names}} {{.Status}}"' | awk '
    BEGIN {split("haproxy keepalived proxysql mariadb rabbitmq keystone glance_api nova_api nova_compute nova_compute_ironic nova_scheduler nova_conductor neutron_server ironic_api ironic_conductor ironic_http ironic_tftp ironic_neutron_agent placement_api horizon", names)}
    $2=="Up" && !/\(Paused\)/ {seen[$1]=1}
    /\(unhealthy\)|\(health: starting\)/ {bad=1}
    END {for (i in names) if (!seen[names[i]]) bad=1; exit bad}'
}

system_pods() {
  remote "$kube" 'sudo -n k3s kubectl -n kube-system get pods -o json' | python3 -c '
import json, sys
pods = json.load(sys.stdin)["items"]
def ready(p):
    s = p["status"]
    return s["phase"] == "Succeeded" or any(c["type"]=="Ready" and c["status"]=="True"
                                            for c in s.get("conditions", []))
sys.exit(not (pods and all(map(ready, pods))))'
}

verify_openstack() {
  if ! database_ready >/dev/null 2>&1; then
    result FAIL "Database unreachable on the VIP (TCP 3306)"
  elif ! keystone_ready >/dev/null 2>&1; then
    result FAIL "Keystone discovery failed on the VIP"
  elif ! os token issue -f value -c expires >/dev/null 2>&1; then
    result FAIL "Keystone authentication failed. Check the client profile and Keystone."
  else
    result PASS "VIP database port, Keystone discovery and authentication"
    verify_apis
    return
  fi
  echo "INFO  Skipped dependent OpenStack API checks"
}

verify_apis() {
  probe FAIL "Nova scheduler, conductor and both compute services enabled and up" compute_services
  probe FAIL "Nova inventory contains only first-vm, ACTIVE" only_first_vm
  probe FAIL "Glance Debian image active" active_image
  probe FAIL "Neutron agents alive and enabled" network_agents
  probe FAIL "Bare-metal network active on flat physnet1 with DHCP" provider_ready
  probe FAIL "Provisioning bridge has Neutron gateway and provider port" check_bridge
  probe FAIL "Ironic target available, idle, powered off and out of maintenance" ironic_available
  probe FAIL "Placement offers the target for CUSTOM_LAB" placement_ready
}

verify_start() {
  probe FAIL "Both lab networks active" networks_ready
  probe FAIL "One lab Redfish process bound to the management address" listener
  probe FAIL "Controller sees only the target Redfish system" controller_redfish
  probe FAIL "Core Kolla containers running, no unhealthy or starting containers" kolla_ready
  verify_openstack
  probe FAIL "K3s service active and API ready" remote "$kube" 'sudo -n systemctl is-active --quiet k3s && sudo -n k3s kubectl get --raw=/readyz'
  probe FAIL "Kubernetes node Ready" kube_ready
  probe WARN "Kubernetes system pods ready or completed" system_pods
}

provider_ready() {
  local id
  id=$(os network show baremetal -f json | python3 -c '
import json, sys
n = json.load(sys.stdin)
if n["status"] != "ACTIVE" or n["provider:physical_network"] != "physnet1" or n["provider:network_type"] != "flat":
    sys.exit(1)
print(n["id"])') || return 1
  os subnet show baremetal -f json | python3 -c '
import json, sys
s = json.load(sys.stdin)
sys.exit(not (s["network_id"] == sys.argv[1] and s["enable_dhcp"] is True))' "$id"
}

networks_ready() {
  local active
  active=$(virsh net-list --name) || return 1
  grep -Fxq lab-mgmt <<< "$active" && grep -Fxq lab-provider <<< "$active"
}
active_image() {
  local status
  status=$(os image show debian-13 -f value -c status) && [[ $status == active ]]
}
only_first_vm() {
  local servers
  servers=$(os server list --all-projects -f value -c ID -c Name -c Status) || return 1
  [[ $servers =~ ^[0-9a-f-]{36}[[:space:]]first-vm[[:space:]]ACTIVE$ ]]
}

verify_final() {
  local rc=$1 passed=0 warnings=0 failed=0 vm expected actual
  echo "Final verification ($target)"
  if (( rc != 0 )); then result FAIL "Transition stopped early (exit $rc)"; fi
  for vm in cloud01 k8s01 bm01; do
    expected='shut off'
    if [[ $target == start && $vm != bm01 ]]; then expected=running; fi
    if actual=$(state "$vm"); then
      if [[ $actual == "$expected" ]]; then
        result PASS "$vm $expected"
      else
        result FAIL "$vm expected $expected, found ${actual:-unknown}"
      fi
    else
      result FAIL "$vm expected $expected, found unknown"
    fi
  done
  if [[ $target == park ]]; then
    if [[ $nested_off == yes ]]; then
      result PASS "Nova confirmed first-vm SHUTOFF before controller shutdown"
    else
      echo "INFO  Nested state not observed. No post-shutdown Nova query."
    fi
    probe FAIL "No matching Redfish emulator process" bmc_stopped
    probe WARN "No management or wildcard listener on the Redfish port" listener
  else
    verify_start
  fi
  resources
  if [[ $target == start && $failed -gt 0 ]]; then controller_summary; fi
  printf 'PASS %d  WARN %d  FAIL %d\n' "$passed" "$warnings" "$failed"
  (( failed == 0 ))
}
