;;;; offline-sources.lisp --- put every file an offline build reads into one directory (#1469)
;;;;
;;;;   sbcl --dynamic-space-size 4096 --script scripts/offline-sources.lisp DIR
;;;;
;;;; Run it on a Linux machine with network, after scripts/setup.sh. It fills DIR with every
;;;; file setup.sh and bootstrap.lisp would otherwise download, under the name each of them
;;;; looks for, so that with OURANOS_SOURCES_DIR=DIR they build the tree with networking
;;;; disabled:
;;;;
;;;;   - the SBCL x86-64 Linux tarball (SBCL_VERSION in scripts/versions.env);
;;;;   - Quicklisp's client files (QUICKLISP_CLIENT_VERSION), and the index files of the dist
;;;;     QUICKLISP_DIST pins;
;;;;   - the Quicklisp release archives the tree needs, and no others: every third-party
;;;;     system any .asd in the tree depends on, the systems Coalton's checkout depends on, and
;;;;     everything those depend on in turn, resolved through the pinned dist;
;;;;   - Coalton at the commit coalton.pin names, as GitHub's archive of that commit, checked by
;;;;     the git tree id of its files against coalton.pin's tree line (#1462);
;;;;   - the source tarballs libuv.pin, mbedtls.pin, libgit2.pin and sqlite.pin name.
;;;;
;;;; Each file is checked as setup.sh and the build scripts check it: against its pin, against
;;;; the SHA-256 client-info.sexp gives, or, for a release archive, against the size and MD5
;;;; releases.txt gives. A file already in DIR that passes is kept, and one that fails is
;;;; replaced. The script then writes DIR/SHA256SUMS, one line per file in the format
;;;; `sha256sum -c' reads, and prints it. That list is the set of resources an image build
;;;; declares (#1462).
;;;;
;;;; Exit 0 when every file is in DIR and checked, 1 otherwise.

(require :asdf)
(require :uiop)
(require :sb-md5)

(defparameter *scripts*
  (uiop:pathname-directory-pathname (or *load-truename* *load-pathname*)))
(defparameter *root* (uiop:pathname-parent-directory-pathname *scripts*))

(let ((setup (merge-pathnames "setup.lisp"
                              (uiop:ensure-directory-pathname
                               (or (uiop:getenv "QUICKLISP_HOME")
                                   (merge-pathnames "quicklisp/" (user-homedir-pathname)))))))
  (unless (probe-file setup)
    (format *error-output* "~&offline-sources: no Quicklisp at ~A. Run scripts/setup.sh first.~%"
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

(defun sha256-of (file)
  (string-downcase
   (string-trim '(#\Space #\Newline)
                (first (uiop:split-string
                        (uiop:run-program (list "sha256sum" (uiop:native-namestring file))
                                          :output :string)
                        :separator '(#\Space))))))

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
    (uiop:run-program (list "curl" "-fsSL" "--retry" "6" "--retry-delay" "2" "--retry-all-errors"
                            "--connect-timeout" "20" "--max-time" "900" "-o" partial url)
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
             (visit (name)
               (let ((name (string-downcase name)))
                 (unless (gethash name seen)
                   (setf (gethash name seen) t)
                   (cond ((builtin-p name))
                         ((coalton-system-p name)
                          (visit-asdf-deps (asdf:find-system name)))
                         (t
                          (let ((system (ql-dist:find-system name)))
                            (if system
                                (let ((release (ql-dist:release system)))
                                  (setf (gethash (ql-dist:project-name release) releases) release)
                                  (mapc #'visit (ql-dist:required-systems system)))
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
      (fail "the Quicklisp dist installed is ~A, and scripts/versions.env pins ~A. Run scripts/setup.sh."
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

(defun coalton-archive-check (commit tree)
  "A check, for ENSURE-FILE, that an archive holds Coalton at COMMIT: extracted, its directory
coalton-COMMIT must hash to TREE, coalton.pin's tree id, as scripts/coalton-tree.sh computes it
(#1462). The archive's own bytes are not pinned, because GitHub makes them on request and does not
promise they stay the same; the tree id comes from the files, so it holds if only the compression
changes."
  (lambda (file)
    (let ((unpack (fresh-temporary-directory "coalton-archive-check")))
      (unwind-protect
           (if (not (zerop (nth-value 2 (uiop:run-program
                                         (list "tar" "-xzf" (uiop:native-namestring file)
                                               "-C" (uiop:native-namestring unpack))
                                         :ignore-error-status t :output nil :error-output nil))))
               "it does not extract with tar -xzf"
               (let* ((top (merge-pathnames (format nil "coalton-~A/" commit) unpack))
                      (got (and (uiop:directory-exists-p top)
                                (uiop:run-program (list "sh" (uiop:native-namestring
                                                              (merge-pathnames "coalton-tree.sh" cl-user::*scripts*))
                                                        (uiop:native-namestring top))
                                                  :output '(:string :stripped t)
                                                  :ignore-error-status t))))
                 (cond ((not (uiop:directory-exists-p top))
                        (format nil "it holds no directory coalton-~A" commit))
                       ((not (equal got tree))
                        (format nil "its files hash to the tree ~A, and coalton.pin's tree is ~A" got tree)))))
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
                 (coalton-archive-check commit tree))))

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
  (let ((files (sort (remove-if (lambda (f) (member (file-namestring f) '("SHA256SUMS" "URLS")
                                                    :test #'string=))
                                (uiop:directory-files dir))
                     #'string< :key #'file-namestring)))
    (with-open-file (out (merge-pathnames "SHA256SUMS" dir) :direction :output
                                                            :if-exists :supersede)
      (dolist (file files)
        (format out "~A  ~A~%" (sha256-of file) (file-namestring file))))
    (length files)))

(defun main (args)
  (unless (= (length args) 1)
    (format *error-output* "~&usage: sbcl --script scripts/offline-sources.lisp DIR~%")
    (uiop:quit 2))
  (let ((dir (uiop:ensure-directory-pathname (uiop:parse-native-namestring (first args)))))
    (ensure-directories-exist dir)
    (setf dir (truename dir))
    (format t "~&offline-sources: filling ~A~%" (uiop:native-namestring dir))
    (format t "~&SBCL~%") (sbcl-files dir)
    (format t "~&Quicklisp client and dist~%") (quicklisp-client-files dir) (quicklisp-index-files dir)
    (format t "~&Quicklisp releases~%") (quicklisp-archives dir)
    (format t "~&Coalton~%") (coalton-archive dir)
    (format t "~&Native libraries~%") (native-tarballs dir)
    (write-urls dir)
    (let ((count (write-sums dir)))
      (cond (*failures*
             (format t "~&~%offline-sources: ~D problem~:P; ~A is not complete:~%~{  - ~A~%~}"
                     (length *failures*) (uiop:native-namestring dir) (reverse *failures*))
             (uiop:quit 1))
            (t
             (format t "~&~%offline-sources: ~D files in ~A, listed with their SHA-256 in SHA256SUMS.~%"
                     count (uiop:native-namestring dir))
             (format t "Build with: OURANOS_SOURCES_DIR=~A scripts/setup.sh, then bootstrap.lisp.~%"
                     (uiop:native-namestring dir))
             (uiop:quit 0))))))

(main (uiop:command-line-arguments))
