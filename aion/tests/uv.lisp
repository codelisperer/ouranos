;;;; uv.lisp --- tests for aion/uv.
;;;;
;;;; These need a real libuv, so they exercise the actual foreign boundary rather than a
;;;; mock -- which is the point. The failure modes worth catching here (a wrong struct
;;;; offset, a request freed twice, a callback that never fires) are exactly the ones a
;;;; mock cannot have. Build the library first:
;;;;
;;;;     sbcl --script scripts/build-libuv.lisp
;;;;
;;;; Run: (asdf:test-system :aion/uv)

(defpackage #:aion/uv/tests
  (:use #:cl #:fiveam)
  (:local-nicknames (#:uv #:aion/uv)
                    (#:types #:aion/uv/types))
  (:export #:run-tests #:uv))

(in-package #:aion/uv/tests)

(def-suite uv :description "aion/uv: bindings, sync + async fs, timers, watching.")
(in-suite uv)

(defun run-tests ()
  (let ((results (run 'uv)))
    (explain! results)
    (results-status results)))

;;; --- a scratch directory per run ---------------------------------------------

(defvar *scratch* nil)

(defun scratch (name)
  (concatenate 'string *scratch* name))

(defun call-with-scratch (thunk)
  ;; Each call gets a folder of its own. With the time alone, tests run in the same second
  ;; shared one folder, and macOS reported files an earlier test had made there to a later
  ;; test's watch (the macOS leg of run 41390308646).
  (let ((*scratch* (format nil "/tmp/aion-uv-tests-~D-~D/" (get-universal-time)
                           (random 1000000000 (make-random-state t)))))
    (uv:make-directory *scratch* :parents t)
    (unwind-protect (funcall thunk)
      (ignore-errors
       (dolist (entry (uv:list-directory *scratch*))
         (when (eq (cdr entry) :file)
           (ignore-errors (uv:delete-file* (scratch (car entry))))))
       (uv:delete-directory *scratch*)))))

(defmacro with-scratch (&body body)
  `(call-with-scratch (lambda () ,@body)))

;;; --- the library itself --------------------------------------------------------

(test library-loads
  (is (stringp (uv:version)))
  (is (stringp (uv:library-path))))

(test a-bundled-copy-outranks-the-source-tree
  ;; ADR-0013: a shipped bundle carries its own libuv BESIDE the executable, and the search
  ;; order is the contract. If the vendored dev-tree path could win, a bundle would prefer a
  ;; library that is not on the user's machine at all -- and nothing here would notice,
  ;; because a developer's box has both.
  (let* ((candidates (aion/uv/ffi::%candidates))
         (beside     (aion/uv/ffi::%beside-image-candidates))
         (vendored   (aion/uv/ffi::%vendored-candidates)))
    (is-true beside "the running image's own directory must always resolve")
    (let ((at-beside   (position (first beside) candidates :test #'string=))
          (at-vendored (when vendored
                         (position (first vendored) candidates :test #'string=))))
      (is-true at-beside)
      (when at-vendored
        (is (< at-beside at-vendored))))
    ;; The bare soname stays last: only after every path-shaped candidate has missed do we
    ;; hand the question to the OS loader.
    (is (string= (first (last aion/uv/ffi::*library-names*))
                 (first (last candidates))))))

(defmacro %with-env-unset ((name) &body body)
  "Run BODY with the environment variable NAME empty, and put it back afterwards."
  (let ((saved (gensym "SAVED")))
    `(let ((,saved (uiop:getenv ,name)))
       (unwind-protect (progn (setf (uiop:getenv ,name) "") ,@body)
         (setf (uiop:getenv ,name) (or ,saved ""))))))

(test a-bundle-does-not-search-the-source-tree
  "#472: a desktop app's image has AION/PLATFORM:*SEARCH-SOURCE-TREE* NIL, so libuv's search
leaves out vendor/libuv, which exists only where the app was built. Everything else does search
it: bin/cons and the dumped tools need the tree's copy."
  (let ((vendored (aion/uv/ffi::%vendored-candidates)))
    (if (null vendored)
        (skip "aion's source directory is unknown here, so there is no vendored path to leave out")
        (progn
          (let ((aion/platform:*search-source-tree* t))
            (is (find (first vendored) (aion/uv/ffi::%candidates) :test #'string=)
                "control: by default the source tree is searched"))
          (let ((aion/platform:*search-source-tree* nil))
            (is (null (intersection vendored (aion/uv/ffi::%candidates) :test #'string=))
                "in a bundle it is not: ~S" (aion/uv/ffi::%candidates)))))))

(test a-bundle-without-its-libuv-does-not-load-the-source-trees
  "#472: with the copy beside the image missing and a vendor/libuv copy present, a bundle's image
fails to load libuv, or loads one that is not the tree's, where any other image loads the tree's.
On the CI runner that built the bundle, the tree's copy is what kept the desktop-release check
from seeing a bundle without its libuv fail."
  (let ((vendored (remove-if-not #'probe-file (aion/uv/ffi::%vendored-candidates))))
    (if (null vendored)
        (skip "no built libuv in vendor/ here, so nothing to leave out")
        (%with-env-unset ("AION_UV_LIBRARY")
          (unwind-protect
               (flet ((attempt ()
                        (aion/uv/ffi:unload-libuv)
                        (handler-case (aion/uv/ffi:load-libuv :force t)
                          (aion/uv/ffi:libuv-not-found () :not-found))))
                 (let ((bundle (let ((aion/platform:*search-source-tree* nil)) (attempt)))
                       (other (let ((aion/platform:*search-source-tree* t)) (attempt))))
                   (is (or (eq bundle :not-found)
                           (not (find bundle vendored :test #'string=)))
                       "a bundle's image must not load the source tree's libuv: ~S" bundle)
                   (is (find other vendored :test #'string=)
                       "control: any other image loads the vendored copy: ~S" other)))
            ;; Back to the library the rest of the suite uses.
            (aion/uv/ffi:unload-libuv)
            (aion/uv/ffi:load-libuv :force t))))))

(test unload-releases-the-shared-object
  ;; The bundler closes libuv before dumping (ADR-0013), and this is what "closed" has to
  ;; mean: SBCL must no longer be holding the handle. It records every open shared object
  ;; and REOPENS them at image startup, so one left behind here becomes a shipped binary
  ;; that dies before main with the BUILD machine's path in the error. That shipped once,
  ;; from a close that failed silently -- the check is cheap and the failure is not.
  (let ((path (uv:library-path)))
    (aion/uv/ffi:unload-libuv)
    (is-false (aion/uv/ffi:libuv-loaded-p))
    (is-false (find path sb-sys:*shared-objects*
                    :key #'sb-alien::shared-object-namestring :test #'equal))
    ;; ...and it must come back, or the app would only ever work once.
    (is (stringp (uv:version)))
    (is-true (aion/uv/ffi:libuv-loaded-p))))

(test abi-matches-our-assumptions
  ;; The hardcoded enum constants are checked against libuv's own type names. If this
  ;; fails, handles are being allocated at the wrong size and nothing else is trustworthy.
  (is-true (aion/uv/ffi:verify-abi)))

(test a-failed-abi-check-is-not-forgotten-by-the-next-ensure-available
  "#940: LOAD-LIBUV marks libuv loaded before VERIFY-ABI runs. ENSURE-AVAILABLE used to check
the ABI only while libuv was not loaded, so after one failed check every later call returned T and
the binding was used against a libuv it does not match. Here the check is made to fail by adding
one wrong expectation to +HANDLE-TYPE-CHECKS+, with libuv loaded: both calls must signal. Control:
with the real expectations back, ENSURE-AVAILABLE returns T and libuv counts as verified."
  (uv:ensure-available)
  (is-true (aion/uv/ffi:abi-verified-p))
  (unwind-protect
       (let ((aion/uv/ffi::+handle-type-checks+
               (cons (cons aion/uv/ffi::+uv-timer+ "not-a-handle-type")
                     aion/uv/ffi::+handle-type-checks+)))
         ;; A failed check from an earlier call, as LOAD-LIBUV and a failed VERIFY-ABI leave it:
         ;; loaded, and not verified.
         (signals aion/uv/ffi:libuv-abi-mismatch (aion/uv/ffi:verify-abi))
         (is-true (aion/uv/ffi:libuv-loaded-p))
         (is-false (aion/uv/ffi:abi-verified-p))
         (signals aion/uv/ffi:libuv-abi-mismatch (uv:ensure-available))
         (signals aion/uv/ffi:libuv-abi-mismatch (uv:ensure-available)))
    ;; Verified again against the real expectations, so the tests after this one run as before.
    (uv:ensure-available))
  (is-true (aion/uv/ffi:abi-verified-p)))

;;; --- the typed core (pure Coalton, no libuv involved) ---------------------------

(test decode-file-events
  (is (equal '("rename") (types:file-event-strings 1)))
  (is (equal '("change") (types:file-event-strings 2)))
  ;; The bitmask can carry both at once -- the case a plain enum would have to fudge.
  (is (equal '("rename" "change") (types:file-event-strings 3)))
  (is (equal '() (types:file-event-strings 0))))

;;; These call the Coalton core directly from CL -- no `coalton` escape, because the
;;; typed layer exposes monomorphic String -> String / String -> Boolean wrappers for
;;; exactly this. That is the pure-CL face working as intended.

(test classify-error-by-name
  (is (string= "not-found" (types:classify-error-name "ENOENT")))
  (is (string= "permission-denied" (types:classify-error-name "EACCES")))
  (is (string= "permission-denied" (types:classify-error-name "EPERM")))
  ;; An unrecognised name is carried through rather than collapsed to "unknown".
  (is (string= "EWEIRD" (types:classify-error-name "EWEIRD"))))

(test only-transient-errors-are-recoverable
  (is-true (types:error-name-recoverable? "EINTR"))
  (is-true (types:error-name-recoverable? "EAGAIN"))
  ;; A missing file does not become present because you asked twice.
  (is-false (types:error-name-recoverable? "ENOENT"))
  (is-false (types:error-name-recoverable? "EACCES")))

;;; --- synchronous filesystem ------------------------------------------------------

(test write-then-read-round-trips
  (with-scratch
    (let ((path (scratch "hello.txt")))
      (is (= 11 (uv:write-file path "hello libuv")))
      (is (string= "hello libuv" (uv:read-file path :as :string)))
      (is (= 11 (length (uv:read-file path)))))))

(test read-returns-octets-by-default
  (with-scratch
    (let ((path (scratch "octets.bin")))
      (uv:write-file path "abc")
      (let ((data (uv:read-file path)))
        (is (typep data '(vector (unsigned-byte 8))))
        (is (equalp #(97 98 99) data))))))

(test append-does-not-truncate
  (with-scratch
    (let ((path (scratch "log.txt")))
      (uv:write-file path "one")
      (uv:write-file path "two" :if-exists :append)
      (is (string= "onetwo" (uv:read-file path :as :string))))))

(test write-if-exists-error-refuses
  (with-scratch
    (let ((path (scratch "once.txt")))
      (uv:write-file path "first")
      (signals uv:file-exists (uv:write-file path "second" :if-exists :error)))))

(test large-file-round-trips
  ;; Bigger than a single read is guaranteed to return, so this exercises the
  ;; short-read loop rather than the happy path.
  (with-scratch
    (let ((path (scratch "big.bin"))
          (data (make-array 300000 :element-type '(unsigned-byte 8))))
      (dotimes (i (length data))
        (setf (aref data i) (mod i 251)))
      (uv:write-file path data)
      (is (equalp data (uv:read-file path))))))

(test unicode-round-trips
  (with-scratch
    (let ((path (scratch "unicode.txt"))
          (text "naïve café — ∑ 日本語"))
      (uv:write-file path text)
      (is (string= text (uv:read-file path :as :string))))))

(test empty-file-round-trips
  (with-scratch
    (let ((path (scratch "empty.txt")))
      (is (= 0 (uv:write-file path "")))
      (is (string= "" (uv:read-file path :as :string)))
      (is (= 0 (uv:file-info-size (uv:file-info path)))))))

(test file-info-reports-size-and-kind
  (with-scratch
    (let ((path (scratch "stat.txt")))
      (uv:write-file path "12345")
      (let ((info (uv:file-info path)))
        (is (= 5 (uv:file-info-size info)))
        (is (eq :file (uv:file-info-kind info)))
        (is (plusp (uv:file-info-mtime info))))
      (is (eq :directory (uv:file-info-kind (uv:file-info *scratch*)))))))

(test file-info-carries-st-flags-from-libuv
  "FILE-INFO-FLAGS is st_flags as libuv returns it (#996, step 4). A uv_stat_t with st_flags set
to SF_DATALESS and a user flag is converted by the same function a stat uses, so dropping the
field fails here on every OS (Copilot's review of #1515). On macOS a real file made hidden with
chflags, which any user can do, carries UF_HIDDEN (#x8000) through a real stat; elsewhere a real
file's flags are 0, since libuv does not fill the field in."
  (cffi:with-foreign-object (statbuf '(:struct aion/uv/ffi::uv-stat-t))
    (dotimes (i (cffi:foreign-type-size '(:struct aion/uv/ffi::uv-stat-t)))
      (setf (cffi:mem-aref statbuf :uint8 i) 0))
    (setf (cffi:foreign-slot-value statbuf '(:struct aion/uv/ffi::uv-stat-t) 'aion/uv/ffi::st-flags)
          #x40008000)
    (is (= #x40008000 (uv:file-info-flags (aion/uv::statbuf->file-info statbuf)))))
  (with-scratch
    (let ((path (scratch "flags.txt")))
      (uv:write-file path "f")
      (cond ((uiop:os-macosx-p)
             (uiop:run-program (list "chflags" "hidden" (uiop:native-namestring path)))
             (is (logtest #x8000 (uv:file-info-flags (uv:file-info path)))
                 "UF_HIDDEN: ~X" (uv:file-info-flags (uv:file-info path))))
            (t (is (= 0 (uv:file-info-flags (uv:file-info path)))))))))

(test missing-file-signals-file-not-found
  (signals uv:file-not-found (uv:read-file "/definitely/not/here"))
  (handler-case (uv:read-file "/definitely/not/here")
    (uv:uv-error (e)
      ;; The name is portable; the numeric code is not, so callers should branch on
      ;; the condition class or the name.
      (is (string= "ENOENT" (uv:uv-error-name e)))
      (is (minusp (uv:uv-error-code e)))
      (is (eq :read-file (uv:uv-error-operation e))))))

(test directories-and-listing
  (with-scratch
    (uv:make-directory (scratch "sub/deep") :parents t)
    (uv:write-file (scratch "a.txt") "a")
    (let ((entries (uv:list-directory *scratch*)))
      (is (member "a.txt" entries :key #'car :test #'string=))
      (is (eq :file (cdr (assoc "a.txt" entries :test #'string=))))
      (is (eq :directory (cdr (assoc "sub" entries :test #'string=)))))
    ;; Cleanup of the nested directories this test made.
    (uv:delete-file* (scratch "a.txt"))
    (uv:delete-directory (scratch "sub/deep"))
    (uv:delete-directory (scratch "sub"))))

(test make-directory-with-parents-is-idempotent
  (with-scratch
    (uv:make-directory (scratch "x/y") :parents t)
    (finishes (uv:make-directory (scratch "x/y") :parents t))
    (uv:delete-directory (scratch "x/y"))
    (uv:delete-directory (scratch "x"))))

(test rename-moves-the-file
  (with-scratch
    (uv:write-file (scratch "from.txt") "content")
    (uv:rename-path (scratch "from.txt") (scratch "to.txt"))
    (is (string= "content" (uv:read-file (scratch "to.txt") :as :string)))
    (signals uv:file-not-found (uv:read-file (scratch "from.txt")))))

;;; --- names that a Lisp namestring would change (#1093) ----------------------------
;;;
;;; Every entry point used to pass PATH through CL:NAMESTRING. For a string that parses it as a
;;; Lisp namestring, and on Linux and macOS a backslash there is an escape, so a file named
;;; a\b.txt was looked up as ab.txt. These tests make names that a namestring would change, and
;;; check each one through CL as well, so a reader other than aion/uv agrees on the name.

(defun %bs (&rest parts)
  "PARTS joined with a backslash: written this way so the test source has no escapes to misread."
  (format nil (concatenate 'string "~{~A~^" (string #\\) "~}") parts))

(defun %cl-sees-p (native)
  "Whether CL, given NATIVE as an operating-system name, finds a file there."
  (probe-file (uiop:parse-native-namestring native)))

(test native-path-passes-a-string-through-and-converts-a-pathname
  (let ((with-backslash (%bs "dir" "a.txt")))
    (is (eq with-backslash (uv:native-path with-backslash))
        "a string is returned as it is, not reparsed"))
  (is (string= "a*b?[1].txt" (uv:native-path "a*b?[1].txt")))
  (let ((p (uiop:parse-native-namestring
            (concatenate 'string (uiop:native-namestring (uiop:temporary-directory)) "x.txt"))))
    (is (string= (uiop:native-namestring p) (uv:native-path p)))))

(defun %round-trip (from to)
  "Create FROM in the scratch folder, then stat, list, rename to TO, read and delete it, through
aion/uv, checking with CL at each step that the file has the name given."
  (let ((a (scratch from)) (b (scratch to)))
    (unwind-protect
         (progn
           (is (= 4 (uv:write-file a "kept")) "write ~S" from)
           (is-true (%cl-sees-p a) "CL finds ~S" from)
           (is (= 4 (uv:file-info-size (uv:file-info a))) "stat ~S" from)
           (is (member from (mapcar #'car (uv:list-directory *scratch*)) :test #'string=)
               "listed as ~S: ~S" from (uv:list-directory *scratch*))
           (uv:rename-path a b)
           (is-false (%cl-sees-p a) "~S is gone after the rename" from)
           (is-true (%cl-sees-p b) "CL finds ~S" to)
           (is (string= "kept" (uv:read-file b :as :string)) "read ~S" to)
           (uv:with-loop (l)
             (let ((future (uv:read-file-async l b)))
               (uv:run l :mode :default)
               (is (string= "kept" (sb-ext:octets-to-string (uv:await future :timeout 10)))
                   "read ~S asynchronously" to)))
           (uv:delete-file* b)
           (is-false (%cl-sees-p b) "~S deleted" to))
      (ignore-errors (uv:delete-file* a))
      (ignore-errors (uv:delete-file* b)))))

#-win32
(test a-backslash-in-a-name-round-trips
  "On Linux and macOS a backslash is an ordinary character in a name. Before #1093 every one of
these calls used the name without it."
  (with-scratch (%round-trip (%bs "draft" "one.txt") (%bs "final" "two.txt"))))

#-win32
(test star-and-question-mark-in-a-name-round-trip
  "Windows does not allow * or ? in a name."
  (with-scratch (%round-trip "a*b?.txt" "c?d*.txt")))

(test brackets-in-a-name-round-trip
  (with-scratch (%round-trip "a[1].txt" "b[2].txt")))

#+win32
(test a-backslash-is-a-separator-on-windows
  "On Windows a string reaches libuv as written, so a backslash is a separator there, including
for MAKE-DIRECTORY with :PARENTS, which splits on both."
  (with-scratch
    (let ((deep (scratch (%bs "p" "q" "r"))))
      (uv:make-directory deep :parents t)
      (is (eq :directory (uv:file-info-kind (uv:file-info deep))))
      (uv:write-file (concatenate 'string deep (string #\\) "f.txt") "kept")
      (is (string= "kept" (uv:read-file (scratch "p/q/r/f.txt") :as :string)))
      (uv:delete-file* (scratch "p/q/r/f.txt"))
      (uv:delete-directory deep)
      (uv:delete-directory (scratch "p/q"))
      (uv:delete-directory (scratch "p")))))

(test a-pathname-is-converted-to-its-native-name
  (with-scratch
    (let ((p (uiop:parse-native-namestring (scratch "as-pathname.txt"))))
      (uv:write-file p "kept")
      (is (string= "kept" (uv:read-file (scratch "as-pathname.txt") :as :string)))
      (is (= 4 (uv:file-info-size (uv:file-info p))))
      (uv:delete-file* p)
      (is-false (probe-file p)))))

(test watching-a-folder-named-with-a-trailing-separator-reports-plain-names
  "A directory pathname's native name ends in a separator, a backslash on Windows, and libuv on
Windows then reported each name with a backslash in front of it (#1093). The folder is watched by
its directory pathname and by that pathname's native name, and on Windows also by its
extended-length name, and each event names just the file. macOS can also report the creation of
the watched folder itself, under the folder's own name, even after the watch started (the hub's
review of #1095), so that one name is allowed too."
  (with-scratch
    (let* ((directory (uiop:ensure-directory-pathname (uiop:parse-native-namestring *scratch*)))
           (own-name (car (last (pathname-directory directory))))
           (spellings (list directory (uiop:native-namestring directory))))
      #+win32 (setf spellings
                    (append spellings
                            (list (concatenate 'string "\\\\?\\"
                                               (uiop:native-namestring (truename directory))))))
      (dolist (spelling spellings)
        (let ((l (uv:make-loop))
              (names '())
              (lock (sb-thread:make-mutex))
              (fired (sb-thread:make-semaphore)))
          (unwind-protect
               (progn
                 (uv:watch l spelling
                           (lambda (kinds name watcher)
                             (declare (ignore kinds watcher))
                             (sb-thread:with-mutex (lock) (push name names))
                             (sb-thread:signal-semaphore fired)))
                 (uv:start-loop-thread l)
                 (sleep 0.2)
                 (uv:write-file (scratch "named.txt") "trigger")
                 (is-true (sb-thread:wait-on-semaphore fired :timeout 10))
                 (sleep 0.3)
                 (let ((seen (sb-thread:with-mutex (lock)
                               (remove-duplicates names :test #'equal))))
                   (is (member "named.txt" seen :test #'equal)
                       "watching ~S reported ~S" spelling seen)
                   (is (null (remove-if (lambda (name) (member name (list "named.txt" own-name)
                                                               :test #'equal))
                                        seen))
                       "and no other name: ~S" seen)))
            (uv:close-loop l)))))))

(test native-path-refuses-what-names-no-single-file
  "The hub's review of #1095: NIL was taken as a pathname, so MAKE-DIRECTORY made a folder named
NIL. A wild pathname is refused before libuv sees it."
  (signals type-error (uv:native-path nil))
  (signals type-error (uv:native-path 42))
  (signals simple-error (uv:native-path (make-pathname :name :wild :type "txt"
                                                       :directory '(:absolute "tmp"))))
  (signals type-error (uv:make-directory nil)))

(test a-logical-pathname-is-translated-first
  (with-scratch
    (let ((host "AIONUVTESTS"))
      (setf (logical-pathname-translations host)
            `(("**;*.*.*" ,(merge-pathnames
                            (make-pathname :directory '(:relative :wild-inferiors)
                                           :name :wild :type :wild :version :wild)
                            (uiop:ensure-directory-pathname
                             (uiop:parse-native-namestring *scratch*))))))
      (unwind-protect
           (let ((logical (logical-pathname (format nil "~A:LOGICAL.TXT" host))))
             (uv:write-file logical "kept")
             (is (string= "kept" (uv:read-file (uv:native-path logical) :as :string)))
             (is (= 4 (uv:file-info-size (uv:file-info logical))))
             (uv:delete-file* logical))
        (setf (logical-pathname-translations host) nil)))))

#+win32
(test windows-roots-are-recognised
  "The hub's review of #1095: a root's separator is kept when WATCH takes a trailing one off, and
MAKE-DIRECTORY :PARENTS creates nothing at or above the root, for a drive, an extended-length
drive and a server's share."
  (flet ((bs (s) (substitute #\\ #\| s)))
    (dolist (case '(("C:|" 3) ("C:|a|b" 3) ("C:" 2) ("|tmp|x" 1) ("/tmp/x" 1) ("a|b" 0)
                    ("||?|C:|" 7) ("||?|C:|a" 7) ("||server|share|" 15) ("||server|share|a" 15)
                    ("||?|UNC|server|share|a" 21) ("||.|pipe|x" 9)))
      (is (= (second case) (aion/uv::%root-length (bs (first case))))
          "root of ~S" (first case)))
    (dolist (case '(("C:|" "C:|") ("||?|C:|" "||?|C:|") ("||server|share|" "||server|share|")
                    ("C:|a|" "C:|a") ("||?|C:|a|" "||?|C:|a") ("C:/a/" "C:/a/")))
      (is (string= (bs (second case)) (aion/uv::%watch-path (bs (first case))))
          "watch path for ~S" (first case)))
    (dolist (case '(("||server|share|a|b" ("||server|share|a" "||server|share|a|b"))
                    ("||?|C:|a|b|" ("||?|C:|a" "||?|C:|a|b"))
                    ("C:|a" ("C:|a"))
                    ("/tmp/x" ("/tmp" "/tmp|x"))
                    ;; A drive with no separator: the folders are in drive C's current folder
                    ;; (#1111).
                    ("C:a" ("C:a"))
                    ("C:a|b" ("C:a" "C:a|b"))
                    ("C:a/b/" ("C:a" "C:a|b"))
                    ("||?|C:a" ("||?|C:a"))))
      (is (equal (mapcar #'bs (second case)) (aion/uv::%parent-chain (bs (first case))))
          "folders made for ~S" (first case)))))

#+win32
(test make-directory-takes-a-path-relative-to-a-drive
  "Copilot's review of #1109 (#1111): %PARENT-CHAIN put a backslash after a drive with no
separator, so C:name was made as C:\\name, in the drive's root folder instead of in the drive's
current folder. The current folder of the current drive is this process's working folder, so the
test makes the folder there, with and without :PARENTS, and checks the root has none of that name."
  (let ((cwd (uiop:native-namestring (uiop:getcwd))))
    ;; A working folder on a network share, such as \\server\share\, has no drive letter, so
    ;; there is no drive-relative path to make. UIOP:GETCWD ends the name with a separator.
    (if (not (and (> (length cwd) 2) (char= #\: (char cwd 1))))
        (skip "The working folder ~A is not on a drive letter." cwd)
        (let* ((drive (subseq cwd 0 2))
               (name (format nil "aion-uv-drive-~D" (random 1000000000 (make-random-state t))))
               (in-cwd (uiop:parse-native-namestring (concatenate 'string cwd name "\\")))
               (in-root (uiop:parse-native-namestring (concatenate 'string drive "\\" name "\\"))))
          (unwind-protect
               (progn
                 (dolist (parents '(nil t))
                   (uv:make-directory (concatenate 'string drive name) :parents parents)
                   (is-true (uiop:directory-exists-p in-cwd) "~A~A is made in ~A (:parents ~A)"
                            drive name cwd parents)
                   (is-false (uiop:directory-exists-p in-root) "and not in ~A's root" drive)
                   (uv:delete-directory (uiop:native-namestring in-cwd)))
                 (uv:make-directory (concatenate 'string drive name "/x") :parents t)
                 (is-true (uiop:directory-exists-p (merge-pathnames "x/" in-cwd))
                          "~A~A/x is made in ~A" drive name cwd)
                 (is-false (uiop:directory-exists-p in-root) "and not in ~A's root" drive))
            (ignore-errors (uv:delete-directory (uiop:native-namestring (merge-pathnames "x/" in-cwd))))
            (ignore-errors (uv:delete-directory (uiop:native-namestring in-cwd)))
            (ignore-errors (uv:delete-directory (uiop:native-namestring (merge-pathnames "x/" in-root))))
            (ignore-errors (uv:delete-directory (uiop:native-namestring in-root))))))))

#+win32
(test make-directory-with-parents-takes-an-extended-length-path
  "Before, the extended-length prefix was split as if it were folders, and the mkdir of its
first part failed."
  (with-scratch
    (let* ((absolute (uiop:native-namestring (truename (uiop:parse-native-namestring *scratch*))))
           (deep (concatenate 'string "\\\\?\\" absolute "x\\y")))
      (uv:make-directory deep :parents t)
      (is (eq :directory (uv:file-info-kind (uv:file-info (scratch "x/y")))))
      (uv:delete-directory (scratch "x/y"))
      (uv:delete-directory (scratch "x")))))

(test a-watch-that-cannot-start-leaves-a-loop-that-closes
  "The hub's review of #1095: when uv_fs_event_start failed, WATCH freed a handle the loop still
held, and CLOSE-LOOP then aborted the process. The handle is now closed, and freed when libuv is
done with it."
  (let ((l (uv:make-loop)))
    (signals uv:uv-error
      (uv:watch l (format nil "/aion-uv-no-such-folder-~D/" (get-universal-time))
                (lambda (kinds name watcher) (declare (ignore kinds name watcher)))))
    (let ((left-unfreed nil))
      (handler-bind ((uv:loop-left-unfreed (lambda (w) (setf left-unfreed w) (muffle-warning w))))
        (uv:close-loop l))
      (is (null left-unfreed) "the loop was left unfreed: ~A" left-unfreed)
      (is (eq :freed (aion/uv::loop-freed-p l)) "and its memory was freed"))))

;;; --- timers ----------------------------------------------------------------------

(test timer-fires-once
  (uv:with-loop (l)
    (let ((hits 0))
      (let ((timer (uv:make-timer l (lambda (tm) (declare (ignore tm)) (incf hits)))))
        (uv:start-timer timer :after 5)
        (uv:run l :mode :default)
        (uv:close-handle timer))
      (is (= 1 hits)))))

(test repeating-timer-can-stop-itself
  (uv:with-loop (l)
    (let ((hits 0) (timer nil))
      (setf timer (uv:make-timer l (lambda (tm)
                                     (incf hits)
                                     (when (>= hits 3) (uv:stop-timer tm)))))
      (uv:start-timer timer :after 1 :every 1)
      (uv:run l :mode :default)
      (uv:close-handle timer)
      (is (= 3 hits)))))

;;; --- asynchronous filesystem -------------------------------------------------------

(test async-read-yields-the-contents
  (with-scratch
    (let ((path (scratch "async.txt")))
      (uv:write-file path "async content")
      (uv:with-loop (l)
        (let ((future (uv:read-file-async l path)))
          (uv:run l :mode :default)
          (is (string= "async content"
                       (sb-ext:octets-to-string (uv:await future :timeout 10)))))))))

(test async-read-of-a-missing-file-signals-through-the-future
  (uv:with-loop (l)
    (let ((future (uv:read-file-async l "/definitely/not/here")))
      (uv:run l :mode :default)
      (signals uv:file-not-found (uv:await future :timeout 10)))))

(test async-callbacks-fire
  (with-scratch
    (let ((path (scratch "cb.txt")))
      (uv:write-file path "callback")
      (uv:with-loop (l)
        (let ((seen nil))
          (uv:read-file-async l path :on-success (lambda (data) (setf seen (length data))))
          (uv:run l :mode :default)
          (is (= 8 seen)))))))

(test async-write-then-sync-read
  (with-scratch
    (let ((path (scratch "asyncw.txt")))
      (uv:with-loop (l)
        (let ((future (uv:write-file-async l path "written asynchronously")))
          (uv:run l :mode :default)
          (uv:await future :timeout 10)))
      (is (string= "written asynchronously" (uv:read-file path :as :string))))))

(test async-large-round-trip
  (with-scratch
    (let ((path (scratch "asyncbig.bin"))
          (data (make-array 200000 :element-type '(unsigned-byte 8))))
      (dotimes (i (length data))
        (setf (aref data i) (mod i 97)))
      (uv:with-loop (l)
        (let ((write (uv:write-file-async l path data)))
          (uv:run l :mode :default)
          (is (= (length data) (uv:await write :timeout 20))))
        (let ((read (uv:read-file-async l path)))
          (uv:run l :mode :default)
          (is (equalp data (uv:await read :timeout 20))))))))

(test async-file-info
  (with-scratch
    (let ((path (scratch "asyncstat.txt")))
      (uv:write-file path "1234567")
      (uv:with-loop (l)
        (let ((future (uv:file-info-async l path)))
          (uv:run l :mode :default)
          (is (= 7 (uv:file-info-size (uv:await future :timeout 10)))))))))

;;; --- the loop thread, and crossing into it -----------------------------------------

(test submit-runs-on-the-loop-thread
  (let ((l (uv:make-loop)))
    (unwind-protect
         (let ((on-loop-thread :never-ran)
               (done (sb-thread:make-semaphore)))
           (uv:start-loop-thread l)
           ;; SUBMIT is the only safe door into a running loop from another thread.
           (uv:submit l (lambda ()
                          (setf on-loop-thread (uv:loop-thread-p l))
                          (sb-thread:signal-semaphore done)))
           (is-true (sb-thread:wait-on-semaphore done :timeout 10))
           (is-true on-loop-thread))
      (uv:close-loop l))))

(test many-submissions-all-run
  (let ((l (uv:make-loop)))
    (unwind-protect
         (let ((count 0)
               (done (sb-thread:make-semaphore)))
           (uv:start-loop-thread l)
           (dotimes (i 100)
             (uv:submit l (lambda ()
                            (incf count)
                            (when (= count 100) (sb-thread:signal-semaphore done)))))
           (is-true (sb-thread:wait-on-semaphore done :timeout 10))
           (is (= 100 count)))
      (uv:close-loop l))))

(test a-callback-on-the-loop-knows-it-must-not-block
  ;; aion/retry refuses to wait on a thread where this is bound (#79).
  (let ((l (uv:make-loop)))
    (unwind-protect
         (let ((seen :never-ran)
               (done (sb-thread:make-semaphore)))
           (uv:start-loop-thread l)
           (uv:submit l (lambda ()
                          (setf seen aion/dynamic:*blocking-forbidden*)
                          (sb-thread:signal-semaphore done)))
           (is-true (sb-thread:wait-on-semaphore done :timeout 10))
           (is (equal "an aion/uv loop" seen))
           (is (null aion/dynamic:*blocking-forbidden*) "control: this thread is not a loop"))
      (uv:close-loop l))))

;;; --- watching ----------------------------------------------------------------------

(test watcher-observes-a-change
  (with-scratch
    (let ((l (uv:make-loop)))
      (unwind-protect
           (let ((events '())
                 (fired (sb-thread:make-semaphore)))
             (uv:watch l *scratch*
                       (lambda (kinds name watcher)
                         (declare (ignore watcher))
                         (push (cons kinds name) events)
                         (sb-thread:signal-semaphore fired)))
             (uv:start-loop-thread l)
             ;; Give the watch a moment to be armed before provoking it.
             (sleep 0.2)
             (uv:write-file (scratch "watched.txt") "trigger")
             (is-true (sb-thread:wait-on-semaphore fired :timeout 10))
             (is (plusp (length events)))
             ;; Every reported event must be one libuv actually defines.
             (is-true (every (lambda (e) (subsetp (car e) '(:rename :change))) events)))
        (uv:close-loop l)))))

(test unwatch-stops-delivery
  (with-scratch
    (let ((l (uv:make-loop)))
      (unwind-protect
           (let ((hits 0))
             (let ((watcher (uv:watch l *scratch*
                                      (lambda (k n w) (declare (ignore k n w))
                                        (incf hits)))))
               (uv:unwatch watcher)
               (uv:start-loop-thread l)
               (sleep 0.1)
               (uv:write-file (scratch "ignored.txt") "no one is listening")
               (sleep 0.3)
               (is (zerop hits))))
        (uv:close-loop l)))))

;;; --- introspection ------------------------------------------------------------------
;;;
;;; "Why will my process not exit?" answered from the image, which is the thing Node
;;; cannot do: uv_walk gives us the live handles and the registry gives us the Lisp object
;;; each one belongs to.

(test loop-handles-report-what-is-alive-and-what-holds-the-loop
  (uv:with-loop (l)
    (let ((timer (uv:make-timer l (lambda (tm) (declare (ignore tm))))))
      (uv:start-timer timer :after 60000)
      (let* ((handles (uv:loop-handles l))
             (found (find :timer handles :key #'uv:handle-info-kind))
             (async (find :async handles :key #'uv:handle-info-kind)))
        (is-true found)
        (is-true (uv:handle-info-active found))
        (is-true (uv:handle-info-referenced found))
        ;; Not merely "a timer is open" but WHICH timer -- the live-image advantage.
        (is (eq 'uv:timer (type-of (uv:handle-info-owner found))))
        ;; The loop's own wakeup handle is deliberately unreferenced: if it held the loop
        ;; open, RUN would never return even with nothing to do.
        (is-true async)
        (is-false (uv:handle-info-referenced async)))
      (is-true (uv:holds-loop-p timer))
      (uv:stop-timer timer)
      (uv:close-handle timer))))

(test describe-loop-says-what-is-holding-it-open
  (uv:with-loop (l)
    (let ((timer (uv:make-timer l (lambda (tm) (declare (ignore tm))))))
      (uv:start-timer timer :after 60000)
      (let ((report (with-output-to-string (s) (uv:describe-loop l s))))
        (is (search "timer" (string-downcase report)))
        (is (search "RUN will not return" report)))
      (uv:close-handle timer))
    ;; With nothing left running, the report has to say so rather than stay silent.
    (let ((report (with-output-to-string (s) (uv:describe-loop l s))))
      (is (search "Nothing holds this loop open" report)))))

;;; --- lifecycle ------------------------------------------------------------------

(test loops-can-be-opened-and-closed-repeatedly
  ;; Catches the leak-shaped bugs: a handle freed too early crashes here, one never
  ;; freed shows up as growth under repetition.
  (finishes
    (dotimes (i 20)
      (uv:with-loop (l)
        (let ((timer (uv:make-timer l (lambda (tm) (declare (ignore tm))))))
          (uv:start-timer timer :after 1)
          (uv:run l :mode :default)
          (uv:close-handle timer))))))

(test close-loop-is-idempotent
  (let ((l (uv:make-loop)))
    (uv:close-loop l)
    (finishes (uv:close-loop l))))

;;; --- pre-publication issue 296: SUBMIT's refusal is a contract, so it gets asserted ----------------------
;;;
;;; The race these defend against is not testable and these do not try. A window that
;;; needs two threads to interleave inside four instructions is not something a green run
;;; says anything about -- the evidence for the race closing is five consecutive runs of
;;; hyperion/server-uv/tests on Windows, where it reliably fired before and does not now.
;;;
;;; What IS testable is the CONTRACT that makes the fix work, and an invariant nothing
;;; checks is not an invariant. Three properties, and the third is the one that keeps the
;;; first two honest: a SUBMIT that refused unconditionally would satisfy both of the
;;; others and break everything.

(test submit-on-a-closed-loop-refuses-and-does-not-queue
  ;; THE QUEUE IS ASSERTED, NOT JUST THE CONDITION. "It signalled" and "it also queued the
  ;; thunk" can both be true, and that combination is the dangerous one: the thunk would
  ;; sit in a queue belonging to a loop whose uv_async_t has been freed.
  (let ((l (uv:make-loop))
        (ran nil))
    (uv:close-loop l)
    (signals uv:loop-closed
      (uv:submit l (lambda () (setf ran t))))
    (is (null ran) "the thunk must not have run")
    (is (null (aion/uv::loop-queue l))
        "a refused SUBMIT must leave nothing behind in the queue")))

(test close-loop-claims-the-flag-once
  ;; The old CLOSE-LOOP read the flag and set it in two steps, so two threads could both
  ;; pass the test and both reach FOREIGN-FREE. Its docstring said "Idempotent" and meant
  ;; it only of SEQUENTIAL calls -- which is not the property a teardown needs. This
  ;; asserts the observable consequence of the claim being atomic: after ANY close, the
  ;; loop refuses work, and a second close is still a no-op.
  (let ((l (uv:make-loop)))
    (uv:close-loop l)
    (is (aion/uv::loop-closed-p l) "the flag is set after the first close")
    (finishes (uv:close-loop l))
    (signals uv:loop-closed (uv:submit l (lambda () nil)))))

(test submit-on-an-open-loop-still-works
  ;; THE CONTROL, and the reason the two above mean anything. A SUBMIT that signalled
  ;; LOOP-CLOSED for every loop, open or shut, would pass both of them.
  (let* ((l (uv:make-loop))
         (ran (sb-thread:make-semaphore)))
    (unwind-protect
         (progn
           (uv:start-loop-thread l)
           (finishes (uv:submit l (lambda () (sb-thread:signal-semaphore ran))))
           (is (sb-thread:wait-on-semaphore ran :timeout 10)
               "the submitted thunk must actually run on the loop thread"))
      (uv:close-loop l))))

;;; --- #694: CLOSE-LOOP does not free a loop whose thread is still running a callback ----
;;;
;;; STOP-LOOP-THREAD used to time out its join, forget the thread and return, and CLOSE-LOOP
;;; then freed the loop and its handles under the callback still running on it. These block a
;;; callback on a semaphore so the thread cannot exit within a short timeout. They are not run
;;; against the old code as a control: that run would perform the use-after-free itself.

(defun %blocked-loop ()
  "A loop whose thread is running a callback that waits on the returned RELEASE semaphore.
Returns the loop and RELEASE."
  (let ((l (uv:make-loop))
        (started (sb-thread:make-semaphore))
        (release (sb-thread:make-semaphore)))
    (uv:start-loop-thread l)
    (uv:submit l (lambda ()
                   (sb-thread:signal-semaphore started)
                   (sb-thread:wait-on-semaphore release :timeout 60)))
    (sb-thread:wait-on-semaphore started :timeout 10)
    (values l release)))

(defmacro %with-blocked-loop ((loop release) &body body)
  "Bind LOOP and RELEASE from %BLOCKED-LOOP for BODY, and release the callback afterwards however
BODY ends, so a failing test does not leave a loop thread blocked."
  `(multiple-value-bind (,loop ,release) (%blocked-loop)
     (unwind-protect (progn ,@body)
       (sb-thread:signal-semaphore ,release 10))))

(test close-loop-does-not-free-a-loop-whose-callback-is-still-running
  (%with-blocked-loop (l release)
    (let ((thread (aion/uv::loop-thread l))
          (condition (handler-case (progn (uv:close-loop l :timeout 0.3) nil)
                       (uv:loop-thread-still-running (e) e))))
      (is (typep condition 'uv:loop-thread-still-running) "close-loop must signal, not free")
      (when condition
        (is (eq thread (uv:loop-thread-still-running-thread condition)))
        (is (search "did not exit" (princ-to-string condition))))
      (is (null (uv:loop-freed-p l)) "the loop must not have been freed")
      (is (sb-thread:thread-alive-p thread) "the callback is still running")
      (is (eq thread (aion/uv::loop-thread l)) "the thread is still recorded, to be waited for again")
      (signals uv:loop-closed (uv:submit l (lambda () nil)))
      ;; The callback returns; a second close finishes the teardown.
      (sb-thread:signal-semaphore release)
      (finishes (uv:close-loop l :timeout 10))
      (is (eq :freed (uv:loop-freed-p l)))
      (is (not (sb-thread:thread-alive-p thread)))
      (finishes (uv:close-loop l)))))

(test close-loop-can-wait-for-the-loop-thread
  "The WAIT-FOR-LOOP-THREAD restart waits without a limit and then frees the loop. The handler
releases the callback itself before invoking the restart, so the free can only come through
the restart."
  (%with-blocked-loop (l release)
    (let ((used nil))
      (handler-bind ((uv:loop-thread-still-running
                       (lambda (c) (declare (ignore c))
                         (setf used t)
                         (sb-thread:signal-semaphore release)
                         (invoke-restart 'uv:wait-for-loop-thread))))
        (uv:close-loop l :timeout 0.2))
      (is-true used "the timeout signalled and the handler ran")
      (is (eq :freed (uv:loop-freed-p l))))))

(test close-loop-can-leave-the-loop-unfreed-and-free-it-later
  "The LEAVE-LOOP-UNFREED restart returns without freeing; a later close frees it."
  (%with-blocked-loop (l release)
    (is (null (handler-bind ((uv:loop-thread-still-running
                               (lambda (c) (declare (ignore c)) (invoke-restart 'uv:leave-loop-unfreed))))
                (uv:close-loop l :timeout 0.2))))
    (is (null (uv:loop-freed-p l)))
    (sb-thread:signal-semaphore release)
    (uv:close-loop l :timeout 10)
    (is (eq :freed (uv:loop-freed-p l)))))

(test close-loop-from-the-loops-own-callback-does-not-free-it
  "The loop thread cannot exit while a callback on it runs, so a close from that callback
signals instead of freeing the loop it is running on. The WAIT-FOR-LOOP-THREAD restart is not
offered there, because it would wait for the thread it runs on; LEAVE-LOOP-UNFREED is."
  (let* ((l (uv:make-loop))
         (done (sb-thread:make-semaphore))
         (seen nil)
         (wait-offered :unknown)
         (leave-offered :unknown))
    (uv:start-loop-thread l)
    (uv:submit l (lambda ()
                   (setf seen
                         (handler-bind ((uv:loop-thread-still-running
                                          (lambda (c)
                                            (setf wait-offered (and (find-restart 'uv:wait-for-loop-thread c) t)
                                                  leave-offered (and (find-restart 'uv:leave-loop-unfreed c) t))
                                            (invoke-restart 'uv:leave-loop-unfreed))))
                           (uv:close-loop l :timeout 0.1)
                           :returned))
                   (sb-thread:signal-semaphore done)))
    (sb-thread:wait-on-semaphore done :timeout 10)
    (is (eq :returned seen))
    (is (eq nil wait-offered) "wait-for-loop-thread must not be offered on the loop's own thread")
    (is (eq t leave-offered))
    (is (null (uv:loop-freed-p l)))
    (finishes (uv:close-loop l :timeout 10))
    (is (eq :freed (uv:loop-freed-p l)))))

(test a-loop-whose-thread-exits-is-freed-by-the-first-close
  "The control: with no callback holding the thread, the first close frees the loop, so the
refusal above is not unconditional."
  (let ((l (uv:make-loop)))
    (uv:start-loop-thread l)
    (is (eq t (uv:stop-loop-thread l :timeout 10)) "stop-loop-thread reports the thread exited")
    (uv:start-loop-thread l)
    (finishes (uv:close-loop l))
    (is (eq :freed (uv:loop-freed-p l)))))

(test stop-loop-thread-without-waiting-only-asks
  "With :WAIT NIL it sets the stop flag and returns NIL at once, even while a callback holds the
thread, and keeps the thread recorded so a later close waits for it."
  (%with-blocked-loop (l release)
    (let ((thread (aion/uv::loop-thread l)))
      (is (null (uv:stop-loop-thread l :wait nil)))
      (is (eq thread (aion/uv::loop-thread l)))
      (is (aion/uv::loop-stop-requested-p l))
      (sb-thread:signal-semaphore release)
      (sb-thread:join-thread thread :default nil :timeout 10)
      (is (not (sb-thread:thread-alive-p thread)) "the thread exits once the callback returns")
      (finishes (uv:close-loop l))
      (is (eq :freed (uv:loop-freed-p l))))))

(test two-threads-closing-a-loop-at-once-free-it-once
  "Both join the exited thread; one claims the freeing. The other must not touch the wakeup
handle the first frees (#876's review): the wakeup, the clear and the unref are done under the
loop lock only while the loop is not being freed. Repeated, because the window is narrow."
  (dotimes (i 20)
    (let* ((l (uv:make-loop))
           (errors '())
           (lock (sb-thread:make-mutex))
           (go (sb-thread:make-semaphore)))
      (uv:start-loop-thread l)
      (let ((closers (loop repeat 2
                           collect (sb-thread:make-thread
                                    (lambda ()
                                      (sb-thread:wait-on-semaphore go)
                                      (handler-case (uv:close-loop l :timeout 10)
                                        (error (e) (sb-thread:with-mutex (lock) (push e errors)))))
                                    :name "uv-test closer"))))
        (sb-thread:signal-semaphore go 2)
        (dolist (c closers) (sb-thread:join-thread c :default nil :timeout 30))
        (is (null errors) "round ~D: ~S" i errors)
        (is (eq :freed (uv:loop-freed-p l)) "round ~D" i)))))

;;; --- uv_loop_close and handles CLOSE-LOOP does not know about (#877) -----------

(defun %init-unowned-timer (l)
  "A timer handle on L that is not on LOOP-OWNED, so CLOSE-LOOP's own list does not close it.
The caller frees the memory, after the loop is closed."
  (let ((handle (cffi:foreign-alloc :char :count (aion/uv/ffi:uv-handle-size aion/uv/ffi:+uv-timer+))))
    (is (zerop (aion/uv/ffi:uv-timer-init (aion/uv::loop-pointer l) handle)))
    handle))

(test close-loop-closes-a-handle-it-does-not-own-and-frees-the-loop
  "A handle created without going through LOOP-OWNED makes uv_loop_close return UV_EBUSY.
CLOSE-LOOP finds it with uv_walk, closes it, and frees the loop once uv_loop_close succeeds,
without a LOOP-LEFT-UNFREED warning."
  (let* ((l (uv:make-loop))
         (handle (%init-unowned-timer l))
         (warnings '()))
    (handler-bind ((uv:loop-left-unfreed (lambda (w) (push w warnings) (muffle-warning w))))
      (uv:close-loop l))
    (is (null warnings) "~{~A~^; ~}" warnings)
    (is (eq :freed (uv:loop-freed-p l)))
    (is (plusp (aion/uv/ffi:uv-is-closing handle)) "the walk closed the unowned handle")
    (cffi:foreign-free handle)))

(test without-the-walk-an-unowned-handle-leaves-the-loop-unfreed
  "The control for the test above. With the walk's closing step removed, uv_loop_close keeps
returning UV_EBUSY, so CLOSE-LOOP leaves the loop unfreed and warns, naming the timer. Before
#877 it freed the loop here. Once the walk works again, a later CLOSE-LOOP frees it."
  (let* ((l (uv:make-loop))
         (handle (%init-unowned-timer l))
         (warnings '())
         (walk (fdefinition 'aion/uv::%close-open-handles)))
    (unwind-protect
         (progn
           (setf (fdefinition 'aion/uv::%close-open-handles)
                 (lambda (loop) (declare (ignore loop)) nil))
           (handler-bind ((uv:loop-left-unfreed (lambda (w) (push w warnings) (muffle-warning w))))
             (is (null (uv:close-loop l)))))
      (setf (fdefinition 'aion/uv::%close-open-handles) walk))
    (is (= 1 (length warnings)))
    (let ((w (first warnings)))
      (when w
        (is (equal "EBUSY" (aion/uv/ffi:uv-err-name (uv:loop-left-unfreed-code w))))
        (is (member :timer (uv:loop-left-unfreed-handles w)))))
    (is (null (uv:loop-freed-p l)) "the loop must not be freed while uv_loop_close fails")
    (is (zerop (aion/uv/ffi:uv-is-closing handle)) "nothing closed the unowned handle")
    (uv:close-loop l)
    (is (eq :freed (uv:loop-freed-p l)) "a later close-loop frees it")
    (cffi:foreign-free handle)))

;;; --- #541: a loop thread started while an interrupt to the starter is deferred -----

(test a-loop-thread-started-while-an-interrupt-is-deferred-can-be-interrupted
  "START-LOOP-THREAD called inside a step while an interrupt to its caller is deferred, as
hyperion/clack-handler-uv's RUN can call it through server-uv (#541). The loop thread unblocks
interrupts first, so an INTERRUPT-THREAD reaches it while it waits in uv_run. Without that, it
never did.

Skipped on a :SB-SAFEPOINT build (SBCL for Windows). There a new thread does not inherit the
mask, so the defect does not occur; and an interrupt is delivered only when a thread leaves
foreign code, so it does not reach a loop thread waiting in uv_run until an event wakes it, mask
or no mask. Measured on #897's Windows leg, where the plain-start control in
hyperion/clack-handler-uv's tests failed the same way."
  #+sb-safepoint
  (skip "interrupts reach a thread in uv_run only when it returns, on a :sb-safepoint build")
  #-sb-safepoint
  (let ((l (uv:make-loop)))
    (unwind-protect
         (progn
           (sb-sys:without-interrupts
             (let ((me sb-thread:*current-thread*))
               (sb-thread:join-thread
                (sb-thread:make-thread (lambda () (sb-thread:interrupt-thread me (lambda () nil)))
                                       :name "uv-test interrupter"))
               (sleep 0.2))
             (uv:start-loop-thread l))
           (let ((ran (sb-thread:make-semaphore)))
             (sb-thread:interrupt-thread (aion/uv::loop-thread l)
                                         (lambda () (sb-thread:signal-semaphore ran)))
             (is-true (sb-thread:wait-on-semaphore ran :timeout 2)
                      "an interrupt did not reach the loop thread")))
      (uv:close-loop l))))
