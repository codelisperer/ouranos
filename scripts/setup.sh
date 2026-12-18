#!/usr/bin/env sh
# setup.sh --- provision a bare Linux/macOS machine (or a CI runner) for Ouranos.
#
#   ./scripts/setup.sh            install what is missing, at the pinned versions
#   ./scripts/setup.sh --check    report only; exit 1 if something is missing
#   ./scripts/setup.sh --ci       as above, plus export PATH/env for GitHub Actions
#   ./scripts/setup.sh --without-uv   any of the above, without building libuv (step 4)
#   ./scripts/setup.sh --sbcl-tarball=FILE   install SBCL from FILE, an SBCL binary tarball you
#                     already have, instead of downloading it. FILE must match the pinned
#                     SHA-256 for this machine, or setup stops before unpacking it (#1216).
#   ./scripts/setup.sh --use-installed-sbcl   never download or install SBCL: use the one
#                     installed, and stop unless its --version is exactly the pinned version.
#   OURANOS_SOURCES_DIR=DIR ./scripts/setup.sh   download nothing: take every file from DIR,
#                     which scripts/offline-sources.lisp fills (#1469, Linux).
#
# Installs, all at the versions pinned in scripts/versions.env:
#   1. SBCL      -- Linux: the official binary tarball, into $SBCL_PREFIX (no sudo).
#                   macOS: Homebrew (upstream ships no macOS binaries -- see docs/ci.md).
#   2. Quicklisp -- into ~/quicklisp, with the dist pinned to a dated snapshot.
#   3. Coalton   -- a git checkout at the pinned commit in ~/common-lisp/coalton
#                   (it is NOT a Quicklisp system; ASDF finds ~/common-lisp by default).
#   4. libuv     -- built from libuv.pin into vendor/libuv by scripts/build-libuv.lisp.
#                   hyperion/server-uv, the default HTTP server, runs on it. This needs a C
#                   compiler; without one setup stops before installing anything and says
#                   what to install, unless --without-uv was given.
# It does NOT run bootstrap.lisp -- that is the next step, and the caller's choice:
#   sbcl --dynamic-space-size 4096 --script bootstrap.lisp
#
# Idempotent: anything already present at the right version is left alone.
set -eu

here=$(cd "$(dirname "$0")" && pwd)
root=$(dirname "$here")
check_only=0
ci=0
with_uv=1
sbcl_tarball=""
use_installed_sbcl=0
for arg in "$@"; do
  case "$arg" in
    --check) check_only=1;;
    --ci)    ci=1;;
    --without-uv) with_uv=0;;
    --sbcl-tarball=*) sbcl_tarball=${arg#--sbcl-tarball=};;
    --use-installed-sbcl) use_installed_sbcl=1;;
    -h|--help) sed -n '2,27p' "$0"; exit 0;;
    *) echo "setup.sh: unknown option $arg" >&2; exit 2;;
  esac
done

# The two ways of supplying SBCL without a download (#1216). They contradict each other, so
# setup refuses both at once rather than choosing. The tarball's path is made absolute here,
# because later steps change directory.
if [ -n "$sbcl_tarball" ] && [ "$use_installed_sbcl" -eq 1 ]; then
  echo "setup.sh: --sbcl-tarball and --use-installed-sbcl contradict each other; give one of them" >&2
  exit 2
fi
if [ -n "$sbcl_tarball" ]; then
  [ -f "$sbcl_tarball" ] || { echo "setup.sh: --sbcl-tarball: no file at $sbcl_tarball" >&2; exit 2; }
  sbcl_tarball=$(cd "$(dirname "$sbcl_tarball")" && printf '%s/%s' "$(pwd)" "$(basename "$sbcl_tarball")")
fi

# --- the pins ---------------------------------------------------------------
# shellcheck disable=SC2046  # deliberate: KEY=VALUE lines, no quoting/expansion
eval $(grep -E '^[A-Z][A-Z0-9_]*=' "$here/versions.env")
: "${SBCL_VERSION:?versions.env: SBCL_VERSION missing}"
: "${QUICKLISP_DIST:?versions.env: QUICKLISP_DIST missing}"

# Coalton's commit comes from the repo-root coalton.pin -- the single source of truth for it
# across every machine (docs/coalton-upstream.md). Deliberately NOT duplicated in
# versions.env: two files naming a Coalton commit is the drift this pin exists to prevent.
COALTON_REF=$(awk '/^sha[[:space:]]/ {print $2; exit}' "$root/coalton.pin" 2>/dev/null || true)
[ -n "$COALTON_REF" ] || { echo "setup.sh: no 'sha' line in $root/coalton.pin" >&2; exit 1; }
# An optional `repo` line lets the pin name a FORK. Without it we track upstream. This
# matters because a sha alone is only meaningful relative to a repository: a machine cloned
# from upstream and one cloned from a fork can disagree about what a sha even refers to.
COALTON_REPO=$(awk '/^repo[[:space:]]/ {print $2; exit}' "$root/coalton.pin" 2>/dev/null || true)
[ -n "$COALTON_REPO" ] || COALTON_REPO="https://github.com/coalton-lang/coalton"
# The full commit id and its tree id (#1462). Offline, Coalton comes from GitHub's archive of
# that commit, and the archive is accepted only if its files hash to the tree id.
COALTON_COMMIT=$(awk '/^commit[[:space:]]/ {print $2; exit}' "$root/coalton.pin" 2>/dev/null || true)
COALTON_TREE=$(awk '/^tree[[:space:]]/ {print $2; exit}' "$root/coalton.pin" 2>/dev/null || true)

prefix="${SBCL_PREFIX:-$HOME/.local}"
ql_home="${QUICKLISP_HOME:-$HOME/quicklisp}"
coalton_dir="${COALTON_DIR:-$HOME/common-lisp/coalton}"
os=$(uname -s)

# An offline build (#1469). When OURANOS_SOURCES_DIR names a directory, setup takes every file
# it would download from that directory, by the file's own name, and downloads nothing: not
# SBCL, not Quicklisp, its dist or its releases, not Coalton, and not the native libraries'
# sources, because the native build scripts read the same setting. It installs no system
# packages either; it reports the ones that are missing. A file that is not in the directory
# stops setup with a message naming it, and each file is checked against its pin as a
# downloaded one is. scripts/offline-sources.lisp fills the directory on a machine with network.
sources_dir="${OURANOS_SOURCES_DIR:-}"
if [ -n "$sources_dir" ]; then
  [ -d "$sources_dir" ] || { echo "setup.sh: OURANOS_SOURCES_DIR names $sources_dir, which is not a directory" >&2; exit 1; }
  sources_dir=$(cd "$sources_dir" && pwd)
  OURANOS_SOURCES_DIR=$sources_dir; export OURANOS_SOURCES_DIR
fi

info() { printf '==> %s\n' "$1"; }
note() { printf '    %s\n' "$1"; }
have() { command -v "$1" >/dev/null 2>&1; }
missing=0
need() { printf '  MISSING %s\n       fix: %s\n' "$1" "$2" >&2; missing=$((missing+1)); }

