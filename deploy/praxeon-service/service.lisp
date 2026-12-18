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
;;;; Otherwise it prints what it checked and exits 0.
;;;;
;;;; It reads no document and no question, and it prints no URL: a condition's report names a
;;;; host or a file, never a payload.

(cl:defpackage #:praxeon-service
  (:use #:cl)
  (:local-nicknames (#:llm #:praxeon/llm)
                    (#:models #:praxeon/models))
  (:export #:main))

(cl:in-package #:praxeon-service)

(defun refuse (code control &rest arguments)
  (format *error-output* "~&praxeon-service: not starting: ~?~%" control arguments)
  (finish-output *error-output*)
  (uiop:quit code))

(defun host-refusal-p (condition)
  "Whether CONDITION is #1459's PRAXEON/CONDITIONS:OFFLINE-HOST-REFUSED. Looked up when the
program runs, not when it is read, so this file also builds on a tree from before #1459 (PR
#1500), where every provider error is exit 5."
  (let ((type (find-symbol "OFFLINE-HOST-REFUSED" "PRAXEON/CONDITIONS")))
    (and type (find-class type nil) (typep condition type))))

(defun make-provider (kind make)
  "Call MAKE, which makes the provider KIND names, and return what it made. Refuses to start
when the provider's host is not allowed (exit 4) or the provider cannot be made (exit 5)."
  (handler-case (funcall make)
    (error (c)
      (if (host-refusal-p c)
          (refuse 4 "the ~A provider: ~A" kind c)
          (refuse 5 "the ~A provider could not be made: ~A" kind c)))))

(defun main ()
  (unless (llm:offline-p)
    (refuse 2 "PRAXEON_OFFLINE is not on. This image runs offline only; set PRAXEON_OFFLINE=1."))
  (unless (uiop:getenv "PRAXEON_MODEL_MANIFEST")
    (refuse 3 "PRAXEON_MODEL_MANIFEST is not set. Mount the models read-only with their manifest, and set it to the manifest's path."))
  (let ((manifest (handler-case (models:verify-model-manifest-from-env)
                    (error (c) (refuse 3 "the model files do not match their manifest: ~A" c)))))
    (make-provider "chat" #'llm:make-provider-from-env)
    (make-provider "embedding" #'llm:make-embedding-provider-from-env)
    (let ((reranker (and (uiop:getenv "PRAXEON_RERANK_IMPL")
                         (make-provider "reranker" #'llm:make-reranker-from-env))))
      (format t "~&praxeon-service: startup checks passed: PRAXEON_OFFLINE is on, ~D model file~:P match their manifest, and the chat and embedding providers~:[~; and the reranker~] were made at allowed hosts.~%"
              (length (models:manifest-models manifest)) reranker)
      (format t "~&praxeon-service: the service program (#1517) is not in this image yet, so it exits here.~%")
      (finish-output)
      (uiop:quit 0))))
