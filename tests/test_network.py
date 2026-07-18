#!/usr/bin/env python3

import json
import os
from pathlib import Path
import subprocess
import tempfile
import textwrap
import unittest


REPOSITORY = Path(__file__).resolve().parents[1]
SCRIPT = REPOSITORY / "ubuntu-to-talos.sh"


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

            resolvectl_program = "#!/bin/sh\nprintf 'Link 2 (eno1): %s\\n' \"$FIXTURE_DNS\"\n"
            (bin_dir / "resolvectl").write_text(resolvectl_program, encoding="utf-8")
            (bin_dir / "resolvectl").chmod(0o755)

            if not inspect_only:
                curl_program = textwrap.dedent(
                    """\
                    #!/usr/bin/env python3
                    import json
                    from pathlib import Path
                    import sys

                    arguments = sys.argv[1:]
                    url = arguments[-1]
                    if "--output" in arguments:
                        output = Path(arguments[arguments.index("--output") + 1])
                        output.write_bytes(("fake asset from " + url + "\\n").encode())
                    elif url.endswith("/versions"):
                        print(json.dumps(["v1.13.6"]))
                    elif url.endswith("/extensions/official"):
                        print(json.dumps([
                            {"name": "siderolabs/kata-containers"},
                            {"name": "siderolabs/iscsi-tools"},
                            {"name": "siderolabs/util-linux-tools"},
                        ]))
                    elif url.endswith("/schematics"):
                        print(json.dumps({"id": "a" * 64}))
                    elif "/cmdline-metal-amd64" in url:
                        print("talos.platform=metal slab_nomerge pti=on")
                    else:
                        print("unexpected URL", url, file=sys.stderr)
                        raise SystemExit(3)
                    """
                )
                (bin_dir / "curl").write_text(curl_program, encoding="utf-8")
                (bin_dir / "curl").chmod(0o755)
                (bin_dir / "id").write_text("#!/bin/sh\necho 0\n", encoding="utf-8")
                (bin_dir / "id").chmod(0o755)
                (bin_dir / "kexec").write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
                (bin_dir / "kexec").chmod(0o755)
                # A distinctive failure proves the script reached the final reboot boundary.
                (bin_dir / "systemctl").write_text("#!/bin/sh\nexit 77\n", encoding="utf-8")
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
        self.assertIn("kind: DHCPv4Config", result.stdout)
        self.assertNotIn("kind: ResolverConfig", result.stdout)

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

    def test_factory_and_installer_integration(self):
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
        expected_image = f"factory.talos.dev/metal-installer/{'a' * 64}:v1.13.6"
        self.assertIn(f"image: {expected_image}", result.stdout)
        self.assertNotIn("image: https://factory.talos.dev", result.stdout)
        self.assertIn("talos.platform=metal slab_nomerge pti=on", result.stdout)
        self.assertIn("Starting Talos now", result.stdout)


if __name__ == "__main__":
    unittest.main(verbosity=2)
