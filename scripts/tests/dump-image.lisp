;;;; dump-image.lisp --- a dumped image reads its environment when it starts (#107)
;;;;
;;;; The tests take the shape of #107's measurement: an image is dumped under one
;;;; environment and run under another, and it reports its temporary directory and where a
;;;; fasl would go. With scripts/dump-image.lisp it must report the environment it RUNS in.
;;;;
;;;; THE CONTROL IS THE BARE DUMP, run through the same fixture. It must report the
;;;; environment it was DUMPED in, which is the defect. A fixture that could not reproduce
;;;; the defect would pass the first test for the wrong reason, for example if the child
;;;; never computed its translations before the dump and so had nothing to freeze.
;;;;
;;;; bin/cons and every desktop app are dumped by this one function, and the last test
;;;; checks that both callers still use it. Dumping bin/cons or a desktop app here would take
;;;; minutes per run and would test the same call.

(in-package #:checkers/tests)

;;; The suite is named here as well as in checkers.lisp. FiveAM's current suite does not carry
;;; over from one file to the next, so without this line the tests below were registered but
;;; were not in `checkers', and the gate's run of that suite did not run them: its count stayed
;;; at 128 on the first gate run of this change, where 142 was predicted.
(in-suite checkers)

(defparameter +cache-overrides+ '("ASDF_OUTPUT_TRANSLATIONS")
  "Variables that override where fasls go, removed from both environments of a test.

scripts/with-mode.lisp sets ASDF_OUTPUT_TRANSLATIONS for the gate's release-mode run, so every
child of that run inherits it, and an image honouring its run-time environment then puts fasls
where that variable says rather than under XDG_CACHE_HOME. That is correct behaviour, and it
made the first version of these tests fail on the release-mode leg only, because the fixture
controlled XDG_CACHE_HOME and not this.")

(defun %environment-with (pairs)
  "This process's environment with PAIRS, (NAME . VALUE), replacing any existing NAME, and
without the variables in +CACHE-OVERRIDES+."
  (append (mapcar (lambda (p) (format nil "~A=~A" (car p) (cdr p))) pairs)
          (remove-if (lambda (e)
                       (or (some (lambda (p) (uiop:string-prefix-p (format nil "~A=" (car p)) e)) pairs)
                           (some (lambda (name) (uiop:string-prefix-p (format nil "~A=" name) e))
                                 +cache-overrides+)))
                     (sb-ext:posix-environ))))

(defun %where-it-looks (temp cache)
  "The variables that decide a temporary directory and a fasl cache, on every OS."
  (let ((temp (uiop:native-namestring temp))
        (cache (uiop:native-namestring cache)))
    (list (cons "TEMP" temp) (cons "TMP" temp) (cons "TMPDIR" temp)
          (cons "XDG_CACHE_HOME" cache))))

(defun %dump-then-run (dump-form)
  "Dump an image in a fresh tree with the forms DUMP-FORM returns for the image's path, under one environment, then run it under
another. Returns (values RUN-OUTPUT DUMP-CODE RUN-CODE DUMP-OUTPUT).

DUMP-FORM returns a LIST of forms, each passed to the child as its own `--eval', because a
form that loads a file and then names a package from it cannot be read in one piece: the
reader meets the package name before the load has run.

The dump-time directories are named `dumptemp' and `dumpcache', the run-time ones `runtemp'
and `runcache', inside a directory no other run shares, so the output can be searched for a
name without depending on how a path is spelled."
  (let* ((tree (%fresh-tree))
         (dirs (loop for name in '("dumptemp/" "dumpcache/" "runtemp/" "runcache/")
                     collect (ensure-directories-exist (merge-pathnames name tree))))
         (probe (merge-pathnames "probe.lisp" tree))
         (image (merge-pathnames (if (uiop:os-windows-p) "probe.exe" "probe") tree))
         (dump-out (make-string-output-stream))
         (run-out (make-string-output-stream)))
    (%write probe (%lines "(defpackage #:dump-probe (:use #:cl))"
                          "(in-package #:dump-probe)"
                          "(defun main ()"
                          "  (format t \"~&TEMP ~A~%\" (uiop:native-namestring (uiop:temporary-directory)))"
                          "  (format t \"~&FASL ~A~%\" (uiop:native-namestring (asdf:apply-output-translations (merge-pathnames \"x.lisp\" (uiop:temporary-directory)))))"
                          "  (finish-output)"
                          "  (uiop:quit 0))"))
    (let ((dump-code
            (nth-value 2 (uiop:run-program
                          (append
                           (list (uiop:native-namestring sb-ext:*runtime-pathname*)
                                 "--noinform" "--no-userinit" "--no-sysinit" "--non-interactive"
                                 "--eval" "(require :asdf)"
                                 "--eval" (format nil "(load ~S)" (uiop:native-namestring probe))
                                 ;; What a real build has done by the time it dumps: asked for
                                 ;; its temporary directory and compiled something, so the
                                 ;; translations are computed. Without this the child would
                                 ;; have nothing to freeze, and the control could not fail.
                                 "--eval" "(progn (uiop:temporary-directory) (asdf:apply-output-translations (merge-pathnames \"x.lisp\" (uiop:temporary-directory))))")
                           (mapcan (lambda (f) (list "--eval" f))
                                   (funcall dump-form (uiop:native-namestring image))))
                          :output dump-out :error-output dump-out :ignore-error-status t
                          :environment (%environment-with (%where-it-looks (first dirs) (second dirs))))))
          (run-code
            (and (probe-file image)
                 (nth-value 2 (uiop:run-program
                               (list (uiop:native-namestring image))
                               :output run-out :error-output run-out :ignore-error-status t
                               :environment (%environment-with (%where-it-looks (third dirs) (fourth dirs))))))))
      (aion/fs:delete-tree tree :if-does-not-exist :ignore)
      (values (get-output-stream-string run-out) dump-code run-code (get-output-stream-string dump-out)))))

(test dump-executable-takes-temp-and-cache-from-where-it-runs
  "#107: an image dumped by scripts/dump-image.lisp reports the run-time TEMP and cache."
  (multiple-value-bind (out dump-code run-code dump-out)
      (%dump-then-run (lambda (image)
                        (list (format nil "(load ~S)" (uiop:native-namestring (merge-pathnames "dump-image.lisp" *scripts*)))
                              (format nil "(ouranos-dump:dump-executable ~S 'dump-probe::main)" image))))
    (is (eql 0 dump-code) "the dump failed:~%~A" dump-out)
    (is (eql 0 run-code) "the image did not run cleanly:~%~A" out)
    (is (search "runtemp" out) "its temporary directory must be the run-time TEMP:~%~A" out)
    (is (search "runcache" out) "its fasls must go to the run-time XDG_CACHE_HOME:~%~A" out)
    (is (not (search "dumptemp" out)) "it still reports the TEMP it was dumped under:~%~A" out)
    (is (not (search "dumpcache" out)) "it still reports the cache it was dumped under:~%~A" out)))

(test bare-dump-keeps-temp-and-cache-from-where-it-was-dumped
  "The control: a bare save-lisp-and-die, through the same fixture, keeps the dump-time
TEMP and cache. This is the defect #107 measured, and it shows the fixture can see it."
  (multiple-value-bind (out dump-code run-code dump-out)
      (%dump-then-run (lambda (image)
                        (list (format nil "(sb-ext:save-lisp-and-die ~S :toplevel 'dump-probe::main :executable t :save-runtime-options t)"
                                      image))))
    (is (eql 0 dump-code) "the dump failed:~%~A" dump-out)
    (is (eql 0 run-code) "the image did not run cleanly:~%~A" out)
    (is (search "dumptemp" out) "a bare dump must keep the dump-time TEMP, or this fixture cannot see #107:~%~A" out)
    (is (search "dumpcache" out) "a bare dump must keep the dump-time cache, or this fixture cannot see #107:~%~A" out)))

(test bin-cons-and-desktop-apps-dump-through-dump-executable
  "bootstrap.lisp (bin/cons), build-desktop-app.lisp (every desktop app), and the example and
sample-app builds #287 moved (hyperion's active-search `bin' target, the contacts example,
Elise, and #111's probe application), and the build script of each `cons init' template with an
executable (#1429), must dump through ouranos-dump:dump-executable, and none
may call save-lisp-and-die itself, so the two tests above describe what they produce."
  (dolist (file '("bootstrap.lisp" "scripts/build-desktop-app.lisp"
                  "hyperion/cons.lisp"
                  "mnemosyne/examples/contacts/scripts/build-contacts.lisp"
                  "praxeon/scripts/build-elise.lisp"
                  "scripts/appdata-survival-probe.lisp"
                  ;; What `cons init' writes for an executable kind (#1429).
                  "cons/templates/agent/files/scripts/build-{{name}}.lisp"
                  "cons/templates/cli/files/scripts/build-{{name}}.lisp"
                  "cons/templates/web/files/scripts/build-{{name}}.lisp"))
    (let ((text (uiop:read-file-string (merge-pathnames file td-root))))
      (is (search "ouranos-dump:dump-executable" text) "~A must dump through ouranos-dump:dump-executable" file)
      (is (not (search "(sb-ext:save-lisp-and-die" text)) "~A calls save-lisp-and-die itself, so its image skips UIOP's hooks" file))))

;;; --- bin/cons is a development runner, and a shipped image is not (#703) --------------------
;;;
;;; Each image below loads aion/platform, by path, as an app run by bin/cons would, and prints
;;; what SHIPPED-IMAGE-P and DEVELOPMENT-RUNNER-P answer in it. Every one is a single dumped
;;; file, so its runtime and core are the same file. The first is dumped the way bootstrap.lisp
;;; dumps bin/cons. The second is the control, a shipped image, which must still read as one.
;;; The third is a shipped image dumped from a process that carries the mark, as an app dumped
;;; from inside bin/cons would be.

(defun %platform-probe-answer (&key development-runner marked-before-dump)
  "Dump an image through DUMP-EXECUTABLE with DEVELOPMENT-RUNNER, from a process that carries the
development-runner mark when MARKED-BEFORE-DUMP, run it, and return its output and exit code."
  (let* ((tree (%fresh-tree))
         (probe (merge-pathnames "platform-probe.lisp" tree))
         (image (merge-pathnames (if (uiop:os-windows-p) "platform-probe.exe" "platform-probe") tree))
         (dump-out (make-string-output-stream))
         (run-out (make-string-output-stream)))
    (%write probe (%lines "(defpackage #:platform-probe (:use #:cl))"
                          "(in-package #:platform-probe)"
                          "(defun main ()"
                          "  (format t \"~&SHIPPED ~A RUNNER ~A~%\" (aion/platform:shipped-image-p) (aion/platform:development-runner-p))"
                          "  (finish-output)"
                          "  (uiop:quit 0))"))
    (uiop:run-program
     (append
      (list (uiop:native-namestring sb-ext:*runtime-pathname*)
            "--noinform" "--no-userinit" "--no-sysinit" "--non-interactive"
            "--eval" "(require :asdf)")
      (loop for file in '("aion/src/platform/packages.lisp" "aion/src/platform/platform.lisp")
            append (list "--eval" (format nil "(load ~S)" (uiop:native-namestring
                                                          (merge-pathnames file td-root)))))
      (list "--eval" (format nil "(load ~S)" (uiop:native-namestring probe)))
      (and marked-before-dump (list "--eval" "(push :ouranos-development-runner *features*)"))
      (list "--eval" (format nil "(load ~S)" (uiop:native-namestring (merge-pathnames "dump-image.lisp" *scripts*)))
            "--eval" (format nil "(ouranos-dump:dump-executable ~S 'platform-probe::main :development-runner ~:[nil~;t~])"
                             (uiop:native-namestring image) development-runner)))
     :output dump-out :error-output dump-out :ignore-error-status t)
    (let ((run-code (and (probe-file image)
                         (nth-value 2 (uiop:run-program (list (uiop:native-namestring image))
                                                        :output run-out :error-output run-out
                                                        :ignore-error-status t)))))
      (aion/fs:delete-tree tree :if-does-not-exist :ignore)
      (values (format nil "~A~@[~%dump output:~%~A~]" (get-output-stream-string run-out)
                      (and (null run-code) (get-output-stream-string dump-out)))
              run-code))))

(test an-image-dumped-as-bin-cons-is-not-a-shipped-build
  (multiple-value-bind (out code) (%platform-probe-answer :development-runner t)
    (is (eql 0 code) "the image did not run cleanly:~%~A" out)
    (is (search "SHIPPED NIL RUNNER T" out) "dumped as bin/cons is, it must not read as shipped:~%~A" out)))

(test a-shipped-image-is-still-a-shipped-build
  "The control for the test above: the same dump without :DEVELOPMENT-RUNNER."
  (multiple-value-bind (out code) (%platform-probe-answer)
    (is (eql 0 code) "the image did not run cleanly:~%~A" out)
    (is (search "SHIPPED T RUNNER NIL" out) "a shipped image must read as shipped:~%~A" out)))

(test an-image-dumped-from-inside-bin-cons-is-not-marked
  (multiple-value-bind (out code) (%platform-probe-answer :marked-before-dump t)
    (is (eql 0 code) "the image did not run cleanly:~%~A" out)
    (is (search "SHIPPED T RUNNER NIL" out)
        "a shipped image dumped from a process carrying the mark must not carry it:~%~A" out)))

(test bootstrap-dumps-bin-cons-as-a-development-runner
  "The dump above is the one bootstrap.lisp makes only if bootstrap.lisp passes the flag."
  (let ((text (uiop:read-file-string (merge-pathnames "bootstrap.lisp" td-root))))
    (is (search "(fdefinition (read-from-string \"cons/cli:main\")) :development-runner t)" text)
        "bootstrap.lisp must dump bin/cons with :development-runner t")))

(defun %tree-lisp-files ()
  "Every .lisp file in the tree outside a tests/, vendor/ or dist/ directory and outside .git.
Test fixtures dump bare on purpose (the #107 fixture above is one), and vendor/ and dist/
hold other people's sources and build output."
  (remove-if (lambda (path)
               (let ((dirs (rest (pathname-directory (enough-namestring path td-root)))))
                 (intersection dirs '("tests" "vendor" "dist" ".git") :test #'string=)))
             (directory (merge-pathnames "**/*.lisp" td-root))))

(test no-file-in-the-tree-dumps-without-uiops-hooks
  "Every file outside a tests/ directory that calls save-lisp-and-die must also call UIOP's
dump hook and restore hook, so no binary the tree builds keeps its build machine's TEMP, user
cache or ASDF translations (#107, #287). A file that dumps through ouranos-dump:dump-executable
does not call save-lisp-and-die, so it passes, as the cons templates' build scripts do since
#1429; scripts/dump-image.lisp calls both hooks around its own. The text is searched, not read, so a dump written inside a
string passed to a subprocess, as a cons.lisp :sh target does, is found too."
  (let ((bare (loop for path in (%tree-lisp-files)
                    for text = (uiop:read-file-string path)
                    when (and (search "(sb-ext:save-lisp-and-die" text)
                              (not (and (search "(uiop:call-image-dump-hook)" text)
                                        (search "(uiop:call-image-restore-hook)" text))))
                      collect (enough-namestring path td-root))))
    (is (null bare) "these dump without UIOP's hooks; dump through ouranos-dump:dump-executable: ~{~A~^, ~}" bare)))

(defun %template-forms (text)
  "The top-level forms of a cons template's build script TEXT, read with {{name}} replaced by a
placeholder. A symbol in a package this image does not have (ql:quickload, the app's main) is
read into a scratch package, which is enough to compare symbol names."
  (let ((pkg (or (find-package "TEMPLATE-FORMS-SCRATCH") (make-package "TEMPLATE-FORMS-SCRATCH" :use '())))
        (text (uiop:frob-substrings text '("{{name}}") "template-app")))
    (handler-bind ((sb-int:simple-reader-package-error
                     (lambda (c) (declare (ignore c)) (invoke-restart 'continue))))
      (with-input-from-string (s text)
        (let ((*package* pkg) (*read-eval* nil))
          (loop for form = (read s nil s) until (eq form s) collect form))))))

(defun %call-named-p (form name)
  (and (consp form) (symbolp (car form)) (string= (symbol-name (car form)) name)))

(defun %form-mentions-p (form string)
  "Whether FORM, a tree, contains a string that contains STRING."
  (cond ((stringp form) (and (search string form) t))
        ((consp form) (or (%form-mentions-p (car form) string) (%form-mentions-p (cdr form) string)))
        (t nil)))

(defun %form-calls-p (form name)
  "Whether FORM, a tree, contains a call to a function named NAME anywhere in it."
  (and (consp form)
       (or (%call-named-p form name)
           (some (lambda (f) (%form-calls-p f name)) (remove-if-not #'consp form)))))

(defun %template-dump-order (text)
  "(values IN-ORDER NO-BARE-DUMP) for a template build script TEXT, from its forms rather than
its characters, so a comment or a string cannot stand in for a call. IN-ORDER: there are
top-level forms that load scripts/dump-image.lisp, call WARN-ABOUT-RUNTIME-LIBRARIES and call
DUMP-EXECUTABLE on bin/<name>, in that order. NO-BARE-DUMP: no form calls SAVE-LISP-AND-DIE."
  (let* ((forms (%template-forms text))
         (load (position-if (lambda (f) (and (%call-named-p f "LOAD")
                                             (%form-mentions-p f "scripts/dump-image.lisp")))
                            forms))
         (warn (position-if (lambda (f) (%call-named-p f "WARN-ABOUT-RUNTIME-LIBRARIES")) forms))
         (dump (position-if (lambda (f) (and (%call-named-p f "DUMP-EXECUTABLE")
                                             (equal (second f) "bin/template-app")))
                            forms)))
    (values (and load warn dump (< load warn dump) t)
            (notany (lambda (f) (%form-calls-p f "SAVE-LISP-AND-DIE")) forms))))

(test cons-templates-dump-through-dump-executable
  "The build script every `cons init' project with an executable gets loads the tree's
scripts/dump-image.lisp, warns about the libraries the runtime links from outside the
operating system, and dumps bin/<name> through DUMP-EXECUTABLE, which passes
:save-runtime-options and runs UIOP's hooks (#1429). It loads the file from the tree as it
already loads scripts/tree-natives.lisp (#513). Before #1429 each template called
save-lisp-and-die itself without :save-runtime-options, so --help and --version reached SBCL's
runtime instead of the app."
  (dolist (template '("agent" "cli" "web"))
    (let ((file (format nil "cons/templates/~A/files/scripts/build-{{name}}.lisp" template)))
      (multiple-value-bind (in-order no-bare-dump)
          (%template-dump-order (uiop:read-file-string (merge-pathnames file td-root)))
        (is-true in-order "~A must load dump-image.lisp, warn, then call dump-executable" file)
        (is-true no-bare-dump "~A must not call save-lisp-and-die itself" file)))))

(test template-dump-order-is-read-from-forms-not-text
  "The control for the test above: a template whose dump call is only a comment, one whose
warning comes after the dump, and one that calls save-lisp-and-die inside a form, must fail."
  (let ((text (uiop:read-file-string
               (merge-pathnames "cons/templates/agent/files/scripts/build-{{name}}.lisp" td-root)))
        (dump "(ouranos-dump:dump-executable \"bin/{{name}}\" '{{name}}:main)")
        (warn "(ouranos-dump:warn-about-runtime-libraries :label \"build-{{name}}\")"))
    (is-true (%template-dump-order text) "the unmodified template must pass")
    (let ((commented (uiop:frob-substrings text (list dump) (format nil ";; ~A" dump))))
      (is (not (equal commented text)) "the control must have changed the template")
      (is-false (%template-dump-order commented) "a dump that is only a comment must fail"))
    (let ((swapped (uiop:frob-substrings (uiop:frob-substrings text (list warn) "(progn)")
                                         (list dump) (format nil "~A~%~A" dump warn))))
      (is (not (equal swapped text)) "the control must have changed the template")
      (is-false (%template-dump-order swapped) "a warning after the dump must fail"))
    (let ((bare (uiop:frob-substrings text (list warn)
                                      (format nil "~A~%(when nil (sb-ext:save-lisp-and-die \"bin/x\"))" warn))))
      (is (not (equal bare text)) "the control must have changed the template")
      (is-false (nth-value 1 (%template-dump-order bare)) "a nested save-lisp-and-die must fail"))))


;;; --- an unhandled error ends a dumped image (#495) --------------------------------------
;;;
;;; DUMP-EXECUTABLE and DUMP-CORE turn SBCL's debugger off in the image they dump, so an
;;; unhandled error exits with code 1 instead of waiting at the debugger's prompt. The images
;;; here are dumped from a process whose debugger is ON -- no --script, no --non-interactive --
;;; so the dump functions are the only thing that can turn it off. Each image's entry signals,
;;; and it runs with its standard input open, as a desktop app's runtime does. The control is
;;; the same dump with :DEBUGGER T, which keeps the debugger and does not exit.

(defparameter +exit-bound-seconds+ 15
  "How long a dumped image whose entry signals may run before it counts as waiting.")

(defun %dump-signalling-image (tree kind debugger)
  "Dump an image into TREE whose entry signals an error, through DUMP-EXECUTABLE (KIND
:EXECUTABLE) or DUMP-CORE (KIND :CORE), with DEBUGGER, from a process whose own debugger is on.
Returns its path, or NIL when the dump wrote nothing."
  (let* ((probe (merge-pathnames "signals.lisp" tree))
         (image (merge-pathnames (format nil "~(~A~)-~:[off~;on~]~A" kind debugger
                                         (if (and (eq kind :executable) (uiop:os-windows-p)) ".exe"
                                             (if (eq kind :core) ".core" "")))
                                 tree)))
    (%write probe (%lines "(defpackage #:dump-signals (:use #:cl))"
                          "(in-package #:dump-signals)"
                          "(defun main () (error \"dump-signals: an unhandled error\"))"))
    (uiop:run-program
     (list (uiop:native-namestring sb-ext:*runtime-pathname*)
           "--noinform" "--no-userinit" "--no-sysinit"
           "--eval" "(require :asdf)"
           "--eval" (format nil "(load ~S)" (uiop:native-namestring probe))
           "--eval" (format nil "(load ~S)" (uiop:native-namestring (merge-pathnames "dump-image.lisp" *scripts*)))
           "--eval" (format nil "(ouranos-dump:~A ~S 'dump-signals::main :debugger ~:[nil~;t~])"
                            (if (eq kind :core) "dump-core" "dump-executable")
                            (uiop:native-namestring image) debugger))
     :input nil :output nil :error-output nil :ignore-error-status t)
    (and (probe-file image) image)))

(defun %run-with-input-open (kind image)
  "Run IMAGE, an executable or a core, with its standard input a pipe that stays open. Returns
(values EXITED-P EXIT-CODE OUTPUT) after it exits or +EXIT-BOUND-SECONDS+ pass, stopping it in
the second case."
  (let* ((argv (if (eq kind :core)
                   (list (uiop:native-namestring sb-ext:*runtime-pathname*)
                         "--core" (uiop:native-namestring image) "--noinform" "--end-runtime-options")
                   (list (uiop:native-namestring image))))
         (process (uiop:launch-program argv :input :stream :output :stream :error-output :output))
         (start (get-internal-real-time)))
    (loop while (and (uiop:process-alive-p process)
                     (< (- (get-internal-real-time) start)
                        (* +exit-bound-seconds+ internal-time-units-per-second)))
          do (sleep 0.2))
    (let ((exited (not (uiop:process-alive-p process))))
      (unless exited (uiop:terminate-process process :urgent t))
      (let ((code (uiop:wait-process process))
            (output (with-output-to-string (o)
                      (loop for line = (ignore-errors (read-line (uiop:process-info-output process) nil))
                            while line do (write-line line o)))))
        (ignore-errors (close (uiop:process-info-input process)))
        (values exited code output)))))

(defun %check-unhandled-error-exits (kind)
  (let ((tree (%fresh-tree)))
    (let ((off (%dump-signalling-image tree kind nil))
          (on (%dump-signalling-image tree kind t)))
      (is-true (and off on) "both images were dumped")
      (when (and off on)
        (multiple-value-bind (exited code output) (%run-with-input-open kind off)
          (is-true exited "the default image exits within ~D s after an unhandled error"
                   +exit-bound-seconds+)
          (is (eql 1 code) "with code 1: ~S" code)
          (is (search "dump-signals: an unhandled error" output)
              "having printed the error: ~A" output)
          ;; SBCL's own heading for the backtrace DISABLE-DEBUGGER prints (review of #500).
          (is (search "Backtrace for:" output) "and a backtrace: ~A" output))
        (is-false (%run-with-input-open kind on)
                  "control: with :DEBUGGER T it waits at the debugger past ~D s"
                  +exit-bound-seconds+)))))

(test an-unhandled-error-ends-an-executable-from-dump-executable
  (%check-unhandled-error-exits :executable))

(test an-unhandled-error-ends-a-core-from-dump-core
  (%check-unhandled-error-exits :core))

;;; DUMP-CORE takes :COMPRESSION, as DUMP-EXECUTABLE does, so the macOS form that can be signed
;;; can also be compressed (#1428). On an SBCL built with core compression, a compressed core and
;;; an uncompressed one are dumped from the same image and both run; the compressed one is the
;;; smaller. On an SBCL without it, the dump is refused with a message saying so, and writes
;;; nothing. Both branches make three checks, so the suite's count does not depend on the SBCL.

(defun %dump-printing-core (tree compression)
  "Dump a core into TREE, through DUMP-CORE with COMPRESSION, whose entry prints a line. Returns
(values PATH-OR-NIL DUMP-OUTPUT)."
  (let* ((probe (merge-pathnames "prints.lisp" tree))
         (core (merge-pathnames (format nil "prints-~:[plain~;compressed~].core" compression) tree)))
    (%write probe (%lines "(defpackage #:dump-prints (:use #:cl))"
                          "(in-package #:dump-prints)"
                          "(defun main () (write-line \"dump-prints: started\") (finish-output))"))
    (let ((output (uiop:run-program
                   (list (uiop:native-namestring sb-ext:*runtime-pathname*)
                         "--noinform" "--no-userinit" "--no-sysinit" "--non-interactive"
                         "--eval" "(require :asdf)"
                         "--eval" (format nil "(load ~S)" (uiop:native-namestring probe))
                         "--eval" (format nil "(load ~S)" (uiop:native-namestring (merge-pathnames "dump-image.lisp" *scripts*)))
                         "--eval" (format nil "(ouranos-dump:dump-core ~S 'dump-prints::main :compression ~:[nil~;t~])"
                                          (uiop:native-namestring core) compression))
                   :input nil :output :string :error-output :output :ignore-error-status t)))
      (values (probe-file core) output))))

(defun %run-core (core)
  "Run CORE under this SBCL's runtime and return its output."
  (uiop:run-program (list (uiop:native-namestring sb-ext:*runtime-pathname*)
                          "--core" (uiop:native-namestring core) "--noinform" "--end-runtime-options")
                    :input nil :output :string :error-output :output :ignore-error-status t))

(test dump-core-compresses-on-an-sbcl-with-core-compression
  (let ((tree (%fresh-tree)))
    (if (member :sb-core-compression *features*)
        (let ((compressed (%dump-printing-core tree t))
              (plain (%dump-printing-core tree nil)))
          (is (and compressed plain
                   (< (with-open-file (s compressed :element-type '(unsigned-byte 8)) (file-length s))
                      (floor (with-open-file (s plain :element-type '(unsigned-byte 8)) (file-length s)) 2)))
              "the compressed core is less than half the size of the plain one: ~S ~S" compressed plain)
          (is (search "dump-prints: started" (if compressed (%run-core compressed) ""))
              "the compressed core starts")
          (is (search "dump-prints: started" (if plain (%run-core plain) ""))
              "control: the plain core starts"))
        (multiple-value-bind (core output) (%dump-printing-core tree t)
          (is (null core) "no core is written when compression is refused: ~S" core)
          (is (search "built without core compression" output) "the refusal says why: ~A" output)
          (is (search (lisp-implementation-version) output)
              "and names this SBCL's version: ~A" output)))))

;;; The libraries a runtime links from outside the operating system (#1429). The rule is checked
;;; on the text otool and ldd print, so it runs on every OS; the sample lines are the shapes those
;;; tools print. Then the warning a template build prints is checked to name each library.

(defun %dump-image-call (name &rest args)
  "Call NAME from scripts/dump-image.lisp, loading the file into this image first if needed."
  (unless (find-package "OURANOS-DUMP")
    (load (merge-pathnames "dump-image.lisp" *scripts*)))
  (apply (find-symbol name "OURANOS-DUMP") args))

(test runtime-libraries-outside-the-os-are-read-from-otool-and-ldd
  (is (equal '("/opt/homebrew/opt/zstd/lib/libzstd.1.dylib")
             (%dump-image-call
              "%LIBRARIES-OUTSIDE-THE-OS" :macos
              (%lines "/opt/homebrew/Cellar/sbcl/2.6.10/libexec/bin/sbcl:"
                      "	/opt/homebrew/opt/zstd/lib/libzstd.1.dylib (compatibility version 1.0.0, current version 1.5.7)"
                      "	/usr/lib/libSystem.B.dylib (compatibility version 1.0.0, current version 1351.0.0)"
                      "	/System/Library/Frameworks/CoreFoundation.framework/Versions/A/CoreFoundation (compatibility version 150.0.0)")))
      "macOS: Homebrew's libzstd, and nothing under /usr/lib or /System")
  (is (equal '("/home/linuxbrew/.linuxbrew/lib/libzstd.so.1")
             (%dump-image-call
              "%LIBRARIES-OUTSIDE-THE-OS" :linux
              (%lines "	linux-vdso.so.1 (0x00007ffd5a7f2000)"
                      "	libzstd.so.1 => /home/linuxbrew/.linuxbrew/lib/libzstd.so.1 (0x00007f0e1c000000)"
                      "	libm.so.6 => /lib/x86_64-linux-gnu/libm.so.6 (0x00007f0e1bf00000)"
                      "	libz.so.1 => /usr/lib/x86_64-linux-gnu/libz.so.1 (0x00007f0e1bee0000)"
                      "	/lib64/ld-linux-x86-64.so.2 (0x00007f0e1c200000)")))
      "Linux: a library under /home, and nothing in the distribution's directories")
  (is (null (%dump-image-call
             "%LIBRARIES-OUTSIDE-THE-OS" :linux
             (%lines "	libzstd.so.1 => /lib/x86_64-linux-gnu/libzstd.so.1 (0x1)"
                     "	/lib64/ld-linux-x86-64.so.2 (0x2)")))
      "control: a runtime that links only the distribution's libraries gets no warning")
  (is (equal '("/opt/custom runtime/lib/libzstd.so.1")
             (%dump-image-call
              "%LIBRARIES-OUTSIDE-THE-OS" :linux
              (%lines "	libzstd.so.1 => /opt/custom runtime/lib/libzstd.so.1 (0x1)")))
      "Linux: a path with a space is kept whole (review of #1435)")
  (is (equal '("/Users/someone/My Libraries/libzstd.1.dylib")
             (%dump-image-call
              "%LIBRARIES-OUTSIDE-THE-OS" :macos
              (%lines "/x/sbcl:"
                      "	/Users/someone/My Libraries/libzstd.1.dylib (compatibility version 1.0.0, current version 1.5.7)")))
      "macOS: a path with a space is kept whole")
  (let ((text (with-output-to-string (out)
                (%dump-image-call "WARN-ABOUT-RUNTIME-LIBRARIES"
                                  :label "build-demo" :stream out
                                  :libraries '("/opt/homebrew/opt/zstd/lib/libzstd.1.dylib")))))
    (is (search "build-demo: WARNING" text) "the warning carries the build's label: ~A" text)
    (is (search "/opt/homebrew/opt/zstd/lib/libzstd.1.dylib" text) "and names the library: ~A" text))
  (is (string= "" (with-output-to-string (out)
                    (%dump-image-call "WARN-ABOUT-RUNTIME-LIBRARIES"
                                      :label "build-demo" :stream out :libraries '())))
      "control: no library, no warning"))
