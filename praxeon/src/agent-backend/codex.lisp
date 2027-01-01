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
;;;; WHAT THE AGENT CAN USE. The thread is started with `isolatedDynamicTools', Codex's mode for a
;;;; thread whose instructions and tools are only the ones its client gives. Codex then loads no
;;;; instructions of the user's, starts no MCP server and offers the model none of its own tools, so
;;;; the model sees this session's prompt and the app's tools. Without it Codex puts the user's personal
;;;; AGENTS.md, from their Codex home directory, in every conversation, and no setting stops that
;;;; (measured on 0.179.0, #1626). Codex gives this mode only to a thread that is new, ephemeral, has no
;;;; environments and has both a base and a developer prompt. The backend checks, before any turn:
;;;;   - `thread/start' must report isolatedDynamicTools true and no instructionSources. Otherwise the
;;;;     session ends with CODEX-NOT-ISOLATED, so a Codex version that does not know the mode is refused.
;;;;   - `thread/start' must report that the thread has no environments, which are its access to files
;;;;     (#1617). Otherwise the session ends with CODEX-ENVIRONMENT-NOT-OFF.
;;;;   - `mcpServerStatus/list' must name no server that is not "disabled". Otherwise the session ends
;;;;     with CODEX-MCP-SERVERS-NOT-OFF. The condition gives a count, never the names.
;;;; Two more things are in place in case Codex offers a tool in spite of that:
;;;;   - every feature in +DISABLED-FEATURES+ is turned off with --disable, and web search and
;;;;     sub-agents in the thread's configuration.
;;;;   - during a turn, a startup notification from an MCP server, or an item from any tool that is not
;;;;     the app's, such as one that runs a command or changes a file, ends the session, whichever
;;;;     thread the item is on.
;;;; The thread runs with the sandbox read-only, approvals never asked for, and nothing kept on
;;;; disk (ephemeral). A request from app-server other than a call of one of the app's tools, such as an
;;;; approval, is declined.
;;;;
;;;; THE APP'S OWN MCP SERVERS. Codex starts none in an isolated thread, so this backend starts them, with
;;;; PRAXEON/MCP, gives Codex the tools ALLOWED-TOOLS names, and runs each call Codex asks for
;;;; (`item/tool/call') on a thread of its own, because a model can make several calls at once and a call
;;;; can wait for a person. A server's resources and prompts are not offered to the model. A server that
;;;; did not start ends the session with BACKEND-MCP-SERVERS-NOT-STARTED (#1617). Codex reserves tool
;;;; names that start with mcp__, so it is given SERVER__TOOL, and the events have mcp__SERVER__TOOL.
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
    "deferred_executor" "code_mode_host")
  "The Codex features each session turns off with --disable: the ones that start MCP servers the
app did not ask for (apps, plugins, computer_use), run the user's hooks, or give the model a tool
of Codex's own, such as its shell (shell_tool, unified_exec), sub-agents (multi_agent,
multi_agent_v2) or JavaScript (code_mode_host). Measured on codex-cli 0.179.0 (#1546 comment
7950975563, #1617). An isolated thread offers none of them (#1626); this is for a version that would.")

(defparameter *open-seconds* 30
  "How long OPEN-SESSION waits for each answer from app-server before it ends the process and
signals BACKEND-TURN-FAILED with reason :ERROR. The app's MCP servers have *SERVER-START-SECONDS*.")

(defparameter *server-start-seconds* 25
  "How long OPEN-SESSION waits for each answer of one of the app's MCP servers while it starts, in
seconds, before it signals BACKEND-MCP-SERVERS-NOT-STARTED. A server that speaks an older revision of
the protocol is asked twice.")

(defparameter *tool-seconds* 600
  "How long a session waits for one call of a tool of the app's MCP servers, in whole seconds. It is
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

(define-condition codex-not-isolated (backend-error) ()
  (:documentation "Codex did not report that the thread is isolated, which is what keeps the user's own
AGENTS.md and Codex's own tools out of it. The Codex CLI may be a version that does not have the
setting. The session is ended before any turn."))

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
   (clients :initform '() :accessor %session-clients
            :documentation "A PRAXEON/MCP client for each of the app's servers.")
   (tools :initform (make-hash-table :test #'equal) :reader %session-tools
          :documentation "Each tool Codex was given: its name there -> (CLIENT TOOL EVENT-NAME).")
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
  "Stop SESSION's process and then the app's MCP servers, and mark the session closed. Returns within
twice *KILL-SECONDS*, and for each server the time PRAXEON/MCP:CLOSE-CLIENT gives it to exit."
  (sb-thread:with-mutex ((%session-state-lock session))
    (setf (%session-closed session) t))
  (let ((process (%session-process session)))
    (if (%stop-process process)
        (ignore-errors (sb-ext:process-close process))
        (log:warn "praxeon/agent-backend: app-server did not exit when killed"
                  :backend (%name session) :pid (sb-ext:process-pid process)))
    (dolist (client (sb-thread:with-mutex ((%session-state-lock session))
                      (shiftf (%session-clients session) '())))
      (ignore-errors (mcp:close-client client)))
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

(defun %tool-answer (session request)
  "Run the tool call REQUEST asks for, and return the text for the model and whether it succeeded."
  (destructuring-bind (&optional client tool name)
      (and (equal (%get request "params" "threadId") (%session-thread-id session))
           (gethash (%get request "params" "tool") (%session-tools session)))
    (declare (ignore name))
    (cond
      ((null client) (values "There is no such tool." nil))
      ;; A call can arrive just after the user has cancelled the turn.
      ((sb-thread:with-mutex ((%session-state-lock session))
         (or (not (%session-in-turn session))
             (eql (%session-cancelled session) (%session-turn-number session))))
       (values "The turn was cancelled, so the tool was not run." nil))
      (t
       (handler-case
           (let ((result (mcp:call-tool client tool (%get request "params" "arguments"))))
             (values (if (actor:started-result-p result) (actor:started-result-text result) result) t))
         ;; Its text is written for the model to read.
         (cnd:tool-error-result (e) (values (cnd:tool-error-result-text e) nil))
         (error (e)
           (log:warn "praxeon/agent-backend: a tool call failed" :backend (%name session)
                                                                 :type (type-of e))
           (values "The tool call failed. It may have run; its outcome is unknown." nil)))))))

(defun %run-tool-call (session request)
  "Run the tool call REQUEST asks for on a new thread, which sends app-server the answer. The turn goes
on reading meanwhile, so it sees a cancel, and calls made at once run side by side. A call that is
running when its turn is cancelled runs to its end, and app-server ignores the answer."
  (let ((snapshot (aion/dynamic:capture)))
    ;; THREAD-LIFETIME: the call. Ending the session closes the server, which ends the call.
    (sb-thread:make-thread
     (lambda ()
       (aion/dynamic:unblock-interrupts)
       (aion/dynamic:call-with-captured
        snapshot
        (lambda ()
          (multiple-value-bind (text success) (%tool-answer session request)
            ;; The session may have ended meanwhile, and then there is nobody to tell.
            (ignore-errors
             (%send session (%object "jsonrpc" "2.0" "id" (%get request "id")
                                     "result" (%object "contentItems"
                                                       (vector (%object "type" "inputText" "text" text))
                                                       "success" success))))))))
     :name "praxeon codex tool call")))

(defun %pump (session handler &key seconds)
  "Read app-server's messages until HANDLER returns true for one, and return that value. A call of one
of the app's tools is run, every other request from app-server is declined, and every other message
goes to HANDLER. The output ending is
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
               (if (equal (%get message "method") "item/tool/call")
                   (%run-tool-call session message)
                   (%decline session message))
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

(defun %codex-tool-name (event-name taken)
  "The name Codex is given for the tool the events call EVENT-NAME, mcp__SERVER__TOOL: without the
prefix, which Codex reserves, with every character it refuses replaced by _, and cut to its limit.
A name that is a key of TAKEN gets a number."
  (let* ((name (substitute-if-not #\_ (lambda (c) (and (< (char-code c) 128)
                                                       (or (alphanumericp c) (find c "_-"))))
                                  (subseq event-name (length "mcp__"))))
         ;; For a server that is itself named mcp.
         (name (if (uiop:string-prefix-p "mcp__" name) (format nil "app_~A" name) name))
         (name (subseq name 0 (min 120 (length name)))))
    (if (gethash name taken)
        (loop for n from 2
              for numbered = (format nil "~A_~D" name n)
              unless (gethash numbered taken) return numbered)
        name)))

(defun %check-allowed-tools (servers allowed-tools)
  (dolist (tool allowed-tools)
    (unless (member (%mcp-name-parts tool) servers :key (lambda (server) (getf server :name)) :test #'equal)
      (error 'backend-option-unsupported
             :option :allowed-tools
             :detail (format nil "the codex backend takes MCP tools named mcp__SERVER__TOOL, for a server in :mcp-servers; ~S is not one" tool)))))

(defun %start-servers (session servers allowed-tools)
  "Start each of SERVERS, OPEN-SESSION's MCP-SERVERS, and return the tools ALLOWED-TOOLS names, as
`thread/start' takes them. A tool that is not named is not given to Codex, as on the Claude backend,
where it cannot be called."
  (let ((specs '()) (missing '()) (found '()))
    (dolist (server servers)
      (let ((client (%server-client server (%session-directory session)
                                    :timeout *server-start-seconds* :call-timeout *tool-seconds*)))
        (sb-thread:with-mutex ((%session-state-lock session))
          (push client (%session-clients session)))
        (handler-case
            (dolist (tool (mcp:list-tools client))
              (let* ((event-name (format nil "mcp__~A__~A" (getf server :name) (mcp:tool-name tool)))
                     (name (%codex-tool-name event-name (%session-tools session))))
                (when (member event-name allowed-tools :test #'equal)
                  (push event-name found)
                  (setf (gethash name (%session-tools session)) (list client tool event-name))
                  (push (%object "type" "function" "name" name
                                 "description" (or (mcp:tool-description tool) (mcp:tool-title tool) "")
                                 "inputSchema" (or (mcp:tool-input-schema tool) (%object "type" "object")))
                        specs))))
          ((or mcp:mcp-error cnd:tool-error-result) () (push (getf server :name) missing)))))
    (when missing
      (%end-session session)
      (error 'backend-mcp-servers-not-started
             :backend (%name session) :servers (reverse missing)
             :detail (format nil "MCP server~P ~{~S~^, ~} did not start"
                             (length missing) (reverse missing))))
    (let ((unknown (set-difference allowed-tools found :test #'equal)))
      (when unknown
        (%end-session session)
        (error 'backend-option-unsupported
               :backend (%name session) :option :allowed-tools
               :detail (format nil "no server has ~:[these tools~;this tool~]: ~{~A~^, ~}"
                               (null (rest unknown)) unknown))))
    (coerce (nreverse specs) 'vector)))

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
                          ;; Without this app-server refuses thread/start's "isolatedDynamicTools".
                          "capabilities" (%object "experimentalApi" t)))
  (%send session (%object "jsonrpc" "2.0" "method" "initialized")))

(defun %servers-on (session)
  "How many MCP servers `mcpServerStatus/list' reports for the thread that are not \"disabled\"."
  (let ((cursor nil) (seen '()) (count 0))
    (loop
      (let* ((answer (%open-request session "mcpServerStatus/list"
                                    (apply #'%object "threadId" (%session-thread-id session)
                                           "detail" "toolsAndAuthOnly"
                                           (and cursor (list "cursor" cursor)))))
             (data (%get answer "data")))
        (when (vectorp data)
          (incf count (count "disabled" data :test-not #'equal
                                             :key (lambda (server) (%get server "runtimeStatus")))))
        (setf cursor (%get answer "nextCursor"))
        (unless (stringp cursor) (return count))
        (when (member cursor seen :test #'equal)
          (%end-session session)
          (%fail session :error "codex app-server repeated a page of mcpServerStatus/list"))
        (push cursor seen)))))

(defparameter +default-system-prompt+
  "You are an assistant in an application. Use the tools you are given when they help with what the user asks. Say so plainly when you cannot do something."
  "The base prompt of a session the app gives no :SYSTEM-PROMPT. Codex's own is not used: an isolated
thread must be given one, and Codex's describes a coding agent with tools this session does not have.")

(defun %empty-vector-p (value)
  (and (vectorp value) (not (stringp value)) (zerop (length value))))

(defun %start (session &key system-prompt append-system-prompt mcp-servers allowed-tools model)
  "Initialize app-server, check the sign-in, start the app's MCP servers and the thread, and check that
the thread is isolated, has no environment and has no MCP server of Codex's. Signals, with the session
ended, on any failure."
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
  (let* ((tools (%start-servers session mcp-servers allowed-tools))
         (model (or model (%default-model session)))
         (thread (%open-request
                  session "thread/start"
                  (apply #'%object "cwd" (namestring (%session-directory session))
                         "modelProvider" "openai"
                         "sandbox" "read-only" "approvalPolicy" "never" "ephemeral" t
                         ;; Only the prompts and tools given here; see this file's header.
                         "isolatedDynamicTools" t
                         "environments" (vector)
                         "dynamicTools" tools
                         "baseInstructions" (or system-prompt +default-system-prompt+)
                         "developerInstructions" (or append-system-prompt "")
                         "config" (%object "web_search" "disabled"
                                           ;; Sub-agents' tools, such as spawn_agent.
                                           "agents" (%object "enabled" nil))
                         (and model (list "model" model))))))
    (setf (%session-thread-id session) (%get thread "thread" "id"))
    (unless (stringp (%session-thread-id session))
      (%end-session session)
      (%fail session :error "codex app-server started no thread"))
    (let ((provider (%get thread "modelProvider")))
      (unless (equal provider "openai")
        (%end-session session)
        (%fail session nil "Codex would send the turns to a model provider other than OpenAI"
               'backend-auth-mismatch :expected "openai" :actual provider)))
    (unless (and (eq t (%get thread "isolatedDynamicTools"))
                 (%empty-vector-p (%get thread "instructionSources")))
      (%end-session session)
      (error 'codex-not-isolated
             :backend (%name session)
             :detail "Codex did not report that it left out the user's own instructions and tools, so the session was not opened; the Codex CLI's version may be one praxeon does not support"))
    (unless (%empty-vector-p (%get thread "thread" "environments"))
      (%end-session session)
      (error 'codex-environment-not-off
             :backend (%name session)
             :detail "Codex did not report that its access to files is off, so the session was not opened; the Codex CLI's version may be one praxeon does not support"))
    (let ((count (%servers-on session)))
      (when (plusp count)
        (%end-session session)
        (error 'codex-mcp-servers-not-off
               :backend (%name session) :count count
               :detail (format nil "~D MCP server~:P of the user's own ~:*~[~;was~:;were~] not turned off" count))))
    (evt:emit :backend-session :backend (%name session) :session-id (%session-thread-id session)
                               :model (or model (%get thread "model")))))

(defun %launch (backend &key directory json-schema)
  "Start app-server for BACKEND in DIRECTORY, or in a new directory when it is NIL, and return the
session, to which nothing has been sent. Signals BACKEND-NOT-INSTALLED when it cannot be started."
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
  (mapc #'%check-server mcp-servers)
  (%check-allowed-tools mcp-servers allowed-tools)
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

(defun %tool-result-text (content)
  "CONTENT, a tool call's contentItems, as text: its text items joined."
  (if (vectorp content)
      (format nil "~{~A~^~%~}"
              (loop for item across content
                    when (equal "inputText" (%get item "type")) collect (%get item "text")))
      ""))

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
  '("commandExecution" "fileChange" "webSearch" "imageView" "imageGeneration" "mcpToolCall"
    "collabAgentToolCall" "subAgentActivity")
  "Item types from tools that are not the app's: running a command, changing a file, searching the
web, viewing or making an image, a tool of an MCP server Codex started, and starting or running a
sub-agent. One appearing, on any thread, means a tool is on that should not be, and the session
ends.")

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
                   (refuse (format nil "codex ~A a ~A item, which is not one of the app's tools"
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
                       (refuse "an MCP server the session did not ask for started during the turn"))
                      ;; Checked on every thread: a sub-agent's thread is not this session's, but a
                      ;; tool it runs is still a tool the backend turned off.
                      ((equal method "item/started") (refuse-item (%get params "item") "started")
                       (when (ours-p message)
                         (let ((item (%get params "item")))
                           (when (and (equal (%get item "type") "dynamicToolCall")
                                      (not (earlier-turn-p (%get params "turnId"))))
                             (evt:emit :tool-call :id (%get item "id")
                                                  :name (or (third (gethash (%get item "tool") (%session-tools session)))
                                                            (%get item "tool"))
                                                  :arguments (%get item "arguments")
                                                  :source (list :backend backend)))))
                       nil)
                      ((equal method "item/completed") (refuse-item (%get params "item") "ran")
                       (when (and (ours-p message) (not (earlier-turn-p (%get params "turnId"))))
                         (let ((item (%get params "item")))
                           (cond ((equal (%get item "type") "agentMessage")
                                  (push (or (%get item "text") "") answers))
                                 ((equal (%get item "type") "dynamicToolCall")
                                  (apply #'evt:emit :tool-result :id (%get item "id")
                                         :content (%tool-result-text (%get item "contentItems"))
                                         :source (list :backend backend)
                                         (when (or (equal (%get item "status") "failed")
                                                   (not (eq t (%get item "success"))))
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
*KILL-SECONDS*. For after app-server, the group's leader, has exited and been reaped: a process it
started stays in the group. POSIX does not reuse a process group's id while the group has a member,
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
  "Close app-server's input, wait up to *CLOSE-SECONDS* for it to exit, and end the session. The
app's MCP servers are closed after it. When app-server was running at the close and exits within
that time, any process it leaves behind is stopped through its process group. When it had already
exited before the close, its pid may since have been given to another process, so no group is
signalled."
  (unless (%closed-p session)
    (let* ((process (%session-process session))
           (running (sb-ext:process-alive-p process)))
      (ignore-errors (close (sb-ext:process-input process)))
      (cond ((not running))
            ((%ended-within-p process *close-seconds*)
             ;; A process that outlives app-server is still in its process group.
             (%stop-exited-group (sb-ext:process-pid process)))
            (t (log:info "praxeon/agent-backend: app-server did not exit at the end of its input"
                         :backend (%name session))))
      (%end-session session)))
  session)
