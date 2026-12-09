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
elif args[2:4] == ["get", "namespace"]:
    print(json.dumps({"items": [
        {"metadata": {"name": name, "creationTimestamp": created}}
        for name, created in [
            ("banking-ci-30-1", "2000-01-01T00:00:00Z"),
            ("banking-ci-40-1", "2099-01-01T00:00:00Z"),
            ("banking-replay", "2000-01-01T00:00:00Z"),
        ]
    ]}))
elif "get" in args and "deployments" in args:
    print(json.dumps({"items": [{
        "metadata": {"name": "banking-gateway", "generation": 1},
        "spec": {"replicas": 1},
        "status": {"observedGeneration": 1, "updatedReplicas": 1, "readyReplicas": 1, "replicas": 1},
    }]}))
elif "get" in args and "pods" in args:
    print('{"items":[]}')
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

    def test_setup_reclaims_expired_ci_and_disables_migrations_before_seeding(self):
        result, calls = self.run_manager("create")
        self.assertEqual(result.returncode, 0, result.stderr)
        deletes = [call for call in calls if "delete" in call]
        self.assertEqual(len(deletes), 1)
        self.assertIn("--field-selector=metadata.name=banking-ci-30-1", deletes[0])
        self.assertIn("--selector=quality.speedscale.com/owner=demo-infra", deletes[0])
        patches = [(index, call) for index, call in enumerate(calls) if "patch" in call]
        targets = [call[call.index("patch") + 1:call.index("--type=merge")] for _, call in patches]
        self.assertEqual(targets, [
            ["configmap/banking-accounts-config"],
            ["configmap/banking-transactions-config"],
            ["configmap/banking-user-config"],
            ["job", "seed-user-pool"],
        ])
        for _, call in patches[:-1]:
            self.assertIn('{"data":{"SPRING_FLYWAY_ENABLED":"false"}}', call)
        restart = next(index for index, call in enumerate(calls) if "restart" in call)
        rollouts = [(index, call) for index, call in enumerate(calls) if "status" in call]
        self.assertEqual(len(rollouts), 2)
        self.assertEqual(rollouts[0][1][-2:], ["deployments", "--timeout=21m"])
        self.assertEqual(rollouts[1][1][-1], "--timeout=10m")
        self.assertTrue(rollouts[0][0] < patches[0][0])
        self.assertTrue(patches[2][0] < restart < patches[3][0])
        self.assertTrue(restart < rollouts[1][0] < patches[3][0])
        self.assertEqual(calls[-1][0:2], ["--context", "do-nyc1-dev-decoy"])
        self.assertIn(NAMESPACE, calls[-1])

    def test_render_targets_the_attempt_namespace(self):
        result, calls = self.run_manager("render")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(len(calls), 1)
        self.assertEqual(calls[0][0], "kustomize")
        self.assertTrue(result.stdout.endswith(f"\nnamespace: {NAMESPACE}\n"))


if __name__ == "__main__":
    unittest.main()
