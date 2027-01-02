;;;; structured.lisp --- ask for a record and get a record (pre-publication issue 416).
;;;;
;;;; The problem this removes: the only way to get structured output before this was to
;;;; describe the shape in the system prompt and parse whatever text came back. That fails
;;;; two ways. The model returns prose around the JSON, and the model returns a field with
;;;; the right name and the wrong type. Neither is detectable without the schema, and the
;;;; caller already wrote the schema down when it built the tool-spec.
;;;;
;;;; So: force the named tool, take the arguments the model returned, and check them against
;;;; that spec before handing them back. A provider that cannot force a tool but takes a schema
;;;; as response_format is asked that way instead, and the JSON object in its reply's text is
;;;; checked the same way (#680).
;;;;
;;;; NO PARTIAL RESULTS. A half-valid record is the failure this exists to remove, so a
;;;; result that fails validation is signalled rather than returned with the bad fields
;;;; dropped or defaulted. The caller can repair, re-ask, or give up; it cannot accidentally
;;;; store something that looks like a record and is not.

(in-package #:praxeon/llm)

(defparameter *default-structured-attempts* 3
  "How many times GENERATE-STRUCTURED will ask before giving up, counting the first.

Bounded because the repair loop asks a model to fix its own output, and a model that cannot
produce the shape will not start doing so on the fourth try. An unbounded loop against a
metered API is a bill rather than a retry.")

;;; --- validating the returned arguments --------------------------------------

(defun %schema-get (schema key)
  (and (hash-table-p schema) (gethash key schema)))

(defun %json-array-p (value)
  "Whether VALUE is a JSON array: a vector, as the parser makes, or a list in a schema or arguments
written in Lisp. NIL is JSON false, and a string is a vector in Lisp, so neither counts."
  (or (consp value) (and (vectorp value) (not (stringp value)))))

(defun %json-type-matches-p (value type)
  "Does VALUE satisfy the JSON-schema TYPE, a name or an array of names?

An unknown type name returns T rather than refusing: this validates what it understands and does
not pretend to be a JSON-schema implementation, which would fail in a way a caller could not
predict."
  (cond
    ((%json-array-p type) (some (lambda (name) (%json-type-matches-p value name)) type))
    ((not (stringp type)) t)
    ((string= type "string") (stringp value))
    ((string= type "integer") (integerp value))
    ((string= type "number") (realp value))
    ((string= type "boolean") (member value '(t nil :false)))
    ((string= type "array") (%json-array-p value))
    ((string= type "object") (hash-table-p value))
    ((string= type "null") (eq value 'null))
    (t t)))

(defun %same-json-p (a b)
  "Whether A and B are the same JSON value. 1 and 1.0 are, and strings are compared by case."
  (cond ((and (stringp a) (stringp b)) (string= a b))
        ((and (realp a) (realp b)) (= a b))
        ((and (hash-table-p a) (hash-table-p b))
         (and (= (hash-table-count a) (hash-table-count b))
              (loop for key being the hash-keys of a using (hash-value value)
                    always (multiple-value-bind (other present) (gethash key b)
                             (and present (%same-json-p value other))))))
        ((and (%json-array-p a) (%json-array-p b))
         (and (= (length a) (length b)) (every #'%same-json-p a b)))
        (t (or (eql a b) (and (member a '(nil :false)) (member b '(nil :false)))))))

(defun %closed-object-p (schema)
  "Whether SCHEMA allows no property beyond the ones it names. With patternProperties, which is not
read here, it may allow more, so it does not count as closed."
  (multiple-value-bind (additional present) (gethash "additionalProperties" schema)
    (and present (member additional '(nil :false))
         (not (nth-value 1 (gethash "patternProperties" schema))))))

(defparameter +schema-limits+
  (flet ((size (value) (and (%json-array-p value) (length value)))
         (text (value) (and (stringp value) (length value)))
         (size-of-number (value) (and (realp value) value)))
    (list (list "minLength" #'text #'>= "should have at least ~A character~:P")
          (list "maxLength" #'text #'<= "should have at most ~A character~:P")
          (list "minItems" #'size #'>= "should have at least ~A item~:P")
          (list "maxItems" #'size #'<= "should have at most ~A item~:P")
          (list "minimum" #'size-of-number #'>= "should be at least ~A")
          (list "maximum" #'size-of-number #'<= "should be at most ~A")
          (list "exclusiveMinimum" #'size-of-number #'> "should be more than ~A")
          (list "exclusiveMaximum" #'size-of-number #'< "should be less than ~A")))
  "The keywords that limit a value by a number: the keyword; a function from a value to what is
compared, NIL for a value the keyword does not apply to; the comparison; and the problem's text.")

(defun %place (path)
  (if (string= path "") "the argument object" (format nil "property ~S" path)))

(defun %inside (path name)
  (if (string= path "") name (format nil "~A.~A" path name)))

(defun %top-level-schema (schema)
  "SCHEMA with only its required properties and the types of its properties, for a tool-spec whose
CHECK is :TOP-LEVEL."
  (let ((top (make-hash-table :test #'equal)) (types (make-hash-table :test #'equal))
        (properties (%schema-get schema "properties")) (required (%schema-get schema "required")))
    (when (hash-table-p properties)
      (loop for name being the hash-keys of properties using (hash-value spec)
            for type = (%schema-get spec "type")
            when type do (setf (gethash name types) (make-hash-table :test #'equal)
                               (gethash "type" (gethash name types)) type)))
    (setf (gethash "properties" top) types)
    (when required (setf (gethash "required" top) required))
    top))

(defun %schema-problems (schema value path)
  "The problems with VALUE, which is at PATH in the arguments, against SCHEMA, in order. Nothing
below a value of the wrong type is looked at. A schema with a $ref is not read, because what it
refers to, and what its other keys then mean, is not known here."
  (when (and (hash-table-p schema) (not (nth-value 1 (gethash "$ref" schema))))
    (let ((type (gethash "type" schema)) (problems '()))
      (flet ((problem (control &rest arguments)
               (push (format nil "~A ~?" (%place path) control arguments) problems)))
        (cond
          ((and (eq value 'null) (eq t (gethash "nullable" schema))))
          ((and type (not (%json-type-matches-p value type)))
           (problem "should be of type ~:[~A~;~{~A~^ or ~}~]" (%json-array-p type)
                    (if (%json-array-p type) (coerce type 'list) type)))
          (t
           (let ((enum (gethash "enum" schema)))
             (when (and (%json-array-p enum) (notany (lambda (one) (%same-json-p one value)) enum))
               (problem "should be one of ~{~A~^, ~}"
                        (map 'list #'com.inuoe.jzon:stringify enum))))
           (loop for (key measure test text) in +schema-limits+
                 for limit = (gethash key schema)
                 for size = (funcall measure value)
                 when (and (realp limit) size (not (funcall test size limit)))
                   do (problem text limit))
           (when (hash-table-p value)
             (let ((properties (gethash "properties" schema)) (required (gethash "required" schema)))
               (when (%json-array-p required)
                 (map nil (lambda (name)
                            (unless (nth-value 1 (gethash name value))
                              (push (format nil "required property ~S is missing" (%inside path name))
                                    problems)))
                      required))
               (loop for name being the hash-keys of value using (hash-value one)
                     do (multiple-value-bind (spec named)
                            (if (hash-table-p properties) (gethash name properties) (values nil nil))
                          (cond (named
                                 (setf problems (revappend (%schema-problems spec one (%inside path name))
                                                           problems)))
                                ((%closed-object-p schema)
                                 (push (format nil "property ~S is not one the schema names"
                                               (%inside path name))
                                       problems)))))))
           (let ((items (gethash "items" schema)))
             (when (and (hash-table-p items) (%json-array-p value))
               (let ((index -1))
                 (map nil (lambda (one)
                            (setf problems
                                  (revappend (%schema-problems items one
                                                               (format nil "~A[~D]" path (incf index)))
                                             problems)))
                      value)))))))
      (nreverse problems))))

(defun validate-against-schema (schema arguments)
  "Problems with ARGUMENTS against SCHEMA, as a list of strings. Empty means acceptable.

Reads, at every level of nested objects and arrays: type, required, properties, items,
additionalProperties false, enum, nullable, and the limits in +SCHEMA-LIMITS+. What it does not
read, UNENFORCED-DECLARATIONS lists. It reports EVERY problem rather than the first, because the
repair prompt built from this is what the model has to act on -- handing it one problem at a
time turns one re-ask into four. A nested property is named by its path, such as rows[2].name."
  (if (hash-table-p arguments)
      (%schema-problems schema arguments "")
      (list "the tool was called with no argument object")))

(defparameter +enforced-schema-keys+
  (append '("type" "properties" "required" "items" "enum" "nullable" "additionalProperties"
            "description" "title")
          (mapcar #'first +schema-limits+))
  "The schema keys `validate-against-schema' reads, at every level. Everything else is decoration
to it. `description' and `title' are never read and are here because they carry no constraint, so
declaring one promises nothing.")

(defun %key-enforced-p (key value schema)
  "Whether `validate-against-schema' checks KEY with VALUE in SCHEMA. Some keys have a form it
does not read."
  (and (member key +enforced-schema-keys+ :test #'string=)
       (cond ((string= key "items") (hash-table-p value))
             ((string= key "additionalProperties")
              (or (eq value t) (and (%closed-object-p schema) t)))
             ;; Draft 4 wrote true here, to change what minimum means.
             ((member key '("exclusiveMinimum" "exclusiveMaximum") :test #'string=) (realp value))
             (t t))))

(defun %beyond-top-level (schema)
  "Declarations in SCHEMA that a tool-spec whose CHECK is :TOP-LEVEL does not have checked."
  (let ((found '()) (properties (%schema-get schema "properties")))
    (flet ((note (table path read)
             (loop for key being the hash-keys of table
                   unless (member key read :test #'string=)
                     do (push (format nil "~A.~A" path key) found))))
      (when (hash-table-p schema)
        (note schema "(root)" '("type" "properties" "required" "description" "title")))
      (when (hash-table-p properties)
        (loop for name being the hash-keys of properties using (hash-value spec)
              when (hash-table-p spec) do (note spec name '("type" "description" "title")))))
    (sort found #'string<)))

(defun %unenforced-in (schema path)
  "Declarations in SCHEMA that `validate-against-schema' will not check, as strings."
  (let ((found '()))
    (when (hash-table-p schema)
      (loop for key being the hash-keys of schema using (hash-value value)
            do (cond ((not (%key-enforced-p key value schema))
                      (push (format nil "~A.~A" (if (string= path "") "(root)" path) key) found))
                     ((and (string= key "properties") (hash-table-p value))
                      (loop for name being the hash-keys of value using (hash-value spec)
                            do (setf found (append (%unenforced-in spec (%inside path name)) found))))
                     ((string= key "items")
                      (setf found (append (%unenforced-in value (format nil "~A[]" path)) found))))))
    found))

(defun unenforced-declarations (schema)
  "What SCHEMA declares that `validate-against-schema' does not check.

A list of dotted paths, empty when everything declared is also enforced; rows[].code is the
property code of each item of rows. `pattern', `format', `anyOf', `$ref' and others all reach the
provider -- the model is shown them and may well comply -- and none of them is read when the reply
comes back."
  (sort (remove-duplicates (%unenforced-in schema "") :test #'string=) #'string<))

(define-condition unenforceable-schema (praxeon/conditions:praxeon-error)
  ((tool :initarg :tool :reader unenforceable-schema-tool)
   (declarations :initarg :declarations :initform '() :reader unenforceable-schema-declarations))
  (:report
   (lambda (c s)
     (format s "~S declares constraints that nothing checks, and carries no validator:~%~{  - ~A~%~}~%~A"
             (unenforceable-schema-tool c)
             (unenforceable-schema-declarations c)
             "These reach the provider, so the model is shown them and may comply -- which is why the gap is invisible until it is not. VALIDATE-AGAINST-SCHEMA's documentation says which keys it reads. Either drop them from the schema, or add a function to the spec's TOOL-SPEC-VALIDATORS that checks what they promise.")))
  (:documentation "A tool-spec declares what it cannot enforce and supplies no validator.

REFUSING RATHER THAN DOCUMENTING. A schema declaration is not inert: it is sent to the
provider, so a model shown a `pattern' usually returns text that matches it, and a caller watching that
work concludes the constraint is enforced. It is the model's compliance doing the work, and
it holds until the day it does not. Silence was the defect (pre-publication issue 454), and a validator that
ignores half its input is not made safe by saying so in a docstring.

NOT A CLAIM THAT THE VALIDATOR IS CORRECT. This checks that a spec declaring something
unenforceable carries a validator at all -- that somebody took responsibility for the gap.
Whether that function actually checks the declaration is not decidable here and is not
claimed."))

(defun check-schema-enforceable (spec)
  "Signal `unenforceable-schema' when SPEC declares what nothing will check."
  (let ((declarations (if (eq (tool-spec-check spec) :top-level)
                          (%beyond-top-level (tool-spec-schema spec))
                          (unenforced-declarations (tool-spec-schema spec)))))
    (when (and declarations (null (tool-spec-validators spec)))
      (error 'unenforceable-schema
             :tool (tool-spec-name spec)
             :declarations declarations))))

(defun validate-arguments (spec arguments)
  "Problems with ARGUMENTS for TOOL-SPEC, as a list of strings.

Schema first, then the caller's own validators. The order matters: a length validator that
runs against a missing field reports a confusing second problem, so the structural checks go
first and the caller's checks see arguments that are at least the right shape."
  (let ((problems (validate-against-schema (if (eq (tool-spec-check spec) :top-level)
                                               (%top-level-schema (tool-spec-schema spec))
                                               (tool-spec-schema spec))
                                           arguments)))
    (if problems
        problems
        (loop for validator in (tool-spec-validators spec)
              for problem = (funcall validator arguments)
              when problem collect problem))))

;;; --- a schema sent as response_format (#680) --------------------------------
;;;
;;; A provider may refuse some schemas in response_format, and says which through
;;; RESPONSE-FORMAT-SCHEMA-PROBLEM, which llm.lisp defines with the rest of the provider
;;; protocol. SCHEMA-RECURSION finds a recursive schema: one whose $ref chain leads back to a
;;; schema it started from. A provider that refuses recursive schemas calls it from its method.

(defparameter +data-keywords+ '("examples" "default" "const" "enum")
  "Schema keywords whose values are JSON data, not schemas. A $ref or $anchor inside one is
part of an example or a constant and refers to nothing (#686).")

(defparameter +named-schema-keywords+
  '("properties" "patternProperties" "$defs" "definitions" "dependentSchemas" "dependencies")
  "Schema keywords whose value is an object of names to schemas. Its keys are names, so a
property called \"default\" is a schema like any other property. \"dependencies\" is the
older keyword that \"dependentSchemas\" replaced; a value under it that is an array of names
holds no schema and is walked harmlessly.")

(defun %walk-schemas (fn node)
  "Call FN on every schema object inside NODE, NODE included when it is one, without entering
the values of +DATA-KEYWORDS+. A keyword not named in either list is read as holding schemas,
so an unfamiliar one is checked rather than skipped."
  (labels ((schema (node)
             (cond ((hash-table-p node)
                    (funcall fn node)
                    (maphash (lambda (key value)
                               (cond ((member key +data-keywords+ :test #'equal))
                                     ((and (member key +named-schema-keywords+ :test #'equal)
                                           (hash-table-p value))
                                      (maphash (lambda (name sub) (declare (ignore name))
                                                 (schema sub))
                                               value))
                                     (t (schema value))))
                             node))
                   ((and (vectorp node) (not (stringp node))) (map nil #'schema node))
                   ((consp node) (map nil #'schema node)))))
    (schema node)))

(defun %anchor-target (root name)
  "The schema inside ROOT whose $anchor is NAME, or NIL."
  (%walk-schemas (lambda (node)
                   (when (equal (gethash "$anchor" node) name)
                     (return-from %anchor-target node)))
                 root)
  nil)

(defun %percent-decode (text)
  "TEXT with each %XX replaced by the octet it encodes, the octets read as UTF-8, or NIL when
TEXT has a malformed escape or the octets are not UTF-8. A $ref is a URI, so a fragment such
as #/$defs/%6Eode names the definition node (#686)."
  (if (not (find #\% text))
      text
      (let ((octets (make-array (length text) :element-type '(unsigned-byte 8) :fill-pointer 0
                                                 :adjustable t)))
        (loop with i = 0
              while (< i (length text))
              do (let ((c (char text i)))
                   (cond ((char/= c #\%)
                          (loop for o across (sb-ext:string-to-octets (string c)
                                                                       :external-format :utf-8)
                                do (vector-push-extend o octets))
                          (incf i))
                         ((and (<= (+ i 3) (length text))
                               (digit-char-p (char text (+ i 1)) 16)
                               (digit-char-p (char text (+ i 2)) 16))
                          (vector-push-extend (parse-integer text :start (1+ i) :end (+ i 3)
                                                             :radix 16)
                                              octets)
                          (incf i 3))
                         (t (return-from %percent-decode nil)))))
        (handler-case (sb-ext:octets-to-string (coerce octets '(vector (unsigned-byte 8)))
                                               :external-format '(:utf-8 :replacement nil))
          (error () nil)))))

(defun %pointer-target (root ref)
  "The schema REF names inside ROOT, or NIL when REF is not local or names nothing. A local
reference is \"#\" (the root), a JSON pointer \"#/a/b\", or \"#name\", the schema whose
$anchor is name. The fragment is percent-decoded first, because a $ref is a URI; a pointer is
then split into tokens, and each token's escapes are read as JSON pointer defines them (~1 is
/, ~0 is ~)."
  (let ((fragment (and (stringp ref) (plusp (length ref)) (char= (char ref 0) #\#)
                       (%percent-decode (subseq ref 1)))))
    (cond
      ((null fragment) nil)
      ((string= fragment "") root)
      ((char/= (char fragment 0) #\/) (%anchor-target root fragment))
      (t
        (let ((node root))
          (dolist (token (rest (uiop:split-string fragment :separator "/")) node)
            (let ((key (%unescape-pointer-token token)))
              (setf node (cond ((hash-table-p node) (gethash key node))
                               ((and (vectorp node) (not (stringp node))
                                     (every #'digit-char-p key) (plusp (length key))
                                     (< (parse-integer key) (length node)))
                                (aref node (parse-integer key)))
                               (t (return nil)))))))))))

(defun %unescape-pointer-token (token)
  (with-output-to-string (out)
    (loop with i = 0
          while (< i (length token))
          do (let ((c (char token i)))
               (if (and (char= c #\~) (< (1+ i) (length token))
                        (member (char token (1+ i)) '(#\0 #\1)))
                   (progn (write-char (if (char= (char token (1+ i)) #\1) #\/ #\~) out)
                          (incf i 2))
                   (progn (write-char c out) (incf i)))))))

(defun %refs-in (schema)
  "Every $ref string in a schema inside SCHEMA, in the order found. A $ref inside an example,
a default, a const or an enum value is data and is not collected."
  (let ((refs '()))
    (%walk-schemas (lambda (node)
                     (let ((ref (gethash "$ref" node)))
                       (when (stringp ref) (push ref refs))))
                   schema)
    (nreverse refs)))

(defun schema-recursion (schema)
  "A list of the references that lead from a schema inside SCHEMA back to itself, or NIL when
there is no such chain. Only local references (\"#...\") are followed; any other cannot be
resolved here and is ignored."
  (let ((state (make-hash-table :test #'eq))) ; node -> :visiting or :done
    (labels ((visit (node path)
               (case (gethash node state)
                 (:visiting (return-from schema-recursion (reverse path)))
                 (:done nil)
                 (t (setf (gethash node state) :visiting)
                    (dolist (ref (%refs-in node))
                      (let ((target (%pointer-target schema ref)))
                        (when (hash-table-p target)
                          (visit target (cons ref path)))))
                    (setf (gethash node state) :done)))))
      (when (hash-table-p schema)
        (visit schema '())
        ;; A definition nothing refers to is still sent, so it is checked as well.
        (dolist (key '("$defs" "definitions"))
          (let ((defs (gethash key schema)))
            (when (hash-table-p defs)
              (maphash (lambda (name def)
                         (when (hash-table-p def)
                           (visit def (list (format nil "#/~A/~A" key name)))))
                       defs))))
        nil))))

(define-condition unsendable-schema (praxeon/conditions:praxeon-error)
  ((tool :initarg :tool :reader unsendable-schema-tool)
   (reason :initarg :reason :reader unsendable-schema-reason))
  (:report
   (lambda (c s)
     (format s "The schema of ~S cannot be sent as response_format: ~A. Nothing was sent."
             (unsendable-schema-tool c) (unsendable-schema-reason c))))
  (:documentation "GENERATE-STRUCTURED would send a tool-spec's schema as response_format, and the
provider has said it refuses that schema (RESPONSE-FORMAT-SCHEMA-PROBLEM). Signalled before any
request (#680). REASON says why."))

(defun check-schema-sendable (provider spec)
  "Signal UNSENDABLE-SCHEMA when PROVIDER cannot be sent SPEC's schema as response_format."
  (let ((reason (response-format-schema-problem provider (tool-spec-schema spec))))
    (when reason
      (error 'unsendable-schema :tool (tool-spec-name spec) :reason reason))))

(defun %reply-object (text)
  "The JSON object TEXT holds, or NIL and a problem saying why there is none."
  (let ((trimmed (string-trim '(#\Space #\Tab #\Newline #\Return) (or text ""))))
    (if (zerop (length trimmed))
        (values nil "the reply was empty, not a JSON object")
        (let ((value (handler-case (jzon:parse trimmed)
                       (error () (return-from %reply-object
                                   (values nil "the reply was not valid JSON"))))))
          (if (hash-table-p value)
              (values value nil)
              (values nil "the reply was JSON but not an object"))))))

;;; --- the conditions ---------------------------------------------------------

(define-condition structured-result-invalid (praxeon/conditions:praxeon-error)
  ((tool :initarg :tool :reader structured-result-invalid-tool)
   (problems :initarg :problems :initform '() :reader structured-result-invalid-problems)
   (arguments :initarg :arguments :initform nil :reader structured-result-invalid-arguments)
   (attempt :initarg :attempt :initform 1 :reader structured-result-invalid-attempt))
  (:report
   (lambda (c s)
     (format s "The model's result for ~S did not match its schema (attempt ~D):~%~{  - ~A~%~}"
             (structured-result-invalid-tool c)
             (structured-result-invalid-attempt c)
             (structured-result-invalid-problems c))))
  (:documentation "The structured result failed validation: the arguments of the forced tool call,
or, on the response_format path, the reply's text, which was not a JSON object or was one that
did not match the schema (#680)."))

(define-condition structured-result-truncated (structured-result-invalid
                                               praxeon/conditions:output-limit-reached)
  ()
  (:report
   (lambda (c s)
     (format s "The model's reply for ~S reached the output limit of ~D tokens before the model had finished (attempt ~D), so its result may be incomplete (#338).~%~%A handler can ask again with a larger limit (RETRY-WITH-MAX-TOKENS) or take the cut-off arguments (ACCEPT-TRUNCATED). GENERATE-STRUCTURED's :max-tokens sets the limit."
             (structured-result-invalid-tool c)
             (praxeon/conditions:output-limit-reached-max-tokens c)
             (structured-result-invalid-attempt c))))
  (:documentation "Signalled by GENERATE-STRUCTURED when the completion stopped at the output limit
\(stop reason :MAX-TOKENS), whether or not a result came back (#338). ARGUMENTS are what could be
parsed from the cut-off output: the forced call's arguments, or the JSON object in the reply's
text on the response_format path, or NIL when there was none (#680).

A subtype of STRUCTURED-RESULT-INVALID, so a handler an app already has for a result it cannot
use also receives this, and of OUTPUT-LIMIT-REACHED. Signalled with ERROR inside the restarts
RETRY-WITH-MAX-TOKENS and ACCEPT-TRUNCATED. It is not repaired by asking again at the same
limit, which would be cut off again."))

(define-condition structured-result-rejected (condition)
  ((tool :initarg :tool :reader structured-result-rejected-tool)
   (problems :initarg :problems :initform '() :reader structured-result-rejected-problems)
   (arguments :initarg :arguments :initform nil :reader structured-result-rejected-arguments)
   (attempt :initarg :attempt :initform 1 :reader structured-result-rejected-attempt))
  (:report
   (lambda (c s)
     (format s "Attempt ~D at ~S was rejected:~%~{  - ~A~%~}"
             (structured-result-rejected-attempt c)
             (structured-result-rejected-tool c)
             (structured-result-rejected-problems c))))
  (:documentation
   "One attempt was rejected. NOT an error, and deliberately a different type from
STRUCTURED-RESULT-INVALID.

Using one type for both meant any handler for it -- including a test's `signals' -- caught
the FIRST rejection and took control, so the repair loop never ran and the bounded-attempts
behaviour could not be observed. `an attempt was rejected, you may intervene' and `this
failed' are different events and a caller needs to be able to handle one without the other."))

(define-condition structured-result-not-called (praxeon/conditions:praxeon-error)
  ((tool :initarg :tool :reader structured-result-not-called-tool))
  (:report
   (lambda (c s)
     (format s "The model did not call ~S, although it was required to.~%~%This is not the same failure as bad arguments: the provider accepted a forced tool choice and then returned something else, so either the provider did not honour it or the reply was not what it claimed. Returning the model's prose here would hand a caller expecting a record a paragraph instead."
             (structured-result-not-called-tool c))))
  (:documentation "A forced tool choice produced a reply with no call to that tool."))

;;; --- the loop ---------------------------------------------------------------

(defun %repair-message (problems &optional (strategy :tool-call))
  "The message appended when re-asking. Names every problem, in the model's own terms."
  (ecase strategy
    (:tool-call
     (format nil "The previous call was rejected for these reasons:~%~{- ~A~%~}Call the tool again with corrected arguments. Change only what is listed."
             problems))
    (:response-format
     (format nil "The previous reply was rejected for these reasons:~%~{- ~A~%~}Reply again with one corrected JSON object and nothing else. Change only what is listed."
             problems))))

(defun %find-call (completion name)
  (find name (completion-tool-calls completion)
        :key #'tool-call-name :test #'string=))

(defun generate-structured (provider messages spec
                            &key system (max-tokens *default-max-tokens*) temperature
                                 (attempts *default-structured-attempts*))
  "Ask PROVIDER for one call to SPEC and return its validated arguments.

Forces the tool rather than describing the shape in a prompt, and validates what comes back
against SPEC's schema and SPEC's own validators.

ON A MISMATCH IT SIGNALS STRUCTURED-RESULT-REJECTED WITH A `RE-ASK' RESTART, using SIGNAL
so that a caller's handler runs first. When the attempts are exhausted it signals
STRUCTURED-RESULT-INVALID as an error -- a different type, so a caller can watch rejections
without catching the failure, or catch the failure without seeing every rejection. A caller can watch every rejected attempt, stop early by
transferring control with HANDLER-CASE, or invoke `re-ask' itself. When nobody takes control
the default applies: repair while attempts remain, counting the first, then signal the
condition as an error.

The order matters and is easy to get wrong. Handlers are searched innermost outward, so a
HANDLER-BIND established inside this function would run before the caller's and make the
caller's unreachable.

The re-ask appends the failed call and every problem with it, so the next attempt sees what
it did and what was wrong. Re-asking without that is asking the same question again.

Returns the arguments hash-table. Never returns a partial record: a result that fails
validation is signalled, not returned with bad fields dropped or defaulted, because a
half-valid record is the failure this exists to remove.

A REPLY CUT OFF AT THE OUTPUT LIMIT signals STRUCTURED-RESULT-TRUNCATED (#338), inside the
restarts RETRY-WITH-MAX-TOKENS, which asks again with a larger MAX-TOKENS without counting an
attempt, and ACCEPT-TRUNCATED, which returns the cut-off arguments (NIL when there was no call)
with a second value, :TRUNCATED. That is the one way this returns an unvalidated record, and it
takes a handler that asked for it.

TWO WAYS TO ASK (#680). A provider that can force a tool call (SUPPORTS-TOOL-CHOICE-P) is asked
that way, as above. One that cannot, and takes a schema as response_format instead
(SUPPORTS-RESPONSE-FORMAT-P), is asked through COMPLETE-WITH-SCHEMA, and the JSON object in its
reply's text is the record. That reply is checked the same way: text that is not a JSON object,
or an object that fails validation, is a rejected attempt with the same conditions and restarts
as a bad tool argument, and the re-ask shows the model its reply. A schema the provider refuses
(RESPONSE-FORMAT-SCHEMA-PROBLEM) is refused with UNSENDABLE-SCHEMA before anything is sent. A
provider that can do neither signals TOOL-CHOICE-UNSUPPORTED, as before."
  (let ((strategy (cond ((supports-tool-choice-p provider) :tool-call)
                        ((supports-response-format-p provider) :response-format)
                        (t (check-tool-choice provider (list :tool (tool-spec-name spec)))))))
    ;; BEFORE THE FIRST REQUEST, not after a reply comes back. A schema declaring what nothing
    ;; checks is wrong on every call, so failing on the first one costs no tokens and points at
    ;; the spec rather than at the model's answer (pre-publication issue 454).
    (check-schema-enforceable spec)
    (when (eq strategy :response-format)
      (check-schema-sendable provider spec))
    (%generate-structured strategy provider messages spec system max-tokens temperature attempts)))

(defun %generate-structured (strategy provider messages spec system max-tokens temperature attempts)
  "GENERATE-STRUCTURED's loop, once STRATEGY (:TOOL-CALL or :RESPONSE-FORMAT) is chosen."
  (let ((conversation (copy-list messages))
        (attempt 0))
    (loop
      (incf attempt)
      (let* ((completion (ecase strategy
                           (:tool-call
                            (complete provider conversation
                                      :system system
                                      :tools (list spec)
                                      :max-tokens max-tokens
                                      :temperature temperature
                                      :tool-choice (list :tool (tool-spec-name spec))))
                           (:response-format
                            (complete-with-schema provider conversation spec
                                                  :system system
                                                  :max-tokens max-tokens
                                                  :temperature temperature))))
             (call (and (eq strategy :tool-call) (%find-call completion (tool-spec-name spec))))
             (arguments nil)
             (reply-problem nil)
             (retried nil))
        (ecase strategy
          (:tool-call (setf arguments (and call (tool-call-arguments call))))
          (:response-format (multiple-value-setq (arguments reply-problem)
                              (%reply-object (completion-text completion)))))
        ;; A reply cut off at the output limit is checked before anything else. Its call may be
        ;; missing or its arguments incomplete, and neither is the model's mistake to repair at
        ;; the same limit (#338).
        (when (eq (completion-stop-reason completion) :max-tokens)
          (restart-case (error 'structured-result-truncated
                               :tool (tool-spec-name spec)
                               :problems (list (format nil "the output reached the limit of ~D tokens"
                                                       max-tokens))
                               :arguments arguments
                               :attempt attempt
                               :max-tokens max-tokens)
            (praxeon/conditions:retry-with-max-tokens (new-limit)
              :report "Ask again with a larger output limit."
              :interactive (lambda ()
                             (format *query-io* "~&New output limit, in tokens: ")
                             (finish-output *query-io*)
                             (list (parse-integer (read-line *query-io*))))
              (check-type new-limit (integer 1))
              ;; The same attempt again: a limit too small is not the model's error.
              (setf max-tokens new-limit
                    retried t)
              (decf attempt))
            (praxeon/conditions:accept-truncated ()
              :report "Return the cut-off arguments, marked as truncated."
              (return-from %generate-structured (values arguments :truncated)))))
        (unless retried
          (when (and (eq strategy :tool-call) (null call))
            (error 'structured-result-not-called :tool (tool-spec-name spec)))
          (let ((problems (if reply-problem
                              (list reply-problem)
                              (validate-arguments spec arguments))))
            (when (null problems)
              (return-from %generate-structured arguments))
            ;; SIGNAL, not ERROR, so a caller's handler runs and can transfer control.
            ;; An inner HANDLER-BIND would run first -- handlers are searched innermost
            ;; outward -- so establishing the default repair here would make the caller's
            ;; handler unreachable, which is the opposite of what the restart is for.
            ;; SIGNAL returns when nobody transfers control, and the default applies then.
            ;; SIGNAL the per-attempt notification, not the error. SIGNAL returns when
            ;; nobody transfers control, and handlers are searched innermost outward -- so a
            ;; HANDLER-BIND established inside this function would run before the caller's and
            ;; make the caller's unreachable.
            (let ((retry nil))
              (restart-case
                  (signal 'structured-result-rejected
                          :tool (tool-spec-name spec)
                          :problems problems
                          :arguments arguments
                          :attempt attempt)
                (re-ask ()
                  :report "Ask again, appending the validation problems."
                  (setf retry t)))
              ;; Nobody took control and nobody asked for a repair: repair while attempts
              ;; remain. Unbounded repair against a metered API is a bill rather than a retry.
              (when (and (not retry) (< attempt attempts))
                (setf retry t))
              (unless retry
                (error 'structured-result-invalid
                       :tool (tool-spec-name spec)
                       :problems problems
                       :arguments arguments
                       :attempt attempt))
              (unless retry (return))
              (setf conversation
                    (append conversation
                            ;; A message is a plist (:role R :content C) -- see the note at
                            ;; the top of llm.lisp. There is no message struct.
                            (list (list :role :assistant
                                        :content (ecase strategy
                                                   (:tool-call
                                                    (format nil "Called ~A." (tool-spec-name spec)))
                                                   ;; The reply itself, so the model sees what
                                                   ;; it wrote. Never empty: a provider may
                                                   ;; refuse an empty assistant message.
                                                   (:response-format
                                                    (let ((text (completion-text completion)))
                                                      (if (plusp (length text)) text "(empty reply)")))))
                                  (list :role :user
                                        :content (%repair-message problems strategy))))))))))))
