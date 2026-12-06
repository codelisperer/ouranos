# CI — what the matrix proves, and what it deliberately does not

Two workflows, and they answer different questions.

| Workflow | Question it answers | When |
|---|---|---|
| [`verify.yml`](../.github/workflows/verify.yml) | *Does the whole tree build and pass on Linux, macOS and Windows?* | all three on every PR, every push to `main`, weekly, and on demand |
| [`desktop-release.yml`](../.github/workflows/desktop-release.yml) | *Does a desktop bundle build and run on a machine that has never seen this repo?* | app-scoped tags, manual |

This page is about the first. The second is documented at
[`hyperion/docs/desktop-distribution-design.md`](../hyperion/docs/desktop-distribution-design.md)
and ADR-0010/0013.

## Why a matrix exists at all

Three claims in `ECOSYSTEM.md` and the README are load-bearing and are otherwise
unevidenced:

1. **"SBCL-exclusive, and `sbcl --script` is uniform across Linux/macOS/Windows."** The
   LF-line-endings rule exists *because* a CRLF checkout broke the Windows build twice.
   Only a Windows runner notices that class of thing.
2. **"The pinned libuv builds everywhere from its own first-party toolchain."** Every leg
   runs `scripts/build-libuv.lisp`, so this is checked three times per run.
3. **The Coalton pin is valid on native amd64.** This one cannot be checked any other way,
   and it is worth stating plainly:

> A local `docker build --platform linux/amd64` on Apple Silicon **proves nothing about
> amd64**. It runs under QEMU, which mis-emulates SBCL's compile-time 64-bit overflow
> folding and produces *spurious* failures in Coalton's `library/math/bounded` (pre-publication issue 110). A
> red local amd64 build is not evidence of an incompatibility, and a green one is not
> evidence of compatibility. The `ubuntu-26.04` leg is the only native amd64 signal this
> project has.

## Which legs run

Every event — a pull request, a push to `main`, the weekly cron and `workflow_dispatch` —
runs all three legs, and the release-mode job on Linux. Standard GitHub-hosted runners are
free for public repositories, so there is no cost reason to run fewer.

The `ubuntu-26.04` leg is the **native amd64** signal, the one piece of evidence that cannot
be obtained any other way. The breaks the other two catch — a CRLF checkout, a path
separator, anything specific to arm64 — now show up on the pull request that causes them,
rather than after it merges.

**Before the repo went public**, Actions minutes carried a 10× multiplier for macOS and 2×
for Windows. Pull requests ran `ubuntu-24.04` alone, pushes to `main` added Windows, and
macOS ran only on the weekly cron and on dispatch. The release-mode job skipped pull
requests for the same reason.

Note that CI does **not** gate the first public release. `docs/launch/release-scope.md`
still lists it under "Hard blockers", but the pre-publication issue 91 decision recorded in `ECOSYSTEM.md`
(2026-08-24) supersedes that: CI and clean-machine bootstrap (pre-publication issue 88) *follow* the launch,
because they are evidence aimed at **contributors**, and v0.1 is aimed at the thesis.

## CI is a caller, not a place where build knowledge lives

Every step is a repo script a developer runs identically on their own machine:

```sh
scripts/setup.sh --ci                                    # or setup.ps1 -CI
sbcl --dynamic-space-size 4096 --script bootstrap.lisp   # OURANOS_NO_WARM=1
sbcl --dynamic-space-size 4096 --script scripts/install-deps.lisp
sbcl --dynamic-space-size 4096 --script scripts/check-coalton.lisp
sbcl --dynamic-space-size 4096 --script scripts/build-libuv.lisp
sbcl --dynamic-space-size 4096 --script scripts/verify-tree.lisp
```

### Which tree the steps use: the drop-in or `CL_SOURCE_REGISTRY`

