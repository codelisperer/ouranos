# Getting started — build an agent-powered website with Ouranos

Ouranos is a toolkit for **agent-powered web apps in Common Lisp — no JVM, no Node**:

- **hyperion** — the web framework (HTMX + Parenscript + a live, hot-reload image),
- **praxeon** — the agent framework (provider-neutral LLMs; actors / means / ends),
- **mnemosyne** — data & persistence (SQLite → Postgres → XTDB 2),

with **aion** (functional stdlib), **elenchon** (testing), and **cons** (project tooling)
underneath, plus **hermes** (a satellite leaf-lib: external integrations — email + SMS
today, plus payments) off to the side. Your app is its **own repo** built *on* these
frameworks — the shipped worked
examples are under [`../praxeon/examples/`](../praxeon/examples) (Elise, ChatRBT).

> Hacking on the frameworks themselves, not building an app on them? See
> **[contributing.md](contributing.md)** instead.

## 1. Prerequisites

Three Lisp things and libuv, and **a script installs all of them** — you do not have to do
this by hand:

```sh
./scripts/setup.sh          # macOS / Linux    (setup.ps1 on Windows)
./scripts/setup.sh --check  # report what is missing, change nothing
```

**When SBCL cannot be downloaded.** setup downloads SBCL's Linux binary or Windows MSI from
SourceForge, which refuses SBCL downloads in some locations (#1216). Two options avoid the download:

```sh
./scripts/setup.sh --sbcl-tarball=sbcl-2.6.11-x86-64-linux-binary.tar.bz2   # a tarball you have
./scripts/setup.sh --use-installed-sbcl     # the SBCL already installed, if it is the pinned version
```

```powershell
.\scripts\setup.ps1 -SbclMsi sbcl-2.6.11-x86-64-windows-binary.msi   # an MSI you have
.\scripts\setup.ps1 -UseInstalledSbcl       # the SBCL already installed, if it is the pinned version
```

The tarball or MSI must have the SHA-256 pinned in `scripts/versions.env`, or setup stops before
unpacking or installing it, and leaves the file where it is. With `--use-installed-sbcl` or
`-UseInstalledSbcl`, setup stops unless `sbcl --version` is exactly `SBCL_VERSION`. On Windows,
`-SbclMsi` installs only where no SBCL is installed: uninstall another version first.

**What the machine needs before that script can run.** These are ordinary tools the script
downloads *with*, so it cannot install them for you — it names all of them in one go and
refuses until they are there:

| | Linux | macOS |
|---|---|---|
| clone, download, unpack | `git`, `curl`, `tar`, **`bzip2`** | `git`, `curl`, `tar` |
| **libsqlite3** — cl-sqlite binds it at *load* time (mnemosyne) | `libsqlite3-dev` | ships with macOS |
| **a C compiler** — setup builds libuv with it (section "libuv" below) | `build-essential` | `xcode-select --install` |

`setup.sh` installs libsqlite3 and the compiler for you **when it already has root**;
otherwise it prints the exact command. They are not optional: they are bound when the system *loads*, so
without them `bootstrap.lisp` builds `bin/cons` and the tree still does not work.

`bzip2` catches people out: the SBCL tarball is bz2-compressed and `tar` shells out to the
`bzip2` **binary**, which minimal images and containers often omit.

`setup.sh` **verifies itself before claiming success**: it re-runs its own `--check` at the
end, so an exit of 0 means the machine really is provisioned and `bootstrap.lisp` is
genuinely the next step. This whole sequence is exercised on an operating system that has
none of it by [`scripts/verify-clean-machine.sh`](../scripts/verify-clean-machine.sh).

**A build with no network.** A build that may not download anything, such as an image
build for a registry that allows only declared resources, takes every file from one directory
(#1469). Fill the directory once, on a machine that has network and has run `setup.sh`, or
`setup.ps1` on Windows. Use the same kind of machine as the offline one: a directory filled on
Linux is for Linux, and one filled on Windows is for Windows with the same processor type.

```sh
sbcl --dynamic-space-size 4096 --script scripts/offline-sources.lisp /path/to/sources
```

It downloads, checks and keeps, under the name each step looks for:
- the SBCL tarball, or on Windows the MSI;
- Quicklisp's client files and the pinned dist's index files;
- the Quicklisp release archives this tree needs, and no others;
- Coalton at the pinned commit, as GitHub's archive of that commit. Offline, `setup.sh` extracts it
  and accepts it only if its files hash to the `tree` line in `coalton.pin`. That id is computed
  from the files, so it stays the same if GitHub changes how the archive is compressed;
- the libuv, mbedTLS, libgit2 and SQLite source tarballs;
- on Windows, also SQLite's DLL, the WebView2 SDK that the desktop launcher is compiled against,
  the Quicklisp releases only Windows needs, such as `winhttp`, and the prebuilt `libuv.dll` when
  `libuv-prebuilt.pin` names one.

It also writes `SHA256SUMS`, which lists every file with its SHA-256, and that list is what an
image build declares. Then, on the machine with no network:

```sh
export OURANOS_SOURCES_DIR=/path/to/sources
./scripts/setup.sh
sbcl --dynamic-space-size 4096 --script bootstrap.lisp
```

On Windows:

```powershell
$env:OURANOS_SOURCES_DIR = 'D:\path\to\sources'
.\scripts\setup.ps1
sbcl --dynamic-space-size 4096 --script bootstrap.lisp
```

Keep the setting exported for bootstrap and every later build. Quicklisp downloads whatever bootstrap
still needs, and with the setting unset it would try the network.

With `OURANOS_SOURCES_DIR` set:
- `setup.sh`, `setup.ps1` and the native build scripts take each file from the directory and download
  nothing. A file that is not there stops the build with a message naming it.
- Each file is checked against its pin, exactly as a download is.
- Quicklisp gets its files the same way. Setup puts
  `scripts/quicklisp-sources-dir.lisp` into Quicklisp's `local-init/`, so bootstrap and the gate
  get their Quicklisp files from the directory too.
- `setup.sh` installs no system packages, so install libsqlite3 and a C compiler beforehand. On
  Windows, install git and the MSVC C++ Build Tools beforehand. SBCL's MSI still needs
  administrator rights.
- On Windows, a missing WebView2 SDK does not stop bootstrap. It reports that the desktop launcher
  was not built, names the file, and goes on, as it does on a machine with no C++ compiler.

| | What | Why it is pinned |
|---|---|---|
| **SBCL** | the implementation | Version in `scripts/versions.env`. SBCL-only by design |
| **Quicklisp** | the dependency source | Pinned to a dated **dist snapshot**, so everyone resolves the same library versions |
| **Coalton** | the typed language | **A git checkout at the commit in [`coalton.pin`](../coalton.pin)** — *not* a Quicklisp system. Coalton moves fast and its ASDF `:version` is `0.0.1` on every commit, so the SHA is the only meaningful identifier |

`setup.sh` is idempotent; anything already present at the right version is left alone. It
needs no sudo for SBCL, Quicklisp or Coalton — those all land under your home directory —
but libsqlite3 and the compiler are system packages and do need root. Verify what actually loads with
`sbcl --script scripts/check-coalton.lisp`, which checks the pin against the checkout
*and* probes behaviour, because a stale fasl cache can make a correct setup look wrong.

The first Coalton compile is cached after; expect it once, not every time. Measured cold, from
a fresh clone with an empty fasl cache, on recent hardware: **2m09s** on Windows 11, **1m45s**
on Linux (WSL2). Older or slower machines will take longer — but if it has been sitting there
for ten minutes, something is wrong, which is the point of quoting a number rather than "a few
minutes".

**About `--dynamic-space-size 4096`.** It is not there to get the compile through: the heavy
compiling happens in child processes that set their own heap, so the seed completes without it.
It matters because `bin/cons` **inherits the heap of the process that built it** and cannot be
given a different one afterwards — the binary passes its arguments to `cons`, not to SBCL, so
`bin/cons --dynamic-space-size 4096` is read as a `cons` argument.

**You no longer have to remember it.** If your SBCL's heap is smaller than the seed wants,
bootstrap says so and restarts itself with the right one:

```
bootstrap: this SBCL has a 1024 MB heap; bin/cons would inherit it permanently.
bootstrap: restarting with --dynamic-space-size 4096. (OURANOS_BOOTSTRAP_KEEP_HEAP=1 to keep this heap.)
```

Measured on Linux: dropping the flag entirely still produces a **4096 MB** `bin/cons`. Keeping
the flag in the command above simply skips the restart. If you deliberately want the smaller
binary, `OURANOS_BOOTSTRAP_KEEP_HEAP=1` keeps it — and warns, because the consequence is
permanent and otherwise invisible. `sbcl --script scripts/baked-heap.lisp bin/cons` answers the
question at any time.

**libuv, which setup builds.** `hyperion/server-uv`, the default HTTP server, runs on libuv,
through `aion/uv` (libuv: event loop, async and sync filesystem, timers, file watching). After
the Lisp prerequisites, `setup.sh` and `setup.ps1` build the pinned libuv into `vendor/libuv`
with `scripts/build-libuv.lisp`, which takes a few seconds and is skipped when the build there
is already of the pinned release. That needs **a C compiler — the one your OS already ships**:
Xcode Command Line Tools on macOS, your distribution's gcc/clang on Linux, the MSVC Build Tools
on Windows. Not MSYS2, not cmake, not make.

Setup checks for the compiler before it installs anything. When there is none, it says what to
install and how to run it again, and exits 1. On macOS:

```
  MISSING a C compiler (setup builds libuv with it; hyperion/server-uv, the default HTTP server, runs on libuv)
       fix: xcode-select --install     (the Xcode Command Line Tools)
            then run ./scripts/setup.sh again
            or, to set up without libuv: ./scripts/setup.sh --without-uv
```

On Linux the fix line is `sudo apt install build-essential | sudo dnf install gcc | sudo pacman
-S gcc`, and when setup can get root it installs the compiler itself. On Windows it is the
`winget` command for the Build Tools (about 2 GB), and the opt-out is `.\scripts\setup.ps1
-WithoutUv`.

**On Windows, setup can download libuv instead of building it.** When the MSVC Build Tools are
not installed, `setup.ps1` looks in [`libuv-prebuilt.pin`](../libuv-prebuilt.pin) for a
`libuv.dll` pinned for your architecture (x64 or arm64). That DLL is built from `libuv.pin`'s
release by this repository's `.github/workflows/libuv-prebuilt.yml` and attached to the release
`libuv-v<version>`. setup downloads it, refuses it and deletes it if its SHA-256 or the
architecture in its header does not match the pin, and otherwise installs it as
`vendor\libuv\lib\libuv.dll`, the same place a build puts it. `vendor\libuv\BUILT-FROM` then
records the version and the line `prebuilt <url>`, and `-Check` reports the library as
`(prebuilt, downloaded from ...)`. When no DLL is pinned for your architecture (the pin says
`none`, as it does until the first one is published), setup prints that reason and the Build
Tools message above, and stops. With the Build Tools installed, setup always builds from source. With `--without-uv` (`-WithoutUv`) setup neither needs a compiler nor builds libuv,
and `--check` reports libuv as skipped; `hyperion/server-uv` will not start until libuv is
built, by running setup again without the flag or with `sbcl --script scripts/build-libuv.lisp`
from the Ouranos checkout.

A libuv installed on the system is enough to run code from source. An app made with
`cons init --template web` serves on `hyperion/server-uv`, and `cons bin` copies the tree's own
libuv beside the binary it dumps, so building that binary needs the one setup builds (#472,
#513).
No C toolchain is ever required merely to *load* anything here.

## 2. Install the frameworks

Ouranos is pre-alpha, so there's no package release yet — you install the frameworks by
cloning the monorepo and running its seed once:

```sh
git clone https://github.com/codelisperer/ouranos.git
cd ouranos
sbcl --dynamic-space-size 4096 --script bootstrap.lisp
```

That builds `bin/cons` and writes a **user-global** ASDF drop-in, so **every framework in the
tree is on your Lisp load path** for every project on the machine — no per-project setup. The
drop-in is `50-ouranos.conf`, under a directory that differs by OS:

| | |
|---|---|
| macOS / Linux | `~/.config/common-lisp/source-registry.conf.d/` |
| **Windows** | `%LOCALAPPDATA%\config\common-lisp\source-registry.conf.d\` |

Bootstrap prints the full path it wrote, so you never have to guess:

```
bootstrap: source-registry -> .../common-lisp/source-registry.conf.d/50-ouranos.conf
```

To check it took, ask a plain REPL — with no `CL_SOURCE_REGISTRY` set — where it thinks `aion` is:

```lisp
(require :asdf)
(asdf:system-source-file (asdf:find-system :aion))   ;; => your checkout's aion/aion.asd
```

### A second checkout on the same machine

The drop-in is read by every Lisp process you run, so it can name only one checkout. When
it already names another checkout that still exists, bootstrap does not change it. It stops
with exit code 3 before building anything, names both checkouts, and prints the command for
each way forward on your OS:

- `OURANOS_BOOTSTRAP_LOCAL=1` builds this checkout and leaves the drop-in as it is. Bootstrap
  and the processes it starts use this checkout through `CL_SOURCE_REGISTRY`, and it prints
  the value to set in each shell that should use this checkout afterwards, for example
  `export CL_SOURCE_REGISTRY='/home/you/ouranos-scratch//:'` (on Windows, in PowerShell,
  `$env:CL_SOURCE_REGISTRY='C:\Users\you\ouranos-scratch//;'`).
- `OURANOS_BOOTSTRAP_FORCE=1` rewrites the drop-in to name this checkout, so every process
  on the machine uses it from then on.

Both are environment variables, and each is on only when its value is exactly `1`:

```sh
OURANOS_BOOTSTRAP_LOCAL=1 sbcl --dynamic-space-size 4096 --script bootstrap.lisp
```

```powershell
$env:OURANOS_BOOTSTRAP_LOCAL='1'; sbcl --dynamic-space-size 4096 --script bootstrap.lisp; Remove-Item Env:OURANOS_BOOTSTRAP_LOCAL
```

If the checkout the drop-in names has been moved or deleted, bootstrap rewrites the drop-in
and says which path it replaced, so moving your clone needs nothing more than running
bootstrap again. A drop-in that is not a single `(:tree "...")` form, such as one edited by
hand, is refused in the same way as one naming another checkout.

Bootstrap also builds the native webview launcher, which a desktop app needs to open its
window. It is gitignored, so a fresh clone does not have it. When the machine has a C++
toolchain, bootstrap builds it and prints:

```
bootstrap: launcher built -> .../hyperion/hyperion-view/hyperion-view
```

When the machine lacks a prerequisite, bootstrap prints the build script's report of what is
missing, then `bootstrap: launcher NOT built`, then the command to run once it is installed:

```sh
cd hyperion/hyperion-view && ./build.sh --check     # Windows: .\build.ps1 -Check
./build.sh                                          # Windows: .\build.ps1
```

Nothing else depends on the launcher, so bootstrap carries on without it. Set
`OURANOS_SKIP_VIEW_BUILD=1` to skip the step.

## 3. Create your app

The one-liner is `cons init my-site --template web` (or `--template agent`); a web app
serves on `hyperion/server-uv` and needs libuv (section 1).

**Choosing another server.** Hyperion and praxeon declare no HTTP server, and no system in
the tree declares Woo or Hunchentoot (#373). To run on Hunchentoot, add
`"clack-handler-hunchentoot"` to your app's `:depends-on`, after `"hyperion"` (Woo:
`"clack-handler-woo"`, which needs libev), and select it with `:server :hunchentoot` or
`HYPERION_SERVER=hunchentoot`. When several servers are loaded and none is selected, `:uv` is
used first, then Woo, then Hunchentoot. Selecting one through `HYPERION_SERVER` that is not
loaded signals `hyperion/server:no-server-backend` rather than falling back to another. The
details are in `hyperion/docs/user-guide.md`, "Choosing a server".

`cons init` works today — `cons` implements `init` / `setup` / `conform` / `env` / `db-repl` / `db-url` / `template check` / `version`. `cons setup` then puts the app on the
load path with its own drop-in beside Ouranos's; the rest of this section is what that
does for you:

```lisp
;; macOS / Linux: ~/.config/common-lisp/source-registry.conf.d/60-my-site.conf
;; Windows:       %LOCALAPPDATA%\config\common-lisp\source-registry.conf.d\60-my-site.conf
(:tree "/Users/you/projects/my-site/")
;; On Windows, write the path with FORWARD slashes -- backslash is the Lisp reader's
;; escape character: (:tree "D:/projects/my-site/")
```

`conf.d` is additive, so `(ql:quickload :my-site)` resolves hyperion / praxeon /
mnemosyne from the Ouranos tree automatically. (The planned `cons setup` writes this file
for you.) Your app sits *above* the frameworks — they never depend on it.

## 4. Build something

An agent-powered page is a **hyperion** web surface driving a **praxeon** actor. The
shipped example is **Elise** ([`../praxeon/examples/elise`](../praxeon/examples/elise)) —
a reflective agent with a hyperion web UI (`praxeon/web`), a crisis guardrail, and a
multilingual translator. Run it to see the shape end to end:

```lisp
(ql:quickload :praxeon/elise)
;; set your provider in .env (PRAXEON_LLM_* — see ../praxeon/.env.example), then:
(praxeon/elise:start)
```

Then read [`../praxeon/docs/user-guide.md`](../praxeon/docs/user-guide.md) (agents,
provider config, the deliberate/act loop) and
[`../hyperion/docs/user-guide.md`](../hyperion/docs/user-guide.md) (web surface, HTMX,
hot-reload), and model your app on Elise / ChatRBT.

## 5. The dev loop

hyperion is REPL-driven with hot-reload: edit → recompile into the running image → the
browser refreshes around preserved state (state ≠ server). `(ql:quickload :your-app)`,
start its server, and edit live. (The intended `cons serve` is in progress.)

## 6. Deploy

- **Dev** resolves the frameworks from your Ouranos checkout via the drop-in.
- **Production** (e.g. a Docker image) must ship a **pinned** Ouranos — a git submodule /
  `git subtree` pin now, or the ocicl route once cons's dependency story lands — so builds
  are reproducible and don't depend on "whatever's on the build machine."

## Where next

- Per-framework user guides: [`../hyperion/docs/`](../hyperion/docs),
  [`../praxeon/docs/`](../praxeon/docs), [`../mnemosyne/docs/`](../mnemosyne/docs).
- The ecosystem thesis + dependency DAG: [`../ECOSYSTEM.md`](../ECOSYSTEM.md).
- Contributing to the frameworks: [contributing.md](contributing.md).
