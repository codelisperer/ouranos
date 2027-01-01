#!/usr/bin/env sh
# build-args.sh --- print the docker build options that build the Tika image from Red Hat's public UBI
# images, each pinned by the digest in tika.pin, instead of from Iron Bank's copies of them (#1668):
#
#   docker build -t tika-ocr $(deploy/tika/build-args.sh) CONTEXT
set -eu
pin="$(cd "$(dirname "$0")" && pwd)/tika.pin"
registries=
for stage in builder base; do
  image=$(awk -v k="$stage" '$1 == k {print $2; exit}' "$pin")
  digest=$(awk -v k="$stage" '$1 == k {print $3; exit}' "$pin")
  case "$image" in */*:*) ;; *) echo "build-args.sh: tika.pin's $stage image '$image' is not REGISTRY/NAME:TAG" >&2; exit 1;; esac
  case "$digest" in sha256:????????????????????????????????????????????????????????????????) ;;
    *) echo "build-args.sh: tika.pin's $stage digest '$digest' is not sha256:<64 hex digits>" >&2; exit 1;; esac
  rest=${image#*/}
  upper=$(echo "$stage" | tr a-z A-Z)
  printf -- '--build-arg %s_IMAGE=%s --build-arg %s_TAG=%s@%s ' "$upper" "${rest%:*}" "$upper" "${rest##*:}" "$digest"
  registries="$registries ${image%%/*}"
done
# shellcheck disable=SC2086 # two words, one registry each
set -- $registries
[ "$1" = "$2" ] || { echo "build-args.sh: tika.pin's images are in two registries, $1 and $2" >&2; exit 1; }
printf -- '--build-arg BASE_REGISTRY=%s\n' "$1"