# Where sbcl actually is: PATH first, then our own install prefix. That second case matters
# more than it looks -- we install to ~/.local/bin, which is NOT on PATH in a non-login
# shell, so without this the doctor cannot see the SBCL it installed one line earlier and
# tells you to run setup.sh again. Forever.
sbcl_bin() {
  if have sbcl; then command -v sbcl
  elif [ -x "$prefix/bin/sbcl" ]; then echo "$prefix/bin/sbcl"
  fi
}
sbcl_version() {
  b=$(sbcl_bin)
  [ -n "$b" ] || { echo ''; return; }
  "$b" --version 2>/dev/null | awk '{print $2}'
}

# ONE scratch directory and ONE trap. There used to be two: install_sbcl set an EXIT trap
# for its tmpdir and install_quicklisp then REPLACED it with one for its own, so the SBCL
# tarball and its unpacked tree (~90 MB) were never cleaned up. A second `trap ... EXIT`
# does not add a handler, it overwrites the first.
scratch=""
# `return 0' is not decoration. An EXIT trap whose last command fails can leak that status
# as the script's, and the failing command here is the ordinary case: `test -n ""' when
# nothing was ever downloaded. A provisioning script that exits non-zero after succeeding
# is the exact dishonesty the rest of this file is being fixed for.
cleanup() { [ -n "$scratch" ] && rm -rf "$scratch"; return 0; }
trap cleanup EXIT
need_scratch() { [ -n "$scratch" ] || scratch=$(mktemp -d); }

# Download, and RETRY WHAT ACTUALLY GOES WRONG.
#
# `--retry N` alone was not enough, and the gap is documented rather than inferred: curl(1)
# says a transient error "means either: a timeout, an FTP 4xx response code or an HTTP 408,
# 429, 500, 502, 503, 504, 522 or 524 response code." A mirror that accepts the request and
# then closes MID-TRANSFER is exit 18 (partial file), which is in none of those categories,
# so curl gave up on the first occurrence despite --retry 4.
#
# That is not hypothetical: the first ever clean-machine run of this script (pre-publication issue 198) died
# exactly there, on a real SourceForge mirror, after 3m23s -- with `curl: (18) transfer
# closed with 11526315 bytes remaining to read` and nothing installed.
#
# --retry-all-errors covers it. The timeouts matter as much: without them a stalled mirror
# hangs indefinitely with no output, which is what those 3m23s looked like from outside.
# And the failure now names WHAT was being downloaded -- a bare curl error code does not
# tell a reader on a fresh machine which of three downloads just died.
fetch() {
  _url=$1; _out=$2; _what=$3
  if [ -n "$sources_dir" ]; then take_from_sources_dir "${_url##*/}" "$_out" "$_what"; return 0; fi
  curl -fsSL --retry 6 --retry-delay 2 --retry-all-errors \
       --connect-timeout 20 --max-time 900 -o "$_out" "$_url" \
    || { echo "setup.sh: downloading $_what failed (curl exit $?)" >&2
         echo "         $_url" >&2
         echo "         a transient mirror failure is the usual cause -- re-run setup.sh" >&2
         exit 1; }
}

# Copy the file called NAME from OURANOS_SOURCES_DIR to OUT, or stop naming it. The caller
# checks it against its pin, as it would a download.
take_from_sources_dir() {
  _name=$1; _out=$2; _what=$3
  if [ ! -f "$sources_dir/$_name" ]; then
    echo "setup.sh: OURANOS_SOURCES_DIR is set, so nothing is downloaded, and $_name ($_what) is not in $sources_dir" >&2
    exit 1
  fi
  cp "$sources_dir/$_name" "$_out"
  note "$_what: taken from OURANOS_SOURCES_DIR"
}

# The SHA-256 of a file, as lowercase hex. sha256sum on Linux, shasum on macOS.
sha256_of() {
  if have sha256sum; then sha256sum "$1" | cut -d' ' -f1
  else shasum -a 256 "$1" | cut -d' ' -f1; fi
}

# Check a download against its pin in versions.env BEFORE anything unpacks or loads it (#211).
# On a mismatch, or when there is no pin for it, delete the file and stop: a download that
# cannot be checked is not run.
verify_sha256() {
  _file=$1; _want=$2; _what=$3; _from=${4:-scripts/versions.env}
  if [ -z "$_want" ]; then
    rm -f "$_file"
    echo "setup.sh: no pinned SHA-256 for $_what in scripts/versions.env -- refusing to use it unchecked" >&2
    exit 1
  fi
  _got=$(sha256_of "$_file")
  if [ "$_got" != "$_want" ]; then
    rm -f "$_file"
    echo "setup.sh: $_what does not match its pinned SHA-256 -- deleted, not used" >&2
    echo "         expected $_want  ($_from)" >&2
    echo "         got      $_got" >&2
    exit 1
  fi
  note "$_what: SHA-256 verified"
}

# --- 1. SBCL ----------------------------------------------------------------

# Set arch, sbcl_arch, tarball and url for the pinned Linux binary. Returns 1 when SBCL has
# no name for this machine's architecture at all.
linux_sbcl_url() {
  arch=$(uname -m)
  case "$arch" in
    x86_64) sbcl_arch=x86-64;;
    aarch64|arm64) sbcl_arch=arm64;;
    *) return 1;;
  esac
  tarball="sbcl-$SBCL_VERSION-$sbcl_arch-linux-binary.tar.bz2"
  url="https://downloads.sourceforge.net/project/sbcl/sbcl/$SBCL_VERSION/$tarball"
}

# Whether SBCL publishes no Linux binary for this machine at the pinned version. SBCL does
# not build a Linux binary for every architecture: no 2.6.x release up to 2.6.11 has one for
# arm64 (#9). This asks the download server rather than keeping a list, so it stays right
# when a release adds or drops one. Only a 404 counts as "not published"; any other failure
# is left for the download itself to report, because it is usually a mirror problem that a
# re-run fixes. The answer is kept in linux_binary_answer: "missing" (a 404, or an architecture
# SBCL has no name for), "published", or "unknown" (no answer, or any other status).
pinned_linux_binary_missing() {
  linux_binary_answer=missing
  linux_sbcl_url || return 0
  # Offline, nothing is asked. Whether the tarball is in OURANOS_SOURCES_DIR is what counts,
  # and fetch reports that by name.
  if [ -n "$sources_dir" ]; then linux_binary_answer=published; return 1; fi
  _code=$(curl -sIL -o /dev/null -w '%{http_code}' --retry 3 --retry-delay 2 \
               --connect-timeout 20 --max-time 60 "$url" 2>/dev/null || true)
  case "$_code" in
    404) linux_binary_answer=missing; return 0;;
    2??) linux_binary_answer=published;;
    *)   linux_binary_answer=unknown;;
  esac
  return 1
}

# Whether an SBCL of another version is accepted on this Linux machine: when SBCL publishes no
# binary for it at the pinned version, or, on arm64, when the download server gave no answer.
# No 2.6.x release up to 2.6.11 has an arm64 Linux binary (#9), so on arm64 an unreachable
# server leaves the usual case in place instead of failing the check on a network problem
# (#1402). On x86-64 a binary is always published, so an unknown answer is not enough there.
linux_other_version_accepted() {
  if pinned_linux_binary_missing; then return 0; fi
  [ "$linux_binary_answer" = "unknown" ] && [ "$sbcl_arch" = "arm64" ]
}

