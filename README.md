# talos-utils

Small utilities for moving existing servers to [Talos Linux](https://www.talos.dev/).

## Ubuntu to Talos

`ubuntu-to-talos.sh` converts a running Ubuntu Server into a Talos machine in two stages:

1. It safely inspects the active IPv4 configuration, builds a MAC-bound Talos kernel command line, and prints the equivalent Talos machine configuration documents.
2. After explicit confirmation, it downloads a pinned, already-generated Talos kernel and extended initramfs from the official Image Factory, verifies their SHA-256 checksums, and starts them with `kexec`. Talos comes up in maintenance mode, ready for `talosctl apply-config --insecure` from another computer. With DHCP it may receive a different address; use the printed permanent MAC to find its new lease.

The script does **not** write Talos to disk itself. Disk installation begins only when you apply a machine configuration containing `machine.install`.

The Ubuntu execution path makes only two Image Factory requests: one for the
kernel and one for the initramfs. It does not create a schematic, list versions
or extensions, or wait for image generation.

### One-copy-paste use

```sh
curl --proto '=https' --tlsv1.2 -fsSL \
  https://raw.githubusercontent.com/katobu-com/talos-utils/main/ubuntu-to-talos.sh \
  | sudo sh
```

The script prints two pieces that must be added to the generated configuration for that node before it is applied:

- modern `LinkAliasConfig`, `LinkConfig`/`DHCPv4Config`, resolver, and hostname documents;
- a `machine.install` patch containing the detected Ubuntu system disk and an
  image pointing at the same custom Image Factory schematic.

The custom installer patch matters: without it, Talos would boot the extended maintenance initramfs and then install a normal image without the extensions.

### Included extensions

The Image Factory schematic contains:

- `siderolabs/kata-containers` for the Kata containerd runtime;
- `siderolabs/iscsi-tools` for Longhorn's iSCSI frontend;
- `siderolabs/util-linux-tools` for the host utilities used by Longhorn.

The release and every artifact URL are pinned in `ubuntu-to-talos.sh`; they are
not runtime options on the Ubuntu machine.

### Refreshing the pinned Talos image

Run the maintenance script from this repository on macOS when the base Talos
release needs to change. It requires `curl`, `python3`, and either `shasum`
(included with macOS) or `sha256sum`:

```sh
./update-talos-image.sh v1.13.6
```

With no argument, it rebuilds the version currently pinned in
`ubuntu-to-talos.sh`:

```sh
./update-talos-image.sh
```

The refresh script:

- checks that the Talos version and all three fixed extensions are available;
- submits the fixed schematic to Image Factory;
- downloads the kernel and extended initramfs on the Mac, forcing their
  expensive first generation to happen there;
- fetches the matching base kernel command line and computes both SHA-256
  checksums;
- atomically replaces the managed image block in `ubuntu-to-talos.sh` only
  after every step succeeds.

Review and commit the resulting `ubuntu-to-talos.sh` diff. Subsequent Ubuntu
machines then download the cached artifacts directly.

### Supported Ubuntu network shape

The script is intentionally conservative. It accepts only:

- Ubuntu on `amd64`/`x86_64`;
- one plain Ethernet interface carrying the only IPv4 default route;
- exactly one global IPv4 address on that interface;
- DHCPv4 or a static IPv4 address, prefix, gateway, and DNS configuration;
- MTU 1500;
- an unmodified 48-bit permanent MAC address.

It refuses bonds, bridges, VLANs, teams, VRFs, multipath/multiple default routes, multiple global IPv4 addresses, MAC spoofing, non-Ethernet links, and custom MTUs. Refusal happens while Ubuntu is still running.

The boot parameter uses Talos's `enx<MAC>` link resolver, for example `enx1e00ac00042a`, rather than trusting that Ubuntu and Talos will choose the same interface name. The generated `LinkAliasConfig` independently selects the permanent MAC in the installed machine configuration.

### Inspect without changing anything

```sh
curl --proto '=https' --tlsv1.2 -fsSL \
  https://raw.githubusercontent.com/katobu-com/talos-utils/main/ubuntu-to-talos.sh \
  | sh -s -- --inspect-only
```

This mode only runs local read-only inspection. It does not contact Image Factory, install `kexec-tools`, download assets, or boot another kernel.

### Applying the node configuration

Prepare the node's complete machine YAML on your administration computer, incorporating everything printed by the script. After the SSH session closes, find the Talos address (for DHCP, check the lease belonging to the printed permanent MAC) and apply the config:

```sh
talosctl apply-config --insecure --nodes <node-ip> --file <node-machine.yaml>
```

The generated installer patch selects the disk containing Ubuntu's `/`. If `/`
is on a Linux software RAID (md) device, it selects the first physical member
disk reported by `lsblk`.
Confirm the printed disk before applying the config.

## Multi-cluster observability

[`tools/victoriametrics`](tools/victoriametrics) contains pinned Helm values and
guarded installers for a central VictoriaMetrics + VictoriaLogs + Grafana stack
and metrics/log agents in additional Kubernetes clusters.

The main installer asks for one kubectl context. The agent installer asks for
the main and agent contexts, verifies the selected main stack, and requires the
exact main context name before it registers the agent and makes changes.

See [`tools/victoriametrics/README.md`](tools/victoriametrics/README.md) for
requirements, resource estimates, network setup, and usage.

### Secure Boot

Ubuntu kernel lockdown may reject a raw kexec kernel when Secure Boot is enabled. The script first tries the newer `kexec_file_load` path and then the legacy path. If both fail, it reports the kernel error and leaves Ubuntu running.

## Development

Run the local tests with:

```sh
python3 -m unittest discover -s tests -v
sh -n ubuntu-to-talos.sh update-talos-image.sh \
  tools/victoriametrics/install-main.sh \
  tools/victoriametrics/install-agent.sh
```

## License

MIT