A runner starts with no ASDF drop-in, so bootstrap's refusal to change a drop-in naming
another checkout (#955) cannot fire there. The legs still differ on purpose:

- **Linux** bootstraps with `OURANOS_BOOTSTRAP_LOCAL=1`. Bootstrap writes no drop-in, and the
  next step puts `CL_SOURCE_REGISTRY=$GITHUB_WORKSPACE//:` in `$GITHUB_ENV`, so every later
  step finds the tree the same way bootstrap's own child processes did. This keeps tree-local
  mode in use by a real build, not only by the checkers tests.
- **macOS and Windows** write the drop-in, as a person's first bootstrap does, so that path
  is exercised too.

Use tree-local mode for any job or script that bootstraps on a machine where another
checkout may already own the drop-in, such as a self-hosted runner or a scratch build. Use
the drop-in for a runner that is thrown away after the job.

### `resolve` is not `fetch` — the step the first CI run proved is not optional

`asdf:load-system` **resolves** dependencies; `ql:quickload` **fetches** them.
`verify-tree.lisp` uses the former on purpose, because quickload does not escalate a
compile-time `WARNING` to a failure. On a developer machine the difference is invisible —
the dependencies are already installed. On a runner, which has installed nothing, **23 of
30 systems failed to load** and the tree reported `FAIL` over `Component "log4cl" not
found`.

The tempting fix — drop `OURANOS_NO_WARM` and let `bootstrap.lisp` warm the stack — is
wrong, and quietly so. Warming compiles *our* tree with quickload, and once a fasl exists
the file is merely **loaded** afterwards. Coalton reports an unused binding as a full
`WARNING` that ASDF escalates to a build failure, so a warm tree makes the gate blind to
the exact class of defect it exists to catch. **The gate must do the compiling.**

### Platform-guarded dependencies

`install-deps.lisp` asks for the set **applicable to the platform it is running on**, and
the Windows leg is why. `praxeon/web` used to declare

```lisp
(:feature (:not :windows) "clack-handler-woo")
(:feature :windows "clack-handler-hunchentoot")
```

because Woo binds libev through CFFI at load time and libev does not build on Windows. The
tree was already right; the enumeration was flattening the guard away, so the installer
asked Quicklisp for a system that cannot exist on that platform and the leg went red. No tree system
declares Woo or Hunchentoot since #373, but the installer still honours feature guards for
any dependency that has one.

A drift report wants the opposite — both names belong in `docs/dependencies.md`, whatever
platform you happen to run `check-deps.lisp` on — so the guard is *returned* rather than
discarded and each caller decides. Anything dropped is **printed by name** under
`not applicable to this platform`: a step that quietly installs less than the tree declares
reads as full coverage, which is this repo's recurring failure one level up.

So `scripts/install-deps.lisp` installs **third-party systems only**. It can compute that
set before a cold build because `asdf:find-system` reads a `.asd` without building it. The
enumeration lives in `scripts/tree-deps.lisp`, shared with `scripts/check-deps.lisp` —
which asks the same question in order to report drift against `docs/dependencies.md`, and
two copies of "what does this tree depend on" is exactly the drift that script exists to
catch.

If a step needs logic, the logic goes in the script. There are exactly **two** exceptions,
and both are facts about *runner images* rather than about this tree: the caches, and
standing up a Postgres.

### Reproducing a CI run locally

```sh
scripts/test-postgres.sh up
eval "$(scripts/test-postgres.sh env)"
OURANOS_WITH_UV=1 sbcl --dynamic-space-size 4096 --script scripts/verify-tree.lisp
```

That is the same gate the matrix runs. `OURANOS_WITH_UV=1` requires
`scripts/build-libuv.lisp` to have run first.

## The gate is `verify-tree.lisp`, never a bare `asdf:test-system` loop

A system with no `:perform (test-op …)` loads its files, **runs nothing, and exits 0** —
aion was reported green through an entire Coalton upgrade having executed zero checks
(pre-publication issue 116). A workflow built on exit status alone would reproduce that failure faithfully and
call it success.

`scripts/verify-tree.lisp` fails on: a system that will not load, a suite that ran **zero**
checks, a deferred compile `WARNING`, a failing check, and — since pre-publication issue 176 — a suite that
reports per-backend coverage which never reached Postgres. Every system and every suite
runs in **its own fresh SBCL**, so one system cannot silently satisfy another's undeclared
dependency.

## The toolchain, per OS

Pins live in [`scripts/versions.env`](../scripts/versions.env) and the repo-root
`coalton.pin` — one set for CI and dev machines both.

- **Linux** — the official SBCL binary tarball at the pinned version. That pin sets a
  **glibc floor**: SBCL 2.6.11's Linux binary needs `GLIBC_2.38` (as 2.6.9's and 2.6.10's did), which
  `ubuntu-22.04` (2.35) does not have. The test matrix runs `ubuntu-26.04` (glibc 2.43), and
  `desktop-release.yml` builds on `ubuntu-24.04` (glibc 2.39), so the bundles it produces
  run on Ubuntu 24.04 and later; a build on 26.04 would need glibc 2.43 (#766). Lowering the
  floor below 2.39 means building SBCL from source.
- **macOS** — **the pinned version, built from source in CI (#1398).** Upstream publishes no
  macOS SBCL binaries, and Homebrew installs only its formula's current version. Until #1398
  the leg took Homebrew's, and `setup.sh --check` passed on any version; on 2026-12-03 the
  formula moved from 2.6.10 to 2.6.11 between two runs, and two suites failed on 2.6.11 with
  nothing reporting the mismatch. The leg now builds the version `sbcl.pin` names with
  `scripts/build-sbcl.sh --skip-tests`, caches the package under a key naming `sbcl.pin` and
  the build script, installs it into `~/.local`, and runs `setup.sh --ci --use-installed-sbcl`,
  which refuses any other version. Because that check compares against `SBCL_VERSION` in
  `scripts/versions.env`, a step before the build fails when `sbcl.pin` and `versions.env` name
  different versions, and says to change them together (#1402). A cache miss added 4 minutes 15
  seconds on run 47037221161; the macOS leg's timeout is 75 minutes. `setup.sh --check` fails
  on a version that differs from the pin on Linux and macOS, and `setup.ps1 -Check` does the
  same on Windows (#1400). The exception is arm64 Linux, where SBCL publishes no binary (#9):
  there a different version is a warning, also when the download server cannot be reached to
  confirm that no binary exists (#1402). `macos-26` is arm64, which is precisely why the Linux
  leg matters.
- **Windows** — the official MSI at the pinned version.

## The two caches, and why one has no fallback

**Downloads** (`~/quicklisp`, `~/common-lisp/coalton`), in the step *Cache the Lisp toolchain
(downloads)*, are keyed on a hash of `scripts/versions.env` and `coalton.pin`, and carry
`restore-keys`. When the exact key misses, the fallback restores the newest cache with the same
prefix, so a changed pin does **not** by itself empty this cache. What happens next depends on
what changed, in the step *Provision the Lisp toolchain* (`setup.sh --ci`, or `setup.ps1 -CI`
on Windows):

- **The Quicklisp dist or the Coalton commit:** setup re-pins the dist, or checks out the new
  commit, so these are re-fetched.
- **The `quicklisp.lisp` installer's pin (`QUICKLISP_LISP_SHA256`):** nothing. Setup installs
  Quicklisp only when `~/quicklisp/setup.lisp` is missing, and a restored cache has it, so the
  installer is neither downloaded nor checked against its pin. That pin is exercised on a
  runner with no cache, and on any fresh machine, which is where it matters (#211, #212).
- **SBCL:** not in this cache at all. It is downloaded, and on Linux checked against
  `SBCL_SHA256_X86_64_LINUX`, on every run.

So a changed pin is verified in CI only if the thing it pins is not already in the restored
cache.

**Fasls** get **no `restore-keys` at all** — exact key or cold build. The key names both
pins and every `.asd` in the tree.

This costs wall-clock and buys truth twice over:

- Mixing fasls compiled against one dependency set with sources from another makes CI
  intermittently red for reasons that look like nothing. Observed as `The class
  <DBD-POSTGRES-QUERY> is being redefined to be a DEFTYPE` — did not reproduce in
  isolation, passed 6/6 on an identical re-run (pre-publication issue 87).
- **Only a cold build surfaces Coalton's deferred `WARNING`s.** Once a fasl exists the file
  is merely *loaded*, so an unused binding passes locally forever and fails on someone
  else's fresh clone ([`coalton-patterns.md`](coalton-patterns.md) §8a).

## Postgres — and why no leg is excused

`MNEMOSYNE_TEST_PG_URL` is the contract (see `mnemosyne/tests/backends.lisp`); a container
is one way to satisfy it and a server the runner already ships is another.

- **Linux** calls the repo's own `scripts/test-postgres.sh up`. It pulls the image before
  starting the container and tries the pull up to four times, with pauses of 10, 20 and 30
  seconds, because Docker Hub once refused the pull and re-running the same job at the same
  commit passed (#245). When every try fails, the step's last line, which is also added to the
  job summary, names the image and says that this is a registry failure and not a test result.
- **macOS** installs and starts `postgresql@17` via Homebrew, and installs pgvector from
  Homebrew.
- **Windows** starts the PostgreSQL service the runner image already ships, discovering
  the major version rather than hardcoding a path that will rot. The image does not ship
  pgvector, so the leg builds it from a pinned tag and checks the tag's commit.

The macOS and Windows legs both check that the running server can see pgvector before any
suite runs, so a pgvector that did not install fails the step instead of letting the vector
tests skip.

**No leg sets `OURANOS_ALLOW_NO_PG`.** Every check mnemosyne had ever reported green ran
against SQLite alone — the one backend the docs do not tell you to deploy on — and pre-publication issue 165 is
what that cost: 2645 green checks at the same commit that silently stored the four
characters `"false"` in a Postgres text column. A matrix that excuses Postgres on the
awkward platforms re-acquires that blind spot one leg at a time, and it would be
**invisible**, because the suite stays green either way. If a runner image stops shipping a
usable Postgres, the honest response is to fix the provisioning or go red — not to excuse
the leg.

**Every leg sets `OURANOS_TEST_REAL_CREDENTIAL_STORE=1`**, in `verify.yml`'s job environment, and
none sets `OURANOS_ALLOW_NO_CREDENTIAL_STORE`. The `hades/credentials` live tests use the real
Credential Manager, Keychain or Secret Service keyring of whoever runs them, so on a developer's
machine they are opt-in (#357, [contributing.md](contributing.md)). On the Linux leg and the
release-mode job, the gate runs through `scripts/with-secret-service.sh`, which starts a private
session bus and a new GNOME Keyring unlocked with a random password that is never printed. A
runner's store is thrown away with the runner, so CI always opts in, and a leg where they were
skipped fails the gate the way a skipped Postgres does.

**The Linux jobs install their apt packages in one step with bounded waits** (#507). The
"Linux packages" step runs `scripts/ci-apt-install.sh`, which installs the webview launcher's
build tools (`g++`, `pkg-config`, and WebKitGTK 4.1, or 4.0 when the mirror lacks 4.1) and what
`scripts/with-secret-service.sh` needs (`dbus`, `gnome-keyring`, `libsecret-1-0`). apt-get
stalled on the Ubuntu mirror three times in about 26 hours, each time until the job's limit
cancelled it. Now every apt-get has `Acquire::Retries`, connection timeouts and a lock timeout,
runs under an outer `timeout`, and is retried up to three times. The step's `timeout-minutes:
15` makes a stall fail that step, by name and with an error saying the mirror may be stalled,
long before the job's limit. The step prints how long the installs took as a job notice.

A slow mirror fails the step the same way (#889). On one run the mirror served about 30-60 KB/s
and 61 MB did not finish in three attempts. The script now prints, before each download attempt,
how many MB are still to fetch, so the log shows whether the mirror was slow (the figure falls
between attempts) or unreachable (it does not). The error names all three cases.

**The downloaded `.deb` files are cached** (#889). The "Cache the downloaded apt packages" step
restores `~/.cache/ci-apt-archives`, keyed on the runner image (`ImageOS` and `ImageVersion`)
and on `scripts/ci-apt-install.sh`, which holds the package list. The script copies those files
into `/var/cache/apt/archives` before downloading. apt checks each one against the package
index, so it downloads only what is missing or changed and never installs a stale file. After
the download, the script replaces the directory's contents with the files this run used. A new
runner image restores the previous image's files through `restore-keys`. The cache step continues
on error and limits its restore to two minutes, so a miss or a failed restore means a full
download, not a failed job. The job notice reports how many MB were downloaded and how many came
from the cache.

The port is **not** pinned to 55432 on the native legs. That number exists in
`docker-compose.test.yml` to stop a developer's real server being shadowed or silently
`CREATE TABLE`'d into; a runner has nothing to protect, and forcing a preinstalled service
onto another port is fragility bought for nothing.

## What the matrix does **not** cover

- **The desktop window.** `hyperion-view` links WebKitGTK/GTK, which is *declared, not
  bundled*. In a bare container the app starts, serves, and exits without a window;
  verifying the window needs a runner with the GTK stack and a display.
- **Clean-room bundle verification on macOS and Windows.** Only Linux runs the bundle on a
  machine with nothing installed (`scripts/verify-bundle.sh`, in `desktop-release.yml`).
  macOS and Windows have scripts that check which file the loader actually opened, which
  is weaker: `scripts/verify-bundle-macos.sh`, run in `desktop-release.yml` as a blocking step
  on the signed `.app` with `--require-carried libuv` (#472), which also fails when a process
  the bundle starts has a libssl or libcrypto loaded that the bundle does not carry, except
  Apple's copy that WebKit loads in `hyperion-view` (#783), and
  `scripts/verify-bundle-windows.ps1`, run in `desktop-release.yml` as a blocking step. The
  Windows script also traces `hyperion-view.exe` and the WebView2 runtime's processes, judges
  only the processes whose program is in the bundle, and reports whether the window opened
  (#268). A real clean room on those two needs a runner with nothing installed, or a fresh
  VM. The shared design is ADR-0013.
  `desktop-release.yml`'s `sqlite-probe` job builds `praxeon/examples/sqlite-probe` on all
  three, runs praxeon's retrieval on SQLite inside the bundle, and checks that the probe
  called the bundle's pinned libsqlite3 (#899). On macOS it also reads the dyld log for
  libsqlite3 through `check-dyld-log.lisp carried`, and then runs the whole of
  `verify-bundle-macos.sh` on the probe with `--https https://example.com/` (#905). That run
  makes one https request through `aion/http-client`, which on macOS goes over `aion/tls` and
  opens Security.framework. The script accepts Apple's `/usr/lib` libssl and libcrypto, prints
  a WAIVED line for Apple's libsqlite3 beside Security.framework, and fails unless the probe's
  `SQLITE-LIBRARY` line names the bundle's copy. On Linux it runs on the runner, not in a clean room.
- **`elenchon/tests`.** Deliberately unwired — a `:perform` over an empty suite relocates
  the dishonesty rather than removing it.
- **Anything on a `+known-warnings+` line** in `scripts/compile-warnings.lisp`, **or a `+known-empty+` line** in `verify-tree.lisp`. Those
  are exceptions someone *made*, each with its reason recorded, and they are the first
  place to look when a green run feels too easy.

## When a leg dies for reasons that are not the code

- **Killed by a signal (exit ≥ 128).** 40+ sequential SBCL images each reserving a 4 GB
  heap is the shape that attracts an OOM killer. `verify-tree.lisp` retries such a child
  **once** and reports it if it dies twice — a false red is as corrosive as a false green.
- **`fail-fast: false`** everywhere: one OS failing must never hide the other two.
- **The weekly run** exists because the tree can go red with no commit — a Quicklisp dist
  that stops resolving, a runner image that drops a preinstalled Postgres, a brew formula
  that moves.
