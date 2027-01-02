;;;; assistant.lisp --- an assistant with personas, served as a small JSON API under one prefix (#1544)
;;;;
;;;; MAKE-ASSISTANT makes the assistant and ASSISTANT-APP serves it, all under one path prefix of
;;;; the host app's, "/assistant" by default. WRAP-ASSISTANT puts it in front of the host app.
;;;; There is no page here: an app's own chat panel calls these routes from its own page.
;;;;
;;;;   GET  PREFIX/personas   {"personas": [...], "default": ID or null}: the personas this
;;;;                          request may see, in the app's order, each an object with "id",
;;;;                          "name", "title", "summary", "accent", "version" and exactly one of
;;;;                          "icon" or "initials", as `praxeon/persona:persona-choices' gives
;;;;                          them (#1547).
;;;;   GET  PREFIX/status     {"state": STATE, "resets_at": SECONDS or null, "models": {...}}:
;;;;                          STATE is "ready", "not-installed", "logged-out", "offline"
;;;;                          (PRAXEON_OFFLINE is on, #1459), "usage-limit", a consent state or
;;;;                          "unknown", and RESETS_AT, for "usage-limit", the Unix time the
;;;;                          limit resets.
;;;;                          "models" has a key for each persona whose conversation has run on
;;;;                          an agent backend, its id, with {"backend": NAME, "model": MODEL or
;;;;                          null}: what the backend said of the session it started last (#1612).
;;;;   PREFIX/p/ID/...        persona ID's conversation: a `praxeon/web' app with :SURFACE
;;;;                          :SERVICE under the prefix PREFIX/p/ID (#1338), so
;;;;                          POST api/conversations, POST api/conversations/CID/messages,
;;;;                          GET api/conversations/CID/events (polled, or a stream) and
;;;;                          POST api/cancel, which stops the running turn and, with
;;;;                          Accept: application/json, answers {"cancelled": BOOLEAN}.
;;;;
;;;; ONE CONVERSATION PER PERSONA AND USER. The app passes :PERSONAS and :AGENT-FOR, a function of
;;;; a persona's id that returns a new agent. Each persona's app is made the first time that
;;;; persona is asked for, and keeps one conversation per user key (:CONVERSATION-KEY), so a
;;;; user's conversation with one persona is not their conversation with another.
;;;;
;;;; WHAT REACHES A PERSONA'S APP. A path under PREFIX/p/ is answered only when its id matches
;;;; [A-Za-z0-9_-]+ and names a persona in this request's list; anything else is 404, and nothing
;;;; is looked up or made for it. A persona the request may not see, such as an operator's
;;;; persona when the caller is a user, is not in the list, so its conversation cannot be reached.
;;;; praxeon/web refuses a write from a page of another site (#1544, PR a).
;;;;
;;;; THE BACKEND'S STATE. The status route answers in fixed words only, but for the names of
;;;; the backend and the model: never a command's other output, a version, an account name or
;;;; an address. It reports what was recorded for this user, from the conditions that ended
;;;; their turns (:CLASSIFY-ERROR, by default BACKEND-ERROR-STATE), and with ?check=1 the
;;;; state `praxeon/agent-backend:backend-status' gives for :BACKEND. A check can start a
;;;; process, so each backend is checked at most once in *CHECK-SECONDS* and never while a
;;;; check of it is still running; a request inside that time gets the state the last check
;;;; found. A request waits for a check at most *CHECK-DEADLINE-SECONDS* and then answers
;;;; "unknown". A request with no user (:CONVERSATION-KEY returns NIL) gets 403 from the
;;;; personas and status routes, and starts no check. A signed-out or not-installed state is
;;;; forgotten after the conversations' idle time, and a usage limit at its reset time.
;;;;
;;;; WHO RUNS A TURN (#1546). With :BACKEND and no :RESPONDER, each user's conversation with a
;;;; persona runs its turns on its own `praxeon/agent-backend' session, such as the Claude Code CLI
;;;; on the user's own subscription. :TURNS :AGENT runs turns in praxeon's own agent loop instead,
;;;; and a :RESPONDER, when given, runs them itself.
;;;;   - The session opens at the conversation's first turn, on the first backend in the app's
;;;;     order that the last status check found ready, with the persona agent's system prompt.
;;;;     The text the CLI writes is shown as it comes.
;;;;   - MOVING FROM THE FIRST BACKEND NEEDS THE USER'S CONSENT, by the rule of
;;;;     `praxeon/agent-backend/choice:choose-backend': to another vendor, and to a backend billed
;;;;     per token. :VENDOR-CONSENT and :CONSENT are asked with the user's key, so one user's
;;;;     answer is never used for another. Without the consent the turn fails with
;;;;     VENDOR-CHANGE-CONSENT-REQUIRED or BILLING-CONSENT-REQUIRED, no session is opened, and the
;;;;     status route says "vendor-consent-needed" or "billing-consent-needed" until the consent
;;;;     is given or the first backend is ready. They are asked each time a session is opened; a
;;;;     session already open is not closed when an answer changes. An app whose user withdraws a
;;;;     consent calls CLOSE-USER-SESSIONS.
;;;;   - A turn that needs a session waits for a status check that is already running, so it does
;;;;     not pass over the first backend only because its check has not finished. It waits at most
;;;;     *CHECK-DEADLINE-SECONDS* for each backend it tries, one after the other. A status request
;;;;     answers from the last check instead of waiting.
;;;;   - A NEW SESSION STARTS WITHOUT THE EARLIER TURNS. The CLI keeps no transcript, so a session
;;;;     that was closed cannot be resumed: the next turn's session has the system prompt and
;;;;     that turn only, while praxeon/web still shows the whole conversation to the user. A
;;;;     session is closed when a turn on it does not finish (an error, a usage limit, a sign-out,
;;;;     the turn deadline), after the conversations' idle time with no turn, and to make room
;;;;     under :MAX-SESSIONS. Keeping transcripts so a session can resume is #1579.
;;;;   - At most :MAX-SESSIONS sessions, and so CLI processes, are open at once (16 by default).
;;;;     A new one takes the place of the session idle longest; when every session is running a
;;;;     turn, the turn fails with TOO-MANY-SESSIONS. Each user key holds at most one session per
;;;;     persona, so an app whose :CONVERSATION-KEY gives every anonymous visitor a key lets
;;;;     anonymous visitors start CLI processes, on the app's own login, up to that limit.
;;;;   - A turn that runs longer than :TURN-SECONDS (600 by default) has its session closed, ends
;;;;     with BACKEND-TURN-TIMED-OUT, and the status route says "unknown" for that user.
;;;;   - The CLI's own commands, such as a message "/cost", are turned off (--disable-slash-
;;;;     commands): the CLI answers that the command is not available.
;;;;   - Idle sessions, sessions closed to make room, and turns past :TURN-SECONDS are closed or
;;;;     stopped by one reaper thread per assistant, each on a short thread of its own, so no
;;;;     request waits for them and one that does not return cannot hold up the rest. Three closes
;;;;     happen elsewhere: a turn that does not finish closes its own session on its own thread;
;;;;     CLOSE-USER-SESSIONS closes one user's sessions on the thread that calls it; and
;;;;     CLOSE-BACKEND-SESSIONS, for an app that is stopping, closes every session on the
;;;;     thread that calls it and stops the reaper.
;;;;   - :TURN-SECONDS covers the turn, not the opening of its session: a backend that does not
;;;;     return from OPEN-SESSION holds that request until it does.
;;;;
;;;; STOP. POST PREFIX/p/ID/api/cancel stops the running turn, whether praxeon's own agent loop runs
;;;; it or an agent-backend session does, such as the Claude Code CLI's (#1562). For a session,
;;;; AB:SEND-TURN stops it, because PRAXEON/WEB binds PRAXEON/ACTOR:*TURN-CANCEL* around the turn. The
;;;; session is kept when it can take another turn, so the conversation goes on from there. Otherwise
;;;; it is closed, and the next message opens a new one. A Stop while the session is still being opened takes effect once it is open, and no message
;;;; is sent.

(cl:defpackage #:praxeon/assistant
  (:use #:cl)
  (:import-from #:praxeon/agent-backend #:%none-ready-detail)
  (:local-nicknames (#:web #:praxeon/web)
                    (#:actor #:praxeon/actor)
                    (#:ab #:praxeon/agent-backend)
                    (#:evt #:praxeon/event)
                    (#:approvals #:praxeon/approvals)
                    (#:choice #:praxeon/agent-backend/choice)
                    (#:link #:praxeon/approval-link)
                    (#:log #:aion/log)
                    (#:jzon #:com.inuoe.jzon))
  (:documentation
   "An assistant with personas, each its own praxeon/web conversation, served as a JSON API
    under one prefix for an app's own chat panel (#1544).")
  (:export #:make-assistant #:assistant-app #:wrap-assistant #:clear-backend-state
           #:backend-error-state #:persona-id-p #:*check-seconds* #:*check-deadline-seconds*
           #:close-backend-sessions #:close-user-sessions #:backend-turn-timed-out #:too-many-sessions
           #:*reap-seconds*))

(in-package #:praxeon/assistant)

(defparameter *check-seconds* 30
  "The least time, in seconds, between two calls of BACKEND-STATUS for one backend. A status
request with ?check=1 inside that time gets the state the last call found.")

(defparameter *check-deadline-seconds* 10
  "How long a status request waits for a call of BACKEND-STATUS before it answers \"unknown\". The
call goes on in its own thread, and no other call for that backend starts until it ends.")

(defparameter +web-option-keys+
  '(:transport :gate :dictionary :conversation-idle-seconds)
  "The options of `praxeon/web:make-app' an app may pass through :WEB-OPTIONS. The rest are the
assistant's to set: the prefix, the surface, the conversation key, the agent and the name.")

(defparameter +session-option-keys+
  '(:directory :mcp-servers :allowed-tools :model :max-turns)
  "The options of `praxeon/agent-backend:open-session' an app may pass through :SESSION-OPTIONS.
The system prompt is the persona agent's, and a later session's :RESUME is the assistant's.")

(defconstant +unix-epoch+ 2208988800 "The universal time of 1970-01-01T00:00:00Z.")

;;; --- checking what the app passes -------------------------------------------------------

(defun persona-id-p (id)
  "True when ID can be a persona's id: one or more ASCII letters, digits, `-' and `_'."
  (and (stringp id) (plusp (length id))
       (every (lambda (c) (and (< (char-code c) 128) (or (alphanumericp c) (find c "-_")))) id)))

(defun %prefix-p (prefix)
  "The rule `praxeon/web:make-app' has for :PREFIX, without the empty prefix: a `/' before each
segment, none at the end, and segments of ASCII letters, digits, `-', `_' and `.' that are not
only dots."
  (and (stringp prefix) (> (length prefix) 1) (char= (char prefix 0) #\/)
       (every (lambda (seg)
                (and (plusp (length seg))
                     (every (lambda (c) (and (< (char-code c) 128)
                                             (or (alphanumericp c) (find c "-_."))))
                            seg)
                     (notevery (lambda (c) (char= c #\.)) seg)))
              (rest (uiop:split-string prefix :separator "/")))))

(defun %accent-p (accent)
  (and (stringp accent) (= 7 (length accent)) (char= (char accent 0) #\#)
       (every (lambda (c) (digit-char-p c 16)) (subseq accent 1))))

(defun %check-persona (p)
  "Signal an error naming what is wrong with P, a persona plist, or return P."
  (flet ((bad (fmt &rest args)
           (error "praxeon/assistant: a persona ~?: ~S" fmt args p)))
    (unless (and (listp p) (evenp (length p))) (bad "must be a plist"))
    (unless (persona-id-p (getf p :id))
      (bad "needs :ID, one or more ASCII letters, digits, `-' and `_'"))
    (unless (and (stringp (getf p :name)) (plusp (length (getf p :name))))
      (bad "needs :NAME, a string"))
    (unless (%accent-p (getf p :accent)) (bad "needs :ACCENT, written \"#rrggbb\""))
    (let ((icon (getf p :icon)) (initials (getf p :initials)))
      (unless (if icon
                  (and (null initials) (persona-id-p icon))
                  (and (stringp initials) (<= 1 (length initials) 2)))
        (bad "needs exactly one of :ICON, an icon's name, or :INITIALS, one or two characters")))
    (dolist (k '(:title :summary))
      (unless (typep (getf p k) '(or null string)) (bad "has a ~S that is not a string" k)))
    (unless (typep (getf p :version) '(or null string integer))
      (bad "has a :VERSION that is not a string or a whole number"))
    p))

(defun %check-personas (personas)
  (unless (listp personas)
    (error "praxeon/assistant: :PERSONAS must be a list of persona plists, or a function of the request that returns one, not ~S." personas))
  (mapc #'%check-persona personas)
  (let ((ids (mapcar (lambda (p) (getf p :id)) personas)))
    (unless (= (length ids) (length (remove-duplicates ids :test #'string=)))
      (error "praxeon/assistant: two personas have the same :ID: ~S" ids)))
  personas)

(defun %function-p (f)
  (or (functionp f) (and f (symbolp f) (fboundp f))))

;;; --- the assistant ----------------------------------------------------------------------

(defstruct (assistant (:constructor %make-assistant) (:conc-name %a-))
  prefix personas agent-for conversation-key default-persona backends classify-error
  first-needs-consent                                    ; the first backend is an unasked API key
  responder stream-text web-options turns session-options consent vendor-consent
  (clock #'get-universal-time)
  (sessions (make-hash-table :test 'eq))                 ; agent -> its %SESSION
  max-sessions turn-seconds
  approval-options                                       ; the :APPROVALS arguments, for MAKE-APP
  (link (link:make-link))                                ; how the sessions' tool servers ask
  (doors (make-hash-table :test 'eq))                    ; open session -> its LINK:DOOR
  (to-close '())                                         ; sessions the reaper is to close
  (reaper nil)                                           ; the reaper's thread, while it runs
  (closed nil)                                           ; set by CLOSE-BACKEND-SESSIONS
  (apps (make-hash-table :test 'equal))                  ; persona id -> praxeon/web app
  (agents (make-hash-table :test 'eq :weakness :key))    ; agent -> (user key . persona id)
  (states (make-hash-table :test 'equal))                ; user key -> ((state recorded-at persona-id) ...)
  (checks (make-hash-table :test 'eq))                   ; backend -> its %CHECK
  (models (make-hash-table :test 'eq :weakness :key))    ; agent -> (backend name . model or NIL)
  (asking (make-hash-table :test 'eq))                   ; agent -> its turn's APPROVALS:*CLOSE-TURN*
  (lock (sb-thread:make-mutex :name "praxeon-assistant")))

(defmethod print-object ((a assistant) stream)
  (print-unreadable-object (a stream :type t)
    (format stream "at ~A" (%a-prefix a))))

(defun make-assistant (&key (prefix "/assistant") personas agent-for conversation-key
                            default-persona backend (classify-error #'backend-error-state)
                            responder (stream-text :auto) web-options (turns :auto)
                            session-options consent vendor-consent
                            (max-sessions 16) (turn-seconds 600)
                            approvals on-approval (approval-seconds nil)
                            (clock #'get-universal-time))
  "An assistant with personas. Serve it with ASSISTANT-APP, or put it in front of the host app
with WRAP-ASSISTANT; the file's header lists the routes.

PREFIX is the path all its requests are under, such as \"/assistant\".

PERSONAS is a list of plists in the shape of `praxeon/persona:persona-choices' (#1547), or a
function of the request's Clack env that returns one, for a list that depends on who is asking,
such as (persona-choices library :caller (if (operator-p env) :operator :user)): :ID, ASCII
letters, digits, `-' and `_', which does not change when the persona is renamed; :NAME;
:ACCENT, \"#rrggbb\"; exactly one of :ICON, an icon's name, or :INITIALS, one or two
characters; and optionally :TITLE, :SUMMARY and :VERSION. DEFAULT-PERSONA is the id the
personas route names as the default, when it is in the request's list; otherwise the first
persona is.

AGENT-FOR is a function of a persona's id that returns a NEW agent: it is called once for each
user's conversation with that persona. CONVERSATION-KEY is a function of the request's env that
returns the user's key, as `praxeon/web:make-app' takes it, or NIL to refuse the request.

BACKEND, if given, is a `praxeon/agent-backend:agent-backend', or a list of them in the app's
order; the status route's ?check=1 asks it for its state. Each may also be a candidate, a plist
from `praxeon/agent-backend/choice:backend-candidates'. Pass candidates when the order comes from
PRAXEON_AGENT_BACKEND: a first candidate with :CONSENT-NEEDED, an API key the environment named,
then runs no turn until CONSENT returns true. That is for turns that run on a backend: with a
RESPONDER or TURNS :AGENT, BACKEND feeds the status route only, and :CONSENT-NEEDED is not read. A
first backend passed by itself needs no consent, because the app's code chose it. TURNS says who runs each turn:
:BACKEND, a session of the first ready backend, one session per user's conversation with a
persona; :AGENT, praxeon's own agent loop on the agent AGENT-FOR returns; :AUTO, the default,
:BACKEND when BACKEND is given and RESPONDER is not, and :AGENT otherwise. SESSION-OPTIONS is a
plist passed to each `praxeon/agent-backend:open-session', with keys from
+SESSION-OPTION-KEYS+, such as (:MODEL \"sonnet\"); the system prompt is the agent's.

VENDOR-CONSENT and CONSENT are for a list of backends. A turn moves from the first one to another
vendor's only when VENDOR-CONSENT, called with the user's key and the two vendors, from and to,
returns true, and to one billed per token only when CONSENT, called with the user's key and the
vendor, returns true. The key is what CONVERSATION-KEY returned for that user. When NIL, the
default, nobody has agreed. Any answer but NIL is a yes, so a function that looks up a stored answer
must return NIL for a stored \"no\". Both are called during a turn's start and during a status request,
which wait for them, so they must return quickly. Without the consent the turn fails with
`praxeon/agent-backend/choice:vendor-change-consent-required' or `billing-consent-required'. The
vendors are what `praxeon/agent-backend:backend-vendor' returns.

MAX-SESSIONS, 16 by default, is the most sessions, and so CLI processes, the assistant holds
open at once; NIL sets no limit. TURN-SECONDS, 600 by default, is how long a turn on a session
may run before its session is closed and the status route says \"unknown\"; NIL sets no limit.
It does not cover opening the session: a backend that does not return from OPEN-SESSION holds
the request until it does.

APPROVALS, ON-APPROVAL and APPROVAL-SECONDS are `praxeon/web:make-app's (#1618). With APPROVALS, T
or a function of the user's key and the call, a call of a means registered with :CONFIRM waits
while that user is asked in the chat; without it, such a call is not run. For a turn on a backend
session, a server in :SESSION-OPTIONS's :MCP-SERVERS asks here when it was made with
`praxeon/mcp-server:ask-the-app' as its :ON-HOLD: the assistant sets PRAXEON_APPROVALS in each
server's environment to the name of a file that only this user of the machine can read. The call
given to APPROVALS and ON-APPROVAL then has :VENDOR, the session's
`praxeon/agent-backend:backend-vendor', and its :UNTRUSTED is :UNKNOWN when the server itself has
read nothing untrusted, because praxeon does not know what else the CLI has read. The card closes
when the turn does, at :TURN-SECONDS too. Any other :ON-HOLD a server has still decides for it.

CLASSIFY-ERROR is a function of a condition that ended a turn, returning :LOGGED-OUT, :NOT-INSTALLED,
:VENDOR-CONSENT-NEEDED, :BILLING-CONSENT-NEEDED, (:USAGE-LIMIT RESET) with RESET a universal
time, or NIL for any other error; the default, BACKEND-ERROR-STATE, reads the agent-backend
conditions. RESPONDER, if given, runs each turn, as `make-app' takes it, and
STREAM-TEXT is as `make-app' takes it. WEB-OPTIONS goes to each persona's `make-app', with keys
from +WEB-OPTION-KEYS+. CLOCK returns the universal time, for tests."
  (unless (%prefix-p prefix)
    (error "praxeon/assistant: :PREFIX must be a path such as \"/assistant\": a `/' before each segment, none at the end, and segments of letters, digits, `-', `_' and `.'. Not ~S." prefix))
  (unless (functionp personas) (%check-personas personas))
  (unless (%function-p agent-for)
    (error "praxeon/assistant: :AGENT-FOR must be a function of a persona's id that returns a new agent, not ~S." agent-for))
  (unless (%function-p conversation-key)
    (error "praxeon/assistant: :CONVERSATION-KEY must be a function of the request that returns the user's key, not ~S." conversation-key))
  (unless (or (null default-persona) (persona-id-p default-persona))
    (error "praxeon/assistant: :DEFAULT-PERSONA must be a persona's id, not ~S." default-persona))
  (multiple-value-bind (backends first-needs-consent) (%backends backend)
    (unless (member turns '(:auto :agent :backend))
      (error "praxeon/assistant: :TURNS must be :AUTO, :AGENT or :BACKEND, not ~S." turns))
    (when (eq turns :auto)
      (setf turns (if (and backends (null responder)) :backend :agent)))
    (when (and (eq turns :backend) (null backends))
      (error "praxeon/assistant: :TURNS :BACKEND needs a :BACKEND."))
    (when (and (eq turns :backend) responder)
      (error "praxeon/assistant: :TURNS :BACKEND runs turns on the backend; do not also give a :RESPONDER."))
    (unless (and (listp session-options) (evenp (length session-options))
                 (loop for k in session-options by #'cddr always (member k +session-option-keys+)))
      (error "praxeon/assistant: :SESSION-OPTIONS must be a plist with keys from ~S, not ~S."
             +session-option-keys+ session-options))
    (unless (or (null max-sessions) (typep max-sessions '(integer 1)))
      (error "praxeon/assistant: :MAX-SESSIONS must be a whole number, at least 1, or NIL, not ~S." max-sessions))
    (unless (or (null turn-seconds) (typep turn-seconds '(integer 1)))
      (error "praxeon/assistant: :TURN-SECONDS must be a whole number of seconds, at least 1, or NIL, not ~S." turn-seconds))
    (loop for (name value) in `((:consent ,consent) (:vendor-consent ,vendor-consent))
          unless (or (null value) (%function-p value))
            do (error "praxeon/assistant: ~S must be a function, called with the user's key first, or NIL, not ~S." name value))
    (unless (or (typep approvals 'boolean) (%function-p approvals))
      (error "praxeon/assistant: :APPROVALS must be T, NIL or a function of the user's key and a call, not ~S." approvals))
    (unless (or (null on-approval) (and approvals (%function-p on-approval)))
      (error "praxeon/assistant: :ON-APPROVAL must be a function of the user's key, a call and a choice's id, and is used only with :APPROVALS."))
    (unless (or (null approval-seconds) (typep approval-seconds '(integer 1)))
      (error "praxeon/assistant: :APPROVAL-SECONDS must be a whole number of seconds, at least 1, or NIL for the default, not ~S." approval-seconds))
    (unless (%function-p classify-error)
      (error "praxeon/assistant: :CLASSIFY-ERROR must be a function of a condition, not ~S." classify-error))
    (unless (and (listp web-options) (evenp (length web-options))
                 (loop for k in web-options by #'cddr always (member k +web-option-keys+)))
      (error "praxeon/assistant: :WEB-OPTIONS must be a plist with keys from ~S, not ~S."
             +web-option-keys+ web-options))
    (%make-assistant :prefix prefix :personas personas :agent-for agent-for
                     :conversation-key conversation-key :default-persona default-persona
                     :backends backends :first-needs-consent first-needs-consent
                     :classify-error classify-error :responder responder
                     :stream-text stream-text :web-options web-options :clock clock
                     :turns turns :session-options session-options
                     :consent consent :vendor-consent vendor-consent
                     :max-sessions max-sessions :turn-seconds turn-seconds
                     :approval-options
                     (append (list :approvals approvals :on-approval on-approval)
                             (and approval-seconds (list :approval-seconds approval-seconds))))))

(defun %personas (a env)
  "The personas this request may see, checked."
  (let ((p (%a-personas a)))
    (if (functionp p) (%check-personas (funcall p env)) p)))

(defun %default (a personas)
  (or (and (%a-default-persona a)
           (find (%a-default-persona a) personas :key (lambda (p) (getf p :id)) :test #'string=))
      (first personas)))

;;; --- the backend's state ---------------------------------------------------------------

(defun backend-error-state (condition)
  "What CONDITION, one that ended a turn, says about the backend: :LOGGED-OUT for
`praxeon/agent-backend:backend-not-logged-in', :NOT-INSTALLED for `backend-not-installed',
(:USAGE-LIMIT RESET) for `backend-usage-limit' with the universal time it resets, and NIL for
anything else, including a usage limit with no reset time, which no later request could end.
For `no-backend-ready', what the first backend's status says: :LOGGED-OUT, :NOT-INSTALLED or
:OFFLINE. :OFFLINE for `backend-offline-refused', a turn refused because PRAXEON_OFFLINE is on.
:UNKNOWN for BACKEND-TURN-TIMED-OUT. :VENDOR-CONSENT-NEEDED and :BILLING-CONSENT-NEEDED for
`praxeon/agent-backend/choice:vendor-change-consent-required' and `billing-consent-required'."
  (typecase condition
    (choice:vendor-change-consent-required :vendor-consent-needed)
    (choice:billing-consent-required :billing-consent-needed)
    (backend-turn-timed-out :unknown)
    (ab:no-backend-ready
     (let ((first (cdr (first (ab:no-backend-ready-statuses condition)))))
       (and first (find (ab:status-state first) '(:logged-out :not-installed :offline)))))
    (ab:backend-offline-refused :offline)
    (ab:backend-not-logged-in :logged-out)
    (ab:backend-not-installed :not-installed)
    (ab:backend-usage-limit (let ((reset (ab:backend-usage-limit-resets-at condition)))
                              (and (integerp reset) (list :usage-limit reset))))
    (t nil)))

(defun %backends (given)
  "The backends in GIVEN, make-assistant's :BACKEND, as a list, and true as a second value when the
first is a candidate that needs consent to billing."
  (flet ((candidate-p (x) (and (consp x) (eq (first x) :backend))))
    (let ((items (if (and (listp given) (not (candidate-p given))) given (list given))))
      (values (mapcar (lambda (item)
                        (let ((b (if (candidate-p item) (getf item :backend) item)))
                          (unless (typep b 'ab:agent-backend)
                            (error "praxeon/assistant: :BACKEND must be a praxeon/agent-backend:agent-backend, a candidate from praxeon/agent-backend/choice:backend-candidates, or a list of them."))
                          b))
                      items)
              (and (candidate-p (first items)) (getf (first items) :consent-needed) t)))))

(defun clear-backend-state (assistant key)
  "Forget the state recorded for the user with KEY, for example after the app has seen that user
sign in again."
  (sb-thread:with-mutex ((%a-lock assistant))
    (remhash key (%a-states assistant))))

(defparameter +consent-states+ '(:vendor-consent-needed :billing-consent-needed))

(defun %state-p (state)
  (or (member state '(:logged-out :not-installed :offline :unknown))
      (member state +consent-states+)
      (and (consp state) (eq (first state) :usage-limit) (integerp (second state)))))

(defun %idle-seconds (a)
  (getf (%a-web-options a) :conversation-idle-seconds 1800))

(defun %expired-p (a entry now)
  "True when ENTRY, a recorded (STATE RECORDED-AT PERSONA-ID BACKEND-NAME), whose BACKEND-NAME can be
NIL (%RECORD), no longer holds at NOW: a usage limit whose reset time has passed, or a signed-out or
not-installed state recorded more than the conversations' idle time ago."
  (destructuring-bind (state at &rest more) entry
    (declare (ignore more))
    (if (consp state)
        (<= (second state) now)
        (> (- now at) (%idle-seconds a)))))

(defun %owner (a agent)
  "The key of AGENT's user, its persona's id, and true; or three NILs. Caller holds A's lock."
  (let ((owner (gethash agent (%a-agents a))))
    (if owner (values (car owner) (cdr owner) t) (values nil nil nil))))

(defun %set-states (a key entries)
  "Make ENTRIES the states recorded for the user with KEY, and return them. Caller holds A's lock."
  (if entries
      (setf (gethash key (%a-states a)) entries)
      (remhash key (%a-states a)))
  entries)

(defun %backend-of (condition)
  "The name of the backend CONDITION is about, or NIL. NO-BACKEND-READY is about all of them, so a
turn that succeeds on any of them ends the state it leaves."
  (and (typep condition 'ab:backend-error)
       (not (typep condition 'ab:no-backend-ready))
       (ab:backend-error-backend condition)))

(defun %record (a agent condition)
  "Record for AGENT's user what :CLASSIFY-ERROR says CONDITION means, if anything, with the time, the
persona and the name of the backend it is about, or NIL when that is not known. The new state goes
first. It replaces what was recorded about the same backend, which the personas share, or about
none, and this persona's consent state. What was recorded about another backend stays, because it is
still true, and so does another persona's consent state, because each persona may need its own.
Expired states of every user are removed at the same time, so the table holds only users whose turns
failed recently."
  (let ((state (ignore-errors (funcall (%a-classify-error a) condition))))
    (when (%state-p state)
      (let ((now (funcall (%a-clock a)))
            (any (typep condition 'ab:no-backend-ready))
            (named (%backend-of condition)))
        (sb-thread:with-mutex ((%a-lock a))
          (multiple-value-bind (key persona found) (%owner a agent)
            (when found
              (let ((all '()))
                (maphash (lambda (k entries) (push (cons k entries) all)) (%a-states a))
                (loop for (k . entries) in all
                      do (%set-states a k (remove-if (lambda (e) (%expired-p a e now)) entries))))
              (let ((backend (or named (and (not any) (%turn-backend a agent)))))
                (%set-states a key
                             (cons (list state now persona backend)
                                   (remove-if (lambda (e)
                                                (if (member (first e) +consent-states+)
                                                    (equal persona (third e))
                                                    (or (null (fourth e))
                                                        (equal backend (fourth e)))))
                                              (gethash key (%a-states a)))))))))))))

;;; A backend's last check: when it started, what it found, and the thread of a check still
;;; running, or NIL.
(defstruct (%check (:constructor %make-check ()))
  (at nil) (state :unknown) (thread nil) (started 0))

(defun %wait-for-check (a c thread started)
  "Wait for THREAD, the check of C that began at the real time STARTED, until it has run for
*CHECK-DEADLINE-SECONDS*, and return C's state and time as %BACKEND-CHECK does. When it has not
ended by then, they are the last finished check's."
  (let ((left (- *check-deadline-seconds*
                 (/ (- (get-internal-real-time) started) internal-time-units-per-second))))
    (when (plusp left) (sb-thread:join-thread thread :default nil :timeout left))
    (sb-thread:with-mutex ((%a-lock a)) (values (%check-state c) (%check-at c)))))

(defun %backend-check (a backend &key wait)
  "BACKEND's state, :READY, :NOT-INSTALLED, :LOGGED-OUT or :UNKNOWN, and as a second value the
time the check that found it started, or NIL when no check has finished. BACKEND-STATUS is called
at most once in *CHECK-SECONDS*, and never while a call for BACKEND is still running; otherwise
this is the last check's state. A clock that has gone back since the last check does not delay
the next. A call runs in its own thread, and a request waits for it at most
*CHECK-DEADLINE-SECONDS*, then answers :UNKNOWN. A call that signals finds :UNKNOWN. Only the
state is kept, never the status's note or version. With WAIT, a caller that finds a call running
waits for it, for what is left of that time (%WAIT-FOR-CHECK)."
  (let ((now (funcall (%a-clock a)))
        (thread nil) (check nil) (running nil) (started 0))
    (sb-thread:with-mutex ((%a-lock a))
      (let ((c (or (gethash backend (%a-checks a))
                   (setf (gethash backend (%a-checks a)) (%make-check)))))
        (setf check c running (and wait (%check-thread c)) started (%check-started c))
        (unless running
          (when (or (%check-thread c)
                    (and (%check-at c) (<= 0 (- now (%check-at c))) (< (- now (%check-at c)) *check-seconds*)))
            (return-from %backend-check (values (%check-state c) (%check-at c))))
          ;; THREAD-LIFETIME: independent. The check can outlive the request that started it, and
          ;; later requests read its result, so it carries no request's context.
          (setf thread
                (sb-thread:make-thread
                 (lambda ()
                   (aion/dynamic:unblock-interrupts)
                   (let ((state :unknown))
                     (unwind-protect
                          (setf state (handler-case (ab:status-state (ab:backend-status backend))
                                        (error () :unknown)))
                       (sb-thread:with-mutex ((%a-lock a))
                         (setf (%check-at c) now
                               (%check-state c) state
                               (%check-thread c) nil)))
                     state))
                 :name "praxeon-assistant backend check")
                (%check-thread c) thread
                (%check-started c) (get-internal-real-time)))))
    ;; Outside the lock, which the check takes to store what it found.
    (when running (return-from %backend-check (%wait-for-check a check running started)))
    (let ((state (sb-thread:join-thread thread :default :timeout
                                               :timeout *check-deadline-seconds*)))
      (if (eq state :timeout)
          (values :unknown nil)
          (values state now)))))

(defun %checked (a)
  "The backends' state, in the app's order: :READY when any is ready, otherwise the first's; NIL
when there is no backend. As a second value, for :READY, the latest start time of a check that
found a backend ready."
  (let ((ready-at nil) (states '()))
    (dolist (b (%a-backends a))
      (multiple-value-bind (state at) (%backend-check a b)
        (push state states)
        (when (and (eq state :ready) at)
          (setf ready-at (if ready-at (max ready-at at) at)))))
    (setf states (nreverse states))
    (cond ((null states) nil)
          ((member :ready states) (values :ready ready-at))
          (t (first states)))))

(defun %require-consent (a key backend)
  "BACKEND, when the user with KEY may run on it: it is A's first backend and needs no consent of its
own, or they have agreed (`praxeon/agent-backend/choice:require-move-consent', whose conditions this signals). The
app's functions get KEY, so an answer is that user's own. Called without A's lock."
  (flet ((for-user (function)
           (and function (lambda (&rest arguments) (apply function key arguments)))))
    (choice:require-move-consent (first (%a-backends a)) backend
                                 :consent (for-user (%a-consent a))
                                 :vendor-consent (for-user (%a-vendor-consent a))
                                 :first-needs-consent (%a-first-needs-consent a))))

(defun %consent-state (a key)
  "What stops the user with KEY from running a turn on the first backend the last checks found
ready: :VENDOR-CONSENT-NEEDED or :BILLING-CONSENT-NEEDED, :UNKNOWN when the app's consent function
signals, or NIL. It starts no check. NIL when turns do not run on a backend."
  (let ((ready (and (eq (%a-turns a) :backend)
                    (sb-thread:with-mutex ((%a-lock a))
                      (find-if (lambda (b)
                                 (let ((c (gethash b (%a-checks a))))
                                   (and c (eq (%check-state c) :ready))))
                               (%a-backends a))))))
    (and ready
         (handler-case (progn (%require-consent a key ready) nil)
           (choice:vendor-change-consent-required () :vendor-consent-needed)
           (choice:billing-consent-required () :billing-consent-needed)
           (error () :unknown)))))

(defun %all-offline-p (a)
  "Whether offline mode is on and none of A's backends may be used in it. Nothing is asked or run."
  (and (praxeon/llm:offline-p) (%a-backends a)
       (notany #'ab:backend-works-offline-p (%a-backends a))))

(defun %status (a key check)
  "What the status route answers for KEY: :NOT-INSTALLED, :LOGGED-OUT, :OFFLINE, (:USAGE-LIMIT RESET),
:VENDOR-CONSENT-NEEDED, :BILLING-CONSENT-NEEDED, :UNKNOWN or :READY. The consents are asked for
again at each request, from the backends' last checks, so an answer shows at once. With CHECK the
backends are asked (%BACKEND-CHECK). Without it the answer is :OFFLINE when no backend may be used in
offline mode, which needs no check to know. A recorded signed-out, not-installed or offline state is
forgotten when a check that started after it was recorded found a backend ready, because the user has fixed it; a check from before the record says nothing about it. The
comparison and the removal are made under one hold of the lock."
  (multiple-value-bind (checked ready-at) (cond (check (%checked a)) ((%all-offline-p a) :offline))
    (let ((consent (%consent-state a key))
          (recorded
            (let ((now (funcall (%a-clock a))))
              (sb-thread:with-mutex ((%a-lock a))
                (flet ((over-p (entry)
                         (or (%expired-p a entry now)
                             (and (eq checked :ready) ready-at
                                  (member (car entry) '(:logged-out :not-installed :offline :unknown))
                                  (> ready-at (second entry)))
                             ;; CONSENT answers for these now.
                             (and (member (car entry) +consent-states+)
                                  (eq (%a-turns a) :backend)))))
                  ;; The latest of those that still hold.
                  (car (first (%set-states a key
                                           (remove-if #'over-p (gethash key (%a-states a)))))))))))
      ;; Any state but these three is a reason no backend can run, so it is the answer.
      (cond ((not (member checked '(nil :ready :unknown))) checked)
            (consent consent)
            (recorded recorded)
            ((eq checked :unknown) :unknown)
            (t :ready)))))

;;; --- the personas' apps ----------------------------------------------------------------

(defun %recorded (a agent)
  "What is recorded for AGENT's user that a turn with AGENT's persona can end: every state of a
backend, which the personas share, and the consent state this persona's turn recorded. A consent
state that another persona's turn recorded is not among them, because that persona may need another
consent."
  (sb-thread:with-mutex ((%a-lock a))
    (multiple-value-bind (key persona found) (%owner a agent)
      (and found (remove-if (lambda (e) (and (member (first e) +consent-states+)
                                             (not (equal persona (third e)))))
                            (gethash key (%a-states a)))))))

(defun %forget-states (a agent entries)
  "Remove ENTRIES, what %RECORDED returned before a turn that has now succeeded, except a state of a
backend other than the one the turn ran on, which is still true. When A has several backends and
which one ran the turn is not known, a state that names its backend stays; a later check of the
backends can end it (%STATUS). One recorded in the meantime stays."
  (when entries
    (sb-thread:with-mutex ((%a-lock a))
      (multiple-value-bind (key persona found) (%owner a agent)
        (declare (ignore persona))
        (when found
          (let ((ran-on (%turn-backend a agent)))
            (flet ((over-p (e)
                     (and (member e entries :test #'eq)
                          (or (member (first e) +consent-states+)
                              (null (%a-backends a))
                              (null (fourth e))
                              (equal ran-on (fourth e))))))
              (%set-states a key (remove-if #'over-p (gethash key (%a-states a)))))))))))

(defun %stopped-p (reply)
  "True when REPLY, a responder's value, is that of a turn the user stopped: no reply, and the turn's
cancel was used. `praxeon/web' calls the same turns cancelled."
  (and (null reply) actor:*turn-cancel* (actor:turn-cancelled-p actor:*turn-cancel*)))

;;; THE MODEL (#1612). praxeon/web binds the turn's observer, so an app cannot bind its own to see
;;; :BACKEND-SESSION. The responder records that event here and passes every event on.

(defun %model-name (model)
  "MODEL, as a backend reported it, for the status route: a string, or NIL when it is not one or is
empty. A local model server can name a model by its file's path, and then only the file's name is
kept, because the route answers the app's users."
  (when (and (stringp model) (plusp (length model)))
    (let ((name (if (or (find (char model 0) "/.~") (find #\\ model))
                    (subseq model (1+ (or (position-if (lambda (c) (find c "/\\")) model :from-end t) -1)))
                    model)))
      (and (plusp (length name)) (subseq name 0 (min 200 (length name)))))))

(defun %model-observer (a agent)
  "An observer that records what a :BACKEND-SESSION event says of AGENT's conversation, and passes
every event to the observer bound now. A turn that praxeon's own agent loop runs records nothing,
because a session started then is one of its tools', not the conversation's."
  (let ((next evt:*observer*)
        (record (or (%a-responder a) (eq (%a-turns a) :backend))))
    (lambda (event)
      (when (and record (eq (evt:event-type event) :backend-session))
        (let ((seen (cons (princ-to-string (evt:event-get event :backend))
                          (%model-name (evt:event-get event :model)))))
          (sb-thread:with-mutex ((%a-lock a)) (setf (gethash agent (%a-models a)) seen))))
      (when next (funcall next event)))))

(defun %models (a key personas)
  "What the user with KEY's conversations with PERSONAS ran on, as an object by persona id."
  (let ((models (%object)))
    (sb-thread:with-mutex ((%a-lock a))
      (maphash (lambda (agent seen)
                 (multiple-value-bind (owner persona found) (%owner a agent)
                   (when (and found (equal owner key)
                              (find persona personas :key (lambda (p) (getf p :id)) :test #'string=))
                     (setf (gethash persona models)
                           (%object "backend" (car seen) "model" (or (cdr seen) 'null))))))
               (%a-models a)))
    models))

(defun %responder (a)
  "The responder every persona's app runs turns with: the app's, or the agent loop, with each
condition that ends a turn offered to %RECORD first. A turn that succeeds ends the states
%FORGET-STATES says; one the user stopped ends none, nor does one a stage halted, because they show nothing about the backend."
  (let ((inner (%a-responder a)))
    (lambda (agent message locale)
      (let ((recorded (%recorded a agent)))
        (%note-asking a agent approvals:*close-turn*)
        (unwind-protect
             (let ((values (multiple-value-list
                            (handler-bind ((error (lambda (c) (%record a agent c))))
                              (evt:with-observer ((%model-observer a agent))
                                (cond (inner (funcall inner agent message locale))
                                      ((eq (%a-turns a) :backend)
                                       ;; RUN-TURN is not what runs this turn, so the agent's own
                                       ;; stages go around it here (#1667).
                                       (actor:run-with-stages
                                        agent message (lambda (input) (%backend-turn a agent input))))
                                      (t (actor:run-turn agent message))))))))
               (unless (or (%stopped-p (first values)) (eq :halted (second values))) (%forget-states a agent recorded))
               (values-list values))
          (%note-asking a agent nil))))))

(defun %note-asking (a agent close-turn)
  "Keep CLOSE-TURN, what declines the questions of the turn AGENT is running (:APPROVALS), or forget
it when NIL. A turn that starts after CLOSE-BACKEND-SESSIONS may ask nothing."
  (when (sb-thread:with-mutex ((%a-lock a))
          (cond ((null close-turn) (remhash agent (%a-asking a)) nil)
                ((%a-closed a) t)
                (t (setf (gethash agent (%a-asking a)) close-turn) nil)))
    (funcall close-turn)))

;;; --- turns on an agent backend (#1546) ---------------------------------------------------

;;; One user's conversation with one persona. SESSION is its open session or NIL; OPENING is
;;; true while one is being opened, so the cap counts it. BACKEND is the name of the backend it was
;;; last opened on. USED-AT is the clock's time the last
;;; turn ended. TURN-STARTED is the real time the running turn started, or NIL when none runs, and
;;; TIMED-OUT is set when the reaper ended that turn at :TURN-SECONDS. ENDED is set when
;;; CLOSE-USER-SESSIONS ran during the turn: a session the turn is still opening is then not kept, no
;;; turn is sent to a session that is open, and a reply that arrives all the same is not returned.
;;; ASKING is what decides the running turn's questions, a list of the turn's :ON-HOLD function, its
;;; principal and its agent's name, or NIL when no turn runs or the app has no :APPROVALS.
(defstruct (%session (:constructor %make-session ()))
  (session nil) (opening nil) (backend nil) (used-at 0) (turn-started nil) (timed-out nil) (ended nil)
  (asking nil))

(defun %turn-backend (a agent)
  "The name of the backend AGENT's last turn ran on, or NIL when it is not known: A's only backend,
or the one its session was opened on. Caller holds A's lock."
  (let ((backends (%a-backends a))
        (s (gethash agent (%a-sessions a))))
    (cond ((and backends (null (rest backends))) (ab:backend-name (first backends)))
          ((and s (eq (%a-turns a) :backend)) (%session-backend s)))))

(define-condition backend-turn-timed-out (ab:backend-error) ()
  (:documentation "A turn on an agent-backend session ran longer than the assistant's
:TURN-SECONDS, and the session was closed. BACKEND-ERROR-STATE reads it as :UNKNOWN."))

(define-condition too-many-sessions (ab:backend-error) ()
  (:documentation "A conversation needed a new agent-backend session while the assistant held
:MAX-SESSIONS open and every one was running a turn."))

(defun %ready-backend (a key)
  "The first of A's backends, in the app's order, that the last check (%BACKEND-CHECK, which keeps
a check for *CHECK-SECONDS*) found ready, for the user with KEY. Signals
`praxeon/agent-backend:no-backend-ready' with each backend's state when there is none, and a
consent condition when it is not the first one and the user has not agreed (%REQUIRE-CONSENT)."
  (let ((states '()))
    (dolist (b (%a-backends a))
      (let ((state (%backend-check a b :wait t)))
        (when (eq state :ready) (return-from %ready-backend (%require-consent a key b)))
        (push (cons (ab:backend-name b) (ab:make-status state)) states)))
    (error 'ab:no-backend-ready :statuses (nreverse states) :detail (%none-ready-detail))))

(defun %open-count (a)
  "How many sessions A holds open or is opening. Caller holds A's lock."
  (let ((n 0))
    (maphash (lambda (agent s)
               (declare (ignore agent))
               (when (or (%session-session s) (%session-opening s)) (incf n)))
             (%a-sessions a))
    n))

(defun %make-room (a)
  "Make room for one more session under :MAX-SESSIONS: when A is at the cap, take the session
of the conversation whose last turn ended longest ago and that is not running one, and queue it
for the reaper to close. Signals TOO-MANY-SESSIONS when every session is running a turn. Caller
holds A's lock, so it returns NIL when there is no room rather than signalling: the caller
signals TOO-MANY-SESSIONS after leaving the lock, because a handler, such as the one that calls
:CLASSIFY-ERROR, may take the lock again (#1578). Returns true when there is room."
  (let ((max (%a-max-sessions a)))
    (when (and max (>= (%open-count a) max))
      (let ((oldest nil))
        (maphash (lambda (agent s)
                   (declare (ignore agent))
                   (when (and (%session-session s) (null (%session-turn-started s))
                              (or (null oldest) (< (%session-used-at s) (%session-used-at oldest))))
                     (setf oldest s)))
                 (%a-sessions a))
        (unless oldest (return-from %make-room nil))
        (push (%session-session oldest) (%a-to-close a))
        (setf (%session-session oldest) nil)))
    t))

;;; HOW A SESSION'S TOOL SERVERS ASK (#1618). While the app has :APPROVALS, each session that has
;;; :MCP-SERVERS gets a door of A's link before it is opened, because the servers are started with it.
;;; The door is ended wherever the session is.

(defun %open-door (a s backend)
  "A door for the session S is about to open on BACKEND, or NIL when its servers cannot ask."
  (when (and (getf (%a-approval-options a) :approvals)
             (getf (%a-session-options a) :mcp-servers))
    (handler-case (link:open-door (%a-link a)
                                  (let ((vendor (ab:backend-vendor backend)))
                                    (lambda (call gone-p) (%decide-asked a s vendor call gone-p))))
      (error (e)
        (log:warn "assistant: a session's tools cannot ask the user, so their :confirm calls are declined"
                  :condition (type-of e))
        nil))))

(defun %decide-asked (a s vendor call gone-p)
  "Decide CALL, which a tool server of S's session asks about, as the turn that S is running decides
its own (`praxeon/approvals:policy'). The user is that turn's, whatever the server says. No turn, no
yes."
  (multiple-value-bind (asking left)
      (sb-thread:with-mutex ((%a-lock a))
        (values (%session-asking s)
                (and (%a-turn-seconds a) (%session-turn-started s)
                     (- (%a-turn-seconds a)
                        (/ (- (get-internal-real-time) (%session-turn-started s))
                           internal-time-units-per-second)))))
    (if (or (null asking) (funcall gone-p))
        :decline
        (destructuring-bind (on-hold principal agent) asking
          ;; ON-HOLD says no once its turn has ended, so a later turn of S changes nothing here.
          (let ((approvals:*asker* (approvals:make-asker :gone-p gone-p :seconds-left left)))
            (funcall on-hold
                     (list* :principal principal :agent agent :vendor vendor
                            :untrusted (or (getf call :untrusted) :unknown)
                            (loop for (k v) on call by #'cddr
                                  unless (eq k :untrusted) append (list k v)))))))))

(defun %with-door (a door options)
  "OPTIONS, a session's, with DOOR's file named in the environment of each of its :MCP-SERVERS. When A
has :APPROVALS and there is no door, the name is empty, so that no server asks the app that an
inherited or an older value names. Without :APPROVALS, OPTIONS as they are."
  (if (not (getf (%a-approval-options a) :approvals))
      options
      (loop for (k v) on options by #'cddr
            append (list k (if (eq k :mcp-servers)
                               (mapcar (lambda (server) (%server-with-door door server)) v)
                               v)))))

(defun %server-with-door (door server)
  (let ((name "PRAXEON_APPROVALS"))
    (list* :environment (acons name (if door (uiop:native-namestring (link:door-path door)) "")
                               (remove name (getf server :environment) :key #'car :test #'equal))
           (loop for (k v) on server by #'cddr
                 unless (eq k :environment) append (list k v)))))

(defun %end-door (a session)
  "End SESSION's door, so its servers can ask nothing more."
  (let ((door (sb-thread:with-mutex ((%a-lock a))
                (prog1 (gethash session (%a-doors a)) (remhash session (%a-doors a))))))
    (when door (link:close-door (%a-link a) door))))

(defun %close-session (a session)
  "End SESSION's door and then SESSION. The door first, because a backend may let a turn finish."
  (ignore-errors (%end-door a session))
  (ignore-errors (ab:close-session session)))

(defun %cancel-session (a session)
  "Stop SESSION's turn, which ends the session (%BACKEND-TURN), so its door ends here too."
  (ignore-errors (%end-door a session))
  (ignore-errors (ab:cancel-session-turn session)))

(defun %open-session (a agent s)
  "Open a new session for AGENT on the first ready backend, with the persona agent's system
prompt. It starts without the conversation's earlier turns: the CLI keeps no transcript
(--no-session-persistence), so there is nothing to resume."
  (let ((backend (%ready-backend a (sb-thread:with-mutex ((%a-lock a))
                                     (values (%owner a agent)))))
        (refusal nil))
    ;; Decided under the lock and signalled after it, because a handler may take the lock.
    (sb-thread:with-mutex ((%a-lock a))
      (cond ((%a-closed a) (setf refusal :closed))
            ((not (%make-room a)) (setf refusal :full))
            (t (setf (%session-opening s) t
                     (%session-backend s) (ab:backend-name backend))
               ;; The new session may be another backend's, and says its model later or never.
               (remhash agent (%a-models a)))))
    (case refusal
      (:closed (error "praxeon/assistant: the assistant's backend sessions have been closed."))
      (:full (error 'too-many-sessions
                    :detail (format nil "~D agent-backend sessions are running turns"
                                    (%a-max-sessions a)))))
    (%ensure-reaper a)
    (let ((session nil) (door nil) (keep nil) (ended nil))
      (unwind-protect
           (let ((prompt (actor:agent-system-prompt agent)))
             (setf door (%open-door a s backend)
                   session (apply #'ab:open-session backend
                                  (append (and (plusp (length prompt)) (list :system-prompt prompt))
                                          (%with-door a door (%a-session-options a)))))
             (sb-thread:with-mutex ((%a-lock a))
               (when door (setf (gethash session (%a-doors a)) door))
               (setf (%session-opening s) nil)
               ;; CLOSE-BACKEND-SESSIONS or CLOSE-USER-SESSIONS may have run while this one was
               ;; opening.
               (setf ended (%session-ended s))
               (unless (or (%a-closed a) ended)
                 (setf (%session-session s) session keep t)))
             (unless keep
               (error "praxeon/assistant: the ~:[assistant's~;user's~] backend sessions have been closed." ended))
             session)
        (unless keep
          (sb-thread:with-mutex ((%a-lock a)) (setf (%session-opening s) nil))
          (cond (session (%close-session a session))
                (door (link:close-door (%a-link a) door))))))))

(defun %check-not-ended (a s)
  "Signal an error when CLOSE-USER-SESSIONS ran during S's turn."
  (when (sb-thread:with-mutex ((%a-lock a)) (%session-ended s))
    (error "praxeon/assistant: the user's backend sessions have been closed.")))

(defun %backend-turn (a agent message)
  "Run one turn of AGENT's conversation on its backend session, opening one first if it has
none, and return the reply. When the turn does not finish, the session is closed, and the next turn
opens a new one, which has none of the conversation so far (%OPEN-SESSION). A turn the user stopped is
the exception: its session is kept when it can take another turn (AB:SESSION-OPEN-P, #1562)."
  (let (s (completed nil) (stopped nil))
    (sb-thread:with-mutex ((%a-lock a))
      (setf s (or (gethash agent (%a-sessions a))
                  (setf (gethash agent (%a-sessions a)) (%make-session)))
            (%session-turn-started s) (get-internal-real-time)
            (%session-backend s) (and (%session-session s) (%session-backend s))
            (%session-timed-out s) nil
            (%session-ended s) nil
            (%session-asking s) (and (getf (%a-approval-options a) :approvals) actor:*on-hold*
                                     (list (aion/dynamic:inheriting actor:*on-hold*)
                                           actor:*principal* (actor:agent-name agent)))))
    (unwind-protect
         (handler-bind ((error (lambda (c)
                                 (when (and (%session-timed-out s)
                                            (not (typep c 'backend-turn-timed-out)))
                                   (error 'backend-turn-timed-out
                                          :detail (format nil "the turn ran longer than ~D seconds"
                                                          (%a-turn-seconds a)))))))
           (let ((session (or (%session-session s) (%open-session a agent s))))
             ;; Before the turn, because an app's own backend may take a turn on a closed session;
             ;; and after it, because the reply may have been finished just before the close.
             (%check-not-ended a s)
             (let ((result (handler-bind ((ab:backend-turn-failed
                                            (lambda (c)
                                              (when (eq (ab:backend-turn-failed-reason c) :cancelled)
                                                (setf stopped (ignore-errors
                                                               (ab:session-open-p session)))))))
                             (ab:send-turn session message))))
               (%check-not-ended a s)
               (setf completed t)
               (ab:turn-result-text result))))
      (let ((stale nil))
        (sb-thread:with-mutex ((%a-lock a))
          (unless (or completed
                      ;; The reaper and CLOSE-USER-SESSIONS cancel a turn to end its session.
                      (and stopped (not (%session-timed-out s)) (not (%session-ended s))
                           (not (%a-closed a))))
            (setf stale (%session-session s) (%session-session s) nil))
          (setf (%session-turn-started s) nil
                (%session-asking s) nil
                (%session-used-at s) (funcall (%a-clock a))))
        ;; This conversation's own session, which this turn left mid-turn.
        (when stale (%close-session a stale))))))

;;; THE REAPER. One thread per assistant, running while it holds any conversation's session. Once
;;; a second it closes the sessions queued by %MAKE-ROOM, the sessions of conversations that have
;;; had no turn for the conversations' idle time, and the session of a turn that has run longer
;;; than :TURN-SECONDS; and it forgets conversations that have been idle that long. Each close and
;;; each stop runs on a thread of its own, so a backend that does not return from CLOSE-SESSION or
;;; CANCEL-SESSION-TURN holds only that thread, and the reaper keeps closing idle sessions and
;;; stopping late turns for every other user (#1578). The reaper ends once it holds no
;;; conversation, which is the conversations' idle time after the last turn, or when
;;; CLOSE-BACKEND-SESSIONS stops it.

(defparameter *reap-seconds* 1 "How often the reaper looks at the sessions.")

(defun %reap (a)
  "One look at A's sessions. Returns the sessions to close; as a second value the sessions whose
turn has run past :TURN-SECONDS, to stop with `cancel-session-turn' (the turn's own thread then
closes the session); and as a third true when A holds nothing and the reaper can end. Caller
holds A's lock."
  (let ((now (funcall (%a-clock a)))
        (real (get-internal-real-time))
        (deadline (and (%a-turn-seconds a)
                       (* (%a-turn-seconds a) internal-time-units-per-second)))
        (close (%a-to-close a))
        (cancel '())
        (forget '()))
    (setf (%a-to-close a) '())
    (maphash (lambda (agent s)
               (let ((started (%session-turn-started s)))
                 (cond (started
                        (when (and deadline (not (%session-timed-out s))
                                   (> (- real started) deadline))
                          (setf (%session-timed-out s) t)
                          (when (%session-session s) (push (%session-session s) cancel))))
                       ((%session-opening s))
                       ((>= (- now (%session-used-at s)) (%idle-seconds a))
                        (when (%session-session s) (push (%session-session s) close))
                        (push agent forget)))))
             (%a-sessions a))
    (dolist (agent forget) (remhash agent (%a-sessions a)))
    (values close cancel (zerop (hash-table-count (%a-sessions a))))))

(defun %off-reaper (a function session)
  "Call FUNCTION on A and SESSION on a new thread, so that a backend that does not return cannot stop
the reaper."
  ;; THREAD-LIFETIME: independent. It ends when FUNCTION returns; a backend that never returns
  ;; keeps only this thread.
  (sb-thread:make-thread (lambda ()
                           (aion/dynamic:unblock-interrupts)
                           (ignore-errors (funcall function a session)))
                         :name "praxeon-assistant session closer"))

(defun %ensure-reaper (a)
  "Start A's reaper unless it is running or A's sessions have been closed."
  (sb-thread:with-mutex ((%a-lock a))
    (unless (or (%a-reaper a) (%a-closed a))
      (setf (%a-reaper a)
            ;; THREAD-LIFETIME: independent. It outlives the request that started it, and ends
            ;; when the assistant holds no conversation or CLOSE-BACKEND-SESSIONS stops it.
            (sb-thread:make-thread
             (lambda ()
               (aion/dynamic:unblock-interrupts)
               (loop
                 (sleep *reap-seconds*)
                 (multiple-value-bind (close cancel done)
                     (sb-thread:with-mutex ((%a-lock a))
                       (if (%a-closed a)
                           (values '() '() t)
                           (multiple-value-bind (close cancel done) (%reap a)
                             (when done (setf (%a-reaper a) nil))
                             (values close cancel done))))
                   (dolist (session cancel) (%off-reaper a #'%cancel-session session))
                   (dolist (session close) (%off-reaper a #'%close-session session))
                   (when done (return)))))
             :name "praxeon-assistant session reaper")))))

(defun close-backend-sessions (assistant)
  "End every agent-backend session ASSISTANT holds open, for an app that is stopping, on the
calling thread, and stop the reaper and wait for it to end. A session on a local model waits for a tool
call in progress first (see PRAXEON/AGENT-BACKEND:CLOSE-SESSION). From then on a turn that needs a new
session fails, rather than opening one. A question that waits for a user's answer (:APPROVALS) is
declined, and no more are asked. Returns how many sessions were open."
  (let ((open '()) (reaper nil) (asking '()))
    (sb-thread:with-mutex ((%a-lock assistant))
      (setf (%a-closed assistant) t
            reaper (%a-reaper assistant)
            (%a-reaper assistant) nil)
      (setf asking (loop for close being the hash-values of (%a-asking assistant) collect close))
      (setf open (%a-to-close assistant)
            (%a-to-close assistant) '())
      (maphash (lambda (agent s)
                 (declare (ignore agent))
                 (when (%session-session s)
                   (push (%session-session s) open)
                   (setf (%session-session s) nil)))
               (%a-sessions assistant)))
    (mapc #'funcall asking)
    (dolist (session open) (%close-session assistant session))
    ;; A session that is still opening has a door too.
    (ignore-errors (link:close-link (%a-link assistant)))
    ;; The reaper sees the flag at its next look, within *REAP-SECONDS*.
    (when (and reaper (not (eq reaper sb-thread:*current-thread*)))
      (sb-thread:join-thread reaper :default nil :timeout (+ 5 *reap-seconds*)))
    (length open)))

(defun close-user-sessions (assistant key)
  "End the agent-backend sessions ASSISTANT holds for the user with KEY, which is what
:CONVERSATION-KEY returned for them, on the calling thread. Returns how many were open. A session on a
local model waits for a tool call in progress first, for as long as the call may take, so a request
handler calls this on a thread of its own. For an app
whose user withdraws a consent: call it after recording the answer, because the next turn opens a
new session and asks for the consents again. A turn that is running is stopped and fails, and so
does one that is still opening its session. A question that waits for the user's answer
(:APPROVALS) is declined, and so is every later one of that turn, on praxeon's own agent loop too.
The new session starts without the conversation's earlier turns."
  (let ((open '()) (running '()) (asking '()))
    (sb-thread:with-mutex ((%a-lock assistant))
      (maphash (lambda (agent close)
                 (multiple-value-bind (owner persona found) (%owner assistant agent)
                   (declare (ignore persona))
                   (when (and found (equal owner key)) (push close asking))))
               (%a-asking assistant))
      (maphash (lambda (agent s)
                 (multiple-value-bind (owner persona found) (%owner assistant agent)
                   (declare (ignore persona))
                   (when (and found (equal owner key))
                     (when (%session-turn-started s) (setf (%session-ended s) t))
                     (when (%session-session s)
                       (when (%session-turn-started s) (push (%session-session s) running))
                       (push (%session-session s) open)
                       (setf (%session-session s) nil)))))
               (%a-sessions assistant)))
    ;; The questions first, so no answer that arrives during the rest runs a call.
    (mapc #'funcall asking)
    ;; Stopped first, because a backend may let a running turn finish before it closes.
    (dolist (session running) (%cancel-session assistant session))
    (dolist (session open) (%close-session assistant session))
    (length open)))

(defun %persona-app (a persona)
  "PERSONA's praxeon/web app, made the first time it is asked for."
  (let ((id (getf persona :id)))
    (sb-thread:with-mutex ((%a-lock a))
      (or (gethash id (%a-apps a))
          (setf (gethash id (%a-apps a))
                (apply #'web:make-app
                       :prefix (format nil "~A/p/~A" (%a-prefix a) id)
                       :surface :service
                       :agent-name (getf persona :name)
                       :conversation-key (%a-conversation-key a)
                       :make-agent (lambda (key)
                                     (let ((agent (funcall (%a-agent-for a) id)))
                                       (sb-thread:with-mutex ((%a-lock a))
                                         ;; What the conversation this one replaces ran on.
                                         (loop for old in (loop for old being the hash-keys of (%a-models a)
                                                                collect old)
                                               when (equal (gethash old (%a-agents a)) (cons key id))
                                                 do (remhash old (%a-models a)))
                                         (setf (gethash agent (%a-agents a)) (cons key id)))
                                       agent))
                       :responder (%responder a)
                       ;; The default runs the agent loop and returns its reply unchanged, so the
                       ;; text the model writes may be shown as it comes, as make-app's default
                       ;; responder's is.
                       :stream-text (if (eq (%a-stream-text a) :auto)
                                        (null (%a-responder a))
                                        (%a-stream-text a))
                       :clock (%a-clock a)
                       (append (%a-approval-options a) (%a-web-options a))))))))

;;; --- the requests ----------------------------------------------------------------------

(defun %object (&rest keys-and-values)
  (let ((h (make-hash-table :test 'equal)))
    (loop for (k v) on keys-and-values by #'cddr do (setf (gethash k h) v))
    h))

(defun %json (status object &rest headers)
  (list status (list* :content-type "application/json" :cache-control "no-store" headers)
        (list (jzon:stringify object))))

(defun %persona-object (p)
  (let ((o (%object "id" (getf p :id) "name" (getf p :name)
                    "title" (or (getf p :title) 'null) "summary" (or (getf p :summary) 'null)
                    "accent" (getf p :accent) "version" (or (getf p :version) 'null))))
    (if (getf p :icon)
        (setf (gethash "icon" o) (getf p :icon))
        (setf (gethash "initials" o) (getf p :initials)))
    o))

(defun %no-user ()
  (%json 403 (%object "error" "this request has no user")))

(defun %personas-response (a env)
  (let ((personas (%personas a env)))
    (%json 200 (%object "personas" (coerce (mapcar #'%persona-object personas) 'vector)
                        "default" (let ((d (%default a personas)))
                                    (if d (getf d :id) 'null))))))

(defun %check-requested-p (env)
  (let ((query (getf env :query-string)))
    (and query (member "check=1" (uiop:split-string query :separator "&") :test #'string=))))

(defun %status-response (a env key)
  (let ((state (%status a key (%check-requested-p env)))
        (models (%models a key (%personas a env))))
    (%json 200 (if (consp state)
                   (%object "state" "usage-limit" "resets_at" (- (second state) +unix-epoch+)
                            "models" models)
                   (%object "state" (string-downcase (symbol-name state)) "resets_at" 'null
                            "models" models)))))

(defun %not-found ()
  (%json 404 (%object "error" "not found")))

(defun %starts-with (prefix string)
  (and (>= (length string) (length prefix)) (string= prefix string :end2 (length prefix))))

(defun assistant-app (assistant)
  "A Clack app that answers ASSISTANT's routes, all under its prefix (see this file's header),
and 404 for any other path. PREFIX/personas and PREFIX/status answer GET only, and 405 to any
other method; a request for which :CONVERSATION-KEY gives no user gets 403."
  (let* ((a assistant)
         (prefix (%a-prefix a))
         (personas-path (format nil "~A/personas" prefix))
         (status-path (format nil "~A/status" prefix))
         (persona-root (format nil "~A/p/" prefix)))
    (lambda (env)
      (let ((path (or (getf env :path-info) "/"))
            (get-p (member (getf env :request-method) '(:get :head))))
        (cond
          ((or (string= path personas-path) (string= path status-path))
           ;; The user is asked for first, so a request with none, such as one another site's
           ;; page makes with an <img>, gets nothing and starts no backend check.
           (let ((key (and get-p (funcall (%a-conversation-key a) env))))
             (cond ((not get-p) (%json 405 (%object "error" "method not allowed") :allow "GET"))
                   ((null key) (%no-user))
                   ((string= path personas-path) (%personas-response a env))
                   (t (%status-response a env key)))))
          ((%starts-with persona-root path)
           (let* ((rest (subseq path (length persona-root)))
                  (id (subseq rest 0 (position #\/ rest))))
             ;; The id is checked before anything is looked up, so a path that is not an id
             ;; reaches no persona list and makes no app.
             (if (not (persona-id-p id))
                 (%not-found)
                 (let ((persona (find id (%personas a env)
                                      :key (lambda (p) (getf p :id)) :test #'string=)))
                   (if persona
                       (funcall (%persona-app a persona) env)
                       (%not-found))))))
          (t (%not-found)))))))

(defun wrap-assistant (assistant app)
  "A Clack app that sends requests under ASSISTANT's prefix to ASSISTANT-APP and the rest to
APP."
  (let ((assistant-app (assistant-app assistant))
        (prefix (%a-prefix assistant)))
    (lambda (env)
      (let ((path (or (getf env :path-info) "/")))
        (if (or (string= path prefix) (%starts-with (format nil "~A/" prefix) path))
            (funcall assistant-app env)
            (funcall app env))))))
