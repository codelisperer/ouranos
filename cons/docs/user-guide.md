# cons — User Guide (starter)

> **Pre-alpha (0.0.0).** Real today: project scaffolding (`cons init`), the AI-conformance
> pack (`cons conform`), and the **`cons.lisp` build spec + task runner** (`cons build | test |
> repl | run | serve | dev …`) that replaces per-project Makefiles. Dependency management
> (`cons add`, lockfiles) is still ahead. See `docs/roadmap.md` for the plan and
> `docs/cons-vision.md` for open questions.

## `cons db-repl` — a database session per environment

Open a client against the database an environment is *actually* using, without reciting
hostnames, ports and sslmode from memory:

```sh
cons db-repl                     # dev (DATABASE_URL)
cons db-repl staging             # DATABASE_URL_STAGING
cons db-repl prod -c "select count(*) from users"    # extra args pass through
cons db-url prod                 # print the URL, password redacted (--reveal to show)
```

The URL comes from `.env` (gitignored) or the platform's secrets — `DATABASE_URL` for dev,
`DATABASE_URL_<ENV>` for anything named. A suffixed variable is the *only* thing that
answers for a named environment, so a developer's plain `DATABASE_URL` can never be mistaken
for production. The client follows the scheme: `psql` for Postgres, `sqlite3` for a
`sqlite:` URL **or a bare path** (a local dev database is usually just a file).

**Guards on anything that is not dev:**

- You confirm by **typing the environment's name**. A yes/no prompt is muscle memory;
  typing `prod` is a deliberate act.
- The session opens **read-only** — Postgres via `default_transaction_read_only`, SQLite via
  `-readonly` — unless you pass `--write`. `-y` skips the confirmation for scripts.

**Credentials never reach the process table.** `psql "postgres://u:pw@host/db"` would put
the password in `argv`, where any user on the machine can read it with `ps`. The password is
stripped from the URL and handed to the child through `PGPASSWORD` in its environment
instead — invisible to `ps`, gone when the process exits, and never written to a temp file
that would outlive the session. `cons db-url` redacts by default for the same reason: the
obvious use is pasting the output somewhere.

## Prerequisites

- **SBCL** + **Quicklisp**. (cons is pure-CL and dependency-light — no Coalton
  needed.)

## Setup

cons is one of six core frameworks (plus `hermes`, a satellite leaf-lib) in the
[Ouranos monorepo](../../README.md); you build the
whole tree, not this directory alone. From the repo root:

```sh
git clone https://github.com/codelisperer/ouranos.git
cd ouranos
sbcl --dynamic-space-size 4096 --script bootstrap.lisp   # → bin/cons
```

`bootstrap.lisp` points ASDF at the whole tree and writes a source-registry drop-in, so
every REPL finds the frameworks with no symlinking.

## Load it

```sh
rlwrap sbcl
```
```lisp
(ql:quickload :cons)
(cons:version)               ; => "0.0.0"
```

## The command surface

`cons` is a CLI (`bin/cons`) — cargo/npm/go-tool, for CL.

**Built-in commands** (work anywhere):

```sh
cons init my-app --template web    # scaffold a project (lib | cli | web | agent)
cons init my-app --template web --db sqlite   # ... with a database (sqlite | postgres)
cons conform                       # install the AI-conformance pack into a project
cons outdated [--online] [--strict]   # is this app current with its framework? (below)
cons sbom SYSTEM... [--output FILE] # a CycloneDX bill of materials for ASDF systems (below)
cons setup                         # write this project's ASDF (:tree) drop-in, per-OS
cons env                           # which config keys does this project need?
cons db-repl / cons db-url         # a database session per environment
cons template check                # generate a template AND build it
cons version
```

**Build tasks** (inside a project that has a `cons.lisp`): the first argument is a
target from that project's build spec, and trailing `KEY=VALUE` args set its params.

```sh
cons                       # list the project's targets (like `make help`)
cons build                 # compile the system
cons test                  # run the test suite
cons repl                  # an SBCL REPL with the tree on the ASDF path
cons dev HOST=0.0.0.0      # (web templates) hot-reload serve, reachable on the LAN
cons --fresh build         # run a target in a subprocess sbcl instead of cons's image
cons --strict test         # recompile the project's own systems first; use this in CI
```

