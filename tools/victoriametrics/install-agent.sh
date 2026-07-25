#!/bin/sh

set -eu

PROGRAM=${0##*/}
SCRIPT_DIR=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
CHART_REPOSITORY=https://victoriametrics.github.io/helm-charts/
CHART=vm/victoria-metrics-k8s-stack
CHART_VERSION=0.87.0
NAMESPACE=${VM_NAMESPACE:-monitoring}
MAIN_RELEASE=${VM_MAIN_RELEASE:-victoria-metrics}
AGENT_RELEASE=${VM_AGENT_RELEASE:-victoria-metrics-agent}
MAIN_RESOURCE=victoria-metrics
REMOTE_SECRET=victoria-metrics-remote-write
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

Interactively select the main-stack context and a different agent context.
The script verifies the main release, requires an exact main-context
confirmation, registers a bearer-token VMUser there, and installs collectors
that push metrics and logs from the agent cluster.

Environment:
  VM_NAMESPACE       installation namespace (default: monitoring)
  VM_MAIN_RELEASE    main Helm release name (default: victoria-metrics)
  VM_AGENT_RELEASE   agent Helm release name (default: victoria-metrics-agent)
  VM_WRITE_URL       externally reachable VMAuth base URL; prompted if omitted
EOF
}

cleanup() {
    if [ -n "${WORK_DIR:-}" ]; then
        case "$WORK_DIR" in
            /tmp/victoriametrics-agent.*|\
            "${TMPDIR:-/tmp}"/victoriametrics-agent.*)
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

select_context() {
    purpose=$1
    printf 'Select the %s context (number or exact name): ' "$purpose" >&2
    IFS= read -r selection || die "no context selected for $purpose"
    case "$selection" in
        *[!0-9]*|'')
            selected=$(printf '%s\n' "$CONTEXTS" | grep -Fx "$selection" || true)
            ;;
        *)
            selected=$(printf '%s\n' "$CONTEXTS" | sed -n "${selection}p")
            ;;
    esac
    [ -n "$selected" ] || die "invalid context selection for $purpose: $selection"
    printf '%s\n' "$selected"
}

CONTEXTS=$(kubectl config get-contexts -o name) || die "could not list kubectl contexts"
[ -n "$CONTEXTS" ] || die "no kubectl contexts are configured"

say "Available kubectl contexts:"
printf '%s\n' "$CONTEXTS" | awk '{ printf "  %d) %s\n", NR, $0 }'

MAIN_CONTEXT=$(select_context "main-stack")
AGENT_CONTEXT=$(select_context "agent")
[ "$MAIN_CONTEXT" != "$AGENT_CONTEXT" ] ||
    die "the main and agent contexts must be different"

kubectl --context "$MAIN_CONTEXT" get namespace kube-system >/dev/null ||
    die "cannot reach main context $MAIN_CONTEXT"
kubectl --context "$AGENT_CONTEXT" get namespace kube-system >/dev/null ||
    die "cannot reach agent context $AGENT_CONTEXT"

helm status "$MAIN_RELEASE" \
    --kube-context "$MAIN_CONTEXT" \
    --namespace "$NAMESPACE" >/dev/null ||
    die "$MAIN_RELEASE is not a deployed Helm release in $MAIN_CONTEXT/$NAMESPACE"

for resource in \
    "vmsingle/$MAIN_RESOURCE" \
    "vlsingle/$MAIN_RESOURCE" \
    "vmauth/$MAIN_RESOURCE"
do
    kubectl --context "$MAIN_CONTEXT" --namespace "$NAMESPACE" \
        get "$resource" >/dev/null ||
        die "main stack is missing $resource in $MAIN_CONTEXT/$NAMESPACE"
done

for service in \
    "vmsingle-$MAIN_RESOURCE" \
    "vlsingle-$MAIN_RESOURCE" \
    "vmauth-$MAIN_RESOURCE"
do
    kubectl --context "$MAIN_CONTEXT" --namespace "$NAMESPACE" \
        get "service/$service" >/dev/null ||
        die "main stack is missing service/$service in $MAIN_CONTEXT/$NAMESPACE"
done

MAIN_API_SERVER=$(
    kubectl config view --minify --context "$MAIN_CONTEXT" \
        -o jsonpath='{.clusters[0].cluster.server}'
)
AGENT_API_SERVER=$(
    kubectl config view --minify --context "$AGENT_CONTEXT" \
        -o jsonpath='{.clusters[0].cluster.server}'
)

