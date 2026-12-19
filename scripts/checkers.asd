;;;; checkers.asd --- tests for the gate's checker scripts (#163).
;;;;
;;;; NOT A FRAMEWORK. `scripts/' holds the guards `verify-tree.lisp' runs -- check-pins,
;;;; check-deps, check-asd-collisions and the rest -- and until this system existed nothing
;;;; attested that any of them could detect the thing it exists to detect. Their only
;;;; exercise was running against the real tree during a gate, which tests them in the state
;;;; the tree happens to be in; a guard's interesting behaviour is what it does when
;;;; something is wrong, and the tree is almost never wrong.
;;;;
;;;; WHY THIS IS AN ASDF SYSTEM AND NOT ANOTHER CHECKER. `verify-tree.lisp' states that the
;;;; checker block "must not contribute to the check count" -- `total checks executed' means
;;;; assertions the suites ran, and a gate check inflating it would corrupt the one number
;;;; this tree reasons with. So a checker that tested the checkers would produce no number,
;;;; and #163 exists precisely because nothing attests that these work. Closing an
;;;; invisibility problem with an invisible solution is no closure: an unregistered suite,
;;;; an unrun suite and a passing suite are identical at the exit code.
;;;;
;;;; As a suite it gets a count, a README row, and every rule the tree already has.

(defsystem "checkers"
  :description "The gate's checker scripts. A marker system; the scripts are not loadable."
  :author "Bob <eternal.recursion@proton.me>"
  :license "MIT"
  :version "0.0.0"
  :components ()
  :long-description
  "NO COMPONENTS, AND THAT IS NOT AN OVERSIGHT. The checkers are standalone scripts that end
in `uiop:quit' -- LOADing one runs it and kills the image, so none can be an ASDF component.
This system exists because ASDF requires the primary system of `checkers/tests' to be
defined, and naming it for what it covers is better than naming the test system something
that hides which scripts it is about.")

(defsystem "checkers/tests"
  :description "Can each gate checker detect what it exists to detect? Tested against trees built to break it."
  :author "Bob <eternal.recursion@proton.me>"
  :license "MIT"
  :version "0.0.0"
  ;; NOT "uiop". It arrives with ASDF, which arrives with SBCL, so no system in this tree
  ;; declares it and docs/dependencies.md does not list it -- that manifest records the
  ;; external dependencies the tree consciously chose, and putting uiop there would claim a
  ;; choice nobody made. `check-source-deps' treats it the same way, in +ALWAYS-AVAILABLE+.
  :depends-on ("aion/fs" "fiveam"
               ;; To COMPUTE a fixture's sha256 rather than hand-write one. A hand-written
               ;; hash is a second copy of a fact, and the test would then be checking that
               ;; two hand-written things agree (pre-publication issue 466).
               "ironclad"
               ;; A local HTTP server standing in for the GitHub API in check-upstream's
               ;; --online test (the hub's review of #738).
               (:require "sb-bsd-sockets"))
  :serial t
  :components ((:module "tests"
                :serial t
                :components ((:file "checkers") (:file "dump-image") (:file "carry-natives")
                             (:file "windows-launcher") (:file "lazy-natives")
                             (:file "windows-installer-swap") (:file "bundle-sources")
                             (:file "tree-natives") (:file "release-settings")
                             (:file "release-file-readers") (:file "with-mode")
                             (:file "dyld-libraries") (:file "source-registry")
                             ;; #956: a native file the bundle needs and cannot find
                             (:file "missing-natives")
                             ;; #977: the BUILT-FROM stamp of a vendored library's build
                             (:file "built-from")
                             ;; #992: a compiled system whose /tests system the gate never runs
                             (:file "unrun-suites")
                             ;; #1086: an undefined call in a test's child script
                             (:file "child-scripts")
                             ;; #1099: a contrib a dumped image carries must load, or the dump stops
                             (:file "bake-contribs")
                             ;; #1469: an offline build takes each file from one directory
                             (:file "sources-dir")
                             ;; #1453: files the scripts LOAD as source call nothing undefined
                             (:file "source-loads"))))
  :perform (test-op (o c) (symbol-call :checkers/tests '#:run-tests)))
