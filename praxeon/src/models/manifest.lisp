;;;; manifest.lisp --- read the model manifest and verify the files it lists (#1458).
;;;;
;;;; A manifest is one s-expression:
;;;;
;;;;   (:model-manifest
;;;;    (:model :role :embed
;;;;            :model-id "granite-embedding-english-r2"
;;;;            :path "granite-embedding-english-r2.Q8_0.gguf"
;;;;            :size 291123456
;;;;            :sha256 "<64 hex digits>"
;;;;            :source "https://huggingface.co/<org>/<repo>"
;;;;            :revision "<commit>"
;;;;            :licence "Apache-2.0"
;;;;            :origin "<developer, country>"
;;;;            :origin-record "<path to the reviewed origin record>"
;;;;            :width 768)
;;;;    ...)
;;;;
;;;; It is read with AION/SEXP:READ-DATA, so it holds plain data only: nothing in it is evaluated
;;;; and no symbol is interned. ; comments are allowed.

(in-package #:praxeon/models)

;;; --- conditions ---------------------------------------------------------------------------

(define-condition model-manifest-invalid (cnd:praxeon-error)
  ((path :initarg :path :reader model-manifest-invalid-path)
   (entry :initarg :entry :initform nil :reader model-manifest-invalid-entry)
   (field :initarg :field :initform nil :reader model-manifest-invalid-field)
   (detail :initarg :detail :reader model-manifest-invalid-detail))
  (:report (lambda (c s)
             (format s "The model manifest ~A is not valid~@[ at model ~D~]~@[, field ~(~S~)~]: ~A"
                     (model-manifest-invalid-path c) (model-manifest-invalid-entry c)
                     (model-manifest-invalid-field c) (model-manifest-invalid-detail c))))
  (:documentation "Signalled when the model manifest cannot be read or an entry is malformed or
incomplete (#1458). ENTRY is the 1-based position of the model entry, or NIL for the manifest as a
whole. FIELD is the keyword of the field at fault, or NIL."))

(define-condition model-file-mismatch (cnd:praxeon-error)
  ((file :initarg :file :reader model-file-mismatch-file)
   (field :initarg :field :reader model-file-mismatch-field)
   (expected :initarg :expected :initform nil :reader model-file-mismatch-expected)
   (actual :initarg :actual :initform nil :reader model-file-mismatch-actual))
  (:report (lambda (c s)
             (if (eq :missing (model-file-mismatch-field c))
                 (format s "The model file ~A is listed in the manifest but does not exist, so the service does not start."
                         (model-file-mismatch-file c))
                 (format s "The model file ~A has ~(~A~) ~A, and the manifest lists ~A, so the service does not start. Replace the file with the reviewed one, or review this file and update the manifest."
                         (model-file-mismatch-file c) (model-file-mismatch-field c)
                         (model-file-mismatch-actual c) (model-file-mismatch-expected c)))))
  (:documentation "Signalled when a model file listed in the manifest is missing, or its size or
SHA-256 differs from the manifest's (#1458). FIELD is :MISSING, :SIZE or :SHA256. EXPECTED is the
manifest's value and ACTUAL the measured one. FILE is the file's path."))

(define-condition unlisted-model-file (cnd:praxeon-error)
  ((file :initarg :file :reader unlisted-model-file-file))
  (:report (lambda (c s)
             (format s "The model directory holds ~A, which the model manifest does not list, so the service does not start. Remove the file, or review it and add it to the manifest."
                     (unlisted-model-file-file c))))
  (:documentation "Signalled when the model directory holds a file the manifest does not list
(#1458). Every file in the directory, at any depth, must be listed, except the manifest itself."))

;;; --- the manifest -------------------------------------------------------------------------

(defstruct (model-entry (:conc-name model-) (:constructor %make-model-entry) (:copier nil))
  "One model file listed in the manifest. FILE is the absolute path PATH names."
  (role nil :read-only t) (id nil :read-only t) (path nil :read-only t) (file nil :read-only t)
  (size nil :read-only t) (sha256 nil :read-only t) (source nil :read-only t)
  (revision nil :read-only t) (licence nil :read-only t) (origin nil :read-only t)
  (origin-record nil :read-only t) (width nil :read-only t))

(defstruct (manifest (:constructor %make-manifest) (:copier nil))
  "A model manifest: the file it was read from, the directory its PATHs are relative to, and its
model entries in the order listed."
  (path nil :read-only t) (directory nil :read-only t) (models '() :read-only t))

(defparameter +roles+ '(:chat :embed :rerank))

(defparameter +fields+
  '(:role :model-id :path :size :sha256 :source :revision :licence :origin :origin-record :width)
  "Every field a model entry may have. All are required, except :WIDTH, which an :EMBED entry
must have and no other may.")

(defun %invalid (path entry field fmt &rest args)
  (error 'model-manifest-invalid :path path :entry entry :field field
                                 :detail (apply #'format nil fmt args)))

(defun %non-empty-string-p (x) (and (stringp x) (plusp (length x))))

(defun %hex-p (string)
  (and (stringp string) (= 64 (length string))
       (every (lambda (c) (find c "0123456789abcdef")) string)))

(defun %relative-path-p (string)
  "True when STRING is a relative path inside the model directory: not empty, not absolute, no
drive, no backslash, and no empty, . or .. component."
  (and (%non-empty-string-p string)
       (not (find #\\ string))
       (not (find #\: string))
       (not (char= #\/ (char string 0)))
       (loop for start = 0 then (1+ slash)
             for slash = (position #\/ string :start start)
             for part = (subseq string start slash)
             always (and (plusp (length part)) (string/= part ".") (string/= part ".."))
             while slash)))

(defun %parse-entry (form index manifest-path directory)
  (unless (and (consp form) (eq :model (first form)))
    (%invalid manifest-path index nil "an entry is not a (:MODEL ...) list"))
  (let ((plist (rest form)))
    (unless (evenp (or (ignore-errors (list-length plist)) 1))
      (%invalid manifest-path index nil "the entry is not a list of fields and values"))
    (loop for (key) on plist by #'cddr
          do (cond ((sexp:unknown-keyword-p key)
                    (%invalid manifest-path index nil "unknown field :~(~A~)"
                              (sexp:unknown-keyword-name key)))
                   ((not (member key +fields+))
                    (%invalid manifest-path index nil "unknown field ~S" key))
                   ((/= 1 (loop for (k) on plist by #'cddr count (eq k key)))
                    (%invalid manifest-path index key "the field is given more than once"))))
    (flet ((field (key) (getf plist key '%absent)))
      (dolist (key (remove :width +fields+))
        (when (eq '%absent (field key))
          (%invalid manifest-path index key "the field is missing")))
      (let ((role (field :role)))
        (unless (member role +roles+)
          (%invalid manifest-path index :role "~A is not one of ~{~S~^, ~}"
                    (if (sexp:unknown-keyword-p role)
                        (format nil ":~(~A~)" (sexp:unknown-keyword-name role))
                        (prin1-to-string role))
                    +roles+))
        (dolist (key '(:model-id :source :revision :licence :origin :origin-record))
          (unless (%non-empty-string-p (field key))
            (%invalid manifest-path index key "the value is not a non-empty string")))
        (unless (%relative-path-p (field :path))
          (%invalid manifest-path index :path
                    "~S is not a relative path inside the model directory" (field :path)))
        (unless (typep (field :size) '(integer 1))
          (%invalid manifest-path index :size "the value is not a positive integer"))
        (unless (%hex-p (field :sha256))
          (%invalid manifest-path index :sha256 "the value is not 64 lowercase hex digits"))
        (cond ((eq role :embed)
               (unless (typep (field :width) '(integer 1))
                 (%invalid manifest-path index :width
                           "an :EMBED model needs its width as a positive integer")))
              ((not (eq '%absent (field :width)))
               (%invalid manifest-path index :width "only an :EMBED model has a width")))
        (%make-model-entry
         :role role :id (field :model-id) :path (field :path)
         :file (merge-pathnames (uiop:parse-unix-namestring (field :path)) directory)
         :size (field :size) :sha256 (field :sha256) :source (field :source)
         :revision (field :revision) :licence (field :licence) :origin (field :origin)
         :origin-record (field :origin-record)
         :width (let ((w (field :width))) (if (eq w '%absent) nil w)))))))

(defun %manifest-text (path)
  "The text of the manifest at PATH, up to one character more than SEXP:*MAX-INPUT*. READ-DATA is
given the text as a string, not the stream, because only for a string does it refuse text after
the datum: from a stream it reads one datum and stops, so a manifest followed by another form
was accepted (train 114's review). A file longer than the limit is cut one character past it,
and READ-DATA then refuses it as too long, as it did when it read the stream."
  (with-open-file (in path :external-format :utf-8)
    (let* ((buffer (make-string (1+ sexp:*max-input*)))
           (count (read-sequence buffer in)))
      (subseq buffer 0 count))))

(defun read-model-manifest (path &key directory)
  "Read the model manifest at PATH and return it. Its PATHs are relative to DIRECTORY, or to the
manifest's own directory when DIRECTORY is NIL. Signals MODEL-MANIFEST-INVALID when the file
cannot be read, is not plain data, or has an entry that is malformed or incomplete, or when two
entries name the same path or the same model id. Nothing is hashed here."
  (let* ((path (uiop:ensure-pathname path :want-file t))
         (directory (uiop:ensure-directory-pathname
                     (or directory (uiop:pathname-directory-pathname path))))
         (datum (handler-case
                    (sexp:read-data (%manifest-text path) :comments :skip :intern-keywords :existing)
                  (sexp:unsafe-data (e) (%invalid path nil nil "~A" e))
                  (file-error (e) (%invalid path nil nil "~A" e)))))
    (unless (and (consp datum) (eq :model-manifest (first datum)) (consp (rest datum))
                 (ignore-errors (list-length datum)))
      (%invalid path nil nil "the file is not a (:MODEL-MANIFEST (:MODEL ...) ...) list with at least one model"))
    (let ((models (loop for form in (rest datum)
                        for index from 1
                        collect (%parse-entry form index path directory))))
      (loop for m in models
            for index from 1
            for earlier = (subseq models 0 (1- index))
            do (when (find (model-path m) earlier :key #'model-path :test #'string=)
                 (%invalid path index :path "~S is listed by an earlier entry too" (model-path m)))
               (when (find (model-id m) earlier :key #'model-id :test #'string=)
                 (%invalid path index :model-id "~S is listed by an earlier entry too" (model-id m))))
      (%make-manifest :path path :directory directory :models models))))

;;; --- verifying ----------------------------------------------------------------------------

(defun %entry-name (path)
  "PATH with its directory resolved to a truename and its own name kept, so that one directory
entry has one name however the directory was reached. On macOS the temporary directory is under
/var, a link to /private/var, and a model directory can be named through a link too. The entry's
own name is not resolved: a listed symbolic link to a model file stored elsewhere is the listed
entry, and a second, unlisted link to the same file is still a different entry."
  (let ((dir (probe-file (uiop:pathname-directory-pathname path))))
    (if dir (merge-pathnames (file-namestring path) dir) path)))

(defun %files-under (directory)
  "Every directory entry under DIRECTORY, at any depth, that is not a directory, named by
%ENTRY-NAME. UIOP:DIRECTORY-FILES does not resolve symbolic links, so a link is listed by its own
name."
  (let ((files '()))
    (uiop:collect-sub*directories directory t t
                                  (lambda (dir) (setf files (append (uiop:directory-files dir) files))))
    (mapcar #'%entry-name files)))

(defun verify-model-manifest (manifest)
  "Check the model files MANIFEST lists, then record their digests, and return MANIFEST. MANIFEST is
a manifest from READ-MODEL-MANIFEST, or a path, which is read first.

In this order, so that a wrong file is found before gigabytes are hashed:
1. Every file under the model directory, at any depth, must be listed, except the manifest
   itself; another signals UNLISTED-MODEL-FILE.
2. Every listed file must exist and have the listed size; otherwise MODEL-FILE-MISMATCH with
   :MISSING or :SIZE.
3. Every listed file's SHA-256, computed by the system's OpenSSL (AION/EVP:FILE-SHA256), must be
   the listed one; otherwise MODEL-FILE-MISMATCH with :SHA256. A file that changed size while it
   was read is a :SIZE mismatch.

When all hold, each entry's model id and digest go to PRAXEON/LLM:SET-MODEL-FILE-DIGESTS, which
replaces what an earlier call recorded. When any fails, nothing is recorded. Signals
AION/EVP:EVP-UNAVAILABLE when libcrypto cannot be loaded."
  (let* ((manifest (if (manifest-p manifest) manifest (read-model-manifest manifest)))
         (listed (mapcar (lambda (m) (%entry-name (model-file m))) (manifest-models manifest)))
         (manifest-file (%entry-name (manifest-path manifest))))
    (dolist (file (%files-under (manifest-directory manifest)))
      (unless (or (equal file manifest-file) (member file listed :test #'equal))
        (error 'unlisted-model-file :file (uiop:native-namestring file))))
    (dolist (m (manifest-models manifest))
      (let ((file (probe-file (model-file m))))
        (unless file
          (error 'model-file-mismatch :file (uiop:native-namestring (model-file m)) :field :missing))
        (let ((size (with-open-file (in file :element-type '(unsigned-byte 8)) (file-length in))))
          (unless (= size (model-size m))
            (error 'model-file-mismatch :file (uiop:native-namestring file) :field :size
                                        :expected (model-size m) :actual size)))))
    (dolist (m (manifest-models manifest))
      (let ((started (get-internal-real-time)))
        (multiple-value-bind (digest count) (evp:file-sha256 (model-file m))
          (unless (= count (model-size m))
            (error 'model-file-mismatch :file (uiop:native-namestring (model-file m)) :field :size
                                        :expected (model-size m) :actual count))
          (unless (string= digest (model-sha256 m))
            (error 'model-file-mismatch :file (uiop:native-namestring (model-file m)) :field :sha256
                                        :expected (model-sha256 m) :actual digest))
          (log:info "model file verified" :role (string-downcase (model-role m))
                                          :model-id (model-id m) :bytes count
                                          :ms (round (* 1000 (- (get-internal-real-time) started))
                                                     internal-time-units-per-second)))))
    (llm:set-model-file-digests (mapcar (lambda (m) (cons (model-id m) (model-sha256 m)))
                                        (manifest-models manifest)))
    manifest))

(defun verify-model-manifest-from-env ()
  "VERIFY-MODEL-MANIFEST for the manifest PRAXEON_MODEL_MANIFEST names, with its paths relative to
PRAXEON_MODEL_DIR when that is set. Returns the manifest, or NIL when PRAXEON_MODEL_MANIFEST is not
set, so an app calls it once at startup whether or not the deployment has a manifest."
  (let ((path (uiop:getenv "PRAXEON_MODEL_MANIFEST"))
        (dir (uiop:getenv "PRAXEON_MODEL_DIR")))
    (when (%non-empty-string-p path)
      (verify-model-manifest
       (read-model-manifest (uiop:parse-native-namestring path)
                            :directory (and (%non-empty-string-p dir)
                                            (uiop:parse-native-namestring dir :ensure-directory t)))))))
