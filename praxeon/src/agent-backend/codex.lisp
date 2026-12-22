;;;; codex.lisp --- OpenAI's Codex CLI as an agent backend, over `codex app-server' (#1546)
;;;;
;;;; One session is one `codex app-server' process, speaking JSON-RPC over stdio, one message per
;;;; line, and one thread in it. SEND-TURN sends `turn/start' and reads the process's output on the
;;;; caller's thread until the turn's `turn/completed'. No thread is started. The process's stderr
;;;; is discarded. The messages and fields read here are the ones measured on codex-cli 0.179.0 and
;;;; listed by its `app-server generate-json-schema' (#1534 comment 7858775182).
;;;;
;;;; WHICH CREDENTIAL. The user's own Codex sign-in with a ChatGPT account, made in the CLI's own
;;;; `codex login'. This code never reads, copies or stores it. OpenAI allows app-server on a user's
;;;; own sign-in for local use, development and open-source apps, not for a commercial or hosted
;;;; service; an app of that kind uses a Sign in with ChatGPT plan token, which this backend does
;;;; not build yet (#1534 comments 7858739123 and 7858745300). Every OPENAI_* variable and
;;;; CODEX_API_KEY is removed from the process's environment, so a key set for something else is
;;;; not used, and a session starts only when `account/read' reports an account of type "chatgpt".
;;;; Only that type, and whether there is an account at all, is read: the answer also carries the
;;;; account's email, plan and user id, which are discarded and never logged.
;;;;
;;;; WHAT THE AGENT CAN USE. app-server has no switch like Claude Code's --strict-mcp-config or
;;;; --tools "", and the user's own configuration applies to it, so the backend turns things off
;;;; one by one and then checks:
;;;;   - every feature in +DISABLED-FEATURES+ is turned off with --disable. Turning off shell_tool
;;;;     and unified_exec is what removes the shell: in a live turn with them on, the model ran a
;;;;     command; with them off, it had none (#1546 comment 7950975563). Web search is turned off
;;;;     in the thread's configuration.
;;;;   - sub-agents are turned off with `agents.enabled = false' in the thread's configuration,
;;;;     and multi_agent_v2, which overrides that setting, with --disable. Turning off
;;;;     multi_agent alone left the collaboration tools, such as spawn_agent, in a live turn.
;;;;   - every MCP server the user's configuration names, read from `config/read' for the session's
;;;;     directory by name only, is turned off in the thread's configuration. A server's settings
;;;;     can hold credentials, so nothing else under that table is read or logged.
;;;;   - after `thread/start', `mcpServerStatus/list' must report every server the session did not
;;;;     ask for as "disabled". Otherwise the session ends with CODEX-MCP-SERVERS-NOT-OFF before
;;;;     any turn, so a server from a source this code does not know about is refused rather than
;;;;     let through. The condition gives a count, never the names.
;;;;   - during a turn, a startup notification from such a server, or an item that runs a command
;;;;     or changes a file, ends the session.
;;;; The thread runs with the sandbox read-only, approvals never asked for, and nothing kept on
;;;; disk (ephemeral). A request from app-server, such as an approval, is declined.
;;;;
;;;; THE MODEL. The user's configuration can name a model their plan refuses (measured, #1534), so
;;;; when the app gives no :MODEL the session passes the one `model/list' marks isDefault.

(cl:in-package #:praxeon/agent-backend/codex)

(defclass codex-backend (agent-backend)
  ((command :initarg :command :reader codex-command))
  (:documentation "The Codex CLI's app-server as an agent backend. Make one with MAKE-CODEX-BACKEND."))

(defun make-codex-backend (&key (command '("codex")) (name "codex"))
  "A backend that runs `codex app-server' on the user's own Codex sign-in (#1546).

COMMAND is the program and any leading arguments, found on PATH when the program has no
directory. The user signs in by running `codex login' with a ChatGPT account. OpenAI permits this
kind of sign-in for local use, development and open-source apps only; see this file's header."
  (unless (and (consp command) (every #'stringp command))
    (error "make-codex-backend: :command must be a list of strings, not ~S" command))
  (make-instance 'codex-backend :command command :name name))

(defparameter +disabled-features+
  '("apps" "plugins" "computer_use" "hooks" "shell_tool" "unified_exec" "code_mode_host"
    "image_generation" "browser_use" "browser_use_external" "view_image" "goals" "multi_agent"
    "multi_agent_v2" "tool_suggest" "sleep_tool" "skill_mcp_dependency_install")
  "The Codex features each session turns off with --disable: the ones that start MCP servers the
app did not ask for (apps, plugins, computer_use), run the user's hooks, or give the model a tool
of Codex's own, such as its shell (shell_tool, unified_exec) or sub-agents (multi_agent,
multi_agent_v2). Measured on codex-cli 0.179.0 (#1546 comment 7950975563).")

(defparameter *open-seconds* 30
  "How long OPEN-SESSION waits for each answer from app-server before it ends the process and
signals BACKEND-TURN-FAILED with reason :ERROR.")

(defparameter *close-seconds* 5
  "How long CLOSE-SESSION waits for app-server to exit once its stdin is closed, before it stops
the process.")

(define-condition codex-mcp-servers-not-off (backend-error)
  ((count :initarg :count :reader codex-mcp-servers-not-off-count))
  (:documentation "MCP servers the session did not ask for were not turned off, such as servers
from the user's own Codex configuration. COUNT is how many. The session is ended before any turn.
The servers' names are part of the user's configuration and are not given."))

(defparameter +removed-variables+ '("OPENAI_" "CODEX_API_KEY")
  "Variables of this process left out of app-server's environment, by prefix: an API key or a
base URL that would make Codex use something other than the user's sign-in. CODEX_HOME is kept,
because the sign-in lives there.")

(defun %child-environment ()
  (remove-if (lambda (entry)
               (some (lambda (prefix) (uiop:string-prefix-p prefix entry)) +removed-variables+))
             (sb-ext:posix-environ)))

;;; --- status ---------------------------------------------------------------------------------

(defmethod backend-status ((backend codex-backend))
  "Run COMMAND --version, then COMMAND login status. Neither calls a model. :NOT-INSTALLED when the
program cannot be started; :LOGGED-OUT when `login status' exits 1, or reports a sign-in other
than ChatGPT; :READY when it reports a ChatGPT sign-in; :UNKNOWN otherwise. What `login status'
prints, on stdout and stderr, is read for the word ChatGPT only and then discarded."
  (let ((command (codex-command backend))
        (environment (%child-environment)))
    (multiple-value-bind (output code)
        (handler-case (%run-briefly (append command '("--version")) :environment environment)
          (%cannot-start ()
            (return-from backend-status
              (make-status :not-installed :note "The Codex CLI was not found."))))
      (cond
        ((eq code :timeout)
         (make-status :unknown :note "The Codex CLI did not answer in time."))
        ((not (eql code 0))
         (make-status :unknown :note "The Codex CLI did not report its version."))
        (t
         (let ((version (car (last (uiop:split-string
                                    (string-trim '(#\Space #\Newline #\Return) output)
                                    :separator '(#\Space))))))
           (multiple-value-bind (answer login-code)
               ;; It prints its answer on stderr, with nothing on stdout (measured on 0.179.0 on
               ;; macOS and Windows, #1546).
               (handler-case (%run-briefly (append command '("login" "status"))
                                           :environment environment :with-stderr t)
                 (%cannot-start () (values nil :timeout)))
             (cond ((and (eql login-code 0) (search "ChatGPT" answer))
                    (make-status :ready :version version))
                   ((eql login-code 0)
                    (make-status :logged-out :version version
                                 :note "Codex is not signed in with a ChatGPT account. Run codex login and choose Sign in with ChatGPT."))
                   ((eql login-code 1)
                    (make-status :logged-out :version version
                                 :note "Not signed in to Codex. Run codex login."))
                   (t (make-status :unknown :version version
                                   :note "The Codex CLI did not say whether it is signed in."))))))))))

;;; --- the session and its messages -------------------------------------------------------------

(defclass codex-session ()
  ((backend :initarg :backend :reader %session-backend)
   (process :initarg :process :reader %session-process)
   (directory :initarg :directory :reader %session-directory)
   (made-directory :initarg :made-directory :reader %session-made-directory)
   (own-servers :initarg :own-servers :initform '() :accessor %session-own-servers)
   (json-schema :initarg :json-schema :initform nil :reader %session-json-schema)
   (thread-id :initform nil :accessor %session-thread-id)
   (turn-id :initform nil :accessor %session-turn-id)
   (in-turn :initform nil :accessor %session-in-turn)
   (next-id :initform 0 :accessor %session-next-id)
   (lock :initform (sb-thread:make-mutex :name "codex session") :reader %session-lock)
   (write-lock :initform (sb-thread:make-mutex :name "codex session writes") :reader %session-write-lock)
   (cancelled :initform nil :accessor %session-cancelled)
   (closed :initform nil :accessor %session-closed)
   (inbox :initform '() :accessor %session-inbox)
   (inbox-lock :initform (sb-thread:make-mutex :name "codex session messages") :reader %session-inbox-lock)
   (inbox-ready :initform (sb-thread:make-waitqueue :name "codex session messages")
                :reader %session-inbox-ready))
  (:documentation "A session with Codex: one running `codex app-server' process and one thread.
A thread of its own reads app-server's output into the session's inbox."))

(defmethod initialize-instance :after ((session codex-session) &key)
  ;; app-server's output is read on a thread of its own, and a reader waits on the inbox with a
  ;; timeout. On Windows SBCL cannot interrupt a read from a pipe, so a deadline around READ-LINE
  ;; never fires there and a silent app-server would hold the caller for good.
  (let ((out (sb-ext:process-output (%session-process session))))
    ;; THREAD-LIFETIME: independent. It lasts as long as the process, ending when the output
    ;; ends, which stopping the process causes, and it reads no caller's context.
    (sb-thread:make-thread (lambda ()
                             (aion/dynamic:unblock-interrupts)
                             (%read-into-inbox session out))
                           :name "praxeon codex app-server reader")))

(defun %deliver (session item)
  (sb-thread:with-mutex ((%session-inbox-lock session))
    (setf (%session-inbox session) (append (%session-inbox session) (list item)))
    (sb-thread:condition-broadcast (%session-inbox-ready session))))

(defun %read-into-inbox (session out)
  "Put each JSON object app-server writes into SESSION's inbox, then :EOF when its output ends or
cannot be read. A line that is not a JSON object is skipped."
  (unwind-protect
       (loop
         (let ((line (handler-case (read-line out nil) (error () nil))))
           (unless line (return))
           (let ((message (handler-case (jzon:parse line) (error () nil))))
             (when (hash-table-p message) (%deliver session message)))))
    (%deliver session :eof)))

(defmethod session-id ((session codex-session))
  (%session-thread-id session))

(defun %name (session) (backend-name (%session-backend session)))

(defun %send (session object)
  "Write OBJECT as one line to app-server. Safe from any thread."
  (sb-thread:with-mutex ((%session-write-lock session))
    (let ((in (sb-ext:process-input (%session-process session))))
      (write-line (jzon:stringify object) in)
      (finish-output in))))

(defun %new-id (session)
  (sb-thread:with-mutex ((%session-write-lock session))
    (incf (%session-next-id session))))

(defun %end-session (session)
  "Stop SESSION's process and mark the session closed. Returns within twice *KILL-SECONDS*."
  (setf (%session-closed session) t)
  (let ((process (%session-process session)))
    (if (%stop-process process)
        (ignore-errors (sb-ext:process-close process))
        (log:warn "praxeon/agent-backend: app-server did not exit when killed"
                  :backend (%name session) :pid (sb-ext:process-pid process)))
    (when (%session-made-directory session)
      (ignore-errors (uiop:delete-directory-tree (%session-directory session) :validate t
                                                                              :if-does-not-exist :ignore)))))

(defun %fail (session reason detail &optional (type 'backend-turn-failed) &rest more)
  "Signal TYPE, BACKEND-TURN-FAILED with REASON unless another condition is named, for SESSION."
  (apply #'error type :backend (%name session) :detail detail
         (if (eq type 'backend-turn-failed) (list* :reason reason more) more)))

(defun %read-message (session seconds)
  "The next message from app-server as parsed JSON, :EOF when its output has ended, or :TIMEOUT
when SECONDS, unless NIL, pass first."
  (let ((deadline (and seconds (+ (get-internal-real-time)
                                  (* seconds internal-time-units-per-second)))))
    (sb-thread:with-mutex ((%session-inbox-lock session))
      (loop
        (let ((inbox (%session-inbox session)))
          (when inbox
            ;; :EOF stays in the inbox, so every later read also sees that the output ended.
            (return (if (eq (first inbox) :eof)
                        :eof
                        (progn (setf (%session-inbox session) (rest inbox)) (first inbox))))))
        (if deadline
            (let ((left (/ (- deadline (get-internal-real-time)) internal-time-units-per-second)))
              (when (<= left 0) (return :timeout))
              (sb-thread:condition-wait (%session-inbox-ready session) (%session-inbox-lock session)
                                        :timeout left))
            (sb-thread:condition-wait (%session-inbox-ready session) (%session-inbox-lock session)))))))

(defun %decline (session request)
  "Answer REQUEST, a request app-server sent, with an error: the session asks for nothing to be
approved, so anything app-server asks is declined."
  (log:warn "praxeon/agent-backend: declined a request from app-server"
            :backend (%name session) :method (%get request "method"))
  (%send session (%object "jsonrpc" "2.0" "id" (%get request "id")
                          "error" (%object "code" -32601
                                           "message" "praxeon declines requests from app-server"))))

(defun %pump (session handler &key seconds)
  "Read app-server's messages until HANDLER returns true for one, and return that value. Requests
from app-server are declined, and every other message goes to HANDLER. The output ending is
BACKEND-TURN-FAILED with reason :EXITED, or :CANCELLED after a cancel; no message within SECONDS
is reason :ERROR. Either way the session is ended first."
  (loop
    (let ((message (%read-message session seconds)))
      (case message
        (:eof (let ((cancelled (%session-cancelled session)))
                (%end-session session)
                (if cancelled
                    (%fail session :cancelled "the turn was cancelled")
                    (%fail session :exited "codex app-server exited"))))
        (:timeout (%end-session session)
                  (%fail session :error (format nil "codex app-server did not answer within ~A seconds" seconds)))
        (t (if (and (%get message "method") (nth-value 1 (gethash "id" message)))
               (%decline session message)
               (let ((value (funcall handler message)))
                 (when value (return value)))))))))

(defun %request (session method params &key (on-notification (constantly nil)) seconds)
  "Send METHOD with PARAMS and return the result, reading messages until the answer comes. Other
messages go to ON-NOTIFICATION. An error answer is returned as the second value, with NIL."
  (let ((id (%new-id session)))
    (%send session (%object "jsonrpc" "2.0" "id" id "method" method "params" params))
    (let ((answer (%pump session
                         (lambda (message)
                           (if (and (equal (%get message "id") id) (null (%get message "method")))
                               message
                               (progn (funcall on-notification message) nil)))
                         :seconds seconds)))
      (multiple-value-bind (error has-error) (gethash "error" answer)
        (if (and has-error error)
            (values nil error)
            (values (%get answer "result") nil))))))

(defun %open-request (session method params)
  "%REQUEST during OPEN-SESSION: bounded by *OPEN-SECONDS*, and an error answer ends the session."
  (multiple-value-bind (result error)
      (%request session method params :seconds *open-seconds*)
    (when error
      (%end-session session)
      (%fail session :error (format nil "codex app-server refused ~A" method)))
    result))

;;; --- opening a session ----------------------------------------------------------------------

(defun %mcp-name-parts (tool)
  "TOOL, named mcp__SERVER__TOOL as the Claude backend names MCP tools, as (values SERVER TOOL),
or NIL when it is not named that way."
  (let ((prefix "mcp__"))
    (when (uiop:string-prefix-p prefix tool)
      (let ((split (search "__" tool :start2 (length prefix))))
        (when (and split (> split (length prefix)) (< (+ split 2) (length tool)))
          (values (subseq tool (length prefix) split) (subseq tool (+ split 2))))))))

(defun %own-server-config (servers allowed-tools)
  "The thread's mcp_servers entries for SERVERS, OPEN-SESSION's MCP-SERVERS, each limited to the
tools ALLOWED-TOOLS names for it, and the list of their names. A server none of ALLOWED-TOOLS
names gets no tools, as on the Claude backend, where a tool not named cannot be called."
  (let ((table (make-hash-table :test #'equal))
        (names '()))
    (dolist (server servers)
      (destructuring-bind (&key name command environment) server
        (unless (and (stringp name) (consp command) (every #'stringp command))
          (error "open-session: an MCP server needs :name, a string, and :command, a list of strings"))
        (push name names)
        (setf (gethash name table)
              (apply #'%object "command" (first command) "args" (coerce (rest command) 'vector)
                     "enabled_tools"
                     (coerce (loop for tool in allowed-tools
                                   for (server-name tool-name) = (multiple-value-list (%mcp-name-parts tool))
                                   when (equal server-name name) collect tool-name)
                             'vector)
                     (when environment
                       (list "env" (let ((env (make-hash-table :test #'equal)))
                                     (loop for (k . v) in environment
                                           do (setf (gethash k env) v))
                                     env)))))))
    (dolist (tool allowed-tools)
      (multiple-value-bind (server-name tool-name) (%mcp-name-parts tool)
        (declare (ignore tool-name))
        (unless (member server-name names :test #'equal)
          (error 'backend-option-unsupported
                 :option :allowed-tools
                 :detail (format nil "the codex backend takes MCP tools named mcp__SERVER__TOOL, for a server in :mcp-servers; ~S is not one" tool)))))
    (values table (nreverse names))))

(defun %configured-server-names (session)
  "The names under mcp_servers in the configuration app-server reads for the session's directory.
Nothing else from the configuration is kept."
  (let* ((answer (%open-request session "config/read"
                                (%object "cwd" (namestring (%session-directory session)))))
         (servers (%get answer "config" "mcp_servers"))
         (names '()))
    (when (hash-table-p servers)
      (maphash (lambda (name value) (declare (ignore value)) (push name names)) servers))
    names))

(defun %default-model (session)
  "The model `model/list' marks isDefault, or NIL."
  (let ((models (%get (%open-request session "model/list" (%object)) "data")))
    (when (vectorp models)
      (loop for model across models
            when (eq t (%get model "isDefault")) return (%get model "model")))))

(defun %servers-not-off (session)
  "How many MCP servers `mcpServerStatus/list' reports for the thread that the session did not
ask for and that are not \"disabled\"."
  (let ((count 0) (cursor nil))
    (loop
      (let ((answer (%open-request session "mcpServerStatus/list"
                                   (apply #'%object "threadId" (%session-thread-id session)
                                          "detail" "toolsAndAuthOnly"
                                          (and cursor (list "cursor" cursor))))))
        (let ((data (%get answer "data")))
          (when (vectorp data)
            (loop for server across data
                  unless (or (member (%get server "name") (%session-own-servers session) :test #'equal)
                             (equal (%get server "runtimeStatus") "disabled"))
                    do (incf count))))
        (setf cursor (%get answer "nextCursor"))
        (unless (stringp cursor) (return count))))))

(defun %start (session &key system-prompt append-system-prompt mcp-servers allowed-tools model)
  "Initialize app-server, check the sign-in, turn off the user's MCP servers, start the thread
and check that those servers are off. Signals, with the session ended, on any failure."
  (%open-request session "initialize"
                 (%object "clientInfo" (%object "name" "praxeon" "title" "praxeon"
                                                "version" "0.1")))
  (%send session (%object "jsonrpc" "2.0" "method" "initialized"))
  (let ((account (%get (%open-request session "account/read" (%object)) "account")))
    (cond ((not (hash-table-p account))
           (%end-session session)
           (%fail session nil "Codex is not signed in; run codex login" 'backend-not-logged-in))
          ((not (equal (%get account "type") "chatgpt"))
           (let ((actual (%get account "type")))
             (%end-session session)
             (%fail session nil "Codex is signed in with something other than a ChatGPT account"
                    'backend-auth-mismatch :expected "chatgpt" :actual actual)))))
  (multiple-value-bind (own own-names) (%own-server-config mcp-servers allowed-tools)
    (let ((configured (%configured-server-names session)))
      (dolist (name own-names)
        (when (member name configured :test #'equal)
          (%end-session session)
          (%fail session nil (format nil "the MCP server name ~S is also in the user's Codex configuration, whose settings for it would be merged in; choose another name" name)
                 'backend-option-unsupported :option :mcp-servers)))
      (dolist (name configured)
        (setf (gethash name own) (%object "enabled" nil)))
      (setf (%session-own-servers session) own-names)
      (let* ((model (or model (%default-model session)))
             (thread (%open-request
                      session "thread/start"
                      (apply #'%object "cwd" (namestring (%session-directory session))
                             "sandbox" "read-only" "approvalPolicy" "never" "ephemeral" t
                             "config" (%object "mcp_servers" own "web_search" "disabled"
                                               ;; Sub-agents' tools, such as spawn_agent.
                                               "agents" (%object "enabled" nil))
                             (append (and model (list "model" model))
                                     (and system-prompt (list "baseInstructions" system-prompt))
                                     (and append-system-prompt
                                          (list "developerInstructions" append-system-prompt)))))))
        (setf (%session-thread-id session) (%get thread "thread" "id"))
        (unless (stringp (%session-thread-id session))
          (%end-session session)
          (%fail session :error "codex app-server started no thread"))
        (let ((count (%servers-not-off session)))
          (when (plusp count)
            (%end-session session)
            (error 'codex-mcp-servers-not-off
                   :backend (%name session) :count count
                   :detail (format nil "~D MCP server~:P the session did not ask for ~:*~[~;was~:;were~] not turned off" count))))
        (evt:emit :backend-session :backend (%name session) :session-id (%session-thread-id session)
                                   :model (or model (%get thread "model")))))))

(defmethod open-session ((backend codex-backend)
                         &key directory system-prompt append-system-prompt mcp-servers
                              allowed-tools model json-schema resume max-turns)
  (flet ((unsupported (option detail)
           (error 'backend-option-unsupported :backend (backend-name backend) :option option
                                              :detail detail)))
    (when (and system-prompt append-system-prompt)
      (unsupported :append-system-prompt "give :system-prompt or :append-system-prompt, not both"))
    (when resume
      (unsupported :resume "the codex backend keeps no conversation on disk, so it cannot resume one"))
    (when max-turns
      (unsupported :max-turns "codex app-server has no bound on the model calls in a turn")))
  (unless (and (listp allowed-tools) (every #'stringp allowed-tools))
    (error "open-session: :allowed-tools must be a list of tool names"))
  (let* ((command (codex-command backend))
         (arguments (append (rest command) (list "app-server")
                            (loop for feature in +disabled-features+
                                  append (list "--disable" feature))))
         (made (null directory))
         (directory (or directory
                        (ensure-directories-exist
                         (merge-pathnames (format nil "praxeon-codex-~36R/"
                                                  (random (expt 36 10) (make-random-state t)))
                                          (uiop:temporary-directory)))))
         (process (handler-case
                      (sb-ext:run-program (first command) arguments
                                          :search t :wait nil :directory directory
                                          :environment (%child-environment)
                                          :input :stream :output :stream :error nil
                                          :external-format :utf-8)
                    (error ()
                      (when made (ignore-errors (uiop:delete-empty-directory directory)))
                      (error 'backend-not-installed :backend (backend-name backend)
                                                    :detail "the Codex CLI could not be started"))))
         (session (make-instance 'codex-session :backend backend :process process
                                                :directory (truename directory) :made-directory made
                                                :json-schema json-schema)))
    (log:info "praxeon/agent-backend: session started" :backend (backend-name backend)
                                                        :pid (sb-ext:process-pid process))
    (let ((done nil))
      (unwind-protect
           (progn (%start session :system-prompt system-prompt
                                  :append-system-prompt append-system-prompt
                                  :mcp-servers mcp-servers :allowed-tools allowed-tools
                                  :model model)
                  (setf done t))
        (unless done (%end-session session))))
    session))

;;; --- a turn ---------------------------------------------------------------------------------

(defconstant +unix-epoch+ 2208988800 "The universal time of 1970-01-01T00:00:00Z.")

(defun %universal-time (unix-seconds)
  (and (realp unix-seconds) (+ (round unix-seconds) +unix-epoch+)))

(defun %tool-result-text (result)
  "An MCP tool call's result content as text: its text blocks joined."
  (let ((content (%get result "content")))
    (if (vectorp content)
        (format nil "~{~A~^~%~}"
                (loop for block across content
                      when (equal "text" (%get block "type")) collect (%get block "text")))
        "")))

(defun %limit-window (limits)
  "The window of LIMITS, a rate-limit snapshot, that is used up, or else the primary one."
  (let ((primary (%get limits "primary")) (secondary (%get limits "secondary")))
    (if (and (hash-table-p secondary) (realp (%get secondary "usedPercent"))
             (>= (%get secondary "usedPercent") 100))
        secondary
        primary)))

(defun %window-name (window)
  (let ((minutes (%get window "windowDurationMins")))
    (and (integerp minutes) (format nil "~D-minute" minutes))))

(defun %http-status (info)
  "The HTTP status inside INFO, a codexErrorInfo object such as {httpConnectionFailed:
{httpStatusCode: 401}}, or NIL."
  (when (hash-table-p info)
    (loop for value being the hash-values of info
          for status = (%get value "httpStatusCode")
          when (integerp status) return status)))

(defun %turn-failure (session turn limits)
  "Signal the condition for TURN, a turn whose status is \"failed\". LIMITS is the last rate-limit
snapshot the session saw, or NIL. The error's message is not copied, only its kind."
  (let* ((info (%get turn "error" "codexErrorInfo"))
         (status (%http-status info)))
    (cond ((or (equal info "unauthorized") (eql status 401))
           (%fail session nil "OpenAI refused the Codex sign-in; run codex login" 'backend-not-logged-in))
          ((or (member info '("usageLimitExceeded" "rateLimitExceeded") :test #'equal)
               (eql status 429)
               (stringp (%get limits "rateLimitReachedType")))
           (let ((window (%limit-window limits)))
             (%fail session nil "a usage limit was reached" 'backend-usage-limit
                    :resets-at (%universal-time (%get window "resetsAt"))
                    :window (%window-name window))))
          ((stringp info) (%fail session :api-error (format nil "the turn failed: ~A" info)))
          (status (%fail session :api-error (format nil "the API answered ~A" status)))
          (t (%fail session :error "the turn failed")))))

(defparameter +refused-items+ '("commandExecution" "fileChange")
  "Item types that run a command or change a file. The backend turns off the tools that make
them, so one appearing means a tool is on that should not be, and the session ends.")

(defun %structured (session text)
  (when (%session-json-schema session)
    (handler-case (jzon:parse text) (error () nil))))

(defmethod send-turn ((session codex-session) text)
  (check-type text string)
  (sb-thread:with-mutex ((%session-lock session))
    (when (%session-closed session)
      (%fail session :exited "the session is closed"))
    (let* ((backend (%name session))
           (thread (%session-thread-id session))
           (started (get-internal-real-time))
           (limits nil) (usage nil) (answers '()))
      (setf (%session-cancelled session) nil
            (%session-turn-id session) nil
            (%session-in-turn session) t)
      (flet ((ours-p (message) (equal (%get message "params" "threadId") thread))
             (refuse (detail)
               (%end-session session)
               (%fail session :error detail)))
        (let ((handler
                (lambda (message)
                  (let ((method (%get message "method"))
                        (params (%get message "params")))
                    (cond
                      ((equal method "mcpServer/startupStatus/updated")
                       (unless (member (%get params "name") (%session-own-servers session) :test #'equal)
                         (refuse "an MCP server the session did not ask for started during the turn"))
                       nil)
                      ((equal method "account/rateLimits/updated")
                       (setf limits (%get params "rateLimits"))
                       (let ((window (%limit-window limits)))
                         (evt:emit :rate-limit :backend backend
                                               :status (or (%get limits "rateLimitReachedType") "allowed")
                                               :window (%window-name window)
                                               :resets-at (%universal-time (%get window "resetsAt"))))
                       nil)
                      ((not (ours-p message)) nil)
                      ((equal method "item/agentMessage/delta")
                       (evt:emit :text-delta :text (%get params "delta"))
                       nil)
                      ((equal method "item/started")
                       (let ((item (%get params "item")))
                         (cond ((member (%get item "type") +refused-items+ :test #'equal)
                                (refuse (format nil "codex started a ~A item, which this backend turns off"
                                                (%get item "type"))))
                               ((equal (%get item "type") "mcpToolCall")
                                (evt:emit :tool-call :id (%get item "id")
                                                     :name (format nil "mcp__~A__~A" (%get item "server") (%get item "tool"))
                                                     :arguments (%get item "arguments")
                                                     :source (list :backend backend)))))
                       nil)
                      ((equal method "item/completed")
                       (let ((item (%get params "item")))
                         (cond ((member (%get item "type") +refused-items+ :test #'equal)
                                (refuse (format nil "codex ran a ~A item, which this backend turns off"
                                                (%get item "type"))))
                               ((equal (%get item "type") "agentMessage")
                                (push (or (%get item "text") "") answers))
                               ((equal (%get item "type") "mcpToolCall")
                                (apply #'evt:emit :tool-result :id (%get item "id")
                                       :content (%tool-result-text (%get item "result"))
                                       :source (list :backend backend)
                                       (when (or (equal (%get item "status") "failed")
                                                 (hash-table-p (%get item "error")))
                                         (list :is-error t))))))
                       nil)
                      ((equal method "thread/tokenUsage/updated")
                       (setf usage (%get params "tokenUsage" "last"))
                       nil)
                      ((equal method "turn/completed") (%get params "turn"))
                      (t nil))))))
          (handler-case
              (multiple-value-bind (result error)
                  (%request session "turn/start"
                            (apply #'%object "threadId" thread
                                   "input" (vector (%object "type" "text" "text" text))
                                   (let ((schema (%session-json-schema session)))
                                     (and schema (list "outputSchema" schema))))
                            :on-notification handler)
                (when error
                  (setf (%session-in-turn session) nil)
                  (%fail session :error "codex app-server refused the turn"))
                (setf (%session-turn-id session) (%get result "turn" "id"))
                (when (%session-cancelled session)
                  (%interrupt session)))
            (error (e) (setf (%session-in-turn session) nil) (error e)))
          (let ((turn (unwind-protect (%pump session handler)
                        (setf (%session-in-turn session) nil))))
            (let ((ms (round (* 1000 (- (get-internal-real-time) started))
                             internal-time-units-per-second))
                  (status (%get turn "status")))
              (when (hash-table-p usage)
                (evt:emit :usage :input (%get usage "inputTokens") :output (%get usage "outputTokens")
                                 :cache-read (%get usage "cachedInputTokens")
                                 :cache-write (%get usage "cacheWriteInputTokens")))
              (log:info "praxeon/agent-backend: turn" :backend backend :ms ms
                                                      :error (and (not (equal status "completed")) t))
              (cond
                ((equal status "interrupted")
                 (if (%session-cancelled session)
                     (%fail session :cancelled "the turn was cancelled")
                     (%fail session :error "codex interrupted the turn")))
                ((equal status "failed") (%turn-failure session turn limits))
                ((not (equal status "completed"))
                 (%fail session :error (format nil "the turn ended with status ~A" status))))
              (let ((text (let ((final (and (vectorp (%get turn "items"))
                                            (loop for item across (%get turn "items")
                                                  when (equal (%get item "type") "agentMessage")
                                                    collect (%get item "text")))))
                            (or (car (last final)) (first answers) ""))))
                (make-turn-result
                 :text text
                 :structured (%structured session text)
                 :session-id thread
                 :input (%get usage "inputTokens") :output (%get usage "outputTokens")
                 :cache-read (%get usage "cachedInputTokens")
                 :cache-write (%get usage "cacheWriteInputTokens"))))))))))

(defun %interrupt (session)
  "Ask app-server to stop the session's turn. Its answer is read, and ignored, by SEND-TURN."
  (let ((turn (%session-turn-id session)))
    (when turn
      (ignore-errors
       (%send session (%object "jsonrpc" "2.0" "id" (%new-id session) "method" "turn/interrupt"
                               "params" (%object "threadId" (%session-thread-id session)
                                                 "turnId" turn)))))))

(defmethod cancel-session-turn ((session codex-session))
  "Ask app-server to stop the turn in progress with turn/interrupt, which keeps the process and
the thread for later turns. When the turn has not ended within *KILL-SECONDS*, the process is
stopped as the Claude backend stops it, and the session ends. Returns within three times
*KILL-SECONDS*. Does nothing when no turn is in progress."
  (when (and (%session-in-turn session) (not (%session-closed session)))
    (setf (%session-cancelled session) t)
    (%interrupt session)
    (unless (%ended-within-turn-p session *kill-seconds*)
      (%stop-process (%session-process session))))
  session)

(defun %ended-within-turn-p (session seconds)
  (loop with deadline = (+ (get-internal-real-time) (round (* seconds internal-time-units-per-second)))
        while (and (%session-in-turn session) (< (get-internal-real-time) deadline))
        do (sleep 0.05))
  (not (%session-in-turn session)))

(defmethod close-session ((session codex-session))
  (unless (%session-closed session)
    (let ((process (%session-process session)))
      (ignore-errors (close (sb-ext:process-input process)))
      (unless (%ended-within-p process *close-seconds*)
        (log:info "praxeon/agent-backend: app-server did not exit at the end of its input"
                  :backend (%name session)))
      (%end-session session)))
  session)
