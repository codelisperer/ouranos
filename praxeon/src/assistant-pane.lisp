;;;; assistant-pane.lisp --- an assistant with personas in a pane that floats, docks or minimizes (#1544)
;;;;
;;;; MAKE-ASSISTANT-PANE makes the assistant; ASSISTANT-PANE writes it into a host page, inside
;;;; hyperion/kit/pane's FLOATING-PANE; ASSISTANT-PANE-APP (or WRAP-ASSISTANT-PANE) answers its
;;;; requests, all under one path prefix of the host app's, "/assistant" by default.
;;;;
;;;; ONE CHAT PER PERSONA. The app passes :PERSONAS, a list of plists in the shape of
;;;; `praxeon/persona:persona-choices' (#1547), and :AGENT-FOR, a function of a persona's id that
;;;; returns a new agent. Each persona's chat is a praxeon/web app served under
;;;; PREFIX/p/ID, made the first time that persona is asked for, and shown in an iframe in the
;;;; pane's body. The iframe keeps the chat's stylesheet, scripts and htmx apart from the host
;;;; page's, as the embed panel's does. A persona's iframe is made when the user first picks it
;;;; and kept after, so its transcript and scroll position stay. The persona picker and the
;;;; backend's status line are in the host page.
;;;;
;;;; WHAT REACHES A PERSONA'S APP. A path under PREFIX/p/ is answered only when its id matches
;;;; [A-Za-z0-9_-]+ and names a persona in this request's list; anything else is 404, and is not
;;;; looked up or made. So no more apps are made than personas some caller could see, and an id
;;;; nobody was offered makes nothing. Each app keeps its own conversations, one per user key
;;;; (:CONVERSATION-KEY), so a user's conversation with one persona is not their conversation
;;;; with another.
;;;;
;;;; REQUESTS FROM OTHER SITES. The user key usually comes from the host app's session cookie,
;;;; which a browser can send with a form that another site posts here. So a request to a
;;;; persona's app that writes (anything but GET, HEAD and OPTIONS) is refused with 403 when it
;;;; comes from a page of another origin, by its Sec-Fetch-Site or Origin header (%CROSS-SITE-P).
;;;;
;;;; FRAMED BY THE HOST ONLY. hyperion/server forbids framing by default, so a persona's responses
;;;; say that this origin's pages may frame them, and no other's.
;;;;
;;;; ESCAPE. The pane minimizes on Escape when focus is in its header, as hyperion/kit/pane does.
;;;; A key pressed in a persona's chat stays in that iframe's document, so the host page's script
;;;; listens there too, which it can because the chat is on the host's origin.
;;;;
;;;; THE BACKEND'S STATE. The pane runs no command and holds no credential: the agents
;;;; :AGENT-FOR returns already run on whatever the app set up. It shows one status line, and
;;;; only when there is something to say, in fixed words (*STATUS-TEXTS*), never a command's
;;;; output, an account name or an email:
;;;;   - When the pane's body loads, :STATUS, if given, is called, and :NOT-INSTALLED or
;;;;     :LOGGED-OUT shows its text, with a link to the app's settings page (:SETTINGS-HREF).
;;;;   - When a turn fails, :CLASSIFY-ERROR, if given, is called with the condition. It returns
;;;;     :LOGGED-OUT, (:USAGE-LIMIT RESET), RESET a universal time, or NIL for any other error.
;;;;     The pane records the first two for the user, and the host page reads them from
;;;;     PREFIX/status, which it polls while the page is shown and the pane is open. While one
;;;;     holds, the chats are made inert, so nothing can be typed, and a usage limit shows its
;;;;     reset time in the browser's own time zone and ends at that time. The page keeps one
;;;;     timer for that time, whatever the number of polls.
;;;; The state reaches the host page from the server, not from the iframe, so no message crosses
;;;; between the frames.
;;;;
;;;; THE APP STYLES IT. Everything visual is a --hy-pane-* or --hy-assistant-* custom property,
;;;; in the cascade layers hy-pane and hy-assistant, and every word is replaceable (:TEXTS for the
;;;; pane, :STATUS-TEXTS for the status line). Nothing about a particular app is written here.

(cl:defpackage #:praxeon/assistant-pane
  (:use #:cl)
  (:local-nicknames (#:web #:praxeon/web)
                    (#:actor #:praxeon/actor)
                    (#:pane #:hyperion/kit/pane)
                    (#:assets #:hyperion/assets)
                    (#:router #:hyperion/router)
                    (#:spin #:spinneret)
                    (#:http #:hyperion/http)
                    (#:out #:hyperion/output))
  (:import-from #:parenscript #:chain #:@ #:create #:new #:try)
  (:documentation
   "An assistant with personas, each its own praxeon/web chat, in a pane that floats, docks on
    the right or minimizes (#1544).")
  (:export #:make-assistant-pane #:assistant-pane #:assistant-pane-head #:assistant-pane-app
           #:wrap-assistant-pane #:assistant-pane-js #:assistant-pane-css
           #:clear-backend-state #:persona-id-p #:*status-texts*))

(in-package #:praxeon/assistant-pane)

(defparameter *status-texts*
  '(:not-installed "The assistant's backend is not installed on this computer."
    :logged-out "Sign in to use the assistant."
    :usage-limit "Usage limit reached. It resets at {reset}."
    :error "The assistant's backend could not be checked."
    :settings "Open settings"
    :persona "Persona"
    :none "No assistant is available.")
  "The status line's and the picker's words, as a plist. {reset} in :USAGE-LIMIT is replaced by
the reset time. An app passes :STATUS-TEXTS to MAKE-ASSISTANT-PANE with any of these keys to
replace them, for its own wording or language.")

(defparameter +web-option-keys+
  '(:theme-css :intro :footer :dictionary :gate :transport :trusted-replies :render-item
    :conversation-idle-seconds :clock)
  "The options of `praxeon/web:make-app' an app may pass through :WEB-OPTIONS. The rest are the
pane's to set: the prefix, the conversation key, the agent, and the names.")

(defparameter +pane-option-keys+
  '(:state :states :dock :width :min-width :max-width :height :load :launcher-label
    :launcher-icon :texts)
  "The options of `hyperion/kit/pane:floating-pane' an app may pass through :PANE-OPTIONS.")

