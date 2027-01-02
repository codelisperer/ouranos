;;;; local-backend-tests.lisp --- a local model as an agent backend (#1546)
;;;;
;;;; llama-server is a stand-in on a loopback port (aion/test-http) that answers /health and
;;;; streams the chat completions a test gives it, so nothing here needs a model. The app's MCP
;;;; server is tests/mcp-stdio-server.lisp, the one praxeon/mcp's own tests start.

(cl:in-package #:praxeon/agent-backend/tests)

(in-suite agent-backend)

(defun %chunk (delta &optional finish)
  "One streamed chunk, with DELTA, a JSON object as text."
  (format nil "data: {\"choices\":[{\"index\":0,\"delta\":~A,\"finish_reason\":~:[null~;~:*\"~A\"~]}]}~2%"
          delta finish))

(defun %says (text &optional (finish "stop"))
  "A streamed completion that answers TEXT, with 7 input and 3 output tokens."
  (format nil "~A~Adata: {\"choices\":[],\"usage\":{\"prompt_tokens\":7,\"completion_tokens\":3}}~2%data: [DONE]~2%"
          (%chunk (format nil "{\"content\":~A}" (jzon:stringify text)))
          (%chunk "{}" finish)))

(defun %calls (tool)
  "A streamed completion that calls TOOL with one argument, text."
  (format nil "~A~Adata: {\"choices\":[],\"usage\":{\"prompt_tokens\":7,\"completion_tokens\":3}}~2%data: [DONE]~2%"
          (%chunk (format nil "{\"tool_calls\":[{\"index\":0,\"id\":\"call-1\",\"type\":\"function\",\"function\":{\"name\":\"~A\",\"arguments\":\"{\\\"text\\\":\\\"hello\\\"}\"}}]}" tool))
          (%chunk "{}" "tool_calls")))

(defun %alternating-p (body)
  "Whether BODY's user and assistant messages take turns, as many models' chat templates demand.
Tool calls and their results do not count, and the last message is the user's or a tool's."
  (let ((expected "user"))
    (loop for m across (gethash "messages" (jzon:parse body))
          for role = (gethash "role" m)
          do (cond ((or (member role '("system" "tool") :test #'equal)
                        (plusp (length (let ((calls (gethash "tool_calls" m))) (if (vectorp calls) calls #()))))))
                   ((equal role expected)
                    (setf expected (if (equal role "user") "assistant" "user")))
                   (t (return-from %alternating-p nil))))
    (equal expected "assistant")))

(defun %llama (&key (health 200) (models "[{\"id\":\"test-model\"}]") (replies '()) (status 200))
  "A handler that stands in for llama-server. REPLIES are the completions, in order; the last one
is given again once they run out. A reply that is a function gets the stream. As a real server with
such a template does, it answers 500 when the user's and the assistant's messages do not take turns."
  (lambda (request stream)
    (if (equal "GET" (th:request-method request))
        (if (equal "/health" (th:request-path request))
            (th:write-response stream health '(("Content-Type" . "application/json")) "{}")
            (th:write-response stream (if models 200 401) '(("Content-Type" . "application/json"))
                               (format nil "{\"data\":~A}" (or models "null"))))
        (let ((reply (if (rest replies) (pop replies) (first replies))))
          (cond ((not (%alternating-p (th:request-body-string request)))
                 (th:write-response stream 500 '(("Content-Type" . "application/json"))
                                    "{\"error\":{\"message\":\"roles must alternate\"}}"))
                ((functionp reply) (funcall reply stream))
                ((/= status 200)
                 (th:write-response stream status '(("Content-Type" . "application/json"))
                                    "{\"error\":{\"message\":\"a secret part of the prompt\"}}"))
                (t (th:write-response stream 200 '(("Content-Type" . "text/event-stream")) reply)))))))

(defun %local-provider (server)
  (make-instance 'llm:openai-compatible :impl "llama-cpp" :model "test-model"
                                        :base-url (th:server-url server "/v1") :api-key nil))

(defmacro with-llama ((backend server &rest options) &body body)
  `(th:with-server (,server (%llama ,@options))
     (let ((,backend (lb:make-local-backend :provider (%local-provider ,server))))
       ,@body)))

(defmacro with-local-session ((session backend &rest options) &body body)
  `(let ((,session (ab:open-session ,backend ,@options)))
     (unwind-protect (progn ,@body) (ab:close-session ,session))))

(defun %chat-bodies (server)
  "The bodies of the completions SERVER was asked for, oldest first."
  (loop for r in (reverse (th:server-requests server))
        when (equal "/v1/chat/completions" (th:request-path r))
          collect (jzon:parse (th:request-body-string r))))

(defun %tool-names (body)
  (map 'list (lambda (tool) (gethash "name" (gethash "function" tool)))
       (or (gethash "tools" body) #())))

(defun %closed-port-url ()
  "A loopback base URL nothing listens at: a server's, after it has stopped."
  (let ((server (th:start-server (%llama))))
    (th:stop-server server)
    (th:server-url server "/v1")))

;;; --- status -----------------------------------------------------------------------------------

(test a-local-model-is-ready-when-its-server-says-so
  (flet ((state (&rest options)
           (th:with-server (server (apply #'%llama options))
             (let ((status (ab:backend-status
                            (lb:make-local-backend :provider (%local-provider server)))))
               ;; The status asks for no completion.
               (is (null (%chat-bodies server)))
               (values (ab:status-state status) (ab:status-note status))))))
    (is (eq :ready (state)))
    (multiple-value-bind (state note) (state :health 503)
      (is (eq :unknown state))
      (is (search "still loading" note)))
    (is (eq :unknown (state :health 404)))
    (multiple-value-bind (state note) (state :models "[]")
      (is (eq :unknown state))
      (is (search "without a model" note)))
    ;; A server that keeps its list of models to itself is still ready.
    (is (eq :ready (state :models nil))))
  ;; A name for this machine is asked at each loopback address; the stand-in has only the first.
  (th:with-server (server (%llama :replies (list (%says "Hello."))))
    (let ((backend (lb:make-local-backend
                    :provider (make-instance 'llm:openai-compatible
                                             :impl "llama-cpp" :model "test-model"
                                             :base-url (th:server-url server "/v1" :host "localhost")))))
      (is (eq :ready (ab:status-state (ab:backend-status backend)))))))

(test a-local-model-whose-server-is-not-running-cannot-open-a-session
  (let ((backend (lb:make-local-backend
                  :provider (make-instance 'llm:openai-compatible
                                           :impl "llama-cpp" :model "test-model"
                                           :base-url (%closed-port-url)))))
    (is (eq :not-installed (ab:status-state (ab:backend-status backend))))
    (signals ab:backend-not-installed (ab:open-session backend))))

(test an-address-off-this-machine-is-not-a-local-model
  "Refused from the address's text, so nothing is sent. 192.0.2.1 is reserved for documentation."
  (let ((backend (lb:make-local-backend
                  :provider (make-instance 'llm:openai-compatible
                                           :impl "llama-cpp" :model "test-model"
                                           :base-url "http://192.0.2.1:8080/v1"))))
    (is (eq :unknown (ab:status-state (ab:backend-status backend))))
    (is (search "not on this machine" (ab:status-note (ab:backend-status backend))))
    (signals ab:backend-error (ab:open-session backend))))

(test a-local-model-is-named-in-the-environment
  #+win32 (skip "the test sets environment variables with sb-posix:setenv, which Windows does not have")
  #-win32 (%named-in-the-environment))

#-win32
(defun %named-in-the-environment ()
  (with-parent-variable ("PRAXEON_LLAMA_CPP_MODEL" "")
    (let ((status (ab:backend-status (lb:make-local-backend))))
      (is (eq :unknown (ab:status-state status)))
      (is (search "PRAXEON_LLAMA_CPP_MODEL" (ab:status-note status)))))
  ;; An address that is no URL is a state, for whoever asks, and not an error of another kind.
  (with-parent-variable ("PRAXEON_LLAMA_CPP_MODEL" "env-model")
    (with-parent-variable ("PRAXEON_LLAMA_CPP_BASE_URL" "localhost:8080/v1")
      (let ((status (ab:backend-status (lb:make-local-backend))))
        (is (eq :unknown (ab:status-state status)))
        (is (search "settings are not valid" (ab:status-note status))))
      (is (equal '(:unknown) (mapcar #'ch:detection-state (ch:detect-backends :vendors '(:llama-cpp)))))
      (signals ch:backend-setup-required (ch:choose-backend :setting "local:llama-cpp"))
      (signals ab:backend-error (ab:open-session (lb:make-local-backend)))))
  (th:with-server (server (%llama :replies (list (%says "Hello."))))
    (with-parent-variable ("PRAXEON_LLAMA_CPP_MODEL" "env-model")
      (with-parent-variable ("PRAXEON_LLAMA_CPP_BASE_URL" (th:server-url server "/v1"))
        (with-local-session (session (lb:make-local-backend))
          (ab:send-turn session "Hi."))
        (with-local-session (session (lb:make-local-backend) :model "other-model")
          (ab:send-turn session "Hi."))))
    (is (equal '("env-model" "other-model")
               (mapcar (lambda (body) (gethash "model" body)) (%chat-bodies server))))))

;;; --- turns ------------------------------------------------------------------------------------

(test a-local-turn-answers-and-the-session-keeps-the-conversation
  (with-llama (backend server :replies (list (%says "First.") (%says "Second.")))
    (let ((events '()))
      (evt:with-observer ((lambda (e) (push e events)))
        (with-local-session (session backend :append-system-prompt "Be brief.")
          (let ((result (ab:send-turn session "One?")))
            (is (equal "First." (ab:turn-result-text result)))
            (is (equal (ab:session-id session) (ab:turn-result-session-id result)))
            (is (eql 7 (ab:turn-result-input result)))
            (is (eql 3 (ab:turn-result-output result)))
            (is (eql 1 (ab:turn-result-steps result)))
            (is (null (ab:turn-result-cost result))))
          (is (equal "Second." (ab:turn-result-text (ab:send-turn session "Two?"))))))
      (let ((started (first (%of-type :backend-session events))))
        (is (equal "llama-cpp" (evt:event-get started :backend)))
        (is (equal "test-model" (evt:event-get started :model))))
      (is (equal '("Second." "First.")
                 (mapcar (lambda (e) (evt:event-get e :text)) (%of-type :text-delta events)))))
    ;; The second request carries the first turn, and no tools were offered.
    (let* ((second (second (%chat-bodies server)))
           (messages (gethash "messages" second)))
      (is (equal '("system" "user" "assistant" "user")
                 (map 'list (lambda (m) (gethash "role" m)) messages)))
      (is (equal "Be brief." (gethash "content" (aref messages 0))))
      (is (null (%tool-names second))))))

(test a-local-turn-calls-only-the-allowed-tools-of-the-apps-server
  (with-record (record)
    (with-llama (backend server :replies (list (%calls "mcp__app__echo") (%says "Done.")))
      (let ((events '()))
        (evt:with-observer ((lambda (e) (push e events)))
          (with-local-session (session backend :mcp-servers (list (%mcp-server record))
                                         :allowed-tools '("mcp__app__echo"))
            (let ((result (ab:send-turn session "Use the tool.")))
              (is (equal "Done." (ab:turn-result-text result)))
              (is (eql 2 (ab:turn-result-steps result)))
              ;; Both model calls are counted.
              (is (eql 14 (ab:turn-result-input result))))))
        (is (equal "mcp__app__echo" (evt:event-get (first (%of-type :tool-call events)) :name)))
        (is (= 1 (length (%of-type :tool-result events)))))
      ;; The server offers five tools, and the model was shown the one that is allowed.
      (is (equal '("mcp__app__echo") (%tool-names (first (%chat-bodies server)))))
      (let ((lines (uiop:read-file-lines record)))
        (is (= 1 (count-if (lambda (line) (search "tools/call" line)) lines)))
        ;; Closing the session ended the server.
        (is (some (lambda (line) (member line '("eof" "exiting" "SIGTERM") :test #'equal)) lines))))))

(test a-local-model-that-calls-a-tool-it-was-not-given-does-not-run-it
  (with-record (record)
    (with-llama (backend server :replies (list (%calls "mcp__app__fail") (%says "Done.")))
      (with-local-session (session backend :mcp-servers (list (%mcp-server record))
                                     :allowed-tools '("mcp__app__echo"))
        (is (equal "Done." (ab:turn-result-text (ab:send-turn session "Use the tool.")))))
      (is (notany (lambda (line) (search "tools/call" line)) (uiop:read-file-lines record))))))

(test an-mcp-server-that-does-not-start-ends-the-opening-of-a-local-session
  (with-llama (backend server :replies (list (%says "Never.")))
    (is (equal '("app")
               (handler-case (ab:open-session backend :mcp-servers (list (list :name "app" :command *missing*))
                                                      :allowed-tools '("mcp__app__echo"))
                 (ab:backend-mcp-servers-not-started (c) (ab:backend-mcp-servers-not-started-servers c)))))
    (is (null (%chat-bodies server)))))

(test a-local-turn-that-fails-says-how
  (flet ((failure (options &rest session-options)
           (th:with-server (server (apply #'%llama options))
             (let ((session (apply #'ab:open-session
                                   (lb:make-local-backend :provider (%local-provider server))
                                   session-options)))
               (unwind-protect
                    (handler-case (progn (ab:send-turn session "Hi.") nil)
                      (ab:backend-error (c) c))
                 (ab:close-session session))))))
    (let ((c (failure '(:status 500))))
      (is (typep c 'ab:backend-turn-failed))
      (is (eq :api-error (ab:backend-turn-failed-reason c)))
      (is (search "500" (princ-to-string c)))
      ;; The server's own words can repeat the prompt.
      (is (not (search "secret" (princ-to-string c)))))
    (is (typep (failure '(:status 401)) 'ab:backend-not-logged-in))
    (is (eq :error (ab:backend-turn-failed-reason
                    (failure (list :replies (list (%says "Cut" "length")))))))
    ;; A model that only ever calls tools uses all its calls.
    (is (eq :max-turns (ab:backend-turn-failed-reason
                        (failure (list :replies (list (%calls "mcp__app__echo"))) :max-turns 2))))))

(test a-local-turn-can-be-cancelled-and-the-session-goes-on
  "The stand-in sends one piece of text and then nothing, until the client closes the connection."
  (let ((arrived (sb-thread:make-semaphore))
        (release (sb-thread:make-semaphore)))
    (with-llama (backend server
                 :replies (list (lambda (stream)
                                  (th:write-head stream 200 '(("Content-Type" . "text/event-stream")))
                                  (write-sequence (sb-ext:string-to-octets (%chunk "{\"content\":\"Par\"}"))
                                                  stream)
                                  (finish-output stream)
                                  (sb-thread:wait-on-semaphore release :timeout 30))
                                (%says "After.")))
      (with-local-session (session backend)
        (let ((turn (sb-thread:make-thread
                     (lambda ()
                       (aion/dynamic:unblock-interrupts)
                       (evt:with-observer ((lambda (e)
                                             (when (eq :text-delta (evt:event-type e))
                                               (sb-thread:signal-semaphore arrived))))
                         (handler-case (progn (ab:send-turn session "Hi.") :answered)
                           (ab:backend-turn-failed (c) (ab:backend-turn-failed-reason c)))))
                     :name "local turn")))
          (is (sb-thread:wait-on-semaphore arrived :timeout 30))
          (ab:cancel-session-turn session)
          (is (eq :cancelled (sb-thread:join-thread turn :timeout 20 :default :did-not-end)))
          (sb-thread:signal-semaphore release))
        (is (equal "After." (ab:turn-result-text (ab:send-turn session "Again."))))
        ;; With no turn in progress there is nothing to cancel.
        (ab:cancel-session-turn session)
        (is (equal "After." (ab:turn-result-text (ab:send-turn session "And again."))))))))

(defun %event-stream (&rest pieces)
  "A reply that sends PIECES and then closes the connection, with no end to the completion."
  (lambda (stream)
    (th:write-head stream 200 '(("Content-Type" . "text/event-stream")))
    (dolist (piece pieces) (write-sequence (sb-ext:string-to-octets piece) stream))
    (finish-output stream)))

(test a-local-turn-that-ends-badly-is-a-backend-error-and-the-next-one-works
  "The stand-in refuses a request whose roles do not take turns, so the second turn shows that the
failed one left the conversation in order."
  (loop for (name reply) in
        (list (list "a stream that ends early" (%event-stream (%chunk "{\"content\":\"Par\"}")))
              (list "a stream that is not JSON" (%event-stream (format nil "data: {\"choices\": [~2%")))
              (list "a tool call that is not an object"
                    (%event-stream (%chunk "{\"tool_calls\":[7]}") (%chunk "{}" "tool_calls")
                                   (format nil "data: [DONE]~2%")))
              (list "a tool call with no name"
                    (%event-stream (%chunk "{\"tool_calls\":[{\"index\":0,\"function\":\"x\"}]}")
                                   (%chunk "{}" "tool_calls") (format nil "data: [DONE]~2%")))
              (list "a redirect to another machine"
                    (lambda (stream)
                      (th:write-response stream 307 '(("Location" . "http://192.0.2.1/v1/chat/completions"))
                                         "")))
              (list "a server that stops answering"
                    (lambda (stream)
                      (th:write-head stream 200 '(("Content-Type" . "text/event-stream")))
                      (finish-output stream)
                      (sleep 4))))
        do (with-llama (backend server :replies (list reply (%says "After.")))
             (with-local-session (session backend)
               (let ((llm:*read-timeout* 1))
                 (is (eq :backend-error (handler-case (progn (ab:send-turn session "One.") :answered)
                                          (ab:backend-error () :backend-error)
                                          (error (c) (type-of c))))
                     "~A" name))
               (is (equal "After." (handler-case (ab:turn-result-text (ab:send-turn session "Two."))
                                     (error (c) (princ-to-string c))))
                   "after ~A" name)))))

(test what-tools-did-in-a-failed-local-turn-stays-in-the-conversation
  (with-record (record)
    (with-llama (backend server :replies (list (%calls "mcp__app__echo")
                                               (%event-stream (%chunk "{\"content\":\"Par\"}"))
                                               (%says "After.")))
      (with-local-session (session backend :mcp-servers (list (%mcp-server record))
                                           :allowed-tools '("mcp__app__echo"))
        (signals ab:backend-turn-failed (ab:send-turn session "One."))
        (is (equal "After." (ab:turn-result-text (ab:send-turn session "Two.")))))
      (is (equal '("user" "assistant" "tool" "assistant" "user")
                 (remove "system" (map 'list (lambda (m) (gethash "role" m))
                                       (gethash "messages" (third (%chat-bodies server))))
                         :test #'equal))))))

(defun %refused-for-size (&optional (error "\"code\":400,\"type\":\"exceed_context_size_error\""))
  "A reply that refuses a request longer than the context, as llama-server's does."
  (lambda (stream)
    (th:write-response stream 400 '(("Content-Type" . "application/json"))
                       (format nil "{\"error\":{~A,\"message\":\"a secret part of the prompt\"}}" error))))

(defun %shown (body)
  "The text of BODY's messages, without the system prompt."
  (loop for m across (gethash "messages" body)
        unless (equal "system" (gethash "role" m)) collect (gethash "content" m)))

(test a-message-too-long-for-a-local-model-does-not-stay-in-the-conversation
  (dolist (error '("\"code\":400,\"type\":\"exceed_context_size_error\""
                   "\"code\":\"context_length_exceeded\",\"type\":\"invalid_request_error\""))
    (with-llama (backend server :replies (list (%says "First.") (%refused-for-size error) (%says "After.")))
      (with-local-session (session backend)
        (ab:send-turn session "One.")
        (let ((c (handler-case (progn (ab:send-turn session "Too much.") nil)
                   (ab:backend-turn-failed (c) c))))
          (is (eq :too-long (and c (ab:backend-turn-failed-reason c))))
          (is (not (search "secret" (princ-to-string c)))))
        (is (equal "After." (ab:turn-result-text (ab:send-turn session "Three.")))))
      (is (equal '("One." "First." "Three.") (%shown (third (%chat-bodies server))))))))

(test a-tool-result-too-long-for-a-local-model-does-not-stay-in-the-conversation
  "The call was made, so the conversation still says so, without the result."
  (with-record (record)
    (with-llama (backend server :replies (list (%calls "mcp__app__echo") (%refused-for-size) (%says "After.")))
      (with-local-session (session backend :mcp-servers (list (%mcp-server record))
                                           :allowed-tools '("mcp__app__echo"))
        (is (eq :too-long (handler-case (progn (ab:send-turn session "One.") nil)
                            (ab:backend-turn-failed (c) (ab:backend-turn-failed-reason c)))))
        (is (equal "After." (ab:turn-result-text (ab:send-turn session "Two.")))))
      (destructuring-bind (first refused after) (%chat-bodies server)
        (declare (ignore first))
        ;; What was refused did have the result.
        (is (search "hello" (third (%shown refused))))
        (is (equal (list "One." lb::+dropped-result+ lb::+unfinished+ "Two.")
                   (remove-if-not #'stringp (remove "" (%shown after) :test #'equal))))
        (is (equal '("user" "assistant" "tool" "assistant" "user")
                   (remove "system" (map 'list (lambda (m) (gethash "role" m)) (gethash "messages" after))
                           :test #'equal)))))))

(test an-app-sets-how-much-of-the-conversation-a-local-model-gets
  (flet ((sent (budget)
           (with-llama (backend server :replies (list (%says "Answer.")))
             (let ((lb:*history-budget* budget))
               (with-local-session (session backend)
                 (ab:send-turn session (format nil "First ~A" (make-string 4000 :initial-element #\a)))
                 (ab:send-turn session "Second.")))
             (length (%shown (second (%chat-bodies server)))))))
    (is (= 1 (sent 100)))
    (is (= 3 (sent 120000)))
    (is (= 3 (sent nil)))))

(test closing-a-local-session-refuses-a-turn-that-is-waiting
  "One turn is running and a second waits for it. Closing the session cancels the first, and the
second is not sent."
  (let ((arrived (sb-thread:make-semaphore)) (release (sb-thread:make-semaphore)))
    (with-llama (backend server
                 :replies (list (lambda (stream)
                                  (th:write-head stream 200 '(("Content-Type" . "text/event-stream")))
                                  (finish-output stream)
                                  (sb-thread:signal-semaphore arrived)
                                  (sb-thread:wait-on-semaphore release :timeout 30))
                                (%says "Too late.")))
      (let ((session (ab:open-session backend)))
        (flet ((turn (text)
                 (sb-thread:make-thread
                  (lambda ()
                    (aion/dynamic:unblock-interrupts)
                    (handler-case (progn (ab:send-turn session text) :answered)
                      (ab:backend-turn-failed (c) (ab:backend-turn-failed-reason c))))
                  :name "local turn")))
          (let ((first (turn "One.")))
            (is (sb-thread:wait-on-semaphore arrived :timeout 30))
            (let ((second (turn "Two.")))
              ;; Long enough for the second to reach the lock; if it has not, it is refused too.
              (sleep 0.3)
              (ab:close-session session)
              (is (eq :cancelled (sb-thread:join-thread first :timeout 20 :default :did-not-end)))
              (is (eq :exited (sb-thread:join-thread second :timeout 20 :default :did-not-end)))
              (sb-thread:signal-semaphore release)))))
      (is (= 1 (length (%chat-bodies server)))))))

(test a-local-session-s-servers-run-in-a-new-directory-that-closing-deletes
  (with-record (record)
    (flet ((made ()
             (mapcar #'namestring
                     (directory (merge-pathnames "praxeon-local-*/" (uiop:temporary-directory))))))
      (let ((before (made)))
        (with-llama (backend server :replies (list (%says "Never.")))
          (with-local-session (session backend :mcp-servers (list (%mcp-server record))
                                               :allowed-tools '("mcp__app__echo"))
            (is (= 1 (length (set-difference (made) before :test #'equal)))))
          (is (null (set-difference (made) before :test #'equal)))
          ;; A name that is no tool of the server is refused, and nothing is left behind.
          (signals ab:backend-option-unsupported
            (ab:open-session backend :mcp-servers (list (%mcp-server record))
                                     :allowed-tools '("mcp__app__echo" "mcp__app__ehco")))
          (is (null (set-difference (made) before :test #'equal))))))))

(test a-local-session-refuses-what-it-cannot-do
  (with-llama (backend server :replies (list (%says "Never.")))
    (dolist (options (list (list :json-schema (make-hash-table :test #'equal))
                           (list :resume "local-1")
                           (list :model "another-model")
                           (list :allowed-tools '("Read"))
                           (list :system-prompt "a" :append-system-prompt "b")))
      (signals ab:backend-option-unsupported (apply #'ab:open-session backend options)))
    (let ((session (ab:open-session backend)))
      (ab:close-session session)
      (ab:close-session session)
      (signals ab:backend-turn-failed (ab:send-turn session "Hi.")))
    (is (null (%chat-bodies server)))))

;;; --- the setting ------------------------------------------------------------------------------

(test the-setting-names-a-local-model
  (is (equal '(:kind :local :vendor :llama-cpp) (ch:backend-setting "local:llama-cpp")))
  (dolist (bad '("local:claude" "subscription:llama-cpp" "api-key:llama-cpp" "local"))
    (signals ch:invalid-backend-setting (ch:backend-setting bad)))
  (with-record (record)
    (with-llama (backend server :replies (list (%says "Never.")))
      (let ((commands (list* :llama-cpp (lb:local-backend-provider backend) (%commands record))))
        (let ((chosen (ch:choose-backend :setting "local:llama-cpp" :commands commands)))
          (is (typep chosen 'lb:local-backend))
          (is (equal "llama-cpp" (ab:backend-name chosen))))
        ;; Auto does not try it, even when nothing else is ready.
        (is (equal '("claude" "codex") (%names (ch:backend-candidates :setting :auto))))
        (signals ab:no-backend-ready
          (ch:choose-backend :setting :auto
                             :commands (list* :llama-cpp (getf commands :llama-cpp)
                                              (%commands record :claude nil :codex nil))))))))

(test work-kept-on-this-machine-does-not-leave-it-unasked
  (with-record (record)
    (let* ((stopped (make-instance 'llm:openai-compatible :impl "llama-cpp" :model "test-model"
                                                          :base-url (%closed-port-url)))
           (commands (list* :llama-cpp stopped (%commands record))))
      (flet ((choose (&rest more)
               (ab:backend-name (apply #'ch:choose-backend :setting "local:llama-cpp"
                                                           :commands commands more))))
        (handler-case (progn (choose) (fail "it did not signal"))
          (ch:backend-setup-required (c)
            (is (eq :llama-cpp (ch:backend-setup-required-vendor c)))
            (is (equal "llama.cpp is not running. Start llama-server with the model to use."
                       (praxeon/conditions:praxeon-error-detail c)))))
        (signals ch:vendor-change-consent-required (choose :skip '("llama-cpp")))
        (is (equal "claude" (choose :skip '("llama-cpp")
                                    :vendor-consent (lambda (from to)
                                                      (and (eq from :llama-cpp) (eq to :claude))))))))))

(test a-local-model-is-its-own-vendor-and-is-not-billed
  (let ((local (lb:make-local-backend))
        (claude (ch:make-backend-for :subscription :claude))
        (asked nil))
    (is (eq :llama-cpp (ab:backend-vendor local)))
    (is (null (ab:backend-billed-p local)))
    (signals ch:vendor-change-consent-required (ch:require-move-consent claude local))
    (signals ch:vendor-change-consent-required (ch:require-move-consent local claude))
    ;; Agreeing to the change of vendor is enough: the user is not asked about billing.
    (finishes (ch:require-move-consent claude local
                                       :vendor-consent (lambda (from to) (setf asked (list from to)))))
    (is (equal '(:claude :llama-cpp) asked))))

(test detection-reports-a-local-model-when-asked
  (with-record (record)
    (with-llama (backend server :replies (list (%says "Never.")))
      (let* ((commands (list* :llama-cpp (lb:local-backend-provider backend)
                              (%commands record :claude nil :codex nil)))
             (found (ch:detect-backends :vendors '(:claude :codex :llama-cpp) :commands commands)))
        (is (equal '(:not-installed :not-installed :ready) (mapcar #'ch:detection-state found)))
        (is (equal "llama.cpp is running a model on this machine."
                   (ch:detection-sentence (third found))))
        (is (equal "llama.cpp will be used." (ch:detection-summary found :setting "local:llama-cpp")))
        ;; Not offered for another vendor, and not used under auto.
        (is (equal "No signed-in CLI was found. Sign in to one, or enter an API key."
                   (ch:detection-summary found :setting :auto)))
        (is (equal "Codex is not installed. Set it up, or choose an API key instead."
                   (ch:detection-summary found :setting "subscription:codex")))))))

(test the-stages-around-a-local-session-s-turn-see-its-answer-first
  "#1667: the session runs an agent of its own, whose :ANSWER and :TEXT-DELTA events have the reply."
  (flet ((seen (&rest stages)
           (with-llama (backend server :replies (list (%says "MARK")))
             (with-local-session (session backend)
               (let ((events '()))
                 (values (evt:with-observer ((lambda (e) (push e events)))
                           (multiple-value-list
                            (actor:run-with-stages (actor:make-agent :name "outer" :stages stages) "hi"
                                                   (lambda (input)
                                                     (ab:turn-result-text (ab:send-turn session input))))))
                         (loop for e in (reverse events)
                               when (member (evt:event-type e) '(:text-delta :answer :turn-ended))
                                 collect (list (evt:event-type e)
                                               (or (evt:event-get e :text) (evt:event-get e :message))))))))))
    (multiple-value-bind (values events) (seen)
      (is (equal '("MARK") values))
      (is (equal '((:text-delta "MARK") (:answer "MARK")) events) "control: ~S" events))
    (multiple-value-bind (values events)
        (seen (turn:leave-stage "check" (lambda (tn) (turn:with-reply tn "checked"))))
      (is (equal '("checked") values))
      (is (equal '((:answer "checked")) events) "~S" events))
    (multiple-value-bind (values events)
        (seen (turn:leave-stage "check" (lambda (tn) (turn:halt-with tn "the reason"))))
      (is (equal '(nil :halted "the reason") values))
      (is (equal '((:turn-ended "the reason")) events) "~S" events))))
