;;;; reasoning-effort-tests.lisp --- openai-compatible's :reasoning-effort (#1373, part one)
;;;;
;;;; reasoning_effort is sent only when set, so a request without it is the request sent before.
;;;; These read the body that is built and the body a server on 127.0.0.1 receives. No request is
;;;; sent to OpenAI.

(cl:in-package #:praxeon/tests)

(def-suite llm-reasoning-effort
  :description "praxeon/llm: openai-compatible's :reasoning-effort (#1373)."
  :in praxeon)
(in-suite llm-reasoning-effort)

(defun %effort-provider (&rest initargs)
  (apply #'make-instance 'llm:openai-compatible :impl "openai" :base-url "http://x" :model "m"
         :api-key "k" initargs))

(defun %effort-body (p)
  (jzon:parse (jzon:stringify (llm:openai-request-body p (list (llm:msg "user" "hi"))))))

(test reasoning-effort-is-sent-only-when-set
  (let ((unset (%effort-body (%effort-provider :reasoning-effort nil)))
        (set (%effort-body (%effort-provider :reasoning-effort "none"))))
    (is (null (nth-value 1 (gethash "reasoning_effort" unset))) "unset, the body has no reasoning_effort")
    (is (equal "none" (gethash "reasoning_effort" set)))
    (remhash "reasoning_effort" set)
    (is (equal (jzon:stringify unset) (jzon:stringify set))
        "and setting it changes nothing else in the body")))

(test reasoning-effort-is-not-checked-against-a-list
  "The values a model takes differ per model, so any string is sent; the service says which it takes."
  (is (equal "a-value-no-model-takes"
             (gethash "reasoning_effort"
                      (%effort-body (%effort-provider :reasoning-effort "a-value-no-model-takes"))))))

(test a-reasoning-effort-that-is-not-a-string-is-refused-when-the-provider-is-made
  (dolist (value (list :low 3 '("low")))
    (signals cnd:invalid-provider-setting (%effort-provider :reasoning-effort value)))
  (let ((c (handler-case (%effort-provider :reasoning-effort :xhigh)
             (cnd:invalid-provider-setting (e) e))))
    (is (search "REASONING_EFFORT" (princ-to-string c)) "the report names the setting: ~A" c)
    (is (null (search "XHIGH" (princ-to-string c))) "and not the value: ~A" c)))

(test reasoning-effort-is-read-from-the-environment
  (let ((previous (uiop:getenv "PRAXEON_OPENAI_REASONING_EFFORT")))
    (unwind-protect
         (progn
           (setf (uiop:getenv "PRAXEON_OPENAI_REASONING_EFFORT") "low")
           (is (equal "low" (llm::oai-reasoning-effort
                             (make-instance 'llm:openai-compatible :impl "openai" :base-url "http://x"
                                                                   :model "m" :api-key "k"))))
           (is (null (llm::oai-reasoning-effort (%effort-provider :reasoning-effort nil)))
               "an explicit NIL is not replaced by the variable"))
      (setf (uiop:getenv "PRAXEON_OPENAI_REASONING_EFFORT") (or previous "")))))

(test the-extra-fields-cannot-set-reasoning-effort
  (signals cnd:invalid-extra-body
    (llm:openai-request-body (%effort-provider :extra-body "{\"reasoning_effort\": \"low\"}")
                             (list (llm:msg "user" "hi")))))

(test reasoning-effort-reaches-the-server-with-and-without-streaming
  (multiple-value-bind (handler seen) (%provider-server +openai-whole+ +openai-events+)
    (aion/test-http:with-server (s handler)
      (let ((p (make-instance 'llm:openai-compatible :impl "openai"
                                                     :base-url (aion/test-http:server-url s "/v1")
                                                     :model "m" :api-key "k"
                                                     :reasoning-effort "low")))
        (llm:complete p (list (llm:msg "user" "hi")))
        (let ((llm:*on-text* (lambda (piece) piece)))
          (llm:complete p (list (llm:msg "user" "hi"))))))
    (let ((bodies (reverse (car seen))))
      (is (= 2 (length bodies)))
      (dolist (body bodies)
        (is (equal "low" (gethash "reasoning_effort" (jzon:parse body))) "~A" body)))))
