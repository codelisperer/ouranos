;;;; token-limit-field-tests.lisp --- which field openai-compatible sends its output-token limit in (#1434)
;;;;
;;;; A request to OpenAI's own API sends the limit as max_completion_tokens, which OpenAI's GPT-5
;;;; and o-series models require on Chat Completions; every other OpenAI-compatible server keeps
;;;; max_tokens. The host of the base URL decides, not the model name or the backend name. The
;;;; requests to api.openai.com are caught before they leave the image: the tests replace
;;;; %POST-JSON and %STREAM-EVENTS, the two functions that send, and read the payload each was
;;;; given.

(cl:in-package #:praxeon/tests)

(def-suite llm-token-limit-field
  :description "praxeon/llm: max_completion_tokens for OpenAI's API, max_tokens elsewhere (#1434)."
  :in praxeon)
(in-suite llm-token-limit-field)

(defun %limit-provider (base-url model &rest initargs)
  (apply #'make-instance 'llm:openai-compatible :impl "openai" :base-url base-url :model model
         :api-key "k" initargs))

(defun %limit-body (p &rest keys)
  (jzon:parse (jzon:stringify (apply #'llm:openai-request-body p (list (llm:msg "user" "hi"))
                                     keys))))

(defun %limit-fields (body)
  "The token-limit fields BODY has, with their values, as an alist."
  (loop for field in '("max_tokens" "max_completion_tokens")
        when (nth-value 1 (gethash field body))
          collect (cons field (gethash field body))))

(test a-gpt-5-model-on-openai-sends-max-completion-tokens
  (is (equal '(("max_completion_tokens" . 1234))
             (%limit-fields (%limit-body (%limit-provider "https://api.openai.com/v1" "gpt-5.5")
                                         :max-tokens 1234)))
      "only max_completion_tokens, and it carries the limit"))

(test an-o-series-model-on-openai-sends-max-completion-tokens
  (dolist (model '("o3" "o4-mini" "o1"))
    (is (equal '(("max_completion_tokens" . 777))
               (%limit-fields (%limit-body (%limit-provider "https://api.openai.com/v1" model)
                                           :max-tokens 777)))
        "~A" model)))

(test the-host-decides-and-not-the-model-name
  ;; An older OpenAI model on OpenAI gets max_completion_tokens too, which OpenAI documents for
  ;; every chat model; a GPT-5 name on another server keeps max_tokens, which is what that server
  ;; was sent before #1434.
  (is (equal '(("max_completion_tokens" . 50))
             (%limit-fields (%limit-body (%limit-provider "https://api.openai.com/v1" "gpt-4o")
                                         :max-tokens 50))))
  (dolist (url '("https://openrouter.ai/api/v1" "http://localhost:11434/v1"
                 "https://api.meta.ai/v1"))
    (is (equal '(("max_tokens" . 50))
               (%limit-fields (%limit-body (%limit-provider url "gpt-5.5") :max-tokens 50)))
        "~A keeps max_tokens" url)))

(test the-openai-backend-on-a-local-url-keeps-max-tokens
  ;; The "openai" backend is any OpenAI-compatible server, here a local one, so the backend name
  ;; says nothing about where the request goes. It has had no default base URL since #1455.
  (let ((p (make-instance 'llm:openai-compatible :impl "openai" :model "gpt-5.5" :api-key "k"
                                                 :base-url "http://127.0.0.1:8080/v1")))
    (is (equal '(("max_tokens" . 60)) (%limit-fields (%limit-body p :max-tokens 60)))
        "base URL ~A" (llm::oai-base-url p))))

(test the-host-is-matched-whole-and-without-regard-to-case
  (is (equal '(("max_completion_tokens" . 9))
             (%limit-fields (%limit-body (%limit-provider "https://API.OpenAI.com/v1" "gpt-5.5")
                                         :max-tokens 9))))
  ;; Hosts that contain the name, or a path that does, are other servers.
  (dolist (url '("https://api.openai.com.example.net/v1" "https://proxy.example/api.openai.com/v1"
                 "https://notapi.openai.com/v1"))
    (is (equal '(("max_tokens" . 9))
               (%limit-fields (%limit-body (%limit-provider url "gpt-5.5") :max-tokens 9)))
        "~A keeps max_tokens" url)))

(test a-temperature-is-sent-to-openai-as-given
  ;; Whether a model takes a temperature depends on the model, and the service's 400 names the
  ;; parameter, so praxeon neither drops it nor refuses it.
  (let ((body (%limit-body (%limit-provider "https://api.openai.com/v1" "gpt-5.5")
                           :temperature 0.25)))
    (is (= 0.25 (gethash "temperature" body)))))

(test the-extra-fields-cannot-add-max-completion-tokens
  ;; Otherwise a body could carry two limits, and on OpenAI the extra one would replace the limit
  ;; the caller passed.
  (dolist (url '("https://api.openai.com/v1" "http://localhost:11434/v1"))
    (signals cnd:invalid-extra-body
      (llm:openai-request-body (%limit-provider url "gpt-5.5"
                                                :extra-body "{\"max_completion_tokens\": 5}")
                               (list (llm:msg "user" "hi"))))))

(defun %payload-sent-to-openai (streaming)
  "The JSON payload COMPLETE sends for a GPT-5 model on api.openai.com, streamed when STREAMING,
caught in place of the request."
  (let ((post (fdefinition 'llm::%post-json))
        (stream (fdefinition 'llm::%stream-events)))
    (unwind-protect
         (catch '%sent
           (setf (fdefinition 'llm::%post-json)
                 (lambda (url headers payload &key stay-local)
                   (declare (ignore url headers stay-local))
                   (throw '%sent payload))
                 (fdefinition 'llm::%stream-events)
                 (lambda (url headers payload label tally stay-local on-event)
                   (declare (ignore url headers label tally stay-local on-event))
                   (throw '%sent payload)))
           (let ((p (%limit-provider "https://api.openai.com/v1" "gpt-5.5")))
             (if streaming
                 (let ((llm:*on-text* (lambda (piece) piece)))
                   (llm:complete p (list (llm:msg "user" "hi")) :max-tokens 321))
                 (llm:complete p (list (llm:msg "user" "hi")) :max-tokens 321)))
           nil)
      (setf (fdefinition 'llm::%post-json) post
            (fdefinition 'llm::%stream-events) stream))))

(test a-request-to-openai-sends-max-completion-tokens-with-and-without-streaming
  (dolist (streaming '(nil t))
    (let ((payload (%payload-sent-to-openai streaming)))
      (is (stringp payload) "a payload was sent~:[~; while streaming~]" streaming)
      (when (stringp payload)
        (let ((body (jzon:parse payload)))
          (is (equal '(("max_completion_tokens" . 321)) (%limit-fields body))
              "~:[unstreamed~;streamed~]: ~A" streaming payload)
          (is (eq streaming (and (gethash "stream" body) t))
              "the payload is the ~:[unstreamed~;streamed~] one" streaming))))))

(test another-server-receives-max-tokens-with-and-without-streaming
  (multiple-value-bind (handler seen) (%provider-server +openai-whole+ +openai-events+)
    (aion/test-http:with-server (s handler)
      (let ((p (%limit-provider (aion/test-http:server-url s "/v1") "gpt-5.5")))
        (llm:complete p (list (llm:msg "user" "hi")) :max-tokens 42)
        (let ((llm:*on-text* (lambda (piece) piece)))
          (llm:complete p (list (llm:msg "user" "hi")) :max-tokens 42))))
    (let ((bodies (reverse (car seen))))
      (is (= 2 (length bodies)))
      (dolist (body bodies)
        (is (equal '(("max_tokens" . 42)) (%limit-fields (jzon:parse body))) "~A" body)))))
