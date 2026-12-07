import json
import os
from pathlib import Path
import subprocess
import tempfile
import unittest


SCRIPT = Path(__file__).resolve().parents[1] / "scripts" / "manage-quality-namespace.sh"
NAMESPACE = "banking-ci-42-2"


class QualityNamespaceTest(unittest.TestCase):
    def run_manager(self, action, namespace=NAMESPACE, cluster="dev-decoy"):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            log = root / "calls"
            kubectl = root / "kubectl"
            kubectl.write_text("""#!/usr/bin/env python3
import json
import os
import pathlib
import sys

args = sys.argv[1:]
with open(os.environ["KUBECTL_CALLS"], "a") as calls:
    print(json.dumps(args), file=calls)
if args[0] == "kustomize":
    print(pathlib.Path(args[1], "kustomization.yaml").read_text(), end="")
""")
            kubectl.chmod(0o755)
            environment = dict(os.environ, PATH=f"{root}:{os.environ['PATH']}",
                               KUBECTL_CALLS=str(log), QUALITY_REPLAY_NAMESPACE=namespace)
            result = subprocess.run([str(SCRIPT), action, cluster], env=environment,
                                    capture_output=True, text=True, check=False)
            calls = [json.loads(line) for line in log.read_text().splitlines()] if log.exists() else []
            return result, calls

    def test_cleanup_selects_only_the_ci_owned_namespace(self):
        result, calls = self.run_manager("delete")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(calls, [[
            "--context", "do-nyc1-dev-decoy", "delete", "namespace", "--ignore-not-found",
            "--selector=quality.speedscale.com/owner=demo-infra",
            "--field-selector=metadata.name=banking-ci-42-2", "--wait", "--timeout=5m",
        ]])

    def test_shared_namespace_and_other_clusters_are_rejected_before_kubectl(self):
        for namespace, cluster in (("banking-replay", "dev-decoy"), ("banking-app", "dev-decoy"),
                                   (NAMESPACE, "prod")):
            with self.subTest(namespace=namespace, cluster=cluster):
                result, calls = self.run_manager("delete", namespace, cluster)
                self.assertNotEqual(result.returncode, 0)
                self.assertEqual(calls, [])

    def test_render_targets_the_attempt_namespace(self):
        result, calls = self.run_manager("render")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(len(calls), 1)
        self.assertEqual(calls[0][0], "kustomize")
        self.assertTrue(result.stdout.endswith(f"\nnamespace: {NAMESPACE}\n"))


if __name__ == "__main__":
    unittest.main()