# Explain that there is no binary to install, and what to do instead. The fix is the
# reader's to choose, so this names both and exits rather than picking one.
refuse_missing_linux_binary() {
  {
    echo "setup.sh: SBCL does not publish a Linux binary for $arch at version $SBCL_VERSION, the version"
    echo "         scripts/versions.env pins, so there is nothing for setup.sh to download."
    [ -n "${url:-}" ] && echo "         (checked $url: not found)"
    echo "         Install an SBCL yourself, then run setup.sh again. It will use that SBCL and"
    echo "         warn that its version differs from the pin. Either of these works:"
    echo "           - your distribution's package:  sudo apt install sbcl   |  sudo dnf install sbcl"
    echo "           - SBCL $SBCL_VERSION built from source: https://www.sbcl.org/getting.html"
    echo "             (building needs an existing Lisp; the distribution's sbcl will do)"
  } >&2
  exit 1
}

# Install SBCL from the tarball given with --sbcl-tarball, for a machine that cannot download
# it (#1216; SourceForge refuses SBCL downloads in some locations). The file must have the
# pinned SHA-256 for this machine's architecture, checked before anything unpacks it, exactly as
# a download is. Unlike a download, the file is never deleted: it belongs to the developer, and
# on a mismatch the message says so and leaves it where it is. Nothing here uses the network.
install_sbcl_from_tarball() {
  if ! linux_sbcl_url; then
    echo "setup.sh: --sbcl-tarball: SBCL has no Linux binary name for $(uname -m)" >&2
    exit 1
  fi
  case "$sbcl_arch" in
    x86-64) _want=${SBCL_SHA256_X86_64_LINUX:-};;
    *)      _want="";;
  esac
  if [ -z "$_want" ]; then
    echo "setup.sh: --sbcl-tarball: scripts/versions.env pins no SHA-256 for SBCL $SBCL_VERSION on $sbcl_arch-linux," >&2
    echo "         so $sbcl_tarball cannot be checked -- refusing to install it unchecked" >&2
    exit 1
  fi
  _got=$(sha256_of "$sbcl_tarball")
  if [ "$_got" != "$_want" ]; then
    echo "setup.sh: --sbcl-tarball: $sbcl_tarball is not the pinned SBCL $SBCL_VERSION $sbcl_arch-linux tarball" >&2
    echo "         expected SHA-256 $_want  (SBCL_SHA256_X86_64_LINUX in scripts/versions.env)" >&2
    echo "         got      SHA-256 $_got" >&2
    echo "         Nothing was unpacked or installed, and the file was left where it is." >&2
    exit 1
  fi
  note "$sbcl_tarball: SHA-256 verified (the pinned $tarball)"
  have bzip2 || { echo "setup.sh: bzip2 is required to unpack the SBCL tarball (sudo apt install bzip2)" >&2; exit 1; }
  info "installing SBCL $SBCL_VERSION from $sbcl_tarball -> $prefix"
  need_scratch
  tar -xjf "$sbcl_tarball" -C "$scratch"
  (cd "$scratch/sbcl-$SBCL_VERSION-$sbcl_arch-linux" && INSTALL_ROOT="$prefix" sh install.sh >/dev/null)
  note "sbcl -> $prefix/bin/sbcl   (SBCL_HOME=$prefix/lib/sbcl)"
}

install_sbcl() {
  case "$os" in
    Linux)
      if [ -n "$sbcl_tarball" ]; then install_sbcl_from_tarball; return 0; fi
      if pinned_linux_binary_missing; then refuse_missing_linux_binary; fi
      # The upstream tarball is .tar.bz2, and tar shells out to the bzip2 BINARY to unpack
      # it. A minimal image (WSL, containers, CI base images) often has tar but not bzip2,
      # and the failure -- "tar (child): bzip2: Cannot exec" -- names tar, not the missing
      # package.
      have bzip2 || { echo "setup.sh: bzip2 is required to unpack the SBCL tarball (sudo apt install bzip2)" >&2; exit 1; }
      info "installing SBCL $SBCL_VERSION -> $prefix"
      need_scratch
      fetch "$url" "$scratch/$tarball" "SBCL $SBCL_VERSION"
      case "$sbcl_arch" in
        x86-64) sbcl_sha=${SBCL_SHA256_X86_64_LINUX:-};;
        *)      sbcl_sha="";;
      esac
      verify_sha256 "$scratch/$tarball" "$sbcl_sha" "the SBCL $SBCL_VERSION tarball ($tarball)"
      tar -xjf "$scratch/$tarball" -C "$scratch"
      (cd "$scratch/sbcl-$SBCL_VERSION-$sbcl_arch-linux" && INSTALL_ROOT="$prefix" sh install.sh >/dev/null)
      note "sbcl -> $prefix/bin/sbcl   (SBCL_HOME=$prefix/lib/sbcl)"
      ;;
    Darwin)
      if [ -n "$sbcl_tarball" ]; then
        echo "setup.sh: --sbcl-tarball installs a Linux binary tarball; on macOS SBCL comes from Homebrew" >&2
        exit 1
      fi
      # Upstream publishes NO macOS binaries (the 2.6.6 release carries linux + windows
      # only), so Homebrew decides the version installed here. The check at the end fails
      # when that is not the pinned version (#1398), and says how to build the pinned one.
      have brew || { echo "setup.sh: Homebrew required on macOS (https://brew.sh)" >&2; exit 1; }
      info "installing SBCL via Homebrew (upstream ships no macOS binary; version is brew's)"
      brew list sbcl >/dev/null 2>&1 || brew install sbcl
      ;;
    *) echo "setup.sh: unsupported OS $os (Windows: use scripts/setup.ps1)" >&2; exit 1;;
  esac
}

# --- system libraries the tree binds at LOAD time ---------------------------
#
# Not build dependencies: a plain `ql:quickload' needs them, and without them the failure
# is a CFFI "Unable to load any of the alternatives" deep inside ASDF, naming a soname
# rather than a package anyone can install.
#
#   libsqlite3 -- cl-sqlite, under mnemosyne's default backend.
#
# Setup does not install or check libev. Woo binds it at load time, and until #373
# hyperion/woo declared clack-handler-woo (and praxeon/web before that, pre-publication
# issue 218). No tree system loads Woo now. An app that adds clack-handler-woo, and the
# scripts under hyperion/bench, install libev themselves.
#
# LIBSQLITE3 IS HERE BECAUSE THE CLEAN-MACHINE RUN FOUND IT (pre-publication issue 198), and it is the better
# illustration of why this list exists. On a stock ubuntu:24.04 the documented sequence
# reported success end to end -- setup.sh exited 0, bootstrap.lisp exited 0, bin/cons was
# built and ran -- while mnemosyne could not load AT ALL. bootstrap's warm step is an
# optimisation and deliberately non-fatal, so it printed "warm step exited 1 -- continuing"
# and carried on. Nothing in the sequence a reader is told to run said the tree was broken.
#
# macOS needs nothing here: libsqlite3 ships with the OS.

