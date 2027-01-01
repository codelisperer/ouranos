# Hyperion — User Guide

> **Pre-alpha (0.0.0).** Grows with the framework. Plan: the
> [Roadmap board](https://github.com/orgs/codelisperer/projects/1) (`label:pkg:hyperion`);
> design narrative: [`../../docs/wiki/Framework-Hyperion.md`](../../docs/wiki/Framework-Hyperion.md);
> open questions: `docs/hyperion-vision.md`; decisions: `docs/adr/`; design notes:
> `docs/i18n-design.md`, `docs/dynamic-resources.md`, `docs/middleware-security.md`.

## Prerequisites

- **SBCL** + **Quicklisp** + **Coalton** — the last a *pinned git checkout*, not a
  Quicklisp system; `scripts/setup.sh` installs all three (see `coalton.pin`). (Hyperion's
  typed core is written in Coalton; pinning a checkout is a later hardening item).
- **libuv, for the server.** Hyperion itself declares no HTTP server. The server an app
  normally declares is `hyperion/server-uv`, which needs the libuv the tree builds
  (`scripts/build-libuv.lisp`; `scripts/setup.sh` runs it). No framework system in the tree
  declares Woo or Hunchentoot since #373; an app that wants one of them adds it itself, as
  described in [Choosing a server](#choosing-a-server). An app that chooses
  `clack-handler-woo` needs **`libev`** (macOS `brew install libev`, Debian/Ubuntu
  `sudo apt-get install libev-dev`) and cannot be shipped as a desktop bundle without
  carrying it; `clack-handler-hunchentoot` is pure CL.
- **No HTTPS from Hunchentoot.** The tree builds Hunchentoot without its SSL support
  (`:hunchentoot-no-ssl`, set at the top of `hyperion.asd` and `praxeon.asd`) on every
  platform: on Windows since #249, because Windows ships no OpenSSL and a desktop bundle that
  loaded it quit at startup, and on Linux and macOS since #337. An app that adds Hunchentoot
  gets this only when `hyperion.asd` is read before `hunchentoot.asd`, so list `hyperion`
  before `clack-handler-hunchentoot` in its `:depends-on`. Outbound HTTPS is unaffected.
  `hyperion/server-uv` serves HTTPS itself, with the mbedTLS this tree builds and carries:
  load `hyperion/server-uv/tls` and pass a certificate set to `hyperion/server-uv:start` as
  `:tls` (#125). Postgres over TLS on Windows and macOS is #258.

## Getting started

Hyperion is one of six core frameworks in the [Ouranos monorepo](../../README.md) —
plus `hermes`, a satellite leaf-lib for external integrations (email/SMS, later
payments) — and you build the whole tree, not this directory alone.

```sh
git clone https://github.com/codelisperer/ouranos.git
cd ouranos
sbcl --dynamic-space-size 4096 --script bootstrap.lisp   # → bin/cons
```

`bootstrap.lisp` points ASDF at the whole tree and writes a source-registry drop-in,
so every REPL can find the frameworks with no symlinking. From any SBCL REPL:

```lisp
(ql:quickload :hyperion)    ; first load compiles Coalton (~minutes; cached after)
(hyperion:version)          ; => "0.0.0"
```

`bin/cons build | test | serve | run` is the intended one-command interface (in
progress; today `cons` implements `init` / `setup` / `conform` / `env` / `db-repl` / `db-url` / `template check` / `version`).

## What's here now

A working web core (much of it extracted from `../praxeon/src/web.lisp`).
Package-per-module:

| Module | What |
|---|---|
| `hyperion/server` | the HTTP backend behind a neutral protocol — **your app declares the server** (normally `hyperion/server-uv`; a Clack handler such as `clack-handler-hunchentoot` or `clack-handler-woo` if it wants one, see [Choosing a server](#choosing-a-server)); `default-server` picks from what is loaded, the native `hyperion/server-uv` first when libuv itself loads (#710), `HYPERION_SERVER` overrides, and no backend at all is a clear error rather than a guess — plus `start`/`stop`. |
| `hyperion/clack-handler-uv` | hyperion's own server as a **Clack handler**: load it, then `(clack:clackup app :server :uv)` runs any Clack app on `hyperion/server-uv`, not only hyperion's (#373, ADR-0020). It passes Clack's own handler cases. `:workers` (or Woo's `:worker-num`) sets the worker pool, 16 by default; a streamed response holds one worker while it is open. `hyperion/server:start` does not go through it: it calls `:uv` directly. |
| `hyperion/http` | request/response utilities over the raw Clack env: body, form/query params, cookies, headers, JSON. |
| `hyperion/session` | cookie-based **HTTP sessions**: a `store` protocol + in-memory backend, `wrap-session` middleware (owns the `Set-Cookie` so an app cannot drop it), `rotate-session` for the privilege boundary, a thread-safe per-session key/value bag, and **REPL/dev management** (list/inspect/reset/kill). |
| `hyperion/channel` | a **broadcast channel** (fan-out): an append-only log many readers consume by cursor, non-destructively — `publish`, `since` (stateless, for pollers), `subscribe`/`poll` (in-process). Transport-agnostic — the substrate for live updates (polling now, WebSockets/SSE later). |
| `hyperion/dev` | the **hot-reload loop** (`watch`/`reload!`/`mark-reloaded`/`unwatch` + a compile-error browser overlay). |
| `hyperion/output` | one knob for output formatting — dev **pretty**, prod **compact** — for HTML *and* JS. |
| `hyperion/htmx` (Coalton) + `hyperion/html` | typed HTMX vocabulary (`Swap`/`Verb`/`Trigger`/`Target`/`Duration`) + a CL render bridge and a generic OOB combinator. |
| `hyperion/js` | Parenscript helpers (no Node): the hot-reload poller + generic, selector-parametrized interaction helpers. |
| `hyperion/i18n` | locale dictionaries (per-locale JSON), flat `:section/key` lookup, `{named}` interpolation, `resolve-locale` + a cookie language switch, and **per-locale text direction** (RTL) for the page shell and switcher. |
| `hyperion/static` | static file serving (content-type by extension, `..`-traversal-guarded, cross-platform) with **HTTP caching** — `ETag`/`Last-Modified`/`Cache-Control` and `304` on conditional requests. |
| `hyperion/markdown` | Markdown → HTML, **safe by default** (raw HTML in the source is escaped). Tables and nested lists work as on GitHub. |

**Planned** (see the [board](https://github.com/orgs/codelisperer/projects/1),
`label:pkg:hyperion`): a routing helper, the CSS DSL, a generic
component library, **auth** + security middleware (HTTP sessions now shipped — see
`hyperion/session` above, and the fan-out primitive next), dynamic-resource
hot-reload, and the desktop story.

## Choosing a server

Hyperion declares no HTTP server: the application names one in its own `:depends-on`, and
`hyperion/server` uses what is loaded. `cons init` writes `hyperion/server-uv`, the native
server, and that is the default. No system in this tree declares Woo or Hunchentoot (#373),
so an app that wants either adds it itself.

To run on Hunchentoot or Woo instead:

1. Add the **Clack handler system** to the app's `:depends-on`: `clack-handler-hunchentoot`
   or `clack-handler-woo`. Not the bare `hunchentoot` or `woo`: Clack finds a server through
   the package `clack.handler.<name>`, which only the handler system defines. List `hyperion`
   before `clack-handler-hunchentoot`, so that Hunchentoot is built without SSL (see
   Prerequisites).

   ```lisp
   (defsystem "myapp"
     :depends-on ("hyperion" "clack-handler-hunchentoot")
     ...)
   ```

   The app may keep `hyperion/server-uv` as well, or drop it. Dropping it means the image
   does not need libuv.

2. Select it, with either of:
   - `:server :hunchentoot` (or `:woo`) to `hyperion/server:start`,
     `hyperion/server:serve-forever` or `hyperion/dev:serve`;
   - the environment variable `HYPERION_SERVER=hunchentoot` (or `woo`), which
     `hyperion/server:default-server` reads whenever no `:server` is passed.

**When more than one is loaded**, `default-server` takes the first loaded one in this order:
`:uv`, then `:woo`, then `:hunchentoot` (`hyperion/server::+backends+`). `:uv` is skipped
when `hyperion/server-uv` is loaded but libuv itself does not load; the second value
`default-server` returns is then `:libuv-unavailable`, and the third is libuv's error
message. So an app that declares both `hyperion/server-uv` and `clack-handler-hunchentoot`
runs on `:uv` unless it selects `:hunchentoot`.

**When the requested one is not loaded**, the result depends on how it was requested:

- `HYPERION_SERVER` naming `uv`, `woo` or `hunchentoot` when that system is not loaded:
  `default-server` signals `hyperion/server:no-server-backend`, whose message names the
  backend and the systems to add. It does not fall back to another loaded server.
- `HYPERION_SERVER` naming a backend hyperion does not know: the name is passed to Clack
  unchanged, and Clack refuses it if it has no such handler.
- Nothing requested and nothing loaded: `no-server-backend`.
- `:server` passed to `start` directly is not checked against what is loaded. Clack then
  looks for `clack.handler.<name>`, and when that package is absent it loads the system of
  that name itself through Quicklisp or ASDF, or signals that the handler is unknown. Do not
  rely on that loading: declare the handler, so that a build or a desktop bundle contains it.

The backends differ in a few places worth knowing:

- `:workers` is honoured by `:uv` and by Woo. Hunchentoot runs a thread per connection and
  ignores it, with a warning.
- A streamed response that fails part way is truncated by `:uv`, so the client can tell. On
  Hunchentoot the response is reported to the client as complete.
- Woo does not stop on `SIGTERM` (`docs/signals-and-shutdown.md`), and only one Woo server
  can run in an image (`hyperion/server:woo-server-running`).
- A static file is sent with its `Content-Length` by `:uv` and Hunchentoot, and chunked by
  Woo (see [Static files](#static-files--http-caching-hyperionstatic)).

### How many SSE streams `:uv` can hold open

On `:uv`, a Server-Sent Events response (Content-Type `text/event-stream`, such as
`hyperion/sse:sse-response`) runs its body on a worker. The body does not return while the
stream is open, so **each open stream holds one worker for as long as the browser keeps it
open.** The number of SSE streams a server can hold open at once is therefore its number of
workers: 2 by default (`hyperion/server:default-workers`), or what `:workers` says.

When open streams hold every worker, the server answers every new request with 503 and
`Retry-After: 1` at once. A stream whose request was admitted, but which finds every worker
taken by the time its handler returns, gets the same 503 before its head is written, and its
connection is closed (#1447). It logs a warning, "SSE streams hold every worker", when the last worker is taken.
Before #1447 those requests waited in the pool's queue, with no answer, until a stream ended.
A stream gives its worker back when its body returns. An endless body notices that its client
has gone at its next write, which fails with `stream-write-failed`.

A page that opens one SSE stream per browser tab needs at least as many workers as the tabs
that will be open at once, plus the workers ordinary requests need. Set `:workers` for that.
More workers cost some throughput on ordinary requests (#1238 measured 10 to 25% on `:uv`
from 2 workers to 8 on one 8-CPU host). An idle WebSocket holds no worker, so this limit does
not apply to WebSockets. Letting the event loop drive SSE the way it drives WebSockets, so
that an open stream holds no worker either, is tracked in #1447.

### A page that updates itself: `hyperion/sse` with htmx's SSE extension

`hyperion/assets` vendors htmx's SSE extension, `htmx-ext-sse` 2.2.4, as `:htmx-sse` (#1479).
With it, a page follows a `hyperion/sse:sse-response` stream through attributes, and needs no
JavaScript of its own. Load it after htmx:

```lisp
(:script :src (hyperion/assets:url :htmx))
(:script :src (hyperion/assets:url :htmx-sse))
```

The server publishes to a `hyperion/feed`, and one route streams a subscription to it:

```lisp
(defvar *runs* (hyperion/feed:make-feed))

(router:route :get "/events"
  (lambda (env)
    (declare (ignore env))
    (hyperion/sse:sse-response (hyperion/feed:subscribe *runs* :hz 4 :from :end)
                               :event "runs"
                               :render (lambda (pair) (render-run-row (cdr pair))))))

;; Elsewhere, whenever a run changes:
(hyperion/feed:publish *runs* run-id run)
```

The page connects with `hx-ext="sse"` and `sse-connect`. Inside that element, an element with
`sse-swap="runs"` has its content replaced by each `runs` record's data, and an element with
`hx-trigger="sse:runs"` makes its own request when a `runs` record arrives:

```lisp
(:div :hx-ext "sse" :sse-connect "/events"
  (:div :id "latest" :sse-swap "runs" "No runs yet.")
  (:div :hx-get "/runs" :hx-trigger "sse:runs" :hx-swap "innerHTML"
    (render-run-table)))
```

Things an app has to get right:

- **Workers.** Each open page holds one of the server's workers for as long as it is open, and
  the default is 2, so two open tabs use them all. Set `:workers` on `hyperion/server:start`
  for the number of pages you expect to be open at once, plus the workers ordinary requests
  need. The section above says what the server does when the streams hold every worker.
- **`:from :end` for a page rendered with current data.** `feed:subscribe` starts by default
  with the feed's current values (`:from :start`), which repeats what the page already shows.
  A page rendered with current data subscribes with `:from :end`, so it receives only what
  changes after it connected. A page that renders a placeholder and lets the stream fill it in
  keeps `:from :start`.
- **One event name per stream.** `sse-response`'s `:event` names every record the stream
  sends, so `sse-swap` and `sse:` triggers select by that one name. Without `:event`, records
  are named `message`, which `sse-swap="message"` selects. A page that needs two kinds of
  update opens two streams, or uses an `sse:` trigger to fetch what changed.
- **The data is inserted as HTML.** `sse-swap` puts each record's data into the page as HTML,
  so `:render` must return markup that is safe to insert: render it with Spinneret, which
  escapes text, not by concatenating strings. A rendered fragment can span several lines;
  `encode-event` sends one `data:` line for each, and the browser joins them again.

htmx 4 has SSE built in (`docs/research/htmx-v4.md`). After a move to htmx 4 the extension is
removed, and this section will describe htmx 4's attributes instead.

### A page that sends as well as receives: `hyperion/htmx-ws` with htmx's WebSocket extension

`hyperion/assets` vendors htmx's WebSocket extension, `htmx-ext-ws` 2.0.4, as `:htmx-ws` (#1551).
`hyperion/htmx-ws`, a system of its own that an app loads only if it uses WebSockets, is the
server side. Load the extension after htmx:

```lisp
(:script :src (hyperion/assets:url :htmx))
(:script :src (hyperion/assets:url :htmx-ws))
```

The page connects with `hx-ext="ws"` and `ws-connect`. Each message the server sends is HTML,
and the extension puts each top-level element of it into the page in place of the element with
the same id. A form with `ws-send` sends its fields over the socket instead of making a request:

```lisp
(:div :hx-ext "ws" :ws-connect "/live"
  (:div :id "latest" "No runs yet.")
  (:form :ws-send t
    (:input :name "note")
    (:button "Add")))
```

One route answers the socket with `hyperion/htmx-ws:ws-response`. `:source` is a feed
subscription or a channel cursor, and each of its items is sent through `:render`. `:on-send`
is called with each message the page sends:

```lisp
(router:route :get "/live"
  (lambda (env)
    (hyperion/htmx-ws:ws-response env
      :source (hyperion/feed:subscribe *runs* :hz 4 :from :end)
      :render (lambda (pair) (render-latest-run (cdr pair)))   ; an element with id="latest"
      :store *sessions*
      :on-send (lambda (sent)
                 (add-note (hyperion/htmx-ws:sent-session sent)
                           (hyperion/htmx-ws:sent-value sent "note"))))))
```

`ws-response` answers the handshake on `:uv` only; the Clack backends do not serve it.

**When to choose a WebSocket over SSE:**
- The browser sends as well as receives, as with a chat box or a shared editor. With SSE, the
  page has to make a separate request for each thing it sends.
- Many pages stay open at once. An open SSE stream holds a worker (the section above), and an
  open WebSocket does not: every socket's source is read by one shared thread, every
  `hyperion/htmx-ws:*poll-ms*` milliseconds (25 by default).

SSE is still the simpler choice for a page that only receives, because the browser reconnects
an SSE stream by itself and a plain HTTP response passes through every proxy.

**The origin and the session:**
- **The handshake is refused from another site.** `ws-response` answers 403 unless
  `:check-origin` accepts the request's Origin header, and the default,
  `hyperion/server-uv/websocket:same-origin-p`, accepts only the page's own host and port.
  Without this check, a page on another site could open the socket with this site's cookies,
  and anything the socket does would be done as the signed-in user. Replace the check only to
  name more origins that may connect; do not pass `(constantly t)` for a socket that uses the
  session.
- **A message is handled under the page's session.** `sent-session` is the session
  `hyperion/session:wrap-session` put on the handshake request, so the app must be wrapped in
  `wrap-session`, and the page must have been served by the same app so that it has the cookie.
- **Pass `:store` whenever `:on-send` acts for the user.** With it, each message first checks
  that its session is still in the store and has not expired, and closes the socket with 1008
  when it is gone. Without it, a socket opened before sign-out keeps acting for the session it
  started with until the page closes it.

**What `:on-send` receives.** `ws-send` sends a JSON object of the form's fields, plus a
`HEADERS` object of htmx's request headers. `hyperion/htmx-ws:parse-sent` turns it into a
`sent`:
- `sent-value` gives a field's first value, and `sent-all` every value of a field that repeats;
- `sent-header` gives one of htmx's headers;
- `sent-websocket` gives the socket, for answering with `send-fragment`.

Every value is a string, as in a form post: a number from `hx-vals` arrives as its text, and
`true` and `false` as those words. Check and convert the fields as you would a form's, because
anyone can send anything to a WebSocket. A message that is not such an object closes the socket
with 1007, and `:on-send` never sees it. A message over
`hyperion/server-uv/websocket:*max-message-octets*` (1 MiB by default) closes it with 1009.

**What `:render` returns** is inserted as HTML. It must be one or more elements, each with the
id of the element it replaces. Render it with Spinneret, which escapes text, not by joining
strings.

htmx 4 changes how extensions are written (`docs/research/htmx-v4.md`), so a move to htmx 4
revisits this extension and this section.

## Project tooling — `cons`, not Hyperion

Hyperion is a **library**. Creating, building, and running Hyperion apps is the job
of **`cons`**, the ecosystem's project & dev tooling ("cargo for Lisp") — Hyperion
supplies the web-app *template*, `cons` supplies the machinery.

| Command | Status |
|---|---|
| `cons init NAME --template web` | scaffold a new project — **works**. `--db sqlite` or `--db postgres` adds one database pool shared by a session store and a user store (#711) |
| `cons setup` | write the project's ASDF source-registry `(:tree)` drop-in (per-OS) — **not** prereq provisioning, which is `scripts/setup.sh` |
| `cons version` | prints the version — **works** |
| `cons build` / `test` / `serve` / `run` / `add` | the intended surface — **planned / in progress** |

See the `cons` project for details.

## The hot-reload dev loop (the signature feature)

Hyperion's headline. Your app starts a loop with a **builder thunk** that returns
a fresh Clack handler, closing over *persistent state* so rebuilding the server
never touches it:

```lisp
(hyperion/dev:watch
  (lambda () (my-app:start-web :dev t))   ; builder -> a fresh Clack handler
  :system "my-app")                       ; watch my-app's src/
```

Now **edit a source file and save**: the changed file recompiles, the server
rebuilds via the builder (state survives), and `:dev` browser tabs refresh
themselves (they poll a reload epoch). A **compile error becomes a red browser
overlay**, not just a REPL message. Stop with `(hyperion/dev:unwatch)`.

### What auto-reloads — and what needs a reload/restart

- **Function edits (the everyday case): automatic.** Save → recompiled and live;
  render functions are resolved by symbol, so the next request uses them.
- **Structural changes — a new file, package, or dependency: need a `ql:quickload`
  or a restart.** The watcher does per-file `compile-file`+`load` and can't reorder
  for a newly introduced package/component. After such a change, run
  `(ql:quickload :my-app)` in the REPL (or cold-restart).
- **A wedged image:** cold restart.

### Watching multiple systems

`watch` takes `:systems` — a list of ASDF systems whose `src/` to watch — for an
app split across several systems, or for **co-developing a framework alongside your
app**:

```lisp
(hyperion/dev:watch builder :systems '("my-app" "hyperion"))
```

The **common case stays zero-config**: a single app watches its own `src/` (via
`:system "my-app"`), and Hyperion is a stable dependency you don't watch.

### Reloading into a running image (the ordering gotcha)

When you reload systems by hand, do it in **dependency order** — reload a
dependency *before* its dependents. Otherwise you hit
`The name "X" does not designate a package`: a dependent's `defpackage` references
a local-nickname whose package hasn't been created yet. So reload `hyperion`
before an app that depends on it:

```lisp
(ql:quickload :hyperion)      ; dependency first
(ql:quickload :my-app)        ; then dependents
```

If ASDF holds a stale view and a `quickload` seems to do nothing, force it:
`(asdf:load-system :hyperion :force t)`.

## Output style — dev pretty / prod compact

`hyperion/output:*output-style*` (`:pretty` | `:compact`) controls HTML *and* JS
formatting from one place. Render inside `hyperion/output:with-output-style` at the
request boundary so every response obeys it:

```lisp
(hyperion/output:with-output-style ()
  ;; ... render page / fragments / JS here ...
  )
```

Convention: **dev = `:pretty`** (readable view-source), **prod = `:compact`**
(whitespace-minimal). Drive it off your dev/prod signal (e.g. a `:dev` flag sets
the global once). Note: style-sensitive JS should be **generated at render time**,
not baked into a `defparameter` at load, so it honors the current style.

## Internationalization (i18n) — 1..n languages, drop a file

`hyperion/i18n` gives an app any number of languages with per-request locale
resolution. **Adding a language is dropping a file** — no code change.

1. **Translations** live as `resources/i18n/<code>.json`, nested
   `section → key → string` objects (`en.json`, `ru.json`, `es.json`, …). The set
   of files present *is* the set of supported locales.
2. **Load** once into a dictionary:
   ```lisp
   (defvar *dict*
     (i18n:load-dictionary
      (asdf:system-relative-pathname :myapp "resources/i18n/") :default :en))
   ```
   If the directory holds no `.json` file, because it is wrong, missing or empty, this
   signals `i18n:empty-dictionary`, whose message gives the absolute directory it searched.
   A relative path is resolved against `*default-pathname-defaults*`, which in a dumped
   image is the directory the binary was started from, so resolve it from the system as
   above. If the `:default` locale has no file, it warns `i18n:default-locale-not-loaded`
   and returns the dictionary (#294).
3. **Look up** by a flat `:section/key` with an explicit locale; `{named}`
   placeholders interpolate from keyword args:
   ```lisp
   (i18n:translate *dict* :ru :home/join-the)          ; => "Присоединяйтесь к"
   (i18n:translate *dict* :en :cart/total :count 3)     ; "You have {count} items"
   ```
   HTML-bearing values render with Spinneret's `(:raw …)`; everything else is
   escaped by default.
4. **Resolve the locale per request** at the boundary — the middleware seam.
   Priority: explicit `?lang=` > cookie > user preference > `Accept-Language` >
   default. Persist an explicit choice to a cookie:
   ```lisp
   (let ((locale (i18n:resolve-locale *dict*
                   :param (http:query-param env "lang")
                   :cookie (http:cookie env "lang")
                   :accept-language (http:request-header env "accept-language"))))
     ;; ... render in LOCALE ...
     ;; on an explicit ?lang=, add (:set-cookie (i18n:lang-cookie locale)) to headers
     )
   ```

`i18n:supported-locales` drives a language switcher; `i18n:locale-supported-p`
guards. The dictionary is the seam toward DB-backed/AI-assisted translation later —
the lookup surface (`translate`) stays the same. See `docs/i18n-design.md`, ADR-0006.

### Counted strings — `translate-plural`

`"You have {count} items"` above is fine in English at 3 and wrong at 1, and English is the
easy case: Russian needs three forms, Arabic six, and which form applies is not "is it 1?"
— in Russian 21 takes the same form as 1 while 11 does not. So a counted string uses
`translate-plural` rather than `translate`:

```lisp
(i18n:translate-plural *dict* :en :cart/items 1)   ; => "You have 1 item"
(i18n:translate-plural *dict* :en :cart/items 3)   ; => "You have 3 items"
(i18n:translate-plural *dict* :ru :cart/items 21)  ; => "У вас 21 товар"
```

Authoring is one flat key per form, suffixed with the CLDR category:

```json
{ "cart": { "items.one":   "You have {count} item",
            "items.other": "You have {count} items" } }
```

`{count}` interpolates automatically — it is the one argument every counted string has, so
you don't pass it twice. Extra `{named}` placeholders still take keyword args as usual.

Which suffixes a language needs is `(hyperion/plural:categories-for :ru)` →
`(:one :few :many :other)`. Supply what it asks for; a form you haven't written yet falls
back to `.other`, then to the bare key, **within that language** before any fallback to the
default locale — a partly-pluralised German dictionary reads as German, not as English.

The rules cover **all 224 CLDR locales**, generated and pinned rather than hand-written
(`src/vendor/PLURALS.pin`, regenerated by `scripts/fetch-cldr-plurals.lisp`), so a locale
nobody anticipated is already correct. `translate` is unchanged and still has no idea
plural suffixes exist — existing calls behave exactly as before.

## HTTP sessions (`hyperion/session`)

Cookie-based sessions. A `session` is an id + a thread-safe key/value bag that's
**opaque to Hyperion** — store whatever the app needs (e.g. which conversation a
browser is attached to). Backends sit behind a small `store` protocol;
`make-memory-store` is the in-memory default and `hyperion/session-db` is the DB-backed one.
Nickname it: `(:local-nicknames (#:session #:hyperion/session))`.

**On Postgres, make the DB store over the app's pool:** `(make-db-store pool :dialect
:postgres)`, the same pool given to `hyperion/db-connection:wrap-connection`. Each store
operation then borrows a connection, and when Postgres has ended that connection (SQLSTATE
57P01, at a provider's maintenance or a restart), the operation runs once more on a new
connection (#636). A store made over one connection can do the same only when it is given the
backend that connection came from, `:backend`; without it, every later session lookup fails
until the process restarts.

**Do not give the session store and another store the same connection** (#711). Each store's
lock covers only its own operations, so with `hyperion/auth-db` over that connection too, two
handler threads can send statements on it at the same moment. This happens under Hunchentoot,
which runs each connection on its own thread, as well as under `:workers`. Make one mnemosyne
pool and give it to every store and to `wrap-connection`:

```lisp
(defvar *db*)
(defvar *pool* (mnemosyne/conn:make-pool backend :size 8))
(defvar *sessions* (session-db:make-db-store *pool* :dialect :postgres))
(defvar *auth* (auth:make-db-auth *pool* :dialect :postgres))
(hyperion/server:start (db-connection:wrap-connection (app) *pool* '*db*))
```

**Changes are written back by `wrap-session`.** A DB-backed store hands out a fresh copy of the
session on every request, so `wrap-session` writes the session back through `store-save`
after the handler whenever the data bag changed (`session-set`, `session-del`,
`reset-session`, `sign-in!`). `store-save` only updates a session that is still in the store,
so a session the handler removed with `kill-session` stays removed. Code that resolves a
session with `ensure-session` directly, outside `wrap-session`, must call `store-save` itself
after changing the data bag. A store written before `store-save` existed keeps working: the
default method writes through `store-add`, after checking with `store-ref` that the session is
still there.

**`accessed` is written by `ensure-session`**, with or without `wrap-session`, at most once per
`*accessed-save-interval*` seconds (default 60), through `store-touch`. The DB store's
`store-touch` updates that one column, so it cannot overwrite a change another request saved.
A custom store gets a default `store-touch` that loads the session and writes it whole through
`store-save`; implement `store-touch` to write one field. Before #243, `accessed` was written
only by `wrap-session`, so an application calling `ensure-session` directly had its idle limit
counted from its last explicit save.

**Sessions expire on the server.** The server keeps two limits: a session unused for
`*session-idle-timeout*` seconds (default 24 hours), or older than
`*session-absolute-timeout*` (default 7 days), is refused. `ensure-session` deletes it and
mints a new one, exactly as for an unknown cookie, so no handler ever sees an expired session.
`sign-in!` starts a new absolute window; a plain `rotate-session`, for a role change say, keeps
it, and `(rotate-session store s :reset-created t)` starts one for a step-up
re-authentication. Set either limit to `nil` to turn it off.

**The cookie lasts as long as the absolute limit.** The session cookie is sent only when a
session is created or rotated, and the browser counts its `Max-Age` from then, so the cookie
cannot be what ends an active session. Its `Max-Age` is therefore `*session-absolute-timeout*`,
read when the header is built, and the server enforces both limits. Set `*cookie-max-age*` to a
number to use that number instead. With `*cookie-max-age*` and `*session-absolute-timeout*` both
`nil`, the cookie has no `Max-Age` and the browser drops it when it closes, which can end a
session sooner than an application with no absolute limit expects. Before #244 the cookie's
`Max-Age` was a fixed 86400, and every signed-in visitor was signed out 24 hours after signing
in, however active they were.

A sensitive application shortens both, for example:

```lisp
(setf session:*session-idle-timeout* 3600          ; an hour unused
      session:*session-absolute-timeout* 43200)    ; twelve hours in all
```

The idle limit is measured against the `accessed` the store holds, which `ensure-session`
writes at most once per `*accessed-save-interval*` (60 s). That does not matter at hours, but an idle limit of
a few minutes should lower `*accessed-save-interval*` as well.

Expired sessions are removed from the store by a sweep that `wrap-session` runs at most once
per `*session-sweep-interval*` seconds (default 300), in the request that finds it due; there is
no background thread. To sweep on your own schedule instead, set it to `nil` and call
`(session:sweep-sessions store)`. A custom store gets a default `store-sweep` that loads every
session; implement `store-sweep` to do it in one query.

**Wrap the app once; the middleware owns the cookie.**

```lisp
(defvar *store* (session:make-memory-store))

(defun app ()
  ;; any (env -> response) handler: a bare function, or a router's TO-APP
  (session:wrap-session #'handle-request *store* :secure t))

;; in a handler: the session is already there
(defun show (env)
  (let ((sess (session:request-session env)))
    (session:session-set sess :conversation "conv-42")   ; arbitrary app keys
    (session:session-get sess :conversation)             ; => "conv-42"
    (list 200 '(:content-type "text/html; charset=utf-8") (list "…"))))
```

**`:secure :auto` for a site on plain http in development and behind TLS in production**
(#300). `:secure` also takes `:auto`, which sets the cookie's `Secure` attribute when the
request came over https: the env's `:url-scheme`, or `X-Forwarded-Proto` when the request came
through a proxy the app trusts (`hyperion/proxy:*trusted-proxy*`, see "Behind a proxy or a
CDN"). A client cannot turn it on or off by sending the header. `:secure` can also be a
function of the env. `t` and `nil` mean what they always did.

```lisp
(setf hyperion/proxy:*trusted-proxy* (hyperion/proxy:make-proxy-trust :cidrs '("10.0.0.0/8")))
(session:wrap-session #'handle-request *store* :secure :auto)
```

`wrap-session` resolves the browser's session (minting one, with a 128-bit CSPRNG
id, when there is none), puts it on the env where `request-session` reads it, and
attaches the `Set-Cookie` the response owes — including after a `rotate-session`
anywhere inside the handler. **The header is never the application's to emit, so it
cannot be dropped.**

### Sign in with `sign-in!`

```lisp
(defun sign-in (env)
  (session:sign-in! *store* env :user-id (authenticate env))   ; rotates the id, then stores
  (list 200 () (list "welcome")))
```

`sign-in!` is the whole privilege change in one call. It gives the request's session a new
id, discards the keys registered in `session:*privilege-scoped-keys*`, and stores the pairs
you pass. It always rotates, including when the request carried no session, so no path through
a sign-in keeps the id the visitor arrived with.

Why the rotation matters: an id that existed before the visitor authenticated may be one an
attacker holds. This store only honours ids it minted, so an invented cookie is ignored, but an
attacker can sign in as themselves to get a real id, give that cookie to the victim, and wait.
If the victim's sign-in keeps the id, the attacker's cookie is now signed in as the victim.
`hyperion/tests/session-tests.lisp` shows both directions: the test
`the-shipped-pattern-leaves-a-donated-id-alive-and-authenticated` and the test
`sign-in-kills-the-donated-id`.

> **Do not sign in with `ensure-session`.** It returns the session the request already has,
> so the id a visitor held before signing in is the id they hold after. That reads correctly,
> works, passes ordinary tests, and is the session-fixation bug above. A consuming app shipped
> exactly this.

### Other privilege changes: `rotate-session`

For a privilege change that is not a sign-in, such as granting a role or a step-up
authentication, call `rotate-session`:

```lisp
(session:rotate-session *store* (session:request-session env))   ; NEW id, same data, same object
```

It gives the session a fresh id, keeps its data bag, re-keys it in the store (new key in
before old key out, so a concurrent lookup never finds a hole) and mutates the session **in
place**, so this request's env and anything else in this request that holds it stay live.

**Other requests that are still running on the old id do not follow** (#1505), after a `sign-in!` as after a
`rotate-session`. They are sent no new cookie, they keep what the session held before, and what they write to
the session from then on is lost. The values in the session are not copied, so a hash table or an object kept
there is still shared: keep plain values, and replace them instead of changing them in place. A WebSocket opened with
`hyperion/htmx-ws` before the rotation is closed with 1008 at its next message when it was given `:store`;
without `:store` it stays open with the old session's data.

**A session that has been ended is not put back.** When the session is no longer in the store, because
`end-sessions` or `kill-session` ended it or another request rotated it first, `rotate-session` does nothing and
its second value is `nil`. `sign-in!` still makes a session, which then holds what you pass and nothing older.

`kill-session` given a session object also ends what that session became in another request, if the new
session was stored by then. A sign-in in another tab that stores its session after that stays signed in, as
one made after the sign-out would. A database store cannot connect the two sessions: there, any sign-in that
finishes while a sign-out runs stays signed in, until the next sign-out or until it expires.

`rotate-session` followed by `session-set` is **not** the same as `sign-in!`: it keeps every
key in the data bag, including the ones in `*privilege-scoped-keys*`. `hyperion/csrf` registers
its token there, so after a sign-in done by hand the CSRF token minted before the visitor
authenticated is still valid (ADR-0019, decision 6). Use `sign-in!` for sign-in. `sign-in-anew!` is the
same, but the session keeps nothing it held before; use it where another user may have been signed in.

> **`reset-session` is not rotation either.** It wipes the data bag and **keeps the id**,
> which is a restart of app state for a browser that stays attached. At a sign-in it reads
> exactly like session-fixation defence and provides none of it.

### The lower-level seam

`ensure-session` returns the session named by the request cookie, or mints a fresh
one plus a `Set-Cookie` **as a second value that you must emit yourself**. Prefer
`wrap-session`: drop that second value and every request mints a new session —
nothing persists, sign-in does nothing, and each handler still reads correctly on
its own. Pass `:create nil` to look up without minting.

Inside `wrap-session` with the same store, it returns the request's own session. Without `wrap-session`, each
call returns another object. After `sign-in!` there, use the session `sign-in!` returns: the one from an
earlier `ensure-session` still has the old id, and writes to it are lost.

**REPL / dev management** — inspect and manage live sessions:

```lisp
(session:describe-sessions *store*)   ; a table of active sessions (id/created/accessed/keys)
(session:sessions *store*)            ; the session objects
(session:session-summary s)           ; => (:id … :created … :accessed … :keys …)  (data/render split)
(session:reset-session s)             ; keep the id, wipe the data bag — a dev restart, NOT rotation
(session:kill-session  *store* s)     ; evict one (by session object or id)
(session:kill-sessions *store*)       ; evict all
(session:kill-sessions *store* (lambda (s) (null (session:session-get s :keep))))  ; by predicate
```

This is the **HTTP layer** of a two-layer session design: the agent/conversation
session — where *many* browsers attach to *one* conversation — lives in Praxeon and
is built on top of this. Generic infra: the same module is what an app uses for
**auth/login**. Session ids are 128 bits from the OS CSPRNG (`aion/random`), not
`cl:random`.

## Identity and roles (`hyperion/auth-db`)

An aux system, so Hyperion core stays database-free. It holds users (email + optional phone),
PBKDF2 passwords, a temp-password flag for forced-change-at-first-login, and a role list.

```lisp
(defvar *auth* (auth:make-db-auth *db-connection* :dialect :postgres :ensure t))

(auth:create-user *auth* :email "ada@example.com" :password "pw" :roles '(:member))
(auth:authenticate *auth* "ada@example.com" "pw")     ; => USER or NIL
```

**A test suite may lower the password cost; production must not** (#1045). Passwords are
hashed with PBKDF2 at `auth:*pbkdf2-iterations*`, 100000 by default, and one hash or one verify
takes about a quarter of a second at that count. A test that creates a user and signs in pays
that twice. An app's test runner can set the count for the whole run:

```lisp
(setf auth:*pbkdf2-iterations* 1000)   ; in the test runner only
```

Use `setf` rather than `let` when tests start threads, because a `let` binding is not seen by
other threads. Every hash stores the count it was made with, and `auth:verify-password` uses
that stored count, so hashes made at either count verify under the other. Do not lower the count
in a running app: it is what makes a stolen hash expensive to guess. Hyperion's own
`hyperion/auth-db/tests` runs at 1000, which took it from about 29 s to 8 s on an Apple Silicon
Mac.

**An app serving with `:workers` gives the store its pool** (#371):
`(auth:make-db-auth pool :dialect :postgres)`, usually the pool it also gives
`hyperion/db-connection:wrap-connection`. Each operation then borrows a connection, which during
a request is the request's own, so lookups on different request threads run at once. A store
made over one connection is also safe to share between threads, because every operation takes
the store's lock, but its operations then run one at a time. That lock is the store's own, so
never give one connection to this store and another store such as `hyperion/session-db`: give
them both the pool (see the example under HTTP sessions, #711). `:ensure t` creates the tables
under the store's `:table` and `:events-table` names (#378).

### Changing roles after the account exists

Roles are not decided once at sign-up. Promoting a moderator, appointing a second
administrator, and revoking either are the normal life of an account:

```lisp
(auth:grant-role  *auth* user-id :moderator)   ; => T
(auth:revoke-role *auth* user-id :moderator)   ; => T
```

Both are **idempotent** — granting a role already held, or revoking one not held, succeeds
and writes nothing — and both leave the user's other roles alone. There is deliberately no
`set-roles`: writing a whole list back forces the read-modify-write into your handler, where
two administrators editing one account in the same window silently lose an edit. `grant` and
`revoke` keep that window inside the store, where it is closed by the row's `vid` — an update
that lost the race affects no rows and is retried against the new state, so a second app
process or a second box behind a load balancer cannot clobber an edit either.

**None of this authorises the caller.** `grant-role` does exactly what it is told to the id
it is given and has no opinion about who is asking — as `set-password` does not either.
Checking that the *current* user may act on another is your handler's job.

### The last-administrator problem

Revoke the only administrator and nobody can administer anything, which is usually
unrecoverable through the app's own UI. The store will not stop you, and cannot: roles are
arbitrary keywords, so it has no way to know `:super-admin` outranks `:moderator`, and
teaching it would mean the framework inventing your vocabulary. It gives you the count
instead, so the guard is one line where the knowledge actually lives:

```lisp
(when (and (eq role :super-admin)
           (= 1 (length (auth:users-with-role *auth* :super-admin))))
  (error 'last-administrator))
```

### Catching role typos

By default any keyword is a role, so `:moderater` is stored happily and grants nothing. Give
the store a vocabulary and that becomes an error where the mistake is:

```lisp
(auth:make-db-auth conn :known-roles '(:member :moderator :super-admin))
;; (grant-role ... :moderater) now signals AUTH:UNKNOWN-ROLE
```

Opt-in, so existing code is unaffected. Checked on `create-user`, `grant-role` **and**
`revoke-role` — a typo on the way out is the worse direction, since you believe you removed
a role and did not.

### Confirming an address, changing it, and resetting a password (#690)

The store owns the tokens, the checks and the writes. It sends no mail, because hyperion cannot
depend on `hermes`: every function that creates a token returns it with the address it is for,
and the app mails a link carrying it. The app also renders every page. The store needs the
column and tables in `docs/migrations.md` section 5, or `:ensure t`.

```lisp
;; Sign-up, or "resend the confirmation":
(multiple-value-bind (token email) (auth:issue-confirmation *auth* user-id)
  (mail email (link "/confirm" token)))
(auth:confirm-email *auth* token)                   ; => USER, now (auth:email-confirmed-p user)

;; Change of address, from a form that asks for the current password:
(multiple-value-bind (token new old) (auth:request-email-change *auth* user-id new-email
                                                                :password current-password)
  (mail new (link "/confirm-change" token))
  (mail old "A change of address was requested for your account."))
(multiple-value-bind (user old revert) (auth:confirm-email-change *auth* token)
  (mail old (link "/revert-change" revert))         ; "your address was changed; undo it here"
  ;; Rotate first. In the other order, someone who holds the same id can rotate it in between and stay.
  (let ((cookie (nth-value 1 (session:rotate-session sessions current-session))))
    (session:end-sessions sessions :user-id (auth:user-id user) :except current-session)
    (unless cookie                                  ; this session was ended meanwhile
      (redirect "/sign-in"))))
(auth:revert-email-change *auth* revert sessions)   ; restores the old address, ends every session

;; Password reset. Show the same page whether or not ISSUE-PASSWORD-RESET found an account.
(multiple-value-bind (token user) (auth:issue-password-reset *auth* email)
  (when token (mail (auth:user-email user) (link "/reset" token))))
(auth:reset-password *auth* token new-password)
```

- **Unconfirmed is a state, not a refusal.** `email-confirmed-p` reports it, and the app decides
  what an unconfirmed account may do.
- **A token works once, for one purpose, and for the address it was sent to.** Everything else
  signals `invalid-token`. Its reason (`:unknown`, `:used`, `:expired`, `:superseded`) is for
  the log; show the visitor the same page for all four. Lifetimes are 24 hours for a
  confirmation or a change, 1 hour for a reset and 7 days for a revert, set with
  `:confirm-token-seconds`, `:reset-token-seconds` and `:revert-token-seconds`.
- **A user is sent at most 5 tokens of one purpose an hour** (`:token-limit`, `:token-window`);
  the sixth signals `too-many-tokens` with the seconds to wait. This limits mail to one
  account. Limit the routes by address as well, as in `docs/rate-limit.md`: a change request
  refused with `duplicate-email` tells the signed-in user that the address has an account.
- **A change of address cancels the user's unused confirmation, change and reset tokens**, so a
  link mailed to the old address stops working. It does not cancel the revert link. Whoever
  changed the address could otherwise change it again to cancel the link the owner was sent.
  A revert cancels the revert link it uses and every revert link sent after it, and keeps the
  older ones, so a hijacker who uses their own revert link cannot cancel the owner's.
- **`request-email-change` requires the current password**, so a session someone else has taken
  over cannot start a change. Pass `:password :skip` for an account that signs in without one.
- **`set-email` is the operator path.** It changes the address at once, requires `:actor`,
  and leaves the address unconfirmed unless `:confirmed t`; call `issue-confirmation`
  afterwards to have the new address prove itself.
- `email-history` returns the recorded confirmations and changes, with the actor, oldest first.
  `prune-email-tokens` deletes expired tokens; run it from a scheduled job.

## Signing in with an organization's provider (`hyperion/oidc`, #1505)

`hyperion/oidc` signs an app's own users in through an OpenID Connect provider, such as Keycloak or
Microsoft Entra ID. (`hyperion/oauth` is the other direction: a user who is already signed in connects
an account on another service.)

```lisp
(defparameter *provider*
  (aion/oidc:make-provider :issuer "https://sso.example/realms/staff"
                           :client-id "reports"
                           :client-secret (uiop:getenv "SSO_SECRET")
                           :redirect-uri "https://reports.example/signed-in"
                           :post-sign-out-uri "https://reports.example/"))

(defun who-may-sign-in (env identity)
  (declare (ignore env))
  (let ((user (find-or-create-user (aion/oidc:provider-issuer *provider*)
                                   (aion/oidc:identity-subject identity)
                                   (aion/oidc:identity-claim identity "name"))))
    ;; What the session keeps, and whether this user may sign in.
    (values (list :user-id (user-id user)) (user-active-p user))))

;; GET  /sign-in     (hyperion/oidc:sign-in-handler *provider*)
;; GET  /signed-in   (hyperion/oidc:sign-in-return-handler *provider* *store* :session-data #'who-may-sign-in)
;; POST /sign-out    (hyperion/oidc:sign-out-handler *provider* *store*)
```

All three run inside `wrap-session`, and `*store*` is the store given to it. Put `wrap-csrf` around the
sign-out route. A link to `/sign-in?return_to=/reports` comes back to `/reports` after the sign-in; a
`return_to` that is not a path on this site is ignored.

- **`:session-data` decides who may sign in.** It gets the checked identity and returns two values: a
  plist for the session, and true to allow the user. Without the second value the user gets a 403.
- **Link your own user record to the issuer and the subject**, not to an email address. An address can be
  changed at the provider and given to someone else.
- **Every sign-in gets a new session id, and everything the session held before is dropped.** It then holds
  what `:session-data` returned. To carry something over, such as a basket from before the sign-in, read it
  from `(hyperion/session:request-session env)` in that function and return it with the rest.
- **A user `:session-data` refuses is also signed out here**, if this browser had a session.
- **A page on another site can start a sign-in here**, by linking to `/sign-in`, because it is a GET and the
  session cookie is sent with a link. When the provider answers without asking, the user's session is
  replaced by a new one for whoever is signed in at the provider, and what the old one held is lost; when
  `:session-data` refuses that user, they are signed out. No one else gains anything by it. Do not keep
  work in the session that the user cannot afford to lose.
- **An unfinished sign-in survives another one in the same browser**, for ten minutes (`:sign-in-lifetime`),
  so that two tabs can sign in at once. Someone who managed to plant a session cookie in the browser
  beforehand can use that to sign the browser in as themselves later, through a link. Show who is signed
  in on pages where a person enters data.
- **The session cookie must be `SameSite=Lax`**, which is the default. With `Strict` the browser does not
  send it on the way back from the provider, and every sign-in is refused.
- **Send the cookie over https only**: give `wrap-session` `:secure t`, or `:secure :auto` when the same
  program also runs on plain http in development.
- **A session ends after 24 hours without use, and 7 days after the sign-in** however much it is used. The
  provider is not asked in between, so a user who is disabled there, or loses a role, keeps the session
  until then. For an app where that is too long, set `hyperion/session:*session-idle-timeout*` and
  `*session-absolute-timeout*`, in seconds, for example to an hour and twelve hours.
- **The session store holds the ID token**, for the sign-out, and for a few minutes the PKCE verifier of a
  sign-in that has started. With a store in a database, treat its table as holding credentials.
- There is no refresh of tokens: when the session ends, the user signs in again, which the provider often
  answers without asking for a password.

Checks for route handlers read what the provider said at sign-in; a change there is seen at the next one:

```lisp
(hyperion/oidc:has-role-p env "auditor")        ; Entra ID's `roles', or Keycloak's realm roles
(hyperion/oidc:in-group-p env "/staff")         ; Keycloak: a path or a name. Entra ID: a group's id
(hyperion/oidc:in-organization-p env "acme")    ; Keycloak organizations
(hyperion/oidc:wrap-require #'reports (lambda (env) (hyperion/oidc:has-role-p env "auditor")))
```

`wrap-require` answers 401 to someone who is not signed in and 403 to someone the rule refuses.

**From the environment.** `(aion/oidc:provider-from-environment)` reads `OIDC_ISSUER`, `OIDC_CLIENT_ID`,
`OIDC_CLIENT_SECRET`, `OIDC_REDIRECT_URI` and `OIDC_POST_SIGN_OUT_URI`. It returns NIL when the first four
are all unset, so an app can leave this sign-in off, and signals when only some of the required ones are
set.

**When a sign-in fails**, the user gets a short page, or what `:on-failure` returns, and the log gets a
warning with the reason. The condition is `aion/oidc:sign-in-refused`. Its reason is a keyword its
documentation lists, and it keeps the provider's error code and Entra ID's `AADSTS` number. It never holds
a token, a code or a secret. Call `(aion/oidc:discover *provider*)` when the app starts to find a wrong
issuer before a user does.

**When the provider is slow or down**, each connect and each read may take 10 seconds (`:timeout`), and a
whole request 30 (`:deadline`); through an HTTP proxy only the first applies. After the discovery document
or the keys could not be read, a sign-in in the next 5 seconds (`:retry-after`) is refused at once.

What is checked: the signature, with RS256 or ES256 and a key the provider publishes, by the system's
OpenSSL 3, which must be installed; `iss`, `aud`, `azp`, `exp`, `iat`, `nbf` and `nonce`; and that the
browser that comes back is the one that started. `private_key_jwt` is not supported.

**Microsoft Entra ID.**
- `(aion/oidc:entra-issuer "<directory id>")` builds the issuer. `common`, `organizations`, `consumers` and
  the tenant of personal accounts are refused, because they would let any Microsoft account in.
- An `http` redirect URI is accepted only for `localhost`.
- A wrong redirect URI is reported only after the person has signed in, on Microsoft's own page, so it
  cannot be found at startup.
- For a user in more than about 200 groups the list is left out of the token. `groups-left-out-p`, and the
  second value of `aion/oidc:identity-groups`, are then true, and `in-group-p` is false for every group. Have Entra ID send
  only the groups assigned to the app, or use app roles.

## Request logging (`hyperion/logging`)

`server:start` wraps your app in request logging by default (`:log nil` opts out). Each
request gets a correlation id — adopted from an upstream `X-Request-Id` when the edge
already set one, else minted — bound into the `aion/log` context, so **everything** logged
during that request (hyperion, mnemosyne, praxeon, your own handlers) carries the same
`request_id`, and echoed back on the response.

One line per request at `:info`; arrival at `:debug`; errors via `log:exception` with a
backtrace, **re-signalled** so Clack still decides what the client sees.

For routes polled on a timer — health checks, metrics scrapes — mark them quiet:

```lisp
(hyperion/logging:register-quiet-path "/health")
```

Quiet requests log at `:trace` (not `:debug` — a dev REPL runs at `:debug`), so they stay
out of the way without being discarded. Errors are never quieted. The dev hot-reload
poller's own endpoints are registered automatically by `wrap-dev`.

See [`docs/logging.md`](../../docs/logging.md) for the house pattern.


### Right-to-left languages

Direction ships with the locale, so adding Arabic or Hebrew needs no per-app RTL list:

```lisp
(multiple-value-bind (lang dir) (i18n:lang-attributes locale)
  (spin:with-html (:html :lang lang :dir dir ...)))     ; both, or neither
```

`ar he fa ur ps sd yi dv ckb ug` (and regional tags like `ar-EG`) are RTL out of the box;
everything else defaults to `ltr`. `language-switcher` already marks each option with its
own `lang`/`dir`, so endonyms in other scripts render correctly inside your page. Use
`i18n:locale-direction` / `i18n:rtl-p` where you need the value directly, and
`register-locale-display ... :direction :rtl` to add or correct one.

Your CSS still owns layout mirroring — prefer logical properties (`margin-inline-start`,
`padding-inline`, `text-align: start`) over `left`/`right` and it follows `dir` for free.
See [`docs/i18n-design.md`](i18n-design.md) §10.

## Behind a proxy or a CDN (`hyperion/proxy`, #381)

Behind a reverse proxy or a CDN, a request's `:remote-addr` is the proxy. Rate limits keyed on
it put every visitor in one bucket, and the log shows one address. The proxy reports the
client in `X-Forwarded-For`, or in a header of its own, but a client can send those headers
too, so they are believed only as far as the app says which proxies it trusts:

```lisp
;; One load balancer in front of the app:
(setf hyperion/proxy:*trusted-proxy* (hyperion/proxy:make-proxy-trust :hops 1))

;; Or proxies known by their address ranges, optionally with the platform's own header:
(setf hyperion/proxy:*trusted-proxy*
      (hyperion/proxy:make-proxy-trust :cidrs '("173.245.48.0/20" "2400:cb00::/32")
                                       :header "CF-Connecting-IP"))
```

- `(hyperion/proxy:client-address env)` is then the client:
  - with `:hops N`, the address N entries from the right of `X-Forwarded-For` with the peer
    after it;
  - with `:cidrs`, the rightmost address that is not a trusted proxy, or the `:header` value
    when the peer is trusted and the header is present.

  Entries a client wrote on the left of `X-Forwarded-For` are never read, and ports and IPv6
  brackets are dropped, so one client is one key.
- With no setting, the default, it is `:remote-addr`, whatever the headers say.
- `hyperion/ratelimit:by-address` and the request log's `remote` field use it.
  `(by-address :trust t2)` uses another setting for one limit.
- `(hyperion/proxy:request-scheme env)` is `:https` or `:http`, from `X-Forwarded-Proto` only
  when the peer is a trusted proxy. It reads the same setting.

Do not trust a proxy you do not run or pay for. A hop count is right only when every request
reaches the app through that many proxies. If the app can also be reached directly, use
`:cidrs`, so that a direct request's forwarded headers are ignored.

## Link previews (`hyperion/page-meta`, #821)

A link pasted into a chat or a social network shows a preview card only when the page's
`<head>` carries Open Graph and Twitter-card tags with absolute URLs. Set the site once at
startup, then call `meta-tags` in the layout's head:

```lisp
(setf hyperion/page-meta:*site*
      (hyperion/page-meta:make-site :name "Example News"
                                    :origin "https://example.com" ; or HYPERION_PUBLIC_ORIGIN
                                    :image "/static/card.png" :image-width 1200 :image-height 630
                                    :image-alt "The Example News logo"
                                    :twitter "@examplenews"))

(defun layout (meta body)
  (spin:with-html-string
    (:html (:head (:title (getf meta :title))
                  (apply #'hyperion/page-meta:meta-tags meta))
           (:body (:raw body)))))

(layout (list :title "Rates rise" :description "The bank raised its rate today."
              :url "/news/rates" :type :article :image "/img/rates.jpg" :visibility :public
              :locale locale :published-time (get-universal-time) :author "A. Writer")
        body)
```

- Every URL is made absolute from the site's origin, never from the request's Host header,
  which the client chooses. A path starting with `/` is joined to the origin. An absolute URL
  must be https; anything else signals `page-meta-error`.
- The canonical `:url` must be on the site's own origin, and its query and fragment are
  dropped, because a query often carries a token such as a reset link's. Pass
  `:keep-query t` for a page whose query is part of its identity. An image may be on another
  https host, such as a CDN.
- The description is plain text: markup is not removed, so pass the page's summary as text,
  not its HTML. It is cut to 200 characters on a word boundary. `:locale` takes what
  `i18n:resolve-locale` returns, and becomes `og:locale` (`:en-gb` is `en_GB`).
- A page with no image uses the site's fallback image. An image URL presigned with an
  expiry is replaced by the fallback too, because a crawler keeps the card longer than the
  URL lasts; serve card images from a stable public URL.
- `:visibility` is required, so a layout cannot forget to say that a page is private. It
  takes one of four values:
  - `:public`: the full card, and search engines may index the page.
  - `:unlisted`: the same full card plus `robots noindex`. Use it for a page anyone with the
    link may see and share, such as a post shared by link, that should not be listed in
    search results.
  - `:noindex`: `robots noindex`, and the card shows only the site's name and fallback
    image.
  - `:private`, for a page that needs sign-in: the same tags as `:noindex`.

  `:noindex` and `:private` put nothing from the page's own title, description, URL, image
  or `:site-name` in the head. `:unlisted` puts all of it there. `robots noindex` is a
  request: a crawler may ignore it, and crawlers and link previewers still fetch an unlisted
  page's card. A page whose content must stay private uses `:private` and requires sign-in.
- `page-meta` returns the tags as a list of `(kind name value)` for a test or a layout that
  writes its own markup.

## Autosave and unsaved changes (`hyperion/unsaved`, #982)

A form that saves itself as the user types can lose a change if the user leaves the page
while the save is waiting to be sent, still in flight, or failed. The unsaved-changes guard
holds the navigation until the save is done, and asks the user when it cannot finish.

```lisp
(defun draft-page (draft)
  (spin:with-html-string
    (:html
      (:head (:script :src (hyperion/assets:url :htmx))
             (:style (:raw "
form[data-hyperion-save-state=\"saving\"] .save-status::after { content: \"Saving…\"; }
form[data-hyperion-save-state=\"failed\"] .save-status::after { content: \"Not saved\"; }")))
      (:body
        (hyperion/notice:notice-region)
        (hyperion/unsaved:unsaved-changes-guard)          ; :hold-timeout 10 by default
        (:main :hx-history-elt t
          (:form :attrs (hyperion/unsaved:autosave-attributes) ; :delay 800 (ms) by default
                 :hx-post "/drafts/save" :hx-swap "none"
            (:input :name "title" :value (draft-title draft))
            (:span :class "save-status")))))))
```

`autosave-attributes` makes htmx send the form 800 ms after the last keystroke, and at once
when the guard asks for it. The save route answers 2xx when it saved, and an error status
with a notice as the body when it did not (see `hyperion/notice`).

**The four states.** The guard keeps `data-hyperion-save-state` on each autosaving form, and
draws no indicator of its own; the page draws one from the attribute, as the CSS above does.

- `clean`: nothing was typed since the page loaded or since the last save that succeeded.
- `pending`: the user typed, and the save has not been sent yet.
- `saving`: the save was sent and has not been answered.
- `failed`: the last save failed: an error response, no response, a timeout or an abort.

**What is held.** While any form is not clean:

- A click on a link, or a submit of a form, that loads a new page is cancelled. The guard
  sends a pending save at once, and carries out the navigation when every form is clean.
  Clicks with a modifier key, links that open another tab or download a file, and links to
  another part of the same page are left alone. If another submit listener cancels the
  replayed submit, or the form no longer passes validation, the page stays open and still
  guarded.
- An htmx request whose target contains the form, such as a boosted link or a button that
  replaces the main content, waits in `htmx:confirm` and is issued when the form is clean.
  The save itself, and requests whose target does not contain the form, are never held.
- Closing the tab, reloading or typing an address cannot be held. The guard sends a pending
  save and asks the browser to show its own "leave this page?" dialog.

**When a hold ends.** When every form is clean, the navigation goes ahead. When a save failed,
or the hold has lasted `:hold-timeout` seconds (10 by default), the guard shows a bar with
**Leave without saving** and **Stay**. Stay keeps the page and marks a save still in flight
as failed; Escape is Stay. So a save that never finishes cannot keep the user on the page.
A save whose response replaces its own form (`hx-swap="outerHTML"`) counts as answered.

**Back and forward are not held.** htmx restores a page from its history after the address
has already changed. The guard sends a pending save at once and lets the page change. A save
already sent is still answered. If it fails, the guard adds the notice "Your last change on
the previous page was not saved." The change is reported, not retried. For that notice to be
seen, `notice-region` must be outside the element htmx's history restore replaces: mark the
main content `hx-history-elt`, as above, and put the region outside it. A form that was
saving when the user typed again, and then went back, loses the newer change, because htmx
drops a queued request whose element has left the page; the guard reports it with the same
notice. A navigation the guard was holding when the user went back is dropped. Going forward
again restores the form from htmx's history cache, where it still read `saving`; the guard
marks it `clean` or `failed` from the outcome of its last save, which it keeps by the form's
`id`, or else its `hx-post`, `hx-put` or `hx-patch` URL.

**Failures are shown.** `notice-region`'s script shows a notice for a failed save, except
one that htmx aborted. For an abort, and where the region would not show a notice, because
the form is inside `data-hyperion-notices="off"` or the region has `:htmx-errors nil`, the
guard adds its own notice, so a failed save is never silent. The next keystroke sends a new
save.

**Text and Content-Security-Policy.** The bar's text and the guard's notices are
`:guard/unsaved`, `:guard/failed`, `:guard/lost`, `:guard/leave` and `:guard/stay`, from
`:locale` and `:source`, in English when a key is missing. `:nonce` puts a nonce on the
script; `:script nil` writes none, for an app that serves `guard-script` itself.

## Static files + HTTP caching (`hyperion/static`)

`file-response` maps a URL path onto a file under a root directory, refusing `..`
traversal and inferring the content type from the extension. The body is the **open file
stream** of the file it checked, not a pathname (#314). `file-response` opens the file, asks
the operating system which file the open handle actually refers to, and serves it only when
that path is still under the root. A directory swapped for a symbolic link between the
check and the open therefore cannot make it serve a file outside the root. `file-response`
sets no `Content-Length`; the server takes it from the open stream.

**What each backend does with it differs, and it is worth knowing which you are on.** The
native `:uv` server declares `Content-Length` from the stream and copies it to the socket in
bounded pieces (`hyperion/server-uv:*file-chunk-bytes*`, 64 KiB), so a large download costs
one piece of memory rather than the whole file. It does not use `sendfile` (pre-publication
issue 313; `sendfile` on `:uv` is PLANNED). On Clack backends, `hyperion:wrap-streaming-body`
turns the stream into a writer loop of 64 KiB pieces with `Content-Length` taken from the
stream: Hunchentoot sends that length, and Woo and `hyperion/clack-handler-uv` send the
file chunked, without `Content-Length`. Every server closes the stream after the response. A `HEAD` request that
reaches `file-response` directly gets the file's length and no body, and the server closes the
stream. A `HEAD` request answered through `hyperion/router`'s GET route has its body removed
by the router, which closes the stream; that response carries no file length, as before.

```lisp
(static:file-response #p"/srv/app/resources/public/" (getf env :path-info))
;; => (200 (:content-type "text/css" :etag "\"8f3e9a1-4d2\""
;;          :last-modified "Sun, 26 Jul 2026 21:14:03 GMT"
;;          :cache-control "public, max-age=3600")
;;     #<SB-SYS:FD-STREAM for "file /srv/app/resources/public/app.css" {…}>)
```

Every response carries **cache validators** and a **policy**, because without them a
browser cannot revalidate and refetches every asset on every navigation — and an edge/CDN
that sees no explicit policy falls back to the platform default (often `private`) and
caches nothing. The default `public, max-age=3600` is deliberately `public` so it
*overrides* such a default.

Pass the request `env` and conditional requests are answered properly:

```lisp
(static:file-response root path :env env)
;; client sent If-None-Match / If-Modified-Since and is still current
;; => (304 (:etag … :last-modified … :cache-control …) nil)   ; no body
```

That 304 is where the bandwidth is actually saved. `If-None-Match` wins over
`If-Modified-Since` when both are present (RFC 9110): an ETag is an exact identity check,
while a date has one-second resolution and cannot distinguish two writes in the same second.

Tuning the policy per route:

```lisp
;; long-lived, never revalidated — ONLY for content-addressed URLs, where the
;; filename carries a hash of the bytes, so a change is a different URL
(static:file-response root path :env env
                      :cache-control static:*immutable-cache-control*)  ; 1 year, immutable

(static:file-response root path :env env :cache-control "no-cache")     ; always revalidate
(static:file-response root path :env env :cache-control nil)            ; emit no header
```

Rebind `static:*cache-control*` to change the app-wide default. The ETag is derived from
mtime + size, so it changes whenever the bytes are rewritten without hashing file contents
on every request. *(Fingerprinted asset URLs — generating the hashed names — belong to the
asset-pipeline work on the board; the `immutable` policy above is the half that exists.)*

## Interceptors, reimagined — the request→response cycle as a typed value

Hyperion's pipeline (`hyperion/interceptor`) is **Pedestal's idea** — middleware is
just data in the request→response cycle — made a **compile-time-checked, parametric
Coalton value**. One pipeline shape serves HTTP *and* agentic-AI contexts; a
mis-wired chain doesn't type-check. (Depth + the design rationale:
`docs/interceptors-design.md` and the vision doc's "Interceptors, reimagined.")

**The pieces.**
- `Flow` — a stage's outcome over a context `:c`: `(Proceed c)`, `(Halt c)` (stop
  entering; unwind now), `(Failure msg c)`.
- `Interceptor` — a named pair of stage functions over `:c`: `enter` (forward),
  `leave` (reverse). Build one with `on-enter` / `on-leave` (the missing side is the
  identity), or the 3-arg `Interceptor` constructor.
- `execute chain ctx` — run `enter` forward, then `leave` in reverse, threading the
  context and short-circuiting on `Halt`/`Failure`. **Pure.**

```lisp
;; a context is any type; here a checked HTTP/agent/whatever record :c
(interceptor:execute
  (list (interceptor:on-enter "locale" #'resolve-locale-stage)
        (interceptor:on-enter "auth"   #'require-session)
        secure-headers)                 ; an Interceptor with both enter & leave
  ctx0)
```

**Effects at the edge** — `execute-effect chain effect ctx`. Real stages want to
*do IO* (call an LLM, hit a DB, sign a JWT). Keep the pipeline pure and put the one
impure pivot **between the phases**: run `enter`; if it Proceeds, perform `effect`
(a `:c -> :c` supplied by the CL shell); then unwind `leave`. A `Halt`/`Failure` in
`enter` **skips the effect** — a guard that rejects the request never spends it.

```lisp
;; Elise's crisis guardrail as a chain around the LLM turn (the edge effect):
;;   enter  "non-blank" : Halt on empty input (skip the LLM entirely)
;;   EFFECT            : run the agent turn (input -> reply)   <- the impure pivot
;;   leave  "annotate" : on the crisis flag, append resources to the reply
(interceptor:execute-effect chain
                            (fn (turn) (with-reply turn (run-turn (turn-input turn))))
                            (make-turn input ""))
```

The same chain runs pure (`execute`) or effectful (`execute-effect`) — the effect is
a parameter, so it's equally the **server handler** and the **client round-trip**;
only *where the middle is* differs. The context is a plain value threaded through
(every stage returns a new one), which is exactly where **aion's persistent data
structures** slot in later without changing anything above the context type.

## Porting HTML → Spinneret

Have HTML written for HTML proper — a Bulma template, a component from a CSS kit —
and want it in Hyperion's all-Spinneret world? `hyperion/import` converts a snippet
to Spinneret s-expressions you paste into a `spinneret:with-html`. It's a **separate,
Plump-only system** (no framework load just to convert markup):

```lisp
(ql:quickload :hyperion/import)

(princ (hyperion/import:html->spinneret
        "<div class=\"box\"><button class=\"button is-primary\"
                                    hx-post=\"/ui/go\">Send</button></div>"))
;; =>
;; (:div :class "box"
;;  (:button :class "button is-primary" :hx-post "/ui/go" "Send"))
```

- `html->spinneret` returns pasteable **source** (pretty-printed, lowercase);
  `html->spinneret-forms` returns the raw **forms** for programmatic use.
- Elements → `(:tag :attr "v" … children)`; text → strings (insignificant whitespace
  dropped — pass `:whitespace :preserve` to keep it); boolean attrs (`autofocus`) →
  `:attr t`; `<script>`/`<style>` content → `(:raw "…")` (never escaped);
  `<!doctype>` → `(:doctype)`; comments dropped.
- **Limitations:** attribute order is normalized (class/id first); exotic attribute
  names (`@click`, `:class`, `hx-on:click` — Alpine/Vue) emit as escaped keywords and
  may want a hand touch-up. Treat the output as a faithful starting point, not a
  style-perfect transcription — then wire in `(li18n:t* …)` for copy and the typed
  HTMX helpers where it earns it.

## Framework attributes (`hx-`, `x-`, `@`, `_`) — no Spinneret warnings

Spinneret validates attribute names against the HTML spec **while macroexpanding** and
warns on anything it doesn't recognize (`HX-POST is not a valid attribute for <INPUT>`).
Its escape hatch is a prefix allow-list, and Hyperion registers the client-framework
prefixes for you when it loads — so HTMX, Alpine, and hyperscript attributes just work:

| prefix | for |
| --- | --- |
| `hx-` | HTMX core |
| `ws-`, `sse-` | HTMX websocket / SSE extensions |
| `x-` | Alpine.js (`:x-data`, `:x-model`, `:x-text`) |
| `@` | Alpine/Vue event shorthand (`:@click.away`) |
| `_` | _hyperscript |
| `data-`, `aria-` | (Spinneret defaults) |

Using another client framework? Add its prefix — **at compile time**, since validation
happens during macroexpansion, so the call must be evaluated before the templates that
need it are compiled:

```lisp
(eval-when (:compile-toplevel :load-toplevel :execute)
  (hyperion/html:allow-attribute-prefix "ng-"))   ; matching is case-insensitive
```

The full set lives in `hyperion/html:*client-attribute-prefixes*`; it is pushed onto
`spinneret:*unvalidated-attribute-prefixes*`.

## See also

- `docs/editor-setup.md` — editor/REPL setup.
- [Roadmap board](https://github.com/orgs/codelisperer/projects/1) /
  [`label:pkg:hyperion`](https://github.com/codelisperer/ouranos/issues?q=is%3Aissue+is%3Aopen+label%3A%22pkg%3Ahyperion%22)
  — current status and planned work.
- [`../../docs/wiki/Framework-Hyperion.md`](../../docs/wiki/Framework-Hyperion.md) — the
  design narrative and open questions.
- `docs/adr/` — architecture decisions; `docs/*-design.md` — design notes.
- `CLAUDE.md` — the project constitution.
