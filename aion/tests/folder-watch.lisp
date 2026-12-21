;;;; folder-watch.lisp --- tests for aion/folder-watch (#996), on real temporary folders.
;;;;
;;;; Each test makes a fresh folder with aion/fs:make-temporary-directory, runs a loop thread
;;;; with WATCH-FOLDER on it, changes files from the test's thread, and reads the events the
;;;; watcher reported. SETTLE is short (0.4 s) where a test only needs a report to come; a test
;;;; that checks a report does NOT come before its time uses about a second, so a pause in the
;;;; test's own thread cannot pass for the settle period.

(defpackage #:aion/folder-watch/tests
  (:use #:cl #:fiveam)
  (:local-nicknames (#:fw #:aion/folder-watch)
                    (#:uv #:aion/uv))
  (:export #:run-tests))

(in-package #:aion/folder-watch/tests)

(def-suite folder-watch :description "aion/folder-watch: settled files and the ignore filter (#996).")
(in-suite folder-watch)

(defun run-tests ()
  (let ((results (run 'folder-watch)))
    (explain! results)
    (results-status results)))

(defparameter +settle+ 0.4)

(defvar *watcher* nil "The FOLDER-WATCHER of the running WITH-WATCHED-FOLDER.")
(defvar *loop* nil "Its loop.")

(defun %write (dir name text)
  (let ((path (merge-pathnames name dir)))
    (ensure-directories-exist path)
    (with-open-file (out path :direction :output :if-exists :supersede :external-format :utf-8)
      (write-string text out))
    path))

(defun %native (dir name)
  (uiop:native-namestring (merge-pathnames name dir)))

(defun call-with-watched-folder (function &key setup (settle +settle+) (ignore :defaults)
                                               report-existing also (recursive t) path
                                               (mode :watch) (interval 2))
  "Make a fresh folder, call SETUP with it, watch it, and call FUNCTION with the folder and a
function that returns the events reported so far, oldest first, as (KIND NAME SIZE). ALSO, when
given, is called on the loop thread with each event and the FOLDER-WATCHER after the event is
recorded; the watcher is passed because *WATCHER* is bound on the test's thread only. PATH, when
given, is called with the folder and returns what to watch instead of the folder. MODE and
INTERVAL are passed to WATCH-FOLDER."
  (let ((dir (aion/fs:make-temporary-directory "folder-watch-test"))
        (loop (uv:make-loop))
        (events '())
        (watcher-box (list nil))
        (lock (sb-thread:make-mutex :name "folder-watch test events")))
    (unwind-protect
         (progn
           (when setup (funcall setup dir))
           (let ((*loop* loop)
                 (*watcher*
                   (fw:watch-folder loop (if path (funcall path dir) dir)
                                    (lambda (e)
                                      (sb-thread:with-mutex (lock)
                                        (push (list (fw:folder-event-kind e)
                                                    (fw:folder-event-name e)
                                                    (fw:folder-event-size e))
                                              events))
                                      (when also (funcall also e (car watcher-box))))
                                    :settle settle :ignore ignore :recursive recursive
                                    :report-existing report-existing
                                    :mode mode :interval interval)))
             (setf (car watcher-box) *watcher*)
             (uv:start-loop-thread loop)
             ;; Give the watch a moment to be armed before changing anything, as aion/uv's own
             ;; watch test does.
             (sleep 0.3)
             (funcall function dir (lambda () (sb-thread:with-mutex (lock) (reverse events))))))
      (uv:close-loop loop)
      (ignore-errors (aion/fs:delete-tree dir)))))

(defmacro with-watched-folder ((dir events &rest keys) &body body)
  `(call-with-watched-folder (lambda (,dir ,events) (declare (ignorable ,dir)) ,@body) ,@keys))

(defun %wait (events predicate &key (timeout 10))
  "Wait until PREDICATE is true of the events so far, or TIMEOUT seconds. Returns the events."
  (loop with deadline = (+ (get-internal-real-time) (* timeout internal-time-units-per-second))
        for now = (funcall events)
        until (or (funcall predicate now) (> (get-internal-real-time) deadline))
        do (sleep 0.05)
        finally (return (funcall events))))

(defun %settled (events name)
  (remove-if-not (lambda (e) (and (eq :settled (first e)) (string= name (second e)))) events))

(defun %on-loop (function)
  "Run FUNCTION on the watched loop's thread and wait for it."
  (let ((done (sb-thread:make-semaphore)))
    (uv:submit *loop* (lambda () (unwind-protect (funcall function) (sb-thread:signal-semaphore done))))
    (sb-thread:wait-on-semaphore done :timeout 10)))

;;; --- the ignore filter, without a watch -------------------------------------------------

(test glob-patterns-match-whole-names-without-case
  (is-true (fw:glob-match-p "*.tmp" "Notes.TMP"))
  (is-true (fw:glob-match-p "~$*" "~$report.docx"))
  (is-true (fw:glob-match-p "* (*conflicted copy*" "draft (Bob's conflicted copy 2026-11-01).txt"))
  (is-true (fw:glob-match-p "4913" "4913"))
  (is-true (fw:glob-match-p ".~lock.*#" ".~lock.draft.odt#"))
  (is-true (fw:glob-match-p "a?c" "abc"))
  (is-true (fw:glob-match-p "*" ""))
  (is-true (fw:glob-match-p "a*b*c" "a-b-b-c"))
  (is-false (fw:glob-match-p "*.tmp" "notes.tmp.txt") "a pattern matches the whole name")
  (is-false (fw:glob-match-p "a?c" "ac"))
  (is-false (fw:glob-match-p "4913" "49130")))

(test a-pattern-with-many-stars-does-not-backtrack-without-bound
  "The hub's review of #1074: a recursive matcher took time exponential in the stars. This one
remembers the last star, so a pattern of nine stars against 2000 characters is quick."
  (let ((start (get-internal-real-time)))
    (is-false (fw:glob-match-p "*a*a*a*a*a*a*a*a*b" (make-string 2000 :initial-element #\a)))
    (is (< (- (get-internal-real-time) start) (* 2 internal-time-units-per-second))
        "it took ~,2F s" (/ (- (get-internal-real-time) start) internal-time-units-per-second))))

(test a-pattern-that-matches-a-folder-ignores-everything-under-it
  (is-true (fw:ignored-p ".dropbox.cache/2026/part.bin" fw:+sync-litter+))
  (is-true (fw:ignored-p "drafts/.~lock.chapter.odt#" fw:+sync-litter+))
  (is-false (fw:ignored-p "drafts/chapter.odt" fw:+sync-litter+) "control: a draft is not litter")
  (is-true (fw:ignored-p "a/b.txt" (list (lambda (name) (string= name "a/b.txt"))))
           "a function pattern sees the relative name"))

(test the-default-list-covers-each-sync-client-and-system
  (dolist (name (list "chapter (Selective Sync Conflict).docx" ".dropbox" ".dropbox.attr"
                      ".tmp.driveupload/1234" ".tmp.drivedownload/5678" "draft.docx.crdownload"
                      "draft.partial" "._chapter.docx" (format nil "Icon~C" #\Return)
                      "desktop.ini" "Thumbs.db" ".DS_Store"))
    (is-true (fw:ignored-p name fw:+sync-litter+) "~S" name))
  (dolist (name '("chapter.docx" "Icon" "notes.txt" "download.txt"))
    (is-false (fw:ignored-p name fw:+sync-litter+) "control: ~S is not litter" name)))

(test the-ignore-argument-takes-defaults-strings-and-functions
  (let ((patterns (fw::%patterns (list :defaults "*.bak" #'identity))))
    (is (subsetp fw:+sync-litter+ patterns :test #'equal) ":defaults inside a list adds the list")
    (is (member "*.bak" patterns :test #'equal))
    (is (member #'identity patterns)))
  (is (equal fw:+sync-litter+ (fw::%patterns :defaults)))
  (is (null (fw::%patterns '())) "an empty list ignores nothing")
  (signals error (fw::%patterns '(42)))
  (signals error (fw::%patterns "*.tmp")))

;;; --- settling -----------------------------------------------------------------------------

(test a-file-written-in-pieces-is-reported-once-after-the-last-piece
  "Four writes, 0.1 s apart and so each inside the settle period, are one :SETTLED, with the last
write's size. Without settling, each write's events would be seen as a finished file. SETTLE is
1 s here, so a pause in this thread cannot pass for it."
  (with-watched-folder (dir events :settle 1.0)
    (loop for text in '("a" "ab" "abc" "abcd")
          do (%write dir "draft.txt" text) (sleep 0.1))
    (%wait events (lambda (e) (%settled e "draft.txt")))
    ;; Wait past two more settle periods, so a second report would have had time to come.
    (sleep 2.0)
    (let ((seen (funcall events)))
      (is (= 1 (length (%settled seen "draft.txt"))) "~S" seen)
      (is (eql 4 (third (first (%settled seen "draft.txt")))) "the last write's size: ~S" seen))))

(test a-file-is-not-reported-before-it-has-settled
  "The other direction: a file just written is not reported until SETTLE seconds after its last
change."
  (with-watched-folder (dir events :settle 1.2)
    (%write dir "fresh.txt" "new")
    (sleep 0.5)
    (is (null (funcall events)) "nothing yet, half a settle period later: ~S" (funcall events))
    (let ((seen (%wait events (lambda (e) (%settled e "fresh.txt")))))
      (is (equal '((:settled "fresh.txt" 3)) seen) "then the file: ~S" seen))))

(test a-file-deleted-before-it-settled-is-not-reported
  (with-watched-folder (dir events :settle 1.0)
    (let ((path (%write dir "brief.txt" "here and gone")))
      (sleep 0.2)
      (delete-file path))
    (sleep 2.5)
    (is (null (funcall events)) "neither :settled nor :removed: ~S" (funcall events))))

(test sync-litter-is-not-reported-and-a-real-file-is
  (with-watched-folder (dir events)
    (dolist (name '("notes.tmp" "~$chapter.docx" "chapter (Bob's conflicted copy 2026-11-01).docx"
                    ".chapter.docx.swp" "4913" "._chapter.docx"))
      (%write dir name "litter"))
    (%write dir "chapter.docx" "draft")
    (%wait events (lambda (e) (%settled e "chapter.docx")))
    (sleep (* 3 +settle+))
    (let ((seen (funcall events)))
      (is (equal '((:settled "chapter.docx" 5)) seen) "only the real file: ~S" seen))))

(test a-removed-file-is-reported-removed
  (with-watched-folder (dir events)
    (let ((path (%write dir "gone.txt" "here")))
      (%wait events (lambda (e) (%settled e "gone.txt")))
      (delete-file path)
      (let ((seen (%wait events (lambda (e) (find :removed e :key #'first)))))
        (is (equal '((:settled "gone.txt" 4) (:removed "gone.txt" nil)) seen) "~S" seen)))))

(test a-rename-is-the-old-name-removed-and-the-new-name-settled
  (with-watched-folder (dir events)
    (let ((old (%write dir "old.txt" "text")))
      (%wait events (lambda (e) (%settled e "old.txt")))
      (rename-file old (merge-pathnames "new.txt" dir))
      (let ((seen (%wait events (lambda (e) (and (%settled e "new.txt")
                                                 (find :removed e :key #'first))))))
        (is (member '(:removed "old.txt" nil) seen :test #'equal) "~S" seen)
        (is (member '(:settled "new.txt" 4) seen :test #'equal) "~S" seen)
        (is (= 3 (length seen)) "nothing else: ~S" seen)))))

(test a-save-through-a-temporary-file-is-one-settled-and-no-removal
  "An editor that writes a temporary file and renames it over the target leaves the target
missing for a moment. That is reported as the target settling with its new content, not as a
removal, and the temporary file, ignored by *.tmp, is not reported."
  (with-watched-folder (dir events)
    (let ((target (%write dir "doc.txt" "first")))
      (%wait events (lambda (e) (%settled e "doc.txt")))
      (let ((tmp (%write dir "doc.txt.tmp" "second save")))
        (delete-file target)
        (rename-file tmp target))
      (%wait events (lambda (e) (= 2 (length (%settled e "doc.txt")))))
      (sleep (* 3 +settle+))
      (let ((seen (funcall events)))
        (is (equal '((:settled "doc.txt" 5) (:settled "doc.txt" 11)) seen) "~S" seen)))))

#+(or win32 darwin)
(test a-rename-that-changes-only-case-is-one-file
  "The hub's review of #1074: on Windows and macOS a name that differs only in case is the same
file, so renaming a.txt to A.txt reports nothing, and a later delete is one :REMOVED, not a
removal for one spelling with the other left behind."
  (with-watched-folder (dir events)
    (let ((path (%write dir "a.txt" "case")))
      (%wait events (lambda (e) (%settled e "a.txt")))
      (rename-file path (merge-pathnames "A.txt" dir))
      (sleep (* 3 +settle+))
      (is (= 1 (length (funcall events))) "the rename reported nothing: ~S" (funcall events))
      (delete-file (merge-pathnames "A.txt" dir))
      (%wait events (lambda (e) (find :removed e :key #'first)))
      (sleep (* 3 +settle+))
      (let ((seen (funcall events)))
        (is (= 1 (count :removed seen :key #'first)) "one removal: ~S" seen)
        (is (= 2 (length seen)) "and nothing else: ~S" seen)))))

;;; --- directories --------------------------------------------------------------------------

(test a-folder-moved-in-reports-each-file-in-it
  "The hub's review of #1074: moving a folder in raises one event, for the folder, so its files
were never reported. A directory event now scans it."
  (let ((source (aion/fs:make-temporary-directory "folder-watch-source")))
    (unwind-protect
         (with-watched-folder (dir events)
           (dolist (name '("one.txt" "two.txt" "three.txt"))
             (%write (merge-pathnames "batch/" source) name name))
           (uv:rename-path (%native source "batch") (%native dir "batch"))
           (let ((seen (%wait events (lambda (e) (= 3 (length e))))))
             (sleep (* 3 +settle+))
             (setf seen (funcall events))
             (is (equal '("batch/one.txt" "batch/three.txt" "batch/two.txt")
                        (sort (mapcar #'second seen) #'string<))
                 "~S" seen)
             (is (every (lambda (e) (eq :settled (first e))) seen) "~S" seen)))
      (ignore-errors (aion/fs:delete-tree source)))))

(test a-folder-deleted-reports-its-files-removed
  "The hub's review of #1074: deleting a subfolder raises an event for the folder, not for each
file, on Linux. Each reported file under a path now missing is reported :REMOVED."
  (with-watched-folder (dir events :report-existing t
                                   :setup (lambda (d) (%write d "sub/x.txt" "x") (%write d "sub/y.txt" "yy")))
    (%wait events (lambda (e) (= 2 (length e))))
    (aion/fs:delete-tree (merge-pathnames "sub/" dir))
    (let ((seen (%wait events (lambda (e) (= 2 (count :removed e :key #'first))))))
      (is (equal '((:removed "sub/x.txt" nil) (:removed "sub/y.txt" nil))
                 (sort (remove :settled seen :key #'first) #'string< :key #'second))
          "~S" seen))))

;;; --- Copilot's review of #1074 -----------------------------------------------------------

(test a-folder-renamed-inside-the-watched-folder-reports-old-names-removed-and-new-settled
  "Renaming a populated subfolder can be one event per name, for the folders only. The new name
is scanned, and each reported file under the old name is reported removed."
  (with-watched-folder (dir events :report-existing t
                                   :setup (lambda (d) (%write d "sub/a.txt" "a") (%write d "sub/b.txt" "bb")))
    (%wait events (lambda (e) (= 2 (length e))))
    (uv:rename-path (%native dir "sub") (%native dir "moved"))
    (let ((seen (%wait events (lambda (e) (= 6 (length e))))))
      (sleep (* 3 +settle+))
      (setf seen (subseq (funcall events) 2))
      (is (equal '((:removed "sub/a.txt" nil) (:removed "sub/b.txt" nil)
                   (:settled "moved/a.txt" 1) (:settled "moved/b.txt" 2))
                 (sort (copy-list seen)
                       (lambda (x y) (string< (format nil "~A ~A" (first x) (second x))
                                              (format nil "~A ~A" (first y) (second y))))))
          "~S" seen))))

(test events-with-no-filename-do-not-hold-back-a-file-that-is-settling
  "Copilot's review of #1074: a backend that sends events with no filename made every rescan
restart the quiet period of each file waiting to settle, so while other files kept changing it
never settled. Here a rescan runs on the loop every 0.2 s for 3 s, with SETTLE 1 s; the file is
reported before the rescans stop."
  (with-watched-folder (dir events :settle 1.0)
    (%write dir "steady.txt" "steady")
    (let ((watcher *watcher*)
          (stop (+ (get-internal-real-time) (* 3 internal-time-units-per-second)))
          (reported-at nil))
      (loop while (< (get-internal-real-time) stop)
            do (%on-loop (lambda () (fw::%rescan watcher)))
               (when (and (null reported-at) (%settled (funcall events) "steady.txt"))
                 (setf reported-at (get-internal-real-time)))
               (sleep 0.2))
      (is-true reported-at "settled while the rescans went on: ~S" (funcall events)))))

#-win32
(test a-backslash-in-a-name-is-part-of-the-name-off-windows
  "Copilot's review of #1074: a backslash is an ordinary character in a Unix name, so it is not
turned into a folder separator there. The file is made from a native name, because SBCL reads a
backslash in a Lisp namestring as an escape, so %WRITE would make draftfinal.txt instead."
  (with-watched-folder (dir events)
    (with-open-file (out (uiop:parse-native-namestring
                          (concatenate 'string (uiop:native-namestring dir) "draft\\final.txt"))
                         :direction :output :external-format :utf-8)
      (write-string "kept" out))
    (let ((seen (%wait events (lambda (e) (%settled e "draft\\final.txt")))))
      (is (equal '((:settled "draft\\final.txt" 4)) seen) "~S" seen))))

(test a-folder-that-cannot-be-listed-is-tried-again-not-taken-for-empty
  "Copilot's review of #1074, as the hub read it: a listing that failed for any reason but the
folder having gone was taken for an empty folder, so REPORT-EXISTING could leave files out
without a word. The folder is now kept pending and tried again; its files are reported once it
can be listed, and WATCH-FOLDER itself does not fail. The listing of locked/ fails for 1.5 s from
the first attempt to list it.

#1524: the test used to wait only until locked/a.txt settled and then expect open.txt to have
settled already, which failed once on macOS with only locked/a.txt seen. It also started the
1.5 s before the watch was set up, so on a slow machine the window could close before the first
scan and the retry would not be exercised at all. Now it waits for both files, starts the window
at the first listing of locked/, and checks that the listing was refused at least once."
  (let ((original fw::*%list-directory*)
        (until nil)
        (refused 0))
    (unwind-protect
         (progn
           (setf fw::*%list-directory*
                 (lambda (path)
                   (cond ((not (search "locked" path)) (funcall original path))
                         ((< (get-internal-real-time)
                             (or until (setf until (+ (get-internal-real-time)
                                                      (* 1.5 internal-time-units-per-second)))))
                          (incf refused)
                          (error 'uv:permission-denied :code -13 :name "EACCES" :message "denied"
                                                       :operation :list-directory :path path))
                         (t (funcall original path)))))
           (with-watched-folder (dir events :report-existing t
                                            :setup (lambda (d) (%write d "locked/a.txt" "a")
                                                     (%write d "open.txt" "o")))
             (let ((seen (%wait events (lambda (e) (and (%settled e "open.txt")
                                                        (%settled e "locked/a.txt")))
                                :timeout 10)))
               (is (plusp refused) "the listing of locked/ was refused at least once")
               (is (%settled seen "open.txt") "the readable file: ~S" seen)
               (is (%settled seen "locked/a.txt") "and the folder's file, once listed: ~S" seen))))
      (setf fw::*%list-directory* original))))

(test an-ignore-function-that-signals-at-start-leaves-nothing-running
  "The hub's re-review of #1074: when the first scan signals, here from the caller's own ignore
function, the caller gets no watcher to stop, so WATCH-FOLDER closes its watch and timer itself."
  (let ((dir (aion/fs:make-temporary-directory "folder-watch-test"))
        (loop (uv:make-loop)))
    (unwind-protect
         (progn
           (%write dir "a.txt" "a")
           (signals error
             (fw:watch-folder loop dir (lambda (e) (declare (ignore e)))
                              :ignore (list (lambda (name) (error "refusing ~A" name)))))
           (uv:start-loop-thread loop)
           (sleep 0.2)
           ;; The loop thread's own :ASYNC handle stays; the watcher's are a watch and a timer.
           (is (null (remove-if-not (lambda (h) (and (member (uv:handle-info-kind h) '(:fs-event :timer))
                                                    (uv:handle-info-active h)
                                                    (not (uv:handle-info-closing h))))
                                    (uv:loop-handles loop)))
               "no watch or timer left running: ~S" (uv:loop-handles loop)))
      (uv:close-loop loop)
      (ignore-errors (aion/fs:delete-tree dir)))))

(test a-watch-that-is-not-recursive-does-not-report-a-folder-moved-in
  "The hub's re-review of #1074: with :RECURSIVE NIL a directory event scanned the folder anyway,
though the first scan does not. The control is the same move with a recursive watch, in
a-folder-moved-in-reports-each-file-in-it, and a file at the top level here, which is reported."
  (let ((source (aion/fs:make-temporary-directory "folder-watch-source")))
    (unwind-protect
         (with-watched-folder (dir events :recursive nil)
           (%write (merge-pathnames "batch/" source) "one.txt" "one")
           (uv:rename-path (%native source "batch") (%native dir "batch"))
           (%write dir "top.txt" "top")
           (let ((seen (%wait events (lambda (e) (%settled e "top.txt")))))
             (sleep (* 3 +settle+))
             (setf seen (funcall events))
             (is (equal '((:settled "top.txt" 3)) seen) "only the top-level file: ~S" seen)))
      (ignore-errors (aion/fs:delete-tree source)))))

;;; --- the hub's second review of #1074 -------------------------------------------------------

(defun %subfolder (dir name)
  "The native name of the folder NAME inside DIR, ending in a separator."
  (concatenate 'string (uiop:native-namestring dir) name (string (fw::%separator))))

(test a-folder-whose-name-has-brackets-is-watched-by-that-name
  "A string path was parsed as a Lisp namestring, which took the brackets for a wildcard and
signalled. The string is now used as written."
  (with-watched-folder (dir events :report-existing t
                                   :setup (lambda (d)
                                            (let ((sub (%subfolder d "Photos [2026]")))
                                              (uv:make-directory sub :parents t)
                                              (uv:write-file (concatenate 'string sub "a.txt") "a")))
                                   :path (lambda (d) (%subfolder d "Photos [2026]")))
    (let ((seen (%wait events (lambda (e) (%settled e "a.txt")))))
      (is (equal '((:settled "a.txt" 1)) seen) "~S" seen))))

(defun %pathname-without-separator (native)
  "The pathname UIOP:PARSE-NATIVE-NAMESTRING gives for NATIVE without its trailing separator: the
last folder is then the pathname's name, which is the form UIOP:ENSURE-DIRECTORY-PATHNAME escaped
(#1112)."
  (uiop:parse-native-namestring
   (string-right-trim (if (uiop:os-windows-p) "/\\" "/") native)))

(test a-folder-given-as-a-pathname-whose-name-has-brackets-is-watched-by-that-name
  "Copilot's review of #1109 (#1112): a pathname went through UIOP:ENSURE-DIRECTORY-PATHNAME, which
escaped the brackets, so on Windows Photos ^[2026] was watched and WATCH-FOLDER signalled
FILE-NOT-FOUND."
  (with-watched-folder (dir events :report-existing t
                                   :setup (lambda (d)
                                            (let ((sub (%subfolder d "Photos [2026]")))
                                              (uv:make-directory sub :parents t)
                                              (uv:write-file (concatenate 'string sub "a.txt") "a")))
                                   :path (lambda (d)
                                           (%pathname-without-separator
                                            (%subfolder d "Photos [2026]"))))
    (let ((seen (%wait events (lambda (e) (%settled e "a.txt")))))
      (is (equal '((:settled "a.txt" 1)) seen) "~S" seen))))

#-win32
(test a-folder-given-as-a-pathname-whose-name-has-a-backslash-is-watched-by-that-name
  "As the test above, for w\\z given as a pathname on Linux and macOS, with wz beside it. Only
w\\z's file may be reported (#1112)."
  (with-watched-folder (dir events
                        :report-existing t
                        :setup (lambda (d)
                                 (let ((odd (%subfolder d (format nil "w~Cz" #\\))))
                                   (uv:make-directory odd :parents t)
                                   (uv:write-file (concatenate 'string odd "inside.txt") "in"))
                                 (%write d "wz/other.txt" "other"))
                        :path (lambda (d)
                                (%pathname-without-separator
                                 (%subfolder d (format nil "w~Cz" #\\)))))
    (let ((seen (%wait events (lambda (e) (%settled e "inside.txt")))))
      (sleep (* 2 +settle+))
      (setf seen (funcall events))
      (is (equal '((:settled "inside.txt" 2)) seen) "~S" seen))))

#-win32
(test a-folder-whose-name-has-a-backslash-is-watched-by-that-name
  "On Linux and macOS a string path with a backslash in a folder's name lost the backslash, so
w\z/ was watched as wz/. Both folders exist here, and only w\z's file may be reported."
  (with-watched-folder (dir events
                        :report-existing t
                        :setup (lambda (d)
                                 (let ((odd (%subfolder d (format nil "w~Cz" #\\))))
                                   (uv:make-directory odd :parents t)
                                   (uv:write-file (concatenate 'string odd "inside.txt") "in"))
                                 (%write d "wz/other.txt" "other"))
                        :path (lambda (d) (%subfolder d (format nil "w~Cz" #\\))))
    (let ((seen (%wait events (lambda (e) (%settled e "inside.txt")))))
      (sleep (* 2 +settle+))
      (setf seen (funcall events))
      (is (equal '((:settled "inside.txt" 2)) seen) "~S" seen))))

(test watching-a-folder-that-does-not-exist-signals-and-leaves-nothing-open
  "The hub's review of #1074: the timer made before the watch was left on the loop when the watch
failed, and with the handle freed too early in aion/uv, closing the loop aborted the process."
  (let ((dir (aion/fs:make-temporary-directory "folder-watch-test"))
        (loop (uv:make-loop)))
    (unwind-protect
         (progn
           (signals uv:file-not-found
             (fw:watch-folder loop (%subfolder dir "not-here")
                              (lambda (e) (declare (ignore e)))))
           ;; Open, not only active: the timer is made before the watch and not started, so a
           ;; leaked one is inactive but still open on the loop.
           (is (null (remove-if-not (lambda (h) (and (member (uv:handle-info-kind h)
                                                            '(:fs-event :timer))
                                                    (not (uv:handle-info-closing h))))
                                    (uv:loop-handles loop)))
               "no watch or timer left open: ~S" (uv:loop-handles loop))
           (let ((left-unfreed nil))
             (handler-bind ((uv:loop-left-unfreed
                              (lambda (w) (setf left-unfreed w) (muffle-warning w))))
               (uv:close-loop loop))
             (is (null left-unfreed) "the loop was left unfreed: ~A" left-unfreed)))
      (ignore-errors (uv:close-loop loop))
      (ignore-errors (aion/fs:delete-tree dir)))))

(test an-entry-that-can-never-be-statted-does-not-keep-the-timer-running
  "The hub's review of #1074: a link that loops (ELOOP) stayed :UNKNOWN and pending for good, so
the timer woke every SETTLE/4 seconds forever. It is now taken as missing. The stat of loop.txt is
made to fail with ELOOP."
  (let ((original fw::*%file-info*))
    (unwind-protect
         (progn
           (setf fw::*%file-info*
                 (lambda (path)
                   (if (search "loop.txt" path)
                       (error 'uv:uv-error :code -40 :name "ELOOP" :message "too many links"
                                           :operation :file-info :path path)
                       (funcall original path))))
           (with-watched-folder (dir events :report-existing t
                                            :setup (lambda (d) (%write d "loop.txt" "x")
                                                     (%write d "plain.txt" "plain")))
             (let ((watcher *watcher*))
               (%wait events (lambda (e) (%settled e "plain.txt")))
               (sleep (* 2 +settle+))
               (is (equal '((:settled "plain.txt" 5)) (funcall events)) "~S" (funcall events))
               (is (zerop (hash-table-count (fw::folder-watcher-pending watcher)))
                   "nothing left pending")
               (is-false (fw::folder-watcher-timer-running watcher) "the timer stopped"))))
      (setf fw::*%file-info* original))))

(test a-link-or-an-entry-of-unknown-kind-is-statted-by-a-scan
  "The hub's review of #1074: a scan acted only on files and folders, so a link, or an entry on a
filesystem that does not give the kind, was skipped by a scan but reported from a raw event. The
listing here gives link.txt as a link and odd.txt and odd/ as unknown."
  (let ((original fw::*%list-directory*))
    (unwind-protect
         (progn
           (setf fw::*%list-directory*
                 (lambda (path)
                   (mapcar (lambda (entry)
                             (cond ((string= (car entry) "link.txt") (cons (car entry) :symlink))
                                   ((member (car entry) '("odd.txt" "odd") :test #'string=)
                                    (cons (car entry) :unknown))
                                   (t entry)))
                           (funcall original path))))
           (with-watched-folder (dir events :report-existing t
                                            :setup (lambda (d) (%write d "link.txt" "l")
                                                     (%write d "odd.txt" "oo")
                                                     (%write d "odd/inner.txt" "iii")))
             (let ((seen (%wait events (lambda (e) (= 3 (length e))))))
               (sleep (* 2 +settle+))
               (setf seen (funcall events))
               (is (equal '((:settled "link.txt" 1) (:settled "odd.txt" 2)
                            (:settled "odd/inner.txt" 3))
                          (sort (copy-list seen) #'< :key #'third))
                   "~S" seen))))
      (setf fw::*%list-directory* original))))

;;; --- a file that cannot be read, and stopping --------------------------------------------

(test a-file-that-cannot-be-read-stays-pending-and-does-not-stop-the-others
  "The hub's review of #1074: a stat that fails with anything but not-found, such as a sharing
violation while a writer holds the file on Windows, escaped and stopped every later tick, so no
other file settled. The stat is made to fail for locked.txt for 1.5 s: free.txt settles in the
meantime, and locked.txt settles once it can be read."
  (let ((original fw::*%file-info*)
        ;; Locked until this is set, 1.5 s after the watch is running (the hub's review of #1074:
        ;; set before the setup, the window could be over before the test looked).
        (until nil))
    (unwind-protect
         (progn
           (setf fw::*%file-info*
                 (lambda (path)
                   (if (and (search "locked.txt" path)
                            (or (null until) (< (get-internal-real-time) until)))
                       (error 'uv:permission-denied :code -13 :name "EACCES"
                                                    :message "held by another program"
                                                    :operation :file-info :path path)
                       (funcall original path))))
           (with-watched-folder (dir events)
             (setf until (+ (get-internal-real-time) (* 1.5 internal-time-units-per-second)))
             (%write dir "locked.txt" "held")
             (%write dir "free.txt" "free")
             (let ((seen (%wait events (lambda (e) (%settled e "free.txt")) :timeout 5)))
               (is (%settled seen "free.txt") "the readable file settled: ~S" seen)
               (is (null (%settled seen "locked.txt")) "the held one did not yet: ~S" seen))
             (let ((seen (%wait events (lambda (e) (%settled e "locked.txt")) :timeout 10)))
               (is (equal '(:settled "locked.txt" 4) (first (%settled seen "locked.txt")))
                   "and settled once readable: ~S" seen))))
      (setf fw::*%file-info* original))))

(test stopping-the-watch-stops-its-events
  (with-watched-folder (dir events)
    ;; Captured here: *WATCHER* is bound on this thread, not on the loop's.
    (let ((watcher *watcher*))
      (%on-loop (lambda () (fw:stop-folder-watch watcher))))
    (%write dir "after.txt" "too late")
    (sleep (* 4 +settle+))
    (is (null (funcall events)) "~S" (funcall events))))

(test stopping-from-the-callback-stops-the-rest-of-that-tick
  "The hub's review of #1074: stopping inside the caller's function used to let the rest of the
tick's events through, and then stop a timer already closed."
  (with-watched-folder (dir events :also (lambda (e watcher) (declare (ignore e))
                                           (fw:stop-folder-watch watcher)))
    (dolist (name '("a.txt" "b.txt" "c.txt")) (%write dir name name))
    (sleep (* 4 +settle+))
    (is (= 1 (length (funcall events))) "one event, then stopped: ~S" (funcall events))))

;;; --- subfolders, with one watch each on Linux (#996, step 2) -----------------------------

(defun %subwatch-names (watcher)
  "The subfolders WATCHER has a watch of its own on, sorted, read on the loop thread. Empty on
macOS and Windows, whose watch is recursive."
  (let ((names '()))
    (%on-loop (lambda ()
                (maphash (lambda (prefix w) (declare (ignore w)) (push prefix names))
                         (aion/folder-watch::folder-watcher-subwatches watcher))))
    (sort names #'string<)))

(defun %per-folder-p ()
  (not (or (uiop:os-macosx-p) (uiop:os-windows-p))))

(test a-file-written-later-in-a-subfolder-made-after-the-watch-started-is-reported
  "The subfolder's creation is reported by the watch on its parent, which scans it. The second
file is written after that scan, so only a watch on the subfolder itself can report it; on Linux
that is the watch this step adds."
  (with-watched-folder (dir events)
    (%write dir "made/first.txt" "1")
    (%wait events (lambda (e) (%settled e "made/first.txt")))
    (sleep (* 2 +settle+))
    (%write dir "made/second.txt" "22")
    (let ((seen (%wait events (lambda (e) (%settled e "made/second.txt")))))
      (is (equal '((:settled "made/first.txt" 1) (:settled "made/second.txt" 2)) seen) "~S" seen))
    (when (%per-folder-p)
      (is (equal '("made/") (%subwatch-names *watcher*))))))

(test a-folder-tree-made-and-filled-at-once-is-watched-at-every-depth
  "mkdir -p and a write straight after: the deepest folder can be filled before any watch on it
exists, which the scan after each watch is added covers. A later write at each depth is then
reported by that depth's watch."
  (with-watched-folder (dir events)
    (%write dir "a/b/c/deep.txt" "deep")
    (%wait events (lambda (e) (%settled e "a/b/c/deep.txt")))
    (sleep (* 2 +settle+))
    (dolist (name '("a/one.txt" "a/b/two.txt" "a/b/c/three.txt"))
      (%write dir name name))
    (let ((seen (%wait events (lambda (e) (= 4 (length e))))))
      (is (equal '("a/b/c/deep.txt" "a/b/c/three.txt" "a/b/two.txt" "a/one.txt")
                 (sort (mapcar #'second seen) #'string<))
          "~S" seen))
    (when (%per-folder-p)
      (is (equal '("a/" "a/b/" "a/b/c/") (%subwatch-names *watcher*))))))

(test subfolders-that-exist-at-the-start-are-watched
  (with-watched-folder (dir events :setup (lambda (d) (%write d "old/er/x.txt" "x")))
    (when (%per-folder-p)
      (is (equal '("old/" "old/er/") (%subwatch-names *watcher*))))
    (%write dir "old/er/y.txt" "yy")
    (let ((seen (%wait events (lambda (e) (%settled e "old/er/y.txt")))))
      (is (equal '((:settled "old/er/y.txt" 2)) seen) "~S" seen))))

(test an-ignored-subfolder-gets-no-watch
  (with-watched-folder (dir events :setup (lambda (d)
                                            (%write d ".dropbox.cache/part" "p")
                                            (%write d "kept/k.txt" "k")))
    (when (%per-folder-p)
      (is (equal '("kept/") (%subwatch-names *watcher*))))
    (%write dir ".dropbox.cache/more" "m")
    (%write dir "kept/l.txt" "l")
    (let ((seen (%wait events (lambda (e) (%settled e "kept/l.txt")))))
      (sleep (* 2 +settle+))
      (setf seen (funcall events))
      (is (equal '((:settled "kept/l.txt" 1)) seen) "~S" seen))))

(test a-deleted-or-renamed-subfolder-has-its-watches-closed-and-the-new-name-is-watched
  (with-watched-folder (dir events :setup (lambda (d)
                                            (%write d "gone/inner/x.txt" "x")
                                            (%write d "sub/a.txt" "a")))
    (when (%per-folder-p)
      (is (equal '("gone/" "gone/inner/" "sub/") (%subwatch-names *watcher*))))
    (aion/fs:delete-tree (merge-pathnames "gone/" dir))
    (uv:rename-path (%native dir "sub") (%native dir "moved"))
    (sleep (* 3 +settle+))
    (when (%per-folder-p)
      (is (equal '("moved/") (%subwatch-names *watcher*))
          "the deleted tree's watches and the old name's are closed"))
    (%write dir "moved/new.txt" "new")
    (let ((seen (%wait events (lambda (e) (%settled e "moved/new.txt")))))
      (is (%settled seen "moved/new.txt") "a write under the new name is reported by it: ~S" seen)
      (is (null (%settled seen "sub/new.txt")) "and not under the old name: ~S" seen))))

(test stopping-the-watch-closes-every-subfolder-watch
  "The loop's own handles are read before the loop is closed, since closing it closes whatever is
left: every filesystem watch, the folder's and each subfolder's, must be closing already
(Copilot's review of #1509: a check of the table alone passed with the subfolders' watches left
open)."
  (let ((dir (aion/fs:make-temporary-directory "folder-watch-test"))
        (loop (uv:make-loop)))
    (unwind-protect
         (progn
           (%write dir "p/q/r.txt" "r")
           (let ((watcher (fw:watch-folder loop dir (lambda (e) (declare (ignore e))) :settle +settle+)))
             (is (= (if (%per-folder-p) 2 0)
                    (hash-table-count (aion/folder-watch::folder-watcher-subwatches watcher))))
             (fw:stop-folder-watch watcher)
             (let ((watches (remove :fs-event (uv:loop-handles loop)
                                    :key #'uv:handle-info-kind :test-not #'eq)))
               (is (= (if (%per-folder-p) 3 1) (length watches))
                   "the folder's watch and one for each subfolder: ~S" watches)
               (is (every #'uv:handle-info-closing watches) "every one is closing: ~S" watches))))
      (uv:close-loop loop)
      (ignore-errors (aion/fs:delete-tree dir)))))

(defun %while-the-loop-is-held (function)
  "Call FUNCTION while the watched loop's thread is kept busy, so the events FUNCTION causes are
handled together after it returns, as they are on a loop busy with other work."
  (let ((held (sb-thread:make-semaphore)) (release (sb-thread:make-semaphore)))
    (uv:submit *loop* (lambda ()
                        (sb-thread:signal-semaphore held)
                        (sb-thread:wait-on-semaphore release :timeout 10)))
    (sb-thread:wait-on-semaphore held :timeout 10)
    (unwind-protect (funcall function)
      (sb-thread:signal-semaphore release))))

(test a-subfolder-moved-out-and-replaced-is-watched-at-the-new-folder
  "Copilot's review of #1509: an inotify watch follows the directory, so a subfolder moved out
and replaced by a new one of the same name, before the loop handled either event, kept a watch on
the old directory. A write in the new folder was then missed, and a write in the old one, now
outside the watched folder, was reported under the new one's name."
  (let ((outside (aion/fs:make-temporary-directory "folder-watch-outside")))
    (unwind-protect
         (with-watched-folder (dir events :setup (lambda (d) (%write d "sub/inner/a.txt" "a")))
           (%while-the-loop-is-held
            (lambda ()
              (uv:rename-path (%native dir "sub") (%native outside "old"))
              (ensure-directories-exist (merge-pathnames "sub/inner/" dir))))
           (sleep (* 3 +settle+))
           (when (%per-folder-p)
             (is (equal '("sub/" "sub/inner/") (%subwatch-names *watcher*))))
           (%write outside "old/ghost.txt" "ghost")
           (%write outside "old/inner/ghost.txt" "ghost")
           (%write dir "sub/later.txt" "later")
           (%write dir "sub/inner/deeper.txt" "deeper")
           (%wait events (lambda (e) (and (%settled e "sub/later.txt")
                                          (%settled e "sub/inner/deeper.txt"))))
           (sleep (* 2 +settle+))
           (let ((seen (funcall events)))
             (is (%settled seen "sub/later.txt") "a write in the new folder: ~S" seen)
             (is (%settled seen "sub/inner/deeper.txt") "and in a folder under it: ~S" seen)
             (is (null (or (%settled seen "sub/ghost.txt") (%settled seen "sub/inner/ghost.txt")))
                 "nothing from the old folder: ~S" seen)))
      (ignore-errors (aion/fs:delete-tree outside)))))

(defun %subwatch-handle (watcher prefix)
  "The aion/uv watcher WATCHER keeps on the subfolder PREFIX, read on the loop thread, or NIL."
  (let ((handle nil))
    (%on-loop (lambda ()
                (setf handle (car (gethash prefix (fw::folder-watcher-subwatches watcher))))))
    handle))

(defun %path-parts (native)
  "The components of the native path NATIVE, split at / and also at \\ on Windows."
  (remove "" (uiop:split-string native :separator (if (uiop:os-windows-p) "/\\" "/"))
          :test #'string=))

(test a-subfolder-that-cannot-be-statted-during-a-rescan-keeps-its-watch
  "Copilot's review of #1509: a rescan closed the watch of a subfolder whose stat failed for a
moment, as if the subfolder had gone, and nothing watched it again. The stat of kept/ itself is
made to fail with EACCES during one rescan."
  (let ((original fw::*%file-info*)
        (fail nil))
    (unwind-protect
         (progn
           (setf fw::*%file-info*
                 (lambda (path)
                   (if (and fail (string= "kept" (car (last (%path-parts path)))))
                       (error 'uv:permission-denied :code -13 :name "EACCES"
                                                    :message "not readable now"
                                                    :operation :file-info :path path)
                       (funcall original path))))
           (with-watched-folder (dir events :setup (lambda (d) (%write d "kept/a.txt" "a")))
             (let* ((watcher *watcher*)
                    (before (%subwatch-handle watcher "kept/")))
               (setf fail t)
               (%on-loop (lambda () (fw::%rescan watcher)))
               (setf fail nil)
               (when (%per-folder-p)
                 (is (equal '("kept/") (%subwatch-names watcher)))
                 ;; The same watch, not one closed and made again by the rescan's scan.
                 (is (eq before (%subwatch-handle watcher "kept/")))))
             (%write dir "kept/b.txt" "bb")
             (let ((seen (%wait events (lambda (e) (%settled e "kept/b.txt")))))
               (is (equal '((:settled "kept/b.txt" 2)) seen) "~S" seen))))
      (setf fw::*%file-info* original))))

;;; --- found in review of train 116 ------------------------------------------------------------

(test an-event-on-the-watched-folder-itself-adds-no-watch-and-no-names-with-a-leading-slash
  "Copilot's review of train 116: on Linux, an event about the watched folder itself, such as a
change to its permissions, comes from the folder's own watch with an empty name. That name was
taken for a file in the folder, and %TOUCH scanned the folder as the subfolder \"/\", which put a
second watch on it and on each subfolder, and reported later changes twice, once with a leading
/. The empty-name event is recorded as it arrives, so the test knows it happened; then a write in
the folder and one in a subfolder are each reported once, under their own names."
  (if (not (%per-folder-p))
      (skip "only Linux reports an event on the watched folder itself with an empty name")
      (let ((root-events 0)
            (lock (sb-thread:make-mutex :name "root events")))
        (sb-int:encapsulate 'fw::%on-raw-event 'count-root-events
                            (lambda (function fw events filename &optional (prefix ""))
                              (when (and (equal filename "") (equal prefix ""))
                                (sb-thread:with-mutex (lock) (incf root-events)))
                              (funcall function fw events filename prefix)))
        (unwind-protect
             (with-watched-folder (dir events :setup (lambda (d) (%write d "sub/x.txt" "x")))
               (uiop:run-program (list "chmod" "700" (uiop:native-namestring dir)))
               (loop repeat 100
                     until (plusp (sb-thread:with-mutex (lock) root-events))
                     do (sleep 0.05))
               (is (plusp root-events) "the chmod gave an event on the folder with an empty name")
               (sleep (* 3 +settle+))
               (is (equal '("sub/") (%subwatch-names *watcher*))
                   "no second watch on the folder or its subfolder: ~S" (%subwatch-names *watcher*))
               (%write dir "file.txt" "f")
               (%write dir "sub/y.txt" "yy")
               (%wait events (lambda (e) (and (%settled e "file.txt") (%settled e "sub/y.txt"))))
               (sleep (* 3 +settle+))
               (let ((seen (funcall events)))
                 (is (equal '((:settled "file.txt" 1) (:settled "sub/y.txt" 2))
                            (sort (copy-list seen) #'string< :key #'second))
                     "each file once, under its own name: ~S" seen)
                 (is (notany (lambda (e) (uiop:string-prefix-p "/" (second e))) seen)
                     "no name with a leading /: ~S" seen)))
          (sb-int:unencapsulate 'fw::%on-raw-event 'count-root-events)))))

;;; --- polling (#996, step 3) --------------------------------------------------------------

(defparameter +poll-interval+ 0.2)

(defun %live (kind loop)
  "LOOP's handles of KIND that are active and not closing."
  (remove-if-not (lambda (h) (and (eq kind (uv:handle-info-kind h))
                                   (uv:handle-info-active h)
                                   (not (uv:handle-info-closing h))))
                 (uv:loop-handles loop)))

(defun %timers (loop)
  "All of LOOP's timer handles, active or not. A test that checks cleanup asserts each one is
closing before it closes the loop, since UV:CLOSE-LOOP would close a leaked one itself, and a
timer that was made but never started is not active, so %LIVE cannot see it leak (Copilot's
review of #1512)."
  (remove :timer (uv:loop-handles loop) :key #'uv:handle-info-kind :test-not #'eq))

(test polling-makes-no-filesystem-watch-and-stop-closes-its-timer
  "With :MODE :POLL nothing on the loop is a filesystem watch, so the polling tests below cannot
pass through one. The poll timer is running, and STOP-FOLDER-WATCH closes it."
  (let ((dir (aion/fs:make-temporary-directory "folder-watch-test"))
        (loop (uv:make-loop)))
    (unwind-protect
         (progn
           (%write dir "p/q/r.txt" "r")
           (let ((watcher (fw:watch-folder loop dir (lambda (e) (declare (ignore e)))
                                           :mode :poll :interval +poll-interval+)))
             (is (null (remove :fs-event (uv:loop-handles loop)
                               :key #'uv:handle-info-kind :test-not #'eq))
                 "no filesystem watch: ~S" (uv:loop-handles loop))
             (is (zerop (hash-table-count (fw::folder-watcher-subwatches watcher))))
             (is (= 1 (length (%live :timer loop))) "the poll timer runs: ~S" (uv:loop-handles loop))
             (fw:stop-folder-watch watcher)
             (let ((timers (%timers loop)))
               (is (= 2 (length timers)) "the poll timer and the settle timer: ~S" timers)
               (is (every #'uv:handle-info-closing timers) "stop closes both: ~S" timers))))
      (uv:close-loop loop)
      (ignore-errors (aion/fs:delete-tree dir)))))

(test polling-reports-new-changed-and-removed-files-at-any-depth
  (with-watched-folder (dir events :mode :poll :interval +poll-interval+
                                   :setup (lambda (d) (%write d "old.txt" "o")))
    (%write dir "new.txt" "nn")
    (%write dir "a/b/deep.txt" "ddd")
    (%write dir "old.txt" "oooo")
    (let ((seen (%wait events (lambda (e) (= 3 (length e))))))
      (is (equal '((:settled "a/b/deep.txt" 3) (:settled "new.txt" 2) (:settled "old.txt" 4))
                 (sort (copy-list seen) #'string< :key #'second))
          "~S" seen))
    (delete-file (merge-pathnames "new.txt" dir))
    (let ((seen (%wait events (lambda (e) (= 4 (length e))))))
      (is (equal '(:removed "new.txt" nil) (fourth seen)) "~S" seen))))

(test polling-without-recursive-does-not-look-in-subfolders
  (with-watched-folder (dir events :mode :poll :interval +poll-interval+ :recursive nil)
    (%write dir "sub/inside.txt" "i")
    (%write dir "top.txt" "t")
    (%wait events (lambda (e) (%settled e "top.txt")))
    (sleep (* 4 +poll-interval+))
    (is (equal '((:settled "top.txt" 1)) (funcall events)) "~S" (funcall events))))

(test polling-a-folder-on-a-share-that-refuses-for-a-moment-does-not-report-its-files-removed
  "A poll rescans every INTERVAL, so a share that refuses requests for a moment is met by a poll,
which cannot see the files there and puts them in the pending table as missing. They must not be
reported removed, and then settled again when the share answers. Here the listing of held/, and
the stat of held/ and of every file in it, fail with EACCES for 1.5 s, several polls and settle
periods; free.txt, outside it, is written meanwhile and settles."
  (let ((list-original fw::*%list-directory*)
        (stat-original fw::*%file-info*)
        (until nil))
    (flet ((refused-p (path)
             (and until (< (get-internal-real-time) until)
                  (member "held" (%path-parts path) :test #'string=)))
           (refuse (operation path)
             (error 'uv:permission-denied :code -13 :name "EACCES" :message "not readable now"
                                          :operation operation :path path)))
      (unwind-protect
           (progn
             (setf fw::*%list-directory*
                   (lambda (path)
                     (if (refused-p path) (refuse :list-directory path) (funcall list-original path)))
                   fw::*%file-info*
                   (lambda (path)
                     (if (refused-p path) (refuse :file-info path) (funcall stat-original path))))
             (with-watched-folder (dir events :mode :poll :interval +poll-interval+
                                              :setup (lambda (d) (%write d "held/x.txt" "x")))
               (setf until (+ (get-internal-real-time) (* 1.5 internal-time-units-per-second)))
               (%write dir "free.txt" "f")
               (sleep 2.5)
               (%write dir "held/y.txt" "yy")
               (%wait events (lambda (e) (%settled e "held/y.txt")))
               (sleep (* 2 +settle+))
               (let ((seen (funcall events)))
                 (is (equal '((:settled "free.txt" 1) (:settled "held/y.txt" 2)) seen)
                     "x.txt is neither removed nor reported again: ~S" seen))))
        (setf fw::*%list-directory* list-original
              fw::*%file-info* stat-original)))))

(test polling-reports-a-changed-file-in-a-folder-that-cannot-be-listed
  "While held/ cannot be listed, its files can still be statted, as when a share refuses to list
a folder for a while. A poll does not see held/x.txt, so it stats it, and a change to it is
reported while the listing still fails. Putting it in the pending table as missing instead would
restart its quiet period at every poll, and it would not be reported until the listing works
again (Copilot's review of #1512)."
  (let ((list-original fw::*%list-directory*)
        (until nil))
    (unwind-protect
         (progn
           (setf fw::*%list-directory*
                 (lambda (path)
                   (if (and until (< (get-internal-real-time) until)
                            (member "held" (%path-parts path) :test #'string=))
                       (error 'uv:permission-denied :code -13 :name "EACCES"
                                                    :message "not listable now"
                                                    :operation :list-directory :path path)
                       (funcall list-original path))))
           (with-watched-folder (dir events :mode :poll :interval +poll-interval+
                                            :setup (lambda (d) (%write d "held/x.txt" "x")))
             (setf until (+ (get-internal-real-time) (* 4 internal-time-units-per-second)))
             (sleep (* 2 +poll-interval+))
             (%write dir "held/x.txt" "xxx")
             (let ((seen (%wait events (lambda (e) (%settled e "held/x.txt")) :timeout 3)))
               (is (< (get-internal-real-time) until) "reported while held/ cannot be listed")
               (is (equal '((:settled "held/x.txt" 3)) seen) "~S" seen))))
      (setf fw::*%list-directory* list-original))))

(test polling-a-folder-that-does-not-exist-signals-and-leaves-nothing
  (let ((dir (aion/fs:make-temporary-directory "folder-watch-test"))
        (loop (uv:make-loop)))
    (unwind-protect
         (progn
           (signals uv:file-not-found
             (fw:watch-folder loop (merge-pathnames "absent/" dir) (lambda (e) (declare (ignore e)))
                              :mode :poll :interval +poll-interval+))
           (let ((timers (%timers loop)))
             (is (= 1 (length timers)) "the settle timer was made before the error: ~S" timers)
             (is (every #'uv:handle-info-closing timers) "and is closing: ~S" timers)))
      (uv:close-loop loop)
      (ignore-errors (aion/fs:delete-tree dir)))))

(test the-mode-and-interval-are-checked
  (let ((dir (aion/fs:make-temporary-directory "folder-watch-test"))
        (loop (uv:make-loop)))
    (unwind-protect
         (progn
           (signals type-error
             (fw:watch-folder loop dir (lambda (e) (declare (ignore e))) :mode :auto))
           (signals type-error
             (fw:watch-folder loop dir (lambda (e) (declare (ignore e))) :mode :poll :interval 0)))
      (uv:close-loop loop)
      (ignore-errors (aion/fs:delete-tree dir)))))

;;; --- placeholders (#996, step 4) ---------------------------------------------------------

#+win32
(defun %set-offline (path)
  "Add FILE_ATTRIBUTE_OFFLINE to the file at PATH, which any program may set, so the real
GetFileAttributesW path is tested without a sync client."
  (let ((native (uiop:native-namestring path)))
    (assert (/= 0 (sb-alien:alien-funcall
                   (sb-alien:extern-alien "SetFileAttributesW"
                                          (function sb-alien:int
                                                    (sb-alien:c-string :external-format :utf-16le)
                                                    (sb-alien:unsigned 32)))
                   native
                   (logior #x1000 (aion/fs::%attributes native)))))))

(defun %placeholders-reported (&key mode)
  "Watch a folder holding plain.txt, cloud.txt, offline.txt (with FILE_ATTRIBUTE_OFFLINE set on
Windows), linked.txt and broken.txt, report them all, then remove plain.txt. The hooks make
cloud.txt look like a placeholder: on Windows it becomes a cloud reparse point with
:RECALL-ON-OPEN, which no ordinary program can set and which Windows reports only in a folder's
listing, and on macOS its stat flags gain SF_DATALESS, which chflags cannot set. On Windows
linked.txt becomes a symbolic link, whose own attributes say nothing about its target. Asking for
broken.txt's attributes fails, which only Windows does. Returns each event as (KIND NAME PLACEHOLDER), sorted by name, removals
last."
  (let ((attributes-original fw::*%file-attributes*)
        (stat-original fw::*%file-info*))
    (flet ((named-p (path name) (string= name (car (last (%path-parts path))))))
      (unwind-protect
           (progn
             (setf fw::*%file-attributes*
                   (lambda (path)
                     (cond ((named-p path "broken.txt")
                            (error 'aion/fs:file-attributes-error :pathname path :code 5))
                           ((named-p path "cloud.txt")
                            (values (append '(:reparse-point) (funcall attributes-original path)
                                            '(:recall-on-open))
                                    #x9000001A))
                           ((named-p path "linked.txt")
                            (values (cons :reparse-point (funcall attributes-original path))
                                    #xA000000C))
                           (t (funcall attributes-original path))))
                   fw::*%file-info*
                   (lambda (path)
                     (let ((info (funcall stat-original path)))
                       (if (named-p path "cloud.txt")
                           (let ((copy (copy-structure info)))
                             (setf (uv:file-info-flags copy)
                                   (logior fw::+sf-dataless+ (uv:file-info-flags info)))
                             copy)
                           info))))
             (let ((seen '()) (lock (sb-thread:make-mutex :name "placeholders")))
               (with-watched-folder (dir events :mode (or mode :watch) :interval +poll-interval+
                                                :report-existing t
                                                :setup (lambda (d)
                                                         (dolist (n '("plain.txt" "cloud.txt"
                                                                      "offline.txt" "linked.txt"
                                                                      "broken.txt"))
                                                           (%write d n "data"))
                                                         #+win32 (%set-offline
                                                                  (merge-pathnames "offline.txt" d)))
                                                :also (lambda (e fw)
                                                        (declare (ignore fw))
                                                        (sb-thread:with-mutex (lock)
                                                          (push (list (fw:folder-event-kind e)
                                                                      (fw:folder-event-name e)
                                                                      (fw:folder-event-placeholder e))
                                                                seen))))
                 (%wait events (lambda (e) (= 5 (length e))))
                 (delete-file (merge-pathnames "plain.txt" dir))
                 (%wait events (lambda (e) (= 6 (length e)))))
               (sb-thread:with-mutex (lock)
                 (let ((all (reverse seen)))
                   (append (sort (remove :removed all :key #'first) #'string< :key #'second)
                           (remove :settled all :key #'first))))))
        (setf fw::*%file-attributes* attributes-original
              fw::*%file-info* stat-original)))))

(defun %expected-placeholders ()
  (cond ((uiop:os-windows-p)
         '((:settled "broken.txt" :unknown) (:settled "cloud.txt" t) (:settled "linked.txt" :unknown)
           (:settled "offline.txt" t) (:settled "plain.txt" nil) (:removed "plain.txt" :unknown)))
        ((uiop:os-macosx-p)
         '((:settled "broken.txt" nil) (:settled "cloud.txt" t) (:settled "linked.txt" nil)
           (:settled "offline.txt" nil) (:settled "plain.txt" nil) (:removed "plain.txt" :unknown)))
        (t
         '((:settled "broken.txt" :unknown) (:settled "cloud.txt" :unknown)
           (:settled "linked.txt" :unknown) (:settled "offline.txt" :unknown)
           (:settled "plain.txt" :unknown)
           (:removed "plain.txt" :unknown)))))

(test a-settled-file-says-whether-it-is-a-placeholder
  "PLACEHOLDER is T for a file whose data a sync client has not downloaded, NIL for an ordinary
file, and :UNKNOWN where the OS gives no way to tell (Linux), where the check failed, and for a
removal, and on Windows for a symbolic link. offline.txt has the real FILE_ATTRIBUTE_OFFLINE on
Windows, read through the real directory-listing query."
  (let ((seen (%placeholders-reported)))
    (is (equal (%expected-placeholders) seen) "~S" seen)))

(test a-polled-file-says-whether-it-is-a-placeholder
  (let ((seen (%placeholders-reported :mode :poll)))
    (is (equal (%expected-placeholders) seen) "~S" seen)))

(test the-placeholder-attributes-are-the-cloud-and-offline-bits
  "The two recall bits cannot be set by an ordinary program, so their decoding is checked here
against the values in the Windows headers: FILE_ATTRIBUTE_RECALL_ON_OPEN #x40000,
FILE_ATTRIBUTE_PINNED #x80000, FILE_ATTRIBUTE_UNPINNED #x100000,
FILE_ATTRIBUTE_RECALL_ON_DATA_ACCESS #x400000."
  (is (equal '(:offline :recall-on-open :pinned :unpinned :recall-on-data-access)
             (aion/fs::%attribute-names #x5C1000)))
  (is (subsetp fw::+placeholder-attributes+ (aion/fs::%attribute-names #x441000))))
