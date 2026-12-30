;;;; fake-codex.lisp --- a stand-in for `codex', for praxeon/agent-backend's tests (#1546)
;;;;
;;;;   sbcl --script fake-codex.lisp QUICKLISP-SETUP MODE RECORD-FILE CLI-ARGUMENT...
;;;;
;;;; It is never loaded into the test image. It answers --version and `login status', and
;;;; `app-server' speaks JSON-RPC on stdin and stdout, one message per line, in the shapes measured
;;;; on codex-cli 0.179.0 (#1534 comment 7858775182, #1546 comments 7950902058 and 7950975563).
;;;; It appends to RECORD-FILE "args" with each argument on its own line prefixed "arg ", its
;;;; process id as "pid N", "env" lines for the variables that matter to the tests, "call METHOD"
;;;; for each request, "thread PARAMS" with thread/start's params as JSON, "turn N TEXT" for each
;;;; turn, "listed NAME STATUS" for each server mcpServerStatus/list reports, and "eof" when stdin
;;;; ends.
;;;;
;;;; Its pretend user configuration names two MCP servers, "user-one" and "user-two", and sets a
;;;; custom model provider as the default, so a thread started without modelProvider reports
;;;; "custom". mcpServerStatus/list reports those two servers, and the servers the thread's config
;;;; adds, as "connected" unless the config turns them off.
;;;;
;;;; MODE is one of:
;;;;   ok             every turn succeeds: a text delta, an MCP tool call and its result, token
;;;;                  usage, a rate-limit update, and the answer "answer N: TEXT"
;;;;   logged-out     account/read gives a null account; `login status' exits 1
;;;;   api-key        account/read gives an account of type "apiKey"; `login status' says so
;;;;   hidden-server  mcpServerStatus/list also reports "user-hidden", which config/read does not
;;;;                  name, as connected: a server from a source the backend does not know about
;;;;   late-server    during a turn, a startup notification from "user-hidden"
;;;;   command        during a turn, a commandExecution item starts
;;;;   foreign-command  during a turn, a commandExecution item starts on another thread, as a
;;;;                  sub-agent's would
;;;;   web-search     during a turn, a webSearch item starts
;;;;   early-complete the turn fails with a 401 in a turn/completed sent before turn/start's answer
;;;;   null-error     turn/start is answered with an error whose id is null
;;;;   mid-silent     turn/start is answered, and then nothing more is written
;;;;   late-usage     no token usage during a turn; after its turn/completed, a usage update for
;;;;                  that turn with 5555 input tokens
;;;;   provider       thread/start reports the model provider "custom" whatever it was asked
;;;;   environment-ignored     thread/start reports a local environment although it was given none
;;;;   environment-unreported  thread/start reports null for the thread's environments
;;;;   environment-absent, environment-string, environment-object
;;;;                  thread/start's thread has no environments, or gives "" or {} for them
;;;;   own-failed     mcpServerStatus/list reports the server "app", from the thread's config, as failed
;;;;   own-starting   mcpServerStatus/list reports "app" as "notStarted", then with a null status,
;;;;                  then as "starting", and from the fourth answer on as "connected"
;;;;   own-stuck      mcpServerStatus/list reports "app" as "starting" every time
;;;;   hidden-starting  as hidden-server, but "user-hidden" is "starting"
;;;;   hidden-brief   as own-starting, and "user-hidden" is "starting" in the first answer and
;;;;                  "disabled" after it
;;;;   hidden-late    as own-starting, and "user-hidden" is "notStarted" in the first answer, null in
;;;;                  the second and "disabled" after them
;;;;   own-missing    mcpServerStatus/list does not report the server "app"
;;;;   cursor-loop    mcpServerStatus/list always gives the same next cursor
;;;;   auth           the turn fails with codexErrorInfo {httpConnectionFailed: {httpStatusCode: 401}}
;;;;   limit          a rate-limit update with rateLimitReachedType, then the turn fails with
;;;;                  usageLimitExceeded
;;;;   failed         the turn fails with codexErrorInfo "serverOverloaded"
;;;;   refused-model  the turn fails with codexErrorInfo "modelNotFound"
;;;;   model-pages    model/list gives its models in two pages, and then the second page again
;;;;   no-models      model/list answers without data
;;;;   schema         the answer is the JSON text {"answer": 42}
;;;;   ask            before answering, sends an approval request, and records the reply
;;;;   hang           a turn starts and then nothing is written until turn/interrupt, which ends
;;;;                  it as "interrupted"
;;;;   deaf           as hang, but turn/interrupt is ignored
;;;;   interrupt-null-error  as hang, but turn/interrupt is answered with an error whose id is
;;;;                  null before the turn ends as "interrupted"
;;;;   exit           exits with status 1 when a turn starts
;;;;   silent         reads requests and answers none
;;;;   no-version     --version exits with status 1
;;;;   version-hang   --version records "pid N" and then never exits

(defvar *mode* (third sb-ext:*posix-argv*))
(defvar *record* (fourth sb-ext:*posix-argv*))
(defvar *cli-arguments* (nthcdr 4 sb-ext:*posix-argv*))

(defun record (control &rest arguments)
  (with-open-file (s *record* :direction :output :if-exists :append :if-does-not-exist :create
                              :external-format :utf-8)
    (format s "~?~%" control arguments)))

(when (equal *cli-arguments* '("--version"))
  (record "version")
  (cond ((equal *mode* "version-hang")
         #-win32 (record "pid ~D" (sb-unix:unix-getpid))
         (sleep 3600) (sb-ext:exit :code 0))
        ((equal *mode* "no-version") (sb-ext:exit :code 1 :abort t))
        (t (write-line "codex-cli 0.179.0") (finish-output) (sb-ext:exit :code 0))))

(when (equal *cli-arguments* '("login" "status"))
  (record "login-status OPENAI_API_KEY=~A" (or (sb-ext:posix-getenv "OPENAI_API_KEY") "none"))
  ;; The real CLI prints its answer on stderr and nothing on stdout (measured on 0.179.0 on macOS
  ;; and Windows, #1546).
  (flet ((say (line code) (write-line line *error-output*) (finish-output *error-output*)
           (sb-ext:exit :code code)))
    (cond ((equal *mode* "logged-out") (say "Not logged in" 1))
          ((equal *mode* "api-key") (say "Logged in using an API key - sk-***" 0))
          (t (say "Logged in using ChatGPT" 0)))))

(let ((*standard-output* *error-output*))
  (load (second sb-ext:*posix-argv*))
  (funcall (intern "QUICKLOAD" "QL") :com.inuoe.jzon :silent t))

(defun obj (&rest keys-and-values)
  (let ((h (make-hash-table :test 'equal)))
    (loop for (k v) on keys-and-values by #'cddr do (setf (gethash k h) v))
    h))

(defun stringify (object) (funcall (intern "STRINGIFY" "COM.INUOE.JZON") object))

(defun send (object)
  (write-line (stringify object))
  (finish-output))

(defun notify (method params) (send (obj "jsonrpc" "2.0" "method" method "params" params)))
(defun answer (id result) (send (obj "jsonrpc" "2.0" "id" id "result" result)))

(defun parse (line) (funcall (intern "PARSE" "COM.INUOE.JZON") line))

(defun get* (object &rest path)
  (loop for key in path do (setf object (and (hash-table-p object) (gethash key object))))
  object)

(record "args")
(dolist (argument *cli-arguments*) (record "arg ~A" argument))
;; Read only on Unix, where the tests that use it run.
#-win32 (record "pid ~D" (sb-unix:unix-getpid))
(record "env OPENAI_API_KEY=~A" (or (sb-ext:posix-getenv "OPENAI_API_KEY") "none"))
(record "env CODEX_API_KEY=~A" (or (sb-ext:posix-getenv "CODEX_API_KEY") "none"))
(record "env PRAXEON_AB_TEST=~A" (or (sb-ext:posix-getenv "PRAXEON_AB_TEST") "none"))
(record "env openai_api_key=~A" (or (sb-ext:posix-getenv "openai_api_key") "none"))

(defvar *disabled* '() "The server names the thread's config turned off.")
(defvar *added* '() "The server names the thread's config added and left on.")
(defvar *experimental* nil "Whether `initialize' declared experimentalApi.")
(defvar *turns* 0)
(defvar *status-answers* 0 "How many times mcpServerStatus/list was asked.")
(defvar *thread* "thr-1")

