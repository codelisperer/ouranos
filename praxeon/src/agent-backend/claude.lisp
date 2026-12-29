;;;; claude.lisp --- the Claude Code CLI as an agent backend, over stream-json (#1534)
;;;;
;;;; One session is one `claude -p' process, started with stream-json input and output. Each
;;;; turn writes one user message to its stdin and reads its stdout until the turn's `result'
;;;; message. Writing the next message only after that result keeps each message its own turn:
;;;; two written together are taken as one turn (measured on Claude Code 2.1.349, #1534).
;;;;
;;;; WHICH CREDENTIAL. The app chooses with :AUTH (the maintainer's ruling on #1534, 2026-12-18):
;;;;   :SUBSCRIPTION  the user's own Claude login, made in the CLI's own sign-in flow. The CLI
;;;;                  gets no ANTHROPIC_API_KEY. This code never reads, copies or stores the
;;;;                  login: the unmodified CLI uses it.
;;;;   :API-KEY       an Anthropic API key the app supplies, given to the CLI in
;;;;                  ANTHROPIC_API_KEY.
;;;; In both, every ANTHROPIC_* and CLAUDE_CODE_* variable of this process is removed from the
;;;; CLI's environment, so a key or a base URL set for something else is not used. The first
;;;; message the CLI writes, `system'/`init', names the credential it is about to use in
;;;; apiKeySource: "none" for a login, "ANTHROPIC_API_KEY" for the key. When that is not the one
;;;; the app asked for, the session ends with BACKEND-AUTH-MISMATCH before the model is called.
;;;; Every `result' is read for is_error, and an error becomes a condition.
;;;;
;;;; User settings, hooks and MCP servers configured outside the session are not loaded:
;;;; --setting-sources "" with hooks disabled, and --strict-mcp-config. Built-in tools are off
;;;; (--tools ""), so the agent has the app's MCP tools and nothing else, and calls only those
;;;; named in ALLOWED-TOOLS.
;;;;
;;;; CANCEL-SESSION-TURN writes the `interrupt' control request to the CLI's stdin, which ends the turn
;;;; and keeps the process; a CLI that does not end the turn is stopped (#1562).
;;;;
;;;; No thread is started: SEND-TURN reads the process's output on the caller's thread. The
;;;; process's stderr is discarded.

(cl:in-package #:praxeon/agent-backend/claude)

(defclass claude-backend (agent-backend)
  ((command :initarg :command :reader claude-command)
   (auth :initarg :auth :reader claude-backend-auth)
   (api-key :initarg :api-key :reader claude-api-key))
  (:documentation "The Claude Code CLI as an agent backend. Make one with MAKE-CLAUDE-BACKEND."))

(defun make-claude-backend (&key (command '("claude")) api-key (auth :api-key) (name "claude"))
  "A backend that runs the Claude Code CLI (#1534).

COMMAND is the program and any leading arguments, found on PATH when the program has no
directory. AUTH says which credential the CLI runs on:

  :API-KEY       API-KEY, an Anthropic API key: a string, an AION/SECRET:SECRET, or a function of
                 no arguments returning either, called each time a session starts.
  :SUBSCRIPTION  the user's own Claude login, which the user makes by running the CLI and
                 signing in. API-KEY must not be given.

See this file's header for how the CLI is held to the credential AUTH names."
  (unless (member auth '(:api-key :subscription))
    (error "make-claude-backend: :auth must be :api-key or :subscription, not ~S" auth))
  (when (and (eq auth :subscription) api-key)
    (error "make-claude-backend: :auth :subscription runs on the user's login; do not give :api-key"))
  (make-instance 'claude-backend :command command :auth auth :api-key api-key :name name))

(defmethod backend-vendor ((backend claude-backend)) :claude)

(defmethod backend-billed-p ((backend claude-backend))
  (eq (claude-backend-auth backend) :api-key))

(defun %expected-key-source (backend)
  "The apiKeySource the CLI must report for BACKEND's AUTH."
  (ecase (claude-backend-auth backend)
    (:api-key "ANTHROPIC_API_KEY")
    (:subscription "none")))

(defun %api-key (backend)
  "BACKEND's API key as a string, or NIL when it has none."
  (let ((key (claude-api-key backend)))
    (when (functionp key) (setf key (funcall key)))
    (when (secret:secretp key) (setf key (secret:reveal key)))
    (and (stringp key) (plusp (length key)) key)))

(defun %logged-in-p (backend)
  "Ask the CLI whether the user is signed in: `auth status --json', run with the environment a
session gets. Returns T for a sign-in to a Claude subscription, NIL when not signed in, :PER-TOKEN
when signed in another way, such as a Console account billed per token, or :UNKNOWN when the
answer cannot be read. Only the loggedIn and authMethod members are read: authMethod is
\"claude.ai\" for a subscription sign-in. The rest of the answer, which can name the account, is
discarded and never logged."
  (let ((command (claude-command backend)))
    (handler-case
        (let* ((output (or (%run-briefly (append command '("auth" "status" "--json"))
                                          :environment (%child-environment nil))
                           (return-from %logged-in-p :unknown)))
               (answer (jzon:parse output)))
          (multiple-value-bind (value present) (and (hash-table-p answer)
                                                    (gethash "loggedIn" answer))
            (let ((method (and (hash-table-p answer) (gethash "authMethod" answer))))
              (cond ((not present) :unknown)
                    ((not (eq value t)) nil)
                    ((not (stringp method)) :unknown)
                    ((string= method "claude.ai") t)
                    (t :per-token)))))
      (error () :unknown))))

(defmethod backend-status ((backend claude-backend))
  "Run COMMAND --version: :NOT-INSTALLED when it cannot be started, :UNKNOWN when it fails. Then,
for :AUTH :API-KEY, :LOGGED-OUT when BACKEND has no key; for :AUTH :SUBSCRIPTION, ask the CLI
whether the user is signed in to a Claude subscription (%LOGGED-IN-P): :LOGGED-OUT when not,
including when the CLI is signed in to an account billed per token, and :UNKNOWN when it cannot
tell. :READY otherwise."
  (let ((command (claude-command backend)))
    (multiple-value-bind (output code)
        (handler-case (%run-briefly (append command '("--version")))
          (%cannot-start ()
            (return-from backend-status
              (make-status :not-installed :note "The Claude Code CLI was not found."))))
      (when (eq code :timeout)
        (return-from backend-status
          (make-status :unknown :note "The Claude Code CLI did not answer in time.")))
      (let ((version (first (uiop:split-string (string-trim '(#\Space #\Newline #\Return) output)
                                               :separator '(#\Space)))))
        (cond ((not (eql code 0))
               (make-status :unknown :note "The Claude Code CLI did not report its version."))
              ((eq (claude-backend-auth backend) :subscription)
               (case (%logged-in-p backend)
                 ((t) (make-status :ready :version version))
                 ((nil) (make-status :logged-out :version version
                                     :note "Not signed in to Claude. Run claude and sign in with /login."))
                 (:per-token (make-status :logged-out :version version
                                          :note "Claude Code is signed in to an account billed per token, not to a Claude subscription. Run claude and sign in with /login to use a subscription."))
                 (t (make-status :unknown :version version
                                 :note "The Claude Code CLI did not say whether it is signed in."))))
              ((null (%api-key backend))
               (make-status :logged-out :version version :note "No Anthropic API key has been given."))
              (t (make-status :ready :version version)))))))

;;; --- a session ------------------------------------------------------------------------------

(defclass claude-session ()
  ((backend :initarg :backend :reader %session-backend :reader session-backend)
   (process :initarg :process :accessor %session-process)
   (directory :initarg :directory :reader %session-directory)
   (made-directory :initarg :made-directory :reader %session-made-directory)
   (id :initform nil :accessor %session-id)
   (lock :initform (sb-thread:make-mutex :name "claude session") :reader %session-lock)
   ;; Held while a line is written to the CLI's input, by a turn or by a cancel.
   (input-lock :initform (sb-thread:make-mutex :name "claude session input") :reader %session-input-lock)
   ;; The four below are read and written with STATE-LOCK held.
   (state-lock :initform (sb-thread:make-mutex :name "claude session state") :reader %session-state-lock)
   (turn-number :initform 0 :accessor %session-turn-number)
   (in-turn :initform nil :accessor %session-in-turn)
   (cancelled :initform nil :accessor %session-cancelled)   ; the number of the last turn cancelled
   (closed :initform nil :accessor %session-closed))
  (:documentation "A session with the Claude Code CLI: one running `claude -p' process."))

(defmethod session-id ((session claude-session))
  (%session-id session))

(defparameter +removed-variables-prefixes+ '("ANTHROPIC_" "CLAUDE_CODE_")
  "Variables of this process left out of the CLI's environment, by prefix: credentials, a base
URL, and settings that would change which account or service the CLI uses.")

(defun %child-environment (key)
  "This process's environment without the variables +REMOVED-VARIABLES-PREFIXES+ names, plus
ANTHROPIC_API_KEY set to KEY when KEY is a string. With KEY NIL, as for :AUTH :SUBSCRIPTION, the
CLI gets no ANTHROPIC_API_KEY at all."
  (let ((kept (remove-if (lambda (entry)
                           (some (lambda (prefix) (uiop:string-prefix-p prefix entry))
                                 +removed-variables-prefixes+))
                         (sb-ext:posix-environ))))
    (if key (cons (format nil "ANTHROPIC_API_KEY=~A" key) kept) kept)))

(defun %mcp-config (servers)
  "The --mcp-config JSON for SERVERS, OPEN-SESSION's MCP-SERVERS."
  (let ((table (make-hash-table :test #'equal)))
    (dolist (server servers)
      (destructuring-bind (&key name command environment) server
        (unless (and (stringp name) (consp command) (every #'stringp command))
          (error "open-session: an MCP server needs :name, a string, and :command, a list of strings"))
        (setf (gethash name table)
              (apply #'%object "command" (first command) "args" (coerce (rest command) 'vector)
                     (when environment
                       (list "env" (let ((env (make-hash-table :test #'equal)))
                                     (loop for (k . v) in environment
                                           do (setf (gethash k env) v))
                                     env)))))))
    (jzon:stringify (%object "mcpServers" table))))

(defun %arguments (&key system-prompt append-system-prompt mcp-servers allowed-tools model
                        json-schema resume max-turns)
  "The CLI's arguments for a session with these options."
  (append (list "-p" "--input-format" "stream-json" "--output-format" "stream-json" "--verbose"
                "--setting-sources" "" "--settings" "{\"disableAllHooks\": true}"
                "--strict-mcp-config" "--tools" ""
                ;; A message such as "/cost" would otherwise run the CLI's own command rather
                ;; than reach the model (measured on 2.1.349, #1578); with this the CLI answers
                ;; that the command is not available.
                "--disable-slash-commands")
          (when mcp-servers (list "--mcp-config" (%mcp-config mcp-servers)))
          (when model (list "--model" model))
          (when system-prompt (list "--system-prompt" system-prompt))
          (when append-system-prompt (list "--append-system-prompt" append-system-prompt))
          (when json-schema (list "--json-schema" (jzon:stringify json-schema)))
          (when max-turns (list "--max-turns" (princ-to-string max-turns)))
          (if resume (list "--resume" resume) (list "--no-session-persistence"))
          ;; Last, because it takes every argument up to the next option.
          (when allowed-tools (cons "--allowedTools" allowed-tools))))

(defmethod open-session ((backend claude-backend)
                         &key directory system-prompt append-system-prompt mcp-servers
                              allowed-tools model json-schema resume max-turns)
  (when (and system-prompt append-system-prompt)
    (error 'backend-option-unsupported :backend (backend-name backend) :option :append-system-prompt
                                       :detail "give :system-prompt or :append-system-prompt, not both"))
  (unless (and (listp allowed-tools) (every #'stringp allowed-tools))
    (error "open-session: :allowed-tools must be a list of tool names"))
  (let ((key (and (eq (claude-backend-auth backend) :api-key) (%api-key backend))))
    (when (and (eq (claude-backend-auth backend) :api-key) (null key))
      (error 'backend-not-logged-in :backend (backend-name backend)
                                    :detail "no Anthropic API key has been given"))
    (let* ((command (claude-command backend))
           ;; Built before the handler below, so that only a failure to start the program reads
           ;; as "not installed" (#1578).
           (arguments (append (rest command)
                              (%arguments :system-prompt system-prompt
                                          :append-system-prompt append-system-prompt
                                          :mcp-servers mcp-servers
                                          :allowed-tools allowed-tools
                                          :model model :json-schema json-schema
                                          :resume resume :max-turns max-turns)))
           (made (null directory))
           (directory (or directory
                          (ensure-directories-exist
                           (merge-pathnames (format nil "praxeon-claude-~36R/"
                                                    (random (expt 36 10) (make-random-state t)))
                                            (uiop:temporary-directory)))))
           (process (handler-case
                        (sb-ext:run-program (first command) arguments
                                            :search t :wait nil :directory directory
                                            :environment (%child-environment key)
                                            :input :stream :output :stream :error nil
                                            :external-format :utf-8)
                      (error ()
                        (when made (ignore-errors (uiop:delete-empty-directory directory)))
                        (error 'backend-not-installed :backend (backend-name backend)
                                                      :detail "the Claude Code CLI could not be started")))))
      (log:info "praxeon/agent-backend: session started" :backend (backend-name backend)
                                                          :pid (sb-ext:process-pid process))
      (make-instance 'claude-session :backend backend :process process :directory directory
                                     :made-directory made))))

;;; --- the models (#1546) ---------------------------------------------------------------------

(defparameter *list-seconds* 30
  "How long LIST-MODELS waits for the CLI, which took a few seconds to start when measured.")

(defparameter +initialize-request+
  "{\"type\":\"control_request\",\"request_id\":\"models\",\"request\":{\"subtype\":\"initialize\"}}"
  "The control request whose answer lists the models. It starts no turn.")

(defun %initialize-models (output)
  "The models in OUTPUT, the CLI's stream-json lines, as MODEL-CHOICEs, or :UNKNOWN. Only the
control_response's models are read. The same answer names the account, which is discarded."
  (with-input-from-string (lines output)
    (loop for line = (read-line lines nil)
          while line
          do (let* ((message (ignore-errors (jzon:parse line)))
                    (models (and (equal "control_response" (%get message "type"))
                                 (%get message "response" "response" "models"))))
               (when (and (vectorp models) (not (stringp models)))
                 (return
                   (loop for model across models
                         for id = (%get model "value")
                         for label = (%get model "displayName")
                         when (stringp id)
                           collect (make-model-choice id :label (if (stringp label) label id)
                                                         :default-p (string= id "default"))))))
          finally (return :unknown))))

(defmethod list-models ((backend claude-backend) &key refresh)
  "Ask the CLI with an `initialize' request over stream-json, which runs no turn (measured on
2.1.349 and 2.1.358). The CLI's own ids are short names, such as \"opus\", and full model names.
Signed in, it gives the user's list; signed out, a shorter one. So pass REFRESH once the user has
signed in, or ask BACKEND-STATUS first. For :AUTH :API-KEY, BACKEND-NOT-LOGGED-IN without a key."
  (let ((key (and (eq (claude-backend-auth backend) :api-key)
                  (or (%api-key backend)
                      (error 'backend-not-logged-in :backend (backend-name backend)
                                                    :detail "no Anthropic API key has been given")))))
    (%kept-models
     backend refresh
     (lambda ()
       (multiple-value-bind (output code)
           (handler-case (%run-briefly (append (claude-command backend) (%arguments))
                                       :environment (%child-environment key)
                                       :input (format nil "~A~%" +initialize-request+)
                                       ;; Not this process's directory, which can hold a project,
                                       ;; and not the shared temporary one, where another user of
                                       ;; the machine can leave files for the CLI to find.
                                       :directory :private
                                       :seconds *list-seconds*)
             (%cannot-start ()
               (error 'backend-not-installed :backend (backend-name backend)
                                             :detail "the Claude Code CLI could not be started")))
         (if (eq code :timeout)
             (error 'backend-error :backend (backend-name backend)
                                   :detail "the Claude Code CLI did not list its models in time")
             (%initialize-models output)))))))

;;; --- a turn ---------------------------------------------------------------------------------

(defconstant +unix-epoch+ 2208988800 "The universal time of 1970-01-01T00:00:00Z.")

(defun %universal-time (unix-seconds)
  (and (realp unix-seconds) (+ (round unix-seconds) +unix-epoch+)))

(defun %result-content-text (content)
  "A tool result's content as text: a string as it is, or the text blocks of a vector joined."
  (cond ((stringp content) content)
        ((vectorp content)
         (format nil "~{~A~^~%~}"
                 (loop for block across content
                       when (equal "text" (%get block "type")) collect (%get block "text"))))
        (t "")))

(defun %end-session (session)
  "Stop SESSION's process and mark the session closed. Returns within twice *KILL-SECONDS*; a
process that has still not exited then is left unclosed rather than waited for."
  (sb-thread:with-mutex ((%session-state-lock session)) (setf (%session-closed session) t))
  (let ((process (%session-process session)))
    (if (%stop-process process)
        (ignore-errors (sb-ext:process-close process))
        (log:warn "praxeon/agent-backend: the CLI did not exit when killed"
                  :backend (backend-name (%session-backend session))
                  :pid (sb-ext:process-pid process)))
    (when (%session-made-directory session)
      (ignore-errors (uiop:delete-empty-directory (%session-directory session))))))

(defun %fail (session reason detail &optional (type 'backend-turn-failed) &rest more)
  (apply #'error type :backend (backend-name (%session-backend session)) :detail detail
         (if (eq type 'backend-turn-failed) (list* :reason reason more) more)))

(defun %turn-failure (session result limit)
  "Signal the condition for RESULT, a `result' message that is an error. LIMIT is the last
rate-limit information the turn reported, or NIL."
  (let ((status (%get result "api_error_status"))
        (type (%get result "api_error_type"))
        (subtype (%get result "subtype")))
    (cond ((or (eql status 401) (equal type "authentication_error"))
           (%fail session nil "Anthropic refused the credential" 'backend-not-logged-in))
          ;; Not signed in, or the login expired: the CLI answers without calling the API, with
          ;; no status, and tells the user to run /login (measured on 2.1.349, #1534).
          ((and (null status) (stringp (%get result "result"))
                (search "/login" (%get result "result")))
           (%fail session nil "the Claude Code CLI is not signed in; run claude and sign in with /login"
                  'backend-not-logged-in))
          ((or (eql status 429) (equal type "rate_limit_error")
               (equal (%get limit "status") "rejected"))
           (%fail session nil "a usage limit was reached" 'backend-usage-limit
                  :resets-at (%universal-time (%get limit "resetsAt"))
                  :window (%get limit "rateLimitType")))
          ((equal subtype "error_max_turns")
           (%fail session :max-turns "the turn used all of its model calls"))
          ;; Measured on 2.1.358 with a model that does not exist (#1546).
          ((and (eql status 404) (equal type "not_found_error"))
           (%fail session :model-refused "Anthropic does not have the session's model, or this account may not use it"))
          (status
           (%fail session :api-error (format nil "the API answered ~A" status)))
          (t (%fail session :error (format nil "the turn ended with ~A" subtype))))))

(defun %usage (result)
  "The turn's own token counts and cost from RESULT, summed over the models it used:
model_usage_since_last_result, which is per turn where modelUsage is per session."
  (let ((input 0) (output 0) (cache-read 0) (cache-write 0) (cost 0) (any nil))
    (let ((per-model (%get result "model_usage_since_last_result")))
      (when (hash-table-p per-model)
        (maphash (lambda (model usage)
                   (declare (ignore model))
                   (setf any t)
                   (flet ((n (key) (let ((v (%get usage key))) (if (realp v) v 0))))
                     (incf input (n "inputTokens"))
                     (incf output (n "outputTokens"))
                     (incf cache-read (n "cacheReadInputTokens"))
                     (incf cache-write (n "cacheCreationInputTokens"))
                     (incf cost (n "costUSD"))))
                 per-model)))
    (if any
        (list :input input :output output :cache-read cache-read :cache-write cache-write
              :cost cost)
        '())))

(defun %write-message (session text)
  (sb-thread:with-mutex ((%session-input-lock session))
    (let ((in (sb-ext:process-input (%session-process session))))
      (write-line (jzon:stringify (%object "type" "user"
                                           "message" (%object "role" "user" "content" text)))
                  in)
      (finish-output in))))

(defun %closed-p (session)
  (sb-thread:with-mutex ((%session-state-lock session)) (%session-closed session)))

(defun %cancelled-p (session number)
  (sb-thread:with-mutex ((%session-state-lock session)) (eql (%session-cancelled session) number)))

(defmethod session-open-p ((session claude-session))
  (and (not (%closed-p session)) (sb-ext:process-alive-p (%session-process session))))

(defmethod send-turn ((session claude-session) text)
  (check-type text string)
  (sb-thread:with-mutex ((%session-lock session))
    (when (%closed-p session)
      (%fail session :exited "the session is closed"))
    (let ((number (sb-thread:with-mutex ((%session-state-lock session))
                    (setf (%session-in-turn session) t)
                    (incf (%session-turn-number session)))))
      (unwind-protect (%run-turn session text number)
        (sb-thread:with-mutex ((%session-state-lock session))
          (setf (%session-in-turn session) nil))))))

(defun %run-turn (session text number)
  "Send TEXT as SESSION's turn NUMBER and read the CLI's output to the turn's result."
  (let ((backend (backend-name (%session-backend session)))
        (started (get-internal-real-time))
        (limit nil)
        (answer '()))
    (handler-case (%write-message session text)
      (error ()
        (%end-session session)
        (%fail session :exited "the Claude Code CLI is not running")))
    (loop
      (let ((line (handler-case (read-line (sb-ext:process-output (%session-process session)) nil)
                    (error () nil))))
        (unless line
          (let ((cancelled (%cancelled-p session number)))
            (%end-session session)
            (if cancelled
                (%fail session :cancelled "the turn was cancelled")
                (%fail session :exited "the Claude Code CLI exited during the turn"))))
        (let* ((message (handler-case (jzon:parse line) (error () nil)))
               (type (%get message "type")))
          (cond
            ((and (equal type "system") (equal (%get message "subtype") "init"))
             (setf (%session-id session) (%get message "session_id"))
             (let ((source (%get message "apiKeySource"))
                   (expected (%expected-key-source (%session-backend session))))
               (unless (equal source expected)
                 (%end-session session)
                 (error 'backend-auth-mismatch :backend backend :expected expected
                                               :actual source
                                               :detail "the Claude Code CLI was about to use another credential than the one the app asked for")))
             (evt:emit :backend-session :backend backend :session-id (%session-id session)
                                        :model (%get message "model")))
            ((equal type "stream_event")
             (when (equal "text_delta" (%get message "event" "delta" "type"))
               (evt:emit :text-delta :text (%get message "event" "delta" "text"))))
            ((equal type "assistant")
             (let ((content (%get message "message" "content")))
               (when (vectorp content)
                 (loop for block across content
                       do (cond ((equal "text" (%get block "type"))
                                 (push (%get block "text") answer))
                                ((equal "tool_use" (%get block "type"))
                                 (evt:emit :tool-call :id (%get block "id") :name (%get block "name")
                                                      :arguments (%get block "input")
                                                      :source (list :backend backend))))))))
            ((equal type "user")
             (let ((content (%get message "message" "content")))
               (when (vectorp content)
                 (loop for block across content
                       when (equal "tool_result" (%get block "type"))
                         do (apply #'evt:emit :tool-result :id (%get block "tool_use_id")
                                   :content (%result-content-text (%get block "content"))
                                   :source (list :backend backend)
                                   (when (eq t (%get block "is_error")) (list :is-error t)))))))
            ((equal type "rate_limit_event")
             (setf limit (%get message "rate_limit_info"))
             (evt:emit :rate-limit :backend backend :status (%get limit "status")
                                   :window (%get limit "rateLimitType")
                                   :resets-at (%universal-time (%get limit "resetsAt"))))
            ((equal type "result")
             (let ((usage (%usage message))
                   (ms (round (* 1000 (- (get-internal-real-time) started))
                              internal-time-units-per-second)))
               (when usage
                 (evt:emit :usage :input (getf usage :input) :output (getf usage :output)
                                  :cache-read (getf usage :cache-read)
                                  :cache-write (getf usage :cache-write)))
               (log:info "praxeon/agent-backend: turn" :backend backend :ms ms
                                                       :steps (%get message "num_turns")
                                                       :error (and (eq t (%get message "is_error")) t))
               ;; Whatever the result says: an interrupted turn's is an error with the subtype
               ;; error_during_execution, and one that ended just before it is a success.
               (when (%cancelled-p session number)
                 (%fail session :cancelled "the turn was cancelled"))
               (when (or (eq t (%get message "is_error"))
                         (not (equal "success" (%get message "subtype"))))
                 (%turn-failure session message limit))
               (return
                 (make-turn-result
                  :text (let ((result (%get message "result")))
                          (if (stringp result)
                              result
                              (format nil "~{~A~}" (reverse answer))))
                  :structured (%get message "structured_output")
                  :session-id (or (%get message "session_id") (%session-id session))
                  :input (getf usage :input) :output (getf usage :output)
                  :cache-read (getf usage :cache-read) :cache-write (getf usage :cache-write)
                  :cost (getf usage :cost)
                  :steps (%get message "num_turns")))))))))))

(defparameter *interrupt-again-seconds* 0.5
  "How long after one interrupt, with the turn still running, the next is sent.")

(defun %turn-running-p (session number)
  "Whether turn NUMBER is in progress."
  (sb-thread:with-mutex ((%session-state-lock session))
    (and (%session-in-turn session) (eql (%session-turn-number session) number))))

(defun %interrupt (session number seconds)
  "Ask the CLI to stop turn NUMBER, if it is still in progress: the interrupt control request, after
which the CLI ends the turn with a result and waits for the next message (measured on 2.1.358,
#1562). The turn is looked at with the input lock held, which the next turn takes to write its
message, so an interrupt never comes after the message of a later turn. Gives up after SECONDS when
that lock is not free or the interrupt cannot be written, as when the CLI does not read its input."
  (when (sb-thread:grab-mutex (%session-input-lock session) :timeout seconds)
    (unwind-protect
         (when (%turn-running-p session number)
           (let ((in (sb-ext:process-input (%session-process session))))
             (ignore-errors
              (sb-sys:with-deadline (:seconds seconds)
                (write-line (jzon:stringify
                             (%object "type" "control_request"
                                      "request_id" (format nil "interrupt-~D-~D" number
                                                           (get-internal-real-time))
                                      "request" (%object "subtype" "interrupt")))
                            in)
                (finish-output in)))))
      (sb-thread:release-mutex (%session-input-lock session)))))

(defmethod cancel-session-turn ((session claude-session))
  "Interrupt the turn in progress, which keeps the process and the conversation for later turns
(#1562). The CLI answers an interrupt it reads before it has begun the turn and then runs the turn
all the same (measured on 2.1.358), so the interrupt is sent again until the turn ends. When it has
not ended within *KILL-SECONDS*, the CLI is stopped with the processes it started, and the session
ends. A CLI that has not exited *KILL-SECONDS* after SIGTERM is killed, so this returns within three
times *KILL-SECONDS* (#1578). Does nothing when no turn is in progress, and never stops a turn that
starts after it was called."
  (let ((number (sb-thread:with-mutex ((%session-state-lock session))
                  (when (and (%session-in-turn session) (not (%session-closed session)))
                    (setf (%session-cancelled session) (%session-turn-number session))))))
    (when number
      (loop with deadline = (+ (get-internal-real-time)
                               (round (* *kill-seconds* internal-time-units-per-second)))
            for left = (/ (- deadline (get-internal-real-time)) internal-time-units-per-second)
            while (and (plusp left) (%turn-running-p session number))
            do (%interrupt session number left)
               (loop repeat (ceiling (min left *interrupt-again-seconds*) 0.05)
                     while (%turn-running-p session number)
                     do (sleep 0.05)))
      ;; Marked closed in the same hold of the lock as the check, so no later turn can start on the
      ;; process that is about to be stopped. SEND-TURN, whose turn this is, releases the rest.
      (when (sb-thread:with-mutex ((%session-state-lock session))
              (when (and (%session-in-turn session) (eql (%session-turn-number session) number)
                         (not (%session-closed session)))
                (setf (%session-closed session) t)))
        (%stop-process (%session-process session)))))
  session)

(defparameter *close-seconds* 5
  "How long CLOSE-SESSION waits for the CLI to exit once its stdin is closed, before it stops
the process.")

(defmethod close-session ((session claude-session))
  (unless (%closed-p session)
    (let ((process (%session-process session)))
      (ignore-errors (close (sb-ext:process-input process)))
      (loop repeat (* 10 *close-seconds*)
            while (sb-ext:process-alive-p process)
            do (sleep 0.1))
      (%end-session session)))
  session)
