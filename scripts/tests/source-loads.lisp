;;;; source-loads.lisp --- a file the scripts LOAD as source calls nothing undefined (#1453).
;;;;
;;;; scripts/fs.lisp loads aion/src/fs/delete-tree.lisp, and build-desktop-app.lisp and
;;;; tree-natives.lisp load scripts/carry-natives.lisp, as source. LOAD evaluates one form at a
;;;; time, so a call to a function the file defines further down prints an undefined-function
;;;; STYLE-WARNING, which then appears in the build log of every app built with these scripts.
;;;; COMPILE-FILE, which ASDF uses, defers that warning to the end of the file and does not print
;;;; it, so a compiled suite cannot see this; the test loads the files the way the scripts do,
;;;; in a fresh SBCL.

(in-package #:checkers/tests)

;;; FiveAM's current suite does not carry over from one file to the next (see dump-image.lisp).
(in-suite checkers)

(defun %source-load-warnings (&rest files)
  "Load FILES, under scripts/, as source in a fresh SBCL with Quicklisp, as the build scripts do.
Returns the text of every undefined-function STYLE-WARNING the loads printed, and whether the
child reached the end of the last load."
  (let* ((loads (format nil "(progn ~{(load ~S) ~})"
                        (mapcar (lambda (f) (uiop:native-namestring (merge-pathnames f *scripts*)))
                                files)))
         (watch (format nil "(handler-bind ((style-warning (lambda (w) (when (search \"undefined function\" (princ-to-string w)) (format t \"~~&WARN ~~A~~%\" (substitute #\\Space #\\Newline (princ-to-string w))))))) ~A (format t \"~~&LOADED~~%\"))"
                        loads))
         (output (uiop:run-program
                  (list (uiop:native-namestring sb-ext:*runtime-pathname*)
                        "--noinform" "--no-userinit" "--no-sysinit" "--non-interactive"
                        "--eval" "(require :asdf)"
                        "--eval" "(load (merge-pathnames \"quicklisp/setup.lisp\" (user-homedir-pathname)))"
                        "--eval" watch)
                  :output :string :error-output :output :ignore-error-status t))
         (lines (uiop:split-string output :separator '(#\Newline #\Return))))
    (values (loop for l in lines
                  when (uiop:string-prefix-p "WARN " l) collect (subseq l 5))
            (and (member "LOADED" lines :test #'string=) t)
            output)))

(test the-scripts-loaded-as-source-print-no-undefined-function-warning
  "#1453: a consuming app's build printed four undefined-function STYLE-WARNINGs from these two
files, for %NATIVE (twice), %RELINK-FILES and OPEN-CARRIED-LIBRARIES, each called above its
definition. Loading them as source, as the scripts do, prints none."
  (multiple-value-bind (warnings loaded output)
      (%source-load-warnings "fs.lisp" "carry-natives.lisp")
    (is-true loaded "the loads did not finish:~%~A" output)
    (is (null warnings) "undefined-function warnings: ~S" warnings)))
