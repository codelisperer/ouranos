;;;; assistant-pane.lisp --- the assistant's chat in a pane, with a persona picker (#1544)
;;;;
;;;; ASSISTANT-PANE puts together three parts that also work alone:
;;;;   - the pane (`hyperion/kit/pane'), which docks, floats and minimizes;
;;;;   - one chat per persona (`praxeon/chat-ui:chat-fragment');
;;;;   - the routes of `praxeon/assistant', which run each persona's conversation.
;;;; The app passes the title, the personas and the style. Nothing here names an app.
;;;;
;;;; EACH PERSONA KEEPS ITS OWN CONVERSATION, as `praxeon/assistant' does, so each has its own chat
;;;; in the page and switching shows another chat. The chat of a persona nobody has chosen is in a
;;;; <template>, so it makes no request. Once shown, a chat stays in the page: a turn that runs in
;;;; it goes on, and what the user was writing is still there on return.
;;;;
;;;; SOMETHING IS WAITING. When a persona that is not shown asks before a tool runs, a line above
;;;; the chat says which one, and its name in the picker says so too. When the pane is minimized,
;;;; the launcher shows it, whichever persona asked. A persona whose chat has not been shown since
;;;; the page was loaded is not known to wait.
;;;;
;;;; THE BACKEND'S STATE. The script asks the assistant's status route when the pane is first open,
;;;; after a turn that did not finish, and when the user presses the button beside the message. It
;;;; shows the app's words for the state, such as "Sign in to use the assistant.", above the chat.
;;;;
;;;; WHERE A CHAT IS SCROLLED TO. An element that is not displayed cannot scroll, so a question that
;;;; arrives in a chat out of sight is not scrolled to. When a chat comes into sight, because its
;;;; persona was chosen or the side panel was shown, the script scrolls to its open question, or to
;;;; the end if it was at the end, or to where the user left it. The browser reports a scroll, and an
;;;; element that was hidden, only when it next draws the page, and a chat can be hidden, or hidden
;;;; and shown again, before that. So the place is also noted when a chat changes and when another
;;;; persona is chosen, and a change to a chat out of sight is noted at once (#1656).
;;;;
;;;; THE APP KEEPS THE CHOICE, as it keeps the pane's place. When the user picks a persona, the
;;;; pane dispatches assistant:persona, which bubbles, with the persona's id in event.detail.id.

(cl:defpackage #:praxeon/assistant-pane
  (:use #:cl)
  (:local-nicknames (#:spin #:spinneret)
                    (#:out #:hyperion/output)
                    (#:pane #:hyperion/kit/pane)
                    (#:chat #:praxeon/chat-ui))
  (:import-from #:praxeon/assistant #:%check-personas #:%prefix-p)
  (:import-from #:parenscript #:chain #:@ #:create #:new)
  (:documentation
   "ASSISTANT-PANE, the assistant's chat in a pane that docks, floats and minimizes, with a
    persona picker, and its stylesheet and script.")
  (:export #:assistant-pane #:assistant-pane-css #:assistant-pane-js #:+assistant-pane-texts+))

(in-package #:praxeon/assistant-pane)

(defparameter +assistant-pane-texts+
  '(:persona "Assistant" :waiting "{name} is waiting for an answer." :option-waiting "{name} (waiting)"
    :check "Check again" :checking "Checking…"
    :not-installed "The assistant's program is not installed on this computer."
    :logged-out "The assistant's program is not signed in."
    :offline "The assistant is off because the app is in offline mode."
    :usage-limit "The usage limit is reached. It resets at {time}."
    :vendor-consent-needed "The assistant needs your consent to use another provider."
    :billing-consent-needed "The assistant needs your consent to use a provider that charges for each use.")
  "The words this file adds to the pane's and the chat's, as a plist. :PERSONA names the picker for
screen readers. :WAITING and :OPTION-WAITING have {name} where the persona's name goes, and
:USAGE-LIMIT has {time}. :CHECKING is shown while the state is asked for again. The rest are what is shown for each of the status route's states; an empty
string shows nothing for that state.")

(defparameter +status-states+
  '(:not-installed :logged-out :offline :usage-limit :vendor-consent-needed :billing-consent-needed)
  "The status route's states that are shown. \"ready\" and \"unknown\" show nothing.")

(defun %check-texts (texts)
  (unless (and (listp texts) (evenp (length texts))
               (loop for (k v) on texts by #'cddr
                     always (and (getf +assistant-pane-texts+ k) (stringp v))))
    (error "praxeon/assistant-pane: :ASSISTANT-TEXTS must be a plist of strings with keys from ~S, not ~S."
           (loop for k in +assistant-pane-texts+ by #'cddr collect k) texts)))

(defun %initials (persona)
  "What stands for PERSONA when the app draws no icon: its initials, or its name's first letter."
  (or (getf persona :initials) (string-upcase (subseq (getf persona :name) 0 1))))

(defun %picker (personas shown icon text)
  "The active persona's mark, and the picker when there is more than one."
  (flet ((shown-p (p) (eq p shown)))
    (spin:with-html
      (:div :class "px-assistant-picker" :data-px-assistant-picker "true"
        (dolist (p personas)
          (:span :class "px-assistant-mark" :aria-hidden "true"
                 :data-px-persona-mark (getf p :id) :hidden (not (shown-p p))
            (if (and icon (getf p :icon))
                (progn (funcall icon (getf p :icon)) nil)
                (%initials p))))
        (if (rest personas)
            (:select :class "px-assistant-select" :aria-label (funcall text :persona)
                     ;; A browser puts back an old choice when it reloads a page.
                     :autocomplete "off"
              (dolist (p personas)
                (:option :value (getf p :id) :title (getf p :title) :selected (shown-p p)
                         :data-name (getf p :name)
                  (getf p :name))))
            (:span :class "px-assistant-name" (getf shown :name)))))))

(defun %chats (prefix personas shown labels markdown csrf-token status text)
  (spin:with-html
    (:div :class "px-assistant" :data-px-assistant prefix
          :data-status (when status "true")
          :data-waiting-text (funcall text :waiting)
          :data-option-waiting-text (funcall text :option-waiting)
      (:div :class "px-assistant-line px-assistant-state" :hidden t
            :data-checking (funcall text :checking)
        (:span :role "status")
        (:button :type "button" :class "px-assistant-check" (funcall text :check))
        ;; Data for the script, not shown.
        (dolist (state +status-states+)
          (:span :hidden t :data-state (string-downcase state) :data-words (funcall text state))))
      (:div :class "px-assistant-line px-assistant-waiting" :role "status" :hidden t)
      (dolist (p personas)
        (let ((html (chat:chat-fragment :api (format nil "~A/p/~A" prefix (getf p :id))
                                        :labels labels :markdown markdown
                                        :csrf-token csrf-token)))
          (:div :class "px-assistant-persona" :data-px-persona (getf p :id)
                :data-name (getf p :name) :data-accent (getf p :accent)
                :hidden (not (eq p shown))
            (if (eq p shown)
                (:raw html)
                (:template (:raw html)))))))))

(defun assistant-pane (id title &rest pane-options
                       &key prefix personas persona icon header labels markdown
                            (csrf-token (hyperion/csrf:current-token))
                            (status t) assistant-texts
                       &allow-other-keys)
  "Write the assistant's chat into SPINNERET:*HTML*, in a pane named ID with the title TITLE. Put
it at the end of the page's <body>, with ASSISTANT-PANE-CSS in a <style> element, the stylesheet
of `hyperion/assets' :KIT, and ASSISTANT-PANE-JS in one <script> after it. The keys that are not
listed here go to `hyperion/kit/pane:pane': :POSTURES, :POSTURE, :SAVED, :DOCK-ID, the sizes,
:LAUNCHER-LABEL, :LAUNCHER-ICON, :FOOTER, :TEXTS, :NONCE and the rest. :BODY, :FOCUS and
:ATTENTION are this function's own.

PREFIX is the prefix of the `praxeon/assistant' that serves the conversations, such as
\"/assistant\". PERSONAS is the list of personas to offer, as `make-assistant' takes it: at least
one, each a plist with :ID, :NAME, :ACCENT and one of :ICON and :INITIALS. An app whose assistant
has a function there calls it for the request being answered, so that the two agree. PERSONA is
the id of the one to show first, such as the one the app saved from the last assistant:persona
event; one that is not in the list is ignored, and the first is shown.

ICON is a function of a persona's :ICON, its icon's name, that writes the icon. Without it a
persona with an icon shows the first letter of its name. HEADER is a function that writes what the
app wants in the pane's header, after the picker.

LABELS replaces words of the chat, as `praxeon/chat-ui:chat-fragment' takes it, and ASSISTANT-TEXTS
any of +ASSISTANT-PANE-TEXTS+. MARKDOWN, when true, shows every persona's finished replies formatted,
as CHAT-FRAGMENT does with its :MARKDOWN; the default shows them as text. CSRF-TOKEN is as
CHAT-FRAGMENT takes it. STATUS NIL leaves the backend's state out, for an assistant with no :BACKEND."
  (unless (%prefix-p prefix)
    (error "praxeon/assistant-pane: :PREFIX must be the assistant's prefix, such as \"/assistant\", not ~S." prefix))
  (%check-personas personas)
  (unless personas (error "praxeon/assistant-pane: :PERSONAS must have at least one persona."))
  (check-type icon (or null function))
  (check-type header (or null function))
  (%check-texts assistant-texts)
  (dolist (k '(:body :focus :attention))
    (when (loop for key in pane-options by #'cddr thereis (eq key k))
      (error "praxeon/assistant-pane: ~S is set by ASSISTANT-PANE and cannot be passed." k)))
  (let ((shown (or (find persona personas :key (lambda (p) (getf p :id)) :test #'equal)
                   (first personas))))
    (flet ((text (key) (or (getf assistant-texts key) (getf +assistant-pane-texts+ key))))
      (apply #'pane:pane id title
             :body (lambda ()
                     (%chats prefix personas shown labels markdown csrf-token status
                             #'text))
             :header (lambda ()
                       (%picker personas shown icon #'text)
                       (when header (funcall header)))
             ;; The first chat in the page can be a hidden one.
             :focus "[data-px-persona]:not([hidden]) .px-chat-input"
             :attention ".px-chat-approval-open, .px-assistant-option-waiting"
             (loop for (k v) on pane-options by #'cddr
                   unless (member k '(:prefix :personas :persona :icon :header :labels :markdown
                                      :csrf-token :status :assistant-texts))
                     append (list k v))))))

(defun assistant-pane-css ()
  "The stylesheet for the assistant in its pane, with CHAT-FRAGMENT-CSS in it. The pane's own is in
`hyperion/assets' :KIT. Every selector starts with .px-assistant or .px-chat. The chat is themed
with the --px-chat-* properties and the pane with --hy-pane-*, except that --px-chat-accent and
--px-chat-accent-text come from each persona's :ACCENT."
  (concatenate
   'string
   (chat:chat-fragment-css)
   ".px-assistant{display:flex;flex-direction:column;height:100%;min-height:0}"
   ".px-assistant [hidden],.px-assistant-picker [hidden]{display:none!important}"
   ".px-assistant .px-assistant-persona{flex:1 1 auto;min-height:0}"
   ".px-assistant .px-assistant-line{flex:0 0 auto;display:flex;flex-wrap:wrap;align-items:center;"
   "gap:.5rem;padding:.5rem .75rem;font-size:.875em;"
   "border-bottom:1px solid var(--px-chat-border,var(--bulma-border,#dbdbdb))}"
   ".px-assistant .px-assistant-check{margin:0;padding:.15rem .5rem;font:inherit;color:inherit;"
   "cursor:pointer;background:transparent;border-radius:var(--px-chat-radius,var(--bulma-radius,.375rem));"
   "border:1px solid var(--px-chat-border,var(--bulma-border,#dbdbdb))}"
   ;; Who wrote a reply. The name is a string that the script puts in the property.
   ".px-assistant .px-chat-reply::before{content:var(--px-assistant-name,\"\");display:block;"
   "font-size:.8em;font-weight:600;opacity:.8}"
   ".px-assistant-picker{display:flex;align-items:center;gap:.4rem;min-width:0}"
   ".px-assistant-picker .px-assistant-mark{flex:0 0 auto;display:inline-flex;align-items:center;"
   "justify-content:center;width:1.75em;height:1.75em;overflow:hidden;border-radius:50%;"
   "font-size:.8em;font-weight:600;color:var(--px-chat-accent-text,inherit);"
   "background:var(--px-chat-accent,transparent)}"
   ".px-assistant-picker .px-assistant-select{min-width:0;max-width:10rem;margin:0;padding:.15rem .25rem;"
   "font:inherit;color:inherit;background:var(--hy-pane-bg,var(--bulma-scheme-main,Canvas));"
   "border-radius:var(--px-chat-radius,var(--bulma-radius,.375rem));"
   "border:1px solid var(--px-chat-border,var(--bulma-border,#dbdbdb))}"
   ".px-assistant-picker .px-assistant-name{overflow:hidden;text-overflow:ellipsis;white-space:nowrap}"))

(defun %assistant-js ()
  (out:js-string
   '(funcall
     (lambda ()
      (let ((start
             (lambda (root)
               (when (and root (not (@ root px-assistant-started)))
                 (setf (@ root px-assistant-started) t)
                 (let* ((pane (chain root (closest "[data-hy-pane]")))
                        (prefix (chain root (get-attribute "data-px-assistant")))
                        (picker (chain pane (query-selector "[data-px-assistant-picker]")))
                        (select (chain picker (query-selector "select")))
                        (chats (chain *array (from (chain root (query-selector-all "[data-px-persona]")))))
                        (state (chain root (query-selector ".px-assistant-state")))
                        (says (chain state (query-selector "[role=status]")))
                        (waiting (chain root (query-selector ".px-assistant-waiting")))
                        (asked false)
                        (watcher nil)
                        (sizes nil)
                        (logs (array))
                        (answer nil)
                        (number 0))
                   (labels ((attr (el name) (chain el (get-attribute name)))
                            (put-name (text name) (chain text (split "{name}") (join name)))
                            ;; Black or white, whichever has the more contrast with the colour.
                            (text-on (accent)
                              (let* ((part (lambda (at)
                                             (let ((c (/ (parse-int (chain accent (substr at 2)) 16) 255)))
                                               (if (<= c 0.04045)
                                                   (/ c 12.92)
                                                   (expt (/ (+ c 0.055) 1.055) 2.4)))))
                                     (light (+ (* 0.2126 (funcall part 1)) (* 0.7152 (funcall part 3))
                                               (* 0.0722 (funcall part 5)))))
                                (if (> light 0.179) "#000" "#fff")))
                            (colour (el accent)
                              (chain el style (set-property "--px-chat-accent" accent))
                              (chain el style (set-property "--px-chat-accent-text" (text-on accent))))
                            (show-state (j)
                              (let* ((key (if j (@ j state) ""))
                                     (words (chain state (query-selector
                                                          (+ "[data-state=\"" key "\"]"))))
                                     (text (if words (attr words "data-words") "")))
                                (when (and j (@ j resets_at))
                                  (let ((at (new (*date (* 1000 (@ j resets_at)))))
                                        (today (chain (new (*date)) (to-date-string))))
                                    (setf text
                                          (chain text (split "{time}")
                                                 (join (if (= (chain at (to-date-string)) today)
                                                           (chain at (to-locale-time-string
                                                                      (array) (create hour "numeric" minute "2-digit")))
                                                           (chain at (to-locale-string))))))))
                                ;; The button goes with the line, so focus goes to the message box.
                                (when (and (not text) (chain state (contains (@ document active-element))))
                                  (let ((input (chain root (query-selector
                                                            "[data-px-persona]:not([hidden]) .px-chat-input"))))
                                    (when input (chain input (focus)))))
                                (setf (@ says text-content) text
                                      (@ state hidden) (not text))))
                            ;; ?check=1 asks the assistant to look at its backend, which it does at
                            ;; most once in 30 seconds. Only the newest request's answer is shown. One
                            ;; that fails changes nothing; the chat says that the server cannot be
                            ;; reached. PRESSED is true for the button: the line then says for half a
                            ;; second or more that it is checking, so an answer that is the same as
                            ;; before can be told from a button that did nothing.
                            (ask-state (pressed)
                              (when (attr root "data-status")
                                (setf number (+ number 1))
                                (let* ((mine number)
                                       (since (chain *date (now)))
                                       (done (lambda (j)
                                               (set-timeout
                                                (lambda ()
                                                  (when (= mine number)
                                                    (when j (setf answer j))
                                                    (show-state answer)))
                                                (if pressed
                                                    (chain *math (max 0 (- (+ since 500) (chain *date (now)))))
                                                    0)))))
                                  (when pressed (setf (@ says text-content) (attr state "data-checking")))
                                  (chain (fetch (+ prefix "/status?check=1")
                                                (create credentials "same-origin"
                                                        headers (create "Accept" "application/json")))
                                         (then (lambda (r) (if (@ r ok) (chain r (json)) nil)))
                                         (then done (lambda () (funcall done nil)))))))
                            (first-check ()
                              (unless (or asked (= (attr pane "data-shown") "minimized"))
                                (setf asked t)
                                (ask-state false)))
                            ;; Scroll LOG, which has just come into sight, to what matters in it.
                            (bring (log)
                              (let ((card (open-question log)))
                                (setf (@ log scroll-top)
                                      (cond (card
                                             (let* ((a (chain log (get-bounding-client-rect)))
                                                    (b (chain card (get-bounding-client-rect)))
                                                    (above (+ (@ log scroll-top) (- (@ b top) (@ a top)))))
                                               ;; All of the card, or as much as fits from its top.
                                               (if (> (@ b height) (@ a height))
                                                   above
                                                   (- (+ above (@ b height)) (@ a height)))))
                                            ((@ log px-left-end) (@ log scroll-height))
                                            (t (@ log px-left-top))))))
                            ;; Note where LOG is scrolled to, if it is in sight. One that was at its end
                            ;; and has not been scrolled since still counts as there when its box got
                            ;; smaller. Until BRING has run for a log that is shown again, where it is
                            ;; says nothing.
                            (note-place (log)
                              (when (and (> (@ log client-height) 0) (not (@ log px-unseen)))
                                (let ((top (@ log scroll-top)))
                                  (setf (@ log px-left-end)
                                        (or (>= (+ top (@ log client-height) 2) (@ log scroll-height))
                                            (and (@ log px-left-end) (= top (@ log px-left-top))))
                                        (@ log px-left-top) top))))
                            ;; LOG is out of sight. Observed anew, its size is reported when it is shown
                            ;; even if the page was not drawn in between.
                            (lose (log)
                              (setf (@ log px-unseen) t)
                              (chain sizes (unobserve log))
                              (chain sizes (observe log)))
                            ;; LOG may have come into sight.
                            (regain (log)
                              (when (and (@ log px-unseen) (> (@ log client-height) 0))
                                (bring log)
                                (setf (@ log px-unseen) false)
                                (note-place log)))
                            ;; Watch LOG for a question, a note or a reply, and for being shown.
                            (follow (log)
                              (setf (@ log px-left-end) t
                                    (@ log px-left-top) 0
                                    (@ log px-unseen) (= (@ log client-height) 0))
                              (chain logs (push log))
                              (chain log (add-event-listener "scroll" (lambda () (note-place log))))
                              (chain sizes (observe log))
                              (chain watcher (observe log (create child-list t subtree t attributes t
                                                                  attribute-filter (array "class")))))
                            (open-question (chat)
                              (chain chat (query-selector ".px-chat-approval-open")))
                            (mark ()
                              (let ((names (array)))
                                (chain chats
                                       (for-each
                                        (lambda (chat at)
                                          (let ((asks (and (open-question chat) true))
                                                (name (attr chat "data-name")))
                                            (when (and asks (@ chat hidden)) (chain names (push name)))
                                            (when select
                                              (let ((option (aref (@ select options) at))
                                                    (text (if asks
                                                              (put-name (attr root "data-option-waiting-text") name)
                                                              name)))
                                                ;; Only a change is written, because the pane watches the page.
                                                (unless (= (@ option text) text)
                                                  (setf (@ option text) text)
                                                  (chain option class-list
                                                         (toggle "px-assistant-option-waiting" asks)))))))))
                                (let ((text (if (> (@ names length) 0)
                                                (put-name (attr root "data-waiting-text")
                                                          (chain names (join ", ")))
                                                "")))
                                  (unless (= (@ waiting text-content) text)
                                    (setf (@ waiting text-content) text
                                          (@ waiting hidden) (not text))))))
                            (show (id)
                              (chain logs (for-each note-place))
                              (chain chats
                                     (for-each
                                      (lambda (chat)
                                        (let ((shown (= (attr chat "data-px-persona") id))
                                              (held (chain chat (query-selector "template"))))
                                          (when shown
                                            (when held
                                              (chain chat (append-child (chain document (import-node (@ held content) t))))
                                              (chain held (remove)))
                                            (colour picker (attr chat "data-accent")))
                                          (setf (@ chat hidden) (not shown))
                                          (when (and shown held)
                                            (chain window (px-chat-start (chain chat (query-selector ".px-chat"))))
                                            (follow (chain chat (query-selector ".px-chat-log"))))))))
                              (chain picker (query-selector-all "[data-px-persona-mark]")
                                     (for-each (lambda (el)
                                                 (setf (@ el hidden)
                                                       (not (= (attr el "data-px-persona-mark") id))))))
                              (chain logs
                                     (for-each
                                      (lambda (log)
                                        (if (= (@ log client-height) 0) (lose log) (regain log)))))
                              (mark))
                            (changed (records)
                              (chain logs
                                     (for-each
                                      (lambda (log)
                                        (if (> (@ log client-height) 0)
                                            (note-place log)
                                            (unless (@ log px-unseen) (lose log))))))
                              ;; A turn that ended without a reply leaves a note.
                              (when (chain records
                                           (some (lambda (r)
                                                   (chain *array (from (@ r added-nodes))
                                                          (some (lambda (n)
                                                                  (and (@ n class-list)
                                                                       (or (chain n class-list (contains "px-chat-note"))
                                                                           (and (not (@ state hidden))
                                                                                (chain n class-list
                                                                                       (contains "px-chat-reply")))))))))))
                                (ask-state false))
                              (mark)))
                     (progn
                       (setf watcher (new (*mutation-observer changed))
                             sizes (new (*resize-observer
                                         (lambda (entries)
                                           (chain entries
                                                  (for-each
                                                   (lambda (entry)
                                                     (let ((log (@ entry target)))
                                                       (if (= (@ log client-height) 0)
                                                           (setf (@ log px-unseen) t)
                                                           (regain log))))))))))
                       (chain chats
                              (for-each
                               (lambda (chat)
                                 (let ((log (chain chat (query-selector ".px-chat-log"))))
                                   (colour chat (attr chat "data-accent"))
                                   (chain chat style
                                          (set-property "--px-assistant-name"
                                                        (chain *json* (stringify (attr chat "data-name")))))
                                   (when log
                                     (colour picker (attr chat "data-accent"))
                                     ;; Already started, unless the pane was put in the page later.
                                     (chain window (px-chat-start (chain chat (query-selector ".px-chat"))))
                                     (follow log))))))
                       (when select
                         (chain select
                                (add-event-listener
                                 "change"
                                 (lambda ()
                                   (show (@ select value))
                                   (chain pane (dispatch-event
                                                (new (*custom-event "assistant:persona"
                                                                    (create bubbles t
                                                                            detail (create id (@ select value)))))))))))
                       (chain state (query-selector "button")
                              (add-event-listener "click" (lambda () (ask-state t))))
                       ;; Not every opening of the pane dispatches pane:change.
                       (chain (new (*mutation-observer first-check))
                              (observe pane (create attributes t attribute-filter (array "data-shown"))))
                       (mark)
                       (first-check))))))))
        (setf (@ window px-assistant-start) start)
        (chain document (query-selector-all "[data-px-assistant]") (for-each start)))))))

(defun assistant-pane-js ()
  "The script for the assistant in its pane, with PANE-JS and CHAT-FRAGMENT-JS in it, so a page needs
only this one, after the pane. window.pxAssistantStart(ELEMENT) starts one put in the page later,
ELEMENT being the one with data-px-assistant."
  (format nil "~A;~%~A;~%~A;" (pane:pane-js) (chat:chat-fragment-js) (%assistant-js)))
