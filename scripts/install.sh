#!/usr/bin/env bash

set -euo pipefail
cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.."

ENVOY_GATEWAY_VERSION="${ENVOY_GATEWAY_VERSION:-v1.10.0}"

function err_not_found()
{
    echo "failed to locate $1" >&2
}


# Check for the needed components
for component in make minikube helm docker; do
    if ! command -v "$component" >/dev/null 2>&1; then
        err_not_found "$component"
        exit 1
    fi
done

if ! docker info >/dev/null 2>&1; then
    echo "Docker daemon is unavailable or permission is denied" >&2
    exit 1
fi


# Start the cluster
minikube start --driver=docker --ports=127.0.0.1:80:80

# Add Envoy Gateway API
minikube kubectl -- apply --server-side -f \
  "https://github.com/envoyproxy/gateway/releases/download/${ENVOY_GATEWAY_VERSION}/install.yaml"

minikube kubectl -- wait --timeout=5m \
  -n envoy-gateway-system deployment/envoy-gateway \
  --for=condition=Available


# Initialize and deploy
make bootstrap
make deploy
