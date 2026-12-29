"""Read-only checks against sample responses. No cloud, sudo or network required."""
from pathlib import Path
import subprocess
import unittest


def run(body):
    return subprocess.run(
        ["bash", "-c", "set -euo pipefail\nsource ./verify.sh\n" + body],
        cwd=Path(__file__).parent, capture_output=True, text=True, timeout=10,
    )


PARKED = """
target=park before= nested_off=no
state() { echo 'shut off'; }
bmc_stopped() { return 0; }
listener() { return 0; }
lab_qemu() { echo '0 0 0'; }
"""

# Exercise the real polling loop without running lifecycle.sh's host setup.
SCRIPT = Path(__file__).with_name("lifecycle.sh").read_text()
WAIT = SCRIPT[SCRIPT.index("cloud_ready()"):SCRIPT.index("kube_ready()")] + """
cloud=cloud01 vip=192.0.2.1
die() { echo "$*" >&2; exit 1; }
remote() { :; }
sleep() { SECONDS=$((SECONDS + 5)); }
exec 3>&1
"""

REDFISH = (SCRIPT[SCRIPT.index("wait_for()"):SCRIPT.index("emulators()")]
           + SCRIPT[SCRIPT.index("redfish_ready()"):SCRIPT.index("start_redfish()")] + """
systems=unused uuid=target
die() { echo "$*" >&2; exit 1; }
sleep() { SECONDS=$((SECONDS + 5)); }
""")

KOLLA = """
cloud=cloud01
remote() {
  [[ $2 == *"docker ps"* ]] || return 0
  for c in haproxy keepalived proxysql mariadb rabbitmq keystone glance_api nova_api \
      nova_compute nova_compute_ironic nova_scheduler nova_conductor neutron_server \
      ironic_api ironic_conductor ironic_http ironic_tftp ironic_neutron_agent placement_api horizon; do
    if [[ $c != "${missing:-}" ]]; then echo "$c Up 3 minutes (${health:-healthy})"; fi
  done
}
"""

RUNNING = """
target=start cloud=cloud01 kube=k8s01 vip=192.0.2.1 before=
state() { if [[ $1 == bm01 ]]; then echo 'shut off'; else echo running; fi; }
networks_ready() { :; }
listener() { :; }
controller_redfish() { :; }
kolla_ready() { :; }
lab_qemu() { echo '2 500 20'; }
remote() { :; }
kube_ready() { :; }
system_pods() { :; }
database_ready() { :; }
curl() { echo 200; }
os() { echo "unexpected CLI call" >&3; return 1; }
verify_apis() { echo "dependent checks ran"; }
exec 3>&1
"""


