;;;; quicklisp-sources-dir.lisp --- Quicklisp takes its downloads from OURANOS_SOURCES_DIR (#1469)
;;;;
;;;; Not run directly. When OURANOS_SOURCES_DIR is set, scripts/setup.sh, or setup.ps1 on Windows,
;;;; copies this file into Quicklisp's local-init/ directory, and Quicklisp's setup.lisp loads it
;;;; in every process that loads Quicklisp: setup's own steps, bootstrap.lisp and the child
;;;; processes it starts, and the gate.
;;;;
;;;; It replaces the function Quicklisp calls to download an http URL. While
;;;; OURANOS_SOURCES_DIR names a directory, the replacement copies the file with the URL's
;;;; last path segment as its name from that directory instead, so nothing is downloaded. A
;;;; file that is not there is an error naming the file, the directory and the URL. When
;;;; OURANOS_SOURCES_DIR is unset or empty at the time of the download, Quicklisp's own
;;;; function runs, so a Quicklisp with this file in it behaves as before.
;;;;
;;;; Quicklisp itself checks only an archive's size. This file also checks each release
;;;; archive's size and MD5 against the dist's releases.txt before Quicklisp sees it.
;;;; setup.sh checks releases.txt against its SHA-256 pin in scripts/versions.env.
;;;;
;;;; Quicklisp is not patched: ql-http:*fetch-scheme-functions* is the table Quicklisp
;;;; exports for choosing a download function by URL scheme, and local-init/ is the
;;;; directory it loads before it first installs a dist.

(require :sb-md5)

(defpackage #:ouranos-sources-dir
  (:use #:cl))

(in-package #:ouranos-sources-dir)

(defvar *quicklisp-http-fetch*
  (cdr (find-if (lambda (entry)
                  (and (equal (car entry) "http") (not (eq (cdr entry) 'fetch-from-sources-dir))))
                ql-http:*fetch-scheme-functions*))
  "Quicklisp's own download function, used while OURANOS_SOURCES_DIR is unset.")

(defun sources-dir ()
  (let ((value (sb-ext:posix-getenv "OURANOS_SOURCES_DIR")))
    (when (and value (plusp (length value)))
      ;; A native name, not a Lisp one: a Windows directory name may hold [ or ^, which a Lisp
      ;; namestring reads as part of a pattern or as an escape.
      (let ((dir (sb-ext:parse-native-namestring value nil *default-pathname-defaults* :as-directory t)))
        (or (probe-file dir)
            (error "OURANOS_SOURCES_DIR names ~A, which is not a directory." value))))))

(defun url-file-name (url)
  (subseq url (1+ (or (position #\/ url :from-end t) -1))))

(defun file-md5 (file)
  (string-downcase
   (format nil "~{~2,'0x~}" (coerce (sb-md5:md5sum-file file) 'list))))

(defun split-spaces (line)
  (loop with start = 0
        for space = (position #\Space line :start start)
        for field = (subseq line start space)
        when (plusp (length field)) collect field
        while space
        do (setf start (1+ space))))

(defun release-line (url)
  "The fields of the line in the installed dist's releases.txt whose URL is URL, or NIL."
  (let ((index (merge-pathnames "dists/quicklisp/releases.txt" ql:*quicklisp-home*)))
    (when (probe-file index)
      (with-open-file (in index)
        (loop for line = (read-line in nil)
              while line
              for fields = (split-spaces line)
              when (equal (second fields) url)
                return fields)))))

(defun check-archive (url file)
  "When URL is a release archive listed in releases.txt, signal an error unless FILE has the
size and MD5 listed there. Quicklisp downloads nothing else under /archive/."
  (when (search "/archive/" url)
    (let ((fields (release-line url)))
      (unless fields
        ;; Deleted, because Quicklisp reuses an archive already in its cache when the size
        ;; matches, and a later attempt would then use bytes nothing checked.
        (delete-file file)
        (error "~A is not listed in Quicklisp's releases.txt, so it cannot be checked. It was deleted, not used." url))
      (destructuring-bind (project listed-url size md5 &rest rest) fields
        (declare (ignore project listed-url rest))
        (let ((actual-size (with-open-file (in file :element-type '(unsigned-byte 8))
                             (file-length in)))
              (actual-md5 (file-md5 file)))
          (unless (and (= actual-size (parse-integer size)) (string-equal actual-md5 md5))
            (delete-file file)
            (error "~A does not match Quicklisp's releases.txt (size ~A, MD5 ~A; expected size ~A, MD5 ~A). It was deleted, not used."
                   (url-file-name url) actual-size actual-md5 size md5)))))))

(defun copy-bytes (from to)
  (with-open-file (in from :element-type '(unsigned-byte 8))
    (with-open-file (out to :element-type '(unsigned-byte 8)
                            :direction :output :if-exists :supersede)
      (let ((buffer (make-array 65536 :element-type '(unsigned-byte 8))))
        (loop for n = (read-sequence buffer in)
              while (plusp n)
              do (write-sequence buffer out :end n))))))

(defun fetch-from-sources-dir (url file &rest options)
  (let ((dir (sources-dir)))
    (if (null dir)
        (apply *quicklisp-http-fetch* url file options)
        (let* ((name (url-file-name url))
               (source (merge-pathnames name dir))
               (target (merge-pathnames file)))
          (unless (probe-file source)
            ;; The directory as the setting spells it, which is what a person looks for.
            (error "OURANOS_SOURCES_DIR is set, so nothing is downloaded, and ~A is not in ~A. Quicklisp asked for ~A."
                   name (sb-ext:posix-getenv "OURANOS_SOURCES_DIR") url))
          (ensure-directories-exist target)
          (copy-bytes source target)
          (check-archive url target)
          (values nil (probe-file target))))))

;;; A new entry in front, not an edit of Quicklisp's: its table is a quoted constant.
(unless (eq (cdr (assoc "http" ql-http:*fetch-scheme-functions* :test #'equal))
            'fetch-from-sources-dir)
  (push (cons "http" 'fetch-from-sources-dir) ql-http:*fetch-scheme-functions*))
