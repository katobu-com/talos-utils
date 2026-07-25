# Multi-cluster VictoriaMetrics

This directory installs a central community observability stack and lightweight
collectors in additional Kubernetes clusters. It uses the pinned
`victoria-metrics-k8s-stack` chart version `0.87.0`.

The main stack contains:

- VMSingle for metrics and VLSingle for logs, both with 30-day retention;
- VMAgent and VLAgent for collection from the main cluster;
- Grafana with VictoriaMetrics datasource plugins and multi-cluster dashboards;
- VMAlert, Alertmanager, kube-state-metrics, and node-exporter;
- an authenticated VMAuth `LoadBalancer` used by remote clusters.

An agent cluster contains VMAgent, VLAgent, kube-state-metrics, node-exporter,
and the VictoriaMetrics operator. It does not contain storage, Grafana, or
alerting. The agents push data to the main cluster; the main cluster does not
need network access to Kubernetes APIs in the agent clusters.

## Requirements

- Helm 3.14 or newer;
- `kubectl` with contexts for all target clusters;
- Python 3;
- a default StorageClass in the main cluster;
- network reachability from every agent cluster to the main VMAuth endpoint.

Both scripts show all configured contexts, use explicit context arguments for
every command, and never change the current kubectl context.

## Install the main stack

```sh
./tools/victoriametrics/install-main.sh
```

Select the main context and type its exact name to confirm. The script installs
into the `monitoring` namespace by default. It requests 50 Gi for metrics,
100 Gi for logs, and 10 Gi for Grafana.

The main stack exposes VMAuth with a `LoadBalancer` Service. If the environment
does not assign it an address, expose `vmauth-victoria-metrics` through a
reachable ingress or private network address before adding an agent.
Unauthenticated VMAuth routing is disabled.

## Add an agent cluster

```sh
./tools/victoriametrics/install-agent.sh
```

The script asks for two contexts: the existing main stack and the agent target.
Before making changes, it verifies the main Helm release, VMSingle, VLSingle,
VMAuth, and their Services. It prints both API servers and requires the exact
main context name to be typed again.

If VMAuth has no detected LoadBalancer address, provide the externally
reachable base URL:

```sh
VM_WRITE_URL=https://vm.example.com \
  ./tools/victoriametrics/install-agent.sh
```

For each agent context, the script:

1. creates or reuses a random bearer token;
2. creates a write-only VMUser in the main cluster, routing metrics to VMSingle
   and logs to VLSingle;
3. copies only that token into the agent cluster;
4. installs VMAgent and VLAgent with a `cluster` label/field matching the
   selected context.

Rerunning the script is an in-place Helm upgrade and reuses the existing token.

## Resource estimate

The values set explicit memory requests and limits. Approximate requested
memory is:

| Installation | Fixed request | Per-node request | Practical small-cluster allowance |
| --- | ---: | ---: | ---: |
| Main | about 3.2 GiB | about 320 MiB | 6-8 GiB for three nodes |
| Agent | about 512 MiB | about 320 MiB | 2-3 GiB for three nodes |

VLAgent and node-exporter run per node. Actual VictoriaMetrics and VictoriaLogs
memory and disk use depend on ingestion rate, label cardinality, log volume,
query concurrency, and retention. Treat these settings as a starting point and
adjust the requests, limits, PVC sizes, and retention after observing the
deployment.

The namespace and release names can be changed with `VM_NAMESPACE`,
`VM_MAIN_RELEASE`, and `VM_AGENT_RELEASE`. The checked-in resource names rely
on the default main release layout; use the defaults unless the values and
scripts are updated together.