as_root=""
root_ready=""
ensure_root() {
  if [ -z "$root_ready" ]; then
    if [ "$(id -u)" = "0" ]; then as_root=""; root_ready=yes
    elif have sudo && sudo -n true 2>/dev/null; then as_root="sudo -n"; root_ready=yes
    else root_ready=no
    fi
  fi
  [ "$root_ready" = yes ]
}

# THREE cases, and the old code collapsed two of them into the wrong one: it asked
# `sudo -n true' and, on failure, said "sudo needs a password". As ROOT with no sudo binary
# -- every stock container, and the machine this was first measured on -- that is wrong
# twice over: root needs no sudo, and there is no sudo there to want a password.
ensure_lib() {
  _pat=$1; _apt=$2; _dnf=$3; _pac=$4; _why=$5
  case "$os" in
    Linux)
      if ldconfig -p 2>/dev/null | grep -q "$_pat"; then note "$_apt present"; return 0; fi
      if [ -n "$sources_dir" ]; then
        note "$_apt missing, and OURANOS_SOURCES_DIR is set, so setup installs no packages -- install $_apt first ($_why)"
        return 0
      fi
      ensure_root || {
        note "$_apt missing and this shell cannot get root -- run: sudo apt install $_apt  ($_why)"
        return 0
      }
      info "installing $_apt ($_why)"
      # shellcheck disable=SC2086  # $as_root is a command prefix, empty when we are root
      if have apt-get; then
        $as_root apt-get update -qq >/dev/null 2>&1 || true
        $as_root apt-get install -y "$_apt" >/dev/null 2>&1 || note "apt-get failed; install $_apt by hand"
      elif have dnf; then $as_root dnf install -y "$_dnf" >/dev/null 2>&1 || note "dnf failed; install $_dnf by hand"
      elif have pacman; then $as_root pacman -S --noconfirm "$_pac" >/dev/null 2>&1 || note "pacman failed; install $_pac by hand"
      else note "install $_apt yourself ($_why): apt $_apt | dnf $_dnf | pacman $_pac"
      fi
      ;;
    Darwin) : ;;   # libsqlite3 ships with macOS
  esac
}

install_system_libs() {
  ensure_lib 'libsqlite3\.so' libsqlite3-dev libsqlite3-devel sqlite3 "cl-sqlite needs it to load mnemosyne"
}

export_sbcl_env() {
  case "$os" in
    Linux)
      PATH="$prefix/bin:$PATH"; export PATH
      SBCL_HOME="$prefix/lib/sbcl"; export SBCL_HOME
      if [ "$ci" -eq 1 ] && [ -n "${GITHUB_PATH:-}" ]; then
        echo "$prefix/bin" >> "$GITHUB_PATH"
        echo "SBCL_HOME=$prefix/lib/sbcl" >> "${GITHUB_ENV:-/dev/null}"
      fi
      ;;
  esac
}

# --- 2. Quicklisp -----------------------------------------------------------
install_quicklisp() {
  if [ -n "$sources_dir" ]; then install_quicklisp_offline; return 0; fi
  info "installing Quicklisp -> $ql_home"
  need_scratch
  fetch https://beta.quicklisp.org/quicklisp.lisp "$scratch/quicklisp.lisp" "quicklisp.lisp"
  verify_sha256 "$scratch/quicklisp.lisp" "${QUICKLISP_LISP_SHA256:-}" "quicklisp.lisp"
  sbcl --non-interactive --no-userinit --load "$scratch/quicklisp.lisp" \
       --eval "(quicklisp-quickstart:install :path \"$ql_home/\")" >/dev/null
  register_quicklisp_in_init_file
}

# The file name and SHA-256 of each file client-info.sexp lists, one "NAME SHA256" line each:
# quicklisp.tar, setup.lisp and asdf.lisp.
client_info_files() {
  sbcl --noinform --non-interactive --no-sysinit --no-userinit --eval "(let ((info (with-open-file (in \"$1\") (let ((*read-eval* nil)) (read in))))) (dolist (key '(:client-tar :setup :asdf)) (let* ((part (getf info key)) (url (getf part :url))) (format t \"~A ~A~%\" (subseq url (1+ (position #\\/ url :from-end t))) (getf part :sha256)))))"
}

# Quicklisp without its installer, which downloads the client (#1469). quicklisp.lisp unpacks
# quicklisp.tar into the Quicklisp directory and puts setup.lisp, asdf.lisp and
# client-info.sexp beside it, and that is what this does, from OURANOS_SOURCES_DIR. The client
# is the one QUICKLISP_CLIENT_VERSION names: client-info.sexp is checked against its pin, and
# the other three files against the SHA-256 client-info.sexp gives for each. Creating dists/
# stops setup.lisp from installing the newest dist the first time it loads; pin_quicklisp_dist
# installs the pinned one instead.
install_quicklisp_offline() {
  info "installing Quicklisp client $QUICKLISP_CLIENT_VERSION from OURANOS_SOURCES_DIR -> $ql_home"
  need_scratch
  take_from_sources_dir client-info.sexp "$scratch/client-info.sexp" "Quicklisp's client-info.sexp"
  verify_sha256 "$scratch/client-info.sexp" "${QUICKLISP_CLIENT_INFO_SHA256:-}" "Quicklisp's client-info.sexp"
  client_info_files "$scratch/client-info.sexp" > "$scratch/client-files" \
    && [ "$(wc -l < "$scratch/client-files")" -eq 3 ] || {
      echo "setup.sh: could not read the three file names and SHA-256s from Quicklisp's client-info.sexp" >&2
      exit 1
    }
  while read -r _name _sha; do
    take_from_sources_dir "$_name" "$scratch/$_name" "Quicklisp's $_name"
    verify_sha256 "$scratch/$_name" "$_sha" "Quicklisp's $_name" "client-info.sexp"
  done < "$scratch/client-files"
  mkdir -p "$ql_home/dists"
  tar -xf "$scratch/quicklisp.tar" -C "$ql_home"
  cp "$scratch/setup.lisp" "$scratch/asdf.lisp" "$scratch/client-info.sexp" "$ql_home/"
  install_quicklisp_hook
  register_quicklisp_in_init_file
}

# Put scripts/quicklisp-sources-dir.lisp into Quicklisp's local-init/, which every process that
# loads Quicklisp loads. While OURANOS_SOURCES_DIR is set it gives Quicklisp each file from
# there instead of downloading it, and checks each release archive against releases.txt.
# While it is unset, Quicklisp downloads as before.
install_quicklisp_hook() {
  mkdir -p "$ql_home/local-init"
  cp "$here/quicklisp-sources-dir.lisp" "$ql_home/local-init/ouranos-sources-dir.lisp"
  note "Quicklisp takes its downloads from OURANOS_SOURCES_DIR ($ql_home/local-init/ouranos-sources-dir.lisp)"
}

