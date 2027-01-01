;;;; approvals.lisp --- asking the user in the chat before a tool runs (#1618)
;;;;
;;;; A conversation of `praxeon/web' has a DESK while the app asks for approvals. A turn on the
;;;; conversation runs with the desk's POLICY as its :ON-HOLD function (#531), so the model's call
;;;; of a means registered with :CONFIRM waits on the turn's thread while the user is asked. The
;;;; request handler that receives the answer calls ANSWER from another thread.
;;;;
;;;; THE RULE. A call runs only after a recorded yes, from the user or from the app's own standing
;;;; answer. No answer in time, Stop, the end of the turn, and an error in one of the app's
;;;; functions are all a no. The answer is recorded once, under the desk's lock, so when an answer
;;;; and a Stop arrive together exactly one of them counts.
;;;;
;;;; THE CALL THAT RUNS IS THE ONE THAT WAS SHOWN. The arguments are written as JSON before
;;;; anything else happens. The card, and the app's functions, get copies made from that text, and
;;;; the call is refused if its arguments no longer give the same text when the answer arrives.

(defpackage #:praxeon/approvals
  (:use #:cl)
  (:local-nicknames (#:jzon #:com.inuoe.jzon) (#:log #:aion/log))
  (:export #:make-desk #:desk #:policy #:begin-turn #:stop-turn #:end-turn #:answer
           #:closer #:*close-turn* #:*asker* #:make-asker
           #:visible-text #:*default-approval-seconds*))

(in-package #:praxeon/approvals)

(defparameter *default-approval-seconds* 120
  "How long a card waits for the user's answer when the app does not say.")

(defvar *close-turn* nil
  "While a turn runs with a desk, a function of no arguments that declines what that turn is asking
and whatever it asks later, or NIL. `praxeon/web' binds it on the turn's thread, and code that ends a
user's sessions keeps it to call from another thread (`praxeon/assistant:close-user-sessions').")

(defvar *asker* nil
  "While a policy decides a call that another process asks about, an ASKER; NIL otherwise.")

(defstruct asker
  "The process that waits for a decision. GONE-P, a function of no arguments, returns true once it no
longer waits. SECONDS-LEFT is how long its turn may still run, or NIL for no limit."
  (gone-p (constantly nil) :read-only t)
  (seconds-left nil :read-only t))

(defparameter *asker-look-seconds* 0.5 "How often a waiting card looks at whether its asker is gone.")

