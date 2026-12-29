;;;; local.lisp --- a model on this machine as an agent backend, over llama-server (#1546)
;;;;
;;;; The Claude and Codex backends start a vendor's CLI, which runs the agent's loop. A local model
;;;; server only completes messages, so here the loop is praxeon's own, PRAXEON/ACTOR:RUN-TURN, on
;;;; the caller's thread. The app's MCP servers are started and called through PRAXEON/MCP.
;;;;
;;;; The model is the one llama.cpp's llama-server was started with. Its name and address are the
;;;; ones the `llama-cpp' provider reads: PRAXEON_LLAMA_CPP_MODEL, PRAXEON_LLAMA_CPP_BASE_URL
;;;; (http://127.0.0.1:8080/v1 by default) and PRAXEON_LLAMA_CPP_API_KEY. They are read each time
;;;; the status is asked for and each time a session opens, so a change needs no new backend.
;;;;
;;;; ON THIS MACHINE ONLY. An app that offers a local model tells its user that the work stays on
;;;; the machine, so an address that is not loopback (PRAXEON/LLM:ENDPOINT-LOOPBACK-P) is refused,
;;;; and a request to a loopback address uses no proxy and follows no redirect
;;;; (PRAXEON/LLM:LOCAL-REQUEST-ARGUMENTS). Two things are outside what this can see: what the app's
;;;; own MCP servers send, and a program that listens on a loopback address and passes requests on to
;;;; another machine, such as a tunnel. From here such a program looks like a model server.
;;;;
;;;; TOOLS. The agent is offered the tools ALLOWED-TOOLS names and no others, under the names the
;;;; other backends use, mcp__SERVER__TOOL. An MCP server gets the environment PRAXEON/MCP gives a
;;;; local server: a short list of ordinary variables and the ones the app names, not this
;;;; process's whole environment.

(cl:in-package #:praxeon/agent-backend/local)

(defclass local-backend (agent-backend)
  ((provider :initarg :provider :reader local-backend-provider))
  (:documentation "A model served by llama-server on this machine, as an agent backend. Make one
with MAKE-LOCAL-BACKEND."))

(defmethod backend-vendor ((backend local-backend)) :llama-cpp)

(defmethod backend-billed-p ((backend local-backend)) nil)

(defmethod backend-works-offline-p ((backend local-backend))
  "True, because the model's address must be on this machine: %PROVIDER refuses any other, for a
session and for a status check, whatever PRAXEON_OFFLINE_HOSTS allows (#1459)."
  t)

(defparameter *max-turns* 20
  "How many model calls one turn may make when OPEN-SESSION is given no MAX-TURNS.")

(defparameter *history-budget* 120000
  "How much of the conversation a session sends to the model, in estimated tokens; the oldest
exchanges beyond it are left out. NIL sends all of it. Read when a session opens. llama-server
refuses a request that is longer than the context it was started with (--ctx-size), so set this
lower than that, with room for the system prompt, the tools and the answer.")

(defun make-local-backend (&key provider (name "llama-cpp"))
  "A backend that runs the agent on a model served by llama.cpp's llama-server on this machine
(#1546). PROVIDER is a PRAXEON/LLM:OPENAI-COMPATIBLE to use instead of the one the environment
describes; its address must be on this machine too. See this file's header."
  (unless (or (null provider) (typep provider 'llm:openai-compatible))
    (error "make-local-backend: :provider must be a praxeon/llm:openai-compatible, not ~S" provider))
  (make-instance 'local-backend :provider provider :name name))

(defun %provider (backend &optional model)
  "The provider BACKEND's sessions use, on MODEL when it is given. Signals the provider's own
condition when a setting is missing."
  (let ((given (local-backend-provider backend)))
    (cond ((null given)
           (apply #'make-instance 'llm:openai-compatible :impl "llama-cpp" :stay-local t
                  (and model (list :model model))))
          ((or (null model) (equal model (llm:model-of given))) given)
          (t (error 'backend-option-unsupported
                    :backend (backend-name backend) :option :model
                    :detail "the provider this backend was made with already names the model")))))

(defun %server-url (provider path)
  "PATH on PROVIDER's llama-server, beside the /v1 its base URL ends in."
  (let ((base (string-right-trim "/" (or (llm:provider-url provider) ""))))
    (concatenate 'string
                 (if (uiop:string-suffix-p base "/v1") (subseq base 0 (- (length base) 3)) base)
                 path)))

(defun %addresses (host)
  "The loopback addresses HOST stands for: itself, or for a name, such as localhost, both."
  (if (or (find #\: host) (every (lambda (c) (or (digit-char-p c) (char= c #\.))) host))
      (list (string-trim "[]" host))
      '("127.0.0.1" "::1")))

(defun %ask (provider path)
  "GET PATH from PROVIDER's llama-server: the HTTP status and the body, or :NO-ANSWER when nothing
accepts the connection, or :UNKNOWN when it is accepted and not answered in *STATUS-SECONDS*. The
connection is made to an address given with :CONNECT-ADDRESS, because aion/http-client then knows
whether a failure came before the connection was made; for a GET sent the usual way it cannot tell."
  (let ((url (%server-url provider path)))
    (flet ((ask (address)
             (handler-case
                 (let ((response (http:send-request
                                  (apply #'http:make-request
                                         :method :get :url url :connect-address address
                                         :connect-timeout *status-seconds*
                                         :read-timeout *status-seconds*
                                         (llm:local-request-arguments url t))
                                  '())))
                   (values (http:response-status response) (http:response-body response)))
               (http:http-error (c)
                 (cond ((http:http-error-status c))
                       ((eq (http:http-error-phase c) :connect) :no-answer)
                       (t :unknown)))
               (error () :unknown))))
      (dolist (address (%addresses (llm:endpoint-host (llm:provider-endpoint provider))) :no-answer)
        (multiple-value-bind (answer body) (ask address)
          (unless (eq answer :no-answer) (return (values answer body))))))))

(defun %no-model-p (provider)
  "Whether llama-server says it has no model. Started without one, it still answers /health with 200
and then refuses every completion (measured on build 12359). NIL when the list cannot be read, for
example because the server wants a key for it, so that alone does not make a server unready."
  (multiple-value-bind (answer body) (%ask provider "/v1/models")
    (and (eql answer 200)
         (let ((models (%get (ignore-errors (jzon:parse body)) "data")))
           (and (vectorp models) (zerop (length models)))))))

(defmethod backend-status ((backend local-backend))
  "Ask llama-server's /health and /v1/models, which run no model: :READY when it is healthy and has
a model, :NOT-INSTALLED when nothing is listening at its address, and :UNKNOWN otherwise, such as
while it loads its model, when no model is named, or when its address is not on this machine."
  (let ((provider (handler-case (%provider backend)
                    (cnd:missing-provider-setting ()
                      (return-from backend-status
                        (make-status :unknown :note "No local model is named. Set PRAXEON_LLAMA_CPP_MODEL.")))
                    ;; A URL that does not parse is a plain ERROR, whose text need not be shown.
                    (error ()
                      (return-from backend-status
                        (make-status :unknown :note "The local model's settings are not valid."))))))
    (if (not (llm:endpoint-loopback-p (ignore-errors (llm:provider-endpoint provider))))
        (make-status :unknown :note "Its address is not on this machine, so it is not a local model.")
        (case (%ask provider "/health")
          (200 (if (%no-model-p provider)
                   (make-status :unknown :note "llama-server is running without a model. Start it with the model to use.")
                   (make-status :ready)))
          (:no-answer (make-status :not-installed :note "Start llama-server with the model to use."))
          (503 (make-status :unknown :note "llama-server is still loading its model."))
          (t (make-status :unknown :note "llama-server did not say that it is ready."))))))

;;; --- the models (#1546) -------------------------------------------------------------------------

(defmethod list-models ((backend local-backend) &key refresh)
  "The models llama-server lists at /v1/models: the one it was started with, or several from a server
that switches between them. No model need be named in the environment. An address that is not on
this machine is refused, as it is for a session."
  (declare (ignore refresh))
  (let ((provider (or (local-backend-provider backend)
                      (make-instance 'llm:openai-compatible :impl "llama-cpp" :stay-local t
                                                            :model nil))))
    (flet ((refuse (type detail) (error type :backend (backend-name backend) :detail detail)))
      (unless (llm:endpoint-loopback-p (ignore-errors (llm:provider-endpoint provider)))
        (refuse 'backend-error "the local model's address is not on this machine"))
      (handler-case (list-models provider)
        (cnd:provider-request-failed (c)
          (let ((status (cnd:provider-request-failed-status c)))
            (cond ((eql status 401) (refuse 'backend-not-logged-in "llama-server refused the API key"))
                  (status (refuse 'backend-error (format nil "llama-server answered ~A" status)))
                  ((eq :no-answer (%ask provider "/health"))
                   (refuse 'backend-not-installed "nothing is listening at the local model's address"))
                  (t (refuse 'backend-error "llama-server did not answer")))))
        (http:stay-local-refused ()
          (refuse 'backend-error "llama-server redirected the request to another machine, and it was not followed"))))))

;;; --- a session ------------------------------------------------------------------------------

(defclass local-session ()
  ((backend :initarg :backend :reader %session-backend)
   (agent :initarg :agent :reader %session-agent)
   (clients :initarg :clients :reader %session-clients)
   (max-turns :initarg :max-turns :reader %session-max-turns)
   (id :initarg :id :reader %session-id)
   (lock :initform (sb-thread:make-mutex :name "local session") :reader %session-lock)
   (made-directory :initarg :made-directory :reader %session-made-directory)
   ;; Guards CANCEL and CLOSED. LOCK is held for a whole turn, so it cannot guard them.
   (state-lock :initform (sb-thread:make-mutex :name "local session state")
               :reader %session-state-lock)
   (cancel :initform nil :accessor %session-cancel)
   (closed :initform nil :accessor %session-closed))
  (:documentation "A session on a local model: a praxeon agent, whose history is the conversation,
and a client for each of the app's MCP servers."))

(defmethod session-backend ((session local-session))
  (%session-backend session))

(defmethod session-id ((session local-session))
  (%session-id session))

(defun %refuse-option (backend option detail)
  (error 'backend-option-unsupported :backend (backend-name backend) :option option :detail detail))

(defun %check-server (server)
  (destructuring-bind (&key name command environment) server
    (declare (ignore environment))
    (unless (and (stringp name) (consp command) (every #'stringp command))
      (error "open-session: an MCP server needs :name, a string, and :command, a list of strings"))))

(defun %server-client (server directory)
  "A client for SERVER, one of OPEN-SESSION's MCP-SERVERS. It is started when first used."
  (destructuring-bind (&key name command environment) server
    (mcp:make-client (mcp:make-connection :name (format nil "mcp__~A" name) :command command
                                          :directory directory :environment environment))))

(defun %grant-allowed (agent client allowed)
  "Give AGENT the tools of CLIENT's server that ALLOWED names. Returns the names it matched."
  (let ((connection (mcp:client-connection client))
        (matched '()))
    (flet ((allowed-p (tool)
             ;; MEANS-NAME cuts a long name, so the uncut one is accepted too.
             (let* ((name (mcp:tool-name tool))
                    (found (intersection (list (mcp:means-name connection name)
                                               (format nil "~A__~A" (mcp:connection-name connection) name))
                                         allowed :test #'string=)))
               (setf matched (append found matched))
               found)))
      (mcp:grant-tools agent client :tools (remove-if-not #'allowed-p (mcp:list-tools client))
                                    :only :all))
    matched))

(defun %fresh-directory ()
  (ensure-directories-exist
   (merge-pathnames (format nil "praxeon-local-~36R/" (random (expt 36 10) (make-random-state t)))
                    (uiop:temporary-directory))))

(defun %end-clients (clients made-directory)
  (dolist (client clients) (ignore-errors (mcp:close-client client)))
  (when made-directory (ignore-errors (uiop:delete-empty-directory made-directory))))

(defmethod open-session ((backend local-backend)
                         &key directory system-prompt append-system-prompt mcp-servers
                              allowed-tools model json-schema resume max-turns)
  "Options this backend does not have: JSON-SCHEMA, and RESUME, because a conversation is kept only
in its session. There is no system prompt of its own to append to, so APPEND-SYSTEM-PROMPT is the
system prompt. DIRECTORY is where the MCP servers run. When it is NIL they run in a new empty one,
which CLOSE-SESSION deletes if it is still empty. Every server is started here, so one that cannot
start ends OPEN-SESSION rather than a later turn. A name in ALLOWED-TOOLS that is no tool of the
servers is refused: the model would never be offered it."
  (when (and system-prompt append-system-prompt)
    (%refuse-option backend :append-system-prompt "give :system-prompt or :append-system-prompt, not both"))
  (when json-schema
    (%refuse-option backend :json-schema "a local model's session does not take a JSON schema"))
  (when resume
    (%refuse-option backend :resume "a local model's conversation is not kept after its session"))
  (unless (and (listp allowed-tools) (every #'stringp allowed-tools))
    (error "open-session: :allowed-tools must be a list of tool names"))
  (mapc #'%check-server mcp-servers)
  (let ((status (backend-status backend)))
    (unless (eq (status-state status) :ready)
      (error (if (eq (status-state status) :not-installed) 'backend-not-installed 'backend-error)
             :backend (backend-name backend) :detail (status-note status))))
  (let* ((provider (%provider backend model))
         (agent (actor:make-agent :name (backend-name backend) :provider provider
                                  :history-budget *history-budget*
                                  :system-prompt (or system-prompt append-system-prompt "")))
         (clients '())
         (matched '())
         (made (and mcp-servers (null directory) (%fresh-directory)))
         (directory (or directory made))
         (opened nil))
    (unwind-protect
         (progn
           (dolist (server mcp-servers)
             (let ((client (%server-client server directory)))
               (push client clients)
               (handler-case (setf matched (append (%grant-allowed agent client allowed-tools) matched))
                 ((or mcp:mcp-error cnd:tool-error-result) ()
                   (error 'backend-mcp-servers-not-started
                          :backend (backend-name backend) :servers (list (getf server :name))
                          :detail "one of the app's MCP servers did not start or did not list its tools")))))
           (let ((unknown (set-difference allowed-tools matched :test #'string=)))
             (when unknown
               (%refuse-option backend :allowed-tools
                               (format nil "no MCP server of the session has ~{~A~^, ~}"
                                       (reverse unknown)))))
           (let ((session (make-instance 'local-session
                                         :backend backend :agent agent :clients (reverse clients)
                                         :made-directory made
                                         :max-turns (or max-turns *max-turns*)
                                         :id (format nil "local-~36R"
                                                     (random (expt 36 12) (make-random-state t))))))
             (log:info "praxeon/agent-backend: session started" :backend (backend-name backend)
                                                                 :servers (length clients))
             (evt:emit :backend-session :backend (backend-name backend)
                                        :session-id (session-id session)
                                        :model (llm:model-of provider))
             (setf opened t)
             session))
      (unless opened (%end-clients clients made)))))

;;; --- a turn ---------------------------------------------------------------------------------

(defun %fail (session reason detail)
  (error 'backend-turn-failed :backend (backend-name (%session-backend session))
                              :reason reason :detail detail))

(defparameter +unfinished+ "(This turn ended before it had an answer.)"
  "What a turn that failed or was cancelled leaves as its answer in the conversation.")

(defparameter +dropped-result+ "(This result was too long for the model and was left out.)"
  "What takes the place of a tool result the server refused for its size.")

(defun %too-long-p (condition)
  "Whether CONDITION, a PROVIDER-REQUEST-FAILED, says the request was longer than the model's context.
llama-server says so with the type (build 12359), OpenAI's API and servers like it with the code."
  (or (equal "exceed_context_size_error" (cnd:provider-request-failed-error-type condition))
      (equal "context_length_exceeded" (cnd:provider-request-failed-error-code condition))))

(defun %drop-refused (agent before)
  "Take what the server refused for its size out of AGENT's history, which had BEFORE messages when the
turn started, so that the next turn does not send it again. That is the last step's tool results, each
of which +DROPPED-RESULT+ replaces, because the calls were made. In a turn with none it is the user's
message."
  (let* ((history (actor:agent-history agent))
         (end (first (last (nthcdr before history))))
         (content (and end (getf end :content))))
    (flet ((result-p (part) (eq :tool-result (getf part :type))))
      (setf (actor:agent-history agent)
            (if (and (listp content) (some #'result-p content))
                (append (butlast history)
                        (list (llm:msg (getf end :role)
                                       (mapcar (lambda (part)
                                                 (if (result-p part)
                                                     (llm:tool-result-part (getf part :tool-use-id)
                                                                           +dropped-result+
                                                                           (getf part :is-error))
                                                     part))
                                               content))))
                (subseq history 0 (min before (length history))))))))

(defun %settle-history (agent before)
  "Leave AGENT's history with an answer after a turn that did not finish. BEFORE is how many
messages it had when the turn started. RUN-TURN records the user's message, and any tool calls and
their results, before it has an answer, so a turn that failed would leave two user messages in a row,
which some models' chat templates refuse, and every later turn would fail. The message and the tool
results stay, because what the tools did has happened, and +UNFINISHED+ takes the answer's place. A
step whose tool calls have no results is dropped. A turn that finished is left as it is."
  (let* ((history (actor:agent-history agent))
         (end (first (last (nthcdr before history)))))
    (flet ((calls-p (message)
             (let ((content (getf message :content)))
               (and (equal "assistant" (getf message :role)) (listp content)
                    (find :tool-use content :key (lambda (part) (getf part :type)))))))
      (when (and end (calls-p end))
        (setf history (butlast history)
              end (first (last (nthcdr before history)))))
      (unless (or (null end) (equal "assistant" (getf end :role)))
        (setf history (append history (list (llm:msg "assistant" +unfinished+)))))
      (setf (actor:agent-history agent) history))))

(defun %start-turn (session cancel)
  "Make CANCEL the handle of the turn that is starting, or refuse when SESSION is closed. Under one
hold of the state lock, so CLOSE-SESSION either sees the handle or is seen here."
  (unless (sb-thread:with-mutex ((%session-state-lock session))
            (unless (%session-closed session) (setf (%session-cancel session) cancel)))
    (%fail session :exited "the session is closed")))

(defmethod send-turn ((session local-session) text)
  (check-type text string)
  (sb-thread:with-mutex ((%session-lock session))
    (let ((name (backend-name (%session-backend session)))
          (started (get-internal-real-time))
          (cancel (actor:make-turn-cancel))
          (observer evt:*observer*)
          (max-turns (%session-max-turns session))
          (before (length (actor:agent-history (%session-agent session))))
          (steps 0) (input nil) (output nil) (cache-read nil))
      (%start-turn session cancel)
      (flet ((observe (event)
               (case (evt:event-type event)
                 (:deliberating (incf steps))
                 (:usage
                  (flet ((add (total key)
                           (let ((n (evt:event-get event key)))
                             (if n (+ (or total 0) n) total))))
                    (setf input (add input :input)
                          output (add output :output)
                          cache-read (add cache-read :cache-read)))))
               (when observer (funcall observer event)))
             (note (failed)
               (log:info "praxeon/agent-backend: turn"
                         :backend name :steps steps :error failed
                         :ms (round (* 1000 (- (get-internal-real-time) started))
                                    internal-time-units-per-second))))
        (unwind-protect
             (multiple-value-bind (answer outcome)
                 (handler-case
                     (evt:with-observer (#'observe)
                       ;; NIL, so that a policy of an enclosing turn does not decide for this one.
                       (actor:run-turn (%session-agent session) text
                                       :max-steps max-turns :cancel cancel :on-hold nil))
                   (cnd:provider-request-failed (c)
                     (note t)
                     (let ((status (cnd:provider-request-failed-status c)))
                       (cond ((eql status 401)
                              (error 'backend-not-logged-in :backend name
                                                            :detail "llama-server refused the API key"))
                             ((%too-long-p c)
                              (%drop-refused (%session-agent session) before)
                              (%fail session :too-long "the conversation is longer than the model's context; the message or tool results that did not fit were dropped"))
                             (t
                              (%fail session :api-error
                                     (format nil "llama-server ~:[did not answer~;answered ~:*~A~]" status))))))
                   (cnd:output-truncated ()
                     (note t)
                     (%fail session :error "the answer was cut off at the output limit"))
                   (cnd:deliberation-failure ()
                     (note t)
                     (if (>= steps max-turns)
                         (%fail session :max-turns "the turn used all of its model calls")
                         (%fail session :error "the turn ended without an answer")))
                   (http:stay-local-refused ()
                     (note t)
                     (%fail session :api-error "llama-server redirected the request to another machine, and it was not followed"))
                   ;; Every failure of a turn is a BACKEND-ERROR (the protocol's rule). What is left
                   ;; is a reply that is not in the shape praxeon reads, such as a malformed tool
                   ;; call. Its text can repeat the prompt, so only its type is given.
                   (error (c)
                     (note t)
                     (%fail session :error (format nil "the turn failed: ~(~A~)" (type-of c)))))
               (note (and outcome t))
               (when (eq outcome :cancelled)
                 (%fail session :cancelled "the turn was cancelled"))
               (make-turn-result :text (or answer "") :session-id (session-id session)
                                 :input input :output output :cache-read cache-read
                                 :steps steps))
          (%settle-history (%session-agent session) before)
          (sb-thread:with-mutex ((%session-state-lock session))
            (setf (%session-cancel session) nil)))))))

(defmethod session-open-p ((session local-session))
  (not (sb-thread:with-mutex ((%session-state-lock session)) (%session-closed session))))

(defmethod cancel-session-turn ((session local-session))
  "Close the connection of the model call in progress, so llama-server stops generating. A tool
call in progress finishes first. The session stays open and can take another turn."
  (let ((cancel (sb-thread:with-mutex ((%session-state-lock session)) (%session-cancel session))))
    (when cancel (actor:cancel-turn cancel)))
  session)

(defmethod close-session ((session local-session))
  "Stop the turn in progress, if there is one, and the session's MCP servers. A turn waiting for that
one is refused rather than run. This waits for a tool call in progress to end, which can take up to
PRAXEON/MCP's limit for a call, so that no server is stopped in the middle of what a tool does. Call it
on another thread when that wait matters."
  (let ((open (sb-thread:with-mutex ((%session-state-lock session))
                (and (not (%session-closed session)) (setf (%session-closed session) t)))))
    (cancel-session-turn session)
    ;; Wait for the turn in progress, which may be using the servers.
    (sb-thread:with-mutex ((%session-lock session))
      (when open (%end-clients (%session-clients session) (%session-made-directory session)))))
  session)