# Check the pinned dist's three index files in OURANOS_SOURCES_DIR against their pins before
# Quicklisp reads any of them. Each is copied first, because verify_sha256 deletes a file that
# does not match, and the directory is not this script's to change.
verify_quicklisp_index_files() {
  need_scratch
  for _pair in "distinfo.txt:${QUICKLISP_DISTINFO_SHA256:-}" "releases.txt:${QUICKLISP_RELEASES_SHA256:-}" \
               "systems.txt:${QUICKLISP_SYSTEMS_SHA256:-}"; do
    _name=${_pair%%:*}
    take_from_sources_dir "$_name" "$scratch/$_name" "the Quicklisp dist's $_name"
    verify_sha256 "$scratch/$_name" "${_pair#*:}" "the Quicklisp dist's $_name"
  done
}

# Whether a plain `sbcl`, which reads the developer's own init files, starts with Quicklisp
# loaded. This asks SBCL rather than searching ~/.sbclrc for a line, because an init file can
# load Quicklisp in more than one way.
plain_sbcl_has_quicklisp() {
  _b=$(sbcl_bin)
  [ -n "$_b" ] || return 1
  "$_b" --non-interactive --eval '(format t "~&QL-LOADED ~A~%" (if (find-package "QL") "yes" "no"))' \
        2>/dev/null | grep -q '^QL-LOADED yes$'
}

# The manual fix, printed by the step below when it fails and by the doctor.
quicklisp_init_fix() {
  printf '       fix: in sbcl, run (load "%s/setup.lisp")\n' "$ql_home"
  printf '            then (ql:add-to-init-file) and press Enter\n'
}

# Add Quicklisp's loader to the SBCL init file (~/.sbclrc), so that a plain `sbcl` has the QL
# package. Before #1213 setup never did this, and nothing reported it: every step here and the
# bootstrap load setup.lisp explicitly, and the doctor only checked that ~/quicklisp exists.
#
# It runs only when this script installed Quicklisp itself, and not on CI, where nothing reads
# the init file. When Quicklisp was already installed, setup does not touch ~/.sbclrc
# (scripts/verify-tree.lisp also treats it as the developer's file). A fresh install can still
# meet an existing ~/.sbclrc the developer wrote: if that file already makes plain sbcl load
# Quicklisp, nothing is added; otherwise Quicklisp's block is appended to it.
#
# A failure here only warns. The init file is a convenience for the REPL and the build does not
# read it, so a read-only ~/.sbclrc (a home-manager symlink, for example) must not stop the
# Quicklisp dist and Coalton from installing. The doctor reports the missing loader on every
# later run. ql:add-to-init-file waits for Enter before it writes, and
# ql-util:without-prompting answers that.
register_quicklisp_in_init_file() {
  [ "$ci" -eq 0 ] || return 0
  if plain_sbcl_has_quicklisp; then
    note "the SBCL init file already loads Quicklisp; left unchanged"
    return 0
  fi
  if _out=$(sbcl --non-interactive --no-userinit --load "$ql_home/setup.lisp" \
                 --eval '(ql-util:without-prompting (format t "~&INIT-FILE ~A~%" (ql:add-to-init-file)))' 2>&1); then
    _init=$(printf '%s\n' "$_out" | sed -n 's/^INIT-FILE //p')
  else
    _init=""
  fi
  if [ -n "$_init" ]; then
    note "added Quicklisp to $_init, so a plain sbcl loads it"
  else
    note "WARNING: could not add Quicklisp to the SBCL init file; the build does not need it, a plain sbcl REPL does"
    quicklisp_init_fix
  fi
  return 0
}

pin_quicklisp_dist() {
  current=$(awk -F': *' '/^version:/{print $2}' "$ql_home/dists/quicklisp/distinfo.txt" 2>/dev/null || echo '')
  [ "$current" = "$QUICKLISP_DIST" ] && { note "Quicklisp dist $current (pinned)"; return 0; }
  info "pinning Quicklisp dist $current -> $QUICKLISP_DIST"
  [ -z "$sources_dir" ] || verify_quicklisp_index_files
  sbcl --non-interactive --no-userinit --load "$ql_home/setup.lisp" \
       --eval "(ql-dist:install-dist \"http://beta.quicklisp.org/dist/quicklisp/$QUICKLISP_DIST/distinfo.txt\" :replace t :prompt nil)" >/dev/null
}

# --- 3. Coalton -------------------------------------------------------------
# Offline (OURANOS_SOURCES_DIR), Coalton comes from GitHub's archive of the pinned commit,
# coalton-<commit>.tar.gz, and not from a git clone (#1462). The archive is extracted beside
# $coalton_dir and accepted only if its files hash to coalton.pin's tree id
# (scripts/tree-id.sh). A file of the right name with other contents is refused.
install_coalton_offline() {
  if [ -z "$COALTON_COMMIT" ] || [ -z "$COALTON_TREE" ]; then
    echo "setup.sh: coalton.pin has no 'commit' or no 'tree' line, which an offline build needs to check Coalton's archive" >&2
    exit 1
  fi
  if [ -d "$coalton_dir" ]; then
    _have=$(sh "$root/scripts/tree-id.sh" "$coalton_dir" 2>/dev/null || echo "")
    if [ "$_have" = "$COALTON_TREE" ]; then note "Coalton already at the pinned $COALTON_REF (tree $COALTON_TREE)"; return 0; fi
    echo "setup.sh: $coalton_dir exists and is not the pinned Coalton $COALTON_REF (its files hash to ${_have:-nothing}, the pin's tree is $COALTON_TREE). Offline, setup does not replace it; move it aside and run setup again." >&2
    exit 1
  fi
  _archive="$sources_dir/coalton-$COALTON_COMMIT.tar.gz"
  if [ ! -f "$_archive" ]; then
    echo "setup.sh: OURANOS_SOURCES_DIR is set, so nothing is downloaded, and coalton-$COALTON_COMMIT.tar.gz (Coalton at the pinned commit, from $COALTON_REPO/archive/$COALTON_COMMIT.tar.gz) is not in $OURANOS_SOURCES_DIR" >&2
    exit 1
  fi
  info "extracting Coalton $COALTON_REF from $_archive"
  mkdir -p "$(dirname "$coalton_dir")"
  _unpack="$coalton_dir.partial"
  rm -rf "${_unpack:?}"
  mkdir "$_unpack"
  tar -xzf "$_archive" -C "$_unpack"
  _top="$_unpack/coalton-$COALTON_COMMIT"
  [ -d "$_top" ] || { echo "setup.sh: $_archive does not hold the directory coalton-$COALTON_COMMIT" >&2; rm -rf "${_unpack:?}"; exit 1; }
  _have=$(sh "$root/scripts/tree-id.sh" "$_top")
  if [ "$_have" != "$COALTON_TREE" ]; then
    rm -rf "${_unpack:?}"
    echo "setup.sh: the files in $_archive hash to the tree $_have, and coalton.pin's tree is $COALTON_TREE, so it is not Coalton at $COALTON_REF. It was not used." >&2
    exit 1
  fi
  mv "$_top" "$coalton_dir"
  rm -rf "${_unpack:?}"
  note "Coalton $COALTON_REF: the archive's files hash to the pinned tree $COALTON_TREE"
}