class Verification(unittest.TestCase):
    def test_park_rejects_partial_ironic_output_before_shutdown(self):
        park = SCRIPT[SCRIPT.index("check_cloud()"):SCRIPT.index("management_address()")]
        fixture = """
die() { echo "$*" >&2; exit 1; }
powered_off() { return 1; }
os() {
  case "$1 $2" in
    "server list") echo "11111111-2222-3333-4444-555555555555 first-vm ACTIVE" ;;
    "--os-cloud kolla-admin-system") echo available; return "$rc" ;;
    *) echo "$*" ;;
  esac
}
wait_for() { :; }
shut_down() { echo "shutdown $1"; }
emulators() { :; }
park
"""
        for rc in (1, 124):
            result = run(park + f"rc={rc}" + fixture)
            self.assertEqual(result.returncode, 1)
            self.assertIn("Cannot read bm01", result.stderr)
            self.assertEqual(result.stdout, "")
        result = run(park + "rc=0" + fixture)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("server stop", result.stdout)
        self.assertIn("shutdown cloud01", result.stdout)

    def test_missing_bridge_cannot_be_masked_by_healthy_containers(self):
        r = run(WAIT + """
database_ready() { :; }
curl() { echo 200; }
os() { echo up; }
remote() { [[ $2 != *br-ex* ]]; }
kolla_ready() { :; }
sleep() { SECONDS=$((SECONDS + 420)); }
wait_cloud
""")
        self.assertEqual(r.returncode, 1)
        self.assertIn("Timeout waiting for br-ex", r.stderr)

    def test_waits_until_kolla_is_healthy(self):
        r = run(WAIT + KOLLA + """
attempt=0
database_ready() {
  (( ++attempt ))
  case $attempt in
    1) health="health: starting" ;;
    2) health=unhealthy ;;
    *) health=healthy ;;
  esac
}
curl() { echo 200; }
os() { echo up; }
wait_cloud
echo "attempts $attempt"
""")
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertEqual(r.stdout.count("Waiting for healthy Kolla containers"), 1)
        self.assertIn("attempts 3", r.stdout)

    def test_kolla_timeout_uses_remaining_cloud_budget(self):
        r = run(WAIT + KOLLA + """
database_ready() { SECONDS=$((SECONDS + 420)); }
curl() { echo 200; }
os() { echo up; }
missing=proxysql
sleep() { die "unexpected extra wait"; }
wait_cloud
""")
        self.assertEqual(r.returncode, 1)
        self.assertIn("Timeout waiting for healthy Kolla containers", r.stderr)

    def test_redfish_connection_retry_is_quiet(self):
        r = run(REDFISH + """
SECONDS=0
curl() {
  if (( SECONDS < 5 )); then echo 'curl: connection refused' >&2; return 7; fi
  echo '{"Members":[{"@odata.id":"/redfish/v1/Systems/target"}]}'
}
wait_for 30 "Redfish to list only bm01" redfish_ready
""")
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertEqual(r.stderr, "")
        self.assertIn("Waiting for Redfish", r.stdout)

    def test_redfish_timeout_on_wrong_target_or_connection_failure(self):
        wrong = """echo '{"Members":[{"@odata.id":"/redfish/v1/Systems/other"}]}'"""
        for reply in ("echo 'connection refused' >&2; return 7", wrong):
            r = run(REDFISH + "curl() { " + reply + "; }\n"
                    'wait_for 30 "Redfish to list only bm01" redfish_ready')
            self.assertEqual(r.returncode, 1)
            self.assertIn("Timeout waiting for Redfish", r.stderr)
            self.assertNotIn("connection refused", r.stderr)

    def test_start_retries_in_order_without_leaking_client_errors(self):
        r = run(WAIT + KOLLA + """
attempt=0
database_ready() { (( ++attempt >= 2 )); }
curl() { if (( attempt < 3 )); then echo 503; else echo 200; fi; }
os() {
  echo "CLI attempt $attempt" >&3
  echo private >&2
  (( attempt >= 4 )) || return 1
  echo up
}
wait_cloud
""")
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertEqual(r.stderr, "")
        self.assertIn("Waiting for database", r.stdout)
        self.assertIn("Waiting for Keystone", r.stdout)
        self.assertIn("Waiting for Nova", r.stdout)
        self.assertEqual(r.stdout.count("CLI attempt 3"), 1)
        self.assertEqual(r.stdout.count("CLI attempt 4"), 3)
        self.assertNotRegex(r.stdout, "CLI attempt [12]|private")

    def test_confirmed_failed_unit_stops_before_authentication(self):
        r = run(WAIT + """
remote() { echo "kolla-haproxy-container.service loaded failed failed"; }
database_ready() { echo reached >&3; return 1; }
wait_cloud
""")
        self.assertEqual(r.returncode, 1)
        self.assertIn("Failed Kolla units: kolla-haproxy-container.service", r.stderr)
        self.assertNotIn("reached", r.stdout)

    def test_ssh_unavailable_and_database_timeout(self):
        r = run(WAIT + """
remote() { echo "kolla-haproxy-container.service"; return 255; }
database_ready() { return 1; }
wait_cloud
""")
        self.assertEqual(r.returncode, 1)
        self.assertIn("Timeout waiting for database", r.stderr)
        self.assertEqual(r.stdout.count("Waiting for"), 1)

    def test_missing_database_listener_skips_auth_but_checks_kubernetes(self):
        r = run(RUNNING + """
database_ready() { return 1; }
curl() { echo "unexpected discovery" >&3; }
verify_final 0
""")
        self.assertEqual(r.returncode, 1)
        self.assertIn("Database unreachable", r.stdout)
        self.assertNotIn("unexpected", r.stdout)
        self.assertNotIn("dependent checks ran", r.stdout)
        self.assertIn("PASS  Kubernetes node Ready", r.stdout)
        self.assertIn("FAIL 1", r.stdout)

    def test_keystone_discovery_requires_success_and_http_200(self):
        for reply in ("echo 503", "echo 302", "echo 200; return 28"):
            r = run(RUNNING + "curl() { " + reply + "; }\nverify_final 0")
            self.assertEqual(r.returncode, 1, r.stderr)
            self.assertIn("Keystone discovery failed", r.stdout)
            self.assertNotIn("unexpected CLI call", r.stdout)

    def test_auth_failure_suppresses_raw_errors_and_skips_api_calls(self):
        r = run(RUNNING + """
os() { echo sensitive >&2; return 1; }
verify_final 0
""")
        self.assertEqual(r.returncode, 1)
        self.assertNotIn("sensitive", r.stdout + r.stderr)
        self.assertIn("Keystone authentication failed", r.stdout)
        self.assertIn("Skipped dependent", r.stdout)
        self.assertNotIn("dependent checks ran", r.stdout)
        self.assertIn("FAIL 1", r.stdout)

    def test_successful_auth_runs_dependent_probes(self):
        r = run(RUNNING + """
os() { [[ $* == "token issue -f value -c expires" ]]; }
verify_final 0
""")
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertIn("dependent checks ran", r.stdout)
        self.assertNotIn("Controller diagnostics", r.stdout)

    def test_failed_start_reports_only_controller_evidence(self):
        r = run(RUNNING + """
os() { :; }
remote() {
  case $2 in
    *list-units*) echo "kolla-haproxy-container.service loaded failed failed private" ;;
    *ip_nonlocal_bind*) printf '%s\\n' 0 '2: mgmt0 inet 192.0.2.10/24' 'haproxy Exited (1)' 'keystone Up 1 minute (healthy)' ;;
  esac
}
verify_final 1
""")
        self.assertEqual(r.returncode, 1)
        for text in ("kolla-haproxy-container.service", "IPv4 nonlocal bind: 0",
                     "VIP on mgmt0: missing", "haproxy Exited"):
            self.assertIn(text, r.stdout)
        self.assertNotIn("private", r.stdout)
        self.assertNotIn("keystone Up", r.stdout)

    def test_load_balancers_database_and_broker_are_required(self):
        for name in ("", "haproxy", "keepalived", "proxysql", "mariadb", "rabbitmq"):
            r = run(KOLLA + f"missing={name} kolla_ready")
            self.assertEqual(r.returncode, int(bool(name)), name)

    def test_parked_without_controller(self):
        r = run(PARKED + "verify_final 0")
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertIn("Nested state not observed", r.stdout)
        self.assertNotIn("Nova confirmed", r.stdout)
        self.assertIn("FAIL 0", r.stdout)

    def test_transition_error_cannot_be_masked(self):
        r = run(PARKED + "verify_final 124")
        self.assertNotEqual(r.returncode, 0)
        self.assertIn("Transition stopped early", r.stdout)

    def test_residuals_and_warning_are_all_reported(self):
        r = run(PARKED + """
bmc_stopped() { return 1; }
listener() { return 1; }
lab_qemu() { echo '1 500 20'; }
verify_final 0
""")
        self.assertEqual(r.returncode, 1)
        self.assertIn("WARN 1  FAIL 2", r.stdout)

    def test_warning_alone_does_not_fail(self):
        r = run(PARKED + "listener() { return 1; }\nverify_final 0")
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertRegex(r.stdout, r"WARN [1-9]  FAIL 0")

    def test_qemu_filter_excludes_similar_names(self):
        r = run("""
timeout() {
  echo 'qemu-system-x86 1024 3 /qemu -name guest=cloud01,debug-threads=on'
  echo 'qemu-system-x86 4096 5 /qemu -name guest=cloud010,debug-threads=on'
}
lab_qemu
""")
        self.assertEqual(r.stdout, "1 1.0 3.0")

    def test_available_node_can_be_in_maintenance(self):
        for flag, code in [('true', 1), ('false', 0)]:
            r = run("""
os() { echo '{"provision_state":"available","instance_uuid":null,
"last_error":null,"maintenance":FLAG,"power_state":"power off"}'; }
ironic_available
""".replace("FLAG", flag))
            self.assertEqual(r.returncode, code, r.stderr)

    def test_stale_data_from_failed_command_is_rejected(self):
        r = run("""
os() { echo active; return 1; }
active_image
""")
        self.assertNotEqual(r.returncode, 0)

    def test_probe_suppresses_raw_output(self):
        r = run("""
passed=0 warnings=0 failed=0
probe FAIL 'API check' bash -c 'echo private; echo private >&2; exit 1'
""")
        self.assertEqual(r.stdout, "FAIL  API check\n")
        self.assertEqual(r.stderr, "")
