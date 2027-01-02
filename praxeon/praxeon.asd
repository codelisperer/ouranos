;;;; praxeon.asd --- system definitions for Praxeon
;;;;
;;;; Praxeon: a Common Lisp / Coalton framework for building industrial-strength
;;;; agentic systems, in the lineage of Norvig's PAIP. The name is deliberate:
;;;; von Mises' praxeology (the "science of human action") supplies the core
;;;; ontology -- actors apply *means* to attain *ends* through *action*, under
;;;; uncertainty, economizing a scarce resource (here, the context/token budget).

;;; --- Hunchentoot without SSL, on every platform (#249, #115, #337) ----------------------
;;;
;;; No praxeon system depends on Hunchentoot any more (#373). An app may still add
;;; clack-handler-hunchentoot to its own :depends-on, and this form makes that Hunchentoot one
;;; built without its SSL support, so it does not load cl+ssl and OpenSSL: a desktop bundle
;;; that loaded OpenSSL at build time quits before `main' on a machine without that copy (#249,
;;; #332). The full explanation is at the top of hyperion/hyperion.asd, which pushes the same
;;; feature. It is repeated here for an app whose first dependency is a praxeon system, because
;;; the feature has to be on *FEATURES* before hunchentoot.asd is read, and ASDF reads this file
;;; first in that case.
(pushnew :hunchentoot-no-ssl *features*)

;;; dexador without cl+ssl on macOS (#905): see the same form at the top of aion/aion.asd. It is
;;; repeated here because this file names dexador, and ASDF may resolve that dependency before it
;;; reads aion.asd.
#+os-macosx (pushnew :dexador-no-ssl *features*)

(defsystem "praxeon"
  :description "A praxeological framework for agentic AI in Common Lisp + Coalton."
  :author "Bob <eternal.recursion@proton.me>"
  :license "MIT"
  :version "0.0.1"
  :depends-on ("aion/log"      ; neutral logging facade
               "aion/dynamic"  ; bindings that cross a thread (#158); used in workflow, event
               "aion/interceptor"  ; the typed pipeline a turn is threaded through (pre-publication issue 130)
               "aion/boundary"     ; RUN-TURN-THROUGH checks its CHAIN before it enters Coalton (#110)
               "aion/http-client"  ; the shared outbound client (pre-publication issue 202)
               "aion/retry"        ; *RETRY* and PROVIDER-REQUEST-FAILED's TRANSIENCE (#79)
               "aion/random"       ; a held turn's id (#531)
               "coalton"
               "alexandria"
               "cons"             ; config/env: the shared load-dotenv lives in cons
               "cons/env"         ; config.lisp calls cons/env:load-dotenv directly
               "dexador"          ; HTTP client for LLM providers
               "com.inuoe.jzon"   ; JSON reader/writer
               "ironclad"         ; Ed25519 verification of signed grants (pre-publication issue 172)
               "aion/signature"   ; signs and verifies a grant token (#67)
               "cl-base64"        ; a grant token's two base64url parts (#67)
               "bordeaux-threads")  ; the session ledger is shared across a turn
  :serial t
  :components ((:module "src"
                :serial t
                :components ((:file "packages")
                             (:file "config")       ; .env -> environment loader
                             (:file "event")        ; client<->framework progress contract
                             (:file "praxeology")   ; Coalton-typed core ontology
                             (:file "conditions")   ; recoverable-failure protocol
                             (:file "source")       ; outside text as quoted source (#757)
                             (:file "context")      ; budgeted context (Kairos seed)
                             (:file "results")      ; tool results outside the prompt (#319)
                             (:file "memory")       ; observational memory (pre-publication issue 60)
                             (:file "llm")          ; provider protocol + Anthropic
                             (:file "model-list")   ; which models a provider offers (#1546)
                             (:file "embedding")    ; the embedding seam (#138, #150)
                             (:file "rerank")       ; the rerank seam (#316)
                             (:file "structured")   ; forced tool calls (pre-publication issue 416)
                             (:file "distil")       ; window -> observations (pre-publication issue 452)
                             (:file "prompt")       ; what is SENT: trim + placement (pre-publication issue 402)
                             (:file "observe")      ; distil a thread off the request path (#317)
                             (:file "turn")         ; a turn as a value (interceptor context)
                             (:file "ceiling")      ; cost/rate ceiling as pipeline stages
                             (:file "actor")        ; the deliberate/act loop
                             (:file "hold")         ; holding a call for the user (#531)
                             (:file "workflow")     ; deterministic multi-agent coordination
                             (:file "studio"))))    ; REPL introspection (studio DX)
  :in-order-to ((test-op (test-op "praxeon/tests"))))

;;; The first proof of concept: Elise -- a modern-psychology successor to
;;; Weizenbaum's ELIZA/DOCTOR, drawing on an LLM instead of hard-coded scripts.
;;; A reusable web-search Means (Tavily-backed) any agent can register. The effect
;;; does IO, so it lives in the CL shell; the Actor stays provider-neutral (it's
;;; just a registered means with a JSON schema).
(defsystem "praxeon/memory-db"
  :description "Observational memory persisted through mnemosyne, with similarity recall on Postgres with pgvector or on SQLite (#138, #425)."
  :author "Bob <eternal.recursion@proton.me>"
  :license "MIT"
  :version "0.0.0"
  ;; AN AUX SYSTEM, AND NOT BECAUSE OF THE DAG. mnemosyne is to praxeon's LEFT, so this
  ;; dependency is legal in the core system too. What keeps it out of core is the design
  ;; rule: pre-publication issue 258's deliverable 2 asks for the seam "without praxeon growing a datastore of
  ;; its own", and praxeon/CLAUDE.md says anything an agent stores externally reaches
  ;; praxeon as an injected seam, never a dependency. praxeon's core :depends-on is
  ;; ("aion/log") and nothing else.
  :depends-on ("praxeon" "mnemosyne" "bordeaux-threads")
  :components ((:file "src/memory-db")))

(defsystem "praxeon/memory-db/tests"
  :description "Observational memory in a real Postgres with pgvector, and in SQLite (#138, #425)."
  ;; praxeon and mnemosyne are named directly by the suite (praxeon/memory, praxeon/llm,
  ;; mnemosyne/conn, ...), so they are declared here rather than reached through
  ;; praxeon/memory-db (#166).
  :depends-on ("praxeon/memory-db" "praxeon" "mnemosyne" "mnemosyne/sqlite" "mnemosyne/postgres" "fiveam")
  :components ((:module "tests"
                :components ((:file "memory-db-tests"))))
  :perform (test-op (o c) (symbol-call :praxeon/memory-db/tests '#:run-tests)))

;;; Tool results kept in a database (#319). An aux system for the reason praxeon/memory-db is
;;; one: it stores externally, so praxeon's core keeps no datastore of its own.
(defsystem "praxeon/results-db"
  :description "Tool results kept outside the prompt, in a database through mnemosyne (#319)."
  :author "Bob <eternal.recursion@proton.me>"
  :license "MIT"
  :version "0.0.0"
  :depends-on ("praxeon" "mnemosyne" "com.inuoe.jzon" "bordeaux-threads")
  :components ((:file "src/results-db"))
  :in-order-to ((test-op (test-op "praxeon/results-db/tests"))))

(defsystem "praxeon/results-db/tests"
  :description "praxeon/results-db on SQLite, and on Postgres when MNEMOSYNE_TEST_PG_URL is set (#319)."
  :depends-on ("praxeon/results-db" "praxeon" "mnemosyne" "mnemosyne/sqlite" "mnemosyne/postgres" "fiveam")
  :components ((:module "tests" :components ((:file "results-db-tests"))))
  :perform (test-op (o c) (symbol-call :praxeon/results-db/tests '#:run-tests)))

;;; A Claude Code tool (#452): `report', which reads a user's session transcripts and prints how
;;; much of what their sessions read came from large tool outputs, and `hook', a PostToolUse
;;; hook that replaces a large search output with a checked summary. An aux system: it reads a
;;; user's files and runs a second model, which praxeon's core does not do. Built as an
;;; executable by praxeon/scripts/build-claude-code.lisp.
(defsystem "praxeon/claude-code"
  :description "A Claude Code report on tool-output tokens, and a PostToolUse hook that summarises large search outputs (#452)."
  :author "Bob <eternal.recursion@proton.me>"
  :license "MIT"
  :version "0.0.0"
  ;; ironclad for the archive's SHA-256 names; praxeon already loads it (signed grants).
  :depends-on ("praxeon" "com.inuoe.jzon" "ironclad"
               "aion/dynamic"   ; the provider backend's call thread carries the caller's bindings
               "aion/log"       ; turned off at hook start, so nothing logs to the hook's stdout
               (:feature :unix (:require "sb-posix")))  ; the archive's 0700 directory and 0600 files
  :components ((:module "src/claude-code"
                :serial t
                :components ((:file "packages")
                             (:file "rules")
                             (:file "transcript")
                             (:file "report")
                             (:file "hook")
                             (:file "main"))))
  :in-order-to ((test-op (test-op "praxeon/claude-code/tests"))))

(defsystem "praxeon/claude-code/tests"
  :description "praxeon/claude-code's rules, replacement, hook and report, with no model call (#452, #465)."
  :depends-on ("praxeon/claude-code" "praxeon" "com.inuoe.jzon" "fiveam" "aion/log"
               "aion/fs"      ; the tests' temporary directories are removed with delete-tree (#347)
               (:feature :unix (:require "sb-posix")))  ; chmod for the stand-in programs
  :components ((:module "tests" :components ((:file "claude-code-tests"))))
  :perform (test-op (o c) (symbol-call :praxeon/claude-code/tests '#:run-tests)))

;;; Document retrieval over an app's corpora (#138). An aux system for the reason
;;; praxeon/memory-db is one: it stores externally, so it reaches praxeon as an injected seam
;;; rather than giving praxeon's core a datastore. Postgres with pgvector only.
(defsystem "praxeon/retrieval"
  :description "Document retrieval over corpora of an app's sections, exact and by similarity (#138)."
  :author "Bob <eternal.recursion@proton.me>"
  :license "MIT"
  :version "0.0.0"
  :depends-on ("praxeon" "mnemosyne" "dbi" "ironclad" "bordeaux-threads"
               "coalton"                      ; fusion.lisp is Coalton (#316)
               "aion/boundary"                ; the rankings are checked before fusion.lisp (#110)
               "aion/log"                     ; a corpus's change of strategy is logged (#316)
               "aion/http-client"             ; llama-server's /tokenize (#1457)
               "com.inuoe.jzon")
  :serial t
  :components ((:module "src/retrieval"
                :serial t
                :components ((:file "packages")
                             (:file "fusion")    ; reciprocal rank fusion, Coalton (#316)
                             (:file "metrics")   ; recall@k, MRR and nDCG@k, Coalton (#1460)
                             (:file "terms")     ; the BM25 tokenizer (#316)
                             (:file "corpus")
                             (:file "structure") ; the heading and token-budget chunker (#1457)
                             (:file "parser")    ; the document parser protocol (#1457)
                             (:file "context")   ; a context for each chunk (#316)
                             (:file "similar")
                             (:file "tokenizer") ; llama-server's /tokenize (#1457)
                             (:file "tool")))))

(defsystem "praxeon/retrieval/tests"
  :description "praxeon/retrieval against a real Postgres with pgvector, and against SQLite (#138, #369)."
  :depends-on ("praxeon/retrieval" "praxeon" "mnemosyne" "mnemosyne/sqlite" "mnemosyne/postgres" "bordeaux-threads" "aion/test-threads"
               "aion/log"                     ; a test reads the strategy-change log line (#316)
               "aion/test-http"               ; stand-in llama-server and Tika servers (#1457)
               "aion/http-client"             ; a test names STAY-LOCAL-REFUSED (train 113's review)
               "com.inuoe.jzon"
               "praxeon/tika"                 ; the Tika parser's tests (#1457)
               "fiveam")
  :components ((:module "tests"
                :components ((:file "retrieval-tests")
                             (:file "retrieval-structure-tests"
                              :depends-on ("retrieval-tests"))
                             (:file "retrieval-tika-tests"
                              :depends-on ("retrieval-tests" "retrieval-structure-tests"))
                             (:file "retrieval-eval-tests" :depends-on ("retrieval-tests")))))
  :perform (test-op (o c) (symbol-call :praxeon/retrieval/tests '#:run-tests)))

;;; Apache Tika server as a document parser for praxeon/retrieval (#1457). An aux system, so an
;;; app that does not parse documents does not load plump.
(defsystem "praxeon/tika"
  :description "Apache Tika server as a praxeon/retrieval document parser (#1457)."
  :author "Bob <eternal.recursion@proton.me>"
  :license "MIT"
  :version "0.0.0"
  :depends-on ("praxeon" "praxeon/retrieval" "aion/http-client" "com.inuoe.jzon"
               "plump")                       ; Tika's XHTML, as praxeon/web-page parses HTML
  :components ((:file "src/tika")))

;;; praxeon/examples/sqlite-probe --- praxeon's SQLite retrieval, run inside a built desktop
;;; bundle (#899). Dumped by build-desktop-app.lisp in desktop-release.yml's sqlite-probe job,
;;; which runs it and checks that the bundle's own pinned SQLite answered. Not a test system:
;;; it is only meaningful dumped, beside the library the bundle carries.
(defsystem "praxeon/models"
  :description "The model manifest of an offline deployment: every model file listed with its size, SHA-256, source and licence, and checked at startup (#1458)."
  :author "Bob <eternal.recursion@proton.me>"
  :license "MIT"
  :version "0.0.0"
  :depends-on ("praxeon"
               "aion/evp"     ; the SHA-256, computed by the system's OpenSSL (#1463)
               "aion/sexp"    ; the manifest is read as plain data
               "aion/log")
  :serial t
  :components ((:module "src/models"
                :serial t
                :components ((:file "packages")
                             (:file "manifest"))))
  :in-order-to ((test-op (test-op "praxeon/models/tests"))))

(defsystem "praxeon/models/tests"
  :description "Tests for praxeon/models: reading the manifest, the startup check in both directions, and the deriver."
  ;; praxeon/retrieval for DERIVER-OF; no database is used. ironclad computes the manifests'
  ;; digests, as a second implementation; sb-posix sets the environment variables.
  :depends-on ("praxeon" "praxeon/models" "praxeon/retrieval" "aion/evp" "ironclad" "sb-posix"
               "fiveam")
  :serial t
  :components ((:module "tests/models"
                :serial t
                :components ((:file "models-tests"))))
  :perform (test-op (o c) (uiop:symbol-call :praxeon/models/tests :run-tests)))

(defsystem "praxeon/licences"
  :description "The licence and model-origin check for the offline service: a bill of materials against a reviewed licence table, a model manifest against its origin records, and files that start programs (#1464)."
  :author "Bob <eternal.recursion@proton.me>"
  :license "MIT"
  :version "0.0.0"
  :depends-on ("praxeon/models"   ; reads the model manifest
               "aion/sexp"        ; the policy, the table and the origin records are plain data
               "com.inuoe.jzon")  ; the bill of materials is CycloneDX JSON
  :serial t
  :components ((:module "src/licences"
                :components ((:file "check"))))
  :in-order-to ((test-op (test-op "praxeon/licences/tests"))))

(defsystem "praxeon/licences/tests"
  :description "Tests for praxeon/licences: each rule, in both directions, and the policy file the tree ships."
  :depends-on ("praxeon/licences" "praxeon/models" "fiveam")
  :serial t
  :components ((:module "tests/licences"
                :components ((:file "licences-tests"))))
  :perform (test-op (o c) (uiop:symbol-call :praxeon/licences/tests :run-tests)))

(defsystem "praxeon/examples/sqlite-probe"
  :description "Clean-room probe: praxeon retrieval on the SQLite a desktop bundle carries (#899)."
  :author "Bob <eternal.recursion@proton.me>"
  :license "MIT"
  ;; aion/http-client for the optional --https request (#905); praxeon already loads it.
  :depends-on ("praxeon" "praxeon/retrieval" "mnemosyne" "mnemosyne/sqlite" "aion/http-client")
  :components ((:module "examples/sqlite-probe"
                :components ((:file "app")))))

(defsystem "praxeon/mcp"
  :description "Agents that use the tools an MCP server offers, over Streamable HTTP or stdio (#527)."
  :author "Bob <eternal.recursion@proton.me>"
  :license "MIT"
  ;; cl-base64 for the specification's encoding of header values that are not plain ASCII.
  ;; Everything here is already in the tree; see docs/dependencies.md.
  ;; aion/windows on Windows only, for the job object each local server runs in (#599).
  :depends-on ("praxeon" "aion/http-client" "aion/log" "aion/oauth" "com.inuoe.jzon" "cl-base64"
               (:feature :win32 "aion/windows")
               "aion/dynamic"    ; unblock-interrupts, first in each thread it starts (#541)
               "aion/retry")     ; a failed task poll's backoff is RETRY-DELAY's (#79)
  :serial t
  :components ((:module "src/mcp"
                :serial t
                :components ((:file "packages")
                             (:file "wire")
                             (:file "task-store")
                             (:file "client")
                             (:file "stdio")
                             (:file "resources")
                             (:file "prompts")
                             (:file "tasks"))))
  :in-order-to ((test-op (test-op "praxeon/mcp/tests"))))

;;; Checks MCP messages against the protocol's published JSON Schemas, for the two suites below
;;; (#1616). The schemas are pinned in tests/fixtures/mcp-schema/ASSETS.pin.
(defsystem "praxeon/mcp/test-schema"
  :description "The MCP specification's JSON Schemas, and a check of MCP messages against them, for tests (#1616)."
  :depends-on ("com.inuoe.jzon")
  :components ((:file "tests/mcp-schema")
               (:static-file "tests/fixtures/mcp-schema/ASSETS.pin")))

(defsystem "praxeon/mcp/tests"
  :description "Tests for praxeon/mcp, against MCP servers of both eras run in the test image."
  ;; aion/oauth/tests for its test authorization server, which the OAuth path here runs against.
  ;; aion/log and log4cl, which aion/log is built on, for the stdio tests, which check what is
  ;; logged and put the log's setup back afterwards. tests/mcp-stdio-server.lisp is the local
  ;; server those tests start as a child process; it is never loaded here.
  :depends-on ("praxeon/mcp" "praxeon/mcp/test-schema" "praxeon" "fiveam" "aion/test-http" "aion/test-threads" "aion/dynamic"
               "aion/http-client" "aion/oauth" "aion/oauth/tests" "aion/secret" "aion/log"
               "log4cl" "com.inuoe.jzon" "cl-base64"
               ;; On Windows, for WIN32-ERROR, which the job-object tests signal (#599).
               (:feature :win32 "aion/windows"))
  :serial t
  :components ((:file "tests/mcp-tests")
               (:file "tests/mcp-stdio-tests")
               (:static-file "tests/mcp-stdio-server.lisp"))
  :perform (test-op (o c) (uiop:symbol-call :praxeon/mcp/tests :run-tests)))

;;; An agent's means served to an MCP host over stdio (#1536), such as the Claude Code CLI that
;;; #1534's agent backend runs. Opt-in, outside core; it adds no library the tree lacks.
(defsystem "praxeon/mcp-server"
  :description "An MCP server over stdio that offers an agent's means as tools, under a turn's rules (#1536)."
  :author "Bob <eternal.recursion@proton.me>"
  :license "MIT"
  :depends-on ("praxeon"
               "praxeon/approval-link"   ; ask-the-app asks the app's user before a call (#1618)
               "aion/log"          ; tool name, duration and outcome, never arguments or results
               "com.inuoe.jzon")   ; JSON-RPC messages
  :serial t
  :components ((:module "src/mcp-server"
                :serial t
                :components ((:file "packages")
                             (:file "server")
                             (:file "ask"))))
  :in-order-to ((test-op (test-op "praxeon/mcp-server/tests"))))

;;; How a tool server that a CLI started asks the app about a call. praxeon/assistant has the app's
;;; end and praxeon/mcp-server the server's (#1618). It adds no library the tree lacks.
(defsystem "praxeon/approval-link"
  :description "Lets a tool server in another process ask the app before it runs a call, over 127.0.0.1 (#1618)."
  :author "Bob <eternal.recursion@proton.me>"
  :license "MIT"
  :depends-on ("praxeon"                  ; held-call-to-json, held-call-from-json
               "alexandria"
               "aion/dynamic"             ; unblock-interrupts, first in each thread (#541)
               "aion/log"                 ; what went wrong, never a call or a secret
               "aion/private-directory"   ; the directory that holds the secrets
               "aion/random"              ; the secrets, and the files' names
               "com.inuoe.jzon"
               (:require "sb-bsd-sockets")
               (:feature :unix (:require "sb-posix")))   ; the files' mode
  :components ((:file "src/approval-link"))
  :in-order-to ((test-op (test-op "praxeon/approval-link/tests"))))

(defsystem "praxeon/approval-link/tests"
  :description "praxeon/approval-link: both ends against each other, and each against a peer that does not follow the rules (#1618)."
  :depends-on ("praxeon/approval-link" "praxeon" "aion/dynamic" "aion/private-directory"
               "com.inuoe.jzon" "fiveam" (:require "sb-bsd-sockets")
               (:feature :unix (:require "sb-posix")))   ; the files' mode, read back
  :components ((:file "tests/approval-link-tests"))
  :perform (test-op (o c) (uiop:symbol-call :praxeon/approval-link/tests :run-tests)))

(defsystem "praxeon/mcp-server/tests"
  :description "praxeon/mcp-server through string streams, and over a pipe to a child process with a test client and praxeon/mcp's client (#1536)."
  ;; praxeon/mcp is the second, independent reader of what the server writes. log4cl, which
  ;; aion/log is built on, to put the log's setup back after the test that captures it.
  ;; tests/mcp-server-child.lisp is the program the pipe tests start; it is never loaded here.
  :depends-on ("praxeon/mcp-server" "praxeon/mcp" "praxeon/approval-link" "praxeon/mcp/test-schema" "praxeon" "aion/log" "log4cl"
               "com.inuoe.jzon" "fiveam")
  :components ((:file "tests/mcp-server-tests")
               (:static-file "tests/mcp-server-child.lisp"))
  :perform (test-op (o c) (uiop:symbol-call :praxeon/mcp-server/tests :run-tests)))

;;; Agents whose loop runs in another process, such as the Claude Code CLI (#1534). Opt-in,
;;; outside core; it adds no library the tree lacks.
(defsystem "praxeon/agent-backend"
  :description "One protocol for running an agent on the Claude Code CLI (#1534), codex app-server or a local model (#1546)."
  :author "Bob <eternal.recursion@proton.me>"
  :license "MIT"
  :depends-on ("praxeon"
               "aion/dynamic"      ; unblock-interrupts, first in the codex reader thread (#541)
               "aion/log"          ; a turn's duration and step count, never its text
               "aion/secret"       ; an API key given as a secret
               "aion/http-client"  ; the local model server's health check
               "praxeon/mcp"       ; the app's MCP servers, for Codex and a local model
               "com.inuoe.jzon"    ; stream-json messages
               (:feature :win32 "aion/windows")  ; starts a session's CLI in a job (#1683)
               (:feature :unix (:require "sb-posix")))  ; a status check's 0700 directory, killpg
  :serial t
  :components ((:module "src/agent-backend"
                :serial t
                :components ((:file "packages")
                             (:file "protocol")
                             (:file "support")
                             (:file "claude")
                             (:file "codex")
                             (:file "local")
                             (:file "choice"))))
  :in-order-to ((test-op (test-op "praxeon/agent-backend/tests"))))

;;; The example app that runs on any backend by its setting alone (#1546).
(defsystem "praxeon/examples/any-backend"
  :description "A terminal chat that runs on a subscription CLI, an API key or a local model, chosen by one setting (#1546)."
  :author "Bob <eternal.recursion@proton.me>"
  :license "MIT"
  :depends-on ("praxeon/agent-backend")
  :components ((:file "examples/any-backend/chat")))

(defsystem "praxeon/agent-backend/tests"
  :description "praxeon/agent-backend against stand-ins for the Claude Code CLI, codex app-server and llama-server, run with this image's SBCL (#1534, #1546)."
  ;; log4cl, which aion/log is built on, to put the log's setup back after the test that
  ;; captures it. sb-posix, on Unix, to set the variables the environment test checks.
  ;; tests/fake-claude.lisp and tests/fake-codex.lisp are the programs the tests start; they are
  ;; never loaded here.
  :depends-on ("praxeon/agent-backend" "praxeon" "aion/log" "log4cl" "com.inuoe.jzon" "fiveam"
               "aion/dynamic"   ; unblock-interrupts in the threads the tests start
               "aion/test-http" ; the stand-in for llama-server
               "praxeon/mcp"    ; what a session's servers are started with
               "praxeon/examples/any-backend"
               (:feature :win32 "aion/windows")   ; inheritable pipe ends, in the inheritance tests
               (:feature (:not :win32) "sb-posix"))
  :serial t
  :components ((:file "tests/agent-backend-tests")
               (:file "tests/codex-backend-tests")
               (:file "tests/choice-tests")
               (:file "tests/local-backend-tests")
               (:file "tests/any-backend-tests")
               (:file "tests/backend-model-list-tests")   ; after them, whose helpers it uses (#1546)
               (:file "tests/backend-offline-tests")   ; after them, whose helpers it uses (#1459)
               (:file "tests/backend-inheritance-tests")   ; after them, whose helpers it uses (#1683)
               (:static-file "tests/fake-claude.lisp")
               (:static-file "tests/fake-codex.lisp"))
  :perform (test-op (o c) (uiop:symbol-call :praxeon/agent-backend/tests :run-tests)))

;;; OpenTelemetry spans for every turn, model call and tool call (#1225). Opt-in: an app loads
;;; it and wraps its turns in WITH-TRACING. It reads the event stream praxeon already emits, and
;;; sends to a collector through aion/http-client, so it adds no dependency to praxeon's core.
(defsystem "praxeon/trace"
  :description "OpenTelemetry spans built from praxeon's event stream, exported in memory or over OTLP/HTTP JSON (#1225)."
  :author "Bob <eternal.recursion@proton.me>"
  :license "MIT"
  :version "0.1.0"
  :depends-on ("praxeon"
               "aion/log"          ; an export failure is logged with a count, never a payload
               "aion/random"       ; trace and span ids, from the OS generator
               "aion/dynamic"      ; unblock-interrupts, first in the exporter's thread (#541)
               "aion/http-client"  ; the POST to the collector, on dexador (pre-publication issue 202)
               "com.inuoe.jzon"    ; the OTLP JSON encoding
               "quri"              ; percent-decoding OTEL_EXPORTER_OTLP_HEADERS' values
               "bordeaux-threads") ; the exporter's thread, lock and condition variable
  :serial t
  :components ((:module "src/trace"
                :serial t
                :components ((:file "packages")
                             (:file "attributes")  ; every attribute name, in one place
                             (:file "tracer")      ; events -> spans
                             (:file "export"))))   ; in memory, and OTLP/HTTP JSON
  :in-order-to ((test-op (test-op "praxeon/trace/tests"))))

(defsystem "praxeon/trace/tests"
  :description "praxeon/trace: span trees from stub-provider turns, content withheld by default, and OTLP export to a stub collector on 127.0.0.1 (#1225)."
  :depends-on ("praxeon/trace" "praxeon" "aion/log" "aion/test-http" "com.inuoe.jzon"
               "bordeaux-threads" "fiveam")
  :components ((:module "tests" :components ((:file "trace-tests"))))
  :perform (test-op (o c) (symbol-call :praxeon/trace/tests '#:run-tests)))
;;; Evals (#1224): run agents against fixed cases, grade the runs, compare with a baseline and
;;; decide whether a build passes. Opt-in, outside core. The grade type and the aggregation are
;;; Coalton (src/eval/core.lisp); running agents and calling the judge are the CL shell.
(defsystem "praxeon/persona"
  :description "Personas as versioned definitions an agent is built from: the record, its file, its version and local stores (#1547, ADR-0004)."
  :author "Bob <eternal.recursion@proton.me>"
  :license "MIT"
  :version "0.0.0"
  :depends-on ("praxeon"
               "coalton"           ; core.lisp is Coalton
               "aion/boundary"     ; the lists core.lisp takes are checked before the call (#110)
               "aion/log"          ; a persona that names a tool the app did not register
               "aion/random"       ; an authored persona's id
               "ironclad"          ; the version is a SHA-256 of the canonical text
               "com.inuoe.jzon"    ; a tool's schema, as the request will have it, to count its tokens
               "bordeaux-threads") ; the memory store's lock
  :serial t
  :components ((:module "src/persona"
                :serial t
                :components ((:file "packages")
                             (:file "core")
                             (:file "persona")
                             (:file "agent")         ; an agent built from a persona (ADR-0004)
                             (:file "trial"))))      ; a persona's sample prompts, run before it is saved
  :in-order-to ((test-op (test-op "praxeon/persona/tests"))))

(defsystem "praxeon/persona/tests"
  :description "Tests for praxeon/persona: the file, the canonical text and version, validation, the store and the library (#1547)."
  :author "Bob <eternal.recursion@proton.me>"
  :license "MIT"
  :depends-on ("praxeon/persona" "praxeon" "fiveam")
  :serial t
  :components ((:file "tests/persona-tests")
               (:file "tests/persona-agent-tests")
               (:file "tests/persona-trial-tests"))
  :perform (test-op (o c) (uiop:symbol-call :praxeon/persona/tests :run-tests)))

;;; Pages an app embeds to create and edit its personas and teams (#1547 step 4). Opt-in.
(defsystem "praxeon/persona-ui"
  :description "Pages an app embeds to create and edit its personas and teams (#1547)."
  :author "Bob <eternal.recursion@proton.me>"
  :license "MIT"
  :depends-on ("praxeon/persona"
               "hyperion" "hyperion/kit"     ; the request, the form fields and the page header
               "praxeon" "aion/dynamic" "aion/log" "aion/random"   ; "try it": a thread, its log and a trial's address
               "spinneret" "bordeaux-threads")
  :serial t
  :components ((:file "src/persona-ui") (:file "src/persona-ui-trial"))
  :in-order-to ((test-op (test-op "praxeon/persona-ui/tests"))))

(defsystem "praxeon/persona-ui/tests"
  :description "Tests for praxeon/persona-ui: its pages and forms, driven as a Clack app, for a user and an operator (#1547)."
  :depends-on ("praxeon/persona-ui" "praxeon/persona" "praxeon" "hyperion" "spinneret" "plump" "quri" "fiveam")
  :serial t
  :components ((:module "tests" :serial t
                :components ((:file "persona-ui-tests") (:file "persona-ui-trial-tests"))))
  :perform (test-op (o c) (uiop:symbol-call :praxeon/persona-ui/tests :run-tests)))

;;; The editor in an app's own page. dokimasia/examples/persona-editor runs it in a browser.
(defsystem "praxeon/examples/persona-editor"
  :description "Example: a team of personas in files, and the pages that edit and try them, in an app's own page (#1547)."
  :author "Bob <eternal.recursion@proton.me>"
  :license "MIT"
  :depends-on ("praxeon/persona-ui" "praxeon/persona" "praxeon" "hyperion"
               "hyperion/assets"             ; the page's stylesheets
               "hyperion/server-uv"          ; the app chooses its HTTP server
               "spinneret")
  :components ((:module "examples/persona-editor"
                :components ((:file "persona-editor")))))

;;; Local persona definitions in a database (#1547 step 1b). An aux system, like
;;; praxeon/results-db: praxeon's core keeps no datastore of its own.
(defsystem "praxeon/persona-db"
  :description "Local persona definitions kept in a database through mnemosyne (#1547)."
  :author "Bob <eternal.recursion@proton.me>"
  :license "MIT"
  :version "0.0.0"
  :depends-on ("praxeon/persona" "mnemosyne" "bordeaux-threads")
  :components ((:file "src/persona-db"))
  :in-order-to ((test-op (test-op "praxeon/persona-db/tests"))))

(defsystem "praxeon/persona-db/tests"
  :description "praxeon/persona-db on SQLite, and on Postgres when MNEMOSYNE_TEST_PG_URL is set (#1547)."
  :depends-on ("praxeon/persona-db" "praxeon/persona" "mnemosyne" "mnemosyne/sqlite" "mnemosyne/postgres" "fiveam")
  :components ((:module "tests" :components ((:file "persona-db-tests"))))
  :perform (test-op (o c) (symbol-call :praxeon/persona-db/tests '#:run-tests)))

(defsystem "praxeon/eval"
  :description "Run agents against fixed cases, grade them, and fail a build when results get worse (#1224)."
  :author "Bob <eternal.recursion@proton.me>"
  :license "MIT"
  :version "0.0.0"
  :depends-on ("praxeon"
               "coalton"           ; core.lisp is Coalton
               "aion/boundary"     ; the case counts are checked before they enter core.lisp (#110)
               "aion/sexp"         ; a dataset file is read as plain data (#972)
               "com.inuoe.jzon"    ; the report is JSON
               "cl-ppcre")         ; the regular-expression grader; dexador already loads it
  :serial t
  :components ((:module "src/eval"
                :serial t
                :components ((:file "packages")
                             (:file "core")
                             (:file "eval")
                             (:file "report"))))
  :in-order-to ((test-op (test-op "praxeon/eval/tests"))))

;;; The example agent and dataset for praxeon/eval (#1224).
(defsystem "praxeon/examples/eval"
  :description "An order-support agent and a dataset that grades it with praxeon/eval (#1224)."
  :author "Bob <eternal.recursion@proton.me>"
  :license "MIT"
  :depends-on ("praxeon" "praxeon/eval")
  :components ((:module "examples/eval"
                :components ((:file "support")
                             (:static-file "support.sexp")))))

(defsystem "praxeon/eval/tests"
  :description "praxeon/eval with stub providers for the agent and the judge, so no network (#1224)."
  :depends-on ("praxeon/eval" "praxeon/examples/eval" "praxeon" "aion/boundary"
               "aion/sexp"         ; a dataset with code in it is refused with UNSAFE-DATA
               "com.inuoe.jzon" "fiveam")
  :components ((:module "tests" :components ((:file "eval-tests"))))
  :perform (test-op (o c)
             (uiop:symbol-call :fiveam :run! (uiop:find-symbol* :eval :praxeon/eval/tests))))

(defsystem "praxeon/web-search"
  :description "A web-search Means (Tavily-backed) for Praxeon agents."
  :author "Bob <eternal.recursion@proton.me>"
  :license "MIT"
  :depends-on ("praxeon" "dexador" "com.inuoe.jzon"
               "aion/http-client")   ; web-search.lisp calls http:send-request directly
  :serial t
  :components ((:file "src/web-search")))

;;; A read-web-page Means (#757): open a URL the user gives and read its text, through Tavily's
;;; /extract when there is a key and otherwise through aion/http-client's FETCH-PUBLIC.
(defsystem "praxeon/web-page"
  :description "A read-web-page Means for Praxeon agents, with address checks and quoted output."
  :author "Bob <eternal.recursion@proton.me>"
  :license "MIT"
  :depends-on ("praxeon" "aion/http-client" "aion/log" "com.inuoe.jzon" "quri"
               "plump")              ; the page's readable text, as hyperion/import parses HTML
  :serial t
  :components ((:file "src/web-page")))

;;; An image-generation Means behind a neutral protocol, with OpenAI's Image API as its first
;;; provider (#758). Opt-in: an app registers it with REGISTER-OPENAI-IMAGE, which registers
;;; nothing when there is no key.
(defsystem "praxeon/image"
  :description "A generate-image Means for Praxeon agents, behind a neutral image protocol."
  :author "Bob <eternal.recursion@proton.me>"
  :license "MIT"
  :depends-on ("praxeon" "aion/http-client" "aion/log" "com.inuoe.jzon"
               "cl-base64"            ; the provider sends each image as base64
               "aion/random"          ; the multipart boundary of an edit, from the OS generator
               "aion/retry")          ; IMAGE-REQUEST-FAILED's TRANSIENCE and RETRY-AFTER (#79)
  :serial t
  :components ((:file "src/image")
               (:file "src/image-google")))  ; Google's Gemini API as a second provider (#758)

;;; A general one-shot translation capability (any agent): translate text between
;;; languages via a possibly-different, translation-tuned model. Elise uses it to
;;; converse in the user's locale; provider-neutral, so it's just praxeon + llm.
(defsystem "praxeon/translate"
  :description "One-shot LLM translation for Praxeon agents (locale-aware)."
  :author "Bob <eternal.recursion@proton.me>"
  :license "MIT"
  :depends-on ("praxeon")
  :serial t
  :components ((:file "src/translate")))

;;; ChatRBT: the motivating example for Elenchon -- a conversational front to the
;;; RBT pipeline (English requirement -> Cause-Effect Graph -> functional test
;;; cases). Hosted here in Praxeon (beside Elise) so the dependency is acyclic:
;;; the example depends on both praxeon and elenchon; neither framework depends on
;;; it, and elenchon's repo never pulls praxeon/hyperion. Placeholder while
;;; Elenchon's CEG core/solver land. The popup web UX (praxeon/web) is pending.
(defsystem "praxeon/chat-rbt"
  :description "ChatRBT: English requirements -> Cause-Effect Graphs -> test cases (Elenchon's PoC)."
  :author "Bob <eternal.recursion@proton.me>"
  :license "MIT"
  :depends-on ("praxeon" "elenchon")   ; + praxeon/web for the popup UX (pending)
  :serial t
  :components ((:module "examples/chat-rbt"
                :serial t
                :components ((:file "chat-rbt")))))

;;; The Ouranos IDE proof of concept (#1218): a desktop of windows in one image, with a
;;; Coalton REPL, a clock, a chart from SQLite, an agent and an inspector. It is in praxeon
;;; because it needs praxeon, the rightmost framework it uses. It is an application, so it
;;; declares its HTTP server: hyperion/server-uv, hyperion's own, which needs libuv built once
;;; with scripts/build-libuv.lisp. START gives it a pool of handler threads, because each open
;;; page holds one for its GET /events stream.
(defsystem "praxeon/examples/ouranos-ide"
  :description "Example: the Ouranos IDE proof of concept, a desktop of live windows in one SBCL image (#1218)."
  :author "Bob <eternal.recursion@proton.me>"
  :license "MIT"
  :depends-on ("praxeon" "praxeon/chat-ui"          ; the agent and its chat bubbles
               "hyperion" "hyperion/desktop-ui"     ; the server and the window desktop
               "hyperion/desktop"                   ; run-app, for the native window
               "cons/coalton-repl"                  ; the Coalton REPL engine
               "mnemosyne" "mnemosyne/sqlite"                          ; the chart's SQLite query
               "praxeon/examples/ouranos-ide/runtime" ; the editor's Coalton runtime client
               "hyperion/server-uv"                 ; the HTTP server START uses
               "aion/fs"                            ; LINK-P, for a project's paths on Windows (#1228)
               "spinneret"
               ;; rename(2) and mkdir for a project's files (#1228)
               (:feature :unix (:require "sb-posix")))
  ;; editor/ holds the editor window's script bundle, which editor/build.sh builds once with
  ;; npm and esbuild and which is committed, so loading or running this needs no Node.
  :components ((:module "examples/ouranos-ide"
                :serial t
                :components ((:file "project")      ; a project folder's files (#1228)
                             (:file "ide")
                             (:file "editor")
                             (:file "files")        ; the files window and the editor's tabs
                             (:static-file "editor/ouranos-editor.min.js")
                             (:static-file "editor/ouranos-editor.min.js.sha256"))))
  :in-order-to ((test-op (test-op "praxeon/examples/ouranos-ide/tests"))))

(defsystem "praxeon/examples/ouranos-ide/tests"
  :description "The Ouranos IDE example's windows, driven through its routes and over HTTP on 127.0.0.1."
  :author "Bob <eternal.recursion@proton.me>"
  :license "MIT"
  :depends-on ("praxeon/examples/ouranos-ide" "praxeon" "hyperion" "hyperion/desktop-ui"
               "hyperion/test-ports" "cons/coalton-repl" "mnemosyne" "mnemosyne/sqlite" "mnemosyne/postgres" "dexador" "quri" "fiveam"
               "praxeon/examples/ouranos-ide/runtime" ; the editor tests stop its runtime
               "ironclad"                     ; the SHA-256 of the committed editor bundle
               "hyperion/assets"              ; the browser test's page loads the vendored htmx
               "hyperion/assets/tests"        ; its headless browser helpers
               "aion/cdp"                     ; FIND-BROWSER names the browser the test runs (#1028)
               "hyperion/server-uv"           ; the server the tests start
               "spinneret"                    ; it escapes what its server sends back
               "aion/fs"                      ; temporary folders and links for the project tests
               (:require "sb-bsd-sockets"))   ; the test that reads GET /events over a socket
  :components ((:module "examples/ouranos-ide"
                :components ((:file "tests"))))
  :perform (test-op (o c) (uiop:symbol-call :praxeon/examples/ouranos-ide/tests :run-tests)))

;;; A spike for the IDE's code editor (#1218): a client for Coalton's `mine/runtime` server
;;; running in a child SBCL. The child loads `mine/runtime`; this image does not, so the
;;; system depends on nothing but SBCL's sockets. child.lisp is what the child loads, and it
;;; is a static file because this image must not compile it.
(defsystem "praxeon/examples/ouranos-ide/runtime"
  :description "Spike: a client for Coalton's mine/runtime evaluation server in a child SBCL (#1218)."
  :author "Bob <eternal.recursion@proton.me>"
  :license "MIT"
  :depends-on ((:require "sb-bsd-sockets"))
  :components ((:module "examples/ouranos-ide/runtime"
                :components ((:file "client")
                             (:static-file "child.lisp"))))
  :in-order-to ((test-op (test-op "praxeon/examples/ouranos-ide/runtime/tests"))))

(defsystem "praxeon/examples/ouranos-ide/runtime/tests"
  :description "The runtime client against a real child SBCL: diagnostics, completion, types, interrupt, stop."
  :author "Bob <eternal.recursion@proton.me>"
  :license "MIT"
  :depends-on ("praxeon/examples/ouranos-ide/runtime" "fiveam")
  :components ((:module "examples/ouranos-ide/runtime"
                :components ((:file "tests"))))
  :perform (test-op (o c) (uiop:symbol-call :praxeon/examples/ouranos-ide/runtime/tests :run-tests)))

(defsystem "praxeon/elise"
  :description "Elise: a reflective, psychologically-informed conversational actor."
  :author "Bob <eternal.recursion@proton.me>"
  :license "MIT"
  :depends-on ("praxeon" "praxeon/web"      ; web enables `bin/elise --server`
               "aion/boundary"              ; RESPOND-TURN checks its chain (#110)
               "aion/interceptor"           ; the element type of that check
               "hyperion"                   ; elise.lisp calls i18n:translate directly
               "praxeon/web-search"         ; gives Elise the web-search means
               "praxeon/translate"          ; lets Elise converse in the user's locale
               ;; THE APP declares its HTTP backend, not the framework (pre-publication issue 139/pre-publication issue 218). Elise
               ;; is a real deployable with `bin/elise --server', so it is the layer where
               ;; this choice belongs. The native server, which answers SIGTERM (#373; it was
               ;; Hunchentoot before). Not Woo, which does not answer SIGTERM (measured -- see
               ;; praxeon/web below and hyperion/docs/signals-and-shutdown.md).
               "hyperion/server-uv")
  :serial t
  :components ((:module "examples/elise"
                :serial t
                :components ((:file "elise")))))

