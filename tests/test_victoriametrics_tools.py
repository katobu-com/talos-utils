#!/usr/bin/env python3

import json
import os
from pathlib import Path
import subprocess
import tempfile
import textwrap
import unittest


REPOSITORY = Path(__file__).resolve().parents[1]
MAIN_SCRIPT = REPOSITORY / "tools" / "victoriametrics" / "install-main.sh"
AGENT_SCRIPT = REPOSITORY / "tools" / "victoriametrics" / "install-agent.sh"


class VictoriaMetricsToolTests(unittest.TestCase):
    def make_environment(self, root):
        bin_dir = root / "bin"
        capture_dir = root / "capture"
        bin_dir.mkdir()
        capture_dir.mkdir()

        kubectl = textwrap.dedent(
            """\
            #!/usr/bin/env python3
            import json
            import os
            from pathlib import Path
            import shutil
            import sys

            arguments = sys.argv[1:]
            capture = Path(os.environ["CAPTURE_DIR"])
            with (capture / "kubectl.log").open("a", encoding="utf-8") as stream:
                stream.write(json.dumps(arguments) + "\\n")

            if arguments[:2] == ["config", "get-contexts"]:
                print("main-cluster")
                print("agent-cluster")
                raise SystemExit

            if arguments and arguments[0] == "config" and "view" in arguments:
                context = arguments[arguments.index("--context") + 1]
                print(f"https://api.{context}.example.test:6443", end="")
                raise SystemExit

            if "create" in arguments and "namespace" in arguments:
                namespace = arguments[arguments.index("namespace") + 1]
                print("apiVersion: v1")
                print("kind: Namespace")
                print("metadata:")
                print(f"  name: {namespace}")
                raise SystemExit

            if "apply" in arguments:
                source = arguments[arguments.index("-f") + 1]
                if source == "-":
                    (capture / "stdin-apply.yaml").write_text(
                        sys.stdin.read(),
                        encoding="utf-8",
                    )
                else:
                    document = json.loads(Path(source).read_text(encoding="utf-8"))
                    kind = document["kind"].lower()
                    shutil.copyfile(source, capture / f"{kind}.json")
                print("configured")
                raise SystemExit

            if "get" in arguments:
                target = arguments[arguments.index("get") + 1]
                output = ""
                if target.startswith("secret/"):
                    output = "c2VjcmV0LXRva2Vu"
                elif target == "service/vmauth-victoria-metrics":
                    expression = arguments[-1] if arguments else ""
                    if "hostname" in expression:
                        output = "vm.example.test"
                    elif "port" in expression:
                        output = "8427"
                elif "," in target:
                    output = "NAME READY\\ncollectors true\\n"
                print(output, end="")
                raise SystemExit

            print("unexpected kubectl arguments", arguments, file=sys.stderr)
            raise SystemExit(9)
            """
        )
        (bin_dir / "kubectl").write_text(kubectl, encoding="utf-8")
        (bin_dir / "kubectl").chmod(0o755)

        helm = textwrap.dedent(
            """\
            #!/usr/bin/env python3
            import json
            import os
            from pathlib import Path
            import shutil
            import sys

            arguments = sys.argv[1:]
            capture = Path(os.environ["CAPTURE_DIR"])
            with (capture / "helm.log").open("a", encoding="utf-8") as stream:
                stream.write(json.dumps(arguments) + "\\n")

            if arguments and arguments[0] == "upgrade":
                value_files = [
                    arguments[index + 1]
                    for index, value in enumerate(arguments)
                    if value == "--values"
                ]
                shutil.copyfile(value_files[-1], capture / "runtime-values.json")
            """
        )
        (bin_dir / "helm").write_text(helm, encoding="utf-8")
        (bin_dir / "helm").chmod(0o755)

        environment = os.environ.copy()
        environment.update(
            {
                "PATH": f"{bin_dir}:{environment['PATH']}",
                "CAPTURE_DIR": str(capture_dir),
                "TMPDIR": str(root),
            }
        )
        return environment, capture_dir

    def run_script(self, script, standard_input, *, extra_environment=None):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        root = Path(temporary.name)
        environment, capture = self.make_environment(root)
        if extra_environment:
            environment.update(extra_environment)
        result = subprocess.run(
            ["sh", str(script)],
            input=standard_input,
            env=environment,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
        )
        return result, capture

    def test_main_installer_lists_and_pins_the_selected_context(self):
        result, capture = self.run_script(
            MAIN_SCRIPT,
            "1\nmain-cluster\n",
        )

        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("1) main-cluster", result.stdout)
        self.assertIn("2) agent-cluster", result.stdout)
        self.assertIn("API server: https://api.main-cluster.example.test:6443", result.stdout)

        helm_calls = [
            json.loads(line)
            for line in (capture / "helm.log").read_text(encoding="utf-8").splitlines()
        ]
        upgrade = next(call for call in helm_calls if call[0] == "upgrade")
        self.assertEqual(upgrade[upgrade.index("--kube-context") + 1], "main-cluster")
        self.assertEqual(upgrade[upgrade.index("--version") + 1], "0.87.0")

        runtime = json.loads(
            (capture / "runtime-values.json").read_text(encoding="utf-8")
        )
        self.assertEqual(
            runtime["vmagent"]["spec"]["externalLabels"]["cluster"],
            "main-cluster",
        )
        self.assertEqual(
            runtime["vlagent"]["spec"]["k8sCollector"]["extraFields"],
            "cluster=main-cluster",
        )

    def test_agent_installer_registers_authenticated_metric_and_log_routes(self):
        result, capture = self.run_script(
            AGENT_SCRIPT,
            "1\n2\nmain-cluster\n",
            extra_environment={"VM_WRITE_URL": "https://vm.example.test/"},
        )

        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("Verified main stack:", result.stdout)
        self.assertIn("Agent stack is installed and registered.", result.stdout)

        vmuser = json.loads((capture / "vmuser.json").read_text(encoding="utf-8"))
        self.assertEqual(vmuser["spec"]["tokenRef"]["key"], "token")
        routes = {
            route["crd"]["kind"]: route["paths"]
            for route in vmuser["spec"]["targetRefs"]
        }
        self.assertEqual(routes["VMSingle"], ["/api/v1/write"])
        self.assertEqual(routes["VLSingle"], ["/insert/.*"])
        self.assertEqual(
            vmuser["metadata"]["annotations"][
                "observability.katobu.com/source-context"
            ],
            "agent-cluster",
        )

        secret = json.loads((capture / "secret.json").read_text(encoding="utf-8"))
        self.assertEqual(secret["data"]["token"], "c2VjcmV0LXRva2Vu")

        runtime = json.loads(
            (capture / "runtime-values.json").read_text(encoding="utf-8")
        )
        self.assertEqual(
            runtime["external"]["vm"]["write"]["url"],
            "https://vm.example.test/api/v1/write",
        )
        self.assertEqual(
            runtime["external"]["vl"]["write"]["url"],
            "https://vm.example.test/insert/native",
        )
        self.assertEqual(
            runtime["vmagent"]["spec"]["externalLabels"]["cluster"],
            "agent-cluster",
        )

        helm_calls = [
            json.loads(line)
            for line in (capture / "helm.log").read_text(encoding="utf-8").splitlines()
        ]
        upgrade = next(call for call in helm_calls if call[0] == "upgrade")
        self.assertEqual(upgrade[upgrade.index("--kube-context") + 1], "agent-cluster")

    def test_agent_installer_changes_nothing_when_main_confirmation_is_wrong(self):
        result, capture = self.run_script(
            AGENT_SCRIPT,
            "1\n2\nwrong-main\n",
            extra_environment={"VM_WRITE_URL": "https://vm.example.test"},
        )

        self.assertNotEqual(result.returncode, 0)
        self.assertIn("no changes were made", result.stderr)
        self.assertFalse((capture / "vmuser.json").exists())
        helm_calls = [
            json.loads(line)
            for line in (capture / "helm.log").read_text(encoding="utf-8").splitlines()
        ]
        self.assertFalse(any(call[0] == "upgrade" for call in helm_calls))


if __name__ == "__main__":
    unittest.main(verbosity=2)
