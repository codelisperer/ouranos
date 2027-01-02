;;;; check-coalton.lisp --- prove which Coalton actually LOADS, not merely which is checked out.
;;;;
;;;;     sbcl --dynamic-space-size 4096 --script scripts/check-coalton.lisp
;;;;
;;;; Exit 0 if the loaded Coalton matches the repo-root coalton.pin, 1 otherwise.
;;;;
;;;; Three things can disagree, and only the last one is what you actually run:
;;;;   1. what coalton.pin declares,
;;;;   2. what the checkout's HEAD is,
;;;;   3. which directory ASDF RESOLVES :coalton to -- a Quicklisp dist release or a second
;;;;      checkout elsewhere on the source-registry will silently win,
;;;; and even with (2) == (3), the running image can be built from STALE FASLS compiled
;;;; before the checkout moved. So this checks provenance AND probes behaviour that only
;;;; exists at/after the pinned commit.
;;;;
;;;; coalton.pin's `commit` and `tree` lines (#1462) are checked too. With a git checkout, they
;;;; must be the full id and the tree of the commit `sha` names, so the three lines cannot drift
;;;; apart. A Coalton extracted from GitHub's archive of the commit has no git history (an
;;;; offline build); it passes when its files hash to the `tree` line, computed the way
;;;; scripts/tree-id.sh computes it.
;;;;
;;;; coalton.pin's `executable` lines (#1469) must name the commit's executable files, no more and
;;;; no fewer. Windows does not record which files are executable, so the tree id is computed there
;;;; from those lines. A pin moved without them would break only the offline Windows build, which
;;;; no gate leg runs; this check, on every leg, is what catches it.

