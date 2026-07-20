#!/bin/sh

set -eu

PROGRAM=${0##*/}
FACTORY_URL=https://factory.talos.dev
FACTORY_REGISTRY=factory.talos.dev
ARCH=amd64
SCRIPT_DIR=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
TARGET_SCRIPT=$SCRIPT_DIR/ubuntu-to-talos.sh
TEMP_ROOT=${TMPDIR:-/tmp}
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
Usage: update-talos-image.sh [TALOS_VERSION]

Create and prebuild the repository's fixed Talos Image Factory schematic, then
update the managed artifact block in ubuntu-to-talos.sh. If TALOS_VERSION is
omitted, rebuild the version currently pinned in ubuntu-to-talos.sh.

Examples:
  ./update-talos-image.sh
  ./update-talos-image.sh v1.13.6
EOF
}

cleanup() {
    if [ -n "${WORK_DIR:-}" ]; then
        case "$WORK_DIR" in
            /var/tmp/talos-image-update.*|/tmp/talos-image-update.*|\
            "$TEMP_ROOT"/talos-image-update.*)
                rm -rf -- "$WORK_DIR"
                ;;
        esac
    fi
}

trap cleanup EXIT
trap 'exit 130' INT TERM HUP

[ -f "$TARGET_SCRIPT" ] || die "cannot find $TARGET_SCRIPT"

case "$#" in
    0)
        TALOS_VERSION=$(sed -n 's/^TALOS_VERSION=//p' "$TARGET_SCRIPT" | head -n 1)
        ;;
    1)
        case "$1" in
            -h|--help)
                usage
                exit 0
                ;;
        esac
        TALOS_VERSION=$1
        ;;
    *)
        usage >&2
        die "expected zero or one argument"
        ;;
esac

case "$TALOS_VERSION" in
    v[0-9]*.[0-9]*.[0-9]*) ;;
    *) die "Talos version must look like v1.13.6" ;;
esac

command -v curl >/dev/null 2>&1 || die "curl is required"
command -v python3 >/dev/null 2>&1 || die "python3 is required"

WORK_DIR=$(mktemp -d "$TEMP_ROOT/talos-image-update.XXXXXX")
VERSIONS_FILE=$WORK_DIR/versions.json
EXTENSIONS_FILE=$WORK_DIR/extensions.json
SCHEMATIC_FILE=$WORK_DIR/schematic.yaml
SCHEMATIC_RESPONSE=$WORK_DIR/schematic-response.json
CMDLINE_FILE=$WORK_DIR/cmdline
KERNEL_FILE=$WORK_DIR/kernel-amd64
INITRAMFS_FILE=$WORK_DIR/initramfs-amd64.xz

curl_file() {
    url=$1
    destination=$2
    curl --proto '=https' --tlsv1.2 -fL \
        --retry 5 --retry-all-errors --retry-delay 5 --connect-timeout 15 \
        --output "$destination" "$url"
    [ -s "$destination" ] || die "downloaded an empty file from $url"
}

say "Checking Talos $TALOS_VERSION and the fixed system extensions..."
curl_file "$FACTORY_URL/versions" "$VERSIONS_FILE"
curl_file "$FACTORY_URL/version/$TALOS_VERSION/extensions/official" "$EXTENSIONS_FILE"

python3 - "$TALOS_VERSION" "$VERSIONS_FILE" "$EXTENSIONS_FILE" <<'PY'
import json
import sys

version = sys.argv[1]
try:
    with open(sys.argv[2], encoding="utf-8") as stream:
        versions = json.load(stream)
    with open(sys.argv[3], encoding="utf-8") as stream:
        extensions = json.load(stream)
except (OSError, json.JSONDecodeError, TypeError) as error:
    print(f"invalid Image Factory API response: {error}", file=sys.stderr)
    raise SystemExit(1)

if version not in versions:
    print(f"Talos version {version} is not available from Image Factory", file=sys.stderr)
    raise SystemExit(1)

available = {item.get("name") for item in extensions}
required = {
    "siderolabs/kata-containers",
    "siderolabs/iscsi-tools",
    "siderolabs/util-linux-tools",
}
missing = sorted(required - available)
if missing:
    print(f"extensions unavailable for {version}: {', '.join(missing)}", file=sys.stderr)
    raise SystemExit(1)
PY

cat >"$SCHEMATIC_FILE" <<'EOF'
customization:
  systemExtensions:
    officialExtensions:
      - siderolabs/kata-containers
      - siderolabs/iscsi-tools
      - siderolabs/util-linux-tools
EOF

say "Creating the fixed Image Factory schematic..."
curl --proto '=https' --tlsv1.2 -fsSL \
    --retry 5 --retry-all-errors --retry-delay 5 --connect-timeout 15 \
    -H 'Content-Type: application/yaml' \
    --data-binary "@$SCHEMATIC_FILE" \
    --output "$SCHEMATIC_RESPONSE" \
    "$FACTORY_URL/schematics"

