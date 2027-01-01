;;;; conditions.lisp --- the recoverable-failure protocol for Praxeon
;;;;
;;;; Long-running agentic systems fail partially and often: a tool times out, a
;;;; provider rate-limits, a plan step returns garbage. CL's condition system is
;;;; close to ideal here: the code that SIGNALS a failure need not decide how to
;;;; recover; policy is injected at the handler. The invoker of a means should
;;;; establish the restarts below so that a supervising handler (or a human at
;;;; the REPL) can choose retry / substitute / abandon.

(cl:in-package #:praxeon/conditions)

(define-condition praxeon-error (error)
  ((detail :initarg :detail :initform nil :reader praxeon-error-detail))
  (:report (lambda (c stream)
             (format stream "~(~A~)~@[: ~A~]" (type-of c) (praxeon-error-detail c))))
  (:documentation "Root of all Praxeon-signalled errors.

DETAIL is a string saying what went wrong, or NIL. The report prints the condition's type and
then DETAIL. A subclass with a :REPORT of its own replaces this one; DELIBERATION-FAILURE prints
DETAIL in its own words, and DELIBERATION-FAILURE-DETAIL reads the same slot. Before #505 this
condition had no slot, so a :DETAIL passed to it was dropped and the report named only the
type."))

(define-condition means-failure (praxeon-error)
  ((means :initarg :means :reader means-failure-means)
   (cause :initarg :cause :initform nil :reader means-failure-cause))
  (:report (lambda (c stream)
             (format stream "The means ~A failed~@[: ~A~]."
                     (means-failure-means c)
                     (means-failure-cause c))))
  (:documentation "Signalled when applying a means does not succeed."))

(define-condition tool-error-result (praxeon-error)
  ((text :initarg :text :reader tool-error-result-text)
   (outcome :initarg :outcome :initform :error :reader tool-error-result-outcome))
  (:report (lambda (c stream)
             (format stream "The tool reported an error: ~A" (tool-error-result-text c))))
  (:documentation "Signalled by a means to say that its call failed and that the model should
be told TEXT as an error result, while the turn goes on (#527).

RUN-TURN gives the model a tool result with :IS-ERROR set and TEXT as its content, and runs
the turn's next step. Any other error from a means still ends the turn, as it always has; a
means opts into this by signalling this condition, or a subclass of it. TEXT reaches the
model, so it must hold nothing the model should not see, such as a secret or a URL meant for
one user.

OUTCOME says what happened, for a usage ledger reading the :TOOL-RESULT event: :ERROR when the
tool ran and reported an error, :NOT-RUN when it was refused before it ran, and :UNKNOWN when
it may have run, such as after a timeout."))

(define-condition deliberation-failure (praxeon-error)
  ((detail :reader deliberation-failure-detail))
  (:report (lambda (c stream)
             (format stream "Deliberation failed~@[: ~A~]."
                     (deliberation-failure-detail c))))
  (:documentation "Signalled when the actor cannot decide on an action."))

(define-condition provider-request-failed (deliberation-failure)
  ((status :initarg :status :initform nil :reader provider-request-failed-status)
   (error-type :initarg :error-type :initform nil :reader provider-request-failed-error-type)
   (error-code :initarg :error-code :initform nil :reader provider-request-failed-error-code)
   (body :initarg :body :initform nil :reader provider-request-failed-body)
   ;; #79: the server's Retry-After, in seconds, and where the request failed, from the
   ;; AION/HTTP-CLIENT:HTTP-ERROR it was made from, so AION/RETRY can decide about it.
   (retry-after :initarg :retry-after :initform nil :reader provider-request-failed-retry-after)
   (phase :initarg :phase :initform nil :reader provider-request-failed-phase))
  (:documentation "A request to a model, embedding or rerank service failed (#719).

STATUS is the HTTP status, or NIL when the request failed before a response arrived.
ERROR-TYPE and ERROR-CODE are read from the service's error JSON when the body parses as one
and the value is 1 to 64 letters, digits, underscores, dots or hyphens, otherwise NIL (#727). BODY is the whole response body, where the service explains the failure; read
it here.

RETRY-AFTER is the seconds the service asked to wait, from its Retry-After header, or NIL. PHASE
is AION/HTTP-CLIENT's transport phase when the request failed before a status arrived: :CONNECT
when it was not sent, :RESPONSE when it may have been, or NIL (#79). AION/RETRY's TRANSIENCE and
RETRY-AFTER read them, so a PRAXEON/LLM:*RETRY* policy retries a 429, 503 or 529, and a failed
connection, and honours the wait.

The report and DELIBERATION-FAILURE-DETAIL leave the body out and give its length instead,
because praxeon/llm logs the report of a failed request at warn and a log line never carries a
payload (docs/logging.md). A service's response body can repeat parts of the request, which
holds the prompt."))

(defmethod aion/retry:transience ((c provider-request-failed))
  "As for the HTTP-ERROR the failure was made from (#79): AION/HTTP-CLIENT:STATUS-TRANSIENCE of
its status and phase, so praxeon and the HTTP client cannot disagree about which failures are
worth another attempt. A failure in the middle of a stream has neither, and is NIL: some of the
reply may already have been delivered."
  (aion/http-client:status-transience (provider-request-failed-status c)
                                      (provider-request-failed-phase c)))

(defmethod aion/retry:retry-after ((c provider-request-failed))
  "The seconds the service asked to wait, from its Retry-After header, or NIL (#79)."
  (provider-request-failed-retry-after c))

(define-condition completion-cancelled (praxeon-error)
  ((input-tokens :initarg :input-tokens :initform nil :reader completion-cancelled-input-tokens)
   (output-tokens :initarg :output-tokens :initform nil :reader completion-cancelled-output-tokens)
   (cache-read-tokens :initarg :cache-read-tokens :initform nil
                      :reader completion-cancelled-cache-read-tokens)
   (cache-write-tokens :initarg :cache-write-tokens :initform nil
                       :reader completion-cancelled-cache-write-tokens)
   (estimated-output :initarg :estimated-output :initform 0
                     :reader completion-cancelled-estimated-output)
   (text :initarg :text :initform "" :reader completion-cancelled-text)
   (estimated-input :initarg :estimated-input :initform nil
                    :accessor completion-cancelled-estimated-input))
  (:report (lambda (c stream)
             (format stream "The completion was cancelled after ~D characters of text."
                     (length (completion-cancelled-text c)))))
  (:documentation "A streamed completion was cancelled through PRAXEON/LLM:*CANCEL* before it
had finished (#984). The provider's connection is closed by then, so it has stopped generating.

The token counts are what the provider had reported when the cancel came, each NIL when it had
reported none: NIL and 0 are different answers, as on a completion. Anthropic reports the input
and cache counts when the reply starts, and the output count only when it ends, so after a
cancel OUTPUT-TOKENS is usually NIL; an OpenAI-compatible server reports all of them at the end.
ESTIMATED-OUTPUT is praxeon's own count of what the model had sent, which a ledger charges when
OUTPUT-TOKENS is NIL (see PRAXEON/LLM:*CANCEL*). TEXT is the text that arrived.
ESTIMATED-INPUT is the estimate of the prompt's tokens, which PRAXEON/ACTOR:DELIBERATE sets
before the condition reaches the turn; it is NIL when COMPLETE was called some other way."))

(define-condition unknown-tool-choice (deliberation-failure)
  ((value :initarg :value :initform nil :reader unknown-tool-choice-value))
  (:documentation "A provider was given a tool-choice value it does not recognise (#727).

VALUE is the value as given; read it here. The report and DELIBERATION-FAILURE-DETAIL say only
what kind of value it was and its length, because praxeon/llm logs the report of a failed
request at warn, and a tool-choice value can hold a tool name taken from a prompt
(docs/logging.md)."))

(define-condition output-limit-reached (condition)
  ((max-tokens :initarg :max-tokens :reader output-limit-reached-max-tokens))
  (:documentation "A model's output stopped at the output limit (stop reason :MAX-TOKENS)
before the model had finished (#326, #338). MAX-TOKENS is the limit the call ran with.

A parent of every condition praxeon signals for a cut-off result: OUTPUT-TRUNCATED from
RUN-TURN, TRANSLATION-TRUNCATED from PRAXEON/TRANSLATE:TRANSLATE and
STRUCTURED-RESULT-TRUNCATED from PRAXEON/LLM:GENERATE-STRUCTURED. Each is signalled inside the
restarts RETRY-WITH-MAX-TOKENS and ACCEPT-TRUNCATED, so one handler on this type can raise the
limit, or accept the cut-off result, wherever it happens."))

(define-condition output-truncated (deliberation-failure output-limit-reached)
  ((step-number :initarg :step :reader output-truncated-step)
   (max-tokens :initarg :max-tokens :reader output-truncated-max-tokens)
   (text :initarg :text :initform "" :reader output-truncated-text)
   (tool-calls :initarg :tool-calls :initform '() :reader output-truncated-tool-calls))
  (:report
   (lambda (c s)
     (let ((calls (length (output-truncated-tool-calls c))))
       (format s "The model's output reached the output limit of ~D tokens before the model had finished, at step ~D of the turn (steps count from 0, as on the :deliberating event). Nothing from that step was used: its text was not returned as an answer"
               (output-truncated-max-tokens c) (output-truncated-step c))
       (cond ((= calls 1) (format s ", and its tool call was not run"))
             ((> calls 1) (format s ", and its ~D tool calls were not run" calls)))
       (format s " (#326).~%~%A handler can ask again with a larger limit (RETRY-WITH-MAX-TOKENS), end the turn with the cut-off text (ACCEPT-TRUNCATED), or end it with no answer (ABANDON-TURN). To raise the limit for every turn, pass :max-tokens to RUN-TURN or set the agent's MAX-TOKENS."))))
  (:documentation "Signalled by RUN-TURN when a step's completion stopped at the output limit
\(stop reason :MAX-TOKENS) instead of finishing (#326).

STEP is the step's number, the same number as its :DELIBERATING event. MAX-TOKENS is the limit
the step ran with. TEXT is the text the model produced before it was cut off, and TOOL-CALLS the
tool calls the provider parsed from the cut-off output; their arguments may be incomplete, which
is why none of them was run.

A subtype of DELIBERATION-FAILURE, so a handler an app already has for a turn that produced no
answer also receives this. Before #326 a cut-off tool call was attempted again until MAX-STEPS
ran out and the turn ended in a DELIBERATION-FAILURE, so that handler is the one such an app was
using.

RUN-TURN signals it with ERROR, inside three restarts: RETRY-WITH-MAX-TOKENS, ACCEPT-TRUNCATED
and ABANDON-TURN. The functions of the same names below invoke them."))

(define-condition translation-truncated (deliberation-failure output-limit-reached)
  ((text :initarg :text :initform "" :reader translation-truncated-text))
  (:report
   (lambda (c s)
     (format s "The translation reached the output limit of ~D tokens before the model had finished, so it is shorter than the text it translates (#338).~%~%A handler can ask again with a larger limit (RETRY-WITH-MAX-TOKENS) or take the cut-off translation (ACCEPT-TRUNCATED). TRANSLATE's :max-tokens sets the limit for one call."
             (output-limit-reached-max-tokens c))))
  (:documentation "Signalled by PRAXEON/TRANSLATE:TRANSLATE when the model's translation stopped
at the output limit (#338). TEXT is the cut-off translation. Signalled with ERROR inside the
restarts RETRY-WITH-MAX-TOKENS and ACCEPT-TRUNCATED; with ACCEPT-TRUNCATED, TRANSLATE returns
TEXT with a second value, :TRUNCATED."))

(define-condition reply-check-failed (praxeon-error)
  ((cause :initarg :cause :initform nil :reader reply-check-failed-cause))
  (:report (lambda (c s)
             (format s "The check of the reply failed (~(~A~)), so the reply is not shown."
                     (type-of (reply-check-failed-cause c)))))
  (:documentation "A stage of an agent or of a turn's chain signalled an error after the model had replied
(#1667). CAUSE is that error. The report gives only its type, because a check's own message may quote the
reply it was checking, and `praxeon/web' shows the report to the reader."))

(define-condition missing-provenance (praxeon-error)
  ((operation :initarg :operation :initform nil :reader missing-provenance-operation)
   (subject :initarg :subject :initform nil :reader missing-provenance-subject))
  (:report
   (lambda (c s)
     (format s "~@[~A ~]refused: an observation~@[ about ~A~] must say where it came from.~%~%"
             (missing-provenance-operation c) (missing-provenance-subject c))
     (format s "Observational memory is personal data held indefinitely, and a remembered claim that cannot be traced to a conversation and a turn cannot be CORRECTED -- a member disputing it has nothing to point at, and a persona repeating it has nothing to check (#150).~%")
     (format s "Pass :provenance (praxeon/memory:make-provenance conversation turn). It is required rather than defaulted because a fabricated source is worse than an absent one: it reads as a citation.")))
  (:documentation "Signalled when a write to memory carries no provenance."))

(define-condition embedding-dimension-mismatch (praxeon-error)
  ((provider :initarg :provider :initform nil :reader embedding-dimension-mismatch-provider)
   (expected :initarg :expected :reader embedding-dimension-mismatch-expected)
   (actual :initarg :actual :reader embedding-dimension-mismatch-actual)
   (source :initarg :source :initform nil :reader embedding-dimension-mismatch-source))
  (:report
   (lambda (c s)
     (format s "Embedding width is ~D where ~D was expected~@[ (~A)~]~@[, from ~A~].~%~%"
             (embedding-dimension-mismatch-actual c)
             (embedding-dimension-mismatch-expected c)
             (embedding-dimension-mismatch-source c)
             (embedding-dimension-mismatch-provider c))
     (format s "The dimension is a property of the DEPLOYMENT, not of the code (#150): a schema declaring 1536 has declared OpenAI's text-embedding-3-small, and pointing the same schema at a 768-wide model is a configuration error rather than a bad row.~%")
     (format s "Signalled here so the message names the misconfiguration. mnemosyne refuses the wrong width again at cast time, but that error names a column, which is a long way from the variable that caused it.")))
  (:documentation "Signalled when an embedding's width is not the width that was declared."))

(define-condition no-embedding-provider (praxeon-error)
  ((role :initarg :role :initform nil :reader no-embedding-provider-role))
  (:report
   (lambda (c s)
     (let ((role (no-embedding-provider-role c)))
       (format s "No embedding provider is configured~@[ for role ~A~].~%~%" role)
       (format s "Set ~@[PRAXEON_~:@(~A~)_EMBED_IMPL or ~]PRAXEON_EMBED_IMPL to the name of an embedding backend. There is no default embedding provider (#290). An app that can work without embeddings handles this condition and uses exact search instead." role))))
  (:documentation "Signalled by MAKE-EMBEDDING-PROVIDER-FROM-ENV when no variable names an
embedding backend. It is signalled before any request is made."))

(define-condition no-reranker (praxeon-error)
  ((role :initarg :role :initform nil :reader no-reranker-role))
  (:report
   (lambda (c s)
     (let ((role (no-reranker-role c)))
       (format s "No reranker is configured~@[ for role ~A~].~%~%" role)
       (format s "Set ~@[PRAXEON_~:@(~A~)_RERANK_IMPL or ~]PRAXEON_RERANK_IMPL to the name of a reranker backend, for example voyage. There is no default reranker (#316). An app that can search without one handles this condition and passes no reranker." role))))
  (:documentation "Signalled by MAKE-RERANKER-FROM-ENV when no variable names a reranker
backend. It is signalled before any request is made."))

(define-condition vector-extension-missing (praxeon-error)
  ((database :initarg :database :initform nil :reader vector-extension-missing-database))
  (:report
   (lambda (c s)
     (format s "The pgvector extension is not installed in database ~A.~%~%praxeon does not create it. On a managed Postgres the application's role usually has no CREATE privilege on its database, so the cluster administrator installs the extension once per database, as a role that has that privilege:~%  CREATE EXTENSION vector;~%Then start the application again (#138)."
             (or (vector-extension-missing-database c) "(unknown)"))))
  (:documentation "Signalled by a store's ENSURE-SCHEMA when the `vector' extension is absent
from the connected database. The store checks pg_extension and never runs CREATE EXTENSION."))

(define-condition missing-provider-key (praxeon-error)
  ((impl :initarg :impl :reader missing-provider-key-impl)
   (role :initarg :role :initform nil :reader missing-provider-key-role)
   (variables :initarg :variables :reader missing-provider-key-variables))
  (:report
   (lambda (c s)
     (format s "The ~A backend~@[ selected for role ~A~] has no API key. Set one of: ~{~A~^, ~}. A backend reads only the settings configured for it (#290): PRAXEON_LLM_API_KEY applies only to the backend PRAXEON_LLM_IMPL names, and an embedding backend never reads a chat key."
             (missing-provider-key-impl c) (missing-provider-key-role c)
             (missing-provider-key-variables c))))
  (:documentation "Signalled when a provider is built from the environment for a backend that
needs a key and none of the variables that apply to it is set. VARIABLES lists them, most
specific first."))

(define-condition missing-provider-setting (praxeon-error)
  ((impl :initarg :impl :reader missing-provider-setting-impl)
   (role :initarg :role :initform nil :reader missing-provider-setting-role)
   (setting :initarg :setting :reader missing-provider-setting-setting)
   (variables :initarg :variables :reader missing-provider-setting-variables)
   (offline :initarg :offline :initform nil :reader missing-provider-setting-offline))
  (:report
   (lambda (c s)
     (format s "The ~A backend~@[ selected for role ~A~] has no ~A setting~:[, and it has no default~;, and PRAXEON_OFFLINE is on, so no default is used~]. Set one of: ~{~A~^, ~}."
             (missing-provider-setting-impl c) (missing-provider-setting-role c)
             (missing-provider-setting-setting c) (missing-provider-setting-offline c)
             (missing-provider-setting-variables c))))
  (:documentation "Signalled when a provider is made and a setting it needs is not given (#1455):
a model for a backend that has no default model, a base URL for the generic \"openai\" backend,
or any model while PRAXEON_OFFLINE is on, where no default model is used. SETTING names the
setting, such as \"model\" or \"base URL\". VARIABLES lists the variables that would supply it,
most specific first; an initarg such as :MODEL supplies it too. OFFLINE is true when the
setting is required only because offline mode is on."))

(define-condition offline-host-refused (praxeon-error)
  ((host :initarg :host :initform nil :reader offline-host-refused-host)
   (url :initarg :url :reader offline-host-refused-url)
   (reason :initarg :reason :reader offline-host-refused-reason))
  (:report
   (lambda (c s)
     (let ((host (offline-host-refused-host c)))
       (ecase (offline-host-refused-reason c)
         (:not-allowed
          (format s "PRAXEON_OFFLINE is on, and the host ~A is not loopback and not in PRAXEON_OFFLINE_HOSTS, so no request is sent to it. Add it to PRAXEON_OFFLINE_HOSTS if it is a service in this deployment, or correct the URL that names it."
                  host))
         (:proxy
          (format s "PRAXEON_OFFLINE is on, and a proxy is configured (HTTPS_PROXY or HTTP_PROXY), so a request to ~A would go to the proxy, which is not on the list of allowed hosts. Unset the proxy for this process, or use a loopback address for this service."
                  host))
         (:unparseable
          (format s "PRAXEON_OFFLINE is on, and a provider that sends over HTTP has no URL, or one that does not parse as an http or https URL with a host, so it cannot be checked against PRAXEON_OFFLINE_HOSTS and no request is sent to it. Give the provider its base URL."))))))
  (:documentation "Signalled while PRAXEON_OFFLINE is on, when a provider is made or a request is
about to be sent, and the URL's host is not allowed (#1459). The allowed hosts are loopback ones,
which are always allowed, and the names in PRAXEON_OFFLINE_HOSTS. HOST is the URL's host, or NIL
when the URL does not parse. URL is the URL, kept for a handler and not printed, because a URL
can carry a credential. REASON is :NOT-ALLOWED, :PROXY when the host is allowed but not loopback
and a proxy is configured, so the request would reach the proxy, or :UNPARSEABLE when a provider
that sends over HTTP has no URL or one that does not parse.

It is not a PROVIDER-REQUEST-FAILED, so code that falls back to another provider on a failed
request does not fall back on it: the refusal means the configuration was wrong."))

(defun value-shape (value)
  "What kind of value VALUE is and how long, for a message that is logged: never VALUE itself.
PRAXEON/LLM uses it for the UNKNOWN-TOOL-CHOICE detail (#727)."
  (typecase value
    (keyword (format nil "a keyword of ~D characters" (length (symbol-name value))))
    (symbol (format nil "a symbol of ~D characters" (length (symbol-name value))))
    (string (format nil "a string of ~D characters" (length value)))
    (list (let ((n (ignore-errors (list-length value))))
            (if n (format nil "a list of ~D elements" n) "a list that is not proper")))
    (t (format nil "a value of class ~A" (class-name (class-of value))))))

(define-condition tool-choice-unsupported (praxeon-error)
  ((provider :initarg :provider :initform nil :reader tool-choice-unsupported-provider)
   (requested :initarg :requested :initform nil :reader tool-choice-unsupported-requested))
  (:report
   (lambda (c s)
     (format s "~A cannot honour the tool choice it was given, ~A; read the value from TOOL-CHOICE-UNSUPPORTED-REQUESTED.~%~%This is signalled rather than falling back to :auto on purpose. A caller that forced a tool is about to treat the reply as a record; letting the model answer freely instead returns prose, and nothing downstream can tell the difference until it is stored."
             (or (tool-choice-unsupported-provider c) "This provider")
             (value-shape (tool-choice-unsupported-requested c)))))
  (:documentation "Signalled when a forced TOOL-CHOICE reaches a provider that cannot do it.

REQUESTED is the tool choice as given. The report says only what kind of value it was and its
length, because COMPLETE signals this inside the handler that logs a failed request at warn,
and a forced tool's name can come from a prompt (#727)."))
;;; #1172: fields a provider's request body carries for one vendor only.

(define-condition invalid-extra-body (praxeon-error)
  ((source :initarg :source :reader invalid-extra-body-source)
   (reason :initarg :reason :reader invalid-extra-body-reason))
  (:report (lambda (c s)
             (format s "The extra request fields from ~A cannot be used: ~A"
                     (invalid-extra-body-source c) (invalid-extra-body-reason c))))
  (:documentation "Signalled when extra request fields (PRAXEON/LLM's :EXTRA-BODY, *EXTRA-BODY*
or a PRAXEON_<IMPL>_EXTRA_BODY variable) are not a JSON object with string keys, or name a field
the provider builds itself (#1172). SOURCE says where they came from. REASON names the field and
the problem; neither carries a field's value."))

(define-condition invalid-provider-setting (praxeon-error)
  ((setting :initarg :setting :reader invalid-provider-setting-setting)
   (reason :initarg :reason :reader invalid-provider-setting-reason))
  (:report (lambda (c s)
             (format s "The provider setting ~A cannot be used: ~A"
                     (invalid-provider-setting-setting c) (invalid-provider-setting-reason c))))
  (:documentation "Signalled when a provider is made with a setting of the wrong kind, such as a
:REASONING-EFFORT that is not a string (#1373). SETTING names it, as an initarg and its
environment variable. REASON says what kind of value was given, never the value."))

(define-condition extra-body-unsupported (praxeon-error)
  ((provider :initarg :provider :reader extra-body-unsupported-provider)
   (fields :initarg :fields :reader extra-body-unsupported-fields))
  (:report (lambda (c s)
             (format s "~A cannot add vendor-specific fields to its request, and ~{~A~^, ~} ~[~;was~:;were~] asked for.~%~%This is signalled rather than sending the request without them on purpose. Such a field can be a request not to store the conversation or not to train on it, and sending the request without it would do what the caller asked not to happen."
                     (extra-body-unsupported-provider c)
                     (extra-body-unsupported-fields c)
                     (length (extra-body-unsupported-fields c)))))
  (:documentation "Signalled by PRAXEON/LLM:COMPLETE when PRAXEON/LLM:*EXTRA-BODY* is set and the
provider's PRAXEON/LLM:SUPPORTS-EXTRA-BODY-P is false (#1172). PROVIDER is the provider's class
name; FIELDS are the names of the fields asked for."))

(define-condition image-part-invalid (praxeon-error)
  ((limit :initarg :limit :initform nil :reader image-part-invalid-limit))
  (:report
   (lambda (c s)
     (format s "An image part was refused: ~A~@[ (the limit is ~A)~]."
             (praxeon-error-detail c) (image-part-invalid-limit c))))
  (:documentation "Signalled by PRAXEON/LLM:IMAGE-PART for an image it will not carry: a size
over *MAX-IMAGE-PART-BYTES*, bytes that are not PNG, JPEG, GIF or WebP, a media type that does
not match the bytes, or a URL that is not https (#995). LIMIT names the limit that was passed.
The report never includes the image or the URL."))

(define-condition image-input-unsupported (praxeon-error)
  ((provider :initarg :provider :initform nil :reader image-input-unsupported-provider)
   (model :initarg :model :initform nil :reader image-input-unsupported-model))
  (:report
   (lambda (c s)
     (format s "~A~@[ with model ~A~] cannot take an image, and the request carries one: ~A. Nothing was sent.~%~%An image is refused here rather than dropped, because a model shown a request about a picture without the picture answers about something it never saw."
             (or (image-input-unsupported-provider c) "This provider")
             (image-input-unsupported-model c)
             (praxeon-error-detail c))))
  (:documentation "Signalled before a request is sent when its messages carry an image part and
the provider or model has no vision input (PRAXEON/LLM:SUPPORTS-IMAGE-INPUT-P), or the image is
in a place no provider takes one: the system prompt, or an assistant message (#995)."))

(define-condition parallel-child-failure (praxeon-error)
  ((failures :initarg :failures :initform nil :reader parallel-child-failure-failures)
   (completed :initarg :completed :initform nil :reader parallel-child-failure-completed))
  (:report (lambda (c stream)
             (format stream "~D of ~D children of a PARALLEL group failed (~{~A~^, ~}); the ~D that succeeded are merged and on the blackboard."
                     (length (parallel-child-failure-failures c))
                     (+ (length (parallel-child-failure-failures c))
                        (length (parallel-child-failure-completed c)))
                     (mapcar #'car (parallel-child-failure-failures c))
                     (length (parallel-child-failure-completed c)))))
  (:documentation "Signalled when one or more children of a PARALLEL group signalled.

FAILURES is an alist of (child-name . condition). COMPLETED names the children that
succeeded and whose outputs WERE merged into the blackboard before this was signalled.

BOTH SLOTS EXIST BECAUSE A FAN-OUT HAS PARTIAL OUTCOMES and the sequential implementation
had no way to express one: a `dolist' unwound on the first error, so children after it never
ran and children before it were discarded along with the accumulated writes. One provider
hiccup cost every sibling's work, and nothing said so. Concurrency makes the partial outcome
unavoidable and therefore reportable -- every child runs to completion, what succeeded is
merged, and this names what did not (pre-publication issue 418)."))

(define-condition budget-exceeded (praxeon-error)
  ((requested :initarg :requested :reader budget-exceeded-requested)
   (available :initarg :available :reader budget-exceeded-available))
  (:report (lambda (c stream)
             (format stream "Context budget exceeded: needed ~A, ~A available."
                     (budget-exceeded-requested c)
                     (budget-exceeded-available c))))
  (:documentation "Signalled when context assembly cannot fit within budget."))

;;; Restart invokers. Establish these around the application of a means so a
;;; handler can select recovery without unwinding the whole agent loop.

(defun retry-action (&optional condition)
  "Invoke the RETRY-ACTION restart, re-attempting the failed means."
  (let ((r (find-restart 'retry-action condition)))
    (when r (invoke-restart r))))

(defun substitute-result (value &optional condition)
  "Invoke SUBSTITUTE-RESULT, supplying VALUE in place of the means' result."
  (let ((r (find-restart 'substitute-result condition)))
    (when r (invoke-restart r value))))

(defun abandon-action (&optional condition)
  "Invoke ABANDON-ACTION, giving up on the current action."
  (let ((r (find-restart 'abandon-action condition)))
    (when r (invoke-restart r))))

;;; Restart invokers for a step cut off by the output limit (#326). RUN-TURN establishes these
;;; around OUTPUT-TRUNCATED. They act on the whole turn rather than on one means, which is why
;;; they are not the three above.

(defun retry-with-max-tokens (max-tokens &optional condition)
  "Invoke RETRY-WITH-MAX-TOKENS: ask the model again with MAX-TOKENS (a positive integer) as the
output limit. In RUN-TURN the limit holds for the step that was cut off and every later step of
the turn, and the retry counts against MAX-STEPS. In TRANSLATE and GENERATE-STRUCTURED it holds
for the rest of that call; a retry is not one of GENERATE-STRUCTURED's ATTEMPTS."
  (let ((r (find-restart 'retry-with-max-tokens condition)))
    (when r (invoke-restart r max-tokens))))

(defun accept-truncated (&optional condition)
  "Invoke ACCEPT-TRUNCATED: take the cut-off result. RUN-TURN ends the turn with the cut-off
text as its answer, and TRANSLATE and GENERATE-STRUCTURED return the cut-off result; each
returns it with a second value, :TRUNCATED."
  (let ((r (find-restart 'accept-truncated condition)))
    (when r (invoke-restart r))))

(define-condition decision-required (condition) ()
  (:documentation "Mixed into an error that waits for the app to choose a restart of the turn, such as
CEILING:BUDGET-EXHAUSTED. ACT does not turn one into a MEANS-FAILURE, so when the turn that signals it is
a delegated one, the app's handler around the outermost turn still gets it, with its restarts."))

(defun continue-over-budget (&optional condition)
  "Invoke CONTINUE-OVER-BUDGET: make the model call although the budget does not allow it. The call is
charged to the ledger as usual, and the next one asks again."
  (let ((r (find-restart 'continue-over-budget condition)))
    (when r (invoke-restart r))))

(defun refuse-turn (&optional condition)
  "Invoke REFUSE-TURN: end the turn that CEILING:BUDGET-GUARD stopped as a halted turn whose note gives
the reason, without calling the model."
  (let ((r (find-restart 'refuse-turn condition)))
    (when r (invoke-restart r))))

(defun abandon-turn (&optional condition)
  "Invoke ABANDON-TURN: end the turn with no answer. RUN-TURN returns NIL with a second value,
:ABANDONED."
  (let ((r (find-restart 'abandon-turn condition)))
    (when r (invoke-restart r))))
