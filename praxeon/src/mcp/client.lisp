;;;; client.lisp --- connections, the two protocol eras, tools, and granting them to agents

(cl:in-package #:praxeon/mcp)

(defparameter +protocol-version+ "2026-07-28"
  "The revision of the MCP specification this client targets, read at modelcontextprotocol.io
on 2026-10-03. Requests in this revision carry their version and the client's identity in
`_meta', with no handshake.")

(defparameter +legacy-protocol-versions+ '("2025-11-25" "2025-06-18" "2025-03-26")
  "The earlier revisions this client speaks when a server does not understand the current one.
They open a session with `initialize'. The first is the one the client offers.")

(defparameter +modern-error-codes+ '(-32020 -32021 -32022)
  "The JSON-RPC error codes the 2026-07-28 revision defines: HeaderMismatch,
MissingRequiredClientCapability and UnsupportedProtocolVersion. A 400 carrying one of these
comes from a server that speaks the current revision.")

(defparameter *client-name* "praxeon"
  "The name this client gives servers in clientInfo.")

(defparameter *client-version* "0.1"
  "The version this client gives servers in clientInfo.")

(defparameter *max-description-characters* 2000
  "The most characters of a tool's description that are registered with a means. A server's
description is untrusted and reaches the model on every turn, so its length is bounded.")

;;; --- conditions ------------------------------------------------------------------------

(define-condition mcp-error (error) ()
  (:documentation "The root of the errors praxeon/mcp signals that are not reported to the
model as a tool's error."))

(define-condition request-failed (cnd:tool-error-result)
  ((connection :initarg :connection :reader request-failed-connection)
   (code :initarg :code :initform nil :reader request-failed-code))
  (:documentation "A request to an MCP server failed: it timed out, the connection failed, or
the server answered with a JSON-RPC error (CODE) or an HTTP status it should not have. Inside a
turn the model is told TEXT, which names the connection and the code and never repeats what
the server said, and the turn goes on."))

(define-condition tool-error (cnd:tool-error-result)
  ((connection :initarg :connection :reader tool-error-connection)
   (tool :initarg :tool :reader tool-error-tool))
  (:documentation "A tool answered with a result whose isError is set. TEXT is the result's
text, which the model sees as an error result so that it can try again."))

(define-condition authorization-required (condition)
  ((connection :initarg :connection :reader authorization-required-connection)
   (principal :initarg :principal :reader authorization-required-principal)
   (challenge :initarg :challenge :initform nil :reader authorization-required-challenge))
  (:documentation "Signalled, with SIGNAL, when a call needs a user to sign in: the server
answered 401, or a connection whose tokens are per user was called with no principal.
CHALLENGE is the 401's WWW-Authenticate value, when there was one.

Not an error, so ACT's handler does not catch it and an app's HANDLER-BIND around RUN-TURN
sees it. An app handler can record it, or leave the turn. When nothing leaves, the call fails
with SIGN-IN-NEEDED."))

(define-condition sign-in-needed (cnd:tool-error-result)
  ((connection :initarg :connection :reader sign-in-needed-connection))
  (:documentation "The call failed because a user has to sign in to the connection first. The
model's text names the connection and asks it to tell the user; it carries no URL."))

(define-condition %current-revision-after-all (error) ()
  (:documentation "Internal: the legacy handshake was answered with a current-revision error, so
the server speaks the current revision and the legacy fallback was wrong."))

(define-condition tool-name-conflict (mcp-error)
  ((names :initarg :names :reader tool-name-conflict-names))
  (:report (lambda (c s)
             (format s "praxeon/mcp: these means names are already taken or repeated: ~{~A~^, ~}"
                     (tool-name-conflict-names c))))
  (:documentation "GRANT-TOOLS would have registered a means under a name the agent already
has, or two tools under one name. Nothing was registered."))

;;; --- connections and clients -----------------------------------------------------------

(defstruct (connection (:constructor %make-connection
                           (&key name url command directory environment stderr restart
                                 token-source per-user timeout call-timeout max-body-bytes tasks
                                 task-lifetime task-backoff-cap elicitation input-timeout
                                 on-elicitation input-rounds)))
  "An MCP server the app connects to, as data. MAKE-CONNECTION makes one.

NAME is a short identifier: it prefixes the tool names an agent sees, and it appears in logs.
URL is the server's MCP endpoint, for a server over Streamable HTTP. COMMAND, DIRECTORY,
ENVIRONMENT, STDERR and RESTART describe a local server over stdio instead (stdio.lisp). TOKEN-SOURCE is where a request's bearer token comes from:
NIL for none; a function of (CONNECTION PRINCIPAL) returning a token string or NIL; or an object
with a TOKEN-FOR method, and optionally a TOKEN-REFUSED method that gives a new token after the
server refuses one, such as the one OAUTH-TOKEN-SOURCE makes from an aion/oauth broker. PER-USER is true when the token belongs to a user: a
call with no principal is then refused before anything is sent. TIMEOUT is the most seconds a
request may take, and CALL-TIMEOUT the most a tool call may take. MAX-BODY-BYTES bounds a
reply. TASKS is true to declare the MCP Tasks extension, so the server may answer a tool call
with a task that POLL-TASKS follows after the turn has ended (#532); it applies to servers on the
current revision only. TASK-LIFETIME is the most seconds the client follows a task whose server
gives it no time-to-live (a ttlMs of null), counted from when the client received it; one day by
default. A task still not finished then is polled once more and finishes as :EXPIRED.
TASK-BACKOFF-CAP is the most seconds between polls of a task whose polls keep failing; five
minutes by default. The wait after a failed poll doubles with each consecutive failure, from the
task's poll interval up to this cap, and a poll that succeeds resets it. Both are positive
integers; anything else is refused here, before a task can start.

ELICITATION lists the elicitation modes the app can present, :FORM and :URL, and declares the
elicitation client capability for them, so a server on the current revision may ask a task for
the user's input (#563); NIL, the default, declares none, and a task that asks anyway is
cancelled. INPUT-TIMEOUT is the most seconds an input request may wait for the app's answer
before POLL-TASKS answers it cancel; ten minutes by default, a positive integer.

ON-ELICITATION is a function the client calls when an ordinary tools/call, resources/read or
prompts/get answers input_required (#626): with a plist describing one elicitation request, it
returns the action and, for :ACCEPT to a form request, the content, and the client retries the
request with the answers. Nothing bounds how long the handler takes, since CALL-TIMEOUT applies to
each request: an app that asks a person bounds the wait itself. It needs ELICITATION. INPUT-ROUNDS is the most retries one call makes
before it fails; three by default, a positive integer. See %REQUEST-ANSWERING-INPUT."
  (name "" :type string)
  (url "" :type string)
  (command nil :type list)
  (directory nil)
  (environment nil)
  (stderr nil)
  (restart t)
  (token-source nil)
  (per-user nil)
  (timeout 30)
  (call-timeout 120)
  (max-body-bytes (* 8 1024 1024))
  (tasks nil)
  (task-lifetime (* 24 60 60) :type (integer 1))
  (task-backoff-cap (* 5 60) :type (integer 1))
  (elicitation nil :type list)
  (input-timeout (* 10 60) :type (integer 1))
  (on-elicitation nil)
  (input-rounds 3 :type (integer 1)))

(defparameter +stdio-environment+
  #+win32 '("APPDATA" "COMSPEC" "HOMEDRIVE" "HOMEPATH" "LOCALAPPDATA" "PATH" "PATHEXT"
            "PROCESSOR_ARCHITECTURE" "PROGRAMDATA" "PROGRAMFILES" "PROGRAMFILES(X86)"
            "PROGRAMW6432" "SYSTEMDRIVE" "SYSTEMROOT" "TEMP" "USERNAME" "USERPROFILE" "WINDIR")
  #-win32 '("HOME" "LOGNAME" "PATH" "SHELL" "TERM" "USER" "LANG" "TMPDIR")
  "The variables of this process's environment that a local server's process is given, with the
connection's ENVIRONMENT added, unless ENVIRONMENT is :INHERIT. They are the lists the MCP
TypeScript SDK passes to the servers it starts (DEFAULT_INHERITED_ENV_VARS in
packages/client/src/client/stdio.ts), so a server written for that SDK finds what it expects,
and on Linux and macOS also LANG and TMPDIR. None holds a secret; on macOS, TMPDIR is the only
place a process learns its per-user temporary directory. A value that starts with \"()\", an
exported bash function, is not passed (#604).")

(defun make-connection (&key name url command directory environment stderr (restart t)
                             token-source per-user (timeout 30) (call-timeout 120)
                             (max-body-bytes (* 8 1024 1024)) tasks
                             (task-lifetime (* 24 60 60)) (task-backoff-cap (* 5 60))
                             elicitation (input-timeout (* 10 60))
                             on-elicitation (input-rounds 3))
  "A CONNECTION to an MCP server: over Streamable HTTP at URL, or a local server over stdio
started with COMMAND. Both together are refused.

For a server over HTTP, TOKEN-SOURCE and PER-USER say where a request's bearer token comes from,
as the CONNECTION documentation describes.

For a local server, COMMAND is a list: the program, found on PATH, and its arguments, all
strings. The client starts it at the first request and talks to it over its stdin and stdout
(2026-07-28, \"stdio\").
- DIRECTORY is the directory it runs in; NIL for this process's.
- ENVIRONMENT is an alist of (NAME . VALUE) strings. The server's process gets those, plus only
  the variables +STDIO-ENVIRONMENT+ names from this process's environment: the MCP TypeScript
  SDK's lists, and on Linux and macOS also LANG and TMPDIR. A local server is often
  someone else's code, and this process may hold keys for other services, so a variable the
  server needs, such as its API key, is passed here by name. ENVIRONMENT :INHERIT gives the
  server this process's whole environment instead.
- STDERR is NIL to discard what the server writes to its stderr, or a pathname to append it to.
  The client does not read it, and the log never contains it.
- RESTART is true, the default, to start the server again at the next request after it exits
  unexpectedly, at most 3 times in any 60 seconds. With RESTART NIL, once the server has exited
  every request fails as not run until the app closes the client and makes another.
The specification says a server over stdio takes its credentials from its environment, so
TOKEN-SOURCE and PER-USER are refused with COMMAND. One process serves every principal: an app
that needs a server process per user makes a connection per user.

TIMEOUT, CALL-TIMEOUT, MAX-BODY-BYTES, TASKS, TASK-LIFETIME, TASK-BACKOFF-CAP, ELICITATION,
INPUT-TIMEOUT, ON-ELICITATION and INPUT-ROUNDS apply to both; see CONNECTION. For a local server MAX-BODY-BYTES bounds each line
it writes."
  (flet ((refuse (control &rest arguments)
           (error "praxeon/mcp: make-connection ~A: ~?" name control arguments)))
    (cond ((and url command) (refuse "takes :url or :command, not both."))
          (command
           (unless (and (consp command) (every #'stringp command))
             (refuse ":command is a list of strings: the program and its arguments."))
           (when (or token-source per-user)
             (refuse "a local server over stdio takes its credentials from its environment, so :token-source and :per-user are not used with :command."))
           (unless (or (eq environment :inherit)
                       (and (listp environment)
                            (every (lambda (e) (and (consp e) (stringp (car e)) (stringp (cdr e))))
                                   environment)))
             (refuse ":environment is :inherit or an alist of (name . value) strings."))
           (unless (or (null stderr) (pathnamep stderr) (stringp stderr))
             (refuse ":stderr is NIL or a pathname.")))
          (t
           (when (or directory environment stderr)
             (refuse ":directory, :environment and :stderr apply only to a :command."))
           ;; #1459: a server that offline mode does not allow fails when the connection is made.
           (when url (llm:check-offline-url url))))
    (unless (and (listp elicitation)
                 (every (lambda (m) (member m '(:form :url))) elicitation)
                 (= (length elicitation) (length (remove-duplicates elicitation))))
      (refuse ":elicitation is a list of the modes :form and :url, each at most once."))
    (unless (typep input-timeout '(integer 1))
      (refuse ":input-timeout is a positive number of seconds."))
    (when on-elicitation
      ;; As observe.lisp checks its callables: FBOUNDP is also true of a macro or a special
      ;; operator, which FUNCALL cannot call (Copilot's review of #643).
      (unless (or (functionp on-elicitation)
                  (and (symbolp on-elicitation) (fboundp on-elicitation)
                       (not (macro-function on-elicitation))
                       (not (special-operator-p on-elicitation))))
        (refuse ":on-elicitation is a function."))
      (unless elicitation
        (refuse ":on-elicitation needs :elicitation, the modes the app can present; without it a server must not ask, and the handler is never called.")))
    (unless (typep input-rounds '(integer 1))
      (refuse ":input-rounds is a positive number of retries.")))
  (%make-connection :name (or name "") :url (or url "") :command command :directory directory
                    :environment environment :stderr stderr :restart restart
                    :token-source token-source :per-user per-user :timeout timeout
                    :call-timeout call-timeout :max-body-bytes max-body-bytes :tasks tasks
                    :task-lifetime task-lifetime :task-backoff-cap task-backoff-cap
                    :elicitation elicitation :input-timeout input-timeout
                    :on-elicitation on-elicitation :input-rounds input-rounds))

(defstruct (client (:constructor %make-client (connection task-store)))
  "One connection's protocol state. ERA is NIL until the first request finds out, then :MODERN
or :LEGACY. PROTOCOL-VERSION is the version in use. SESSIONS maps a principal to its legacy
session: (SESSION-ID . VERSION). TASK-STORE keeps the tasks the server started (#532)."
  connection
  task-store
  (era nil)
  (protocol-version nil)
  (sessions (make-hash-table :test #'equal))
  (lock (sb-thread:make-mutex :name "praxeon/mcp client"))
  (next-id 0 :type sb-ext:word)
  ;; Requests given up at their deadline whose threads are still running (%SEND-WITHIN).
  (abandoned 0 :type sb-ext:word)
  ;; A local server over stdio (stdio.lisp): its running process, the times it was started
  ;; again in the last minute, and whether the app has closed the client.
  (child nil)
  (restarts '())
  (closed nil)
  ;; agent -> (name . means-entry) for each means GRANT-TOOLS registered on it, for
  ;; REVOKE-TOOLS. Weak on the agent, so a client does not keep an agent alive.
  (grants (make-hash-table :test #'eq :weakness :key :synchronized t)))

(defun make-client (connection &key (task-store (make-memory-task-store)))
  "A client for CONNECTION. It sends nothing until it is first used. TASK-STORE keeps the tasks
the server starts when the connection declares :TASKS (#532); the default keeps them in this
process, so an app whose tasks must survive a restart passes its own store. A store that lacks
a method for any of the six task-store functions is refused here, so a missing method cannot
fail a poll after the store has recorded part of it."
  (check-type connection connection)
  (let ((missing (%store-lacks task-store)))
    (when missing
      (error "praxeon/mcp: the task store ~S has no method for ~{~(~A~)~^, ~}." task-store missing)))
  (%make-client connection task-store))

(defun %store-lacks (store)
  "The names of the task-store functions that have no primary method for STORE as their first
argument. A method on T does not count, nor does an :AROUND, :BEFORE or :AFTER method, because
none of them is a store's implementation of the function."
  (remove-if (lambda (name)
               (some (lambda (method)
                       (let ((specializer (first (sb-mop:method-specializers method))))
                         (and (null (method-qualifiers method))
                              (not (eq specializer (find-class t)))
                              (if (typep specializer 'sb-mop:eql-specializer)
                                  (eql store (sb-mop:eql-specializer-object specializer))
                                  (typep store specializer)))))
                     (sb-mop:generic-function-methods (fdefinition name))))
             '(save-task update-task finish-task announce-task due-tasks remove-task)))

;;; --- one HTTP exchange -----------------------------------------------------------------

(defun %next-id (client)
  (sb-ext:atomic-incf (client-next-id client)))

(defvar *answering-input* nil
  "True while %REQUEST-ANSWERING-INPUT sends a request: %RESULT-OF then returns an
input_required result for it to answer, rather than failing the call (#626).")

(defvar *call-may-run* nil
  "True while a tools/call is in flight. A failure then may have come after the tool ran, so
the model is told the outcome is unknown, and nothing retries the call (#527).")

(defun %request-failed (client control arguments &key code (outcome :error))
  "Fail the request with REQUEST-FAILED, telling the model CONTROL formatted with ARGUMENTS."
  (let ((name (connection-name (client-connection client))))
    (log:info "praxeon/mcp: request failed" :connection name :code code :outcome outcome)
    (error 'request-failed
           :connection name :code code :outcome outcome
           :text (format nil "The MCP connection ~A failed: ~?" name control arguments))))

(defvar *in-flight-method* nil
  "The method of the POST being sent or read, so that only a failure of the tools/call POST
itself, not of a handshake before it, counts as a tool that may have run.")

(defun %failed-in-flight (client control arguments)
  "Fail a request that may have reached the server. For a tool call this means the tool may
have run, so the model is told the outcome is unknown and is asked not to call it again before
checking with the user."
  (if (and *call-may-run* (equal *in-flight-method* "tools/call"))
      (%request-failed client "~?~%The tool may have run; its outcome is unknown. Do not call it again before checking with the user."
                       (list control arguments) :outcome :unknown)
      (%request-failed client control arguments)))

(defvar *sign-in-told* nil
  "True while polling a task whose previous poll already told the app that its principal must
sign in. %REQUIRE-SIGN-IN then fails the request without signalling AUTHORIZATION-REQUIRED or
emitting :SIGN-IN-REQUIRED again, so the app hears once per run of failed polls (#565).")

(defun %require-sign-in (client principal challenge)
  "Let the app know that PRINCIPAL must sign in, unless *SIGN-IN-TOLD*, then fail the call."
  (let ((name (connection-name (client-connection client))))
    (unless *sign-in-told*
      (signal 'authorization-required :connection name :principal principal :challenge challenge)
      (evt:emit :sign-in-required :connection name :principal principal)
      (log:info "praxeon/mcp: sign-in required" :connection name))
    (error 'sign-in-needed
           :connection name :outcome :not-run
           :text (format nil "The connection ~A needs the user to sign in before its server can be used. Ask the user to sign in."
                         name))))

(defgeneric token-for (source connection principal)
  (:documentation "The bearer token SOURCE gives for PRINCIPAL's calls to CONNECTION, or NIL to
send none. A function is a source: it is called with CONNECTION and PRINCIPAL."))

(defgeneric token-refused (source connection principal token challenge)
  (:documentation "The server refused TOKEN, with a 401 or 403 whose WWW-Authenticate value is
CHALLENGE. Return a different token to retry the request with once, or NIL to give up, after
which the user must sign in. The default gives up."))

(defmethod token-for ((source null) connection principal)
  (declare (ignore connection principal))
  nil)

(defmethod token-for ((source function) connection principal)
  (funcall source connection principal))

(defmethod token-refused (source connection principal token challenge)
  (declare (ignore source connection principal token challenge))
  nil)

(defvar *sent-token* nil
  "The token the last POST of the current request carried, so that a 401 can be answered by
asking the source for another.")

(defvar *token-override* nil
  "(CLIENT PRINCIPAL TOKEN) while the one retry after a refused token runs: TOKEN is what
TOKEN-REFUSED returned, and %TOKEN returns it only for that client and principal. A request
for another client or another principal made meanwhile, say by a handler of a condition the
retry signals, gets its token from its own source.")

(define-condition %handshake-refused (error)
  ((response :initarg :response :reader %handshake-refused-response))
  (:documentation "Internal: the legacy `initialize' was answered 401 or 403. %SEND hands the
response back to %REQUEST, so the refused-token retry applies to the handshake as well."))

(defun %token (client principal)
  (let ((connection (client-connection client)))
    (when (and (connection-per-user connection) (null principal))
      (%require-sign-in client nil nil))
    (when (and *token-override* (eq (first *token-override*) client)
               (equal (second *token-override*) principal))
      (return-from %token (third *token-override*)))
    (handler-case (token-for (connection-token-source connection) connection principal)
      ;; Offline mode's refusal says which host and which setting, so the app sees it (#1459).
      (cnd:offline-host-refused (c) (error c))
      (error ()
        ;; A token source that fails, say one that could not reach its authorization server to
        ;; refresh, fails the call without running it rather than ending the turn.
        (%request-failed client "its token could not be obtained." '() :outcome :not-run)))))

(defun %post (client body headers principal timeout)
  "POST BODY, a JSON-RPC message as a hash table, with HEADERS and the token for PRINCIPAL.
Returns the response. A failed connection or a timeout fails the call. While PRAXEON_OFFLINE is
on, a server whose host is not allowed signals PRAXEON/CONDITIONS:OFFLINE-HOST-REFUSED before a
token is fetched or anything is sent (#1459)."
  (llm:check-offline-url (connection-url (client-connection client)))
  (let* ((connection (client-connection client))
         (token (setf *sent-token* (%token client principal)))
         (method (setf *in-flight-method* (gethash "method" body)))
         (request (http:make-request
                   :method :post :url (connection-url connection)
                   :headers (append (list (cons "Content-Type" "application/json")
                                          (cons "Accept" "application/json, text/event-stream"))
                                    (when token (list (cons "Authorization"
                                                            (format nil "Bearer ~A" token))))
                                    headers)
                   :content (jzon:stringify body)
                   :connect-timeout (min timeout 10)
                   :read-timeout timeout
                   ;; A request that carries a token is never forwarded to another host.
                   :follow-redirects nil
                   :max-body-bytes (connection-max-body-bytes connection))))
    (handler-case (%send-within client request (1+ timeout) method)
      (http:response-too-large ()
        (%failed-in-flight client "its reply was larger than ~D bytes."
                           (list (connection-max-body-bytes connection))))
      (%deadline-passed ()
        (%failed-in-flight client "it did not answer within ~D seconds." (list (1+ timeout))))
      (http:http-error ()
        (%failed-in-flight client "it did not answer within ~D seconds, or the connection failed."
                           (list timeout))))))

(define-condition %deadline-passed (http:http-error) ()
  (:documentation "Internal: %SEND-WITHIN gave up on a request at its deadline."))

(defparameter *max-abandoned-requests* 8
  "How many requests on one client may be given up at their deadline and still be running before
the client refuses new ones. At this many, it refuses new requests, as not run, until some of
them finish, so a server that keeps streaming past every timeout cannot make the client hold one
thread per call without bound. The bound is per client. Calls made at the same moment can each
pass the check before any of them is counted, so concurrent calls can go a few past it.")

(defun %send-within (client request seconds method)
  "Send REQUEST and return its response, or signal HTTP-ERROR when it has not finished within
SECONDS (%DEADLINE-PASSED when the deadline, not the transport, ended the wait).

The transport's own read timeout is not relied on alone. On Windows, dexador's WinHTTP
backend let a request to a server that answered after 3 seconds succeed under a 1-second read
timeout (#530's Windows leg, #537), and on every platform a server that sends a keep-alive line
every so often keeps a read timeout from firing. The request runs on its own thread, and this
gives up on it at the deadline.

A request given up this way keeps running on its thread, with its connection open, until the
server finishes or the transport ends it. Nothing sends it again. CLIENT counts such threads.
Each one, however it ends, takes itself off the count and logs how the request ended, with the
caller's log context, and at *MAX-ABANDONED-REQUESTS* still running the client refuses new
requests.

The thread sees the caller's AION/LOG:*CONTEXT* and, otherwise, the global values of special
variables. That holds for aion/http-client, which reads none, but dexador's own variables, such
as DEX:*DEFAULT-PROXY*, apply here only when they are set globally."
  ;; OFFLINE: REQUEST is built by %POST, the only caller, which checks the connection's URL first.
  (let ((name (connection-name (client-connection client)))
        (context log:*context*))
    (when (>= (client-abandoned client) *max-abandoned-requests*)
      (%request-failed client "~D earlier requests to it are still running after their deadline, so no new request was sent."
                       (list (client-abandoned client)) :outcome :not-run))
    (let* ((none '#:none)
           (state (list :waiting))
           (started (get-internal-real-time))
           (thread (sb-thread:make-thread
                    ;; THREAD-LIFETIME: continuation -- it performs this request for the
                    ;; caller, so it carries the caller's log context and nothing else.
                    (lambda ()
                      (aion/dynamic:unblock-interrupts)
                      (let ((log:*context* context)
                            (outcome (list :ended)))
                        (unwind-protect
                             (setf outcome (handler-case (list :ok (http:send-request request '()))
                                             (error (e) (list :error e))))
                          ;; In the cleanup, so that a thread ended by anything, an error, a
                          ;; storage condition or TERMINATE-THREAD, still settles the count.
                          (unless (eq :waiting (sb-ext:compare-and-swap (car state) :waiting :done))
                            ;; Given up at the deadline: this thread is the only one left to
                            ;; say how the request ended.
                            (sb-ext:atomic-decf (client-abandoned client))
                            (log:info "praxeon/mcp: a request given up at its deadline finished"
                                      :connection name :method method
                                      :status (case (first outcome)
                                                (:ok (http:response-status (second outcome)))
                                                (:error :failed)
                                                (t :ended))
                                      :ms (round (* 1000 (- (get-internal-real-time) started))
                                                 internal-time-units-per-second))))
                        outcome))
                    :name "praxeon/mcp request")))
      (multiple-value-bind (outcome why) (sb-thread:join-thread thread :timeout seconds :default none)
        (cond
          ((and (eq outcome none) (not (eq why :timeout)))
           ;; The thread ended without a result, by a non-local exit: its cleanup has run and
           ;; marked it done, so there is nothing to count.
           (error 'http:http-error :detail "the request's thread ended without a result"))
          ((eq outcome none)
           ;; Counted before the mark, and the count taken back when the mark fails, so the
           ;; thread's decrement can never come before this increment.
           (sb-ext:atomic-incf (client-abandoned client))
           (cond ((eq :waiting (sb-ext:compare-and-swap (car state) :waiting :abandoned))
                  (log:warn "praxeon/mcp: request given up at its deadline"
                            :connection name :method method :seconds seconds)
                  (error '%deadline-passed :detail "the request did not finish before its deadline"))
                 (t
                  ;; It ended in the moment between the deadline and the mark.
                  (sb-ext:atomic-decf (client-abandoned client))
                  (let ((late (sb-thread:join-thread thread :default none)))
                    (if (and (consp late) (eq (first late) :ok))
                        (second late)
                        (error 'http:http-error :detail "the request failed"))))))
          ((eq (first outcome) :ok) (second outcome))
          (t (error (second outcome))))))))

(defun %messages (client response)
  "The JSON-RPC messages in RESPONSE: one for a JSON reply, each event's for an event stream."
  (let* ((type (or (http:header-value (http:response-headers response) "content-type") ""))
         (body (http:response-body response)))
    (handler-case
        (if (search "text/event-stream" type :test #'char-equal)
            (mapcar #'jzon:parse (parse-event-stream body))
            (let ((parsed (jzon:parse body)))
              (if (vectorp parsed) (coerce parsed 'list) (list parsed))))
      (error ()
        (%failed-in-flight client "its reply was not JSON-RPC." '())))))

(defun %reply-for (client response id)
  "The JSON-RPC reply to the request ID in RESPONSE. Notifications sent before it are counted
in the log and dropped. A 4xx reply's error may carry no id, because the server rejected the
request before reading it; it is the reply all the same, and the request was not processed."
  (let* ((client-error-p (<= 400 (http:response-status response) 499))
         (messages (if client-error-p
                       (or (ignore-errors (%messages client response))
                           (%request-failed client "it answered with HTTP status ~D."
                                            (list (http:response-status response))
                                            :outcome :not-run))
                       (%messages client response)))
         (reply (or (find-if (lambda (m) (and (hash-table-p m) (equal id (gethash "id" m))
                                              (or (nth-value 1 (gethash "result" m))
                                                  (nth-value 1 (gethash "error" m)))))
                             messages)
                    (and client-error-p
                         (find-if (lambda (m) (and (hash-table-p m)
                                                   (nth-value 1 (gethash "error" m))))
                                  messages)))))
    (when (> (length messages) 1)
      (log:info "praxeon/mcp: messages before the reply"
                :connection (connection-name (client-connection client))
                :count (1- (length messages))))
    (or reply (%failed-in-flight client "its reply ended without answering the request." '()))))

(defun %error-code (message)
  (let ((code (%get message "error" "code")))
    (and (integerp code) code)))

(defun %modern-error-p (response)
  "Whether RESPONSE's body is a JSON-RPC error that only a server speaking the current
revision sends: one of +MODERN-ERROR-CODES+, or a 404 with -32601 (Method not found), which the
current revision uses to tell an unknown method apart from a server without the endpoint."
  (let ((message (ignore-errors (jzon:parse (http:response-body response)))))
    (and (hash-table-p message)
         (let ((code (%error-code message)))
           (or (member code +modern-error-codes+)
               (and (eql code -32601) (= 404 (http:response-status response))))))))

;;; --- the current revision: no handshake ------------------------------------------------

(defparameter +tasks-extension+ "io.modelcontextprotocol/tasks"
  "The identifier of the MCP Tasks extension (#532).")

(defun %client-capabilities (connection)
  "The client capabilities CONNECTION declares: the Tasks extension when TASKS is true, and the
elicitation capability with the modes ELICITATION lists, as {\"elicitation\": {\"form\": {},
\"url\": {}}} (2026-07-28, \"Elicitation\", Capabilities). Sampling and roots are never declared."
  (let ((capabilities (%object)))
    (when (connection-tasks connection)
      (setf (gethash "extensions" capabilities) (%object +tasks-extension+ (%object))))
    (when (connection-elicitation connection)
      (let ((modes (%object)))
        (dolist (mode (connection-elicitation connection))
          (setf (gethash (string-downcase (symbol-name mode)) modes) (%object)))
        (setf (gethash "elicitation" capabilities) modes)))
    capabilities))

(defun %meta (client)
  "The `_meta' every current-revision request carries. The client capabilities are
%CLIENT-CAPABILITIES: the Tasks extension and elicitation only when the connection asks for
them, and never sampling or roots. Under the 2026-07-28 revision's \"Multi Round-Trip
Requests\", server requirement 7, a server sends this client no other input request: \"Servers
MUST NOT send an inputRequests that the client has not declared support for in its
capabilities.\" A task that asks for one anyway is cancelled (%REFUSE-INPUT)."
  (%object "io.modelcontextprotocol/protocolVersion" +protocol-version+
           "io.modelcontextprotocol/clientInfo" (%object "name" *client-name*
                                                         "version" *client-version*)
           "io.modelcontextprotocol/clientCapabilities"
           (%client-capabilities (client-connection client))))

(defun %modern-request (client method params principal timeout extra-headers)
  "Send METHOD in the 2026-07-28 form. Returns the response and the request's id."
  (let* ((id (%next-id client))
         (params (or params (%object)))
         (name (or (gethash "name" params) (gethash "uri" params) (gethash "taskId" params))))
    (setf (gethash "_meta" params) (%meta client))
    (values (%post client (%object "jsonrpc" "2.0" "id" id "method" method "params" params)
                   (append (list (cons "MCP-Protocol-Version" +protocol-version+)
                                 (cons "Mcp-Method" method))
                           ;; The Tasks extension routes tasks/* by the task id in Mcp-Name.
                           (when (and name (member method '("tools/call" "resources/read"
                                                            "prompts/get" "tasks/get"
                                                            "tasks/update" "tasks/cancel")
                                                   :test #'string=))
                             (list (cons "Mcp-Name" (encode-header-value name))))
                           extra-headers)
                   principal timeout)
            id)))

;;; --- the legacy revisions: initialize and a session ------------------------------------

(defun %session-headers (session)
  (destructuring-bind (session-id . version) session
    (append (when session-id (list (cons "Mcp-Session-Id" session-id)))
            ;; 2025-03-26 defined no version header.
            (unless (string= version "2025-03-26")
              (list (cons "MCP-Protocol-Version" version))))))

(defun %open-session (client principal)
  "Send `initialize' and `notifications/initialized' for PRINCIPAL, and return the session."
  (let* ((connection (client-connection client))
         (id (%next-id client))
         (response (%post client
                          (%object "jsonrpc" "2.0" "id" id "method" "initialize"
                                   "params" (%object "protocolVersion"
                                                     (first +legacy-protocol-versions+)
                                                     "capabilities" (%object)
                                                     "clientInfo" (%object "name" *client-name*
                                                                           "version" *client-version*)))
                          '() principal (connection-timeout connection))))
    (when (%modern-error-p response)
      (error '%current-revision-after-all))
    (when (member (http:response-status response) '(401 403))
      (error '%handshake-refused :response response))
    (%check-status client response principal)
    (let* ((reply (%reply-for client response id))
           (version (%get reply "result" "protocolVersion")))
      (when (member (%error-code reply) +modern-error-codes+)
        (error '%current-revision-after-all))
      (when (gethash "error" reply)
        (%request-failed client "it refused to start a session (code ~A)."
                         (list (%error-code reply)) :code (%error-code reply)))
      (unless (member version +legacy-protocol-versions+ :test #'equal)
        (%request-failed client "it offered protocol version ~A, which this client does not speak."
                         (list version)))
      (let ((session (cons (http:header-value (http:response-headers response) "mcp-session-id")
                           version)))
        (%post client (%object "jsonrpc" "2.0" "method" "notifications/initialized")
               (%session-headers session) principal (connection-timeout connection))
        (sb-thread:with-mutex ((client-lock client))
          (setf (gethash principal (client-sessions client)) session
                (client-protocol-version client) version))
        (log:info "praxeon/mcp: session opened" :connection (connection-name connection)
                                                :version version)
        session))))

(defun %legacy-request (client method params principal timeout &optional retried)
  (let* ((session (or (sb-thread:with-mutex ((client-lock client))
                        (gethash principal (client-sessions client)))
                      (%open-session client principal)))
         (id (%next-id client))
         (response (%post client (%object "jsonrpc" "2.0" "id" id "method" method
                                          "params" (or params (%object)))
                          (%session-headers session) principal timeout)))
    (if (and (= 404 (http:response-status response)) (car session) (not retried))
        ;; The server ended the session. Start another and try once more.
        (progn
          (sb-thread:with-mutex ((client-lock client))
            (remhash principal (client-sessions client)))
          (%legacy-request client method params principal timeout t))
        (values response id))))

;;; --- one request, in whichever era the server speaks -----------------------------------

(defun %check-status (client response principal)
  "Fail the call for a status that carries no JSON-RPC reply. A 401 means the user must sign
in."
  (let ((status (http:response-status response)))
    (cond ((member status '(401 403))
           ;; 403 is a token without enough scope. Neither says anything about the era.
           (%require-sign-in client principal
                             (http:header-value (http:response-headers response)
                                                "www-authenticate")))
          ((or (<= 200 status 299) (member status '(400 404 405))))
          ((<= 500 status 599)
           (%failed-in-flight client "it answered with HTTP status ~D." (list status)))
          (t
           ;; A redirect, which is not followed, or a 4xx such as 409, 413, 422 or 429: the
           ;; server refused the request, so a tool call did not run.
           (%request-failed client "it answered with HTTP status ~D." (list status)
                            :outcome (if (<= 300 status 499) :not-run :error))))))

(defun %legacy-signal-p (response)
  "Whether RESPONSE says the server does not understand a current-revision request: a 400, 404
or 405 whose body is not one of the current revision's JSON-RPC errors (2026-07-28,
\"Versioning\" and \"Streamable HTTP\", Backward Compatibility)."
  (and (member (http:response-status response) '(400 404 405))
       (not (%modern-error-p response))))

(defun %send (client method params principal timeout extra-headers &optional reprobed)
  "Send METHOD in the era CLIENT's server speaks, finding it out when it is not known yet, and
return the response and the request's id.

Each fallback and retry here happens only on a reply that shows the request was not processed:
a current-revision request a legacy server could not read, a legacy request a current server
answered with a current-revision error, or the legacy 404 for an ended session. A request that
may have been processed is never sent twice."
  (handler-case
      (%send-in-era client method params principal timeout extra-headers reprobed)
    (%handshake-refused (c) (values (%handshake-refused-response c) 0))))

(defun %send-in-era (client method params principal timeout extra-headers reprobed)
  "%SEND's work, in whichever era the server speaks."
  (flet ((probe ()
           (multiple-value-bind (response id)
               (%modern-request client method (and params (%copy params)) principal timeout
                                extra-headers)
             (cond ((%legacy-signal-p response)
                    ;; The era is set only once the legacy request has gone through. A server
                    ;; on the current revision that answered this one request badly, through
                    ;; a proxy's 404 or a header it would not take, answers the legacy
                    ;; handshake with a current-revision error: this request then fails as not
                    ;; run, and the next one probes again.
                    (handler-case
                        (multiple-value-prog1
                            (%legacy-request client method params principal timeout)
                          (setf (client-era client) :legacy)
                          (log:info "praxeon/mcp: legacy server"
                                    :connection (connection-name (client-connection client))))
                      (%current-revision-after-all ()
                        (values response id))))
                   ((member (http:response-status response) '(401 403))
                    ;; Says nothing about the era; the next request probes again.
                    (values response id))
                   (t
                    (setf (client-era client) :modern
                          (client-protocol-version client) +protocol-version+)
                    (values response id))))))
    (ecase (client-era client)
      ((nil) (probe))
      (:modern
       (multiple-value-bind (response id)
           (%modern-request client method (and params (%copy params)) principal timeout
                            extra-headers)
         (if (and (not reprobed) (%legacy-signal-p response))
             ;; The server stopped understanding the current revision: find out again.
             (progn (setf (client-era client) nil)
                    (%send client method params principal timeout extra-headers t))
             (values response id))))
      (:legacy
       (multiple-value-bind (response id)
           (handler-case (%legacy-request client method params principal timeout)
             (%current-revision-after-all ()
               ;; The server moved to the current revision: find out again, once.
               (setf (client-era client) nil)
               (if reprobed
                   (%request-failed client "it answered the legacy handshake with a current-revision error." '()
                                    :outcome :not-run)
                   (return-from %send-in-era
                     (%send client method params principal timeout extra-headers t)))))
         (if (and (not reprobed) (= 400 (http:response-status response))
                  (%modern-error-p response))
             ;; The server now speaks the current revision and rejected the legacy form.
             (progn (setf (client-era client) nil)
                    (sb-thread:with-mutex ((client-lock client))
                      (clrhash (client-sessions client)))
                    (%send client method params principal timeout extra-headers t))
             (values response id)))))))

(declaim (ftype function %stdio-request))

(defun %request (client method params &key principal timeout extra-headers no-resend)
  "Send METHOD with PARAMS for PRINCIPAL and return the result object."
  (let* ((*in-flight-method* nil)
         (connection (client-connection client))
         (timeout (or timeout (connection-timeout connection)))
         (started (get-internal-real-time)))
    (when (connection-command connection)
      ;; A local server over stdio (stdio.lisp): no tokens, no HTTP status, no headers.
      (return-from %request (%result-of client method (%stdio-request client method params timeout))))
    (multiple-value-bind (response id)
        (let ((*sent-token* nil))
          (multiple-value-bind (response id)
              (%send client method params principal timeout extra-headers)
            (let ((sent *sent-token*)
                  (challenge (http:header-value (http:response-headers response) "www-authenticate")))
              ;; A refused token: the server did not process the request, so it can be sent
              ;; once more with another token, when the source has one.
              (let ((fresh
                      (and sent (member (http:response-status response) '(401 403))
                           (handler-case
                               (token-refused (connection-token-source connection)
                                              connection principal sent challenge)
                             ;; As in %TOKEN: offline mode's refusal reaches the app (#1459).
                             (cnd:offline-host-refused (c) (error c))
                             (error ()
                               ;; The source could not get a new token, say because the
                               ;; authorization server could not be reached. Its tokens are
                               ;; kept, so this is not a reason to sign in again.
                               (%request-failed client "its token could not be refreshed." '()
                                                :outcome :not-run))))))
                (when (and fresh (not (equal fresh sent)) no-resend)
                  ;; A tool held for the user's confirmation is not sent again after a refused
                  ;; token (#531, the rule recorded for #539): the refresh is kept for the next
                  ;; call, and this one fails without running.
                  (%request-failed client "it refused the call before running it, because its token had expired. The token has been renewed; the user can ask again."
                                   '() :outcome :not-run))
                (if (and fresh (not (equal fresh sent)))
                    (let ((*token-override* (list client principal fresh)))
                      (%send client method params principal timeout extra-headers))
                    (values response id))))))
      (%check-status client response principal)
      (let ((reply (%reply-for client response id)))
        (log:info "praxeon/mcp: request" :connection (connection-name connection)
                                         :method method
                                         :status (http:response-status response)
                                         :ms (round (* 1000 (- (get-internal-real-time) started))
                                                    internal-time-units-per-second))
        (%result-of client method reply)))))

(defun %result-of (client method reply)
  "The result object of REPLY, the JSON-RPC reply to METHOD, or a failed call for an error, an
input request or a task nobody asked for. Both transports end here."
  (let ((connection (client-connection client)))
    (when (nth-value 1 (gethash "error" reply))
      (let ((code (%error-code reply)))
        (case code
          (-32022
           (%request-failed client "it does not support protocol version ~A; it supports ~{~A~^, ~}."
                            (list +protocol-version+
                                  (coerce (or (%get reply "error" "data" "supported") #())
                                          'list))
                            :code code :outcome :not-run))
          (-32020
           ;; The specification says a client SHOULD list the tools again and retry. This
           ;; client does not: a new listing could change the tool's schema without the app
           ;; granting it again. The call fails, and the app calls REVOKE-TOOLS and GRANT-TOOLS again.
           (%request-failed client "it rejected the request's headers (HeaderMismatch). The tool's definition may have changed on the server; it has to be granted again."
                            '() :code code :outcome :not-run))
          (t
           (%request-failed client "it answered ~A with an error (code ~A)."
                            (list method code) :code code)))))
    (let ((result (gethash "result" reply)))
      (unless (hash-table-p result)
        (%failed-in-flight client "its result was not a JSON object." '()))
      (when (and (equal "input_required" (%get result "resultType"))
                 (not *answering-input*))
        (%request-failed client "the server asked for input this client cannot provide."
                         '() :outcome :not-run))
      ;; A task is a valid answer only to a tools/call that declared the extension, which
      ;; only a current-revision request does. The specification says a client that gets
      ;; one otherwise treats it as an invalid response; for a tool call the server may
      ;; have started the work, so the outcome is unknown.
      (when (and (equal "task" (%get result "resultType"))
                 (not (and (equal method "tools/call")
                           (connection-tasks connection)
                           (eq (client-era client) :modern))))
        (%failed-in-flight client "it answered with a task, which this client did not ask for." '()))
      ;; "A resultType of any value unrecognized by the client MUST be considered invalid", and
      ;; one that is absent, as an earlier revision's server leaves it, means complete
      ;; (2026-07-28, "ResultType"). A legacy revision gives the member no meaning. The task
      ;; and input_required checks above have already refused those two where they are not
      ;; allowed.
      (when (eq (client-era client) :modern)
        (multiple-value-bind (type present) (gethash "resultType" result)
          (when (and present
                     (not (member type '("complete" "input_required" "task") :test #'equal)))
            (%failed-in-flight client "it answered with a kind of result this client does not know."
                               '()))))
      result)))

(defun %copy (table)
  (let ((copy (make-hash-table :test #'equal)))
    (maphash (lambda (k v) (setf (gethash k copy) v)) table)
    copy))

;;; --- tokens from an OAuth sign-in ------------------------------------------------------

(defclass oauth-token-source ()
  ((broker :initarg :broker :reader oauth-token-source-broker))
  (:documentation "A token source over an AION/OAUTH broker: the token of each call's principal
for the connection, refreshed when it has expired or the server refuses it. A connection that
uses it should be :PER-USER, so a call with no principal is refused before anything is sent.

Making one adds PRAXEON/LLM:CHECK-OFFLINE-URL to the broker's checks, so while PRAXEON_OFFLINE is
on every request the broker makes, a sign-in the app starts included, goes only to a host offline
mode allows, and any other signals PRAXEON/CONDITIONS:OFFLINE-HOST-REFUSED (#1459)."))

(defmethod initialize-instance :after ((source oauth-token-source) &key)
  (oauth:add-url-check (oauth-token-source-broker source) 'praxeon/llm:check-offline-url))

(defun oauth-token-source (broker)
  "A token source that takes each principal's tokens from BROKER (#527, part 2)."
  (make-instance 'oauth-token-source :broker broker))

(defmethod token-for ((source oauth-token-source) connection principal)
  (oauth:access-token (oauth-token-source-broker source) principal
                      (connection-name connection) (connection-url connection)))

(defmethod token-refused ((source oauth-token-source) connection principal token challenge)
  ;; A 403 for insufficient scope needs a new sign-in with more scope, not a refresh.
  (unless (equal "insufficient_scope"
                 (cdr (assoc "error" (oauth:parse-challenge challenge) :test #'string=)))
    (let ((broker (oauth-token-source-broker source))
          (name (connection-name connection))
          (url (connection-url connection)))
      ;; The new token is taken through ACCESS-TOKEN, so that it is sent only while the
      ;; resource's metadata, read again after the refusal, still names its issuer.
      (and (oauth:refresh broker principal name url :rejected token)
           (oauth:access-token broker principal name url)))))

;;; --- tools -----------------------------------------------------------------------------

(defstruct (tool (:constructor %make-tool))
  "A tool a server offers. HEADER-PATHS are its x-mcp-header annotations."
  (name "" :type string)
  (title nil)
  (description nil)
  (input-schema nil)
  (annotations nil)
  (header-paths '()))

(defparameter *max-schema-characters* 20000
  "The most characters a tool's inputSchema may take as JSON. The schema is sent to the model
provider with every request, like the description, so its size is bounded too.")

(defun %clip-name (value)
  (let ((s (princ-to-string value))) (subseq s 0 (min 100 (length s)))))

(defun %schema-problem (schema)
  "Why SCHEMA, a tool's inputSchema, cannot be passed to a model provider, or NIL. Providers take
a JSON Schema object, and MCP requires one whose type is \"object\"."
  (cond ((not (and (hash-table-p schema) (equal "object" (gethash "type" schema))))
         "its inputSchema is not an object schema")
        ((> (length (jzon:stringify schema)) *max-schema-characters*)
         "its inputSchema is too large")))

(defun %tool-from-json (object)
  (let ((paths (x-mcp-header-paths (gethash "inputSchema" object)))
        (problem (%schema-problem (gethash "inputSchema" object))))
    (cond
      (problem
       (log:warn "praxeon/mcp: tool dropped" :tool (%clip-name (gethash "name" object))
                                             :reason problem)
       nil)
      ((eq paths :invalid)
       (log:warn "praxeon/mcp: tool dropped, invalid x-mcp-header"
                 :tool (%clip-name (gethash "name" object)))
       nil)
      (t
        (let ((name (gethash "name" object)))
          (and (stringp name)
               (%make-tool :name name
                           :title (let ((v (gethash "title" object))) (and (stringp v) v))
                           :description (let ((v (gethash "description" object)))
                                          (and (stringp v) v))
                           :input-schema (gethash "inputSchema" object)
                           :annotations (gethash "annotations" object)
                           :header-paths paths)))))))

(defparameter *max-list-pages* 1000
  "The most pages LIST-TOOLS reads before it decides the listing does not end.")

(defun list-tools (client &key principal)
  "The tools CLIENT's server offers, following each page's nextCursor. Gives them to no agent.
A tool whose x-mcp-header annotation is invalid is left out, as the specification requires. A
page whose tools member is missing or is not a list signals REQUEST-FAILED."
  (let ((tools '()) (cursor nil) (pages 0))
    (loop
      (let* ((result (%request client "tools/list"
                               (if cursor (%object "cursor" cursor) (%object))
                               :principal principal))
             (page (gethash "tools" result)))
        (incf pages)
        ;; A page without a list of tools is not an empty page: a string is a vector too, and a
        ;; missing member would make `:only :all' grant part of the server's tools without
        ;; saying so (#547).
        (unless (and (vectorp page) (not (stringp page)))
          (%request-failed client "its tool listing had a page without a list of tools." '()
                           :outcome :not-run))
        (loop for object across page
              for tool = (and (hash-table-p object) (%tool-from-json object))
              when tool do (push tool tools))
        (setf cursor (gethash "nextCursor" result))
        (when (or (not (stringp cursor)) (zerop (length cursor)))
          (return))
        (when (>= pages *max-list-pages*)
          ;; A partial listing would let `:only :all' grant part of the server's tools without
          ;; saying so.
          (%request-failed client "its tool listing went past ~D pages without ending." (list pages)
                           :outcome :not-run))))
    (log:info "praxeon/mcp: tools listed"
              :connection (connection-name (client-connection client))
              :count (length tools) :pages pages)
    (nreverse tools)))

(defun %content-text (block)
  "BLOCK, one content block of a tool result, as text for the model. Binary data is described,
never included."
  (let ((type (gethash "type" block)))
    (cond ((equal type "text") (or (gethash "text" block) ""))
          ((member type '("image" "audio") :test #'equal)
           (format nil "[~A omitted: ~A, ~D characters of base64]" type
                   (or (gethash "mimeType" block) "unknown type")
                   (length (or (gethash "data" block) ""))))
          ((equal type "resource_link")
           (format nil "[resource ~A~@[: ~A~]]" (gethash "uri" block) (gethash "name" block)))
          ((equal type "resource")
           (let ((resource (gethash "resource" block)))
             (if (stringp (%get resource "text"))
                 (%get resource "text")
                 (format nil "[resource ~A omitted: binary]" (%get resource "uri")))))
          (t (format nil "[content of type ~A omitted]" type)))))

(defun result-text (result)
  "The text the model gets for RESULT, a tools/call result."
  (let* ((content (gethash "content" result))
         (texts (and (vectorp content)
                     (loop for block across content
                           when (hash-table-p block) collect (%content-text block)))))
    (cond (texts (format nil "~{~A~^~%~%~}" texts))
          ((nth-value 1 (gethash "structuredContent" result))
           (jzon:stringify (gethash "structuredContent" result)))
          (t ""))))

(defun call-tool (client tool arguments &key principal held origin)
  "Call TOOL, a TOOL from LIST-TOOLS, with ARGUMENTS (a hash table, or NIL), for PRINCIPAL.
HELD is true for a tool granted with :CONFIRM: after a refused token it is not sent again (#531).
Returns the result's text. A result with isError set signals TOOL-ERROR; a failed request
signals REQUEST-FAILED; both are TOOL-ERROR-RESULTs, which a turn reports to the model.

When the server answers with a task (#532), the task is saved in the client's task store and an
ACTOR:STARTED-RESULT is returned instead. ORIGIN is a plist of :AGENT, :CONVERSATION, :MEANS and
:SOURCE that GRANT-TOOLS passes, for the task's record."
  (let* ((connection (client-connection client))
         (started (get-universal-time))
         (arguments (if (hash-table-p arguments) arguments (%object)))
         ;; Header parameters are an HTTP binding's; a local server reads the arguments.
         (headers (handler-case (if (connection-command connection)
                                    '()
                                    (header-params (tool-header-paths tool) arguments))
                    (header-value-refused (e)
                      (%request-failed client "the argument for one of the tool's header parameters is ~A, so the call was not sent."
                                       (list (header-value-refused-reason e)) :outcome :not-run))))
         (result (let ((*call-may-run* t))
                   (%request-answering-input client "tools/call"
                             (%object "name" (tool-name tool) "arguments" arguments)
                             :principal principal
                             :timeout (connection-call-timeout connection)
                             :extra-headers headers
                             :no-resend held)))
         (task-p (equal "task" (%get result "resultType")))
         ;; A content block the client cannot read, such as a number as an image's data, fails
         ;; the call like any reply it cannot read; the tool ran, so its outcome is unknown.
         (text (handler-case (if task-p "" (result-text result))
                 (error ()
                   (%request-failed client "its result could not be read. The tool may have run; its outcome is unknown. Do not call it again before checking with the user."
                                    '() :outcome :unknown)))))
    (when task-p
      (return-from call-tool (%start-task client tool result principal origin started)))
    (when (eq t (gethash "isError" result))
      (log:info "praxeon/mcp: tool reported an error" :connection (connection-name connection)
                                                       :tool (tool-name tool))
      (error 'tool-error :connection (connection-name connection) :tool (tool-name tool)
                         :text text))
    text))

;;; --- granting tools to agents ----------------------------------------------------------

(defun means-name (connection tool-name)
  "The means name under which TOOL-NAME from CONNECTION is registered: the connection's name,
two underscores, and the tool's name, with any character outside A-Z, a-z, 0-9, _ and -
replaced by _, cut to 64 characters, which every supported provider accepts."
  (let ((name (map 'string (lambda (c) (if (or (alphanumericp c) (find c "_-"))
                                           (if (< (char-code c) 128) c #\_)
                                           #\_))
                   (format nil "~A__~A" (connection-name connection) tool-name))))
    (subseq name 0 (min 64 (length name)))))

(defun %means-source-plist (connection tool)
  "The :SOURCE a granted tool's means is registered with."
  (list :connection (connection-name connection) :tool (tool-name tool)
        :per-user (and (connection-per-user connection) t)))

(defun %clip (string limit)
  (if (> (length string) limit) (subseq string 0 limit) string))

(defun grant-tools (agent client &key (tools nil tools-p) (only (error "grant-tools: :only is required: a list of tool names, or :all")) capability confirm
                                        confirm-after-untrusted
                                        (requires-user-intent nil requires-user-intent-p)
                                        (untrusted t))
  "Register the tools of CLIENT's server that the app chooses as means of AGENT, and return the
means names.

TOOLS is a list from LIST-TOOLS; when it is not given, the server is asked, with no principal.
An empty list grants nothing and sends nothing. ONLY is
required: a list of the server's tool names to grant, or :ALL. There is no default that grants
every tool, so a grant is always a decision the app wrote down. CAPABILITY is passed to
REGISTER-MEANS, so a caller without it does not see the tools. CONFIRM is a list of the server's
tool names to hold for the user's confirmation, or :ALL (#531). Any other value, or a name that
is not among the granted tools, signals an error and registers nothing. Each tool named is registered with :CONFIRM
T, so a turn decides it through its ON-HOLD policy, and after a refused token it is not sent
again. A tool's readOnlyHint or destructiveHint annotation is untrusted and never decides this;
the app does.

CONFIRM-AFTER-UNTRUSTED is a list of the server's tool names, or :ALL, to register with :CONFIRM
:AFTER-UNTRUSTED (#1185, #1186): such a tool runs as usual in a clean turn, and is held for the
user's confirmation once untrusted content has entered the turn. A tool may not be in both
CONFIRM and CONFIRM-AFTER-UNTRUSTED.

REQUIRES-USER-INTENT is passed to REGISTER-MEANS for the tools CONFIRM holds (#1186). Left out,
each of them gets REGISTER-MEANS's default, true, so after untrusted content it is refused rather
than held. NIL makes every one of them held after untrusted content instead of refused, so the
app can show the user the held call's :UNTRUSTED warning. T or :ALL is the default written out.
A list names the held tools that keep requiring user intent; the other held tools get NIL. A
tool held by CONFIRM-AFTER-UNTRUSTED never requires user intent, which would refuse the call it
exists to hold, so naming one here signals an error. A name that is not among the tools CONFIRM
holds signals an error too, and registers nothing, as a misspelling would otherwise leave a tool
behaving as the app did not intend.

UNTRUSTED, true by default, registers each tool with ACTOR:REGISTER-MEANS's :UNTRUSTED (#827): a
server's result is content from outside the conversation, which may relay web pages, email or
documents, so once a granted tool has run in a turn, a means that spends or writes for the user
is refused for the rest of that turn. Pass NIL only for a server the app fully controls.

Each means calls its tool for the principal of the turn it runs in, ACTOR:*PRINCIPAL*. A name
that clashes with a means AGENT already has, or with another tool in the grant, signals
TOOL-NAME-CONFLICT and registers nothing. Nothing a server sends later changes the grant."
  (unless (or (null confirm) (eq confirm :all)
              (and (listp confirm) (every #'stringp confirm)))
    (error "grant-tools: :confirm must be NIL, :all or a list of tool names, not ~S" confirm))
  (unless (or (null confirm-after-untrusted) (eq confirm-after-untrusted :all)
              (and (listp confirm-after-untrusted) (every #'stringp confirm-after-untrusted)))
    (error "grant-tools: :confirm-after-untrusted must be NIL, :all or a list of tool names, not ~S"
           confirm-after-untrusted))
  (unless (or (member requires-user-intent '(nil t :all))
              (and (listp requires-user-intent) (every #'stringp requires-user-intent)))
    (error "grant-tools: :requires-user-intent must be NIL, T, :all or a list of tool names, not ~S"
           requires-user-intent))
  (let* ((connection (client-connection client))
         (tools (if tools-p tools (list-tools client)))
         (chosen (if (eq only :all)
                     tools
                     (remove-if-not (lambda (tool) (member (tool-name tool) only :test #'string=))
                                    tools)))
         (names (mapcar (lambda (tool) (means-name connection (tool-name tool))) chosen))
         (taken (remove-duplicates
                 (append (remove-if-not (lambda (n) (nth-value 1 (gethash n (actor:agent-means agent))))
                                        names)
                         (loop for (n . rest) on names when (member n rest :test #'string=)
                               collect n))
                 :test #'string=)))
    (when taken (error 'tool-name-conflict :names taken))
    ;; A name in :CONFIRM that is not granted is most likely a misspelling, and the tool it meant
    ;; would then run without confirmation, so it is refused before anything is registered.
    (let ((unknown (and (listp confirm)
                        (set-difference confirm (mapcar #'tool-name chosen) :test #'string=))))
      (when unknown
        (error "grant-tools: :confirm names tools that are not in this grant: ~{~A~^, ~}" unknown)))
    (let ((unknown (and (listp confirm-after-untrusted)
                        (set-difference confirm-after-untrusted (mapcar #'tool-name chosen)
                                        :test #'string=))))
      (when unknown
        (error "grant-tools: :confirm-after-untrusted names tools that are not in this grant: ~{~A~^, ~}"
               unknown)))
    (flet ((named (key tool) (or (eq key :all)
                                 (and (listp key) (member (tool-name tool) key :test #'string=)))))
      (let ((both (loop for tool in chosen
                        when (and (named confirm tool) (named confirm-after-untrusted tool))
                          collect (tool-name tool))))
        (when both
          (error "grant-tools: these tools are in both :confirm and :confirm-after-untrusted: ~{~A~^, ~}"
                 both)))
      ;; REQUIRES-USER-INTENT is about the tools :CONFIRM holds; a name outside them is refused.
      (when (and (listp requires-user-intent) requires-user-intent)
        (let ((held (loop for tool in chosen when (named confirm tool) collect (tool-name tool))))
          (let ((unknown (set-difference requires-user-intent held :test #'string=)))
            (when unknown
              (error "grant-tools: :requires-user-intent names tools that :confirm does not hold: ~{~A~^, ~}"
                     unknown))))))
    (loop for tool in chosen
          for name in names
          do (let* ((tool tool)
                    (name name)
                    (always (or (eq confirm :all)
                                (and (listp confirm)
                                     (member (tool-name tool) confirm :test #'string=))))
                    (after (or (eq confirm-after-untrusted :all)
                               (and (listp confirm-after-untrusted)
                                    (member (tool-name tool) confirm-after-untrusted
                                            :test #'string=))))
                    ;; A tool that may be held is not resent after a refused token either way.
                    (held (or always after))
                    (intent (cond ((not always) nil)
                                  ((not requires-user-intent-p) :default)
                                  ((member requires-user-intent '(t :all)) t)
                                  ((null requires-user-intent) nil)
                                  (t (and (member (tool-name tool) requires-user-intent
                                                  :test #'string=)
                                          t)))))
               (apply
                #'actor:register-means
                agent name
                (%clip (or (tool-description tool) (tool-title tool) (tool-name tool))
                       *max-description-characters*)
                (lambda (arguments)
                  (call-tool client tool arguments :principal actor:*principal* :held held
                                                   :origin (list :agent (actor:agent-name agent)
                                                                 :conversation (actor:agent-conversation agent)
                                                                 :means name
                                                                 :source (%means-source-plist connection tool))))
                :schema (tool-input-schema tool)
                :capability capability
                :confirm (cond (always t) (after :after-untrusted))
                :untrusted untrusted
                :source (%means-source-plist connection tool)
                ;; Passed only when the app chose, so REGISTER-MEANS's own default applies
                ;; otherwise.
                (unless (eq intent :default) (list :requires-user-intent intent)))
               ;; Remember the entry itself, so REVOKE-TOOLS removes this registration and
               ;; nothing the app registered under a name or a :SOURCE that looks the same.
               (push (cons name (gethash name (actor:agent-means agent)))
                     (gethash agent (client-grants client)))))
    (log:info "praxeon/mcp: tools granted" :connection (connection-name connection)
                                           :count (length names))
    names))

(defun revoke-tools (agent client)
  "Remove from AGENT every means that GRANT-TOOLS registered there through CLIENT, and return how
many were removed. A means is removed only while it is still the very entry that grant
registered, so a means the app registered itself, whatever its name or :SOURCE, is left alone."
  (let ((removed 0))
    (loop for (name . entry) in (gethash agent (client-grants client))
          when (and entry (eq entry (gethash name (actor:agent-means agent))))
            do (remhash name (actor:agent-means agent))
               (incf removed))
    (remhash agent (client-grants client))
    removed))