install_coalton() {
  if [ -n "$sources_dir" ]; then install_coalton_offline; return; fi
  _source="$COALTON_REPO"
  if [ -d "$coalton_dir/.git" ]; then
    # coalton.pin carries a SHORT sha, so compare RESOLVED commit ids -- a string compare
    # against HEAD's full sha never matches and would re-checkout on every run.
    current=$(git -C "$coalton_dir" rev-parse HEAD 2>/dev/null || echo "")
    want=$(git -C "$coalton_dir" rev-parse "$COALTON_REF^{commit}" 2>/dev/null || echo "")
    if [ -n "$want" ] && [ "$current" = "$want" ]; then note "Coalton already at the pinned $COALTON_REF"; return 0; fi
    info "fetching Coalton -> $COALTON_REF"
    git -C "$coalton_dir" fetch --quiet origin
  else
    info "cloning Coalton from $_source -> $coalton_dir"
    mkdir -p "$(dirname "$coalton_dir")"
    git clone --quiet "$_source" "$coalton_dir"
  fi
  # A checkout pointing at a different remote than the pin declares will fetch shas that do
  # not exist there (or, worse, DIFFERENT commits with the same short prefix). Say so.
  origin=$(git -C "$coalton_dir" remote get-url origin 2>/dev/null || echo "")
  if [ -n "$origin" ] && [ "$origin" != "$COALTON_REPO" ]; then
    note "WARNING: $coalton_dir tracks $origin but coalton.pin declares $COALTON_REPO"
  fi
  git -C "$coalton_dir" checkout --quiet "$COALTON_REF" || {
    echo "setup.sh: commit $COALTON_REF not found in $coalton_dir (wrong remote, or fetch failed)" >&2
    exit 1
  }
}

# Install the Quicklisp releases Coalton's compiler depends on, before anything loads Coalton.
#
# Quicklisp installs a dist system's dependencies before loading it, because the dist lists
# them. Coalton is a git checkout, not a dist system, so Quicklisp finds its dependencies one
# error at a time. `coalton/library' has `:defsystem-depends-on ("coalton-asdf")', which loads
# coalton-compiler while ASDF is still reading coalton.asd, so each missing release raises
# MISSING-DEPENDENCY inside that form. Quicklisp installs the release and retries, and SBCL
# prints "While evaluating the form starting at line 23 ... compilation unit aborted" for
# each one: four times on a fresh machine, twice in the release job (#8). It is harmless, but
# it looks exactly like a real error. The list is read from coalton-compiler.asd, so it
# follows the Coalton pin. Loading that .asd does not load its dependencies, and on a machine
# that already has them this step only checks.
install_coalton_deps() {
  sbcl --non-interactive --no-userinit --load "$ql_home/setup.lisp" \
       --eval "(asdf:load-asd \"$coalton_dir/coalton-compiler.asd\")" \
       --eval '(ql:quickload (asdf:system-depends-on (asdf:find-system "coalton-compiler")) :silent t)' \
       >/dev/null || {
    echo "setup.sh: installing the Quicklisp releases Coalton depends on failed" >&2
    exit 1
  }
  note "Coalton's Quicklisp dependencies are installed"
}

# --- 4. libuv (#504) ----------------------------------------------------------
#
# hyperion/server-uv is the default HTTP server, and it runs on libuv, so setup builds the
# pinned libuv by default. scripts/build-libuv.lisp does the build; this section only decides
# whether a compiler is there and runs it. The build takes a few seconds and is skipped when
# vendor/libuv already holds a build of the pinned release.

# Whether this machine has a C compiler build-libuv.lisp can use. It looks for the same names
# that script does. On macOS /usr/bin/cc is present even without the Xcode Command Line Tools:
# it is a stub that opens an installer dialog and fails. So there `xcode-select -p' is asked
# as well; it exits non-zero, and opens nothing, when no developer tools are installed.
have_c_compiler() {
  have cc || have gcc || have clang || return 1
  case "$os" in
    Darwin) xcode-select -p >/dev/null 2>&1;;
    *) return 0;;
  esac
}

# Print what to install for a C compiler, and how to go on without libuv. One copy, used by
# the prerequisite check before anything is installed and by the doctor.
c_compiler_fix() {
  case "$os" in
    Darwin) printf '       fix: xcode-select --install     (the Xcode Command Line Tools)\n';;
    *)      printf '       fix: sudo apt install build-essential   |  sudo dnf install gcc   |  sudo pacman -S gcc\n';;
  esac
  printf '            then run ./scripts/setup.sh again\n'
  printf '            or, to set up without libuv: ./scripts/setup.sh --without-uv\n'
}
need_c_compiler() {
  printf '  MISSING a C compiler (setup builds libuv with it; hyperion/server-uv, the default HTTP server, runs on libuv)\n' >&2
  c_compiler_fix >&2
  missing=$((missing+1))
}

# On Linux with root, install a compiler the way the libraries above are installed. Without
# root the prerequisite check has already stopped setup with the command to run.
ensure_c_compiler() {
  have_c_compiler && return 0
  [ -z "$sources_dir" ] || return 0   # offline: no packages; the doctor names the compiler
  { [ "$os" = "Linux" ] && ensure_root; } || return 0
  info "installing a C compiler (to build libuv)"
  # shellcheck disable=SC2086  # $as_root is a command prefix, empty when we are root
  if have apt-get; then
    $as_root apt-get update -qq >/dev/null 2>&1 || true
    $as_root apt-get install -y build-essential >/dev/null 2>&1 || note "apt-get failed; install build-essential by hand"
  elif have dnf; then $as_root dnf install -y gcc >/dev/null 2>&1 || note "dnf failed; install gcc by hand"
  elif have pacman; then $as_root pacman -S --noconfirm gcc >/dev/null 2>&1 || note "pacman failed; install gcc by hand"
  else note "install a C compiler yourself: apt build-essential | dnf gcc | pacman gcc"
  fi
}

# The file build-libuv.lisp writes, by platform. Kept in step with PLATFORM-SPEC there.
libuv_library() {
  case "$os" in
    Darwin) echo "$root/vendor/libuv/lib/libuv.1.dylib";;
    *)      echo "$root/vendor/libuv/lib/libuv.so.1";;
  esac
}
libuv_pin_version() { awk '/^version[[:space:]]/ {print $2; exit}' "$root/libuv.pin" 2>/dev/null; }
libuv_built_version() { awk '/^version[[:space:]]/ {print $2; exit}' "$root/vendor/libuv/BUILT-FROM" 2>/dev/null; }

build_libuv() {
  info "building libuv from libuv.pin (scripts/build-libuv.lisp)"
  sbcl --dynamic-space-size 4096 --script "$here/build-libuv.lisp" || {
    echo "setup.sh: building libuv failed -- see the output above." >&2
    echo "         hyperion/server-uv, the default HTTP server, cannot start without it." >&2
    echo "         Fix what it names and run ./scripts/setup.sh again, or skip libuv with" >&2
    echo "         ./scripts/setup.sh --without-uv" >&2
    exit 1
  }
}

# --- report / act -----------------------------------------------------------
info "Ouranos setup on $os ($(uname -m)) -- pins: SBCL $SBCL_VERSION, QL dist $QUICKLISP_DIST, Coalton $COALTON_REF"
[ -z "$sources_dir" ] || note "offline: every file comes from OURANOS_SOURCES_DIR=$sources_dir, and nothing is downloaded"

