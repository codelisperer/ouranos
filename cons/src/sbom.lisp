;;;; sbom.lisp --- a CycloneDX bill of materials from an ASDF system graph (#1461).
;;;;
;;;; Syft, which Iron Bank's pipeline runs, does not read ASDF systems or Quicklisp, so an image
;;;; built from Lisp sources has none of its Lisp dependencies in Syft's SBOM. SBOM writes them
;;;; from the graph ASDF holds: it finds the systems and reads their definitions, and compiles
;;;; nothing.
;;;;
;;;; Each component is one primary system (the name of its .asd), because that is the unit a
;;;; source and a checksum belong to. Where a component came from is decided by the directory
;;;; ASDF found it in, not by its name: a system that Quicklisp also carries but that ASDF found
;;;; in another tree is described as that tree.
;;;;
;;;; The document has no timestamp and no serial number, and its components and dependencies
;;;; are sorted, so the same graph always gives the same bytes and two documents can be
;;;; compared with diff.

(defpackage #:cons/sbom
  (:use #:cl)
  (:local-nicknames (#:jzon #:com.inuoe.jzon))
  (:export #:sbom #:write-sbom #:sbom-components #:unknown-system #:unknown-system-name))
(in-package #:cons/sbom)

(define-condition unknown-system (error)
  ((name :initarg :name :reader unknown-system-name))
  (:report (lambda (c s)
             (format s "ASDF cannot find the system ~S, so no bill of materials can be made for it."
                     (unknown-system-name c))))
  (:documentation "The system SBOM was asked about, or one it depends on, cannot be found."))

;;; --- the graph -------------------------------------------------------------------------------

(defun %dependency (spec)
  "What the dependency SPEC names, for the host this runs on: (:system NAME), (:require NAME), or
NIL for a (:feature …) clause that does not hold here."
  (cond ((or (stringp spec) (symbolp spec)) (list :system (asdf:coerce-name spec)))
        ((not (consp spec)) nil)
        ((eq (first spec) :feature)
         (when (uiop:featurep (second spec)) (%dependency (third spec))))
        ((eq (first spec) :version) (%dependency (second spec)))
        ((eq (first spec) :require) (%required (asdf:coerce-name (second spec))))
        (t nil)))

(defun %required (name)
  "What (:require NAME) names. On SBCL, REQUIRE can hand a name to ASDF, so a name ASDF finds that
is not one of SBCL's contribs is an ordinary system: (:system NAME). A name SBCL supplies is
(:require NAME). Signals UNKNOWN-SYSTEM for a name neither provides."
  (let ((system (asdf:find-system name nil)))
    (cond ((and system (not (%contrib-system-p system))) (list :system name))
          ((or system (%sbcl-module-p name)) (list :require name))
          (t (error 'unknown-system :name name)))))

(defun %contrib-system-p (system)
  "True when SYSTEM is one of SBCL's contribs, such as sb-posix. The .asd SBCL ships for each one
gives it the class ASDF:REQUIRE-SYSTEM, which says that REQUIRE loads it.

SBCL's home directory cannot decide this (#1577). In a saved executable such as bin/cons it is
NIL, and on Linux it can be written with a .. in it, as in bin/../lib/sbcl/, which is not a prefix
of the directory ASDF gives."
  (typep system 'asdf:require-system))

(defun %sbcl-module-p (name)
  "True when SBCL's own directory has a contrib called NAME, as REQUIRE looks for it."
  (let ((home (sb-int:sbcl-homedir-pathname)))
    (and home
         (some (lambda (type)
                 (probe-file (merge-pathnames (make-pathname :directory '(:relative "contrib")
                                                             :name (string-downcase name)
                                                             :type type)
                                              home)))
               '("fasl" "asd"))
         t)))

(defun %direct-dependencies (system)
  (remove nil (mapcar #'%dependency
                      (append (asdf:system-defsystem-depends-on system)
                              (asdf:system-depends-on system)))))

(defun %find (name)
  (or (asdf:find-system name nil) (error 'unknown-system :name name)))

(defun %walk (roots)
  "Every system that one of ROOTS, a list of system names, depends on, ROOTS included, as a hash
table from system name to the list of dependencies %DEPENDENCY returned for it."
  (let ((seen (make-hash-table :test #'equal))
        (queue (copy-list roots)))
    (loop while queue
          do (let ((name (pop queue)))
               (unless (gethash name seen)
                 (let ((deps (%direct-dependencies (%find name))))
                   (setf (gethash name seen) deps)
                   (dolist (d deps)
                     (when (eq (first d) :system) (push (second d) queue)))))))
    seen))

;;; --- where a primary system came from --------------------------------------------------------

(defun %ql (name &rest args)
  "Call the function NAME in Quicklisp's QL-DIST package, or NIL when Quicklisp is not loaded."
  (let ((package (find-package "QL-DIST")))
    (when package (apply (find-symbol name package) args))))

(defun %quicklisp-release (primary directory)
  "The Quicklisp release PRIMARY was loaded from, when DIRECTORY, where ASDF found it, is inside
that release's installed directory; otherwise NIL."
  (let* ((system (ignore-errors (%ql "FIND-SYSTEM" primary)))
         (release (and system (%ql "RELEASE" system))))
    (when (and release (%ql "INSTALLEDP" release)
               (uiop:subpathp directory (%ql "BASE-DIRECTORY" release)))
      release)))

(defun %sha256-file (path)
  "The hex SHA-256 of the file at PATH.

THE BUFFER IS PASSED, NOT LEFT TO IRONCLAD (#1214). Without :BUFFER, Ironclad reads the file into a
128 KiB array allocated on the stack, and on Windows SBCL that kills the image with an access
violation. A heap array of 64 KiB, as scripts/check-assets.lisp passes, gives the same digest."
  (ironclad:byte-array-to-hex-string
   (ironclad:digest-file :sha256 path
                         :buffer (make-array 65536 :element-type '(unsigned-byte 8)))))

(defun %source-files (primary systems)
  "PRIMARY's .asd and every file of a component of SYSTEMS, the systems of PRIMARY that were
reached, that exists on disk; each once."
  (let ((files '()))
    (labels ((walk (c)
               (typecase c
                 (asdf:parent-component (mapc #'walk (asdf:component-children c)))
                 (asdf:file-component
                  (let ((p (asdf:component-pathname c)))
                    (when (and p (probe-file p)) (pushnew (truename p) files :test #'equal)))))))
      (let ((asd (asdf:system-source-file (%find primary))))
        (when (and asd (probe-file asd)) (push (truename asd) files)))
      (dolist (s systems) (walk (%find s))))
    files))

(defun %relative (path directory)
  (let ((r (enough-namestring path directory)))
    (substitute #\/ #\\ r)))

(defun %source-files-sha256 (directory files)
  "A SHA-256 over FILES: for each, sorted by its path relative to DIRECTORY, that path, a NUL,
the hex SHA-256 of the file and a newline."
  (let ((digest (ironclad:make-digest :sha256)))
    (dolist (entry (sort (mapcar (lambda (f) (cons (%relative f directory) f)) files)
                         #'string< :key #'car))
      (ironclad:update-digest
       digest (sb-ext:string-to-octets (format nil "~A~C~A~%" (car entry) (code-char 0)
                                               (%sha256-file (cdr entry)))
                                       :external-format :utf-8)))
    (ironclad:byte-array-to-hex-string (ironclad:produce-digest digest))))

(defun %git (directory &rest args)
  "The output of git ARGS run in DIRECTORY, trimmed, or NIL when git fails or cannot be started,
as on a host without git. Then the component is described as a plain directory."
  (handler-case
      (multiple-value-bind (out err code)
          (uiop:run-program (list* "git" "-C" (uiop:native-namestring directory) args)
                            :output :string :error-output nil :ignore-error-status t)
        (declare (ignore err))
        (and (eql code 0) (string-trim '(#\Space #\Newline #\Return) out)))
    (error () nil)))

(defun %public-remote (remote)
  "REMOTE, a git remote URL, as a URL that can be published, or NIL.
  - An scp-style remote, such as git@github.com:owner/repo.git, becomes
    ssh://github.com/owner/repo.git, because the scp form is not a URI.
  - A local remote, a path or a file: URL, is NIL, because it would publish a path on the machine
    that built the bill of materials.
  - Any user name or password before the host is removed."
  (let* ((scheme-end (search "://" remote))
         (colon (position #\: remote))
         (slash (position #\/ remote)))
    (cond ((and scheme-end (string-equal "file" (subseq remote 0 scheme-end))) nil)
          (scheme-end (%without-credentials remote))
          ;; host:path with the host before any slash, and longer than one character so that a
          ;; Windows drive letter such as C:\ is not read as a host.
          ((and colon (> colon 1) (or (null slash) (< colon slash)))
           (let* ((host (subseq remote 0 colon))
                  (at (position #\@ host :from-end t)))
             (format nil "ssh://~A/~A" (if at (subseq host (1+ at)) host)
                     (string-left-trim "/" (subseq remote (1+ colon))))))
          (t nil))))

(defun %without-credentials (url)
  "URL with any user name or password before its host removed."
  (let* ((scheme-end (search "://" url))
         (host-start (and scheme-end (+ scheme-end 3)))
         (at (and host-start (position #\@ url :start host-start
                                                :end (or (position #\/ url :start host-start)
                                                         (length url))))))
    (if at (concatenate 'string (subseq url 0 host-start) (subseq url (1+ at))) url)))

;;; --- the document ----------------------------------------------------------------------------

(defun %object (&rest pairs)
  "A JSON object from alternating keys and values, leaving out each key whose value is NIL."
  (let ((h (make-hash-table :test #'equal)))
    (loop for (k v) on pairs by #'cddr
          when v do (setf (gethash k h) v))
    h))

(defun %property (name value) (%object "name" name "value" value))

(defun %purl-encode (string)
  "STRING percent-encoded for a package URL: every octet of its UTF-8 form except the letters,
digits and . - _ ~ becomes %XX."
  (with-output-to-string (out)
    (loop for octet across (sb-ext:string-to-octets string :external-format :utf-8)
          for c = (code-char octet)
          do (if (or (char<= #\a c #\z) (char<= #\A c #\Z) (char<= #\0 c #\9) (find c ".-_~"))
                 (write-char c out)
                 (format out "%~2,'0X" octet)))))

(defun %purl (namespace name version &optional qualifiers)
  "A pkg:generic package URL. NAMESPACE, NAME, VERSION and each qualifier value are
percent-encoded; QUALIFIERS is an alist of key and value, with keys in lower case."
  (format nil "pkg:generic/~@[~A/~]~A~@[@~A~]~@[?~A~]"
          (and namespace (%purl-encode namespace))
          (%purl-encode name)
          (and version (%purl-encode version))
          (and qualifiers
               (format nil "~{~A~^&~}"
                       (mapcar (lambda (q) (format nil "~A=~A" (car q) (%purl-encode (cdr q))))
                               (sort (copy-list qualifiers) #'string< :key #'car))))))

(defun %licenses (license)
  (when (and (stringp license) (plusp (length license)))
    (vector (%object "license" (%object "name" license)))))

(defun %quicklisp-component (primary system release)
  (let* ((prefix (%ql "PREFIX" release))
         (project (%ql "PROJECT-NAME" release))
         (version (if (and (> (length prefix) (1+ (length project)))
                           (string= project prefix :end2 (length project)))
                      (subseq prefix (1+ (length project)))
                      prefix))
         (url (%ql "ARCHIVE-URL" release))
         (archive (%ql "LOCAL-ARCHIVE-FILE" release))
         (dist (%ql "DIST" release)))
    (%object
     "type" "library" "bom-ref" (format nil "asdf:~A" primary) "name" primary "version" version
     "description" (asdf:system-description system)
     "licenses" (%licenses (asdf:system-license system))
     "purl" (%purl nil primary version (list (cons "download_url" url)))
     "hashes" (coerce (remove nil (list (%object "alg" "MD5" "content" (%ql "ARCHIVE-MD5" release))
                                        (when (and archive (probe-file archive))
                                          (%object "alg" "SHA-256"
                                                   "content" (%sha256-file archive)))))
                      'vector)
     "externalReferences" (vector (%object "type" "distribution" "url" url))
     "properties" (vector (%property "cons:source" "quicklisp")
                          (%property "cons:hashes-cover" "the release archive")
                          (%property "quicklisp:dist" (format nil "~A ~A" (%ql "NAME" dist)
                                                              (%ql "VERSION" dist)))
                          (%property "quicklisp:release" prefix)
                          (%property "quicklisp:content-sha1"
                                     (%ql "ARCHIVE-CONTENT-SHA1" release))))))

(defun %tree-component (primary system directory systems)
  (let* ((top (%git directory "rev-parse" "--show-toplevel"))
         (commit (and top (%git directory "rev-parse" "HEAD")))
         (remote (and top (%public-remote
                           (or (%git directory "config" "--get" "remote.origin.url") ""))))
         (dirty (and top (plusp (length (or (%git directory "status" "--porcelain" "--" ".") ""))))))
    (%object
     "type" "library" "bom-ref" (format nil "asdf:~A" primary) "name" primary
     "version" (asdf:component-version system)
     "description" (asdf:system-description system)
     "licenses" (%licenses (asdf:system-license system))
     "purl" (%purl nil primary (asdf:component-version system))
     "hashes" (vector (%object "alg" "SHA-256"
                               "content" (%source-files-sha256
                                          directory (%source-files primary systems))))
     "externalReferences" (when remote
                            (vector (%object "type" "vcs"
                                             "url" remote
                                             "comment" (and commit (format nil "commit ~A" commit)))))
     "properties" (coerce
                   (remove nil
                           (list (%property "cons:source" (if top "git" "directory"))
                                 (%property "cons:hashes-cover"
                                            "the .asd and each component file: SHA-256 over each file's path relative to the .asd's directory, a NUL, its hex SHA-256 and a newline, sorted by path")
                                 (when commit (%property "git:commit" commit))
                                 (when top (%property "git:modified" (if dirty "true" "false")))))
                   'vector))))

(defun %require-component (name)
  (let ((version (lisp-implementation-version)))
    (%object "type" "library" "bom-ref" (format nil "sbcl-contrib:~A" name) "name" name
             "version" version "group" "sbcl-contrib"
             "purl" (%purl "sbcl-contrib" name version)
             "properties" (vector (%property "cons:source" "the SBCL that ran this")))))

(defun %model-component (model)
  "A machine-learning-model component from MODEL, a plist with :NAME, :VERSION, :SHA256, :URL and
:LICENSE (#1458)."
  (destructuring-bind (&key name version sha256 url license &allow-other-keys) model
    (%object "type" "machine-learning-model" "bom-ref" (format nil "model:~A" name) "name" name
             "version" version
             "licenses" (%licenses license)
             "hashes" (and sha256 (vector (%object "alg" "SHA-256" "content" sha256)))
             "externalReferences" (and url (vector (%object "type" "distribution" "url" url))))))

(defun %primary (name) (asdf:primary-system-name name))

(defun %contrib-p (primary)
  "True when the primary system named PRIMARY is one of SBCL's contribs, such as sb-posix."
  (%contrib-system-p (%find primary)))

(defun %ref (dependency)
  (destructuring-bind (kind name) dependency
    (ecase kind
      (:system (if (%contrib-p (%primary name))
                   (format nil "sbcl-contrib:~A" (%primary name))
                   (format nil "asdf:~A" (%primary name))))
      (:require (format nil "sbcl-contrib:~A" name)))))

(defun %primary-component (primary systems)
  "The component for PRIMARY, of which SYSTEMS were reached, or NIL for a system with no source
directory, which ASDF provides itself or which the implementation does."
  (let* ((system (%find primary))
         (directory (asdf:system-source-directory system)))
    (when directory
      (let ((release (%quicklisp-release primary directory)))
        (if release
            (%quicklisp-component primary system release)
            (%tree-component primary system directory systems))))))

(defun sbom (systems &key models)
  "A CycloneDX 1.5 bill of materials for SYSTEMS, an ASDF system or a list of them, as a hash table
ready for jzon. Its components are the primary systems that SYSTEMS depend on, directly or not,
each with its version, licence, source and a SHA-256; the SBCL contribs they require; and MODELS,
a list of plists for machine-learning-model components (#1458), each with :NAME, :VERSION,
:SHA256, :URL and :LICENSE.

The first system's own primary system is the document's subject, in metadata.component. The
primary system of every other one is a component (#1576). When there is more than one system,
metadata.properties has a cons:system property for each, in the order given. Signals
UNKNOWN-SYSTEM when one of SYSTEMS, or a system one depends on, cannot be found."
  (let* ((roots (mapcar #'asdf:coerce-name (if (listp systems) systems (list systems))))
         (graph (%walk (or roots (error "SBOM needs at least one system."))))
         (root-primary (%primary (first roots)))
         (by-primary (make-hash-table :test #'equal))
         (edges (make-hash-table :test #'equal))
         (requires '()))
    (maphash (lambda (name deps)
               (let ((from (%ref (list :system name))))
                 (push name (gethash (%primary name) by-primary))
                 (dolist (d deps)
                   (when (or (eq (first d) :require)
                             (and (eq (first d) :system) (%contrib-p (%primary (second d)))))
                     (pushnew (%primary (second d)) requires :test #'string=))
                   (let ((to (%ref d)))
                     (unless (string= to from) (pushnew to (gethash from edges) :test #'string=))))))
             graph)
    ;; A contrib named after the first system is a component, whether or not another requires it.
    (dolist (root (rest roots))
      (when (%contrib-p (%primary root)) (pushnew (%primary root) requires :test #'string=)))
    ;; A contrib as the first system is the subject, so it is not also a component.
    (when (%contrib-p root-primary)
      (setf requires (remove root-primary requires :test #'string=)))
    (let ((subject (and (%contrib-p root-primary) (%require-component root-primary)))
          (components '()))
      (maphash (lambda (primary systems)
                 (let ((c (and (not (%contrib-p primary))
                               (%primary-component primary systems))))
                   (cond ((null c))
                         ((string= primary root-primary) (setf subject c))
                         (t (push c components)))))
               by-primary)
      (setf components (append components (mapcar #'%require-component requires)
                               (mapcar #'%model-component models)))
      (let ((known (cons (%ref (list :system root-primary))
                         (mapcar (lambda (c) (gethash "bom-ref" c)) components))))
        (%object
         "bomFormat" "CycloneDX" "specVersion" "1.5" "version" 1
         "metadata" (%object "component" subject
                             "tools" (%object "components"
                                              (vector (%object "type" "application"
                                                               "name" "cons sbom")))
                             "properties" (when (rest roots)
                                            (map 'vector (lambda (r) (%property "cons:system" r))
                                                 roots)))
         "components" (coerce (sort components #'string< :key (lambda (c) (gethash "bom-ref" c)))
                              'vector)
         "dependencies"
         (coerce (loop for ref in (sort (copy-list known) #'string<)
                       collect (%object "ref" ref
                                        "dependsOn"
                                        (coerce (sort (remove-if-not
                                                       (lambda (to) (member to known :test #'string=))
                                                       (copy-list (gethash ref edges)))
                                                      #'string<)
                                                'vector)))
                 'vector))))))

(defun sbom-components (document)
  "The bom-ref of each component of DOCUMENT, a hash table SBOM returned, in order."
  (map 'list (lambda (c) (gethash "bom-ref" c)) (gethash "components" document)))

(defun write-sbom (systems stream &key models)
  "Write SBOM's document for SYSTEMS, a system or a list of them, to STREAM as indented JSON,
ending with a newline."
  (jzon:stringify (sbom systems :models models) :stream stream :pretty t)
  (terpri stream))
