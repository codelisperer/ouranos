;;;; codex.lisp --- OpenAI's Codex CLI as an agent backend, over `codex app-server' (#1546)
;;;;
;;;; One session is one `codex app-server' process, speaking JSON-RPC over stdio, one message per
;;;; line, and one thread in it. A thread of the session's own reads the process's output into an
;;;; inbox; SEND-TURN sends `turn/start' and takes messages from the inbox until the turn's
;;;; `turn/completed'. The process's stderr is discarded. The messages and fields read here are the ones measured on codex-cli 0.179.0 and
;;;; listed by its `app-server generate-json-schema' (#1534 comment 7858775182).
;;;;
;;;; WHICH CREDENTIAL. The user's own Codex sign-in with a ChatGPT account, made in the CLI's own
;;;; `codex login'. This code never reads, copies or stores it. OpenAI allows app-server on a user's
;;;; own sign-in for local use, development and open-source apps, not for a commercial or hosted
;;;; service; an app of that kind uses a Sign in with ChatGPT plan token, which this backend does
;;;; not build yet (#1534 comments 7858739123 and 7858745300). Every OPENAI_* variable and
;;;; CODEX_API_KEY is removed from the process's environment, so a key set for something else is
;;;; not used, and a session starts only when `account/read' reports an account of type "chatgpt".
;;;; The thread is started with the model provider "openai", which a user's configuration cannot
;;;; redefine: a configuration that sets another provider as its default would otherwise send the
;;;; turns there, on that provider's key (measured on 0.179.0, #1546).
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
;;;;   - code_mode_host is turned on with --enable, because every model the CLI listed when this was measured reaches
;;;;     MCP tools only through the JavaScript it runs, and with it off no tool can be called (#1617).
;;;;     That JavaScript has no `require', `process' or `fetch', and an `import' is refused, but it
;;;;     can call apply_patch, which compares a patch with the file it names before the sandbox
;;;;     refuses the write. The two refusals differ, so the model could confirm a guessed line of a
;;;;     file and learn whether the file exists. The thread is therefore started with no
;;;;     environments, and then apply_patch reads no file.
;;;;   - `thread/start' must report that the thread has no environments. Otherwise the session ends
;;;;     with CODEX-ENVIRONMENT-NOT-OFF before any turn, so a Codex version that ignores the
;;;;     setting, or does not report it, is refused. The check cannot see a version that reports no
;;;;     environments and still lets apply_patch read a file. So WHEN THE SUPPORTED CODEX VERSION
;;;;     CHANGES, repeat by hand the file checks recorded on #1617.
;;;;   - during a turn, a startup notification from such a server, or an item from a tool the
;;;;     backend turns off, such as one that runs a command or changes a file, ends the session,
;;;;     whichever thread the item is on.
;;;; The thread runs with the sandbox read-only, approvals never asked for, and nothing kept on
;;;; disk (ephemeral). A request from app-server, such as an approval, is declined.
;;;;
;;;; THE APP'S OWN MCP SERVERS. ALLOWED-TOOLS is the app's consent, so each of its servers is
;;;; configured to approve its tools: with approvals never asked for, Codex otherwise refuses a
;;;; tool that is not marked read-only. `enabled_tools' limits a server to the tools named. It does
;;;; not cover the server's RESOURCES: the model can list and read every one, whatever ALLOWED-TOOLS
;;;; says (measured on 0.179.0), so an app gives a server only the resources the agent may see. A
;;;; server that did not start ends the session with BACKEND-MCP-SERVERS-NOT-STARTED (#1617).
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

(defmethod backend-vendor ((backend codex-backend)) :codex)

(defmethod backend-billed-p ((backend codex-backend)) nil)

(defparameter +disabled-features+
  '("apps" "plugins" "computer_use" "hooks" "shell_tool" "unified_exec"
    "image_generation" "browser_use" "browser_use_external" "view_image" "goals" "multi_agent"
    "multi_agent_v2" "tool_suggest" "sleep_tool" "skill_mcp_dependency_install"
    "host_skills_read" "config_tools" "request_permissions_tool" "multi_env_copy_file"
    "deferred_executor")
  "The Codex features each session turns off with --disable: the ones that start MCP servers the
app did not ask for (apps, plugins, computer_use), run the user's hooks, or give the model a tool
of Codex's own, such as its shell (shell_tool, unified_exec) or sub-agents (multi_agent,
multi_agent_v2). Measured on codex-cli 0.179.0 (#1546 comment 7950975563). The last five are off
unless the user turned them on; then the model could reach them through code_mode_host, and
host_skills_read gave it a file from the user's skills folder (#1617).")

(defparameter +enabled-features+ '("code_mode_host")
  "The Codex features each session turns on with --enable. MCP tools are called through
code_mode_host, so with it off in the user's configuration no tool could be called (#1617).")

(defparameter *open-seconds* 30
  "How long OPEN-SESSION waits for each answer from app-server before it ends the process and
signals BACKEND-TURN-FAILED with reason :ERROR. The wait for the app's MCP servers to start is
longer; see *SERVER-START-SECONDS*.")

(defparameter *server-start-seconds* 25
  "How long Codex waits for one of the app's MCP servers to start, in whole seconds, each time it
tries. It tries twice, so OPEN-SESSION waits two and a half times this for them all, and then
signals BACKEND-MCP-SERVERS-NOT-STARTED with the names of those that did not start.")

(defparameter *tool-seconds* 600
  "How long Codex waits for one call of a tool of the app's MCP servers, in whole seconds. It is
long because a tool can wait for a person to approve the action.")

(defparameter *turn-silence-seconds* nil
  "How long SEND-TURN waits for the next message from app-server during a turn, or NIL for no
limit, the default. When it passes, the process is stopped and the turn fails with reason :ERROR.
A turn can be quiet for a long time while the model works or an MCP tool runs, so there is no
default limit; a caller that wants one sets this, or calls CANCEL-SESSION-TURN, as
praxeon/assistant does at its :turn-seconds.")

(defparameter *close-seconds* 5
  "How long CLOSE-SESSION waits for app-server to exit once its stdin is closed, before it stops
the process.")

(define-condition codex-mcp-servers-not-off (backend-error)
  ((count :initarg :count :reader codex-mcp-servers-not-off-count))
  (:documentation "MCP servers the session did not ask for were not turned off, such as servers
from the user's own Codex configuration. COUNT is how many. The session is ended before any turn.
The servers' names are part of the user's configuration and are not given."))

(define-condition codex-environment-not-off (backend-error) ()
  (:documentation "Codex did not report that the thread has no environment, which is what gives its
apply_patch tool access to files. The Codex CLI may be a version that handles the setting
differently from the one this backend was measured on. The session is ended before any turn."))

(defparameter +removed-variables+ '("OPENAI_" "CODEX_API_KEY")
  "Variables of this process left out of app-server's environment, by prefix, compared without
case because Windows reads variable names that way: an API key or a base URL that would make
Codex use something other than the user's sign-in. CODEX_HOME is kept, because the sign-in lives
there.")

(defun %child-environment ()
  (remove-if (lambda (entry)
               (let ((name (string-upcase (subseq entry 0 (or (position #\= entry) (length entry))))))
                 (some (lambda (prefix) (uiop:string-prefix-p prefix name)) +removed-variables+)))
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
  ((backend :initarg :backend :reader %session-backend :reader session-backend)
   (process :initarg :process :reader %session-process)
   (directory :initarg :directory :reader %session-directory)
   (made-directory :initarg :made-directory :reader %session-made-directory)
   (own-servers :initarg :own-servers :initform '() :accessor %session-own-servers)
   (json-schema :initarg :json-schema :initform nil :reader %session-json-schema)
   (thread-id :initform nil :accessor %session-thread-id)
   (turn-id :initform nil :accessor %session-turn-id)
   (in-turn :initform nil :accessor %session-in-turn)
   (turn-number :initform 0 :accessor %session-turn-number)
   (finished-turns :initform '() :accessor %session-finished-turns)
   (outstanding :initform '() :accessor %session-outstanding)
   (start-request :initform nil :accessor %session-start-request
                  :documentation "turn/start's request id until its answer comes.")
   (interrupted :initform nil :accessor %session-interrupted
                :documentation "The turn id the last turn/interrupt was sent for.")
   (state-lock :initform (sb-thread:make-mutex :name "codex session turn state")
               :reader %session-state-lock)
   (next-id :initform 0 :accessor %session-next-id)
   (lock :initform (sb-thread:make-mutex :name "codex session") :reader %session-lock)
   (write-lock :initform (sb-thread:make-mutex :name "codex session writes") :reader %session-write-lock)
   (cancelled :initform nil :accessor %session-cancelled)
   (closed :initform nil :accessor %session-closed)
   (inbox :initform '() :accessor %session-inbox)
   (inbox-tail :initform nil :accessor %session-inbox-tail)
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
    (let ((cell (list item)))
      (if (%session-inbox session)
          (setf (cdr (%session-inbox-tail session)) cell)
          (setf (%session-inbox session) cell))
      (setf (%session-inbox-tail session) cell))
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

(defun %closed-p (session)
  (sb-thread:with-mutex ((%session-state-lock session))
    (%session-closed session)))

(defmethod session-open-p ((session codex-session))
  (and (not (%closed-p session)) (sb-ext:process-alive-p (%session-process session))))

(defun %end-session (session)
  "Stop SESSION's process and mark the session closed. Returns within twice *KILL-SECONDS*."
  (sb-thread:with-mutex ((%session-state-lock session))
    (setf (%session-closed session) t))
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
                        (progn (setf (%session-inbox session) (rest inbox))
                               (unless (rest inbox) (setf (%session-inbox-tail session) nil))
                               (first inbox))))))
        (if deadline
            (let ((left (/ (- deadline (get-internal-real-time)) internal-time-units-per-second))
                  (lock (%session-inbox-lock session)))
              (when (<= left 0) (return :timeout))
              ;; TIMED-WAIT returns holding the mutex, which CONDITION-WAIT with :TIMEOUT does not
              ;; when it times out (#1266), and the inbox is read only while holding it.
              (aion/dynamic:timed-wait (%session-inbox-ready session) lock left))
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
        (:eof (let ((cancelled (and (%session-cancelled session)
                                    (eql (%session-cancelled session) (%session-turn-number session)))))
                (%end-session session)
                (if cancelled
                    (%fail session :cancelled "the turn was cancelled")
                    (%fail session :exited "codex app-server exited"))))
        (:timeout (%end-session session)
                  (%fail session :error (format nil "codex app-server did not answer within ~D second~:P" (ceiling seconds))))
        (t (if (and (%get message "method") (nth-value 1 (gethash "id" message)))
               (%decline session message)
               (let ((value (funcall handler message)))
                 (when value (return value)))))))))

(defun %answer-to-p (message id)
  "Whether MESSAGE answers the request ID. An error answer whose id is null, which JSON-RPC sends
when it could not read the request's id, is taken as the answer to the one request waiting. This
is for OPEN-SESSION, which has one request at a time; SEND-TURN, which can have a turn/interrupt
in flight as well, decides with %TURN-ANSWER-P."
  (and (null (%get message "method"))
       (multiple-value-bind (its present) (gethash "id" message)
         (or (equal its id)
             (and present (null its) (hash-table-p (%get message "error")))))))

(defun %null-id-error-p (message)
  (and (null (%get message "method"))
       (multiple-value-bind (its present) (gethash "id" message)
         (and present (null its) (hash-table-p (%get message "error"))))))

(defun %turn-answer-p (session message request-id)
  "Whether MESSAGE answers turn/start's REQUEST-ID, and forget the request MESSAGE answers.
SESSION's outstanding requests are turn/start's and any turn/interrupt's, of this turn or an
earlier one. An error answer whose id is null is taken as turn/start's only when that is the one
request outstanding; otherwise it is taken as the oldest other request's, and ignored, because a
failed interrupt is handled by CANCEL-SESSION-TURN's wait."
  (and (null (%get message "method"))
       (sb-thread:with-mutex ((%session-state-lock session))
         (let ((outstanding (%session-outstanding session)))
           (cond ((%null-id-error-p message)
                  (if (equal outstanding (list request-id))
                      (progn (setf (%session-outstanding session) '()
                                   (%session-start-request session) nil)
                             t)
                      (let ((oldest (car (last (remove request-id outstanding)))))
                        (setf (%session-outstanding session) (remove oldest outstanding))
                        nil)))
                 (t (let ((id (%get message "id")))
                      (setf (%session-outstanding session) (remove id outstanding))
                      (when (eql id request-id)
                        (setf (%session-start-request session) nil)
                        t))))))))

(defun %request (session method params &key seconds)
  "Send METHOD with PARAMS and return the result, reading messages until the answer comes. Other
messages are dropped. An error answer is returned as the second value, with NIL."
  (let ((id (%new-id session)))
    (%send session (%object "jsonrpc" "2.0" "id" id "method" method "params" params))
    (let ((answer (%pump session (lambda (message) (and (%answer-to-p message id) message))
                         :seconds seconds)))
      (multiple-value-bind (error has-error) (gethash "error" answer)
        (if (and has-error error)
            (values nil error)
            (values (%get answer "result") nil))))))

(defun %open-request (session method params &key (seconds *open-seconds*))
  "%REQUEST during OPEN-SESSION: bounded by SECONDS, and an error answer ends the session."
  (multiple-value-bind (result error)
      (%request session method params :seconds seconds)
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
names gets no tools, as on the Claude backend, where a tool not named cannot be called. A tool
that is named needs no further approval, because ALLOWED-TOOLS is the app's."
  (let ((table (make-hash-table :test #'equal))
        (names '()))
    (dolist (server servers)
      (destructuring-bind (&key name command environment) server
        (unless (and (stringp name) (consp command) (every #'stringp command))
          (error "open-session: an MCP server needs :name, a string, and :command, a list of strings"))
        (push name names)
        (setf (gethash name table)
              (apply #'%object "command" (first command) "args" (coerce (rest command) 'vector)
                     "default_tools_approval_mode" "approve"
                     "tool_timeout_sec" *tool-seconds*
                     "startup_timeout_sec" *server-start-seconds*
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

(defun %listed-models (session)
  "The models `model/list' gives, every page of them, as JSON objects, or :UNKNOWN when it gives no
list."
  (let ((cursor nil) (seen '()) (models '()))
    (loop
      (let* ((answer (%open-request session "model/list"
                                    (apply #'%object (and cursor (list "cursor" cursor)))))
             (data (%get answer "data")))
        (unless (and (vectorp data) (not (stringp data))) (return :unknown))
        (setf models (append models (coerce data 'list))
              cursor (%get answer "nextCursor"))
        (when (or (not (stringp cursor)) (member cursor seen :test #'equal))
          (return models))
        (push cursor seen)))))

(defun %default-model (session)
  "The model `model/list' marks isDefault, or NIL."
  (let ((models (%listed-models session)))
    (when (listp models)
      (%get (find t models :key (lambda (model) (%get model "isDefault"))) "model"))))

(defun %initialize (session)
  (%open-request session "initialize"
                 (%object "clientInfo" (%object "name" "praxeon" "title" "praxeon"
                                                "version" "0.1")
                          ;; Without this app-server refuses thread/start's "environments".
                          "capabilities" (%object "experimentalApi" t)))
  (%send session (%object "jsonrpc" "2.0" "method" "initialized")))

(defun %server-statuses (session seconds)
  "What `mcpServerStatus/list' reports for the thread now, as a list of (NAME . STATUS), within
SECONDS. STATUS is a string, or NIL for null."
  (let ((cursor nil) (seen '()) (statuses '()) (deadline (%deadline seconds)))
    (loop
      (let* ((answer (%open-request session "mcpServerStatus/list"
                                    (apply #'%object "threadId" (%session-thread-id session)
                                           "detail" "toolsAndAuthOnly"
                                           (and cursor (list "cursor" cursor)))
                                    :seconds (%seconds-left deadline)))
             (data (%get answer "data")))
        (when (vectorp data)
          (loop for server across data
                for status = (%get server "runtimeStatus")
                do (push (cons (%get server "name") (and (stringp status) status)) statuses)))
        (setf cursor (%get answer "nextCursor"))
        (unless (stringp cursor) (return (nreverse statuses)))
        (when (member cursor seen :test #'equal)
          (%end-session session)
          (%fail session :error "codex app-server repeated a page of mcpServerStatus/list"))
        (push cursor seen)))))

(defun %deadline (seconds)
  (+ (get-internal-real-time) (* seconds internal-time-units-per-second)))

(defun %seconds-left (deadline)
  "The seconds until DEADLINE, and at least one, so that a request can still be answered."
  (max 1 (/ (- deadline (get-internal-real-time)) internal-time-units-per-second)))

(defun %server-wait-seconds ()
  "How long the session's own servers have, all together, to start or fail. Codex starts one that
does not answer twice, each time for *SERVER-START-SECONDS*, before it says it failed (measured on
0.179.0, #1617), so this is longer than two of those."
  (* 5/2 *server-start-seconds*))

(defparameter +longest-pause+ 2
  "The longest time, in seconds, between two requests for the servers' statuses.")

(defun %server-problems (session)
  "Wait until every MCP server of the thread has started, failed or is off, and return two values:
how many the session did not ask for are not \"disabled\", and the names of the session's own that
are not \"connected\".

app-server can answer `mcpServerStatus/list' while a server is still starting, so a status that is
not final is asked for again, until %SERVER-WAIT-SECONDS have passed; one that is still not final
then is a problem. The pause between two requests doubles from 0.2 seconds to +LONGEST-PAUSE+,
so a server that takes long to start is not asked about several times a second (#1617).

A server the session did not ask for may only be off, or not looked at yet, which is \"notStarted\"
or null. The first other status returns at once: one that was starting has run, even if it is off a
moment later."
  (let* ((own (%session-own-servers session))
         (limit (if own (%server-wait-seconds) *open-seconds*))
         (deadline (%deadline limit))
         (pause 1/5))
    (loop
      (let ((on 0) (unknown 0) (pending nil) (missing (copy-list own)))
        (loop for (name . status) in (%server-statuses session (%seconds-left deadline))
              for unfinished = (or (null status) (equal status "notStarted"))
              do (cond ((member name own :test #'equal)
                        (cond ((equal status "connected")
                               (setf missing (remove name missing :test #'equal)))
                              ((or unfinished (equal status "starting")) (setf pending t))))
                       ((equal status "disabled"))
                       (unfinished (incf unknown) (setf pending t))
                       (t (incf on))))
        (let ((left (/ (- deadline (get-internal-real-time)) internal-time-units-per-second)))
          (when (or (plusp on) (not pending) (<= left 0))
            (return (values (+ on unknown) missing)))
          (sleep (min pause left)))
        (setf pause (min (* 2 pause) +longest-pause+))))))

(defun %start (session &key system-prompt append-system-prompt mcp-servers allowed-tools model)
  "Initialize app-server, check the sign-in, turn off the user's MCP servers, start the thread,
and check that it has no environment, that those servers are off and that the session's own have
started. Signals, with the session ended, on any failure."
  (%initialize session)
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
                             "modelProvider" "openai"
                             "sandbox" "read-only" "approvalPolicy" "never" "ephemeral" t
                             ;; No access to files, for apply_patch; see this file's header.
                             "environments" (vector)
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
        (let ((provider (%get thread "modelProvider")))
          (unless (equal provider "openai")
            (%end-session session)
            (%fail session nil "Codex would send the turns to a model provider other than OpenAI"
                   'backend-auth-mismatch :expected "openai" :actual provider)))
        (let ((environments (%get thread "thread" "environments")))
          (unless (and (vectorp environments) (not (stringp environments)) (zerop (length environments)))
            (%end-session session)
            (error 'codex-environment-not-off
                   :backend (%name session)
                   :detail "Codex did not report that its access to files is off, so the session was not opened; the Codex CLI's version may be one praxeon does not support")))
        (multiple-value-bind (count not-started) (%server-problems session)
          (when (plusp count)
            (%end-session session)
            (error 'codex-mcp-servers-not-off
                   :backend (%name session) :count count
                   :detail (format nil "~D MCP server~:P the session did not ask for ~:*~[~;was~:;were~] not turned off" count)))
          (when not-started
            (%end-session session)
            (error 'backend-mcp-servers-not-started
                   :backend (%name session) :servers not-started
                   :detail (format nil "MCP server~P ~{~S~^, ~} did not start"
                                   (length not-started) not-started))))
        (evt:emit :backend-session :backend (%name session) :session-id (%session-thread-id session)
                                   :model (or model (%get thread "model")))))))

(defun %launch (backend &key directory json-schema)
  "Start app-server for BACKEND in DIRECTORY, or in a new directory when it is NIL, and return the
session, to which nothing has been sent. Signals BACKEND-NOT-INSTALLED when it cannot be started."
  (let* ((command (codex-command backend))
         (arguments (append (rest command) (list "app-server")
                            (loop for feature in +enabled-features+
                                  append (list "--enable" feature))
                            (loop for feature in +disabled-features+
                                  append (list "--disable" feature))))
         (made (null directory))
         (directory (or directory
                        (ensure-directories-exist
                         (merge-pathnames (format nil "praxeon-codex-~36R/"
                                                  (random (expt 36 10) (make-random-state t)))
                                          (uiop:temporary-directory)))))
         (directory (truename directory))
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
         (session (handler-bind ((error (lambda (e)
                                          (declare (ignore e))
                                          (%stop-process process)
                                          (ignore-errors (sb-ext:process-close process))
                                          (when made (ignore-errors (uiop:delete-empty-directory directory))))))
                    (make-instance 'codex-session :backend backend :process process
                                                  :directory directory :made-directory made
                                                  :json-schema json-schema))))
    (log:info "praxeon/agent-backend: session started" :backend (backend-name backend)
                                                        :pid (sb-ext:process-pid process))
    session))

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
  (let ((session (%launch backend :directory directory :json-schema json-schema)))
    (let ((done nil))
      (unwind-protect
           (progn (%start session :system-prompt system-prompt
                                  :append-system-prompt append-system-prompt
                                  :mcp-servers mcp-servers :allowed-tools allowed-tools
                                  :model model)
                  (setf done t))
        (unless done (%end-session session))))
    session))

;;; --- the models (#1546) ---------------------------------------------------------------------

(defmethod list-models ((backend codex-backend) &key refresh)
  "Ask app-server's `model/list', which starts no thread and runs no turn. A model it marks hidden is
left out. The list differs when the user is signed out (measured on 0.179.0), so pass REFRESH once
the user has signed in, or ask BACKEND-STATUS first."
  (%kept-models
   backend refresh
   (lambda ()
     (let ((session (%launch backend)))
       (unwind-protect
            (progn
              (%initialize session)
              (let ((models (%listed-models session)))
                (if (eq models :unknown)
                    :unknown
                    (loop for model in models
                          for id = (%get model "model")
                          for label = (%get model "displayName")
                          when (and (stringp id) (not (eq t (%get model "hidden"))))
                            collect (make-model-choice id :label (if (stringp label) label id)
                                                          :default-p (eq t (%get model "isDefault")))))))
         (%end-session session))))))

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
          ((equal info "modelNotFound")   ; measured with a model the plan does not have (#1546)
           (%fail session :model-refused "OpenAI does not have the session's model, or this account may not use it"))
          ((stringp info) (%fail session :api-error (format nil "the turn failed: ~A" info)))
          (status (%fail session :api-error (format nil "the API answered ~A" status)))
          (t (%fail session :error "the turn failed")))))

(defparameter +refused-items+
  '("commandExecution" "fileChange" "webSearch" "imageView" "imageGeneration" "dynamicToolCall"
    "collabAgentToolCall" "subAgentActivity")
  "Item types from tools the backend turns off: running a command, changing a file, searching the
web, viewing or making an image, a tool the client offers (this backend offers none), and
starting or running a sub-agent. One appearing, on any thread, means a tool is on that should not
be, and the session ends.")

(defun %structured (session text)
  (when (%session-json-schema session)
    (handler-case (jzon:parse text) (error () nil))))

(defconstant +finished-turns-kept+ 8
  "How many ended turns' ids a session keeps, to ignore messages about them that come late.")

(defmethod send-turn ((session codex-session) text)
  (check-type text string)
  (sb-thread:with-mutex ((%session-lock session))
    (when (%closed-p session)
      (%fail session :exited "the session is closed"))
    (let* ((backend (%name session))
           (thread (%session-thread-id session))
           (started (get-internal-real-time))
           (request-id (%new-id session))
           (number (sb-thread:with-mutex ((%session-state-lock session))
                     (setf (%session-turn-id session) nil
                           (%session-in-turn session) t)
                     (push request-id (%session-outstanding session))
                     (setf (%session-start-request session) request-id)
                     (incf (%session-turn-number session))))
           (limits nil) (usage nil) (answers '()))
      (labels ((cancelled-p () (eql (%session-cancelled session) number))
               (ours-p (message) (equal (%get message "params" "threadId") thread))
               (earlier-turn-p (turn-id)
                 ;; A message about a turn that has ended, such as its token usage sent after its
                 ;; turn/completed, or about a turn other than this one once its id is known.
                 (and (stringp turn-id)
                      (or (member turn-id (%session-finished-turns session) :test #'equal)
                          (let ((current (%session-turn-id session)))
                            (and current (not (equal turn-id current)))))))
               (refuse (detail)
                 (%end-session session)
                 (%fail session :error detail))
               (refuse-item (item verb)
                 (when (member (%get item "type") +refused-items+ :test #'equal)
                   (refuse (format nil "codex ~A a ~A item, which this backend turns off"
                                   verb (%get item "type")))))
               (take-turn-id (turn-id)
                 ;; An answer with no turn id keeps the id turn/started gave.
                 (let ((known (sb-thread:with-mutex ((%session-state-lock session))
                                (when turn-id (setf (%session-turn-id session) turn-id))
                                (%session-turn-id session))))
                   (when (cancelled-p) (%interrupt session known)))))
        (let ((handler
                (lambda (message)
                  (let ((method (%get message "method"))
                        (params (%get message "params")))
                    (cond
                      ((%turn-answer-p session message request-id)
                       (when (hash-table-p (%get message "error"))
                         (%fail session :error "codex app-server refused the turn"))
                       (take-turn-id (%get message "result" "turn" "id"))
                       nil)
                      ((equal method "mcpServer/startupStatus/updated")
                       (unless (member (%get params "name") (%session-own-servers session) :test #'equal)
                         (refuse "an MCP server the session did not ask for started during the turn"))
                       nil)
                      ;; Checked on every thread: a sub-agent's thread is not this session's, but a
                      ;; tool it runs is still a tool the backend turned off.
                      ((equal method "item/started") (refuse-item (%get params "item") "started")
                       (when (ours-p message)
                         (let ((item (%get params "item")))
                           (when (and (equal (%get item "type") "mcpToolCall")
                                      (not (earlier-turn-p (%get params "turnId"))))
                             (evt:emit :tool-call :id (%get item "id")
                                                  :name (format nil "mcp__~A__~A" (%get item "server") (%get item "tool"))
                                                  :arguments (%get item "arguments")
                                                  :source (list :backend backend)))))
                       nil)
                      ((equal method "item/completed") (refuse-item (%get params "item") "ran")
                       (when (and (ours-p message) (not (earlier-turn-p (%get params "turnId"))))
                         (let ((item (%get params "item")))
                           (cond ((equal (%get item "type") "agentMessage")
                                  (push (or (%get item "text") "") answers))
                                 ((equal (%get item "type") "mcpToolCall")
                                  (apply #'evt:emit :tool-result :id (%get item "id")
                                         :content (%tool-result-text (%get item "result"))
                                         :source (list :backend backend)
                                         (when (or (equal (%get item "status") "failed")
                                                   (hash-table-p (%get item "error")))
                                           (list :is-error t)))))))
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
                      ((equal method "turn/started")
                       (unless (earlier-turn-p (%get params "turn" "id"))
                         (unless (%session-turn-id session)
                           (take-turn-id (%get params "turn" "id"))))
                       nil)
                      ((earlier-turn-p (%get params "turnId")) nil)
                      ((equal method "item/agentMessage/delta")
                       (evt:emit :text-delta :text (%get params "delta"))
                       nil)
                      ((equal method "thread/tokenUsage/updated")
                       (setf usage (%get params "tokenUsage" "last"))
                       nil)
                      ;; The turn's end can come before the answer to turn/start, as when the
                      ;; sign-in is refused at once, so it is not waited for.
                      ((equal method "turn/completed")
                       (let ((turn (%get params "turn")))
                         (unless (earlier-turn-p (%get turn "id")) turn)))
                      (t nil))))))
          (let ((turn (unwind-protect
                           (progn
                             (%send session
                                    (%object "jsonrpc" "2.0" "id" request-id "method" "turn/start"
                                             "params" (apply #'%object "threadId" thread
                                                             "input" (vector (%object "type" "text" "text" text))
                                                             (let ((schema (%session-json-schema session)))
                                                               (and schema (list "outputSchema" schema))))))
                             (%pump session handler :seconds *turn-silence-seconds*))
                        (sb-thread:with-mutex ((%session-state-lock session))
                          (setf (%session-in-turn session) nil)))))
            (when (stringp (%get turn "id"))
              ;; Only the last few: a message about a turn older than those is not expected.
              (let ((finished (cons (%get turn "id") (%session-finished-turns session))))
                (setf (%session-finished-turns session)
                      (subseq finished 0 (min (length finished) +finished-turns-kept+)))))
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
                 (if (cancelled-p)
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

(defun %interrupt (session turn-id)
  "Ask app-server to stop TURN-ID. Its answer is read, and ignored, by SEND-TURN. Nothing is sent
while turn/start is unanswered, even when turn/started has already given the turn id: an error
answer with a null id could then belong to either request. SEND-TURN calls this again when
turn/start's answer comes. Nothing is sent twice for one turn."
  (when turn-id
    (let ((id (%new-id session)))
      (unless (sb-thread:with-mutex ((%session-state-lock session))
                (unless (or (%session-start-request session)
                            (equal turn-id (%session-interrupted session)))
                  (setf (%session-interrupted session) turn-id)
                  (push id (%session-outstanding session))))
        (return-from %interrupt nil))
      (ignore-errors
       (%send session (%object "jsonrpc" "2.0" "id" id "method" "turn/interrupt"
                               "params" (%object "threadId" (%session-thread-id session)
                                                 "turnId" turn-id)))))))

(defmethod cancel-session-turn ((session codex-session))
  "Ask app-server to stop the turn in progress with turn/interrupt, which keeps the process and
the thread for later turns. When that turn has not ended within *KILL-SECONDS*, the process is
stopped as the Claude backend stops it, and the session ends. Returns within three times
*KILL-SECONDS*. Does nothing when no turn is in progress. The cancel is for the turn in progress
when it is called: a turn that starts after it is not cancelled."
  (let (number turn-id)
    (sb-thread:with-mutex ((%session-state-lock session))
      (when (and (%session-in-turn session) (not (%session-closed session)))
        (setf number (%session-turn-number session)
              turn-id (%session-turn-id session)
              (%session-cancelled session) number)))
    (when number
      ;; With no turn id yet, or turn/start not yet answered, %INTERRUPT sends nothing, and
      ;; SEND-TURN sends the interrupt once turn/start's answer comes.
      (%interrupt session turn-id)
      (unless (%turn-ended-within-p session number *kill-seconds*)
        (%stop-if-running session number))))
  session)

(defun %turn-running-p (session number)
  "Whether turn NUMBER is in progress. Call with the state lock held."
  (and (%session-in-turn session) (eql (%session-turn-number session) number)))

(defun %stop-if-running (session number)
  "End the session, stopping its process, if turn NUMBER is still in progress. The session is
marked closed in the same hold of the state lock as the check, so no later turn can start, and a
turn that starts after NUMBER ends cannot be the one stopped. Marking it closed also keeps
CLOSE-SESSION from signalling the process group of a process this has already stopped and reaped.
The process is stopped after the lock is released, so the reader is not held up while it is."
  (when (sb-thread:with-mutex ((%session-state-lock session))
          (when (and (%turn-running-p session number) (not (%session-closed session)))
            (setf (%session-closed session) t)))
    (%end-session session)))

(defun %turn-ended-within-p (session number seconds)
  "Wait up to SECONDS for turn NUMBER to end. True when it has."
  (flet ((running-p ()
           (sb-thread:with-mutex ((%session-state-lock session))
             (%turn-running-p session number))))
    (loop with deadline = (+ (get-internal-real-time) (round (* seconds internal-time-units-per-second)))
          while (and (running-p) (< (get-internal-real-time) deadline))
          do (sleep 0.05))
    (not (running-p))))

#-win32
(defun %group-signal (pid signal)
  "Send SIGNAL to process group PID. True when some process received it; SIGNAL 0 asks only
whether the group has a member."
  (ignore-errors (sb-posix:killpg pid signal) t))

(defun %stop-exited-group (pid)
  "Ask the processes left in process group PID to stop, and kill them if they have not within
*KILL-SECONDS*. For after app-server, the group's leader, has exited and been reaped: its MCP
servers stay in the group. POSIX does not reuse a process group's id while the group has a member,
so while any of them is alive the id is still theirs. Once the group is empty the signal finds
nothing, unless in the meantime the id was given to a new process that made itself a group
leader; that is the only process this could reach by mistake. A group whose members have exited
but not been collected by their parent still answers, so where nothing reaps orphans, as under a
container's first process, this waits the whole *KILL-SECONDS*. Once the group has been seen
empty, nothing more is sent, so an id given to a new group during the wait is not killed. On Windows, which has no process
groups, this does nothing: taskkill /t needs the parent, which has exited."
  (declare (ignorable pid))
  #-win32
  (flet ((group-p () (%group-signal pid 0)))
    (when (group-p)
      (%group-signal pid sb-posix:sigterm)
      (loop with deadline = (+ (get-internal-real-time)
                               (round (* *kill-seconds* internal-time-units-per-second)))
            do (cond ((not (group-p)) (return))
                     ((>= (get-internal-real-time) deadline)
                      (%group-signal pid sb-posix:sigkill)
                      (return))
                     (t (sleep 0.05)))))))

(defmethod close-session ((session codex-session))
  "Close app-server's input, wait up to *CLOSE-SECONDS* for it to exit, and end the session. When
app-server was running at the close and exits within that time, the MCP servers it leaves behind
are stopped through its process group. When it had already exited before the close, its pid may
since have been given to another process, so no group is signalled; MCP servers it left then are
not stopped by this."
  (unless (%closed-p session)
    (let* ((process (%session-process session))
           (running (sb-ext:process-alive-p process)))
      (ignore-errors (close (sb-ext:process-input process)))
      (cond ((not running))
            ((%ended-within-p process *close-seconds*)
             ;; An MCP server that outlives app-server is still in its process group.
             (%stop-exited-group (sb-ext:process-pid process)))
            (t (log:info "praxeon/agent-backend: app-server did not exit at the end of its input"
                         :backend (%name session))))
      (%end-session session)))
  session)
