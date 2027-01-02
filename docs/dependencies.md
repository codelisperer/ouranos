# Dependency manifest — Ouranos

The external dependency surface of the six core frameworks + **hermes** (the satellite
leaf-lib), so we can hold it to a **conscious
minimum** (the "few, cohesive, house-owned" thesis — see [`../ECOSYSTEM.md`](../ECOSYSTEM.md)).
**Checked, not asserted.** Run

```sh
sbcl --dynamic-space-size 4096 --script scripts/check-deps.lisp
```

It asks ASDF (not a regex) what every system in the tree actually depends on, compares
that to the tables below, and **exits 1 if anything in the code is missing from this
file**. `--list` prints the real set without checking. Last verified in sync
**2026-08-04**; the check is what keeps that date meaningful, since a hand-maintained
inventory of something that changes silently is a claim with a shelf life. `cons deps`
should call it.

Scope: the **frameworks** (this monorepo). Consuming products (a consuming app, the website) are
separate repos with their own — not counted here.

## Headline

The first two counts below are measured by `scripts/check-deps.lisp`, which fails when one
of them is wrong (#118). Each sentence says what it counts. Everything else in these
sentences, such as which frameworks carry which dependencies, is written by hand and is not
checked. The number of ASDF systems is not given here, because it changes with every new
test suite; `scripts/check-deps.lisp` prints it.

- **29** distinct third-party systems named in a `:depends-on` (Quicklisp; the SBCL contribs
  are counted on the next line). The tables below also document `woo`, `hunchentoot`,
  `clack-handler-woo` and `clack-handler-hunchentoot`, which no `.asd` in this tree names in a
  `:depends-on` since #373, so they are not in this count: an app that wants one of those
  servers declares it itself. `clack-socket` and the test-only `websocket-driver-server` are in
  it since #376. Of the 29 — 3 are foundation/test
  (`coalton`, `alexandria`, `fiveam`), **~13 are hyperion's web stack**, **3 are the
  mnemosyne data layer** (CL-DBI + two drivers), and **2 arrived with hermes** (`cl-base64`,
  `ironclad` — see the hermes section below; `ironclad` and `dexador` are reused by `hermes/blob`, which adds NO new external dep (pre-publication issue 164)). One (`lass`) is example-only. Two (`usocket`, `cl+ssl`) were already loaded as dexador's
  own dependencies and are named directly by `aion/http-client` since #295. One more (`cl-ppcre`)
  was already loaded as dexador's own dependency and is named directly by `praxeon/eval` since #1224. One more (`chipz`)
  was already loaded as dexador's own dependency and is named directly by `aion/pdfium/tests`
  since #997.
- **3** SBCL contribs named in a `:depends-on` (`sb-concurrency`, `sb-bsd-sockets`, `sb-posix` — ship with SBCL, zero install cost).
- Every framework **except hyperion and mnemosyne** (the two that inherently carry a
  surface — web, DB) runs on just **2–4** external libs (hermes, the integrations leaf, is
  the 4).

## External deps by role

| Dep | Role | Used by | Note |
|---|---|---|---|
| `coalton` | typed core (the language) | aion, elenchon, hyperion, mnemosyne, praxeon | Foundation, not "sprawl" — treated as the language (see below). |
| `mine/runtime`, from the Coalton checkout, with `coalton/xmath` and `computable-reals` when installed | the Coalton evaluation server the IDE editor's child SBCL runs | the child SBCL that `praxeon/examples/ouranos-ide/runtime` starts (`runtime/child.lisp`), and so **`praxeon/examples/ouranos-ide/runtime/tests`** and `praxeon/examples/ouranos-ide/tests`, which start that child (#1218) | **Not loaded into the IDE's image and declared in no `.asd`**: `child.lisp` loads it in the child with `asdf:load-system`. It is in the pinned Coalton checkout, in its `mine` directory, so it adds nothing to install. `mine/runtime` declares `coalton/xmath`, which needs the Quicklisp library `computable-reals`; when that is not installed, the child removes the dependency in its own image and the server still loads. |
| `alexandria` | CL utilities | all six core (not hermes) | De-facto CL stdlib; tiny, ubiquitous. |
| `fiveam` | test framework | all `*/tests` | **Test-only.** |
| `flexi-streams` | in-memory octet streams | `hyperion/tests` | **Test-only.** Hands `body-string` a body without a socket (pre-publication issue 211). Already present transitively via clack; declared rather than assumed. |
| `chipz` | inflating a zlib stream | `aion/pdfium/tests` | **Test-only.** Reads back the PNG aion/pdfium writes, independently of the writer, to check its pixels (#997). Already present transitively: dexador depends on it. Inflate only; nothing in the tree compresses with it. |
| `clingon` | CLI arg parsing | cons/cli, hyperion/cli | hyperion/cli is being retired (ADR-0007) → collapses to **cons only**. |
| `com.inuoe.jzon` | JSON | hyperion, praxeon(+web,+web-search), klio | **One** JSON lib across the tree — no duplication. klio writes a site's search index with it (#353). |
| `usocket` | sockets | aion/http-client (and its tests), praxeon/service/tests | **Not a new load.** It is dexador's own transport, and clack's. `aion/http-client` names it to open a connection to an address it has already checked, for a URL a user supplied, and its tests run a small HTTP server with it (#295). |
| `cl+ssl` | TLS over OpenSSL | aion/http-client (and its tests), **Linux only** | **Not a new load** on Linux, where dexador already uses it for https. `aion/http-client` names it, under `(:feature (:and (:not :os-windows) (:not :os-macosx)) ...)`, to run TLS on the connection it opened to a checked address, with the URL's host name for SNI and verification (#295). On Windows dexador uses WinHTTP and nothing loads it, as the OpenSSL row below says; there the pinned connection uses `aion/tls` instead, and Windows' crypt32 decides about the certificate (#536). **On macOS `aion/http-client` does not load it since #905**: every https request goes over `aion/tls`, and Security.framework decides about the certificate (`aion/darwin:verify-server-certificate-chain`), so a desktop bundle carries no OpenSSL. The exception is Woo, whose `woo.asd` depends on cl+ssl unless `:woo-no-ssl` is on `*features*`; nothing in the tree pushes that feature, so `clack-handler-woo` still loads cl+ssl on macOS, and `build-desktop-app.lisp` refuses to bundle such an image (#1310). `aion/src/http-client/openssl.lisp` patches it so that certificate host-name checks work with OpenSSL 4, which removed `ASN1_STRING_data` (#706); the patch is removed when a cl+ssl containing cl-plus-ssl pull request 202 is pinned. |
| `dexador` | HTTP client | **aion/http-client** (the shared client), hermes/blob | Wrapped once by `aion/http-client` (pre-publication issue 202) and reached through it by hermes and praxeon; `hermes/blob` still calls it directly for streaming. **Shared** — and now shared through one client rather than three call styles. **On macOS it is compiled with `:dexador-no-ssl`** (#905), which `aion.asd`, `hermes.asd`, `praxeon.asd` and `hyperion.asd` push before dexador's plan is made, so it neither depends on nor imports cl+ssl; `aion/src/http-client/macos-tls.lisp` replaces its one TLS function, `make-ssl-stream`, with an `aion/tls` stream. A dexador compiled without the feature is refused with the directory to delete. |
| `cl-ppcre` | regular expressions | `praxeon/eval` | **Not a new load.** dexador already depends on it, so every image that loads praxeon has it. `praxeon/eval` names it for the regex grader, `matches-regex`, which compiles the pattern when the grader is made (#1224). |
| `ironclad` | crypto (SHA-256, HMAC, Ed25519, **OS CSPRNG**) | hermes, hermes/blob, praxeon, **aion/random**, cons/sbom | Twilio's inbound `X-Twilio-Signature`; blob checksums + S3 SigV4; the CRC-32 of the PNG chunk `hermes/blob:public-image-url` writes, and of the PNG fixtures in `hermes/blob/tests`, which now declares it (#830, **no new dependency**); **Ed25519 verification of signed spend grants** in `praxeon/ceiling` (pre-publication issue 172); and since pre-publication issue 95 the **OS random source** behind `aion/random` (`/dev/urandom`, `CryptGenRandom`) that mints session ids. **Shared** — arrived with hermes and reused each time rather than duplicated; pre-publication issue 95 added a fourth consumer and **no new dependency**. |
| `clack` | HTTP server abstraction | hyperion | Web. |
| `woo` | HTTP server (Unix/macOS) | no system in the tree; an app that declares `clack-handler-woo` | Pulled by `clack-handler-woo`. **No framework declares it** — see the two rows below. |
| `hunchentoot` | HTTP server | no system in the tree; an app that declares `clack-handler-hunchentoot` | Pulled by `clack-handler-hunchentoot`. Likewise app-declared. **Built without SSL on every platform** (`:hunchentoot-no-ssl`, pushed at the top of `hyperion.asd` and `praxeon.asd` before `hunchentoot.asd` is read, so an app that lists `hyperion` first gets it), so it cannot serve HTTPS and does not load OpenSSL: on Windows since #249, and on Linux and macOS since #337. The TLS answer is #125 (server-uv with the mbedTLS this tree carries) and #258 (Postgres over TLS). |
| `clack-handler-woo` | Clack↔Woo adapter | no system in the tree since #373; an app that chooses Woo | The system an app declares to run on Woo; it pulls `woo`. Binds **libev at load time**, so an image that loads it cannot be shipped as a desktop bundle without carrying libev. `hyperion/woo` and its suite declared it from #372 until #373 removed them; the tree's servers are `hyperion/server-uv`. |
| `clack-handler-hunchentoot` | Clack↔Hunchentoot adapter | no system in the tree since #373; an app that chooses Hunchentoot | Pure CL, every platform, nothing to install. Until #373 the hyperion examples, `praxeon/elise` and the suites that serve real requests (`hyperion/tests`, `hyperion/assets/tests`, `hyperion/sidecar/tests`, `praxeon/web/tests`) declared it; they declare `hyperion/server-uv` now. How an app selects either Clack server: `hyperion/docs/user-guide.md`, "Choosing a server". |
| `clack-socket` | Clack's socket protocol (generic functions only) | `hyperion/clack-handler-uv` | **Not a new download**: a one-file system in the clack release this tree already pins. `clack-handler-uv` implements its generic functions for the `:clack.io` socket it puts in every env, which is what websocket-driver writes to (#376). It has no dependencies. |
| `websocket-driver-server` | WebSocket server for Clack apps | `hyperion/clack-handler-uv/tests` only | **Test-only** (#376). The suite runs websocket-driver's server on `:server :uv` to show `:clack.io` works with it. No system an app loads depends on it; hyperion's own WebSockets are `hyperion/server-uv/websocket`, which needs nothing outside the tree. It brings `fast-websocket`, `fast-io`, `event-emitter`, `sha1`, `split-sequence` and `babel` into that suite's image (`cl-base64` and `bordeaux-threads` are already in the tree). Its client, which would bring `cl+ssl`, is not loaded. |
| `log4cl` | logging engine | `aion/log` (and via it: every framework) | The engine behind the `aion/log` facade. Confined to the opt-in `aion/log` system; core aion never pulls it. *Previously documented only in prose here — added as a row 2026-08-04 by `scripts/check-deps.lisp`.* |
| `lass` | CSS as s-expressions | `hyperion/examples/coalton-repl` | **Example-only** — no framework depends on it. Kept because the house CSS-DSL story (ADR-0003 §4) is dogfooded in the desktop demo. |
| `spinneret` | HTML as s-expressions | hyperion(+examples), `hyperion/desktop-ui`, praxeon/web, praxeon/chat-ui, `praxeon/assistant-pane` (#1544), `praxeon/persona-ui` (#1547), `praxeon/examples/ouranos-ide`, `praxeon/examples/assistant-pane` | The HTML DSL — core to the thesis. |
| `parenscript` | CL → JavaScript | hyperion, `hyperion/desktop-ui`, praxeon/web, praxeon/chat-ui, `praxeon/assistant-pane` (#1544) | No Node. `hyperion/desktop-ui` writes the window desktop's drag, raise and resize script with it (#1218, **no new dependency**). `praxeon/chat-ui` writes the page's stream client, the embed panel's script and the embed loader with it (#67). |
| `quri` | URI parsing | hyperion, mnemosyne | Web; and percent-decoding a `DATABASE_URL` in `mnemosyne/url` (pre-publication issue 147). Already in the tree, so mnemosyne adds no new external dep — and percent-decoding is not hand-rollable safely, since an escape may encode one byte of a multi-byte UTF-8 sequence. mnemosyne uses it for decoding ONLY: quri rejects `postgres://user@[::1]/db` outright, so the authority split is ours. |
| `bordeaux-threads` | portable threads | hyperion, praxeon | Session-store locks; the per-session spend ledger in `praxeon/ceiling` (pre-publication issue 172). **See watch #2** (we're SBCL-only). |
| `3bmd` | Markdown → HTML | hyperion | `hyperion/markdown`. |
| `3bmd-ext-code-blocks` | Markdown code blocks | hyperion | Pairs with `3bmd`. |
| `plump` | HTML parsing | hyperion/import, `klio/tests`, `praxeon/web-page`, `hyperion/kit/tests`, `praxeon/persona-ui/tests` | The HTML→Spinneret importer — **aux system only** (core hyperion never pulls it). `klio/tests` parses the RSS and Atom feeds with it (#353); klio itself does not depend on it. The opt-in `praxeon/web-page` extracts a fetched page's readable text with it (#757); core praxeon does not depend on it. `hyperion/kit/tests` parses the components' markup with it, so its tests read elements and attributes (#981); `hyperion/kit` itself does not depend on it. `praxeon/persona-ui/tests` reads the editor's forms with it and posts them back (#1547). |
| `dbi` (CL-DBI) | DB-independent API | mnemosyne, praxeon/retrieval | The neutral SQL substrate — one API over SQLite + Postgres. `praxeon/retrieval` names it only to ask whether a connection is Postgres or SQLite, and to refuse any other (#138, #369). |
| `dbd-postgres` | PostgreSQL **wire** driver | `mnemosyne/postgres` | Via `cl-postgres` (pure Lisp, no libpq); XTDB 2 rides it later. In mnemosyne itself until #1427, which moved it to the system an app loads only when it uses Postgres, because cl-postgres was about 28 MB of the heap of every image that loaded mnemosyne. |
| `dbd-sqlite3` | SQLite driver | `mnemosyne/sqlite` | Via `cl-sqlite` (FFI to the system `libsqlite3`). In mnemosyne itself until #1427; now in the system an app loads only when it uses SQLite. |
| `cffi` | C FFI | `aion/uv` (aux only), `mnemosyne/sqlite`, `hyperion/server-uv/tests` (test only, #877: allocates a raw libuv handle; already loaded under `aion/uv`) | **mnemosyne since #129, `mnemosyne/sqlite` since #1427:** `mnemosyne/sqlite-library` asks which loaded file holds `sqlite3_open` and calls `sqlite3_libversion()`; cffi was already loaded under it through cl-sqlite. **New (2026-08-03).** The binding layer for libuv. Already present transitively (woo and cl-sqlite both pull it), so this makes an existing dependency explicit rather than adding a new one to the tree. Confined to the opt-in `aion/uv`, the Windows-only `aion/windows` (pre-publication issue 170), the macOS-only `aion/darwin` (#357) and the Linux-only `aion/libsecret` (#357) — core aion stays `coalton` + `alexandria`. **`aion/windows` adds no new dependency at all**: `cffi` was already here, and its threads come from `sb-thread` rather than `bordeaux-threads`, since a portability shim over threads buys nothing in a system that is Windows-only inside an SBCL-only tree. |

### Shipped into generated projects

The table above lists what **this tree** depends on. This one lists what `cons init` puts
into **someone else's** project. They are different obligations to different people: a
dependency we take is a decision we made for ourselves, and a dependency we generate is one
the user inherits without choosing it, often without reading the `.asd` we wrote for them.

A row here does not mean the tree depends on it, and a row in the table above does not
excuse one here. `fiveam` is in both and for different reasons.

| dependency | templates that ship it | notes |
|---|---|---|
| `fiveam` | agent, cli, lib, web | The generated `<name>/tests` system. Written as a literal in the `.asd` template, **not** in any `template.lisp` manifest, so a check that read the manifests would never see it. Every scaffolded project gets a test system and therefore this. |
| `cons/env` | agent, cli, web | In-tree, not third-party — listed because the generated project depends on Ouranos being available, which is a fact its author needs. `lib` does not ship it. |
| `clingon` | cli | CLI argument parsing for the generated command-line entry point. |
| `praxeon` | agent | In-tree. |
| `hyperion` | web | In-tree. |
| `spinneret` | web | HTML as s-expressions, in the generated page. |
| `hyperion/server-uv` | web | In-tree. The native HTTP server the generated app starts, on libuv (#472, ADR-0017). It needs a built libuv: `scripts/build-libuv.lisp`, or a system copy. Before #472 the template used `clack-handler-hunchentoot`. |
| `aion/uv` | web | In-tree. Declared by the generated app so that the libuv binding is part of the project's own load, rather than arriving only through `hyperion/server-uv` (#711). |
| `aion/log` | web | In-tree. The generated `start` logs which server `default-server` chose and why (#711). |
| `mnemosyne` | web | In-tree. Only with `cons init --db sqlite\|postgres`: the one connection pool the generated `src/db.lisp` makes from `DATABASE_URL` (#711). |
| `mnemosyne/sqlite` | web | In-tree. Only with `cons init --db sqlite`: the SQLite backend `mnemosyne` connects through, which is a system of its own since #1427. |
| `mnemosyne/postgres` | web | In-tree. Only with `cons init --db postgres`: the Postgres backend `mnemosyne` connects through, which is a system of its own since #1427. |
| `hyperion/db-connection` | web | In-tree. Only with `--db`: `wrap-connection`, which lends each request a connection from that pool (#711). |
| `hyperion/session-db` | web | In-tree. Only with `--db`: the session store, over the same pool (#711). |
| `hyperion/auth-db` | web | In-tree. Only with `--db`: the user store, over the same pool (#711). |

**This table is checked, not maintained by hand.** `cons/tests/init-tests.lisp` scaffolds
each template into a temporary directory, reads the `.asd` the generator actually wrote, and
fails if a dependency in it is missing here or if a row here names a template that no longer
ships it. It reads the emitted file rather than `template.lisp` because the manifest only
says what we intended to substitute; the generated file says what a user got. That is how
`fiveam` was found (pre-publication issue 361).

### Native (non-Lisp) dependencies

Tracked separately because they fail differently: a missing Lisp system is a clear ASDF
error, a missing shared library is a loader failure at some unrelated later moment.

| Dep | Role | Used by | How it is obtained |
|---|---|---|---|
| `libuv` 1.53.0 | event loop, async/sync fs, timers, fs watching | `aion/uv` (opt-in) | **Built from source** by `scripts/build-libuv.lisp` against the root `libuv.pin` (version + sha256 + url). Not a distro package: see below. In a desktop bundle the loader uses only the carried copy, the override variable and the system's search, never the tree's `vendor/` copy: `aion/platform:*search-source-tree*`, which is why `aion/uv` depends on `aion/platform` (#472, no new external dependency). |
| `mbedTLS` 4.1.2 | TLS and the crypto under it, for `aion/tls` (#125) | `aion/tls` (opt-in); on Windows also `aion/http-client`, for a pinned https request (#536); on macOS `aion/http-client`, for every https request (#905) | **Built from source** by `scripts/build-mbedtls.lisp` against the root `mbedtls.pin` (version, sha256, url, and the source-set digest), with our `aion/src/tls/c/` compiled into the same library. Apache-2.0. The release is published only as `.tar.bz2`, and Windows' own bsdtar cannot be relied on to decompress bzip2 (the windows-2022 runner's 3.8.4 has no bz2lib, #273), so the script decodes it with **`chipz`** through Quicklisp and extracts a plain tar. `chipz` is **not a new dependency**: it is already in the tree as a dependency of `dexador`. This is a build-script use, not a load-time one; nothing that loads a system gets `chipz` from it. In a desktop bundle the loader uses only the carried copy, the override variable and the system's search, never the tree's `vendor/` copy: `aion/platform:*search-source-tree*`, which is why `aion/tls` depends on `aion/platform` (#472, no new external dependency). |
| `libgit2` 1.9.7 | versioned local data (#429): repositories, commits, history, diffs, content at a revision; fetch, fast-forward pull and push | `aion/libgit` (opt-in). A desktop bundle that carries it also carries its pinned source tarball under `SOURCES/` and `COPYING` under `LICENSES/` (ADR-0013's amendment of 2026-10-01) | **Built from source** by `scripts/build-libgit2.lisp` against the root `libgit2.pin` (version, sha256, url, and the candidate source set's count and digest), with a C compiler alone. The three headers libgit2's cmake would generate are written by the script, per platform. zlib, pcre2 and llhttp come from libgit2's own `deps/` and are compiled into the one library, which exports only libgit2's API; its HTTPS uses the platform's library (SecureTransport on macOS, WinHTTP on Windows, OpenSSL loaded at run time on Linux), so it depends on nothing a clean machine lacks. **GPL version 2 with the libgit2 linking exception**: linking from an app under any licence is allowed, and a bundle that carries the library carries `COPYING` (written beside the library) and the source tarball the pin names. Approved by the maintainer on #429. Two upstream advisories about HTTPS remotes, both fixed in libgit2 v1.9.5 (the pin is 1.9.7), are recorded in the pin. `aion/libgit` still refuses an offsite redirect by default, because libgit2's own default follows one on the first request. |
| `libsqlite3` 3.54.1 | SQLite engine | mnemosyne, via `cl-sqlite` | The tree's suites and REPLs use the system's copy. **Desktop bundles carry a pinned build** (#899, ADR-0013's 2026-10-24 amendment): `scripts/build-sqlite.lisp` fetches the tarball the root `sqlite.pin` names, checks its sha256, and compiles `sqlite3.c` with `SQLITE_THREADSAFE=1`, `SQLITE_ENABLE_MATH_FUNCTIONS` and `SQLITE_OMIT_LOAD_EXTENSION` into `vendor/sqlite/`. `scripts/build-desktop-app.lisp` carries it, on Linux, macOS and Windows, whenever the app loads cl-sqlite, and stops with the build command if it has not been built. An app that passes its own copy to `--carry` keeps it. Which copy was loaded is reported: `mnemosyne/sqlite-library:loaded-library` gives the file and `sqlite3_libversion()`, and the gate prints them under mnemosyne's result on every leg (#129). |
| `pdfium` chromium/8100 | rendering a PDF page to an image, so a vision model can read a scanned page (#997, #995) | `aion/pdfium` (opt-in): core aion never loads it, and it loads the library on first use, not when the system loads | **Fetched prebuilt, not built**, the one native library here that is not built from source: its build needs Chromium's toolchain and a checkout of several gigabytes. The binaries are **built by bblanchon/pdfium-binaries** (from pdfium's own sources) **and hosted by this repository**: `scripts/fetch-pdfium.lisp` downloads the archive for this machine from this repository's release `pdfium-chromium-8100`, which holds byte-identical copies of that project's release `chromium/8100` (the maintainer's ruling of 2026-12-18, #997), and checks it against the sha256 for that platform in the root `pdfium.pin` (version, and one sha256 per platform: win, linux and mac, x64 and arm64, computed when the pin was reviewed, because the release publishes none). The build has V8 and XFA off, so a PDF's JavaScript and XFA forms never run. Licences: MIT (pdfium-binaries), BSD-3-Clause (pdfium), and the permissive licences of the libraries built into it in the archive's `licenses/`, which a desktop bundle carries (`scripts/tree-natives.lisp` now carries a vendored package's `licenses/` directory). In a desktop bundle the loader uses only the carried copy, `AION_PDFIUM_LIBRARY` and the system's search, as for mbedTLS. Approved by the maintainer on 2026-10-28. |
| `libev` | Woo's event loop | only an app that declares `clack-handler-woo` | **No longer reachable from a framework** (pre-publication issue 139): hyperion used to declare the Woo handler, so every image loading hyperion held an open libev handle and every Linux desktop bundle died at startup. Now it is an application's deliberate choice, and an application that makes it installs libev and owns bundling it: `scripts/setup.sh` does not install or check it. |
| OpenSSL (via `cl+ssl`) | TLS for a Postgres connection; https in `aion/http-client` on Linux | an app that declares `cl+ssl`, and any image with `aion/http-client` on Linux | **Not loaded on Windows** by anything in the tree: Hunchentoot is built without SSL and dexador uses WinHTTP (#249). **Not loaded on macOS** by anything in the tree since #905: `aion/http-client` uses `aion/tls` there, and dexador is compiled with `:dexador-no-ssl`. **Not loaded by Hunchentoot on any platform** since #337, which builds it without SSL everywhere. Where an app loads it on macOS, for Postgres TLS, it is the system's copy, which is Homebrew's (#191). For Postgres it is **deliberately NOT a mnemosyne dependency** (pre-publication issue 146), on exactly the reasoning of the row above. `cl-postgres` resolves cl+ssl at *connect* time rather than at load time, so an application that needs `sslmode=require` adds `cl+ssl` itself and mnemosyne keeps OpenSSL off the load path of every image that touches a database — including desktop bundles. When it is absent, `mnemosyne/conn` degrades `prefer` to plaintext with a warning only for a local host (localhost, 127.0.0.1, ::1, a Unix socket); `prefer` to any other host, and `require`/`verify-*` anywhere, REFUSE rather than downgrade (#341). |

**Why libuv is built rather than installed.** Three reasons, in order of how much they
cost when ignored: (1) ADR-0011 — Woo bound libev at load time and every Linux/macOS
desktop bundle died on a clean machine, because a native dep you do not build is one you
cannot bundle; (2) one version everywhere, instead of Ubuntu's 1.51.0 and whatever brew
and MSYS2 carry; (3) it is the same artifact CI publishes and installers will ship (#78).
The build needs only a C compiler — no cmake, no make — so the "no external build tools"
rule survives intact.

### Supplied by the operating system, deliberately (#736)

Three native libraries in the table above have no pinned version on Linux and macOS. That is a
decision, recorded on #736, not something nobody has looked at:

| Library | Who supplies it | Why it is not pinned |
|---|---|---|
| OpenSSL 3 | the distribution; on macOS Homebrew's `openssl@3`, and only for an app that declares `cl+ssl` itself (#905); not loaded on Windows | Its security releases are the reason to take it from the operating system: a pinned copy would be one that this repository has to notice and replace, and the system's is replaced by the system's own updates. cl+ssl needs OpenSSL 3 or later, and `aion/src/http-client/openssl.lisp` patches it for OpenSSL 4 (#706). |
| libsqlite3 | the distribution on Linux; macOS ships it | For the tree's suites. Windows is pinned (`SQLITE_VERSION` in `scripts/versions.env`, 3.54.1), because Windows has no system copy. Desktop bundles carry the build `sqlite.pin` names instead, at the same version (#899). The copy that loaded is reported on every gate run (#129). |
| libev | the distribution, or Homebrew | Only an app that declares `clack-handler-woo` loads it, and that app owns bundling it (row above). |

They have **no entry in [`upstream.sexp`](../upstream.sexp)**, because there is no pinned version
to compare with a release. This section is where they are accounted for.

**The WebView2 Evergreen bootstrapper** is the other unversioned download.
`scripts/build-installer.ps1` embeds it in the Windows installer, fetched from Microsoft's
fwlink, which has no version, so it cannot be pinned by checksum. Instead
`scripts/check-webview2-bootstrapper.ps1` requires a Valid Authenticode signature from
`O=Microsoft Corporation` on every build, cached copy or fresh download, and prints the file's
version and sha256. `desktop-release.yml` passes `-RequireWebView2`, so a release stops rather
than ship an installer without it (#736).

### Database server extensions

Not loaded into any image: they are installed in the Postgres server an app connects to, and a
deployment fact, so nothing here creates them (#138).

| Extension | Role | Used by | Version |
|---|---|---|---|
| `vector` (pgvector) | the `vector` type, cosine distance and the HNSW index | `praxeon/memory-db`, `praxeon/retrieval` on Postgres | **0.8 or later recommended.** CI runs 0.8.7 on Linux and Windows, and Homebrew's on macOS. `praxeon/memory-db`'s `recall-similar` uses pgvector 0.8's iterative index scans when they are there; on an older pgvector it still returns the right rows, but each result the HNSW scan cuts short is answered by a second, exact query that reads all of the subject's rows (#482). pgvector 1.0 makes `hnsw.iterative_scan = strict_order` the default, where 0.8 had `off` (#1488); `recall-similar` sets it for its own query either way and puts back whatever the connection had. |

### SBCL contrib (free — ships with SBCL)
| Dep | Role | Used by |
|---|---|---|
| `sb-concurrency` | a lock-free queue | `aion/pool`, whose submit path takes no pool mutex, so several server-uv loops do not wait on each other (#466) |
| `sb-bsd-sockets` | port probing / socket checks; a test server on 127.0.0.1 | `hyperion/desktop` (localhost lifecycle); `praxeon/tests`, whose #678 tests answer the `meta` impl from a local server; `praxeon/examples/ouranos-ide/tests`, which reads the desktop's `GET /events` stream over a socket (#1218); `praxeon/approval-link` and its tests, for the connection on 127.0.0.1 on which a tool server asks the app about a call (#1618) |
| `sb-posix` | `mkdir` — atomic create-or-fail; `chmod`, `link`, `rename`, `stat`, `umask` | `cons` (`cons/tempdir`), `hyperion/update` (the Linux AppImage strategy, #251), `aion/private-directory` (`mkdir` with mode 0700 and `stat`, for `hyperion/update`'s staging directory and `praxeon/approval-link`'s files, #1618), `praxeon/approval-link` (`fchmod` for those files), `praxeon/claude-code` (`umask` and `chmod` for the hook's private archive, #452), `praxeon/claude-code/tests` (`chmod` for the stand-in programs), `praxeon/agent-backend` (`mkdir` with mode 0700 for a status check's output, and `killpg` to end a status check that does not answer, #1578) and `praxeon/examples/ouranos-ide` (`rename` to put a saved file in place, `stat` and `chmod` to give it the original's permission bits, `access` to find a read-only file, and `mkdir` for a new folder of a project, #1228) — **Unix only** in all of them: `(:feature :unix …)` |

`sb-posix` is there for exactly one call. A scratch directory must be **created**, never
chosen-then-written-to, and `mkdir` is the only atomic create-or-fail CL exposes — it refuses
a path already occupied, **including by a symlink**, which is the attack (pre-publication issue 204). The guard is
on `:unix` rather than on `:sbcl` because SBCL's Windows `sb-posix` is thinner, and naming a
symbol it lacks is a READ error rather than a run-time one.

## Per-framework external footprint (runtime; excludes `fiveam` test dep + the internal DAG)

| Framework | External deps | Count |
|---|---|---|
| **aion** | coalton, alexandria (+ `aion/oidc` (opt-in, #1505) needs `aion/evp`, `aion/http-client`, `aion/random`, `aion/secret`, `cl-base64`, `com.inuoe.jzon` and `quri`, and its tests `ironclad`, to sign the test provider's tokens -- **no new external dep**; `cffi`, native libuv and `aion/dynamic` in the opt-in `aion/uv`, the last since #541 for `unblock-interrupts` in its loop thread; `aion/dynamic` also in the Windows-only `aion/windows` and `aion/windows/com`, for the same call in `shell-open`'s thread and the COM apartment thread (#896 -- **no new external dep**); log4cl via `aion/log`, which the opt-in `aion/pool` now depends on so a job that signals cannot be discarded in silence (pre-publication issue 117 M2); **ironclad + bordeaux-threads in the opt-in `aion/random`, which `aion/clock` now uses for the non-timestamp bits of a v6 id (pre-publication issue 95)**; **`aion/random/openssl` (opt-in, #1484) needs `aion/random`, `aion/evp` and `cffi`**, and the system's libcrypto, which it loads through `aion/evp` when `use-openssl-random` is called, so that a process has one libcrypto and one FIPS answer (#1535) and never builds or carries, so it still loads without OpenSSL -- **no new Lisp dep**; `aion/csv` has none; **`aion/sexp` (opt-in, #972) has none** -- a reader and writer for s-expression data that comes from outside the program, with a parser of its own rather than `cl:read`, and its tests use `fiveam` -- **no new dep**; **`aion/secret` has none and is Coalton-free — `aion/secret/types` is the opt-in Coalton view, pre-publication issue 209**; **`aion/dynamic` has none** — it carries declared dynamic bindings across a thread boundary and owns no threading, #158, and its `unblock-interrupts` is the first form of every long-lived thread a framework here creates, so `aion/uv`, `aion/pool`, `aion/schedule` and `aion/oauth` declare it (#541), as do `hyperion/server-uv`, `hyperion/sidecar`, `klio` and `praxeon/mcp`, and `hyperion/desktop-ui` for the thread each background job runs on (#1218) -- **no new external dep**; **`aion/tls` (opt-in, #125) needs `cffi`, `aion/random` and the native mbedTLS this tree builds -- no new Lisp dep**; **`aion/libgit` (opt-in, #429) needs `cffi`, `aion/secret` (a credential's token may be a secret) and the native libgit2 this tree builds -- no new Lisp dep; its tests also run the `git` command, to check what libgit2 wrote, and use `aion/test-http` for a server on 127.0.0.1**; **`aion/fs` (#347) has none**: a tree delete that never follows a junction or symbolic link, reaching Windows through SB-ALIEN and POSIX through `sb-posix` (an SBCL contrib), so cons and the build scripts can use it, and `make-temporary-directory` (#515); its tests use `aion/test-threads` -- **no new external dep**; **`aion/path` (#1103) has none** beyond UIOP: the operating system's name for a path given as a string or a pathname, and a directory pathname built from it, in one place; `aion/fs`, `aion/uv`, `aion/libgit` and `aion/windows` depend on it, and `scripts/fs.lisp` loads it by path before `aion/fs`; its tests are in `aion/fs/tests` -- **no new external dep**; **`aion/darwin` (macOS only, #357) needs only `cffi`** and the CoreFoundation and Security frameworks every macOS ships, so it adds no dependency and nothing to build (ADR-0004); since #905 it also asks Security.framework whether to trust a TLS server, and on macOS `aion/http-client` depends on it and on `aion/tls` instead of `cl+ssl` -- **no new dep**; **`aion/libsecret` (Linux only, #357) needs only `cffi`** and the distribution's `libsecret-1.so.0`, which it loads on first use rather than at load time, so it adds nothing to build or carry and a system without libsecret still loads it -- **no new Lisp dep**; **`aion/evp` (opt-in, #1458) needs only `cffi`** and the system's OpenSSL 3 libcrypto (`libcrypto.so.3` on Linux, Homebrew's `libcrypto.3.dylib` on macOS, `libcrypto-3-x64.dll` on Windows), loaded on the first call, so a system without it still loads `aion/evp`; it computes SHA-256 and checks RS256 and ES256 signatures (#1505) through OpenSSL's EVP interface for checks that are security decisions, so that they are inside a FIPS 140-3 boundary (#1463); its tests compare with `ironclad` -- **no new Lisp dep**; **`aion/oauth` (opt-in, #527) needs `aion/http-client`, `aion/random`, `aion/secret`, `aion/log`, `ironclad`, `cl-base64`, `com.inuoe.jzon`, `quri` and, since #541, `aion/dynamic`** -- an OAuth 2.1 client for signing an app's users in to other services, in aion so hermes can use it too; `ironclad` for the PKCE digest and `cl-base64` for its encoding, both already loaded by `aion/random` and hermes -- **no new external dep**; **`aion/test-http` (test support only, #527) needs `usocket`, `bordeaux-threads` and `aion/test-threads`**, the HTTP server `aion/http-client`'s tests already ran, moved so the tests of `praxeon/mcp` can run MCP servers in the test image -- **no new external dep**; **`aion/boundary` needs only `coalton`** — it checks list elements and `Optional` values before CL passes them into Coalton, and `aion/log`, `hyperion/server-uv`, `praxeon` and `praxeon/elise` depend on it, #110 -- **no new external dep**; **`aion/schedule` (opt-in, #689) needs `aion/tz`, `aion/pool`, `aion/clock`, `aion/log` and, since #541, `aion/dynamic`**, a job scheduler with a lease and a run log, and its tests use `aion/test-threads`; **`aion/schedule/uv` (opt-in) adds `aion/uv`** to drive it from a libuv timer -- **no new external dep**; **`aion/retry` (#79) needs `aion/log` and `aion/dynamic`**: retry policy as data and a runner built on restarts, and `aion/http-client` now depends on it, for the HTTP methods of its `transience` and `retry-after` protocols -- **no new external dep**; **`aion/folder-watch` (opt-in, #996) needs `aion/uv` and `aion/fs`**, a layer over `aion/uv`'s `watch` and timers that reports files once they have settled and skips sync-client litter; `aion/fs` for `file-attributes`, which tells it on Windows whether a file is a sync client's placeholder (#996, step 4); its tests use `aion/fs` for fresh temporary folders -- **no new external dep**; **`aion/websocket` (#376, moved from hyperion in #1028) depends on nothing**: the WebSocket protocol as pure functions, now with the client's half of the handshake for the browser driver `aion/cdp`; its tests compare its SHA-1 and base64 with `ironclad` and `cl-base64` -- **no new external dep**; **`aion/cdp` (opt-in, #1028) needs `aion/websocket`, `aion/random`, `aion/dynamic`, `aion/log`, `aion/fs`, `com.inuoe.jzon` and the SBCL contrib `sb-bsd-sockets`, plus `aion/windows` on Windows** for the job object its browser runs in, **and on Linux and macOS `aion/uv`, `aion/uv/process` and the SBCL contrib `sb-posix`**, which start the browser with the two pipes of its default transport (step (c)); libuv is loaded on first use, so `aion/cdp` still loads without it: the browser driver of dokimasia ADR-0001 -- **no new external dep**, every one already in the tree; `hyperion/assets/tests` and `praxeon/web/tests` declare it for `find-browser` and `fixed-browser-switches`; `aion/private-directory` (opt-in, #1618) needs `aion/random`, and `sb-posix` on Unix -- **no new external dep**) | 2 core |
| **cons** | alexandria (+ clingon in `cons/cli`; `sb-posix` on Unix, an SBCL contrib, for `mkdir` in `cons/tempdir` — pre-publication issue 204; intra-tree `aion/secret`, which has **no** external deps and **no** Coalton — pre-publication issue 209; `aion/dynamic`, also dependency-free, in the opt-in `cons/coalton-repl` for `unblock-interrupts` in its evaluation thread, #896 — core `cons` does not load it; `cons/inventory`, the offline upstream check moved from `scripts/check-upstream.lisp`, has none beyond UIOP, and its aux `cons/outdated`, the online half, needs `aion/http-client` and `com.inuoe.jzon`, #716 — **no new external dep**, both already in the tree, and core `cons` loads neither, which `cons/tests` checks; the aux `cons/sbom`, which writes a CycloneDX bill of materials from an ASDF graph, needs `com.inuoe.jzon` for the JSON and `ironclad` for the SHA-256 of each source, and its tests `fiveam` as well, #1461 — **no new external dep**, both already in the tree, and `cons sbom` loads it only when it runs) | 2 |
| **mnemosyne** | coalton, alexandria, dbi, quri, and no database driver since #1427 (+ `dbd-sqlite3` and `cffi` in `mnemosyne/sqlite`, `dbd-postgres` in `mnemosyne/postgres`: an app loads the system for each backend it uses; `aion/log` → log4cl; `aion/clock` → `aion/random` → **ironclad** (pre-publication issue 95, pure CL: load time only, no native dep); dexador + ironclad in the opt-in `hermes/blob`, which also declares `aion/http-client` for `address-category` and `resolve-host`, so a store told to speak plaintext is refused unless its endpoint is local (#970 -- **no new external dep**, hermes core already loads it), and `quri` so that check reads the endpoint's host with the parser dexador itself parses the request URL with, rather than one of hermes's own (#1089 -- **no new external dep**: dexador already loads it, and mnemosyne core declares it in this row); `aion/schedule` in the aux `mnemosyne/jobs`, the scheduler's job store on Postgres or SQLite, whose tests reuse `aion/schedule/tests` for the store contract, #689 -- **no new external dep**; `log4cl` in `mnemosyne/tests`, whose #1046 tests put the log's setup back after capturing it -- **no new external dep**: `aion/log` already loads it; the test-support system `mnemosyne/test-template` needs `mnemosyne`, `dbi` and `cffi`, and reads the database handle of the transitive cl-sqlite, for SQLite's backup API; `mnemosyne/tests` uses it, #1047 -- **no new external dep**; `aion/dynamic` for `unblock-interrupts`, the first form of the thread `connect` opens a Postgres connection on, so a connect made while its caller has an interrupt deferred can still be stopped at its timeout (#541, #959 -- **no new external dep**)) | 4 core (+ `mnemosyne/sqlite`: `dbd-sqlite3`, `cffi` and the transitive `sqlite`/cl-sqlite = SQLite FFI; `mnemosyne/postgres`: `dbd-postgres` and the transitive `cl-postgres` = PG wire) |
| **elenchon** | coalton, alexandria | 2 |
| **praxeon** | coalton, alexandria, dexador, com.inuoe.jzon, ironclad, bordeaux-threads (+ `aion/log` → log4cl, `aion/interceptor` → none, `cons` → none; spinneret in `praxeon/web`, which declares no HTTP server (an app chooses one; `praxeon/elise` and `praxeon/web/tests` declare `hyperion/server-uv` since #373), which no longer uses sb-concurrency since #67; `aion/boundary`, `aion/log` for the log line when a corpus changes strategy, and `coalton` for its fusion module, in `praxeon/retrieval`, #316 -- **no new external dep**; `com.inuoe.jzon`, `ironclad` for the archive's SHA-256 names, `aion/dynamic` for the provider call's thread, `aion/log` (turned off at hook start) and `sb-posix` (Unix only) in `praxeon/claude-code`, and `fiveam`, `aion/fs` and `sb-posix` (Unix only) in its tests, #452 -- **no new external dep**; `aion/random` in core praxeon for a held turn's id, and `aion/test-threads` in its tests, #531 -- **no new external dep**, `aion/random` is ironclad, which praxeon already loads; `aion/http-client`, `aion/log`, `aion/oauth`, `com.inuoe.jzon` and `cl-base64` in `praxeon/mcp`, the MCP client, and `aion/test-http`, `aion/test-threads`, `aion/dynamic`, `aion/http-client`, `aion/oauth`, `aion/oauth/tests`, `aion/secret`, `aion/log` and `log4cl` (which `aion/log` already loads) in its tests, #527 -- **no new external dep**: `cl-base64` is already hermes' and `hyperion/update`'s, and encodes header values the MCP specification requires in base64; local MCP servers over stdio are started with `sb-ext:run-program`, and its tests run a server script with `sbcl --script`, #527 part 5 -- **no new dep**; `aion/windows` in `praxeon/mcp` on Windows only, `(:feature :win32 "aion/windows")`, for the job object each local MCP server runs in, and since #700 to start the server suspended inside that job with `aion/windows:spawn-in-job`, and in its tests, which signal `aion/windows:win32-error`, #599 -- **no new external dep**: `aion/windows` is this tree's and needs only `cffi`; `aion/http-client` in `praxeon/tests`, whose #719 tests signal `aion/http-client:http-error` to stand for a connection that was refused, #719 -- **no new external dep**: core praxeon already declares it for its provider calls; `aion/http-client`, `aion/log`, `com.inuoe.jzon` and `cl-base64` in the opt-in `praxeon/image`, the generate-image means, and `praxeon/image` in `praxeon/tests`, #758 -- **no new external dep**: `cl-base64` decodes the image the provider sends as base64, and is already `praxeon/mcp`'s; `aion/random` in `praxeon/image` for the multipart boundary of an image edit, #758 part three -- **no new dep**: core praxeon already loads it; `aion/http-client`, `aion/log`, `com.inuoe.jzon`, `quri` and `plump` in the opt-in `praxeon/web-page`, the read-web-page means, and `praxeon/web-page` and `aion/test-http` in `praxeon/tests`, #757 -- **no new external dep**: `plump` is already `hyperion/import`'s and `quri` hyperion's; core praxeon's new `praxeon/source` uses `aion/random`, which it already loads; `log4cl` in `praxeon/tests`, whose #807 test puts the log's setup back after capturing it -- **no new external dep**: `aion/log` already loads it; `aion/signature` and `cl-base64` in core praxeon, which signs, encodes and decodes a grant token for `praxeon/ceiling`, `aion/random` in `praxeon/web` for a session id and a stream ticket, `parenscript` in `praxeon/web` for the page's stream client, and `aion/signature` and `com.inuoe.jzon` in `praxeon/web/tests` and `aion/signature` in `praxeon/tests`, which mint grants, #67 -- **no new external dep**: `aion/signature` is this tree's Ed25519 module, which hyperion already loads for its updater, and `cl-base64` arrives with it; the new `praxeon/chat-ui`, the chat widget's parts that the page and the embed panel share, needs `hyperion`, `spinneret` and `parenscript`, `praxeon/web` depends on it, and `praxeon/web/tests` declares it and `hyperion/assets`, #67 -- **no new dep**; `quri` in `praxeon/tests`, whose #1034 test reads each provider's request URL with the parser `aion/http-client` sends it with -- **no new external dep**: `aion/http-client` and `praxeon/web-page` already load it; the opt-in `praxeon/trace`, OpenTelemetry spans from a turn's events, needs `aion/log`, `aion/random` for trace and span ids, `aion/dynamic` for `unblock-interrupts` in its exporter thread, `aion/http-client` for the POST to the collector, `com.inuoe.jzon` for the OTLP JSON, `quri` to percent-decode `OTEL_EXPORTER_OTLP_HEADERS` and `bordeaux-threads`, and its tests `aion/log`, `aion/test-http`, `com.inuoe.jzon`, `bordeaux-threads` and `fiveam`, #1225 -- **no new external dep**: every one of them is already loaded by core praxeon, `praxeon/web-page` or `praxeon/tests`; `coalton`, `aion/boundary`, `aion/sexp`, `com.inuoe.jzon` and `cl-ppcre` in the opt-in `praxeon/eval`, agent evaluations, `praxeon/eval` in the example `praxeon/examples/eval`, and `fiveam` in `praxeon/eval/tests`, #1224 -- **no new load**: `cl-ppcre` arrives with dexador, which praxeon already loads, and is now named directly; `hyperion/server-uv` in `praxeon/examples/ouranos-ide`, which it is served by, and in its tests, #1218; `aion/fs` in `praxeon/examples/ouranos-ide`, for `link-p`, and `file-attributes` to find a read-only file on Windows; its tests also use `make-temporary-directory`, `make-directory-link` and `delete-tree`, #1228 -- **no new external dep** -- **no new external dep**: it is this tree's and needs the libuv `scripts/build-libuv.lisp` builds; `aion/http-client` and `com.inuoe.jzon` in `praxeon/retrieval`, which asks llama-server's `/tokenize` for a model's tokens, and `aion/test-http` and `com.inuoe.jzon` in `praxeon/retrieval/tests`, #1457 -- **no new external dep**: core praxeon already loads all three; the opt-in `praxeon/tika`, Apache Tika server as a document parser, needs `praxeon/retrieval`, `aion/http-client`, `com.inuoe.jzon` and `plump` for Tika's XHTML, and `praxeon/retrieval/tests` declares it, #1457 -- **no new external dep**: `plump` is already `praxeon/web-page`'s and `hyperion/import`'s; `aion/http-client` in `praxeon/retrieval/tests`, whose test of the tokenizer's and Tika's redirects names `aion/http-client:stay-local-refused`, train 113's review -- **no new dep**: `praxeon/retrieval` already loads it; the opt-in `praxeon/mcp-server`, an MCP server over stdio that offers an agent's means as tools, needs `praxeon`, `aion/log` and `com.inuoe.jzon`, and its tests `praxeon/mcp` (the second reader of what the server writes), `aion/log`, `log4cl`, `com.inuoe.jzon` and `fiveam`, and run a child program with `sbcl --script`, #1536 -- **no new dep**: core praxeon already loads every one of them; `praxeon/mcp/test-schema`, the check of MCP messages against the protocol's published schemas that the tests of `praxeon/mcp` and `praxeon/mcp-server` use, needs `com.inuoe.jzon`, #1616 -- **no new dep**; the opt-in `praxeon/agent-backend`, agents whose loop runs in another process with the Claude Code CLI as the first backend, needs `praxeon`, `aion/log`, `aion/secret` and `com.inuoe.jzon`, and starts the CLI with `sb-ext:run-program`; for Codex and a local model it also needs `praxeon/mcp`, to run the tools of the app's MCP servers (#1546, #1626), and for a local model `aion/http-client`, for the server's health check, and its tests `aion/test-http`, #1546 -- **no new dep**; its tests use `aion/log`, `log4cl`, `com.inuoe.jzon`, `fiveam` and, on Unix, `sb-posix`, and run a stand-in for the CLI with `sbcl --script`, #1534 -- **no new dep**: core praxeon already loads every one of them; `aion/dynamic` in `praxeon/agent-backend`, for `unblock-interrupts` in the thread that reads codex app-server's output, #1546 -- **no new dep**: core praxeon already loads it; `aion/windows` in `praxeon/agent-backend` and its tests on Windows only, `(:feature :win32 "aion/windows")`, to start a session's CLI with `aion/windows:spawn-in-job`, #1683 -- **no new dep**: `praxeon/mcp` already loads it there; the opt-in `praxeon/persona`, persona definitions and their versions, needs `praxeon`, `coalton`, `aion/boundary`, `aion/random` for an authored persona's id, `ironclad` for the SHA-256 version, and `bordeaux-threads`, and its tests `fiveam`, #1547 -- **no new dep**: core praxeon already loads every one of them; the opt-in `praxeon/persona-db`, the database persona store, needs `praxeon/persona`, `mnemosyne` and `bordeaux-threads`, and its tests `mnemosyne/sqlite`, `mnemosyne/postgres` and `fiveam`, #1547 -- **no new dep**: `praxeon/memory-db` and `praxeon/results-db` already load the same; the opt-in `praxeon/assistant`, an assistant with personas served as a JSON API for an app's own chat panel, needs `praxeon`, `praxeon/web`, `praxeon/agent-backend`, `aion/dynamic` and `com.inuoe.jzon`, and its tests `hyperion`, `praxeon/persona`, to offer personas through `persona-choices`, and `fiveam`, #1544 -- **no new dep**; `aion/uv` in `praxeon/web/tests`, whose browser tests ask whether libuv loads before they start a browser on Linux and macOS, #1544 -- **no new dep**: `aion/cdp` already loads it there; `aion/log` in `praxeon/web`, which logs how a user's approval of a tool call was decided, and `aion/dynamic` in `praxeon/web/tests`, #1618 -- **no new dep**: core praxeon already loads both; `cl-ppcre` in `praxeon/tests`, whose #1459 test sweeps `praxeon/src` for requests sent without the offline check -- **no new load**: dexador already loads it; `praxeon/approval-link` (#1618), which `praxeon/mcp-server` and `praxeon/assistant` load, needs `alexandria`, `aion/dynamic`, `aion/log`, `aion/private-directory`, `aion/random`, `com.inuoe.jzon`, and the SBCL contribs `sb-bsd-sockets` and, on Unix, `sb-posix` -- **no new external dep**; the opt-in `praxeon/service`, the offline question-answering program, needs `praxeon`, `praxeon/retrieval`, `praxeon/tika`, `praxeon/models`, `aion/evp`, `aion/random/openssl`, `aion/log`, `mnemosyne/postgres`, `hyperion/server-uv`, `quri` and `com.inuoe.jzon`, and its tests `aion/test-http`, `usocket` and `fiveam`, #1517 -- **no new dep**: it does not load `hyperion` itself; the opt-in `praxeon/retrieval-http`, a corpus searched by a JSON request, which `praxeon/service` loads and an app gives to `praxeon/web`, needs `praxeon`, `praxeon/retrieval`, `mnemosyne`, `aion/log` and `com.inuoe.jzon`, and its tests `praxeon/web`, `hyperion`, `mnemosyne/sqlite`, `aion/signature`, `aion/test-threads` and `fiveam`, #1506 -- **no new dep**: `praxeon/retrieval` already loads all five; the opt-in `praxeon/persona-ui` needs `praxeon/persona`, `hyperion`, `hyperion/kit`, `spinneret` and `bordeaux-threads`, and its tests `plump`, `quri` and `fiveam`, #1547 -- **no new dep**) | ~6 core |
| **hyperion** | coalton, alexandria, bordeaux-threads, clack, spinneret, parenscript, quri, com.inuoe.jzon, 3bmd, 3bmd-ext-code-blocks (no HTTP server: an app declares `hyperion/server-uv`, or a Clack handler, itself; the examples and the suites that serve requests declare `hyperion/server-uv` since #373) (+ `aion/oidc`, `hyperion/forwarding` (no dependencies), `aion/secret` and `aion/log` in the opt-in `hyperion/oidc`, #1505 -- **no new external dep**; `aion/random` → **ironclad** for session ids (pre-publication issue 95); **`hyperion/server-uv/tls` (opt-in, #125) needs `hyperion/server-uv`, `aion/tls`, `aion/secret`, `aion/log`, `aion/uv`, `aion/uv/net` and `ironclad`, all already in the tree, and its tests add `aion/fs`, `hyperion/test-ports`, `fiveam`, `aion/tls/tests` for the CRL encoder its client-certificate test uses (#1452), and `aion/uv` itself, for the `make-loop` one test wraps to make START fail (#125's review) -- no new external dep**; `hyperion/update` uses `aion/private-directory`, #1618 -- **no new external dep**; `aion/log` → log4cl; plump in `/import`, clingon in `/cli`; `aion/dynamic` in core so the request context and request id cross into a thread the request spawns (#158 -- **no new external dep**); `aion/oauth` and `aion/log` in the opt-in `/oauth`, the routes an app mounts for its users' OAuth sign-ins (#527 -- **no new external dep**); `aion/tz` in the opt-in `/calendar`, for today's date in a zone (#489 -- **no new external dep**); `mnemosyne` + `aion/log` in the aux `/db-connection`, a middleware that lends each request a connection from a mnemosyne pool (#325 -- **no new external dep**; mnemosyne's pool uses `sb-thread` and the `cffi` it already declares); `aion/log` in the aux `/session-db` too, to log a session store operation retried after Postgres ended its connection (#636 -- **no new external dep**; it already arrived through `mnemosyne`); `aion/random` declared by the aux `/auth-db` for its email and password-reset tokens (#690 -- **no new external dep**; hyperion core already loads it for session ids); `aion/platform` in `/desktop` for the one resolver that answers where the running executable lives (pre-publication issue 335 -- **no new external dep**, and it REPLACES a second copy of that walk rather than adding one); `aion/signature` + `aion/platform` + `aion/http-client` + `cl-base64` in the opt-in `hyperion/update` (pre-publication issue 76; dexador was dropped from that line in pre-publication issue 332 once pre-publication issue 223 moved the binary-body contract into `aion/http-client` — it arrives through the shared client now, declared where it is used) -- **no new external dep**, every one already in the tree; `cl-base64` because a detached `.sig` is base64 TEXT, which is the same reason `aion/signature` carries it; `hyperion/sidecar` for dev sidecars, which core `hyperion` and `hyperion/desktop` now depend on, with `aion/log`, `aion/secret` and, on Windows only, `aion/windows` for the job object each sidecar runs in, and `hyperion/test-ports`, `log4cl` and `hyperion/server-uv` (`clack-handler-hunchentoot` until #373) in its tests, #700 -- **no new external dep**: `aion/windows` needs only `cffi`; `hyperion/test-ports` in `hyperion/server-uv/tests` too, for the deadline its test clients put on a request (#456 -- **no new external dep**); **`hyperion/kit` (opt-in, #981) needs hyperion, `hyperion/list` (for the list toolbar), spinneret and parenscript (its scripts are Parenscript, compiled through `hyperion/output`), and its tests add `plump`, `fiveam` and `com.inuoe.jzon` (to read the appearance picker's `HX-Trigger` header back as JSON); `hyperion/assets/tests` adds `hyperion/kit`, `hyperion/list` and `spinneret` to run the kit's components in its headless browser** -- **no new external dep**; **`hyperion/list` (opt-in, #488) needs only hyperion and spinneret, and `hyperion/list-db` adds `mnemosyne`**, which is to hyperion's left in the DAG -- **no new external dep**; `aion/windows`, on Windows only, declared by `/desktop` itself for `shell-open`, the ShellExecuteW call the `:browser` shell opens its URL with instead of `cmd /c start` (#851 -- **no new external dep**; it already arrived through `hyperion/sidecar`); `aion/test-http` in `hyperion/view/tests`, for the pages a real window started with `--dialogs` loads on CI (#986 -- **no new external dep**: it needs `usocket` and `bordeaux-threads`, which hyperion already loads); **`hyperion/notifications` (opt-in, #792) needs `hyperion`, `spinneret`, `bordeaux-threads`, `aion/clock` and `aion/log`, and `hyperion/notifications-db` adds `mnemosyne`**, which is to hyperion's left in the DAG; neither depends on hermes, a satellite, so email is the app's own function; `hyperion/notifications/tests` also depends on `aion/schedule`, to run the prune job the way the docs define it -- **no new external dep**; `clack-socket` in `/clack-handler-uv`, the protocol of the `:clack.io` socket it supplies, and `websocket-driver-server` in `hyperion/clack-handler-uv/tests` only, which runs websocket-driver on that socket (#376 -- two new external deps, one of them test-only; `hyperion/server-uv/websocket`, hyperion's own WebSockets, needs nothing outside the tree: its frame parser and handshake are `aion/websocket`, which moved to aion in #1028); **`hyperion/htmx-ws` (opt-in, #1551) needs `hyperion`, `hyperion/server-uv/websocket`, `aion/websocket`, `com.inuoe.jzon`, `aion/log`, `aion/dynamic` and `bordeaux-threads`, and its tests add `hyperion/server-uv`, `hyperion/server-uv/websocket/tests` for that suite's WebSocket client, `fiveam` and `sb-bsd-sockets`; `hyperion/assets/tests` adds `hyperion/htmx-ws` for its WebSocket extension page** -- **no new external dep**) | ~11 (+ `sb-bsd-sockets`, an SBCL **contrib**, for the pre-publication issue 238 port preflight — previously reaching core only transitively via clack/usocket and now declared) |
| **hermes** (satellite) | dexador, com.inuoe.jzon, cl-base64, ironclad (+ `aion/log` → log4cl **and coalton**; `hermes/payments` adds coalton for the event vocabulary, plus `aion/secret/types` for opaque credentials (pre-publication issue 209); `hermes/payments/tests` names `aion/log`, which core `hermes/payments` already loads, because the #734 test captures a warning — NO new external dep either way; core `hermes` now depends on `aion/secret` too, for the Telegram bot token, and `hermes/tests` on `aion/test-http` for a local Bot API server, #778 -- **no new external dep**: `aion/secret` has none, and `aion/test-http` needs `usocket` and `bordeaux-threads`, which dexador already loads; core `hermes` also depends on `aion/random`, for the Facebook connect flow's state, #822 -- again no new external dep: it needs only `ironclad` and `bordeaux-threads`, already loaded; core `hermes` also depends on `aion/retry`, so `transience` and `retry-after` can answer for its own failures and an app can ask what is worth sending again, #79 step two -- **no new external dep**: `aion/retry` needs only `aion/log` and `aion/dynamic`, and hermes never calls its blocking `with-retry`; core `hermes` declares `quri` since #1077, to read a Twilio `api-base` with the parser dexador parses the request URL with, so the check and the request agree about the host -- **no new external dep**: dexador already loads it) | 4 |
| **hades** (satellite) | none external. `hades/credentials` (#357) uses `aion/secret`, `aion/windows` and `cffi` on Windows for Credential Manager, `aion/darwin` and `cffi` on macOS for the Keychain, and `aion/libsecret` and `cffi` on Linux for the Secret Service. `hades/open` (#820) uses `aion/dynamic` for `unblock-interrupts` in its reaper threads (#896). `hades/single-instance` (#305) uses `aion/windows` and `cffi` on Windows, for CreateFileW, and `sb-posix`, an SBCL contrib, on Unix, for fcntl. `hades/notify` (#819) uses `aion/windows` and `cffi` on Windows, for MessageBoxW and ProcessIdToSessionId; it runs `osascript`, `zenity` and `kdialog` as programs and links none of them. `hades/open` (#820) uses `aion/windows` on Windows, for ShellExecuteW and the Windows directory, and runs `explorer.exe`, `open`, `dbus-send` and `xdg-open` as programs. `hades/program` (#820), which both use to find a program on PATH, uses `sb-posix` on Unix. All were already in the tree | 0 |
| **dokimasia** (satellite) | none external beyond what the tree already carries. `dokimasia/core` (#1028) needs `coalton`, for the typed verdict of a row. `dokimasia` needs `dokimasia/core`, `aion/cdp` (the browser driver), `aion/boundary`, `aion/sexp` (row files), `aion/csv` (row files), `aion/secret` (users' passwords), `aion/log`, `com.inuoe.jzon` (report.json and JavaScript literals) and `fiveam`, because each case and row of a run is a FiveAM test. Its tests add `aion/dynamic`, for `unblock-interrupts` in the test app's threads, the SBCL contrib `sb-bsd-sockets` for that app's listener, and `ironclad`, to hash the axe-core compiled into the image and compare it with `dokimasia/vendor/ASSETS.pin` -- **no new external dep**: ironclad is already loaded by `aion/random`. The `:audit` step's axe-core is a vendored file, not an ASDF dependency; see "Vendored browser assets" below. The aux system `dokimasia/mnemosyne` (#1028) needs `dokimasia` and `mnemosyne`, for probes that read the app's database, and its tests use `fiveam` and a SQLite file through mnemosyne -- **no new external dep**; it reaches right of where dokimasia attaches, as the 2026-11-17 ruling allows an aux system to. The aux system `dokimasia/hyperion` (#1028) needs `dokimasia`, `aion/cdp`, `aion/fs` (the scratch database's directory), `hyperion` (the server and the session store), `hyperion/test-ports` (a free port) and `mnemosyne` (the scratch SQLite database); its tests add `dokimasia/mnemosyne`, `aion/fs`, `hyperion/assets` (the vendored htmx), `com.inuoe.jzon`, `fiveam` and `hyperion/server-uv`, the server the test app runs on (#373; it declared `clack-handler-hunchentoot` before) -- **no new external dep**. The worked example `dokimasia/examples/active-search` (#1028, step 4) needs `dokimasia`, `dokimasia/hyperion`, `dokimasia/mnemosyne` (the stored-data probes, #1282), and `hyperion/examples/active-search` and `hyperion/examples/active-search-db`, the apps it tests; its tests add `aion/cdp`, `aion/fs`, `hyperion/examples/active-search-db` and `mnemosyne` (the CSRF test builds the app on a SQLite file of its own), `com.inuoe.jzon` and `fiveam` -- **no new external dep**. `dokimasia/examples/persona-editor` (#1547) needs `dokimasia`, `dokimasia/hyperion` and `praxeon/examples/persona-editor`, the app it tests, and its tests `aion/cdp`, `aion/fs` and `fiveam` -- **no new external dep** | 0 |

The web framework and the data layer carry the surface; everything else is lean by construction.

**`aion/secret` is deliberately the counter-example to the paragraph below.** It is the second
system in the tree (after `aion/csv`) declared `:depends-on ()`, and for the same reason: `cons`
consumes it, and `cons`'s core stays Coalton-free and trivial to install. Credentials are held
opaquely by `mnemosyne` (the DB password), `hermes/payments` (API key + webhook secret) and
`cons` (the `db-repl` password) — three frameworks, one mechanism, zero new external libraries.
The Coalton half lives in the separate `aion/secret/types`, which only the frameworks that
already compile Coalton ever load.

**One consequence worth stating plainly:** `aion/log` now depends on **coalton**, because its
Level/Layout/Event core is Coalton (see [`../aion/docs/coalton-story.md`](../aion/docs/coalton-story.md)).
Five of the seven already depended on Coalton directly; **hermes did not**, and it consumes
`aion/log`, so the satellite leaf-lib now pulls Coalton transitively. No new *external*
library — Coalton was already in the tree — only a first-load compile cost if hermes is ever
built alone.

That is early arrival rather than unwanted weight: **hermes's own abstractions are headed for
Coalton types too** (the neutral delivery protocol and the payments core are exactly the
"untyped external vocabulary at a boundary" the thesis describes — provider status strings,
webhook event kinds, currency and amount). Every framework in the tree will depend on Coalton
directly in the end; hermes simply gets there through its logger first.

## Watch list — conscious-minimum opportunities

1. **Server backend (done, #373).** `woo` and `hunchentoot` sat behind hyperion's neutral
   server protocol as two libraries for one role. The tree now serves on its own
   `hyperion/server-uv` and declares neither; an app that wants one adds its Clack handler
   system itself.
2. **`bordeaux-threads` vs SBCL-native.** hyperion uses `bordeaux-threads` (a portability
   layer) while `aion/pool` uses `sb-concurrency` directly (praxeon/web did too, until #67). We're **SBCL-exclusive**, so the
   portability layer is arguably droppable — standardizing on `sb-thread`/`sb-concurrency`
   would remove one external dep. **Candidate to prune.**
3. **Markdown pair.** `3bmd` + `3bmd-ext-code-blocks` are core-hyperion today; if markdown
   isn't universally needed, moving `hyperion/markdown` to an aux system keeps the core
   lighter (as `hyperion/import`/`plump` already does).
4. **`plump`** is already isolated to the `hyperion/import` aux system — good; the pattern to
   keep for optional capabilities.
5. **`clingon` collapses to one place** once `hyperion/cli` is retired (ADR-0007).
6. **JSON is already singular** (`com.inuoe.jzon`) — keep it that way; reject any second JSON lib.
7. **mnemosyne data layer (landed).** **CL-DBI** + `dbd-postgres` (PG **wire** via
   `cl-postgres`, no libpq) + `dbd-sqlite3` (local dev). The neutral protocol holds — the
   drivers sit behind `mnemosyne/backend` (typed) + `mnemosyne/conn` (IO), no driver shape
   leaks above it. Note SQLite pulls a **system C lib** (`libsqlite3`, via `cl-sqlite`'s FFI);
   Postgres is pure-wire (zero C). Keep it at these two drivers + XTDB-2-over-PG-wire; reject a
   third SQL client.

## On Coalton

`coalton` is counted above for completeness but is treated as **the language**, not a
dependency to minimize — it's the typed core the whole ecosystem is built on, deliberately
SBCL-optimized. The minimization goal targets the *other* libraries.

## Versions (pinned) — snapshot 2026-07-22

Environment:

- **SBCL** `2.6.11`, as `SBCL_VERSION` in `scripts/versions.env` and `version` in `sbcl.pin` name it (#1405)
- **Quicklisp dist** `2026-01-01` — **the reproducibility anchor**: pinning this one line
  reproduces every version below. All deps (incl. Coalton) currently resolve from Quicklisp,
  *not* the `~/common-lisp` Coalton checkout the old setup scripts cloned.
- ⚠️ **Ultralisp dist** `20250820215500` is **also enabled** — a *rolling* dist (not
  reproducible), and the source of the past `fset`/`named-readtables` fork-shadowing breakage.
  Recommend **disabling it (or pinning)** so Quicklisp `2026-01-01` is the single source.

| Dep | Pinned release (Quicklisp) | Version |
|---|---|---|
| `coalton` | `coalton-20260101-git` | 0.0.1 |
| `alexandria` | `alexandria-20241012-git` | 1.0.1 |
| `bordeaux-threads` | `bordeaux-threads-v0.9.4` | 0.9.4 |
| `clack` | `clack-20250622-git` | 2.1.0 |
| `clingon` | `clingon-20260101-git` | 0.5.0 |
| `dbi` / `dbd-postgres` / `dbd-sqlite3` | `cl-dbi-20260101-git` | 0.11.1 |
| `cl-postgres` (PG wire; transitive) | `postmodern-20260101-git` | 1.33.11 |
| `sqlite` (cl-sqlite; transitive) | `cl-sqlite-20190813-git` | 0.2.1 |
| `com.inuoe.jzon` | `jzon-v1.1.4` | 1.1.4 |
| `dexador` | `dexador-20260101-git` | 0.9.15 |
| `fiveam` | `fiveam-20241012-git` | 1.4.3 |
| `hunchentoot` | `hunchentoot-v1.3.1` | 1.3.1 |
| `parenscript` | `parenscript-20250622-git` | — |
| `plump` | `plump-20260101-git` | 2.0.0 |
| `quri` | `quri-20260101-git` | 0.7.0 |
| `spinneret` | `spinneret-20260101-git` | 3.0 |
| `woo` | `woo-20241012-git` | 0.12.0 |
| `3bmd` / `3bmd-ext-code-blocks` | `3bmd-20250622-git` | — |

`sb-concurrency` ships with SBCL `2.6.5`.

**Reproducibility (hardening).** The pin today *is* the Quicklisp dist date above. The plan
(see [`../ECOSYSTEM.md`](../ECOSYSTEM.md)) is to lock it explicitly — a Quicklisp dist pin in
bootstrap/setup, or move to **ocicl** with a committed lockfile — and to pin **Coalton** to a
known-good release given the Ultralisp history.

## hermes (the satellite leaf lib — outside the core DAG)

Added 2026-07-26. hermes (external integrations: email + SMS delivery/receive) is a leaf that
depends only leftward + external — never on hyperion/mnemosyne/praxeon. Its external surface:

| Dep | Role | Note |
|---|---|---|
| `dexador` | HTTP client | **Shared** — already praxeon's; the one outbound effect. |
| `com.inuoe.jzon` | JSON | **Shared** — the one JSON lib across the tree. |
| `cl-base64` | Base64 | **New.** Twilio Basic auth + inbound-signature encoding. **Also `aion/signature` (pre-publication issue 208)**, which moves it LEFTMOST: keys travel as text in CI secrets and manifests, and one canonical encoding beats each consumer choosing. Already loaded wherever ironclad is, so this widens where it is used rather than what is pulled in. |
| `ironclad` | crypto (HMAC-SHA1) | **New.** Verifies the inbound `X-Twilio-Signature`. |
| `aion/log` (→ `log4cl`) | logging facade | Framework logging across the tree: hyperion (request id + one line per request), mnemosyne (SQL/migrations at :debug), praxeon (LLM metadata at :debug), hermes (send attempts/failures). One shared facade so an app configures logging once — see [`logging.md`](logging.md). |

So hermes adds **two** genuinely new external libs (`cl-base64`, `ironclad`) plus the
`aion/log`→`log4cl` chain. The headline counts above include it.

## Vendored browser assets (not ASDF dependencies)

Added 2026-08-05 (pre-publication issue 123). A third category, listed here because it is a dependency surface
even though nothing in the `.asd` files mentions it and `scripts/check-deps.lisp` cannot
see it.

Before this, every example and `praxeon/src/web.lisp` fetched htmx, Alpine and Bulma from
unpkg/jsdelivr **at run time**. That is a runtime dependency on a third party, pinned by URL
only — and it made the Coalton REPL *desktop app*, which we ship as an installer, render
nothing without internet. The bytes now live in `hyperion/assets/vendor/` and are compiled
**into the image** by the opt-in `hyperion/assets` system.

| Asset | Version | Size | Licence | sha256 | From |
|---|---|---|---|---|---|
| htmx | 2.0.11 | 51K | Zero-Clause BSD | `d6fdc75f204e6bdefa99b69bf1e6d4ac69b8a364f77929f45c13476b4000f717` | `dist/htmx.min.js` of npm `htmx.org@2.0.11` |
| Alpine.js | 3.17.4 | 55K | MIT | `232519394c6c8fdba6f362b1d9da16106db513cdbf899011f00daab4051df31c` | `dist/cdn.min.js` of npm `alpinejs@3.17.4` |
| Bulma | 1.0.4 | 678K | MIT | `67fa26df1ca9e95d8f2adc7c04fa1b15fa3d24257470ebc10cc68b9aab914bee` | the jsdelivr URL in `ASSETS.pin` (not re-checked in #717) |
| htmx SSE extension | 2.2.4 | 3K | Zero-Clause BSD | `98a46496de0c3605fbffdce9167ba427bdd9553184f83f149c261891a92c0136` | `dist/sse.min.js` of npm `htmx-ext-sse@2.2.4` |
| htmx WebSocket extension | 2.0.4 | 5K | Zero-Clause BSD | `896afc2936ded7a56373edf16ce75b0fe9bf49c03d1f55aee9baa94cb87c8d3e` | `dist/ws.min.js` of npm `htmx-ext-ws@2.0.4` |

htmx and Alpine.js moved from 1.9.12 and 3.14.1 on 2026-10-16 (#717), on the maintainer's
decision to keep both current. Each file was taken from its npm package tarball after the
tarball matched the sha512 `integrity` value the npm registry publishes for that version, and
is byte-identical to the unpkg URL recorded in `ASSETS.pin`. What htmx 2 changes for an app is
in the `CHANGELOG.md` entry for #717.

htmx's SSE extension was added on 2026-12-16 (#1479), so that a page can follow a
`hyperion/sse` stream with attributes alone. It was taken from its npm package tarball the same
way, after the tarball matched the registry's sha512 for 2.2.4. The package requires
`htmx.org` ^2.0.2. htmx 4 has SSE built in, so a move to htmx 4 removes it.

htmx's WebSocket extension was added on 2026-12-19 (#1551), so that a page can receive HTML from
a `hyperion/htmx-ws` socket and send a form over it with attributes alone. It was taken from its
npm package tarball the same way, after the tarball matched the registry's sha512 for 2.0.4, and
is byte-identical to the unpkg URL in `ASSETS.pin`. The package requires `htmx.org` ^2.0.2. A
move to htmx 4, which changes how extensions are written, revisits it.

- **Pinned by version + sha256** in [`hyperion/assets/vendor/ASSETS.pin`](../hyperion/assets/vendor/ASSETS.pin),
  same doctrine as `libuv.pin`. `scripts/check-assets.lisp` proves the files on disk still
  match; the `hyperion/assets` suite proves the bytes *in the image* do.
- **Embedded, not shipped beside the binary.** ADR-0013 established that
  `asdf:system-source-directory` resolves to the build machine's path in a dumped image. A
  native library must therefore be copied next to the executable; a small text asset can
  simply be a literal in the fasl, and then there is no path to get wrong.
- **Opt-in**, so an app shipping its own CSS pays nothing.
- **Bulma is 1.0.4, not the 0.9.4 the examples used**, and the reason is theming rather
  than currency: 0.9.4 has zero CSS custom properties, so recolouring it requires dart-sass
  (Node). 1.x exposes 1412, so `hyperion/assets:theme` generates a palette as plain text
  with no build step. Verified non-breaking: all 49 Bulma classes used in this tree exist
  in 1.0.4.
- **No new ASDF dependency.** `ironclad` appears against `hyperion/assets/tests` above only
  because the suite hashes the embedded bytes; the shipped system uses no crypto.

### axe-core, in dokimasia

Added 2026-11-17 (#1028, dokimasia ADR-0001), with the maintainer's approval to include it
unmodified with its licence. dokimasia's `:audit` step injects it into the page under test.

| Asset | Version | Size | Licence | sha256 | From |
|---|---|---|---|---|---|
| axe-core | 4.14.0 | 637K | **MPL-2.0**; bundled code under MIT | `20c09fe157a8a34a30e241aaa1fcdade657734f08ab379ecfbeb7d45cc46e878` | `axe.min.js` of npm `axe-core@4.14.0` |

- The file is upstream's release file byte-for-byte, with no edits and no minification of
  ours. It was taken from the npm package tarball after the tarball matched the sha512
  `integrity` the npm registry publishes for 4.14.0, and its sha256 matches the one upstream
  records for 4.14.0 in the package's own `sri-history.json`.
- Its licence is beside it as `dokimasia/vendor/axe.LICENSE` (MPL-2.0), and the MIT notices of
  the code it bundles as `dokimasia/vendor/axe.LICENSE-3RD-PARTY.txt`, both copied unchanged
  from the package. MPL-2.0 applies file by file: the file is distributed unmodified, with its
  licence, and dokimasia's own code is not under it.
- **Pinned by version + sha256** in [`dokimasia/vendor/ASSETS.pin`](../dokimasia/vendor/ASSETS.pin).
  `scripts/check-pins.lisp` fails when the file does not hash to the pin, and dokimasia's
  tests fail when the text compiled into the image does not.
- **4.14.0, not 4.14.1.** 4.14.1 was published on 2026-11-16, one day before this; the hub kept
  4.14.0 so a bad publish has time to be found. `upstream.sexp` holds it until 2026-12-01.
- **Embedded** in the fasl of `dokimasia`, like `hyperion/assets`, so a run reads nothing from
  the source tree and a dumped image carries it.

## Build-time npm packages of the Ouranos IDE example's editor (not ASDF dependencies)

Added 2026-11-14 (#1218). The code editor window of `praxeon/examples/ouranos-ide` uses
CodeMirror 6. Its source is `praxeon/examples/ouranos-ide/editor/src/editor.js`, and
`editor/build.sh` runs `npm ci` and esbuild in that directory to produce one minified bundle,
`editor/ouranos-editor.min.js`, which is committed. The IDE serves the committed file, so
running the IDE, its tests and CI need no Node; Node and npm are needed only by whoever runs
`build.sh` to change the bundle. `node_modules/` is gitignored and nothing is installed
globally. Versions are exact in `editor/package.json` and locked in `editor/package-lock.json`.

Bundle: 306768 bytes, sha256
`2ffada5b106ab250b40f9795d3200912b07a02cd135dfbb9be79d8a68e34a001`, recorded in
`editor/ouranos-editor.min.js.sha256`. The IDE test suite fails when the committed bundle's
sha256 differs from that file. `build.sh` produces the same bytes on each run and prints the
sha256. The licence texts of the bundled packages are in `editor/THIRD-PARTY-LICENSES.txt`.

| Package | Version | Licence | In the bundle |
|---|---|---|---|
| `@codemirror/commands` | 6.11.1 | MIT | yes (direct) |
| `@codemirror/language` | 6.13.1 | MIT | yes (direct) |
| `@codemirror/legacy-modes` | 6.5.5 | MIT | yes (direct; only the Common Lisp mode) |
| `@codemirror/state` | 6.7.6 | MIT | yes (direct) |
| `@codemirror/view` | 6.43.15 | MIT | yes (direct) |
| `@codemirror/streamparser` | 6.0.0 | MIT | yes (indirect) |
| `@lezer/common` | 1.5.5 | MIT | yes (indirect) |
| `@lezer/highlight` | 1.2.5 | MIT | yes (indirect) |
| `@lezer/lr` | 1.4.12 | MIT | yes (indirect) |
| `@marijn/find-cluster-break` | 1.0.4 | MIT | yes (indirect) |
| `crelt` | 1.0.7 | MIT | yes (indirect) |
| `style-mod` | 4.1.4 | MIT | yes (indirect) |
| `w3c-keyname` | 2.2.8 | MIT | yes (indirect) |
| `esbuild` | 0.28.2 | MIT | no (build tool; its `@esbuild/*` platform binary is MIT too) |

## Regenerating

Hand-verified snapshot: the dependency graph from the `.asd` files, versions from `ql-dist`
(release prefix + ASDF `component-version`). This should become **`cons deps`** (list /
quantify / diff / pin the dependency surface) so it stays current automatically.
