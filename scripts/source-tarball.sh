#!/usr/bin/env sh
# source-tarball.sh --- the source tarball of an Ouranos release tag, and its SHA-256 (#1468).
#
#   scripts/source-tarball.sh TAG [OUTDIR]
#
# TAG is a release tag, v<version>, in the repository this is run in. Writes, in OUTDIR (default
# the current directory):
#   ouranos-<version>.tar.gz          the files of the tagged commit, under ouranos-<version>/
#   ouranos-<version>.tar.gz.sha256   its SHA-256, in the format `sha256sum -c` reads
# and prints the second file. .github/workflows/release-source.yml runs it to publish both files
# with the tag's GitHub release, and again to check the published file.
#
# The same tag gives the same bytes, so anybody can rebuild the file and compare. What that
# depends on:
#   - git archive writes the tagged commit's files in a fixed order, with the commit's time as
#     every file's time, and owner 0. The settings that could change its output are fixed
#     here: tar.umask, and core.autocrlf, which would otherwise let a Windows checkout's
#     line-ending setting change the files. The .gitattributes of the tagged commit decide
#     line endings, as they do for a checkout.
#   - gzip -n leaves out the file name and time, and -9 fixes the level. The compressed bytes
#     also depend on the gzip program: measured identical with GNU gzip 1.14 from two separate
#     clones. Another implementation, such as macOS's, may compress differently; the
#     uncompressed tar is the same with any of them.
set -eu

[ $# -ge 1 ] && [ $# -le 2 ] || { echo "usage: scripts/source-tarball.sh TAG [OUTDIR]" >&2; exit 2; }
tag=$1
outdir=${2:-.}

case "$tag" in
  v[0-9]*) version=${tag#v};;
  *) echo "source-tarball.sh: $tag is not a release tag (v<version>)" >&2; exit 2;;
esac

# The tag must exist as a tag, so a branch of the same name cannot stand in for it.
git rev-parse --verify --quiet "refs/tags/$tag" >/dev/null || {
  echo "source-tarball.sh: no tag $tag in this repository (git fetch --tags?)" >&2
  exit 1
}
commit=$(git rev-parse "refs/tags/$tag^{commit}")

mkdir -p "$outdir"
name="ouranos-$version.tar.gz"
tar="$outdir/ouranos-$version.tar.partial"
partial="$outdir/$name.partial"
# Two steps, not a pipe: in a pipe, set -e sees only gzip, which compresses an empty or cut-off
# tar without complaint, so a failed git archive would be published.
git -c tar.umask=0022 -c core.autocrlf=false \
    archive --format=tar --prefix="ouranos-$version/" -o "$tar" "$commit"
gzip -n -9 -c "$tar" > "$partial"
rm -f "$tar"
mv "$partial" "$outdir/$name"

# sha256sum on Linux, shasum on macOS; both print "HEX  NAME".
if command -v sha256sum >/dev/null 2>&1; then
  (cd "$outdir" && sha256sum "$name" > "$name.sha256")
else
  (cd "$outdir" && shasum -a 256 "$name" > "$name.sha256")
fi
echo "source-tarball.sh: $tag ($commit) -> $outdir/$name" >&2
cat "$outdir/$name.sha256"
