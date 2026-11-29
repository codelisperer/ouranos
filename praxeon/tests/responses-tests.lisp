;;;; responses-tests.lisp --- OpenAI's Responses API as a provider (#1373, part two)
;;;;
;;;; Every reply is served from 127.0.0.1; no request is sent to OpenAI. The fixtures follow what
;;;; was read on 2026-11-28 and recorded on #1373:
;;;;   DOCUMENTED  the request, input items, output items, usage and text.format shapes, from
;;;;               OpenAI's API reference and guides on developers.openai.com;
;;;;   SDK         the streaming event shapes, from the openai-python types;
;;;;   ASSUMED     whether a stream has event: lines and a data: [DONE] line, and the 400 body,
;;;;               which the documentation read did not show. Both stream forms are tested.

(cl:in-package #:praxeon/tests)

(def-suite llm-responses
  :description "praxeon/llm: OpenAI's Responses API, openai-responses (#1373)."
  :in praxeon)
(in-suite llm-responses)

(defun %responses-at (server &rest initargs)
  (apply #'make-instance 'llm:openai-responses :base-url (aion/test-http:server-url server "/v1")
         :model "gpt-6.2-astra" :api-key "test-key" initargs))

(defun %responses-offline (&rest initargs)
  (apply #'make-instance 'llm:openai-responses :base-url "http://x/v1" :model "gpt-6.2-astra"
         :api-key "k" initargs))

(defun %lookup-spec ()
  (llm:make-tool-spec :name "lookup" :description "Look a thing up."
                      :schema (jzon:parse "{\"type\":\"object\",\"properties\":{\"q\":{\"type\":\"string\"}},\"required\":[\"q\"]}")))

(defun %request-json (p &rest args)
  (jzon:parse (jzon:stringify (apply #'llm:responses-request-body p (list (llm:msg "user" "hi")) args))))

(defun %canon-json (value)
  "VALUE as JSON text with each object's keys sorted, so two values compare as text."
  (labels ((canon (v)
             (cond ((hash-table-p v)
                    (let ((out (make-hash-table :test #'equal)))
                      (dolist (k (sort (alexandria:hash-table-keys v) #'string<))
                        (setf (gethash k out) (canon (gethash k v))))
                      out))
                   ((and (vectorp v) (not (stringp v))) (map 'vector #'canon v))
                   (t v))))
    (jzon:stringify (canon value))))

;;; DOCUMENTED: a reasoning item, then a function_call, as the reasoning and function-calling
;;; guides show them. The reasoning item's encrypted_content is an opaque string.
(defparameter +reasoning-item-text+
  "{\"id\":\"rs_1\",\"type\":\"reasoning\",\"summary\":[],\"encrypted_content\":\"gAAAAB+opaque/xyz==\",\"status\":\"completed\"}")
(defparameter +function-call-item-text+
  "{\"id\":\"fc_1\",\"type\":\"function_call\",\"call_id\":\"call_abc123\",\"name\":\"draft_copy\",\"arguments\":\"{\\\"headline\\\":\\\"Spring\\\",\\\"characters\\\":6}\",\"status\":\"completed\"}")

(defun %responses-tool-reply ()
  (format nil "{\"id\":\"resp_1\",\"object\":\"response\",\"status\":\"completed\",\"output\":[~A,~A],\"usage\":{\"input_tokens\":1200,\"input_tokens_details\":{\"cached_tokens\":1024},\"output_tokens\":85,\"output_tokens_details\":{\"reasoning_tokens\":40},\"total_tokens\":1285}}"
          +reasoning-item-text+ +function-call-item-text+))

(defparameter +responses-text-reply+
  "{\"id\":\"resp_2\",\"object\":\"response\",\"status\":\"completed\",\"output\":[{\"id\":\"msg_2\",\"type\":\"message\",\"role\":\"assistant\",\"status\":\"completed\",\"content\":[{\"type\":\"output_text\",\"text\":\"Done.\",\"annotations\":[]}]}],\"usage\":{\"input_tokens\":30,\"output_tokens\":2}}")

;;; --- the request ---------------------------------------------------------------------------

(test the-request-body-with-one-tool
  (let ((body (%request-json (%responses-offline) :tools (list (%lookup-spec)) :system "Be brief.")))
    (is (equal "gpt-6.2-astra" (gethash "model" body)))
    (is (equal "Be brief." (gethash "instructions" body)) "the system text is instructions")
    (let ((input (gethash "input" body)))
      (is (= 1 (length input)))
      (is (equal "user" (gethash "role" (aref input 0))))
      (is (equal "hi" (gethash "content" (aref input 0)))))
    (let ((tool (aref (gethash "tools" body) 0)))
      (is (equal "function" (gethash "type" tool)))
      (is (equal "lookup" (gethash "name" tool)) "the tool is flat, with no function wrapper")
      (is (null (nth-value 1 (gethash "function" tool))))
      (is (equal '("q") (coerce (gethash "required" (gethash "parameters" tool)) 'list))))
    (multiple-value-bind (store present) (gethash "store" body)
      (is-true present)
      (is (null store) "store is false"))
    (is (equal '("reasoning.encrypted_content") (coerce (gethash "include" body) 'list)))
    (is (null (nth-value 1 (gethash "previous_response_id" body))) "praxeon owns the history")
    (is (null (nth-value 1 (gethash "tool_choice" body))) ":auto sends nothing")
    (is (null (nth-value 1 (gethash "reasoning" body))) "no effort, no reasoning field")))

(test the-tool-choice-and-reasoning-effort-shapes
  (is (equal "none" (gethash "tool_choice" (%request-json (%responses-offline) :tool-choice :none))))
  (let ((forced (gethash "tool_choice" (%request-json (%responses-offline) :tool-choice '(:tool "lookup")))))
    (is (equal "function" (gethash "type" forced)))
    (is (equal "lookup" (gethash "name" forced))))
  (is (equal "low" (gethash "effort" (gethash "reasoning" (%request-json (%responses-offline :reasoning-effort "low"))))))
  (signals cnd:invalid-provider-setting (%responses-offline :reasoning-effort :low)))

(test the-extra-fields-cannot-set-what-responses-builds
  (dolist (field '("store" "previous_response_id" "include" "reasoning"))
    (signals cnd:invalid-extra-body
      (llm:responses-request-body (%responses-offline :extra-body (format nil "{~S: 1}" field))
                                  (list (llm:msg "user" "hi"))))))

;;; --- the response ----------------------------------------------------------------------------

(test a-responses-tool-call-is-the-same-call-as-from-the-chat-path
  "The same answer as +OPENAI-REPLY+ (praxeon-tests), in the Responses API's shape."
  (let ((responses (praxeon/llm::%parse-responses (jzon:parse (%responses-tool-reply))))
        (chat (praxeon/llm::%parse-openai (jzon:parse +openai-reply+))))
    (is (equal (%completion-fields chat) (%completion-fields responses))
        "id, name, arguments, stop reason and token counts: ~S" (%completion-fields responses))
    (let ((items (llm:tool-call-provider-items (first (llm:completion-tool-calls responses)))))
      (is (= 2 (length items)) "the call carries the reasoning item and itself")
      (is (equal "reasoning" (gethash "type" (first items)))))))

(test an-incomplete-response-is-cut-off-at-the-output-limit
  (let ((c (praxeon/llm::%parse-responses
            (jzon:parse "{\"status\":\"incomplete\",\"incomplete_details\":{\"reason\":\"max_output_tokens\"},\"output\":[]}"))))
    (is (eq :max-tokens (llm:completion-stop-reason c)))))

(test a-400-keeps-its-body-on-the-condition
  "ASSUMED body shape: the error object Chat Completions sends, which the openai-python client reads."
  (let ((body "{\"error\":{\"message\":\"Unsupported parameter.\",\"type\":\"invalid_request_error\",\"param\":\"temperature\",\"code\":\"unsupported_parameter\"}}"))
    (aion/test-http:with-server
        (s (lambda (request stream)
             (declare (ignore request))
             (aion/test-http:write-response stream 400 '(("Content-Type" . "application/json")) body)))
      (let ((c (handler-case (progn (llm:complete (%responses-at s) (list (llm:msg "user" "hi"))) nil)
                 (cnd:provider-request-failed (e) e))))
        (is-true c)
        (when c
          (is (eql 400 (cnd:provider-request-failed-status c)))
          (is (equal "invalid_request_error" (cnd:provider-request-failed-error-type c)))
          (is (equal body (cnd:provider-request-failed-body c)))
          (is (null (search "Unsupported parameter" (princ-to-string c))) "the message stays off the report"))))))

;;; --- a reasoning item goes back unchanged ---------------------------------------------------

(defun %two-step-responses-server (first-whole first-events)
  "A handler answering its first request with FIRST-WHOLE (or FIRST-EVENTS when streamed) and
every later one with +RESPONSES-TEXT-REPLY+. The second value's car is the bodies, newest first."
  (let ((seen (list '())))
    (values
     (lambda (request stream)
       (let ((first (null (car seen))))
         (push (aion/test-http:request-body-string request) (car seen))
         (if (%wants-stream-p request)
             (progn
               (aion/test-http:write-head stream 200 '(("Content-Type" . "text/event-stream")
                                                       ("Connection" . "close")))
               (%sse stream (if first first-events (%responses-events +responses-text-reply+ :done t))))
             (aion/test-http:write-response stream 200 '(("Content-Type" . "application/json"))
                                            (if first first-whole +responses-text-reply+)))))
     seen)))

(defun %responses-events (whole &key (names t) done (completed t))
  "SDK: the events a stream of WHOLE would carry. The output items are added and done one by one,
a function call's arguments and a message's text come as deltas, and response.completed carries
WHOLE. NAMES writes event: lines; DONE ends with data: [DONE]; COMPLETED NIL leaves out the
completed event, as when the connection closes early."
  (let* ((response (jzon:parse whole))
         (events '())
         (seq 0))
    (flet ((ev (type &rest kv)
             (let ((h (make-hash-table :test #'equal)))
               (setf (gethash "type" h) type (gethash "sequence_number" h) (incf seq))
               (loop for (k v) on kv by #'cddr do (setf (gethash k h) v))
               (push (cons (and names type) (jzon:stringify h)) events))))
      (ev "response.created" "response" (let ((r (make-hash-table :test #'equal)))
                                          (setf (gethash "status" r) "in_progress"
                                                (gethash "output" r) (vector))
                                          r))
      (loop for item across (gethash "output" response)
            for index from 0
            do (ev "response.output_item.added" "output_index" index "item" item)
               (cond ((equal (gethash "type" item) "function_call")
                      (ev "response.function_call_arguments.delta" "output_index" index
                          "item_id" (gethash "id" item) "delta" (gethash "arguments" item)))
                     ((equal (gethash "type" item) "message")
                      (loop for part across (gethash "content" item)
                            do (ev "response.output_text.delta" "output_index" index
                                   "item_id" (gethash "id" item) "content_index" 0
                                   "delta" (gethash "text" part) "logprobs" (vector)))))
               (ev "response.output_item.done" "output_index" index "item" item))
      (when completed (ev "response.completed" "response" response)))
    (append (nreverse events) (when done (list (cons nil "[DONE]"))))))

(defun %responses-turn (&key stream)
  "One agent turn with the draft_copy tool against the two-step server: the request bodies, parsed,
in the order sent, and the turn's answer."
  (multiple-value-bind (handler seen)
      (%two-step-responses-server (%responses-tool-reply) (%responses-events (%responses-tool-reply)))
    (aion/test-http:with-server (s handler)
      (let ((ag (actor:make-agent :name "copy" :provider (%responses-at s))))
        (actor:register-means ag "draft_copy" "Draft copy." (lambda (in) (declare (ignore in)) "drafted"))
        (let ((answer (if stream
                          (let ((llm:*on-text* (lambda (piece) piece)))
                            (actor:run-turn ag "write a spring headline"))
                          (actor:run-turn ag "write a spring headline"))))
          (values (mapcar #'jzon:parse (reverse (car seen))) answer))))))

(defun %check-items-go-back (stream)
  (multiple-value-bind (bodies answer) (%responses-turn :stream stream)
    (is (equal "Done." answer))
    (is (= 2 (length bodies)))
    (when (= 2 (length bodies))
      (let ((input (coerce (gethash "input" (second bodies)) 'list)))
        (is (equal '("user" "reasoning" "function_call" "function_call_output")
                   (mapcar (lambda (i) (or (gethash "role" i) (gethash "type" i))) input))
            "the reasoning item, then the call, then its output: ~S" input)
        (is (equal (%canon-json (jzon:parse +reasoning-item-text+)) (%canon-json (second input)))
            "the reasoning item goes back as it came")
        (is (equal (%canon-json (jzon:parse +function-call-item-text+)) (%canon-json (third input)))
            "and so does the function_call item")
        (is (equal "call_abc123" (gethash "call_id" (fourth input))))
        (is (equal "drafted" (gethash "output" (fourth input))))))))

(defparameter +message-item-text+
  "{\"id\":\"msg_1\",\"type\":\"message\",\"role\":\"assistant\",\"status\":\"completed\",\"content\":[{\"type\":\"output_text\",\"text\":\"Let me draft it.\",\"annotations\":[]}]}"
  "DOCUMENTED: a message item, as the Responses reference shows one.")

(test reasoning-then-text-then-a-call-goes-back-in-that-order
  "#1377 review: with the output reasoning, message, function_call, the next request's input has
exactly those three items, unchanged and in that order, then the function_call_output. The text
is not sent a second time."
  (let ((reply (format nil "{\"status\":\"completed\",\"output\":[~A,~A,~A]}"
                       +reasoning-item-text+ +message-item-text+ +function-call-item-text+)))
    (multiple-value-bind (handler seen) (%two-step-responses-server reply '())
      (aion/test-http:with-server (s handler)
        (let ((ag (actor:make-agent :name "copy" :provider (%responses-at s))))
          (actor:register-means ag "draft_copy" "Draft copy." (lambda (in) (declare (ignore in)) "drafted"))
          (actor:run-turn ag "write a spring headline")))
      (let* ((bodies (mapcar #'jzon:parse (reverse (car seen))))
             (input (and (= 2 (length bodies)) (coerce (gethash "input" (second bodies)) 'list))))
        (is (= 5 (length input)) "user, three carried items, the output: ~S" input)
        (when (= 5 (length input))
          (is (equal (mapcar #'%canon-json (mapcar #'jzon:parse (list +reasoning-item-text+ +message-item-text+
                                                                      +function-call-item-text+)))
                     (mapcar #'%canon-json (subseq input 1 4)))
              "the three items, unchanged and in order")
          (is (equal "function_call_output" (gethash "type" (fifth input))))
          (is (= 1 (count-if (lambda (i) (search "Let me draft it." (jzon:stringify i))) input))
              "the text is sent once"))))))

(defparameter +message-after-call-text+
  "{\"id\":\"msg_2\",\"type\":\"message\",\"role\":\"assistant\",\"status\":\"completed\",\"content\":[{\"type\":\"output_text\",\"text\":\"Drafting now.\",\"annotations\":[]}]}")

(test text-after-the-call-goes-back-too
  "#1377 review: with the output reasoning, message A, function_call, message B, the next request's
input has those four items in that order, with A and B once each, then the function_call_output.
B is not lost."
  (let ((reply (format nil "{\"status\":\"completed\",\"output\":[~A,~A,~A,~A]}"
                       +reasoning-item-text+ +message-item-text+ +function-call-item-text+
                       +message-after-call-text+)))
    (multiple-value-bind (handler seen) (%two-step-responses-server reply '())
      (aion/test-http:with-server (s handler)
        (let ((ag (actor:make-agent :name "copy" :provider (%responses-at s))))
          (actor:register-means ag "draft_copy" "Draft copy." (lambda (in) (declare (ignore in)) "drafted"))
          (actor:run-turn ag "write a spring headline")))
      (let* ((bodies (mapcar #'jzon:parse (reverse (car seen))))
             (input (and (= 2 (length bodies)) (coerce (gethash "input" (second bodies)) 'list))))
        (is (= 6 (length input)) "user, four carried items, the output: ~S" input)
        (when (= 6 (length input))
          (is (equal (mapcar #'%canon-json
                             (mapcar #'jzon:parse (list +reasoning-item-text+ +message-item-text+
                                                        +function-call-item-text+
                                                        +message-after-call-text+)))
                     (mapcar #'%canon-json (subseq input 1 5)))
              "the four items, unchanged and in order")
          (is (equal "function_call_output" (gethash "type" (sixth input))))
          (dolist (text '("Let me draft it." "Drafting now."))
            (is (= 1 (count-if (lambda (i) (search text (jzon:stringify i))) input))
                "~S is sent once" text)))))))

(test a-reasoning-item-is-carried-back-unchanged
  (%check-items-go-back nil))

(test a-streamed-reasoning-item-is-carried-back-unchanged
  (%check-items-go-back t))

;;; --- streaming ---------------------------------------------------------------------------------

(defun %streamed-responses (events)
  "Complete with *ON-TEXT* bound against a server sending EVENTS. Returns the completion or the
condition, and the text pieces."
  (multiple-value-bind (handler) (%provider-server "{}" events)
    (aion/test-http:with-server (s handler)
      (let ((pieces '()))
        (values (handler-case (let ((llm:*on-text* (lambda (x) (push x pieces))))
                                (llm:complete (%responses-at s) (list (llm:msg "user" "hi"))))
                  (error (c) c))
                (reverse pieces))))))

(test a-stream-is-read-with-or-without-event-lines-and-done
  "ASSUMED: the documentation read did not say whether event: lines or a data: [DONE] line are
sent, so each of the four forms makes the same completion as the whole reply."
  (let ((whole (praxeon/llm::%parse-responses (jzon:parse (%responses-tool-reply)))))
    (dolist (form '((t nil) (nil nil) (t t) (nil t)))
      (destructuring-bind (names done) form
        (let ((c (%streamed-responses (%responses-events (%responses-tool-reply) :names names :done done))))
          (is (typep c 'llm:completion) "names ~S done ~S: ~S" names done c)
          (when (typep c 'llm:completion)
            (is (equal (%completion-fields whole) (%completion-fields c)) "names ~S done ~S" names done)))))
    (multiple-value-bind (c pieces)
        (%streamed-responses (%responses-events +responses-text-reply+ :names nil :done t))
      (is (equal "Done." (and (typep c 'llm:completion) (llm:completion-text c))))
      (is (equal '("Done.") pieces) "the text reached *ON-TEXT*"))))

(test a-stream-that-ends-without-its-completed-event-signals
  (let ((c (%streamed-responses (%responses-events +responses-text-reply+ :completed nil :done t))))
    (is (typep c 'cnd:provider-request-failed) "~S" c)
    (is (search "ended before" (princ-to-string c)) "~A" c)))

(test a-failed-response-in-the-stream-signals
  (let ((c (%streamed-responses
            (list (cons "response.failed"
                        "{\"type\":\"response.failed\",\"sequence_number\":1,\"response\":{\"status\":\"failed\",\"error\":{\"code\":\"server_error\",\"message\":\"The model failed.\"}}}")))))
    (is (typep c 'cnd:provider-request-failed) "~S" c)
    (is (null (search "The model failed" (princ-to-string c))) "the message stays off the report")))

;;; --- structured output and settings ---------------------------------------------------------

(test complete-with-schema-sends-text-format-and-no-tools
  (multiple-value-bind (handler seen)
      (%provider-server "{\"status\":\"completed\",\"output\":[{\"type\":\"message\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"{\\\"q\\\":\\\"tide\\\"}\"}]}]}" '())
    (aion/test-http:with-server (s handler)
      (let ((c (llm:complete-with-schema (%responses-at s) (list (llm:msg "user" "hi")) (%lookup-spec))))
        (is (equal "{\"q\":\"tide\"}" (llm:completion-text c)))))
    (let* ((body (jzon:parse (first (car seen))))
           (format (gethash "format" (gethash "text" body))))
      (is (equal "json_schema" (gethash "type" format)))
      (is (equal "lookup" (gethash "name" format)))
      (is (null (nth-value 1 (gethash "tools" body)))))))

(test the-settings-are-read-under-their-own-prefix
  (let ((names '("PRAXEON_OPENAI_RESPONSES_API_KEY" "PRAXEON_OPENAI_API_KEY"
                 "PRAXEON_OPENAI_RESPONSES_BASE_URL")))
    (let ((previous (mapcar #'uiop:getenv names)))
      (unwind-protect
           (progn
             (setf (uiop:getenv "PRAXEON_OPENAI_RESPONSES_API_KEY") ""
                   (uiop:getenv "PRAXEON_OPENAI_RESPONSES_BASE_URL") ""
                   (uiop:getenv "PRAXEON_OPENAI_API_KEY") "chat-key")
             (let ((p (make-instance 'llm:openai-responses)))
               (is (null (llm::oai-api-key p)) "PRAXEON_OPENAI_API_KEY is not read")
               (is (equal "https://api.openai.com/v1" (llm::oai-base-url p))))
             (setf (uiop:getenv "PRAXEON_OPENAI_RESPONSES_API_KEY") "responses-key")
             (is (equal "responses-key" (llm::oai-api-key (make-instance 'llm:openai-responses)))))
        (loop for name in names for value in previous
              do (setf (uiop:getenv name) (or value "")))))))
