;;;; agent.lisp --- an agent built from a persona (#1547, ADR-0004).
;;;;
;;;; PERSONA-AGENT puts what a persona says together with what the app decides: the app's rules, its
;;;; tools, the provider, the caller's budget and permit, and which data a provider may see. Each of
;;;; those is set on the agent itself, so it holds on every path that runs the agent, and the caller of
;;;; RUN-TURN has nothing to remember.
;;;;
;;;; WHO MAY REACH A PERSONA is decided here, where the agent is made, because an app often gets the ids
;;;; from a request:
;;;;   - The caller must be one who may see the persona (VISIBLE-P). A persona the caller may not see and
;;;;     one that does not exist give the same error, so the error does not say which ids exist.
;;;;   - Being in a team gives no access. With a team, the persona must be one of its members, and the
;;;;     caller must be one who may see the persona itself. A user can work in a team that has an
;;;;     operator's persona, with the members the user can see.
;;;;   - A team's brief is part of each member's instructions, so who may write the brief of a team with an
;;;;     operator's persona is decided where teams are edited: see praxeon/persona-ui.

(cl:in-package #:praxeon/persona)

(define-condition persona-unavailable (error)
  ((id :initarg :id :reader persona-unavailable-id)
   (team :initarg :team :initform nil :reader persona-unavailable-team))
  (:report (lambda (c s)
             (format s "praxeon/persona: there is no persona ~S this caller may use~@[ in the team ~S~]"
                     (persona-unavailable-id c) (persona-unavailable-team c))))
  (:documentation "Signalled by PERSONA-AGENT when the persona does not exist, is not in the team, or is
one the caller may not see. It does not say which."))

(define-condition provider-not-local (error)
  ((id :initarg :id :reader provider-not-local-id)
   (reason :initarg :reason :reader provider-not-local-reason))
  (:report (lambda (c s)
             (format s "praxeon/persona: the policy for the persona ~S is :LOCAL-ONLY, and its provider's model is not known to run on this machine: ~A"
                     (provider-not-local-id c) (provider-not-local-reason c))))
  (:documentation "Signalled by PERSONA-AGENT under the policy :LOCAL-ONLY."))

(defun %check-local (provider id)
  (unless (llm:provider-on-this-machine-p provider)
    (error 'provider-not-local :id id :reason "its address is not this machine's, or its model is a cloud model"))
  ;; Ollama on this machine can pass a request to a model that runs in its cloud, and only the server
  ;; knows which models those are.
  (when (llm:ollama-provider-p provider)
    (multiple-value-bind (location host why) (llm:ollama-model-location provider (llm:model-of provider))
      (declare (ignore host))
      (unless (eq location :local)
        (error 'provider-not-local :id id :reason why)))))

(defun %data-policy (policy consent)
  (ecase policy
    (:local-only (lambda (label provider)
                   (declare (ignore label))
                   (and provider (llm:provider-on-this-machine-p provider))))
    (:hosted (lambda (label provider)
               (and provider (funcall consent provider label) t)))))

(defun %keep-only-means (agent allowed excluded)
  "Take from AGENT every means whose name is not in ALLOWED, or is in EXCLUDED. The two that read back
AGENT's own stored results and observed messages stay unless EXCLUDED names them: they reach nothing the
agent did not already get."
  (let ((own (list actor:*read-result-means* actor:*read-observed-messages-means*))
        (means (actor:agent-means agent)))
    (dolist (name (loop for name being the hash-keys of means collect name))
      (unless (and (or (member name allowed :test #'string=) (member name own :test #'string=))
                   (not (member name excluded :test #'string=)))
        (remhash name means)))
    (set-difference (set-difference allowed excluded :test #'string=)
                    (loop for name being the hash-keys of means collect name) :test #'string=)))

(defun persona-agent (library id &key (rules nil rules-p) resolver ledger policy consent means excluded-means
                                   permit (caller :user) team locale context stages private options)
  "A PRAXEON/ACTOR agent built from LIBRARY's persona ID, for one caller's session. The permit, the ledger
and the consent are that caller's, so an app makes one for each session and never shares it.

  RULES       a string, required: what the app tells every persona. It comes first in the system prompt,
              then the brief of TEAM, then PERSONA-INSTRUCTIONS. \"\" when the app has none.
  RESOLVER    required: a function of the persona and CONTEXT that returns the provider. The app finds the
              key there and passes it to the provider, and picks the model when PERSONA-MODEL names one.
  LEDGER      required: the caller's PRAXEON/CEILING ledger. Before each model call, CEILING:CHECK-BUDGET
              signals CEILING:BUDGET-EXHAUSTED when the ledger cannot afford it, with the restarts
              CONTINUE-OVER-BUDGET and ABANDON-TURN (PRAXEON/CONDITIONS). After each one, what it used is
              charged, by estimate for a count the provider did not report. For no limit, use a grant whose
              caps will not be reached: the use is still recorded.
  POLICY      required: :LOCAL-ONLY, when the model must run on this machine (PROVIDER-NOT-LOCAL is
              signalled when it is not known to), or :HOSTED.
  CONSENT     required with :HOSTED: a function of a provider and a label, a string, true when the user has
              agreed that this provider may see tool results with that label (ACTOR:LABELLED-RESULT). A
              result it refuses is replaced in the request by a note, and an event says so. It is asked for
              each request. Results with no label are sent.
  MEANS       a function of the new agent and the persona that registers the app's tools on the agent.
              Those not in PERSONA-MEANS are then taken away, and so are EXCLUDED-MEANS, which the app lets
              no persona have. A persona that lists no means gets none. A tool that searches documents
              should search only the corpora PERSONA-CORPORA names: this function is where an app does that.
  PERMIT      the caller's authority for means with a capability, as RUN-TURN takes it.
  CALLER      :USER, the default, or :OPERATOR. PERSONA-UNAVAILABLE is signalled for a persona the caller
              may not see, and for one that does not exist.
  TEAM        a team's id when the persona works in it. The persona must be a member; a team gives nobody
              access to a member they may not see.
  LOCALE      the locale of the instructions, by default the persona's.
  STAGES      PRAXEON/TURN stages around every turn, such as a check of each reply. They change what RUN-TURN
              returns, and not the events or the history, which have the text as the model wrote it.
  PRIVATE, OPTIONS  ACTOR:MAKE-AGENT's :PRIVATE, and a plist of its other arguments, such as
              (:HISTORY-BUDGET 30000). OPTIONS cannot replace what is set here.

Each event of the agent's turns has :PERSONA and :PERSONA-VERSION, :TEAM and :TEAM-VERSION with a team, and
:MODEL and :PROVIDER, so an app can record what produced a reply."
  (unless (and rules-p (stringp rules))
    (error "praxeon/persona: PERSONA-AGENT needs :RULES, a string, or \"\" when the app has none"))
  (unless resolver (error "praxeon/persona: PERSONA-AGENT needs :RESOLVER, a function that returns the provider"))
  (unless (typep ledger 'ceiling:ledger)
    (error "praxeon/persona: PERSONA-AGENT needs :LEDGER, the caller's PRAXEON/CEILING ledger"))
  (unless (member policy '(:local-only :hosted))
    (error "praxeon/persona: PERSONA-AGENT needs :POLICY, :LOCAL-ONLY or :HOSTED, not ~S" policy))
  (when (and (eq policy :hosted) (null consent))
    (error "praxeon/persona: PERSONA-AGENT needs :CONSENT with the policy :HOSTED"))
  (let* ((persona (resolve-persona library id))
         (the-team (and team (resolve-team library team))))
    (unless (and persona (visible-p persona caller)
                 (or (null team)
                     (and the-team (member id (team-members the-team) :test #'string=))))
      (error 'persona-unavailable :id id :team team))
    (let ((provider (funcall resolver persona context))
          (locale (or locale (persona-locale persona)))
          (version (persona-version persona)))
      (unless (typep provider 'llm:provider)
        (error "praxeon/persona: the resolver gave ~S for the persona ~S, not a provider" (type-of provider) id))
      (when (eq policy :local-only) (%check-local provider id))
      (let* ((instructions (persona-instructions persona :locale locale :team the-team))
             (agent (apply #'actor:make-agent
                           :name id :provider provider
                           :system-prompt (if (string= rules "")
                                              instructions
                                              (format nil "~A~%~%~A" rules instructions))
                           :locale locale :stages stages :permit permit :private private
                           :data-policy (%data-policy policy consent)
                           :before-model-call (lambda (estimate) (ceiling:check-budget ledger estimate))
                           :after-model-call
                           (lambda (usage)
                             (ceiling:record-usage
                              ledger
                              :input (getf usage :input) :output (getf usage :output)
                              :cache-read (getf usage :cache-read) :cache-write (getf usage :cache-write)
                              :estimated-input (getf usage :estimated-input)
                              :estimated-output (getf usage :estimated-output)
                              :breakdown (getf usage :breakdown)
                              :model (or (llm:model-of provider) "")))
                           :event-fields (append (list :persona id :persona-version version)
                                                 (and the-team
                                                      (list :team team :team-version (team-version the-team))))
                           options)))
        (when means (funcall means agent persona))
        (let ((missing (%keep-only-means agent (persona-means persona) excluded-means)))
          (when missing
            (log:warn "praxeon/persona: the persona names tools the app did not register"
                      :persona id :version version :means missing)))
        agent))))
