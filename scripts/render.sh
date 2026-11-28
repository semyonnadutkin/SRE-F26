#!/usr/bin/env bash

set -euo pipefail
cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.."

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
cp -R k8s "$tmp/k8s"

image_override() {
    local name=$1 image=$2
    printf '  - name: %s\n' "$name"
    if [[ $image == *@* ]]; then
        printf '    newName: %s\n    digest: %s\n' "${image%@*}" "${image##*@}"
    elif [[ ${image##*/} == *:* ]]; then
        printf '    newName: %s\n    newTag: "%s"\n' "${image%:*}" "${image##*:}"
    else
        printf '    newName: %s\n    newTag: latest\n' "$image"
    fi
}

{
    printf '%s\n' \
        'apiVersion: kustomize.config.k8s.io/v1beta1' \
        'kind: Kustomization' \
        'resources:'
    while [[ ${1:-} != -- ]]; do
        printf '  - %s\n' "${1:?Expected a resource or --}"
        shift
    done
    shift
    printf '%s\n' 'images:'
    image_override semyonnadutkin/fileserver "${APP_IMAGE:?}"
    image_override fileserver-blue-image "${LIVE_IMAGE:?}"
    image_override fileserver-green-image "${NEW_IMAGE:?}"
} > "$tmp/kustomization.yaml"

"$@" kustomize "$tmp" > "$tmp/rendered.yaml"
cat "$tmp/rendered.yaml"