say ""
say "Verified main stack:"
say "  Context   : $MAIN_CONTEXT"
say "  API server: $MAIN_API_SERVER"
say "  Namespace : $NAMESPACE"
say "  Release   : $MAIN_RELEASE"
say "  Storage   : VMSingle + VLSingle"
say "  Gateway   : VMAuth"
say ""
say "Agent target:"
say "  Context   : $AGENT_CONTEXT"
say "  API server: $AGENT_API_SERVER"
say "  Namespace : $NAMESPACE"
say "  Release   : $AGENT_RELEASE"
say ""
printf 'Type the exact MAIN context name to confirm it is correct: ' >&2
IFS= read -r CONFIRMATION || die "main-context confirmation was not provided"
[ "$CONFIRMATION" = "$MAIN_CONTEXT" ] ||
    die "main-context confirmation did not match; no changes were made"

WRITE_URL=${VM_WRITE_URL:-}
if [ -z "$WRITE_URL" ]; then
    VM_AUTH_HOST=$(
        kubectl --context "$MAIN_CONTEXT" --namespace "$NAMESPACE" \
            get "service/vmauth-$MAIN_RESOURCE" \
            -o jsonpath='{.status.loadBalancer.ingress[0].hostname}' 2>/dev/null ||
            true
    )
    if [ -z "$VM_AUTH_HOST" ]; then
        VM_AUTH_HOST=$(
            kubectl --context "$MAIN_CONTEXT" --namespace "$NAMESPACE" \
                get "service/vmauth-$MAIN_RESOURCE" \
                -o jsonpath='{.status.loadBalancer.ingress[0].ip}' 2>/dev/null ||
                true
        )
    fi
    VM_AUTH_PORT=$(
        kubectl --context "$MAIN_CONTEXT" --namespace "$NAMESPACE" \
            get "service/vmauth-$MAIN_RESOURCE" \
            -o jsonpath='{.spec.ports[0].port}' 2>/dev/null ||
            true
    )
    if [ -n "$VM_AUTH_HOST" ] && [ -n "$VM_AUTH_PORT" ]; then
        WRITE_URL=http://$VM_AUTH_HOST:$VM_AUTH_PORT
        say "Detected VMAuth endpoint: $WRITE_URL"
    else
        say "The VMAuth LoadBalancer does not have an external address yet."
        printf 'Enter its externally reachable base URL (for example https://vm.example.com): ' >&2
        IFS= read -r WRITE_URL || die "VMAuth URL was not provided"
    fi
fi

WRITE_URL=${WRITE_URL%/}
case "$WRITE_URL" in
    http://*|https://*) ;;
    *) die "VMAuth URL must start with http:// or https://" ;;
esac

AGENT_SLUG=$(
    printf '%s' "$AGENT_CONTEXT" |
        tr '[:upper:]' '[:lower:]' |
        sed 's/[^a-z0-9-]/-/g; s/^-*//; s/-*$//; s/--*/-/g' |
        cut -c 1-36
)
[ -n "$AGENT_SLUG" ] || AGENT_SLUG=cluster
AGENT_CHECKSUM=$(printf '%s' "$AGENT_CONTEXT" | cksum | awk '{print $1}')
AGENT_SLUG=$AGENT_SLUG-$AGENT_CHECKSUM
MAIN_TOKEN_SECRET=vm-spoke-$AGENT_SLUG-token
VMUSER=spoke-$AGENT_SLUG

WORK_DIR=$(mktemp -d "${TMPDIR:-/tmp}/victoriametrics-agent.XXXXXX")
VMUSER_FILE=$WORK_DIR/vmuser.json
AGENT_SECRET_FILE=$WORK_DIR/agent-secret.json
RUNTIME_VALUES=$WORK_DIR/runtime-values.json

TOKEN_BASE64=$(
    kubectl --context "$MAIN_CONTEXT" --namespace "$NAMESPACE" \
        get "secret/$MAIN_TOKEN_SECRET" \
        -o jsonpath='{.data.token}' 2>/dev/null ||
        true
)
if [ -z "$TOKEN_BASE64" ]; then
    if command -v openssl >/dev/null 2>&1; then
        TOKEN=$(openssl rand -hex 32)
    else
        TOKEN=$(python3 -c 'import secrets; print(secrets.token_hex(32))')
    fi
    kubectl --context "$MAIN_CONTEXT" --namespace "$NAMESPACE" \
        create secret generic "$MAIN_TOKEN_SECRET" \
        --from-literal="token=$TOKEN" \
        --dry-run=client \
        -o yaml |
        kubectl --context "$MAIN_CONTEXT" --namespace "$NAMESPACE" apply -f -
    unset TOKEN
    TOKEN_BASE64=$(
        kubectl --context "$MAIN_CONTEXT" --namespace "$NAMESPACE" \
            get "secret/$MAIN_TOKEN_SECRET" \
            -o jsonpath='{.data.token}'
    )
fi
[ -n "$TOKEN_BASE64" ] || die "could not obtain the agent bearer token"

