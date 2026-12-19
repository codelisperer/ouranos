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
;;;; can start a process, so each backend is checked at most once in *CHECK-SECONDS*; a request
;;;; inside that time gets the state the last check found.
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
           #:backend-error-state #:persona-id-p #:*check-seconds*))

(in-package #:praxeon/assistant)

(defparameter *check-seconds* 30
  "The least time, in seconds, between two calls of BACKEND-STATUS for one backend. A status
request with ?check=1 inside that time gets the state the last call found.")

(defparameter +web-option-keys+
  '(:transport :gate :dictionary :conversation-idle-seconds)
  "The options of `praxeon/web:make-app' an app may pass through :WEB-OPTIONS. The rest are the
assistant's to set: the prefix, the surface, the conversation key, the agent and the name.")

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
  responder stream-text web-options
  (clock #'get-universal-time)
  (apps (make-hash-table :test 'equal))                  ; persona id -> praxeon/web app
  (agents (make-hash-table :test 'eq :weakness :key))    ; agent -> its user key
  (states (make-hash-table :test 'equal))                ; user key -> a recorded state
  (checks (make-hash-table :test 'eq))                   ; backend -> (checked-at . state)
  (lock (sb-thread:make-mutex :name "praxeon-assistant")))

(defmethod print-object ((a assistant) stream)
  (print-unreadable-object (a stream :type t)
    (format stream "at ~A" (%a-prefix a))))

(defun make-assistant (&key (prefix "/assistant") personas agent-for conversation-key
                            default-persona backend (classify-error #'backend-error-state)
                            responder (stream-text :auto) web-options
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
order; the status route's ?check=1 asks it for its state. CLASSIFY-ERROR is a function of a
condition that ended a turn, returning :LOGGED-OUT, :NOT-INSTALLED, (:USAGE-LIMIT RESET) with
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
    (unless (%function-p classify-error)
      (error "praxeon/assistant: :CLASSIFY-ERROR must be a function of a condition, not ~S." classify-error))
    (unless (and (listp web-options) (evenp (length web-options))
                 (loop for k in web-options by #'cddr always (member k +web-option-keys+)))
      (error "praxeon/assistant: :WEB-OPTIONS must be a plist with keys from ~S, not ~S."
             +web-option-keys+ web-options))
    (%make-assistant :prefix prefix :personas personas :agent-for agent-for
                     :conversation-key conversation-key :default-persona default-persona
                     :backends backends :classify-error classify-error :responder responder
                     :stream-text stream-text :web-options web-options :clock clock)))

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
anything else, including a usage limit with no reset time, which no later request could end."
  (typecase condition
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

(defun %record (a agent condition)
  "Record for AGENT's user what :CLASSIFY-ERROR says CONDITION means, if anything."
  (let ((state (ignore-errors (funcall (%a-classify-error a) condition))))
    (when (%state-p state)
      (sb-thread:with-mutex ((%a-lock a))
        (multiple-value-bind (key found) (gethash agent (%a-agents a))
          (when found
            (setf (gethash key (%a-states a)) state)))))))

(defun %recorded (a key)
  "The state recorded for KEY, with a usage limit whose reset time has passed forgotten."
  (sb-thread:with-mutex ((%a-lock a))
    (let ((state (gethash key (%a-states a))))
      (if (and (consp state) (<= (second state) (funcall (%a-clock a))))
          (progn (remhash key (%a-states a)) nil)
          state))))

(defun %backend-check (a backend)
  "BACKEND's state, :READY, :NOT-INSTALLED, :LOGGED-OUT or :UNKNOWN, from BACKEND-STATUS at most
once in *CHECK-SECONDS*; inside that time, the state the last call found. A call that signals is
:UNKNOWN. Only the state is kept, never the status's note or version."
  (let ((now (funcall (%a-clock a))))
    (sb-thread:with-mutex ((%a-lock a))
      (let ((last (gethash backend (%a-checks a))))
        (when (and last (< (- now (car last)) *check-seconds*))
          (return-from %backend-check (cdr last)))
        ;; Recorded before the call, so a second request while this one runs does not start
        ;; another check.
        (setf (gethash backend (%a-checks a)) (cons now (if last (cdr last) :unknown)))))
    (let ((state (handler-case (ab:status-state (ab:backend-status backend))
                   (error () :unknown))))
      (sb-thread:with-mutex ((%a-lock a))
        (setf (gethash backend (%a-checks a)) (cons now state)))
      state)))

(defun %checked (a)
  "The backends' state, in the app's order: :READY when any is ready, otherwise the first's;
NIL when there is no backend."
  (let ((states (mapcar (lambda (b) (%backend-check a b)) (%a-backends a))))
    (cond ((null states) nil)
          ((member :ready states) :ready)
          (t (first states)))))

(defun %status (a key check)
  "What the status route answers for KEY: :NOT-INSTALLED, :LOGGED-OUT, (:USAGE-LIMIT RESET),
:UNKNOWN or :READY. With CHECK the backends are asked (%BACKEND-CHECK); when they say :READY, a
recorded signed-out or not-installed state is forgotten, because the user has fixed it."
  (let ((recorded (and key (%recorded a key)))
        (checked (and check (%checked a))))
    (when (and (eq checked :ready) (member recorded '(:logged-out :not-installed)))
      (clear-backend-state a key)
      (setf recorded nil))
    (cond ((member checked '(:not-installed :logged-out)) checked)
          (recorded recorded)
          ((eq checked :unknown) :unknown)
          (t :ready))))

;;; --- the personas' apps ----------------------------------------------------------------

(defun %responder (a)
  "The responder every persona's app runs turns with: the app's, or the agent loop, with each
condition that ends a turn offered to %RECORD first."
  (let ((inner (%a-responder a)))
    (lambda (agent message locale)
      (handler-bind ((error (lambda (c) (%record a agent c))))
        (if inner
            (funcall inner agent message locale)
            (actor:run-turn agent message))))))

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

(defun %personas-response (a env)
  (let ((personas (%personas a env)))
    (%json 200 (%object "personas" (coerce (mapcar #'%persona-object personas) 'vector)
                        "default" (let ((d (%default a personas)))
                                    (if d (getf d :id) 'null))))))

(defun %check-requested-p (env)
  (let ((query (getf env :query-string)))
    (and query (member "check=1" (uiop:split-string query :separator "&") :test #'string=))))

(defun %status-response (a env)
  (let* ((key (funcall (%a-conversation-key a) env))
         (state (%status a key (%check-requested-p env))))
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
other method."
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
           (cond ((not get-p) (%json 405 (%object "error" "method not allowed") :allow "GET"))
                 ((string= path personas-path) (%personas-response a env))
                 (t (%status-response a env))))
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
