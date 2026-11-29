;;;; extra-content-tests.lisp --- a tool call's extra_content goes back unchanged, and Google's
;;;; error body is read (#1368)
;;;;
;;;; Google's OpenAI-compatible endpoint puts the model's thought signature in each tool call's
;;;; extra_content and answers 400 to the next request when a call comes back without it. These
;;;; tests serve a tool call that carries extra_content from 127.0.0.1, run the agent loop, and
;;;; read the body of the request that follows. That body is the one that failed before. No test
;;;; here calls Google; the two error bodies below are the ones its endpoint returned on
;;;; 2026-11-28 to requests with no key and with an invalid key.

(cl:in-package #:praxeon/tests)

(def-suite llm-extra-content
  :description "praxeon/llm: a tool call's extra_content, and Google's error body (#1368)."
  :in praxeon)
(in-suite llm-extra-content)

;;; --- Google's error body ------------------------------------------------------------------

(defparameter +google-400-no-key+
  (format nil "[{~%  \"error\": {~%    \"code\": 400,~%    \"message\": \"Missing or invalid Authorization header.\",~%    \"status\": \"INVALID_ARGUMENT\"~%  }~%}~%]")
  "The body https://generativelanguage.googleapis.com/v1beta/openai/chat/completions returned on
2026-11-28 to a request with no Authorization header, byte for byte.")

(defparameter +google-400-bad-key+
  (format nil "[{~%  \"error\": {~%    \"code\": 400,~%    \"message\": \"Please pass a valid API key\",~%    \"status\": \"INVALID_ARGUMENT\"~%  }~%}~%]")
  "The body the same endpoint returned to a request with an invalid key.")

(test google-s-error-array-gives-its-status-and-code
  "Google's body is an array holding one error object, whose code is a number and which has a
status where OpenAI has a type. Before #1368 both fields came back NIL."
  (dolist (body (list +google-400-no-key+ +google-400-bad-key+))
    (is (equal '("INVALID_ARGUMENT" "400")
               (multiple-value-list (praxeon/llm::%provider-error-fields body)))
        "~A" body))
  (is (equal '("invalid_request_error" "bad")
             (multiple-value-list
              (praxeon/llm::%provider-error-fields
               "{\"error\":{\"type\":\"invalid_request_error\",\"code\":\"bad\",\"status\":\"X\"}}")))
      "a type, where there is one, is still the type")
  (is (equal '(nil nil)
             (multiple-value-list
              (praxeon/llm::%provider-error-fields
               (format nil "[~A,~A]" "{\"error\":{\"status\":\"A\"}}" "{\"error\":{\"status\":\"B\"}}"))))
      "an array of two errors is no shape praxeon knows, so neither is taken")
  (is (equal '(nil nil) (multiple-value-list (praxeon/llm::%provider-error-fields "[]")))))

(test a-refused-request-to-google-logs-its-status-and-code-and-keeps-the-body
  "Served from 127.0.0.1 with Google's 400: the detail names the status and code, the message
stays out of it, and the body is on the condition."
  (aion/test-http:with-server
      (s (lambda (request stream)
           (declare (ignore request))
           (aion/test-http:write-response stream 400 '(("Content-Type" . "application/json"))
                                          +google-400-no-key+)))
    (let* ((p (make-instance 'llm:openai-compatible :base-url (aion/test-http:server-url s "/v1")
                                                    :model "m" :api-key "test-key"))
           (c (handler-case (progn (llm:complete p (list (llm:msg "user" "hi"))) nil)
                (cnd:provider-request-failed (e) e))))
      (is-true c "the request signalled PROVIDER-REQUEST-FAILED")
      (when c
        (let ((report (princ-to-string c)))
          (is (search "HTTP 400, INVALID_ARGUMENT, code 400" report) "~A" report)
          (is (null (search "Authorization header" report))
              "the service's message is not in the detail: ~A" report))
        (is (equal "INVALID_ARGUMENT" (cnd:provider-request-failed-error-type c)))
        (is (equal "400" (cnd:provider-request-failed-error-code c)))
        (is (equal +google-400-no-key+ (cnd:provider-request-failed-body c)))))))

;;; --- a tool call's extra_content ----------------------------------------------------------

(defparameter +extra-content-text+
  "{\"google\":{\"thought_signature\":\"CtsBAVSoXO8+k2/qZ9w=\"}}"
  "A call's extra_content as Google's endpoint sends it: an object holding an object, with a
signature that has the characters base64 uses. Each object has one key, so the text praxeon
writes back can be compared with this text, not only the parsed value.")

(defun %reply-with-extra-content ()
  (format nil "{\"choices\":[{\"index\":0,\"finish_reason\":\"tool_calls\",\"message\":{\"role\":\"assistant\",\"content\":null,\"tool_calls\":[{\"id\":\"call_1\",\"type\":\"function\",\"function\":{\"name\":\"lookup\",\"arguments\":\"{\\\"q\\\":\\\"tide\\\"}\"},\"extra_content\":~A}]}}],\"usage\":{\"prompt_tokens\":10,\"completion_tokens\":5}}"
          +extra-content-text+))

(defun %events-with-extra-content ()
  (list (cons nil (format nil "{\"choices\":[{\"index\":0,\"delta\":{\"role\":\"assistant\",\"tool_calls\":[{\"index\":0,\"id\":\"call_1\",\"type\":\"function\",\"function\":{\"name\":\"lookup\",\"arguments\":\"\"},\"extra_content\":~A}]}}]}"
                          +extra-content-text+))
        (cons nil "{\"choices\":[{\"index\":0,\"delta\":{\"tool_calls\":[{\"index\":0,\"function\":{\"arguments\":\"{\\\"q\\\":\\\"tide\\\"}\"}}]}}]}")
        (cons nil "{\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"tool_calls\"}]}")
        (cons nil "[DONE]")))

(defparameter +reply-without-extra-content+
  "{\"choices\":[{\"index\":0,\"finish_reason\":\"tool_calls\",\"message\":{\"role\":\"assistant\",\"content\":null,\"tool_calls\":[{\"id\":\"call_1\",\"type\":\"function\",\"function\":{\"name\":\"lookup\",\"arguments\":\"{}\"}}]}}]}"
  "The same tool call with no extra_content, as OpenAI sends it.")

(defparameter +final-reply+
  "{\"choices\":[{\"index\":0,\"finish_reason\":\"stop\",\"message\":{\"role\":\"assistant\",\"content\":\"high tide at six\"}}]}")

(defparameter +final-events+
  '((nil . "{\"choices\":[{\"index\":0,\"delta\":{\"role\":\"assistant\",\"content\":\"high tide at six\"}}]}")
    (nil . "{\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"stop\"}]}")
    (nil . "[DONE]")))

(defun %two-step-server (first-whole first-events)
  "A handler answering its first request with a tool call (FIRST-WHOLE, or FIRST-EVENTS when the
request asks for a stream) and every later one with the final answer. The second value's car is
the request bodies, newest first."
  (let ((seen (list '())))
    (values
     (lambda (request stream)
       (let ((first (null (car seen))))
         (push (aion/test-http:request-body-string request) (car seen))
         (if (%wants-stream-p request)
             (progn
               (aion/test-http:write-head stream 200 '(("Content-Type" . "text/event-stream")
                                                       ("Connection" . "close")))
               (%sse stream (if first first-events +final-events+)))
             (aion/test-http:write-response stream 200 '(("Content-Type" . "application/json"))
                                            (if first first-whole +final-reply+)))))
     seen)))

(defun %bodies-of-a-turn (&key stream (first-whole (%reply-with-extra-content))
                               (first-events (%events-with-extra-content)))
  "Run one agent turn with a lookup tool against the two-step server. Returns the turn's answer,
the request bodies in the order they were sent, and the agent."
  (multiple-value-bind (handler seen) (%two-step-server first-whole first-events)
    (aion/test-http:with-server (s handler)
      (let ((ag (actor:make-agent
                 :name "tides"
                 :provider (make-instance 'llm:openai-compatible
                                          :base-url (aion/test-http:server-url s "/v1")
                                          :model "m" :api-key "test-key"))))
        (actor:register-means ag "lookup" "looks a thing up"
                              (lambda (in) (declare (ignore in)) "six o'clock"))
        (let ((answer (if stream
                          (let ((llm:*on-text* (lambda (piece) piece)))
                            (actor:run-turn ag "when is high tide?"))
                          (actor:run-turn ag "when is high tide?"))))
          (values answer (reverse (car seen)) ag))))))

(defun %sent-tool-call (body)
  "The first tool call of the assistant message in the request BODY, parsed, or NIL."
  (let ((messages (gethash "messages" (jzon:parse body))))
    (loop for m across messages
          for calls = (gethash "tool_calls" m)
          when (and (vectorp calls) (plusp (length calls)))
            return (aref calls 0))))

(defun %check-extra-content-goes-back (stream)
  (multiple-value-bind (answer bodies ag) (%bodies-of-a-turn :stream stream)
    (is (equal "high tide at six" answer) "the turn finished: ~S" answer)
    (is (= 2 (length bodies)) "two requests were sent: ~S" (length bodies))
    (when (= 2 (length bodies))
      (let ((call (%sent-tool-call (second bodies))))
        (is-true call "the second request carries the assistant's tool call")
        (when call
          (is (equal +extra-content-text+ (jzon:stringify (gethash "extra_content" call)))
              "with extra_content as the server sent it: ~S" (gethash "extra_content" call))))
      (is (search +extra-content-text+ (second bodies))
          "and its text appears unchanged in the body sent")
      (is (null (search "extra_content" (first bodies)))
          "control: the first request had no tool call to carry it"))
    (let ((part (find :tool-use (loop for m in (actor:agent-history ag)
                                      for content = (getf m :content)
                                      when (listp content) append content)
                      :key (lambda (p) (getf p :type)))))
      (is (equal +extra-content-text+ (and part (jzon:stringify (getf part :extra-content))))
          "the history's tool-use part holds it: ~S" part))))

(test a-tool-call-s-extra-content-is-sent-back-unchanged
  "The acceptance test #1368 asks for: a tool call that carries extra_content, then the next
request carries it unchanged. Without it Google's endpoint answers 400."
  (%check-extra-content-goes-back nil))

(test a-streamed-tool-call-s-extra-content-is-sent-back-unchanged
  "The same with the reply streamed, where extra_content comes in one piece of the call."
  (%check-extra-content-goes-back t))

(test a-tool-call-without-extra-content-is-sent-as-before
  "Control: a server that sends no extra_content gets no extra_content key back."
  (multiple-value-bind (answer bodies)
      (%bodies-of-a-turn :first-whole +reply-without-extra-content+)
    (declare (ignore answer))
    (is (= 2 (length bodies)))
    (when (= 2 (length bodies))
      (let ((call (%sent-tool-call (second bodies))))
        (is-true call)
        (when call
          (is (null (nth-value 1 (gethash "extra_content" call)))
              "no extra_content key: ~S" (second bodies)))))))

(test the-parsed-tool-call-holds-extra-content
  (let* ((c (praxeon/llm::%parse-openai (jzon:parse (%reply-with-extra-content))))
         (call (first (llm:completion-tool-calls c))))
    (is (equal +extra-content-text+ (jzon:stringify (llm:tool-call-extra-content call))))
    (is (null (llm:tool-call-extra-content
               (first (llm:completion-tool-calls
                       (praxeon/llm::%parse-openai
                        (jzon:parse +reply-without-extra-content+))))))
        "a call with none has NIL")))

(test anthropic-does-not-send-an-openai-call-s-extra-content
  "extra_content is the OpenAI-compatible server's field. A history moved to Anthropic sends the
tool_use block without it, since Anthropic refuses fields it does not know."
  (let* ((extra (jzon:parse +extra-content-text+))
         (messages (list (llm:msg "user" "hi")
                         (llm:msg "assistant"
                                  (list (llm:tool-use-part "call_1" "lookup"
                                                           (make-hash-table :test #'equal)
                                                           extra)))
                         (llm:msg "user" (list (llm:tool-result-part "call_1" "six")))))
         (a (%json-of (llm:anthropic-request-body
                       (make-instance 'llm:anthropic :api-key "k" :model "m") messages)))
         (o (%json-of (llm:openai-request-body
                       (make-instance 'llm:openai-compatible :base-url "http://x" :model "m")
                       messages))))
    (is (null (search "extra_content" a)) "~A" a)
    (is (search +extra-content-text+ o) "control: the OpenAI body carries it: ~A" o)))