(require :asdf)
(load (merge-pathnames "human-path.lisp" (uiop:pathname-directory-pathname (or *load-truename* *load-pathname*))))   ; how a path is printed (#168)
(load (merge-pathnames "fs.lisp" (uiop:pathname-directory-pathname (or *load-truename* *load-pathname*))))   ; aion/fs:delete-tree (#347)

(defparameter *root*
  (uiop:pathname-parent-directory-pathname
   (uiop:pathname-directory-pathname (or *load-truename* *load-pathname*))))

(defun pin-sha ()
  "The sha declared by coalton.pin, or NIL."
  (with-open-file (in (merge-pathnames "coalton.pin" *root*) :if-does-not-exist nil)
    (when in
      (loop for line = (read-line in nil)
            while line
            do (let ((trimmed (string-left-trim " " line)))
                 (when (and (> (length trimmed) 4) (string= "sha" trimmed :end2 3))
                   (let ((rest (string-trim " " (subseq trimmed 3))))
                     (return (subseq rest 0 (or (position #\Space rest) (length rest)))))))))))

(defun pin-field (name)
  "The value of the line NAME in coalton.pin, such as \"commit\" or \"tree\", or NIL."
  (with-open-file (in (merge-pathnames "coalton.pin" *root*) :if-does-not-exist nil)
    (when in
      (loop for line = (read-line in nil)
            while line
            do (let* ((trimmed (string-trim '(#\Space #\Tab) line))
                      (end (position-if (lambda (c) (member c '(#\Space #\Tab))) trimmed)))
                 (when (and end (string= name trimmed :end2 end))
                   (return (string-trim '(#\Space #\Tab) (subseq trimmed end)))))))))

(defun pin-executables ()
  "The paths coalton.pin's `executable` lines name, sorted."
  (with-open-file (in (merge-pathnames "coalton.pin" *root*) :if-does-not-exist nil)
    (when in
      (sort (loop for line = (read-line in nil)
                  while line
                  when (uiop:string-prefix-p "executable " line)
                    collect (string-trim '(#\Space #\Tab #\Return) (subseq line (length "executable "))))
            #'string<))))

(defun commit-executables (dir commit)
  "The paths of the files that are executable in COMMIT, sorted, from the checkout at DIR."
  (let ((listing (git-output "-C" (uiop:native-namestring dir) "-c" "core.quotepath=false"
                             "ls-tree" "-r" commit)))
    (sort (loop for line in (uiop:split-string (or listing "") :separator '(#\Newline))
                when (uiop:string-prefix-p "100755 " line)
                  collect (string-trim '(#\Return) (subseq line (1+ (position #\Tab line)))))
          #'string<)))

(defun git-output (&rest arguments)
  "What git prints for ARGUMENTS, stripped, or NIL when it fails or prints nothing."
  (let ((out (ignore-errors
              (uiop:run-program (cons "git" arguments)
                                :output '(:string :stripped t) :ignore-error-status nil))))
    (and out (plusp (length out)) out)))

(defun git-succeeds-p (&rest arguments)
  "Whether git exits 0 for ARGUMENTS. For a command that prints nothing when it works."
  (multiple-value-bind (out err code)
      (ignore-errors (uiop:run-program (cons "git" arguments) :ignore-error-status t
                                                              :output nil :error-output nil))
    (declare (ignore out err))
    (eql code 0)))

(defun files-tree (dir)
  "The git tree id of the files under DIR, as scripts/tree-id.sh computes it: added to a
temporary index with line endings unconverted, DIR's own .git excluded. On Windows, where the
files do not say which of them are executable, coalton.pin's `executable` lines do, as in
scripts/tree-id.ps1. NIL when git fails."
  (let ((scratch (uiop:ensure-directory-pathname
                  (format nil "~Acoalton-tree-~36R/" (uiop:native-namestring (uiop:temporary-directory))
                          (random (expt 36 10) (make-random-state t))))))
    (unwind-protect
         (let ((git-dir (uiop:native-namestring (merge-pathnames "git/" scratch)))
               (work (uiop:native-namestring dir)))
           (and (git-succeeds-p "init" "--quiet" "--bare" git-dir)
                (git-succeeds-p "-C" work (format nil "--git-dir=~A" git-dir) "--work-tree=."
                                "-c" "core.autocrlf=false" "-c" "core.bare=false" "add" "--all" "--force" ".")
                (or (not (uiop:os-windows-p))
                    (every (lambda (file)
                             (git-succeeds-p "-C" work (format nil "--git-dir=~A" git-dir) "--work-tree=."
                                             "-c" "core.bare=false" "update-index" "--chmod=+x" "--" file))
                           (pin-executables)))
                (git-output (format nil "--git-dir=~A" git-dir) "write-tree")))
      ;; Not UIOP:DELETE-DIRECTORY-TREE: git writes its object files read-only, and Windows does
      ;; not delete a read-only file until that is cleared, which DELETE-TREE does.
      (aion/fs:delete-tree scratch :if-does-not-exist :ignore))))

(defun git-head (dir)
  "DIR's HEAD commit when DIR is itself a git checkout, or NIL. A Coalton extracted from its
archive into a directory inside another checkout, such as vendor/coalton, has no .git, and git
run there would report the enclosing checkout's HEAD; so DIR must have its own .git."
  (let ((out (and (probe-file (merge-pathnames ".git" (uiop:ensure-directory-pathname dir)))
                  (ignore-errors
              (uiop:run-program (list "git" "-C" (namestring dir) "rev-parse" "HEAD")
                                :output '(:string :stripped t) :ignore-error-status t)))))
    (and out (plusp (length out)) out)))

(asdf:initialize-source-registry
 `(:source-registry (:tree ,*root*) :inherit-configuration))
(load (merge-pathnames "quicklisp/setup.lisp" (user-homedir-pathname)))

(format t "~&pin (coalton.pin) : ~A~%" (or (pin-sha) "MISSING"))
(finish-output)

(handler-case (funcall (read-from-string "ql:quickload") :coalton :silent t)
  (error (e) (format t "~&FAILED to load coalton: ~A~%" e) (uiop:quit 1)))

(let* ((dir (asdf:system-source-directory :coalton))
       (head (git-head dir))
       (pin (pin-sha))
       (ok t))
  (format t "~&ASDF resolves to  : ~A~%" (human-path:human-path dir))
  (format t "~&that checkout HEAD: ~A~%" (or head "NOT A GIT CHECKOUT (a Quicklisp release?)"))
  ;; A short pin must match a prefix of the full HEAD sha, not equal it.
  (cond ((null pin) (format t "~&VERDICT: no pin to compare against.~%") (setf ok nil))
        ((and (null head) (pin-field "tree"))
         ;; Extracted from the commit's archive (an offline build, #1462): no history, so the
         ;; files themselves are compared with the pinned tree.
         (let ((tree (files-tree dir)))
           (format t "~&its files' tree    : ~A~%" (or tree "COULD NOT BE COMPUTED"))
           (if (equal tree (pin-field "tree"))
               (format t "~&VERDICT: the Coalton that LOADS is the pinned one, from its archive.~%")
               (progn (format t "~&VERDICT: MISMATCH -- a non-git Coalton whose files are not the pinned tree ~A.~%"
                              (pin-field "tree"))
                      (setf ok nil)))))
        ((null head)
         (format t "~&VERDICT: MISMATCH -- ASDF is loading a non-git Coalton, so the pin cannot apply.~%")
         (setf ok nil))
        ((string= pin (subseq head 0 (min (length pin) (length head))))
         (format t "~&VERDICT: the Coalton that LOADS is the pinned one.~%"))
        (t (format t "~&VERDICT: MISMATCH -- loading ~A, pin says ~A.~%" head pin)
           (setf ok nil)))

  ;; The pin's commit and tree lines, against the commit its sha names, wherever a checkout can
  ;; answer for that commit.
  (when head
    (let* ((work (uiop:native-namestring dir))
           (commit (git-output "-C" work "rev-parse" "--verify" "--quiet" (format nil "~A^{commit}" pin)))
           (tree (git-output "-C" work "rev-parse" "--verify" "--quiet" (format nil "~A^{tree}" pin))))
      (loop for (field . actual) in (list (cons "commit" commit) (cons "tree" tree))
            for declared = (pin-field field)
            do (cond ((null declared)
                      (format t "~&~18A: MISSING; an offline build needs it~%" (format nil "pin ~A line" field))
                      (setf ok nil))
                     ((equal declared actual)
                      (format t "~&~18A: ~A, the ~A of ~A~%" (format nil "pin ~A line" field) declared field pin))
                     (t (format t "~&~18A: MISMATCH -- ~A, but the ~A of ~A is ~A~%"
                                (format nil "pin ~A line" field) declared field pin (or actual "unknown"))
                        (setf ok nil))))
      ;; Only when the checkout has the commit; otherwise the lines above already failed.
      (when commit
        (let ((declared (pin-executables)) (actual (commit-executables dir commit)))
          (if (equal declared actual)
              (format t "~&pin executables   : the ~D executable file~:P of ~A~%" (length actual) pin)
              (progn (format t "~&pin executables   : MISMATCH -- coalton.pin lists ~:[none~;~:*~{~A~^, ~}~], but the executable files of ~A are ~:[none~;~:*~{~A~^, ~}~]~%"
                             declared pin actual)
                     (setf ok nil)))))))

  ;; Behavioural probe: this commit ("Add Optional & Result instances for Foldable") is the
  ;; first where Foldable has an Optional instance. Compiling this fails on anything older,
  ;; which catches the case provenance cannot see -- a stale fasl cache serving old code
  ;; from the right directory.
  (format t "~&probe (Foldable Optional, added by the pinned commit): ")
  (finish-output)
  (handler-case
      ;; fold IS the Foldable method, so this fails to typecheck without the instance --
      ;; a narrower probe than reaching for a derived function that may not exist.
      (progn (eval (read-from-string
                    "(coalton:coalton-toplevel
                       (coalton:declare %pin-probe ((coalton-prelude:Optional coalton:Integer)
                                                    coalton:-> coalton:Integer))
                       (coalton:define (%pin-probe o) (coalton-prelude:fold coalton-prelude:+ 0 o)))"))
             (format t "compiles~%"))
    (error (e)
      (format t "FAILED~%  ~A~%" e)
      (format t "~&  (an old Coalton, or a stale fasl cache -- try clearing ~~/.cache/common-lisp)~%")
      (setf ok nil)))

  (uiop:quit (if ok 0 1)))
