;;;; tree-natives.lisp --- carry the native libraries this tree builds beside a dumped image
;;;;
;;;; Loaded by path by scripts/build-desktop-app.lisp, and by the build script of a project
;;;; that `cons init' generated, which `cons bin' runs (#513). Both dump an image that may load
;;;; libuv or mbedTLS lazily (scripts/lazy-natives.lisp), and both must put the library beside
;;;; the dumped executable, where aion/uv and aion/tls look first, or the executable works on
;;;; the machine that built it, which has the tree's vendor/ copy, and nowhere else.
;;;;
;;;; This was part of build-desktop-app.lisp, which cannot be loaded by anything else because it
;;;; ends in a dump. Moved here unchanged, except that the directory written to (*BUNDLE*), the
;;;; tree's vendor/ directory (*VENDOR*) and the name messages start with (*LABEL*) are
;;;; variables, and that the tree root a carried source is read from is the parent of *VENDOR*
;;;; rather than build-desktop-app's *ROOT*. A failure still ends the process with exit code 3,
;;;; as it did there: both callers are scripts that would otherwise dump a broken image.
;;;;
;;;;   (ouranos-tree-natives:carry-tree-natives #p"bin/" :label "build-myapp")
;;;;
;;;; does the whole sequence for a caller that has nothing else to do between the steps.

(require :asdf)

(load (merge-pathnames "lazy-natives.lisp" (uiop:pathname-directory-pathname (or *load-truename* *load-pathname*))))
(load (merge-pathnames "human-path.lisp" (uiop:pathname-directory-pathname (or *load-truename* *load-pathname*))))
(load (merge-pathnames "bundle-sources.lisp" (uiop:pathname-directory-pathname (or *load-truename* *load-pathname*))))  ; a library that travels with its source (#429)
(load (merge-pathnames "fs.lisp" (uiop:pathname-directory-pathname (or *load-truename* *load-pathname*))))  ; aion/fs:link-p, for the carried list (#564)
(load (merge-pathnames "built-from.lisp" (uiop:pathname-directory-pathname (or *load-truename* *load-pathname*))))  ; the BUILT-FROM stamp (#1001)
(load (merge-pathnames "carry-natives.lisp" (uiop:pathname-directory-pathname (or *load-truename* *load-pathname*))))  ; ouranos-carry:stamp-install-name (#957)

(defpackage #:ouranos-tree-natives
  (:use #:cl)
  (:export #:*bundle* #:*vendor* #:*label*
           #:wake-lazy-natives #:verify-natives-will-be-carried #:carry-native-libraries
           #:release-lazy-natives #:lazy-native-sonames #:loaded-foreign-libraries
           #:carry-tree-natives #:vendored-library-p #:+carried-list-name+
           #:remove-previously-carried #:carried-list-refused))

(in-package #:ouranos-tree-natives)

(defvar *bundle* nil
  "The directory the dumped executable goes in, where the libraries are copied.")

(defvar *vendor*
  (merge-pathnames "vendor/" (uiop:pathname-parent-directory-pathname
                              (uiop:pathname-directory-pathname (or *load-truename* *load-pathname*))))
  "This tree's vendor/ directory: a library under it is one this tree built, and is carried.")

(defun vendored-library-p (truename)
  "Whether TRUENAME, a library's resolved path, is under this tree's vendor/ directory.

Both the check that a library will be carried and the copy ask this, so they cannot disagree.
They used to compare against different forms of *VENDOR*: the check against its truename, the
copy against it as written. Through a tree reached by a symbolic link or a junction those differ,
and the check passed a library that the copy then reported as a system library and left out
(#564)."
  (let ((vendor (or (ignore-errors (truename *vendor*)) *vendor*)))
    (and truename (uiop:subpathp truename vendor) t)))

(defvar *carried-list* nil
  "While CARRY-TREE-NATIVES runs, the carried list each file is appended to just before it is
copied; NIL otherwise, as in build-desktop-app.lisp, which writes into a new bundle and keeps no
list.")

(define-condition carried-list-refused (error)
  ((path :initarg :path :reader carried-list-refused-path))
  (:report (lambda (c s)
             (format s "~A is a link; the list of files an earlier build copied is not read or written through a link"
                     (uiop:native-namestring (carried-list-refused-path c))))))

(defun %check-carried-list (list-file)
  "Signal CARRIED-LIST-REFUSED when LIST-FILE is a link, dangling or not, before it is read or
written: reading through it could act on another directory's list, and writing through it would
write wherever it points (hub's review of #567)."
  (when (aion/fs:link-p list-file)
    (error 'carried-list-refused :path list-file)))

(defun %note-carried (path)
  "Append PATH, a file about to be copied into *BUNDLE*, to the carried list. Called BEFORE the
copy, so the list names every file this build has started to write, even when the copy fails
part-way (a full disk) or the process is killed during it, and even when the build stops later,
for example when a library's source is refused after the library was copied. The next build then
removes it. A listed file that was never written is :MISSING to that build and skipped (hub's
reviews of #567).

ONE CONSEQUENCE, accepted: a path is listed before its copy, so when the copy then fails without
writing anything (for example because libgit2's tarball is missing or does not match the pin), a
file that was already at that path stays listed and the next build deletes it. A copy that had
succeeded would have replaced that file anyway, so nothing is lost that the build would have
kept."
  (when *carried-list*
    (%check-carried-list *carried-list*)
    (with-open-file (out *carried-list* :direction :output :if-exists :append :if-does-not-exist :create)
      (write-line (uiop:unix-namestring (uiop:enough-pathname path (uiop:pathname-directory-pathname *carried-list*)))
                  out))))

(defparameter +carried-list-name+ ".carried-natives"
  "The file in the build directory that lists, one relative path per line, what the last
CARRY-TREE-NATIVES copied there, so the next one can remove it first (#564).")

(defun %build-command (build-script)
  "The command that builds the library BUILD-SCRIPT names, with the script's absolute path in
this tree. A path relative to the tree would be wrong when the build runs from an app's own
project, as `cons bin' does (review of #524). Quoted, so that it still works when pasted if
the path has a space in it."
  (format nil "sbcl --script \"~A\""
          (uiop:native-namestring
           (merge-pathnames (format nil "scripts/~A" build-script)
                            (uiop:pathname-parent-directory-pathname *vendor*)))))

(defvar *label* "build-desktop-app"
  "The name every message here starts with: the script that is running.")

(defvar *product* "the bundle"
  "What messages here call the thing being built: \"the bundle\" for build-desktop-app, and
\"the binary\" for the build script `cons bin' runs (CARRY-TREE-NATIVES).")

(defvar *carry-option-p* t
  "Whether the caller takes --carry PATH for a library the app loads from outside this tree.
build-desktop-app does. The build script `cons bin' runs reads no arguments, so a message
telling its user to pass one would be advice they cannot follow (review of #524).")

(defparameter *lazy-natives* ouranos-lazy-natives:*lazy-natives*
  "The tree's lazily loaded libraries, from scripts/lazy-natives.lisp, which says what each
entry holds and why the names are strings. Named as strings and resolved at run time: this
script must keep working for an app that loads none of them.")

(defun %fn (package name)
  (let* ((p (find-package package))
         (s (and p (find-symbol name p))))
    (and s (fboundp s) (fdefinition s))))

(defun %var (package name)
  "The value of PACKAGE:NAME, or NIL if the package, symbol or binding is absent."
  (let* ((p (find-package package))
         (sym (and p (find-symbol name p))))
    (and sym (boundp sym) (symbol-value sym))))

(defun wake-lazy-natives ()
  "Resolve every lazily-loaded native library, so the inventory below is real.

A FAILURE HERE IS FATAL, and it did not used to be (pre-publication issue 274). The old text said a library that
will not load \"means this build machine cannot carry it, and the report says so\" -- true,
and the wrong conclusion drawn from it. The IMAGE still needs the library: the package is
present, so something in this app loads aion/uv, so the running app WILL call into libuv and
signal on the user's machine. Dumping that bundle produces an artifact that works on every
developer box and fails on every user's -- ADR-0011's libev story verbatim, and the reason
pre-publication issue 274 exists.

THE DISTINCTION THE OLD CODE COULD NOT MAKE, and this one does: a waker whose PACKAGE IS
ABSENT is an app that does not use the library at all, and that is silence, not a warning. A
waker whose package IS present and whose library will not resolve is a bundle that must not
be built. Those are two different right answers and they shared a code path."
  (loop for (package loader nil nil nil build-script) in *lazy-natives*
        for fn = (%fn package loader)
        if fn
          do (handler-case (funcall fn)
               (error (e)
                 (let ((*standard-output* *error-output*))
                   (format t "~&~A: ~A:~A FAILED -- ~A~%~%" *label* package loader
                           (substitute #\Space #\Newline (princ-to-string e)))
                   (format t "This image LOADS ~A, so the app calls into that library at run~%" package)
                   (format t "time -- and ~A cannot carry what will not resolve here.~%" *product*)
                   (format t "Shipping it would produce an artifact that works on every build~%")
                   (format t "machine and fails on every user's (ADR-0011, #72, #78).~%~%")
                   (format t "Build the library first:  ~A~%" (%build-command build-script))
                   (finish-output))
                 (sb-ext:exit :code 3)))
        else
          do (format t "~&~A: ~A is not in this image -- nothing to wake.~%" *label*
                     package)))

(defun release-lazy-natives ()
  "Close what WAKE-LAZY-NATIVES opened, before the dump. SBCL records open shared objects and
reopens them at image startup; a handle left open here points at the BUILD machine's path,
which is precisely the path the shipped app does not have. So an unloader that fails stops
the build (OURANOS-LAZY-NATIVES:RELEASE-ALL says why it is no longer ignored)."
  (handler-case (ouranos-lazy-natives:release-all *lazy-natives*)
    (ouranos-lazy-natives:release-failed (e)
      (let ((*standard-output* *error-output*))
        (format t "~&~A: ~A~%~%" *label* e)
        (format t "The library may still be open, and an image dumped now would reopen this~%")
        (format t "machine's copy when it starts on the user's machine (ADR-0013). Not dumping.~%")
        (finish-output))
      (sb-ext:exit :code 3))))

(defun %resolved-library-path (path)
  "PATH as the file it actually names, or NIL when it cannot be shown to name one here.

Each module's path variable (aion/uv's *LIBUV-PATH*, aion/tls's *PATH*) holds the CANDIDATE
STRING the tree's own search order accepted, and a bare soname is one of those candidates --
the module hands it to the OS loader, which searches its own paths and never reports where it
landed. A bare name is therefore not a path to
resolve: TRUENAME merges it against the current directory and either errors (which is what
it did, taking the refusal below with it) or, worse, names a file that has nothing to do
with the library that got loaded."
  (and (or (find #\/ path) (find #\\ path))
       (ignore-errors (truename path))))

(defun lazy-native-sonames ()
  "((requested-path . (soname ...)) ...) for every lazy native this image loaded.

Read from each module's OWN exported list rather than restated here. A second copy of
`*library-names*' in this script would be a list to keep in sync with the one that decides
what the shipped app searches for -- and the copy that drifts is discovered by an app that
does not start, on a machine that is not ours (pre-publication issue 329)."
  (loop for (package loader nil path-var names-var) in *lazy-natives*
        for present = (and (find-package package) (%fn package loader))
        for path = (and present path-var (%var package path-var))
        for names = (and present names-var (%var package names-var))
        when (and path names) collect (cons path names)))

(defun verify-carried-name-is-asked-for (path carried-name)
  "Refuse a bundle that carries a library under a name nothing will look for.

OPTION C names the copy correctly; this is what makes it CHECKED rather than merely correct.
Without it the property holds because someone got it right, and the next person to touch the
naming has nothing telling them what it was for -- the failure is silent, ships, and only
shows up as an app that cannot start on a machine without its own copy."
  ;; Compare RESOLVED paths, not the values as they arrive. `path' reaches here as a
  ;; PATHNAME from CFFI and the module records its candidate as a STRING, so `equal' between
  ;; them is always false -- which made the first version of this guard match nothing and
  ;; pass everything. It looked like a working check and was inert; caught by running the
  ;; control that was supposed to trip it.
  (let* ((key (ignore-errors (truename path)))
         (expected (loop for (requested . names) in (lazy-native-sonames)
                         for r = (ignore-errors (truename requested))
                         when (and key r (equal key r)) return names)))
    (when (and expected (not (member carried-name expected :test #'string=)))
      (let ((*standard-output* *error-output*))
        (format t "~&~A: carried ~A under a name nothing will ask for.~%~%" *label* carried-name)
        (format t "  requested: ~A~%" (human-path:human-path path))
        (format t "  carried as: ~A~%" carried-name)
        (format t "  searched for: ~{~A~^, ~}~%~%" expected)
        (format t "The shipped app looks beside its own executable for those names. A file~%")
        (format t "under any other name is not found, the search falls through to the OS~%")
        (format t "loader, and ~A runs only on a machine that already has its own~%" *product*)
        (format t "copy -- which is every developer's and no user's (pre-publication issue 329, ADR-0011).~%"))
      (sb-ext:exit :code 3))))

(defparameter *stamped-builds*
  '(("build-libuv.lisp" . "libuv.pin"))
  "The build scripts that write a BUILT-FROM stamp, and the pin each builds from (#977, #1001).
A library one of them built is carried only when its stamp names that pin. SQLite has the same
rule in carry-natives.lisp, which carries it.")

(defun %stamp-refusal-for (resolved build-script)
  "NIL, or why the vendored library at RESOLVED, built by BUILD-SCRIPT, must not be carried: its
BUILT-FROM stamp is missing or names another release than the pin (#1001)."
  (let ((pin (cdr (assoc build-script *stamped-builds* :test #'string=))))
    (when pin
      ;; vendor/<pkg>/lib/<file> -> vendor/<pkg>/, as VENDOR-PACKAGE-DIRECTORY below does.
      (ouranos-built-from:stamp-refusal (uiop:pathname-parent-directory-pathname
                                         (uiop:pathname-directory-pathname resolved))
                                        (merge-pathnames pin (uiop:pathname-parent-directory-pathname *vendor*))
                                        (%build-command build-script)))))

(defun verify-natives-will-be-carried ()
  "Refuse to build a bundle whose lazily-loaded libraries will not travel with it.

A SEPARATE PASS FROM WAKE-LAZY-NATIVES, and the separation is the fix rather than tidiness.
Waking asks \"does this resolve on the build machine\". Shipping asks \"will the bundle carry
it\". Those are the same question only on a host with no system copy installed. Every Windows
machine is such a host. The Linux and macOS CI runners are not: both have a system libuv (review
of #524, run 36958189233). Treating the two questions as one is the hole that survived
pre-publication PR 310's three-direction check and shipped (pre-publication issue 325).

What it cost: with vendor/libuv absent and Homebrew's libuv present, the waker fell through
to the bare soname, the OS loader found Homebrew's copy, CARRY-NATIVE-LIBRARIES had no path
to copy, the build exited 0, and the bundle contained no libuv at all. That artifact
runs on the machine that built it and dies everywhere else -- the outcome WAKE-LAZY-NATIVES'
own refusal message describes.

THREE OUTCOMES, not two: carried (pass), resolved outside *VENDOR* (refuse here, naming the
path), unresolvable (refused earlier by the waker).

Only *LAZY-NATIVES* entries are subject, and that is what makes the check safe: libssl and
libcrypto are legitimate system dependencies that are never carried, and they are not lazy
natives, so they never reach this pass."
  (loop for (package loader nil path-var nil build-script) in *lazy-natives*
        for present = (and (find-package package) (%fn package loader))
        for path = (and present path-var (%var package path-var))
        for resolved = (and path (%resolved-library-path path))
        when present do
          (cond
            ((null path)
             ;; The waker ran without error but recorded nothing. Not a case we have seen;
             ;; refusing is the safe reading, since we cannot show the library will travel.
             (let ((*standard-output* *error-output*))
               (format t "~&~A: ~A woke but recorded no library path.~%" *label* package)
               (format t "Cannot show ~A will carry it, so refusing (pre-publication issue 325).~%" *product*))
             (sb-ext:exit :code 3))
            ((and (vendored-library-p resolved) (%stamp-refusal-for resolved build-script))
             ;; Built, but from another release than the pin, or from before the stamp: a
             ;; checkout that pulled a pin bump and did not rebuild (#977, #1001).
             (let ((*standard-output* *error-output*))
               (format t "~&~A: ~A will not be carried: ~A~%" *label* package
                       (%stamp-refusal-for resolved build-script)))
             (sb-ext:exit :code 3))
            ((vendored-library-p resolved)
             (format t "~&  will carry  ~A  <- ~A~%" package (human-path:human-path path)))
            (t
             (let ((*standard-output* *error-output*))
               (format t "~&~A: ~A resolved to a SYSTEM library.~%~%" *label* package)
               (format t "  ~A~%~%" (human-path:human-path path))
               (if resolved
                   (format t "That path is outside vendor/, so CARRY-NATIVE-LIBRARIES will not copy it.~%")
                   (format t "That is a bare soname: the OS loader found a copy of its own and never~%said where, so CARRY-NATIVE-LIBRARIES has no path to copy.~%"))
               (format t "~%~@(~A~) would ship without the library and run only on machines~%" *product*)
               (format t "that happen to have their own copy. It works on this build machine~%")
               (format t "and fails on every user's (ADR-0011, #72, #78).~%~%")
               (format t "Build the vendored library first:~%")
               (format t "  ~A~%" (%build-command build-script))
               (format t "~%Then rebuild. The tree's search prefers vendor/ over the system copy,~%")
               (format t "so no other change is needed.~%"))
             (sb-ext:exit :code 3)))))

(defun loaded-foreign-libraries ()
  "((name . pathname-or-soname) ...) for every foreign library CFFI currently has open, or
NIL if this app pulled in no FFI at all."
  (let ((list-libs (%fn "CFFI" "LIST-FOREIGN-LIBRARIES"))
        (lib-path  (%fn "CFFI" "FOREIGN-LIBRARY-PATHNAME"))
        (lib-name  (%fn "CFFI" "FOREIGN-LIBRARY-NAME")))
    (when (and list-libs lib-path lib-name)
      (loop for lib in (funcall list-libs :loaded-only t)
            collect (cons (funcall lib-name lib) (funcall lib-path lib))))))

(defun vendor-package-directory (library-path)
  "vendor/<pkg>/lib/<file> -> vendor/<pkg>/ -- the vendored package a carried library came from."
  (uiop:pathname-parent-directory-pathname
   (uiop:pathname-directory-pathname library-path)))

(defun vendor-package-name (library-path)
  (car (last (pathname-directory (vendor-package-directory library-path)))))

(defun license-files (library-path)
  "The license texts shipped with that package. We carry the code, so we carry the license.

LICENSE* and COPYING*, in the package's directory, beside the library in its lib/, or in its
unpacked source under src/. COPYING because that is what libgit2 calls its licence, which
build-libgit2.lisp copies into lib/ (#429). One file per name: the same licence in lib/ and in
src/ is carried once.

And every file in the package's licenses/ directory: pdfium's archive keeps there the licences of
the libraries built into it (freetype, zlib, libjpeg-turbo and others), which travel with the
binary that contains them (#997)."
  (let ((pkg (vendor-package-directory library-path))
        (found '()))
    (dolist (dir '("" "lib/" "src/*/"))
      (dolist (pattern '("LICENSE*" "COPYING*"))
        (dolist (file (directory (merge-pathnames (concatenate 'string dir pattern) pkg)))
          (unless (find (file-namestring file) found :key #'file-namestring :test #'string=)
            (push file found)))))
    (dolist (file (directory (merge-pathnames "licenses/*.*" pkg)))
      (unless (find (file-namestring file) found :key #'file-namestring :test #'string=)
        (push file found)))
    (nreverse found)))

(defun %stamp (file source)
  "OURANOS-CARRY:STAMP-INSTALL-NAME on FILE, a library just copied into the bundle from SOURCE
(#957, #1130). Ends
the process with exit code 3, naming the problem, when it cannot be done: a bundle whose library
is invalidly signed would not load it on arm64."
  (handler-case (ouranos-carry:stamp-install-name file :source source)
    (ouranos-carry:carry-refused (e)
      (format *error-output* "~&~A: ~A~%" *label* e)
      (sb-ext:exit :code 3))))

(defun carry-native-libraries (&key (already-carried 0))
  "Copy every vendored native library the image has open into the bundle, and report the rest.

ALREADY-CARRIED is the number of this tree's libraries an earlier step carried. The summary
line counts them too: build-desktop-app.lisp carries the tree's SQLite through
carry-natives.lisp before this runs, and closes it, so this walk does not see it (#899, #912).

Assumes WAKE-LAZY-NATIVES and VERIFY-NATIVES-WILL-BE-CARRIED have already run -- see the
build sequence below. It used to wake them itself, which is how the shipping check came to
be missing from a step named for waking."
  (let ((libraries (loaded-foreign-libraries))
        (carried already-carried))
    (if (null libraries)
        (format t "~&~A: no other foreign libraries are open -- none of this tree's to carry.~%" *label*)
        (dolist (lib libraries)
          (destructuring-bind (name . path) lib
            (let ((truename (and path (probe-file path))))
              (cond
                ((vendored-library-p truename)
                 ;; NAME FROM `path', NOT `truename' (pre-publication issue 329). PATH is what the tree's own
                 ;; search order accepted -- the name the consumer will ask for. TRUENAME is
                 ;; where the bytes live, which on a conventional install is a versioned file
                 ;; behind a soname symlink: libuv.1.dylib -> libuv.1.0.0.dylib. Naming from
                 ;; the resolved end lands the bytes under `libuv.1.0.0.dylib', a name
                 ;; aion/uv's beside-the-image search never asks for, and the shipped app
                 ;; falls through to whatever the user's machine happens to have.
                 ;;
                 ;; This makes both carry functions name from the same end, which is what
                 ;; dissolves the disagreement rather than documenting it:
                 ;; CARRY-RUNTIME-LINKED-LIBRARIES already names from the symlink because the
                 ;; load command does, and its docstring stops being an exception.
                 (let ((dst (merge-pathnames (file-namestring path) *bundle*)))
                   (%note-carried dst)
                   (uiop:copy-file truename dst)
                   (unless (uiop:os-windows-p)
                     (ignore-errors (uiop:run-program (list "chmod" "+x" (namestring dst))
                                                      :ignore-error-status t)))
                   (verify-carried-name-is-asked-for path (file-namestring dst))
                   (incf carried)
                   ;; NAME is CFFI's synthetic symbol for a library loaded by path
                   ;; (LIBUV.SO.1-459) -- true and useless. Report the files.
                   (format t "~&  carry     ~A  <- ~A~%" (file-namestring dst) (human-path:human-path truename))
                   (%stamp dst truename)
                   (dolist (license (license-files truename))
                     (let ((dst (merge-pathnames
                                 (format nil "LICENSES/~A-~A"
                                         (vendor-package-name truename)
                                         (file-namestring license))
                                 *bundle*)))
                       (ensure-directories-exist dst)
                       (%note-carried dst)
                       (uiop:copy-file license dst)
                       (format t "~&            + LICENSES/~A~%" (file-namestring dst))))
                   ;; A library whose licence is not permissive travels with its source
                   ;; (ADR-0013's amendments of 2026-10-01 and 2026-10-04, #429, #524).
                   (let ((entry (ouranos-bundle-sources:source-for-package
                                 (vendor-package-name truename))))
                     (when entry
                       (handler-case
                           (let ((root (uiop:pathname-parent-directory-pathname *vendor*)))
                             (%note-carried (ouranos-bundle-sources:source-destination entry root *bundle*))
                             (let ((copy (ouranos-bundle-sources:carry-source entry root *bundle*)))
                               (format t "~&            + SOURCES/~A~%" (file-namestring copy))))
                         (ouranos-bundle-sources:source-refused (e)
                           (format *error-output* "~&~A: ~A~%~%The build would carry ~A into ~A without its source, which its licence requires (ADR-0013). Not building it.~%"
                                   *label* e (getf entry :package) (uiop:native-namestring *bundle*))
                           (sb-ext:exit :code 3)))))))
                (truename
                 (if *carry-option-p*
                     (format t "~&  system    ~A (~A) -- not carried; if the app ships it, pass --carry with that path~%" name (human-path:human-path truename))
                     (format t "~&  system    ~A (~A) -- not carried; the machine the binary runs on needs its own copy~%" name (human-path:human-path truename))))
                (t
                 (format t "~&  system    ~A -- resolved by the OS loader, not carried~%"
                         name)))))))
    (format t "~&~A: ~D of this tree's native librar~:@P carried into ~A.~%" *label* carried *product*)
    (release-lazy-natives)))

(defun %carried-list-entry (line bundle)
  "What to do with LINE of BUNDLE's carried list. Returns (values ACTION PATH REASON):
- :BLANK for an empty line;
- :REFUSE, with REASON, for a line that is not a relative path inside BUNDLE: absolute, with a
  drive letter or a backslash, or with a .. component;
- :REFUSE, with PATH and REASON, when a directory on the way to PATH inside BUNDLE is a link
  (a symbolic link, or a Windows junction or other reparse point), when PATH itself is a link,
  or when PATH is a directory;
- :MISSING, with PATH, when there is nothing at PATH;
- :DELETE, with PATH, otherwise: a file inside BUNDLE, reached without passing through a link.

The list is a plain file in a directory the app owns, so anyone can edit it. Following a link,
or deleting a directory, could remove something outside BUNDLE, and a line that would do that
is refused rather than acted on (#564). Links are found with aion/fs:link-p, because SBCL's
TRUENAME does not resolve a Windows junction."
  (let ((text (string-trim '(#\Space #\Tab #\Return) line)))
    (cond
      ((zerop (length text)) (values :blank nil nil))
      ((or (find #\\ text) (char= (char text 0) #\/) (find #\: text))
       (values :refuse nil "not a relative path with /"))
      ((member ".." (uiop:split-string text :separator "/") :test #'string=)
       (values :refuse nil "it contains .."))
      (t
       (let* ((path (merge-pathnames (uiop:parse-unix-namestring text) bundle))
              (dir bundle))
         (unless (uiop:subpathp path bundle)
           (return-from %carried-list-entry (values :refuse path "not inside the directory")))
         (dolist (component (rest (pathname-directory (uiop:enough-pathname path bundle))))
           (setf dir (merge-pathnames (make-pathname :directory (list :relative component)) dir))
           (when (aion/fs:link-p dir)
             (return-from %carried-list-entry
               (values :refuse path (format nil "~A is a link" (uiop:native-namestring dir))))))
         (cond ((aion/fs:link-p path) (values :refuse path "it is a link"))
               ((uiop:directory-exists-p (uiop:ensure-directory-pathname path))
                (values :refuse path "it is a directory"))
               ((probe-file path) (values :delete path nil))
               (t (values :missing path nil))))))))

(defun %absolute-directory (directory)
  "DIRECTORY as an absolute directory pathname. A relative one, such as the \"bin/\" the template
scripts pass, is taken against the process's current directory, which is where the copies into
it land."
  (uiop:ensure-directory-pathname
   (uiop:ensure-absolute-pathname (uiop:ensure-directory-pathname directory) (uiop:getcwd))))

(defun remove-previously-carried (bundle)
  "Delete the files the last CARRY-TREE-NATIVES copied into BUNDLE, as its carried list names
them, and the list. A library the app no longer loads, and its licence and source, would
otherwise stay in BUNDLE and be shipped with it, because the docs say to ship bin/ as a whole
(#564). Files the list does not name, such as anything else an app keeps there, are left.
Returns the files deleted. A line that is refused (%CARRIED-LIST-ENTRY says which) is reported
and left; a file that is missing is skipped. A file that cannot be deleted, for example a library
a running copy of the binary has open, ends the process with exit code 3 and says which. A list
that is itself a link signals CARRIED-LIST-REFUSED before it is read.

A LIMIT: a line is checked for links (%CARRIED-LIST-ENTRY) and then deleted, in two steps. A
process that replaced a directory in BUNDLE with a link between those steps could redirect the
delete. That needs something else writing to BUNDLE while the build runs, which a build does not
guard against."
  (let* ((bundle (%absolute-directory bundle))
         (list-file (merge-pathnames +carried-list-name+ bundle))
         (deleted '()))
    (%check-carried-list list-file)
    (when (probe-file list-file)
      (dolist (line (uiop:read-file-lines list-file))
        (multiple-value-bind (action path reason) (%carried-list-entry line bundle)
          (case action
            (:refuse
             (format t "~&~A: not removing ~S from ~A: ~A.~%"
                     *label* (string-trim '(#\Space #\Tab #\Return) line) +carried-list-name+ reason))
            (:delete
             (handler-case (progn (delete-file path) (push path deleted))
               (file-error (e)
                 (let ((*standard-output* *error-output*))
                   (format t "~&~A: could not remove ~A, which an earlier build copied there: ~A~%"
                           *label* (uiop:native-namestring path) e)
                   (format t "If a copy of the binary is running, stop it and build again.~%"))
                 (sb-ext:exit :code 3)))))))
      (delete-file list-file))
    (nreverse deleted)))

(defun carry-tree-natives (bundle &key (label *label*))
  "Wake, check and carry this tree's lazily loaded libraries into BUNDLE, then close them, and
set aion/platform:*search-source-tree* to NIL when aion/platform is loaded, so the dumped image
looks for them beside itself and not in the tree it was built from (#499). Ends the process with
exit code 3, naming the problem, if the image loads one that cannot be carried. Call it last
before the dump.

First it removes what the previous call copied into BUNDLE, as listed in BUNDLE's carried list
(+CARRIED-LIST-NAME+), and then appends each file to a new list just before it copies it, so the
list names every file this call started to put in BUNDLE even if it stops part-way (#564). A carried list that is a
link ends the process with exit code 3, naming it."
  (let ((*bundle* (%absolute-directory bundle))
        (*label* label)
        (*product* "the binary")
        (*carry-option-p* nil)
        (*carried-list* nil))
    (ensure-directories-exist *bundle*)
    (handler-case
        (let ((removed (remove-previously-carried *bundle*)))
          (when removed
            (format t "~&~A: removed ~D file~:P an earlier build copied into ~A.~%"
                    *label* (length removed) (uiop:native-namestring *bundle*))))
      (carried-list-refused (e)
        (format *error-output* "~&~A: ~A. Remove it and build again.~%" *label* e)
        (sb-ext:exit :code 3)))
    ;; Each file is appended to the list just before it is copied (%NOTE-CARRIED), so a build
    ;; that stops part-way still names everything it started to put in BUNDLE.
    (setf *carried-list* (merge-pathnames +carried-list-name+ *bundle*))
    (wake-lazy-natives)
    (verify-natives-will-be-carried)
    (handler-case (carry-native-libraries)
      (carried-list-refused (e)
        (format *error-output* "~&~A: ~A. Remove it and build again.~%" *label* e)
        (sb-ext:exit :code 3))))
  (let ((search (and (find-package "AION/PLATFORM")
                     (find-symbol "*SEARCH-SOURCE-TREE*" "AION/PLATFORM"))))
    (when search (setf (symbol-value search) nil))))
