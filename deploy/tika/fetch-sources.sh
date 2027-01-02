#!/usr/bin/env sh
# fetch-sources.sh DIR --- put the files the Tika image's build reads into DIR (#1668).
#
# They are tika.pin's `file' lines. Each is downloaded from its URL and refused unless it hashes to its
# SHA-256. A copy already in DIR that hashes right is kept. DIR then gets URLS and SHA256SUMS, for
# scripts/hardening-manifest.lisp:
#
#   sbcl --script scripts/hardening-manifest.lisp DIR deploy/tika/hardening_manifest.yaml
#
# Needs curl and sha256sum. The files are about 160 MB. Exit 0 when every file is in DIR and checked, 1
# otherwise.
set -eu
[ $# -eq 1 ] || { echo "usage: deploy/tika/fetch-sources.sh DIR" >&2; exit 2; }
pin="$(cd "$(dirname "$0")" && pwd)/tika.pin"
mkdir -p "$1"
dir=$(cd "$1" && pwd)
: > "$dir/URLS"
: > "$dir/SHA256SUMS"
count=0
while read -r kind name sum url; do
  [ "$kind" = file ] || continue
  count=$((count + 1))
  if [ -f "$dir/$name" ] && [ "$(sha256sum "$dir/$name" | cut -c1-64)" = "$sum" ]; then
    echo "  have  $name"
  else
    rm -f "$dir/$name"
    curl -fsSL --retry 4 --retry-all-errors --connect-timeout 20 --max-time 900 -o "$dir/$name.partial" "$url" \
      || { echo "fetch-sources.sh: downloading $url failed" >&2; rm -f "$dir/$name.partial"; exit 1; }
    got=$(sha256sum "$dir/$name.partial" | cut -c1-64)
    if [ "$got" != "$sum" ]; then
      echo "fetch-sources.sh: $url has SHA-256 $got, and tika.pin says $sum" >&2
      rm -f "$dir/$name.partial"
      exit 1
    fi
    mv "$dir/$name.partial" "$dir/$name"
    echo "  got   $name"
  fi
  printf '%s %s\n' "$name" "$url" >> "$dir/URLS"
  printf '%s  %s\n' "$sum" "$name" >> "$dir/SHA256SUMS"
done < "$pin"
[ "$count" -gt 0 ] || { echo "fetch-sources.sh: $pin lists no file" >&2; exit 1; }
echo "fetch-sources.sh: $count files are in $dir and checked; URLS and SHA256SUMS list them."
