;;;; backend-model-list-tests.lisp --- the models an agent backend offers (#1546)
;;;;
;;;; The CLIs are the stand-ins the other agent-backend tests use, and llama-server is the one of
;;;; local-backend-tests.lisp. The providers' lists are tested in model-list-tests.lisp.

(cl:in-package #:praxeon/agent-backend/tests)

(in-suite agent-backend)

(defun %choices (models)
  "MODELS as (id label default-p) lists, or as it is when it is no list."
  (if (listp models)
      (mapcar (lambda (m)
                (list (ab:model-choice-id m) (ab:model-choice-label m) (ab:model-choice-default-p m)))
              models)
      models))

(defun %times (line record)
  (count line (%record-lines record) :test #'equal))

(test claude-code-lists-its-models-without-a-turn
  (with-record (record)
    (with-parent-variable ("ANTHROPIC_API_KEY" "sk-from-the-parent")
      (is (equal '(("default" "Default (recommended)" t)
                   ("opus" "Opus 5.6" nil)
                   ;; An entry with no displayName is shown by its id.
                   ("claude-opus-5-5" "claude-opus-5-5" nil))
                 (%choices (ab:list-models (%backend "ok" record :auth :subscription))))))
    (is (= 1 (%times "initialize" record)))
    (is (= 0 (%times "turn 1" record)))
    #-win32 (is (= 1 (%times "env ANTHROPIC_API_KEY=none" record)))
    ;; In a directory of its own, removed after, and not the temporary one that every user shares.
    (let ((line (find "in " (%record-lines record) :test (lambda (p l) (uiop:string-prefix-p p l)))))
      (is-true line)
      (when line
        (let ((directory (uiop:ensure-directory-pathname (subseq line 3))))
          (is (not (equal (truename (uiop:temporary-directory)) directory)))
          (is (not (equal (truename (uiop:getcwd)) directory)))
          (is (not (uiop:directory-exists-p directory))))))
    ;; The same locked-down flags as a session's.
    (is (member "--strict-mcp-config" (%arguments record) :test #'equal))
    (is (member "--no-session-persistence" (%arguments record) :test #'equal)))
  (with-record (record)
    (is (= 3 (length (ab:list-models (%backend "ok" record)))))
    (is (= 1 (%times "env ANTHROPIC_API_KEY=sk-test-key" record)))))

(test codex-lists-its-models-without-a-thread
  (with-record (record)
    (is (equal '(("other-model" "Other Model" nil) ("default-model" "default-model" t))
               (%choices (ab:list-models (%codex "ok" record))))
        "hidden-model is left out")
    (is (equal (list "initialize" "initialized" "model/list") (%recorded record "call "))))
  (with-record (record)
    (is (equal '("other-model" "default-model")
               (mapcar #'first (%choices (ab:list-models (%codex "model-pages" record)))))
        "each page once, though the last names itself as the next")))

(test a-cli-that-gives-no-list-is-unknown
  (dolist (backend (list #'%backend #'%codex))
    (with-record (record)
      (let ((backend (funcall backend "no-models" record)))
        (is (eq :unknown (ab:list-models backend)))
        ;; :UNKNOWN is not kept.
        (is (= 1 (length (%recorded record "args"))))
        (ab:list-models backend)
        (is (= 2 (length (%recorded record "args")))))))
  (is (eq :unknown (ab:list-models (make-instance 'ab:agent-backend :name "app")))
      "a backend class that says nothing"))

(test a-cli-is-started-once-for-several-lists
  (dolist (make (list #'%backend #'%codex))
    (with-record (record)
      (let ((backend (funcall make "ok" record)))
        (flet ((started () (length (%recorded record "args"))))
          (let ((first (ab:list-models backend)))
            (is (equal (%choices first) (%choices (ab:list-models backend))))
            (is (= 1 (started)))
            (ab:list-models backend :refresh t)
            (is (= 2 (started)))
            (let ((ab:*model-list-seconds* 0))
              (ab:list-models backend))
            (is (= 3 (started)) "a list older than *MODEL-LIST-SECONDS* is asked for again")))))))

(test listing-the-models-fails-with-a-backend-error
  (signals ab:backend-not-installed
    (ab:list-models (cb:make-claude-backend :command '("praxeon-no-such-claude") :auth :subscription)))
  (signals ab:backend-not-installed
    (ab:list-models (cx:make-codex-backend :command '("praxeon-no-such-codex"))))
  (with-record (record)
    (signals ab:backend-not-logged-in (ab:list-models (%backend "ok" record :api-key nil)))
    (is (null (%record-lines record)) "the CLI is not started without a key"))
  (with-record (record)
    (let* ((cb:*list-seconds* 8)
           (condition (%signalled (lambda () (ab:list-models (%backend "models-hang" record))))))
      (is (typep condition 'ab:backend-error) "~A" condition)
      (is (= 1 (%times "initialize" record)) "it was asked, so this is the time limit")))
  (with-record (record)
    (let ((cx:*open-seconds* 2))
      (is (typep (%signalled (lambda () (ab:list-models (%codex "silent" record)))) 'ab:backend-error)))))

(test the-account-in-claude-codes-answer-is-not-kept
  (with-record (record)
    (let ((backend (%backend "ok" record)))
      (is (not (search "someone@example.invalid"
                       (with-standard-io-syntax
                         (let ((*print-readably* nil))
                           (prin1-to-string (ab:list-models backend))))))))))

(test a-refused-model-is-told-apart-from-other-failures
  (flet ((reason (session)
           (let ((condition (%signalled (lambda () (ab:send-turn session "hello")))))
             (is (typep condition 'ab:backend-turn-failed) "~A" condition)
             (is (search "model" (princ-to-string condition)))
             (ab:backend-turn-failed-reason condition))))
    (with-session (session "refused-model" record :model "no-such-model")
      (is (eq :model-refused (reason session))))
    (with-codex-session (session "refused-model" record :model "no-such-model")
      (is (eq :model-refused (reason session))))
    ;; Control: another failure keeps its reason.
    (with-codex-session (session "failed" record)
      (is (eq :api-error (ab:backend-turn-failed-reason
                          (%signalled (lambda () (ab:send-turn session "hello")))))))))

(test the-local-models-server-lists-its-model
  (with-llama (backend server :models "[{\"id\":\"/models/some-model.gguf\"},{\"id\":\"org/other\"}]")
    (is (equal '(("/models/some-model.gguf" "some-model.gguf" nil) ("org/other" "org/other" nil))
               (%choices (ab:list-models backend)))))
  (with-llama (backend server :models "[]")
    (is (null (ab:list-models backend)) "a server with no model"))
  (with-llama (backend server :models nil)
    (signals ab:backend-not-logged-in (ab:list-models backend)))
  (signals ab:backend-not-installed
    (ab:list-models (lb:make-local-backend
                     :provider (make-instance 'llm:openai-compatible
                                              :impl "llama-cpp" :model "m" :api-key nil
                                              :base-url (%closed-port-url)))))
  (let ((condition (%signalled
                    (lambda ()
                      (ab:list-models (lb:make-local-backend
                                       :provider (make-instance 'llm:openai-compatible
                                                                :impl "llama-cpp" :model "m" :api-key nil
                                                                :base-url "http://192.0.2.1:8080/v1")))))))
    (is (search "not on this machine" (princ-to-string condition)))))

#-win32
(test the-local-models-can-be-listed-before-one-is-named
  (th:with-server (server (%llama))
    (with-parent-variable ("PRAXEON_LLAMA_CPP_BASE_URL" (th:server-url server "/v1"))
      (with-parent-variable ("PRAXEON_LLAMA_CPP_MODEL" "")
        (is (equal '("test-model")
                   (mapcar #'first (%choices (ab:list-models (lb:make-local-backend))))))))))

#-win32
(test offline-no-cli-is-started-to-list-its-models
  (with-record (record)
    (loop for (name . backend) in (%every-cli-backend record)
          do (with-parent-variable ("PRAXEON_OFFLINE" "1")
               (multiple-value-bind (condition starts)
                   (%starts (lambda () (%signalled (lambda () (ab:list-models backend)))))
                 (is (typep condition 'ab:backend-offline-refused) "~A: ~A" name condition)
                 (is (eql 0 starts) "~A" name)))
             (with-parent-variable ("PRAXEON_OFFLINE" "0")
               (is (plusp (nth-value 1 (%starts (lambda () (ab:list-models backend))))) "~A" name)
               ;; A list kept from before offline mode is refused too.
               (with-parent-variable ("PRAXEON_OFFLINE" "1")
                 (signals ab:backend-offline-refused (ab:list-models backend))))))
  (with-llama (backend server)
    (with-parent-variable ("PRAXEON_OFFLINE" "1")
      (is (= 1 (length (ab:list-models backend))) "the local model works offline"))))
