;;;; service.lisp --- the program the Praxeon service image runs (#1462)
;;;;
;;;; Until the service itself exists (#1517), this program makes the startup checks that service
;;;; will make, reports them, and exits. So the image can be built, started and checked now, and
;;;; #1517 replaces MAIN's last step with the server.
;;;;
;;;; It refuses to start, with a message naming the setting to fix, when:
;;;;   - PRAXEON_OFFLINE is not on (exit 2): the image runs offline only;
;;;;   - PRAXEON_MODEL_MANIFEST is not set, or the model files do not match it (exit 3, #1458);
;;;;   - a provider's URL is not an allowed host (exit 4, #1459);
;;;;   - a provider cannot be made for another reason, such as a missing model setting (exit 5).
;;;; Otherwise it prints what it checked and exits 0. Its first line names the SBCL that built it.
;;;;
;;;; It reads no document and no question, and it prints no URL: a condition's report names a
;;;; host or a file, never a payload.

(cl:defpackage #:praxeon-service
  (:use #:cl)
  (:local-nicknames (#:llm #:praxeon/llm)
                    (#:models #:praxeon/models)
                    (#:cnd #:praxeon/conditions))
  (:export #:main))

(cl:in-package #:praxeon-service)

(defun refuse (code control &rest arguments)
  (format *error-output* "~&praxeon-service: not starting: ~?~%" control arguments)
  (finish-output *error-output*)
  (uiop:quit code))

(defun make-provider (kind make)
  "Call MAKE, which makes the provider KIND names, and return what it made. Refuses to start
when the provider's host is not allowed (exit 4) or the provider cannot be made (exit 5). The
host check is #1459's: a provider made while PRAXEON_OFFLINE is on signals OFFLINE-HOST-REFUSED
for a host that is not loopback and not in PRAXEON_OFFLINE_HOSTS. This file names that condition
directly, so it does not build on a tree without the check."
  (handler-case (funcall make)
    (cnd:offline-host-refused (c)
      (refuse 4 "the ~A provider: ~A" kind c))
    (error (c)
      (refuse 5 "the ~A provider could not be made: ~A" kind c))))

(defun main ()
  ;; Which SBCL compiled this program, first, so a log and the image check (#1462) can read it.
  (format t "~&praxeon-service: built with ~A ~A~%" (lisp-implementation-type) (lisp-implementation-version))
  (finish-output)
  (unless (llm:offline-p)
    (refuse 2 "PRAXEON_OFFLINE is not on. This image runs offline only; set PRAXEON_OFFLINE=1."))
  ;; GETENVP, as the helpers read settings: an empty value is unset.
  (unless (uiop:getenvp "PRAXEON_MODEL_MANIFEST")
    (refuse 3 "PRAXEON_MODEL_MANIFEST is not set. Mount the models read-only with their manifest, and set it to the manifest's path."))
  (let ((manifest (handler-case (models:verify-model-manifest-from-env)
                    (error (c) (refuse 3 "the model files do not match their manifest: ~A" c)))))
    (make-provider "chat" #'llm:make-provider-from-env)
    (make-provider "embedding" #'llm:make-embedding-provider-from-env)
    (let ((reranker (and (uiop:getenvp "PRAXEON_RERANK_IMPL")
                         (make-provider "reranker" #'llm:make-reranker-from-env))))
      (format t "~&praxeon-service: startup checks passed: PRAXEON_OFFLINE is on, ~D model file~:P match their manifest, and the chat and embedding providers~:[~; and the reranker~] were made at allowed hosts.~%"
              (length (models:manifest-models manifest)) reranker)
      (format t "~&praxeon-service: the service program (#1517) is not in this image yet, so it exits here.~%")
      (finish-output)
      (uiop:quit 0))))