(defparameter +default-choices+ '((:id "allow" :allow t) (:id "decline" :allow nil))
  "The choices of a card for which the app gave none. They have no label, so the front end uses its
own words, in the user's language.")

(defparameter +not-answered+ "Not run: the user did not answer in time.")
(defparameter +stopped+ "Not run: the user stopped the turn.")
(defparameter +ended+ "Not run: the turn ended before the user answered.")
(defparameter +closed+ "Not run: the app ended the user's session.")
(defparameter +failed+ "Not run: the confirmation failed.")

(defstruct (approval (:constructor %make-approval (id turn choices)))
  "One question. RECORD is NIL until it is decided, and then (:ALLOWED :CHOICE :REASON)."
  id turn choices
  (record nil)
  (decided (sb-thread:make-semaphore :name "praxeon-approval") :read-only t))

(defstruct (desk (:constructor %make-desk (publish key ask on-approval seconds)))
  "The questions of one conversation. PUBLISH adds an item to its transcript, and KEY is its
user's key. TURN is the running turn, or NIL. STOPPED is why that turn may ask nothing more, or NIL:
:STOPPED when the user stopped it, :CLOSED when the app ended the user's session. LOCK guards TURN,
STOPPED, APPROVALS and every approval's RECORD."
  publish key ask on-approval seconds
  (lock (sb-thread:make-mutex :name "praxeon-approvals") :read-only t)
  (turn nil)
  (stopped nil)
  (approvals (make-hash-table :test 'equal) :read-only t))  ; id -> approval

(defun make-desk (&key publish key (ask t) on-approval (seconds *default-approval-seconds*))
  "A desk for one conversation. PUBLISH is called with each transcript item, a plist. KEY, ASK,
ON-APPROVAL and SECONDS are described at `praxeon/web:make-app', which takes them as
:CONVERSATION-KEY's value, :APPROVALS, :ON-APPROVAL and :APPROVAL-SECONDS."
  (%make-desk publish key ask on-approval seconds))

;;; --- what the user is shown -------------------------------------------------------------

(defun %hidden-p (char)
  "Whether CHAR shows as nothing, or can change how the text around it is shown: control and
format characters, the bidirectional ones among them, spaces other than the ordinary one, and
characters with no assigned meaning."
  (or (member (sb-unicode:general-category char) '(:cc :cf :cs :co :cn :zl :zp))
      (and (eq (sb-unicode:general-category char) :zs) (char/= char #\Space))
      (sb-unicode:default-ignorable-p char)
      (= (char-code char) #x2800)))             ; the blank Braille pattern

(defun visible-text (text)
  "TEXT with each character that is invisible, or that can reorder the text around it, written as
its JSON escape, such as \\u202e. Newlines are kept. A JSON text stays JSON with the same meaning,
because such a character can be only inside a string there. The model chose the arguments, so what
the user reads must not be able to differ from what will run."
  (with-output-to-string (out)
    (loop for char across text
          for code = (char-code char)
          do (cond ((or (char= char #\Newline) (not (%hidden-p char))) (write-char char out))
                   ((< code #x10000) (format out "\\u~(~4,'0x~)" code))
                   (t (let ((c (- code #x10000)))
                        (format out "\\u~(~4,'0x~)\\u~(~4,'0x~)"
                                (+ #xd800 (ash c -10)) (+ #xdc00 (logand c #x3ff)))))))))

(defun %object (plist)
  "PLIST with keyword keys as a hash table with lowercase string keys, for jzon."
  (let ((h (make-hash-table :test 'equal)))
    (loop for (k v) on plist by #'cddr do (setf (gethash (string-downcase k) h) v))
    h))

(defun %or-null (value) (if (null value) 'null value))

(defun %check-wording (wording)
  "WORDING, what the app's function returned for a card, or an error saying what is wrong."
  (flet ((text-p (x) (and (stringp x) (plusp (length x)))))
    (unless (and (listp wording) (evenp (length wording))
                 (loop for k in wording by #'cddr always (member k '(:title :text :choices))))
      (error "praxeon/approvals: the :APPROVALS function returned a ~S that is not NIL, :APPROVE, :DECLINE, (:DECLINE text) or a plist of :TITLE, :TEXT and :CHOICES." (type-of wording)))
    (let ((title (getf wording :title)) (text (getf wording :text))
          (choices (getf wording :choices)))
      (unless (and (or (null title) (text-p title)) (or (null text) (text-p text)))
        (error "praxeon/approvals: a card's :TITLE and :TEXT must each be a string that is not empty, or NIL."))
      (unless (and (listp choices)
                   (every (lambda (c) (and (consp c) (text-p (getf c :id)) (text-p (getf c :label))))
                          choices)
                   (= (length choices)
                      (length (remove-duplicates choices :key (lambda (c) (getf c :id))
                                                         :test #'equal))))
        (error "praxeon/approvals: a card's :CHOICES must be a list of plists, each with an :ID of its own and a :LABEL, both strings, and :ALLOW."))
      (when (and choices (every (lambda (c) (getf c :allow)) choices))
        (error "praxeon/approvals: a card's :CHOICES must have one that does not allow the call.")))
    wording))

(defun %card (approval call json wording seconds untrusted)
  "The transcript item that asks about CALL. JSON is the text of its arguments, and UNTRUSTED whether
content from outside the conversation has entered it: true, NIL, or :UNKNOWN. SECONDS is how long the
card waits, which is shorter when the asker's turn ends before that."
  (flet ((shown (text) (if text (visible-text text) 'null)))
    (let ((arguments (jzon:parse json)))
      (list :kind :approval :turn (approval-turn approval) :id (approval-id approval)
            :name (visible-text (getf call :name))
            :title (shown (getf wording :title)) :text (shown (getf wording :text))
            :arguments arguments
            :arguments_text (visible-text (jzon:stringify arguments :pretty t))
            ;; The app computed the estimate, but from arguments the model wrote.
            :estimate (if (getf call :estimate)
                          (%object (loop for (k v) on (getf call :estimate) by #'cddr
                                         collect k collect (if (stringp v) (visible-text v) v)))
                          'null)
            :untrusted (if (eq untrusted :unknown) "unknown" (and untrusted t))
            :choices (map 'vector
                          (lambda (c) (%object (list :id (getf c :id) :label (shown (getf c :label))
                                                     :allow (and (getf c :allow) t))))
                          (approval-choices approval))
            :expires_at (+ (- (get-universal-time) #.(encode-universal-time 0 0 0 1 1 1970 0))
                           (let ((left (and *asker* (asker-seconds-left *asker*))))
                             (if left (max 0 (min seconds (floor left))) seconds)))))))

;;; --- recording an answer ----------------------------------------------------------------

(defun %record (desk approval allowed choice reason)
  "Decide APPROVAL, with DESK's lock held. Returns true when this decided it, and NIL when it
was decided before, which changes nothing."
  (unless (approval-record approval)
    (setf (approval-record approval) (list :allowed (and allowed t) :choice choice :reason reason))
    (sb-thread:signal-semaphore (approval-decided approval))
    (funcall (desk-publish desk)
             (list :kind :approval-answered :turn (approval-turn approval) :id (approval-id approval)
                   :allowed (and allowed t) :choice (%or-null choice) :reason reason))
    t))

(defun answer (desk id choice)
  "Record the user's CHOICE, a choice's id, for the approval ID. Returns (values OUTCOME RECORD):
:RECORDED, or :ALREADY when it was decided before, with RECORD the plist (:ALLOWED :CHOICE
:REASON) that counts; :NOT-A-CHOICE, which leaves the question open; or :UNKNOWN."
  (sb-thread:with-mutex ((desk-lock desk))
    (let ((approval (and (stringp id) (gethash id (desk-approvals desk)))))
      (cond ((null approval) :unknown)
            ((approval-record approval) (values :already (approval-record approval)))
            (t (let ((c (and (stringp choice)
                             (find choice (approval-choices approval)
                                   :key (lambda (c) (getf c :id)) :test #'string=))))
                 (cond ((null c) :not-a-choice)
                       (t (%record desk approval (getf c :allow) choice :user)
                          (values :recorded (approval-record approval))))))))))

(defun %decline-open (desk reason)
  "Decline every open approval, with DESK's lock held."
  (loop for approval being the hash-values of (desk-approvals desk)
        do (%record desk approval nil nil reason)))

(defun begin-turn (desk turn)
  "TURN has started, so its calls may be asked about."
  (sb-thread:with-mutex ((desk-lock desk))
    (setf (desk-turn desk) turn (desk-stopped desk) nil)))

(defun %refuse-turn (desk turn reason)
  "Decline what TURN is asking, and every later call of it. Nothing, when it is not running."
  (sb-thread:with-mutex ((desk-lock desk))
    (when (eql turn (desk-turn desk))
      (setf (desk-stopped desk) reason)
      (%decline-open desk reason))))

(defun stop-turn (desk turn)
  "The user stopped TURN: decline what is being asked, and every later call of that turn."
  (%refuse-turn desk turn :stopped))

(defun closer (desk turn)
  "A value for *CLOSE-TURN*: a function that declines what TURN is asking, and every later call of
that turn, because the app ended the user's session."
  (lambda () (%refuse-turn desk turn :closed)))

(defun end-turn (desk)
  "The turn is over. Whatever is still being asked, which only a turn that left its thread running
can leave behind, is declined."
  (sb-thread:with-mutex ((desk-lock desk))
    (setf (desk-turn desk) nil)
    (%decline-open desk :closed)))

;;; --- the policy -------------------------------------------------------------------------

(defun %refused-because (desk turn)
  "Why no call of TURN may be asked about or run, as the text for the model, or NIL. A thread that
TURN left running when it ended stays refused, whatever turn runs now."
  (sb-thread:with-mutex ((desk-lock desk)) (%refused-because-locked desk turn)))

(defun %refused-because-locked (desk turn)
  "%REFUSED-BECAUSE, with DESK's lock held."
  (cond ((not (eql turn (desk-turn desk))) +ended+)
        (t (ecase (desk-stopped desk)
             ((nil) nil)
             (:stopped +stopped+)
             (:closed +closed+)))))

(defun %wait (desk approval)
  "Wait until APPROVAL is decided, or its time is up, and return its record. A thread that leaves
the wait another way, such as an interrupted one, declines it, and so does an asker that is gone."
  (let ((reason :closed)
        (deadline (+ (get-internal-real-time)
                     (* (desk-seconds desk) internal-time-units-per-second))))
    (unwind-protect
         (loop
           (let ((left (/ (- deadline (get-internal-real-time)) internal-time-units-per-second)))
             ;; WAIT-ON-SEMAPHORE signals an error for a timeout of 0.
             (cond ((if (plusp left)
                        (sb-thread:wait-on-semaphore
                         (approval-decided approval)
                         :timeout (if *asker* (min left *asker-look-seconds*) left))
                        (sb-thread:try-semaphore (approval-decided approval)))
                    (return))
                   ((not (plusp left)) (setf reason :timeout) (return))
                   ((and *asker* (funcall (asker-gone-p *asker*))) (return)))))
      (sb-thread:with-mutex ((desk-lock desk))
        (%record desk approval nil nil reason)))
    (approval-record approval)))

(defun %open (desk turn call json wording untrusted)
  "Publish the card for CALL, made in TURN. UNTRUSTED: see %CARD. Returns the approval, or NIL and
the text for the model when the turn was stopped or has ended."
  (sb-thread:with-mutex ((desk-lock desk))
    (let ((refused (%refused-because-locked desk turn)))
      (if refused
          (values nil refused)
          (let ((approval (%make-approval (aion/random:random-hex 128) turn
                                          (or (getf wording :choices) +default-choices+))))
            ;; Built first: if it cannot be written, there is no question to answer.
            (let ((card (%card approval call json wording (desk-seconds desk) untrusted)))
              (setf (gethash (approval-id approval) (desk-approvals desk)) approval)
              (funcall (desk-publish desk) card))
            approval)))))

(defun %decide (desk turn call untrusted)
  "POLICY's answer for CALL, made in TURN, which may signal. UNTRUSTED: see POLICY."
  (let* ((arguments (getf call :arguments))
         (json (jzon:stringify arguments))
         (refused (%refused-because desk turn)))
    (when refused (return-from %decide (list :decline refused)))
    (labels ((copy ()
               ;; Each of the app's functions gets arguments of its own, so one that changes them
               ;; changes neither the card nor the call.
               (let ((c (copy-list call))) (setf (getf c :arguments) (jzon:parse json)) c))
             (approved ()
               ;; Every yes ends here. The app's functions take time, so the turn may have been
               ;; stopped, or may have ended, since the last look.
               (unless (string= json (jzon:stringify arguments))
                 (error "praxeon/approvals: the call's arguments changed while it waited."))
               (let ((refused (%refused-because desk turn)))
                 (if refused (list :decline refused) :approve))))
      (let ((wording (and (not (eq (desk-ask desk) t))
                          (funcall (desk-ask desk) (desk-key desk) (copy)))))
        (cond
          ((eq wording :approve) (approved))
          ((or (eq wording :decline)
               (and (consp wording) (eq (first wording) :decline)))
           wording)
          (t
           (multiple-value-bind (approval refused)
               (%open desk turn call json (%check-wording wording)
                      (let ((own (getf call :untrusted)))
                        (if (eq own :unknown) (or (funcall untrusted) own) (or own (funcall untrusted)))))
             (if (null approval)
                 (list :decline refused)
                 (destructuring-bind (&key allowed choice reason) (%wait desk approval)
                   (log:info "approval: decided" :means (getf call :name) :allowed allowed
                             :reason reason)
                   (when (and (eq reason :user) (desk-on-approval desk))
                     (funcall (desk-on-approval desk) (desk-key desk) (copy) choice))
                   (cond (allowed (approved))
                         (t (ecase reason
                              (:user :decline)
                              (:timeout (list :decline +not-answered+))
                              (:stopped (list :decline +stopped+))
                              (:closed (list :decline (or (%refused-because desk turn)
                                                          +ended+)))))))))))))))

(defun policy (desk turn &key (untrusted (constantly nil)))
  "A function for `praxeon/actor:run-turn's :ON-HOLD that asks DESK's user about the calls of TURN.
A card is marked untrusted when its call's :UNTRUSTED says that the turn is, or when UNTRUSTED, a
function of no arguments, returns true. It is marked \"unknown\" when the call says :UNKNOWN and that
function returns NIL. The app's functions get the call as it is. An error, in the app's functions or
here, declines the call."
  (lambda (call)
    (handler-case (%decide desk turn call untrusted)
      (error (e)
        (log:error "approval: failed, so the call is not run" :means (getf call :name)
                   :condition (type-of e))
        (list :decline +failed+)))))
