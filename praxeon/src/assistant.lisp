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
;;;;   GET  PREFIX/status     {"state": STATE, "resets_at": SECONDS or null}: STATE is "ready",
;;;;                          "not-installed", "logged-out", "usage-limit" or "unknown", and
;;;;                          RESETS_AT, for "usage-limit", the Unix time the limit resets.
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
;;;; THE BACKEND'S STATE. The status route answers in fixed words only: never a command's output,
;;;; a version, an account name or an address. It reports what was recorded for this user, from
;;;; the conditions that ended their turns (:CLASSIFY-ERROR, by default BACKEND-ERROR-STATE), and
;;;; with ?check=1 the state `praxeon/agent-backend:backend-status' gives for :BACKEND. A check
;;;; can start a process, so each backend is checked at most once in *CHECK-SECONDS* and never
;;;; while a check of it is still running; a request inside that time gets the state the last
;;;; check found. A request waits for a check at most *CHECK-DEADLINE-SECONDS* and then answers
;;;; "unknown". A request with no user (:CONVERSATION-KEY returns NIL) gets 403 from the personas
;;;; and status routes, and starts no check. A signed-out or not-installed state is forgotten
;;;; after the conversations' idle time, and a usage limit at its reset time.
;;;;
;;;; WHO RUNS A TURN (#1546). With :BACKEND and no :RESPONDER, each user's conversation with a
;;;; persona runs its turns on its own `praxeon/agent-backend' session, such as the Claude Code CLI
;;;; on the user's own subscription. The session opens at the conversation's first turn, on the
;;;; first backend in the app's order that is ready, with the persona agent's system prompt, and
;;;; the text the CLI writes is shown as it comes. A session that has had no turn for the
;;;; conversations' idle time is closed; the next turn opens a new one that resumes the same
;;;; conversation. :TURNS :AGENT runs turns in praxeon's own agent loop instead, and a
;;;; :RESPONDER, when given, runs them itself. CLOSE-BACKEND-SESSIONS ends every open session.
;;;;
;;;; STOP. POST PREFIX/p/ID/api/cancel stops a turn that praxeon's own agent loop runs. It does
;;;; not yet interrupt a turn run by an agent-backend session, such as the Claude Code CLI's
;;;; (#1562): the turn is shown as stopped, and the backend runs it to its end.

(cl:defpackage #:praxeon/assistant
  (:use #:cl)
  (:local-nicknames (#:web #:praxeon/web)
                    (#:actor #:praxeon/actor)
                    (#:ab #:praxeon/agent-backend)
                    (#:jzon #:com.inuoe.jzon))
  (:documentation
   "An assistant with personas, each its own praxeon/web conversation, served as a JSON API
    under one prefix for an app's own chat panel (#1544).")
  (:export #:make-assistant #:assistant-app #:wrap-assistant #:clear-backend-state
           #:backend-error-state #:persona-id-p #:*check-seconds* #:*check-deadline-seconds*
           #:close-backend-sessions))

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
  responder stream-text web-options turns session-options
  (clock #'get-universal-time)
  (sessions (make-hash-table :test 'eq))                 ; agent -> its %SESSION
  (apps (make-hash-table :test 'equal))                  ; persona id -> praxeon/web app
  (agents (make-hash-table :test 'eq :weakness :key))    ; agent -> its user key
  (states (make-hash-table :test 'equal))                ; user key -> (state . recorded-at)
  (checks (make-hash-table :test 'eq))                   ; backend -> its %CHECK
  (lock (sb-thread:make-mutex :name "praxeon-assistant")))

(defmethod print-object ((a assistant) stream)
  (print-unreadable-object (a stream :type t)
    (format stream "at ~A" (%a-prefix a))))

(defun make-assistant (&key (prefix "/assistant") personas agent-for conversation-key
                            default-persona backend (classify-error #'backend-error-state)
                            responder (stream-text :auto) web-options (turns :auto)
                            session-options (clock #'get-universal-time))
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
order; the status route's ?check=1 asks it for its state. TURNS says who runs each turn:
:BACKEND, a session of the first ready backend, one session per user's conversation with a
persona; :AGENT, praxeon's own agent loop on the agent AGENT-FOR returns; :AUTO, the default,
:BACKEND when BACKEND is given and RESPONDER is not, and :AGENT otherwise. SESSION-OPTIONS is a
plist passed to each `praxeon/agent-backend:open-session', with keys from
+SESSION-OPTION-KEYS+, such as (:MODEL \"sonnet\"); the system prompt is the agent's.

CLASSIFY-ERROR is a function of a condition that ended a turn, returning :LOGGED-OUT, :NOT-INSTALLED, (:USAGE-LIMIT RESET) with
RESET a universal time, or NIL for any other error; the default, BACKEND-ERROR-STATE, reads the
agent-backend conditions. RESPONDER, if given, runs each turn, as `make-app' takes it, and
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
  (let ((backends (if (listp backend) backend (list backend))))
    (unless (every (lambda (b) (typep b 'ab:agent-backend)) backends)
      (error "praxeon/assistant: :BACKEND must be a praxeon/agent-backend:agent-backend or a list of them, not ~S." backend))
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
    (unless (%function-p classify-error)
      (error "praxeon/assistant: :CLASSIFY-ERROR must be a function of a condition, not ~S." classify-error))
    (unless (and (listp web-options) (evenp (length web-options))
                 (loop for k in web-options by #'cddr always (member k +web-option-keys+)))
      (error "praxeon/assistant: :WEB-OPTIONS must be a plist with keys from ~S, not ~S."
             +web-option-keys+ web-options))
    (%make-assistant :prefix prefix :personas personas :agent-for agent-for
                     :conversation-key conversation-key :default-persona default-persona
                     :backends backends :classify-error classify-error :responder responder
                     :stream-text stream-text :web-options web-options :clock clock
                     :turns turns :session-options session-options)))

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
For `no-backend-ready', what the first backend's status says: :LOGGED-OUT or :NOT-INSTALLED."
  (typecase condition
    (ab:no-backend-ready
     (let ((first (cdr (first (ab:no-backend-ready-statuses condition)))))
       (and first (find (ab:status-state first) '(:logged-out :not-installed)))))
    (ab:backend-not-logged-in :logged-out)
    (ab:backend-not-installed :not-installed)
    (ab:backend-usage-limit (let ((reset (ab:backend-usage-limit-resets-at condition)))
                              (and (integerp reset) (list :usage-limit reset))))
    (t nil)))

(defun clear-backend-state (assistant key)
  "Forget the state recorded for the user with KEY, for example after the app has seen that user
sign in again."
  (sb-thread:with-mutex ((%a-lock assistant))
    (remhash key (%a-states assistant))))

(defun %state-p (state)
  (or (member state '(:logged-out :not-installed))
      (and (consp state) (eq (first state) :usage-limit) (integerp (second state)))))

(defun %idle-seconds (a)
  (getf (%a-web-options a) :conversation-idle-seconds 1800))

(defun %expired-p (a entry now)
  "True when ENTRY, a recorded (STATE . RECORDED-AT), no longer holds at NOW: a usage limit whose
reset time has passed, or a signed-out or not-installed state recorded more than the
conversations' idle time ago."
  (destructuring-bind (state . at) entry
    (if (consp state)
        (<= (second state) now)
        (> (- now at) (%idle-seconds a)))))

(defun %record (a agent condition)
  "Record for AGENT's user, with the time, what :CLASSIFY-ERROR says CONDITION means, if anything.
Expired states of every user are removed at the same time, so the table holds only users whose
turns failed recently."
  (let ((state (ignore-errors (funcall (%a-classify-error a) condition))))
    (when (%state-p state)
      (let ((now (funcall (%a-clock a))))
        (sb-thread:with-mutex ((%a-lock a))
          (multiple-value-bind (key found) (gethash agent (%a-agents a))
            (when found
              (let ((states (%a-states a)) (old '()))
                (maphash (lambda (k entry) (when (%expired-p a entry now) (push k old))) states)
                (dolist (k old) (remhash k states))
                (setf (gethash key states) (cons state now))))))))))

;;; A backend's last check: when it started, what it found, and the thread of a check still
;;; running, or NIL.
(defstruct (%check (:constructor %make-check ()))
  (at nil) (state :unknown) (thread nil))

(defun %backend-check (a backend)
  "BACKEND's state, :READY, :NOT-INSTALLED, :LOGGED-OUT or :UNKNOWN, and as a second value the
time the check that found it started, or NIL when no check has finished. BACKEND-STATUS is called
at most once in *CHECK-SECONDS*, and never while a call for BACKEND is still running; otherwise
this is the last check's state. A clock that has gone back since the last check does not delay
the next. A call runs in its own thread, and a request waits for it at most
*CHECK-DEADLINE-SECONDS*, then answers :UNKNOWN. A call that signals finds :UNKNOWN. Only the
state is kept, never the status's note or version."
  (let ((now (funcall (%a-clock a)))
        (thread nil))
    (sb-thread:with-mutex ((%a-lock a))
      (let ((c (or (gethash backend (%a-checks a))
                   (setf (gethash backend (%a-checks a)) (%make-check)))))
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
              (%check-thread c) thread)))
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

(defun %status (a key check)
  "What the status route answers for KEY: :NOT-INSTALLED, :LOGGED-OUT, (:USAGE-LIMIT RESET),
:UNKNOWN or :READY. With CHECK the backends are asked (%BACKEND-CHECK). A recorded signed-out or
not-installed state is forgotten when a check that started after it was recorded found a backend
ready, because the user has fixed it; a check from before the record says nothing about it. The
comparison and the removal are made under one hold of the lock."
  (multiple-value-bind (checked ready-at) (and check (%checked a))
    (let ((recorded
            (let ((now (funcall (%a-clock a))))
              (sb-thread:with-mutex ((%a-lock a))
                (let ((entry (gethash key (%a-states a))))
                  (cond ((null entry) nil)
                        ((%expired-p a entry now)
                         (remhash key (%a-states a))
                         nil)
                        ((and (eq checked :ready) ready-at
                              (member (car entry) '(:logged-out :not-installed))
                              (> ready-at (cdr entry)))
                         (remhash key (%a-states a))
                         nil)
                        (t (car entry))))))))
      (cond ((member checked '(:not-installed :logged-out)) checked)
            (recorded recorded)
            ((eq checked :unknown) :unknown)
            (t :ready)))))

;;; --- the personas' apps ----------------------------------------------------------------

(defun %responder (a)
  "The responder every persona's app runs turns with: the app's, or the agent loop, with each
condition that ends a turn offered to %RECORD first."
  (let ((inner (%a-responder a)))
    (lambda (agent message locale)
      (handler-bind ((error (lambda (c) (%record a agent c))))
        (cond (inner (funcall inner agent message locale))
              ((eq (%a-turns a) :backend) (%backend-turn a agent message))
              (t (actor:run-turn agent message)))))))

;;; --- turns on an agent backend (#1546) ---------------------------------------------------

;;; One user's conversation with one persona: its open session, or NIL, the backend and the
;;; backend's id of the conversation, for resuming it in a new session, when the last turn ended,
;;; and whether a turn is running now.
(defstruct (%session (:constructor %make-session ()))
  (session nil) (backend nil) (id nil) (used-at 0) (busy nil))

(defun %idle-sessions (a now)
  "Remove from A's table, and return, the open sessions that are not running a turn and have had
none for the conversations' idle time. Caller holds A's lock."
  (let ((old '()))
    (maphash (lambda (agent s)
               (when (and (not (%session-busy s))
                          (>= (- now (%session-used-at s)) (%idle-seconds a)))
                 (push agent old)))
             (%a-sessions a))
    (loop for agent in old
          for s = (gethash agent (%a-sessions a))
          do (remhash agent (%a-sessions a))
          when (%session-session s) collect (%session-session s))))

(defun %open-session (a agent s)
  "Open a session for AGENT on the first ready backend, resuming S's conversation when it was on
the same backend."
  (let* ((backend (ab:first-ready-backend (%a-backends a)))
         (prompt (actor:agent-system-prompt agent))
         (resume (and (eq backend (%session-backend s)) (%session-id s))))
    (prog1 (apply #'ab:open-session backend
                  (append (and (plusp (length prompt)) (list :system-prompt prompt))
                          (and resume (list :resume resume))
                          (%a-session-options a)))
      (setf (%session-backend s) backend))))

(defun %backend-turn (a agent message)
  "Run one turn of AGENT's conversation on its backend session, opening the session first if it
has none, and return the reply. When the turn fails the session is closed, and the next turn
opens a new one that resumes the conversation."
  (let ((now (funcall (%a-clock a))) s idle)
    (sb-thread:with-mutex ((%a-lock a))
      (setf idle (%idle-sessions a now)
            s (or (gethash agent (%a-sessions a))
                  (setf (gethash agent (%a-sessions a)) (%make-session)))
            (%session-busy s) t))
    (dolist (old idle) (ignore-errors (ab:close-session old)))
    (unwind-protect
         (let ((session (or (%session-session s)
                            (setf (%session-session s) (%open-session a agent s)))))
           (handler-bind ((error (lambda (c)
                                   (declare (ignore c))
                                   (setf (%session-id s) (or (ignore-errors (ab:session-id session))
                                                             (%session-id s))
                                         (%session-session s) nil)
                                   (ignore-errors (ab:close-session session)))))
             (let ((result (ab:send-turn session message)))
               (setf (%session-id s) (or (ab:turn-result-session-id result) (%session-id s)))
               (ab:turn-result-text result))))
      (sb-thread:with-mutex ((%a-lock a))
        (setf (%session-busy s) nil
              (%session-used-at s) (funcall (%a-clock a)))))))

(defun close-backend-sessions (assistant)
  "End every agent-backend session ASSISTANT holds open, such as when the app stops. A later turn
opens a new session that resumes its conversation."
  (let ((open '()))
    (sb-thread:with-mutex ((%a-lock assistant))
      (maphash (lambda (agent s)
                 (declare (ignore agent))
                 (when (%session-session s)
                   (push (%session-session s) open)
                   (setf (%session-session s) nil)))
               (%a-sessions assistant)))
    (dolist (session open) (ignore-errors (ab:close-session session)))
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
                                         (setf (gethash agent (%a-agents a)) key))
                                       agent))
                       :responder (%responder a)
                       ;; The default runs the agent loop and returns its reply unchanged, so the
                       ;; text the model writes may be shown as it comes, as make-app's default
                       ;; responder's is.
                       :stream-text (if (eq (%a-stream-text a) :auto)
                                        (null (%a-responder a))
                                        (%a-stream-text a))
                       :clock (%a-clock a)
                       (%a-web-options a)))))))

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
  (let ((state (%status a key (%check-requested-p env))))
    (%json 200 (if (consp state)
                   (%object "state" "usage-limit" "resets_at" (- (second state) +unix-epoch+))
                   (%object "state" (string-downcase (symbol-name state)) "resets_at" 'null)))))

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
