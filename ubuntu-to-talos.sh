#!/bin/sh

set -eu

PROGRAM=${0##*/}

# BEGIN MANAGED TALOS IMAGE
# Updated by ./update-talos-image.sh; do not edit this block manually.
TALOS_VERSION=v1.13.7
TALOS_SCHEMATIC_ID=14025444ce49a204f4a79e7929e47136f171921817a2f91b3e6242f1ac506492
TALOS_INSTALLER_IMAGE=factory.talos.dev/metal-installer/14025444ce49a204f4a79e7929e47136f171921817a2f91b3e6242f1ac506492:v1.13.7
TALOS_KERNEL_URL=https://factory.talos.dev/image/14025444ce49a204f4a79e7929e47136f171921817a2f91b3e6242f1ac506492/v1.13.7/kernel-amd64
TALOS_KERNEL_SHA256=727b8750b0a0c8cb646edfc76e023fd14315575d5fab15745d02478f433b7b88
TALOS_INITRAMFS_URL=https://factory.talos.dev/image/14025444ce49a204f4a79e7929e47136f171921817a2f91b3e6242f1ac506492/v1.13.7/initramfs-amd64.xz
TALOS_INITRAMFS_SHA256=05f087d7ab95cd9aabb13dd83442231da6cd4545f4e066d4c7184107501d819a
TALOS_BASE_CMDLINE='talos.platform=metal console=tty0 init_on_alloc=1 slab_nomerge pti=on consoleblank=0 nvme_core.io_timeout=4294967295 printk.devkmsg=on selinux=1 module.sig_enforce=1 proc_mem.force_override=never'
# END MANAGED TALOS IMAGE

YES=0
INSPECT_ONLY=0
WORK_DIR=

say() {
    printf '%s\n' "$*"
}

die() {
    printf '%s: error: %s\n' "$PROGRAM" "$*" >&2
    exit 1
}

usage() {
    cat <<'EOF'
Usage: ubuntu-to-talos.sh [--yes] [--inspect-only]

Infer the active Ubuntu IPv4 configuration and kexec into Talos maintenance
mode using pinned, prebuilt Kata + Longhorn Image Factory assets.

  --yes           skip the final KEXEC confirmation
  --inspect-only  print inferred network configuration; do not use the network,
                  install packages, download Talos, or kexec
  -h, --help      show this help

Environment:
  TALOS_HOSTNAME  override the hostname copied from /etc/hostname
EOF
}

# shellcheck disable=SC2329 # invoked by the EXIT trap
cleanup() {
    if [ -n "${WORK_DIR:-}" ]; then
        case "$WORK_DIR" in
            /var/tmp/talos-kexec.*|/tmp/talos-kexec.*)
                rm -rf -- "$WORK_DIR"
                ;;
        esac
    fi
}

trap cleanup EXIT
trap 'exit 130' INT TERM HUP

while [ "$#" -gt 0 ]; do
    case "$1" in
        --yes)
            YES=1
            ;;
        --inspect-only)
            INSPECT_ONLY=1
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            usage >&2
            die "unknown argument: $1"
            ;;
    esac
    shift
done

[ "$(uname -m)" = x86_64 ] || die "only amd64/x86_64 servers are supported"

OS_RELEASE=${TALOS_UTILS_OS_RELEASE:-/etc/os-release}
[ -r "$OS_RELEASE" ] || die "cannot read $OS_RELEASE"
grep -Eq '^ID=("?ubuntu"?)$' "$OS_RELEASE" || die "this script only supports Ubuntu"

command -v ip >/dev/null 2>&1 || die "the ip command is required"
command -v python3 >/dev/null 2>&1 || die "python3 is required (it is included with Ubuntu Server)"

if [ "$INSPECT_ONLY" -eq 0 ] && [ "$(id -u)" -ne 0 ]; then
    die "run as root (for example: curl ... | sudo sh)"
fi

WORK_DIR=$(mktemp -d "${TMPDIR:-/var/tmp}/talos-kexec.XXXXXX")
NETWORK_ENV=$WORK_DIR/network.env
NETWORK_DOCUMENTS=$WORK_DIR/talos-network.yaml
NETWORK_SUMMARY=$WORK_DIR/network-summary.txt

