#!/usr/bin/env sh
# make-context.sh SOURCES-DIR CONTEXT --- lay out the llama-server image's build context (#1462)
#
# SOURCES-DIR is a directory deploy/llama-server/fetch-sources.sh filled. CONTEXT, which must not
# exist, gets the llama.cpp archive at its root by file name, as Iron Bank places the manifest's
# resources, plus llama-cpp.pin, scripts/tree-id.sh and the Dockerfile. Then:
#
#   docker build --build-arg BASE_REGISTRY=registry.access.redhat.com \
#     --build-arg BUILDER_IMAGE=ubi9/ubi --build-arg BASE_IMAGE=ubi9/ubi-minimal CONTEXT
#
# builds it from Red Hat's public UBI images instead of Iron Bank's.
set -eu
[ $# -eq 2 ] || { echo "usage: deploy/llama-server/make-context.sh SOURCES-DIR CONTEXT" >&2; exit 2; }
sources=$1
context=$2
here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/../.." && pwd)
[ -f "$sources/URLS" ] || { echo "make-context.sh: $sources/URLS is missing; run deploy/llama-server/fetch-sources.sh $sources first" >&2; exit 1; }
[ ! -e "$context" ] || { echo "make-context.sh: $context already exists" >&2; exit 1; }
mkdir -p "$context"
while read -r name url; do
  [ -n "$name" ] || continue
  cp "$sources/$name" "$context/$name"
done < "$sources/URLS"
cp "$root/llama-cpp.pin" "$root/scripts/tree-id.sh" "$here/Dockerfile" "$context/"
echo "make-context.sh: $(ls "$context" | wc -l) files in $context"