(defsystem "praxeon/tests"
  :description "Test suite for Praxeon."
  :depends-on ("praxeon" "praxeon/web-search" "praxeon/translate" "aion/boundary" "aion/log"
               "log4cl"               ; the #807 test puts the log's setup back after capturing it
               "praxeon/image" "cl-base64"   ; the #758 tests encode the image the stub sends
               "aion/signature"       ; the #67 tests mint grant tokens
               "praxeon/web-page" "aion/test-http"  ; the #757 tests serve pages from 127.0.0.1
               "aion/http-client"     ; the #719 tests build an http-error to stand for a refused connection
               "aion/retry"           ; the #79 tests set a retry policy and record its waits
               "quri"                 ; the #1034 tests read a provider's request URL as the request does
               "cl-ppcre"             ; the #1459 sweep of praxeon/src for requests sent unchecked
               "fiveam"
               "aion/test-threads"    ; the #531 tests continue a held turn on another thread
               "aion/dynamic"         ; the #1172 test starts a thread through INHERITING
               ;; The #678 tests answer the meta impl from a server on 127.0.0.1. An SBCL
               ;; contrib, declared because it otherwise arrives only through usocket.
               (:require "sb-bsd-sockets"))
  :serial t
  :components ((:module "tests"
                :serial t
                :components ((:file "praxeon-tests")
                             ;; #758: in the PRAXEON suite, after praxeon-tests, whose
                             ;; %SERVE-REPLIES and scripted provider it uses
                             (:file "image-tests")
                             ;; #758: the Google provider, after image-tests, whose image helpers it uses
                             (:file "image-google-tests")
                             ;; #1034: where each provider sends, after image-tests, whose
                             ;; providers it makes
                             (:file "endpoint-tests")
                             (:file "web-page-tests")
                             ;; #827: untrusted content in a turn, using the stub reader pattern
                             (:file "reader-guard-tests")
                             ;; #984: streaming a completion from stub servers, and cancelling it
                             (:file "stream-tests")
                             ;; #1293: a provider set to stay local, after stream-tests
                             (:file "stay-local-tests")
                             ;; #1172: vendor-specific request fields, after stream-tests,
                             ;; whose stub servers it uses
                             (:file "extra-body-tests")
                             ;; #1368: a tool call's extra_content, after stream-tests, whose
                             ;; stub-server helpers it uses
                             (:file "extra-content-tests")
                             ;; #1373: openai-compatible's :reasoning-effort, after stream-tests,
                             ;; whose stub server and replies it uses
                             (:file "reasoning-effort-tests")
                             ;; #1434: max_completion_tokens for OpenAI's API, after
                             ;; stream-tests, whose stub server and replies it uses
                             (:file "token-limit-field-tests")
                             ;; #1455: the llama-cpp backend, no default model, PRAXEON_OFFLINE
                             (:file "local-model-defaults-tests")
                             ;; #1459: while PRAXEON_OFFLINE is on, only allowed hosts. After
                             ;; stay-local-tests and local-model-defaults-tests, whose helpers it uses.
                             (:file "offline-hosts-tests")
                             ;; #1370: structured output on Anthropic models that refuse a
                             ;; forced tool choice, after stream-tests, whose stub server it uses
                             (:file "anthropic-structured-tests")
                             ;; #1373: OpenAI's Responses API, after stream-tests and
                             ;; praxeon-tests, whose stub server and fixtures it uses
                             (:file "responses-tests")
                             ;; #1171: where an Ollama model runs
                             (:file "ollama-location-tests")
                             ;; #1546: which models a provider offers
                             (:file "model-list-tests")
                             ;; #987: a call's arguments against the means's schema
                             (:file "means-arguments-tests"))))
  :perform (test-op (op c)
             (uiop:symbol-call :fiveam :run! (uiop:find-symbol* :praxeon :praxeon/tests))))

