;;;; assistant-pane-tests.lisp --- the assistant's chat in a pane, with a persona picker (#1544)
;;;;
;;;; The first tests read the markup and what ASSISTANT-PANE refuses. The browser tests serve
;;;; praxeon/examples/assistant-pane, and a page whose turns fail, and drive them in a headless
;;;; Chrome or Edge, with the helpers of chat-fragment-tests. They SKIP when no browser is found,
;;;; and FAIL instead when OURANOS_REQUIRE_BROWSER=1.

(cl:in-package #:praxeon/web/tests)

(in-suite praxeon-web)

(defparameter +pane-personas+
  '((:id "lead" :name "Lead \"one\"" :accent "#102030" :initials "L")
    (:id "critic" :name "Critic" :title "Finds faults" :accent "#ffee99" :icon "eye")))

(defun %assistant-html (&rest keys)
  "The pane's markup, with no line breaks put in it."
  (let ((*print-pretty* nil))
    (spinneret:with-html-string
      (apply #'praxeon/assistant-pane:assistant-pane "helper" "Helper"
             (append keys (list :prefix "/assistant" :personas +pane-personas+ :csrf-token nil))))))

(defun %times (part text)
  (loop with start = 0
        for at = (search part text :start2 start)
        while at count t do (setf start (+ at (length part)))))

(test the-assistant-pane-shows-one-persona-and-keeps-the-others-aside
  (let ((html (%assistant-html)))
    ;; Lead's chat is in the page, and Critic's in a template, where the script finds no chat.
    (is (= 1 (%times "<template><div class=px-chat" html)))
    (is (search "data-px-chat-api=\"/assistant/p/lead\"" html))
    (is (search "data-px-chat-api=\"/assistant/p/critic\"" html))
    (is (search "aria-label=Assistant" html) "the picker has no name")
    (is (search "Lead &quot;one&quot;" html) "a persona's name is not escaped in its attribute"))
  ;; The one the app saved is first, and one that is not in the list is ignored.
  (flet ((first-shown (html)
           (cond ((search "value=critic title=\"Finds faults\" selected" html) "critic")
                 ((search "value=lead selected" html) "lead"))))
    (is (equal "lead" (first-shown (%assistant-html))))
    (is (equal "critic" (first-shown (%assistant-html :persona "critic"))))
    (is (equal "lead" (first-shown (%assistant-html :persona "nobody"))))
    (is (equal "lead" (first-shown (%assistant-html :persona 7))))))

