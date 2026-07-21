#!/usr/bin/env python3

import json
import os
from pathlib import Path
import shlex
import subprocess
import tempfile
import textwrap
import unittest


REPOSITORY = Path(__file__).resolve().parents[1]
SCRIPT = REPOSITORY / "ubuntu-to-talos.sh"


def managed_value(name):
    prefix = f"{name}="
    line = next(
        line for line in SCRIPT.read_text(encoding="utf-8").splitlines() if line.startswith(prefix)
    )
    return shlex.split(line[len(prefix) :])[0]


class NetworkInferenceTests(unittest.TestCase):
    def run_fixture(
        self,
        *,
        route,
        link,
        address,
        dns="1.1.1.1 8.8.8.8",
        lease=False,
        inspect_only=True,
        lsblk=None,
    ):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            bin_dir = root / "bin"
            etc_dir = root / "etc-root" / "etc"
            run_dir = root / "run-root" / "run" / "systemd" / "netif" / "leases"
            fixture_dir = root / "fixtures"
            bin_dir.mkdir()
            etc_dir.mkdir(parents=True)
            run_dir.mkdir(parents=True)
            fixture_dir.mkdir()

            (etc_dir / "hostname").write_text("hv-t-2.kato.red\n", encoding="utf-8")
            (etc_dir / "os-release").write_text('ID=ubuntu\nVERSION_ID="24.04"\n', encoding="utf-8")
            (fixture_dir / "route.json").write_text(json.dumps(route), encoding="utf-8")
            (fixture_dir / "link.json").write_text(json.dumps(link), encoding="utf-8")
            (fixture_dir / "address.json").write_text(json.dumps(address), encoding="utf-8")
            if lsblk is None:
                lsblk = {
                    "blockdevices": [
                        {
                            "name": "/dev/vda",
                            "type": "disk",
                            "mountpoints": [None],
                            "children": [
                                {
                                    "name": "/dev/vda1",
                                    "type": "part",
                                    "mountpoints": ["/"],
                                }
                            ],
                        }
                    ]
                }
            (fixture_dir / "lsblk.json").write_text(
                json.dumps(lsblk),
                encoding="utf-8",
            )

            ip_program = textwrap.dedent(
                """\
                #!/bin/sh
                case " $* " in
                  *" route "*) cat "$FIXTURE_DIR/route.json" ;;
                  *" link "*) cat "$FIXTURE_DIR/link.json" ;;
                  *" addr "*) cat "$FIXTURE_DIR/address.json" ;;
                  *) exit 9 ;;
                esac
                """
            )
            (bin_dir / "ip").write_text(ip_program, encoding="utf-8")
            (bin_dir / "ip").chmod(0o755)
            (bin_dir / "lsblk").write_text(
                '#!/bin/sh\ncat "$FIXTURE_DIR/lsblk.json"\n',
                encoding="utf-8",
            )
            (bin_dir / "lsblk").chmod(0o755)

            resolvectl_program = "#!/bin/sh\nprintf 'Link 2 (eno1): %s\\n' \"$FIXTURE_DNS\"\n"
            (bin_dir / "resolvectl").write_text(resolvectl_program, encoding="utf-8")
            (bin_dir / "resolvectl").chmod(0o755)
            (bin_dir / "uname").write_text("#!/bin/sh\necho x86_64\n", encoding="utf-8")
            (bin_dir / "uname").chmod(0o755)

            if not inspect_only:
                curl_program = textwrap.dedent(
                    """\
                    #!/usr/bin/env python3
                    import os
                    from pathlib import Path
                    import sys

                    arguments = sys.argv[1:]
                    url = arguments[-1]
                    if "--output" not in arguments:
                        print("unexpected non-download request", url, file=sys.stderr)
                        raise SystemExit(3)

                    output = Path(arguments[arguments.index("--output") + 1])
                    if url == os.environ["PINNED_KERNEL_URL"]:
                        output.write_bytes(b"fake pinned kernel\\n")
                    elif url == os.environ["PINNED_INITRAMFS_URL"]:
                        output.write_bytes(b"fake pinned initramfs\\n")
                    else:
                        print("unexpected URL", url, file=sys.stderr)
                        raise SystemExit(3)
                    print("CURL " + url)
                    """
                )
                (bin_dir / "curl").write_text(curl_program, encoding="utf-8")
                (bin_dir / "curl").chmod(0o755)
                sha256sum_program = textwrap.dedent(
                    """\
                    #!/usr/bin/env python3
                    import os
                    from pathlib import Path
                    import sys

                    for name in sys.argv[1:]:
                        if Path(name).name == "kernel-amd64":
                            digest = os.environ["PINNED_KERNEL_SHA256"]
                        elif Path(name).name == "initramfs-amd64.xz":
                            digest = os.environ["PINNED_INITRAMFS_SHA256"]
                        else:
                            print("unexpected file", name, file=sys.stderr)
                            raise SystemExit(3)
                        print(f"{digest}  {name}")
                    """
                )
                (bin_dir / "sha256sum").write_text(sha256sum_program, encoding="utf-8")
                (bin_dir / "sha256sum").chmod(0o755)
                (bin_dir / "id").write_text("#!/bin/sh\necho 0\n", encoding="utf-8")
                (bin_dir / "id").chmod(0o755)
                (bin_dir / "kexec").write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
                (bin_dir / "kexec").chmod(0o755)
                # A distinctive failure proves the script reached the final reboot boundary.
                (bin_dir / "systemctl").write_text(
                    '#!/bin/sh\nprintf \'SYSTEMCTL %s\\n\' "$*"\nexit 77\n',
                    encoding="utf-8",
                )
                (bin_dir / "systemctl").chmod(0o755)

            if lease:
                (run_dir / "2").write_text("ADDRESS=192.0.2.20\n", encoding="utf-8")

            environment = os.environ.copy()
            environment.update(
                {
                    "PATH": f"{bin_dir}:{environment['PATH']}",
                    "FIXTURE_DIR": str(fixture_dir),
                    "FIXTURE_DNS": dns,
                    "TALOS_UTILS_OS_RELEASE": str(etc_dir / "os-release"),
                    "TALOS_UTILS_ETC_ROOT": str(root / "etc-root"),
                    "TALOS_UTILS_RUN_ROOT": str(root / "run-root"),
                    "TMPDIR": str(root),
                    "PINNED_KERNEL_URL": managed_value("TALOS_KERNEL_URL"),
                    "PINNED_KERNEL_SHA256": managed_value("TALOS_KERNEL_SHA256"),
                    "PINNED_INITRAMFS_URL": managed_value("TALOS_INITRAMFS_URL"),
                    "PINNED_INITRAMFS_SHA256": managed_value("TALOS_INITRAMFS_SHA256"),
                }
            )

            arguments = ["sh", str(SCRIPT)]
            arguments.append("--inspect-only" if inspect_only else "--yes")

            return subprocess.run(
                arguments,
                env=environment,
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                text=True,
            )

    @staticmethod
    def plain_link(**overrides):
        value = {
            "ifindex": 2,
            "ifname": "eno1",
            "flags": ["BROADCAST", "MULTICAST", "UP", "LOWER_UP"],
            "mtu": 1500,
            "link_type": "ether",
            "address": "1e:00:ac:00:04:2a",
        }
        value.update(overrides)
        return [value]

    @staticmethod
    def address(*, dynamic=False):
        entry = {
            "family": "inet",
            "local": "46.21.157.122",
            "prefixlen": 29,
            "scope": "global",
        }
        if dynamic:
            entry["dynamic"] = True
        return [{"ifindex": 2, "ifname": "eno1", "addr_info": [entry]}]

    def test_static_ipv4_uses_mac_alias(self):
        result = self.run_fixture(
            route=[
                {
                    "dst": "default",
                    "gateway": "46.21.157.121",
                    "dev": "eno1",
                    "protocol": "static",
                }
            ],
            link=self.plain_link(),
            address=self.address(),
        )

        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("Install disk     : /dev/vda", result.stdout)
        self.assertIn("IPv4 mode       : static", result.stdout)
        self.assertIn(
            "ip=46.21.157.122::46.21.157.121:29:hv-t-2.kato.red:enx1e00ac00042a:off:1.1.1.1:8.8.8.8:",
            result.stdout,
        )
        self.assertIn('mac(link.permanent_addr) == \\"1e:00:ac:00:04:2a\\"', result.stdout)
        self.assertIn("kind: LinkConfig", result.stdout)
        self.assertIn("gateway: 46.21.157.121", result.stdout)

    def test_dhcp_ipv4(self):
        result = self.run_fixture(
            route=[
                {
                    "dst": "default",
                    "gateway": "192.0.2.1",
                    "dev": "eno1",
                    "protocol": "dhcp",
                }
            ],
            link=self.plain_link(),
            address=self.address(dynamic=True),
        )

        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("IPv4 mode       : dhcp", result.stdout)
        self.assertIn("Kernel network  : ip=enx1e00ac00042a:dhcp", result.stdout)
        self.assertIn("Talos can receive a different address", result.stdout)
        self.assertIn("kind: DHCPv4Config", result.stdout)
        self.assertNotIn("kind: ResolverConfig", result.stdout)

    def test_md_root_uses_first_member_disk(self):
        md_root = {
            "name": "/dev/md0",
            "type": "raid1",
            "mountpoints": ["/"],
        }
        result = self.run_fixture(
            route=[{"dst": "default", "gateway": "192.0.2.1", "dev": "eno1"}],
            link=self.plain_link(),
            address=self.address(),
            lsblk={
                "blockdevices": [
                    {
                        "name": "/dev/sda",
                        "type": "disk",
                        "mountpoints": [None],
                        "children": [
                            {
                                "name": "/dev/sda1",
                                "type": "part",
                                "mountpoints": [None],
                                "children": [md_root],
                            }
                        ],
                    },
                    {
                        "name": "/dev/sdb",
                        "type": "disk",
                        "mountpoints": [None],
                        "children": [
                            {
                                "name": "/dev/sdb2",
                                "type": "part",
                                "mountpoints": [None],
                                "children": [md_root],
                            }
                        ],
                    },
                ]
            },
        )

        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("Install disk     : /dev/sda", result.stdout)
        self.assertNotIn("Install disk     : /dev/sdb", result.stdout)

    def test_bond_is_refused(self):
        result = self.run_fixture(
            route=[{"dst": "default", "gateway": "192.0.2.1", "dev": "bond0"}],
            link=self.plain_link(ifname="bond0", linkinfo={"info_kind": "bond"}),
            address=self.address(),
        )

        self.assertNotEqual(result.returncode, 0)
        self.assertIn("is a bond", result.stderr)

    def test_multiple_default_routes_are_refused(self):
        result = self.run_fixture(
            route=[
                {"dst": "default", "gateway": "192.0.2.1", "dev": "eno1", "metric": 100},
                {"dst": "default", "gateway": "198.51.100.1", "dev": "eno2", "metric": 200},
            ],
            link=self.plain_link(),
            address=self.address(),
        )

        self.assertNotEqual(result.returncode, 0)
        self.assertIn("expected exactly one IPv4 default route", result.stderr)

    def test_spoofed_mac_is_refused(self):
        result = self.run_fixture(
            route=[{"dst": "default", "gateway": "192.0.2.1", "dev": "eno1"}],
            link=self.plain_link(permaddr="00:11:22:33:44:55"),
            address=self.address(),
        )

        self.assertNotEqual(result.returncode, 0)
        self.assertIn("uses spoofed MAC", result.stderr)

    def test_static_without_dns_is_refused(self):
        result = self.run_fixture(
            route=[{"dst": "default", "gateway": "192.0.2.1", "dev": "eno1"}],
            link=self.plain_link(),
            address=self.address(),
            dns="127.0.0.53",
        )

        self.assertNotEqual(result.returncode, 0)
        self.assertIn("no usable IPv4 DNS server", result.stderr)

    def test_pinned_assets_and_installer_integration(self):
        result = self.run_fixture(
            route=[
                {
                    "dst": "default",
                    "gateway": "46.21.157.121",
                    "dev": "eno1",
                    "protocol": "static",
                }
            ],
            link=self.plain_link(),
            address=self.address(),
            inspect_only=False,
        )

        self.assertEqual(result.returncode, 77, result.stderr)
        self.assertIn(
            "Talos installer image (machine.install.image):",
            result.stdout,
        )
        self.assertIn(
            managed_value("TALOS_INSTALLER_IMAGE"),
            result.stdout.splitlines(),
        )
        self.assertIn("disk: /dev/vda", result.stdout)
        self.assertIn(f"image: {managed_value('TALOS_INSTALLER_IMAGE')}", result.stdout)
        self.assertNotIn("image: https://factory.talos.dev", result.stdout)
        self.assertIn(managed_value("TALOS_BASE_CMDLINE"), result.stdout)
        downloads = [
            line.removeprefix("CURL ")
            for line in result.stdout.splitlines()
            if line.startswith("CURL ")
        ]
        self.assertEqual(
            downloads,
            [
                managed_value("TALOS_KERNEL_URL"),
                managed_value("TALOS_INITRAMFS_URL"),
            ],
        )
        self.assertNotIn("/versions", result.stdout)
        self.assertNotIn("/schematics", result.stdout)
        self.assertNotIn("/cmdline-metal-", result.stdout)
        self.assertIn("Pinned SHA-256 checksums verified", result.stdout)
        self.assertIn("Starting Talos now", result.stdout)
        self.assertIn("SYSTEMCTL --force kexec", result.stdout)


if __name__ == "__main__":
    unittest.main(verbosity=2)
