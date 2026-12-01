;;;; build-elise.lisp --- dump a standalone Elise executable to bin/elise.
;;;;
;;;; Run from the repo root (the Makefile `elise` target does):
;;;;   sbcl --non-interactive --load scripts/build-elise.lisp
;;;;
;;;; save-lisp-and-die bundles the whole image; the resulting binary runs
;;;; praxeon/elise:main and needs no SBCL/Quicklisp to run -- only a provider
;;;; configured via the environment or a local .env. It defaults to an
;;;; interactive CLI session; `bin/elise --server [--port N]` runs the web app
;;;; instead (praxeon/web is bundled in, served on hyperion/server-uv since #373).

(load (merge-pathnames "quicklisp/setup.lisp" (user-homedir-pathname)))
;; Discovery comes from the ambient ASDF source-registry drop-in written by the
;; repo-root bootstrap.lisp (run it once); no *central-registry* push / local-projects.
(ql:quickload :praxeon/elise)

(ensure-directories-exist "bin/")
;; `bin/elise --server' serves on hyperion/server-uv, which loads libuv. Copy the native
;; libraries this tree builds and the image loaded (libuv, and mbedTLS or libgit2 if they were
;; loaded) beside bin/elise, with their licences under bin/LICENSES/, and set the binary to look
;; there and not in the tree it was built from (#513). Without this, the server runs on the
;; machine that built it and fails on any other. Distribute bin/ as a whole. This stops the build
;; with exit code 3, and says why, if this machine has no built copy of a library the image loads
;; (run scripts/build-libuv.lisp first). It must be the last step before the dump.
(load (merge-pathnames "../../scripts/tree-natives.lisp"
                       (uiop:pathname-directory-pathname (or *load-truename* *load-pathname*))))
(ouranos-tree-natives:carry-tree-natives "bin/" :label "build-elise")
;; Through scripts/dump-image.lisp, not `save-lisp-and-die' directly, so the binary takes its
;; temporary directory, fasl cache and ASDF configuration from the machine it runs on (#107,
;; #287). :COMPRESSION because this SBCL is built with core compression: a smaller binary.
(load (merge-pathnames "../../scripts/dump-image.lisp"
                       (uiop:pathname-directory-pathname (or *load-truename* *load-pathname*))))
(ouranos-dump:dump-executable "bin/elise" 'praxeon/elise:main :compression t)
