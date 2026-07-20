#!/usr/bin/env python3

import hashlib
import json
import os
from pathlib import Path
import shlex
import shutil
import subprocess
import tempfile
import textwrap
import unittest


REPOSITORY = Path(__file__).resolve().parents[1]


def managed_value(script, name):
    prefix = f"{name}="
    line = next(
        line for line in script.read_text(encoding="utf-8").splitlines() if line.startswith(prefix)
    )
    return shlex.split(line[len(prefix) :])[0]


class UpdateTalosImageTests(unittest.TestCase):
    def test_refresh_prebuilds_assets_and_rewrites_managed_block(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            bin_dir = root / "bin"
            checkout = root / "checkout"
            bin_dir.mkdir()
            checkout.mkdir()

            target = checkout / "ubuntu-to-talos.sh"
            updater = checkout / "update-talos-image.sh"
            shutil.copy2(REPOSITORY / target.name, target)
            shutil.copy2(REPOSITORY / updater.name, updater)

            log_file = root / "curl.log"
            schematic_id = "b" * 64
            kernel = b"generated kernel\n"
            initramfs = b"generated extended initramfs\n"
            fake_curl = textwrap.dedent(
                f"""\
                #!/usr/bin/env python3
                import json
                import os
                from pathlib import Path
                import sys

                arguments = sys.argv[1:]
                url = arguments[-1]
                output = Path(arguments[arguments.index("--output") + 1])
                with Path(os.environ["CURL_LOG"]).open("a", encoding="utf-8") as stream:
                    stream.write(url + "\\n")

                if url.endswith("/versions"):
                    output.write_text(json.dumps(["v9.9.9"]), encoding="utf-8")
                elif url.endswith("/extensions/official"):
                    output.write_text(json.dumps([
                        {{"name": "siderolabs/kata-containers"}},
                        {{"name": "siderolabs/iscsi-tools"}},
                        {{"name": "siderolabs/util-linux-tools"}},
                    ]), encoding="utf-8")
                elif url.endswith("/schematics"):
                    output.write_text(json.dumps({{"id": "{schematic_id}"}}), encoding="utf-8")
                elif url.endswith("/cmdline-metal-amd64"):
                    output.write_text(
                        "talos.platform=metal slab_nomerge pti=on\\n",
                        encoding="utf-8",
                    )
                elif url.endswith("/kernel-amd64"):
                    output.write_bytes({kernel!r})
                elif url.endswith("/initramfs-amd64.xz"):
                    output.write_bytes({initramfs!r})
                else:
                    print("unexpected URL", url, file=sys.stderr)
                    raise SystemExit(3)
                """
            )
            (bin_dir / "curl").write_text(fake_curl, encoding="utf-8")
            (bin_dir / "curl").chmod(0o755)

            environment = os.environ.copy()
            environment.update(
                {
                    "PATH": f"{bin_dir}:{environment['PATH']}",
                    "CURL_LOG": str(log_file),
                    "TMPDIR": str(root),
                }
            )
            result = subprocess.run(
                ["sh", str(updater), "v9.9.9"],
                env=environment,
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                text=True,
            )

            self.assertEqual(result.returncode, 0, result.stderr)
            base_url = f"https://factory.talos.dev/image/{schematic_id}/v9.9.9"
            installer_image = (
                f"factory.talos.dev/metal-installer/{schematic_id}:v9.9.9"
            )
            self.assertIn(
                f"Install image   : {installer_image}",
                result.stdout,
            )
            self.assertEqual(managed_value(target, "TALOS_VERSION"), "v9.9.9")
            self.assertEqual(managed_value(target, "TALOS_SCHEMATIC_ID"), schematic_id)
            self.assertEqual(
                managed_value(target, "TALOS_INSTALLER_IMAGE"),
                installer_image,
            )
            self.assertEqual(managed_value(target, "TALOS_KERNEL_URL"), f"{base_url}/kernel-amd64")
            self.assertEqual(
                managed_value(target, "TALOS_KERNEL_SHA256"),
                hashlib.sha256(kernel).hexdigest(),
            )
            self.assertEqual(
                managed_value(target, "TALOS_INITRAMFS_URL"),
                f"{base_url}/initramfs-amd64.xz",
            )
            self.assertEqual(
                managed_value(target, "TALOS_INITRAMFS_SHA256"),
                hashlib.sha256(initramfs).hexdigest(),
            )
            self.assertEqual(
                managed_value(target, "TALOS_BASE_CMDLINE"),
                "talos.platform=metal slab_nomerge pti=on",
            )
            self.assertEqual(
                log_file.read_text(encoding="utf-8").splitlines(),
                [
                    "https://factory.talos.dev/versions",
                    "https://factory.talos.dev/version/v9.9.9/extensions/official",
                    "https://factory.talos.dev/schematics",
                    f"{base_url}/kernel-amd64",
                    f"{base_url}/initramfs-amd64.xz",
                    f"{base_url}/cmdline-metal-amd64",
                ],
            )


if __name__ == "__main__":
    unittest.main(verbosity=2)
