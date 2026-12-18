#!/usr/bin/env sh
# tree-id.sh DIR --- print the git tree id of the files under DIR (#1462).
#
# The id is the one `git rev-parse <commit>^{tree}` prints for a commit whose files are exactly
# these, so it says whether a source extracted from an archive, Coalton's or SBCL's, is the commit
# its pin's `tree` line names. DIR's own .git, if any, is not part of it. Every other file is: the
# files are added with --force, so a file that a .gitignore under DIR matches is counted too. SBCL
# tracks tools-for-build/avx2.c although its own .gitignore matches it, and without --force the id
# came out without that file and differed from the commit's. Files are hashed as they are on disk:
# core.autocrlf is off, so line endings are not converted. Nothing under DIR is changed; the index
# and objects go to a temporary directory, removed afterwards.
#
# scripts/setup.sh, scripts/coalton-pin.sh and scripts/build-sbcl.sh use it, and
# scripts/offline-sources.lisp runs it.
set -eu
[ $# -eq 1 ] && [ -d "$1" ] || { echo "usage: scripts/tree-id.sh DIR" >&2; exit 2; }
scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT
git init --quiet --bare "$scratch/git"
(cd "$1" && GIT_DIR="$scratch/git" GIT_WORK_TREE=. \
   git -c core.autocrlf=false -c core.filemode=true -c core.bare=false add --all --force .)
GIT_DIR="$scratch/git" git write-tree