# THE DOCTOR, as a function, because it is now called TWICE: for `--check', and again at
# the END of an install to verify that the install actually worked.
#
# That second call is the point. `setup.sh' used to exit 0 while leaving the machine
# unprovisioned -- libev, which setup installed then, needed root, and when it could not get
# root it printed a note and returned success. getting-started.md then told the reader to run
# bootstrap.lisp, which quickloaded praxeon, which then declared clack-handler-woo, which binds
# libev at LOAD time. So
# the documented sequence was "setup succeeds, the next command fails", and the script had
# a doctor that knew better sitting right next to the installer that did not ask it (pre-publication issue 198).
#
# Returns 0 when the machine is provisioned, 1 otherwise. Never exits: the caller decides.
run_doctor() {
  missing=0
  [ -n "$sources_dir" ] || have curl || need "curl" "your package manager (apt install curl / brew install curl)"
  have git  || need "git"  "apt install git   |  brew install git"
  have tar  || need "tar"  "apt install tar"
  # Linux only: the SBCL tarball is bz2-compressed and tar needs the bzip2 binary for it.
  if [ "$os" = "Linux" ] && ! have bzip2; then need "bzip2 (to unpack the SBCL tarball)" "sudo apt install bzip2"; fi
  v=$(sbcl_version)
  if [ -z "$v" ]; then need "SBCL" "./scripts/setup.sh   (installs $SBCL_VERSION)"
  elif [ "$v" != "$SBCL_VERSION" ] && [ "$use_installed_sbcl" -eq 1 ]; then
    # With --use-installed-sbcl a different version is a gap, not a warning, on every OS.
    need "SBCL $SBCL_VERSION (found $v at $(sbcl_bin); --use-installed-sbcl needs the pinned version)" "install SBCL $SBCL_VERSION, or run setup.sh without --use-installed-sbcl"
  elif [ "$v" != "$SBCL_VERSION" ] && [ "$os" = "Linux" ] && linux_other_version_accepted; then
    # The one version difference that is not a failure: SBCL publishes no Linux binary for
    # this machine at the pinned version, and setup told the reader to install their own.
    if [ "$linux_binary_answer" = "unknown" ]; then
      printf '  WARN    SBCL %s installed, pin is %s (could not ask downloads.sourceforge.net whether SBCL publishes a %s Linux binary for %s)\n' "$v" "$SBCL_VERSION" "$SBCL_VERSION" "$arch"
    else
      printf '  WARN    SBCL %s installed, pin is %s (SBCL publishes no %s Linux binary for %s)\n' "$v" "$SBCL_VERSION" "$SBCL_VERSION" "$arch"
    fi
  elif [ "$v" != "$SBCL_VERSION" ]; then
    # A different version is a failure, on macOS too (#1398). Until then macOS printed PASS for
    # any version, because Homebrew decides the version there, and the CI leg ran Homebrew's
    # 2.6.11 against a 2.6.10 pin with two suites failing and nothing reporting the mismatch.
    case "$os" in
      Darwin) need "SBCL $SBCL_VERSION (found $v at $(sbcl_bin))" "Homebrew installs only its current SBCL. Build the pinned one with scripts/build-sbcl.sh --skip-tests, then run install.sh from its tarball with INSTALL_ROOT=$prefix, and put $prefix/bin first on PATH";;
      *)      need "SBCL $SBCL_VERSION (found $v at $(sbcl_bin))" "./scripts/setup.sh installs $SBCL_VERSION into $prefix; put $prefix/bin first on PATH";;
    esac
  else printf '  PASS    SBCL %s\n' "$v"; fi
  # Installed but invisible to a plain shell is a different problem from missing, and needs
  # a different fix -- say which.
  if [ -n "$v" ] && ! have sbcl; then
    printf '  WARN    sbcl is at %s but NOT on PATH\n       fix: export PATH="%s/bin:$PATH" SBCL_HOME="%s/lib/sbcl"\n' \
           "$(sbcl_bin)" "$prefix" "$prefix"
  fi
  if [ -f "$ql_home/setup.lisp" ]; then printf '  PASS    Quicklisp at %s\n' "$ql_home"
  else need "Quicklisp" "./scripts/setup.sh"; fi
  # A WARN, not a gap: the build loads setup.lisp itself, so only the REPL is affected. Setup
  # writes the init file only on a fresh Quicklisp install (#1213), so this line is what reports
  # an install whose init-file step failed, on every later run. Not on CI, where nothing reads
  # the init file.
  if [ "$ci" -eq 0 ] && [ -f "$ql_home/setup.lisp" ] && ! plain_sbcl_has_quicklisp; then
    printf '  WARN    a plain sbcl does not load Quicklisp (the build does not need it; the REPL does)\n'
    quicklisp_init_fix
  fi
  # Checking the directory EXISTS is not enough: a checkout at the wrong commit is the exact
  # drift coalton.pin exists to catch, and it is invisible until something behaves oddly.
  if [ -d "$coalton_dir/.git" ]; then
    ch=$(git -C "$coalton_dir" rev-parse HEAD 2>/dev/null || echo "")
    want=$(git -C "$coalton_dir" rev-parse "$COALTON_REF^{commit}" 2>/dev/null || echo "")
    if [ -n "$want" ] && [ "$ch" = "$want" ]; then printf '  PASS    Coalton at %s (pinned %s)\n' "$coalton_dir" "$COALTON_REF"
    elif [ -z "$want" ]; then need "Coalton pin $COALTON_REF not in $coalton_dir" "./scripts/setup.sh   (fetches, or the remote is wrong)"
    else need "Coalton is at $(echo "$ch" | cut -c1-8), pin says $COALTON_REF" "./scripts/setup.sh"; fi
  elif [ -d "$coalton_dir" ] && [ -n "$COALTON_TREE" ] &&
       [ "$(sh "$root/scripts/tree-id.sh" "$coalton_dir" 2>/dev/null)" = "$COALTON_TREE" ]; then
    # Installed from the archive (offline, #1462): no git history, so the files are hashed.
    printf '  PASS    Coalton at %s (pinned %s, from its archive: tree %s)\n' "$coalton_dir" "$COALTON_REF" "$COALTON_TREE"
  else need "Coalton checkout" "./scripts/setup.sh"; fi
  printf '      (deep check -- which Coalton actually LOADS: sbcl --script scripts/check-coalton.lisp)\n'
  case "$os" in
    Linux)  # Checked here as well as installed above, because the doctor is what decides
            # whether setup.sh may claim success -- and this is the one the clean-machine
            # run caught the whole sequence lying about (pre-publication issue 198).
            if ldconfig -p 2>/dev/null | grep -q 'libsqlite3\.so'; then printf '  PASS    libsqlite3 (mnemosyne)\n'
            else need "libsqlite3 (cl-sqlite needs it to load mnemosyne)" "sudo apt install libsqlite3-dev  |  dnf install libsqlite3-devel"; fi;;
    Darwin) printf '  PASS    libsqlite3 (ships with macOS)\n';;
  esac
  # libuv, which hyperion/server-uv runs on. Built, not installed, so the check is the file
  # build-libuv.lisp writes and the release its BUILT-FROM stamp names.
  if [ "$with_uv" -eq 1 ]; then
    if have_c_compiler; then printf '  PASS    C compiler (builds libuv)\n'
    else need_c_compiler; fi
    _lib=$(libuv_library); _pin=$(libuv_pin_version); _built=$(libuv_built_version)
    if [ ! -f "$_lib" ]; then
      need "libuv (hyperion/server-uv, the default HTTP server, runs on it)" "./scripts/setup.sh   (builds it into vendor/libuv)"
    elif [ "$_built" != "$_pin" ]; then
      need "libuv in vendor/libuv is not a build of libuv.pin's $_pin (its BUILT-FROM names '${_built:-nothing}')" "./scripts/setup.sh   (rebuilds it)"
    else printf '  PASS    libuv %s at %s\n' "$_pin" "$_lib"; fi
  else
    printf '  SKIP    libuv (--without-uv). hyperion/server-uv will not start until it is built:\n'
    printf '            ./scripts/setup.sh   (or: sbcl --script scripts/build-libuv.lisp, from %s)\n' "$root"
  fi
  [ "$missing" -eq 0 ]
}

