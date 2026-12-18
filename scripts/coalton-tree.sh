#!/usr/bin/env sh
# coalton-tree.sh DIR --- print the git tree id of the files under DIR (#1462).
#
# The id is the one `git rev-parse <commit>^{tree}` prints for a commit whose files are exactly
# these, so it says whether a Coalton extracted from an archive is the commit coalton.pin's `tree`
# line names. DIR's own .git, if any, is not part of it. Files are hashed as they are on disk:
# core.autocrlf is off, so line endings are not converted. Nothing under DIR is changed; the
# index and objects go to a temporary directory, removed afterwards.
#
# scripts/setup.sh and scripts/coalton-pin.sh use it, and scripts/offline-sources.lisp runs it.
set -eu
[ $# -eq 1 ] && [ -d "$1" ] || { echo "usage: scripts/coalton-tree.sh DIR" >&2; exit 2; }
scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT
git init --quiet --bare "$scratch/git"
(cd "$1" && GIT_DIR="$scratch/git" GIT_WORK_TREE=. \
   git -c core.autocrlf=false -c core.filemode=true -c core.bare=false add --all .)
GIT_DIR="$scratch/git" git write-tree
