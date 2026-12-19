#!/usr/bin/env sh
# fetch-sources.sh DIR --- put the file the llama-server image's build reads into DIR (#1462).
#
# That is one file: GitHub's archive of llama-cpp.pin's commit, saved as
# llama.cpp-<commit>.tar.gz. It is checked as the image's builder checks it, by the tree id of its
# extracted files against llama-cpp.pin's `tree' line (scripts/tree-id.sh). A copy already in DIR
# that passes is kept; one that fails is replaced. DIR then gets URLS and SHA256SUMS, in the
# format scripts/offline-sources.lisp writes, so that scripts/hardening-manifest.lisp can check or
# write the manifest's resources:
#
#   sbcl --script scripts/hardening-manifest.lisp DIR deploy/llama-server/hardening_manifest.yaml
#
# Needs curl, tar, git and sha256sum. Exit 0 when the file is in DIR and checked, 1 otherwise.
set -eu
[ $# -eq 1 ] || { echo "usage: deploy/llama-server/fetch-sources.sh DIR" >&2; exit 2; }
root=$(cd "$(dirname "$0")/../.." && pwd)
pin() { awk -v k="$1" '$1 == k {print $2; exit}' "$root/llama-cpp.pin"; }
repo=$(pin repo); commit=$(pin commit); tree=$(pin tree)
name="llama.cpp-$commit.tar.gz"
url="$repo/archive/$commit.tar.gz"
mkdir -p "$1"
dir=$(cd "$1" && pwd)

# The tree id of the archive's files, or nothing when it does not extract.
archive_tree() {
  scratch=$(mktemp -d)
  if tar -xzf "$1" -C "$scratch" 2>/dev/null && [ -d "$scratch/llama.cpp-$commit" ]; then
    sh "$root/scripts/tree-id.sh" "$scratch/llama.cpp-$commit" || true
  fi
  rm -rf "$scratch"
}

if [ -f "$dir/$name" ]; then
  got=$(archive_tree "$dir/$name")
  if [ "$got" = "$tree" ]; then
    echo "  have  $name"
  else
    echo "  $name is in $dir, but its files hash to the tree '${got:-none}', not $tree; downloading it again"
    rm -f "$dir/$name"
  fi
fi
if [ ! -f "$dir/$name" ]; then
  curl -fsSL --retry 4 --retry-all-errors --connect-timeout 20 --max-time 600 -o "$dir/$name.partial" "$url" \
    || { echo "fetch-sources.sh: downloading $url failed" >&2; rm -f "$dir/$name.partial"; exit 1; }
  got=$(archive_tree "$dir/$name.partial")
  if [ "$got" != "$tree" ]; then
    echo "fetch-sources.sh: $url's files hash to the tree '${got:-none}', and llama-cpp.pin's tree is $tree" >&2
    rm -f "$dir/$name.partial"
    exit 1
  fi
  mv "$dir/$name.partial" "$dir/$name"
  echo "  got   $name"
fi
printf '%s %s\n' "$name" "$url" > "$dir/URLS"
(cd "$dir" && sha256sum "$name") > "$dir/SHA256SUMS"
echo "fetch-sources.sh: $name is in $dir and is llama-cpp.pin's tree; URLS and SHA256SUMS written."
