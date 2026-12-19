;;;; sources-dir.lisp --- an offline build takes each downloaded file from one directory (#1469)
;;;;
;;;; Loaded by every script in this directory that downloads a pinned file: the native builds
;;;; (build-libuv.lisp, build-mbedtls.lisp, build-libgit2.lisp, build-sqlite.lisp), and
;;;; fetch-pdfium.lisp, which fetches a prebuilt archive rather than a source tarball.
;;;;
;;;; When OURANOS_SOURCES_DIR names a directory, a script takes each file it would have
;;;; downloaded from that directory, by the file's own name, and downloads nothing. A file that
;;;; is not there stops the build with a message naming the file and the directory. The script
;;;; checks the file's SHA-256 against its pin exactly as it checks a downloaded one, so a wrong
;;;; file is refused the same way. When OURANOS_SOURCES_DIR is unset or empty, nothing changes.
;;;;
;;;; Why: a build that may not reach the network, such as Iron Bank's, sees only the resources
;;;; it declared (#1466, row 11). scripts/offline-sources.lisp fills such a directory.

(require :uiop)

(defpackage #:sources-dir
  (:use #:cl)
  (:export #:sources-dir #:take-from-sources-dir))

(in-package #:sources-dir)

(defun sources-dir ()
  "The directory OURANOS_SOURCES_DIR names, as a directory pathname, or NIL when it is unset or
empty. A directory that does not exist is an error naming it, so a mistyped setting cannot fall
back to downloading."
  (let ((value (uiop:getenv "OURANOS_SOURCES_DIR")))
    (when (and value (plusp (length value)))
      (let ((dir (uiop:ensure-directory-pathname (uiop:parse-native-namestring value))))
        (unless (uiop:directory-exists-p dir)
          (error "OURANOS_SOURCES_DIR names ~A, which is not a directory." value))
        dir))))

(defun take-from-sources-dir (name destination)
  "When OURANOS_SOURCES_DIR is set, copy the file called NAME from it to DESTINATION and return
T. If NAME is not there, signal an error naming it and the directory: nothing is downloaded
while the setting is set. Return NIL when the setting is unset, so the caller downloads as
before. Either way the caller checks the file's SHA-256 against its pin."
  (let ((dir (sources-dir)))
    (when dir
      (let ((file (merge-pathnames name dir)))
        (unless (probe-file file)
          (error "OURANOS_SOURCES_DIR is set, so nothing is downloaded, and ~A is not in ~A. Put that file there; its SHA-256 must match the pin."
                 name (uiop:native-namestring dir)))
        (ensure-directories-exist destination)
        (uiop:copy-file file destination)
        (format t "~&  taken from OURANOS_SOURCES_DIR: ~A~%" name)
        (finish-output)
        t))))
