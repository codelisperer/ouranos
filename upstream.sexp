;;;; upstream.sexp --- every pinned version of an external dependency or API, and where its
;;;; latest release is published (#716).
;;;;
;;;; An entry says WHERE a version is written, not what it is: `scripts/check-upstream.lisp'
;;;; reads the value out of the file that holds it, so this file cannot disagree with a pin.
;;;; The checker fails the gate when a pin in the tree has no entry here, when an entry's
;;;; WHERE no longer finds its pin, or when two places an entry names disagree. With
;;;; `--online' it compares each pin with its upstream release (the second step of #716).
;;;;
;;;; Read with *READ-EVAL* off. Each entry is a plist:
;;;;
;;;; Which places the checker searches for a pin by itself, so that a pin there with no entry fails
;;;; the gate, is listed in the header of scripts/check-upstream.lisp: *.pin files,
;;;; scripts/versions.env, and the workflows' actions, runner images and env versions, compose
;;;; images and scripts' image= lines (#749). A version anywhere else, such as an API version or a
;;;; default model id in Lisp source, has no fixed shape to search for. Its entry's :WHERE is its
;;;; only coverage, and a new one with no entry here goes unreported.
;;;;
;;;;   :name      a string, unique in this file
;;;;   :category  :toolchain :quicklisp :native :asset :api :ci :container
;;;;   :where     a list of places the pinned value is written; every one must give the same
;;;;              value. A place is one of
;;;;                (:env FILE KEY)            the value of KEY=value in FILE
;;;;                (:field FILE NAME)         the second word of the line whose first word
;;;;                                           is NAME, in a .pin-style file
;;;;                (:text FILE BEFORE AFTER)  the text after each occurrence of BEFORE, up
;;;;                                           to AFTER, or to the end of the line when AFTER
;;;;                                           is NIL; every occurrence must agree
;;;;                (:concat SEPARATOR PLACE...) the values of the PLACEs joined by SEPARATOR
;;;;   :upstream  where the latest release is published:
;;;;                (:github-release "owner/repo") (:github-commit "owner/repo")
;;;;                (:github-tag "owner/repo" "prefix") (:npm "package") (:nuget "package")
;;;;                (:quicklisp-dist) (:docker "image" [suffix]) (:manual "url")
;;;;              A :github-tag considers only tags starting with prefix that carry a version
;;;;              number. A :docker entry considers only tags shaped like the pin, and, with a
;;;;              suffix, only those ending in it (".04" for Ubuntu's long-term releases).
;;;;   :reviewed  for :manual entries only: the date (YYYY-MM-DD) somebody last read the URL,
;;;;              or :never
;;;;   :held      optional: (:reason "why this pin is not on the latest release" :issue N)
;;;;   :retires   optional: the date (YYYY-MM-DD) the upstream says it stops serving what this
;;;;              entry pins, such as a model's shutdown date. The offline check only checks the
;;;;              date's form. From that day on, --online lists the entry under "Past its
;;;;              shutdown date", so someone removes it on purpose; nothing removes it by itself.

;;; --- toolchain ---------------------------------------------------------------------------

(:name "SBCL" :category :toolchain
 :where ((:env "scripts/versions.env" "SBCL_VERSION"))
 :upstream (:github-tag "sbcl/sbcl" "sbcl-"))

;; The SBCL release Ouranos builds its own binaries from (#1251). It can differ from SBCL_VERSION
;; above until setup installs these builds instead of the SourceForge binary. sbcl.pin also pins
;; the commit the tag points to, and scripts/build-sbcl.sh refuses any other commit.
(:name "SBCL (Ouranos build source)" :category :toolchain
 :where ((:field "sbcl.pin" "version")
         (:text "sbcl.pin" "tag     sbcl-" nil))
 :upstream (:github-tag "sbcl/sbcl" "sbcl-"))

;; The zstd release whose libzstd.a is linked into Ouranos's SBCL builds on macOS and Windows
;; (#1251, ruling of 2026-11-17). The version is written twice in sbcl.pin, once on its own line
;; and once in the URL, and both must agree.
(:name "zstd (static, in Ouranos's SBCL builds)" :category :native
 :where ((:field "sbcl.pin" "zstd-version")
         (:text "sbcl.pin" "zstd/releases/download/v" "/"))
 :upstream (:github-release "facebook/zstd"))

;; Clozure CL, the host Lisp for the first Windows build of Ouranos's SBCL (#1251, maintainer
;; ruling of 2026-12-03). The version is written twice in sbcl.pin, once on its own line and
;; once in the URL, and both must agree.
(:name "Clozure CL (host for the first Windows SBCL build)" :category :toolchain
 :where ((:field "sbcl.pin" "ccl-version")
         (:text "sbcl.pin" "ccl/releases/download/v" "/"))
 :upstream (:github-release "Clozure/ccl"))

(:name "Coalton" :category :toolchain
 :where ((:field "coalton.pin" "sha"))
 :upstream (:github-commit "coalton-lang/coalton"))

(:name "appimagetool" :category :toolchain
 :where ((:env "scripts/versions.env" "APPIMAGETOOL_VERSION"))
 :upstream (:github-tag "AppImage/appimagetool" ""))

(:name "NSIS" :category :toolchain
 :where ((:env "scripts/versions.env" "NSIS_VERSION"))
 :upstream (:manual "https://community.chocolatey.org/packages/nsis")
 :reviewed "2026-11-09")

(:name "WebView2 SDK" :category :toolchain
 :where ((:env "scripts/versions.env" "WEBVIEW2_SDK_VERSION"))
 :upstream (:nuget "Microsoft.Web.WebView2"))

;;; --- Quicklisp ---------------------------------------------------------------------------
;;;
;;; A dist move also moves dexador. aion/http-client's %DEX-HEADERS works around dexador's
;;; multipart handling on Linux and macOS (#828), and depends on how dexador-20260101's usocket
;;; backend checks a Content-Type for "multipart/"; the test MULTIPART-OCTETS-ARRIVE-AS-SENT in
;;; aion/tests/http-client.lisp fails if a new dexador checks it another way.

(:name "Quicklisp dist" :category :quicklisp
 :where ((:env "scripts/versions.env" "QUICKLISP_DIST"))
 :upstream (:quicklisp-dist)
 :held (:reason "aion/src/http-client/openssl.lisp patches cl+ssl for OpenSSL 4 until a dist includes cl-plus-ssl PR 202; a dist move is checked against that patch"
        :issue 706))

;;; The client an offline build installs from OURANOS_SOURCES_DIR (#1469). The URL names the
;;; client Quicklisp currently publishes; on 2026-12-17 it was 2021-02-13, the pinned one.
(:name "Quicklisp client" :category :quicklisp
 :where ((:env "scripts/versions.env" "QUICKLISP_CLIENT_VERSION"))
 :upstream (:manual "http://beta.quicklisp.org/client/quicklisp.sexp")
 :reviewed "2026-12-17")

;;; --- native libraries --------------------------------------------------------------------

(:name "libuv" :category :native
 :where ((:field "libuv.pin" "version")
         (:text "libuv.pin" "url     https://dist.libuv.org/dist/v" "/")
         ;; The prebuilt Windows DLL setup.ps1 downloads without MSVC is built from libuv.pin's
         ;; release, so its pin moves with libuv.pin (#1247).
         (:field "libuv-prebuilt.pin" "version")
         (:text "libuv-prebuilt.pin" "/releases/download/libuv-v" "/"))
 :upstream (:github-release "libuv/libuv"))

(:name "mbedTLS" :category :native
 :where ((:field "mbedtls.pin" "version"))
 :upstream (:github-release "Mbed-TLS/mbedtls"))

(:name "libgit2" :category :native
 :where ((:field "libgit2.pin" "version"))
 :upstream (:github-release "libgit2/libgit2"))

;;; pdfium is fetched prebuilt (#997); the release's tag is the version, such as chromium/8100.
;;; New versions come from bblanchon/pdfium-binaries, which builds them; the archives the tree
;;; downloads are copies in this repository's release pdfium-<version> (see pdfium.pin).
(:name "pdfium" :category :native
 :where ((:field "pdfium.pin" "version"))
 :upstream (:github-release "bblanchon/pdfium-binaries"))

;;; sqlite.pin is the source desktop bundles carry (#899); versions.env is sqlite.org's
;;; prebuilt DLL that setup.ps1 installs for the Windows toolchain. One entry, so the two
;;; cannot drift apart.
(:name "SQLite" :category :native
 :where ((:field "sqlite.pin" "version")
         (:env "scripts/versions.env" "SQLITE_VERSION"))
 :upstream (:manual "https://sqlite.org/download.html")
 :reviewed "2026-10-24")

(:name "webview (hyperion-view)" :category :native
 :where ((:concat "."
                  (:text "hyperion/hyperion-view/webview.h" "#define WEBVIEW_VERSION_MAJOR " nil)
                  (:text "hyperion/hyperion-view/webview.h" "#define WEBVIEW_VERSION_MINOR " nil)
                  (:text "hyperion/hyperion-view/webview.h" "#define WEBVIEW_VERSION_PATCH " nil))
         (:text "hyperion/hyperion-view/README.md" "webview/webview **v" "**"))
 :upstream (:github-tag "webview/webview" ""))

(:name "CLDR plural rules" :category :native
 :where ((:field "hyperion/src/vendor/PLURALS.pin" "version")
         (:text "scripts/fetch-cldr-plurals.lisp" "(defparameter *cldr-version* \"" "\""))
 :upstream (:github-release "unicode-org/cldr-json"))

;;; --- vendored browser assets -------------------------------------------------------------

(:name "htmx" :category :asset
 :where ((:field "hyperion/assets/vendor/ASSETS.pin" "htmx")
         (:text "hyperion/src/assets.lisp" "(%asset :key :htmx :version \"" "\""))
 :upstream (:npm "htmx.org"))

(:name "Alpine.js" :category :asset
 :where ((:field "hyperion/assets/vendor/ASSETS.pin" "alpinejs")
         (:text "hyperion/src/assets.lisp" "(%asset :key :alpine :version \"" "\""))
 :upstream (:npm "alpinejs"))

(:name "Bulma" :category :asset
 :where ((:field "hyperion/assets/vendor/ASSETS.pin" "bulma")
         (:text "hyperion/src/assets.lisp" "(%asset :key :bulma :version \"" "\""))
 :upstream (:npm "bulma"))

(:name "htmx SSE extension" :category :asset
 :where ((:field "hyperion/assets/vendor/ASSETS.pin" "htmx-ext-sse")
         (:text "hyperion/src/assets.lisp" "(%asset :key :htmx-sse :version \"" "\""))
 :upstream (:npm "htmx-ext-sse"))

(:name "htmx WebSocket extension" :category :asset
 :where ((:field "hyperion/assets/vendor/ASSETS.pin" "htmx-ext-ws")
         (:text "hyperion/src/assets.lisp" "(%asset :key :htmx-ws :version \"" "\""))
 :upstream (:npm "htmx-ext-ws"))

(:name "axe-core" :category :asset
 :where ((:field "dokimasia/vendor/ASSETS.pin" "axe-core"))
 :upstream (:npm "axe-core")
 :held (:reason "4.14.1 was published on 2026-11-16, one day before this was vendored; the hub kept 4.14.0 (2026-10-05) so that a bad publish has time to be found and pulled. 4.14.1 can be taken after 2026-12-01"
        :issue 1028))

;;; --- external APIs -----------------------------------------------------------------------

(:name "Anthropic API version" :category :api
 :where ((:text "praxeon/src/llm.lisp" "(version :initarg :version :initform \"" "\""))
 :upstream (:manual "https://platform.claude.com/docs/en/api/versioning")
 :reviewed "2026-10-17")

(:name "Anthropic default model" :category :api
 :where ((:text "praxeon/src/llm.lisp" "(defparameter *default-model* \"" "\""))
 :upstream (:manual "https://platform.claude.com/docs/en/models/overview")
 :reviewed "2026-10-17")

;; The revision the client and the server speak, and the schema their tests check it against
;; (#1616), which must be the same revision.
(:name "MCP protocol revision" :category :api
 :where ((:text "praxeon/src/mcp/client.lisp" "(defparameter +protocol-version+ \"" "\"")
         (:text "praxeon/src/mcp-server/server.lisp" "(defparameter +protocol-version+ \"" "\"")
         (:field "praxeon/tests/fixtures/mcp-schema/ASSETS.pin" "mcp-schema-2026-07-28"))
 :upstream (:manual "https://modelcontextprotocol.io/specification")
 :reviewed "2026-10-03")

;; The schemas of the legacy revisions praxeon still speaks. Each is named by its revision and
;; stays at it, so there is no newer release to take.
(:name "MCP schema, revision 2025-11-25" :category :api
 :where ((:field "praxeon/tests/fixtures/mcp-schema/ASSETS.pin" "mcp-schema-2025-11-25"))
 :upstream (:manual "https://github.com/modelcontextprotocol/modelcontextprotocol/tree/main/schema/2025-11-25")
 :reviewed "2026-12-29")
(:name "MCP schema, revision 2025-06-18" :category :api
 :where ((:field "praxeon/tests/fixtures/mcp-schema/ASSETS.pin" "mcp-schema-2025-06-18"))
 :upstream (:manual "https://github.com/modelcontextprotocol/modelcontextprotocol/tree/main/schema/2025-06-18")
 :reviewed "2026-12-29")
(:name "MCP schema, revision 2025-03-26" :category :api
 :where ((:field "praxeon/tests/fixtures/mcp-schema/ASSETS.pin" "mcp-schema-2025-03-26"))
 :upstream (:manual "https://github.com/modelcontextprotocol/modelcontextprotocol/tree/main/schema/2025-03-26")
 :reviewed "2026-12-29")

(:name "Voyage default embedding model" :category :api
 :where ((:text "praxeon/src/embedding.lisp" "(%model-or-default \"voyage\" nil \"" "\""))
 :upstream (:manual "https://docs.voyageai.com/docs/embeddings")
 :reviewed "2026-10-17")

;; APIs with no version a client can pin (#716, ruling of 2026-11-24). Each provider was checked
;; on 2026-11-24 for a version header, a query parameter, a dated version or a versioning policy.
;; With none to pin, each entry reads the endpoint constant. The gate then fails if that constant
;; is renamed or removed, and, for an endpoint written in several places, if the copies disagree;
;; a changed URL in a single place is read as the new value. The reviewed date is the only record
;; that someone has read the provider's changes.
;;
;; Tavily: no version in the paths, no version header, no versioning policy. Its changelog records
;; behaviour changes in place, such as "Basic search now returns chunks" (July 2026).
(:name "Tavily Search API" :category :api
 :where ((:text "praxeon/src/web-search.lisp" "(defparameter *endpoint* \"" "\""))
 :upstream (:manual "https://docs.tavily.com/changelog")
 :reviewed "2026-11-24")

(:name "Tavily Extract API" :category :api
 :where ((:text "praxeon/src/web-page.lisp" "(defparameter *tavily-extract-endpoint* \"" "\""))
 :upstream (:manual "https://docs.tavily.com/changelog")
 :reviewed "2026-11-24")

;; Voyage: /v1 in the base URL, which the docs never describe as a version a client chooses, and
;; no API changelog. The Deprecations page is where its changes are announced, as model lifecycles.
(:name "Voyage API" :category :api
 :where ((:text "praxeon/src/embedding.lisp" "(defparameter *voyage-base-url* \"" "\""))
 :upstream (:manual "https://docs.voyageai.com/docs/choose-a-model")
 :reviewed "2026-11-24")

;; OpenRouter: "a single stable version, v1, selected by the URL path"; "no version headers and no
;; date-based version pinning" (https://openrouter.ai/docs/api_reference/versioning). Breaking
;; changes appear in its changelog under a Breaking tag. The base URL is written in three places.
(:name "OpenRouter API" :category :api
 :where ((:text "praxeon/src/llm.lisp" "(\"openrouter\" . \"" "\"")
         (:text "praxeon/src/llm.lisp" "(make-openai-from-env \"openrouter\" \"" "\"")
         (:text "praxeon/src/embedding.lisp" "\"openrouter\" \"" "\""))
 :upstream (:manual "https://openrouter.ai/docs/changelog")
 :reviewed "2026-11-24")

;; Meta's Model API, OpenAI-compatible at /v1: no version header, no dated version, and no API
;; changelog or deprecation policy in its docs. The API reference is the page to reread.
(:name "Meta Model API" :category :api
 :where ((:text "praxeon/src/llm.lisp" "(make-openai-from-env \"meta\" \"" "\""))
 :upstream (:manual "https://dev.meta.ai/docs/api-reference")
 :reviewed "2026-11-24")

(:name "OpenAI default image model" :category :api
 :where ((:text "praxeon/src/image.lisp" "(defparameter *openai-image-model* \"" "\""))
 :upstream (:manual "https://developers.openai.com/api/docs/guides/image-generation")
 :reviewed "2026-10-18")

(:name "OpenAI Image API version" :category :api
 :where ((:text "praxeon/src/image.lisp" "(defparameter *openai-images-base-url* \"https://api.openai.com/" "\""))
 :upstream (:manual "https://developers.openai.com/api/docs/guides/image-generation")
 :reviewed "2026-10-18")

;;; Each row of praxeon/image's *OPENAI-IMAGE-PRICES*, in US dollars per million tokens, as the
;;; pricing page's "Image generation models" table (Standard) lists them. The value is the row's
;;; prices, so a change to any of them shows here. #758. A :retires date is the model's shutdown
;;; date from https://developers.openai.com/api/docs/deprecations, read on 2026-10-20; the row
;;; keeps pricing requests made before it, and --online reports it once the date has passed.

(:name "OpenAI image prices: gpt-image-2.6-sunburst" :category :api
 :where ((:text "praxeon/src/image.lisp" "(\"gpt-image-2.6-sunburst\" " ")"))
 :upstream (:manual "https://developers.openai.com/api/docs/pricing")
 :reviewed "2026-11-29")

(:name "OpenAI image prices: gpt-image-2.6-flare" :category :api
 :where ((:text "praxeon/src/image.lisp" "(\"gpt-image-2.6-flare\" " ")"))
 :upstream (:manual "https://developers.openai.com/api/docs/pricing")
 :reviewed "2026-11-29")

(:name "OpenAI image prices: gpt-image-2" :category :api
 :where ((:text "praxeon/src/image.lisp" "(\"gpt-image-2\" " ")"))
 :upstream (:manual "https://developers.openai.com/api/docs/pricing")
 :reviewed "2026-10-20")

(:name "OpenAI image prices: gpt-image-2.5-flare" :category :api
 :where ((:text "praxeon/src/image.lisp" "(\"gpt-image-2.5-flare\" " ")"))
 :upstream (:manual "https://developers.openai.com/api/docs/pricing")
 :reviewed "2026-10-20")

(:name "OpenAI image prices: gpt-image-2.5-sunburst" :category :api
 :where ((:text "praxeon/src/image.lisp" "(\"gpt-image-2.5-sunburst\" " ")"))
 :upstream (:manual "https://developers.openai.com/api/docs/pricing")
 :reviewed "2026-10-20")

(:name "OpenAI image prices: gpt-image-1.5" :category :api
 :where ((:text "praxeon/src/image.lisp" "(\"gpt-image-1.5\" " ")"))
 :upstream (:manual "https://developers.openai.com/api/docs/pricing")
 :reviewed "2026-10-20"
 :retires "2026-12-01")

(:name "OpenAI image prices: gpt-image-1-mini" :category :api
 :where ((:text "praxeon/src/image.lisp" "(\"gpt-image-1-mini\" " ")"))
 :upstream (:manual "https://developers.openai.com/api/docs/pricing")
 :reviewed "2026-10-20"
 :retires "2026-12-01")

(:name "OpenAI image prices: gpt-image-1" :category :api
 :where ((:text "praxeon/src/image.lisp" "(\"gpt-image-1\" " ")"))
 :upstream (:manual "https://developers.openai.com/api/docs/pricing")
 :reviewed "2026-10-20"
 :retires "2026-10-23")

(:name "OpenAI image prices: chatgpt-image-latest" :category :api
 :where ((:text "praxeon/src/image.lisp" "(\"chatgpt-image-latest\" " ")"))
 :upstream (:manual "https://developers.openai.com/api/docs/pricing")
 :reviewed "2026-10-20"
 :retires "2026-12-01")

;;; praxeon/image's Google provider (#758). Its prices are per million tokens, from the paid
;;; tier's Standard column on https://ai.google.dev/gemini-api/docs/pricing ("Last updated
;;; 2026-10-22"), read on 2026-10-23.

(:name "Google default image model" :category :api
 :where ((:text "praxeon/src/image-google.lisp" "(defparameter *google-image-model* \"" "\""))
 :upstream (:manual "https://ai.google.dev/gemini-api/docs/image-generation")
 :reviewed "2026-10-23")

(:name "Gemini API version" :category :api
 :where ((:text "praxeon/src/image-google.lisp" "(defparameter *google-images-base-url* \"https://generativelanguage.googleapis.com/" "\""))
 :upstream (:manual "https://ai.google.dev/gemini-api/docs/generate-content/image-generation")
 :reviewed "2026-10-23")

(:name "Google image prices: gemini-nano-banana-2.1" :category :api
 :where ((:text "praxeon/src/image-google.lisp" "(\"gemini-nano-banana-2.1\" " ")"))
 :upstream (:manual "https://ai.google.dev/gemini-api/docs/pricing")
 :reviewed "2026-10-23")

(:name "Google image prices: gemini-3.1-flash-image" :category :api
 :where ((:text "praxeon/src/image-google.lisp" "(\"gemini-3.1-flash-image\" " ")"))
 :upstream (:manual "https://ai.google.dev/gemini-api/docs/pricing")
 :reviewed "2026-10-23")

(:name "Google image prices: gemini-3.1-flash-lite-image" :category :api
 :where ((:text "praxeon/src/image-google.lisp" "(\"gemini-3.1-flash-lite-image\" " ")"))
 :upstream (:manual "https://ai.google.dev/gemini-api/docs/pricing")
 :reviewed "2026-10-23")

(:name "Google image prices: gemini-3-pro-image" :category :api
 :where ((:text "praxeon/src/image-google.lisp" "(\"gemini-3-pro-image\" " ")"))
 :upstream (:manual "https://ai.google.dev/gemini-api/docs/pricing")
 :reviewed "2026-10-23")

(:name "Twilio API version" :category :api
 ;; The version now ends the API-BASE default rather than sitting between two slashes in a
 ;; longer URL, so the end marker is the string's closing quote (#1077).
 :where ((:text "hermes/src/twilio.lisp" "https://api.twilio.com/" "\""))
 :upstream (:manual "https://www.twilio.com/docs/usage/api")
 :reviewed "2026-10-17")

(:name "SendGrid API version" :category :api
 :where ((:text "hermes/src/sendgrid.lisp" "https://api.sendgrid.com/" "/"))
 :upstream (:manual "https://www.twilio.com/docs/sendgrid/api-reference")
 :reviewed "2026-10-17")

(:name "Telegram Bot API" :category :api
 :where ((:text "hermes/src/telegram.lisp" "(defparameter +telegram-bot-api-version+ \"" "\""))
 :upstream (:manual "https://core.telegram.org/bots/api-changelog")
 :reviewed "2026-10-18")

(:name "Facebook Graph API" :category :api
 :where ((:text "hermes/src/facebook.lisp" "(defparameter +facebook-graph-api-version+ \"" "\""))
 :upstream (:manual "https://developers.facebook.com/docs/graph-api/changelog/versions/")
 :reviewed "2026-10-23")

(:name "Stripe API version" :category :api
 :where ((:text "hermes/src/payments/stripe.lisp" "(defparameter +stripe-api-version+ \"" "\""))
 :upstream (:manual "https://docs.stripe.com/upgrades")
 :reviewed "2026-10-18")

;;; --- CI ----------------------------------------------------------------------------------

(:name "actions/checkout" :category :ci
 :where ((:text ".github/workflows/verify.yml" "uses: actions/checkout@" nil)
         (:text ".github/workflows/desktop-release.yml" "uses: actions/checkout@" nil)
         (:text ".github/workflows/windows-arm64-probe.yml" "uses: actions/checkout@" nil)
         (:text ".github/workflows/libuv-prebuilt.yml" "uses: actions/checkout@" nil)
         (:text ".github/workflows/release-source.yml" "uses: actions/checkout@" nil)
         (:text ".github/workflows/upstream.yml" "uses: actions/checkout@" nil)
         (:text ".github/workflows/sbcl-build.yml" "uses: actions/checkout@" nil)
         (:text ".github/workflows/praxeon-image.yml" "uses: actions/checkout@" nil))
 :upstream (:github-release "actions/checkout"))

(:name "actions/cache" :category :ci
 :where ((:text ".github/workflows/verify.yml" "uses: actions/cache@" nil)
         (:text ".github/workflows/desktop-release.yml" "uses: actions/cache@" nil)
         (:text ".github/workflows/windows-arm64-probe.yml" "uses: actions/cache@" nil)
         (:text ".github/workflows/libuv-prebuilt.yml" "uses: actions/cache@" nil)
         (:text ".github/workflows/upstream.yml" "uses: actions/cache@" nil)
         (:text ".github/workflows/praxeon-image.yml" "uses: actions/cache@" nil))
 :upstream (:github-release "actions/cache"))

(:name "actions/upload-artifact" :category :ci
 :where ((:text ".github/workflows/verify.yml" "uses: actions/upload-artifact@" nil)
         (:text ".github/workflows/desktop-release.yml" "uses: actions/upload-artifact@" nil)
         (:text ".github/workflows/windows-arm64-probe.yml" "uses: actions/upload-artifact@" nil)
         (:text ".github/workflows/libuv-prebuilt.yml" "uses: actions/upload-artifact@" nil)
         (:text ".github/workflows/release-source.yml" "uses: actions/upload-artifact@" nil)
         (:text ".github/workflows/sbcl-build.yml" "uses: actions/upload-artifact@" nil))
 :upstream (:github-release "actions/upload-artifact"))

(:name "actions/download-artifact" :category :ci
 :where ((:text ".github/workflows/desktop-release.yml" "uses: actions/download-artifact@" nil)
         (:text ".github/workflows/libuv-prebuilt.yml" "uses: actions/download-artifact@" nil)
         (:text ".github/workflows/release-source.yml" "uses: actions/download-artifact@" nil)
         (:text ".github/workflows/sbcl-build.yml" "uses: actions/download-artifact@" nil))
 :upstream (:github-release "actions/download-artifact"))

(:name "msys2/setup-msys2" :category :ci
 :where ((:text ".github/workflows/sbcl-build.yml" "uses: msys2/setup-msys2@" nil))
 :upstream (:github-release "msys2/setup-msys2"))

(:name "Linux runner image" :category :ci
 :where ((:text ".github/workflows/verify.yml" "- os: ubuntu-" nil)
         (:text ".github/workflows/verify.yml" "runs-on: ubuntu-" nil)
         (:text ".github/workflows/upstream.yml" "runs-on: ubuntu-" nil)
         (:text ".github/workflows/libuv-prebuilt.yml" "runs-on: ubuntu-" nil)
         (:text ".github/workflows/release-source.yml" "runs-on: ubuntu-" nil)
         (:text ".github/workflows/sbcl-build.yml" "runs-on: ubuntu-" nil)
         (:text ".github/workflows/praxeon-image.yml" "runs-on: ubuntu-" nil))
 :upstream (:manual "https://github.com/actions/runner-images")
 :reviewed "2026-10-24")

(:name "Linux desktop build image" :category :ci
 :where ((:text ".github/workflows/desktop-release.yml" "- os: ubuntu-" nil)
         (:text ".github/workflows/desktop-release.yml" "runs-on: ubuntu-" nil)
         (:text ".github/workflows/sbcl-build.yml" "- os: ubuntu-" nil))
 :upstream (:manual "https://github.com/actions/runner-images")
 :reviewed "2026-10-24"
 :held (:reason "a Linux bundle needs at least the glibc of its build image; ubuntu-26.04 has glibc 2.43 and Ubuntu 24.04 desktops have 2.39, so the maintainer kept the desktop build on ubuntu-24.04 while verify.yml tests on ubuntu-26.04"
        :issue 766))

(:name "macOS runner image" :category :ci
 :where ((:text ".github/workflows/verify.yml" "- os: macos-" nil)
         (:text ".github/workflows/sbcl-build.yml" "runs-on: macos-" nil))
 :upstream (:manual "https://github.com/actions/runner-images")
 :reviewed "2026-10-18")

(:name "macOS desktop build image" :category :ci
 :where ((:text ".github/workflows/desktop-release.yml" "- os: macos-" nil)
         (:text ".github/workflows/sbcl-build.yml" "- os: macos-" nil))
 :upstream (:manual "https://github.com/actions/runner-images")
 :reviewed "2026-10-18"
 :held (:reason "the macOS app needs the macOS of its build image or later, because Homebrew's sbcl and libzstd in the bundle target it; the maintainer chose macos-15 so the app runs on macOS 15, while verify.yml tests on macos-26"
        :issue 763))

(:name "Windows runner image" :category :ci
 :where ((:text ".github/workflows/verify.yml" "- os: windows-" nil)
         (:text ".github/workflows/desktop-release.yml" "- os: windows-" nil)
         (:text ".github/workflows/libuv-prebuilt.yml" "runs-on: windows-" nil)
         (:text ".github/workflows/sbcl-build.yml" "- os: windows-" nil)
         (:text ".github/workflows/sbcl-build.yml" "runs-on: windows-" nil))
 :upstream (:manual "https://github.com/actions/runner-images")
 :reviewed "2026-12-02")

(:name "Windows on Arm runner image" :category :ci
 :where ((:text ".github/workflows/windows-arm64-probe.yml" "runs-on: windows-" nil)
         (:text ".github/workflows/libuv-prebuilt.yml" "- os: windows-" nil))
 ;; Listed in actions/runner-images as "Windows 11 Arm64 ... windows-11-arm" (read 2026-10-23).
 ;; actions/partner-runner-images, which listed it before, is archived.
 :upstream (:manual "https://github.com/actions/runner-images")
 :reviewed "2026-10-23")

(:name "pgvector (Windows CI)" :category :ci
 :where ((:text ".github/workflows/verify.yml" "PGVECTOR_VERSION: \"" "\"")
         (:text ".github/workflows/sbcl-build.yml" "PGVECTOR_VERSION: \"" "\""))
 :upstream (:github-tag "pgvector/pgvector" "v"))

;; The commit the Windows leg checks out for PGVECTOR_VERSION's tag. It must be that tag's commit:
;; on 2026-10-24, v0.8.7 pointed at f37c13f68b57d2c3472b2214fbcff699d6d34876, which is the pin
;; (gh api repos/pgvector/pgvector/git/ref/tags/v0.8.7: a lightweight tag, object type commit).
;; Moving PGVECTOR_VERSION means moving this too, and reviewing it.
(:name "pgvector commit (Windows CI)" :category :ci
 :where ((:text ".github/workflows/verify.yml" "PGVECTOR_COMMIT: \"" "\"")
         (:text ".github/workflows/sbcl-build.yml" "PGVECTOR_COMMIT: \"" "\""))
 :upstream (:manual "https://github.com/pgvector/pgvector/tags")
 :reviewed "2026-10-24")

;; llama.cpp, which the llama-server image builds from source (#1462). The manifest's version label
;; names the same release; its first tag does too, but no place form here can tell that tag from
;; `latest', so the label is the one checked.
(:name "llama.cpp" :category :native
 :where ((:field "llama-cpp.pin" "version")
         (:field "llama-cpp.pin" "tag")
         (:text "deploy/llama-server/hardening_manifest.yaml" "org.opencontainers.image.version: \"" "\"")
         (:text "deploy/llama-server-cuda/hardening_manifest.yaml" "org.opencontainers.image.version: \"" "\""))
 :upstream (:github-release "ggml-org/llama.cpp"))

;; What the Tika image is built from (#1668). Each of these reads files that users send. Each version is
;; written twice in tika.pin, once on its own line and once in its file's URL, and both must agree.
(:name "Apache Tika (Tika image)" :category :native
 :where ((:field "deploy/tika/tika.pin" "version")
         (:text "deploy/tika/tika.pin" "https://archive.apache.org/dist/tika/" "/")
         (:text "deploy/tika/hardening_manifest.yaml" "org.opencontainers.image.version: \"" "\""))
 :upstream (:github-tag "apache/tika" ""))

(:name "Eclipse Temurin 25 (Tika image)" :category :native
 :where ((:field "deploy/tika/tika.pin" "java"))
 :upstream (:manual "https://github.com/adoptium/temurin25-binaries/releases")
 :reviewed "2027-01-01")

(:name "Tesseract (Tika image)" :category :native
 :where ((:field "deploy/tika/tika.pin" "tesseract")
         (:text "deploy/tika/tika.pin" "file tesseract-" ".tar.gz"))
 :upstream (:github-release "tesseract-ocr/tesseract"))

(:name "Leptonica (Tika image)" :category :native
 :where ((:field "deploy/tika/tika.pin" "leptonica")
         (:text "deploy/tika/tika.pin" "leptonica/releases/download/" "/"))
 :upstream (:github-release "DanBloomberg/leptonica"))

(:name "libtiff (Tika image)" :category :native
 :where ((:field "deploy/tika/tika.pin" "libtiff")
         (:text "deploy/tika/tika.pin" "libtiff/tiff-" ".tar.gz"))
 :upstream (:manual "https://download.osgeo.org/libtiff/")
 :reviewed "2027-01-01")

(:name "libjpeg-turbo (Tika image)" :category :native
 :where ((:field "deploy/tika/tika.pin" "libjpeg-turbo")
         (:text "deploy/tika/tika.pin" "libjpeg-turbo/releases/download/" "/"))
 :upstream (:github-release "libjpeg-turbo/libjpeg-turbo"))

(:name "libpng (Tika image)" :category :native
 :where ((:field "deploy/tika/tika.pin" "libpng")
         (:text "deploy/tika/tika.pin" "download.sourceforge.net/libpng/libpng-" ".tar.gz"))
 :upstream (:manual "https://www.libpng.org/pub/png/libpng.html")
 :reviewed "2027-01-01")

(:name "zlib (Tika image)" :category :native
 :where ((:field "deploy/tika/tika.pin" "zlib")
         (:text "deploy/tika/tika.pin" "zlib/releases/download/v" "/"))
 :upstream (:github-release "madler/zlib"))

(:name "tessdata_fast (Tika image)" :category :asset
 :where ((:field "deploy/tika/tika.pin" "tessdata_fast"))
 :upstream (:github-release "tesseract-ocr/tessdata_fast"))

;;; --- containers --------------------------------------------------------------------------

(:name "pgvector test image" :category :container
 :where ((:text "docker-compose.test.yml" "image: pgvector/pgvector:" "@"))
 :upstream (:docker "pgvector/pgvector"))

;; The UBI 9 images the Praxeon service, llama-server and Tika images build on and run on (#1462). In
;; Iron Bank the same tags come from its own registry. 9.9 was the version ubi9-minimal:latest
;; reported on 2026-12-17.
(:name "UBI 9 base images" :category :container
 :where ((:text "deploy/praxeon-service/Dockerfile" "ARG BUILDER_TAG=" nil)
         (:text "deploy/praxeon-service/Dockerfile" "ARG BASE_TAG=" nil)
         (:text "deploy/praxeon-service/hardening_manifest.yaml" "BUILDER_TAG: \"" "\"")
         (:text "deploy/praxeon-service/hardening_manifest.yaml" "BASE_TAG: \"" "\"")
         (:text "deploy/llama-server/Dockerfile" "ARG BUILDER_TAG=" nil)
         (:text "deploy/llama-server/Dockerfile" "ARG BASE_TAG=" nil)
         (:text "deploy/llama-server/hardening_manifest.yaml" "BUILDER_TAG: \"" "\"")
         (:text "deploy/llama-server/hardening_manifest.yaml" "BASE_TAG: \"" "\"")
         (:text "deploy/tika/Dockerfile" "ARG BUILDER_TAG=" nil)
         (:text "deploy/tika/Dockerfile" "ARG BASE_TAG=" nil)
         (:text "deploy/tika/hardening_manifest.yaml" "BUILDER_TAG: \"" "\"")
         (:text "deploy/tika/hardening_manifest.yaml" "BASE_TAG: \"" "\"")
         (:text "deploy/tika/tika.pin" "ubi9/ubi:" " ")
         (:text "deploy/tika/tika.pin" "ubi9/ubi-minimal:" " "))
 :upstream (:manual "https://catalog.redhat.com/en/software/base-images")
 :reviewed "2026-12-17")

;; NVIDIA's CUDA base image for UBI 9, which both stages of the CUDA llama-server image build on
;; (#1542). In Iron Bank it is opensource/nvidia/cuda at this tag; outside it, NVIDIA's own image,
;; pinned by the digest in cuda.pin, the one Iron Bank's manifest for that image names. Iron Bank
;; publishes a CUDA release after NVIDIA does, so the upstream to read is Iron Bank's manifest; the
;; NVIDIA RPMs in cuda.pin move with it (deploy/llama-server-cuda/README.md).
(:name "NVIDIA CUDA base image (CUDA llama-server)" :category :container
 :where ((:field "deploy/llama-server-cuda/cuda.pin" "version")
         (:text "deploy/llama-server-cuda/cuda.pin" "image    docker.io/nvidia/cuda:" "-base-ubi9")
         (:text "deploy/llama-server-cuda/cuda.pin" "ironbank opensource/nvidia/cuda:" nil)
         (:text "deploy/llama-server-cuda/Dockerfile" "ARG BUILDER_TAG=" nil)
         (:text "deploy/llama-server-cuda/Dockerfile" "ARG BASE_TAG=" nil)
         (:text "deploy/llama-server-cuda/hardening_manifest.yaml" "BUILDER_TAG: \"" "\"")
         (:text "deploy/llama-server-cuda/hardening_manifest.yaml" "BASE_TAG: \"" "\""))
 :upstream (:manual "https://repo1.dso.mil/dsop/opensource/nvidia/cuda/-/blob/development/hardening_manifest.yaml")
 :reviewed "2026-12-19")

(:name "clean-machine base image" :category :container
 :where ((:text "scripts/verify-clean-machine.sh" "image=ubuntu:" nil))
 :upstream (:docker "library/ubuntu" ".04"))