python3 - "$NETWORK_ENV" "$NETWORK_DOCUMENTS" "$NETWORK_SUMMARY" <<'PY'
import ipaddress
import json
import os
import pathlib
import re
import shlex
import subprocess
import sys


def fail(message):
    print(f"network inference failed: {message}", file=sys.stderr)
    raise SystemExit(2)


def command_json(arguments):
    try:
        result = subprocess.run(
            arguments,
            check=True,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
        )
    except FileNotFoundError:
        fail(f"required command not found: {arguments[0]}")
    except subprocess.CalledProcessError as error:
        detail = error.stderr.strip() or error.stdout.strip() or f"exit {error.returncode}"
        fail(f"{' '.join(arguments)}: {detail}")

    try:
        return json.loads(result.stdout)
    except json.JSONDecodeError as error:
        fail(f"{' '.join(arguments)} returned invalid JSON: {error}")


def rooted(path, env_name):
    root = pathlib.Path(os.environ.get(env_name, "/"))
    return root / path.lstrip("/")


def detect_install_disk():
    topology = command_json(
        ["lsblk", "--json", "--paths", "--output", "NAME,TYPE,MOUNTPOINTS"]
    )

    root_devices = {}

    def contains_root(node):
        mountpoints = node.get("mountpoints") or []
        if "/" in mountpoints:
            name = node.get("name")
            if name:
                root_devices[str(name)] = str(node.get("type") or "")
            return True
        return any(contains_root(child) for child in node.get("children") or [])

    disks = [
        str(node.get("name"))
        for node in topology.get("blockdevices", [])
        if node.get("type") == "disk" and node.get("name") and contains_root(node)
    ]
    if len(disks) == 1:
        return disks[0]

    if len(disks) > 1 and len(root_devices) == 1:
        root_name, root_type = next(iter(root_devices.items()))
        if root_type.startswith("raid") or root_name.startswith("/dev/md"):
            return disks[0]

    fail(
        "could not uniquely identify the physical disk containing Ubuntu / "
        f"(found {len(disks)} candidates)"
    )


def read_hostname():
    override = os.environ.get("TALOS_HOSTNAME", "").strip()
    if override:
        value = override
    else:
        hostname_file = rooted("/etc/hostname", "TALOS_UTILS_ETC_ROOT")
        try:
            value = hostname_file.read_text(encoding="utf-8").strip()
        except OSError as error:
            fail(f"cannot read {hostname_file}: {error}")

    value = value.lower().rstrip(".")
    if len(value) > 253 or not value:
        fail("hostname is empty or longer than 253 characters")

    labels = value.split(".")
    label_re = re.compile(r"^[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?$")
    if any(not label_re.fullmatch(label) for label in labels):
        fail(f"hostname {value!r} is not a valid DNS hostname; use TALOS_HOSTNAME to override it")

    return value


def usable_dns(value):
    value = value.strip().strip("[](),")
    if "%" in value:
        value = value.split("%", 1)[0]
    try:
        address = ipaddress.ip_address(value)
    except ValueError:
        return None
    if address.version != 4:
        return None
    if address.is_loopback or address.is_link_local or address.is_multicast or address.is_unspecified:
        return None
    return str(address)


def collect_dns(interface):
    found = []

    try:
        result = subprocess.run(
            ["resolvectl", "dns", interface],
            check=True,
            stdout=subprocess.PIPE,
            stderr=subprocess.DEVNULL,
            text=True,
        )
    except (FileNotFoundError, subprocess.CalledProcessError):
        result = None

    if result is not None:
        for token in result.stdout.replace(":", " ", 1).split():
            address = usable_dns(token)
            if address and address not in found:
                found.append(address)

    for path, env_name in (
        ("/run/systemd/resolve/resolv.conf", "TALOS_UTILS_RUN_ROOT"),
        ("/etc/resolv.conf", "TALOS_UTILS_ETC_ROOT"),
    ):
        candidate = rooted(path, env_name)
        try:
            lines = candidate.read_text(encoding="utf-8").splitlines()
        except OSError:
            continue
        for line in lines:
            fields = line.split()
            if len(fields) >= 2 and fields[0] == "nameserver":
                address = usable_dns(fields[1])
                if address and address not in found:
                    found.append(address)

    return found


