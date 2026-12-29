;;;; mcp-server-tests.lisp --- praxeon/mcp-server: an agent's means served to an MCP host (#1536)
;;;;
;;;; Three readers check what the server writes. Most tests drive SERVE in this image through
;;;; string streams, with a client written here. The pipe tests start tests/mcp-server-child.lisp
;;;; as a child process and talk to it over its stdin and stdout, first with a client written
;;;; here and then with praxeon/mcp's own client, so the server is not the only code that reads
;;;; its output.

(cl:defpackage #:praxeon/mcp-server/tests
  (:use #:cl #:fiveam)
  (:local-nicknames (#:srv #:praxeon/mcp-server)
                    (#:mcp #:praxeon/mcp)
                    (#:link #:praxeon/approval-link)
                    (#:schema #:praxeon/mcp/test-schema)
                    (#:actor #:praxeon/actor)
                    (#:cnd #:praxeon/conditions)
                    (#:jzon #:com.inuoe.jzon))
  (:export #:run-tests))

(cl:in-package #:praxeon/mcp-server/tests)

(def-suite mcp-server :description "praxeon/mcp-server: tools/list and tools/call under a turn's rules.")
(in-suite mcp-server)

(defun run-tests ()
  (let ((results (run 'mcp-server)))
    (explain! results)
    (unless (results-status results)
      (error "praxeon/mcp-server tests failed: ~{~A~^; ~}"
             (mapcar (lambda (r)
                       (let ((reason (substitute #\Space #\Newline
                                                 (princ-to-string (fiveam::reason r)))))
                         (format nil "~A: ~A" (fiveam::name (fiveam::test-case r))
                                 (subseq reason 0 (min 200 (length reason))))))
                     (remove-if-not #'fiveam::test-failure-p results))))))

;;; --- an agent and a client written for the tests ---------------------------------------

(defun %object (&rest keys-and-values)
  (let ((table (make-hash-table :test #'equal)))
    (loop for (key value) on keys-and-values by #'cddr
          do (setf (gethash key table) value))
    table))

(defun %get (object &rest path)
  (loop for key in path
        do (setf object (and (hash-table-p object) (gethash key object))))
  object)

(defvar *ran* nil "The names of the means that ran, newest first.")

(defun %agent ()
  "An agent with means of every kind the rules treat differently. Each records that it ran."
  (let ((agent (actor:make-agent :name "served")))
    (flet ((means (name result &rest keys)
             (apply #'actor:register-means agent name (format nil "The ~A tool." name)
                    (lambda (args)
                      (push name *ran*)
                      (if (functionp result) (funcall result args) result))
                    keys)))
      (means "echo" (lambda (args) (gethash "text" args ""))
             :schema (%object "type" "object"
                              "properties" (%object "text" (%object "type" "string"))))
      (means "read-page" "page text" :untrusted t)
      (means "maybe-untrusted" (lambda (args) (declare (ignore args)) (actor:mark-untrusted) "read"))
      (means "send" "sent" :requires-user-intent t)
      (means "buy" "bought" :confirm (lambda (args) (declare (ignore args)) (list :credits 5)))
      (means "post" "posted" :confirm :after-untrusted)
      (means "once" "done" :max-per-turn 1)
      (means "whoami" (lambda (args) (declare (ignore args)) actor:*principal*))
      (means "broken" (lambda (args) (declare (ignore args)) (error "the means broke")))
      (means "reports-error" (lambda (args) (declare (ignore args))
                               (error 'cnd:tool-error-result :text "no such record")))
      (means "secret" "secret")
      (means "admin" "admin" :capability "admin"))
    agent))

(defparameter +offered+
  '("echo" "read-page" "maybe-untrusted" "send" "buy" "post" "once" "whoami" "broken"
    "reports-error"))

(defun %server (&rest keys)
  (apply #'srv:make-server (%agent) :only +offered+ :principal "user-1" keys))

(defun %exchange (server &rest messages)
  "%SEND-ALL, with every reply checked against the published schema of the revision its request was
sent in, and every request checked to have one reply (#1616)."
  (multiple-value-bind (replies lines) (apply #'%send-all server messages)
    (is (null (schema:exchange-problems messages replies)))
    (values replies lines)))

(defun %send-all (server &rest messages)
  "Send MESSAGES, each a hash table or a string written as it is, to SERVER through SERVE, and
return the parsed replies in order, and the raw lines."
  (let* ((input (format nil "~{~A~%~}"
                        (mapcar (lambda (m) (if (stringp m) m (jzon:stringify m))) messages)))
         (output (with-output-to-string (out)
                   (with-input-from-string (in input)
                     (srv:serve server :input in :output out))))
         (lines (remove "" (uiop:split-string output :separator '(#\Newline)) :test #'string=))
         (replies (mapcar #'jzon:parse lines)))
    (values replies lines)))

(defvar *next-id* 0)

(defun %request (method &optional params)
  (%object "jsonrpc" "2.0" "id" (incf *next-id*) "method" method
           "params" (or params (%object))))

(defun %current-request (method &rest params)
  "A request in the current revision: METHOD with PARAMS, alternating keys and values, and the
_meta every such request carries."
  (%request method (apply #'%object "_meta" (%object "io.modelcontextprotocol/protocolVersion" "2026-07-28"
                                                     "io.modelcontextprotocol/clientCapabilities" (%object))
                          params)))

(defun %call-message (name &optional arguments)
  (%request "tools/call" (%object "name" name "arguments" (or arguments (%object)))))

(defun %call (server name &optional arguments)
  "Call NAME on SERVER and return the result's text and whether isError is set."
  (let ((reply (first (%exchange server (%call-message name arguments)))))
    (values (%get (aref (%get reply "result" "content") 0) "text")
            (%get reply "result" "isError"))))

;;; --- the protocol -------------------------------------------------------------------------

(test the-server-answers-the-protocol-versions-the-client-speaks
  "The server's revisions are praxeon/mcp's client's, so the two cannot drift apart unseen."
  (is (equal mcp:+protocol-version+ srv:+protocol-version+))
  (is (equal mcp:+legacy-protocol-versions+ srv:+legacy-protocol-versions+)))

(test initialize-answers-the-legacy-version-asked-for-or-the-newest
  (let ((replies (%exchange (%server)
                            (%request "initialize" (%object "protocolVersion" "2025-06-18"))
                            (%request "initialize" (%object "protocolVersion" "1999-01-01")))))
    (is (equal "2025-06-18" (%get (first replies) "result" "protocolVersion")))
    (is (equal "2025-11-25" (%get (second replies) "result" "protocolVersion")))
    (is (hash-table-p (%get (first replies) "result" "capabilities" "tools")))
    (is (equal "praxeon" (%get (first replies) "result" "serverInfo" "name")))))

(test server-discover-answers-the-current-revision
  (let ((reply (first (%exchange (%server) (%current-request "server/discover")))))
    (is (equalp #("2026-07-28") (%get reply "result" "supportedVersions")))
    (is (equal "praxeon" (%get reply "result" "_meta" "io.modelcontextprotocol/serverInfo" "name")))))

(test a-request-for-another-current-revision-is-refused-with-the-supported-list
  (let ((replies (%exchange (%server)
                            (%request "tools/list"
                                      (%object "_meta" (%object "io.modelcontextprotocol/protocolVersion"
                                                                "2099-01-01")))
                            (%current-request "tools/list"))))
    (is (eql -32022 (%get (first replies) "error" "code")))
    (is (equalp #("2026-07-28") (%get (first replies) "error" "data" "supported")))
    ;; Control: the same request at the server's revision is answered.
    (is (vectorp (%get (second replies) "result" "tools")))))

(test a-notification-gets-no-reply-and-bad-messages-get-json-rpc-errors
  (let ((replies (%exchange (%server)
                            (%object "jsonrpc" "2.0" "method" "notifications/initialized")
                            "this is not JSON"
                            "[1, 2]"
                            (%request "no/such/method")
                            (%request "ping"))))
    (is (= 4 (length replies)))
    (is (eql -32700 (%get (first replies) "error" "code")))
    (is (eql -32600 (%get (second replies) "error" "code")))
    (is (eql -32601 (%get (third replies) "error" "code")))
    (is (hash-table-p (%get (fourth replies) "result")))))

;;; --- the published schemas (#1616) ----------------------------------------------------------

(defparameter +current-additions+ '("_meta" "cacheScope" "resultType" "ttlMs")
  "The members only a result of the current revision carries.")

(defun %members (object)
  (sort (loop for key being the hash-keys of object collect key) #'string<))

(test every-result-in-the-current-revision-carries-the-fields-it-requires
  "%EXCHANGE checks each reply against the schema; this also says which results carry which
fields, so that a check that stopped running would not go unseen."
  (let ((replies (%exchange (%server)
                            (%current-request "server/discover")
                            (%current-request "tools/list")
                            (%current-request "tools/call" "name" "echo" "arguments" (%object "text" "hi"))
                            (%current-request "tools/call" "name" "broken")
                            (%current-request "tools/call" "name" "no-such-tool"))))
    (is (= 5 (length replies)))
    (is (equal '("_meta" "cacheScope" "capabilities" "resultType" "supportedVersions" "ttlMs")
               (%members (%get (first replies) "result"))))
    (is (equal '("_meta" "cacheScope" "resultType" "tools" "ttlMs")
               (%members (%get (second replies) "result"))))
    (dolist (reply (subseq replies 0 2))
      (is (eql 0 (%get reply "result" "ttlMs")))
      (is (equal "private" (%get reply "result" "cacheScope"))))
    ;; tools/call is not a cacheable result, so it carries no caching hints.
    (dolist (reply (subseq replies 2))
      (is (equal '("_meta" "content" "isError" "resultType") (%members (%get reply "result")))))
    (dolist (reply replies)
      (is (equal "complete" (%get reply "result" "resultType"))))))

(test a-client-on-a-legacy-revision-gets-what-that-revision-defines
  "For each legacy revision, the replies satisfy its schema and hold nothing the current one added."
  (dolist (revision srv:+legacy-protocol-versions+)
    (let* ((requests (list (%request "initialize"
                                     (%object "protocolVersion" revision "capabilities" (%object)
                                              "clientInfo" (%object "name" "t" "version" "1")))
                           (%request "ping")
                           (%request "tools/list")
                           (%call-message "echo" (%object "text" "hi"))
                           (%call-message "broken")
                           (%request "no/such/method")))
           (replies (apply #'%exchange (%server) requests)))
      (is (= 6 (length replies)))
      (is (equal revision (%get (first replies) "result" "protocolVersion")))
      (is (equal '("capabilities" "protocolVersion" "serverInfo")
                 (%members (%get (first replies) "result"))))
      (is (null (%members (%get (second replies) "result"))))
      (is (equal '("tools") (%members (%get (third replies) "result"))))
      (is (equal '("content" "isError") (%members (%get (fourth replies) "result"))))
      (is (eql -32601 (%get (sixth replies) "error" "code"))))))

(test one-process-answers-both-eras-each-in-its-own-form
  "What a request gets depends on the request, not on what came before it on the same pipe."
  (let ((replies (%exchange (%server)
                            (%request "initialize" (%object "protocolVersion" "2025-06-18"))
                            (%current-request "tools/list")
                            (%request "tools/list"))))
    (is (equal "complete" (%get (second replies) "result" "resultType")))
    (is (equal '("tools") (%members (%get (third replies) "result"))))
    (is (null (intersection +current-additions+ (%members (%get (third replies) "result"))
                            :test #'equal)))))

(test a-current-request-without-its-required-fields-is-refused
  (let* ((*ran* '())
         (version "io.modelcontextprotocol/protocolVersion")
         (capabilities "io.modelcontextprotocol/clientCapabilities")
         (replies (%exchange (%server)
                             (%request "server/discover")
                             (%request "tools/call" (%object "name" "echo" "_meta" (%object version "2026-07-28")))
                             (%request "tools/call" (%object "name" "echo"
                                                             "_meta" (%object version 7 capabilities (%object))))
                             (%current-request "ping")
                             ;; No version, but a key only this revision has: not a legacy request.
                             (%request "tools/call"
                                       (%object "name" "echo"
                                                "_meta" (%object capabilities (%object)
                                                                 "io.modelcontextprotocol/clientInfo"
                                                                 (%object "name" "t" "version" "1"))))
                             (%request "tools/list" (%object "_meta" (%object "io.modelcontextprotocol/logLevel"
                                                                              "info"))))))
    (is (equal '(-32602 -32602 -32602 -32601 -32602 -32602)
               (mapcar (lambda (reply) (%get reply "error" "code")) replies)))
    (is (null *ran*))))

(test a-legacy-request-may-carry-a-meta-key-of-its-own-revision
  "2025-11-25 has a _meta key under the same prefix as the current revision's request keys."
  (let ((reply (first (%exchange (%server)
                                 (%request "tools/list"
                                           (%object "_meta" (%object "io.modelcontextprotocol/related-task"
                                                                     (%object "taskId" "t1")
                                                                     "progressToken" 1)))))))
    (is (equal '("tools") (%members (%get reply "result"))))))

(test a-tools-call-without-a-tool-name-is-refused
  (let ((*ran* '()))
    (is (equal '(-32602 -32602 -32602)
               (mapcar (lambda (reply) (%get reply "error" "code"))
                       (%exchange (%server)
                                  (%current-request "tools/call" "arguments" (%object))
                                  (%request "tools/call" (%object "arguments" (%object)))
                                  (%request "tools/call" (%object "name" 7))))))
    (is (null *ran*))))

(test an-unreadable-message-has-no-valid-reply-after-two-of-the-legacy-revisions
  "2025-06-18 and 2025-03-26 require an id on an error and allow no null, so no reply to a message
whose id could not be read satisfies them. The server answers as it does in every revision, and
the missing id is the one thing the schema finds wrong."
  (dolist (revision '("2025-11-25" "2025-06-18" "2025-03-26"))
    (let* ((messages (list (%request "initialize" (%object "protocolVersion" revision)) "not JSON"))
           (replies (apply #'%send-all (%server) messages)))
      (is (eql -32700 (%get (second replies) "error" "code")))
      (is (equal (if (equal revision "2025-11-25")
                     '()
                     (list (format nil "~A, unreadable: $ lacks \"id\"" revision)))
                 (schema:exchange-problems messages replies))))))

(test an-error-reply-to-a-message-that-could-not-be-read-has-no-id
  (let ((replies (%exchange (%server) "not JSON" "[1, 2]"
                            "{\"jsonrpc\":\"2.0\",\"id\":null,\"method\":\"ping\"}"
                            "{\"jsonrpc\":\"2.0\",\"id\":\"a\",\"method\":7}")))
    (is (equal '(-32700 -32600 -32600 -32600)
               (mapcar (lambda (reply) (%get reply "error" "code")) replies)))
    (is (equal '(nil nil nil t)
               (mapcar (lambda (reply) (nth-value 1 (gethash "id" reply))) replies)))
    (is (equal "a" (%get (fourth replies) "id")))))

(test a-tool-is-listed-with-an-object-schema-whatever-the-means-declared
  (let ((agent (actor:make-agent :name "schemas"))
        (untyped (%object "properties" (%object "q" (%object "type" "string")))))
    (actor:register-means agent "untyped" "No type." (lambda (args) (declare (ignore args)) "ran")
                          :schema untyped)
    (let* ((reply (first (%exchange (srv:make-server agent :only :all) (%current-request "tools/list"))))
           (tools (%get reply "result" "tools")))
      (is (equal "object" (%get (aref tools 0) "inputSchema" "type")))
      (is (equal "string" (%get (aref tools 0) "inputSchema" "properties" "q" "type")))
      ;; The means's own schema is left as the app wrote it.
      (is (not (nth-value 1 (gethash "type" untyped)))))))

(test the-schema-check-finds-what-codex-refused
  "The control for the check itself: v0.1.9's server/discover result, which codex-cli refused."
  (let* ((request (%current-request "server/discover"))
         (reply (jzon:parse (format nil "{\"jsonrpc\":\"2.0\",\"id\":~D,\"result\":{\"supportedVersions\":[\"2026-07-28\"],\"capabilities\":{\"tools\":{\"listChanged\":false}},\"serverInfo\":{\"name\":\"praxeon\",\"version\":\"1\"}}}"
                                    (%get request "id"))))
         (problems (schema:exchange-problems (list request) (list reply))))
    (dolist (field '("resultType" "ttlMs" "cacheScope"))
      (is (find-if (lambda (problem) (search (format nil "lacks ~S" field) problem)) problems)
          "the check did not miss ~A" field))))

(test the-schema-check-finds-an-unanswered-request-and-a-reply-to-nothing
  (let* ((request (%request "ping"))
         (other (%request "ping"))
         (reply (%object "jsonrpc" "2.0" "id" (gethash "id" request) "result" (%object))))
    (is (null (schema:exchange-problems (list request) (list reply))))
    (is (= 1 (length (schema:exchange-problems (list request other) (list reply)))))
    (is (= 1 (length (schema:exchange-problems (list request) (list reply reply)))))
    (is (= 1 (length (schema:exchange-problems '() (list reply)))))))

;;; --- which tools are offered ----------------------------------------------------------------

(test tools-list-offers-only-the-means-the-app-named
  (let* ((reply (first (%exchange (%server) (%request "tools/list"))))
         (tools (coerce (%get reply "result" "tools") 'list))
         (names (mapcar (lambda (tool) (%get tool "name")) tools)))
    (is (equal +offered+ names))
    (is (not (member "secret" names :test #'equal)))
    (let ((echo (find "echo" tools :key (lambda (tool) (%get tool "name")) :test #'equal)))
      (is (equal "The echo tool." (%get echo "description")))
      (is (equal "string" (%get echo "inputSchema" "properties" "text" "type"))))
    ;; A means registered without a schema is offered with an empty object schema.
    (is (equal "object" (%get (second tools) "inputSchema" "type")))))

(test make-server-needs-only-and-refuses-names-it-cannot-offer
  (let ((agent (%agent)))
    (signals error (srv:make-server agent))
    (signals error (srv:make-server agent :only '("echo" "no-such-means")))
    (signals error (srv:make-server agent :only '("admin")))
    (signals error (srv:make-server agent :only "echo"))
    ;; Controls: a capability the permit grants, and a plain list.
    (is (equal '("admin")
               (srv:server-tool-names (srv:make-server agent :only '("admin")
                                                             :permit (lambda (c) (equal c "admin"))))))
    (is (equal '("echo") (srv:server-tool-names (srv:make-server agent :only '("echo")))))))

(test only-all-offers-every-means-the-permit-allows-and-nothing-else
  (let ((names (srv:server-tool-names (srv:make-server (%agent) :only :all))))
    (is (member "secret" names :test #'equal))
    (is (not (member "admin" names :test #'equal)))))

;;; --- calls ----------------------------------------------------------------------------------

(test a-call-runs-the-means-and-returns-its-text
  (let ((*ran* '()))
    (multiple-value-bind (text error-p) (%call (%server) "echo" (%object "text" "hello"))
      (is (equal "hello" text))
      (is (null error-p))
      (is (equal '("echo") *ran*)))))

(test a-registered-means-the-app-did-not-name-is-not-run
  (let ((*ran* '()))
    (multiple-value-bind (text error-p) (%call (%server) "secret")
      (is (eq t error-p))
      (is (search "Not run: there is no tool named \"secret\"" text))
      ;; The text lists what the server offers, and no other means.
      (is (search "echo" text))
      (is (not (search "admin" text)))
      (is (null *ran*)))))

(test the-principal-is-bound-for-each-call
  (is (equal "user-1" (%call (%server) "whoami")))
  (is (equal "user-2" (%call (srv:make-server (%agent) :only '("whoami") :principal "user-2")
                             "whoami"))))

(test a-means-that-requires-intent-is-refused-after-untrusted-content
  (let ((*ran* '())
        (server (%server)))
    ;; Control: before anything untrusted, it runs.
    (is (equal "sent" (%call server "send")))
    (is (not (srv:server-untrusted-p server)))
    (is (equal "page text" (%call server "read-page")))
    (is (srv:server-untrusted-p server))
    (multiple-value-bind (text error-p) (%call server "send")
      (is (eq t error-p))
      (is (search "this turn has already read content from outside the conversation" text)))
    (is (equal '("read-page" "send") *ran*))
    ;; A new turn starts clean.
    (srv:new-turn server)
    (is (not (srv:server-untrusted-p server)))
    (is (equal "sent" (%call server "send")))))

(test a-means-that-marks-its-call-untrusted-makes-later-calls-untrusted
  (let ((server (%server)))
    (is (equal "read" (%call server "maybe-untrusted")))
    (is (srv:server-untrusted-p server))
    (is (eq t (nth-value 1 (%call server "send"))))))

(test untrusted-content-stays-read-across-separate-serve-calls
  "SERVE returning, as it does when one host's input ends, does not start a new turn."
  (let ((server (%server)))
    (%call server "read-page")
    (is (eq t (nth-value 1 (%call server "send"))))))

(test a-confirmed-means-needs-an-on-hold-function-and-a-principal
  (let ((*ran* '()))
    ;; No ON-HOLD function: not run.
    (multiple-value-bind (text error-p) (%call (%server) "buy")
      (is (eq t error-p))
      (is (equal "Not run: no confirmation was available." text)))
    ;; An ON-HOLD function but no principal: not run, and the function is not asked.
    (let ((asked nil))
      (is (eq t (nth-value 1 (%call (srv:make-server (%agent) :only '("buy")
                                                     :on-hold (lambda (call)
                                                                (setf asked call) :approve))
                                    "buy"))))
      (is (null asked)))
    (is (null *ran*))
    ;; Control: approved, it runs, and the function saw the call.
    (let* ((seen nil)
           (server (%server :on-hold (lambda (call) (setf seen call) :approve))))
      (is (equal "bought" (%call server "buy")))
      (is (equal '("buy") *ran*))
      (is (equal "user-1" (getf seen :principal)))
      (is (equal "buy" (getf seen :name)))
      (is (equal '(:credits 5) (getf seen :estimate)))
      (is (null (getf seen :untrusted))))))

(test a-declined-call-gets-the-apps-reason-and-hold-counts-as-no-confirmation
  (let ((*ran* '()))
    (is (equal "The user said no."
               (%call (%server :on-hold (lambda (call) (declare (ignore call))
                                          '(:decline "The user said no.")))
                      "buy")))
    (is (equal "Not run: the user declined."
               (%call (%server :on-hold (lambda (call) (declare (ignore call)) :decline)) "buy")))
    (is (equal "Not run: no confirmation was available."
               (%call (%server :on-hold (lambda (call) (declare (ignore call)) :hold)) "buy")))
    (is (null *ran*))))

(test a-means-confirmed-after-untrusted-content-asks-only-then-and-says-so
  "A means registered with :CONFIRM alone also requires the user's intent, so once untrusted
content is read it is refused before anyone is asked. :CONFIRM :AFTER-UNTRUSTED runs without
asking in a clean turn and asks afterwards, telling the ON-HOLD function what was read."
  (let* ((seen nil)
         (server (%server :on-hold (lambda (call) (setf seen call) :approve))))
    (is (equal "posted" (%call server "post")))
    (is (null seen))
    (%call server "read-page")
    (is (eq t (nth-value 1 (%call server "buy"))))
    (is (null seen))
    (is (equal "posted" (%call server "post")))
    (is (equal "post" (getf seen :name)))
    (is (eq :turn (getf (getf seen :untrusted) :scope)))))

(test a-per-turn-limit-holds-across-calls-until-a-new-turn
  (let ((server (%server)))
    (is (equal "done" (%call server "once")))
    (multiple-value-bind (text error-p) (%call server "once")
      (is (eq t error-p))
      (is (search "at most 1 time" text)))
    (srv:new-turn server)
    (is (equal "done" (%call server "once")))))

(test a-failing-means-is-an-error-result-and-the-server-keeps-answering
  (let ((replies (%exchange (%server) (%call-message "broken") (%call-message "reports-error")
                            (%call-message "echo" (%object "text" "after")))))
    (is (eq t (%get (first replies) "result" "isError")))
    (is (search "The tool failed." (%get (aref (%get (first replies) "result" "content") 0) "text")))
    ;; A means that signals TOOL-ERROR-RESULT chooses the text the host gets.
    (is (equal "no such record" (%get (aref (%get (second replies) "result" "content") 0) "text")))
    (is (eq t (%get (second replies) "result" "isError")))
    (is (equal "after" (%get (aref (%get (third replies) "result" "content") 0) "text")))))

;;; --- #1538's review -------------------------------------------------------------------------

(defun %allow-agent ()
  "An agent with a search that records the URL it returns, a fetch whose :ALLOW predicate accepts
only URLs a search in this turn returned and signals for \"boom\", a page reader, and a means that
reports whether the turn has read untrusted content."
  (let ((agent (actor:make-agent :name "allow")))
    (flet ((means (name function &rest keys)
             (apply #'actor:register-means agent name (format nil "The ~A tool." name)
                    (lambda (args) (push name *ran*) (funcall function args))
                    keys)))
      (means "search" (lambda (args) (declare (ignore args))
                        (actor:note-turn-urls (list "https://found.example/a"))
                        "https://found.example/a"))
      (means "fetch" (lambda (args) (gethash "url" args))
             :allow (lambda (args agent)
                      (let ((url (gethash "url" args)))
                        (when (equal url "boom") (error "the predicate broke"))
                        (member url (actor:turn-urls agent) :test #'equal))))
      (means "read-page" (lambda (args) (declare (ignore args)) "page text") :untrusted t)
      (means "untrusted-yet" (lambda (args) (declare (ignore args))
                               (if (actor:turn-untrusted-p agent) "yes" "no"))))
    agent))

(test an-allow-predicate-accepts-refuses-and-a-signal-refuses-and-search-urls-count
  (let* ((*ran* '())
         (agent (%allow-agent))
         (server (srv:make-server agent :only :all :principal "user-1")))
    (flet ((fetch (url) (%call server "fetch" (%object "url" url))))
      ;; Before any search, the URL is not one a search returned.
      (multiple-value-bind (text error-p) (fetch "https://found.example/a")
        (is (eq t error-p))
        (is (search "does not allow this call" text)))
      (is (not (member "fetch" *ran* :test #'equal)))
      (is (equal "https://found.example/a" (%call server "search")))
      ;; The URL that search returned, under the same call guard, is now allowed.
      (multiple-value-bind (text error-p) (fetch "https://found.example/a")
        (is (equal "https://found.example/a" text))
        (is (not (eq t error-p))))
      (is (= 1 (count "fetch" *ran* :test #'equal)))
      (multiple-value-bind (text error-p) (fetch "https://other.example/")
        (is (eq t error-p))
        (is (search "does not allow this call" text)))
      (multiple-value-bind (text error-p) (fetch "boom")
        (is (eq t error-p))
        (is (search "does not allow this call" text)))
      (is (= 1 (count "fetch" *ran* :test #'equal)) "a refused call ran"))
    ;; The agent's own turn guard was neither read nor rebuilt.
    (is (null (actor::agent-guard agent)))))

(test a-running-means-sees-the-call-guards-untrusted-state
  (let ((server (srv:make-server (%allow-agent) :only :all)))
    (is (equal "no" (%call server "untrusted-yet")))
    (%call server "read-page")
    (is (equal "yes" (%call server "untrusted-yet")))))

(test tools-list-leaves-out-a-means-the-permit-no-longer-allows
  (let* ((granted t)
         (agent (%agent))
         (server (srv:make-server agent :only '("echo" "admin")
                                        :permit (lambda (c) (and granted (equal c "admin"))))))
    (flet ((names ()
             (map 'list (lambda (tool) (%get tool "name"))
                  (%get (first (%exchange server (%request "tools/list"))) "result" "tools"))))
      (is (equal '("echo" "admin") (names)))
      (setf granted nil)
      (is (equal '("echo") (names)))
      (setf granted t)
      ;; A means re-registered with a capability the permit does not grant is left out too.
      (actor:register-means agent "echo" "The echo tool." (lambda (args) (declare (ignore args)) "x")
                            :capability "other")
      (is (equal '("admin") (names))))))

(test arguments-that-are-not-an-object-are-refused-and-nothing-runs
  (let ((*ran* '())
        (server (%server)))
    (dolist (arguments '("[]" "\"text\"" "3"))
      (let ((reply (first (%exchange server (format nil "{\"jsonrpc\":\"2.0\",\"id\":7,\"method\":\"tools/call\",\"params\":{\"name\":\"echo\",\"arguments\":~A}}" arguments)))))
        (is (eql -32602 (%get reply "error" "code")) "arguments ~A" arguments)))
    (is (null *ran*))
    ;; Omitted, or null, the arguments are an empty object and the call runs.
    (dolist (line '("{\"jsonrpc\":\"2.0\",\"id\":8,\"method\":\"tools/call\",\"params\":{\"name\":\"echo\"}}"
                    "{\"jsonrpc\":\"2.0\",\"id\":9,\"method\":\"tools/call\",\"params\":{\"name\":\"echo\",\"arguments\":null}}"))
      (let ((reply (first (%exchange server line))))
        (is (equal "" (%get (aref (%get reply "result" "content") 0) "text")))))
    (is (= 2 (count "echo" *ran* :test #'equal)))))

(test a-message-without-json-rpc-2-0-is-refused-and-nothing-runs
  (let ((*ran* '())
        (server (%server)))
    (let ((replies (%exchange server
                              "{\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"echo\"}}"
                              "{\"jsonrpc\":\"1.0\",\"id\":2,\"method\":\"tools/call\",\"params\":{\"name\":\"echo\"}}"
                              "{\"method\":\"notifications/initialized\"}"
                              (%request "ping"))))
      (is (= 3 (length replies)))
      (is (eql -32600 (%get (first replies) "error" "code")))
      (is (eql 1 (%get (first replies) "id")))
      (is (eql -32600 (%get (second replies) "error" "code")))
      (is (hash-table-p (%get (third replies) "result"))))
    (is (null *ran*))))

(test a-call-leaves-the-agents-history-and-taint-alone
  (let* ((server (%server))
         (agent (srv:server-agent server)))
    (%call server "read-page")
    (is (null (actor:agent-history agent)))
    (is (null (actor:agent-conversation-taint agent)))))

(test the-log-names-the-tool-and-never-its-arguments-or-result
  (let ((log (make-string-output-stream))
        (appenders (copy-list (log4cl:logger-appenders log4cl:*root-logger*)))
        (level (log4cl:logger-log-level log4cl:*root-logger*))
        (layout aion/log:*layout*))
    (unwind-protect
         (progn (aion/log:setup :env :dev :level :info :stream log)
                (%call (%server) "echo" (%object "text" "argument-7f3a")))
      (log4cl:remove-all-appenders log4cl:*root-logger*)
      (dolist (appender appenders) (log4cl:add-appender log4cl:*root-logger* appender))
      (log4cl:set-log-level log4cl:*root-logger* level)
      (setf aion/log:*layout* layout))
    (let ((text (get-output-stream-string log)))
      ;; Control: the line is there, so its absence below is about the content.
      (is (search "praxeon/mcp-server: tool call" text))
      (is (search "echo" text))
      (is (not (search "argument-7f3a" text))))))

;;; --- over a pipe, to a child process ----------------------------------------------------------

(defparameter *child*
  (asdf:system-relative-pathname :praxeon "tests/mcp-server-child.lisp"))

(defun %quicklisp-setup ()
  (namestring (merge-pathnames "setup.lisp"
                               (symbol-value (find-symbol "*QUICKLISP-HOME*" "QL")))))

(defun %child-command ()
  (list (namestring sb-ext:*runtime-pathname*)
        "--core" (namestring sb-ext:*core-pathname*)
        "--script" (namestring *child*) (%quicklisp-setup)))

(test a-child-process-serves-over-its-stdin-and-stdout-and-writes-only-protocol
  (let* ((command (%child-command))
         (process (sb-ext:run-program (first command) (rest command)
                                      :wait nil :input :stream :output :stream
                                      :error nil :external-format :utf-8))
         (lines '()))
    (unwind-protect
         (let ((in (sb-ext:process-input process)))
           (dolist (message (list (%request "initialize" (%object "protocolVersion" "2025-11-25"))
                                  (%object "jsonrpc" "2.0" "method" "notifications/initialized")
                                  (%request "tools/list")
                                  (%call-message "echo" (%object "text" "über"))
                                  (%call-message "read-page")
                                  (%call-message "send")
                                  (%call-message "secret")))
             (write-line (jzon:stringify message) in))
           (close in)
           (setf lines (loop for line = (read-line (sb-ext:process-output process) nil)
                             while line collect line))
           (sb-ext:process-wait process))
      (when (sb-ext:process-alive-p process) (sb-ext:process-kill process 9)))
    (is (eql 0 (sb-ext:process-exit-code process)))
    ;; Every line on stdout is a protocol message: six replies, nothing printed while loading.
    ;; The first request asked for 2025-11-25, so that is the revision each reply must satisfy.
    (is (null (loop for line in lines
                    for method in '("initialize" "tools/list" "tools/call" "tools/call" "tools/call" "tools/call")
                    append (schema:reply-problems (jzon:parse line) method "2025-11-25"))))
    (is (= 6 (length lines)))
    (let ((replies (mapcar #'jzon:parse lines)))
      (flet ((text (n) (%get (aref (%get (nth n replies) "result" "content") 0) "text"))
             (error-p (n) (%get (nth n replies) "result" "isError")))
        (is (equal "child-server" (%get (first replies) "result" "serverInfo" "name")))
        (is (equal '("echo" "read-page" "send" "whoami")
                   (map 'list (lambda (tool) (%get tool "name"))
                        (%get (second replies) "result" "tools"))))
        (is (equal "über" (text 2)))
        (is (equal "page text" (text 3)))
        (is (eq t (error-p 4)))
        (is (search "this turn has already read content" (text 4)))
        (is (eq t (error-p 5)))
        (is (search "no tool named \"secret\"" (text 5)))))))

(test praxeon-mcps-client-reads-the-child-servers-tools-and-results
  "praxeon/mcp's client is the second, independent reader of what the server writes."
  (let* ((connection (mcp:make-connection :name "child" :command (%child-command)
                                          :environment :inherit
                                          :timeout 300 :call-timeout 300))
         (client (mcp:make-client connection)))
    (unwind-protect
         (let ((tools (mcp:list-tools client)))
           (is (equal '("echo" "read-page" "send" "whoami") (mapcar #'mcp:tool-name tools)))
           ;; The client speaks the current revision first, and the server answers it.
           (is (eq :modern (mcp:client-era client)))
           (flet ((call (name &optional (arguments (%object)))
                    (mcp:call-tool client (find name tools :key #'mcp:tool-name :test #'equal)
                                   arguments)))
             (is (equal "hello" (call "echo" (%object "text" "hello"))))
             (is (equal "user-1" (call "whoami")))
             ;; Control first: send runs before anything untrusted.
             (is (equal "sent" (call "send")))
             (is (equal "page text" (call "read-page")))
             (let ((refused (handler-case (progn (call "send") nil)
                              (mcp:tool-error (e) e))))
               (is (typep refused 'mcp:tool-error))
               (is (and refused
                        (search "this turn has already read content"
                                (cnd:tool-error-result-text refused)))))))
      (mcp:close-client client))))

;;; --- asking the app (#1618) ---------------------------------------------------------------

(test a-child-server-asks-the-app-before-a-confirm-call
  "As a CLI's server does: another process, with only the environment variable to find the app by."
  (let* ((asked '()) (answer nil) (link (link:make-link))
         (door (link:open-door link (lambda (call gone-p)
                                      (declare (ignore gone-p))
                                      (push call asked)
                                      answer)))
         (client (mcp:make-client
                  (mcp:make-connection
                   :name "child" :command (%child-command)
                   :environment (append
                                 (loop for entry in (sb-ext:posix-environ)
                                       for at = (position #\= entry)
                                       when (and at (plusp at))
                                         collect (cons (subseq entry 0 at) (subseq entry (1+ at))))
                                 (list (cons "PRAXEON_APPROVALS"
                                             (uiop:native-namestring (link:door-path door)))))
                   :timeout 300 :call-timeout 300))))
    (unwind-protect
         (let ((tools (mcp:list-tools client)))
           (flet ((call (name arguments)
                    (handler-case
                        (mcp:call-tool client (find name tools :key #'mcp:tool-name :test #'equal)
                                       arguments)
                      (mcp:tool-error (e) (list :error (cnd:tool-error-result-text e))))))
             ;; The control: a tool that is not :confirm asks nobody.
             (is (equal "hello" (call "echo" (%object "text" "hello"))))
             (is (null asked))
             (setf answer :approve)
             (is (equal "published über" (call "publish" (%object "text" "über"))))
             (is (equal "publish" (getf (first asked) :name)))
             (is (equal "über" (gethash "text" (getf (first asked) :arguments))))
             (is (null (getf (first asked) :untrusted)))
             (setf answer '(:decline "The user said no."))
             (let ((refused (call "publish" (%object "text" "x"))))
               (is (eq :error (and (consp refused) (first refused))))
               (is (search "The user said no." (princ-to-string refused))))
             ;; The server says so itself once it has returned something untrusted.
             (call "read-page" (%object))
             (setf answer :approve)
             (is (equal "published y" (call "publish" (%object "text" "y"))))
             (is-true (getf (first asked) :untrusted))
             (is (eql 3 (length asked)))
             ;; The session has ended, and the server still runs.
             (link:close-door link door)
             (is (eq :error (let ((r (call "publish" (%object "text" "z")))) (and (consp r) (first r)))))
             (is (eql 3 (length asked)))))
      (link:close-link link)
      (mcp:close-client client))))

(test ask-the-app-with-no-app-to-ask-says-no
  (if (uiop:getenvp "PRAXEON_APPROVALS")
      (skip "PRAXEON_APPROVALS is set here")
      (is (eq :decline (first (funcall (srv:ask-the-app) (list :name "x" :arguments nil))))))
  ;; What the assistant sets when it could make no file (assistant-tests.lisp).
  (is (eq :decline (first (funcall (srv:ask-the-app "") (list :name "x" :arguments nil)))))
  (is (eq :decline (first (funcall (srv:ask-the-app "/no/such/file")
                                   (list :name "x" :arguments nil))))))