(test the-assistant-pane-takes-the-app-s-words-icons-and-pane-options
  (let ((html (%assistant-html :persona "critic"
                               :icon (lambda (name) (spinneret:with-html (:b :class "drawn" name)))
                               :header (lambda () (spinneret:with-html (:i "extra")))
                               :footer (lambda () (spinneret:with-html (:u "foot")))
                               :labels '(:send "Ask")
                               :assistant-texts '(:logged-out "Run the sign-in." :persona "Who answers")
                               :posture :minimized :launcher-label "Open help"
                               :texts '(:float "Undock"))))
    (dolist (part '("<b class=drawn>eye</b>" "<i>extra</i>" "<u>foot</u>" ">Ask</button>"
                    "data-words=\"Run the sign-in.\"" "aria-label=\"Who answers\"" "aria-label=\"Open help\"" "Undock"
                    "data-posture=minimized"))
      (is (search part html) "~S is not in the page" part)))
  ;; Without :ICON, a persona with an icon has its name's first letter.
  (is (search ">C</span>" (%assistant-html)))
  ;; With one persona there is nothing to pick.
  (let ((html (%assistant-html :personas (list (first +pane-personas+)))))
    (is (null (search "<select" html)))
    (is (search "class=px-assistant-name" html)))
  (is (search "data-status=true" (%assistant-html)))
  (is (null (search "data-status" (%assistant-html :status nil))))
  ;; Every persona's chat is told to format replies, or none is (#1654).
  (is (= (length +pane-personas+) (%times "data-px-chat-markdown=true" (%assistant-html :markdown t))))
  (is (null (search "data-px-chat-markdown" (%assistant-html))))
  (is (null (search "data-px-chat-markdown" (%assistant-html :markdown nil)))))

(test the-assistant-pane-refuses-what-it-cannot-use
  (dolist (keys (list '(:prefix "assistant") '(:prefix "//other") '(:prefix "/a/")
                      '(:personas ()) '(:personas ((:id "x" :name "X")))
                      (list :personas (list (first +pane-personas+) (first +pane-personas+)))
                      '(:assistant-texts (:nope "x")) '(:assistant-texts (:check 1))
                      '(:focus "#x") '(:attention ".x") (list :body #'identity)
                      '(:labels (:nope "x")) '(:postures (:minimized)) '(:nope 1)))
    (signals error (apply #'%assistant-html keys))))

(test the-assistant-pane-s-stylesheet-styles-only-the-assistant
  (dolist (s (%css-selectors (praxeon/assistant-pane:assistant-pane-css)))
    (is (or (%inside-fragment-p s) (eql 0 (search ".px-assistant" s)))
        "a selector that reaches outside the assistant: ~S" s)))

;;; --- in a browser -------------------------------------------------------------------------

(defun %call-with-served-page (what app function)
  "Serve APP and call FUNCTION with a page that shows it, and a function that loads it again."
  (let ((browser-path (%browser-or-skip what)))
    (when browser-path
      (let* ((port nil)
             (handler (hyperion/test-ports:call-with-port
                       (lambda (p)
                         (prog1 (hyperion/server:start app :port p :host "127.0.0.1" :log nil
                                                           :workers 8)
                           (setf port p))))))
        (unwind-protect
             (aion/cdp:with-browser (browser :executable browser-path)
               (let ((page (aion/cdp:new-page browser)))
                 (aion/cdp:set-viewport page 1200 800)
                 (flet ((again (&optional (path "/"))
                          (aion/cdp:navigate page (format nil "http://127.0.0.1:~D~A" port path))))
                   (again)
                   (funcall function page #'again))))
          (ignore-errors (hyperion/server:stop handler)))))))

(defun %pick (page id)
  "Choose the persona ID as a user does: the picker's value changes and it says so."
  (%js-in page (format nil "(s => { s.value = '~A'; s.dispatchEvent(new Event('change', {bubbles: true})); return s.value; })(document.querySelector('.px-assistant-select'))" id)))

(defun %in-persona (id)
  (format nil "[data-px-persona=\"~A\"]" id))

(defun %posture (page)
  (%js-in page "document.querySelector('[data-hy-pane]').dataset.shown"))

(defun %becomes (page selector property value)
  "True once SELECTOR's computed PROPERTY is VALUE. A colour can be on its way there: Bulma's buttons
have a transition."
  (%within page (format nil "getComputedStyle(document.querySelector('~A')).~A === '~A'" selector property value)))

(defun %send-and-then (page id text js)
  "Send TEXT in the chat of persona ID and run JS in the same task of the page, so that nothing the
server answers is shown before JS has run."
  (%js-in page (format nil "(c => { c.querySelector('.px-chat-input').value = '~A'; c.querySelector('.px-chat-form').requestSubmit(); ~A; return true; })(document.querySelector('~A'))"
                       text js (%in-persona id))))

(defun %card-in-sight-p (page)
  "True once the top of the open question, or all of it, is inside its chat's transcript."
  (%within page "(card => { if (!card) return false; const c = card.getBoundingClientRect(), l = card.closest('.px-chat-log').getBoundingClientRect(); return l.height > 0 && c.top >= l.top - 1 && c.top < l.bottom && (c.bottom <= l.bottom + 1 || c.height > l.height); })(document.querySelector('.px-chat-approval-open'))"))

(defun %page-text (page selector)
  (%js-in page (format nil "(document.querySelector('~A') || {}).textContent || ''" selector)))

(test the-example-has-three-states-and-two-personas-that-keep-their-conversations
  (%call-with-served-page
   "the assistant pane's example" (praxeon/examples/assistant-pane:make-app)
   (lambda (page again)
     (is (equal "docked" (%posture page)))
     (is (equal "side" (%js-in page "document.querySelector('[data-hy-pane]').parentNode.id")))
     ;; A turn with the first persona. Its replies carry its name, and its accent takes the text
     ;; colour that can be read on it.
     (%send-in page (%in-persona "guide") "hello")
     (is-true (%shows page (%in-persona "guide") "reply" "You said: hello"))
     (is (equal "\"Guide\"" (%js-in page (format nil "getComputedStyle(document.querySelector('~A .px-chat-reply'), '::before').content" (%in-persona "guide")))))
     (is-true (%becomes page "[data-px-persona=guide] .px-chat-send" "backgroundColor" "rgb(31, 111, 92)"))
     (is-true (%becomes page "[data-px-persona=guide] .px-chat-send" "color" "rgb(255, 255, 255)"))
     (is-true (%becomes page ".px-assistant-mark:not([hidden])" "backgroundColor" "rgb(31, 111, 92)"))
     ;; What is being written stays with the persona it is for.
     (aion/cdp:type-text page (format nil "~A .px-chat-input" (%in-persona "guide")) "not sent yet")
     (is (eql 1 (%js-in page "document.querySelectorAll('.px-chat').length"))
         "the other persona's chat was started before it was chosen")
     (%js-in page "window.picked = []; document.addEventListener('assistant:persona', e => window.picked.push(e.detail.id)); true")
     (is (equal "editor" (%pick page "editor")))
     (is (equal '("editor") (coerce (%js-in page "window.picked") 'list)))
     (is (equal "none" (%style page (%in-persona "guide") "display")))
     (is (equal "E" (%page-text page ".px-assistant-mark:not([hidden])")))
     (is-true (%becomes page "[data-px-persona=editor] .px-chat-send" "color" "rgb(0, 0, 0)"))
     (is (null (search "hello" (%page-text page (format nil "~A .px-chat-log" (%in-persona "editor")))))
         "the two personas share a conversation")
     ;; Editor asks before it publishes. Shown, its card says so and there is no line above it.
     (%send-in page (%in-persona "editor") "a notice")
     (is-true (%within page "document.querySelector('.px-chat-approval-open')"))
     (is (equal "none" (%style page ".px-assistant-waiting" "display")))
     ;; Not shown, a line and the picker name it.
     (%pick page "guide")
     (is-true (%within page "document.querySelector('.px-assistant-waiting').textContent === 'Editor is waiting for an answer.'"))
     (is (not (equal "none" (%style page ".px-assistant-waiting" "display"))))
     (is (equal "Editor (waiting)" (%js-in page "document.querySelector('.px-assistant-select').options[1].text")))
     (is (equal "not sent yet" (%js-in page (format nil "document.querySelector('~A .px-chat-input').value" (%in-persona "guide")))))
     ;; Minimized, the launcher says something is waiting, though Guide is the one shown.
     (aion/cdp:click page "[data-hy-pane-minimize]")
     (is (equal "minimized" (%posture page)))
     (is-true (%within page "document.getElementById('assistant-launcher').dataset.waiting === 'true'"))
     ;; Opened, the message box of the persona that is shown has the focus.
     (aion/cdp:click page "#assistant-launcher")
     (is (equal "docked" (%posture page)))
     (is-true (%js-in page (format nil "document.activeElement === document.querySelector('~A .px-chat-input')" (%in-persona "guide"))))
     ;; Answered, nothing waits any more.
     (%pick page "editor")
     (%press page (%in-persona "editor") "allow")
     (is-true (%shows page (%in-persona "editor") "reply" "It is published."))
     (%pick page "guide")
     (is (equal "Editor" (%js-in page "document.querySelector('.px-assistant-select').options[1].text")))
     (is (equal "none" (%style page ".px-assistant-waiting" "display")))
     ;; Moving the pane keeps the picker's choice and both chats.
     (%pick page "editor")
     (aion/cdp:click page "[data-hy-pane-toggle]")
     (is (equal "floating" (%posture page)))
     (is (equal "editor" (%js-in page "document.querySelector('.px-assistant-select').value")))
     (is-true (%js-in page "(r => r.bottom <= document.querySelector('[data-hy-pane]').getBoundingClientRect().bottom + 1)(document.querySelector('[data-px-persona=editor] .px-chat-form').getBoundingClientRect())")
              "the message box is outside the floating pane")
     (is-true (%js-in page "(p => [...document.querySelectorAll('.hy-pane-control, .px-assistant-select')].every(e => { const r = e.getBoundingClientRect(); return r.width > 20 && r.left >= p.left && r.right <= p.right; }))(document.querySelector('[data-hy-pane]').getBoundingClientRect())")
              "the picker or a button is outside the floating pane's header")
     ;; The example saved the place and the persona, so a new load has both.
     (is-true (%within page "fetch('/').then(r => r.text()).then(t => /data-posture=floating/.test(t) && /value=editor[^>]*selected/.test(t))"))
     (funcall again)
     (is (equal "floating" (%posture page)))
     (is (equal "editor" (%js-in page "document.querySelector('.px-assistant-select').value")))
     (is-true (%shows page (%in-persona "editor") "reply" "It is published."))
     (is (eql 1 (%js-in page "document.querySelectorAll('.px-chat').length"))))))

(test a-chat-that-comes-into-sight-shows-its-question
  "A chat that is not displayed cannot scroll. A question arrives in one whose transcript is longer
than its box, while another persona is shown, and again while the side panel is hidden."
  (%call-with-served-page
   "the assistant pane's scrolling" (praxeon/examples/assistant-pane:make-app)
   (lambda (page again)
     (declare (ignore again))
     (aion/cdp:set-viewport page 1200 380)
     (let ((log "document.querySelector('[data-px-persona=editor] .px-chat-log')")
           (guide "document.querySelector('[data-px-persona=guide] .px-chat-log')")
           (pick "(s => { s.value = 'guide'; s.dispatchEvent(new Event('change', {bubbles: true})); })(document.querySelector('.px-assistant-select'))"))
       (flet ((fill-log (log)
                (%js-in page (format nil "(l => { const d = document.createElement('div'); d.style.cssText = 'height: 900px; flex: none'; l.prepend(d); l.scrollTop = 1e6; return true; })(~A)" log))
                (is-true (%within page (format nil "~A.scrollTop > 500 && ~A.pxLeftTop > 500" log log))))
              (allow (turn)
                (is-true (%within page "document.querySelector('.px-chat-approval-open')"))
                (%press page (%in-persona "editor") "allow")
                (is-true (%within page (format nil "document.querySelectorAll('[data-px-persona=editor] .px-chat-reply:not(.px-chat-draft)').length === ~D" turn)))))
         ;; A chat that was at its end is at its end, with the reply that came while it was hidden. A
         ;; turn first, because the chat empties its transcript when it gets its conversation.
         (%send-in page (%in-persona "guide") "first")
         (is-true (%shows page (%in-persona "guide") "reply" "You said: first"))
         (fill-log guide)
         (%send-and-then page "guide" "second" "(s => { s.value = 'editor'; s.dispatchEvent(new Event('change', {bubbles: true})); })(document.querySelector('.px-assistant-select'))")
         (is-true (%shows page (%in-persona "guide") "reply" "You said: second"))
         (%pick page "guide")
         (is-true (%within page (format nil "(l => l.clientHeight > 0 && l.scrollTop + l.clientHeight >= l.scrollHeight - 2)(~A)" guide))
                  "the chat is not at its end")
         (%pick page "editor")
         (%send-in page (%in-persona "editor") "zero")
         (allow 1)
         (fill-log log)
         ;; Behind another persona.
         (%send-and-then page "editor" "one" pick)
         (is-true (%within page "document.querySelector('.px-assistant-waiting').textContent === 'Editor is waiting for an answer.'"))
         (%pick page "editor")
         (is-true (%card-in-sight-p page) "the question is out of sight after its persona was chosen")
         (allow 2)
         ;; In a side panel that is hidden.
         (%send-and-then page "editor" "two" "document.getElementById('side').style.display = 'none'")
         (is-true (%within page "document.querySelector('.px-chat-approval-open')"))
         (%js-in page "document.getElementById('side').style.display = '', true")
         (is-true (%card-in-sight-p page) "the question is out of sight after the panel was shown")
         (allow 3)
         ;; A chat the user scrolled up in is where they left it.
         (%js-in page (format nil "~A.scrollTop = 120, true" log))
         (is-true (%within page (format nil "~A.pxLeftTop === 120" log)))
         (%pick page "guide")
         (%pick page "editor")
         (is-true (%within page (format nil "~A.scrollTop === 120" log))))))))

(test a-chat-is-at-its-end-when-it-was-hidden-before-the-page-was-drawn
  "The browser reports a scroll, and that an element was hidden, when it next draws the page. Here a
reply comes and the chat is hidden, or hidden and shown, before that (#1656)."
  (%call-with-served-page
   "the assistant pane's scrolling between two frames" (praxeon/examples/assistant-pane:make-app)
   (lambda (page again)
     (declare (ignore again))
     (aion/cdp:set-viewport page 1200 380)
     (let ((log "document.querySelector('[data-px-persona=guide] .px-chat-log')"))
       (labels ((in-chat (&rest steps)
                  (%js-in page (format nil "(l => { ~{~A; ~}return true; })(~A)" steps log)))
                (pick (id)
                  (format nil "(s => { s.value = '~A'; s.dispatchEvent(new Event('change', {bubbles: true})); })(document.querySelector('.px-assistant-select'))" id))
                (side (display)
                  (format nil "document.getElementById('side').style.display = '~A'" display))
                ;; What the chat does with a reply: it goes in the transcript, which goes to its end.
                (grow (pixels)
                  (format nil "(d => { d.style.cssText = 'height: ~Dpx; flex: none'; l.append(d); l.scrollTop = l.scrollHeight; })(document.createElement('div'))" pixels))
                (hidden-p ()
                  (%within page (format nil "~A.clientHeight === 0 && ~:*~A.pxUnseen" log)))
                ;; Once the script has dealt with the chat being shown, which can be after it is.
                (at-p (place)
                  (%within page (format nil "(l => l.clientHeight > 0 && !l.pxUnseen && ~A)(~A)" place log)))
                (at-end-p () (at-p "l.scrollTop > 500 && l.scrollTop + l.clientHeight >= l.scrollHeight - 2"))
                (scroll-up ()
                  (in-chat "l.scrollTop = 120")
                  (is-true (%within page (format nil "~A.pxLeftTop === 120" log)))))
         (%send-in page (%in-persona "guide") "first")
         ;; Not the draft, after which the chat still writes the reply.
         (is-true (%within page "document.querySelector('[data-px-persona=guide] .px-chat-reply:not(.px-chat-draft)')"))
         (in-chat (grow 900))
         (is-true (at-end-p))
         ;; The other persona's chat is started by its first choice, which takes longer.
         (%pick page "editor")
         (is-true (hidden-p))
         (%pick page "guide")
         (is-true (at-end-p))
         ;; Hidden, a reply, and shown, all before the page is drawn.
         (in-chat (pick "editor") (grow 200) (pick "guide"))
         (is-true (at-end-p) "the chat is above a reply that came while another persona was shown")
         ;; Scrolled up; then a reply, and hidden before the browser reports the scroll.
         (scroll-up)
         (in-chat (grow 200) (pick "editor"))
         (is-true (hidden-p))
         (%pick page "guide")
         (is-true (at-end-p) "the chat is not at the reply that came just before another persona was chosen")
         (scroll-up)
         (in-chat (grow 200) (format nil "queueMicrotask(() => { ~A; })" (side "none")))
         (is-true (hidden-p))
         (in-chat (side ""))
         (is-true (at-end-p) "the chat is not at the reply that came just before the panel was hidden")
         ;; The panel hidden, a reply, and the panel shown, all before the page is drawn.
         (in-chat (side "none") (grow 200) (format nil "queueMicrotask(() => { ~A; })" (side "")))
         (is-true (at-end-p) "the chat is above a reply that came while the panel was hidden")
         ;; With nothing new, it is where the user left it, also when that was not reported yet.
         (in-chat "l.scrollTop = 150" (pick "editor"))
         (is-true (hidden-p))
         (%pick page "guide")
         (is-true (at-p "l.scrollTop === 150") "the chat is not where the user left it"))))))

(test the-example-has-the-pane-or-its-launcher-at-every-width
  "The page hides its side panel in the windows that the pane takes for narrow, and in no other."
  (%call-with-served-page
   "the assistant pane's example on a narrow window" (praxeon/examples/assistant-pane:make-app)
   (lambda (page again)
     (dolist (width '(899 900 901))
       (aion/cdp:set-viewport page width 700)
       (funcall again)
       (is-true (%js-in page "(e => e.getBoundingClientRect().width > 20 && getComputedStyle(e).visibility === 'visible')(document.querySelector('[data-hy-pane]').dataset.shown === 'minimized' ? document.getElementById('assistant-launcher') : document.querySelector('[data-hy-pane]'))")
                "at ~D pixels neither the pane nor its launcher shows" width)
       (is (equal (if (< width 900) "minimized" "docked") (%posture page)))))))

(defun %signed-out-app ()
  "A page with the assistant, whose turns fail as when the backend is signed out, until a message
says \"signed in\"."
  (let ((assistant (praxeon/assistant:make-assistant
                    :prefix "/assistant" :personas +pane-personas+
                    :agent-for (lambda (id) (declare (ignore id)) (quiet-agent))
                    :conversation-key (constantly "me")
                    :classify-error (constantly :logged-out)
                    :responder (lambda (agent message locale)
                                 (declare (ignore agent locale))
                                 (if (string= message "signed in") "welcome" (error "no sign-in")))))
        (assets (hyperion/router:to-app (hyperion/router:router (hyperion/assets:mount)))))
    (praxeon/assistant:wrap-assistant
     assistant
     (lambda (env)
       (if (member (getf env :path-info) '("/" "/later") :test #'string=)
           (list 200 '(:content-type "text/html; charset=utf-8")
                 (list (spinneret:with-html-string
                         (:doctype)
                         (:html
                           (:head (:link :rel "stylesheet" :href (hyperion/assets:url :kit))
                                  (:style (:raw (praxeon/assistant-pane:assistant-pane-css))))
                           (:body
                             (flet ((pane ()
                                      (praxeon/assistant-pane:assistant-pane
                                       "helper" "Helper" :prefix "/assistant" :personas +pane-personas+
                                       :assistant-texts '(:logged-out "Run the sign-in."))))
                               ;; At /later the page's script puts the pane in the page.
                               (if (string= "/" (getf env :path-info))
                                   (pane)
                                   (:template :id "later" (pane))))
                             (:script (:raw (praxeon/assistant-pane:assistant-pane-js))))))))
           (funcall assets env))))))

(test a-turn-that-fails-shows-the-backend-s-state-until-one-succeeds
  (%call-with-served-page
   "the assistant pane's state line" (%signed-out-app)
   (lambda (page again)
     (declare (ignore again))
     (is (equal "none" (%style page ".px-assistant-state" "display")))
     (is (equal "\"Lead \\\"one\\\"\"" (%js-in page "getComputedStyle(document.querySelector('[data-px-persona=lead]')).getPropertyValue('--px-assistant-name')")))
     (%send-in page (%in-persona "lead") "hello")
     (is-true (%within page "document.querySelector('.px-assistant-state [role=status]').textContent === 'Run the sign-in.'")
              "the state was not shown: ~S" (%page-text page ".px-assistant-state [role=status]"))
     (is (not (equal "none" (%style page ".px-assistant-state" "display"))))
     ;; The button shows that it did something, also when the answer is the same.
     (is (equal "Checking…" (%js-in page "document.querySelector('.px-assistant-check').click(), document.querySelector('.px-assistant-state [role=status]').textContent")))
     (is-true (%within page "document.querySelector('.px-assistant-state [role=status]').textContent === 'Run the sign-in.'")
              "the state did not come back after the check")
     (%send-in page (%in-persona "lead") "signed in")
     (is-true (%within page "document.querySelector('.px-assistant-state').hidden")
              "the state stayed after a turn that succeeded"))))

(test the-state-is-asked-for-when-a-phone-s-launcher-opens-the-pane
  "Opening the pane over a narrow page dispatches no pane:change, and the state is shown all the same.
Until then the page does not ask."
  (%call-with-served-page
   "the assistant pane's state on a narrow window" (%signed-out-app)
   (lambda (page again)
     ;; The turn fails in the chat of the other persona, because a note in the chat that is shown asks
     ;; for the state too.
     (%pick page "critic")
     (%send-in page (%in-persona "critic") "hello")
     (is-true (%within page "!document.querySelector('.px-assistant-state').hidden"))
     (aion/cdp:set-viewport page 500 800)
     (funcall again)
     (is (equal "minimized" (%posture page)))
     (sleep 0.5)
     (is-true (%js-in page "document.querySelector('.px-assistant-state').hidden"))
     (aion/cdp:click page "#helper-launcher")
     (is (equal "docked" (%posture page)))
     (is-true (%within page "document.querySelector('.px-assistant-state [role=status]').textContent === 'Run the sign-in.'")
              "the state was not asked for when the pane was opened"))))

(test a-pane-put-in-the-page-later-is-started-by-pxassistantstart
  "The chat that is shown is started too: before, its form was submitted and the page was loaded
again, without the message."
  (%call-with-served-page
   "an assistant pane put in the page later" (%signed-out-app)
   (lambda (page again)
     (funcall again "/later")
     (is (eql 0 (%js-in page "document.querySelectorAll('.px-chat').length")))
     (%js-in page "window.samePage = true, document.body.append(document.getElementById('later').content.cloneNode(true)), window.pxAssistantStart(document.querySelector('[data-px-assistant]')), true")
     (%send-in page (%in-persona "lead") "signed in")
     (is-true (%shows page (%in-persona "lead") "reply" "welcome"))
     (is-true (%js-in page "window.samePage === true") "sending loaded the page again"))))

;;; --- formatted replies (#1654) --------------------------------------------------------------

(defun %formatted-app ()
  "A page with Bulma and the assistant in a side panel, with :MARKDOWN, whose personas repeat what they
are told."
  (let ((assistant (praxeon/assistant:make-assistant
                    :prefix "/assistant" :personas +pane-personas+
                    :agent-for (lambda (id) (declare (ignore id)) (quiet-agent))
                    :conversation-key (constantly "me")
                    :responder (lambda (agent message locale)
                                 (declare (ignore agent locale))
                                 message)))
        (assets (hyperion/router:to-app (hyperion/router:router (hyperion/assets:mount)))))
    (praxeon/assistant:wrap-assistant
     assistant
     (lambda (env)
       (if (string= (getf env :path-info) "/")
           (list 200 '(:content-type "text/html; charset=utf-8")
                 (list (spinneret:with-html-string
                         (:doctype)
                         (:html
                           (:head (:link :rel "stylesheet" :href (hyperion/assets:url :bulma))
                                  (:link :rel "stylesheet" :href (hyperion/assets:url :kit))
                                  (:style (:raw (praxeon/assistant-pane:assistant-pane-css))))
                           (:body
                             (:div :id "side" :style "width:24rem;height:100vh")
                             (praxeon/assistant-pane:assistant-pane
                              "helper" "Helper" :prefix "/assistant" :personas +pane-personas+
                              :dock-id "side" :breakpoint 600 :status nil :markdown t)
                             (:script (:raw (praxeon/assistant-pane:assistant-pane-js))))))))
           (funcall assets env))))))

(defparameter +contrast-script+
  "(root => {
  const ctx = Object.assign(document.createElement('canvas'), {width: 1, height: 1}).getContext('2d', {willReadFrequently: true});
  // The colour that COLOURS, painted in order, one over the other, give.
  const paint = colours => { ctx.clearRect(0, 0, 1, 1); colours.forEach(c => { ctx.fillStyle = c; ctx.fillRect(0, 0, 1, 1); }); return [...ctx.getImageData(0, 0, 1, 1).data].slice(0, 3); };
  const light = c => { const [r, g, b] = c.map(v => (v /= 255) <= 0.04045 ? v / 12.92 : ((v + 0.055) / 1.055) ** 2.4); return 0.2126 * r + 0.7152 * g + 0.0722 * b; };
  return Math.min(...[root, ...root.querySelectorAll('*')].map(e => {
    const behind = [];
    for (let p = e; p; p = p.parentElement) behind.unshift(getComputedStyle(p).backgroundColor);
    behind.unshift('white');
    const a = light(paint(behind)), b = light(paint([...behind, getComputedStyle(e).color]));
    return (Math.max(a, b) + 0.05) / (Math.min(a, b) + 0.05); }));
})(document.querySelector('~A'))"
  "The lowest contrast between the text and the background of an element and of those in it.")

(test the-pane-shows-every-persona-s-finished-replies-formatted-when-asked
  "#1654. A wide table and a long line of code scroll in their own boxes, docked and floating, and the
text can be read in both colour modes."
  (%call-with-served-page
   "the assistant pane's formatted replies" (%formatted-app)
   (lambda (page again)
     (declare (ignore again))
     (flet ((check-width (id where)
              (let ((reply (format nil "~A .px-chat-md" (%in-persona id))))
                (dolist (part '("pre" "table"))
                  (is-true (%within page (format nil "(e => e.clientWidth > 0 && e.scrollWidth > e.clientWidth && ['auto', 'scroll'].includes(getComputedStyle(e).overflowX))(document.querySelector('~A ~A'))" reply part))
                           "~A, ~A's wide ~A does not scroll" where id part))
                (is-true (%js-in page (format nil "(e => e.scrollWidth <= e.clientWidth)(document.querySelector('~A .px-chat-log'))" (%in-persona id)))
                         "~A, ~A's transcript scrolls sideways" where id)
                (is-true (%js-in page (format nil "(e => e.getBoundingClientRect().right <= document.querySelector('[data-hy-pane]').getBoundingClientRect().right)(document.querySelector('~A'))" reply))
                         "~A, ~A's reply is wider than the pane" where id))))
       ;; Critic's chat is put in the page when it is first chosen.
       (dolist (id '("lead" "critic"))
         (%pick page id)
         (is-true (%within page (format nil "document.querySelector('~A .px-chat').pxChatStarted" (%in-persona id))))
         (%js-in page (format nil "(c => { c.querySelector('.px-chat-input').value = ~A; c.querySelector('.px-chat-form').requestSubmit(); return true; })(document.querySelector('~A'))"
                              (com.inuoe.jzon:stringify +markdown-reply+) (%in-persona id)))
         (is-true (%within page (format nil "document.querySelector('~A .px-chat-md strong')" (%in-persona id)))
                  "~A's reply was not formatted" id)
         (check-width id "docked")
         (is (equal (if (string= id "lead") "\"Lead \\\"one\\\"\"" "\"Critic\"")
                    (%js-in page (format nil "getComputedStyle(document.querySelector('~A .px-chat-md'), '::before').content" (%in-persona id))))
             "the formatted reply does not have its persona's name"))
       (let ((reply (format nil "~A .px-chat-md" (%in-persona "critic"))) (backgrounds '()))
         (dolist (theme '("light" "dark"))
           (%js-in page (format nil "document.documentElement.dataset.theme = '~A'" theme))
           (push (%style page reply "backgroundColor") backgrounds)
           (let ((contrast (%js-in page (format nil +contrast-script+ reply))))
             (is (>= contrast 4.5) "the lowest contrast in the ~A mode is ~A" theme contrast)))
         (is (not (equal (first backgrounds) (second backgrounds)))
             "the reply looks the same in both modes: ~S" backgrounds))
       (aion/cdp:click page "[data-hy-pane-toggle]")
       (is (equal "floating" (%posture page)))
       (check-width "critic" "floating")))))
