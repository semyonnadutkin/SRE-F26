#!/usr/bin/env bash

set -euo pipefail
cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.."

kubectl=("$@")
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

render() {
    bash scripts/render.sh "$@" -- "${kubectl[@]}"
}

wait_ready() {
    "${kubectl[@]}" -n fileserver rollout status "deployment/$1" --timeout=300s
}

case "$STRATEGY" in
    rolling)
        render k8s/strategies/base/blue > "$tmp/workloads.yaml"
        "${kubectl[@]}" apply -f "$tmp/workloads.yaml"
        wait_ready fileserver-deployment-blue
        "${kubectl[@]}" apply -f k8s/strategies/rolling/httproute.yaml
        LIVE_IMAGE=$NEW_IMAGE render k8s/strategies/base/blue > "$tmp/workloads.yaml"
        "${kubectl[@]}" apply -f "$tmp/workloads.yaml"
        wait_ready fileserver-deployment-blue
        exit
        ;;
    blue-green)
        case "$ACTIVE" in
            live)
                wait_ready fileserver-deployment-blue
                "${kubectl[@]}" apply -f k8s/strategies/blue-green/blue.yaml
                exit
                ;;
            new) route=green ;;
            *) echo 'ACTIVE must be live or new' >&2; exit 1 ;;
        esac
        cp "k8s/strategies/blue-green/$route.yaml" "$tmp/route.yaml"
        ;;
    canary)
        if ! [[ $LIVE_WEIGHT =~ ^(100|[1-9]?[0-9])$ &&
                $NEW_WEIGHT =~ ^(100|[1-9]?[0-9])$ ]] ||
                (( LIVE_WEIGHT + NEW_WEIGHT != 100 )); then
            echo 'LIVE_WEIGHT and NEW_WEIGHT must be integers from 0 to 100 with a sum of 100' >&2
            exit 1
        fi
        patch=$(printf '[{"op":"replace","path":"/spec/rules/0/backendRefs/0/weight","value":%s},
            {"op":"replace","path":"/spec/rules/0/backendRefs/1/weight","value":%s}]' "$LIVE_WEIGHT" "$NEW_WEIGHT")
        "${kubectl[@]}" patch --local -f k8s/strategies/canary/90-10.yaml \
            --type=json -p "$patch" -o yaml > "$tmp/route.yaml"
        ;;
    ab|shadow)
        cp "k8s/strategies/$STRATEGY/httproute.yaml" "$tmp/route.yaml"
        ;;
    *)
        echo 'STRATEGY must be rolling, blue-green, canary, ab or shadow' >&2
        exit 1
        ;;
esac

render k8s/strategies/base > "$tmp/workloads.yaml"
"${kubectl[@]}" apply -f "$tmp/workloads.yaml"
wait_ready fileserver-deployment-blue
wait_ready fileserver-deployment-green
"${kubectl[@]}" apply -f "$tmp/route.yaml"
