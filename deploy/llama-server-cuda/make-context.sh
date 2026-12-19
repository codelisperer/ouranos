#!/usr/bin/env sh
# make-context.sh SOURCES-DIR CONTEXT --- lay out the CUDA llama-server image's build context (#1542)
#
# SOURCES-DIR is a directory deploy/llama-server-cuda/fetch-sources.sh filled. CONTEXT, which must
# not exist, gets every file SOURCES-DIR/URLS names at its root, as Iron Bank places the manifest's
# resources, plus llama-cpp.pin, scripts/tree-id.sh and the Dockerfile. Then
#
#   deploy/llama-server-cuda/build-args.sh
#
# prints the --build-arg options that build it from NVIDIA's public image, pinned by the digest in
# cuda.pin, instead of Iron Bank's copy of it.
set -eu
[ $# -eq 2 ] || { echo "usage: deploy/llama-server-cuda/make-context.sh SOURCES-DIR CONTEXT" >&2; exit 2; }
sources=$1
context=$2
here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/../.." && pwd)
[ -f "$sources/URLS" ] || { echo "make-context.sh: $sources/URLS is missing; run deploy/llama-server-cuda/fetch-sources.sh $sources first" >&2; exit 1; }
[ ! -e "$context" ] || { echo "make-context.sh: $context already exists" >&2; exit 1; }
mkdir -p "$context"
while read -r name url; do
  [ -n "$name" ] || continue
  cp "$sources/$name" "$context/$name"
done < "$sources/URLS"
cp "$root/llama-cpp.pin" "$root/scripts/tree-id.sh" "$here/Dockerfile" "$context/"
echo "make-context.sh: $(ls "$context" | wc -l) files in $context"
