#!/usr/bin/env bash
# ci-browser-copy.sh --- on the macOS runner, give the gate's browser tests a copy of Chrome
# that nothing else writes to (#1353)
#
#     scripts/ci-browser-copy.sh
#
# Twice on the macOS runner (runs 50010605293 and 50443449616), a browser that a test started
# was killed by signal 9 before it was ready, and the kernel logged, for that process,
# `load code signature error 4 for file "Google Chrome"`: the executable in
# /Applications/Google Chrome.app did not pass its code-signature check when it was loaded.
# Both times two starts within about 50 ms were killed, and later starts in the same job
# worked, so the failure lasted a short time. The first explanation was Chrome's own updater
# replacing the installed version while the job runs.
#
# That explanation does not cover every case. The kernel has since killed this copy the same way,
# in runs 50973881534 and 53222653543, minutes after its signature had checked here. So the copy
# rules out the installed bundle, and does not prevent the kill. The cause is not known.
#
# This copies the installed bundle with ditto, which keeps the signature, into the job's
# temporary directory without extended attributes, checks the copy's signature, and points
# OURANOS_BROWSER at the copy for the rest of the job, so a change to the installed bundle
# cannot reach a test. It records the installed version in CHROME_VERSION_AT_START, and the
# copied program file's inode, size, times and SHA-256 in BROWSER_FILE_AT_START, so
# scripts/ci-browser-kill-log.sh can say whether either changed during the job.
#
# It fails the step when there is no Chrome to copy or the copy's signature does not check,
# because the gate requires a browser on this leg (OURANOS_REQUIRE_BROWSER).
set -eu

app="/Applications/Google Chrome.app"
plist="$app/Contents/Info.plist"
if [ ! -d "$app" ]; then
  echo "ci-browser-copy: no $app on this runner; the gate's browser tests need one." >&2
  exit 1
fi

version=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$plist")
dest_dir="${RUNNER_TEMP:?}/browser"
dest="$dest_dir/Google Chrome.app"
rm -rf "${dest_dir:?}"
mkdir -p "$dest_dir"

start=$(date +%s)
ditto --norsrc --noextattr --noqtn "$app" "$dest"
# Extended attributes are not part of a bundle's signature, and codesign --strict refuses a
# bundle that has any ("resource fork, Finder information, or similar detritus not allowed"),
# which a copy made with the attributes had on the first run of #1556. So the copy has none.
xattr -cr "$dest"
# The check that decides: the signature the kernel validates when the executable is loaded.
codesign --verify --deep "$dest"
# Printed only: --strict adds checks of the bundle's layout that the kernel does not make.
if codesign --verify --deep --strict "$dest" 2>/dev/null; then strict="passes"; else strict="does not pass"; fi
copied_version=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$dest/Contents/Info.plist")
if [ "$copied_version" != "$version" ]; then
  echo "ci-browser-copy: the installed Chrome changed while it was copied ($version, then $copied_version)." >&2
  exit 1
fi

executable="$dest/Contents/MacOS/Google Chrome"
echo "Copied Google Chrome $version to $dest in $(( $(date +%s) - start )) s; its signature checks (codesign --strict $strict)."
echo "OURANOS_BROWSER=$executable" >> "${GITHUB_ENV:?}"
echo "CHROME_VERSION_AT_START=$version" >> "$GITHUB_ENV"
# scripts/ci-browser-kill-log.sh builds the same line the same way and compares the two.
file_state="$(stat -f 'inode %i, size %z, modified %m, status changed %c' "$executable"), sha256 $(shasum -a 256 < "$executable" | cut -d' ' -f1)"
echo "The copied program file: $file_state"
echo "BROWSER_FILE_AT_START=$file_state" >> "$GITHUB_ENV"
