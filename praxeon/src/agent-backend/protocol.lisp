;;;; protocol.lisp --- the agent-backend protocol, its results and its conditions (#1534)

(cl:in-package #:praxeon/agent-backend)

(defclass agent-backend ()
  ((name :initarg :name :initform "backend" :reader backend-name)
   ;; What %KEPT-MODELS keeps (#1546).
   (models :initform nil :accessor %backend-models
           :documentation "NIL, or (LIST . INTERNAL-REAL-TIME when it was read).")
   (models-lock :initform (sb-thread:make-mutex :name "agent backend models")
                :reader %backend-models-lock))
  (:documentation "An agent whose loop runs in another process. See the package documentation."))

(defgeneric backend-vendor (backend)
  (:documentation "Whose account BACKEND runs on, such as :CLAUDE. PRAXEON/AGENT-BACKEND/CHOICE asks
for the user's consent before it moves from one vendor to another. The default is
the backend object itself, which is the same as no other backend's vendor, so moving to or from a
backend whose class does not say needs consent. Its name would not do: two classes can share one,
and it is \"backend\" when none is given.")
  (:method ((backend agent-backend)) backend))

(defgeneric backend-billed-p (backend)
  (:documentation "Whether BACKEND's use is billed per token. PRAXEON/AGENT-BACKEND/CHOICE asks for
the user's consent before it falls back to such a backend. A backend class that does not say is
taken to be billed, so falling back to it needs consent.")
  (:method ((backend agent-backend)) t))

(defstruct (status (:constructor make-status (state &key version note)))
  "What BACKEND-STATUS found. STATE is :NOT-INSTALLED, :LOGGED-OUT (installed, with no
credentials for the way the backend is set to run), :READY, :OFFLINE (PRAXEON_OFFLINE is on, and
the backend was not asked, see BACKEND-WORKS-OFFLINE-P) or :UNKNOWN. VERSION is the
backend's own version string, or NIL. NOTE is a sentence for the app's settings page, or NIL;
it never holds an account's name, address or organisation."
  (state :unknown :type (member :not-installed :logged-out :ready :offline :unknown))
  (version nil)
  (note nil))

(defstruct (turn-result (:constructor make-turn-result))
  "What SEND-TURN returns for a turn that finished. TEXT is the final answer. STRUCTURED is the
record a session opened with a JSON schema returns, as parsed JSON, or NIL. SESSION-ID is the
backend's id for the conversation, for resuming it later. INPUT, OUTPUT, CACHE-READ and
CACHE-WRITE are the turn's own token counts, as the backend reports them, or NIL. COST is what
the backend reports the turn cost in US dollars at list price, or NIL; on a subscription the
user is not billed this amount. STEPS is how many model calls the turn made."
  (text "" :type string)
  (structured nil)
  (session-id nil)
  (input nil) (output nil) (cache-read nil) (cache-write nil)
  (cost nil)
  (steps nil))

(defparameter *status-seconds* 5
  "How long BACKEND-STATUS waits for each program it runs, such as `claude --version', before it
ends the program and reports :UNKNOWN. Those programs normally answer at once (#1546).")

;;; --- offline mode (#1459) ---------------------------------------------------------------
;;;
;;; An agent backend runs a program praxeon did not write, and praxeon cannot see or limit where
;;; that program connects. A vendor's CLI sends every turn to its vendor, and may contact it from a
;;; status command too. So while PRAXEON_OFFLINE is on, praxeon starts none of them: the :AROUND
;;; methods below stand in front of every backend's own methods, and also cover a backend an app
;;; wrote. PRAXEON_OFFLINE_HOSTS makes no exception, because it lists hosts praxeon may send to.

(defgeneric backend-works-offline-p (backend)
  (:documentation "True when BACKEND may be used while PRAXEON_OFFLINE is on, because its turns and
its status check send only to hosts CHECK-OFFLINE-URL allows. NIL by default, so a backend that
says nothing is refused. The Claude Code and Codex backends answer NIL, and the local model's
(praxeon/agent-backend/local) answers true, because it refuses an address off this machine.")
  (:method ((backend t)) nil))

(defgeneric session-backend (session)
  (:documentation "The backend that opened SESSION, or NIL when the session does not say. While
PRAXEON_OFFLINE is on, SEND-TURN refuses a session whose backend is not known.")
  (:method ((session t)) nil))

(defparameter +offline-note+
  "Offline mode is on (PRAXEON_OFFLINE), and praxeon cannot limit where this backend's program connects, so it is not started."
  "What a status and a refusal say while PRAXEON_OFFLINE is on.")

(defun %refused-offline-p (backend)
  (and (llm:offline-p) (not (backend-works-offline-p backend))))

(defun %refuse-offline (backend)
  "Emit :BACKEND-STATE and signal BACKEND-OFFLINE-REFUSED for BACKEND, which may be NIL."
  (let ((name (and backend (backend-name backend))))
    (evt:emit :backend-state :backend name :state :offline)
    (error 'backend-offline-refused :backend name :detail +offline-note+)))

(defgeneric backend-status (backend)
  (:documentation "Whether BACKEND can run a turn now, as a STATUS. It runs no turn and spends
nothing, opens no window and reads no credential file. A program it runs that has not answered
within *STATUS-SECONDS* is ended, and the state is :UNKNOWN.

While PRAXEON_OFFLINE is on, a backend that does not work offline (BACKEND-WORKS-OFFLINE-P) is not
asked: the state is :OFFLINE, and no program is run."))

(defmethod backend-status :around (backend)
  (if (%refused-offline-p backend)
      (make-status :offline :note +offline-note+)
      (call-next-method)))

;;; --- the models a backend offers (#1546) ------------------------------------------------

(defparameter *model-list-seconds* 300
  "How long a vendor backend keeps the answer of LIST-MODELS before it starts the vendor's program
to ask again.")

(defmethod list-models ((backend agent-backend) &key refresh)
  "A backend class that does not say what it offers."
  (declare (ignore refresh))
  :unknown)

(defmethod list-models :around ((backend agent-backend) &key refresh)
  (declare (ignore refresh))
  (when (%refused-offline-p backend) (%refuse-offline backend))
  (call-next-method))

(defun %kept-models (backend refresh ask)
  "The list ASK, a function of no arguments, returned for BACKEND within the last
*MODEL-LIST-SECONDS*, or a new one from ASK, which REFRESH true asks for in any case. A second
caller waits for the first one's answer, so one program is started for both. :UNKNOWN is not kept,
and neither is a failure."
  (sb-thread:with-mutex ((%backend-models-lock backend))
    (let ((kept (%backend-models backend)))
      (if (and kept (not refresh)
               (< (- (get-internal-real-time) (cdr kept))
                  (* *model-list-seconds* internal-time-units-per-second)))
          (car kept)
          (let ((models (funcall ask)))
            (setf (%backend-models backend)
                  (and (listp models) (cons models (get-internal-real-time))))
            models)))))

(defgeneric open-session (backend &key directory system-prompt append-system-prompt mcp-servers
                                       allowed-tools model json-schema resume max-turns)
  (:documentation "Start a session with BACKEND and return it.

DIRECTORY is the working directory the agent runs in; the backend makes a fresh one when it is
NIL. SYSTEM-PROMPT replaces the backend's own system prompt; APPEND-SYSTEM-PROMPT adds to it;
give at most one. MCP-SERVERS is a list of plists, each (:NAME name :COMMAND (program arg ...)
[:ENVIRONMENT ((name . value) ...)]), the MCP servers the agent may use. ALLOWED-TOOLS is the
list of tool names the agent may call without asking, and the agent may call no other. An MCP
server's tool is named mcp__SERVER__TOOL, which every backend accepts.
MODEL is the backend's model name, such as the id of one LIST-MODELS gives.
JSON-SCHEMA is a JSON schema, as a hash table, for a
record each turn returns in TURN-RESULT-STRUCTURED. RESUME is a SESSION-ID from an earlier
session to continue. MAX-TURNS bounds the model calls in one turn.

A backend that cannot honour an option it was given signals BACKEND-OPTION-UNSUPPORTED rather
than dropping it.

While PRAXEON_OFFLINE is on, a backend that does not work offline (BACKEND-WORKS-OFFLINE-P) signals
BACKEND-OFFLINE-REFUSED, before any process starts."))

;; &REST and not &KEY &ALLOW-OTHER-KEYS, which would turn off the check for a misspelled option.
(defmethod open-session :around (backend &rest options)
  (declare (ignore options))
  (when (%refused-offline-p backend) (%refuse-offline backend))
  (call-next-method))

(defgeneric send-turn (session text)
  (:documentation "Send TEXT, the user's message, to SESSION, run the turn, and return a
TURN-RESULT. The turn's progress is emitted as PRAXEON/EVENT events while it runs. A failure is
signalled as a BACKEND-ERROR.

When PRAXEON_OFFLINE was turned on after SESSION was opened, and its backend does not work offline,
this sends nothing, closes SESSION, because its program could contact the vendor while it waits, and
signals BACKEND-OFFLINE-REFUSED.

When PRAXEON/ACTOR:*TURN-CANCEL* is bound to a handle, PRAXEON/ACTOR:CANCEL-TURN on it stops the turn
with CANCEL-SESSION-TURN, and this signals BACKEND-TURN-FAILED with reason :CANCELLED, also when the
backend finished the turn all the same (#1562). With a handle that is already cancelled, nothing is
sent."))

(defparameter *kill-seconds* 2
  "How long a CLI has to end a turn it is asked to interrupt before it is asked to exit, and then to
exit before it is killed (#1578, #1562).")

(defparameter *cancel-again-seconds* 0.5
  "How long after one CANCEL-SESSION-TURN returns, with the turn still running, the next is called.")

(defun %call-cancellable (session cancel function)
  "Call FUNCTION, which runs a turn on SESSION, so that cancelling CANCEL, a TURN-CANCEL, stops the
turn. Returns what FUNCTION returns, or signals BACKEND-TURN-FAILED with reason :CANCELLED."
  (let ((lock (sb-thread:make-mutex :name "backend turn cancel"))
        (over (sb-thread:make-semaphore))
        (kill-seconds *kill-seconds*)
        (ended nil)
        (thread nil))       ; ENDED and THREAD are read and written with LOCK held
    (labels ((fail ()
               (error 'backend-turn-failed
                      :backend (let ((backend (session-backend session)))
                                 (and (typep backend 'agent-backend) (backend-name backend)))
                      :detail "the turn was cancelled" :reason :cancelled))
             (stopping-p () (sb-thread:with-mutex (lock) thread))
             (stop ()
               ;; Again until the turn is over, because a backend does nothing when the cancel comes
               ;; just before it has recorded the turn as running.
               (loop (ignore-errors (cancel-session-turn session))
                     (when (sb-thread:wait-on-semaphore over :timeout *cancel-again-seconds*)
                       (return))))
             (start-stopping ()
               (sb-thread:with-mutex (lock)
                 (unless ended
                   (setf thread
                         ;; THREAD-LIFETIME: independent. CANCEL-SESSION-TURN can take a few
                         ;; seconds, and the thread that cancels may be a web request's. It ends
                         ;; when the turn is over.
                         (sb-thread:make-thread
                          (lambda ()
                            (aion/dynamic:unblock-interrupts)
                            (let ((*kill-seconds* kill-seconds)) (stop)))
                          :name "praxeon-agent-backend turn cancel")))))
             (finish (hook)
               (actor:remove-on-cancel cancel hook)
               (let ((stopping (sb-thread:with-mutex (lock) (setf ended t) thread)))
                 (when stopping
                   (sb-thread:signal-semaphore over)
                   ;; So that a cancel still on its way does not reach SESSION's next turn. No
                   ;; longer than this, for a backend that does not return from it.
                   (sb-thread:join-thread stopping :default nil :timeout (* 4 kill-seconds))))))
      (when (actor:turn-cancelled-p cancel) (fail))
      (let ((hook (actor:on-cancel cancel #'start-stopping))
            (results '()))
        (unwind-protect
             ;; A program stopped before it was sent the message fails as :EXITED.
             (handler-bind ((backend-turn-failed
                              (lambda (c)
                                (when (and (stopping-p)
                                           (not (eq (backend-turn-failed-reason c) :cancelled)))
                                  (fail)))))
               (setf results (multiple-value-list (funcall function))))
          (finish hook))
        (when (stopping-p) (fail))
        (values-list results)))))

;; Any condition SEND-TURN signals already names its backend, so the events are emitted here,
;; once, for every backend.
(defmethod send-turn :around (session text)
  "Emit :BACKEND-STATE when the turn finds the user signed out (:LOGGED-OUT) or at a usage limit
(:USAGE-LIMIT, with RESETS-AT as a universal time or NIL), before the condition goes on to the
caller (#1546). First, refuse the turn while offline (#1459). Stop it when *TURN-CANCEL* is
cancelled (#1562)."
  (declare (ignore text))
  (let ((backend (session-backend session)))
    (when (%refused-offline-p backend)
      (ignore-errors (close-session session))
      (%refuse-offline backend)))
  (handler-bind ((backend-not-logged-in
                   (lambda (c)
                     (evt:emit :backend-state :backend (backend-error-backend c) :state :logged-out)))
                 (backend-usage-limit
                   (lambda (c)
                     (evt:emit :backend-state :backend (backend-error-backend c) :state :usage-limit
                                              :resets-at (backend-usage-limit-resets-at c)))))
    (if actor:*turn-cancel*
        (%call-cancellable session actor:*turn-cancel* (lambda () (call-next-method)))
        (call-next-method))))

(defgeneric cancel-session-turn (session)
  (:documentation "Stop SESSION's turn in progress, from another thread. The SEND-TURN that is
waiting signals BACKEND-TURN-FAILED with reason :CANCELLED. For a backend that cannot stop a
turn without ending its process, the session ends, and a new one can RESUME its SESSION-ID.

It may be called more than once for one turn, and SEND-TURN calls it when
PRAXEON/ACTOR:*TURN-CANCEL* is cancelled. It should return soon and not wait for the turn: praxeon/assistant:close-user-sessions calls it for
each of a user's running sessions in turn, so one that never returns keeps the others open."))

(defgeneric session-id (session)
  (:documentation "SESSION's id for its conversation, or NIL before the backend has given one."))

(defgeneric session-open-p (session)
  (:documentation "True when SESSION can take another turn. PRAXEON/ASSISTANT asks after a turn that
was cancelled, and keeps the session, with its conversation, when this is true (#1562). A backend
that does not say answers NIL, and its session is closed.")
  (:method ((session t)) nil))

(defgeneric close-session (session)
  (:documentation "End SESSION and release what it holds. Closing a closed session does
nothing. A backend may wait for a tool call in progress to end, as PRAXEON/AGENT-BACKEND/LOCAL does."))

;;; --- conditions -------------------------------------------------------------------------

(define-condition backend-error (cnd:praxeon-error)
  ((backend :initarg :backend :initform nil :reader backend-error-backend))
  (:documentation "Root of the agent-backend failures. BACKEND is the backend's name."))

(define-condition backend-not-installed (backend-error) ()
  (:documentation "The backend's program could not be started."))

(define-condition backend-not-logged-in (backend-error) ()
  (:documentation "The backend has no credentials for the way it is set to run, or they were
refused, such as an API key the vendor answered 401 for."))

(define-condition backend-offline-refused (backend-error) ()
  (:documentation "PRAXEON_OFFLINE is on, and the backend runs a program whose connections praxeon
cannot limit, such as a vendor's CLI, so no session was opened and no turn was sent (#1459). It says
nothing about whether the user is signed in. Use a model on this machine, or turn offline mode off."))

(define-condition backend-usage-limit (backend-error)
  ((resets-at :initarg :resets-at :initform nil :reader backend-usage-limit-resets-at)
   (window :initarg :window :initform nil :reader backend-usage-limit-window))
  (:documentation "The vendor refused the turn because a usage limit was reached. RESETS-AT is
the universal time the limit resets, when the backend reported one, and WINDOW the limit's
name as the vendor gives it, such as \"five_hour\", or NIL."))

(define-condition backend-auth-mismatch (backend-error)
  ((expected :initarg :expected :reader backend-auth-mismatch-expected)
   (actual :initarg :actual :reader backend-auth-mismatch-actual))
  (:documentation "The backend was about to use credentials other than the ones the app chose,
such as the user's subscription when the app supplied an API key. The session is ended.
EXPECTED is what the app chose, ACTUAL what the backend reported, as it reported it."))

(define-condition backend-option-unsupported (backend-error)
  ((option :initarg :option :reader backend-option-unsupported-option))
  (:documentation "OPEN-SESSION was given an option this backend cannot honour."))

(define-condition backend-mcp-servers-not-started (backend-error)
  ((servers :initarg :servers :reader backend-mcp-servers-not-started-servers))
  (:documentation "MCP servers the app gave OPEN-SESSION in MCP-SERVERS did not start, so the agent
could not have called their tools. SERVERS is the list of their names. The session is ended before
any turn. A backend that learns this only once a turn runs does not signal it."))

(define-condition backend-turn-failed (backend-error)
  ((reason :initarg :reason :reader backend-turn-failed-reason))
  (:documentation "The turn ended without an answer. REASON is :MAX-TURNS, :API-ERROR,
:MODEL-REFUSED (the vendor does not have the session's model, or the user may not use it),
:CANCELLED, :EXITED (the backend's process ended), :TOO-LONG (the conversation does not fit the model's
context, which PRAXEON/AGENT-BACKEND/LOCAL reports) or :ERROR."))

(define-condition no-backend-ready (backend-error)
  ((statuses :initarg :statuses :reader no-backend-ready-statuses))
  (:documentation "FIRST-READY-BACKEND found no backend ready. STATUSES pairs each backend's
name with its STATUS, in the order the app gave."))

(defun %none-ready-detail ()
  "The DETAIL of NO-BACKEND-READY, which says so when offline mode is why."
  (format nil "no agent backend is ready~:[~;: offline mode is on (PRAXEON_OFFLINE), so no vendor's CLI is started, on a subscription or an API key~]"
          (llm:offline-p)))

(defun first-ready-backend (backends)
  "The first of BACKENDS, in the app's order, whose status is :READY, and that status. Signals
NO-BACKEND-READY when there is none. Praxeon does not reorder BACKENDS: moving from a
subscription to an API key changes who pays, so the order is the app's and the user's. It asks for
no consent either; PRAXEON/AGENT-BACKEND/CHOICE:CHOOSE-BACKEND does."
  (let ((statuses '()))
    (dolist (backend backends)
      (let ((status (backend-status backend)))
        (when (eq (status-state status) :ready)
          (return-from first-ready-backend (values backend status)))
        (push (cons (backend-name backend) status) statuses)))
    (error 'no-backend-ready :statuses (nreverse statuses)
                             :detail (%none-ready-detail))))