routes = command_json(["ip", "-j", "-4", "route", "show", "default"])
routes = [route for route in routes if route.get("type", "unicast") == "unicast"]
if not routes:
    fail("no IPv4 default route was found")
if len(routes) != 1:
    fail(f"expected exactly one IPv4 default route, found {len(routes)}")

route = routes[0]
interface = route.get("dev")
if not interface:
    fail("the default route is multipath or has no interface")

links = command_json(["ip", "-j", "-d", "link", "show", "dev", interface])
if len(links) != 1:
    fail(f"could not uniquely inspect default interface {interface}")
link = links[0]

kind = (link.get("linkinfo") or {}).get("info_kind")
if kind:
    fail(f"default interface {interface} is a {kind}; only a plain Ethernet interface is supported")
if link.get("master"):
    fail(f"default interface {interface} is enslaved to {link['master']}")
if link.get("link_type") not in (None, "ether"):
    fail(f"default interface {interface} has unsupported link type {link.get('link_type')}")
if int(link.get("mtu", 1500)) != 1500:
    fail(f"default interface {interface} has MTU {link.get('mtu')}; only MTU 1500 is supported")

current_mac = str(link.get("address", "")).lower()
permanent_mac = str(link.get("permaddr") or current_mac).lower()
mac_re = re.compile(r"^(?:[0-9a-f]{2}:){5}[0-9a-f]{2}$")
if not mac_re.fullmatch(current_mac) or not mac_re.fullmatch(permanent_mac):
    fail(f"default interface {interface} does not have a normal 48-bit Ethernet MAC address")
if current_mac != permanent_mac:
    fail(
        f"default interface {interface} uses spoofed MAC {current_mac} "
        f"(permanent {permanent_mac}); MAC rewriting is not supported"
    )

addresses_output = command_json(["ip", "-j", "-4", "addr", "show", "dev", interface])
if len(addresses_output) != 1:
    fail(f"could not inspect IPv4 addresses on {interface}")

addresses = [
    entry
    for entry in addresses_output[0].get("addr_info", [])
    if entry.get("family") == "inet" and entry.get("scope") == "global"
]
if len(addresses) != 1:
    fail(f"expected exactly one global IPv4 address on {interface}, found {len(addresses)}")

address = addresses[0]
local_ip = str(ipaddress.ip_address(address["local"]))
prefix = int(address["prefixlen"])
if not 0 <= prefix <= 32:
    fail(f"invalid IPv4 prefix length {prefix}")

gateway_value = route.get("gateway") or route.get("via")
if not gateway_value:
    fail("the IPv4 default route has no gateway")
try:
    gateway = str(ipaddress.ip_address(gateway_value))
except ValueError:
    fail(f"invalid IPv4 gateway {gateway_value!r}")
if ipaddress.ip_address(gateway).version != 4:
    fail(f"default gateway {gateway} is not IPv4")

route_interface = route.get("dev")
if route_interface != interface:
    fail("the default route and selected address use different interfaces")

flags = {str(value).lower() for value in address.get("flags", [])}
address_is_dynamic = bool(address.get("dynamic")) or "dynamic" in flags
route_protocol = str(route.get("protocol", route.get("proto", ""))).lower()
route_is_dhcp = route_protocol in {"dhcp", "bootp"}

lease_exists = False
ifindex = link.get("ifindex")
if ifindex is not None:
    lease_path = rooted(f"/run/systemd/netif/leases/{ifindex}", "TALOS_UTILS_RUN_ROOT")
    lease_exists = lease_path.is_file()

mode = "dhcp" if address_is_dynamic or route_is_dhcp or lease_exists else "static"
hostname = read_hostname()
dns = collect_dns(interface)
install_disk = detect_install_disk()
if mode == "static" and not dns:
    fail("no usable IPv4 DNS server was found for the static configuration")

