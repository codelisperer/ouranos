#!/usr/bin/env sh
# check-image.sh IMAGE --- start the Tika image as the offline service runs it, and have it read pages
# (#1668).
#
# The container has no network and a read-only root filesystem with a writable /tmp. The files in test/
# are one page of text as a PDF with no text of its own, a PNG, a JPEG, a TIFF, and a PNG turned on its
# side. The answer for each must hold the page's first line. TIFF has a file of its own here because a
# Tesseract built without it gives a TIFF file no text and no error. The sideways page needs
# osd.traineddata. A text file in the encoding windows-1251 must come back as it was written, which
# needs Tika's encoding model.
#
# Exit 0 when all of that holds, 1 otherwise.
set -eu
[ $# -eq 1 ] || { echo "usage: deploy/tika/check-image.sh IMAGE" >&2; exit 2; }
image=$1
here=$(cd "$(dirname "$0")" && pwd)
fail() { echo "check-image.sh: $*" >&2; exit 1; }

user=$(docker image inspect "$image" --format '{{.Config.User}}')
case "$user" in ""|0|root|0:*|root:*) fail "the image runs as root";; esac
echo "user $user"

id=$(docker run -d --network none --read-only --tmpfs /tmp "$image")
trap 'docker logs "$id" 2>&1 | tail -15; docker rm -f "$id" >/dev/null' EXIT
up=
for _ in $(seq 60); do
  if docker exec "$id" curl -fsS http://127.0.0.1:9998/version 2>/dev/null; then up=1; break; fi
  sleep 1
done
echo
[ -n "$up" ] || fail "Tika did not answer in 60 seconds"

# The text Tika takes out of standard input, a file of the name $1, with the preset the service uses.
text_of() {
  docker exec -i "$id" curl -fsS -T - -H "Content-Disposition: attachment; filename=$1" \
    http://127.0.0.1:9998/rmeta/preset/praxeon-ocr/text
}

failed=0
expect() { # NAME ANSWER TEXT
  if printf '%s' "$2" | grep -qF "$3"; then
    echo "ok   $1"
  else
    echo "FAIL $1: no '$3' in: $(printf '%s' "$2" | cut -c1-600)"
    failed=1
  fi
}

for name in scan.pdf page.png page.jpg page.tiff sideways.png; do
  answer=$(text_of "$name" < "$here/test/$name") || answer="(Tika refused it)"
  expect "$name" "$answer" "Payouts are sent on the first business day"
done

# "Платежи отправляются", in windows-1251.
answer=$(printf '\317\353\340\362\345\346\350 \356\362\357\360\340\342\353\377\376\362\361\377 \342 \357\345\360\342\373\351 \344\345\355\374.\n' \
           | text_of letter.txt) || answer="(Tika refused it)"
expect "a windows-1251 text file" "$answer" "Платежи отправляются"

[ "$failed" -eq 0 ] || exit 1
trap - EXIT
docker rm -f "$id" >/dev/null
echo "check-image.sh: $image read every page, with no network and a read-only root filesystem"