A full compile `WARNING` in the project's own code fails `cons build` and `cons test`, and
is printed; a `STYLE-WARNING` is printed and does not fail. The one exception is a call to a
function that does not exist: SBCL reports it as a `STYLE-WARNING`, and it fails the build
too (#1083). The project's own systems are the ones whose `.asd` is under the directory
holding `cons.lisp`. Libraries, and the
framework when you are building an app, are loaded with their warnings muffled, because a
warning inside a library is not yours to fix (#303).

This includes the warnings SBCL reports when the compilation unit ends rather than while a
file compiles: a variable that is never defined, and a special variable used in one file
before a later file of the same system defines it with `defvar`. ASDF does not fail the
compile over these, so `cons` counts them itself and fails the load with an error naming
each variable (#525). A full `WARNING` that one of the project's own files signals when it
is loaded, such as a toplevel `warn`, fails the load in the same way.

A fasl that is already current is loaded without compiling, so a warning in it is not seen
again. That happens when the fasl was compiled while warnings were muffled, for example by
a `cons` from before #303 or by `ql:quickload` at the REPL. `--strict` recompiles the
project's own systems every time, so CI should use it. That includes fasls written outside
`cons`, by a plain ASDF or Quicklisp build step that ran first.

`--strict` judges only what a target loads with `:load` or `:test`. A target that does its work
with `:eval`, `:call` or `:sh` and has neither, such as one whose `:eval` calls
`asdf:load-system`, would run with nothing checked, so `cons --strict` refuses it with exit
code 1 and names it, and names each such step of a `:steps` target (#960). A target with `:sh`
is refused too, whatever else it has, because cons runs `:sh` in place of its `:load` and
`:test`. Give the target a `:load` clause naming the systems it builds, and put shell work in a
target of its own. A strict load whose project directory holds none of the systems it loads is
refused for the same reason, so under `--strict` every `:load` entry must be one of the
project's systems: load an outside library, such as `swank`, through the project's own system's
`:depends-on`.

`--strict` also fails the load when a `defun`, `defmacro`, `defgeneric`, or a `defmethod` with
the same qualifiers and specializers, replaces one that another file of the project already
defined (#1121). SBCL reports that only as a `STYLE-WARNING`, and the program then runs with
whichever file loaded last. The error names the kind of definition, its name and both files.
A definition replaced from the same file, such as a file loaded twice, is not counted, nor is
one in a library outside the project. A method on other specializers adds to its generic
function and is not counted either. `defparameter`, `defvar`, `defstruct` and `defclass` are not
checked, because SBCL signals nothing when they are repeated in another file. Without
`--strict`, `cons build` and `cons test` do not count these.

Only a definition that the same build made is counted as replaced. An image that has built
the project before, such as `bin/cons` or a REPL, still holds the earlier build's definitions,
so after you move a function from one file to another, the next build in that image is not
failed for replacing the old copy. The check also applies when an app has set
`uiop:*uninteresting-conditions*` to `uiop:*usual-uninteresting-conditions*`, which lists these
warnings: the strict load leaves them out of that list while it runs.

**Still ahead:** dependency management — `cons add`, Quicklisp/ocicl backends, a native
resolver + lockfiles (see
[`docs/wiki/Framework-Cons.md`](../../docs/wiki/Framework-Cons.md), the dependency-source
protocol).

## `cons outdated` — is this app current?

Run from an app's directory (#716). It prints three sections, one line per item, each with a
status: `current`, `behind`, `unknown`, `differs`, `problem`, or `note`.

- **framework**: the release recorded in the app's `ouranos.pin` against the newest Ouranos
  release, with the CHANGELOG's "An app may have to act" entries in between, and whether the
  framework checkout is at the pinned commit.
- **toolchain**: the running SBCL, the Coalton that loads and the Quicklisp dist, against the
  framework's `scripts/versions.env` and `coalton.pin`.
- **app pins**: the app's own `upstream.sexp` (a new app gets one that lists nothing), checked
  the way Ouranos checks its own.

`ouranos.pin` names the release and the commit the app was made from:

```
release v0.1.7
commit  9e2915f1…
```

`cons init` writes it, and `cons conform` writes it into an app that has none; neither ever
overwrites it. Edit it when the app moves to a newer release. An app without it still works;
`cons outdated` reports its release as unknown.

It is offline unless given `--online`, which asks the framework's remote for its newest release
and each `upstream.sexp` entry's upstream for its latest version. It exits 0 whatever it finds.
`--strict` exits 1 when any line is `behind`, `unknown`, `differs`, a `problem`, or past its
shutdown date, so an app's CI can fail on it. A `note` never counts.

## `cons sbom` — a bill of materials for an ASDF system

Tools that make a software bill of materials from a container image, such as Syft, do not read
ASDF systems or Quicklisp, so the Lisp dependencies of an image built from Lisp sources are
missing from what they produce (#1461). `cons sbom` writes them:

```sh
cons sbom praxeon/retrieval --output praxeon.cdx.json
```

The document is CycloneDX 1.5 JSON. `cons sbom` reads the system's dependency graph from ASDF
and compiles nothing, though ASDF loads what a definition names in `:defsystem-depends-on` in
order to read it.
- The named system's own primary system, the name of its `.asd`, is the document's subject.
- Every other primary system it depends on, directly or not, is a component.
- When you name several systems, as in `cons sbom my-app my-app-plugin`, the document covers all of
  them. The first is the subject and the others are components. `metadata.properties` has a
  `cons:system` entry for each system you named.
- A `(:feature …)` dependency counts only when it holds on the machine that runs the command.

Each component's source and checksum depend on the directory ASDF found the system in.
Its properties say which case applies:

| `cons:source` | Version | Source | Hashes |
|---|---|---|---|
| `quicklisp` | the release's date and suffix, such as `20241012-git` | the dist's archive URL | the dist's published archive MD5, and a SHA-256 of the archive when it is still in the local dist; the dist's content SHA-1 is a property |
| `git` | the system's `:version` | the checkout's `origin` URL, without any credentials, and its commit; `git:modified` says whether the system's directory had uncommitted changes | a SHA-256 over the `.asd` and every component file |
| `directory` | the system's `:version` | none | as for `git` |

The SBCL contribs a system uses, such as `sb-posix`, are components of group `sbcl-contrib`,
with the version of the SBCL that ran the command. Each component's licence is its system's
`:license` string as written. `dependencies` records which component depends on which. The
document has no timestamp and no serial number, and its entries are sorted, so the same graph
gives the same bytes.

From Lisp, `(cons/sbom:sbom "SYSTEM" :models …)` returns the document as a hash table; it also
takes a list of systems. `:models`
is a list of plists (`:name`, `:version`, `:sha256`, `:url`, `:license`), each of which becomes a
`machine-learning-model` component.

## `cons.lisp` — the build spec (replaces the Makefile)

A project declares its tasks in a root `cons.lisp` — a small, declarative, Lispy
manifest. `cons <target>` then works identically on Linux / macOS / Windows, with no
GNU-make dependency. `cons init` scaffolds one for you; here is the shape:

```lisp
(cons:project "my-app"
  :system "my-app"
  :dynamic-space-size 4096
  :env (".env")                                  ; load-dotenv before any target
  :params ((host "127.0.0.1" :doc "web bind address"))
  :default (build)
  :targets
  ((build :doc "compile"            :load "my-app")
   (test  :doc "run the suite"      :test "my-app/tests")
   (serve :doc "web app on :8080"   :load "my-app" :call ("my-app:serve" :host host))
   (dev   :doc "serve + a REPL"     :interactive t
          :load "my-app" :call ("my-app:start" :host host))))
```

Target clauses: `:load` (systems to quickload), `:call` (`("pkg:fn" :key val …)`, where
a bare symbol like `host` resolves to a declared param), `:test` (an ASDF test-system),
`:sh` (a subprocess — required for `save-lisp-and-die`), `:eval` (a form as a string),
`:interactive` (drop into a REPL afterward, for `dev`/`repl`), `:steps` (run other
targets in sequence). Targets run **in cons's warm image** by default (fast — the
`bin/cons` binary already carries Quicklisp and a 4 GB heap); `--fresh` or a target's
`:isolate` runs the Lisp work in a subprocess sbcl instead.

## When the toolchain disagrees with itself

`cons` checks one thing before it does anything else: that the Lisp under it can still reach
its own contribs. If it cannot, the failure you would otherwise meet is

```
Unhandled SB-INT:EXTENSION-FAILURE: Don't know how to REQUIRE SB-POSIX.
```

which names a contrib and sends you looking for a missing dependency or a broken Quicklisp.
The cause is neither: contribs are found relative to `SBCL_HOME`, and `SBCL_HOME` is not
resolving. `cons` says that instead:

```
cons: this image is SBCL 2.6.7, but its contribs cannot be loaded.
cons: SBCL_HOME is /opt/homebrew/Cellar/sbcl/2.6.5/lib/sbcl, which does not exist.
cons: Contribs (sb-posix, sb-cltl2, ...) are found relative to SBCL_HOME, so nothing that
cons: needs one will start.
cons: Re-run bootstrap.lisp, or set SBCL_HOME to the tree matching this runtime.
```

Ordinary ways to get here: an SBCL upgrade that removed the tree a wrapper still points at,
a runtime copied out of its install tree, or a checkout whose environment was set up for a
different install.

### After an SBCL upgrade: a stale `bin/cons`

`bin/cons` is a **dumped image**. It carries its own runtime, and the contribs `bootstrap.lisp`
bakes in (`sb-cltl2`, `sb-bsd-sockets`, `sb-posix`, `sb-rotate-byte`, `sb-md5`,
`sb-introspect`, `sb-concurrency`). Any other contrib, `sb-sprof` for example, it loads from
a contrib directory when something first requires it.

**Which contrib directory, if any, depends on `SBCL_HOME`.** SBCL takes as its home the first
of these that has a `contrib/` directory, in this order (`sb-impl::%sbcl-homedir-pathname`,
SBCL 2.6.9):

1. `SBCL_HOME`;
2. the executable's own directory;
3. `<executable's directory>/../lib/sbcl/`;
4. the current directory;
5. when the executable was started through a symbolic link, the directory of the file the link
   points to, and then that directory's `../lib/sbcl/`.

With none, it has no home. So an `SBCL_HOME` without `contrib/` is ignored, not reported. For
`bin/cons`, places 2, 3 and 5 are in the tree, not where SBCL was installed, so its home is
normally `SBCL_HOME` or nothing. The exception is place 4: run from a directory that holds a
`contrib/` directory, `bin/cons` takes that directory as its home. The Windows installer sets
`SBCL_HOME` for every process. On macOS and Linux it is usually not exported:
Homebrew's `sbcl` command sets it for its own process only. So:

- **With no `SBCL_HOME`**, the usual case on macOS and Linux, `bin/cons` can load only the
  contribs it baked in, whatever SBCL is installed, and it cannot check anything on disk.
- **With `SBCL_HOME` set**, the usual case on Windows, `bin/cons` loads other contribs from
  `$SBCL_HOME/contrib/`, and checks at startup which SBCL compiled them. It reads the version
  from the header of `sb-posix.fasl` there, without loading it.

When an upgrade changes the `sbcl` on `PATH`, `cons` warns, and says what it could check:

```
cons: this cons was built by SBCL 2.6.5, but SBCL 2.6.7 is now on PATH.
cons: cons has no SBCL home (SBCL_HOME is not set or has no contrib/ directory, and neither has <executable's directory>/../lib/sbcl), so it cannot check the contribs on disk and can load only the ones it baked in.
cons: `--fresh` targets run under the PATH sbcl, so one build can span two compilers.
cons: Rebuild: sbcl --dynamic-space-size 4096 --script bootstrap.lisp
```

With `SBCL_HOME` pointing at the old install, the second sentence instead says the contribs
there are still SBCL 2.6.5's. This is a **warning, not a refusal**: the image works, and
`--fresh` targets, which run in a subprocess `sbcl` taken from `PATH`, are the ones it affects.

**When `SBCL_HOME` points at an install that was replaced in place** (the Windows installer
over the same directory), the contrib directory holds the new version's fasls, and SBCL refuses
a fasl compiled by another version. `cons` refuses to run a target (#701):

```
cons: this cons runs SBCL 2.6.8, but the contribs in C:\Program Files\SBCL\contrib\ were compiled by SBCL 2.6.9.
cons: The SBCL install it was built from has been replaced. SBCL 2.6.8 cannot load another version's fasls, so the first REQUIRE of a contrib it did not bake in (sb-sprof, sb-simple-streams, ...) fails.
cons: Rebuild: sbcl --dynamic-space-size 4096 --script bootstrap.lisp
cons: not running build until the problem above is fixed, since build would run in cons's own image.
```

The built-in commands (`cons version`, `cons help`, `cons setup`, ...) still run. So does a target
whose work runs in a subprocess, which uses the `sbcl` on `PATH` and its own contribs: a Lisp
target run with `--fresh` or marked `:isolate t`, and an `:sh` target. A `:steps` target is
refused when any of its steps does Lisp work, with or without `--fresh`, because `cons` performs
the steps in its own image; the message names those steps.

**When a contrib fails to load during a target** for any other reason, `cons` says where it
loads contribs from before the error itself. With no SBCL home:

```
cons: a contrib could not be loaded: System "sb-sprof" not found
cons: This cons has no SBCL home: SBCL_HOME is not set or has no contrib/ directory, and neither has <executable's directory>/../lib/sbcl. It can load only the contribs bootstrap.lisp baked in.
cons: Export SBCL_HOME as the directory holding contrib/ of the SBCL that built cons (its lib/sbcl), or add the contrib to the list bootstrap.lisp bakes in and rebuild.
cons build: System "sb-sprof" not found
```

A rebuild alone does not help in that case, since the rebuilt image has no SBCL home either.

`cons version` reports both, so you can check without re-reading the scrollback:

```sh
$ cons version
cons 0.0.0
sbcl 2.6.5 (PATH: 2.6.7)
```

## Configuration — `.env`, and *when* it is loaded

A scaffolded project ships a committed `.env.example` and a gitignored `.env`. Values load
into the **process environment**, and the host environment wins: production sets real
variables and ships no `.env` at all, so nothing about the deployed path depends on the file
existing.

**The ordering is the part that bites.** The generated entry point calls the loader as its
first act:

```lisp
(defun main ()
  (env:load-project-env :myapp)     ; FIRST, before anything reads the environment
  ...)
```

Keep it there. This came out of a real failure in a consuming app: `.env` was loaded while
building the web handler, but the app's start path opened the database and ran a seed that
**sent mail** before the handler was constructed. That work ran against a bare environment,
and produced two bad symptoms —

- **loud, and blaming the wrong component**: a provider raised `missing required
  configuration: <KEY>` for a key sitting right there in `.env`, so the *library* looked
  broken when the app's own ordering was at fault;
- **silent**: the database path fell back to its default, and a stray database quietly
  appeared in the wrong directory.

`load-project-env` is built so the correct call is the easy one:

- it resolves `.env` **against your app's own ASDF system**, not the current directory, so a
  built binary run from anywhere still finds it;
- it is **idempotent**, so `main` can call it unconditionally without knowing whether a REPL
  session, a test fixture or `cons` already did.

A **library** does not call it. A library declares the keys it needs in its own
`.env.example` and reads them from the environment at use time; loading the environment on
its consumer's behalf, at a moment the consumer did not choose, is the same ordering bug
seen from the other side. That is why the `lib` template has no such call and the other
three do.

The loader lives in its own tiny system, `cons/env` (uiop-only), which is what your app
depends on — not the whole build tool. `cargo` is not a runtime dependency of your crate
either.

## `cons env` — what this project needs configured, and who needs it

```sh
$ cons env
Configuration for myapp and its dependencies:

      HERMES_TRANSPORT    unset       hermes
    ! SENDGRID_API_KEY    MISSING     hermes
      TWILIO_AUTH_TOKEN   unset       hermes
      DATABASE_URL        set         mnemosyne

  4 keys declared, 1 set, 1 required and missing.
```

Every framework that needs configuration ships its own `.env.example` listing **only its own
keys**. Nothing assembled those for the app depending on them, so apps hand-transcribed keys
by reading each dependency's source — which drifts silently the moment a library adds one,
and gives no signal at all when a dependency is added later.

`cons env` walks the ASDF dependency graph **transitively** and reports every declared key
with the system that declared it. Transitive matters: your app declares `hyperion`, and it is
`hermes` — two levels down — that wants a SendGrid key. Direct dependencies alone would answer
the easy half of the question.

It **exits non-zero when a required key is missing**, so it can gate a deploy. That is the
point: a missing key is not a startup error. It is a runtime `configuration-error` raised deep
inside whichever library needed it, long after start and far from anything you just changed.

`cons env myapp` names a system explicitly, for when you are not standing in the project.

### `cons env --write` — fold dependency keys into your own `.env.example`

`cons init` does this once, so a new project starts with its dependencies' keys already
listed, attributed, and carrying the comments that explain them. Run it again after adding a
dependency:

```sh
$ cons env --write
Added 3 keys to .env.example:
  SENDGRID_API_KEY          hermes
  TWILIO_ACCOUNT_SID        hermes
  TWILIO_AUTH_TOKEN         hermes
```

It **appends and never rewrites**. Your own keys, comments and ordering are yours; a
generator that rewrote the file would eat them the first time a dependency changed.
Appending also puts the delta in a diff, which is the point of running it again.

A key you have **deliberately commented out is not re-added** — commenting it out was a
decision, and re-appending it would be the generator arguing with you every time it runs.
Running it twice in a row changes nothing at all.

**Required vs optional** comes from the files' own convention, which every `.env.example` in
this tree already follows: a live `KEY=` line is a key the library expects, a commented
`# KEY=` line is an optional override. Prose is not configuration — a line like
`# Set FOO=bar to enable` is a sentence, and is not read as a declaration.

## See also
- `docs/editor-setup.md` · `docs/roadmap.md` · `docs/cons-vision.md` · `CLAUDE.md`.