mac_compact = permanent_mac.replace(":", "")
talos_device = f"enx{mac_compact}"
if mode == "dhcp":
    network_cmdline = f"ip={talos_device}:dhcp"
else:
    dns0 = dns[0]
    dns1 = dns[1] if len(dns) > 1 else ""
    network_cmdline = (
        f"ip={local_ip}::{gateway}:{prefix}:{hostname}:{talos_device}:off:{dns0}:{dns1}:"
    )

documents = [
    "apiVersion: v1alpha1",
    "kind: LinkAliasConfig",
    "name: uplink0",
    "selector:",
    f"  match: {json.dumps(f'mac(link.permanent_addr) == {json.dumps(permanent_mac)}')}",
    "---",
]

if mode == "dhcp":
    documents.extend(
        [
            "apiVersion: v1alpha1",
            "kind: DHCPv4Config",
            "name: uplink0",
            "clientIdentifier: mac",
        ]
    )
else:
    documents.extend(
        [
            "apiVersion: v1alpha1",
            "kind: LinkConfig",
            "name: uplink0",
            "up: true",
            "addresses:",
            f"  - address: {local_ip}/{prefix}",
            "routes:",
            f"  - gateway: {gateway}",
        ]
    )
    documents.extend(["---", "apiVersion: v1alpha1", "kind: ResolverConfig", "nameservers:"])
    for nameserver in dns:
        documents.append(f"  - address: {nameserver}")

documents.extend(
    [
        "---",
        "apiVersion: v1alpha1",
        "kind: HostnameConfig",
        f"hostname: {json.dumps(hostname)}",
    ]
)

summary = [
    f"Ubuntu interface : {interface}",
    f"Install disk     : {install_disk}",
    f"Permanent MAC    : {permanent_mac}",
    f"Talos MAC alias  : {talos_device}",
    f"IPv4 mode       : {mode}",
    f"IPv4 address    : {local_ip}/{prefix}",
    f"IPv4 gateway    : {gateway}",
    f"DNS             : {', '.join(dns) if dns else 'from DHCP'}",
    f"Hostname        : {hostname}",
    f"Kernel network  : {network_cmdline}",
]

env_values = {
    "UBUNTU_INTERFACE": interface,
    "INSTALL_DISK": install_disk,
    "MAC_ADDRESS": permanent_mac,
    "TALOS_DEVICE": talos_device,
    "IPV4_MODE": mode,
    "IPV4_ADDRESS": local_ip,
    "IPV4_PREFIX": str(prefix),
    "IPV4_GATEWAY": gateway,
    "HOSTNAME_VALUE": hostname,
    "NETWORK_CMDLINE": network_cmdline,
}

pathlib.Path(sys.argv[1]).write_text(
    "".join(f"{key}={shlex.quote(value)}\n" for key, value in env_values.items()),
    encoding="utf-8",
)
pathlib.Path(sys.argv[2]).write_text("\n".join(documents) + "\n", encoding="utf-8")
pathlib.Path(sys.argv[3]).write_text("\n".join(summary) + "\n", encoding="utf-8")
PY

# This file is generated by Python with shlex.quote, so every value is one safely
# quoted shell word.
# shellcheck disable=SC1090
. "$NETWORK_ENV"

say
say "Detected supported Ubuntu network configuration:"
cat "$NETWORK_SUMMARY"
if [ "$IPV4_MODE" = dhcp ]; then
    say
    say "DHCP note: Talos can receive a different address than Ubuntu."
    say "If the old address stops responding, find the lease for MAC $MAC_ADDRESS."
fi
say
say "Talos network/hostname documents to append to this node's machine YAML:"
say "-----------------------------------------------------------------------"
cat "$NETWORK_DOCUMENTS"
say "-----------------------------------------------------------------------"
say
say "Talos installer image (machine.install.image):"
say "$TALOS_INSTALLER_IMAGE"