(defparameter *status-poll-seconds* 5
  "How often the host page asks for the backend's state while the page is shown and the pane is
open. The answer is read from memory; no command runs.")

;;; --- checking what the app passes -------------------------------------------------------

(defun persona-id-p (id)
  "True when ID can be a persona's id: one or more ASCII letters, digits, `-' and `_'."
  (and (stringp id) (plusp (length id))
       (every (lambda (c) (and (< (char-code c) 128) (or (alphanumericp c) (find c "-_")))) id)))

(defun %element-id-p (id)
  (and (stringp id) (plusp (length id)) (alpha-char-p (char id 0)) (persona-id-p id)))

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
           (error "praxeon/assistant-pane: a persona ~?: ~S" fmt args p)))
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
    (error "praxeon/assistant-pane: :PERSONAS must be a list of persona plists, or a function of the request that returns one, not ~S." personas))
  (mapc #'%check-persona personas)
  (let ((ids (mapcar (lambda (p) (getf p :id)) personas)))
    (unless (= (length ids) (length (remove-duplicates ids :test #'string=)))
      (error "praxeon/assistant-pane: two personas have the same :ID: ~S" ids)))
  personas)

(defun %check-options (what options keys)
  (unless (and (listp options) (evenp (length options))
               (loop for k in options by #'cddr always (member k keys)))
    (error "praxeon/assistant-pane: ~A must be a plist with keys from ~S, not ~S." what keys options)))

;;; --- the pane --------------------------------------------------------------------------

(defstruct (assistant (:constructor %make-assistant) (:conc-name %a-))
  id prefix title personas agent-for conversation-key default-persona status classify-error
  status-texts settings-href web-options pane-options header footer responder stream-text
  icon-for
  (clock #'get-universal-time)
  (apps (make-hash-table :test 'equal))                  ; persona id -> praxeon/web app
  (agents (make-hash-table :test 'eq :weakness :key))    ; agent -> its user key
  (states (make-hash-table :test 'equal))                ; user key -> :LOGGED-OUT or (:USAGE-LIMIT T)
  (lock (sb-thread:make-mutex :name "praxeon-assistant-pane")))

(defmethod print-object ((a assistant) stream)
  (print-unreadable-object (a stream :type t)
    (format stream "~A at ~A" (%a-id a) (%a-prefix a))))

(defun make-assistant-pane (&key (id "hy-assistant") (prefix "/assistant") (title "Assistant")
                                 personas agent-for conversation-key default-persona
                                 status classify-error status-texts settings-href
                                 web-options pane-options header footer responder icon-for
                                 (stream-text :auto) (clock #'get-universal-time))
  "An assistant pane: give it to ASSISTANT-PANE to write it into a page, and serve
ASSISTANT-PANE-APP (or wrap the host app with WRAP-ASSISTANT-PANE) for its requests.

ID is its element id and the key the browser keeps its state under: a letter, then ASCII
letters, digits, `-' and `_'. PREFIX is the path all its requests are under, such as
\"/assistant\". TITLE is shown in the pane's header.

PERSONAS is a list of plists in the shape of `praxeon/persona:persona-choices' (#1547), or a
function of the request's Clack env that returns one, for a list that depends on who is asking:
:ID, ASCII letters, digits, `-' and `_', which does not change when the persona is renamed;
:NAME; :ACCENT, \"#rrggbb\"; exactly one of :ICON, an icon's name, or :INITIALS, one or two
characters; and optionally :TITLE, :SUMMARY and :VERSION. The picker shows exactly this list.
ICON-FOR, if given, is a function of an icon's name that writes the icon into SPINNERET:*HTML*,
for example an inline <svg>; this pane has no icons of its own. A persona with :ICON is shown
with ICON-FOR's icon, or without ICON-FOR with the initials of its :NAME, so its disc is never
empty. A persona's :NAME may change while its id stays: the page title of its chat follows the
name each request is given, and a conversation already open keeps the name on its replies until
it ends.
DEFAULT-PERSONA is the id shown first, the first persona's by default; with a team, pass its
lead. After the first time, the browser shows the persona it was left on.

AGENT-FOR is a function of a persona's id that returns a NEW agent: it is called once for each
user's conversation with that persona, and an agent holds one conversation's history.
CONVERSATION-KEY is a function of the request's env that returns the user's key, as
`praxeon/web:make-app' takes it, or NIL to refuse the request.

STATUS, if given, is a function of the request's env that returns :NOT-INSTALLED, :LOGGED-OUT,
:READY or :UNKNOWN, as `praxeon/agent-backend:backend-status' does (#1539); it is called when
the pane's body loads. CLASSIFY-ERROR, if given, is a function of a condition that ended a turn,
returning :LOGGED-OUT, (:USAGE-LIMIT RESET) with RESET a universal time, or NIL. STATUS-TEXTS
replaces any of *STATUS-TEXTS*. SETTINGS-HREF, if given, is linked from the not-installed and
signed-out texts.

WEB-OPTIONS goes to each persona's `praxeon/web:make-app', with keys from +WEB-OPTION-KEYS+:
:THEME-CSS styles the chat inside the iframe, for example. PANE-OPTIONS goes to
`hyperion/kit/pane:floating-pane', with keys from +PANE-OPTION-KEYS+; :LOAD is :ON-OPEN unless it
says otherwise. HEADER and FOOTER, if given, are functions that write the app's own controls
after the picker and under the chat. RESPONDER, if given, runs each turn, as `make-app' takes
it, and STREAM-TEXT is as `make-app' takes it."
  (unless (%element-id-p id)
    (error "praxeon/assistant-pane: :ID must be a letter followed by ASCII letters, digits, `-' and `_', not ~S." id))
  (unless (%prefix-p prefix)
    (error "praxeon/assistant-pane: :PREFIX must be a path such as \"/assistant\": a `/' before each segment, none at the end, and segments of letters, digits, `-', `_' and `.'. Not ~S." prefix))
  (unless (stringp title)
    (error "praxeon/assistant-pane: :TITLE must be a string, not ~S." title))
  (unless (functionp personas) (%check-personas personas))
  (unless (or (functionp agent-for) (and (symbolp agent-for) (fboundp agent-for)))
    (error "praxeon/assistant-pane: :AGENT-FOR must be a function of a persona's id that returns a new agent, not ~S." agent-for))
  (unless (or (functionp conversation-key) (and (symbolp conversation-key) (fboundp conversation-key)))
    (error "praxeon/assistant-pane: :CONVERSATION-KEY must be a function of the request that returns the user's key, not ~S." conversation-key))
  (unless (or (null default-persona) (persona-id-p default-persona))
    (error "praxeon/assistant-pane: :DEFAULT-PERSONA must be a persona's id, not ~S." default-persona))
  (unless (and (listp status-texts) (evenp (length status-texts))
               (loop for (k v) on status-texts by #'cddr
                     always (and (getf *status-texts* k) (stringp v))))
    (error "praxeon/assistant-pane: :STATUS-TEXTS must be a plist of strings with keys from ~S, not ~S."
           (loop for k in *status-texts* by #'cddr collect k) status-texts))
  (unless (or (null settings-href) (hyperion/kit/page:safe-href-p settings-href))
    (error "praxeon/assistant-pane: :SETTINGS-HREF must be an http, https or relative URL, not ~S." settings-href))
  (unless (or (null icon-for) (functionp icon-for))
    (error "praxeon/assistant-pane: :ICON-FOR must be a function of an icon's name that writes the icon, not ~S." icon-for))
  (%check-options ":WEB-OPTIONS" web-options +web-option-keys+)
  (%check-options ":PANE-OPTIONS" pane-options +pane-option-keys+)
  (%make-assistant :id id :prefix prefix :title title :personas personas :agent-for agent-for
                   :conversation-key conversation-key :default-persona default-persona
                   :status status :classify-error classify-error :status-texts status-texts
                   :settings-href settings-href :web-options web-options
                   :pane-options pane-options :header header :footer footer
                   :responder responder :stream-text stream-text :icon-for icon-for
                   :clock clock))

(defun %text (a key)
  (or (getf (%a-status-texts a) key) (getf *status-texts* key)))

(defun %personas (a env)
  "The personas this request may see, checked."
  (let ((p (%a-personas a)))
    (if (functionp p) (%check-personas (funcall p env)) p)))

(defun %default (a personas)
  (or (and (%a-default-persona a)
           (find (%a-default-persona a) personas :key (lambda (p) (getf p :id)) :test #'string=))
      (first personas)))

(defun %persona-prefix (a id) (format nil "~A/p/~A" (%a-prefix a) id))

;;; --- the backend's state, per user -------------------------------------------------------

(defun clear-backend-state (assistant key)
  "Forget the signed-out or usage-limit state recorded for the user with KEY, for example after
the app has seen that user sign in again."
  (sb-thread:with-mutex ((%a-lock assistant))
    (remhash key (%a-states assistant))))

(defun %record (a agent condition)
  "Record for AGENT's user what :CLASSIFY-ERROR says CONDITION means, if anything."
  (let ((classify (%a-classify-error a)))
    (when classify
      (let ((state (ignore-errors (funcall classify condition))))
        (when (or (eq state :logged-out)
                  (and (consp state) (eq (first state) :usage-limit) (integerp (second state))))
          (sb-thread:with-mutex ((%a-lock a))
            (multiple-value-bind (key found) (gethash agent (%a-agents a))
              (when found
                (setf (gethash key (%a-states a)) state)))))))))

(defun %recorded (a key)
  "The state recorded for KEY, with a usage limit whose reset time has passed forgotten."
  (sb-thread:with-mutex ((%a-lock a))
    (let ((state (gethash key (%a-states a))))
      (if (and (consp state) (<= (second state) (funcall (%a-clock a))))
          (progn (remhash key (%a-states a)) nil)
          state))))

(defun %backend-state (a env key check)
  "What the status line shows for KEY: :NOT-INSTALLED, :LOGGED-OUT, (:USAGE-LIMIT RESET), :ERROR,
or :READY for nothing. With CHECK, :STATUS is called too; when it says :READY, a recorded
signed-out state is forgotten."
  (let ((recorded (%recorded a key))
        (status (and check (%a-status a)
                     (handler-case (funcall (%a-status a) env) (error () :error)))))
    (when (and (eq status :ready) (eq recorded :logged-out))
      (clear-backend-state a key)
      (setf recorded nil))
    (cond ((member status '(:not-installed :logged-out :error)) status)
          (recorded recorded)
          (t :ready))))

;;; --- the personas' apps ----------------------------------------------------------------

(defvar *persona* nil
  "The persona plist the request being answered was routed to, as this request's list gives it.
Its app reads the persona's :NAME from here for the page title, so a renamed persona's chat shows
the new name.")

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
                       :prefix (%persona-prefix a id)
                       :agent-name (getf persona :name)
                       ;; The name this request's list gives the persona, not the one it had
                       ;; when the app was made, so a rename shows in the chat's title.
                       :title (let ((first-name (getf persona :name)))
                                (lambda (locale)
                                  (declare (ignore locale))
                                  (or (and *persona* (string= (getf *persona* :id) id)
                                           (getf *persona* :name))
                                      first-name)))
                       :conversation-key (%a-conversation-key a)
                       :make-agent (lambda (key)
                                     (let ((agent (funcall (%a-agent-for a) id)))
                                       (sb-thread:with-mutex ((%a-lock a))
                                         (setf (gethash agent (%a-agents a)) key))
                                       agent))
                       :responder (%responder a)
                       ;; The default runs the agent loop and returns its reply unchanged, so
                       ;; the text the model writes may be shown as it comes, as make-app's
                       ;; default responder's is.
                       :stream-text (if (eq (%a-stream-text a) :auto)
                                        (null (%a-responder a))
                                        (%a-stream-text a))
                       (%a-web-options a)))))))

;;; --- what the host page shows --------------------------------------------------------------

(defun %text-colour (accent)
  "Black or white, whichever reads on ACCENT, by the WCAG relative luminance."
  (flet ((channel (i)
           (let ((c (/ (parse-integer accent :start i :end (+ i 2) :radix 16) 255.0)))
             (if (<= c 0.03928) (/ c 12.92) (expt (/ (+ c 0.055) 1.055) 2.4)))))
    (if (> (+ (* 0.2126 (channel 1)) (* 0.7152 (channel 3)) (* 0.0722 (channel 5))) 0.179)
        "#000000"
        "#ffffff")))

(defun %initials (persona)
  "PERSONA's :INITIALS, or the first letters of the first two words of its :NAME."
  (or (getf persona :initials)
      (let ((words (remove "" (uiop:split-string (getf persona :name) :separator " ")
                           :test #'string=)))
        (string-upcase (format nil "~{~A~}" (mapcar (lambda (w) (char w 0))
                                                    (subseq words 0 (min 2 (length words)))))))))

(defun %avatar (a persona shown)
  "PERSONA's avatar: its icon, written by :ICON-FOR, or its initials, on its accent. Every
persona has one in the header, and only the active persona's is SHOWN; the script shows another
when the user picks it."
  (let ((icon (getf persona :icon)))
    (spin:with-html
      (:span :class "hy-assistant-avatar" :aria-hidden "true"
             :hidden (not shown)
             :data-persona (getf persona :id)
             :data-accent (getf persona :accent)
             :data-text (%text-colour (getf persona :accent))
             :data-icon icon
             (if (and icon (%a-icon-for a))
                 (:span :class "hy-assistant-icon" (funcall (%a-icon-for a) icon))
                 (%initials persona))))))

(defun %picker (a personas active)
  "The persona picker for the pane's header: the active persona's avatar and a select listing
PERSONAS, or with one persona its avatar and name."
  (let ((select-id (format nil "~A-persona" (%a-id a))))
    (spin:with-html
      (:span :class "hy-assistant-persona"
        (dolist (p (if (rest personas) personas (list active)))
          (%avatar a p (eq p active)))
        (if (rest personas)
            (progn
              (:label :class "hy-assistant-picker-label" :for select-id (%text a :persona))
              (:select :id select-id :class "hy-assistant-picker"
                       :data-hy-assistant-picker (%a-id a)
                       (dolist (p personas)
                         (:option :value (getf p :id)
                                  :selected (string= (getf p :id) (getf active :id))
                                  :title (or (getf p :summary) "")
                                  (if (getf p :title)
                                      (format nil "~A, ~A" (getf p :name) (getf p :title))
                                      (getf p :name))))))
            (:span :class "hy-assistant-name" (getf active :name)))))))

(defun %reset-parts (a reset)
  "The usage-limit text around RESET, a universal time, as (values BEFORE ISO SHOWN AFTER): the
text before and after {reset}, the time in ISO 8601 for <time>, and in UTC for a browser without
script. With no {reset} in the text, ISO is NIL."
  (let* ((text (%text a :usage-limit))
         (marker "{reset}")
         (at (search marker text)))
    (multiple-value-bind (s m h d mo y) (decode-universal-time reset 0)
      (declare (ignore s))
      (if at
          (values (subseq text 0 at)
                  (format nil "~4,'0D-~2,'0D-~2,'0DT~2,'0D:~2,'0DZ" y mo d h m)
                  (format nil "~4,'0D-~2,'0D-~2,'0D ~2,'0D:~2,'0D UTC" y mo d h m)
                  (subseq text (+ at (length marker))))
          (values text nil nil "")))))

(defun %status-html (a state)
  "The status line for STATE, which polls PREFIX/status for the next one."
  (let ((text-key (if (consp state) :usage-limit state))
        (trigger (format nil "every ~Ds [document.visibilityState==='visible' && !this.closest('[hidden]')], hy-assistant-recheck"
                         *status-poll-seconds*)))
    (multiple-value-bind (before iso shown after)
        (if (consp state) (%reset-parts a (second state)) (values nil nil nil nil))
      (spin:with-html
        (:div :id (format nil "~A-status" (%a-id a)) :class "hy-assistant-status" :role "status"
              :data-hy-assistant-status (%a-id a)
              :data-state (string-downcase (symbol-name text-key))
              :data-reset (and (consp state)
                               (princ-to-string (* 1000 (- (second state) 2208988800))))
              :hx-get (format nil "~A/status" (%a-prefix a))
              :hx-trigger trigger
              :hx-swap "outerHTML"
              ;; COND, not CASE: inside SPIN:WITH-HTML a list that starts with a keyword is a tag,
              ;; so CASE's (:READY ...) clauses would be written as elements and never match.
              (cond
                ((eq text-key :ready) nil)
                ((eq text-key :usage-limit)
                 (:span before)
                 (when iso (:time :datetime iso shown))
                 (:span after))
                (t
                 (:span (%text a text-key))
                 (when (and (%a-settings-href a) (member text-key '(:not-installed :logged-out)))
                   (:a :class "hy-assistant-settings" :href (%a-settings-href a)
                       (%text a :settings))))))))))

(defun %body-html (a env)
  "The pane's body: the status line, the active persona's iframe, and the app's footer."
  (let* ((personas (%personas a env))
         (active (%default a personas))
         (key (funcall (%a-conversation-key a) env)))
    (spin:with-html-string
      (%status-html a (if key (%backend-state a env key t) :ready))
      (if (null personas)
          (:p :class "hy-assistant-none" (%text a :none))
          (:div :class "hy-assistant-frames" :data-hy-assistant-frames (%a-id a)
                :data-base (format nil "~A/p/" (%a-prefix a))
                (:iframe :class "hy-assistant-frame"
                         :src (format nil "~A/" (%persona-prefix a (getf active :id)))
                         :title (getf active :name)
                         :data-persona (getf active :id)
                         :data-persona-version (let ((v (getf active :version)))
                                                 (and v (princ-to-string v))))))
      (when (%a-footer a)
        (:div :class "hy-assistant-footer" (funcall (%a-footer a)))))))

(defun assistant-pane-head (assistant)
  "Write into SPINNERET:*HTML*, in the page's <head>, the links to the pane's stylesheets and its
script. The page loads htmx itself, as it does for any hyperion component."
  (let ((prefix (%a-prefix assistant)))
    (spin:with-html
      (:link :rel "stylesheet" :href (format nil "~A~A" prefix (assets:url :kit)))
      (:link :rel "stylesheet" :href (format nil "~A/assistant-pane.css" prefix))
      (:script :src (format nil "~A/assistant-pane.js" prefix) :defer t))))

(defun assistant-pane (assistant env)
  "Write ASSISTANT's pane and launcher into SPINNERET:*HTML*, for the request ENV, at the end of
the page's <body>. ASSISTANT-PANE-HEAD goes in the page's <head>."
  (let* ((a assistant)
         (personas (%personas a env))
         (active (%default a personas))
         (options (copy-list (%a-pane-options a))))
    (unless (getf options :load) (setf (getf options :load) :on-open))
    (apply #'pane:floating-pane (%a-id a) (%a-title a) (format nil "~A/body" (%a-prefix a))
           :header (lambda ()
                     (when active (%picker a personas active))
                     (when (%a-header a) (funcall (%a-header a))))
           options)))

;;; --- the requests ----------------------------------------------------------------------

(defun %authority (origin)
  "The host and port of ORIGIN, an Origin header such as \"https://app.example.com:8443\", or NIL
for one that is not http or https."
  (let ((rest (cond ((eql 0 (search "https://" origin)) (subseq origin 8))
                    ((eql 0 (search "http://" origin)) (subseq origin 7)))))
    (and rest (subseq rest 0 (position #\/ rest)))))

(defun %cross-site-p (env)
  "True when ENV is a browser's request from a page of another origin. A persona's chat is keyed
on the host app's own session, whose cookie a browser may send with a form another site posts
here, so a request that writes is answered only from this origin. Sec-Fetch-Site, which a page
cannot set, decides when the browser sends it; otherwise Origin must name this request's Host.
A request with neither, which no current browser sends for a POST, is from a program, not a
page, and is answered."
  (let ((site (http:request-header env "sec-fetch-site"))
        (origin (http:request-header env "origin")))
    (cond (site (not (string-equal site "same-origin")))
          (origin (let ((authority (%authority origin))
                        (host (http:request-header env "host")))
                    (not (and authority host (string-equal authority host)))))
          (t nil))))

(defparameter +frame-policy+ "frame-ancestors 'self'; base-uri 'self'; object-src 'none'"
  "The Content-Security-Policy of a persona's pages: hyperion/security-headers' default, with
frame-ancestors allowing this origin instead of none.")

(defun %frameable-by-this-origin (response)
  "RESPONSE, a persona app's, with X-Frame-Options SAMEORIGIN and +FRAME-POLICY+ unless it set
either itself. hyperion/server sends X-Frame-Options DENY and frame-ancestors 'none' on every
response by default, which stops the browser showing a persona's chat in the pane's iframe; a
header a response sets itself is not replaced, so these let the host's own pages frame the chat
and no other site's."
  (flet ((has (headers key) (loop for (k nil) on headers by #'cddr thereis (eq k key))))
    (if (and (consp response) (= (length response) 3) (listp (second response)))
        (destructuring-bind (status headers body) response
          (list status
                (append headers
                        (unless (has headers :x-frame-options)
                          (list :x-frame-options "SAMEORIGIN"))
                        (unless (has headers :content-security-policy)
                          (list :content-security-policy +frame-policy+)))
                body))
        response)))

(defun %forbidden ()
  (list 403 '(:content-type "text/plain; charset=utf-8")
        (list "Forbidden: a request from another site.")))

(defun %not-found ()
  (list 404 '(:content-type "text/plain; charset=utf-8") (list "Not Found")))

(defun %starts-with (prefix string)
  (and (>= (length string) (length prefix)) (string= prefix string :end2 (length prefix))))

(defun assistant-pane-app (assistant)
  "A Clack app that answers ASSISTANT's requests, all under its prefix, and 404 for any other:
  GET PREFIX/body                  the pane's body, which htmx loads into the pane;
  GET PREFIX/status                the status line, which the body polls;
  GET PREFIX/assistant-pane.js     PANE-JS and ASSISTANT-PANE-JS;
  GET PREFIX/assistant-pane.css    the assistant's styles; and the kit's stylesheet under PREFIX;
  PREFIX/p/ID/...                  persona ID's praxeon/web chat, for a persona this request
                                   may see. A request to it other than GET, HEAD or OPTIONS from
                                   a page of another origin is 403 (%CROSS-SITE-P). Its responses
                                   may be framed by this origin's pages and no other's
                                   (%FRAMEABLE-BY-THIS-ORIGIN)."
  (let* ((a assistant)
         (prefix (%a-prefix a))
         (persona-root (format nil "~A/p/" prefix))
         (assets-router (router:router (assets:mount)))
         (script (concatenate 'string (pane:pane-js) (string #\Newline) (assistant-pane-js)))
         (css (assistant-pane-css)))
    (lambda (env)
      (let ((path (or (getf env :path-info) "/"))
            (get-p (eq (getf env :request-method) :get)))
        (cond
          ((and get-p (string= path (format nil "~A/body" prefix)))
           (list 200 '(:content-type "text/html; charset=utf-8" :cache-control "no-store")
                 (list (%body-html a env))))
          ((and get-p (string= path (format nil "~A/status" prefix)))
           (let ((key (funcall (%a-conversation-key a) env)))
             (list 200 '(:content-type "text/html; charset=utf-8" :cache-control "no-store")
                   (list (spin:with-html-string
                           (%status-html a (if key (%backend-state a env key nil) :ready)))))))
          ((and get-p (string= path (format nil "~A/assistant-pane.js" prefix)))
           (list 200 '(:content-type "text/javascript; charset=utf-8") (list script)))
          ((and get-p (string= path (format nil "~A/assistant-pane.css" prefix)))
           (list 200 '(:content-type "text/css; charset=utf-8") (list css)))
          ((and get-p (%starts-with (format nil "~A/_hyperion/" prefix) path))
           (router:dispatch assets-router (list* :path-info (subseq path (length prefix)) env)))
          ((%starts-with persona-root path)
           (let* ((rest (subseq path (length persona-root)))
                  (id (subseq rest 0 (position #\/ rest))))
             ;; The id is checked before anything is looked up, so a path that is not an id
             ;; reaches no persona list and makes no app.
             (cond
               ((not (persona-id-p id)) (%not-found))
               ;; Refused before the persona is looked up, so a refused request makes nothing.
               ((and (not (member (getf env :request-method) '(:get :head :options)))
                     (%cross-site-p env))
                (%forbidden))
               (t
                (let ((persona (find id (%personas a env)
                                     :key (lambda (p) (getf p :id)) :test #'string=)))
                  (if (null persona)
                      (%not-found)
                      (let ((*persona* persona))
                        (%frameable-by-this-origin
                         (funcall (%persona-app a persona) env)))))))))
          (t (%not-found)))))))

(defun wrap-assistant-pane (assistant app)
  "A Clack app that sends requests under ASSISTANT's prefix to ASSISTANT-PANE-APP and the rest
to APP."
  (let ((pane-app (assistant-pane-app assistant))
        (prefix (%a-prefix assistant)))
    (lambda (env)
      (let ((path (or (getf env :path-info) "/")))
        (if (or (string= path prefix) (%starts-with (format nil "~A/" prefix) path))
            (funcall pane-app env)
            (funcall app env))))))

;;; --- the script and the styles ------------------------------------------------------------

(defun assistant-pane-js ()
  "The host page's script for every assistant pane on it: the persona picker, the personas'
iframes, and the status line. It is served with PANE-JS at PREFIX/assistant-pane.js.

Picking a persona shows its iframe, made the first time it is picked and kept after, and its
avatar, and the browser remembers the persona under \"hy-assistant:\" and the pane's id, inside a
try, as the pane remembers its state. Escape in a persona's chat minimizes the pane. While the
status line says signed out, not installed or usage limit, the iframes are inert; a usage limit's
time is shown in the browser's own time zone, and at that time the status line asks again, from
one timer per pane."
  (out:js-string
   `(funcall
     (lambda ()
       (unless (@ window hy-assistant-start)
         (let* ((key (lambda (id) (+ "hy-assistant:" id)))
                (read-saved (lambda (id)
                              (try (chain window local-storage (get-item (funcall key id)))
                                   (:catch (e) nil))))
                (write-saved (lambda (id value)
                               (try (chain window local-storage (set-item (funcall key id) value))
                                    (:catch (e) nil))))
                ;; One timer per pane for a usage limit's reset, cleared whenever the status
                ;; line is replaced, so the 5-second poll does not leave one behind each time.
                (timers (create))
                ;; setTimeout runs a delay over 2^31-1 ms at once, so a later reset waits that
                ;; long, asks again, and is told the limit still holds.
                (longest-wait 2147483647)
                ;; Each avatar's colours, from its own data attributes.
                (colour (lambda ()
                          (chain document (query-selector-all ".hy-assistant-avatar[data-accent]")
                                 (for-each (lambda (av)
                                             (chain av style (set-property "--hy-assistant-accent"
                                                                           (chain av (get-attribute "data-accent"))))
                                             (chain av style (set-property "--hy-assistant-accent-text"
                                                                           (chain av (get-attribute "data-text")))))))))
                ;; Show PERSONA's avatar in PANE and hide the others.
                (paint (lambda (pane persona)
                         (when pane
                           (chain pane (query-selector-all ".hy-assistant-avatar[data-persona]")
                                  (for-each (lambda (av)
                                              (setf (@ av hidden)
                                                    (not (= (chain av (get-attribute "data-persona"))
                                                            persona)))))))))
                ;; Escape in a persona's chat minimizes the pane, as it does in the pane's
                ;; header. A key pressed in an iframe does not reach the host page, so the host
                ;; listens in the chat's document, which is on its own origin. No message is
                ;; sent between the frames.
                (watch-frame
                  (lambda (f)
                    (let ((hook (lambda ()
                                  (try
                                   (let ((doc (@ f content-document)))
                                     (when (and doc (not (@ doc hy-assistant-escape)))
                                       (setf (@ doc hy-assistant-escape) t)
                                       (chain doc (add-event-listener
                                                   "keydown"
                                                   (lambda (e)
                                                     (let* ((target (@ e target))
                                                            (pane (chain f (closest ".hy-pane")))
                                                            (button (and pane (chain pane (query-selector
                                                                                           "[data-hy-pane-to=\"minimized\"]")))))
                                                       (when (and (= (@ e key) "Escape")
                                                                  (not (@ e default-prevented))
                                                                  button
                                                                  (not (and target (@ target closest)
                                                                            (chain target (closest "dialog[open]")))))
                                                         (chain e (prevent-default))
                                                         (chain button (click)))))))))
                                   (:catch (e) nil)))))
                      (unless (@ f hy-assistant-watched)
                        (setf (@ f hy-assistant-watched) t)
                        (chain f (add-event-listener "load" hook))
                        (funcall hook)))))
                (frames-of (lambda (id)
                             (chain document (query-selector
                                              (+ "[data-hy-assistant-frames=\"" id "\"]")))))
                (show (lambda (id persona name)
                        (let ((frames (funcall frames-of id)))
                          (when frames
                            (let ((found nil))
                              (chain frames (query-selector-all "iframe[data-persona]")
                                     (for-each (lambda (f)
                                                 (let ((mine (= (chain f (get-attribute "data-persona"))
                                                                persona)))
                                                   (setf (@ f hidden) (not mine))
                                                   (when mine (setf found f))))))
                              (unless found
                                (let ((f (chain document (create-element "iframe"))))
                                  (setf (@ f class-name) "hy-assistant-frame")
                                  (chain f (set-attribute "data-persona" persona))
                                  (setf (@ f title) name)
                                  (setf (@ f src) (+ (chain frames (get-attribute "data-base"))
                                                     persona "/"))
                                  (funcall watch-frame f)
                                  (chain frames (append-child f)))))))))
                (pick (lambda (select save)
                        (let* ((id (chain select (get-attribute "data-hy-assistant-picker")))
                               (opt (@ select options (@ select selected-index)))
                               (pane (chain select (closest ".hy-pane"))))
                          (when opt
                            (funcall paint pane (@ opt value))
                            (funcall show id (@ opt value) (@ opt text))
                            (when save (funcall write-saved id (@ opt value)))))))
                (restore (lambda (select)
                           (let* ((id (chain select (get-attribute "data-hy-assistant-picker")))
                                  (saved (funcall read-saved id)))
                             (when (and saved (not (= saved (@ select value)))
                                        (chain *array (from (@ select options))
                                               (some (lambda (o) (= (@ o value) saved)))))
                               (setf (@ select value) saved))
                             (funcall pick select nil))))
                (apply-status
                  (lambda (el)
                    (let* ((id (chain el (get-attribute "data-hy-assistant-status")))
                           (state (chain el (get-attribute "data-state")))
                           (blocked (or (= state "logged-out") (= state "not-installed")
                                        (= state "usage-limit")))
                           (frames (funcall frames-of id))
                           (reset (parse-int (or (chain el (get-attribute "data-reset")) "0") 10))
                           (time (chain el (query-selector "time")))
                           (old (aref timers id)))
                      (when old
                        (clear-timeout old)
                        (delete (aref timers id)))
                      (when frames
                        (setf (@ frames inert) blocked)
                        (chain frames class-list (toggle "hy-assistant-blocked" blocked)))
                      (when (and time (> reset 0))
                        (setf (@ time text-content)
                              (chain (new (*date reset))
                                     (to-locale-string (array) (create date-style "medium"
                                                                       time-style "short")))))
                      (when (and (= state "usage-limit") (> reset 0))
                        (setf (aref timers id)
                              (set-timeout
                               (lambda ()
                                 (delete (aref timers id))
                                 ;; The status line now on the page, which a poll may have
                                 ;; replaced since.
                                 (let ((now-el (chain document (query-selector
                                                                (+ "[data-hy-assistant-status=\"" id "\"]")))))
                                   (when now-el
                                     (chain now-el (dispatch-event
                                                    (new (*custom-event "hy-assistant-recheck")))))))
                               ((@ *math min) longest-wait
                                (+ 1000 ((@ *math max) 0 (- reset (chain *date (now))))))))))))
                (start (lambda (root)
                         (let ((within (lambda (sel)
                                         (let ((found (chain *array (from (chain root (query-selector-all sel))))))
                                           (when (and (@ root matches) (chain root (matches sel)))
                                             (chain found (unshift root)))
                                           found))))
                           (chain (funcall within "[data-hy-assistant-status]")
                                  (for-each apply-status))
                           (chain (funcall within "[data-hy-assistant-frames]")
                                  (for-each (lambda (frames)
                                              (chain frames (query-selector-all "iframe")
                                                     (for-each watch-frame))
                                              (let ((select (chain document
                                                                   (query-selector
                                                                    (+ "[data-hy-assistant-picker=\""
                                                                       (chain frames (get-attribute "data-hy-assistant-frames"))
                                                                       "\"]")))))
                                                (when select (funcall restore select))))))))))
           (setf (@ window hy-assistant-start) start)
           (chain document (add-event-listener
                            "change"
                            (lambda (e)
                              (let ((t1 (@ e target)))
                                (when (and t1 (@ t1 matches)
                                           (chain t1 (matches "[data-hy-assistant-picker]")))
                                  (funcall pick t1 t))))))
           (chain document (add-event-listener "htmx:load"
                                               (lambda (e) (funcall start (@ e target)))))
           (let ((avatars (lambda ()
                            (funcall colour)
                            (chain document (query-selector-all "[data-hy-assistant-picker]")
                                   (for-each (lambda (s) (funcall restore s)))))))
             (if (= (@ document ready-state) "loading")
                 (chain document (add-event-listener "DOMContentLoaded" avatars))
                 (funcall avatars)))))))))

(defun assistant-pane-css ()
  "The assistant's styles in the host page, in the cascade layer hy-assistant, coloured with
--hy-assistant-* custom properties that an app sets from its own stylesheet."
  "@layer hy-assistant {
  .hy-assistant-persona { display: flex; align-items: center; gap: var(--hy-space-2, 8px); min-width: 0; }
  .hy-assistant-avatar {
    display: inline-flex; align-items: center; justify-content: center; flex: none;
    width: var(--hy-assistant-avatar-size, 1.75rem); height: var(--hy-assistant-avatar-size, 1.75rem);
    border-radius: 50%; font-size: 0.75rem; font-weight: 600;
    background: var(--hy-assistant-accent, #485fc7); color: var(--hy-assistant-accent-text, #ffffff);
  }
  .hy-assistant-avatar[hidden] { display: none; }
  .hy-assistant-icon { display: inline-flex; width: 60%; height: 60%; }
  .hy-assistant-icon > svg, .hy-assistant-icon > img { width: 100%; height: 100%; }
  .hy-assistant-picker-label {
    position: absolute; width: 1px; height: 1px; overflow: hidden; clip: rect(0 0 0 0); white-space: nowrap;
  }
  .hy-assistant-picker { max-width: 12rem; font: inherit; color: inherit; background: transparent;
    border: 1px solid var(--hy-assistant-picker-border, currentColor); border-radius: 4px; }
  .hy-assistant-status:empty { display: none; }
  .hy-assistant-status {
    padding: var(--hy-space-2, 8px) var(--hy-space-3, 12px);
    background: var(--hy-assistant-status-background, #fff3cd); color: var(--hy-assistant-status-text, #3d2f00);
    font-size: var(--hy-text-meta, 0.8125rem);
  }
  .hy-assistant-settings { margin-left: var(--hy-space-2, 8px); color: inherit; text-decoration: underline; }
  .hy-pane-body:has(> .hy-assistant-frames) { display: flex; flex-direction: column; overflow: hidden; }
  .hy-assistant-frames { position: relative; flex: 1 1 auto; min-height: 0; }
  .hy-assistant-frame { display: block; width: 100%; height: 100%; border: 0; }
  .hy-assistant-frame[hidden] { display: none; }
  .hy-assistant-blocked .hy-assistant-frame { opacity: var(--hy-assistant-blocked-opacity, 0.55); }
  .hy-assistant-none, .hy-assistant-footer { padding: var(--hy-space-3, 12px); }
}
")
