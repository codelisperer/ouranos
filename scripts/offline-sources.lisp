;;;; offline-sources.lisp --- put every file an offline build reads into one directory (#1469)
;;;;
;;;;   sbcl --dynamic-space-size 4096 --script scripts/offline-sources.lisp [--sbcl-from-source] DIR
;;;;
;;;; Run it on a Linux or Windows machine with network, after scripts/setup.sh or setup.ps1. It
;;;; fills DIR with every file setup and bootstrap.lisp would otherwise download, under the name
;;;; each of them looks for, so that with OURANOS_SOURCES_DIR=DIR they build the tree with
;;;; networking disabled. The directory is for the kind of machine it was filled on: Linux and
;;;; Windows need a different SBCL, some different Quicklisp releases, and on Windows some
;;;; prebuilt files. On Linux it holds:
;;;;
;;;;   - the SBCL x86-64 Linux tarball (SBCL_VERSION in scripts/versions.env), or, with
;;;;     --sbcl-from-source, what scripts/build-sbcl.sh --source-archive needs to build that SBCL
;;;;     instead: GitHub's archive of sbcl.pin's commit, checked by its tree as Coalton's is, and
;;;;     the SBCL binary sbcl.pin's xc-host lines name, which compiles the first build. The
;;;;     Praxeon service image uses these, because the pinned binary needs a newer glibc than its
;;;;     UBI 9 builder has (#1462);
;;;;   - Quicklisp's client files (QUICKLISP_CLIENT_VERSION), and the index files of the dist
;;;;     QUICKLISP_DIST pins;
;;;;   - the Quicklisp release archives the tree needs, and no others: every third-party
;;;;     system any .asd in the tree depends on, the systems Coalton's checkout depends on, and
;;;;     everything those depend on in turn, resolved through the pinned dist;
;;;;   - Coalton at the commit coalton.pin names, as GitHub's archive of that commit, checked by
;;;;     the git tree id of its files against coalton.pin's tree line (#1462);
;;;;   - the source tarballs libuv.pin, mbedtls.pin, libgit2.pin and sqlite.pin name.
;;;;
;;;; On Windows it holds the same, except the following (#1469):
;;;;
;;;;   - SBCL's MSI for this machine's architecture, in place of the Linux tarball.
;;;;     --sbcl-from-source is refused;
;;;;   - the releases only Windows needs, such as winhttp. The dist's index was made on Linux and
;;;;     does not list them, so each release the tree needs is installed into this machine's
;;;;     Quicklisp, as bootstrap would do, and its .asd is asked what it needs on Windows;
;;;;   - SQLite's DLL (SQLITE_VERSION), and the WebView2 SDK (WEBVIEW2_SDK_VERSION), which
;;;;     hyperion-view/build.ps1 compiles the desktop launcher against;
;;;;   - the prebuilt libuv.dll, when libuv-prebuilt.pin names one, for a machine with no MSVC
;;;;     Build Tools.
;;;;
;;;; Each file is checked as setup.sh and the build scripts check it: against its pin, against
;;;; the SHA-256 client-info.sexp gives, or, for a release archive, against the size and MD5
;;;; releases.txt gives. A file already in DIR that passes is kept, and one that fails is
;;;; replaced. The script then writes DIR/SHA256SUMS, one line per file in the format
;;;; `sha256sum -c' reads, and DIR/URLS, each file's name and the URL it came from. Both list the
;;;; files this run checked and nothing else in DIR. Together they are the set of resources an
;;;; image build declares (#1462); scripts/hardening-manifest.lisp reads them.
;;;;
;;;; Exit 0 when every file is in DIR and checked, 1 otherwise.

(require :asdf)
(require :uiop)
(require :sb-md5)
(require :sb-posix)

(defparameter *scripts*
  (uiop:pathname-directory-pathname (or *load-truename* *load-pathname*)))
(defparameter *root* (uiop:pathname-parent-directory-pathname *scripts*))

(let ((setup (merge-pathnames "setup.lisp"
                              (uiop:ensure-directory-pathname
                               (or (uiop:getenv "QUICKLISP_HOME")
                                   (merge-pathnames "quicklisp/" (user-homedir-pathname)))))))
  (unless (probe-file setup)
    (format *error-output* "~&offline-sources: no Quicklisp at ~A. Run scripts/setup.sh, or scripts/setup.ps1 on Windows, first.~%"
            (uiop:native-namestring setup))
    (uiop:quit 1))
  (load setup))

;;; Quicklisp downloads here, so a sources directory must not be standing in for the network.
(when (uiop:getenv "OURANOS_SOURCES_DIR")
  (format *error-output* "~&offline-sources: unset OURANOS_SOURCES_DIR first; this script downloads the files that setting names.~%")
  (uiop:quit 1))

(load (merge-pathnames "tree-deps.lisp" *scripts*))

(defpackage #:offline-sources
  (:use #:cl))

(in-package #:offline-sources)

(defvar *failures* '())

(defvar *sources* '()
  "(NAME . URL) for each file put in the directory, in the order they were checked. Written to
DIR/URLS, which scripts/hardening-manifest.lisp reads with SHA256SUMS (#1462).")

(defun fail (control &rest args)
  (let ((message (apply #'format nil control args)))
    (format t "~&  FAIL  ~A~%" message)
    (push message *failures*)))

;;; ------------------------------------------------------------------------------- pins

(defun versions-env ()
  "scripts/versions.env as an alist of (KEY . VALUE)."
  (with-open-file (in (merge-pathnames "versions.env" cl-user::*scripts*))
    (loop for line = (read-line in nil)
          while line
          for eq = (position #\= line)
          when (and eq (plusp (length line)) (upper-case-p (char line 0)))
            collect (cons (subseq line 0 eq) (string-trim '(#\Space #\Return) (subseq line (1+ eq)))))))

(defun pin (key)
  (or (cdr (assoc key (versions-env) :test #'string=))
      (error "scripts/versions.env has no ~A." key)))

(defun pin-file-field (file field)
  "The value of the line starting with FIELD in the repository-root pin FILE."
  (with-open-file (in (merge-pathnames file cl-user::*root*))
    (loop for line = (read-line in nil)
          while line
          for words = (remove "" (uiop:split-string line :separator '(#\Space #\Tab)) :test #'string=)
          when (equal (first words) field)
            return (second words)
          finally (error "~A has no ~A line." file field))))

;;; ---------------------------------------------------------------------------- checks

(defun system32 (program)
  "The full path of PROGRAM in Windows' System32, for the programs Windows ships that a Git
installation also has. Git's tar, when it is first on PATH, reads the C: of a Windows path as the
name of a remote machine."
  (uiop:native-namestring
   (merge-pathnames (format nil "System32/~A.exe" program)
                    (uiop:ensure-directory-pathname
                     (uiop:parse-native-namestring (or (uiop:getenv "SystemRoot") "C:/Windows"))))))

(defun tar-program () (if (uiop:os-windows-p) (system32 "tar") "tar"))
(defun curl-program () (if (uiop:os-windows-p) (system32 "curl") "curl"))

(defun certutil-sha256 (output)
  "The hash in what `certutil -hashfile FILE SHA256' printed: the line that is 64 hex digits once
the spaces older Windows puts between the bytes are removed. NIL when no line is."
  (loop for line in (uiop:split-string output :separator '(#\Newline))
        for digits = (remove-if (lambda (c) (member c '(#\Space #\Return))) line)
        when (and (= (length digits) 64) (every (lambda (c) (digit-char-p c 16)) digits))
          return (string-downcase digits)))

(defun sha256-of (file)
  (if (uiop:os-windows-p)
      (or (certutil-sha256 (uiop:run-program (list (system32 "certutil") "-hashfile"
                                                   (uiop:native-namestring file) "SHA256")
                                             :output :string))
          (error "certutil gave no SHA-256 for ~A." (uiop:native-namestring file)))
      (string-downcase
       (string-trim '(#\Space #\Newline)
                    (first (uiop:split-string
                            (uiop:run-program (list "sha256sum" (uiop:native-namestring file))
                                              :output :string)
                            :separator '(#\Space)))))))

(defun md5-of (file)
  (string-downcase (format nil "~{~2,'0x~}" (coerce (sb-md5:md5sum-file file) 'list))))

(defun size-of (file)
  (with-open-file (in file :element-type '(unsigned-byte 8)) (file-length in)))

(defun https-url (url)
  "URL with Quicklisp's http:// host changed to https://. beta.quicklisp.org serves the same
bytes over both (alexandria-20241012-git.tgz compared, 2026-12-17), and an image build's
manifest should name https URLs. Any other URL is returned as it is."
  (let ((http "http://beta.quicklisp.org/"))
    (if (and (>= (length url) (length http)) (string= http url :end2 (length http)))
        (concatenate 'string "https://beta.quicklisp.org/" (subseq url (length http)))
        url)))

(defun download (url file)
  "Download URL to FILE with curl. This script runs before a build, on a machine with network;
nothing a build runs comes here."
  (let ((partial (concatenate 'string (uiop:native-namestring file) ".part")))
    ;; --ssl-revoke-best-effort: as in setup.ps1's Get-Url (#275). Windows' curl otherwise refuses
    ;; a good certificate when the revocation server does not answer.
    (uiop:run-program (append (list (curl-program) "-fsSL" "--retry" "6" "--retry-delay" "2" "--retry-all-errors")
                              (and (uiop:os-windows-p) (list "--ssl-revoke-best-effort"))
                              (list "--connect-timeout" "20" "--max-time" "900" "-o" partial url))
                      :output t :error-output t)
    (uiop:rename-file-overwriting-target (uiop:parse-native-namestring partial) file)))

(defun ensure-file (dir name url check)
  "Make DIR/NAME a file that CHECK accepts, downloading it from URL when it is missing or
CHECK rejects the copy already there. CHECK returns NIL when the file is right, or a string
saying how it is wrong."
  (let ((file (merge-pathnames name dir))
        (url (https-url url)))
    (push (cons name url) *sources*)
    (let ((problem (and (probe-file file) (funcall check file))))
      (when problem
        (format t "~&  ~A is in ~A, but ~A; downloading it again~%" name (uiop:native-namestring dir) problem)
        (delete-file file)))
    (if (probe-file file)
        (format t "~&  have  ~A~%" name)
        (handler-case
            (progn (download url file)
                   (let ((problem (funcall check file)))
                     (if problem
                         (progn (delete-file file) (fail "~A from ~A: ~A" name url problem))
                         (format t "~&  got   ~A~%" name))))
          (error (e) (fail "~A from ~A: ~A" name url e))))
    file))

(defun sha256-check (want)
  (lambda (file)
    (let ((got (sha256-of file)))
      (unless (string-equal got want)
        (format nil "SHA-256 ~A, pinned ~A" got want)))))

;;; ------------------------------------------------------------------- the file sets

(defun windows-arm64-p ()
  "Whether this Windows machine is arm64, read as scripts/setup.ps1 reads it."
  (equalp (uiop:getenv "PROCESSOR_ARCHITECTURE") "ARM64"))

(defun url-file-name (url) (subseq url (1+ (position #\/ url :from-end t))))

(defun sbcl-msi (dir)
  (let* ((version (pin "SBCL_VERSION"))
         (name (format nil "sbcl-~A-~A-windows-binary.msi" version (if (windows-arm64-p) "arm64" "x86-64"))))
    (ensure-file dir name
                 (format nil "https://downloads.sourceforge.net/project/sbcl/sbcl/~A/~A" version name)
                 (sha256-check (pin (if (windows-arm64-p) "SBCL_SHA256_ARM64_WINDOWS" "SBCL_SHA256_X86_64_WINDOWS"))))))

(defun windows-prebuilt-files (dir)
  "What setup.ps1 and hyperion-view/build.ps1 download on Windows and build nothing from: SQLite's
DLL, the WebView2 SDK, and the prebuilt libuv.dll when libuv-prebuilt.pin has a checksum for one."
  (let* ((arm64 (windows-arm64-p))
         (url (destructuring-bind (major minor &optional (patch "0"))
                  (uiop:split-string (pin "SQLITE_VERSION") :separator ".")
                ;; As Get-SqliteUrl in setup.ps1 derives it: 3.54.1 is 3540100.
                (format nil "https://sqlite.org/~A/sqlite-dll-win-~A-~D~2,'0D~2,'0D00.zip"
                        (pin "SQLITE_YEAR") (if arm64 "arm64" "x64")
                        (parse-integer major) (parse-integer minor) (parse-integer patch)))))
    (ensure-file dir (url-file-name url) url
                 (sha256-check (pin (if arm64 "SQLITE_SHA256_ARM64" "SQLITE_SHA256_X64")))))
  (let ((sdk (pin "WEBVIEW2_SDK_VERSION")))
    (ensure-file dir (format nil "microsoft.web.webview2.~A.nupkg" sdk)
                 (format nil "https://api.nuget.org/v3-flatcontainer/microsoft.web.webview2/~A/microsoft.web.webview2.~:*~A.nupkg" sdk)
                 (sha256-check (pin "WEBVIEW2_SDK_SHA256"))))
  (let* ((arch (if (windows-arm64-p) "arm64" "x64"))
         (sha (pin-file-field "libuv-prebuilt.pin" (format nil "~A-sha256" arch)))
         (url (pin-file-field "libuv-prebuilt.pin" (format nil "~A-url" arch))))
    (if (= (length sha) 64)
        (ensure-file dir (url-file-name url) url (sha256-check sha))
        (format t "~&  libuv-prebuilt.pin names no DLL for windows-~A yet, so the offline machine needs the MSVC Build Tools~%" arch))))

(defun sbcl-files (dir)
  (let* ((version (pin "SBCL_VERSION"))
         (name (format nil "sbcl-~A-x86-64-linux-binary.tar.bz2" version)))
    (ensure-file dir name
                 (format nil "https://downloads.sourceforge.net/project/sbcl/sbcl/~A/~A" version name)
                 (sha256-check (pin "SBCL_SHA256_X86_64_LINUX")))))

(defun quicklisp-client-files (dir)
  (let* ((version (pin "QUICKLISP_CLIENT_VERSION"))
         (info-file (ensure-file dir "client-info.sexp"
                                 (format nil "http://beta.quicklisp.org/client/~A/client-info.sexp" version)
                                 (sha256-check (pin "QUICKLISP_CLIENT_INFO_SHA256")))))
    (when (probe-file info-file)
      (let ((info (with-open-file (in info-file) (let ((*read-eval* nil)) (read in)))))
        (dolist (key '(:client-tar :setup :asdf))
          (let* ((part (getf info key))
                 (url (getf part :url)))
            (ensure-file dir (subseq url (1+ (position #\/ url :from-end t))) url
                         (sha256-check (getf part :sha256)))))))))

(defun quicklisp-index-files (dir)
  (let ((dist (pin "QUICKLISP_DIST")))
    (loop for (name key) in '(("distinfo.txt" "QUICKLISP_DISTINFO_SHA256")
                              ("releases.txt" "QUICKLISP_RELEASES_SHA256")
                              ("systems.txt" "QUICKLISP_SYSTEMS_SHA256"))
          do (ensure-file dir name
                          (format nil "http://beta.quicklisp.org/dist/quicklisp/~A/~A" dist name)
                          (sha256-check (pin key))))))

(defun coalton-directory ()
  (uiop:ensure-directory-pathname
   (or (uiop:getenv "COALTON_DIR")
       (merge-pathnames "common-lisp/coalton/" (user-homedir-pathname)))))

(defun coalton-system-p (name)
  "Whether ASDF finds NAME in the Coalton checkout setup.sh made, which is where the tree's
Coalton comes from, rather than in the Quicklisp dist."
  (let* ((system (ignore-errors (asdf:find-system name nil)))
         (dir (and system (asdf:system-source-directory system))))
    (and dir (uiop:subpathp (truename dir) (truename (coalton-directory))))))

(defun builtin-p (name)
  "Whether NAME is part of SBCL itself: ASDF, UIOP or an SBCL contrib."
  (or (member name '("asdf" "uiop") :test #'string=)
      (and (> (length name) 3) (string= "sb-" name :end2 3))))

(defun needed-releases ()
  "The Quicklisp releases the tree needs, as a list of ql-dist release objects, and the names
of the systems that could not be placed."
  (let ((seen (make-hash-table :test #'equal))
        (releases (make-hash-table :test #'equal))
        (unplaced '()))
    (labels ((visit-asdf-deps (system)
               (dolist (dep (append (asdf:system-defsystem-depends-on system)
                                    (asdf:system-depends-on system)))
                 (let ((name (tree-deps:dep-name-and-guard dep)))
                   (when name (visit name)))))
             (visit-windows-deps (name system release)
               ;; The dist's index gives each system's dependencies as they were on Linux, so
               ;; dexador's says cl+ssl and not winhttp. On Windows the .asd is asked, which
               ;; needs the release installed; bootstrap installs the same ones. The systems the
               ;; index does list are visited first, because reading a .asd can load one of them.
               (ql-dist:ensure-installed release)
               (let ((found (handler-case (asdf:find-system name nil)
                              (error (e) (push (format nil "~A (its .asd does not load: ~A)" name e) unplaced) nil))))
                 (when found
                   (dolist (dep (append (asdf:system-defsystem-depends-on found) (asdf:system-depends-on found)))
                     (multiple-value-bind (needed guard) (tree-deps:dep-name-and-guard dep)
                       (when (and needed (or (eq guard t) (uiop:featurep guard))
                                  (not (member needed (ql-dist:required-systems system) :test #'string-equal)))
                         (visit needed)))))))
             (visit (name)
               (let ((name (string-downcase name)))
                 (unless (gethash name seen)
                   (setf (gethash name seen) t)
                   (cond ((builtin-p name))
                         ((coalton-system-p name)
                          (visit-asdf-deps (asdf:find-system name)))
                         (t
                          ;; The index does not list every NAME/PART system, serapeum/iter for
                          ;; one, which only a .asd read on Windows names here. Its .asd is its
                          ;; primary system's, so it is in that system's release.
                          (let ((system (or (ql-dist:find-system name)
                                            (ql-dist:find-system (asdf:primary-system-name name)))))
                            (if system
                                (let ((release (ql-dist:release system)))
                                  (setf (gethash (ql-dist:project-name release) releases) release)
                                  (mapc #'visit (ql-dist:required-systems system))
                                  (when (uiop:os-windows-p) (visit-windows-deps name system release)))
                                (push name unplaced)))))))))
      (mapc #'visit (tree-deps:external-dependencies))
      ;; Coalton's own systems, whichever of them the tree names: setup.sh installs what the
      ;; compiler needs before anything loads Coalton, and bootstrap loads the library.
      (dolist (asd (directory (merge-pathnames "*.asd" (coalton-directory))))
        (dolist (name (tree-deps:system-names-in asd))
          (when (coalton-system-p name) (visit name)))))
    (values (sort (loop for r being the hash-values of releases collect r) #'string<
                  :key #'ql-dist:project-name)
            (sort unplaced #'string<))))

(defun quicklisp-archives (dir)
  (let ((dist (ql-dist:find-dist "quicklisp")))
    (unless (and dist (string= (ql-dist:version dist) (pin "QUICKLISP_DIST")))
      (fail "the Quicklisp dist installed is ~A, and scripts/versions.env pins ~A. Run scripts/setup.sh, or scripts/setup.ps1 on Windows."
            (and dist (ql-dist:version dist)) (pin "QUICKLISP_DIST"))
      (return-from quicklisp-archives)))
  (multiple-value-bind (releases unplaced) (needed-releases)
    (dolist (name unplaced)
      (fail "the tree depends on ~A, which is neither in the pinned Quicklisp dist nor in Coalton's checkout" name))
    (format t "~&  ~D Quicklisp releases~%" (length releases))
    (dolist (release releases)
      (let ((url (ql-dist:archive-url release))
            (size (ql-dist:archive-size release))
            (md5 (ql-dist:archive-md5 release)))
        (ensure-file dir (subseq url (1+ (position #\/ url :from-end t))) url
                     (lambda (file)
                       (let ((got-size (size-of file)) (got-md5 (md5-of file)))
                         (unless (and (= got-size size) (string-equal got-md5 md5))
                           (format nil "size ~A and MD5 ~A; releases.txt lists ~A and ~A"
                                   got-size got-md5 size md5)))))))))

(defun fresh-temporary-directory (prefix)
  "A directory under the system's temporary directory that did not exist before this call, so
two runs of this script cannot share one. ENSURE-DIRECTORIES-EXIST reports whether it created
the directory, and a name already taken is tried again with another random suffix."
  (let ((state (make-random-state t)))
    (loop
      (let ((dir (uiop:ensure-directory-pathname
                  (format nil "~A~A-~36R/" (uiop:native-namestring (uiop:temporary-directory))
                          prefix (random (expt 36 10) state)))))
        (when (nth-value 1 (ensure-directories-exist dir))
          (return dir))))))

(defun files-tree-id (top pin)
  "The git tree id of the files under TOP, from scripts/tree-id.sh, or on Windows from
scripts/tree-id.ps1, which reads the executable files from the pin file PIN. \"\" when it fails."
  (uiop:run-program
   (flet ((script (name) (uiop:native-namestring (merge-pathnames name cl-user::*scripts*))))
     (if (uiop:os-windows-p)
         (list (system32 "WindowsPowerShell/v1.0/powershell") "-NoProfile" "-ExecutionPolicy" "Bypass"
               "-File" (script "tree-id.ps1")
               ;; No trailing separator: a backslash before the closing quote would escape it.
               "-Dir" (string-right-trim "\\/" (uiop:native-namestring top))
               "-Pin" (uiop:native-namestring (merge-pathnames pin cl-user::*root*)))
         (list "sh" (script "tree-id.sh") (uiop:native-namestring top))))
   :output '(:string :stripped t) :error-output t :ignore-error-status t))

(defun archive-tree-check (top tree pin &key restore)
  "A check, for ENSURE-FILE, that a GitHub archive holds a commit's files: extracted, its
directory TOP must hash to TREE, the tree id in the file PIN, as FILES-TREE-ID computes it
(#1462). RESTORE, when given, is called with TOP's pathname first, to put back a file the archive
changed from the commit (see sbcl.pin). The archive's own bytes are not pinned, because GitHub
makes them on request and does not promise they stay the same; the tree id comes from the files,
so it holds if only the compression changes."
  (lambda (file)
    (let ((unpack (fresh-temporary-directory "coalton-archive-check")))
      (unwind-protect
           (if (not (zerop (nth-value 2 (uiop:run-program
                                         (list (tar-program) "-xzf" (uiop:native-namestring file)
                                               "-C" (uiop:native-namestring unpack))
                                         :ignore-error-status t :output nil :error-output nil))))
               "it does not extract with tar -xzf"
               (let* ((top (merge-pathnames (format nil "~A/" top) unpack))
                      (got (and (uiop:directory-exists-p top)
                                (progn (when restore (funcall restore top)) t)
                                (files-tree-id top pin))))
                 (cond ((not (uiop:directory-exists-p top))
                        (format nil "it holds no directory ~A" (car (last (pathname-directory top)))))
                       ((not (equal got tree))
                        (format nil "its files hash to the tree ~A, and ~A's tree is ~A" got pin tree)))))
        (uiop:delete-directory-tree unpack :validate t :if-does-not-exist :ignore)))))

(defun coalton-archive (dir)
  "Coalton at the pinned commit, as GitHub's archive of it, which setup.sh extracts without
network and accepts only when its files hash to coalton.pin's tree."
  (let* ((commit (pin-file-field "coalton.pin" "commit"))
         (tree (pin-file-field "coalton.pin" "tree"))
         (repo (handler-case (pin-file-field "coalton.pin" "repo")
                 (error () "https://github.com/coalton-lang/coalton"))))
    (ensure-file dir (format nil "coalton-~A.tar.gz" commit)
                 (format nil "~A/archive/~A.tar.gz" repo commit)
                 (archive-tree-check (format nil "coalton-~A" commit) tree "coalton.pin"))))

(defun restore-sbcl-archive-version (top)
  "Put back the .git-archive-version that SBCL's commit holds. Its .gitattributes marks the file
export-subst, so GitHub's archive has the tag name in it instead (sbcl.pin; #1462).
scripts/build-sbcl.sh --source-archive does the same before its own check."
  (let ((file (merge-pathnames ".git-archive-version" top)))
    ;; Deleted first, so that a symbolic link in its place is replaced rather than written
    ;; through: the archive is not checked yet. LSTAT sees the link itself; PROBE-FILE would
    ;; follow it.
    (when (ignore-errors (sb-posix:lstat (uiop:native-namestring file)))
      (sb-posix:unlink (uiop:native-namestring file))
      (with-open-file (out file :direction :output :if-exists :supersede)
        (format out "$Format:%(describe)$~%")))))

(defun sbcl-source-files (dir)
  "What scripts/build-sbcl.sh --source-archive needs: GitHub's archive of sbcl.pin's commit, checked
by sbcl.pin's tree line, and the SBCL binary sbcl.pin's xc-host lines name, checked by its SHA-256."
  (let ((commit (pin-file-field "sbcl.pin" "commit"))
        (repo (pin-file-field "sbcl.pin" "repo"))
        (xc-url (pin-file-field "sbcl.pin" "xc-host-url")))
    (ensure-file dir (format nil "sbcl-~A.tar.gz" commit)
                 (format nil "~A/archive/~A.tar.gz" repo commit)
                 (archive-tree-check (format nil "sbcl-~A" commit) (pin-file-field "sbcl.pin" "tree")
                                     "sbcl.pin" :restore #'restore-sbcl-archive-version))
    (ensure-file dir (subseq xc-url (1+ (position #\/ xc-url :from-end t))) xc-url
                 (sha256-check (pin-file-field "sbcl.pin" "xc-host-sha256")))))

(defun native-tarballs (dir)
  ;; Each name is the one that library's build script looks for (TAKE-FROM-SOURCES-DIR in
  ;; scripts/sources-dir.lisp is called with the name it saves the download under).
  (loop for (pin-file name-format) in '(("libuv.pin" "libuv-v~A.tar.gz")
                                        ("mbedtls.pin" "mbedtls-~A.tar.bz2")
                                        ("libgit2.pin" "libgit2-~A.tar.gz")
                                        ("sqlite.pin" nil))
        for version = (pin-file-field pin-file "version")
        for url = (pin-file-field pin-file "url")
        do (ensure-file dir (if name-format
                                (format nil name-format version)
                                (subseq url (1+ (position #\/ url :from-end t))))
                        url (sha256-check (pin-file-field pin-file "sha256")))))

(defun write-urls (dir)
  "Write DIR/URLS: for each file this run put in DIR, its name and the URL it came from, one per
line, sorted by name. scripts/hardening-manifest.lisp reads it with SHA256SUMS."
  (with-open-file (out (merge-pathnames "URLS" dir) :direction :output :if-exists :supersede)
    (dolist (entry (sort (copy-list *sources*) #'string< :key #'car))
      (format out "~A ~A~%" (car entry) (cdr entry)))))

(defun write-sums (dir)
  "Write DIR/SHA256SUMS for the files this run checked, sorted by name. A file in DIR that this run
did not ask for, such as the SBCL binary left by a run without --sbcl-from-source, is not listed."
  (let ((files (remove-if-not #'probe-file
                              (mapcar (lambda (name) (merge-pathnames name dir))
                                      (sort (remove-duplicates (mapcar #'car *sources*) :test #'string=)
                                            #'string<)))))
    (with-open-file (out (merge-pathnames "SHA256SUMS" dir) :direction :output
                                                            :if-exists :supersede)
      (dolist (file files)
        (format out "~A  ~A~%" (sha256-of file) (file-namestring file))))
    (length files)))

(defun main (args)
  (let ((from-source (and (equal (first args) "--sbcl-from-source") (pop args) t)))
    (unless (and (= (length args) 1) (not (uiop:string-prefix-p "--" (first args))))
      (format *error-output* "~&usage: sbcl --script scripts/offline-sources.lisp [--sbcl-from-source] DIR~%")
      (uiop:quit 2))
    (when (and from-source (uiop:os-windows-p))
      (format *error-output* "~&offline-sources: --sbcl-from-source is for the Linux image build; on Windows setup.ps1 installs SBCL's MSI.~%")
      (uiop:quit 2))
    (let ((dir (uiop:ensure-directory-pathname (uiop:parse-native-namestring (first args)))))
      (ensure-directories-exist dir)
      (setf dir (truename dir))
      (format t "~&offline-sources: filling ~A~%" (uiop:native-namestring dir))
      (cond (from-source (format t "~&SBCL source, and the SBCL that compiles it~%") (sbcl-source-files dir))
            (t (format t "~&SBCL~%") (if (uiop:os-windows-p) (sbcl-msi dir) (sbcl-files dir))))
      (format t "~&Quicklisp client and dist~%") (quicklisp-client-files dir) (quicklisp-index-files dir)
      (format t "~&Quicklisp releases~%") (quicklisp-archives dir)
      (format t "~&Coalton~%") (coalton-archive dir)
      (format t "~&Native libraries~%") (native-tarballs dir)
      (when (uiop:os-windows-p) (windows-prebuilt-files dir))
      (write-urls dir)
      (let ((count (write-sums dir)))
        (cond (*failures*
               (format t "~&~%offline-sources: ~D problem~:P; ~A is not complete:~%~{  - ~A~%~}"
                       (length *failures*) (uiop:native-namestring dir) (reverse *failures*))
               (uiop:quit 1))
              (t
               (format t "~&~%offline-sources: ~D files in ~A, listed with their SHA-256 in SHA256SUMS.~%"
                       count (uiop:native-namestring dir))
               (if (uiop:os-windows-p)
                   (format t "Build with OURANOS_SOURCES_DIR set to ~A: scripts\\setup.ps1, then bootstrap.lisp.~%"
                           (uiop:native-namestring dir))
                   (format t "Build with: OURANOS_SOURCES_DIR=~A scripts/setup.sh, then bootstrap.lisp.~%"
                           (uiop:native-namestring dir)))
               (uiop:quit 0)))))))

(main (uiop:command-line-arguments))
