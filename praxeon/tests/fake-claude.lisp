;;;; fake-claude.lisp --- a stand-in for the Claude Code CLI, for praxeon/agent-backend's tests (#1534)
;;;;
;;;;   sbcl --script fake-claude.lisp QUICKLISP-SETUP MODE RECORD-FILE CLI-ARGUMENT...
;;;;
;;;; It is never loaded into the test image. It answers --version, and otherwise reads stream-json
;;;; user messages on stdin, one per line, and answers each with the messages the real CLI writes
;;;; for a turn, in the shapes measured on Claude Code 2.1.349 (#1534): system/init, an assistant
;;;; tool call, its tool result, the answer, and the result. It appends to RECORD-FILE "args"
;;;; with each argument on its own line prefixed "arg ", "env" lines for the variables that
;;;; matter to the tests, "turn N" for each message read, and "eof".
;;;;
;;;; MODE is one of:
;;;;   ok            every turn succeeds
;;;;   subscription  system/init says apiKeySource "none", as on a subscription login
;;;;   auth          the result is an error with api_error_status 401
;;;;   limit         a rate_limit_event with status "rejected", then a result with status 429
;;;;   max-turns     the result has subtype error_max_turns
;;;;   exit          exits with status 1 after reading the first message
;;;;   schema        the result carries structured_output {"answer": 42}
;;;;   hang          reads the first message, writes nothing for 60 seconds, and exits
;;;;   long-turn     a turn whose text has "long" writes a text delta and then lasts until an
;;;;                 `interrupt' control request, which ends it as Claude Code 2.1.358 does (#1562);
;;;;                 any other turn answers "answer N: TEXT"
;;;;   deaf-once     as long-turn, but the first interrupt is answered and has no effect, as one
;;;;                 that the real CLI reads before it has begun the turn
;;;;   no-version    --version exits with status 1
;;;;   logged-out    `auth status' says loggedIn false, and a turn gets the result the CLI gives
;;;;                 when it is not signed in: no init, is_error, no status, and "/login" in the text
;;;;   status-junk   `auth status' writes something that is not JSON
;;;;   console       `auth status' says loggedIn true with an authMethod other than claude.ai
;;;;   no-method     `auth status' says loggedIn true with no authMethod
;;;;   slow-text     on the subscription, as subscription: a text delta "Drafting", then 2 seconds
;;;;                 with nothing written, then the answer "slow answer N: TEXT" (#1546)
;;;;   fail-once     on the subscription: the first turn of all the processes that share
;;;;                 RECORD-FILE ends with an API error, and every later turn answers (#1578)
;;;;   refused-model  the result says 404 not_found_error, as for a --model that does not exist
;;;;                 (measured on 2.1.358, #1546)
;;;;   no-models     the answer to `initialize' has no models
;;;;   models-hang   records "pid N" when asked to `initialize', and then never exits
;;;;   version-hang  --version records "pid N" and then never exits (#1546)
;;;;   status-hang   `auth status' records "pid N" and then never exits (#1546)
;;;;   stubborn      ignores SIGTERM, records "pid N", and writes nothing for an hour after a
;;;;                 message or the end of stdin, as a CLI that does not exit when asked (#1578)
;;;;
;;;; Every --version appends "version" to RECORD-FILE. A --resume is refused as the real CLI
;;;; refuses an id it has no transcript for: this stand-in keeps none (#1578).
;;;;
;;;; An `initialize' control request, whose answer lists the models, records "initialize" and is
;;;; answered in the shape measured on 2.1.349 and 2.1.358 (#1546), with the account it names.
;;;;
;;;; `auth status --json' answers loggedIn true in every other mode, and appends
;;;; "auth-status ANTHROPIC_API_KEY=<value or none>" to RECORD-FILE.

(defvar *mode* (third sb-ext:*posix-argv*))
(defvar *record* (fourth sb-ext:*posix-argv*))
(defvar *cli-arguments* (nthcdr 4 sb-ext:*posix-argv*))

(defun record (control &rest arguments)
  (with-open-file (s *record* :direction :output :if-exists :append :if-does-not-exist :create
                              :external-format :utf-8)
    (format s "~?~%" control arguments)))

(defun hang ()
  "Record this process's id, then wait without writing or exiting, as a CLI that hangs does."
  (record "pid ~D" (sb-unix:unix-getpid))
  (sleep 3600)
  (sb-ext:exit :code 0))

(when (equal *cli-arguments* '("--version")) (record "version"))
(when (and (equal *cli-arguments* '("--version")) (equal *mode* "version-hang")) (hang))
(when (and (equal *cli-arguments* '("auth" "status" "--json")) (equal *mode* "status-hang")) (hang))

(when (equal *cli-arguments* '("auth" "status" "--json"))
  (record "auth-status ANTHROPIC_API_KEY=~A" (or (sb-ext:posix-getenv "ANTHROPIC_API_KEY") "none"))
  (write-line (cond ((equal *mode* "logged-out") "{\"loggedIn\": false, \"authMethod\": \"none\"}")
                    ((equal *mode* "status-junk") "Error: something went wrong")
                    ;; The value a Console sign-in reports was not measured; any value other
                    ;; than "claude.ai" is a sign-in that is not to a subscription.
                    ((equal *mode* "no-method") "{\"loggedIn\": true}")
                    ((equal *mode* "console") "{\"loggedIn\": true, \"authMethod\": \"console\"}")
                    (t "{\"loggedIn\": true, \"authMethod\": \"claude.ai\", \"email\": \"someone@example.invalid\"}")))
  (finish-output)
  (sb-ext:exit :code 0))

(when (equal *cli-arguments* '("--version"))
  (if (equal *mode* "no-version")
      (sb-ext:exit :code 1 :abort t)
      (progn (write-line "2.1.349 (Claude Code)") (finish-output) (sb-ext:exit :code 0))))

(let ((*standard-output* *error-output*))
  (load (second sb-ext:*posix-argv*))
  (funcall (intern "QUICKLOAD" "QL") :com.inuoe.jzon :silent t))

(defun obj (&rest keys-and-values)
  (let ((h (make-hash-table :test 'equal)))
    (loop for (k v) on keys-and-values by #'cddr do (setf (gethash k h) v))
    h))

(defun send (object)
  (write-line (funcall (intern "STRINGIFY" "COM.INUOE.JZON") object))
  (finish-output))

(defun parse (line) (funcall (intern "PARSE" "COM.INUOE.JZON") line))

(record "args")
(dolist (argument *cli-arguments*) (record "arg ~A" argument))
;; Unix only, and read only on Unix: on Windows SB-SYS has no ENABLE-INTERRUPT, and a symbol
;; the reader cannot find stops the script whatever the mode (#1578).
#-win32
(when (equal *mode* "stubborn")
  (sb-sys:enable-interrupt sb-unix:sigterm :ignore)
  (record "pid ~D" (sb-unix:unix-getpid)))
(when (member "--resume" *cli-arguments* :test #'equal)
  (record "resume-refused")
  (format *error-output* "No conversation found with session ID~%")
  (sb-ext:exit :code 1 :abort t))
(record "env ANTHROPIC_API_KEY=~A" (or (sb-ext:posix-getenv "ANTHROPIC_API_KEY") "none"))
(record "env ANTHROPIC_BASE_URL=~A" (or (sb-ext:posix-getenv "ANTHROPIC_BASE_URL") "none"))
(record "env PRAXEON_AB_TEST=~A" (or (sb-ext:posix-getenv "PRAXEON_AB_TEST") "none"))

(defun usage ()
  (obj "claude-haiku-5-5" (obj "inputTokens" 4 "outputTokens" 63 "cacheReadInputTokens" 8659
                               "cacheCreationInputTokens" 145 "costUSD" 0.00014749d0)))

(defun result (n &rest more)
  (send (apply #'obj "type" "result" "subtype" "success" "is_error" nil "num_turns" 2
               "result_index" (1- n) "session_id" "sess-1"
               "model_usage_since_last_result" (usage) "total_cost_usd" (* n 0.00014749d0)
               more)))

(defun answer-initialize ()
  (record "initialize")
  (record "in ~A" (namestring (truename "")))
  (when (equal *mode* "models-hang") (hang))
  (send (obj "type" "control_response"
             "response" (obj "subtype" "success" "request_id" "models"
                             "response"
                             (apply #'obj "account" (obj "email" "someone@example.invalid")
                                    (unless (equal *mode* "no-models")
                                      (list "models"
                                            (vector (obj "value" "default" "displayName" "Default (recommended)")
                                                    (obj "value" "opus" "displayName" "Opus 5.6"
                                                         "resolvedModel" "claude-opus-5-6")
                                                    (obj "value" "claude-opus-5-5")))))))))

(defvar *interrupts* 0)

(defun interrupt-p (line)
  "When LINE is an `interrupt' control request, record it, answer it, and return true."
  (when (search "\"interrupt\"" line)
    (record "interrupt")
    (incf *interrupts*)
    (let ((request (parse line)))
      (send (obj "type" "control_response"
                 "response" (obj "subtype" "success" "request_id" (gethash "request_id" request)
                                 "response" (obj "still_queued" (vector))))))
    t))

(defun exit-after (seconds)
  "End this process SECONDS from now, so a test whose turn is never stopped fails and does not hang."
  (sb-thread:make-thread (lambda () (sleep seconds) (record "gave up") (sb-ext:exit :code 1 :abort t))))

(defun long-turn (n)
  (exit-after 60)
  (send (obj "type" "stream_event"
             "event" (obj "type" "content_block_delta"
                          "delta" (obj "type" "text_delta" "text" "Drafting"))))
  (loop for line = (read-line *standard-input* nil)
        while line
        do (when (and (interrupt-p line)
                      (or (equal *mode* "long-turn") (> *interrupts* 1)))
             (send (obj "type" "user"
                        "message" (obj "role" "user"
                                       "content" (vector (obj "type" "text" "text" "[Request interrupted by user]")))))
             (result n "subtype" "error_during_execution" "is_error" t
                       "terminal_reason" "aborted_streaming")
             (return))))

(loop with n = 0
      for line = (read-line *standard-input* nil)
      while line
      if (search "\"initialize\"" line)
        do (answer-initialize)
      else unless (interrupt-p line)
      do (incf n)
         (let* ((message (parse line))
                (text (gethash "content" (gethash "message" message))))
           (record "turn ~D" n)
           (when (equal *mode* "logged-out")
             (result n "is_error" t "result" "Not logged in - Please run /login"
                     "terminal_reason" "api_error")
             (record "logged-out")
             (sb-ext:exit :code 1))
           (when (= n 1)
             (send (obj "type" "system" "subtype" "init" "session_id" "sess-1"
                        "apiKeySource" (if (member *mode* '("subscription" "slow-text" "fail-once")
                                                   :test #'equal)
                                         "none" "ANTHROPIC_API_KEY")
                        "model" "claude-haiku-5-5" "tools" (vector))))
           (cond
             ((equal *mode* "subscription")
              ;; The real CLI would now call the API on the user's subscription.
              (record "would-call-api")
              (result n "result" "on the subscription"))
             ((equal *mode* "fail-once")
              (if (member "failed-once" (with-open-file (r *record* :external-format :utf-8)
                                          (loop for l = (read-line r nil) while l collect l))
                          :test #'equal)
                  (result n "result" (format nil "answer ~D: ~A" n text))
                  (progn (record "failed-once")
                         (result n "is_error" t "api_error_status" 500 "api_error_type" "api_error"
                                 "result" "Internal server error"))))
             ((equal *mode* "slow-text")
              (send (obj "type" "stream_event"
                         "event" (obj "type" "content_block_delta"
                                      "delta" (obj "type" "text_delta" "text" "Drafting"))))
              (sleep 2)
              (result n "result" (format nil "slow answer ~D: ~A" n text)))
             ((equal *mode* "exit") (record "exiting") (sb-ext:exit :code 1 :abort t))
             ((equal *mode* "hang") (sleep 60) (sb-ext:exit :code 1 :abort t))
             ((and (member *mode* '("long-turn" "deaf-once") :test #'equal) (search "long" text))
              (long-turn n))
             ((member *mode* '("long-turn" "deaf-once") :test #'equal)
              (result n "result" (format nil "answer ~D: ~A" n text)))
             ((equal *mode* "stubborn") (sleep 3600))
             ((equal *mode* "auth")
              (result n "is_error" t "api_error_status" 401 "api_error_type" "authentication_error"
                      "result" "Invalid API key"))
             ((equal *mode* "refused-model")
              (result n "is_error" t "api_error_status" 404 "api_error_type" "not_found_error"
                      "result" "There's an issue with the selected model."))
             ((equal *mode* "limit")
              (send (obj "type" "rate_limit_event"
                         "rate_limit_info" (obj "status" "rejected" "resetsAt" 1800000000
                                                "rateLimitType" "five_hour")))
              (result n "is_error" t "api_error_status" 429 "api_error_type" "rate_limit_error"
                      "result" "limit reached"))
             ((equal *mode* "max-turns")
              (result n "subtype" "error_max_turns" "is_error" t))
             (t
              (send (obj "type" "stream_event"
                         "event" (obj "type" "content_block_delta"
                                      "delta" (obj "type" "text_delta" "text" "ans"))))
              (send (obj "type" "assistant"
                         "message" (obj "content" (vector (obj "type" "tool_use" "id" "toolu_1"
                                                               "name" "mcp__app__lookup"
                                                               "input" (obj "q" "x"))))))
              (send (obj "type" "user"
                         "message" (obj "content" (vector (obj "type" "tool_result"
                                                               "tool_use_id" "toolu_1"
                                                               "content" (vector (obj "type" "text" "text" "found")))))))
              (send (obj "type" "assistant"
                         "message" (obj "content" (vector (obj "type" "text"
                                                               "text" (format nil "answer ~D: ~A" n text))))))
              (if (equal *mode* "schema")
                  (result n "result" "" "structured_output" (obj "answer" 42))
                  (result n "result" (format nil "answer ~D: ~A" n text)))))))
(record "eof")
(when (equal *mode* "stubborn") (sleep 3600))
(sb-ext:exit :code 0)