;;; praxeon/web's OWN suite, and the reason it is a separate system rather than another file
;;; in praxeon/tests: driving a real server needs a real backend, and which backend is the
;;; APPLICATION's choice -- praxeon/web must keep declaring none (pre-publication issue 139/ADR-0011, pre-publication issue 218).
;;; A test system is an application for that purpose, so this one declares hyperion/server-uv,
;;; the native server, as praxeon/elise does (#373; both declared Hunchentoot before), and the
;;; core suite stays free of an HTTP server it has no use for. It needs a built libuv, so it
;;; runs in verify-tree's uv axis.
;;;
;;; IT EXISTS BECAUSE praxeon/web EXPORTED A SURFACE AND NOTHING LOADED IT (pre-publication issue 151). The two
;;; existing tests that mention it read its .asd rather than loading the system, so they pass
;;; with no handler in the image -- and a layer no suite loads cannot report that its
;;; consumers are working around it, which is how elise's hand-rolled sleep loop survived.
(defsystem "praxeon/retrieval-http"
  :description "A search of a corpus as a JSON request and reply, with each chunk's score from every stage (#1506)."
  :author "Bob <eternal.recursion@proton.me>"
  :license "MIT"
  :version "0.0.0"
  ;; Not hyperion: praxeon/service, which does not load it, serves this too.
  :depends-on ("praxeon" "praxeon/retrieval" "mnemosyne" "aion/log" "com.inuoe.jzon")
  :components ((:file "src/retrieval-http"))
  :in-order-to ((test-op (test-op "praxeon/retrieval-http/tests"))))

(defsystem "praxeon/retrieval-http/tests"
  :description "praxeon/retrieval-http on SQLite, alone and behind praxeon/web's route (#1506)."
  :depends-on ("praxeon/retrieval-http" "praxeon/retrieval" "praxeon" "praxeon/web" "hyperion"
               "mnemosyne" "mnemosyne/sqlite" "aion/signature" "aion/test-threads"
               "com.inuoe.jzon" "fiveam")
  :components ((:module "tests" :components ((:file "retrieval-http-tests"))))
  :perform (test-op (o c) (uiop:symbol-call :praxeon/retrieval-http/tests '#:run-tests)))

(defsystem "praxeon/web/tests"
  :description "Test suite for praxeon/web: the blocking entry, and the surface."
  :depends-on ("praxeon/web" "praxeon" "hyperion"   ; web-tests.lisp calls actor: and server:
               "praxeon/chat-ui" "hyperion/assets"  ; the bubble and embed tests (#67)
               "hyperion/assets/tests" "hyperion/test-ports"  ; the embed test's headless browser
               "aion/cdp"                    ; FIND-BROWSER names that browser (#1028)
               "aion/dynamic"                ; unblock-interrupts in the #1618 tests' threads
               "aion/uv"                     ; %BROWSER-OR-SKIP asks whether libuv loads (#1544)
               "hyperion/server-uv" "fiveam" "aion/test-threads" "aion/log"
               "aion/signature" "com.inuoe.jzon"  ; the #67 tests mint grants and read JSON
               "aion/test-http" "aion/http-client"   ; the #1339 tests: a stub provider, a request
               "praxeon/assistant-pane" "praxeon/assistant"     ; the #1544 pane, and its example
               "praxeon/examples/assistant-pane" "spinneret")
  :serial t
  :components ((:module "tests"
                :serial t
                :components ((:file "web-tests")
                             (:file "web-stream-tests")
                             (:file "web-service-tests")
                             (:file "web-checked-reply-tests")   ; after both, whose helpers it uses
                             (:file "web-approval-tests")
                             (:file "web-prefix-tests")
                             (:file "chat-fragment-tests")
                             ;; #1544: after chat-fragment-tests, whose browser helpers it uses
                             (:file "assistant-pane-tests"))))
  :perform (test-op (op c)
             (uiop:symbol-call :fiveam :run!
                               (uiop:find-symbol* :praxeon-web :praxeon/web/tests))))

;;; The chat widget's parts: the stylesheet, bubbles, composer, gate and scripts that the full
;;; chat page and the embed panel are both made of (#67).
(defsystem "praxeon/chat-ui"
  :description "The chat widget's parts, shared by praxeon/web's page and its embed panel."
  :author "Bob <eternal.recursion@proton.me>"
  :license "MIT"
  :depends-on ("hyperion"                    ; js helpers, markdown, output style
               "spinneret" "parenscript")
  :components ((:file "src/chat-ui")))

;;; The offline question-answering service (#1517), the program deploy/praxeon-service runs.
(defsystem "praxeon/service"
  :description "The offline question-answering service: documents in over HTTP, and answers from them by local models (#1517)."
  :author "Bob <eternal.recursion@proton.me>"
  :license "MIT"
  :version "0.0.0"
  :depends-on ("praxeon" "praxeon/models" "praxeon/retrieval" "praxeon/tika"
               "praxeon/retrieval-http"        ; POST /retrieve (#1506)
               "mnemosyne" "mnemosyne/postgres"
               ;; It is a program and not a library, so it chooses its HTTP server: the native one.
               ;; Not hyperion itself: src/service.lisp says why.
               "hyperion/server-uv" "quri"
               "aion/evp" "aion/random" "aion/random/openssl"   ; the startup FIPS check (#1540)
               "aion/log" "com.inuoe.jzon")
  :components ((:file "src/service"))
  :in-order-to ((test-op (test-op "praxeon/service/tests"))))

(defsystem "praxeon/service/tests"
  :description "praxeon/service end to end: stand-in model and Tika servers on loopback, and a real Postgres (#1517)."
  :depends-on ("praxeon/service" "praxeon" "praxeon/retrieval" "mnemosyne" "mnemosyne/postgres"
               "hyperion/server-uv"
               "aion/test-http" "aion/http-client" "aion/log"
               "aion/evp"                     ; asks whether libcrypto is installed
               "ironclad"                     ; the manifests' digests, as a second implementation
               "usocket" "sb-posix" "com.inuoe.jzon" "fiveam")
  :components ((:module "tests" :components ((:file "service-tests"))))
  :perform (test-op (o c) (uiop:symbol-call :praxeon/service/tests :run-tests)))

;;; An assistant with personas, each its own praxeon/web conversation, served as a JSON API under
;;; one prefix for an app's own chat panel (#1544). Opt-in.
(defsystem "praxeon/assistant"
  :description "An assistant with personas, served as a JSON API under one prefix for an app's own chat panel."
  :author "Bob <eternal.recursion@proton.me>"
  :license "MIT"
  :depends-on ("praxeon" "praxeon/web"       ; one praxeon/web service app per persona, under a prefix
               "praxeon/agent-backend"       ; the backend's state and the conditions that set it
               "praxeon/approval-link"       ; a CLI's tool servers ask the user through it (#1618)
               "aion/dynamic"                ; unblock-interrupts in a backend check's thread
               "aion/log"                    ; when no way to ask can be offered
               "com.inuoe.jzon")             ; the personas and status routes' JSON
  :components ((:file "src/assistant"))
  :in-order-to ((test-op (test-op "praxeon/assistant/tests"))))

;;; The assistant's chat in hyperion/kit's pane, with a persona picker (#1544). Opt-in.
(defsystem "praxeon/assistant-pane"
  :description "An assistant's personas in a pane that docks, floats and minimizes, for an app's own pages."
  :author "Bob <eternal.recursion@proton.me>"
  :license "MIT"
  :depends-on ("praxeon/assistant"           ; the check of the personas, and the routes the script calls
               "praxeon/chat-ui"             ; each persona's chat
               "hyperion" "hyperion/kit"     ; the CSRF token, output style, and the pane
               "spinneret" "parenscript")
  :components ((:file "src/assistant-pane"))
  :in-order-to ((test-op (test-op "praxeon/web/tests"))))

;;; Its example: a page with the pane, two personas and answers from a script, so it needs no model.
(defsystem "praxeon/examples/assistant-pane"
  :description "Example: an assistant with two personas in a pane that docks, floats and minimizes (#1544)."
  :author "Bob <eternal.recursion@proton.me>"
  :license "MIT"
  :depends-on ("praxeon/assistant-pane" "praxeon/assistant" "praxeon" "hyperion"
               "hyperion/assets"             ; the stylesheets of the page and the pane
               "hyperion/server-uv"          ; the app chooses its HTTP server
               "spinneret" "com.inuoe.jzon")
  :components ((:module "examples/assistant-pane"
                :components ((:file "assistant-pane")))))

(defsystem "praxeon/assistant/tests"
  :description "Test suite for praxeon/assistant, driving its HTTP API directly."
  :depends-on ("praxeon/assistant" "praxeon" "praxeon/web" "praxeon/agent-backend"
               "praxeon/approval-link"      ; the fake sessions ask as a tool server does (#1618)
               "praxeon/persona"            ; persona-choices with the request's caller (#1544)
               "aion/dynamic"               ; unblock-interrupts in the threads the tests start
               "hyperion" "com.inuoe.jzon" "fiveam")
  :components ((:module "tests" :components ((:file "assistant-tests"))))
  :perform (test-op (o c) (uiop:symbol-call :praxeon/assistant/tests :run-tests)))

;;; A web + REST surface for Praxeon agents (HTMX UI). The server backend is
;;; the APPLICATION's choice and is declared by the application -- this system deliberately
;;; declares none (pre-publication issue 139/ADR-0011, applied here by pre-publication issue 218). See the :depends-on comment below.
(defsystem "praxeon/web"
  :description "A Clack-based web + REST surface for Praxeon agents (HTMX UI)."
  :author "Bob <eternal.recursion@proton.me>"
  :license "MIT"
  :depends-on ("praxeon" "hyperion"          ; server, hot-reload, request utils, JS
               "aion/dynamic"                ; web.lisp wraps the turn thread in INHERITING
               "aion/random"                 ; a session id (web-session.lisp, #67), an approval's id
               "aion/log"                    ; approvals.lisp logs how a question was decided (#1618)
               "hyperion/assets"             ; vendored htmx/Bulma, embedded (no CDN)
               "praxeon/chat-ui"             ; the page's parts, shared with the embed panel
               "spinneret" "com.inuoe.jzon"  ; still used directly by the chat UI
               "parenscript"                 ; the page's stream client (#67)
               ;; The HTTP backend is the APP's choice, not hyperion's (pre-publication issue 139): the
               ;; native hyperion/server-uv, or a Clack handler system the app adds itself
               ;; (hyperion/docs/user-guide.md, "Choosing a server").
               ;; NO HTTP BACKEND HERE, deliberately -- the same decision hyperion took
               ;; at pre-publication issue 139 / ADR-0011, which this system was simply missed by. See the long
               ;; comment in hyperion.asd: a FRAMEWORK does not get to choose the
               ;; APPLICATION's HTTP server. praxeon/web is a framework aux system, so the
               ;; app declares the handler it wants and hyperion/server:default-server
               ;; picks from what the image actually loaded.
               ;;
               ;; It used to declare clack-handler-woo on Unix, which meant every praxeon
               ;; web app deployed on Linux or macOS ran on Woo without ever choosing it --
               ;; and WOO DOES NOT ANSWER SIGTERM (pre-publication issue 218). Measured 3x per cell on macOS,
               ;; and 21 runs on Linux before that; hunchentoot and the native :uv backend
               ;; both keep the signal, in both modes:
               ;;
               ;;   woo          toplevel/serve-forever   TIMEOUT
               ;;   hunchentoot  toplevel/serve-forever   FIRED
               ;;   uv           toplevel/serve-forever   FIRED
               ;;
               ;; So a supervisor's SIGTERM was ignored, SIGKILL arrived after the grace
               ;; period, in-flight requests were dropped and no shutdown hook ran -- for
               ;; an app that had never asked for Woo. hyperion/docs/signals-and-shutdown.md
               ;; already said "an app that a supervisor must be able to stop should not
               ;; declare Woo"; the defect was that praxeon declared it on the app's behalf.
               ;;
               ;; An image with no handler fails at DEFAULT-SERVER with NO-SERVER-BACKEND
               ;; -- loudly, at startup, naming the problem. That is the intended outcome
               ;; and is why nothing is substituted here.
               )
  :serial t
  :components ((:file "src/web-session") (:file "src/approvals") (:file "src/web"))
  ;; An unregistered suite, an unrun suite and a passing suite are identical at the exit
  ;; code, so the suite is wired to the system it tests rather than left to be remembered.
  :in-order-to ((test-op (test-op "praxeon/web/tests"))))
