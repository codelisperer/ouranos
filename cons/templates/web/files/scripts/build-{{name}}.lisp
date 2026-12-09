;;;; build-{{name}}.lisp --- dump a standalone bin/{{name}} executable.
;;;;
;;;; Run OUT-OF-IMAGE (the dump exits the process); `cons bin` does this
;;;; via a :sh subprocess sbcl -- see cons.lisp. The resulting binary runs
;;;; {{name}}:main and needs no SBCL/Quicklisp installed to run. It serves on libuv, which this
;;;; script copies beside it with its licence under bin/LICENSES/ (#513): copy bin/ as a whole.

(load (merge-pathnames "quicklisp/setup.lisp" (user-homedir-pathname)))
;; Discovery comes from the ASDF source-registry drop-in written by the repo-root
;; bootstrap.lisp (or `cons setup`); no *central-registry* push / local-projects.
(ql:quickload "{{name}}")

(ensure-directories-exist "bin/")
;; The native libraries the Ouranos tree builds and the app may load lazily -- libuv, for a
;; server on :uv, mbedTLS, for TLS, and libgit2, for aion/libgit -- are copied beside
;; bin/{{name}}, where the binary looks for them first, with their licences under bin/LICENSES/,
;; and the binary is set not to look in the tree it was built from (#513). Without that, a
;; binary that loads one runs on this machine, which has the tree, and fails on any other.
;; libgit2's licence, the GPL version 2 with a linking exception, requires its source to be
;; available wherever the binary goes, so its pinned source tarball is copied under
;; bin/SOURCES/ as well (ADR-0013, #524). Distribute bin/ as a whole.
;; tree-natives.lisp is the code a desktop bundle is built with; for an app that loads none of
;; these libraries it copies nothing. It stops the build with exit code 3, and says why, if the
;; app loads one of them from somewhere other than the tree's vendor/ directory, if this machine
;; has no built copy of one, or if libgit2's tarball is missing or does not match libgit2.pin.
(load (merge-pathnames "scripts/tree-natives.lisp"
                       (uiop:pathname-parent-directory-pathname
                        (asdf:system-source-directory "cons/env"))))
(ouranos-tree-natives:carry-tree-natives "bin/" :label "build-{{name}}")
;; The dump goes through the Ouranos tree's scripts/dump-image.lisp, the same code bin/cons and
;; every desktop app are dumped with (#1429). DUMP-EXECUTABLE dumps with :save-runtime-options,
;; so every argument, --help and --version included, reaches {{name}}:main rather than SBCL's
;; runtime, and the heap size this build runs with is kept. It runs UIOP's dump hook before the
;; dump and its restore hook when the binary starts, so the binary takes its temporary directory
;; and fasl cache from the machine it runs on (#107). And it turns SBCL's debugger off, so an
;; unhandled error prints a backtrace and exits with code 1 (#495).
(load (merge-pathnames "scripts/dump-image.lisp"
                       (uiop:pathname-parent-directory-pathname
                        (asdf:system-source-directory "cons/env"))))
;; A library the SBCL runtime links from outside the operating system, such as Homebrew's
;; libzstd, is needed wherever the binary runs. The build names each one it finds.
(ouranos-dump:warn-about-runtime-libraries :label "build-{{name}}")
;; Add :compression t if this SBCL was built with core compression (smaller binary).
(ouranos-dump:dump-executable "bin/{{name}}" '{{name}}:main)
