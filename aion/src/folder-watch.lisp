;;;; folder-watch.lisp --- watching a folder for files that have settled, over aion/uv (#996).
;;;;
;;;; aion/uv's WATCH reports what the operating system reports: one save can arrive as one to
;;;; three events, the filename can be NIL, and nothing says when a file has finished being
;;;; written. An app that imports files from a folder a sync client writes to (Dropbox, OneDrive,
;;;; Google Drive, Proton Drive) needs to know when a file is complete, and needs to skip the
;;;; temporary and conflict files those clients and editors leave. This system does both, so each
;;;; app does not write its own debouncer, and none of them reads a half-written file.
;;;;
;;;; WHAT A CALLER GETS. WATCH-FOLDER calls the caller's function, on the loop thread, with one
;;;; FOLDER-EVENT per change: :SETTLED when a file exists and its size and modification time have
;;;; not changed for SETTLE seconds, and :REMOVED when a file that was reported :SETTLED has been
;;;; gone for that long. A file created and deleted before it settled is not reported at all. A
;;;; rename is :REMOVED for the old name and :SETTLED for the new one. Directories themselves are
;;;; not reported: a folder moved into the watched folder reports each file in it, and a folder
;;;; deleted or moved out reports :REMOVED for each reported file that was in it. A writer that
;;;; pauses for longer than SETTLE is reported when it pauses, and reported again when it
;;;; finishes, because nothing outside the writer can tell a pause from the end.
;;;;
;;;; HOW A FILE SETTLES. A raw event that names a file puts it in the pending table with its size
;;;; and modification time. A raw event that names a directory scans it and puts each file in the
;;;; table; one that names a path now missing also puts every reported file under that path in
;;;; the table. A raw event with no filename rescans the folder, and every file that differs from
;;;; what was last reported is put in the table. A repeating aion/uv timer stats each pending
;;;; file: a change, or a new raw event for it, starts its quiet period again, and a file quiet
;;;; for SETTLE seconds is reported. A file that cannot be read at the moment (a sharing
;;;; violation while a writer holds it on Windows, EACCES, EPERM) stays pending and its quiet
;;;; period starts again. The size and modification time of each reported file are remembered,
;;;; so the several raw events of one save, or an event for a file that did not change, report
;;;; nothing new. A missing file is treated the same way, so a save that writes a temporary file
;;;; and renames it over the target, which leaves the target missing for a moment, is one :SETTLED
;;;; and no :REMOVED. The timer stops when the table is empty.
;;;;
;;;; aion/uv's FILE-INFO gives the modification time in whole seconds. A file rewritten with the
;;;; same size within the same second as the stat that reported it is therefore not reported
;;;; again, unless a later change differs. With SETTLE of a second or more this cannot happen,
;;;; since a file is reported at least SETTLE seconds after its last change.
;;;;
;;;; NAMES AND CASE. On Windows and macOS, whose usual volumes ignore case, two names that differ
;;;; only in case are one file here, so renaming a.txt to A.txt reports nothing. A volume set up
;;;; to be case-sensitive there is still treated as ignoring case. On Linux case counts.
;;;;
;;;; THE IGNORE FILTER. Each pattern is a string, with * and ? as wildcards, matched without case
;;;; against each component of the file's path relative to the watched folder, or a function of
;;;; that relative path. A pattern that matches a directory therefore ignores everything under
;;;; it, and a scan does not descend into it. +SYNC-LITTER+ is the default list.
;;;;
;;;; SUBFOLDERS ON LINUX. libuv's watch is recursive on macOS and Windows. On Linux inotify watches
;;;; one directory, so a recursive watch there keeps one aion/uv watch for each subfolder that is
;;;; not ignored (#996, step 2). A subfolder's watch is added before the subfolder is listed, so
;;;; a file created in it between its creation and its watch is found by that listing, and one
;;;; created after is reported by the watch. That covers a folder created and filled at once, as
;;;; by mkdir -p and a write, at any depth. A subfolder that goes missing has its watch, and the
;;;; watches under it, closed. An inotify watch follows the directory, not its name, so a
;;;; subfolder moved out of the watched folder and replaced by a new one of the same name would
;;;; keep a watch on the old directory, and its files would be reported under the new one's name.
;;;; Two things prevent that (Copilot's review of #1509). Each watch records the inode of the
;;;; directory it was made for, and a scan that finds a different inode at that name closes the
;;;; watch, and those under it, and watches the new directory. And when the watched directory
;;;; itself is moved or deleted, its own watch reports an event with an empty name, after which
;;;; the same is done; this also covers a new directory that was given the deleted one's inode.
;;;; A subfolder whose state cannot be read for a moment keeps its watch. A subfolder that cannot
;;;; be watched, for example when the inotify watch limit (fs.inotify.max_user_watches) is
;;;; reached, is recorded once with AION/UV:NOTE-CALLBACK-ERROR, and is tried again the next time
;;;; it is scanned; meanwhile its files are seen only by scans.
;;;;
;;;; POLLING (#996, step 3). With :MODE :POLL there is no watch: a second timer rescans the whole
;;;; folder every INTERVAL seconds, as a raw event with no filename does, and the files found
;;;; settle and are reported exactly as above. Each poll lists every folder and stats every file
;;;; that is not ignored, so its cost grows with the size of the tree; INTERVAL sets the trade
;;;; between that cost and how soon a change is seen. A reported file in a folder that cannot be
;;;; listed during a poll, as on a share that refuses a request for a moment, is statted instead:
;;;; it is reported removed only if the stat says it does not exist, a change to it is reported as
;;;; usual, and a stat that fails in another way keeps it pending, as above.
;;;;
;;;; Polling is used only when the caller asks for it. On network shares, some FUSE mounts and
;;;; virtualised paths, a watch registers and then never reports anything, without an error. On
;;;; Linux such filesystems typically report a change made through this machine's own mount and
;;;; miss one made by another machine or by the server, so a test that writes a file and waits
;;;; for its event would pass on exactly the folders it is meant to catch. Writing that test
;;;; file would also put a file in the caller's folder, which a sync client then uploads. Picking
;;;; by filesystem type instead needs a list of types that is right on every OS and every
;;;; version of each client, and aion/uv does not expose the type. The app knows which of its
;;;; folders are on a share, so it chooses.
;;;;
;;;; PLACEHOLDERS (#996, step 4). A sync client can keep a file in the folder whose data is still
;;;; in the cloud, and download it when the file is opened or read; reading every such file can
;;;; pull a whole archive over a metered connection. The watcher never opens a file: it lists
;;;; folders and stats files. When a file settles it also reads the file's metadata to fill in
;;;; FOLDER-EVENT-PLACEHOLDER, so the caller can leave a placeholder unread:
;;;;   Windows  T when its attributes include :OFFLINE, :RECALL-ON-OPEN or :RECALL-ON-DATA-ACCESS,
;;;;            read from its folder's listing (AION/FS:DIRECTORY-ENTRY-ATTRIBUTES, which opens
;;;;            nothing), since Windows reports RECALL_ON_OPEN only there. A symbolic link or
;;;;            other reparse point that is not a cloud file gives :UNKNOWN: its attributes are
;;;;            its own, and the stat that settled it followed it to a target this does not check
;;;;            (Copilot's review of #1515).
;;;;   macOS    T when its stat flags include SF_DATALESS, which File Provider clients set on a
;;;;            file whose data is not on disk. The stat follows a link, so a link to such a file
;;;;            gives T.
;;;;   Linux    :UNKNOWN. On-demand sync clients there are FUSE mounts, each with its own
;;;;            convention, and the kernel reports nothing common to them.
;;;; It is NIL when the check ran and found an ordinary file, and :UNKNOWN when the check failed.
;;;; A :REMOVED event has :UNKNOWN, since there is no file left to ask.

(cl:defpackage #:aion/folder-watch
  (:use #:cl)
  (:local-nicknames (#:uv #:aion/uv))
  (:documentation "Watching a folder for files that have settled, with an ignore filter for the
files sync clients and editors leave behind (#996). Built on aion/uv's WATCH and timers.")
  (:export #:watch-folder #:stop-folder-watch #:folder-watcher
           #:folder-event #:folder-event-kind #:folder-event-path #:folder-event-name
           #:folder-event-size #:folder-event-modified #:folder-event-placeholder
           #:+sync-litter+ #:ignored-p #:glob-match-p))

(in-package #:aion/folder-watch)

;;; --- the ignore filter --------------------------------------------------------------------

(defparameter +sync-litter+
  `(;; Dropbox: conflicted copies, named "name (Someone's conflicted copy 2026-11-01).ext", and
    ;; selective sync conflicts, "name (Selective Sync Conflict).ext"; its marker files, and the
    ;; cache that holds partial downloads.
    "* (*conflicted copy*" "* (Selective Sync Conflict*" ".dropbox" ".dropbox.attr"
    ".dropbox.cache"
    ;; OneDrive and Office: Office's owner file ~$name.docx, and temporary files.
    "~$*" "*.tmp"
    ;; Google Drive's staging folders.
    ".tmp.drivedownload" ".tmp.driveupload"
    ;; Partial browser downloads, which Proton Drive refuses to sync. Proton Drive documents no
    ;; temporary names of its own (#996's review of #1074).
    "*.crdownload" "*.download" "*.partial"
    ;; Editors: vim's swap files and its write probe 4913, Emacs backups, LibreOffice locks.
    "*.swp" "*.swx" "*~" "4913" ".~lock.*#"
    ;; The operating systems' own: macOS's folder and resource-fork files and a folder's custom
    ;; icon ("Icon" and a carriage return), and Windows's folder settings and thumbnails.
    ".DS_Store" "._*" ,(format nil "Icon~C" #\Return) "desktop.ini" "Thumbs.db")
  "The default ignore patterns: files that sync clients, editors and operating systems write
next to the files an app wants. See this file's header for how a pattern is matched.")

(defun glob-match-p (pattern name)
  "Whether NAME matches PATTERN, where * matches any run of characters (or none) and ? any one
character. Compared without case. The greedy match that remembers the last *, so the time is
at most the product of the two lengths, whatever the pattern."
  (let ((pn (length pattern)) (nn (length name))
        (p 0) (n 0) (star nil) (mark 0))
    (loop while (< n nn)
          do (cond ((and (< p pn) (char= (char pattern p) #\*))
                    (setf star p mark n)
                    (incf p))
                   ((and (< p pn) (or (char= (char pattern p) #\?)
                                      (char-equal (char pattern p) (char name n))))
                    (incf p) (incf n))
                   (star
                    (setf p (1+ star))
                    (incf mark)
                    (setf n mark))
                   (t (return-from glob-match-p nil))))
    (loop while (and (< p pn) (char= (char pattern p) #\*)) do (incf p))
    (= p pn)))

(defun %components (name)
  "NAME, a path relative to the watched folder with / between components, as a list."
  (loop with start = 0
        for slash = (position #\/ name :start start)
        collect (subseq name start slash)
        while slash do (setf start (1+ slash))))

(defun ignored-p (name patterns)
  "Whether NAME, a path relative to the watched folder with / between components, is ignored by
PATTERNS: a string pattern that matches any one of its components, or a function pattern that
returns true for NAME."
  (let ((parts (%components name)))
    (some (lambda (pattern)
            (if (functionp pattern)
                (funcall pattern name)
                (some (lambda (part) (glob-match-p pattern part)) parts)))
          patterns)))

(defun %patterns (ignore)
  "IGNORE as a list of patterns: :DEFAULTS is +SYNC-LITTER+, and :DEFAULTS inside a list adds it."
  (cond ((eq ignore :defaults) +sync-litter+)
        ((listp ignore)
         (loop for p in ignore
               if (eq p :defaults) append +sync-litter+
               else if (or (stringp p) (functionp p)) collect p
               else do (error "aion/folder-watch: an ignore pattern is a string or a function, not ~S" p)))
        (t (error "aion/folder-watch: IGNORE is :DEFAULTS or a list of patterns, not ~S" ignore))))

;;; --- events and the watcher ---------------------------------------------------------------

(defstruct folder-event
  "One change WATCH-FOLDER reports. KIND is :SETTLED or :REMOVED. PATH is the file's native
path, and NAME the path relative to the watched folder with / between components. SIZE and
MODIFIED (a universal time) come from the stat that settled the file, and are NIL for :REMOVED.
PLACEHOLDER, for :SETTLED, is T when the file is a sync client's placeholder whose data has not
been downloaded, NIL when it is an ordinary file, and :UNKNOWN when this OS gives no way to tell
or the check failed; the header says how each OS is checked. It is :UNKNOWN for :REMOVED."
  kind path name size modified (placeholder :unknown))

(defun %case-blind-p () (or (uiop:os-windows-p) (uiop:os-macosx-p)))

(defun %table ()
  "A table keyed by relative name: EQUALP, which ignores case, where names do (this file's
header)."
  (make-hash-table :test (if (%case-blind-p) #'equalp #'equal)))

(defstruct (folder-watcher (:constructor %make-folder-watcher))
  loop root function settle patterns recursive
  watcher timer
  poller                ; with :MODE :POLL, the timer that rescans the folder; else NIL
  ;; True when the watch is recursive and the OS watch is not (Linux): each subfolder then has
  ;; its own watch, in SUBWATCHES, keyed by its relative name ending in /.
  per-folder
  (subwatches (%table)) ; folder prefix -> (aion/uv watcher . inode of the folder it watches)
  (unwatched (%table))  ; folder prefix -> T, after a watch on it failed
  (pending (%table))    ; name -> %pending
  (reported (%table))   ; name -> (size . mtime) last reported
  (unlisted (%table))   ; folder prefix -> T, while it cannot be listed
  (timer-running nil)
  (stopped nil))

(defstruct %pending
  state          ; (size . mtime), :missing or :unknown
  changed-at)    ; internal real time of the last change or raw event

(defconstant +unix-epoch+ (encode-universal-time 0 0 0 1 1 1970 0))

(defvar *%file-info* #'uv:file-info
  "The function %STATE stats a path with. For a test only, which sets it globally, since %STATE
runs on the loop thread, to make a stat fail as a file held open by another program does.")

(defvar *%file-attributes* #'aion/fs:directory-entry-attributes
  "The function %PLACEHOLDER asks for a path's Windows attributes and reparse tag with. For a test
only, which sets it globally, to give a file the attributes a sync client sets on a placeholder.")

(defconstant +sf-dataless+ #x40000000
  "The macOS stat flag for a file whose data is not on disk (sys/stat.h, SF_DATALESS).")

(defparameter +placeholder-attributes+ '(:offline :recall-on-open :recall-on-data-access)
  "The Windows attributes that mark a file whose data a sync client has not downloaded.")

(defun %placeholder (fw name)
  "T when NAME is a placeholder whose data a sync client has not downloaded, NIL when it is not,
and :UNKNOWN when this OS gives no way to tell or the check fails. Opens nothing."
  (handler-case
      (cond ((uiop:os-windows-p)
             (multiple-value-bind (attributes tag) (funcall *%file-attributes* (%native fw name))
               (cond ((and (member :reparse-point attributes)
                           (not (eq :cloud (aion/fs:reparse-tag-kind tag))))
                      :unknown)
                     ((intersection +placeholder-attributes+ attributes) t)
                     (t nil))))
            ((uiop:os-macosx-p)
             (logtest +sf-dataless+ (uv:file-info-flags (funcall *%file-info* (%native fw name)))))
            (t :unknown))
    (error () :unknown)))

(defun %separator () (if (uiop:os-windows-p) #\\ #\/))

(defun %native (fw name)
  (concatenate 'string (folder-watcher-root fw) (substitute (%separator) #\/ name)))

(defun %under-p (name prefix)
  "Whether NAME is under the folder PREFIX, which ends in /."
  (and (> (length name) (length prefix))
       (if (%case-blind-p)
           (string-equal prefix name :end2 (length prefix))
           (string= prefix name :end2 (length prefix)))))

(defun %state (fw name)
  "NAME's current (SIZE . MTIME), :MISSING, :DIRECTORY, or :UNKNOWN when it cannot be read now:
any other libuv error, such as a sharing violation or EACCES. :UNKNOWN keeps the file pending
rather than stopping the watcher (the hub's review of #1074)."
  (handler-case
      (let ((info (funcall *%file-info* (%native fw name))))
        (if (eq (uv:file-info-kind info) :file)
            (cons (uv:file-info-size info) (uv:file-info-mtime info))
            :directory))
    (uv:file-not-found () :missing)
    (uv:not-a-directory () :missing)
    ;; A link that loops, or a name too long, will not become readable by waiting, and as
    ;; :UNKNOWN it would keep the timer waking for good (the hub's review of #1074).
    (uv:uv-error (e)
      (if (member (uv:uv-error-name e) '("ELOOP" "ENAMETOOLONG") :test #'equal)
          :missing
          :unknown))))

(defun %now () (get-internal-real-time))

(defun %quiet-p (fw pending)
  (>= (- (%now) (%pending-changed-at pending))
      (* (folder-watcher-settle fw) internal-time-units-per-second)))

(defun %tick-ms (fw)
  (max 50 (round (* 1000 (folder-watcher-settle fw)) 4)))

(defun %ensure-timer (fw)
  "Start the timer unless it is running or the watch is stopped. WATCH-FOLDER makes the timer
before its first scan, so a file that scan puts in the pending table starts it."
  (when (and (folder-watcher-timer fw)
             (not (folder-watcher-timer-running fw))
             (not (folder-watcher-stopped fw)))
    (setf (folder-watcher-timer-running fw) t)
    (uv:start-timer (folder-watcher-timer fw) :after (%tick-ms fw) :every (%tick-ms fw))))

(defun %pend (fw name state)
  "Put NAME in the pending table with STATE, starting its quiet period again."
  (let ((pending (gethash name (folder-watcher-pending fw))))
    (if pending
        (setf (%pending-state pending) state
              (%pending-changed-at pending) (%now))
        (setf (gethash name (folder-watcher-pending fw))
              (make-%pending :state state :changed-at (%now)))))
  (%ensure-timer fw))

(defvar *%list-directory* #'uv:list-directory
  "The function %LIST lists a folder with. For a test only, which sets it globally, to make a
listing fail as an unreadable folder's does.")

(defun %list (fw prefix)
  "The entries of the folder PREFIX. A folder that has gone, or is no longer a folder, has none:
it changed while it was being looked at, and its own event follows. Any other failure, such as
EACCES on a subfolder, is not taken for an empty folder (Copilot's review of #1074), and is not
signalled either, which would let one unreadable folder stop the watch: the folder goes in the
pending table as :UNKNOWN, so each tick tries it again, and its files are reported once it can be
listed. The first failure for a folder is recorded with AION/UV:NOTE-CALLBACK-ERROR, once, so a
folder that stays unreadable is visible without one record per tick."
  (handler-case
      (prog1 (funcall *%list-directory* (%native fw prefix))
        (remhash prefix (folder-watcher-unlisted fw)))
    (uv:file-not-found () '())
    (uv:not-a-directory () '())
    (uv:uv-error (e)
      (unless (gethash prefix (folder-watcher-unlisted fw))
        (setf (gethash prefix (folder-watcher-unlisted fw)) t)
        (uv:note-callback-error e))
      (unless (string= prefix "")
        (%pend fw (subseq prefix 0 (1- (length prefix))) :unknown))
      '())))

(defun %scan (fw function &optional (prefix ""))
  "Call FUNCTION with the relative name of every regular file under the folder PREFIX (relative to
the watched folder, ending in /, or empty for the folder itself) that is not ignored, descending
into subfolders that are not ignored when the watch is recursive. On Linux a subfolder's watch is
added before it is listed (this file's header)."
  (unless (string= prefix "") (%watch-subfolder fw prefix))
  (let ((entries (%list fw prefix)))
    (dolist (entry entries)
      (let ((name (concatenate 'string prefix (car entry))))
        (unless (ignored-p name (folder-watcher-patterns fw))
          (case (cdr entry)
            (:file (funcall function name))
            (:directory (when (folder-watcher-recursive fw)
                          (%scan fw function (concatenate 'string name "/"))))
            ;; A link, or an entry whose kind the filesystem did not give, is statted, as a raw
            ;; event's name is (the hub's review of #1074). A link to a folder is not followed,
            ;; because links can form a loop; a folder of unknown kind is.
            ((:symlink :unknown)
             (let ((state (%state fw name)))
               (cond ((eq state :directory)
                      (when (and (eq (cdr entry) :unknown) (folder-watcher-recursive fw))
                        (%scan fw function (concatenate 'string name "/"))))
                     ((eq state :missing))
                     (t (funcall function name)))))))))))

(defun %consider (fw name state)
  "Put NAME in the pending table with STATE, unless nothing has changed: it is pending already with
that state, or it is not pending and STATE is what was last reported. A scan of a folder, and a
rescan after an event with no filename, use this, so they do not restart the quiet period of a
file still settling or put back every unchanged file in a folder (Copilot's and the hub's
reviews of #1074)."
  (let ((pending (gethash name (folder-watcher-pending fw))))
    (unless (if pending
                (equal state (%pending-state pending))
                (equal state (gethash name (folder-watcher-reported fw))))
      (%pend fw name state))))

(defun %touch (fw name)
  "Note that NAME may have changed. A file goes in the pending table. A directory is scanned and
each file in it goes in the table, which is how a folder moved in is reported. A missing path
also puts in the table every reported file under it, which is how a folder deleted or moved out
reports :REMOVED for its files (the hub's review of #1074)."
  (let ((state (%state fw name)))
    (cond ((eq state :directory)
           (remhash name (folder-watcher-pending fw))
           ;; A watch that is not recursive does not look inside subfolders, as its first scan
           ;; does not (the hub's re-review of #1074).
           (when (folder-watcher-recursive fw)
             (%scan fw (lambda (file) (%consider fw file (%state fw file)))
                    (concatenate 'string name "/"))))
          (t
           (%pend fw name state)
           (when (eq state :missing)
             (let ((prefix (concatenate 'string name "/")))
               (%unwatch-under fw prefix)
               (maphash (lambda (reported value) (declare (ignore value))
                          (when (%under-p reported prefix) (%pend fw reported :missing)))
                        (folder-watcher-reported fw))))))))

(defun %emit (fw kind name &optional state)
  "Call the caller's function, unless the watch was stopped. An error it signals is recorded
as a callback error and costs only this event."
  (unless (folder-watcher-stopped fw)
    (handler-case
        (funcall (folder-watcher-function fw)
                 (make-folder-event :kind kind :path (%native fw name) :name name
                                    :size (and (consp state) (car state))
                                    :modified (and (consp state) (+ +unix-epoch+ (cdr state)))
                                    :placeholder (if (eq kind :settled)
                                                     (%placeholder fw name)
                                                     :unknown)))
      (error (e) (uv:note-callback-error e)))))

(defun %tick (fw)
  "The timer's work: stat each pending file, and report each one that has been quiet for the
settle period. The table is brought up to date first, and the events are sent after, so an
error from the caller's function cannot leave the table half changed."
  (when (folder-watcher-stopped fw) (return-from %tick))
  (let ((pending (folder-watcher-pending fw))
        (reported (folder-watcher-reported fw))
        (done '()) (directories '()) (events '()))
    (maphash (lambda (name entry)
               (let ((state (%state fw name)))
                 (cond ((eq state :directory) (push name done) (push name directories))
                       ((eq state :unknown)
                        (setf (%pending-state entry) :unknown
                              (%pending-changed-at entry) (%now)))
                       ((not (equal state (%pending-state entry)))
                        (setf (%pending-state entry) state
                              (%pending-changed-at entry) (%now)))
                       ((%quiet-p fw entry)
                        (push name done)
                        (cond ((eq state :missing)
                               (when (nth-value 1 (gethash name reported))
                                 (remhash name reported)
                                 (push (list :removed name) events)))
                              ((not (equal state (gethash name reported)))
                               (setf (gethash name reported) state)
                               (push (list :settled name state) events)))))))
             pending)
    (dolist (name done) (remhash name pending))
    ;; A pending name that turned out to be a directory: scan it, as a raw event for it does.
    ;; %TOUCH does nothing more for it when the watch is not recursive.
    (dolist (name directories) (%touch fw name))
    (dolist (event (nreverse events))
      (apply #'%emit fw event))
    (when (and (zerop (hash-table-count pending))
               (folder-watcher-timer-running fw)
               (not (folder-watcher-stopped fw)))
      (setf (folder-watcher-timer-running fw) nil)
      (uv:stop-timer (folder-watcher-timer fw)))))



(defun %rescan (fw)
  "A raw event with no filename, or a poll: something under the folder may have changed. Every
file whose state differs from what was last reported, and every reported file now missing, goes
in the pending table, without restarting the quiet period of one already there unchanged. A
reported file the scan did not see, because it is gone or because its folder could not be listed,
is statted, and goes in the table with what the stat found: :MISSING, its size and time, or
:UNKNOWN when it cannot be read. Putting it in as :MISSING without the stat would restart its
quiet period at every poll while its folder cannot be listed, since %TICK then finds it there, so
a changed file in that folder would never be reported (Copilot's review of #1512)."
  (let ((seen (%table))
        (reported (folder-watcher-reported fw))
        (stale '()))
    ;; A subfolder's watch is closed when the subfolder is gone or is another directory now, and
    ;; kept when its state cannot be read, since then nothing says it changed (Copilot's review
    ;; of #1509). This comes before the scan, which watches a replacement.
    (maphash (lambda (prefix entry)
               (let ((identity (%folder-identity fw prefix)))
                 (unless (or (eq identity :unknown) (eql identity (cdr entry)))
                   (push prefix stale))))
             (folder-watcher-subwatches fw))
    (dolist (prefix stale) (%unwatch-under fw prefix))
    (%scan fw (lambda (name)
                (setf (gethash name seen) t)
                (%consider fw name (%state fw name))))
    (maphash (lambda (name state) (declare (ignore state))
               (unless (gethash name seen) (%consider fw name (%state fw name))))
             reported)))

(defun %on-raw-event (fw events filename &optional (prefix ""))
  "A raw event from the watch on the folder PREFIX: the watched folder itself for \"\", or on
Linux one of its subfolders, whose watch reports names relative to that subfolder."
  (unless (folder-watcher-stopped fw)
    (cond
      ;; On Linux, an event with an empty name from the watch on the folder itself is about the
      ;; folder, for the reason given for a subfolder below. Taken as a name, "" made %TOUCH scan
      ;; the folder as the subfolder "/", which put a second watch on it and reported every file
      ;; twice, once with a leading / (Copilot's review of train 116). A rescan finds what changed.
      ((or (null filename) (and (string= filename "") (string= prefix "")))
       (%rescan fw))
      ;; On Linux, an event with an empty name from a subfolder's watch is about the subfolder
      ;; itself: libuv gives the last component of the watched path, and that path ends in /.
      ;; A rename event means it was moved or deleted, so the watch follows a directory that is
      ;; no longer at that name: close it and those under it, and look at the name again. A
      ;; change event, to the folder's own attributes, says nothing about the files in it.
      ((and (string= filename "") (string/= prefix ""))
       (when (member :rename events)
         (%unwatch-under fw prefix)
         (%touch fw (subseq prefix 0 (1- (length prefix))))))
      (t
        ;; Windows reports a file under a subfolder of a recursive watch with backslashes.
        ;; Elsewhere a backslash is an ordinary character in a name (Copilot's review of #1074).
        (let ((name (concatenate 'string prefix
                                 (if (uiop:os-windows-p) (substitute #\/ #\\ filename) filename))))
          (unless (ignored-p name (folder-watcher-patterns fw))
            (%touch fw name)))))))

(defun %folder-identity (fw prefix)
  "The inode of the subfolder PREFIX; :MISSING when it has gone or is not a folder; :UNKNOWN when
it cannot be read now."
  (handler-case
      (let ((info (funcall *%file-info* (%native fw prefix))))
        (if (eq (uv:file-info-kind info) :directory)
            (uv:file-info-inode info)
            :missing))
    (uv:file-not-found () :missing)
    (uv:not-a-directory () :missing)
    (uv:uv-error () :unknown)))

(defun %watch-subfolder (fw prefix)
  "On Linux, for a recursive watch, start a watch on the subfolder PREFIX unless it has one on the
same directory. A watch on another directory, one moved away and replaced at that name, is
closed first, with those under it. A subfolder that has gone, or is no longer a folder, is not
watched; its own event follows. Any other failure, such as the inotify watch limit, is recorded
once and does not stop the watch: the subfolder is tried again the next time it is scanned."
  (when (and (folder-watcher-per-folder fw) (not (folder-watcher-stopped fw)))
    ;; The inode is read before the watch is made. If the folder is replaced in between, the
    ;; recorded inode is the old one, and the next scan watches the folder again, rather than
    ;; keeping a watch whose recorded inode matches while it watches another folder.
    (let ((identity (%folder-identity fw prefix))
          (entry (gethash prefix (folder-watcher-subwatches fw))))
      (unless (or (eq identity :missing)
                  (and entry (or (eq identity :unknown) (eql identity (cdr entry)))))
        (when entry (%unwatch-under fw prefix))
        (handler-case
            (progn
              (setf (gethash prefix (folder-watcher-subwatches fw))
                    (cons (uv:watch (folder-watcher-loop fw) (%native fw prefix)
                                    (lambda (events filename watcher)
                                      (declare (ignore watcher))
                                      (%on-raw-event fw events filename prefix)))
                          (and (integerp identity) identity)))
              (remhash prefix (folder-watcher-unwatched fw)))
          (uv:file-not-found () nil)
          (uv:not-a-directory () nil)
          (uv:uv-error (e)
            (unless (gethash prefix (folder-watcher-unwatched fw))
              (setf (gethash prefix (folder-watcher-unwatched fw)) t)
              (uv:note-callback-error e))))))))

(defun %unwatch-under (fw prefix)
  "Close the watches on the subfolder PREFIX and on every subfolder under it."
  (let ((closing '()))
    (maphash (lambda (key entry)
               (when (or (if (%case-blind-p) (string-equal key prefix) (string= key prefix))
                         (%under-p key prefix))
                 (push (cons key (car entry)) closing)))
             (folder-watcher-subwatches fw))
    (loop for (key . watcher) in closing
          do (remhash key (folder-watcher-subwatches fw))
             (uv:close-handle watcher))))

(defun %root (path)
  "PATH as a native directory string ending in a separator. A string is used as written, and a
pathname is given its native name, both through AION/UV:NATIVE-PATH; a separator is added when
the name does not end in one. Neither goes through UIOP:ENSURE-DIRECTORY-PATHNAME. For a string
that parses it as a Lisp namestring, which dropped a backslash on Linux and macOS and took brackets
for a wildcard (the hub's review of #1074). For a pathname whose last folder is in its name, such
as one parsed from /tmp/Photos [2026] with no trailing separator, it takes that name from
FILE-NAMESTRING, which escapes the brackets, so another folder was watched (#1112)."
  (let ((native (uv:native-path path)))
    (if (and (plusp (length native))
             (let ((last (char native (1- (length native)))))
               (or (char= last #\/) (and (uiop:os-windows-p) (char= last #\\)))))
        native
        (concatenate 'string native (string (%separator))))))

(defun watch-folder (loop path function &key (recursive t) (settle 1.5) (ignore :defaults)
                                              report-existing (mode :watch) (interval 2))
  "Watch the folder PATH on LOOP and call FUNCTION, on the loop thread, with a FOLDER-EVENT for
each file that settles or is removed; see this file's header. Returns a FOLDER-WATCHER for
STOP-FOLDER-WATCH.

SETTLE is the number of seconds a file's size and modification time must stay the same before
it is reported. IGNORE is :DEFAULTS (+SYNC-LITTER+) or a list of patterns, strings or functions
of the relative name, which may include :DEFAULTS. RECURSIVE watches subfolders too: through the
operating system's recursive watch on macOS and Windows, and on Linux with one watch for each
subfolder (see this file's header). A folder in it that
cannot be listed is tried again on each tick, and its files are reported once it can be. With
REPORT-EXISTING, every file already in the folder is reported once it is quiet for SETTLE
seconds; otherwise those files are only remembered, and reported when they change. A folder
that does not exist signals AION/UV:FILE-NOT-FOUND, and nothing is left on the loop.

MODE is :WATCH, the operating system's watch, or :POLL, a scan of the whole folder every
INTERVAL seconds with no watch at all, for a folder whose watch does not report changes, such as
on some network shares and FUSE mounts. Polling is chosen by the caller only; this file's header
says why. Either way a file is reported as described above, after SETTLE seconds of quiet, so
a change is reported between SETTLE and INTERVAL plus SETTLE seconds after it is made.

The watch is started before the folder is first scanned, so a file created during the scan is
not missed. As with AION/UV:WATCH, call this before the loop thread runs or on the loop thread."
  (check-type settle (real (0)))
  (check-type mode (member :watch :poll))
  (check-type interval (real (0)))
  (let* ((poll (eq mode :poll))
         (fw (%make-folder-watcher :loop loop :root (%root path) :function function
                                   :settle settle :patterns (%patterns ignore)
                                   :recursive recursive
                                   :per-folder (and recursive (not poll)
                                                    (not (uiop:os-macosx-p))
                                                    (not (uiop:os-windows-p))))))
    (setf (folder-watcher-timer fw) (uv:make-timer loop (lambda (timer)
                                                          (declare (ignore timer))
                                                          (%tick fw))))
    ;; An error from the watch, such as a folder that does not exist, or from the first scan, such
    ;; as from an ignore function the caller gave, reaches the caller, who then has no watcher to
    ;; stop: what was made here is closed first, so a failed WATCH-FOLDER leaves nothing on the
    ;; loop (the hub's reviews of #1074).
    (handler-bind ((error (lambda (e) (declare (ignore e)) (stop-folder-watch fw))))
      (if poll
          ;; No watch to fail on a folder that does not exist, so the folder is listed here: the
          ;; first scan takes a missing folder for an empty one.
          (uv:list-directory (folder-watcher-root fw))
          (setf (folder-watcher-watcher fw)
                (uv:watch loop (folder-watcher-root fw)
                          (lambda (events filename watcher)
                            (declare (ignore watcher))
                            (%on-raw-event fw events filename))
                          ;; libuv honours :RECURSIVE on macOS and Windows only (aion/uv/watch.lisp).
                          :recursive (and recursive (or (uiop:os-macosx-p) (uiop:os-windows-p))))))
      (%scan fw (lambda (name)
                  (let ((state (%state fw name)))
                    (cond (report-existing (%pend fw name state))
                          ((consp state) (setf (gethash name (folder-watcher-reported fw)) state))
                          ;; Unreadable now: let it settle, and be reported, once it can be read.
                          ((eq state :unknown) (%pend fw name state))))))
      (when poll
        (let ((ms (max 1 (round (* 1000 interval)))))
          (setf (folder-watcher-poller fw)
                (uv:make-timer loop (lambda (timer)
                                      (declare (ignore timer))
                                      (unless (folder-watcher-stopped fw) (%rescan fw)))))
          (uv:start-timer (folder-watcher-poller fw) :after ms :every ms))))
    fw))

(defun stop-folder-watch (fw)
  "Stop FW: no more events are reported, also when this is called from FW's own function, and its
watch and timer are closed. Call it on the loop thread, or after the loop thread has stopped."
  (unless (folder-watcher-stopped fw)
    (setf (folder-watcher-stopped fw) t
          (folder-watcher-timer-running fw) nil)
    (when (folder-watcher-watcher fw) (uv:close-handle (folder-watcher-watcher fw)))
    (maphash (lambda (prefix entry) (declare (ignore prefix)) (uv:close-handle (car entry)))
             (folder-watcher-subwatches fw))
    (clrhash (folder-watcher-subwatches fw))
    (when (folder-watcher-poller fw) (uv:close-handle (folder-watcher-poller fw)))
    (when (folder-watcher-timer fw) (uv:close-handle (folder-watcher-timer fw))))
  fw)
