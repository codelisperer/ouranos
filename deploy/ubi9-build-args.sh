#!/usr/bin/env sh
# ubi9-build-args.sh --- print the docker build options that build the service image or the CPU
# llama-server image from Red Hat's public UBI 9 images, pinned by the digests in ubi9.pin, instead
# of Iron Bank's (#1462):
#
#   docker build -t praxeon-service $(deploy/ubi9-build-args.sh) CONTEXT
set -eu
pin="$(cd "$(dirname "$0")" && pwd)/ubi9.pin"
field() { awk -v k="$1" -v n="$2" '$1 == k {print $n; exit}' "$pin"; }
registry=$(field registry 2)
[ -n "$registry" ] || { echo "ubi9-build-args.sh: ubi9.pin has no registry" >&2; exit 1; }
args="--build-arg BASE_REGISTRY=$registry"
for stage in builder base; do
  image=$(field "$stage" 2)
  digest=$(field "$stage" 3)
  case "$image" in *:*) ;; *) echo "ubi9-build-args.sh: ubi9.pin's $stage '$image' is not NAME:TAG" >&2; exit 1;; esac
  case "$digest" in sha256:????????????????????????????????????????????????????????????????) ;;
    *) echo "ubi9-build-args.sh: ubi9.pin's $stage digest '$digest' is not sha256:<64 hex digits>" >&2; exit 1;; esac
  arg=$(printf '%s' "$stage" | tr '[:lower:]' '[:upper:]')
  args="$args --build-arg ${arg}_IMAGE=${image%:*} --build-arg ${arg}_TAG=${image##*:}@$digest"
done
printf '%s\n' "$args"
