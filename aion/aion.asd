;;;; aion.asd --- system definitions for Aion
;;;;
;;;; Aion (Αἰών, "the eternal"): a Coalton-first functional standard library for
;;;; Common Lisp -- persistent collections, a consistent sequence/collection
;;;; protocol, and the Clojure-goodness (transducers, optics, lazy-seq, threading)
;;;; that Coalton's already-strong core doesn't yet cover. Two faces: a typed
;;;; Coalton layer and a pure-CL layer. The name = immutability (values that never
;;;; change). See docs/roadmap.md, docs/coalton-gap-analysis.md, docs/aion-vision.md.

;;; --- dexador without cl+ssl on macOS (#905) ----------------------------------------------
;;;
;;; On macOS, aion/http-client makes every https request over aion/tls, and Security.framework
;;; decides whether to trust the server (#905), so nothing needs cl+ssl or OpenSSL. dexador still
;;; loads cl+ssl unless :DEXADOR-NO-SSL is on *FEATURES* when its plan is made and its sources are
;;; compiled: dexador.asd decides its cl+ssl dependency from the feature, and its usocket backend
;;; tests it with reader conditionals. aion/http-client then supplies dexador's TLS itself
;;; (src/http-client/macos-tls.lisp).
;;;
;;; WHY HERE, the same reason as :HUNCHENTOOT-NO-SSL at the top of hyperion.asd: ASDF reads this
;;; file before it resolves the :DEPENDS-ON of any system below, so the tree, the gate and the
;;; desktop build all see the feature before dexador's plan is made. The same form is at the top
;;; of hermes.asd, praxeon.asd and hyperion.asd, the other files that name dexador. A dexador
;;; compiled before the feature was set still imports cl+ssl; macos-tls.lisp refuses to load
;;; with it and names the directory to delete. An application outside the tree that depends on
;;; dexador directly must list an aion system before it, or push the feature itself.
#+os-macosx (pushnew :dexador-no-ssl *features*)

;;; A DEXADOR COMPILED BEFORE THE FEATURE. ASDF does not recompile dexador when a feature changes,
;;; so a fasl of dexador's usocket backend cached on this machine before #905, or built since by
;;; another project that loads dexador without aion, still imports cl+ssl. Loading it then fails
;;; inside dexador's DEFPACKAGE with "CL+SSL does not designate any package", which says nothing
;;; about why. This finds that fasl first, by the package name in its bytes, and says what to
;;; delete. The directory is the one ASDF's output translations give for dexador's sources, so it
;;; is right wherever this machine's fasl cache is. src/http-client/macos-tls.lisp checks the
;;; dexador already in an image, for an image that loaded dexador before reading this file.
#+os-macosx
(let* ((source (ignore-errors (asdf:system-source-directory "dexador")))
       (fasl (and source (asdf:apply-output-translations
                          (merge-pathnames "src/backend/usocket.fasl" source)))))
  (when (and fasl (probe-file fasl)
             (with-open-file (in fasl :element-type '(unsigned-byte 8))
               (let ((octets (make-array (file-length in) :element-type '(unsigned-byte 8))))
                 (search (map 'vector #'char-code "CL+SSL")
                         (subseq octets 0 (read-sequence octets in))))))
    (error "~{~A~%~}"
           (list "aion.asd: dexador's compiled files on this machine were built with cl+ssl."
                 (concatenate 'string
                              "On macOS, aion makes https requests over aion/tls and needs dexador"
                              " compiled with :DEXADOR-NO-SSL on *FEATURES* (#905). ASDF does not"
                              " recompile dexador when that feature changes.")
                 ""
                 "Delete dexador's compiled files and load again:"
                 (format nil "  ~A" (namestring (make-pathname :name nil :type nil
                                                               :directory (butlast (pathname-directory fasl) 2)
                                                               :defaults fasl)))))))

;;; DEXADOR'S MAKE-SSL-STREAM IS COMPILED NOTINLINE ON macOS (#1398, #1405). With :DEXADOR-NO-SSL,
;;; the body of dexador's MAKE-SSL-STREAM (src/backend/usocket.lisp) is a call to ERROR, so SBCL
;;; derives its result type as NIL, a function that never returns. Its caller is in the same file,
;;; and from SBCL 2.6.11 a call compiled with that derived type fails if the function returns.
;;; src/http-client/macos-tls.lisp replaces MAKE-SSL-STREAM with one that returns a TLS stream,
;;; so on 2.6.11 every https request on macOS failed with "A function with declared result type
;;; NIL returned: DEXADOR.BACKEND.USOCKET::MAKE-SSL-STREAM". 2.6.10 did not check this.
;;;
;;; A NOTINLINE proclamation in force when that file is compiled stops SBCL from using the derived
;;; type at the call. The proclamation needs the symbol, and the file defines its own package, so
;;; this method, before compiling that one file, evaluates the file's own DEFPACKAGE form, read
;;; from the file with the same *FEATURES*, and then proclaims the function NOTINLINE. The file's
;;; DEFPACKAGE then finds the package exactly as it would define it, so SBCL reports no variance.
;;; It applies to dexador's usocket component only, and only on macOS, where :DEXADOR-NO-SSL is
;;; set. A dexador fasl compiled without it is in the fasl cache only if this SBCL version compiled
;;; dexador on this machine before this method existed; delete dexador's compiled files then.
;;;
;;; THIS METHOD CAN BE REPLACED WITHOUT A WARNING. It is a :BEFORE method on ASDF's own classes,
;;; COMPILE-OP and CL-SOURCE-FILE. A CLOS generic function holds one method per qualifier and set
;;; of specializers, so any other .asd file loaded into the same image that defines a :BEFORE
;;; method on ASDF:PERFORM for those two classes replaces this one, and this one replaces it. No
;;; .asd file in this tree defines one, nor did any .asd file in the 301 Quicklisp releases
;;; installed where this was written, on 2026-12-03. If https fails on macOS with "A function with declared result type NIL returned:
;;; DEXADOR.BACKEND.USOCKET::MAKE-SSL-STREAM", look for such a method in the .asd files the app
;;; loads, then delete dexador's compiled files and load again. #1407 tracks offering dexador a
;;; NOTINLINE declaration of its own, after which this method and its helper can be removed.
#+os-macosx
(defun %aion-dexador-make-ssl-stream-notinline (file)
  (let ((defpackage
          (with-open-file (in file)
            (uiop:with-safe-io-syntax (:package :cl-user)
              (loop for form = (read in nil in)
                    until (eq form in)
                    when (and (consp form) (eq (first form) 'defpackage)
                              (string= (string (second form)) "DEXADOR.BACKEND.USOCKET"))
                      return form)))))
    (unless defpackage
      (error "aion.asd: no (defpackage dexador.backend.usocket ...) in ~A. On macOS aion compiles that file with dexador's MAKE-SSL-STREAM declared NOTINLINE (#1398), and finds the symbol through that form. Check what this dexador version changed." file))
    (eval defpackage)
    (proclaim (list 'notinline (intern "MAKE-SSL-STREAM" "DEXADOR.BACKEND.USOCKET")))))

#+os-macosx
(defmethod asdf:perform :before ((o asdf:compile-op) (c asdf:cl-source-file))
  (when (and (string= (asdf:component-name c) "usocket")
             (string= (asdf:component-name (asdf:component-system c)) "dexador"))
    (%aion-dexador-make-ssl-stream-notinline (asdf:component-pathname c))))

(defsystem "aion"
  :description "A Coalton-first functional standard library for Common Lisp."
  :author "Bob <eternal.recursion@proton.me>"
  :license "MIT"
  :version "0.0.0"
  :depends-on ("coalton"
               "alexandria")
  :serial t
  :components ((:module "src"
                :serial t
                :components ((:file "packages")
                             (:file "aion"))))
  :in-order-to ((test-op (test-op "aion/tests"))))

;;; aion/csv --- the CSV face. A separate, dependency-free system on purpose: the
;;; portable scalar-DFA backend loads on bare SBCL/CCL/ECL/ABCL with no toolchain
;;; and no Coalton compile. Native/SIMD backends (zsv, duckdb, sb-simd) will be
;;; further opt-in systems behind the same neutral protocol. See docs/csv-design.md.
(defsystem "aion/tz"
  :description "Time zones from the system's TZif files: a zone's UTC offset at an instant, and wall-clock time to UTC across daylight-saving changes (#367)."
  :author "Bob <eternal.recursion@proton.me>"
  :license "MIT"
  :version "0.0.0"
  ;; No :depends-on. uiop arrives with ASDF, and no system here declares it (scripts/checkers.asd).
  :depends-on ()
  :serial t
  :components ((:module "src/tz"
                :serial t
                :components ((:file "packages")
                             (:file "tz"))))
  :in-order-to ((test-op (test-op "aion/tz/tests"))))

(defsystem "aion/tz/tests"
  :description "aion/tz on synthetic TZif data everywhere, and on the system's zones where it has them (#367)."
  :depends-on ("aion/tz" "fiveam")
  :components ((:module "tests" :components ((:file "tz-tests"))))
  :perform (test-op (o c) (symbol-call :aion/tz/tests '#:run-tests)))

(defsystem "aion/csv"
  :description "Backend-neutral CSV: dialects, a scalar-DFA reader/writer, and reducible row streams (the dependency-free `portable` backend + conformance oracle)."
  :author "Bob <eternal.recursion@proton.me>"
  :license "MIT"
  :version "0.0.0"
  :depends-on ()
  :serial t
  :components ((:module "src/csv"
                :serial t
                :components ((:file "packages")
                             (:file "reduced")
                             (:file "conditions")
                             (:file "dialect")
                             (:file "parse")
                             (:file "write"))))
  :in-order-to ((test-op (test-op "aion/csv/tests"))))

;;; aion/csv/types --- the typed core of the CSV reader (Coalton). A SEPARATE, OPT-IN
;;; system: `aion/csv` above is dependency-free on purpose, so it must not gain Coalton.
;;; This holds the state machine as a checked type plus a reference parser built from it;
;;; the conformance test requires the shipping parser to agree with that reference.
(defsystem "aion/csv/types"
  :description "The typed core of aion/csv: a total ParseState transition and a provably-distinct Dialect, in Coalton."
  :author "Bob <eternal.recursion@proton.me>"
  :license "MIT"
  :version "0.0.0"
  :depends-on ("coalton")
  :serial t
  :components ((:module "src/csv"
                :serial t
                :components ((:file "types-packages")
                             (:file "types"))))
  :in-order-to ((test-op (test-op "aion/csv/types/tests"))))

(defsystem "aion/csv/types/tests"
  :description "Totality of the CSV transition, the Dialect invariant, and conformance between the typed reference parser and the shipping one."
  :depends-on ("aion/csv/types" "aion/csv" "fiveam")
  :serial t
  :components ((:module "tests"
                :serial t
                :components ((:file "csv-types"))))
  ;; Signals when a check fails, so that the exit code says so; aion/tests runs this
  ;; through :in-order-to and relies on it (#992).
  :perform (test-op (o c)
             (unless (uiop:symbol-call :aion/csv/types/tests :run-tests)
               (error "aion/csv/types/tests: a check failed; the FiveAM report above says which"))))

;;; aion/sexp --- a safe reader and writer for s-expression data from outside the program
;;; (#972). Dependency-free on purpose, like aion/csv: plain CL, its own parser, no CL:READ.
(defsystem "aion/sexp"
  :description "Read and write s-expression data safely: plain data only, nothing interned, every size and depth bounded."
  :author "Bob <eternal.recursion@proton.me>"
  :license "MIT"
  :version "0.0.0"
  :depends-on ()
  :components ((:module "src/sexp" :components ((:file "sexp"))))
  :in-order-to ((test-op (test-op "aion/sexp/tests"))))

(defsystem "aion/sexp/tests"
  :description "Each attack #972 names, refused, beside the standard reader that falls for it; the limits; and round trips."
  :depends-on ("aion/sexp" "fiveam")
  :components ((:module "tests" :components ((:file "sexp"))))
  :perform (test-op (o c) (uiop:symbol-call :aion/sexp/tests :run-tests)))

(defsystem "aion/csv/tests"
  :description "Conformance tests for aion/csv (RFC 4180 + edge cases)."
  :depends-on ("aion/csv" "fiveam")
  :serial t
  :components ((:module "tests"
                :serial t
                :components ((:file "csv"))))
  ;; Signals when a check fails, so that the exit code says so; aion/tests runs this
  ;; through :in-order-to and relies on it (#992).
  :perform (test-op (o c)
             (unless (uiop:symbol-call :aion/csv/tests :run-tests)
               (error "aion/csv/tests: a check failed; the FiveAM report above says which"))))

;;; aion/uv --- libuv for Common Lisp. A separate, OPT-IN system: core aion stays pure
;;; and toolchain-free, while consumers that want an event loop, async/sync filesystem
;;; operations, timers or filesystem watching depend on aion/uv explicitly.
;;;
;;; The shared library is NOT a build-time dependency of loading this system -- it is
;;; located and loaded on first use (see src/uv/library.lisp), so a machine without it
;;; can still compile and inspect the code. Build it with:
;;;   sbcl --script scripts/build-libuv.lisp        (needs a C compiler; no cmake/make)
;;; That is ADR-0011's lesson applied: Woo bound libev at LOAD time, which is why every
;;; desktop bundle died on a clean machine.
(defsystem "aion/uv"
  :description "libuv bound for Common Lisp: an event loop, synchronous and asynchronous filesystem operations, timers, and filesystem watching, with a typed Coalton core."
  :author "Bob <eternal.recursion@proton.me>"
  :license "MIT"
  :version "0.0.0"
  :depends-on ("cffi" "coalton"
               "aion/path"        ; native-path is aion/path:native-name (#1103)
               "aion/platform"    ; *search-source-tree*: a bundle does not search vendor/ (#472)
               "aion/dynamic")    ; unblock-interrupts, first in the loop thread (#541)
  :serial t
  :components ((:module "src/uv"
                :serial t
                :components ((:file "packages")
                             (:file "library")
                             (:file "ffi")
                             (:file "types")
                             (:file "conditions")
                             (:file "loop")
                             (:file "fs")
                             (:file "timer")
                             (:file "watch")
                             (:file "introspect"))))
  :in-order-to ((test-op (test-op "aion/uv/tests"))))

;;; aion/tls --- TLS over the mbedTLS this tree builds (#125). Opt-in, like aion/uv: nothing that
;;; loads aion gets a native library from it. The library is found and checked on first use, not
;;; at load time, so the system loads, and compiles, on a machine that has not built mbedTLS.
(defsystem "aion/tls"
  :description "TLS over the mbedTLS scripts/build-mbedtls.lisp builds: keys and certificates from octets, server and client configs, a memory-buffer engine, and a blocking stream."
  :author "Bob <eternal.recursion@proton.me>"
  :license "MIT"
  :version "0.0.0"
  ;; cffi for the binding; aion/random for certificate serials, from the OS generator.
  :depends-on ("cffi" "aion/random"
               "aion/platform")   ; *search-source-tree*: a bundle does not search vendor/ (#472)
  :serial t
  :components ((:module "src/tls"
                :serial t
                :components ((:file "packages")
                             (:file "ffi")
                             (:file "library")
                             (:file "certs")
                             (:file "config")
                             (:file "engine")
                             (:file "stream"))))
  :in-order-to ((test-op (test-op "aion/tls/tests"))))

(defsystem "aion/tls/tests"
  :description "Tests for aion/tls. Requires a built mbedTLS (scripts/build-mbedtls.lisp)."
  ;; cffi because two tests free a foreign suite list they made themselves.
  ;; aion/test-threads for JOIN, which gives up after a deadline and names the thread.
  :depends-on ("aion/tls" "fiveam" "cffi" "aion/test-threads" (:require "sb-bsd-sockets")
               "aion/platform")   ; *search-source-tree*, which the loader tests bind (#472)
  :serial t
  :components ((:module "tests"
                :serial t
                :components ((:file "tls-tests")
                             (:file "tls-mutual-tests"))))
  :perform (test-op (o c) (uiop:symbol-call :aion/tls/tests :run-tests)))

(defsystem "aion/libgit"
  :description "Git repositories over the libgit2 scripts/build-libgit2.lisp builds: create and open, stage, commit, history, a file at a revision, a diff between two revisions, and fetch, fast-forward pull and push."
  :author "Bob <eternal.recursion@proton.me>"
  :license "MIT"
  :version "0.0.0"
  :depends-on ("cffi"
               "aion/path"       ; a directory's native name (#1103)
               "aion/platform"   ; *search-source-tree*: a bundle does not search vendor/ (#472)
               "aion/secret")    ; a credential's token may be a secret (#429)
  :serial t
  :components ((:module "src/libgit"
                :serial t
                :components ((:file "packages")
                             (:file "ffi")
                             (:file "library")
                             (:file "repository")
                             (:file "remote"))))
  :in-order-to ((test-op (test-op "aion/libgit/tests"))))

(defsystem "aion/libgit/tests"
  :description "Tests for aion/libgit. Requires a built libgit2 (scripts/build-libgit2.lisp), and the git command, which checks what libgit2 wrote."
  :depends-on ("aion/libgit" "aion/fs" "fiveam" (:feature :unix (:require :sb-posix))
               "aion/platform"   ; the tests bind *search-source-tree* (#429, #472)
               "aion/secret"     ; a credential whose token is a secret
               "aion/test-http")   ; the server on 127.0.0.1 the remote tests talk to
  :serial t
  :components ((:module "tests"
                :serial t
                :components ((:file "libgit-tests"))))
  :perform (test-op (o c) (uiop:symbol-call :aion/libgit/tests :run-tests)))

(defsystem "aion/pdfium"
  :description "Open a PDF, count its pages and render a page to a PNG, through the pdfium scripts/fetch-pdfium.lisp fetches pinned (#997). Optional: core aion never loads it."
  :author "Bob <eternal.recursion@proton.me>"
  :license "MIT"
  :version "0.0.0"
  :depends-on ("cffi"
               "aion/platform")  ; *search-source-tree*: a bundle does not search vendor/ (#472)
  :serial t
  :components ((:module "src/pdfium"
                :serial t
                :components ((:file "packages")
                             (:file "ffi")
                             (:file "library")
                             (:file "pdfium"))))
  :in-order-to ((test-op (test-op "aion/pdfium/tests"))))

(defsystem "aion/pdfium/tests"
  :description "Tests for aion/pdfium. Requires the fetched pdfium (scripts/fetch-pdfium.lisp)."
  :depends-on ("aion/pdfium" "fiveam"
               "chipz")   ; inflates the PNG's data, to read it back without trusting the writer
  :serial t
  :components ((:module "tests"
                :serial t
                :components ((:file "pdfium-tests"))))
  :perform (test-op (o c) (uiop:symbol-call :aion/pdfium/tests :run-tests)))

(defsystem "aion/uv/tests"
  :description "Tests for aion/uv. Requires a built libuv (scripts/build-libuv.lisp)."
  :depends-on ("aion/uv" "fiveam"
               "aion/platform"    ; *search-source-tree*, which the loader tests bind (#472)
               "aion/dynamic")    ; *blocking-forbidden*, which a loop callback must see bound (#79)
  :serial t
  :components ((:module "tests"
                :serial t
                :components ((:file "uv"))))
  :perform (test-op (o c) (uiop:symbol-call :aion/uv/tests :run-tests)))

;;; aion/uv/net --- streams: TCP, pipes and DNS. A sub-system of aion/uv rather than a
;;; system of its own, because it reuses that loop, pointer registry, callback guard and
;;; error decoding wholesale -- and a sub-system is how granularity is taken here, so a
;;; consumer takes only what it needs without the shared substrate being duplicated.
;;;
;;; It lives in aion, not hyperion, because everything that wants a socket sits to aion's
;;; RIGHT in the DAG: cons wants subprocess pipes, hermes depends on aion alone and will
;;; want an HTTP client, mnemosyne's Postgres wire is a named target. HTTP parsing and the
;;; request/response model stay in hyperion -- binding here, decisions there. See the
;;; ECOSYSTEM decisions log, 2026-08-04 (pre-publication issue 117).
(defsystem "aion/uv/net"
  :description "Stream transport over libuv for Common Lisp: TCP, pipes and asynchronous DNS, with backpressure designed in and a typed Coalton core."
  :author "Bob <eternal.recursion@proton.me>"
  :license "MIT"
  :version "0.0.0"
  :depends-on ("aion/uv")
  :serial t
  :components ((:module "src/uv/net"
                :serial t
                :components ((:file "packages")
                             (:file "ffi")
                             (:file "types")
                             (:file "stream")
                             (:file "tcp")
                             (:file "dns"))))
  :in-order-to ((test-op (test-op "aion/uv/net/tests"))))

(defsystem "aion/uv/net/tests"
  :description "Tests for aion/uv/net. Requires a built libuv (scripts/build-libuv.lisp)."
  :depends-on ("aion/uv/net" "aion/uv" "fiveam")   ; uv-net.lisp calls uv: directly
  :serial t
  :components ((:module "tests"
                :serial t
                :components ((:file "uv-net"))))
  :perform (test-op (o c) (uiop:symbol-call :aion/uv/net/tests :run-tests)))

;;; aion/uv/process --- subprocesses and signals. Depends on aion/uv/net, and that is the
;;; point rather than an accident: a child's stdio is uv_pipe_t, which is a uv_stream_t,
;;; so it arrives as an ordinary CONNECTION with the stream layer's backpressure already
;;; attached. The consumer is `cons` at DAG position 2, which runs build and test targets
;;; as subprocesses and today blocks on uiop:run-program -- orchestration stays there,
;;; the binding lives here (ECOSYSTEM decisions log, 2026-08-04, pre-publication issue 117; pre-publication issue 119).
(defsystem "aion/uv/process"
  :description "Subprocesses and signals over libuv for Common Lisp: uv_spawn with streamed stdio, exit status decoded together with the terminating signal, and signal handling on a real Lisp stack."
  :author "Bob <eternal.recursion@proton.me>"
  :license "MIT"
  :version "0.0.0"
  :depends-on ("aion/uv/net"
               "aion/uv")         ; process.lisp and signal.lisp call uv: and uv/ffi: directly
  :serial t
  :components ((:module "src/uv/process"
                :serial t
                :components ((:file "packages")
                             (:file "ffi")
                             (:file "types")
                             (:file "process")
                             (:file "signal"))))
  :in-order-to ((test-op (test-op "aion/uv/process/tests"))))

(defsystem "aion/uv/process/tests"
  :description "Tests for aion/uv/process. Requires a built libuv (scripts/build-libuv.lisp)."
  :depends-on ("aion/uv/process" "aion/uv" "aion/uv/net" "fiveam"  ; uv-process.lisp calls both
               (:feature (:not :win32) (:require :sb-posix)))  ; pipes for the INHERIT-FDS test
  :serial t
  :components ((:module "tests"
                :serial t
                :components ((:file "uv-process"))))
  :perform (test-op (o c) (uiop:symbol-call :aion/uv/process/tests :run-tests)))

;;; aion/examples/uv-probe --- the clean-room subject for ADR-0013. Dumped by
;;; scripts/build-desktop-app.lisp and run by scripts/verify-bundle.sh on a machine with no
;;; toolchain, no repo and no libuv, to prove the bundle carries and resolves its own copy.
;;; A console app on purpose: the desktop example would drag in a display and the WebKitGTK
;;; stack, so a failure there would not tell you which question had failed.
(defsystem "aion/examples/uv-probe"
  :description "A dumpable probe that exercises a bundled libuv: resolve, verify the ABI, run a timer, round-trip a file."
  :author "Bob <eternal.recursion@proton.me>"
  :license "MIT"
  :version "0.0.0"
  :depends-on ("aion/uv")
  :serial t
  :components ((:module "examples/uv-probe"
                :serial t
                :components ((:file "app")))))

;;; aion/clock --- a monotonic Gregorian-100ns clock and the time-ordered v6 ids built on
;;; it. Dependency-free ON PURPOSE, and not merely by accident of being small: hermes may
;;; depend on aion and nothing else, and it is one of the consumers (pre-publication issue 96). Core aion stays
;;; coalton + alexandria; this adds neither.
;;;
;;; Extracted from mnemosyne/id, where it was DAG-legal but wrong: a monotonic clock is a
;;; floor primitive, not a persistence concern, and taking a data layer as a dependency to
;;; obtain one is the coupling aion exists to prevent. mnemosyne keeps TOUCH! and the
;;; entity-stamping convention and calls NEW-ID from here.
;;; aion/http-client --- an interceptor-shaped HTTP client for one outbound call (pre-publication issue 202).
;;; Lives here for the reason aion/interceptor does: the shape is request-response, not web.
;;; It had already been reimplemented twice before it moved -- internal to hermes, and three
;;; raw dex:post calls in praxeon -- which is the same evidence that settled pre-publication issue 177.
(defsystem "aion/retry"
  :description "Retry policy as data: bounded attempts, backoff with jitter, a deadline, and a runner built on restarts (#79)."
  :author "Bob <eternal.recursion@proton.me>"
  :license "MIT"
  :version "0.0.0"
  ;; aion/log for the line each retry and each retry not taken writes; aion/dynamic for
  ;; *BLOCKING-FORBIDDEN*, which aion/uv binds on its loop threads. Nothing native and nothing
  ;; from the network: the HTTP methods of TRANSIENCE and RETRY-AFTER live in aion/http-client.
  :depends-on ("aion/log" "aion/dynamic")
  :serial t
  :components ((:module "src/retry"
                :serial t
                :components ((:file "packages")
                             (:file "retry"))))
  :in-order-to ((test-op (test-op "aion/retry/tests"))))

(defsystem "aion/retry/tests"
  :description "Tests for aion/retry: the schedule, the runner's restarts, Retry-After, the deadline."
  :depends-on ("aion/retry" "fiveam"
               "aion/dynamic"   ; binds *blocking-forbidden* to test the refusal
               "aion/log" "log4cl")   ; captures the log lines the runner writes
  :serial t
  :components ((:module "tests"
                :serial t
                :components ((:file "retry"))))
  :perform (test-op (o c) (uiop:symbol-call :aion/retry/tests :run-tests)))

(defsystem "aion/http-client"
  :description "An interceptor-shaped HTTP client: enter stages, one round-trip, leave stages."
  :author "Bob <eternal.recursion@proton.me>"
  :license "MIT"
  :version "0.0.0"
  ;; quri and usocket are dexador's own dependencies, named here because fetch.lisp calls them
  ;; directly. cl+ssl is dexador's TLS on every platform but Windows, where dexador uses
  ;; WinHTTP; fetch.lisp opens a pinned TLS connection with it (#295). Guarded on :os-windows,
  ;; which UIOP maintains before any .asd is read (see scripts/install-deps.lisp).
  ;; On Windows a pinned connection uses aion/tls for TLS and aion/windows for Windows' verdict
  ;; on the server's certificate (#536). On macOS every https request uses aion/tls, with
  ;; aion/darwin's verdict, and cl+ssl is not loaded at all (#905, and the feature at the top of
  ;; this file). aion/tls loads its mbedTLS on first use, not here.
  :depends-on ("dexador" "quri" "usocket"
               (:feature (:and (:not :os-windows) (:not :os-macosx)) "cl+ssl")
               (:feature (:or :os-windows :os-macosx) "aion/tls")
               (:feature :os-windows "aion/windows") (:feature :os-macosx "aion/darwin")
               "aion/retry")   ; TRANSIENCE and RETRY-AFTER methods for HTTP-ERROR (#79)
  :serial t
  :components ((:module "src/http-client"
                :serial t
                :components ((:file "packages")
                             (:file "client")
                             (:file "openssl") ; a patch to cl+ssl for OpenSSL 4 (#706)
                             ;; a saved image starts without OpenSSL (#1173)
                             (:file "openssl-reopen")
                             (:file "http1")   ; the pinned exchange on Windows (#536)
                             (:file "fetch")
                             (:file "macos-tls") ; dexador's https over aion/tls on macOS (#905)
                             (:file "stream"))))  ; a streamed response, cancellable (#984)
  :in-order-to ((test-op (test-op "aion/http-client/tests"))))

(defsystem "aion/http-client/tests"
  :description "Tests for aion/http-client: stage order, the effect seam, and failure."
  ;; The transport tests run a small HTTP server in the test image (usocket, bordeaux-threads)
  ;; and a TLS one: cl+ssl on Linux (#295), aion/tls on Windows and macOS. On Windows and macOS
  ;; the pinned-connection tests call aion/tls and the platform's verifier directly (#536, #905).
  :depends-on ("aion/http-client" "fiveam" "usocket" "bordeaux-threads" "aion/test-threads" "quri"
               "aion/test-http"
               "aion/retry"   ; TRANSIENCE and RETRY-AFTER of an HTTP-ERROR (#79)
               "dexador"      ; the default User-Agent a pinned request sends (#985)
               (:feature (:and (:not :os-windows) (:not :os-macosx)) "cl+ssl")
               (:feature (:or :os-windows :os-macosx) "aion/tls")
               (:feature :os-windows "aion/windows") (:feature :os-macosx "aion/darwin"))
  :serial t
  :components ((:module "tests"
                :serial t
                :components ((:file "http-client"))))
  :perform (test-op (o c) (uiop:symbol-call :aion/http-client/tests :run-tests)))

;;; aion/secret --- a credential that cannot be printed by accident (pre-publication issue 209).
;;; DEPENDENCY-FREE on purpose, exactly like aion/csv: `cons` must be able to hold a DB
;;; password opaquely without its core gaining Coalton. The typed view is the opt-in
;;; aion/secret/types below.
(defsystem "aion/secret"
  :description "An opaque credential wrapper: plaintext in, REVEAL out, #<SECRET REDACTED> on every print path."
  :author "Bob <eternal.recursion@proton.me>"
  :license "MIT"
  :version "0.0.0"
  :depends-on ()
  :serial t
  :components ((:module "src/secret"
                :serial t
                :components ((:file "packages")
                             (:file "secret"))))
  :in-order-to ((test-op (test-op "aion/secret/tests"))))

(defsystem "aion/secret/tests"
  :description "Tests for aion/secret: that printing redacts, that REVEAL still returns the value, and that the printed form is unreadable."
  :depends-on ("aion/secret" "fiveam")
  :serial t
  :components ((:module "tests"
                :serial t
                :components ((:file "secret"))))
  :perform (test-op (o c) (uiop:symbol-call :aion/secret/tests :run-tests)))

;;; aion/secret/types --- SECRET as an opaque Coalton field type. SEPARATE and opt-in so
;;; aion/secret stays Coalton-free (see aion/csv vs aion/csv/types for the same split).
(defsystem "aion/secret/types"
  :description "SECRET as a Coalton type (repr :native), so a DEFINE-TYPE can hold a credential without a printable String field."
  :author "Bob <eternal.recursion@proton.me>"
  :license "MIT"
  :version "0.0.0"
  :depends-on ("aion/secret" "coalton")
  :serial t
  :components ((:module "src/secret"
                :serial t
                :components ((:file "types-packages")
                             (:file "types"))))
  :in-order-to ((test-op (test-op "aion/secret/types/tests"))))

(defsystem "aion/secret/types/tests"
  :description "Tests for aion/secret/types: a Coalton DEFINE-TYPE holding a Secret redacts it in both compilation modes' printers."
  :depends-on ("aion/secret/types" "fiveam")
  :serial t
  :components ((:module "tests"
                :serial t
                :components ((:file "secret-types"))))
  :perform (test-op (o c) (uiop:symbol-call :aion/secret/types/tests :run-tests)))

;;; aion/interceptor --- a typed, protocol-agnostic interceptor pipeline (Coalton).
;;; Dependency-free apart from Coalton itself, and deliberately NOT owned by a framework:
;;; the shape is request-response, not web, and the tree had already reimplemented it twice
;;; (hyperion inbound, hermes outbound in hand-rolled CL) before it moved here.
(defsystem "aion/darwin"
  :description "The macOS-specific API surface: owned CoreFoundation strings, data and dictionaries, Security.framework's keychain item calls, and OSStatus as a condition. macOS-only (ADR-0004)."
  :author "Bob <eternal.recursion@proton.me>"
  :license "MIT"
  :version "0.0.0"
  ;; cffi only: CoreFoundation and Security ship with macOS, so nothing is built (ADR-0004).
  :depends-on ("cffi")
  :serial t
  :components ((:module "src/darwin"
                :serial t
                :components ((:file "packages")
                             (:file "ffi")
                             (:file "cf")
                             (:file "trust"))))   ; a TLS server's certificates (#905)
  :in-order-to ((test-op (test-op "aion/darwin/tests"))))

(defsystem "aion/darwin/tests"
  :description "Tests for aion/darwin. macOS-only, and they never touch a keychain."
  :depends-on ("aion/darwin" "cffi" "fiveam")
  :serial t
  :components ((:module "tests/darwin"
                :serial t
                :components ((:file "cf-tests")
                             (:file "trust-tests"))))   ; #905
  :perform (test-op (o c) (uiop:symbol-call :aion/darwin/tests '#:run-tests)))

(defsystem "aion/libsecret"
  :description "The Secret Service client library, libsecret, bound for hades/credentials: schemas, attribute tables, secret values, the store, lookup and clear calls, one lock, and GError as a condition. Linux-only (#357)."
  :author "Bob <eternal.recursion@proton.me>"
  :license "MIT"
  :version "0.0.0"
  ;; cffi only: libsecret is the distribution's shared library, loaded on first use and never
  ;; built or carried here, so a machine without it still loads this system.
  :depends-on ("cffi")
  :serial t
  :components ((:module "src/libsecret"
                :serial t
                :components ((:file "packages")
                             (:file "ffi")
                             (:file "libsecret"))))
  :in-order-to ((test-op (test-op "aion/libsecret/tests"))))

(defsystem "aion/libsecret/tests"
  :description "Tests for aion/libsecret: the schema layout, attribute tables, secret values and GError. Linux-only; they never store an item."
  :depends-on ("aion/libsecret" "cffi" "fiveam")
  :serial t
  :components ((:module "tests/libsecret"
                :serial t
                :components ((:file "libsecret-tests"))))
  :perform (test-op (o c) (uiop:symbol-call :aion/libsecret/tests '#:run-tests)))

(defsystem "aion/windows"
  :description "The Windows-specific API surface: UTF-16 marshalling, GetLastError/HRESULT as conditions, handle lifetime, and struct layouts asserted at load. Windows-only (ADR-0003)."
  :author "Bob <eternal.recursion@proton.me>"
  :license "MIT"
  :version "0.0.0"
  ;; cffi only. No C toolchain (ADR-0003 s8) and no bordeaux-threads: the tree is
  ;; SBCL-exclusive and this system is Windows-exclusive on top of that, so sb-thread is
  ;; already the only thread implementation that can run here.
  :depends-on ("cffi"
               ;; aion/fs for FILE-ATTRIBUTES, re-exported here (#349). It is one
               ;; GetFileAttributesW binding, kept in aion/fs because cons and the build scripts
               ;; load that without CFFI.
               "aion/fs"
               "aion/path"       ; a program's, folder's or file's native name (#1103)
               "aion/dynamic")   ; unblock-interrupts, first in shell-open's thread (#896)
  :serial t
  :components ((:module "src/windows"
                :serial t
                :components ((:file "packages")
                             (:file "platform")
                             (:file "library")
                             (:file "layout")
                             (:file "ffi")
                             (:file "conditions")
                             (:file "string")
                             (:file "handle")
                             (:file "job")
                             (:file "process")
                             (:file "shell")
                             (:file "certificate"))))
  :in-order-to ((test-op (test-op "aion/windows/tests"))))

(defsystem "aion/windows/tests"
  :description "Tests for aion/windows. Windows-only; the layout assertions are the headline."
  :depends-on ("aion/fs" "aion/windows" "fiveam")   ; conditions-tests.lisp names aion/fs:file-attributes
  :serial t
  :components ((:module "tests/windows"
                :serial t
                :components ((:file "packages")
                             (:file "layout-tests")
                             (:file "string-tests")
                             (:file "conditions-tests")
                             (:file "file-tests")
                             (:file "job-tests")
                             (:file "process-tests")
                             (:file "shell-tests"))))
  :perform (test-op (op c) (uiop:symbol-call :aion/windows/tests :run-tests)))

(defsystem "aion/windows/registry"
  :description "Reading one registry value in a NAMED bitness view (#132). Read-only, and deliberately not a registry API -- see src/windows/registry/registry.lisp."
  :author "Bob <eternal.recursion@proton.me>"
  :license "MIT"
  :version "0.0.0"
  :depends-on ("aion/windows")
  :serial t
  :components ((:module "src/windows/registry"
                :serial t
                :components ((:file "packages")
                             (:file "registry"))))
  :in-order-to ((test-op (test-op "aion/windows/registry/tests"))))

(defsystem "aion/windows/registry/tests"
  :description "Tests for aion/windows/registry."
  :depends-on ("aion/windows/registry" "fiveam")
  :serial t
  :components ((:module "tests/windows/registry"
                :serial t
                :components ((:file "packages")
                             (:file "registry-tests"))))
  :perform (test-op (o c) (uiop:symbol-call :aion/windows/registry/tests :run-tests)))

(defsystem "aion/windows/com"
  :description "OLE/COM automation: apartments, IDispatch, VARIANT marshalling. The meta-API COM is sequenced first for (ADR-0003 s5)."
  :author "Bob <eternal.recursion@proton.me>"
  :license "MIT"
  :version "0.0.0"
  ;; aion/windows/registry for CLASS-AVAILABLE-P alone (pre-publication issue 306): CoCreateInstance cannot tell
  ;; "not installed" from "installed for the other bitness" -- both are REGDB_E_CLASSNOTREG
  ;; under WOW64 -- and the registry can. Read-only and Windows-only, like this system.
  :depends-on ("aion/windows" "aion/windows/registry"
               "aion/dynamic")   ; unblock-interrupts, first in the apartment thread (#896)
  :serial t
  :components ((:module "src/windows/com"
                :serial t
                :components ((:file "packages")
                             (:file "ffi")
                             (:file "typelib-ffi")
                             (:file "apartment")
                             (:file "variant")
                             (:file "dispatch")
                             (:file "typelib"))))
  :in-order-to ((test-op (test-op "aion/windows/com/tests"))))

(defsystem "aion/windows/com/tests"
  :description "Tests for aion/windows/com, including a LIVE COM round trip."
  ;; `aion/windows' is declared although `aion/windows/com' already pulls it in: this suite
  ;; uses AION/WINDOWS and AION/WINDOWS/FFI directly (apartment-tests, layout-tests), and a
  ;; system that names a package it reads must say so rather than reach it through a
  ;; neighbour's dependency (pre-publication issue 461, #162).
  :depends-on ("aion/fs" "aion/windows" "aion/windows/com" "fiveam")
  :serial t
  :components ((:module "tests/windows/com"
                :serial t
                :components ((:file "packages")
                             (:file "layout-tests")
                             (:file "apartment-tests")
                             (:file "variant-tests")
                             (:file "naming-tests")
                             (:file "typelib-tests")
                             (:file "live-tests")
                             (:file "byref-tests")
                             (:file "put-tests")
                             (:file "capability-tests")
                             (:file "describe-tests"))))
  :perform (test-op (op c) (uiop:symbol-call :aion/windows/com/tests :run-tests)))

(defsystem "aion/pool"
  :description "A bounded worker pool: N threads, a queue with a limit, and a refusal."
  ;; aion/log, for the one thing a pool must not do silently: discard a job that signalled.
  ;; The submitter is long gone by then -- no future, no result channel -- so if the pool
  ;; says nothing, nothing anywhere does. That is the doctrine this file's own header
  ;; states: consumers that want logging depend on aion/log.
  ;; sb-concurrency, an SBCL contrib, for the lock-free queue the submit path uses (#466).
  :depends-on ("aion/log" (:require "sb-concurrency")
               "aion/dynamic")   ; unblock-interrupts, first in each worker (#541)
  :pathname "src/pool"
  :serial t
  :components ((:file "packages")
               (:file "pool")))

(defsystem "aion/pool/tests"
  :description "Tests for aion/pool: FIFO order, the bound, refusal, and shutdown drain."
  ;; aion/test-threads for JOIN-ALL, which gives up after one deadline and names the thread.
  :depends-on ("aion/pool" "fiveam" "aion/test-threads")
  :serial t
  :components ((:module "tests"
                :serial t
                :components ((:file "pool"))))
  :perform (test-op (o c) (uiop:symbol-call :aion/pool/tests :run-tests)))

(defsystem "aion/schedule"
  :description "Named jobs on interval, daily and weekly schedules, run once per slot across instances through a lease, with a run log (#689)."
  :author "Bob <eternal.recursion@proton.me>"
  :license "MIT"
  :version "0.0.0"
  ;; aion/tz for local-time schedules across daylight-saving changes; aion/pool to run jobs
  ;; off the driver thread; aion/clock for run ids; aion/log for start, finish and failure.
  ;; The store is a protocol: the in-memory store is here, the database one is mnemosyne/jobs.
  :depends-on ("aion/tz" "aion/pool" "aion/clock" "aion/log"
               "aion/dynamic")   ; unblock-interrupts, first in its threads (#541)
  :serial t
  :components ((:module "src/schedule"
                :serial t
                :components ((:file "packages")
                             (:file "schedule")
                             (:file "store")
                             (:file "scheduler"))))
  :in-order-to ((test-op (test-op "aion/schedule/tests"))))

(defsystem "aion/schedule/tests"
  :description "Tests for aion/schedule: next due times across daylight-saving changes, and the scheduler on a manual clock over the in-memory store."
  :depends-on ("aion/schedule" "aion/tz" "fiveam" "aion/test-threads")
  :serial t
  :components ((:module "tests"
                :serial t
                ;; store-checks: the store protocol's contract as a function over a store
                ;; constructor, which mnemosyne/jobs/tests runs against its database store.
                :components ((:file "schedule-store-checks")
                             (:file "schedule"))))
  :perform (test-op (o c) (uiop:symbol-call :aion/schedule/tests :run-tests)))

(defsystem "aion/schedule/uv"
  :description "Drives an aion/schedule scheduler from a libuv timer on a loop of its own (#689). Requires a built libuv (scripts/build-libuv.lisp)."
  :author "Bob <eternal.recursion@proton.me>"
  :license "MIT"
  :version "0.0.0"
  :depends-on ("aion/schedule" "aion/uv" "aion/log")
  :components ((:file "src/schedule/uv/uv"))
  :in-order-to ((test-op (test-op "aion/schedule/uv/tests"))))

(defsystem "aion/schedule/uv/tests"
  :description "Tests for aion/schedule/uv. Requires a built libuv (scripts/build-libuv.lisp)."
  :depends-on ("aion/schedule/uv" "aion/schedule" "aion/uv" "fiveam")  ; the tests stand in for aion/uv:make-timer
  :components ((:file "tests/schedule-uv"))
  :perform (test-op (o c) (uiop:symbol-call :aion/schedule/uv/tests :run-tests)))

(defsystem "aion/folder-watch"
  :description "Watching a folder for files that have settled, with an ignore filter for what sync clients and editors leave behind (#996). Requires a built libuv (scripts/build-libuv.lisp)."
  :author "Bob <eternal.recursion@proton.me>"
  :license "MIT"
  :version "0.0.0"
  ;; A layer over aion/uv's WATCH and timers, kept out of aion/uv so its sync-client defaults
  ;; and policy stay out of the binding (#996). aion/fs for FILE-ATTRIBUTES, which tells it on
  ;; Windows whether a file is a sync client's placeholder (#996, step 4).
  :depends-on ("aion/uv" "aion/fs")
  :components ((:file "src/folder-watch"))
  :in-order-to ((test-op (test-op "aion/folder-watch/tests"))))

(defsystem "aion/folder-watch/tests"
  :description "Tests for aion/folder-watch, on real temporary folders. Requires a built libuv (scripts/build-libuv.lisp)."
  :depends-on ("aion/folder-watch" "aion/uv" "aion/fs" "fiveam")
  :components ((:file "tests/folder-watch"))
  :perform (test-op (o c) (uiop:symbol-call :aion/folder-watch/tests :run-tests)))

(defsystem "aion/interceptor"
  :description "A typed, protocol-agnostic interceptor pipeline over a context (Coalton)."
  :author "Bob <eternal.recursion@proton.me>"
  :license "MIT"
  :version "0.0.0"
  :depends-on ("coalton")
  :serial t
  :components ((:module "src/interceptor"
                :serial t
                :components ((:file "packages")
                             (:file "interceptor"))))
  :in-order-to ((test-op (test-op "aion/interceptor/tests"))))

(defsystem "aion/interceptor/tests"
  :description "Tests for aion/interceptor: Proceed threading, Halt short-circuit, Failure, and leave order."
  :depends-on ("aion/interceptor" "fiveam")
  :serial t
  :components ((:module "tests"
                :serial t
                :components ((:file "interceptor"))))
  :perform (test-op (o c) (uiop:symbol-call :aion/interceptor/tests :run-tests)))

(defsystem "aion/signature"
  :description "Ed25519 detached signatures over bytes: verify, sign, key encoding. Nothing else (pre-publication issue 208)."
  :author "Bob <eternal.recursion@proton.me>"
  :license "MIT"
  :version "0.0.0"
  ;; ironclad is already the tree's crypto library in four places, and cl-base64 already
  ;; loads with it -- so this adds no new external dependency, only a new consumer.
  :depends-on ("ironclad" "cl-base64")
  :serial t
  :components ((:module "src/signature"
                :serial t
                :components ((:file "packages")
                             (:file "signature"))))
  :in-order-to ((test-op (test-op "aion/signature/tests"))))

(defsystem "aion/signature/tests"
  :description "Tests for aion/signature -- mostly the ways it must fail."
  :depends-on ("aion/signature" "fiveam")
  :serial t
  :components ((:module "tests/signature"
                :serial t
                :components ((:file "packages")
                             (:file "signature-tests"))))
  :perform (test-op (op c) (uiop:symbol-call :aion/signature/tests :run-tests)))

(defsystem "aion/fs"
  :description "A directory-tree delete that removes a junction or symbolic link as a link and never follows one out of the tree (#347), a temporary directory no other process can be given (#515), and making a directory link (a junction on Windows) or a file link without a shell (#825)."
  :author "Bob <eternal.recursion@proton.me>"
  :license "MIT"
  :version "0.0.0"
  ;; UIOP only, plus sb-posix on Unix (an SBCL contrib, as in cons). Windows is reached through
  ;; SB-ALIEN rather than CFFI: the build scripts load this before Quicklisp, and cons, which
  ;; depends on it, does not carry CFFI. aion/path is UIOP only as well (#1103).
  :depends-on ("aion/path" (:feature :unix (:require :sb-posix)))
  :serial t
  :components ((:module "src/fs"
                :serial t
                :components ((:file "packages")
                             (:file "delete-tree")
                             (:file "links")      ; make-directory-link, make-file-link (#825); after delete-tree, whose %KIND it uses
                             (:file "attributes")
                             (:file "reparse")    ; reparse-kind (#1164); uses delete-tree's %attributes
                             (:file "temporary"))))
  :in-order-to ((test-op (test-op "aion/fs/tests"))))

(defsystem "aion/path"
  :description "The operating system's name for a path given as a native string or a pathname, and a directory pathname built from it, without parsing the name as a Lisp namestring (#1103)."
  :author "Bob <eternal.recursion@proton.me>"
  :license "MIT"
  :version "0.0.0"
  ;; NO DEPENDENCIES beyond UIOP, which arrives with ASDF: aion/fs depends on it, and the build
  ;; scripts load aion/fs by path before Quicklisp (scripts/fs.lisp). Its tests are in
  ;; aion/fs/tests.
  :depends-on ()
  :components ((:file "src/path/path"))
  :in-order-to ((test-op (test-op "aion/fs/tests"))))

(defsystem "aion/fs/tests"
  :description "Tests for aion/fs: links planted inside and at the root of a tree, pointing outside it."
  :depends-on ("aion/fs" "fiveam" "aion/test-threads"   ; JOIN-ALL, for the threads test (#515)
               "aion/path")                             ; path-tests.lisp and the . and .. root test (#1103)
  :serial t
  :components ((:module "tests/fs"
                :serial t
                :components ((:file "delete-tree-tests")
                             (:file "attributes-tests")
                             (:file "temporary-tests")
                             (:file "links-tests")      ; #825; uses delete-tree-tests' %FRESH and %WRITE
                             (:file "reparse-tests")    ; #1164; uses links-tests' %REFUSAL
                             (:file "path-tests"))))    ; aion/path (#1103)
  :perform (test-op (o c) (uiop:symbol-call :aion/fs/tests :run-tests)))

(defsystem "aion/platform"
  :description "The platform key that names a build artifact -- <os>-<arch> -- and the set of platforms this project actually builds (pre-publication issue 206, pre-publication issue 145)."
  :author "Bob <eternal.recursion@proton.me>"
  :license "MIT"
  :version "0.0.0"
  ;; NO DEPENDENCIES, deliberately: only UIOP, which arrives with ASDF. That is what lets
  ;; scripts/build-desktop-app.lisp load this before Quicklisp exists in its image, so the
  ;; producer of an artifact name and the consumer of one share an implementation rather
  ;; than a resemblance.
  :depends-on ()
  :serial t
  :components ((:module "src/platform"
                :serial t
                :components ((:file "packages")
                             (:file "platform"))))
  :in-order-to ((test-op (test-op "aion/platform/tests"))))

(defsystem "aion/platform/tests"
  :description "Tests for aion/platform -- the spelling table, checked across platforms this machine is not."
  :depends-on ("aion/platform" "fiveam")
  :serial t
  :components ((:module "tests/platform"
                :serial t
                :components ((:file "packages")
                             (:file "platform-tests"))))
  :perform (test-op (op c) (uiop:symbol-call :aion/platform/tests :run-tests)))

(defsystem "aion/clock"
  :description "A monotonic Gregorian-100ns clock and time-ordered, sortable RFC-9562 v6 identities built on it."
  :author "Bob <eternal.recursion@proton.me>"
  :license "MIT"
  :version "0.0.0"
  ;; aion/random for the 62 non-timestamp bits of a v6 id (pre-publication issue 95). This is the one dependency
  ;; aion/clock has, and it is not free: mnemosyne and hermes both depend on aion/clock, so
  ;; ironclad now loads with them. The cost is LOAD TIME ONLY -- ironclad is pure Common Lisp
  ;; (SBCL contribs + bordeaux-threads, no CFFI, no native library), so unlike the cl+ssl
  ;; case this changes nothing about deployability or bundling.
  :depends-on ("aion/random")
  :serial t
  :components ((:module "src/clock"
                :serial t
                :components ((:file "packages")
                             (:file "clock"))))
  :in-order-to ((test-op (test-op "aion/clock/tests"))))

(defsystem "aion/test-threads"
  :description "Test support: wait for a thread a test started, with a deadline that fails the test by name."
  :author "Bob <eternal.recursion@proton.me>"
  :license "MIT"
  ;; No dependencies: sb-thread ships with SBCL. Used by the test systems of aion, hyperion
  ;; and praxeon (#178); aion is the one framework all of them may depend on.
  :components ((:file "tests/test-threads")))

(defsystem "aion/oauth"
  :description "An OAuth 2.1 client for an app that signs its users in to other services (#527)."
  :author "Bob <eternal.recursion@proton.me>"
  :license "MIT"
  ;; In aion so that hermes can use it as well as praxeon. Every dependency is already in the
  ;; tree: ironclad for the PKCE digest, cl-base64 for its encoding, jzon for the metadata.
  :depends-on ("aion/http-client" "aion/random" "aion/secret" "aion/log" "ironclad" "cl-base64"
               "com.inuoe.jzon" "quri"
               "aion/dynamic")   ; unblock-interrupts, first in the request thread (#541)
  :serial t
  :components ((:module "src/oauth"
                :serial t
                :components ((:file "packages")
                             (:file "store")
                             (:file "flow"))))
  :in-order-to ((test-op (test-op "aion/oauth/tests"))))

(defsystem "aion/oauth/tests"
  :description "Tests for aion/oauth, against an authorization server run in the test image."
  :depends-on ("aion/oauth" "aion/http-client" "aion/secret" "aion/test-http" "aion/test-threads"
               "fiveam" "com.inuoe.jzon" "quri" "ironclad" "cl-base64")
  :serial t
  :components ((:file "tests/oauth"))
  :perform (test-op (o c) (uiop:symbol-call :aion/oauth/tests :run-tests)))

(defsystem "aion/oidc"
  :description "OpenID Connect sign-in for an app's own users, without the web routes: discovery, the code flow with PKCE, and the checks of an ID token (#1505)."
  :author "Bob <eternal.recursion@proton.me>"
  :license "MIT"
  ;; Every dependency is already in the tree. The digest and the signature check are OpenSSL's,
  ;; through aion/evp, so there is no ironclad here.
  :depends-on ("aion/evp" "aion/http-client" "aion/random" "aion/secret" "cl-base64"
               "com.inuoe.jzon" "quri")
  :serial t
  :components ((:module "src/oidc"
                :serial t
                :components ((:file "packages")
                             (:file "oidc"))))
  :in-order-to ((test-op (test-op "aion/oidc/tests"))))

(defsystem "aion/oidc/tests"
  :description "Tests for aion/oidc, against a provider run in the test image. libcrypto is required on Linux."
  ;; ironclad signs the test provider's tokens and compares digests; aion/oidc never uses it.
  :depends-on ("aion/oidc" "aion/evp" "aion/secret" "aion/test-http" "ironclad" "cl-base64" "fiveam" "com.inuoe.jzon" "quri")
  :serial t
  :components ((:file "tests/oidc"))
  :perform (test-op (o c) (uiop:symbol-call :aion/oidc/tests :run-tests)))

(defsystem "aion/test-http"
  :description "Test support: a small HTTP/1.1 server on 127.0.0.1 that a test drives with a handler."
  :author "Bob <eternal.recursion@proton.me>"
  :license "MIT"
  ;; Moved out of aion/http-client's tests so the tests of aion/oauth and praxeon/mcp can run
  ;; their own servers in the test image (#527). TLS is reached through cl+ssl when a test asks
  ;; for it, and that test's system loads cl+ssl; this one does not, so it loads on Windows.
  ;; On Windows and macOS TLS is reached through aion/tls the same way (#536, #905).
  :depends-on ("usocket" "bordeaux-threads" "aion/test-threads")
  :components ((:file "tests/test-http")))

(defsystem "aion/test-threads/tests"
  :description "Tests for aion/test-threads: values, the timeout and abort paths, and JOIN-ALL's single group deadline."
  :depends-on ("aion/test-threads" "fiveam")
  :components ((:file "tests/test-threads-tests"))
  :perform (test-op (o c) (uiop:symbol-call :aion/test-threads/tests :run-tests)))

(defsystem "aion/clock/tests"
  :description "Tests for aion/clock: id shape, strict monotonicity under concurrency, and v6 lexical sort order."
  :depends-on ("aion/clock" "fiveam" "aion/test-threads")
  :serial t
  :components ((:module "tests"
                :serial t
                :components ((:file "clock"))))
  ;; Signals when a check fails, so that the exit code says so; aion/tests runs this
  ;; through :in-order-to and relies on it (#992).
  :perform (test-op (o c)
             (unless (uiop:symbol-call :aion/clock/tests :run-tests)
               (error "aion/clock/tests: a check failed; the FiveAM report above says which"))))

;;; aion/log --- a backend-neutral logging facade over log4cl. A separate opt-in system so
;;; core aion stays dependency-light (coalton + alexandria); consumers that want logging
;;; depend on aion/log. log4cl is the engine (gating, per-category levels, runtime control,
;;; SLIME); jzon renders the JSON layout for staging/prod stdout.
(defsystem "aion/random"
  :description "A cryptographically secure random source -- session ids, tokens, nonces (pre-publication issue 95)."
  :author "Bob <eternal.recursion@proton.me>"
  :license "MIT"
  :version "0.0.0"
  ;; ironclad for the OS PRNG (/dev/urandom, CryptGenRandom), bordeaux-threads for the
  ;; one lock around lazy creation. An AUX system, not part of aion core, for the same
  ;; reason mnemosyne refuses cl+ssl: nothing that merely uses aion should get a crypto
  ;; library on its load path. Anything minting a secret asks for this explicitly.
  :depends-on ("ironclad" "bordeaux-threads")
  :serial t
  :components ((:module "src/random"
                :serial t
                :components ((:file "packages")
                             (:file "random"))))
  :in-order-to ((test-op (test-op "aion/random/tests"))))

(defsystem "aion/private-directory"
  :description "A directory that only the user running this process can open, checked after it is made (#1618)."
  :author "Bob <eternal.recursion@proton.me>"
  :license "MIT"
  :version "0.0.0"
  ;; aion/random for a name nobody can guess. sb-posix, an SBCL contrib, on Unix only; on Windows
  ;; it runs whoami, icacls and PowerShell, so no library is needed there either.
  :depends-on ("aion/random" (:feature :unix (:require :sb-posix)))
  :components ((:file "src/private-directory/private-directory"))
  :in-order-to ((test-op (test-op "aion/private-directory/tests"))))

(defsystem "aion/private-directory/tests"
  :description "Tests for aion/private-directory: who can open the directory, read back from the system."
  :depends-on ("aion/private-directory" "fiveam")
  :components ((:file "tests/private-directory"))
  :perform (test-op (o c) (uiop:symbol-call :aion/private-directory/tests :run-tests)))

(defsystem "aion/random/tests"
  :description "Tests for aion/random: shape, range, uniqueness, and no modulo bias."
  :depends-on ("aion/random" "fiveam")
  :serial t
  :components ((:module "tests/random"
                :serial t
                :components ((:file "random-tests"))))
  :perform (test-op (o c) (uiop:symbol-call :aion/random/tests :run-tests)))

(defsystem "aion/random/openssl"
  :description "OpenSSL's RAND_bytes as the source of aion/random, for FIPS deployments (#1484)."
  :author "Bob <eternal.recursion@proton.me>"
  :license "MIT"
  :version "0.0.0"
  ;; libcrypto is the system's shared library, loaded by USE-OPENSSL-RANDOM through aion/evp, so
  ;; that a process has one libcrypto and one FIPS answer (#1535), and never built or carried here,
  ;; so a machine without it still loads this system. Nothing loads it by default; a service that
  ;; needs FIPS asks for it. cffi to call RAND_bytes at the address aion/evp looked up.
  :depends-on ("aion/random" "aion/evp" "cffi")
  :components ((:file "src/random/openssl"))
  :in-order-to ((test-op (test-op "aion/random/openssl/tests"))))

(defsystem "aion/random/openssl/tests"
  :description "Tests for aion/random/openssl: the octet count, a failing RAND_bytes, and which function produced the octets."
  :depends-on ("aion/random" "aion/random/openssl" "aion/evp" "cffi" "fiveam")
  :components ((:file "tests/random/openssl-tests"))
  :perform (test-op (o c) (uiop:symbol-call :aion/random/openssl/tests :run-tests)))

;;; --- evp: SHA-256 and signature checks by the system's OpenSSL, for checks that are security decisions ---

(defsystem "aion/evp"
  :description "SHA-256, and the check of RS256 and ES256 signatures, by the system's OpenSSL 3 libcrypto through its EVP interface, so a hash or a signature used for a security decision is inside a FIPS 140-3 boundary (#1458, #1463, #1505)."
  :author "Bob <eternal.recursion@proton.me>"
  :license "MIT"
  :version "0.0.0"
  ;; cffi only: libcrypto is the system's shared library, loaded on the first call and never
  ;; built or carried here, so a machine without it still loads this system.
  :depends-on ("cffi")
  :serial t
  :components ((:module "src/evp"
                :serial t
                :components ((:file "packages")
                             (:file "evp"))))
  :in-order-to ((test-op (test-op "aion/evp/tests"))))

(defsystem "aion/evp/tests"
  :description "Tests for aion/evp: the published SHA-256 vectors, the RS256 and ES256 examples of RFC 7515, agreement with Ironclad, files read in blocks, and a missing library. libcrypto is required on Linux."
  ;; ironclad only as a second implementation to compare against; aion/evp never uses it.
  ;; sb-posix, on Unix, to set AION_LIBCRYPTO for the test that reads it.
  :depends-on ("aion/evp" "ironclad" "fiveam" (:feature (:not :win32) "sb-posix"))
  :serial t
  :components ((:module "tests/evp"
                :serial t
                :components ((:file "evp-tests"))))
  :perform (test-op (o c) (uiop:symbol-call :aion/evp/tests :run-tests)))

;;; --- websocket: the WebSocket protocol, pure and dependency-free (#376, #1028) ---
;;;
;;; Moved from hyperion in #1028, because the browser driver aion/cdp is a WebSocket client
;;; and aion cannot depend on hyperion (dokimasia ADR-0001). It depends on nothing, so the code
;;; that reads frames from a stranger stays inside every run of scripts/verify-tree.lisp, which
;;; leaves the libuv systems out unless OURANOS_WITH_UV=1. The server's connection side is
;;; hyperion/server-uv/websocket; the client's is aion/cdp.

(defsystem "aion/websocket"
  :description "The WebSocket protocol (RFC 6455) as pure functions: frames, messages, both halves of the handshake."
  :author "Bob <eternal.recursion@proton.me>"
  :license "MIT"
  :version "0.0.0"
  :serial t
  :components ((:module "src/websocket"
                :serial t
                :components ((:file "packages")
                             (:file "frame")
                             (:file "handshake"))))
  :in-order-to ((test-op (test-op "aion/websocket/tests"))))

(defsystem "aion/websocket/tests"
  :description "Test suite for aion/websocket: RFC 6455's examples, adversarial frames, both halves of the handshake."
  :author "Bob <eternal.recursion@proton.me>"
  :license "MIT"
  ;; ironclad and cl-base64 are the comparison for the SHA-1 and base64 written in
  ;; aion/websocket; both are already in the tree (docs/dependencies.md).
  :depends-on ("aion/websocket" "fiveam" "ironclad" "cl-base64")
  :serial t
  :components ((:module "tests/websocket"
                :components ((:file "websocket-tests"))))
  :perform (test-op (o c) (uiop:symbol-call :aion/websocket/tests :run-tests)))

;;; --- cdp: a Chrome DevTools Protocol client, the browser driver (#1028) -----------
;;;
;;; dokimasia ADR-0001, decision 1. Opt-in: nothing in aion core loads it. Headless only; see
;;; the package documentation. Every dependency is already in the tree. Its own tests use a
;;; CDP server written in the suite, and a real browser when one is found: a missing browser
;;; skips those checks, and fails them when OURANOS_REQUIRE_BROWSER=1, as CI sets.

(defsystem "aion/cdp"
  :description "A Chrome DevTools Protocol client: find, launch or attach to a headless Chrome or Edge, and drive its pages."
  :author "Bob <eternal.recursion@proton.me>"
  :license "MIT"
  :version "0.0.0"
  :depends-on ("aion/websocket" "aion/random" "aion/dynamic" "aion/log" "aion/fs"
               "com.inuoe.jzon" (:require :sb-bsd-sockets)
               (:feature :win32 "aion/windows")
               ;; The pipe transport (#1028, step (c)) starts the browser through libuv, which is
               ;; loaded on first use, so aion/cdp still loads on a machine without it.
               (:feature (:not :win32) "aion/uv") (:feature (:not :win32) "aion/uv/process")
               (:feature (:not :win32) (:require :sb-posix)))
  :serial t
  :components ((:module "src/cdp"
                :serial t
                :components ((:file "packages")
                             (:file "conditions")
                             (:file "launch")
                             (:file "connection")
                             (:file "browser"))))
  :in-order-to ((test-op (test-op "aion/cdp/tests"))))

(defsystem "aion/cdp/tests"
  :description "Test suite for aion/cdp: the command line, a CDP server written in the suite, and a real headless browser when one is found."
  :author "Bob <eternal.recursion@proton.me>"
  :license "MIT"
  :depends-on ("aion/cdp" "aion/websocket" "aion/fs" "fiveam" "com.inuoe.jzon"
               (:require :sb-bsd-sockets) (:feature :win32 "aion/windows")
               (:feature (:not :win32) "aion/uv"))  ; to skip the browser checks without libuv
  :serial t
  :components ((:module "tests/cdp"
                :serial t
                :components ((:file "cdp-tests")
                             (:file "browser-tests"))))
  :perform (test-op (o c) (uiop:symbol-call :aion/cdp/tests :run-tests)))

(defsystem "aion/dynamic"
  :description "Dynamic bindings that should survive a thread boundary (#158)."
  :author "Bob <eternal.recursion@proton.me>"
  :license "MIT"
  :version "0.0.0"
  :serial t
  :components ((:module "src/dynamic"
                :serial t
                :components ((:file "packages")
                             (:file "dynamic")))))

(defsystem "aion/boundary"
  :description "Checks for what the CL-to-Coalton boundary does not check: list elements and Optional values (#110)."
  :author "Bob <eternal.recursion@proton.me>"
  :license "MIT"
  :version "0.0.0"
  ;; coalton for one symbol: COALTON-IMPL/RUNTIME/OPTIONAL:CL-NONE-P, which CHECK-OPTIONAL
  ;; needs to recognise None. See %COALTON-NONE-P.
  :depends-on ("coalton")
  :serial t
  :components ((:module "src/boundary"
                :serial t
                :components ((:file "packages")
                             (:file "boundary")))))

(defsystem "aion/log"
  :description "Neutral leveled + structured logging over log4cl: pretty for dev, one-line JSON to stdout for staging/prod."
  :author "Bob <eternal.recursion@proton.me>"
  :license "MIT"
  :version "0.0.0"
  :depends-on ("coalton" "log4cl" "com.inuoe.jzon" "aion/dynamic"
               "aion/boundary")  ; RENDER checks the Field list it passes into Coalton (#110)
  :serial t
  :components ((:module "src/log"
                :serial t
                :components ((:file "packages")
                             (:file "types")    ; Level/Layout/Event (Coalton, pure)
                             (:file "log"))))
  :in-order-to ((test-op (test-op "aion/log/tests"))))

(defsystem "aion/log/tests"
  :description "Tests for aion/log (rendering, context, level gating)."
  :depends-on ("aion/log" "aion/boundary" "fiveam")
  :serial t
  :components ((:module "tests"
                :serial t
                :components ((:file "log"))))
  ;; Signals when a check fails, so that the exit code says so; aion/tests runs this
  ;; through :in-order-to and relies on it (#992).
  :perform (test-op (o c)
             (unless (uiop:symbol-call :aion/log/tests :run-tests)
               (error "aion/log/tests: a check failed; the FiveAM report above says which"))))

(defsystem "aion/boundary/tests"
  :description "Tests for aion/boundary (#110)."
  :depends-on ("aion/boundary" "coalton" "fiveam")
  :serial t
  :components ((:module "tests"
                :serial t
                :components ((:file "boundary"))))
  :perform (test-op (o c) (uiop:symbol-call :aion/boundary/tests :run-tests)))

(defsystem "aion/dynamic/tests"
  :description "Tests for aion/dynamic, and the tree-wide thread-spawn sweep (#158)."
  :depends-on ("aion/dynamic" "aion/log" "fiveam" "aion/test-threads")
  :serial t
  :components ((:module "tests"
                :serial t
                :components ((:file "dynamic"))))
  :perform (test-op (o c) (uiop:symbol-call :aion/dynamic/tests :run-tests)))

(defsystem "aion/tests"
  :description "Umbrella test suite for Aion: runs every aion sub-suite through ASDF."
  :depends-on ("aion")
  ;; No components: core aion has no tests of its own yet, so this system only runs the
  ;; sub-suites of aion/csv, aion/csv/types, aion/clock and aion/log, through ASDF's test-op
  ;; (#992). Before #992 a file here called each one's RUN-TESTS, which the gate's check that
  ;; every compiled system's /tests suite is run could not see as running them.
  ;;
  ;; Each sub-suite's :perform signals when a check fails, so the exit code reports a failure
  ;; (#605). As a consequence, a red aion run STOPS AT THE FIRST FAILING SUB-SUITE: ASDF does
  ;; not run the sub-suites after it, so their reports are missing from that run. The gate
  ;; still fails it, and a green run counts the same checks as before.
  :in-order-to ((test-op (test-op "aion/csv/tests" "aion/csv/types/tests" "aion/clock/tests"
                                  "aion/log/tests"))))