python3 - \
    "$NAMESPACE" \
    "$MAIN_RESOURCE" \
    "$MAIN_TOKEN_SECRET" \
    "$VMUSER" \
    "$REMOTE_SECRET" \
    "$TOKEN_BASE64" \
    "$AGENT_CONTEXT" \
    "$WRITE_URL" \
    "$VMUSER_FILE" \
    "$AGENT_SECRET_FILE" \
    "$RUNTIME_VALUES" <<'PY'
import json
import sys

(
    namespace,
    main_resource,
    main_token_secret,
    vmuser_name,
    remote_secret,
    token_base64,
    agent_context,
    write_url,
    vmuser_file,
    agent_secret_file,
    runtime_values_file,
) = sys.argv[1:]

vmuser = {
    "apiVersion": "operator.victoriametrics.com/v1beta1",
    "kind": "VMUser",
    "metadata": {
        "name": vmuser_name,
        "namespace": namespace,
        "labels": {
            "app.kubernetes.io/managed-by": "talos-utils",
        },
        "annotations": {
            "observability.katobu.com/source-context": agent_context,
        },
    },
    "spec": {
        "tokenRef": {
            "name": main_token_secret,
            "key": "token",
        },
        "targetRefs": [
            {
                "crd": {
                    "kind": "VMSingle",
                    "name": main_resource,
                    "namespace": namespace,
                },
                "paths": ["/api/v1/write"],
            },
            {
                "crd": {
                    "kind": "VLSingle",
                    "name": main_resource,
                    "namespace": namespace,
                },
                "paths": ["/insert/.*"],
            },
        ],
    },
}

agent_secret = {
    "apiVersion": "v1",
    "kind": "Secret",
    "metadata": {
        "name": remote_secret,
        "namespace": namespace,
        "labels": {
            "app.kubernetes.io/managed-by": "talos-utils",
        },
    },
    "type": "Opaque",
    "data": {
        "token": token_base64,
    },
}

runtime_values = {
    "external": {
        "vm": {
            "write": {
                "url": f"{write_url}/api/v1/write",
                "bearerTokenSecret": {
                    "name": remote_secret,
                    "key": "token",
                },
            },
        },
        "vl": {
            "write": {
                "url": f"{write_url}/insert/native",
                "bearerTokenSecret": {
                    "name": remote_secret,
                    "key": "token",
                },
            },
        },
    },
    "vmagent": {
        "spec": {
            "externalLabels": {
                "cluster": agent_context,
            },
        },
    },
    "vlagent": {
        "spec": {
            "k8sCollector": {
                "extraFields": f"cluster={agent_context}",
            },
        },
    },
}

for destination, document in (
    (vmuser_file, vmuser),
    (agent_secret_file, agent_secret),
    (runtime_values_file, runtime_values),
):
    with open(destination, "w", encoding="utf-8") as stream:
        json.dump(document, stream)
PY

say "Registering $AGENT_CONTEXT with the main VMAuth..."
kubectl --context "$MAIN_CONTEXT" apply -f "$VMUSER_FILE"

say "Ensuring namespace $NAMESPACE exists in $AGENT_CONTEXT..."
kubectl --context "$AGENT_CONTEXT" \
    create namespace "$NAMESPACE" \
    --dry-run=client \
    -o yaml |
    kubectl --context "$AGENT_CONTEXT" apply -f -

say "Installing the remote-write credential into $AGENT_CONTEXT..."
kubectl --context "$AGENT_CONTEXT" apply -f "$AGENT_SECRET_FILE"

say "Updating the VictoriaMetrics Helm repository..."
helm repo add vm "$CHART_REPOSITORY" --force-update >/dev/null
helm repo update vm >/dev/null

say "Installing metrics and log collectors into $AGENT_CONTEXT..."
helm upgrade --install "$AGENT_RELEASE" "$CHART" \
    --version "$CHART_VERSION" \
    --kube-context "$AGENT_CONTEXT" \
    --namespace "$NAMESPACE" \
    --create-namespace \
    --values "$SCRIPT_DIR/agent-values.yaml" \
    --values "$RUNTIME_VALUES" \
    --wait \
    --timeout 15m

helm status "$AGENT_RELEASE" \
    --kube-context "$AGENT_CONTEXT" \
    --namespace "$NAMESPACE" >/dev/null ||
    die "Helm did not report a healthy agent release"

say ""
say "Agent stack is installed and registered."
say "  Metrics: $AGENT_CONTEXT VMAgent -> $WRITE_URL/api/v1/write"
say "  Logs   : $AGENT_CONTEXT VLAgent -> $WRITE_URL/insert/native"
say "  Auth   : VMUser/$VMUSER in $MAIN_CONTEXT"
kubectl --context "$AGENT_CONTEXT" --namespace "$NAMESPACE" get vmagent,vlagent
