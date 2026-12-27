;;;; sources-dir.lisp --- an offline build takes each file from OURANOS_SOURCES_DIR (#1469).
;;;;
;;;; scripts/sources-dir.lisp is what the native build scripts call, and
;;;; scripts/quicklisp-sources-dir.lisp is what setup.sh puts into Quicklisp's local-init/.
;;;; These tests load both by path, as their users do. The Quicklisp file is loaded with
;;;; Quicklisp's download table and home directory bound to a stand-in for the test, so the
;;;; image's own Quicklisp is not changed.

(in-package #:checkers/tests)

;;; FiveAM's current suite does not carry over from one file to the next (see dump-image.lisp).
(in-suite checkers)

;;; At compile time too: the tests below name the package it defines.
(eval-when (:compile-toplevel :load-toplevel :execute)
  (load (merge-pathnames "sources-dir.lisp" *scripts*)))

(defun %call-with-sources-dir (value thunk)
  "Call THUNK with OURANOS_SOURCES_DIR set to VALUE, or unset when VALUE is NIL, and put the
setting back afterwards."
  (let ((saved (uiop:getenv "OURANOS_SOURCES_DIR")))
    (flet ((put (v)
             (if v
                 (setf (uiop:getenv "OURANOS_SOURCES_DIR") v)
                 (uiop:symbol-call :sb-posix :unsetenv "OURANOS_SOURCES_DIR"))))
      (unwind-protect (progn (put value) (funcall thunk))
        (put saved)))))

(defun %write-octets (file octets)
  (ensure-directories-exist file)
  (with-open-file (out file :element-type '(unsigned-byte 8) :direction :output
                            :if-exists :supersede)
    (write-sequence octets out))
  file)

(defun %read-octets (file)
  (with-open-file (in file :element-type '(unsigned-byte 8))
    (let* ((octets (make-array (file-length in) :element-type '(unsigned-byte 8)))
           (read (read-sequence octets in)))
      (subseq octets 0 read))))

(defun %error-text (thunk)
  "The report of the error THUNK signals, or NIL when it signals none."
  (handler-case (progn (funcall thunk) nil)
    (error (e) (princ-to-string e))))

(test a-native-build-takes-its-tarball-from-the-sources-dir
  "#1469: with OURANOS_SOURCES_DIR unset or empty, TAKE-FROM-SOURCES-DIR returns NIL and the
build script downloads as before. Set, it copies the named file to the destination, and a file
that is not there, or a setting naming no directory, is an error naming the file and the
directory, so nothing falls back to downloading."
  (let* ((dir (%fresh-tree))
         (sources (merge-pathnames "sources/" dir))
         (octets (coerce #(1 2 3 250) '(vector (unsigned-byte 8))))
         (target (merge-pathnames "vendor/lib-1.0.tar.gz" dir)))
    (%write-octets (merge-pathnames "lib-1.0.tar.gz" sources) octets)
    (dolist (value (list nil ""))
      (%call-with-sources-dir
       value
       (lambda ()
         (is (null (sources-dir:take-from-sources-dir "lib-1.0.tar.gz" target))
             "setting ~S: the caller downloads" value)
         (is (null (probe-file target)) "setting ~S: nothing was copied" value))))
    (%call-with-sources-dir
     (uiop:native-namestring sources)
     (lambda ()
       (is (eq t (sources-dir:take-from-sources-dir "lib-1.0.tar.gz" target)))
       (is (equalp octets (%read-octets target)) "the copy has the file's bytes")
       (let ((text (%error-text (lambda ()
                                  (sources-dir:take-from-sources-dir
                                   "other-2.0.tar.gz" (merge-pathnames "vendor/other.tar.gz" dir))))))
         (is (and text (search "other-2.0.tar.gz" text)
                  (search (uiop:native-namestring sources) text))
             "a missing file is named, with the directory: ~S" text))))
    (let ((nowhere (uiop:native-namestring (merge-pathnames "no-such-dir/" dir))))
      (%call-with-sources-dir
       nowhere
       (lambda ()
         (let ((text (%error-text (lambda ()
                                    (sources-dir:take-from-sources-dir "lib-1.0.tar.gz" target)))))
           (is (and text (search "no-such-dir" text))
               "a setting that names no directory is an error naming it: ~S" text)))))))

(defun %md5-hex (octets)
  (ironclad:byte-array-to-hex-string (ironclad:digest-sequence :md5 octets)))

(test quicklisp-takes-its-downloads-from-the-sources-dir
  "#1469: scripts/quicklisp-sources-dir.lisp puts a download function in front of Quicklisp's.
While OURANOS_SOURCES_DIR is unset it calls Quicklisp's own function. Set, it copies the file
named by the URL's last segment and returns its path as the second value, as Quicklisp's
does; a missing file is an error naming it and the directory. A release archive is checked
against the size and MD5 releases.txt lists: a different file is refused and deleted, and an
archive releases.txt does not list is refused.

Skipped when this image has no Quicklisp, because the file is only ever loaded by Quicklisp."
  (let ((table (and (find-package "QL-HTTP")
                    (find-symbol "*FETCH-SCHEME-FUNCTIONS*" "QL-HTTP")))
        (home (and (find-package "QL") (find-symbol "*QUICKLISP-HOME*" "QL"))))
    (if (not (and table home))
        (skip "no Quicklisp in this image")
        (let* ((dir (%fresh-tree))
               (ql-home (merge-pathnames "quicklisp/" dir))
               ;; A native name with brackets in it, which a Lisp namestring would read as a
               ;; pattern: the setting is a native path, not a Lisp one.
               (sources (merge-pathnames (uiop:parse-native-namestring "sources [1]/") dir))
               (archive (coerce #(31 139 8 0 7 7 7) '(vector (unsigned-byte 8))))
               (archive-url "http://beta.quicklisp.org/archive/proj/2024-01-01/proj-1.tgz")
               (calls '())
               (stand-in (lambda (url file &rest options)
                           (declare (ignore file options))
                           (push url calls)
                           :downloaded)))
          (%write-octets (merge-pathnames "proj-1.tgz" sources) archive)
          (%write-octets (merge-pathnames "wrong-1.tgz" sources) (subseq archive 1))
          (%write-octets (merge-pathnames "distinfo.txt" sources)
                         (map '(vector (unsigned-byte 8)) #'char-code "name: quicklisp"))
          (with-open-file (out (ensure-directories-exist
                                (merge-pathnames "dists/quicklisp/releases.txt" ql-home))
                               :direction :output)
            (format out "# project url size file-md5 content-sha1 prefix [system-file1..system-fileN]~%")
            (format out "proj ~A ~D ~A 0 proj-1 proj.asd~%" archive-url (length archive) (%md5-hex archive))
            (format out "wrong http://beta.quicklisp.org/archive/wrong/2024-01-01/wrong-1.tgz ~D ~A 0 wrong-1 wrong.asd~%"
                    (length archive) (%md5-hex archive)))
          ;; The file keeps Quicklisp's function in a DEFVAR. When an earlier load in this image
          ;; made it, it is bound here too, so the image's real fallback is left as it was. When
          ;; not, the load below defines it from the bound table, so it holds the stand-in, and
          ;; the image's real table, which the load never sees, still holds Quicklisp's own.
          (progv (list* table home
                        (let ((saved (and (find-package "OURANOS-SOURCES-DIR")
                                          (find-symbol "*QUICKLISP-HTTP-FETCH*" "OURANOS-SOURCES-DIR"))))
                          (and saved (list saved))))
              (list (list (cons "http" stand-in)) ql-home stand-in)
            (is (search "[1]" (uiop:native-namestring sources)) "the fixture's directory name has brackets")
            (load (merge-pathnames "quicklisp-sources-dir.lisp" *scripts*))
            (let ((fetch (cdr (assoc "http" (symbol-value table) :test #'equal)))
                  (out (merge-pathnames "out/" dir)))
              (is (not (eq fetch stand-in)) "the file put its function in front")
              (%call-with-sources-dir
               nil
               (lambda ()
                 (is (eq :downloaded (funcall fetch archive-url (merge-pathnames "a.tgz" out))))
                 (is (equal (list archive-url) calls) "unset: Quicklisp's own function ran")))
              (%call-with-sources-dir
               (uiop:native-namestring sources)
               (lambda ()
                 (let* ((target (merge-pathnames "distinfo.txt" out))
                        (returned (nth-value 1 (funcall fetch "http://beta.quicklisp.org/dist/quicklisp/2026-01-01/distinfo.txt"
                                                        target))))
                   (is (and returned (equal (probe-file target) returned))
                       "the second value is the file's path, as Quicklisp's function returns it: ~S"
                       returned))
                 (let ((target (merge-pathnames "archives/proj-1.tgz" out)))
                   (funcall fetch archive-url target)
                   (is (equalp archive (%read-octets target)) "a listed archive with its size and MD5"))
                 (let* ((target (merge-pathnames "archives/wrong-1.tgz" out))
                        (text (%error-text (lambda ()
                                             (funcall fetch "http://beta.quicklisp.org/archive/wrong/2024-01-01/wrong-1.tgz"
                                                      target)))))
                   (is (and text (search "does not match" text)) "a different file is refused: ~S" text)
                   (is (null (probe-file target)) "and deleted"))
                 (let* ((target (merge-pathnames "archives/x.tgz" out))
                        (text (%error-text (lambda ()
                                             (funcall fetch "http://beta.quicklisp.org/archive/other/2024-01-01/proj-1.tgz"
                                                      target)))))
                   (is (and text (search "is not listed" text))
                       "an archive releases.txt does not list is refused: ~S" text)
                   (is (null (probe-file target))
                       "and deleted, so Quicklisp cannot reuse it from its cache"))
                 (let ((text (%error-text (lambda ()
                                            (funcall fetch "http://beta.quicklisp.org/archive/gone/2024-01-01/gone-1.tgz"
                                                     (merge-pathnames "archives/gone-1.tgz" out))))))
                   (is (and text (search "gone-1.tgz" text)
                            (search (uiop:native-namestring sources) text))
                       "a missing file is named, with the directory: ~S" text))
                 (is (equal (list archive-url) calls) "set: nothing was downloaded")))))))))

;;; --- Coalton from its archive (#1462) ------------------------------------------------------

(defun %git-in (dir &rest arguments)
  "What git prints for ARGUMENTS in DIR, stripped. Signals when git fails."
  (uiop:run-program (list* "git" "-C" (uiop:native-namestring dir) arguments)
                    :output '(:string :stripped t) :error-output nil))

(defun %tree-hash-of (dir)
  "What scripts/tree-id.sh prints for DIR."
  (uiop:run-program (list "sh" (uiop:native-namestring (merge-pathnames "tree-id.sh" *scripts*))
                          (uiop:native-namestring dir))
                    :output '(:string :stripped t) :error-output nil))

(test coalton-tree-of-an-extracted-archive-is-its-commit-s-tree
  "scripts/tree-id.sh prints, for the files `git archive' writes for a commit, the tree id
`git rev-parse <commit>^{tree}' gives. That equality is what an offline build relies on to
accept Coalton's and SBCL's archives (#1462). The fixture commit has a nested file, an executable
file, a file with CRLF line endings, and a file its own .gitignore matches but which is tracked,
as SBCL's tools-for-build/avx2.c is: the things an id computed from the files could get wrong. The
same files with one byte changed give another id, so the script reads the contents. Run on a
checkout, it leaves the checkout's own .git out and gives the commit's tree too."
  (if (uiop:os-windows-p)
      (skip "tree-id.sh is a POSIX shell script for the Linux offline build")
      (let* ((root (%fresh-tree))
             (repo (merge-pathnames "repo/" root))
             (out (merge-pathnames "out/" root)))
        (%write-octets (merge-pathnames "src/a.lisp" repo) (sb-ext:string-to-octets (format nil "(a)~%")))
        (%write-octets (merge-pathnames "run.sh" repo) (sb-ext:string-to-octets (format nil "#!/bin/sh~%")))
        (%write-octets (merge-pathnames "crlf.txt" repo)
                       (sb-ext:string-to-octets (coerce '(#\l #\i #\n #\e #\Return #\Newline) 'string)))
        (%write-octets (merge-pathnames ".gitignore" repo) (sb-ext:string-to-octets (format nil "/ignored*~%")))
        (%write-octets (merge-pathnames "ignored.c" repo) (sb-ext:string-to-octets (format nil "int x;~%")))
        ;; Executable on disk, as a script in a real checkout is, so the checkout's files and
        ;; the commit agree about it.
        (uiop:run-program (list "chmod" "+x" (uiop:native-namestring (merge-pathnames "run.sh" repo))))
        (%git-in repo "init" "--quiet")
        (%git-in repo "-c" "core.autocrlf=false" "add" "--all")
        (%git-in repo "-c" "core.autocrlf=false" "add" "--force" "ignored.c")
        (%git-in repo "-c" "user.name=t" "-c" "user.email=t@t.invalid" "commit" "--quiet" "-m" "fixture")
        (let ((tree (%git-in repo "rev-parse" "HEAD^{tree}")))
          (ensure-directories-exist out)
          (uiop:run-program (format nil "git -C '~A' -c core.autocrlf=false archive --format=tar HEAD | tar -xf - -C '~A'"
                                    (uiop:native-namestring repo) (uiop:native-namestring out))
                            :output nil :error-output nil)
          (is (probe-file (merge-pathnames "ignored.c" out)) "the archive has the tracked file .gitignore matches")
          (is (string= tree (%tree-hash-of out)) "the extracted files hash to the commit's tree")
          (is (string= tree (%tree-hash-of repo)) "the checkout, .git left out, hashes to the same tree")
          (%write-octets (merge-pathnames "src/a.lisp" out) (sb-ext:string-to-octets (format nil "(b)~%")))
          (is (string/= tree (%tree-hash-of out)) "control: one changed byte gives another tree")))))

(defun %windows-tree-id (dir &optional pin)
  "What scripts/tree-id.ps1 prints for DIR, with the pin file PIN when given, and its exit code."
  (multiple-value-bind (out err code)
      (uiop:run-program (append (list "powershell" "-NoProfile" "-ExecutionPolicy" "Bypass" "-File"
                                      (uiop:native-namestring (merge-pathnames "tree-id.ps1" *scripts*))
                                      ;; Without its trailing backslash, which would escape the
                                      ;; quote that closes the argument.
                                      "-Dir" (string-right-trim "\\" (uiop:native-namestring dir)))
                                (and pin (list "-Pin" (uiop:native-namestring pin))))
                        :output '(:string :stripped t) :error-output nil :ignore-error-status t)
    (declare (ignore err))
    (values out code)))

(test tree-id-on-windows-takes-the-executable-files-from-the-pin
  "scripts/tree-id.ps1 prints, for the files of a commit extracted on Windows, the tree id git
gives for the commit, when the pin's `executable` lines name the commit's executable files (#1469).
Without the lines the id is another one, because Windows does not record which files are
executable; a changed byte gives another id too; and a line naming a file that is not there fails."
  (if (not (uiop:os-windows-p))
      (skip "tree-id.ps1 is for the Windows offline build; tree-id.sh is tested above")
      (let* ((root (%fresh-tree))
             (repo (merge-pathnames "repo/" root))
             (out (merge-pathnames "out/" root))
             (pin (merge-pathnames "fixture.pin" root)))
        (flet ((octets (text) (sb-ext:string-to-octets text)))
          (%write-octets (merge-pathnames "src/a.lisp" repo) (octets (format nil "(a)~%")))
          (%write-octets (merge-pathnames "run.sh" repo) (octets (format nil "#!/bin/sh~%")))
          (%write-octets (merge-pathnames "crlf.txt" repo)
                         (octets (coerce '(#\l #\i #\n #\e #\Return #\Newline) 'string)))
          (%write-octets (merge-pathnames ".gitignore" repo) (octets (format nil "/ignored*~%")))
          (%write-octets (merge-pathnames "ignored.c" repo) (octets (format nil "int x;~%")))
          (%git-in repo "init" "--quiet")
          (%git-in repo "-c" "core.autocrlf=false" "add" "--all")
          (%git-in repo "-c" "core.autocrlf=false" "add" "--force" "ignored.c")
          (%git-in repo "update-index" "--chmod=+x" "run.sh")
          (%git-in repo "-c" "user.name=t" "-c" "user.email=t@t.invalid" "commit" "--quiet" "-m" "fixture")
          ;; The commit's files, written out by git as they are in it.
          (ensure-directories-exist out)
          (%git-in repo "-c" "core.autocrlf=false"
                   (format nil "--work-tree=~A" (string-right-trim "\\" (uiop:native-namestring out)))
                   "checkout" "HEAD" "--" ".")
          (%write-octets pin (octets (format nil "tree  whatever~%executable run.sh~%")))
          (let ((tree (%git-in repo "rev-parse" "HEAD^{tree}")))
            (is (string= tree (%windows-tree-id out pin)) "with the pin's executable line, the commit's tree")
            (is (string/= tree (%windows-tree-id out)) "control: without it, another tree")
            (%write-octets (merge-pathnames "src/a.lisp" out) (octets (format nil "(b)~%")))
            (is (string/= tree (%windows-tree-id out pin)) "control: one changed byte gives another tree")
            (%write-octets pin (octets (format nil "executable gone.sh~%")))
            (multiple-value-bind (id code) (%windows-tree-id out pin)
              (is (= 1 code) "an executable line naming no file fails: exit ~A, ~S" code id)))))))