if [ "$check_only" -eq 1 ]; then
  run_doctor || { echo "setup.sh: missing prerequisites (see above)." >&2; exit 1; }
  info "this machine is provisioned."
  exit 0
fi

# THE HOST TOOLS, ALL AT ONCE. This used to be two `exit 1`s in a row, so a bare machine
# discovered its prerequisites SERIALLY: install curl, re-run, learn about bzip2, re-run.
# Measured on a stock ubuntu:24.04, which ships none of curl, bzip2 or sudo. `--check' has
# always reported the whole list in one pass; there was no reason for the install path to
# be worse at it than the doctor standing beside it.
missing=0
[ -n "$sources_dir" ] || have curl || need "curl" "apt install curl   |  brew install curl"
have git  || need "git"  "apt install git    |  brew install git"
have tar  || need "tar"  "apt install tar"
if [ "$os" = "Linux" ] && ! have bzip2; then need "bzip2 (to unpack the SBCL tarball)" "apt install bzip2"; fi
# The compiler is checked here, with the other tools, so that a machine without one learns it
# before setup has installed anything. On Linux with root setup installs one itself below, as
# it does libsqlite3, so it is only missing when root is not available.
if [ "$with_uv" -eq 1 ] && ! have_c_compiler; then
  if [ "$os" = "Linux" ] && [ -z "$sources_dir" ] && ensure_root; then :
  else need_c_compiler; fi
fi
[ "$missing" -eq 0 ] || {
  echo "setup.sh: install the above first, then re-run. That is the whole list, not the first item." >&2
  exit 1
}

v=$(sbcl_version)
if [ "$use_installed_sbcl" -eq 1 ]; then
  # --use-installed-sbcl (#1216): no download and no install, whatever is found. A version that
  # differs from the pin is refused, not used with a warning as below, because the developer
  # asked for this SBCL in place of the pinned download.
  if [ -z "$v" ]; then
    echo "setup.sh: --use-installed-sbcl, but no sbcl was found on PATH or in $prefix/bin" >&2
    echo "         Install SBCL $SBCL_VERSION, or run setup.sh without this option to download it." >&2
    exit 1
  elif [ "$v" != "$SBCL_VERSION" ]; then
    echo "setup.sh: --use-installed-sbcl, but the installed SBCL is not the pinned version" >&2
    echo "         pinned $SBCL_VERSION  (SBCL_VERSION in scripts/versions.env)" >&2
    echo "         found  $v  ($(sbcl_bin))" >&2
    echo "         Nothing was downloaded or installed." >&2
    exit 1
  fi
  note "SBCL $v present at $(sbcl_bin), the pinned version (--use-installed-sbcl)"
elif [ -n "$sbcl_tarball" ] && [ "$v" = "$SBCL_VERSION" ]; then
  note "SBCL $v present, the pinned version -- $sbcl_tarball was not needed and was not used"
elif [ -n "$sbcl_tarball" ]; then
  [ -z "$v" ] || note "SBCL $v found, pin is $SBCL_VERSION -- installing the pinned build from --sbcl-tarball"
  install_sbcl
elif [ -z "$v" ]; then
  install_sbcl
elif [ "$v" != "$SBCL_VERSION" ] && [ "$os" = "Linux" ] && linux_other_version_accepted; then
  # The SBCL already here is the one the refusal above tells the reader to install, so
  # keep it. The doctor at the end prints the version mismatch as a WARN.
  if [ "$linux_binary_answer" = "unknown" ]; then
    note "SBCL $v found, pin is $SBCL_VERSION, and the download server did not answer whether an arm64 binary exists -- keeping $v"
  else
    note "SBCL $v found, pin is $SBCL_VERSION, and SBCL publishes no $SBCL_VERSION Linux binary for $arch -- keeping $v"
  fi
elif [ "$v" != "$SBCL_VERSION" ] && [ "$os" = "Linux" ]; then
  note "SBCL $v found, pin is $SBCL_VERSION -- installing the pinned build alongside it"
  install_sbcl
else
  note "SBCL $v present"
fi
export_sbcl_env
# The SBCL just installed or found has to run on this system. A binary built against a newer
# glibc than the system's fails in the dynamic loader before printing anything, and the first
# step to notice used to be the Quicklisp one, whose message blamed client-info.sexp (#1462).
_sbcl_said=$("$(sbcl_bin)" --non-interactive --no-sysinit --no-userinit --eval '(sb-ext:exit)' 2>&1) || {
  echo "setup.sh: the SBCL at $(sbcl_bin) does not run on this system. It said:" >&2
  printf '%s\n' "$_sbcl_said" | sed 's/^/           /' >&2
  echo "         A line naming GLIBC_x.y means the binary needs a newer glibc than this system has;" >&2
  echo "         scripts/build-sbcl.sh builds the pinned SBCL from source on it." >&2
  exit 1
}
install_system_libs
[ -f "$ql_home/setup.lisp" ] || install_quicklisp
[ -z "$sources_dir" ] || install_quicklisp_hook
pin_quicklisp_dist
install_coalton
install_coalton_deps
if [ "$with_uv" -eq 1 ]; then
  ensure_c_compiler
  build_libuv
else
  note "libuv not built (--without-uv)"
fi

# ASK THE DOCTOR RATHER THAN ASSERTING SUCCESS. "Exited 0" and "it worked" are different
# claims, and this script used to make the first while sounding like the second.
info "verifying"
if ! run_doctor; then
  echo "setup.sh: provisioning did NOT complete -- see the gaps above." >&2
  echo "         bootstrap.lisp will fail on these, so it is not the next step yet." >&2
  exit 1
fi

info "provisioned. Next: sbcl --dynamic-space-size 4096 --script bootstrap.lisp   (from $root)"
if [ "$ci" -eq 0 ] && [ "$os" = "Linux" ]; then
  note "if sbcl is not on your PATH: export PATH=\"$prefix/bin:\$PATH\" SBCL_HOME=\"$prefix/lib/sbcl\""
fi
