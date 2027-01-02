;;;; hyperion.asd --- system definitions for Hyperion
;;;;
;;;; Hyperion: a full-stack web framework for Common Lisp -- HTMX-first, a live
;;;; hot-reload dev loop, Parenscript for JS (no Node), a CSS DSL, and a typed
;;;; core in Coalton with an effectful CLOS/Spinneret shell. Generic components
;;;; and industrial HTMX wiring only; never domain-specific components.

;;; --- Hunchentoot without SSL, on every platform (#249, #115, #337) ----------------------
;;;
;;; No system in this tree depends on Hunchentoot any more (#373): the tree's suites and
;;; examples serve on hyperion/server-uv. An APP may still add clack-handler-hunchentoot to
;;; its own :depends-on and select it (hyperion/docs/user-guide.md, "Choosing a server"), and
;;; this form decides how that Hunchentoot is built.
;;;
;;; Hunchentoot is built without its SSL support, so it does not load cl+ssl and OpenSSL. A
;;; desktop bundle that loaded OpenSSL at build time reopens it by path at startup, and quits
;;; before `main' on any machine without that copy: on Windows, which ships no OpenSSL (#249),
;;; and on a Mac without Homebrew, measured on #332. TLS belongs in front of the app (#125), so
;;; only that unused half is dropped. HTTPS requests the application makes are unaffected by
;;; this: they go through aion/http-client, which on macOS and Linux still loads cl+ssl itself
;;; when an app uses it. An app that does want Hunchentoot's SSL acceptor removes the feature
;;; before hunchentoot.asd is read.
;;;
;;; WHY HERE. `:hunchentoot-no-ssl' has to be on *FEATURES* before hunchentoot.asd is read,
;;; because that file decides at read time whether Hunchentoot depends on cl+ssl, and its
;;; sources test the feature with reader conditionals. ASDF reads this file when it first
;;; resolves "hyperion", so an app that lists "hyperion" (or a system that depends on it)
;;; before clack-handler-hunchentoot in its :depends-on gets the feature. An app that lists
;;; the handler first pushes the feature itself. The same form is at the top of
;;; praxeon/praxeon.asd, for an app whose first dependency is a praxeon system.
(pushnew :hunchentoot-no-ssl *features*)

;;; dexador without cl+ssl on macOS (#905): see the same form at the top of aion/aion.asd. It is
;;; repeated here because this file names dexador, and ASDF may resolve that dependency before it
;;; reads aion.asd.
#+os-macosx (pushnew :dexador-no-ssl *features*)

(defsystem "hyperion"
  :description "A full-stack, HTMX-first web framework for Common Lisp (Coalton core)."
  :author "Bob <eternal.recursion@proton.me>"
  :license "MIT"
  :version "0.0.0"
  :depends-on ("coalton"
               "hyperion/http1"                       ; the reason-phrase table (#372); Coalton only
               "hyperion/sidecar"                    ; dev:serve and dev:watch start the app's dev sidecars (#700)
               "aion/log"                             ; neutral logging facade (leftward dep
               "aion/dynamic"   ; carries the request context across a thread (#158))
               "aion/interceptor"                     ; the typed pipeline (pre-publication issue 177; was a file here)
               "aion/random"                          ; CSPRNG for session ids (pre-publication issue 95) -- NOT cl:random
               "alexandria"
               "bordeaux-threads"                     ; hyperion/session store locks
               "clack"
               "spinneret"
               "parenscript"
               "quri"
               "com.inuoe.jzon"                       ; hyperion/http JSON
               "3bmd" "3bmd-ext-code-blocks"          ; hyperion/markdown
               ;; pre-publication issue 238: the port preflight connects rather than binds. An SBCL contrib,
               ;; so no external dependency -- but DECLARED, because it was reaching
               ;; hyperion only transitively through clack/usocket, and this tree has
               ;; already been bitten once by relying on that (flexi-streams).
               (:require "sb-bsd-sockets"))
  ;; NO HTTP BACKEND HERE, deliberately (pre-publication issue 139; ECOSYSTEM decisions log, 2026-08-05).
  ;;
  ;; This system used to depend on a CLACK HANDLER per platform -- clack-handler-woo on
  ;; Unix, clack-handler-hunchentoot on Windows. Woo binds libev through CFFI at LOAD time,
  ;; so every image that loaded hyperion held an open libev handle whether or not it ever
  ;; served a request; SBCL reopens recorded shared objects at startup, and every Linux
  ;; desktop bundle therefore died before `main` with `Error opening shared object
  ;; "libev.so.4"`. ADR-0011 decided against that a week before pre-publication issue 139 and was never
  ;; implemented at this level.
  ;;
  ;; A framework does not get to choose the application's HTTP server, so the APP declares
  ;; the backend it wants, and hyperion/server:default-server picks from what the image
  ;; actually loaded. The native server, hyperion/server-uv, is the default and the one the
  ;; tree's own suites and examples use (#710, #373). Core still does not depend on it,
  ;; because it needs a built libuv and core must load without a C toolchain.
  ;;
  ;; An app that wants Woo or Hunchentoot instead adds the CLACK HANDLER system to its own
  ;; :depends-on (clack-handler-woo, clack-handler-hunchentoot), not the bare server:
  ;; `clackup` resolves :woo / :hunchentoot through clack.handler.<name>, which lives in the
  ;; handler system, and depending on the raw server leaves Clack to lazy-load the handler
  ;; at runtime, which fails with "... is unknown handler" wherever that system was never
  ;; fetched. hyperion/docs/user-guide.md, "Choosing a server", says how to select it.
  :serial t
  :components ((:module "src"
                :serial t
                :components ((:file "packages")
                             (:file "output")
                             (:file "htmx")     ; typed HTMX vocabulary (Coalton)
                             (:file "path")     ; path templates + matching (Coalton)
                             (:file "html")     ; rendering the vocabulary (CL)
                             (:file "proxy")    ; the client's address behind a trusted proxy (#381)
                             (:file "logging")  ; request id + request logging
                             (:file "security-headers") ; default security headers (#119)
                             (:file "server")   ; configurable Clack backend
                             (:file "http")     ; request/response utils
                             (:file "router")   ; URL dispatch over the typed paths (CL)
                             (:file "session")  ; cookie-based HTTP sessions + store
                             (:file "csrf")     ; the CSRF refusal (ADR-0019, pre-publication issue 280)
                             (:file "ratelimit") ; 429 for auth routes (#297); after csrf, whose body cache it uses
                             (:file "channel")  ; broadcast log + per-reader cursors (fan-out)
                             (:file "feed")     ; latest-per-key at a subscriber's rate (ADR-0016)
                             (:file "sse")      ; feed -> EventSource, the ADR-0016 consumer
                             ;; The generated rules load BEFORE the evaluator that reads
                             ;; them: +CLDR-PLURAL-RULES+ is a defparameter, and a forward
                             ;; reference to it is a full WARNING, which the gate treats as
                             ;; a build failure.
                             (:module "vendor"
                              :components ((:file "cldr-plurals")))  ; GENERATED, pinned
                             (:file "plural")   ; CLDR operand model + rule evaluator
                             (:file "i18n")     ; locale dictionaries + negotiation
                             (:file "page-meta") ; Open Graph + Twitter-card tags (#821); after i18n
                             (:file "consent")  ; cookie/tracking consent (GDPR/ePrivacy)
                             (:file "notice")   ; in-page notices; htmx error responses shown (#980)
                             (:file "unsaved")  ; the unsaved-changes guard for autosave forms; uses notice's region (#982)
                             (:file "appearance") ; theme, contrast and look, and the --hy-* tokens (#981)
                             (:file "static")   ; static asset serving
                             (:file "markdown-blocks") ; its blocks: lists, tables, quotes, code
                             (:file "markdown") ; Markdown -> HTML (safe by default)
                             (:file "js")       ; Parenscript (poller + helpers)
                             (:file "dev")      ; hot-reload dev loop
                             (:file "hyperion"))))
  :in-order-to ((test-op (test-op "hyperion/tests"))))

;;; HTML -> Spinneret converter (a dev-time porting aid). Standalone: it only needs
;;; Plump, so `(ql:quickload :hyperion/import)` is fast and doesn't compile the whole
;;; framework just to convert a snippet.
(defsystem "hyperion/import"
  :description "Convert HTML snippets to Spinneret s-expressions (porting aid)."
  :author "Bob <eternal.recursion@proton.me>"
  :license "MIT"
  :depends-on ("plump")
  :serial t
  :components ((:file "src/import")))

;;; Vendored browser assets -- htmx, Alpine.js and Bulma -- compiled INTO the fasl as
;;; literal octet vectors and served from memory, so a desktop bundle works with no
;;; network and no files to copy beside the binary (pre-publication issue 123, ADR-0013). Opt-in: ~770K of
;;; literals is not a cost to impose on an app that ships its own CSS.
;;;
;;; The vendored files are listed as static-file components in SERIAL order, before the
;;; source that embeds them, so touching one recompiles the embedding instead of leaving
;;; a stale literal in the fasl. `scripts/check-assets.lisp` proves the bytes still match
;;; `assets/vendor/ASSETS.pin`.
;;; --- http1: the HTTP/1.1 parser, pure and dependency-free ------------------
;;;
;;; Its own system, depending on NOTHING but coalton -- not even on `hyperion'. That is what
;;; keeps it inside scripts/verify-tree.lisp, which deliberately excludes aion/uv* because
;;; those need a C toolchain. The most security-critical code in the tree must sit inside the
;;; checker AGENTS.md names as the standard of evidence, so the parser cannot live in the
;;; transport system. See docs/adr/0015-ring-calling-convention-without-clack.md.

(defsystem "hyperion/http1"
  :description "HTTP/1.1 request-head parsing as a total function (Coalton core)."
  :author "Bob <eternal.recursion@proton.me>"
  :license "MIT"
  :depends-on ("coalton")
  :serial t
  :components ((:module "src/http1"
                :serial t
                :components ((:file "packages")
                             (:file "parser")
                             (:file "encoder"))))
  :in-order-to ((test-op (test-op "hyperion/http1/tests"))))

(defsystem "hyperion/http1/tests"
  :description "Test suite for hyperion/http1."
  :depends-on ("hyperion/http1" "fiveam")
  :serial t
  :components ((:module "tests/http1"
                :serial t
                :components ((:file "parser-tests")
                             (:file "chunked-tests")
                             (:file "encoder-tests"))))
  :perform (test-op (o c) (uiop:symbol-call :hyperion/http1/tests :run-tests)))

;;; --- server-uv: the native HTTP server, on aion/uv ------------------------
;;;
;;; NOT :depends-on "hyperion", and that is the point rather than an oversight. This system
;;; needs the parser, the socket and the logger -- nothing from hyperion core -- and core
;;; still declares `clack'. Depending on it would drag Clack into the one system whose
;;; reason to exist is not needing it, so the native path could never be proven Clack-free.
;;; Selection (hyperion/server:default-server preferring this backend when the image has
;;; loaded it) is a later commit and belongs on the SERVER side of that seam, where the
;;; other backends are already chosen the same way (pre-publication issue 139).
;;;
;;; Native: needs a built vendor/libuv (scripts/build-libuv.lisp), so it is opt-in and sits
;;; in verify-tree's +UV-SYSTEMS+ rather than +SYSTEMS+ -- see the commentary there.

(defsystem "hyperion/server-uv"
  :description "A native HTTP/1.1 server for Ring handlers, on aion/uv (no Clack)."
  :author "Bob <eternal.recursion@proton.me>"
  :license "MIT"
  :depends-on ("hyperion/http1" "aion/uv/net" "aion/log" "aion/pool"
               "aion/uv"    ; server-uv.lisp calls uv: directly, not only through uv/net
               "aion/boundary"  ; the header list is checked before it enters the encoder (#110)
               "aion/dynamic")  ; unblock-interrupts, first in the worker-stopping thread (#541)
  :serial t
  :components ((:file "src/server-uv"))
  :in-order-to ((test-op (test-op "hyperion/server-uv/tests"))))

;;; WebSockets on server-uv (#376): the frames are parsed by aion/websocket, the connection
;;; is server-uv's after a 101. A system of its own so server-uv does not depend on the
;;; WebSocket code, and an application that does not use WebSockets does not load it.
(defsystem "hyperion/server-uv/websocket"
  :description "WebSockets (RFC 6455) on hyperion/server-uv (#376)."
  :author "Bob <eternal.recursion@proton.me>"
  :license "MIT"
  :depends-on ("hyperion/server-uv" "aion/websocket" "aion/log")
  :serial t
  :components ((:file "src/server-uv-websocket"))
  :in-order-to ((test-op (test-op "hyperion/server-uv/websocket/tests"))))

(defsystem "hyperion/server-uv/websocket/tests"
  :description "WebSockets on server-uv over real sockets, with a minimal client written in the suite (#376)."
  :author "Bob <eternal.recursion@proton.me>"
  :license "MIT"
  :depends-on ("hyperion/server-uv/websocket" "hyperion/server-uv" "aion/websocket"
               "hyperion/test-ports" "aion/pool" "fiveam" (:require "sb-bsd-sockets"))
  :serial t
  :components ((:module "tests/websocket"
                :components ((:file "server-uv-websocket-tests"))))
  :perform (test-op (o c) (uiop:symbol-call :hyperion/server-uv/websocket/tests :run-tests)))

;;; htmx's WebSocket extension on server-uv (#1551): a feed or channel sent to the page as HTML,
;;; and what the page sends with ws-send read as form values under its session. Opt-in, so an
;;; application that does not use WebSockets does not load it.
(defsystem "hyperion/htmx-ws"
  :description "Serve a feed or channel to htmx's WebSocket extension, and read what ws-send sends (#1551)."
  :author "Bob <eternal.recursion@proton.me>"
  :license "MIT"
  :depends-on ("hyperion" "hyperion/server-uv/websocket" "aion/websocket" "com.inuoe.jzon" "aion/log"
               "aion/dynamic" "bordeaux-threads")
  :serial t
  :components ((:file "src/htmx-ws"))
  :in-order-to ((test-op (test-op "hyperion/htmx-ws/tests"))))

(defsystem "hyperion/htmx-ws/tests"
  :description "hyperion/htmx-ws over real sockets, with the WebSocket suite's client (#1551)."
  :author "Bob <eternal.recursion@proton.me>"
  :license "MIT"
  :depends-on ("hyperion/htmx-ws" "hyperion" "hyperion/server-uv" "hyperion/server-uv/websocket"
               "hyperion/server-uv/websocket/tests" "aion/websocket" "fiveam"
               (:require "sb-bsd-sockets"))
  :serial t
  :components ((:module "tests/websocket"
                :components ((:file "htmx-ws-tests"))))
  :perform (test-op (o c) (uiop:symbol-call :hyperion/htmx-ws/tests :run-tests)))

(defsystem "hyperion/server-uv/tls"
  :description "HTTPS for hyperion/server-uv: certificate sets and a TLS transport over the mbedTLS aion/tls binds (#125)."
  :author "Bob <eternal.recursion@proton.me>"
  :license "MIT"
  ;; Opt-in, like aion/tls: hyperion/server-uv itself loads no TLS library, and only an app
  ;; that serves HTTPS loads this (ADR-0011). ironclad is already loaded through aion/tls's
  ;; aion/random; it hashes the certificate for the report.
  :depends-on ("hyperion/server-uv" "aion/tls" "aion/secret" "aion/log" "aion/uv"
               "aion/uv/net" "ironclad")
  :serial t
  :components ((:file "src/server-uv-tls"))
  :in-order-to ((test-op (test-op "hyperion/server-uv/tls/tests"))))

(defsystem "hyperion/server-uv/tls/tests"
  :description "Tests for HTTPS in hyperion/server-uv: real handshakes over real sockets, each with a refusing control."
  :author "Bob <eternal.recursion@proton.me>"
  :license "MIT"
  ;; aion/tls/tests for ISSUE-CRL: mbedTLS cannot write a CRL, and that suite has the one
  ;; encoder of them in the tree (#1452).
  ;; aion/uv for MAKE-LOOP, which one test wraps to make START fail while making its loops.
  :depends-on ("hyperion/server-uv/tls" "hyperion/server-uv" "aion/tls" "aion/tls/tests"
               "aion/secret" "aion/log" "aion/fs" "aion/uv" "hyperion/test-ports" "ironclad" "fiveam"
               (:require "sb-bsd-sockets"))
  :serial t
  :components ((:file "tests/server-uv-tls-tests"))
  :perform (test-op (o c) (uiop:symbol-call :hyperion/server-uv/tls/tests '#:run-tests)))

(defsystem "hyperion/clack-handler-uv"
  :description "A Clack handler for hyperion/server-uv: (clack:clackup app :server :uv) (#373, ADR-0020)."
  :author "Bob <eternal.recursion@proton.me>"
  :license "MIT"
  :depends-on ("hyperion/server-uv" "bordeaux-threads"
               "aion/dynamic" ; the delayed-response thread inherits the request's bindings (#158)
               "clack-socket") ; the protocol the :CLACK.IO socket implements, for websocket-driver (#376)
  :serial t
  :components ((:file "src/clack-handler-uv"))
  :in-order-to ((test-op (test-op "hyperion/clack-handler-uv/tests"))))

(defsystem "hyperion/clack-handler-uv/tests"
  :description "Clack's handler conformance cases, ported to FiveAM and run against :uv (#373, ADR-0020)."
  :author "Bob <eternal.recursion@proton.me>"
  :license "MIT"
  ;; clack for clackup and its release directory, whose test fixtures the cases read;
  ;; dexador is the client Clack's own suite uses, and usocket finds a free port as it does;
  ;; those three were already in the tree. aion/uv for uv-error, which tells a taken port
  ;; from other listen failures (#519).
  :depends-on ("hyperion/clack-handler-uv" "hyperion/server-uv" "aion/uv" "clack" "dexador"
               "usocket" "fiveam"
               ;; websocket-driver's server, run on :uv through the :CLACK.IO socket, and the
               ;; minimal WebSocket client of server-uv's WebSocket suite (#376). Test-only:
               ;; no system an app loads depends on websocket-driver.
               "websocket-driver-server" "hyperion/server-uv/websocket/tests")
  :serial t
  :components ((:file "tests/clack-handler-uv-tests")
               (:file "tests/clack-handler-uv-websocket-tests"))
  :perform (test-op (o c) (uiop:symbol-call :hyperion/clack-handler-uv/tests :run-tests)))

(defsystem "hyperion/server-uv/tests"
  :description "Tests for the native libuv HTTP server -- over a real socket, end to end."
  :author "Bob <eternal.recursion@proton.me>"
  :license "MIT"
  ;; sb-bsd-sockets is the CLIENT. Testing an HTTP server with an in-image call proves
  ;; nothing about framing, so every check here writes octets to a real TCP socket and
  ;; reads octets back.
  ;;
  ;; "hyperion" is here and deliberately NOT in hyperion/server-uv itself. The asymmetry is
  ;; the point: the SOURCE must not depend on core (core declares clack, and the native
  ;; path exists to not need it), while the SUITE must, because the thing commit 5 added is
  ;; precisely the seam BETWEEN them -- hyperion/server:start choosing and starting this
  ;; backend. A suite that could not load both could not test the join.
  :depends-on ("hyperion/server-uv" "hyperion" "aion/pool" "aion/uv"  ; server-uv-tests.lisp calls pool: and uv:
               "hyperion/test-ports"                                  ; and its deadline (#456)
               "aion/boundary"                                        ; and names its condition (#110)
               "aion/log"                                             ; and the log line #475's test reads
               "cffi"                                                 ; and allocates a raw libuv handle (#877)
               "hyperion/http1"                                       ; and the encoder it names (#110)
               "aion/uv/net"                                          ; and its connection class (#262)
               "aion/fs"                                              ; and the dev:serve test's temp root (#432), and its temporary directories (#515)
               "hyperion/desktop"                                     ; and run-app's :uv default (#472)
               "cons"                                                 ; and the web template it scaffolds (#472)
               "fiveam" "aion/test-threads" (:require "sb-bsd-sockets"))
  :serial t
  ;; server-uv-template-child.lisp is not a component: the template test loads it in a fresh sbcl.
  :components ((:file "tests/server-uv-tests")
               (:file "tests/server-uv-template-tests"))
  :perform (test-op (o c) (uiop:symbol-call :hyperion/server-uv/tests :run-tests)))

(defsystem "hyperion/assets"
  :description "Vendored htmx, its SSE and WebSocket extensions, Alpine.js and Bulma, embedded in the image, plus Bulma theming."
  :author "Bob <eternal.recursion@proton.me>"
  :license "MIT"
  :depends-on ("hyperion")
  :serial t
  :components ((:module "assets/vendor"
                :components ((:static-file "ASSETS.pin")
                             (:static-file "htmx.min.js")
                             (:static-file "alpine.min.js")
                             (:static-file "bulma.min.css")
                             (:static-file "htmx-sse.min.js")
                             (:static-file "htmx-ws.min.js")))
               ;; The tree's own component stylesheets (#489), embedded the same way.
               (:module "assets/components"
                :components ((:static-file "calendar.css")
                             (:static-file "kit.css")))
               (:file "src/assets"))
  :in-order-to ((test-op (test-op "hyperion/assets/tests"))))

(defsystem "hyperion/calendar"
  :description "A Monday-first month grid and a strip of consecutive days, as Spinneret components, with their date arithmetic and translated month and weekday names (#489)."
  :author "Bob <eternal.recursion@proton.me>"
  :license "MIT"
  :version "0.0.0"
  ;; hyperion for hyperion/i18n; aion/tz for TODAY in a zone. Its stylesheet is served by
  ;; hyperion/assets, which this system does not depend on, so an app that ships its own CSS
  ;; does not carry the vendored files.
  :depends-on ("hyperion" "aion/tz" "spinneret")
  :components ((:file "src/calendar"))
  :in-order-to ((test-op (test-op "hyperion/calendar/tests"))))

(defsystem "hyperion/calendar/tests"
  :description "Tests for hyperion/calendar: dates, translated names, and the rendered markup."
  :author "Bob <eternal.recursion@proton.me>"
  :license "MIT"
  :depends-on ("hyperion/calendar" "hyperion" "aion/tz" "spinneret" "fiveam")
  :components ((:file "tests/calendar-tests"))
  :perform (test-op (o c) (uiop:symbol-call :hyperion/calendar/tests :run-tests)))

;;; A desktop of floating windows on one page: the proof of concept for #1218. Coalton holds
;;; a window's state and the events that change it; the CL shell holds the windows, serves
;;; them and describes them to the inspector. It declares no HTTP server, as hyperion does not.
(defsystem "hyperion/desktop-ui"
  :description "A desktop of floating windows served as one page: movable, stackable, closable windows that are live objects in the image, with an inspector (#1218, proof of concept)."
  :author "Bob <eternal.recursion@proton.me>"
  :license "MIT"
  :version "0.0.0"
  ;; hyperion/assets for the vendored htmx the page loads.
  ;; aion/dynamic for unblock-interrupts, which a job's thread calls so it can be cancelled.
  :depends-on ("hyperion" "hyperion/assets" "aion/dynamic" "coalton" "spinneret" "parenscript")
  :serial t
  :components ((:module "src/desktop-ui"
                :serial t
                :components ((:file "state")       ; Coalton: state, events, apply-event
                             (:file "desktop")     ; CL: windows, rendering, routes, inspector
                             (:file "job-status")  ; Coalton: a job's status and its transitions
                             (:file "jobs"))))     ; CL: background jobs for windows
  :in-order-to ((test-op (test-op "hyperion/desktop-ui/tests"))))

(defsystem "hyperion/desktop-ui/tests"
  :description "Tests for hyperion/desktop-ui: the state function, the window records, the inspector, the routes, redefinition while running, and background jobs."
  :author "Bob <eternal.recursion@proton.me>"
  :license "MIT"
  :depends-on ("hyperion/desktop-ui" "hyperion" "spinneret" "fiveam")
  :components ((:file "tests/desktop-ui-tests"))
  :perform (test-op (o c) (uiop:symbol-call :hyperion/desktop-ui/tests :run-tests)))

(defsystem "hyperion/kit"
  :description "Generic collection-page components: page header, breadcrumbs, empty state, segmented control, toggle group, dialogs, the destructive confirm, the undo notice, the list toolbar, the properties panel, the appearance picker (#981), the dock panel (#67), the pane that docks, floats and minimizes (#1544), and labelled form fields (#1547)."
  :author "Bob <eternal.recursion@proton.me>"
  :license "MIT"
  :version "0.0.0"
  ;; Its stylesheet is served by hyperion/assets, which this system does not depend on, the
  ;; same arrangement as hyperion/calendar.
  ;; hyperion for hyperion/output, which compiles the components' Parenscript the way
  ;; hyperion/js does. hyperion/list for the toolbar, which reads a list's spec and state.
  :depends-on ("hyperion" "hyperion/list" "spinneret" "parenscript")
  :serial t
  :components ((:module "src/kit"
                :serial t
                :components ((:file "page")
                             (:file "toggle")
                             (:file "dialog")
                             (:file "toolbar")
                             (:file "panel")
                             (:file "dock")
                             (:file "pane")
                             (:file "appearance")
                             (:file "form"))))
  :in-order-to ((test-op (test-op "hyperion/kit/tests"))))

(defsystem "hyperion/kit/tests"
  :description "Tests for hyperion/kit: each component's roles, names and pressed state, read from the markup it writes."
  :author "Bob <eternal.recursion@proton.me>"
  :license "MIT"
  ;; plump parses the markup, so a test reads elements and attributes, not strings.
  ;; com.inuoe.jzon reads the HX-Trigger header back as JSON.
  :depends-on ("hyperion" "hyperion/kit" "hyperion/list" "spinneret" "plump" "fiveam"
               "com.inuoe.jzon")
  :components ((:file "tests/kit-tests"))
  :perform (test-op (o c) (uiop:symbol-call :hyperion/kit/tests :run-tests)))

(defsystem "hyperion/list"
  :description "Paging, sorting and filtering a list from the query string, against a spec the app declares: the state, the mnemosyne clauses, links, and the pager and sort-heading components (#488)."
  :author "Bob <eternal.recursion@proton.me>"
  :license "MIT"
  :version "0.0.0"
  ;; hyperion for hyperion/http, hyperion/i18n and hyperion/session. No database: the
  ;; clauses are plain data, and hyperion/list-db runs them.
  :depends-on ("hyperion" "spinneret")
  :components ((:file "src/list"))
  :in-order-to ((test-op (test-op "hyperion/list/tests"))))

(defsystem "hyperion/list/tests"
  :description "Tests for hyperion/list: the request can only choose among declared values, links keep other parameters, and the components' markup."
  :author "Bob <eternal.recursion@proton.me>"
  :license "MIT"
  :depends-on ("hyperion/list" "hyperion" "mnemosyne" "mnemosyne/sqlite" "mnemosyne/postgres" "spinneret" "fiveam")
  :components ((:file "tests/list-tests"))
  :perform (test-op (o c) (uiop:symbol-call :hyperion/list/tests :run-tests)))

(defsystem "hyperion/list-db"
  :description "FETCH-PAGE for hyperion/list: one page of rows and the total, through mnemosyne (#488)."
  :author "Bob <eternal.recursion@proton.me>"
  :license "MIT"
  :version "0.0.0"
  :depends-on ("hyperion/list" "mnemosyne")
  :components ((:file "src/list-db"))
  :in-order-to ((test-op (test-op "hyperion/list-db/tests"))))

(defsystem "hyperion/list-db/tests"
  :description "Tests for hyperion/list-db against SQLite in memory, and Postgres when MNEMOSYNE_TEST_PG_URL is set."
  :author "Bob <eternal.recursion@proton.me>"
  :license "MIT"
  :depends-on ("hyperion/list-db" "hyperion/list" "mnemosyne" "mnemosyne/sqlite" "mnemosyne/postgres" "fiveam")
  :components ((:file "tests/list-db-tests"))
  :perform (test-op (o c) (uiop:symbol-call :hyperion/list-db/tests :run-tests)))

(defsystem "hyperion/notifications"
  :description "In-app notifications: a store protocol and a memory store, NOTIFY with per-kind delivery to the list or the app's email function, the bell and list components, their router, and a prune job (#792)."
  :author "Bob <eternal.recursion@proton.me>"
  :license "MIT"
  :version "0.0.0"
  ;; hyperion for hyperion/http, i18n, router and csrf. aion/clock for the ids, aion/log for a
  ;; failed email. No database (hyperion/notifications-db) and no hermes: email is the app's
  ;; function, because nothing in the line depends on a satellite.
  :depends-on ("hyperion" "spinneret" "bordeaux-threads" "aion/clock" "aion/log")
  :components ((:file "src/notifications"))
  :in-order-to ((test-op (test-op "hyperion/notifications/tests"))))

(defsystem "hyperion/notifications/tests"
  :description "Tests for hyperion/notifications: the store protocol on the memory store, collapsing by group key, delivery per kind, the link check, the components' markup and the routes."
  :author "Bob <eternal.recursion@proton.me>"
  :license "MIT"
  :depends-on ("hyperion/notifications" "hyperion" "spinneret" "flexi-streams" "fiveam"
               "aion/schedule")   ; the prune job is run the way the docs define it
  :components ((:file "tests/notifications-tests"))
  :perform (test-op (o c) (uiop:symbol-call :hyperion/notifications/tests :run-tests)))

(defsystem "hyperion/notifications-db"
  :description "A mnemosyne store for hyperion/notifications, with the DDL for the app's migrations and a check that its tables exist (#792)."
  :author "Bob <eternal.recursion@proton.me>"
  :license "MIT"
  :version "0.0.0"
  ;; mnemosyne is to hyperion's left in the DAG; bordeaux-threads for the one-connection lock.
  :depends-on ("hyperion/notifications" "mnemosyne" "bordeaux-threads" "aion/log")
  :components ((:file "src/notifications-db"))
  :in-order-to ((test-op (test-op "hyperion/notifications-db/tests"))))

(defsystem "hyperion/notifications-db/tests"
  :description "Tests for hyperion/notifications-db against SQLite in memory, and Postgres when MNEMOSYNE_TEST_PG_URL is set."
  :author "Bob <eternal.recursion@proton.me>"
  :license "MIT"
  :depends-on ("hyperion/notifications-db" "hyperion/notifications" "mnemosyne" "mnemosyne/sqlite" "mnemosyne/postgres" "fiveam")
  :components ((:file "tests/notifications-db-tests"))
  :perform (test-op (o c) (uiop:symbol-call :hyperion/notifications-db/tests :run-tests)))

(defsystem "hyperion/sidecar"
  :description "Dev sidecars: helper processes, such as a webhook forwarder, started and stopped with a dev server (#700)."
  :author "Bob <eternal.recursion@proton.me>"
  :license "MIT"
  ;; aion/windows on Windows starts each sidecar suspended in a kill-on-close job object with no
  ;; console window (#700). Nothing here depends on hyperion, so hyperion can depend on this.
  :depends-on ("aion/log" "aion/secret" (:feature :win32 "aion/windows")
               "aion/dynamic"    ; unblock-interrupts, first in each sidecar thread (#541)
               "aion/retry")     ; the restart schedule is RETRY-DELAY's (#79)
  :components ((:file "src/sidecar"))
  :in-order-to ((test-op (test-op "hyperion/sidecar/tests"))))

(defsystem "hyperion/sidecar/tests"
  :description "Tests for hyperion/sidecar. Each sidecar is a child SBCL started with --eval."
  ;; hyperion/server-uv: the dev-server tests serve on :uv (#373), so this suite needs a built
  ;; libuv and runs in verify-tree's uv axis.
  :depends-on ("hyperion/sidecar" "hyperion" "hyperion/test-ports" "aion/secret" "aion/log" "log4cl" "fiveam"
               "hyperion/server-uv"
               ;; On Windows, for WIN32-ERROR, which the no-job test signals.
               (:feature :win32 "aion/windows"))
  :components ((:file "tests/sidecar-tests"))
  :perform (test-op (o c) (uiop:symbol-call :hyperion/sidecar/tests :run-tests)))

(defsystem "hyperion/test-ports"
  :description "Test support: a candidate port for a test server, and a retry when it is taken."
  :author "Bob <eternal.recursion@proton.me>"
  :license "MIT"
  ;; Shared by hyperion/tests and hyperion/assets/tests, which each had an identical copy
  ;; of the helper (#159). Depends on hyperion for the PORT-IN-USE condition it handles.
  :depends-on ("hyperion" (:require "sb-bsd-sockets"))
  :components ((:file "tests/ports")))

(defsystem "hyperion/assets/tests"
  :description "Tests for the vendored-asset embedding and Bulma theming."
  :author "Bob <eternal.recursion@proton.me>"
  :license "MIT"
  ;; ironclad is a TEST-time dependency only -- it is what lets the suite prove the
  ;; embedded bytes hash to the pinned sha256. hyperion/assets itself ships no crypto.
  ;; hyperion/server-uv likewise: pre-publication issue 148's regression test serves the assets over a
  ;; real socket, because the bug was invisible to every in-image check. It used to be
  ;; Hunchentoot; the tree's suites serve on :uv since #373, so this suite needs a built libuv
  ;; and runs in verify-tree's uv axis.
  :depends-on ("hyperion/assets" "hyperion"   ; assets-tests.lisp calls router: and server:
               "hyperion/test-ports" "fiveam" "ironclad" "hyperion/server-uv"
               ;; kit-browser-tests runs hyperion/kit's dialogs in the smoke page's browser (#981).
               "hyperion/kit" "hyperion/list" "spinneret"
               ;; The browser the smoke pages run in is found by aion/cdp's FIND-BROWSER (#1028).
               "aion/cdp"
               ;; ws-browser-tests serves htmx's WebSocket extension with it (#1551).
               "hyperion/htmx-ws"
               (:require "sb-bsd-sockets"))
  :serial t
  :components ((:file "tests/assets-tests")
               (:file "tests/htmx-smoke-tests")
               ;; after htmx-smoke-tests, whose browser helpers it uses (#980)
               (:file "tests/notice-smoke-tests")
               ;; the unsaved-changes guard, driven through aion/cdp (#982)
               (:file "tests/unsaved-browser-tests")
               (:file "tests/kit-browser-tests")    ; uses the smoke page's browser helpers
               ;; the pane that docks, floats and minimizes, driven through aion/cdp (#1544)
               (:file "tests/pane-browser-tests")
               ;; htmx's SSE extension against sse-response, driven through aion/cdp (#1479)
               (:file "tests/sse-browser-tests")
               ;; htmx's WebSocket extension against hyperion/htmx-ws; after the SSE file,
               ;; whose %SSE-SHOWS it uses (#1551)
               (:file "tests/ws-browser-tests"))
  :perform (test-op (o c) (uiop:symbol-call :hyperion/assets/tests :run-tests)))

;;; Durable session store, backed by mnemosyne. A separate system so hyperion core keeps
;;; no database dependency; this aux system depends on mnemosyne (a leftward dep in the DAG:
;;; mnemosyne is left of hyperion). `(ql:quickload :hyperion/session-db)` to use it.
;;; Desktop capability: run a Hyperion app as a native OS-webview window (ADR-0008). Its
;;; own aux system so hyperion core stays webview-free -- only a desktop app pulls it. Pure
;;; CL here (sb-bsd-sockets for the free port + readiness); the native launcher is an
;;; out-of-process C binary built separately (see hyperion-view/). `(ql:quickload
;;; :hyperion/desktop)` to use it.
(defsystem "hyperion/view/tests"
  :description "hyperion-view's argument contract, asserted headlessly (pre-publication issue 276)."
  :author "Bob <eternal.recursion@proton.me>"
  :license "MIT"
  ;; DEPENDS ON hyperion/desktop, not on nothing: the suite resolves the launcher through
  ;; desktop:default-launcher rather than rebuilding that logic, so if resolution moves
  ;; the suite moves with it instead of quietly testing a path nobody uses.
  :depends-on ("aion/fs" "aion/platform" "hyperion/desktop" "fiveam"   ; view-tests.lisp compares with aion/platform (#416)
               "aion/test-http")   ; the pages a real window with --dialogs loads, on CI (#986)
  :serial t
  :components ((:file "tests/view-tests"))
  :perform (test-op (o c) (uiop:symbol-call :hyperion/view/tests :run-tests)))

(defsystem "hyperion/desktop"
  :description "Run a Hyperion app as a native desktop window (out-of-process OS webview)."
  :author "Bob <eternal.recursion@proton.me>"
  :license "MIT"
  :depends-on ("hyperion" "hyperion/sidecar" "aion/platform" "aion/log" (:require "sb-bsd-sockets")
               ;; ShellExecuteW for the :browser shell, so no URL passes through cmd (#851)
               (:feature :win32 "aion/windows"))
  :serial t
  :components ((:file "src/desktop")
               ;; #986: the native dialogs' request, checked and rendered for a page
               (:file "src/desktop-dialogs")))

;;; The desktop self-updater (ADR-0010, pre-publication issue 76). An aux system: only a desktop app pulls it,
;;; and hyperion core stays free of crypto and of an HTTP client.
;;;
;;; PROMOTED from the client half of a consuming app that ships an updater to real users,
;;; rather than written fresh -- so the shape is one that has met a production release
;;; cycle. What changed on the way in is recorded in src/update/packages.lisp.
;;;
;;; `(ql:quickload :hyperion/update)` to use it.
(defsystem "hyperion/update"
  :description "Desktop self-update: signed manifest, anti-rollback, stage-and-swap."
  :author "Bob <eternal.recursion@proton.me>"
  :license "MIT"
  :version "0.0.0"
  ;; aion/signature for Ed25519 (pre-publication issue 75/pre-publication issue 208), aion/platform for the manifest key (pre-publication issue 206 --
  ;; the client must look artifacts up under exactly the name the build script filed them
  ;; under), aion/http-client for the one outbound call, jzon for the manifest. NO NEW
  ;; EXTERNAL DEPENDENCY: every one of these is already in the tree.
  ;; cl-base64 because a detached `.sig' is base64 TEXT, not raw bytes -- the format
  ;; `scripts/update-manifest.lisp' writes. Already in the tree (aion/signature encodes
  ;; keys with it), so this widens where it is used rather than what is pulled in.
  ;; aion/random because the staging directory's name must be UNGUESSABLE, not merely
  ;; unique: a verified installer is written there and then executed from there, so anyone
  ;; who can predict the path can create it first. pre-publication issue 95's guard over hyperion/src forbids
  ;; cl:random for exactly this reason and caught the first version of it. No new external
  ;; dependency -- ironclad already arrives with aion/signature.
  :depends-on ("aion/fs" "coalton" "aion/signature" "aion/platform" "aion/http-client"
               ;; dexador is GONE from this line (pre-publication issue 332). It was here for the local
               ;; transport this file used to carry; pre-publication issue 223 (0c65c72) moved that
               ;; contract into `aion/http-client', so the HTTP call is now made
               ;; through the shared client and nothing here names dexador. It still
               ;; arrives transitively, which is the point: declared where it is used.
               "aion/random" "com.inuoe.jzon" "cl-base64"
               "aion/private-directory"   ; the staging directory's permissions, set and checked (#1618)
               ;; sb-posix for the Linux strategy (#251): chmod, link and rename(2), which the
               ;; AppImage replacement needs and CL does not provide, and for the private
               ;; staging directory. Unix only, as in cons: SBCL's Windows sb-posix is thinner,
               ;; and nothing on Windows calls it. An SBCL contrib, so nothing is installed.
               (:feature :unix (:require "sb-posix")))
  :serial t
  :components ((:module "src/update"
                :serial t
                :components ((:file "packages")
                             (:file "version")
                             (:file "state")
                             (:file "client"))))
  :in-order-to ((test-op (test-op "hyperion/update/tests"))))

(defsystem "hyperion/update/tests"
  :description "The updater's typed core: version algebra and the update decision."
  :author "Bob <eternal.recursion@proton.me>"
  :license "MIT"
  ;; aion/signature is a TEST-time dependency for the client suite: it generates a real
  ;; keypair per run and signs real bytes, because a suite that stubs the verification it
  ;; exists to prove is the shape of defect this tree keeps finding.
  ;; sb-bsd-sockets so the HTTP backend can be tested against a socket that actually
  ;; answers. The contract under test there is between this client and DEXADOR -- a
  ;; 404 is a status Dexador SIGNALS rather than returns -- and no CLOS stub standing
  ;; in for a source can state it (pre-publication issue 332). An SBCL contrib, so nothing new is pulled in.
  :depends-on ("aion/fs" "hyperion/update" "aion/platform"   ; update-client-tests.lisp calls platform:
               "aion/random"   ; ...and aion/random:random-hex, for a fresh ACL test directory (#166)
               "aion/private-directory"   ; the Windows access lists the staging tests read back
               "fiveam" "aion/signature" "cl-base64"
               (:require "sb-bsd-sockets")
               ;; sb-posix for update-appimage-tests.lisp, which checks file modes and makes a
               ;; directory read-only (#251). An SBCL contrib; Unix only, like its tests.
               (:feature :unix (:require "sb-posix")))
  :serial t
  :components ((:file "tests/update-tests")
               (:file "tests/update-client-tests")
               (:file "tests/update-appimage-tests"))
  :perform (test-op (o c) (uiop:symbol-call :hyperion/update/tests :run-tests)))

(defsystem "hyperion/update-ui"
  :description "The updater's visible half: the poll, the banner and its two controls (pre-publication issue 333)."
  :author "Bob <eternal.recursion@proton.me>"
  :license "MIT"
  :version "0.0.0"
  ;; BOTH, and that is why this is its own system rather than files added to either.
  ;; `hyperion/update' deliberately does not depend on `hyperion': the check is usable from
  ;; a CLI or a headless service, and folding routes and Spinneret into it would put a web
  ;; framework on the load path of every consumer that only wanted to know whether a newer
  ;; build exists. Folding the updater into `hyperion' would be worse in the other
  ;; direction -- dexador and jzon for every app that renders a page. No new external
  ;; dependency either way; nothing in the tree depends on this system.
  :depends-on ("hyperion" "hyperion/update")
  :serial t
  :components ((:file "src/update-ui"))
  :in-order-to ((test-op (test-op "hyperion/update-ui/tests"))))

(defsystem "hyperion/update-ui/tests"
  :description "The update surface: the routes exist, the banner renders, and the poll survives."
  :author "Bob <eternal.recursion@proton.me>"
  :license "MIT"
  :depends-on ("hyperion/update-ui" "hyperion" "hyperion/update" "fiveam"  ; update-ui-tests.lisp calls both
               ;; The client suite's signed-manifest fixtures, so the router tests for #301 sign
               ;; real manifests with a real key instead of a second copy of that code. Loading
               ;; the system defines its tests; it does not run them.
               "hyperion/update/tests")
  :serial t
  :components ((:file "tests/update-ui-tests"))
  :perform (test-op (o c) (uiop:symbol-call :hyperion/update-ui/tests :run-tests)))

(defsystem "hyperion/session-db"
  :description "A mnemosyne-backed backend for hyperion/session's STORE protocol (durable sessions)."
  :author "Bob <eternal.recursion@proton.me>"
  :license "MIT"
  :depends-on ("hyperion" "mnemosyne" "aion/log")
  :serial t
  :components ((:file "src/session-db"))
  :in-order-to ((test-op (test-op "hyperion/session-db/tests"))))

(defsystem "hyperion/session-db/tests"
  :description "Integration tests for the mnemosyne-backed session store (in-memory SQLite)."
  :author "Bob <eternal.recursion@proton.me>"
  :license "MIT"
  :depends-on ("hyperion/session-db" "hyperion" "mnemosyne" "mnemosyne/sqlite" "mnemosyne/postgres" "fiveam")  ; session-db-tests.lisp calls both
  :serial t
  :components ((:file "tests/session-db-tests"))
  :perform (test-op (o c) (uiop:symbol-call :hyperion/session-db/tests :run-tests)))

;;; The routes an app mounts for aion/oauth sign-ins (#527): the page the browser returns to, and
;;; the app's client ID metadata document.
(defsystem "hyperion/forwarding"
  :description "A page that sends the browser on to another site, for the answer to a form POST (#1181)."
  :author "Bob <eternal.recursion@proton.me>"
  :license "MIT"
  :depends-on ()
  :components ((:file "src/forwarding"))
  :in-order-to ((test-op (test-op "hyperion/oauth/tests"))))

(defsystem "hyperion/oauth"
  :description "The routes an app mounts for aion/oauth sign-ins: the return page and the client metadata document (#527)."
  :author "Bob <eternal.recursion@proton.me>"
  :license "MIT"
  :depends-on ("hyperion" "hyperion/forwarding" "aion/oauth" "aion/log")
  :components ((:file "src/oauth"))
  :in-order-to ((test-op (test-op "hyperion/oauth/tests"))))

(defsystem "hyperion/oauth/tests"
  :description "Tests for hyperion/oauth, against aion/oauth's test authorization server."
  :depends-on ("hyperion/oauth" "hyperion" "aion/oauth" "aion/oauth/tests" "fiveam"
               "com.inuoe.jzon" "quri")
  :components ((:file "tests/oauth-tests"))
  :perform (test-op (o c) (uiop:symbol-call :hyperion/oauth/tests :run-tests)))

(defsystem "hyperion/oidc"
  :description "The routes that sign an app's own users in through an OpenID Connect provider, and checks of their roles and groups (#1505)."
  :author "Bob <eternal.recursion@proton.me>"
  :license "MIT"
  :depends-on ("hyperion" "hyperion/forwarding" "aion/oidc" "aion/secret" "aion/log")
  :components ((:file "src/oidc"))
  :in-order-to ((test-op (test-op "hyperion/oidc/tests"))))

(defsystem "hyperion/oidc/tests"
  :description "Tests for hyperion/oidc, against aion/oidc's test provider."
  :depends-on ("hyperion/oidc" "hyperion" "aion/oidc" "aion/oidc/tests" "fiveam" "quri")
  :components ((:file "tests/oidc-tests"))
  :perform (test-op (o c) (uiop:symbol-call :hyperion/oidc/tests :run-tests)))

;;; Lends each request a connection from a mnemosyne pool, bound to the app's own connection
;;; variable (#325), so an app written against one global connection can run under
;;; `start :workers'. Aux system so hyperion core keeps no DB dependency (same pattern as
;;; session-db).
(defsystem "hyperion/db-connection"
  :description "A Ring middleware that binds an app's connection variable to a pooled mnemosyne connection per request."
  :author "Bob <eternal.recursion@proton.me>"
  :license "MIT"
  :depends-on ("mnemosyne" "aion/log")
  :serial t
  :components ((:file "src/db-connection"))
  :in-order-to ((test-op (test-op "hyperion/db-connection/tests"))))

(defsystem "hyperion/db-connection/tests"
  :description "Tests for hyperion/db-connection (SQLite, and real worker threads)."
  :author "Bob <eternal.recursion@proton.me>"
  :license "MIT"
  :depends-on ("hyperion/db-connection" "mnemosyne" "mnemosyne/sqlite" "mnemosyne/postgres" "fiveam"   ; the tests call mnemosyne/conn: directly
               "aion/test-threads")                          ; and join their threads with a deadline
  :serial t
  :components ((:file "tests/db-connection-tests"))
  :perform (test-op (o c) (uiop:symbol-call :hyperion/db-connection/tests :run-tests)))

;;; Mnemosyne-backed identity store (users + password auth). Aux system so hyperion core
;;; keeps no DB dependency (same pattern as session-db); depends on mnemosyne + ironclad.
(defsystem "hyperion/auth-db"
  :description "A mnemosyne-backed identity store: users, PBKDF2 passwords, temp-password flag, roles."
  :author "Bob <eternal.recursion@proton.me>"
  :license "MIT"
  :depends-on ("hyperion" "mnemosyne" "ironclad"
               "aion/random")                         ; #690: email and reset tokens
  :serial t
  :components ((:file "src/auth-db")
               (:file "src/auth-email"))  ; #690: confirmation, change of address, reset
  :in-order-to ((test-op (test-op "hyperion/auth-db/tests"))))

(defsystem "hyperion/auth-db/tests"
  :description "Integration tests for the identity store (SQLite, and Postgres when MNEMOSYNE_TEST_PG_URL is set)."
  :author "Bob <eternal.recursion@proton.me>"
  :license "MIT"
  :depends-on ("hyperion/auth-db" "hyperion" "mnemosyne" "mnemosyne/sqlite" "mnemosyne/postgres" "fiveam" "bordeaux-threads" "aion/test-threads")  ; auth-db-tests.lisp calls mnemosyne: directly; auth-email-tests.lisp hyperion/session
  ;; The Postgres tests (#371) run when MNEMOSYNE_TEST_PG_URL is set and skip, saying so, when it
  ;; is not; the rest of the suite is in-memory and file SQLite.
  :serial t
  :components ((:file "tests/auth-db-tests")
               (:file "tests/auth-email-tests"))  ; #690
  :perform (test-op (o c) (uiop:symbol-call :hyperion/auth-db/tests :run-tests)))

;;; Example apps (like praxeon's elise/chat-rbt) -- each a runnable, buildable proof
;;; of a roadmap milestone. Own systems so they never load unless asked.
;;; #1 active-search: Bulma + HTMX + Alpine + Parenscript (compiled JS), no Node.
(defsystem "hyperion/examples/active-search"
  :description "Example: Bulma + HTMX + Alpine + Parenscript, server-rendered (no Node)."
  :author "Bob <eternal.recursion@proton.me>"
  :license "MIT"
  ;; The app declares its own HTTP backend (pre-publication issue 139): the native server, which
  ;; runs on all three platforms and is what `cons init --template web' scaffolds (#373). It
  ;; used to be Hunchentoot; an app that wants a Clack server instead adds its handler system
  ;; (hyperion/docs/user-guide.md, "Choosing a server").
  :depends-on ("hyperion" "hyperion/assets" "spinneret" "hyperion/server-uv")
  :serial t
  :components ((:module "examples/active-search"
                :serial t
                :components ((:file "app")))))

;;; #1b active-search, DB-backed: the same HTMX UI, but sourced from SQLite via a mnemosyne
;;; migration + query (depends leftward on mnemosyne). Shows the whole stack end to end.
(defsystem "hyperion/examples/active-search-db"
  :description "Example: active-search over a mnemosyne migration (SQLite + data-driven query)."
  :author "Bob <eternal.recursion@proton.me>"
  :license "MIT"
  :depends-on ("hyperion" "hyperion/assets" "mnemosyne" "mnemosyne/sqlite" "spinneret"
               "hyperion/server-uv")                  ; its server, as in active-search (#373)
  :serial t
  :components ((:module "examples/active-search-db"
                :serial t
                :components ((:file "app")))))

;;; #2 coalton-repl: a TYPED Coalton REPL as a native DESKTOP app -- the M1 capstone of
;;; the desktop capability (docs/desktop.md). Front-end here (HTMX/Spinneret); the eval +
;;; type-introspection engine is cons/coalton-repl (leftward dep: cons is left of hyperion).
;;; `(ql:quickload :hyperion/examples/coalton-repl)` then `(…:desktop)`.
(defsystem "hyperion/examples/coalton-repl"
  :description "Example: a typed Coalton REPL in a native desktop window (no Electron/Tauri)."
  :author "Bob <eternal.recursion@proton.me>"
  :license "MIT"
  ;; Not Woo: Woo binds libev at LOAD time, so a desktop bundle built against it died before
  ;; `main` on any machine without libev (pre-publication issue 139, ADR-0011). The desktop
  ;; window runs on :uv (#472, ADR-0017), whose libuv the bundle carries and the
  ;; desktop-release dry runs check is the one loaded. The web modes (`start', `serve') use
  ;; :uv too since #373; they used to use Hunchentoot.
  :depends-on ("hyperion" "hyperion/desktop" "hyperion/assets" "cons/coalton-repl"
               "spinneret" "lass" "hyperion/server-uv")
  :serial t
  :components ((:module "examples/coalton-repl"
                :serial t
                :components ((:file "app")))))

(defsystem "hyperion/examples/coalton-repl/tests"
  :description "The Coalton REPL example's answers to (exit), a long evaluation and a cancel (#355)."
  :author "Bob <eternal.recursion@proton.me>"
  :license "MIT"
  :depends-on ("hyperion/examples/coalton-repl" "hyperion" "cons/coalton-repl" "quri" "fiveam")
  :components ((:module "examples/coalton-repl"
                :components ((:file "tests"))))
  :perform (test-op (op c) (uiop:symbol-call :hyperion/examples/coalton-repl/tests :run-tests)))

;;; INTERIM; project tooling moves to `cons` (see docs/adr/0007). Retire this system
;;; once `cons build|serve` reach parity -- Hyperion is a library, not a CLI.
;;; The `hyperion` command-line tool (cargo-for-Lisp). A separate system so the
;;; library never pulls the CLI deps (clingon). Build a binary with `make cli`.
(defsystem "hyperion/cli"
  :description "The hyperion command-line tool: init/repl/build/test/... (cargo-for-Lisp)."
  :author "Bob <eternal.recursion@proton.me>"
  :license "MIT"
  :depends-on ("hyperion" "clingon")
  :serial t
  :components ((:file "src/cli")))

(defsystem "hyperion/tests"
  :description "Test suite for Hyperion."
  :depends-on ("aion/fs" "hyperion" "hyperion/import" "aion/log"   ; suite, csrf and logging tests call log:
               "fiveam" "aion/test-threads" "hyperion/test-ports"
               "aion/dynamic"      ; i18n-tests spawn a thread through aion/dynamic:inheriting (#491)
               "sb-bsd-sockets"    ; server-tests: a free port, and "is it listening?"
               ;; TEST-ONLY: an in-memory octet input stream, to hand BODY-STRING a body
               ;; without a socket (pre-publication issue 211). Already present transitively via clack --
               ;; declared because relying on that is how a dependency vanishes when
               ;; somebody else's changes.
               "flexi-streams"
               ;; A backend, because pre-publication issue 139 made hyperion declare none: an app (or a suite)
               ;; that actually starts a server picks its own, and server-tests starts real
               ;; ones. Without this the suite dies on NO-SERVER-BACKEND -- correctly, since
               ;; refusing to start beats answering on a server nobody chose.
               ;;
               ;; The native server (#373). It used to be clack-handler-hunchentoot; no system
               ;; in the tree declares a third-party Clack handler now. The tests of START's
               ;; Clack path (#159, #502) run that path through hyperion/clack-handler-uv,
               ;; which is a Clack handler like any other (see %WITH-CLACK-PATH in
               ;; server-tests.lisp). So this suite needs a built libuv and runs in
               ;; verify-tree's uv axis. The tests that need hyperion/server-uv NOT loaded
               ;; are in hyperion/backends/tests.
               "hyperion/server-uv" "hyperion/clack-handler-uv"
               ;; same-origin-tests starts a real embedded desktop server to show RUN-APP
               ;; installs the CSRF defence by default (#293). Pure CL, no webview.
               "hyperion/desktop")
  :serial t
  :components ((:module "tests"
                :serial t
                :components ((:file "packages")
                             (:file "suite")
                             (:file "dev-tests")
                             (:file "http-tests")
                             (:file "multipart-tests")
                             (:file "i18n-tests")
                             (:file "plural-tests")
                             (:file "router-tests")
                             (:file "server-tests")
                             (:file "security-headers-tests") ; uses server-tests' helpers (#119)
                             ;; AFTER server-tests, which is not alphabetical and not an
                             ;; accident: it reuses that file's %SRV-OK-APP and %SRV-AWAIT
                             ;; rather than keeping a second copy of them (pre-publication issue 336). The port
                             ;; helpers are in hyperion/test-ports (#159).
                             (:file "dev-serve-tests")
                             (:file "session-tests")
                             (:file "csrf-tests")
                             ;; AFTER csrf-tests (its suite and %QUIETLY) and server-tests
                             ;; (%SRV-OK-APP).
                             (:file "same-origin-tests")
                             (:file "desktop-window-tests")
                             (:file "browser-tests")   ; the :browser shell opens no shell (#851)
                             (:file "notice-tests")    ; after i18n-tests, whose %HT it uses (#980)
                             (:file "unsaved-tests")   ; after notice-tests and i18n-tests, whose %NOTICE-HTML and %HT it uses (#982)
                             (:file "desktop-dialogs-tests")   ; the dialog call a page renders (#986)
                             (:file "ratelimit-tests")
                             (:file "proxy-tests")   ; after ratelimit-tests, whose helpers it uses (#381)
                             (:file "entropy-tests")
                             (:file "channel-tests")
                             (:file "feed-tests")
                             (:file "sse-tests")
                             (:file "static-tests")
                             (:file "logging-tests")
                             (:file "import-tests")
                             (:file "markdown-tests")
                             (:file "html-attributes-tests")
                             (:file "page-meta-tests")  ; after i18n-tests, whose %ATTR-P it uses
                             (:file "appearance-tests"))))
  :perform (test-op (op c) (uiop:symbol-call :hyperion/tests :run-tests)))

;;; Which HTTP backend START chooses (pre-publication issue 139, #710, #373). Its own system, and on
;;; purpose without any server in its image: hyperion/tests loads hyperion/server-uv, so the
;;; questions "what happens when hyperion/server-uv is not loaded" and "is a Clack handler
;;; offered when only its package is there" can only be asked here. It declares no Clack handler
;;; either. A handler is stood in for by a package of the name hyperion/server looks for, which
;;; is the whole of what the selection reads. Needs no libuv, so it runs in verify-tree's base
;;; axis.
(defsystem "hyperion/backends/tests"
  :description "Which HTTP backend hyperion/server chooses, in an image that loads no server."
  :author "Bob <eternal.recursion@proton.me>"
  :license "MIT"
  :depends-on ("hyperion" "fiveam")
  :components ((:module "tests"
                :components ((:file "backend-tests"))))
  :perform (test-op (op c) (uiop:symbol-call :hyperion/backends/tests :run-tests)))