(defun turn-items (n text)
  (vector (obj "type" "userMessage" "id" (format nil "u~D" n))
          (obj "type" "agentMessage" "id" (format nil "a~D" n) "text" text)))

(defun complete (n status &key text error)
  (notify "turn/completed"
          (obj "threadId" *thread*
               "turn" (apply #'obj "id" (format nil "turn-~D" n) "status" status
                             "items" (if text (turn-items n text) (vector))
                             (and error (list "error" error))))))

(defun wait-for-interrupt (n honour &key null-error)
  "Read until turn/interrupt; with HONOUR, end the turn as interrupted. With NULL-ERROR, the
interrupt is answered with an error whose id is null."
  (loop for line = (read-line *standard-input* nil)
        while line
        do (let ((m (parse line)))
             (record "call ~A" (get* m "method"))
             (when (equal (get* m "method") "turn/interrupt")
               (if null-error
                   (send (obj "jsonrpc" "2.0" "id" nil "error" (obj "code" -32700 "message" "parse error")))
                   (answer (get* m "id") (obj)))
               (when honour (complete n "interrupted") (return))))
        finally (record "eof") (sb-ext:exit :code 0)))

(defun run-turn (id params)
  (let* ((n (incf *turns*))
         (text (get* (aref (get* params "input") 0) "text"))
         (answer-text (if (equal *mode* "schema") "{\"answer\": 42}" (format nil "answer ~D: ~A" n text))))
    (record "turn ~D ~A" n text)
    (when (get* params "outputSchema") (record "output-schema ~A" (stringify (get* params "outputSchema"))))
    (when (equal *mode* "exit") (record "exiting") (sb-ext:exit :code 1 :abort t))
    (when (equal *mode* "null-error")
      (send (obj "jsonrpc" "2.0" "id" nil "error" (obj "code" -32700 "message" "parse error")))
      (return-from run-turn))
    (when (equal *mode* "early-complete")
      (complete n "failed" :error (obj "message" "401 Unauthorized" "codexErrorInfo" "unauthorized")))
    (when (equal *mode* "answer-no-id")
      ;; turn/started gives the id, then turn/start's answer has none.
      (notify "turn/started" (obj "threadId" *thread* "turn" (obj "id" (format nil "turn-~D" n))))
      (answer id (obj "turn" (obj "status" "inProgress" "items" (vector))))
      (wait-for-interrupt n t))
    (when (equal *mode* "started-first")
      ;; turn/started before turn/start's answer, with time for a cancel to come in between.
      (notify "turn/started" (obj "threadId" *thread* "turn" (obj "id" (format nil "turn-~D" n))))
      (sleep 1.5)
      (loop while (listen *standard-input*)
            do (record "before the answer ~A" (get* (parse (read-line *standard-input*)) "method"))))
    (answer id (obj "turn" (obj "id" (format nil "turn-~D" n) "status" "inProgress" "items" (vector))))
    (notify "turn/started" (obj "threadId" *thread* "turn" (obj "id" (format nil "turn-~D" n))))
    (cond
      ((equal *mode* "early-complete"))
      ((equal *mode* "mid-silent")
       (loop for line = (read-line *standard-input* nil) while line
             do (record "call ~A" (get* (parse line) "method"))
             finally (record "eof") (sb-ext:exit :code 0)))
      ((equal *mode* "late-usage")
       (complete n "completed" :text answer-text)
       (notify "thread/tokenUsage/updated"
               (obj "threadId" *thread* "turnId" (format nil "turn-~D" n)
                    "tokenUsage" (obj "last" (obj "inputTokens" 5555 "cachedInputTokens" 0 "cacheWriteInputTokens" 0
                                                  "outputTokens" 1 "reasoningOutputTokens" 0 "totalTokens" 5556)))))
      ((member *mode* '("foreign-command" "web-search") :test #'equal)
       (notify "item/started" (obj "threadId" (if (equal *mode* "web-search") *thread* "thr-sub")
                                   "turnId" (if (equal *mode* "web-search") (format nil "turn-~D" n) "t-sub")
                                   "item" (if (equal *mode* "web-search")
                                              (obj "type" "webSearch" "id" "w1" "query" "x")
                                              (obj "type" "commandExecution" "id" "c1" "command" "ls"
                                                   "status" "inProgress"))))
       (complete n "completed" :text answer-text))
      ((equal *mode* "hang") (wait-for-interrupt n t))
      ((equal *mode* "deaf") (wait-for-interrupt n nil))
      ((equal *mode* "interrupt-null-error") (wait-for-interrupt n t :null-error t))
      ((equal *mode* "started-first") (wait-for-interrupt n t))
      ((equal *mode* "late-server")
       (notify "mcpServer/startupStatus/updated" (obj "name" "user-hidden" "status" "starting"))
       (complete n "completed" :text answer-text))
      ((equal *mode* "command")
       (notify "item/started" (obj "threadId" *thread* "turnId" (format nil "turn-~D" n)
                                   "item" (obj "type" "commandExecution" "id" "c1" "command" "ls"
                                               "status" "inProgress")))
       (complete n "completed" :text answer-text))
      ((equal *mode* "auth")
       (notify "error" (obj "threadId" *thread* "turnId" (format nil "turn-~D" n) "willRetry" t
                            "error" (obj "message" "unauthorized")))
       (complete n "failed" :error (obj "message" "401 Unauthorized"
                                        "codexErrorInfo" (obj "httpConnectionFailed" (obj "httpStatusCode" 401)))))
      ((equal *mode* "limit")
       (notify "account/rateLimits/updated"
               (obj "rateLimits" (obj "primary" (obj "usedPercent" 100 "windowDurationMins" 300 "resetsAt" 1800000000)
                                      "secondary" (obj "usedPercent" 40 "windowDurationMins" 10080 "resetsAt" 1800500000)
                                      "rateLimitReachedType" "rate_limit_reached")))
       (complete n "failed" :error (obj "message" "limit" "codexErrorInfo" "usageLimitExceeded")))
      ((equal *mode* "refused-model")
       (complete n "failed" :error (obj "message" "no such model" "codexErrorInfo" "modelNotFound")))
      ((equal *mode* "failed")
       (complete n "failed" :error (obj "message" "overloaded" "codexErrorInfo" "serverOverloaded")))
      (t
       (when (equal *mode* "ask")
         (send (obj "jsonrpc" "2.0" "id" 900 "method" "item/commandExecution/requestApproval"
                    "params" (obj "threadId" *thread* "turnId" (format nil "turn-~D" n))))
         (let ((reply (parse (read-line *standard-input*))))
           (record "approval-reply ~A" (if (get* reply "error") "error" "result"))))
       (notify "item/agentMessage/delta" (obj "threadId" *thread* "turnId" (format nil "turn-~D" n)
                                              "itemId" "a1" "delta" "ans"))
       ;; A notification for another thread, such as a sub-agent's, is not this session's.
       (notify "item/agentMessage/delta" (obj "threadId" "thr-other" "turnId" "t-x" "itemId" "x" "delta" "OTHER"))
       (notify "item/started" (obj "threadId" *thread* "turnId" (format nil "turn-~D" n)
                                   "item" (obj "type" "mcpToolCall" "id" "m1" "server" "app" "tool" "lookup"
                                               "arguments" (obj "q" "x") "status" "inProgress")))
       (notify "item/completed" (obj "threadId" *thread* "turnId" (format nil "turn-~D" n) "completedAtMs" 1
                                     "item" (obj "type" "mcpToolCall" "id" "m1" "server" "app" "tool" "lookup"
                                                 "arguments" (obj "q" "x") "status" "completed"
                                                 "result" (obj "content" (vector (obj "type" "text" "text" "found"))))))
       (notify "item/completed" (obj "threadId" *thread* "turnId" (format nil "turn-~D" n) "completedAtMs" 2
                                     "item" (obj "type" "agentMessage" "id" "a1" "text" answer-text)))
       (notify "thread/tokenUsage/updated"
               (obj "threadId" *thread* "turnId" (format nil "turn-~D" n)
                    "tokenUsage" (obj "last" (obj "inputTokens" 120 "cachedInputTokens" 80 "cacheWriteInputTokens" 0
                                                  "outputTokens" 7 "reasoningOutputTokens" 0 "totalTokens" 127)
                                      "total" (obj "inputTokens" 999 "cachedInputTokens" 0 "outputTokens" 99
                                                   "reasoningOutputTokens" 0 "totalTokens" 1098))))
       (notify "account/rateLimits/updated"
               (obj "rateLimits" (obj "primary" (obj "usedPercent" 3 "windowDurationMins" 300 "resetsAt" 1800000000)
                                      "rateLimitReachedType" nil)))
       (complete n "completed" :text answer-text)))))

