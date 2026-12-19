#!/usr/bin/env sh
# fetch-sources.sh DIR --- put the files the CUDA llama-server image's build reads into DIR (#1542).
#
# Those are llama.cpp's archive, which deploy/llama-server/fetch-sources.sh fetches and checks as
# it does for the CPU image, and NVIDIA's RPMs, one for each `rpm FILE SHA256' line of
# deploy/llama-server-cuda/cuda.pin, downloaded from its `repo' and refused unless they hash to that
# SHA256. A copy already in DIR that hashes right is kept. DIR then gets URLS and SHA256SUMS
# listing all of them, for scripts/hardening-manifest.lisp:
#
#   sbcl --script scripts/hardening-manifest.lisp DIR deploy/llama-server-cuda/hardening_manifest.yaml
#
# Needs curl, tar, git and sha256sum. The RPMs are about 1.1 GB, most of it cuBLAS. Exit 0 when
# every file is in DIR and checked, 1 otherwise.
set -eu
[ $# -eq 1 ] || { echo "usage: deploy/llama-server-cuda/fetch-sources.sh DIR" >&2; exit 2; }
here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/../.." && pwd)
pin="$here/cuda.pin"

sh "$root/deploy/llama-server/fetch-sources.sh" "$1"
dir=$(cd "$1" && pwd)

repo=$(awk '$1 == "repo" {print $2; exit}' "$pin")
[ -n "$repo" ] || { echo "fetch-sources.sh: $pin has no repo line" >&2; exit 1; }
count=0
while read -r kind name sum; do
  [ "$kind" = rpm ] || continue
  count=$((count + 1))
  url="$repo/$name"
  if [ -f "$dir/$name" ] && [ "$(sha256sum "$dir/$name" | cut -d' ' -f1)" = "$sum" ]; then
    echo "  have  $name"
  else
    rm -f "$dir/$name"
    curl -fsSL --retry 4 --retry-all-errors --connect-timeout 20 --max-time 1800 -o "$dir/$name.partial" "$url" \
      || { echo "fetch-sources.sh: downloading $url failed" >&2; rm -f "$dir/$name.partial"; exit 1; }
    got=$(sha256sum "$dir/$name.partial" | cut -d' ' -f1)
    if [ "$got" != "$sum" ]; then
      echo "fetch-sources.sh: $url has SHA-256 $got, and cuda.pin says $sum" >&2
      rm -f "$dir/$name.partial"
      exit 1
    fi
    mv "$dir/$name.partial" "$dir/$name"
    echo "  got   $name"
  fi
  printf '%s %s\n' "$name" "$url" >> "$dir/URLS"
  (cd "$dir" && sha256sum "$name") >> "$dir/SHA256SUMS"
done < "$pin"
[ "$count" -gt 0 ] || { echo "fetch-sources.sh: $pin lists no rpm" >&2; exit 1; }
echo "fetch-sources.sh: llama.cpp's archive and $count NVIDIA RPMs are in $dir and checked; URLS and SHA256SUMS list them."
