#!/usr/bin/env sh
# build-args.sh --- print the docker build options that build the CUDA llama-server image from
# NVIDIA's public CUDA image instead of Iron Bank's copy of it (#1542).
#
# Both stages start from cuda.pin's `image', pinned by its `digest', so a build outside Iron Bank
# uses the image Iron Bank's opensource/nvidia/cuda is made from, and cannot pick up a different
# one published under the same tag:
#
#   docker build -t llama-server-cuda $(deploy/llama-server-cuda/build-args.sh) CONTEXT
set -eu
pin="$(cd "$(dirname "$0")" && pwd)/cuda.pin"
image=$(awk '$1 == "image" {print $2; exit}' "$pin")
digest=$(awk '$1 == "digest" {print $2; exit}' "$pin")
case "$image" in */*:*) ;; *) echo "build-args.sh: cuda.pin's image '$image' is not REGISTRY/NAME:TAG" >&2; exit 1;; esac
case "$digest" in sha256:????????????????????????????????????????????????????????????????) ;;
  *) echo "build-args.sh: cuda.pin's digest '$digest' is not sha256:<64 hex digits>" >&2; exit 1;; esac
registry=${image%%/*}
rest=${image#*/}
name=${rest%:*}
tag=${rest##*:}
for stage in BUILDER BASE; do
  printf -- '--build-arg %s_IMAGE=%s --build-arg %s_TAG=%s@%s ' "$stage" "$name" "$stage" "$tag" "$digest"
done
printf -- '--build-arg BASE_REGISTRY=%s\n' "$registry"
