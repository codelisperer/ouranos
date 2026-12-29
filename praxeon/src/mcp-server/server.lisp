;;;; server.lisp --- an agent's means as MCP tools, served over stdio (#1536)
;;;;
;;;; One JSON-RPC message per line in each direction, as the MCP stdio transport specifies. The
;;;; server answers requests in the order they arrive, on the thread that called SERVE, and
;;;; starts no thread of its own. A call that is running therefore delays the answer to the
;;;; next request, a ping included; the rules a turn applies depend on the order of its calls,
;;;; so they are not run in parallel.

(cl:in-package #:praxeon/mcp-server)

(defparameter +protocol-version+ "2026-07-28"
  "The current protocol revision the server answers. A request in this revision carries the
version in its _meta and needs no handshake. The same value as PRAXEON/MCP:+PROTOCOL-VERSION+,
which the tests check.")

(defparameter +legacy-protocol-versions+ '("2025-11-25" "2025-06-18" "2025-03-26")
  "The legacy revisions the server answers `initialize' with, newest first. A client that asks
for one of them gets it; any other request gets the first. The same list as
PRAXEON/MCP:+LEGACY-PROTOCOL-VERSIONS+, which the tests check.")

(defparameter +version-key+ "io.modelcontextprotocol/protocolVersion"
  "The _meta key a current-revision request carries its protocol version under.")

(defparameter +capabilities-key+ "io.modelcontextprotocol/clientCapabilities"
  "The _meta key a current-revision request carries the client's capabilities under.")

(defparameter +request-keys+
  (list +version-key+ +capabilities-key+ "io.modelcontextprotocol/clientInfo"
        "io.modelcontextprotocol/logLevel")
  "The _meta keys the current revision defines for a request. No earlier revision has them, so any
one of them marks a request as the current revision's. The prefix alone does not: 2025-11-25 has
io.modelcontextprotocol/related-task.")

(defparameter +server-info-key+ "io.modelcontextprotocol/serverInfo"
  "The _meta key a current-revision result names the server under.")

(defstruct (server (:constructor %make-server))
  "An MCP server for AGENT's means named in TOOL-NAMES. See MAKE-SERVER."
  (agent nil :read-only t)
  (tool-names '() :type list :read-only t)
  (permit nil :read-only t)
  (principal nil :read-only t)
  (on-hold nil :read-only t)
  (name "praxeon" :type string :read-only t)
  (version "1" :type string :read-only t)
  (guard (actor:make-call-guard)))

(defun make-server (agent &key (only (error "make-server: :only is required: a list of means names, or :all"))
                               permit principal on-hold (name "praxeon") (version "1"))
  "An MCP server that offers AGENT's means named in ONLY as tools (#1536).

ONLY is a list of means names, or :ALL for every means PERMIT may use, in name order. There is no default,
as with PRAXEON/MCP:GRANT-TOOLS, so an app names what an outside host may call. A name in
ONLY that is not registered on AGENT, or that PERMIT may not use, signals an error here rather
than leaving the tool out without a word.

PERMIT is the authority every call runs with, as RUN-TURN's PERMIT. PRINCIPAL is the user the
calls run for, bound as ACTOR:*PRINCIPAL* for each call; a means that acts for a user reads
it. ON-HOLD decides each call to a means registered with :CONFIRM: a function of the plist
RUN-TURN's ON-HOLD function gets, returning :APPROVE, :DECLINE or (:DECLINE text). With no
ON-HOLD function, or no PRINCIPAL, such a call is not run. NAME and VERSION are what the server
reports about itself to the host.

Every call the server answers belongs to one turn, until NEW-TURN starts another, so once a
means has read untrusted content, a means that requires the user's intent is refused for the
rest of the server's life unless the app calls NEW-TURN."
  (let ((names (if (eq only :all)
                   (sort (mapcar #'actor:means-entry-name (actor:agent-means-for agent :permit permit))
                         #'string<)
                   (progn
                     (unless (and (listp only) (every #'stringp only))
                       (error "make-server: :only must be a list of means names, or :all"))
                     (dolist (name only only)
                       (let ((entry (gethash name (actor:agent-means agent))))
                         (cond ((null entry)
                                (error "make-server: no means named ~S is registered" name))
                               ((not (actor:means-permitted-p entry permit))
                                (error "make-server: the means ~S needs a capability that :permit does not grant" name)))))))))
    (%make-server :agent agent :tool-names (remove-duplicates names :test #'string= :from-end t)
                  :permit permit :principal principal :on-hold on-hold
                  :name name :version version)))

(defun server-untrusted-p (server)
  "True once a call SERVER answered in its current turn has read untrusted content."
  (actor:call-guard-untrusted-p (server-guard server)))

(defun new-turn (server)
  "Start a new turn for SERVER's later calls: nothing untrusted read and no calls counted. An
app that knows where the host's turns begin calls it there."
  (setf (server-guard server) (actor:make-call-guard))
  server)

;;; --- JSON-RPC -----------------------------------------------------------------------------

(defun %object (&rest keys-and-values)
  (let ((table (make-hash-table :test #'equal)))
    (loop for (key value) on keys-and-values by #'cddr
          do (setf (gethash key table) value))
    table))

(defun %get (object &rest path)
  (loop for key in path
        do (setf object (and (hash-table-p object) (gethash key object))))
  object)

(defun %reply (id result)
  (%object "jsonrpc" "2.0" "id" id "result" result))

(defun %error-reply (id code message &optional data)
  "An error reply to the request ID. An ID that is neither a string nor an integer could not be
read, and the reply then has no id member: MCP's schemas give an id no null (2026-07-28,
\"JSONRPCErrorResponse\").

After a client has negotiated 2025-06-18 or 2025-03-26 no valid reply to such a message exists:
their schemas require an id and allow no null, while JSON-RPC 2.0 asks for null. The reply is the
same there, because an answer without an id tells the client more than silence does."
  (let ((reply (%object "jsonrpc" "2.0"
                        "error" (if data
                                    (%object "code" code "message" message "data" data)
                                    (%object "code" code "message" message)))))
    (when (or (stringp id) (integerp id))
      (setf (gethash "id" reply) id))
    reply))

(defun %result-reply (server id result &key current cacheable)
  "The reply to the request ID with RESULT, an object made for it. CURRENT is true for a request
in the current revision, whose results carry more than a legacy revision's:
- resultType, which every result must have. This server never answers with anything unfinished,
  so it is always \"complete\".
- the server's name and version, in _meta.
- for a CACHEABLE result, ttlMs and cacheScope. The tools listed follow what the app registers
  and what SERVER's permit allows at that moment, and the permit is one user's, so the hints say
  that the result is stale at once and that nobody else may be given it.
A legacy result is sent without them, as those revisions define it."
  (when current
    (setf (gethash "resultType" result) "complete"
          (gethash "_meta" result) (%object +server-info-key+ (%server-info server)))
    (when cacheable
      (setf (gethash "ttlMs" result) 0
            (gethash "cacheScope" result) "private")))
  (%reply id result))

(defun %text-result (text error-p)
  (%object "content" (vector (%object "type" "text" "text" text))
           "isError" (if error-p t nil)))

;;; --- what the server answers --------------------------------------------------------------

(defun %capabilities ()
  (%object "tools" (%object "listChanged" nil)))

(defun %server-info (server)
  (%object "name" (server-name server) "version" (server-version server)))

(defun %input-schema (schema)
  "SCHEMA, a means's, as a tool's inputSchema, whose type every revision requires to be
\"object\". One client refuses a whole listing for one tool without it, so a schema that names
another type, or none, is sent as a copy that says object."
  (cond ((not (hash-table-p schema)) (%object "type" "object" "properties" (%object)))
        ((equal "object" (gethash "type" schema)) schema)
        (t (let ((copy (%object)))
             (maphash (lambda (key value) (setf (gethash key copy) value)) schema)
             (setf (gethash "type" copy) "object")
             copy))))

(defun %tool-object (entry)
  (%object "name" (actor:means-entry-name entry)
           "description" (actor:means-entry-description entry)
           "inputSchema" (%input-schema (actor:means-entry-schema entry))))

(defun %tools (server)
  "The tool objects for SERVER's means that are still registered and that SERVER's permit still
allows, in the order MAKE-SERVER was given them. Each is checked when tools/list is asked, so a
means re-registered with a capability the permit does not grant, or a permit that stops granting
one, takes the means out of the list, as it takes it out of a turn's tools."
  (let ((means (actor:agent-means (server-agent server))))
    (coerce (loop for name in (server-tool-names server)
                  for entry = (gethash name means)
                  when (and entry (actor:means-permitted-p entry (server-permit server)))
                    collect (%tool-object entry))
            'vector)))

(defun %not-offered-text (server name)
  "What the host is told for a call to NAME, a tool SERVER does not offer. The tools listed are
the ones SERVER offers, never every means the agent has."
  (let ((shown (if (> (length name) 100) (concatenate 'string (subseq name 0 100) "...") name)))
    (format nil "Not run: there is no tool named ~S. The tools available are: ~{~A~^, ~}."
            shown (server-tool-names server))))

(defun %call-arguments (params)
  "The arguments of the tools/call request PARAMS: its \"arguments\" object, or an empty object
when the member is omitted or JSON null. Any other value that is not an object is returned as it
is, and %CALL refuses it, so a malformed request never runs a means with default arguments."
  (multiple-value-bind (given present) (gethash "arguments" params)
    (if (or (not present) (eq given 'null)) (%object) given)))

(defun %call (server id params current)
  "Answer tools/call: run the named means through ACTOR:RUN-GUARDED-CALL, and return the
tools/call result, or an error reply for a request that names no tool or whose arguments are not
an object. CURRENT is as in %RESULT-REPLY."
  (let ((name (%get params "name"))
        (arguments (%call-arguments params))
        (agent (server-agent server))
        (started (get-internal-real-time)))
    (unless (stringp name)
      (return-from %call (%error-reply id -32602 "tools/call needs a tool name")))
    (unless (hash-table-p arguments)
      (return-from %call (%error-reply id -32602 "tools/call arguments must be an object")))
    (multiple-value-bind (text error-p outcome)
        (if (member name (server-tool-names server) :test #'string=)
            (handler-case
                (let ((actor:*principal* (server-principal server)))
                  (actor:run-guarded-call agent (server-guard server) name arguments
                                          :permit (server-permit server)
                                          :on-hold (server-on-hold server)
                                          :id (if (stringp id) id (princ-to-string id))))
              (error (e)
                (log:warn "praxeon/mcp-server: a tool failed" :tool name :condition (type-of e))
                (values "The tool failed. Its outcome is unknown; do not call it again before checking with the user."
                        t :failed)))
            (values (%not-offered-text server name) t :not-offered))
      (log:info "praxeon/mcp-server: tool call" :tool name :outcome outcome
                                                :ms (round (* 1000 (- (get-internal-real-time) started))
                                                           internal-time-units-per-second))
      (%result-reply server id (%text-result text error-p) :current current))))

(defun %answer (server id method params)
  "The reply to the request METHOD with ID and PARAMS.

A request whose _meta carries one of +REQUEST-KEYS+ is in the current revision, and so is
server/discover, which no other revision has. Such a request must carry the version and the
client's capabilities, or it is refused with -32602, as \"Per-request protocol fields\" says.
`initialize' and any request without those keys are a legacy client's, and get what a legacy
revision defines. The current revision removed `ping'."
  (let* ((meta (%get params "_meta"))
         (version (%get meta +version-key+))
         (current (and (not (equal method "initialize"))
                       (or (equal method "server/discover")
                           (and (hash-table-p meta)
                                (some (lambda (key) (nth-value 1 (gethash key meta)))
                                      +request-keys+))))))
    (cond
      ((and current (not (stringp version)))
       (%error-reply id -32602 (format nil "_meta needs ~A, a string" +version-key+)))
      ((and current (not (equal version +protocol-version+)))
       (%error-reply id -32022 "Unsupported protocol version"
                     (%object "supported" (vector +protocol-version+) "requested" version)))
      ((and current (not (hash-table-p (%get meta +capabilities-key+))))
       (%error-reply id -32602 (format nil "_meta needs ~A, an object" +capabilities-key+)))
      ((equal method "server/discover")
       (%result-reply server id (%object "supportedVersions" (vector +protocol-version+)
                                         "capabilities" (%capabilities))
                      :current t :cacheable t))
      ((equal method "initialize")
       (let ((asked (%get params "protocolVersion")))
         (%reply id (%object "protocolVersion" (if (member asked +legacy-protocol-versions+
                                                           :test #'equal)
                                                   asked
                                                   (first +legacy-protocol-versions+))
                             "capabilities" (%capabilities)
                             "serverInfo" (%server-info server)))))
      ((and (equal method "ping") (not current)) (%reply id (%object)))
      ((equal method "tools/list")
       (%result-reply server id (%object "tools" (%tools server)) :current current :cacheable t))
      ((equal method "tools/call") (%call server id params current))
      (t (%error-reply id -32601 "Method not found")))))

(defun %handle-line (server line)
  "The reply to LINE, one message from the host, or NIL when it needs none: a notification, or
a response to a request the server never sends."
  (let ((message (handler-case (jzon:parse line)
                   (error () (return-from %handle-line
                               (%error-reply nil -32700 "Parse error"))))))
    (unless (hash-table-p message)
      (return-from %handle-line (%error-reply nil -32600 "Invalid Request")))
    ;; JSON-RPC 2.0 requires the member; a message without it, or with another version, is not a
    ;; request this server runs. A request gets Invalid Request; anything else gets nothing.
    (unless (equal "2.0" (gethash "jsonrpc" message))
      (return-from %handle-line
        (multiple-value-bind (id has-id) (gethash "id" message)
          (and has-id (stringp (gethash "method" message))
               (%error-reply id -32600 "Invalid Request")))))
    (multiple-value-bind (id has-id) (gethash "id" message)
      (let ((method (gethash "method" message))
            (params (gethash "params" message)))
        (cond ((not (stringp method))
               ;; A response, or something that is neither request nor notification.
               (and has-id (not (nth-value 1 (gethash "result" message)))
                    (not (nth-value 1 (gethash "error" message)))
                    (%error-reply id -32600 "Invalid Request")))
              ((not has-id) nil)
              ((not (or (stringp id) (integerp id)))
               (%error-reply id -32600 "Invalid Request"))
              (t (%answer server id method (if (hash-table-p params) params (%object)))))))))

(defun serve (server &key (input *standard-input*) (output *standard-output*))
  "Answer the host's messages, one JSON object per line read from INPUT, with one per line
written to OUTPUT, until INPUT ends. Returns :EOF.

Nothing else is written to OUTPUT. A line that ends in a carriage return is read without it,
and an empty line is skipped."
  (loop for line = (read-line input nil)
        while line
        do (let* ((line (string-right-trim '(#\Return) line))
                  (reply (and (plusp (length line)) (%handle-line server line))))
             (when reply
               (write-line (jzon:stringify reply) output)
               (finish-output output))))
  :eof)

(defun serve-stdio (server)
  "SERVE SERVER on this process's stdin and stdout, read and written as UTF-8, and return when
stdin ends. Call it from the program an MCP host starts.

While it runs, *STANDARD-OUTPUT* is bound to *ERROR-OUTPUT*, so anything else the image prints
to standard output, a means's own output included, goes to stderr instead of corrupting the
protocol stream. Configure aion/log to write to *ERROR-OUTPUT* as well: its default stream is
standard output as it is when AION/LOG:SETUP runs."
  (let ((input (sb-sys:make-fd-stream (sb-sys:fd-stream-fd sb-sys:*stdin*)
                                      :input t :external-format :utf-8 :buffering :full))
        (output (sb-sys:make-fd-stream (sb-sys:fd-stream-fd sb-sys:*stdout*)
                                       :output t :external-format :utf-8 :buffering :full)))
    (let ((*standard-output* *error-output*))
      (serve server :input input :output output))))
