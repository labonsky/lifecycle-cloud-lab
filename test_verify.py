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


class Verification(unittest.TestCase):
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
