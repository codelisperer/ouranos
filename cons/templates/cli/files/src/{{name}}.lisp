;;;; {{name}}.lisp --- {{name}} entry.

(cl:in-package #:{{name}})

(defparameter +version+ "0.0.0"
  "{{name}} version.")

(defun version ()
  "Return the {{name}} version string."
  +version+)


;;; The clingon in Quicklisp dist 2026-01-01 (clingon-20260101-git), the dist Ouranos pins, walks
;;; the command tree with NCONC on each command's own sub-command list, so every command that has sub-commands
;;; gains the later sibling commands as sub-commands of its own, and `{{name}} sub --help` lists
;;; them (#1430). clingon fixed this upstream in commit bdbed39 (2026-03-31). This method gives the
;;; walk a fresh list, so it cannot change a command's sub-commands. Remove it once the Quicklisp
;;; pin is 2026-11-29 or later: that dist's clingon-20261129-git has the fix.
(defmethod clingon.command:command-sub-commands :around ((command clingon.command:command))
  (copy-list (call-next-method)))

(defun main ()
  "Executable entry point (dumped to ./bin/{{name}} by `cons bin`)."
  ;; FIRST, before anything reads the environment. A .env loaded lazily -- wherever the
  ;; first consumer happens to sit -- is a .env that was not loaded for whatever ran
  ;; before it, and that failure blames the library rather than this ordering.
  (env:load-project-env :{{name}})
  (format t "{{name}} ~A~%" (version))
  (uiop:quit 0))
