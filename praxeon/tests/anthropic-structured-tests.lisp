;;;; anthropic-structured-tests.lisp --- generate-structured on Anthropic models that refuse a forced
;;;; tool choice (#1370)
;;;;
;;;; Claude Opus 5.5, Sonnet 5.5, Fable 5.1 and 5.2 and Mythos 5.1 and 5.2 answer HTTP 400 to
;;;; tool_choice {"type": "tool"} or {"type": "any"}. Anthropic documents this; it was not measured
;;;; here, because no request is sent to Anthropic: every test serves the reply from 127.0.0.1, or
;;;; reads the request body that is built.

(cl:in-package #:praxeon/tests)

(def-suite anthropic-structured
  :description "praxeon/llm: structured output on Anthropic models that refuse a forced tool choice (#1370)."
  :in praxeon)
(in-suite anthropic-structured)

(defparameter +listed-models+
  '("claude-opus-5-5" "claude-sonnet-5-5" "claude-fable-5-1" "claude-fable-5-2"
    "claude-mythos-5-1" "claude-mythos-5-2"))

(defparameter +forcing-models+
  '("claude-sonnet-5" "claude-opus-5" "claude-fable-5" "claude-haiku-5-5" "claude-opus-4-8")
  "Models whose forced tool choice Anthropic's notes do not withdraw.")

(defun %anthropic-model-at (server model)
  (make-instance 'llm:anthropic :api-key "test-key" :model model
                                :endpoint (aion/test-http:server-url server "/v1/messages")))

(defparameter +record-schema-text+
  "{\"type\":\"object\",\"properties\":{\"city\":{\"type\":\"string\"},\"count\":{\"type\":\"integer\"}},\"required\":[\"city\",\"count\"]}")

(defun %record-spec ()
  (llm:make-tool-spec :name "record_city" :description "Record the city and a count."
                      :schema (jzon:parse +record-schema-text+)))

(defparameter +anthropic-json-reply+
  "{\"type\":\"message\",\"role\":\"assistant\",\"stop_reason\":\"end_turn\",
    \"content\":[{\"type\":\"text\",\"text\":\"{\\\"city\\\":\\\"Lyon\\\",\\\"count\\\":3}\"}],
    \"usage\":{\"input_tokens\":30,\"output_tokens\":9}}"
  "A structured-outputs reply: the JSON object is the text of the one text block.")

(defparameter +anthropic-tool-reply+
  "{\"type\":\"message\",\"role\":\"assistant\",\"stop_reason\":\"tool_use\",
    \"content\":[{\"type\":\"tool_use\",\"id\":\"toolu_1\",\"name\":\"record_city\",
                 \"input\":{\"city\":\"Lyon\",\"count\":3}}],
    \"usage\":{\"input_tokens\":30,\"output_tokens\":9}}")

(defun %structured-body (model reply)
  "Run GENERATE-STRUCTURED for MODEL against a server answering REPLY. Returns the record and the
one request body, parsed."
  (multiple-value-bind (handler seen) (%provider-server reply '())
    (aion/test-http:with-server (s handler)
      (let ((record (llm:generate-structured (%anthropic-model-at s model)
                                             (list (llm:msg "user" "Lyon, three times"))
                                             (%record-spec))))
        (values record (mapcar #'jzon:parse (car seen)))))))

;;; --- which models -------------------------------------------------------------------------

(test the-listed-models-cannot-force-a-call-and-all-take-none
  (dolist (model +listed-models+)
    (let ((p (make-instance 'llm:anthropic :api-key "k" :model model)))
      (is (null (llm:supports-tool-choice-p p)) "~A" model)
      (is-true (llm:honours-tool-choice-none-p p) "~A still takes :none" model)
      (is-true (llm:supports-response-format-p p) "~A" model)))
  (is (null (llm:supports-tool-choice-p
             (make-instance 'llm:anthropic :api-key "k" :model "claude-opus-5-5-fast")))
      "matched by prefix, so a suffixed id counts")
  (dolist (model +forcing-models+)
    (let ((p (make-instance 'llm:anthropic :api-key "k" :model model)))
      (is-true (llm:supports-tool-choice-p p) "~A still forces" model)
      (is-true (llm:honours-tool-choice-none-p p) "~A" model))))

;;; --- generate-structured --------------------------------------------------------------------

(test opus-5-5-gets-output-config-format-and-no-forced-choice
  "The test #1370 asks for: no tool_choice of type tool or any, and the schema in
output_config.format."
  (multiple-value-bind (record bodies) (%structured-body "claude-opus-5-5" +anthropic-json-reply+)
    (is (= 1 (length bodies)))
    (is (equal "Lyon" (gethash "city" record)) "the reply's text was the record")
    (is (eql 3 (gethash "count" record)))
    (let* ((body (first bodies))
           (choice (gethash "tool_choice" body))
           (sent-format (gethash "format" (gethash "output_config" body))))
      ;; IS-FALSE, not (is (not (and ...))): IS evaluates each argument of the form it is given, so
      ;; the AND would not guard GETHASH on a missing tool_choice.
      (is-false (and (hash-table-p choice) (member (gethash "type" choice) '("tool" "any") :test #'equal))
                "no forced tool choice: ~S" choice)
      (is (null (nth-value 1 (gethash "tools" body))) "no tools are offered")
      (is (equal "json_schema" (and (hash-table-p sent-format) (gethash "type" sent-format))))
      (is (equal '("city" "count")
                 (sort (alexandria:hash-table-keys (gethash "properties" (gethash "schema" sent-format))) #'string<))))))

(test an-older-model-still-gets-the-forced-call
  "Pinned: claude-sonnet-5 keeps tool_choice {\"type\": \"tool\"} and no output_config."
  (multiple-value-bind (record bodies) (%structured-body "claude-sonnet-5" +anthropic-tool-reply+)
    (is (equal "Lyon" (gethash "city" record)))
    (let* ((body (first bodies))
           (choice (gethash "tool_choice" body)))
      (is (equal "tool" (gethash "type" choice)))
      (is (equal "record_city" (gethash "name" choice)))
      (is (null (nth-value 1 (gethash "output_config" body)))))))

(test none-is-still-sent-to-a-listed-model
  "The actor's wrap-up step (#1318) sends :none with the tools; a listed model takes it."
  (multiple-value-bind (handler seen) (%provider-server +anthropic-json-reply+ '())
    (aion/test-http:with-server (s handler)
      (llm:complete (%anthropic-model-at s "claude-opus-5-5") (list (llm:msg "user" "hi"))
                    :tools (list (%record-spec)) :tool-choice :none))
    (let ((body (jzon:parse (first (car seen)))))
      (is (equal "none" (gethash "type" (gethash "tool_choice" body)))))))

(test a-forced-choice-to-a-listed-model-is-refused-before-sending
  "COMPLETE with (:tool NAME) signals TOOL-CHOICE-UNSUPPORTED, and the server gets nothing, where
Anthropic would answer 400."
  (multiple-value-bind (handler seen) (%provider-server +anthropic-json-reply+ '())
    (aion/test-http:with-server (s handler)
      (signals cnd:tool-choice-unsupported
        (llm:complete (%anthropic-model-at s "claude-sonnet-5-5") (list (llm:msg "user" "hi"))
                      :tools (list (%record-spec)) :tool-choice (list :tool "record_city"))))
    (is (null (car seen)) "no request was sent")))

;;; --- the schema that is sent --------------------------------------------------------------

(defparameter +constrained-schema-text+
  "{\"type\":\"object\",\"properties\":{\"keep\":{\"type\":\"array\",\"maxItems\":40,\"minItems\":2,\"items\":{\"type\":\"object\",\"properties\":{\"from\":{\"type\":\"integer\",\"minimum\":1,\"description\":\"First line.\"},\"note\":{\"type\":\"string\",\"maxLength\":80}},\"required\":[\"from\"]}},\"tags\":{\"type\":\"array\",\"minItems\":1,\"items\":{\"type\":\"string\"}}},\"required\":[\"keep\"]}")

(defparameter +constrained-wire-text+
  "{\"type\":\"object\",\"properties\":{\"keep\":{\"type\":\"array\",\"items\":{\"type\":\"object\",\"properties\":{\"from\":{\"type\":\"integer\",\"description\":\"First line. {minimum: 1}\"},\"note\":{\"type\":\"string\",\"description\":\"{maxLength: 80}\"}},\"required\":[\"from\"],\"additionalProperties\":false},\"description\":\"{maxItems: 40, minItems: 2}\"},\"tags\":{\"type\":\"array\",\"minItems\":1,\"items\":{\"type\":\"string\"}}},\"required\":[\"keep\"],\"additionalProperties\":false}"
  "What Anthropic is sent for +CONSTRAINED-SCHEMA-TEXT+: the constraints it refuses moved into the
descriptions, minItems 1 kept, minItems 2 moved, and additionalProperties false on each object with
properties.")

(defun %canonical (value)
  "VALUE as JSON with every object's keys sorted, so two schemas compare as text."
  (labels ((canon (v)
             (cond ((hash-table-p v)
                    (let ((out (make-hash-table :test #'equal)))
                      (dolist (k (sort (alexandria:hash-table-keys v) #'string<))
                        (setf (gethash k out) (canon (gethash k v))))
                      out))
                   ((and (vectorp v) (not (stringp v))) (map 'vector #'canon v))
                   (t v))))
    (jzon:stringify (canon value))))

(test the-sent-schema-moves-refused-constraints-into-descriptions
  (is (equal (%canonical (jzon:parse +constrained-wire-text+))
             (%canonical (praxeon/llm::%anthropic-wire-schema (jzon:parse +constrained-schema-text+))))))

(test the-spec-s-own-schema-is-not-changed
  (let* ((schema (jzon:parse +constrained-schema-text+))
         (before (jzon:parse +constrained-schema-text+))
         (spec (llm:make-tool-spec :name "pick" :description "Pick." :schema schema
                                   :validators (list (constantly nil)))))
    (multiple-value-bind (handler seen) (%provider-server "{\"type\":\"message\",\"role\":\"assistant\",\"stop_reason\":\"end_turn\",\"content\":[{\"type\":\"text\",\"text\":\"{\\\"keep\\\":[{\\\"from\\\":1},{\\\"from\\\":2}]}\"}]}" '())
      (aion/test-http:with-server (s handler)
        (llm:generate-structured (%anthropic-model-at s "claude-opus-5-5") (list (llm:msg "user" "hi")) spec))
      (is (search "{maxItems: 40, minItems: 2}" (first (car seen))) "the copy was the one sent"))
    (is (equalp before (llm:tool-spec-schema spec)) "the spec's schema is as it was")))

(test schemas-anthropic-cannot-take-are-refused-before-sending
  (flet ((problem (text) (llm:response-format-schema-problem
                          (make-instance 'llm:anthropic :api-key "k" :model "claude-opus-5-5")
                          (jzon:parse text))))
    (is (search "no properties" (or (problem "{\"type\":\"object\",\"properties\":{\"m\":{\"type\":\"object\"}}}") "")))
    (is (search "patternProperties" (or (problem "{\"type\":\"object\",\"properties\":{},\"patternProperties\":{\"^x\":{\"type\":\"string\"}}}") "")))
    (is (search "oneOf" (or (problem "{\"type\":\"object\",\"properties\":{\"v\":{\"oneOf\":[{\"type\":\"string\"},{\"type\":\"integer\"}]}}}") "")))
    (is (search "not" (or (problem "{\"type\":\"object\",\"properties\":{\"v\":{\"not\":{\"type\":\"string\"}}}}") "")))
    (is (search "additionalProperties" (or (problem "{\"type\":\"object\",\"properties\":{},\"additionalProperties\":true}") "")))
    (is (search "outside" (or (problem "{\"type\":\"object\",\"properties\":{\"v\":{\"$ref\":\"http://example.org/s.json\"}}}") "")))
    (is (search "recursive" (or (problem "{\"type\":\"object\",\"properties\":{\"n\":{\"$ref\":\"#/$defs/node\"}},\"$defs\":{\"node\":{\"type\":\"object\",\"properties\":{\"child\":{\"$ref\":\"#/$defs/node\"}}}}}") "")))
    (is (null (problem +constrained-schema-text+)) "control: constraints that can be moved are not a refusal")
    (is (null (problem "{\"type\":\"object\",\"properties\":{},\"additionalProperties\":false}"))
        "control: an object that lists no keys on purpose is accepted"))
  (multiple-value-bind (handler seen) (%provider-server +anthropic-json-reply+ '())
    (aion/test-http:with-server (s handler)
      (signals llm:unsendable-schema
        (llm:generate-structured (%anthropic-model-at s "claude-opus-5-5") (list (llm:msg "user" "hi"))
                                 (llm:make-tool-spec :name "m" :description "m"
                                                     :schema (jzon:parse "{\"type\":\"object\",\"properties\":{\"m\":{\"type\":\"object\"}}}")))))
    (is (null (car seen)) "refused before a request was sent")))

(test a-schema-under-a-keyword-the-copy-does-not-walk-is-refused-by-name
  "prefixItems, if/then/else, dependentSchemas, contains and the like hold subschemas the copy does
not visit, so a maxLength inside one would reach Anthropic unchanged. Each is refused, named, before
anything is sent."
  (flet ((problem (text) (llm:response-format-schema-problem
                          (make-instance 'llm:anthropic :api-key "k" :model "claude-opus-5-5")
                          (jzon:parse text))))
    (dolist (case '(("prefixItems" . "{\"type\":\"object\",\"properties\":{\"pair\":{\"type\":\"array\",\"prefixItems\":[{\"type\":\"string\",\"maxLength\":3}]}}}")
                    ("if" . "{\"type\":\"object\",\"properties\":{\"a\":{\"type\":\"string\"}},\"if\":{\"properties\":{\"a\":{\"const\":\"x\"}}},\"then\":{\"required\":[\"a\"]}}")
                    ("dependentSchemas" . "{\"type\":\"object\",\"properties\":{\"a\":{\"type\":\"string\"}},\"dependentSchemas\":{\"a\":{\"required\":[\"a\"]}}}")
                    ("contains" . "{\"type\":\"object\",\"properties\":{\"xs\":{\"type\":\"array\",\"contains\":{\"type\":\"string\"}}}}")))
      (let ((found (problem (cdr case))))
        (is (and found (search (car case) found)) "~A is refused by name: ~S" (car case) found))))
  (multiple-value-bind (handler seen) (%provider-server +anthropic-json-reply+ '())
    (aion/test-http:with-server (s handler)
      (signals llm:unsendable-schema
        (llm:generate-structured (%anthropic-model-at s "claude-opus-5-5") (list (llm:msg "user" "hi"))
                                 ;; With a validator, so CHECK-SCHEMA-ENFORCEABLE lets it through
                                 ;; and the refusal tested is Anthropic's.
                                 (llm:make-tool-spec :name "pair" :description "pair"
                                                     :schema (jzon:parse "{\"type\":\"object\",\"properties\":{\"pair\":{\"type\":\"array\",\"prefixItems\":[{\"type\":\"string\"}]}}}")
                                                     :validators (list (constantly nil))))))
    (is (null (car seen)) "refused before a request was sent")))

(test praxeon-s-own-structured-schemas-are-accepted
  "The specs praxeon itself sends through GENERATE-STRUCTURED: memory condensing, the support check
and the reflector. The claude-code hook's is tested in its own suite."
  (let ((p (make-instance 'llm:anthropic :api-key "k" :model "claude-opus-5-5")))
    (dolist (spec (list (praxeon/distil::observation-tool)
                        (praxeon/observe::%support-spec)
                        (praxeon/observe::%reflect-spec '("o1" "o2"))))
      (is (null (llm:response-format-schema-problem p (llm:tool-spec-schema spec)))
          "~A" (llm:tool-spec-name spec)))))

;;; --- output_config from the extra fields --------------------------------------------------

(test an-app-s-output-config-is-kept-and-gets-the-format
  (let ((p (make-instance 'llm:anthropic :api-key "k" :model "claude-opus-5-5"
                                         :extra-body "{\"output_config\":{\"effort\":\"low\"}}")))
    (let* ((body (let ((praxeon/llm::*anthropic-output-format* (%record-spec)))
                   (llm:anthropic-request-body p (list (llm:msg "user" "hi")))))
           (config (gethash "output_config" body)))
      (is (equal "low" (gethash "effort" config)) "the app's effort is still sent")
      (is (equal "json_schema" (gethash "type" (gethash "format" config)))))
    (let ((plain (gethash "output_config" (llm:anthropic-request-body p (list (llm:msg "user" "hi"))))))
      (is (equal "low" (gethash "effort" plain)) "a plain request sends the app's output_config")
      (is (null (nth-value 1 (gethash "format" plain)))
          "and no format, so the structured request did not change the provider's fields"))))

(test an-app-s-output-config-format-is-refused-on-a-structured-request
  (let ((p (make-instance 'llm:anthropic :api-key "k" :model "claude-opus-5-5"
                                         :extra-body "{\"output_config\":{\"format\":{\"type\":\"json_schema\"}}}")))
    (signals cnd:invalid-extra-body
      (let ((praxeon/llm::*anthropic-output-format* (%record-spec)))
        (llm:anthropic-request-body p (list (llm:msg "user" "hi")))))))
