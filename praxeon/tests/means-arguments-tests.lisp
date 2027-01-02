;;;; means-arguments-tests.lisp --- a call's arguments are checked against the means's schema
;;;; before the means runs (#987).

(in-package #:praxeon/tests)

(def-suite means-arguments
  :description "Arguments checked against a means's schema." :in praxeon)
(in-suite means-arguments)

;;; --- what the check reads -------------------------------------------------------------------

(defun %argument-problems (property value)
  "The problems with the JSON text VALUE as the argument x of a schema whose x is the JSON PROPERTY."
  (llm:validate-against-schema
   (jzon:parse (format nil "{\"type\":\"object\",\"properties\":{\"x\":~A}}" property))
   (jzon:parse (format nil "{\"x\":~A}" value))))

(defmacro check-key (name property &body cases)
  "A test NAME that each (JSON . PROBLEMS) of CASES has exactly PROBLEMS against PROPERTY."
  `(test ,name
     ,@(loop for (json . problems) in cases
             collect `(is (equal ',problems (%argument-problems ,property ,json)) "for ~A" ,json))))

(check-key enum-is-checked "{\"type\":\"string\",\"enum\":[\"open\",\"shut\"]}"
  ("\"open\"")
  ("\"Open\"" "property \"x\" should be one of \"open\", \"shut\""))

(check-key enum-compares-numbers-and-structures "{\"enum\":[1,null,false,{\"a\":[1]}]}"
  ("1.0") ("null") ("false") ("{\"a\":[1]}")
  ("{\"a\":[2]}" "property \"x\" should be one of 1, null, false, {\"a\":[1]}"))

(check-key nested-properties-are-checked
    "{\"type\":\"object\",\"required\":[\"zip\"],\"properties\":{\"zip\":{\"type\":\"string\"}}}"
  ("{\"zip\":\"1\"}")
  ("{\"zip\":1}" "property \"x.zip\" should be of type string")
  ("{}" "required property \"x.zip\" is missing"))

(check-key items-are-checked
    "{\"type\":\"array\",\"items\":{\"type\":\"object\",\"properties\":{\"n\":{\"type\":\"integer\"}}}}"
  ("[]") ("[{\"n\":1},{}]")
  ("[{\"n\":1},{\"n\":\"2\"},3]" "property \"x[1].n\" should be of type integer"
                                 "property \"x[2]\" should be of type object"))

(check-key a-closed-object-is-checked
    "{\"type\":\"object\",\"additionalProperties\":false,\"properties\":{\"a\":{}}}"
  ("{\"a\":1}")
  ("{\"a\":1,\"b\":2}" "property \"x.b\" is not one the schema names"))

(check-key an-open-object-takes-other-properties "{\"type\":\"object\",\"properties\":{\"a\":{}}}"
  ("{\"b\":2}"))

(check-key a-length-is-checked "{\"type\":\"string\",\"minLength\":2,\"maxLength\":3}"
  ("\"ab\"") ("\"abc\"")
  ("\"a\"" "property \"x\" should have at least 2 characters")
  ("\"abcd\"" "property \"x\" should have at most 3 characters"))

(check-key an-array-s-size-is-checked "{\"type\":\"array\",\"minItems\":1,\"maxItems\":2}"
  ("[1]") ("[1,2]")
  ("[]" "property \"x\" should have at least 1 item")
  ("[1,2,3]" "property \"x\" should have at most 2 items"))

(check-key a-range-is-checked "{\"type\":\"number\",\"minimum\":1,\"maximum\":5}"
  ("1") ("5")
  ("0" "property \"x\" should be at least 1")
  ("5.5" "property \"x\" should be at most 5"))

(check-key an-exclusive-range-is-checked
    "{\"type\":\"number\",\"exclusiveMinimum\":1,\"exclusiveMaximum\":5}"
  ("2")
  ("1" "property \"x\" should be more than 1")
  ("5" "property \"x\" should be less than 5"))

(check-key a-type-may-be-a-list "{\"type\":[\"string\",\"null\"]}"
  ("\"a\"") ("null")
  ("1" "property \"x\" should be of type string or null"))

(check-key null-is-accepted-where-it-is-allowed "{\"type\":\"string\",\"nullable\":true}"
  ("null") ("\"a\""))

(check-key null-is-not-a-string "{\"type\":\"string\"}"
  ("null" "property \"x\" should be of type string"))

(check-key a-string-or-false-is-not-an-array "{\"type\":\"array\"}"
  ("[]")
  ("\"abc\"" "property \"x\" should be of type array")
  ("false" "property \"x\" should be of type array"))

(check-key what-a-reference-names-is-not-guessed "{\"$ref\":\"#/$defs/a\",\"type\":\"string\"}"
  ("1"))

;;; --- a record checked at its top level -----------------------------------------------------

(test a-tool-spec-can-have-its-top-level-checked-only
  "For a caller that drops the bad items of an array itself. The rest then needs a validator."
  (flet ((spec (check &rest validators)
           (llm:make-tool-spec
            :name "s" :check check :validators validators
            :schema (jzon:parse "{\"type\":\"object\",\"required\":[\"rows\"],\"properties\":{\"rows\":{\"type\":\"array\",\"items\":{\"type\":\"integer\"}}}}"))))
    (let ((one-bad (jzon:parse "{\"rows\":[1,\"2\"]}")))
      (is (equal '("property \"rows[1]\" should be of type integer") (llm:validate-arguments (spec :all) one-bad)))
      (is (null (llm:validate-arguments (spec :top-level) one-bad))))
    (is (equal '("property \"rows\" should be of type array")
               (llm:validate-arguments (spec :top-level) (jzon:parse "{\"rows\":1}"))))
    (is (equal '("required property \"rows\" is missing")
               (llm:validate-arguments (spec :top-level) (jzon:parse "{}"))))
    (finishes (llm:check-schema-enforceable (spec :all)))
    (signals llm:unenforceable-schema (llm:check-schema-enforceable (spec :top-level)))
    (finishes (llm:check-schema-enforceable (spec :top-level (constantly nil))))))

;;; --- in a turn ------------------------------------------------------------------------------

(defparameter +booking-schema+
  "{\"type\":\"object\",\"required\":[\"day\",\"seats\"],\"additionalProperties\":false,
    \"properties\":{\"day\":{\"type\":\"string\",\"enum\":[\"mon\",\"tue\"]},\"seats\":{\"type\":\"integer\"}}}")

(defparameter +bad-booking+ "{\"day\":\"wed\",\"seats\":\"2\",\"vip\":true}")
(defparameter +good-booking+ "{\"day\":\"mon\",\"seats\":2}")

(defun %booking-agent (calls &rest options)
  "An agent whose model makes one call of the means book in each step with the JSON arguments
CALLS, and then answers. Returns the agent, a function giving the arguments the means ran with, and
the provider. OPTIONS go to REGISTER-MEANS."
  (let* ((ran '())
         (provider (make-instance
                    'recording
                    :script (append (loop for json in calls for n from 1
                                          collect (llm:make-completion
                                                   :tool-calls (list (llm:make-tool-call
                                                                      :id (format nil "t~D" n) :name "book"
                                                                      :arguments (jzon:parse json)))
                                                   :stop-reason :tool-use))
                                    (list (llm:make-completion :text "done")))))
         (agent (actor:make-agent :name "a" :provider provider)))
    (apply #'actor:register-means agent "book" "Book seats." (lambda (args) (push args ran) "booked")
           (append options (list :schema (jzon:parse +booking-schema+))))
    (values agent (lambda () (reverse ran)) provider)))

(defun %booking-results (agent)
  "The content of each tool result in AGENT's history, in order."
  (loop for message in (actor:agent-history agent)
        when (listp (getf message :content))
          append (loop for part in (getf message :content)
                       when (getf part :tool-use-id) collect (getf part :content))))

(test arguments-that-do-not-fit-never-reach-the-means
  "The model is told every problem, and its corrected call runs."
  (multiple-value-bind (agent ran) (%booking-agent (list +bad-booking+ +good-booking+))
    (is (equal "done" (actor:run-turn agent "book two seats")))
    (is (= 1 (length (funcall ran))))
    (is (equal "mon" (gethash "day" (first (funcall ran)))))
    (destructuring-bind (refusal result) (%booking-results agent)
      (dolist (problem '("Not run:" "property \"day\" should be one of \"mon\", \"tue\""
                         "property \"seats\" should be of type integer"
                         "property \"vip\" is not one the schema names"))
        (is (search problem refusal) "~S is not in ~A" problem refusal))
      (is (equal "booked" result)))))

(test nobody-is-asked-about-arguments-that-do-not-fit
  "Neither the user, nor the app's estimate and :ALLOW functions; and the call does not count
against the limit of a turn."
  (let ((asked '()))
    (flet ((note (what answer) (lambda (&rest arguments) (declare (ignore arguments)) (push what asked) answer)))
      (multiple-value-bind (agent ran)
          (%booking-agent (list +bad-booking+ +good-booking+)
                          :confirm (note :estimate '()) :allow (note :allow t) :max-per-turn 1)
        (actor:run-turn agent "book" :principal "u1" :on-hold (note :user :approve))
        (is (equal '(:allow :estimate :user) (reverse asked)) "asked ~S" asked)
        (is (= 1 (length (funcall ran))))))))

(test a-means-can-check-its-own-arguments
  (multiple-value-bind (agent ran) (%booking-agent (list +bad-booking+) :check-arguments nil)
    (actor:run-turn agent "book")
    (is (equal "wed" (gethash "day" (first (funcall ran)))))))

(test a-call-without-arguments-fits-a-schema-that-requires-none
  "Some models write null for no arguments. Anything else that is not an object is refused."
  (flet ((runs (arguments schema)
           (let* ((ran 0)
                  (agent (actor:make-agent
                          :name "a" :provider (make-instance
                                               'recording
                                               :script (list (llm:make-completion
                                                              :tool-calls (list (llm:make-tool-call
                                                                                 :id "t" :name "now" :arguments arguments))
                                                              :stop-reason :tool-use)
                                                             (llm:make-completion :text "done"))))))
             (actor:register-means agent "now" "The time."
                                   (lambda (args) (declare (ignore args)) (incf ran) "noon")
                                   :schema (jzon:parse schema))
             (actor:run-turn agent "what time is it?")
             ran)))
    (let ((none "{\"type\":\"object\",\"properties\":{}}"))
      (is (= 1 (runs nil none)))
      (is (= 1 (runs (jzon:parse "null") none)))
      (is (= 0 (runs (jzon:parse "5") none))))
    (is (= 0 (runs (jzon:parse "null") "{\"type\":\"object\",\"required\":[\"zone\"]}")))))

(test a-long-list-of-problems-is-cut
  (let ((agent (actor:make-agent
                :name "a" :provider (make-instance
                                     'recording
                                     :script (list (llm:make-completion
                                                    :tool-calls (list (llm:make-tool-call
                                                                       :id "t" :name "sum"
                                                                       :arguments (%args "n" (make-array 25 :initial-element "x"))))
                                                    :stop-reason :tool-use)
                                                   (llm:make-completion :text "done"))))))
    (actor:register-means agent "sum" "Add." (constantly "0")
                          :schema (jzon:parse "{\"type\":\"object\",\"properties\":{\"n\":{\"type\":\"array\",\"items\":{\"type\":\"integer\"}}}}"))
    (actor:run-turn agent "add")
    (let ((refusal (first (%booking-results agent))))
      (is (search "n[19]" refusal)) (is (not (search "n[20]" refusal)))
      (is (search "and 5 more" refusal)))))

(test a-call-from-outside-a-turn-is-checked-too
  "RUN-GUARDED-CALL, which the MCP server and the agent backends use."
  (multiple-value-bind (agent ran) (%booking-agent '())
    (flet ((outside (json)
             (multiple-value-list
              (actor:run-guarded-call agent (actor:make-call-guard) "book" (jzon:parse json) :id "1"))))
      (destructuring-bind (text error-p outcome) (outside +bad-booking+)
        (is (search "should be of type integer" text)) (is-true error-p) (is (eq :not-run outcome)))
      (is (null (funcall ran)))
      (is (equal '("booked" nil :ok) (outside +good-booking+))))))

;;; --- a schema that changes ------------------------------------------------------------------

(defun %schema-with-days (&rest days)
  (let ((schema (jzon:parse +booking-schema+)))
    (setf (gethash "enum" (gethash "day" (gethash "properties" schema))) (coerce days 'vector))
    schema))

(test a-replaced-schema-is-sent-and-checked-and-the-rest-stays
  (multiple-value-bind (agent ran provider) (%booking-agent (list +good-booking+) :max-per-turn 7)
    (is (equal "book" (actor:replace-means-schema agent "book" (%schema-with-days "fri"))))
    (actor:run-turn agent "book")
    (is (null (funcall ran)))
    (is (search "should be one of \"fri\"" (first (%booking-results agent))))
    (is (= 7 (actor:means-entry-max-per-turn (gethash "book" (actor:agent-means agent)))))
    (is (search "\"fri\"" (jzon:stringify (llm:tool-spec-schema (first (actor:agent-tool-specs agent))))))
    (is (plusp (length (recording-requests provider))))
    (signals error (actor:replace-means-schema agent "no-such" nil))))

(test a-held-call-is-checked-against-the-schema-of-the-moment-it-is-approved
  (flet ((approved (change)
           (multiple-value-bind (agent ran) (%booking-agent (list +good-booking+) :confirm t)
             (let ((held (nth-value 2 (actor:run-turn agent "book" :principal "u1" :on-hold :hold))))
               (is-true held)
               (when change (actor:replace-means-schema agent "book" (%schema-with-days "fri")))
               (is (equal "done" (actor:continue-turn agent held :approve :principal "u1"))))
             (values (length (funcall ran)) (first (%booking-results agent))))))
    (is (= 1 (approved nil)))
    (multiple-value-bind (count result) (approved t)
      (is (= 0 count))
      (is (search "should be one of \"fri\"" result)))))