(defun configured-servers ()
  (let ((h (make-hash-table :test 'equal)))
    (setf (gethash "user-one" h) (obj "command" "user-one-command" "env" (obj "SECRET" "do-not-read")))
    (setf (gethash "user-two" h) (obj "command" "user-two-command"))
    h))

(defun runtime-status (name)
  (cond ((member name *disabled* :test #'equal) "disabled")
        ((and (equal *mode* "own-failed") (equal name "app")) "failed")
        ((and (equal *mode* "own-stuck") (equal name "app")) "starting")
        ((and (member *mode* '("own-starting" "hidden-brief" "hidden-late") :test #'equal)
              (equal name "app"))
         (case *status-answers* (1 "notStarted") (2 'null) (3 "starting") (t "connected")))
        ((and (equal *mode* "hidden-starting") (equal name "user-hidden")) "starting")
        ((and (equal *mode* "hidden-brief") (equal name "user-hidden"))
         (if (eql *status-answers* 1) "starting" "disabled"))
        ((and (equal *mode* "hidden-late") (equal name "user-hidden"))
         (case *status-answers* (1 "notStarted") (2 'null) (t "disabled")))
        (t "connected")))

(defun thread-environments (params)
  "The environments thread/start reports: none when PARAMS gives an empty list, the local one when
it gives no list, as 0.179.0 does (#1617), unless the mode says otherwise."
  (let ((given (get* params "environments")))
    (cond ((equal *mode* "environment-unreported") 'null)
          ((equal *mode* "environment-string") "")
          ((equal *mode* "environment-object") (obj))
          ((and (vectorp given) (zerop (length given)) (not (equal *mode* "environment-ignored")))
           (vector))
          (t (vector (obj "environmentId" "local" "cwd" "/nowhere" "runtimeWorkspaceRoots" (vector)))))))

(loop for line = (read-line *standard-input* nil)
      while line
      do (let* ((m (parse line))
                (method (get* m "method"))
                (id (get* m "id"))
                (params (get* m "params")))
           (when method (record "call ~A" method))
           (unless (equal *mode* "silent")
             (cond
               ((equal method "initialize")
                (setf *experimental* (eq t (get* params "capabilities" "experimentalApi")))
                (answer id (obj "userAgent" "codex/0.179.0" "codexHome" "/nowhere" "platformOs" "test")))
               ((equal method "account/read")
                (answer id (obj "requiresOpenaiAuth" t
                                "account" (cond ((equal *mode* "logged-out") nil)
                                                ((equal *mode* "api-key") (obj "type" "apiKey"))
                                                (t (obj "type" "chatgpt" "email" "someone@example.invalid"
                                                        "planType" "plus"))))))
               ((equal method "config/read")
                (record "config-cwd ~A" (get* params "cwd"))
                (answer id (obj "config" (obj "model" "a-model-the-plan-refuses"
                                              "mcp_servers" (configured-servers))
                                "origins" (obj))))
               ((equal method "model/list")
                (let ((first (vector (obj "model" "other-model" "displayName" "Other Model" "isDefault" nil)
                                     (obj "model" "hidden-model" "displayName" "Hidden" "hidden" t)))
                      (second (vector (obj "model" "default-model" "isDefault" t))))
                  (answer id (cond ((equal *mode* "no-models") (obj))
                                   ((not (equal *mode* "model-pages"))
                                    (obj "data" (concatenate 'vector first second)))
                                   ((get* params "cursor") (obj "data" second "nextCursor" "page-2"))
                                   (t (obj "data" first "nextCursor" "page-2"))))))
               ;; As 0.179.0 does (#1617).
               ((and (equal method "thread/start") (nth-value 1 (gethash "environments" params))
                     (not *experimental*))
                (send (obj "jsonrpc" "2.0" "id" id
                           "error" (obj "code" -32600
                                        "message" "thread/start.environments requires experimentalApi capability"))))
               ((equal method "thread/start")
                (let ((servers (get* params "config" "mcp_servers")))
                  (record "thread ~A" (stringify params))
                  (when (hash-table-p servers)
                    ;; jzon reads JSON false as NIL, so a server turned off has "enabled" present
                    ;; and NIL.
                    (maphash (lambda (k v)
                               (if (and (hash-table-p v) (nth-value 1 (gethash "enabled" v))
                                        (null (gethash "enabled" v)))
                                   (push k *disabled*)
                                   (unless (gethash k (configured-servers)) (push k *added*))))
                             servers)))
                (answer id (obj "thread" (if (equal *mode* "environment-absent")
                                             (obj "id" *thread*)
                                             (obj "id" *thread*
                                                  "environments" (thread-environments params)))
                                "model" (or (get* params "model") "a-model-the-plan-refuses")
                                "modelProvider" (if (equal *mode* "provider")
                                                    "custom"
                                                    (or (get* params "modelProvider") "custom")))))
               ((equal method "mcpServerStatus/list")
                (incf *status-answers*)
                (let ((names (append '("user-one" "user-two") (reverse *added*)
                                     (and (member *mode* '("hidden-server" "hidden-starting" "hidden-brief" "hidden-late")
                                                  :test #'equal)
                                          '("user-hidden")))))
                  (when (equal *mode* "own-missing")
                    (setf names (remove "app" names :test #'equal)))
                  (dolist (name names)
                    (record "listed ~A ~A" name (runtime-status name)))
                  (answer id (obj "data" (coerce (loop for name in names
                                                       collect (obj "name" name
                                                                    "runtimeStatus" (runtime-status name)))
                                                 'vector)
                                  "nextCursor" (and (equal *mode* "cursor-loop") "c1")))))
               ((equal method "turn/start") (run-turn id params))
               ((equal method "turn/interrupt") (answer id (obj)))
               (id (send (obj "jsonrpc" "2.0" "id" id "error" (obj "code" -32601 "message" "unknown method"))))))))
(record "eof")
(sb-ext:exit :code 0)
