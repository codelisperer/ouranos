#!/usr/bin/env sh
# make-context.sh SOURCES-DIR CONTEXT --- lay out the image's build context as Iron Bank does (#1462)
#
# SOURCES-DIR is a directory scripts/offline-sources.lisp filled. CONTEXT, which must not exist,
# gets every file SOURCES-DIR/URLS names, by file name at its root, as Iron Bank places the
# manifest's resources; ouranos-src.tar.gz, this checkout's committed files under one top-level
# directory (git archive HEAD); and the Dockerfile. Then:
#
#   docker build -f CONTEXT/Dockerfile --build-arg BASE_REGISTRY=registry.access.redhat.com \
#     --build-arg BUILDER_IMAGE=ubi9/ubi --build-arg BASE_IMAGE=ubi9/ubi-minimal CONTEXT
#
# builds it from Red Hat's public UBI images instead of Iron Bank's. Only committed files go into
# the tarball, as in a release.
set -eu
[ $# -eq 2 ] || { echo "usage: deploy/praxeon-service/make-context.sh SOURCES-DIR CONTEXT" >&2; exit 2; }
sources=$1
context=$2
here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/../.." && pwd)
[ -f "$sources/URLS" ] || { echo "make-context.sh: $sources/URLS is missing; run scripts/offline-sources.lisp $sources first" >&2; exit 1; }
[ ! -e "$context" ] || { echo "make-context.sh: $context already exists" >&2; exit 1; }
mkdir -p "$context"
while read -r name url; do
  [ -n "$name" ] || continue
  cp "$sources/$name" "$context/$name"
done < "$sources/URLS"
git -C "$root" archive --format=tar --prefix=ouranos/ HEAD | gzip -n > "$context/ouranos-src.tar.gz"
cp "$here/Dockerfile" "$context/Dockerfile"
echo "make-context.sh: $(ls "$context" | wc -l) files in $context"