if [ "$INSPECT_ONLY" -eq 1 ]; then
    say
    say "Inspection only: no downloads or system changes were made."
    exit 0
fi

command -v curl >/dev/null 2>&1 || die "curl is required"

curl_file() {
    url=$1
    destination=$2
    curl --proto '=https' --tlsv1.2 -fL \
        --retry 5 --retry-all-errors --retry-delay 5 --connect-timeout 15 \
        --output "$destination" "$url"
    [ -s "$destination" ] || die "downloaded an empty file from $url"
}

INSTALLER_PATCH=$WORK_DIR/installer.patch.yaml
cat >"$INSTALLER_PATCH" <<EOF
machine:
  install:
    disk: $INSTALL_DISK
    image: $TALOS_INSTALLER_IMAGE
EOF

FULL_CMDLINE="$TALOS_BASE_CMDLINE $NETWORK_CMDLINE talos.hostname=$HOSTNAME_VALUE"

say
say "Machine installer patch (merge into the primary generated machine config):"
say "-----------------------------------------------------------------------"
cat "$INSTALLER_PATCH"
say "-----------------------------------------------------------------------"
say
say "Pinned Talos release: $TALOS_VERSION"
say "Image Factory schematic: $TALOS_SCHEMATIC_ID"
say "Extensions: kata-containers, iscsi-tools, util-linux-tools"
say "Full kexec command line:"
say "$FULL_CMDLINE"

KERNEL=$WORK_DIR/kernel-amd64
INITRAMFS=$WORK_DIR/initramfs-amd64.xz

say
say "Downloading pinned Talos kernel and extended initramfs..."
curl_file "$TALOS_KERNEL_URL" "$KERNEL"
curl_file "$TALOS_INITRAMFS_URL" "$INITRAMFS"

verify_sha256() {
    expected=$1
    file=$2
    actual=$(sha256sum "$file" | awk '{print $1}')
    [ "$actual" = "$expected" ] || \
        die "SHA-256 mismatch for ${file##*/}: expected $expected, got $actual"
}

command -v sha256sum >/dev/null 2>&1 || die "sha256sum is required"
verify_sha256 "$TALOS_KERNEL_SHA256" "$KERNEL"
verify_sha256 "$TALOS_INITRAMFS_SHA256" "$INITRAMFS"
say "Pinned SHA-256 checksums verified."

if [ "$YES" -eq 0 ]; then
    say
    say "The next step ends this SSH session and boots Talos maintenance mode."
    say "Ubuntu is not erased by kexec, but applying the Talos machine config can wipe the install disk."
    printf "Type KEXEC to continue: " >/dev/tty
    IFS= read -r answer </dev/tty || die "could not read confirmation from /dev/tty (use --yes if intentional)"
    [ "$answer" = KEXEC ] || die "confirmation did not match; nothing was booted"
fi

if ! command -v kexec >/dev/null 2>&1; then
    say "Installing Ubuntu kexec-tools..."
    export DEBIAN_FRONTEND=noninteractive
    apt-get update -qq
    apt-get install -y -qq kexec-tools
fi

say "Loading the Talos kernel..."
KEXEC_ERROR=$WORK_DIR/kexec-error.txt
if kexec -s -l "$KERNEL" --initrd="$INITRAMFS" --command-line="$FULL_CMDLINE" 2>"$KEXEC_ERROR"; then
    :
elif kexec -l "$KERNEL" --initrd="$INITRAMFS" --command-line="$FULL_CMDLINE" 2>>"$KEXEC_ERROR"; then
    :
else
    cat "$KEXEC_ERROR" >&2
    die "kexec could not load the Talos kernel; Secure Boot/lockdown is a common cause. Ubuntu is still running"
fi

say "Starting Talos now. This connection will close."
sync
if command -v systemctl >/dev/null 2>&1; then
    # A normal shutdown can hang indefinitely on an unrelated Ubuntu service.
    # --force skips per-service stops while still killing processes and
    # unmounting or remounting filesystems read-only before kexec.
    systemctl --force kexec
fi
kexec -e
die "kexec returned without starting Talos"
