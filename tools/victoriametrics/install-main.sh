#!/bin/sh

set -eu

PROGRAM=${0##*/}
SCRIPT_DIR=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
CHART_REPOSITORY=https://victoriametrics.github.io/helm-charts/
CHART=vm/victoria-metrics-k8s-stack
CHART_VERSION=0.87.0
NAMESPACE=${VM_NAMESPACE:-monitoring}
RELEASE=${VM_MAIN_RELEASE:-victoria-metrics}
WORK_DIR=

say() {
    printf '%s\n' "$*"
}

die() {
    printf '%s: error: %s\n' "$PROGRAM" "$*" >&2
    exit 1
}

usage() {
    cat <<EOF
Usage: $PROGRAM

Interactively select a kubectl context and install or upgrade the central
VictoriaMetrics, VictoriaLogs, Grafana, alerting, and local collection stack.
The selected context is never made the current kubectl context.

Environment:
  VM_NAMESPACE     installation namespace (default: monitoring)
  VM_MAIN_RELEASE  Helm release name (default: victoria-metrics)
EOF
}

cleanup() {
    if [ -n "${WORK_DIR:-}" ]; then
        case "$WORK_DIR" in
            /tmp/victoriametrics-main.*|\
            "${TMPDIR:-/tmp}"/victoriametrics-main.*)
                rm -rf -- "$WORK_DIR"
                ;;
        esac
    fi
}

trap cleanup EXIT
trap 'exit 130' INT TERM HUP

case "$#" in
    0) ;;
    1)
        case "$1" in
            -h|--help)
                usage
                exit 0
                ;;
            *)
                usage >&2
                die "unknown argument: $1"
                ;;
        esac
        ;;
    *)
        usage >&2
        die "no arguments are accepted"
        ;;
esac

for command_name in kubectl helm python3; do
    command -v "$command_name" >/dev/null 2>&1 || die "$command_name is required"
done

CONTEXTS=$(kubectl config get-contexts -o name) || die "could not list kubectl contexts"
[ -n "$CONTEXTS" ] || die "no kubectl contexts are configured"

say "Available kubectl contexts:"
printf '%s\n' "$CONTEXTS" | awk '{ printf "  %d) %s\n", NR, $0 }'
printf 'Select the context for the main stack (number or exact name): ' >&2
IFS= read -r SELECTION || die "no context selected"

case "$SELECTION" in
    *[!0-9]*|'')
        MAIN_CONTEXT=$(printf '%s\n' "$CONTEXTS" | grep -Fx "$SELECTION" || true)
        ;;
    *)
        MAIN_CONTEXT=$(printf '%s\n' "$CONTEXTS" | sed -n "${SELECTION}p")
        ;;
esac
[ -n "$MAIN_CONTEXT" ] || die "invalid context selection: $SELECTION"

kubectl --context "$MAIN_CONTEXT" get namespace kube-system >/dev/null ||
    die "cannot reach context $MAIN_CONTEXT"
API_SERVER=$(
    kubectl config view --minify --context "$MAIN_CONTEXT" \
        -o jsonpath='{.clusters[0].cluster.server}'
)

say ""
say "Main stack target:"
say "  Context   : $MAIN_CONTEXT"
say "  API server: $API_SERVER"
say "  Namespace : $NAMESPACE"
say "  Release   : $RELEASE"
printf 'Type the exact context name to confirm: ' >&2
IFS= read -r CONFIRMATION || die "confirmation was not provided"
[ "$CONFIRMATION" = "$MAIN_CONTEXT" ] || die "context confirmation did not match"

WORK_DIR=$(mktemp -d "${TMPDIR:-/tmp}/victoriametrics-main.XXXXXX")
RUNTIME_VALUES=$WORK_DIR/runtime-values.json

python3 - "$MAIN_CONTEXT" "$RUNTIME_VALUES" <<'PY'
import json
import sys

context, destination = sys.argv[1:]
values = {
    "vmagent": {
        "spec": {
            "externalLabels": {
                "cluster": context,
            },
        },
    },
    "vlagent": {
        "spec": {
            "k8sCollector": {
                "extraFields": f"cluster={context}",
            },
        },
    },
}
with open(destination, "w", encoding="utf-8") as stream:
    json.dump(values, stream)
PY

say "Updating the VictoriaMetrics Helm repository..."
helm repo add vm "$CHART_REPOSITORY" --force-update >/dev/null
helm repo update vm >/dev/null

say "Installing the main observability stack into $MAIN_CONTEXT..."
helm upgrade --install "$RELEASE" "$CHART" \
    --version "$CHART_VERSION" \
    --kube-context "$MAIN_CONTEXT" \
    --namespace "$NAMESPACE" \
    --create-namespace \
    --values "$SCRIPT_DIR/main-values.yaml" \
    --values "$RUNTIME_VALUES" \
    --wait \
    --timeout 15m

helm status "$RELEASE" \
    --kube-context "$MAIN_CONTEXT" \
    --namespace "$NAMESPACE" >/dev/null ||
    die "Helm did not report a healthy main release"

say ""
say "Main stack is installed."
kubectl --context "$MAIN_CONTEXT" --namespace "$NAMESPACE" \
    get vmsingle,vlsingle,vmauth,vmagent,vlagent
say ""
say "Remote agents write through the vmauth-victoria-metrics service."
say "Run install-agent.sh next; it validates this release and registers each cluster."
