import subprocess
import unittest
from pathlib import Path

SCRIPT = Path(__file__).resolve().parents[1] / "scripts/wait-for-proxymock-rollout.sh"

# Exercise the shell gate with the rollout error observed in the daily CI job.
HARNESS = """
export failures=$1
script=$2
shift 2
export attempts=0
kubectl() {
  echo "kubectl $*"
  case "$3" in
    rollout)
      attempts=$((attempts + 1))
      if (( attempts <= failures )); then
        echo "deployment exceeded its progress deadline" >&2
        return 1
      fi
      ;;
    get) echo '1/1 ready' ;;
    *) return 2 ;;
  esac
}
sleep() { echo "sleep $1"; }
export -f kubectl sleep
exec "$script" "$@"
"""


class RolloutTest(unittest.TestCase):
    def check_rollout(self, failures, code, expected_calls):
        result = subprocess.run(
            ["bash", "-c", HARNESS, "test", str(failures), str(SCRIPT),
             "banking-replay", "banking-accounts"],
            capture_output=True, text=True, timeout=3,
        )
        self.assertEqual(result.returncode, code, result.stdout + result.stderr)
        calls = [line for line in result.stdout.splitlines()
                 if line.startswith(("kubectl ", "sleep "))]
        self.assertEqual(calls, expected_calls)

    first = "kubectl -n banking-replay rollout status deployment/banking-accounts --timeout=5m"
    retry = "kubectl -n banking-replay rollout status deployment/banking-accounts --timeout=30s"
    diagnostic = "kubectl -n banking-replay get deployment banking-accounts --request-timeout=10s"

    def test_ready_on_first_check(self):
        self.check_rollout(0, 0, [self.first])

    def test_recovers_after_progress_deadline(self):
        self.check_rollout(1, 0, [self.first, "sleep 5", self.retry])

    def test_persistent_stall_fails_even_with_ready_replica(self):
        self.check_rollout(2, 1, [self.first, "sleep 5", self.retry, self.diagnostic])
