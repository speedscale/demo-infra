"""Reject replay auth metadata that cannot mount the signing key."""
import json
import os
from pathlib import Path
import re
import subprocess
import unittest

SCRIPT = Path(__file__).resolve().parents[1] / "scripts/run-replay.sh"


class ReplayAuthTests(unittest.TestCase):
    def test_required_secret_must_be_declared_before_launch(self):
        function = re.search(r"^ensure_snapshot_jwt_resign\(\) \{.*?^\}", SCRIPT.read_text(), re.M | re.S).group()
        for secrets, expected in [(None, 1), ([], 1), (["unrelated/key"], 1),
                                  (["banking-jwt-secret/secret"], 0),
                                  (["${{secret:banking-jwt-secret/secret}}"], 0)]:
            with self.subTest(secrets=secrets):
                config = json.loads((SCRIPT.parents[1] / "transforms/banking-jwt-resign.json").read_text())
                config.pop("generatorExpectedEnvironment", None)
                if secrets is not None:
                    config["generatorExpectedEnvironment"] = {"secrets": secrets}
                snapshot = {"status": "Complete", "tokenConfigId": "banking-jwt-resign", "tokenizerConfig": config}
                env = dict(os.environ, SNAPSHOT=json.dumps(snapshot), TEST_SCRIPT_DIR=str(SCRIPT.parent))
                prelude = '''set -euo pipefail
JWT_TRANSFORM_ID=banking-jwt-resign
SCRIPT_DIR="$TEST_SCRIPT_DIR"
JWT_TRANSFORM_FILE="$SCRIPT_DIR/../transforms/banking-jwt-resign.json"
SPEEDSCALE_HOME=/unused
speedctl_cmd() { printf '%s\\n' "$SNAPSHOT"; }
sync_enabled() { return 1; }
error() { echo "$*"; }
'''
                result = subprocess.run(["bash", "-c", prelude + function + "\nensure_snapshot_jwt_resign fixture"],
                                        env=env, capture_output=True, text=True, timeout=5)
                self.assertEqual(expected, result.returncode, result.stdout + result.stderr)
                if expected:
                    self.assertIn("generator secret declaration", result.stdout)


    def test_login_diagnostics_are_not_used_as_bearer_tokens(self):
        script = SCRIPT.with_name("apply-postman-auth-preflight.sh").read_text()
        function = re.search(r"^login_token\(\) \{.*?^\}", script, re.M | re.S).group()
        setup = """set -euo pipefail
AUTH_BODY_TEMPLATE='{}'
AUTH_PASSWORD=test-password
AUTH_BASE_URL=http://localhost
AUTH_PATH=/login
post_json() {
  POST_JSON_STATUS=200
  POST_JSON_BODY="$TEST_RESPONSE"
}
"""
        for response, expected in [('invalid JSON', None), ('{}', None), ('{"token":"fixture.jwt"}', 'fixture.jwt')]:
            with self.subTest(response=response):
                result = subprocess.run(
                    ["bash", "-c", setup + function + "\nlogin_token fixture-user"],
                    env=dict(os.environ, TEST_RESPONSE=response), capture_output=True, text=True, timeout=5,
                )
                if expected is None:
                    self.assertEqual(1, result.returncode)
                    self.assertEqual("", result.stdout)
                    self.assertIn("did not return token", result.stderr)
                else:
                    self.assertEqual(0, result.returncode, result.stderr)
                    self.assertEqual(expected, result.stdout)
