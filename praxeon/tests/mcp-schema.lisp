;;;; mcp-schema.lisp --- checks MCP messages against the protocol's published JSON Schemas (#1616)
;;;;
;;;; tests/fixtures/mcp-schema/ holds the schema of each revision praxeon speaks, as the
;;;; specification's repository publishes it, pinned in ASSETS.pin there. The tests of
;;;; praxeon/mcp and praxeon/mcp-server call this for every message the client and the server
;;;; write, so a field a revision requires cannot go missing unseen.
;;;;
;;;; The validator covers the JSON Schema keywords these files use and signals an error for any
;;;; other, so a newer schema is never passed on a rule nothing checked. `format' is the one
;;;; constraint that is read and not checked. It is for tests: PRAXEON/STRUCTURED has the check
;;;; an app's own schemas get.

(cl:defpackage #:praxeon/mcp/test-schema
  (:use #:cl)
  (:local-nicknames (#:jzon #:com.inuoe.jzon))
  (:export #:+revisions+ #:value-problems #:definition-problems #:request-problems
           #:reply-problems #:exchange-problems #:client-problems))

(cl:in-package #:praxeon/mcp/test-schema)

(defparameter +revisions+ '("2026-07-28" "2025-11-25" "2025-06-18" "2025-03-26")
  "The protocol revisions with a pinned schema, newest first.")

(defparameter +current+ (first +revisions+))

(defvar *schemas* (make-hash-table :test #'equal) "Revision -> its parsed schema.")

(defun schema (revision)
  (or (gethash revision *schemas*)
      (progn
        (unless (member revision +revisions+ :test #'equal)
          (error "no schema is pinned for the MCP revision ~S" revision))
        (setf (gethash revision *schemas*)
              (jzon:parse (asdf:system-relative-pathname
                           :praxeon (format nil "tests/fixtures/mcp-schema/~A.json" revision)))))))

(defun definitions (revision)
  (let ((schema (schema revision)))
    (or (gethash "$defs" schema) (gethash "definitions" schema)
        (error "the schema of ~A has no definitions" revision))))

(defun %get (object &rest path)
  (loop for key in path
        do (setf object (and (hash-table-p object) (gethash key object))))
  object)

;;; --- the validator ------------------------------------------------------------------------
;;;
;;; Values are as jzon parses them: false is NIL, null the symbol NULL, an array a vector.

(defparameter +annotations+ '("$schema" "$defs" "definitions" "description" "title" "default"
                              "examples" "deprecated" "format")
  "Keywords that are read past.")

(defun %type-p (value type)
  (cond ((string= type "string") (stringp value))
        ((string= type "integer") (or (integerp value)
                                      (and (realp value) (= value (ffloor value)))))
        ((string= type "number") (realp value))
        ((string= type "boolean") (and (member value '(t nil)) t))
        ((string= type "array") (and (vectorp value) (not (stringp value))))
        ((string= type "object") (hash-table-p value))
        ((string= type "null") (eq value 'null))
        (t (error "unknown JSON Schema type ~S" type))))

(defun %resolve (reference root)
  (let ((parts (uiop:split-string reference :separator "/")))
    (unless (and (= 3 (length parts)) (string= "#" (first parts)))
      (error "a $ref of an unknown form: ~S" reference))
    (or (%get root (second parts) (third parts))
        (error "a $ref to nothing: ~S" reference))))

(defun value-problems (value schema root &optional (path "$"))
  "What is wrong with VALUE, a parsed JSON value, under SCHEMA, as a list of strings that name
the place. ROOT is the document SCHEMA's $refs point into."
  (cond
    ((eq schema t) '())
    ((null schema) (list (format nil "~A is not allowed" path)))
    (t
     (let ((problems '()))
       (flet ((problem (control &rest arguments)
                (push (format nil "~A ~?" path control arguments) problems))
              (check (sub-value sub-schema sub-path)
                (setf problems (append (reverse (value-problems sub-value sub-schema root sub-path))
                                       problems))))
         (maphash
          (lambda (keyword rule)
            (cond
              ((member keyword +annotations+ :test #'string=))
              ((string= keyword "$ref") (check value (%resolve rule root) path))
              ((string= keyword "type")
               (unless (if (stringp rule)
                           (%type-p value rule)
                           (some (lambda (type) (%type-p value type)) rule))
                 (problem "is not of type ~A" (if (stringp rule) rule (coerce rule 'list)))))
              ((string= keyword "const")
               (unless (equal value rule) (problem "is ~S, not ~S" value rule)))
              ((string= keyword "enum")
               (unless (find value rule :test #'equal)
                 (problem "is ~S, not one of ~S" value (coerce rule 'list))))
              ((string= keyword "anyOf")
               (unless (some (lambda (sub) (null (value-problems value sub root path))) rule)
                 (problem "matches none of the ~D forms allowed" (length rule))))
              ((string= keyword "allOf")
               (loop for sub across rule do (check value sub path)))
              ((string= keyword "minimum")
               (when (and (realp value) (< value rule)) (problem "is below ~A" rule)))
              ((string= keyword "maximum")
               (when (and (realp value) (> value rule)) (problem "is above ~A" rule)))
              ((string= keyword "maxItems")
               (when (and (%type-p value "array") (> (length value) rule))
                 (problem "has more than ~D items" rule)))
              ((string= keyword "items")
               (when (%type-p value "array")
                 (loop for item across value
                       for i from 0
                       do (check item rule (format nil "~A[~D]" path i)))))
              ((string= keyword "required")
               (when (hash-table-p value)
                 (loop for name across rule
                       unless (nth-value 1 (gethash name value))
                         do (problem "lacks ~S" name))))
              ((string= keyword "properties")
               (when (hash-table-p value)
                 (maphash (lambda (name sub)
                            (multiple-value-bind (member present) (gethash name value)
                              (when present (check member sub (format nil "~A.~A" path name)))))
                          rule)))
              ((string= keyword "additionalProperties")
               (when (hash-table-p value)
                 (let ((named (gethash "properties" schema)))
                   (maphash (lambda (name member)
                              (unless (and named (nth-value 1 (gethash name named)))
                                (check member rule (format nil "~A.~A" path name))))
                            value))))
              (t (error "the MCP schema uses ~S, which this validator does not check" keyword))))
          schema))
       (nreverse problems)))))

(defun definition-problems (value name revision)
  "What is wrong with VALUE as REVISION's definition NAME."
  (value-problems value
                  (or (gethash name (definitions revision))
                      (error "the ~A schema has no definition ~A" revision name))
                  (schema revision)))

;;; --- whole messages -----------------------------------------------------------------------

(defun %first-definition (revision &rest names)
  "The first of NAMES that REVISION defines; the revisions renamed a few."
  (or (find-if (lambda (name) (nth-value 1 (gethash name (definitions revision)))) names)
      (error "the ~A schema has none of ~S" revision names)))

(defun %method-definition (method revision)
  "The name of REVISION's definition of the request or notification METHOD, or NIL."
  (loop for name being the hash-keys of (definitions revision) using (hash-value definition)
        when (equal method (%get definition "properties" "method" "const"))
          return name))

(defun %extension-method-p (method)
  "Whether METHOD belongs to the Tasks extension, which has a schema of its own."
  (uiop:string-prefix-p "tasks/" method))

(defun request-problems (message revision)
  "What is wrong with MESSAGE, a request or a notification, under REVISION."
  (let* ((method (%get message "method"))
         (request-p (nth-value 1 (gethash "id" message)))
         (definition (and (stringp method) (%method-definition method revision))))
    (append (definition-problems message (if request-p "JSONRPCRequest" "JSONRPCNotification") revision)
            (cond (definition (definition-problems message definition revision))
                  ((and (stringp method) (equal revision +current+) (%extension-method-p method))
                   (definition-problems (%get message "params") "RequestParams" revision))
                  (t (list (format nil "~S is not a method of ~A" method revision)))))))

(defun %result-definition (method result revision)
  "The name of the definition RESULT, the answer to METHOD, must satisfy under REVISION."
  (let ((type (and (equal revision +current+) (%get result "resultType")))
        (request (and method (%method-definition method revision))))
    (cond ((and (equal type "input_required")
                (member method '("tools/call" "resources/read" "prompts/get") :test #'equal))
           "InputRequiredResult")
          ((equal type "task") "Result")
          (request
           (%first-definition revision
                              (format nil "~AResult" (subseq request 0 (search "Request" request :from-end t)))
                              "EmptyResult"))
          (t "Result"))))

(defun reply-problems (message method revision)
  "What is wrong with MESSAGE, a server's reply to the request METHOD, under REVISION. METHOD is
NIL for a reply to something that could not be read."
  (cond ((not (hash-table-p message)) (list "$ is not an object"))
        ((nth-value 1 (gethash "error" message))
         (append (definition-problems message
                                      (%first-definition revision "JSONRPCErrorResponse" "JSONRPCError")
                                      revision)
                 (when (and (equal revision +current+)
                            (eql -32022 (%get message "error" "code")))
                   (definition-problems message "UnsupportedProtocolVersionError" revision))))
        (t
         (append (definition-problems message
                                      (%first-definition revision "JSONRPCResultResponse" "JSONRPCResponse")
                                      revision)
                 (value-problems (gethash "result" message)
                                 (gethash (%result-definition method (gethash "result" message) revision)
                                          (definitions revision))
                                 (schema revision) "$.result")))))

(defparameter +version-key+ "io.modelcontextprotocol/protocolVersion")

(defun %answerable-p (message)
  "Whether MESSAGE is a request a server must answer under its id."
  (and (stringp (%get message "method"))
       (or (stringp (gethash "id" message)) (integerp (gethash "id" message)))))

(defun exchange-problems (requests replies)
  "What is wrong with REPLIES, a server's parsed answers to REQUESTS, the messages one client
sent it in order. Each is checked under the revision its request was sent in: the current one for
a request that carries a version in its _meta, and for server/discover, and otherwise the revision
that the last `initialize' answered, or the newest legacy one before any. A request that got no
reply, and a reply whose id no message had or that is one too many for its id, are problems too. A
reply that carries no id answers a message that could not be read. REQUESTS may hold strings,
which are messages written as they are."
  (let ((sent (make-hash-table :test #'equal)) ; id -> the messages with it not yet answered
        (legacy (second +revisions+))
        (problems '()))
    (dolist (request requests)
      (let ((message (if (stringp request) (ignore-errors (jzon:parse request)) request)))
        (when (and (hash-table-p message) (nth-value 1 (gethash "id" message)))
          (setf (gethash (gethash "id" message) sent)
                (append (gethash (gethash "id" message) sent) (list message))))))
    (dolist (reply replies)
      (multiple-value-bind (id has-id) (if (hash-table-p reply) (gethash "id" reply) (values nil nil))
        (let* ((request (and has-id (pop (gethash id sent))))
               (method (%get request "method"))
               (answered (%get reply "result" "protocolVersion")))
          (when (and has-id (null request))
            (push (format nil "a reply has the id ~S, which no unanswered message has" id) problems))
          (when (and (equal method "initialize") (member answered +revisions+ :test #'equal))
            (setf legacy answered))
          (let ((revision (cond ((null request) legacy)
                                ((or (equal method "server/discover")
                                     (%get request "params" "_meta" +version-key+))
                                 +current+)
                                (t legacy))))
            (dolist (problem (reply-problems reply (and (stringp method) method) revision))
              (push (format nil "~A, ~A: ~A" revision (or method "unreadable") problem) problems))))))
    (maphash (lambda (id messages)
               (dolist (message messages)
                 (when (%answerable-p message)
                   (push (format nil "~A, id ~S, got no reply" (gethash "method" message) id) problems))))
             sent)
    (nreverse problems)))

(defun client-problems (messages &key (legacy (second +revisions+)))
  "What is wrong with MESSAGES, the parsed messages a client sent one server, in order. A message
whose _meta carries a version is checked under the current revision, `initialize' under the
revision it asks for, and any other under LEGACY, the revision the server negotiated, once
`initialize' has been sent. Before that, a message without a version is a notification of the
current revision."
  (let ((initialized nil))
    (loop for message in messages
          for method = (%get message "method")
          for revision = (cond ((%get message "params" "_meta" +version-key+) +current+)
                               ((equal method "initialize")
                                (setf initialized t)
                                (let ((asked (%get message "params" "protocolVersion")))
                                  (if (member asked +revisions+ :test #'equal) asked legacy)))
                               (initialized legacy)
                               (t +current+))
          append (mapcar (lambda (problem)
                           (format nil "~A, ~A: ~A" revision (or method "a response") problem))
                         (if method
                             (request-problems message revision)
                             (reply-problems message nil revision))))))
