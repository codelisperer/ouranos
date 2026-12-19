;;;; sbom-tests.lisp --- cons/sbom: a bill of materials from an ASDF graph (#1461).
;;;;
;;;; The fixture systems are written to a new directory for each run, with names no other run
;;;; uses, so ASDF cannot answer from a definition an earlier run left registered.

(defpackage #:cons/sbom/tests
  (:use #:cl #:fiveam)
  (:local-nicknames (#:sbom #:cons/sbom))
  (:export #:run-tests))
(in-package #:cons/sbom/tests)

(def-suite sbom :description "cons/sbom (#1461).")
(in-suite sbom)

(defun run-tests ()
  "Run the cons/sbom suite; return T when every test passes."
  (fiveam:run! 'sbom))

(defvar *fixture-counter* 0)

(defun %fresh-directory ()
  (let ((d (uiop:ensure-directory-pathname
            (merge-pathnames (format nil "cons-sbom-~36R-~D-~D/"
                                     (random (expt 2 40) (make-random-state t))
                                     (get-universal-time) (incf *fixture-counter*))
                             (uiop:temporary-directory)))))
    (assert (not (probe-file d)))
    (ensure-directories-exist d)))

(defun %write (directory name text)
  (with-open-file (out (merge-pathnames name directory) :direction :output
                                                         :if-exists :supersede
                                                         :external-format :utf-8)
    (write-string text out)))

(defun %app-asd (app dep with-dep)
  (format nil "(defsystem ~S :license \"MIT\" :depends-on (~@[~S ~]\"alexandria\" (:feature :cons-sbom-never \"cons-sbom-not-there\") (:feature :unix (:require \"sb-posix\"))) :components ((:file \"app\")))~%"
          app (and with-dep dep)))

(defmacro with-sbom-fixture ((app dep directory) &body body)
  "Run BODY with APP depending on DEP, alexandria and sb-posix, written in a fresh DIRECTORY that
ASDF searches."
  `(let* ((,directory (%fresh-directory))
          (id (car (last (pathname-directory ,directory))))
          (,app (format nil "~A-app" id))
          (,dep (format nil "~A-dep" id)))
     (declare (ignorable ,app ,dep ,directory))
     (%write ,directory (format nil "~A.asd" ,dep)
             (format nil "(defsystem ~S :license \"Fixture-Licence-1\" :version \"1.2.3\" :components ((:file \"dep\")))~%" ,dep))
     (%write ,directory "dep.lisp" "(in-package #:cl-user)")
     (%write ,directory "app.lisp" "(in-package #:cl-user)")
     (%write ,directory (format nil "~A.asd" ,app) (%app-asd ,app ,dep t))
     (push ,directory asdf:*central-registry*)
     (unwind-protect (progn ,@body)
       (setf asdf:*central-registry* (remove ,directory asdf:*central-registry* :test #'equal))
       (asdf:clear-system ,app)
       (asdf:clear-system ,dep)
       (uiop:delete-directory-tree ,directory :validate t))))

(defun %component (document ref)
  (find ref (gethash "components" document) :key (lambda (c) (gethash "bom-ref" c)) :test #'string=))

(defun %property (component name)
  (let ((p (find name (gethash "properties" component) :key (lambda (p) (gethash "name" p))
                                                       :test #'string=)))
    (and p (gethash "value" p))))

(defun %hash (component alg)
  (let ((h (find alg (gethash "hashes" component) :key (lambda (h) (gethash "alg" h))
                                                  :test #'string=)))
    (and h (gethash "content" h))))

(defun %hex (octets) (ironclad:byte-array-to-hex-string octets))

(defun %file-sha256 (path)
  "The SHA-256 of the file at PATH, computed here and not by cons/sbom. The heap :BUFFER is
needed on Windows, where Ironclad's default stack buffer kills the image (#1214)."
  (ironclad:digest-file :sha256 path :buffer (make-array 65536 :element-type '(unsigned-byte 8))))

(test a-dependency-added-to-a-system-appears-and-removing-it-removes-it
  (with-sbom-fixture (app dep directory)
    (let* ((document (sbom:sbom app))
           (ref (format nil "asdf:~A" dep))
           (entry (%component document ref)))
      (is (equal app (gethash "name" (gethash "component" (gethash "metadata" document))))
          "the named system is the document's subject, not a component")
      (is (not (null entry)) "the dependency is a component")
      (when entry
        (is (string= "1.2.3" (gethash "version" entry)))
        (is (string= "Fixture-Licence-1"
                     (gethash "name" (gethash "license" (aref (gethash "licenses" entry) 0)))))
        (is (string= "directory" (%property entry "cons:source"))
            "a system ASDF found outside Quicklisp and outside git is described as a directory"))
      (is (member ref (coerce (gethash "dependsOn"
                                       (find (format nil "asdf:~A" app)
                                             (gethash "dependencies" document)
                                             :key (lambda (d) (gethash "ref" d)) :test #'string=))
                              'list)
                  :test #'string=)
          "the graph records that the app depends on it")
      (is (null (find "cons-sbom-not-there" (sbom:sbom-components document) :test #'search))
          "a (:feature …) clause that does not hold here adds nothing")
      (when (uiop:featurep :unix)
        (is (member "sbcl-contrib:sb-posix" (sbom:sbom-components document) :test #'string=))
        (is (null (member "asdf:sb-posix" (sbom:sbom-components document) :test #'string=))
            "a contrib is one sbcl-contrib component, however it was named"))
      ;; Now the same system without the dependency.
      (%write directory (format nil "~A.asd" app) (%app-asd app dep nil))
      (asdf:clear-system app)
      (asdf:clear-system dep)
      (let ((again (sbom:sbom app)))
        (is (null (%component again ref)) "removing the dependency removes its entry")
        (is (not (null (%component again "asdf:alexandria"))) "control: the others stay")))))

(test a-directory-system-s-sha256-covers-its-asd-and-its-files
  (with-sbom-fixture (app dep directory)
    (let* ((entry (%component (sbom:sbom app) (format nil "asdf:~A" dep)))
           ;; Computed here, from the two files the fixture wrote, as the property describes it.
           (expected
             (let ((d (ironclad:make-digest :sha256)))
               (dolist (name (sort (list (format nil "~A.asd" dep) "dep.lisp") #'string<))
                 (ironclad:update-digest
                  d (sb-ext:string-to-octets
                     (format nil "~A~C~A~%" name (code-char 0)
                             (%hex (%file-sha256 (merge-pathnames name directory))))
                     :external-format :utf-8)))
               (%hex (ironclad:produce-digest d)))))
      (is (string= expected (%hash entry "SHA-256")))
      (%write directory "dep.lisp" "(in-package #:cl-user) ; changed")
      (asdf:clear-system dep)
      (is (string/= expected (%hash (%component (sbom:sbom app) (format nil "asdf:~A" dep))
                                    "SHA-256"))
          "a changed file changes the hash"))))

(defun %releases-line (project)
  "The line for PROJECT in the Quicklisp dist's releases.txt, split at spaces, read from the file."
  (let ((file (merge-pathnames "releases.txt"
                               (uiop:symbol-call :ql-dist :base-directory
                                                 (uiop:symbol-call :ql-dist :dist "quicklisp")))))
    (with-open-file (in file)
      (loop for line = (read-line in nil)
            while line
            when (and (> (length line) (length project))
                      (string= (format nil "~A " project) line :end2 (1+ (length project))))
              return (uiop:split-string line :separator " ")))))

(test a-quicklisp-dependency-carries-the-dist-s-archive-url-and-checksums
  (with-sbom-fixture (app dep directory)
    (let* ((entry (%component (sbom:sbom app) "asdf:alexandria"))
           (from-ql (and (find-package "QL-DIST")
                         (let ((release (uiop:symbol-call :ql-dist :release
                                                          (uiop:symbol-call :ql-dist :find-system
                                                                            "alexandria"))))
                           (uiop:subpathp (asdf:system-source-directory "alexandria")
                                          (uiop:symbol-call :ql-dist :base-directory release))))))
      (is (not (null entry)))
      (if (not from-ql)
          (skip "ASDF found alexandria outside Quicklisp on this host, so there is no dist line to compare")
          (destructuring-bind (project url size md5 content-sha1 prefix &rest files)
              (%releases-line "alexandria")
            (declare (ignore project size files))
            (is (string= "quicklisp" (%property entry "cons:source")))
            (is (string= url (gethash "url" (aref (gethash "externalReferences" entry) 0))))
            (is (string= md5 (%hash entry "MD5")))
            (is (string= content-sha1 (%property entry "quicklisp:content-sha1")))
            (is (string= prefix (%property entry "quicklisp:release")))
            (let ((archive (uiop:symbol-call :ql-dist :local-archive-file
                                             (uiop:symbol-call :ql-dist :release
                                                               (uiop:symbol-call :ql-dist :find-system
                                                                                 "alexandria")))))
              (when (probe-file archive)
                (is (string= (%hex (%file-sha256 archive))
                             (%hash entry "SHA-256"))))))))))

(test models-are-machine-learning-model-components
  (with-sbom-fixture (app dep directory)
    (let ((entry (%component (sbom:sbom app :models (list (list :name "embed" :version "r2"
                                                                :sha256 "ab12" :url "https://example.invalid/m.gguf"
                                                                :license "Apache-2.0")))
                             "model:embed")))
      (is (string= "machine-learning-model" (gethash "type" entry)))
      (is (string= "ab12" (%hash entry "SHA-256")))
      (is (string= "Apache-2.0"
                   (gethash "name" (gethash "license" (aref (gethash "licenses" entry) 0))))))))

(test an-unknown-system-is-a-condition-naming-it
  (handler-case (progn (sbom:sbom "cons-sbom-no-such-system") (fail "no condition"))
    (sbom:unknown-system (c)
      (is (string= "cons-sbom-no-such-system" (sbom:unknown-system-name c))))))

(test the-same-graph-gives-the-same-bytes
  (with-sbom-fixture (app dep directory)
    (is (string= (with-output-to-string (s) (sbom:write-sbom app s))
                 (with-output-to-string (s) (sbom:write-sbom app s))))))

;;; --- from review on #1485 ------------------------------------------------------------------

(test a-require-that-asdf-provides-is-an-ordinary-system
  ;; On SBCL, REQUIRE hands a name it does not supply itself to ASDF, so (:require "DEP") names
  ;; the fixture system, which must appear as asdf:DEP and be walked, not as an SBCL contrib.
  (with-sbom-fixture (app dep directory)
    (%write directory (format nil "~A.asd" app)
            (format nil "(defsystem ~S :depends-on ((:require ~S)) :components ((:file \"app\")))~%" app dep))
    (asdf:clear-system app)
    (let ((refs (sbom:sbom-components (sbom:sbom app))))
      (is (member (format nil "asdf:~A" dep) refs :test #'string=))
      (is (null (member (format nil "sbcl-contrib:~A" dep) refs :test #'string=))))))

(test a-require-nobody-provides-is-an-unknown-system
  (with-sbom-fixture (app dep directory)
    (%write directory (format nil "~A.asd" app)
            (format nil "(defsystem ~S :depends-on ((:require \"cons-sbom-no-such-module\")) :components ((:file \"app\")))~%" app))
    (asdf:clear-system app)
    (signals sbom:unknown-system (sbom:sbom app))))

(test a-contrib-as-the-subject-is-described-once-and-referred-to-consistently
  #+unix
  (let* ((document (sbom:sbom "sb-posix"))
         (subject (gethash "component" (gethash "metadata" document)))
         (refs (map 'list (lambda (d) (gethash "ref" d)) (gethash "dependencies" document))))
    (is (equal "sbcl-contrib:sb-posix" (gethash "bom-ref" subject)))
    (is (member "sbcl-contrib:sb-posix" refs :test #'string=))
    (is (null (member "asdf:sb-posix" refs :test #'string=)))
    (is (null (member "sbcl-contrib:sb-posix" (sbom:sbom-components document) :test #'string=))))
  #-unix (skip "sb-posix is a Unix contrib"))

(test a-git-remote-is-published-only-as-a-uri-without-a-local-path-or-credentials
  (flet ((pub (r) (cons/sbom::%public-remote r)))
    (is (equal "ssh://github.com/coalton-lang/coalton.git"
               (pub "git@github.com:coalton-lang/coalton.git")))
    (is (equal "https://example.org/owner/repo.git"
               (pub "https://user:token@example.org/owner/repo.git")))
    (is (null (pub "/home/builder/private/source")))
    (is (null (pub "file:///home/builder/private/source")))
    (is (null (pub "../sibling")))
    (is (null (pub "C:\\work\\source")))))

(test package-url-fields-are-percent-encoded
  (is (equal "pkg:generic/cl%2Bssl@1.0" (cons/sbom::%purl nil "cl+ssl" "1.0")))
  (is (equal "pkg:generic/sbcl-contrib/sb-posix@2.6" (cons/sbom::%purl "sbcl-contrib" "sb-posix" "2.6")))
  (is (equal "pkg:generic/x?download_url=http%3A%2F%2Fh%2Fa%26b%23c"
             (cons/sbom::%purl nil "x" nil (list (cons "download_url" "http://h/a&b#c"))))))
