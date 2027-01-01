#!/usr/bin/env sh
# make-context.sh SOURCES-DIR CONTEXT --- lay out the Tika image's build context (#1668)
#
# SOURCES-DIR is a directory deploy/tika/fetch-sources.sh filled. CONTEXT, which must not exist, gets
# those files and the project's own beside the Dockerfile, as Iron Bank places a manifest's resources.
# Then, to build from Red Hat's public images, which tika.pin pins by digest:
#
#   docker build -t tika-ocr $(deploy/tika/build-args.sh) CONTEXT
set -eu
[ $# -eq 2 ] || { echo "usage: deploy/tika/make-context.sh SOURCES-DIR CONTEXT" >&2; exit 2; }
sources=$1
context=$2
here=$(cd "$(dirname "$0")" && pwd)
[ -f "$sources/URLS" ] || { echo "make-context.sh: $sources/URLS is missing; run deploy/tika/fetch-sources.sh $sources first" >&2; exit 1; }
[ ! -e "$context" ] || { echo "make-context.sh: $context already exists" >&2; exit 1; }
mkdir -p "$context"
while read -r name url; do
  [ -n "$name" ] || continue
  cp "$sources/$name" "$context/$name"
done < "$sources/URLS"
cp "$here/Dockerfile" "$here/tika.pin" "$here/static-libraries.cmake" "$here/without-jars.txt" \
   "$here/tika-config.json" "$here/models.sexp" "$here"/models/*.sexp "$context/"
echo "make-context.sh: $(ls "$context" | wc -l) files in $context"