SCHEMATIC_ID=$(python3 - "$SCHEMATIC_RESPONSE" <<'PY'
import json
import sys

with open(sys.argv[1], encoding="utf-8") as stream:
    print(json.load(stream).get("id", ""))
PY
)
printf '%s' "$SCHEMATIC_ID" | grep -Eq '^[0-9a-f]{64}$' || \
    die "Image Factory returned an invalid schematic ID"

BASE_URL=$FACTORY_URL/image/$SCHEMATIC_ID/$TALOS_VERSION
INSTALLER_IMAGE=$FACTORY_REGISTRY/metal-installer/$SCHEMATIC_ID:$TALOS_VERSION
KERNEL_URL=$BASE_URL/kernel-$ARCH
INITRAMFS_URL=$BASE_URL/initramfs-$ARCH.xz

say "Downloading the command line and both boot assets."
say "This intentionally waits for Image Factory generation so Ubuntu hosts do not have to."
curl_file "$KERNEL_URL" "$KERNEL_FILE"
curl_file "$INITRAMFS_URL" "$INITRAMFS_FILE"
curl_file "$BASE_URL/cmdline-metal-$ARCH" "$CMDLINE_FILE"

sha256_file() {
    if command -v sha256sum >/dev/null 2>&1; then
        sha256sum "$1" | awk '{print $1}'
    elif command -v shasum >/dev/null 2>&1; then
        shasum -a 256 "$1" | awk '{print $1}'
    else
        die "sha256sum or shasum is required"
    fi
}

KERNEL_SHA256=$(sha256_file "$KERNEL_FILE")
INITRAMFS_SHA256=$(sha256_file "$INITRAMFS_FILE")

python3 - \
    "$TARGET_SCRIPT" \
    "$TALOS_VERSION" \
    "$SCHEMATIC_ID" \
    "$INSTALLER_IMAGE" \
    "$KERNEL_URL" \
    "$KERNEL_SHA256" \
    "$INITRAMFS_URL" \
    "$INITRAMFS_SHA256" \
    "$CMDLINE_FILE" <<'PY'
import os
from pathlib import Path
import re
import shlex
import stat
import sys
import tempfile

(
    target_name,
    version,
    schematic_id,
    installer_image,
    kernel_url,
    kernel_sha256,
    initramfs_url,
    initramfs_sha256,
    cmdline_name,
) = sys.argv[1:]

target = Path(target_name)
cmdline = " ".join(Path(cmdline_name).read_text(encoding="utf-8").split())
if not cmdline:
    raise SystemExit("Image Factory returned an empty kernel command line")

values = {
    "TALOS_VERSION": version,
    "TALOS_SCHEMATIC_ID": schematic_id,
    "TALOS_INSTALLER_IMAGE": installer_image,
    "TALOS_KERNEL_URL": kernel_url,
    "TALOS_KERNEL_SHA256": kernel_sha256,
    "TALOS_INITRAMFS_URL": initramfs_url,
    "TALOS_INITRAMFS_SHA256": initramfs_sha256,
    "TALOS_BASE_CMDLINE": cmdline,
}

block_lines = [
    "# BEGIN MANAGED TALOS IMAGE",
    "# Updated by ./update-talos-image.sh; do not edit this block manually.",
]
block_lines.extend(f"{name}={shlex.quote(value)}" for name, value in values.items())
block_lines.append("# END MANAGED TALOS IMAGE")
replacement = "\n".join(block_lines)

source = target.read_text(encoding="utf-8")
pattern = re.compile(
    r"^# BEGIN MANAGED TALOS IMAGE\n.*?^# END MANAGED TALOS IMAGE$",
    re.MULTILINE | re.DOTALL,
)
updated, count = pattern.subn(replacement, source)
if count != 1:
    raise SystemExit(f"expected one managed image block in {target}, found {count}")

mode = stat.S_IMODE(target.stat().st_mode)
descriptor, temporary_name = tempfile.mkstemp(
    dir=target.parent,
    prefix=f".{target.name}.",
)
try:
    with os.fdopen(descriptor, "w", encoding="utf-8") as stream:
        stream.write(updated)
    os.chmod(temporary_name, mode)
    os.replace(temporary_name, target)
except BaseException:
    try:
        os.unlink(temporary_name)
    except FileNotFoundError:
        pass
    raise
PY

say
say "Updated $TARGET_SCRIPT"
say "Talos version    : $TALOS_VERSION"
say "Schematic ID    : $SCHEMATIC_ID"
say "Install image   : $INSTALLER_IMAGE"
say "Kernel SHA-256  : $KERNEL_SHA256"
say "Initramfs SHA-256: $INITRAMFS_SHA256"
