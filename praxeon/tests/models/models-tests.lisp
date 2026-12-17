;;;; models-tests.lisp --- praxeon/models: the model manifest and the startup check (#1458).
;;;;
;;;; Each test builds a fresh model directory under the system's temporary directory and deletes
;;;; it afterwards. The digests in the manifests are computed with Ironclad, a second
;;;; implementation, so the check is not only compared with its own output.

(cl:defpackage #:praxeon/models/tests
  (:use #:cl #:fiveam)
  (:local-nicknames (#:models #:praxeon/models)
                    (#:llm #:praxeon/llm)
                    (#:retrieval #:praxeon/retrieval))
  (:export #:run-tests))

(in-package #:praxeon/models/tests)

(def-suite models :description "praxeon/models: the model manifest, verified at startup (#1458).")
(in-suite models)

(defun run-tests () (run! 'models))

;;; --- fixtures -----------------------------------------------------------------------------

(defun %fresh-directory ()
  (let ((dir (uiop:ensure-directory-pathname
              (merge-pathnames (format nil "praxeon-models-~36R/" (random (expt 36 10) (make-random-state t)))
                               (uiop:temporary-directory)))))
    (ensure-directories-exist dir)
    dir))

(defmacro with-model-directory ((dir) &body body)
  `(let ((,dir (%fresh-directory)))
     (unwind-protect (progn ,@body)
       (uiop:delete-directory-tree ,dir :validate t))))

(defun %bytes (n seed)
  (let ((v (make-array n :element-type '(unsigned-byte 8))))
    (dotimes (i n v) (setf (aref v i) (mod (+ seed (* 7 i)) 256)))))

(defun %write-bytes (dir relative octets)
  (let ((path (merge-pathnames (uiop:parse-unix-namestring relative) dir)))
    (ensure-directories-exist path)
    (with-open-file (out path :direction :output :element-type '(unsigned-byte 8)
                              :if-exists :supersede)
      (write-sequence octets out))
    path))

(defun %sha256 (octets)
  (ironclad:byte-array-to-hex-string (ironclad:digest-sequence :sha256 octets)))

(defun %entry (role model-id path octets &key (width (and (eq role :embed) 768)) extra)
  "The text of one (:MODEL ...) entry for OCTETS stored at PATH."
  (format nil "(:model :role ~(~S~) :model-id ~S :path ~S :size ~D :sha256 ~S :source ~S :revision ~S :licence ~S :origin ~S :origin-record ~S~@[ :width ~D~]~@[ ~A~])"
          role model-id path (length octets) (%sha256 octets)
          "https://example.invalid/models/x" "0123abcd" "Apache-2.0" "Example developer, US"
          "docs/models/x.md" width extra))

(defun %write-manifest (dir entries &key (name "manifest.sexp"))
  (let ((path (merge-pathnames name dir)))
    (with-open-file (out path :direction :output :if-exists :supersede :external-format :utf-8)
      (format out "; the model manifest~%(:model-manifest~%~{ ~A~%~})~%" entries))
    path))

(defparameter *chat* (%bytes 10000 1))
(defparameter *embed* (%bytes 5000 2))

(defun %good-directory (dir)
  "Write the two model files and a manifest listing them. Returns the manifest's path."
  (%write-bytes dir "chat/granite.gguf" *chat*)
  (%write-bytes dir "embed.gguf" *embed*)
  (%write-manifest dir (list (%entry :chat "granite" "chat/granite.gguf" *chat*)
                             (%entry :embed "granite-embed" "embed.gguf" *embed*))))

(defun %refusal (thunk)
  "What THUNK signals, as a list: (:INVALID entry field), (:MISMATCH field), (:UNLISTED file-name),
or (:RETURNED value)."
  (handler-case (list :returned (funcall thunk))
    (models:model-manifest-invalid (c)
      (list :invalid (models:model-manifest-invalid-entry c) (models:model-manifest-invalid-field c)))
    (models:model-file-mismatch (c)
      (list :mismatch (models:model-file-mismatch-field c)))
    (models:unlisted-model-file (c)
      (list :unlisted (file-namestring (models:unlisted-model-file-file c))))))

(defmacro with-env ((&rest pairs) &body body)
  "Run BODY with each (NAME VALUE) set, VALUE NIL meaning unset, and the old values put back."
  (let ((old (gensym)))
    `(let ((,old (mapcar (lambda (name) (cons name (uiop:getenv name))) ',(mapcar #'first pairs))))
       (unwind-protect
            (progn
              ,@(loop for (name value) in pairs
                      collect `(let ((v ,value))
                                 (if v (sb-posix:setenv ,name v 1) (sb-posix:unsetenv ,name))))
              ,@body)
         (loop for (name . value) in ,old
               do (if value (sb-posix:setenv name value 1) (sb-posix:unsetenv name)))))))

(defun %libcrypto-p ()
  (handler-case (progn (aion/evp:libcrypto-version) t)
    (aion/evp:evp-unavailable () nil)))

(defmacro with-libcrypto (&body body)
  "Run BODY, which hashes model files through AION/EVP. Where libcrypto is missing, skip it, except
on Linux, where the offline service runs and aion/evp's own suite requires the library."
  `(if (or (member :linux *features*) (%libcrypto-p))
       (progn ,@body)
       (skip "libcrypto (OpenSSL 3) is not installed on this host, so no model file can be hashed")))

;;; --- reading ------------------------------------------------------------------------------

(test a-manifest-is-read-with-each-field
  (with-model-directory (dir)
    (let* ((m (models:read-model-manifest (%good-directory dir)))
           (models (models:manifest-models m)))
      (is (= 2 (length models)))
      (destructuring-bind (chat embed) models
        (is (eq :chat (models:model-role chat)))
        (is (equal "granite" (models:model-id chat)))
        (is (equal "chat/granite.gguf" (models:model-path chat)))
        (is (equal (merge-pathnames "chat/granite.gguf" dir) (models:model-file chat)))
        (is (= 10000 (models:model-size chat)))
        (is (equal (%sha256 *chat*) (models:model-sha256 chat)))
        (is (equal "Apache-2.0" (models:model-licence chat)))
        (is (equal "docs/models/x.md" (models:model-origin-record chat)))
        (is (null (models:model-width chat)))
        (is (eq :embed (models:model-role embed)))
        (is (= 768 (models:model-width embed)))))))

(test a-malformed-entry-is-refused-naming-the-entry-and-the-field
  "Each malformed manifest is refused with the entry and field at fault. The first entry is good
in every case, so the second entry is the one named."
  (with-model-directory (dir)
    (let ((good (%entry :chat "c" "c.gguf" *chat*)))
      (loop for (second expected why)
              in `((,(remove-sha256 (%entry :embed "e" "e.gguf" *embed*)) (:invalid 2 :sha256) "missing field")
                   (,(%entry :embed "e" "e.gguf" *embed* :extra ":colour 3") (:invalid 2 nil) "unknown field")
                   (,(%entry :embed "e" "e.gguf" *embed* :extra ":licence \"MIT\"") (:invalid 2 :licence) "field twice")
                   (,(%entry :embed "e" "/etc/e.gguf" *embed*) (:invalid 2 :path) "absolute path")
                   (,(%entry :embed "e" "../e.gguf" *embed*) (:invalid 2 :path) "path out of the directory")
                   (,(%entry :embed "e" "a/./e.gguf" *embed*) (:invalid 2 :path) "path with a . component")
                   (,(%entry :embed "e" "e.gguf" *embed* :width nil) (:invalid 2 :width) "embed model without a width")
                   (,(%entry :rerank "e" "e.gguf" *embed* :width 3) (:invalid 2 :width) "rerank model with a width")
                   (,(substitute-role (%entry :embed "e" "e.gguf" *embed*) ":vision") (:invalid 2 :role) "unknown role")
                   (,(%entry :embed "e" "c.gguf" *embed*) (:invalid 2 :path) "a path listed twice")
                   (,(%entry :embed "c" "e.gguf" *embed*) (:invalid 2 :model-id) "a model id listed twice")
                   (,(upcase-sha256 (%entry :embed "e" "e.gguf" *embed*)) (:invalid 2 :sha256) "upper-case hex"))
            do (let ((path (%write-manifest dir (list good second))))
                 (is (equal expected (%refusal (lambda () (models:read-model-manifest path))))
                     "~A" why))))))

(defun remove-sha256 (entry)
  (let* ((start (search ":sha256 " entry))
         (end (position #\" entry :start (1+ (position #\" entry :start start)))))
    (concatenate 'string (subseq entry 0 start) (subseq entry (+ end 2)))))

(defun substitute-role (entry role)
  (let ((start (+ (search ":role " entry) 6)))
    (concatenate 'string (subseq entry 0 start) role
                 (subseq entry (position #\Space entry :start start)))))

(defun upcase-sha256 (entry)
  (let* ((start (+ 9 (search ":sha256 " entry))) (end (+ start 64)))
    (concatenate 'string (subseq entry 0 start) (string-upcase (subseq entry start end))
                 (subseq entry end))))

(test a-manifest-that-is-not-plain-data-is-refused
  "A read-time evaluation form, an empty manifest, a dotted list and a file that is not a manifest
are refused for the manifest as a whole, and nothing in them is evaluated."
  (with-model-directory (dir)
    (let ((path (merge-pathnames "manifest.sexp" dir))
          (marker (merge-pathnames "evaluated" dir)))
      (dolist (text (list (format nil "(:model-manifest #.(with-open-file (s ~S :direction :output)))"
                                  (namestring marker))
                          "(:model-manifest)"
                          "(:model-manifest . 1)"
                          "(:something-else (:model))"))
        (with-open-file (out path :direction :output :if-exists :supersede) (write-string text out))
        (is (equal '(:invalid nil nil) (%refusal (lambda () (models:read-model-manifest path))))
            "~A" text))
      (is (null (probe-file marker)) "the #. form was not evaluated"))))

(test text-after-the-manifest-is-refused
  "A whole, valid manifest followed by a second form, a stray closing parenthesis or other text is
refused for the manifest as a whole; a comment and blank lines after it are not (train 114's
review). Before, the manifest was read from the stream, which stops after the first datum, so
each of the three was accepted."
  (with-model-directory (dir)
    (let* ((path (%good-directory dir))
           (good (uiop:read-file-string path :external-format :utf-8)))
      (flet ((with-tail (tail)
               (with-open-file (out path :direction :output :if-exists :supersede
                                         :external-format :utf-8)
                 (write-string good out)
                 (write-string tail out))))
        (dolist (tail (list (format nil "(:model-manifest)~%") (format nil ")~%") "trailing words"))
          (with-tail tail)
          (is (equal '(:invalid nil nil) (%refusal (lambda () (models:read-model-manifest path))))
              "followed by ~S" tail))
        (with-tail (format nil "~%; a closing comment~%~%"))
        (is (eq :returned (first (%refusal (lambda () (models:read-model-manifest path)))))
            "a comment and blank lines after the manifest are allowed")))))

;;; --- verifying ----------------------------------------------------------------------------

(test a-directory-that-matches-its-manifest-is-verified-and-its-digests-recorded
  (llm:set-model-file-digests '())
  (with-libcrypto
    (with-model-directory (dir)
      (let ((outcome (%refusal (lambda () (models:verify-model-manifest (%good-directory dir))))))
        (is (eq :returned (first outcome)) "~S" outcome)
        (is (equal (%sha256 *chat*) (llm:model-file-digest "granite")))
        (is (equal (%sha256 *embed*) (llm:model-file-digest "granite-embed")))
        (is (null (llm:model-file-digest "not-listed"))))))
  (llm:set-model-file-digests '()))

(test a-changed-byte-a-changed-size-or-a-missing-file-stops-the-check
  "Each fault after the manifest was written is refused, and no digest is recorded. Controls: the
same directory before the fault is verified."
  (with-libcrypto
   (dolist (fault '(:sha256 :size :missing))
    (llm:set-model-file-digests '())
    (with-model-directory (dir)
      (let ((manifest (%good-directory dir)))
        (is (eq :returned (first (%refusal (lambda () (models:verify-model-manifest manifest)))))
            "control for ~S: verified before the fault" fault)
        (llm:set-model-file-digests '())
        (ecase fault
          (:sha256 (let ((changed (copy-seq *embed*)))
                     (setf (aref changed 4999) (logxor 1 (aref changed 4999)))
                     (%write-bytes dir "embed.gguf" changed)))
          (:size (%write-bytes dir "embed.gguf" (subseq *embed* 0 4999)))
          (:missing (delete-file (merge-pathnames "embed.gguf" dir))))
        (is (equal (list :mismatch fault)
                   (%refusal (lambda () (models:verify-model-manifest manifest)))))
        (is (null (llm:model-file-digest "granite")) "~S: no digest recorded" fault))))))

(test a-file-the-manifest-does-not-list-stops-the-check
  "A file in a subdirectory that the manifest does not list is refused, before anything is hashed.
The manifest itself is not counted. Control: without the extra file the directory is verified."
  (with-libcrypto
    (with-model-directory (dir)
      (let ((manifest (%good-directory dir)))
        (is (eq :returned (first (%refusal (lambda () (models:verify-model-manifest manifest))))))
        (%write-bytes dir "chat/extra.gguf" (%bytes 10 3))
        (is (equal '(:unlisted "extra.gguf")
                   (%refusal (lambda () (models:verify-model-manifest manifest))))))))
  (llm:set-model-file-digests '()))

(test verify-model-manifest-from-env-reads-the-two-settings
  "Unset, it returns NIL and checks nothing. Set, it verifies the manifest, with PRAXEON_MODEL_DIR
naming the directory the paths are relative to, so the manifest can sit elsewhere."
  (with-env (("PRAXEON_MODEL_MANIFEST" nil) ("PRAXEON_MODEL_DIR" nil))
    (is (null (models:verify-model-manifest-from-env))))
  (with-libcrypto
   (with-model-directory (models-dir)
    (with-model-directory (manifest-dir)
      (%write-bytes models-dir "embed.gguf" *embed*)
      (let ((manifest (%write-manifest manifest-dir
                                       (list (%entry :embed "granite-embed" "embed.gguf" *embed*)))))
        (with-env (("PRAXEON_MODEL_MANIFEST" (uiop:native-namestring manifest))
                   ("PRAXEON_MODEL_DIR" (uiop:native-namestring models-dir)))
          (let ((m (models:verify-model-manifest-from-env)))
            (is-true m)
            (is (equal (%sha256 *embed*) (llm:model-file-digest "granite-embed")))))
        (with-env (("PRAXEON_MODEL_MANIFEST" (uiop:native-namestring manifest))
                   ("PRAXEON_MODEL_DIR" nil))
          (is (equal '(:mismatch :missing) (%refusal #'models:verify-model-manifest-from-env))
              "control: without PRAXEON_MODEL_DIR the paths are relative to the manifest, where there is no file"))))))
  (llm:set-model-file-digests '()))

;;; --- the deriver --------------------------------------------------------------------------

(test the-deriver-carries-the-verified-file-s-digest
  "An embedder whose model a verified manifest lists has the file's SHA-256 in its deriver, so
embeddings made from another file under the same model id are stale. Control: with no verified
manifest the deriver is the model and the width, as before."
  (let ((embedder (make-instance 'llm:openai-compatible-embeddings
                                 :model "granite-embed" :base-url "http://127.0.0.1:8081/v1"
                                 :dimensions 768)))
    (llm:set-model-file-digests '())
    (is (equal "granite-embed/768" (retrieval:deriver-of embedder)))
    (llm:set-model-file-digests (list (cons "granite-embed" (%sha256 *embed*))))
    (is (equal (format nil "granite-embed/768/sha256:~A" (%sha256 *embed*))
               (retrieval:deriver-of embedder)))
    (llm:set-model-file-digests (list (cons "granite-embed" (%sha256 *chat*))))
    (is (not (equal (format nil "granite-embed/768/sha256:~A" (%sha256 *embed*))
                    (retrieval:deriver-of embedder)))
        "another file under the same model id gives another deriver")
    (llm:set-model-file-digests '())))

(test a-model-directory-reached-through-a-symbolic-link-is-verified
  "The model directory is named by a path through a symbolic link, as macOS's temporary directory
is: /var is a link to /private/var. Each file must still be recognised as the listed one, not
refused as unlisted. Control: a file that really is unlisted is still refused through the link.
Skipped on Windows, where making a symbolic link needs a privilege."
  #+(or win32 windows) (skip "symbolic links need a privilege on Windows")
  #-(or win32 windows)
  (with-libcrypto
   (with-model-directory (base)
    (let* ((real (merge-pathnames "real/" base))
           (link (merge-pathnames "link/" base)))
      (ensure-directories-exist real)
      (sb-posix:symlink (uiop:native-namestring (uiop:ensure-directory-pathname real))
                        (string-right-trim "/" (uiop:native-namestring link)))
      (%good-directory real)
      (let ((manifest (merge-pathnames "manifest.sexp" link)))
        (is (eq :returned (first (%refusal (lambda () (models:verify-model-manifest manifest)))))
            "verified through the link: ~S"
            (%refusal (lambda () (models:verify-model-manifest manifest))))
        (%write-bytes real "stray.bin" (%bytes 3 4))
        (is (equal '(:unlisted "stray.bin")
                   (%refusal (lambda () (models:verify-model-manifest manifest)))))))))
  (llm:set-model-file-digests '()))

(test a-listed-symbolic-link-is-verified-and-a-second-unlisted-link-is-refused
  "A model directory whose listed entry is a symbolic link to a file stored elsewhere, as when the
files sit in a shared cache: the entry is verified, through the link, against the target's bytes.
A second link to the same file, under a name the manifest does not list, is refused as unlisted,
because the manifest lists entries by name (Copilot's review of #1496). Skipped on Windows, where
making a symbolic link needs a privilege."
  #+(or win32 windows) (skip "symbolic links need a privilege on Windows")
  #-(or win32 windows)
  (with-libcrypto
   (with-model-directory (base)
    (let ((cache (merge-pathnames "cache/" base))
          (models-dir (merge-pathnames "models/" base)))
      (ensure-directories-exist models-dir)
      (let ((target (%write-bytes cache "blob-1" *embed*)))
        (sb-posix:symlink (uiop:native-namestring target)
                          (uiop:native-namestring (merge-pathnames "embed.gguf" models-dir)))
        (let ((manifest (%write-manifest models-dir
                                         (list (%entry :embed "granite-embed" "embed.gguf" *embed*)))))
          (is (eq :returned (first (%refusal (lambda () (models:verify-model-manifest manifest)))))
              "the listed link is verified: ~S"
              (%refusal (lambda () (models:verify-model-manifest manifest))))
          (sb-posix:symlink (uiop:native-namestring target)
                            (uiop:native-namestring (merge-pathnames "alias.gguf" models-dir)))
          (is (equal '(:unlisted "alias.gguf")
                     (%refusal (lambda () (models:verify-model-manifest manifest))))))))))
  (llm:set-model-file-digests '()))
