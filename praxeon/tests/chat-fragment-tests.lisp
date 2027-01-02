;;;; chat-fragment-tests.lisp --- the chat fragment for a host app's own page (#1544)
;;;;
;;;; praxeon/chat-ui's CHAT-FRAGMENT is a chat a host app puts in its own page, styled only through
;;;; custom properties and driven by CHAT-FRAGMENT-JS against praxeon/web's service routes. The
;;;; static tests read the HTML and the stylesheet. The browser test serves a page that loads the
;;;; vendored Bulma, as a host app's page does, with two fragments: #themed, inside an element
;;;; that sets --px-chat-accent and --px-chat-radius, and #plain, inside an element that sets only
;;;; Bulma's own --bulma-radius, as a host that customises Bulma does. Each talks to its own
;;;; praxeon/web app with :SURFACE :SERVICE under a prefix. The whole host, page and services, is
;;;; wrapped in hyperion's WRAP-SESSION and WRAP-CSRF, so every POST the fragment makes has to
;;;; carry the token. The page also has a host rule that gives every button display:inline-flex,
;;;; as Bulma's .button does, to check that the hidden attribute still hides the Stop button. The
;;;; browser test SKIPS when no browser is found, and FAILS instead when OURANOS_REQUIRE_BROWSER=1.

(cl:in-package #:praxeon/web/tests)

(in-suite praxeon-web)

;;; --- the HTML and the stylesheet ---------------------------------------------------------

(defun %css-selectors (css)
  "Each selector in CSS, a stylesheet with no nested blocks and no comments."
  (loop for rule in (uiop:split-string css :separator "}")
        for brace = (position #\{ rule)
        when brace
          append (mapcar (lambda (s) (string-trim " " s))
                         (uiop:split-string (subseq rule 0 brace) :separator ","))))

(defun %inside-fragment-p (selector)
  "True when SELECTOR starts with the compound .px-chat and has no sibling combinator, so that every
element it matches is the fragment or inside it."
  (let ((n (length ".px-chat")))
    (and (eql 0 (search ".px-chat" selector))
         (or (= (length selector) n)
             (member (char selector n) '(#\Space #\. #\[ #\: #\>)))
         (not (find #\~ selector))
         (not (find #\+ selector)))))

(test the-fragment-s-stylesheet-styles-only-the-fragment
  (let ((css (praxeon/chat-ui:chat-fragment-css)))
    (is (plusp (length (%css-selectors css))))
    (dolist (s (%css-selectors css))
      (is (%inside-fragment-p s) "a selector that reaches outside the fragment: ~S" s))
    ;; The check itself refuses what leaves the fragment.
    (dolist (s '(".px-chat ~ p" ".px-chat + p" ".px-chatter" "body .px-chat" ":root" "html"))
      (is (not (%inside-fragment-p s)) "the scoping check accepted ~S" s))
    (is (null (search "@layer" css))
        "a layered rule loses to every unlayered Bulma rule, whatever its specificity")
    (is (null (search "@import" css)))
    (dolist (property '("--px-chat-accent" "--px-chat-radius" "--px-chat-font" "--px-chat-text"
                        "--px-chat-bg" "--px-chat-reply-bg" "--px-chat-border"
                        "--bulma-link" "--bulma-radius" "--bulma-text" "--bulma-border"))
      (is (search (format nil "var(~A" property) css) "the stylesheet does not read ~A" property))))

(defun %class-values (html)
  "The value of every class attribute in HTML, quoted or bare, as Spinneret writes them."
  (loop with start = 0
        for at = (search "class=" html :start2 start)
        while at
        collect (let ((v (+ at (length "class="))))
                  (if (char= (char html v) #\")
                      (subseq html (1+ v) (position #\" html :start (1+ v)))
                      (subseq html v (position-if (lambda (c) (member c '(#\Space #\> #\Newline)))
                                                  html :start v))))
        do (setf start (1+ at))))

(test the-fragment-s-html-has-its-own-classes-and-the-host-s-words
  (let ((html (praxeon/chat-ui:chat-fragment :api "/assistant/p/lead" :id "chat-1"
                                             :labels '(:send "Ask" :stopped "Halted \"now\""))))
    (dolist (part '("class=px-chat " "id=chat-1" "data-px-chat-api=\"/assistant/p/lead\""
                    "class=px-chat-log" "class=px-chat-input" "class=px-chat-send"
                    "class=px-chat-stop" ">Ask</button>" ">Stop</button>"))
      (is (search part html) "~S is not in ~A" part html))
    (is (search "Halted &quot;now&quot;" html) "a label is escaped in its attribute: ~A" html)
    (let ((classes (loop for value in (%class-values html)
                         append (remove "" (uiop:split-string value :separator " ")
                                        :test #'string=))))
      (is (member "px-chat-draft" classes :test #'string=) "the class lists were not read: ~S" classes)
      (dolist (class classes)
        (is (eql 0 (search "px-chat" class)) "the fragment uses a class of its host's, ~S" class)))
    (is (null (search "data-px-chat-csrf" html)) "a token was put in a page rendered with none"))
  (is (search "data-px-chat-csrf=tok" (praxeon/chat-ui:chat-fragment :api "/a" :csrf-token "tok")))
  (signals error (praxeon/chat-ui:chat-fragment :api "/a" :labels '(:nope "x")))
  (signals error (praxeon/chat-ui:chat-fragment :api "/a" :labels '(:send 1)))
  (dolist (api (list nil "" "a" "//example.invalid/a" "/\\example.invalid/a" "https://example.invalid/a"
                    "/" "/a/" (format nil "/~C/example.invalid" #\Tab) (format nil "/a~Cb" #\Newline)
                    (format nil "/a~Cb" (code-char 127))))
    (signals error (praxeon/chat-ui:chat-fragment :api api)))
  ;; The control for the refusals above: the same shapes made valid are accepted.
  (dolist (api '("/a" "/a/b" "/a.b"))
    (is (stringp (praxeon/chat-ui:chat-fragment :api api)))))

(test the-fragment-s-class-reader-sees-quoted-and-bare-lists
  (is (equal '("a" "b c" "d") (%class-values "<p class=a><i class=\"b c\"></i><b class=d>"))))


;;; --- in a browser, on a page with Bulma ---------------------------------------------------

(defparameter +fragment-long-draft+
  (with-output-to-string (s) (loop repeat 400 do (write-string "word " s)))
  "The draft the \"wait\" turn writes: long enough to overflow a 420-pixel fragment many times.")

(defun %fragment-responder (agent message locale)
  "Answers \"echo: MESSAGE\". For \"fail\" it signals an error whose text must not reach the page.
For \"wait\" it writes +FRAGMENT-LONG-DRAFT+ as the reply so far, and runs until the turn is
cancelled, or for 20 seconds, as a turn blocked on a model call would."
  (declare (ignore agent locale))
  (cond ((string= message "fail") (error "secret detail 42"))
        ;; What RUN-TURN returns when a stage of the agent's halts the turn (#1667).
        ((string= message "halt") (values nil :halted "closed <i>today</i>"))
        ((string= message "wait")
         (praxeon/event:emit :text-delta :text +fragment-long-draft+)
         (let ((deadline (+ (get-internal-real-time) (* 20 internal-time-units-per-second))))
           (loop until (or (actor:turn-cancelled-p actor:*turn-cancel*)
                           (> (get-internal-real-time) deadline))
                 do (sleep 0.02)))
         nil)
        (t (format nil "echo: ~A" message))))

(defun %fragment-service (prefix key)
  "A praxeon/web service app under PREFIX whose conversation key is the value of calling KEY."
  (web:make-app :prefix prefix :surface :service :agent-name "Echo" :stream-text t
                :conversation-key (lambda (env) (declare (ignore env)) (funcall key))
                :make-agent (lambda (key) (declare (ignore key)) (quiet-agent))
                :responder #'%fragment-responder))

(defun %fragment-page ()
  "The host page. It is rendered inside WRAP-CSRF, so each fragment gets the request's token."
  (format nil "<!doctype html>
<html><head><meta charset=\"utf-8\">
<link rel=\"stylesheet\" href=\"~A\">
<style>~A
#themed-box{--px-chat-accent:rgb(1, 2, 3);--px-chat-radius:7px;height:420px}
#plain-box{--bulma-radius:5px;height:300px}
#themed-box button,#plain-box button{display:inline-flex}</style>
</head><body>
<div id=\"themed-box\">~A</div>
<div id=\"plain-box\">~A</div>
<script>~A</script>
</body></html>"
          (hyperion/assets:url :bulma)
          (praxeon/chat-ui:chat-fragment-css)
          (praxeon/chat-ui:chat-fragment :api "/a" :id "themed")
          (praxeon/chat-ui:chat-fragment :api "/b" :id "plain")
          (praxeon/chat-ui:chat-fragment-js)))

(defun %timer-page ()
  "A page with one fragment on /a, whose setTimeout records every wait of a second or more in
window.pxDelays and then runs the function at once, so the retries can be counted without
waiting for them."
  (format nil "<!doctype html>
<html><head><meta charset=\"utf-8\">
<style>~A
#timed-box{height:300px}</style>
</head><body>
<div id=\"timed-box\">~A</div>
<script>window.pxDelays = []; const later = window.setTimeout; window.setTimeout = (f, ms, ...rest) => { if (ms >= 1000) { window.pxDelays.push(ms); ms = 0; } return later(f, ms, ...rest); };</script>
<script>~A</script>
</body></html>"
          (praxeon/chat-ui:chat-fragment-css)
          (praxeon/chat-ui:chat-fragment :api "/a" :id "timed")
          (praxeon/chat-ui:chat-fragment-js)))

(defstruct (%fragment-host (:conc-name %fh-))
  "What the test changes in the host while the page runs, and what it counts."
  (lock (sb-thread:make-mutex :name "fragment-host"))
  (polls (list 0 0))      ; the event GETs that reached /a and /b
  (opens (list 0 0))      ; the POSTs to /a/api/conversations and /b/api/conversations
  (open-failures 1)       ; the POSTs to /b/api/conversations still to answer with 502
  (poll-status (list nil nil)) ; a status that every event GET to /a, or /b, answers with
  (key-a "viewer"))       ; /a's conversation key

(defun %fragment-host-app (host)
  (let* ((a (%fragment-service "/a" (lambda () (%fh-key-a host))))
         (b (%fragment-service "/b" (constantly "viewer")))
         (assets (hyperion/router:to-app (hyperion/router:router (hyperion/assets:mount))))
         (inner
           (lambda (env)
             (let* ((path (getf env :path-info))
                    (which (cond ((eql 0 (search "/a/" path)) 0)
                                 ((eql 0 (search "/b/" path)) 1)))
                    (events (and which (search "/events" path))))
               (cond ((string= path "/page")
                      (list 200 '(:content-type "text/html; charset=utf-8") (list (%fragment-page))))
                     ((string= path "/timers")
                      (list 200 '(:content-type "text/html; charset=utf-8") (list (%timer-page))))
                     ((null which) (funcall assets env))
                     (t
                      (let ((status
                              (sb-thread:with-mutex ((%fh-lock host))
                                (when events (incf (nth which (%fh-polls host))))
                                (when (and (eq :post (getf env :request-method))
                                           (string= path (if (= which 0) "/a/api/conversations" "/b/api/conversations")))
                                  (incf (nth which (%fh-opens host))))
                                (cond (events (nth which (%fh-poll-status host)))
                                      ((and (string= path "/b/api/conversations")
                                            (plusp (%fh-open-failures host)))
                                       (decf (%fh-open-failures host))
                                       502)))))
                        (if status
                            (list status '(:content-type "application/json") (list "{}"))
                            (funcall (if (= which 0) a b) env)))))))))
    (hyperion/session:wrap-session (hyperion/csrf:wrap-csrf inner)
                                   (hyperion/session:make-memory-store))))

(defun %polls (host which)
  (sb-thread:with-mutex ((%fh-lock host)) (nth which (%fh-polls host))))

(defun %opens (host which)
  (sb-thread:with-mutex ((%fh-lock host)) (nth which (%fh-opens host))))

(defun %js-in (page expression)
  (aion/cdp:evaluate page expression))

(defun %within (page expression &optional (seconds 10))
  "True when EXPRESSION becomes truthy in PAGE within SECONDS."
  (handler-case (progn (aion/cdp:wait-for page :expression expression :timeout seconds) t)
    (aion/cdp:cdp-timeout () nil)))

(defun %style (page selector property)
  (%js-in page (format nil "getComputedStyle(document.querySelector('~A')).~A" selector property)))

(defun %computed (page property value)
  "PROPERTY's computed value on a probe element in the body whose style sets it to VALUE."
  (%js-in page (format nil "(() => { const s = document.createElement('span'); s.style.display = 'block'; s.style.~A = '~A'; document.body.appendChild(s); const c = getComputedStyle(s).~A; s.remove(); return c; })()"
                       property value property)))

(defun %send-in (page fragment text)
  (aion/cdp:type-text page (format nil "~A .px-chat-input" fragment) text)
  (aion/cdp:click page (format nil "~A .px-chat-send" fragment)))

(defun %shows (page fragment kind text)
  "True when FRAGMENT's transcript gets a .px-chat-KIND element whose text is TEXT."
  (%within page (format nil "[...document.querySelectorAll('~A .px-chat-~A')].some(e => e.textContent === ~A)"
                        fragment kind (com.inuoe.jzon:stringify text))))

(defun %inside-p (page inner outer)
  "True when INNER's box ends inside OUTER's, to the pixel."
  (%js-in page (format nil "document.querySelector('~A').getBoundingClientRect().bottom <= document.querySelector('~A').getBoundingClientRect().bottom + 1"
                       inner outer)))

(test the-fragment-on-a-page-with-bulma-takes-the-host-s-theme-and-runs-a-turn-and-a-stop
  (let ((browser-path (%browser-or-skip "the chat fragment page")))
    (when browser-path
      (let* ((host (make-%fragment-host))
             (port nil)
             (handler (hyperion/test-ports:call-with-port
                       (lambda (p)
                         (prog1 (hyperion/server:start (%fragment-host-app host)
                                                       :port p :host "127.0.0.1" :log nil
                                                       :workers 8)
                           (setf port p))))))
        (unwind-protect
             (aion/cdp:with-browser (browser :executable browser-path)
               (let ((page (aion/cdp:new-page browser)))
                 (aion/cdp:navigate page (format nil "http://127.0.0.1:~D/page" port))
                 (is-true (%within page "getComputedStyle(document.body).getPropertyValue('--bulma-link') !== ''")
                          "the page did not load Bulma")
                 ;; The services refuse a POST with no token, so the turns below show the fragment
                 ;; sends one.
                 (is (eql 403 (%js-in page "fetch('/a/api/conversations', {method: 'POST', headers: {'Accept': 'application/json', 'Content-Type': 'application/json'}, body: '{}'}).then(r => r.status)"))
                     "the host does not refuse a POST without the CSRF token")
                 ;; The layout: the fragment fills its box and the transcript takes most of it.
                 (is (equal "flex" (%style page "#themed" "display")))
                 (is (eql 420 (%js-in page "Math.round(document.querySelector('#themed').getBoundingClientRect().height)")))
                 (let ((log (%js-in page "document.querySelector('#themed .px-chat-log').getBoundingClientRect().height"))
                       (all (%js-in page "document.querySelector('#themed').getBoundingClientRect().height")))
                   (is (>= log (* 0.6 all)) "the transcript is ~A of the fragment's ~A pixels" log all))
                 ;; Hidden stays hidden, even under a host rule that sets display on buttons.
                 (is (equal "none" (%style page "#themed .px-chat-stop" "display")))
                 ;; The font is the host's, which is Bulma's on this page.
                 (is (equal (%style page "body" "fontFamily") (%style page "#themed" "fontFamily")))
                 ;; The themed fragment takes the host's properties.
                 (is (equal "rgb(1, 2, 3)" (%style page "#themed .px-chat-send" "backgroundColor")))
                 (is (equal "7px" (%style page "#themed .px-chat-input" "borderTopLeftRadius")))
                 ;; The plain one takes Bulma's: its link colour, and the radius its box sets.
                 (is (equal (%computed page "color" "var(--bulma-link)")
                            (%style page "#plain .px-chat-send" "backgroundColor"))
                     "the plain fragment's Send button is not Bulma's link colour")
                 (is (equal "5px" (%style page "#plain .px-chat-input" "borderTopLeftRadius"))
                     "the plain fragment's corners are not its box's --bulma-radius")
                 ;; #plain's first open was answered with 502. Its first message opens it.
                 (is-true (%within page "document.querySelector('#plain .px-chat-status').textContent === 'The assistant could not be reached.'")
                          "the failed open was not shown")
                 (%send-in page "#plain" "plain")
                 (is-true (%shows page "#plain" "reply" "echo: plain")
                          "a message after a failed open was not sent: ~S"
                          (aion/cdp:text-of page "#plain .px-chat-log"))
                 ;; A turn: the message and its reply, as text.
                 (%send-in page "#themed" "hello <b>there</b>")
                 (is-true (%shows page "#themed" "reply" "echo: hello <b>there</b>")
                          "the reply did not appear: ~S" (aion/cdp:text-of page "#themed .px-chat-log"))
                 (is (equal "hello <b>there</b>" (aion/cdp:text-of page "#themed .px-chat-user")))
                 (is (eql 0 (%js-in page "document.querySelectorAll('#themed .px-chat-log b').length"))
                     "a message was put in the page as HTML")
                 (is (equal "rgb(1, 2, 3)" (%style page "#themed .px-chat-user" "backgroundColor")))
                 (is (equal "" (%js-in page "document.querySelector('#themed .px-chat-input').value"))
                     "the box was not cleared after the message was sent")
                 (is (null (search "hello" (aion/cdp:text-of page "#plain .px-chat-log")))
                     "the other fragment's conversation shows this one's messages")
                 (is (null (search "plain" (aion/cdp:text-of page "#themed .px-chat-log")))
                     "this fragment's conversation shows the other one's messages")
                 ;; A failed turn shows the label, not the error's text.
                 (%send-in page "#themed" "fail")
                 (is-true (%shows page "#themed" "note" "The reply could not be finished.")
                          "the failed turn was not shown: ~S" (aion/cdp:text-of page "#themed .px-chat-log"))
                 (is (null (search "secret detail" (%js-in page "document.querySelector('#themed').textContent")))
                     "the error's text reached the page")
                 ;; A halted turn shows the stage's reason where the reply would be.
                 (%send-in page "#themed" "halt")
                 (is-true (%shows page "#themed" "reply" "closed <i>today</i>")
                          "the reason was not shown: ~S" (aion/cdp:text-of page "#themed .px-chat-log"))
                 ;; Stop and the reply so far: both shown while the turn runs, the long reply
                 ;; scrolls inside the transcript, and the composer and Stop stay in the box.
                 (%send-in page "#themed" "wait")
                 (is-true (%within page "getComputedStyle(document.querySelector('#themed .px-chat-stop')).display !== 'none'")
                          "the Stop button did not appear while the turn ran")
                 (is-true (%within page "(document.querySelector('#themed .px-chat-draft').textContent || '').startsWith('word word')")
                          "the reply was not shown as it was written")
                 (is (eql 420 (%js-in page "Math.round(document.querySelector('#themed').getBoundingClientRect().height)"))
                     "a long reply changed the fragment's height")
                 (is-true (%inside-p page "#themed .px-chat-form" "#themed")
                          "a long reply pushed the composer out of the fragment")
                 (is-true (%inside-p page "#themed .px-chat-stop" "#themed")
                          "a long reply pushed the Stop button out of the fragment")
                 (aion/cdp:click page "#themed .px-chat-stop")
                 (is-true (%shows page "#themed" "note" "Stopped.")
                          "the stopped turn was not shown: ~S" (aion/cdp:text-of page "#themed .px-chat-log"))
                 (is-true (%within page "getComputedStyle(document.querySelector('#themed .px-chat-stop')).display === 'none' && document.querySelector('#themed .px-chat-draft').hidden")
                          "the Stop button or the draft stayed after the turn ended")
                 ;; Reloaded, the fragment shows the conversation so far.
                 (aion/cdp:navigate page (format nil "http://127.0.0.1:~D/page" port))
                 (is-true (%shows page "#themed" "reply" "echo: hello <b>there</b>")
                          "the transcript was not shown again after a reload")
                 (is-true (%shows page "#plain" "reply" "echo: plain"))
                 ;; The conversation is gone and the new one is empty: the fragment shows it and
                 ;; stops polling, though the message it sent before waited for a later cursor.
                 ;; The key changes, so the old conversation's id answers 404, as it does when the
                 ;; conversation expires.
                 (%send-in page "#themed" "warm")
                 (is-true (%shows page "#themed" "reply" "echo: warm"))
                 (sb-thread:with-mutex ((%fh-lock host))
                   (setf (%fh-key-a host) "viewer2"))
                 (%send-in page "#themed" "again")
                 (is-true (%within page "document.querySelectorAll('#themed .px-chat-msg:not(.px-chat-draft)').length === 0")
                          "the new conversation was not shown: ~S" (aion/cdp:text-of page "#themed .px-chat-log"))
                 (sleep 0.5)
                 (let ((before (%polls host 0)))
                   (sleep 3)
                   (is (<= (- (%polls host 0) before) 1)
                       "the fragment polled ~D times in 3 seconds with no turn running"
                       (- (%polls host 0) before)))
                 (is (equal "again" (%js-in page "document.querySelector('#themed .px-chat-input').value"))
                     "the message that could not be sent was not put back in the box")
                 (%js-in page "document.querySelector('#themed .px-chat-input').value = '', true")
                 ;; A poll answered with 403 is not tried again.
                 (sb-thread:with-mutex ((%fh-lock host))
                   (setf (first (%fh-poll-status host)) 403))
                 (%send-in page "#themed" "x")
                 (is-true (%within page "document.querySelector('#themed .px-chat-status').textContent === 'The assistant could not be reached.'"))
                 (let ((before (%polls host 0)))
                   (sleep 4)
                   (is (eql before (%polls host 0))
                       "a poll answered with 403 was tried again ~D times"
                       (- (%polls host 0) before)))
                 ;; A failing poll is not tried again once the fragment is removed from the page.
                 (sb-thread:with-mutex ((%fh-lock host))
                   (setf (second (%fh-poll-status host)) 503))
                 (%send-in page "#plain" "y")
                 (is-true (%within page "document.querySelector('#plain .px-chat-status').textContent === 'The assistant could not be reached.'"))
                 (%js-in page "document.getElementById('plain-box').remove(), true")
                 (let ((before (%polls host 1)))
                   (sleep 4)
                   (is (eql before (%polls host 1))
                       "the removed fragment polled ~D more times" (- (%polls host 1) before)))
                 ;; The script does not connect a fragment whose API is not a path on this origin.
                 (let ((started (%js-in page "['https://example.invalid/a', '//example.invalid/a', '/\\\\example.invalid/a', '/b'].map(api => { const d = document.createElement('div'); d.className = 'px-chat'; d.setAttribute('data-px-chat-api', api); d.innerHTML = document.querySelector('#themed').innerHTML; document.body.appendChild(d); window.pxChatStart(d); const started = d.pxChatStarted === true; d.remove(); return started; })")))
                   (is (equalp #(nil nil nil t) started)
                       "the fragments for another origin, and for /b, were connected or not as ~S"
                       started))
                 ;; An api of "/" passes the check above, and so does one with a tab, which the
                 ;; URL parser removes; followed by /api/... each names another host. The script
                 ;; makes no request for either. The fetches are recorded, so the "/b" fragment
                 ;; shows that the recording sees a request the script does make.
                 (let ((urls (%js-in page "(() => { const urls = []; const f = window.fetch; window.fetch = (u, o) => { urls.push(String(u)); return Promise.reject(new Error('recorded')); }; for (const api of ['/', '/\\t', '/b']) { const d = document.createElement('div'); d.className = 'px-chat'; d.setAttribute('data-px-chat-api', api); d.innerHTML = document.querySelector('#themed').innerHTML; document.body.appendChild(d); window.pxChatStart(d); d.remove(); } window.fetch = f; return urls; })()")))
                   (is (equalp #("/b/api/conversations") urls)
                       "the script made these requests for the fragments on /, /<tab> and /b: ~S" urls))))
          (ignore-errors (hyperion/server:stop handler)))))))

(test the-fragment-waits-longer-between-tries-and-stops-after-six
  (let ((browser-path (%browser-or-skip "the chat fragment's retry page")))
    (when browser-path
      (let* ((host (make-%fragment-host :poll-status (list 503 nil) :open-failures 0))
             (port nil)
             (handler (hyperion/test-ports:call-with-port
                       (lambda (p)
                         (prog1 (hyperion/server:start (%fragment-host-app host)
                                                       :port p :host "127.0.0.1" :log nil
                                                       :workers 4)
                           (setf port p))))))
        (unwind-protect
             (aion/cdp:with-browser (browser :executable browser-path)
               (let ((page (aion/cdp:new-page browser)))
                 ;; Every poll fails: it is tried again after 2, 4, 8, 16, 30 and 30 seconds, and
                 ;; then not again.
                 (aion/cdp:navigate page (format nil "http://127.0.0.1:~D/timers" port))
                 (is-true (%within page "window.pxDelays.length >= 6 && document.querySelector('#timed .px-chat-status').textContent === 'The assistant could not be reached.'")
                          "the failing polls were not tried six times: ~S" (%js-in page "window.pxDelays"))
                 (sleep 1)
                 (is (equalp #(2000 4000 8000 16000 30000 30000) (%js-in page "window.pxDelays")))
                 (is (eql 7 (%polls host 0)) "~D polls, not the first and six more" (%polls host 0))
                 (is (eql 1 (%opens host 0)))
                 ;; Every poll answers 404, as when the service no longer has the conversation:
                 ;; the fragment opens a new one after the same waits, six times, and stops.
                 (sb-thread:with-mutex ((%fh-lock host))
                   (setf (first (%fh-poll-status host)) 404))
                 (%js-in page "window.pxDelays = [], true")
                 (let ((polls (%polls host 0))
                       (opens (%opens host 0)))
                   (%send-in page "#timed" "z")
                   (is-true (%within page "window.pxDelays.length >= 6 && document.querySelector('#timed .px-chat-status').textContent === 'The assistant could not be reached.'")
                            "the conversation was not opened again six times: ~S" (%js-in page "window.pxDelays"))
                   (sleep 1)
                   (is (equalp #(2000 4000 8000 16000 30000 30000) (%js-in page "window.pxDelays")))
                   (is (eql 6 (- (%opens host 0) opens))
                       "the conversation was opened ~D times" (- (%opens host 0) opens))
                   (is (eql 7 (- (%polls host 0) polls))
                       "~D polls answered 404" (- (%polls host 0) polls)))))
          (ignore-errors (hyperion/server:stop handler)))))))

;;; --- the card that asks before a tool runs (#1618) ------------------------------------------------

(defun %markdown-host-app ()
  "A host page with Bulma and two fragments, #md with :MARKDOWN and #text without, on two services
whose turn answers with the message it was sent."
  (flet ((service (prefix)
           (web:make-app :prefix prefix :surface :service :stream-text t
                         :conversation-key (constantly "viewer")
                         :make-agent (lambda (key) (declare (ignore key)) (quiet-agent))
                         :responder (lambda (agent message locale)
                                      (declare (ignore agent locale))
                                      (praxeon/event:emit :text-delta :text message)
                                      ;; Long enough for the page to show the draft.
                                      (sleep 1.5)
                                      message))))
    (let ((md (service "/a")) (text (service "/b"))
          (assets (hyperion/router:to-app (hyperion/router:router (hyperion/assets:mount)))))
      (lambda (env)
        (let ((path (getf env :path-info)))
          (cond ((eql 0 (search "/a/" path)) (funcall md env))
                ((eql 0 (search "/b/" path)) (funcall text env))
                ((string= path "/page")
                 (list 200 '(:content-type "text/html; charset=utf-8")
                       (list (format nil "<!doctype html><html><head><meta charset=\"utf-8\"><link rel=\"stylesheet\" href=\"~A\"><style>~A
.box{width:360px;height:420px}</style></head><body><div class=box>~A</div><div class=box>~A</div><script>~A</script></body></html>"
                                     (hyperion/assets:url :bulma)
                                     (praxeon/chat-ui:chat-fragment-css)
                                     (praxeon/chat-ui:chat-fragment :api "/a" :id "md" :markdown t)
                                     (praxeon/chat-ui:chat-fragment :api "/b" :id "text")
                                     (praxeon/chat-ui:chat-fragment-js)))))
                (t (funcall assets env))))))))

(defparameter +markdown-reply+
  (format nil "Two **bold** things <img src=x onerror=\"window.pxRan=1\">:~%- one~%- two~%~%1. first~%~%| Name | Count |~%|---|---|~%| a | ~A |~%~%```~%~A~%```"
          (make-string 80 :initial-element #\7) (make-string 200 :initial-element #\x))
  "A reply with raw HTML, two lists, a table and a code block, the last two wider than the fragment.")

(test the-fragment-shows-a-finished-reply-formatted-when-asked
  "#1612: with :MARKDOWN the reply is text while it is written, and formatted once it is finished.
Its raw HTML is text. Without :MARKDOWN the same reply stays as it was typed."
  (is (search "data-px-chat-markdown" (praxeon/chat-ui:chat-fragment :api "/a" :markdown t)))
  (is (null (search "data-px-chat-markdown" (praxeon/chat-ui:chat-fragment :api "/a"))))
  (let ((browser-path (%browser-or-skip "the formatted reply")))
    (when browser-path
      (let* ((port nil)
             (handler (hyperion/test-ports:call-with-port
                       (lambda (p)
                         (prog1 (hyperion/server:start (%markdown-host-app) :port p :host "127.0.0.1"
                                                                            :log nil :workers 8)
                           (setf port p))))))
        (unwind-protect
             (aion/cdp:with-browser (browser :executable browser-path)
               (let ((page (aion/cdp:new-page browser)))
                 (aion/cdp:navigate page (format nil "http://127.0.0.1:~D/page" port))
                 (dolist (f '("#md" "#text"))
                   (is-true (%within page (format nil "document.querySelector('~A').pxChatStarted" f)))
                   (%js-in page (format nil "(() => { const i = document.querySelector('~A .px-chat-input'); i.value = ~A; document.querySelector('~A .px-chat-send').click(); })()"
                                        f (com.inuoe.jzon:stringify +markdown-reply+) f)))
                 (is-true (%within page "(d => !d.hidden && d.textContent.includes('**bold**') && d.children.length === 0)(document.querySelector('#md .px-chat-draft'))")
                          "the reply being written is not shown as text")
                 (is-true (%within page "document.querySelector('#md .px-chat-md strong')")
                          "the finished reply was not formatted: ~S" (aion/cdp:text-of page "#md .px-chat-log"))
                 (is (equalp #("P" "UL" "OL" "TABLE" "PRE")
                             (%js-in page "[...document.querySelector('#md .px-chat-md').children].map(e => e.tagName)")))
                 (is (eql 0 (%js-in page "document.querySelectorAll('#md img').length")))
                 (is-true (%js-in page "document.querySelector('#md .px-chat-md p').textContent.includes('<img src=x')"))
                 (is-true (%js-in page "window.pxRan === undefined") "HTML in a reply ran")
                 (is-true (%js-in page "document.querySelector('#md .px-chat-draft').hidden"))
                 ;; The user's own message is not formatted.
                 (is (eql 0 (%js-in page "document.querySelector('#md .px-chat-user').children.length")))
                 ;; Bulma's reset takes these away, and the fragment's stylesheet puts them back.
                 (is (equal "disc" (%style page "#md .px-chat-md ul" "listStyleType")))
                 (is (equal "decimal" (%style page "#md .px-chat-md ol" "listStyleType")))
                 (is (equal "1px" (%style page "#md .px-chat-md td" "borderTopWidth")))
                 (is (equal "normal" (%style page "#md .px-chat-md" "whiteSpace")))
                 ;; What is wider than the reply scrolls in its own box, and the reply is not wider
                 ;; than its place in the transcript.
                 (dolist (part '("pre" "table"))
                   (is-true (%js-in page (format nil "(e => e.scrollWidth > e.clientWidth && ['auto', 'scroll'].includes(getComputedStyle(e).overflowX))(document.querySelector('#md .px-chat-md ~A'))" part))
                            "the wide ~A does not scroll" part))
                 (is-true (%js-in page "(e => e.scrollWidth <= e.clientWidth)(document.querySelector('#md .px-chat-log'))")
                          "the transcript scrolls sideways")
                 (is-true (%shows page "#text" "reply" +markdown-reply+)
                          "without :MARKDOWN the reply is not as it was typed")
                 (is (eql 0 (%js-in page "document.querySelectorAll('#text .px-chat-md').length")))))
          (hyperion/server:stop handler))))))

(test the-fragment-s-words-for-the-card-are-the-host-s-too
  (let ((html (praxeon/chat-ui:chat-fragment :api "/a" :labels '(:approval-title "Do this?"
                                                                 :approval-hidden "noch {n}"))))
    (is (search "data-px-chat-approval-title=\"Do this?\"" html) "~A" html)
    (is (search "noch {n}" html)))
  (signals error (praxeon/chat-ui:chat-fragment :api "/a" :labels '(:approval-hidden "more"))
    "a label that cannot say how much is hidden"))

(defparameter +card-item+
  (format nil "<img src=x> ~C ~A the end" (code-char #x202e) (make-string 700 :initial-element #\a))
  "An argument that is longer than the card shows at first, and has markup and a character that
reverses the text after it.")

(defun %card-host-app (default worded short refuse-one)
  "A page with three fragments, each on an app of its own. The answer route of /worded fails once,
while the car of REFUSE-ONE is true, and its questions are marked untrusted. /short's are marked
\"unknown\", as a CLI backend's can be."
  (lambda (env)
    (let* ((path (getf env :path-info))
           (cut (position #\/ path :start 1))
           (app (cdr (assoc (subseq path 0 cut) (list (cons "/default" default) (cons "/worded" worded)
                                                      (cons "/short" short))
                            :test #'equal))))
      (cond ((string= path "/page")
             (list 200 '(:content-type "text/html; charset=utf-8")
                   (list (format nil "<!doctype html>
<html><head><meta charset=\"utf-8\"><link rel=\"stylesheet\" href=\"~A\"><style>~A
.box{height:500px}</style></head><body>~{<div class=\"box\">~A</div>~}<script>~A</script></body></html>"
                                 (hyperion/assets:url :bulma)
                                 (praxeon/chat-ui:chat-fragment-css)
                                 (loop for id in '("default" "worded" "short")
                                       collect (praxeon/chat-ui:chat-fragment
                                                :api (format nil "/~A" id) :id id))
                                 (praxeon/chat-ui:chat-fragment-js)))))
            ((null app)
             (funcall (hyperion/router:to-app (hyperion/router:router (hyperion/assets:mount))) env))
            ((and (eq app worded) (car refuse-one) (search "/approvals/" path))
             (setf (car refuse-one) nil)
             (list 503 '(:content-type "application/json") (list "{}")))
            (t (let ((response (funcall app (list* :query-string
                                                   (format nil "who=ann~@[&~A~]" (getf env :query-string))
                                                   env))))
                 (if (and (or (eq app worded) (eq app short)) (search "/events" path))
                     (list (first response) (second response)
                           (list (cl-ppcre:regex-replace-all "\"untrusted\":false"
                                                             (format nil "~{~A~}" (third response))
                                                             (if (eq app short)
                                                                 "\"untrusted\":\"unknown\""
                                                                 "\"untrusted\":true"))))
                     response)))))))

(defun %buttons (page fragment)
  "The labels of the choices FRAGMENT's cards still offer."
  (coerce (%js-in page (format nil "[...document.querySelectorAll('~A .px-chat-approval-choices button')].map(b => b.textContent)" fragment))
          'list))

(defun %card-text (page fragment part)
  "The text of the PART of FRAGMENT's last card, or NIL when the card has none."
  (let ((text (%js-in page (format nil "(() => { const c = [...document.querySelectorAll('~A .px-chat-approval')].pop(); const e = c && c.querySelector('.px-chat-approval-~A'); return e && !e.hidden ? e.textContent : null; })()"
                                   fragment part))))
    (and (stringp text) text)))

(defun %decided-p (page fragment text)
  (%within page (format nil "(() => { const e = [...document.querySelectorAll('~A .px-chat-approval-note')].pop(); return e && !e.hidden && e.textContent === ~A && !document.querySelector('~A .px-chat-approval-choices'); })()"
                        fragment (com.inuoe.jzon:stringify text) fragment)))

(defun %ready-expression (selector)
  "True when the first element that SELECTOR matches, a card's choice, can be used."
  (format nil "(e => e && e.getAttribute('aria-disabled') === 'false')(document.querySelector('~A'))" selector))

(defun %press (page fragment kind)
  "Click FRAGMENT's open choice of KIND, \"allow\" or \"decline\", once it can be used."
  (let ((selector (format nil "~A .px-chat-approval-choices .px-chat-approval-~A" fragment kind)))
    ;; Where the click will find it, because a card that has moved waits again.
    (%js-in page (format nil "document.querySelector('~A').scrollIntoView({block: 'center', inline: 'center'}), true" selector))
    (is-true (%within page (%ready-expression selector)) "~A cannot be used" selector)
    (aion/cdp:click page selector)))

(test the-fragment-asks-before-a-tool-runs
  (let ((browser-path (%browser-or-skip "the chat fragment's approval card")))
    (when browser-path
      (let* ((ran (list nil)) (ran-worded (list nil)) (ran-short (list nil)) (chosen '())
             (port nil)
             (arguments (com.inuoe.jzon:stringify
                         (let ((h (make-hash-table :test 'equal)))
                           (setf (gethash "item" h) +card-item+) h)))
             (handler
               (hyperion/test-ports:call-with-port
                (lambda (p)
                  (prog1 (hyperion/server:start
                          (%card-host-app
                           (%approval-app ran :prefix "/default" :arguments arguments)
                           (%approval-app ran-worded :prefix "/worded"
                                          :confirm (lambda (args) (declare (ignore args)) '(:credits 5))
                                          :approvals (lambda (user call) (declare (ignore user call))
                                                       '(:title "Buy it?" :text "From the <b>shop</b>."
                                                         :choices ((:id "always" :label "Always buy" :allow t)
                                                                   (:id "never" :label "Never" :allow nil))))
                                          :on-approval (lambda (user call choice)
                                                         (declare (ignore user call)) (push choice chosen)))
                           (%approval-app ran-short :prefix "/short" :approval-seconds 1)
                           (list t))
                          :port p :host "127.0.0.1" :log nil :workers 8)
                    (setf port p))))))
        (unwind-protect
             (aion/cdp:with-browser (browser :executable browser-path)
               (let ((page (aion/cdp:new-page browser)))
                 (aion/cdp:navigate page (format nil "http://127.0.0.1:~D/page" port))
                 (is-true (%within page "getComputedStyle(document.body).getPropertyValue('--bulma-link') !== ''"))
                 ;; The question, in the fragment's own words. Nothing has run.
                 (%send-in page "#default" "go")
                 (is-true (%within page "document.querySelector('#default .px-chat-approval')")
                          "no card: ~S" (aion/cdp:text-of page "#default .px-chat-log"))
                 (is (null (car ran)))
                 (is (equal "Allow this action?" (%card-text page "#default" "title")))
                 (is (equal "buy" (%card-text page "#default" "name")))
                 (is (equal '("Allow" "Don't allow") (%buttons page "#default")))
                 (is (null (%card-text page "#default" "warning")))
                 (is (equal "group" (%js-in page "document.querySelector('#default .px-chat-approval').getAttribute('role')")))
                 (is (null (%js-in page "document.querySelector('#default .px-chat-approval').contains(document.activeElement)"))
                     "the card took the focus")
                 ;; The arguments are cut, the card says by how much, and shows all of them when asked.
                 (let* ((whole (praxeon/approvals:visible-text
                                (com.inuoe.jzon:stringify (%json-of arguments) :pretty t)))
                        (cut (%card-text page "#default" "args")))
                   (is (equal (subseq whole 0 600) cut))
                   (is (null (search "the end" cut)))
                   (is (equal (format nil "~D more characters are not shown." (- (length whole) 600))
                              (%card-text page "#default" "hidden")))
                   (aion/cdp:click page "#default .px-chat-approval-show-all")
                   (is (equal whole (%card-text page "#default" "args")))
                   (is (search "\\u202e" (%card-text page "#default" "args")))
                   (is (null (%card-text page "#default" "hidden"))))
                 (is-true (%js-in page "(() => { const e = document.querySelector('#default .px-chat-approval-args'); return e.scrollWidth <= e.clientWidth && e.scrollHeight <= e.clientHeight; })()")
                          "part of the arguments is outside the box that shows them")
                 (is (eql 0 (%js-in page "document.querySelectorAll('#default img, #worded b').length"))
                     "the arguments were put in the page as HTML")
                 ;; The transcript stays where the user scrolled it while the turn waits.
                 (%js-in page "document.querySelector('#default .px-chat-log').scrollTop = 0, true")
                 (sleep 1.2)
                 (is (equal "Let me buy it." (%js-in page "document.querySelector('#default .px-chat-draft').textContent")))
                 (is (eql 0 (%js-in page "document.querySelector('#default .px-chat-log').scrollTop")))
                 (is (eql 1 (%js-in page "document.querySelectorAll('#default .px-chat-approval-open').length")))
                 ;; Yes.
                 (%press page "#default" "allow")
                 (is-true (%decided-p page "#default" "Allowed."))
                 (is (eql 0 (%js-in page "document.querySelectorAll('.px-chat-approval-open').length")))
                 (is-true (%shows page "#default" "reply" "said: bought"))
                 (is (equal (list arguments) (car ran)))
                 ;; No.
                 (%send-in page "#default" "go")
                 (is-true (%within page "document.querySelectorAll('#default .px-chat-approval').length === 2"))
                 (%press page "#default" "decline")
                 (is-true (%decided-p page "#default" "Not allowed."))
                 (is-true (%within page "document.querySelector('#default .px-chat-stop').hidden"))
                 ;; Stop.
                 (%send-in page "#default" "go")
                 (is-true (%within page "document.querySelectorAll('#default .px-chat-approval').length === 3"))
                 (aion/cdp:click page "#default .px-chat-stop")
                 (is-true (%decided-p page "#default" "The turn ended before an answer, so it was not done."))
                 (is (eql 1 (length (car ran))))
                 ;; The app's words, the estimate and the warning, and an answer that fails once.
                 (%send-in page "#worded" "go")
                 (is-true (%within page "document.querySelector('#worded .px-chat-approval')"))
                 (is (equal "Buy it?" (%card-text page "#worded" "title")))
                 (is (equal "From the <b>shop</b>." (%card-text page "#worded" "text")))
                 (is (equal "credits: 5" (%card-text page "#worded" "estimate")))
                 (is (search "outside this conversation" (or (%card-text page "#worded" "warning") "")))
                 (is (equal '("Always buy" "Never") (%buttons page "#worded")))
                 (%press page "#worded" "allow")
                 (is-true (%within page "[...document.querySelectorAll('#worded .px-chat-approval-note')].some(e => !e.hidden && e.textContent === 'The assistant could not be reached.')")
                          "an answer that was not sent looked sent")
                 (is-true (%within page "[...document.querySelectorAll('#worded .px-chat-approval-choices button')].every(b => b.getAttribute('aria-disabled') === 'false')"))
                 (is (null (car ran-worded)))
                 (%press page "#worded" "allow")
                 (is-true (%decided-p page "#worded" "Allowed. (Always buy)"))
                 (is-true (%shows page "#worded" "reply" "said: bought"))
                 (is (eql 1 (length (car ran-worded))))
                 (is (equal '("always") chosen))
                 ;; No answer in time.
                 (%send-in page "#short" "go")
                 (is-true (%within page "document.querySelector('#short .px-chat-approval')"))
                 (is (equal "The assistant may have read content from outside this conversation. Check the details before you allow it."
                            (%card-text page "#short" "warning")))
                 (is-true (%decided-p page "#short" "There was no answer in time, so it was not done."))
                 (is (null (car ran-short)))
                 ;; Reloaded, each card is there with what was decided, and offers nothing.
                 (aion/cdp:navigate page (format nil "http://127.0.0.1:~D/page" port))
                 (is-true (%decided-p page "#default" "The turn ended before an answer, so it was not done."))
                 (is (equalp #("Allowed." "Not allowed." "The turn ended before an answer, so it was not done.")
                             (%js-in page "[...document.querySelectorAll('#default .px-chat-approval-note')].map(e => e.textContent)")))
                 (is (null (%buttons page "#default")))))
          (ignore-errors (hyperion/server:stop handler)))))))

;;; --- an answer is one the user meant to give (#1618, the hub's review of #1630) --------------------

(defclass %scripted (llm:provider) ()
  (:documentation "Does what the user's message says: \"buy N\" asks for buy N times, one at a time;
\"long N\" writes 3000 characters first; \"with JSON\" asks for it once with JSON as its arguments."))

(defmethod llm:complete ((p %scripted) messages &key &allow-other-keys)
  (let* ((asked (position-if (lambda (m) (stringp (getf m :content))) messages :from-end t))
         (text (getf (nth asked messages) :content))
         (steps (count "assistant" (nthcdr asked messages) :key (lambda (m) (getf m :role)) :test #'equal))
         (cut (position #\Space text))
         (with (and cut (string= "with" (subseq text 0 cut))))
         (times (cond ((null cut) 0) (with 1) (t (parse-integer text :start cut))))
         (said (cond ((null cut) (format nil "~{~A~%~}" (loop for i below 40 collect i)))
                     ((string= "long" (subseq text 0 cut)) (format nil "~{~A ~}" (loop repeat 600 collect "word")))
                     (t "One moment."))))
    (when llm:*on-text* (funcall llm:*on-text* said))
    (if (< steps times)
        (llm:make-completion
         :text said :stop-reason :tool-use
         :tool-calls (list (llm:make-tool-call :id (format nil "c~D-~D" (length messages) steps) :name "buy"
                                               :arguments (%json-of (if with (subseq text (1+ cut)) "{}")))))
        (llm:make-completion :text said :stop-reason :end))))

(defmacro with-scripted-chat ((page ran &key (height 480)) &body body)
  "Run BODY with PAGE, a page with one chat, #chat, HEIGHT pixels tall, on an agent that is a %SCRIPTED.
RAN is a function that returns how often buy has run."
  `(%call-with-scripted-chat (lambda (,page ,ran) (declare (ignorable ,ran)) ,@body) ,height))

(defun %call-with-scripted-chat (function height)
  (let ((browser-path (%browser-or-skip "the approval card's answers")))
    (when browser-path
      (let* ((port nil) (count 0)
             (app (web:make-app
                   :surface :service :prefix "/chat" :approvals t :approval-seconds 60
                   :conversation-key (constantly "ann")
                   :make-agent (lambda (key)
                                 (let ((agent (actor:make-agent :name key :provider (make-instance '%scripted))))
                                   (actor:register-means agent "buy" "Buys"
                                                         (lambda (args) (declare (ignore args)) (incf count) "bought")
                                                         ;; The card must show any arguments, also ones
                                                         ;; the schema check would refuse first (#987).
                                                         :schema (%json-of "{\"type\":\"object\"}") :confirm t
                                                         :check-arguments nil)
                                   agent))))
             (html (format nil "<!doctype html><html><head><meta charset=\"utf-8\"><style>~A
body{margin:0}#box{height:~Dpx;width:420px}</style></head><body><div id=\"box\">~A</div><script>~A</script></body></html>"
                           (praxeon/chat-ui:chat-fragment-css) height
                           (praxeon/chat-ui:chat-fragment :api "/chat" :id "chat")
                           (praxeon/chat-ui:chat-fragment-js)))
             (handler (hyperion/test-ports:call-with-port
                       (lambda (p)
                         (prog1 (hyperion/server:start
                                 (lambda (env)
                                   (if (string= "/page" (getf env :path-info))
                                       (list 200 '(:content-type "text/html; charset=utf-8") (list html))
                                       (funcall app env)))
                                 :port p :host "127.0.0.1" :log nil :workers 8)
                           (setf port p))))))
        (unwind-protect
             (aion/cdp:with-browser (browser :executable browser-path)
               (let ((page (aion/cdp:new-page browser)))
                 (aion/cdp:navigate page (format nil "http://127.0.0.1:~D/page" port))
                 (funcall function page (lambda () count))))
          (ignore-errors (hyperion/server:stop handler)))))))

(defun %mouse (page type x y)
  (aion/cdp::%page-command page "Input.dispatchMouseEvent"
                           (aion/cdp::json-object "type" type "x" x "y" y "button" "left" "clickCount" 1)
                           10))

(defun %key (page type key code &optional repeat)
  (aion/cdp::%page-command page "Input.dispatchKeyEvent"
                           (aion/cdp::json-object "type" type "key" key "code" key "text" (if (string= type "keyDown") (string #\Return) "")
                                                  "windowsVirtualKeyCode" code "autoRepeat" (and repeat t))
                           10))

(defparameter +open-allow+ ".px-chat-approval-open .px-chat-approval-allow")

(defun %cards-shown (page n)
  (%within page (format nil "document.querySelectorAll('.px-chat-approval').length === ~D && !!document.querySelector('~A')"
                        n +open-allow+)))

(defun %hold-clock (page &optional more)
  "Stop the clock the page's script reads, so that how long the test takes does not matter. With MORE,
let the held clock go on by MORE milliseconds, and wait until the card's script has looked at it."
  (cond (more
         (%js-in page (format nil "window.held += ~D, true" more))
         (is-true (%within page (format nil "performance.now() === held && document.querySelector('~A').looked === held" +open-allow+))))
        (t (%js-in page "(() => { const real = window.realNow ||= performance.now.bind(performance); window.held = real(); performance.now = () => Math.min(real(), window.held); return true; })()"))))

(defun %release-clock (page)
  (%js-in page "window.held = Infinity, true"))

(defun %fill (page)
  "Fill the transcript, so that a new card lands where the last one was."
  (dotimes (i 2)
    (%send-in page "#chat" "fill")
    (is-true (%within page (format nil "document.querySelector('.px-chat-stop').hidden && document.querySelectorAll('.px-chat-reply:not(.px-chat-draft)').length === ~D" (1+ i))))))

(defun %at (page selector)
  "The middle of the first element SELECTOR matches, as X and Y."
  (let ((at (%js-in page (format nil "(r => [r.left + r.width / 2, r.top + r.height / 2])(document.querySelector('~A').getBoundingClientRect())" selector))))
    (values (aref at 0) (aref at 1))))

(test more-clicks-on-allow-do-not-answer-the-next-question
  "Clicks at one spot, 60 ms or so apart, from the answer to the first question on. The second card's
Allow comes up under them, and is not used until it has been there for a second."
  (with-scripted-chat (page ran)
    (%fill page)
    (%hold-clock page)
    (%send-in page "#chat" "buy 2")
    (is-true (%cards-shown page 1))
    (is (equal "true" (%js-in page (format nil "document.querySelector('~A').getAttribute('aria-disabled')" +open-allow+)))
        "a card that has just appeared can be answered")
    (%release-clock page)
    (is-true (%within page (%ready-expression +open-allow+)))
    (multiple-value-bind (x y) (%at page +open-allow+)
      (flet ((click () (%mouse page "mousePressed" x y) (%mouse page "mouseReleased" x y))
             (under () (%js-in page (format nil "(e => !!e && e.matches('~A'))(document.elementFromPoint(~F, ~F))" +open-allow+ x y))))
        ;; The second card appears at the time the clock is held at.
        (%hold-clock page)
        (click)
        (is-true (%cards-shown page 2))
        (is-true (under) "the test needs the second Allow to be where the first was")
        (loop repeat 8 do (click) (%hold-clock page 60))
        ;; A press that began too soon, after 0.9 seconds, and ends when the button can be used.
        (%hold-clock page 420)
        (%mouse page "mousePressed" x y)
        (%release-clock page)
        (is-true (%within page (%ready-expression +open-allow+)))
        (%mouse page "mouseReleased" x y)
        (sleep 0.7)
        (is (eql 1 (funcall ran)))
        (is-true (under) "the second question was answered")
        ;; The control: the same click, now that the card has been there.
        (click)
        (is-true (%within page "document.querySelector('.px-chat-stop').hidden"))
        (is (eql 2 (funcall ran)))))))

(test a-press-counts-from-when-it-was-made
  "A page that is busy handles a press late. This one is made when the card has been where it is for 0.9
seconds, and handled when it has been there for more than 1."
  (loop for (event press) in `(("pointerdown" ,(lambda (page) (multiple-value-bind (x y) (%at page +open-allow+)
                                                                (%mouse page "mousePressed" x y)
                                                                (%mouse page "mouseReleased" x y))))
                               ("keydown" ,(lambda (page) (%key page "keyDown" "Enter" 13) (%key page "keyUp" "Enter" 13))))
        do (with-scripted-chat (page ran)
             (%hold-clock page)
             (%send-in page "#chat" "buy 1")
             (is-true (%cards-shown page 1))
             (%js-in page (format nil "document.querySelector('~A').focus(), true" +open-allow+))
             ;; The draft moves the card when it comes, and the second starts again.
             (is-true (%within page "document.querySelector('.px-chat-draft').textContent === 'One moment.'"))
             (dolist (more '(100 400 400 300)) (%hold-clock page more))
             (is-true (%js-in page (%ready-expression +open-allow+)))
             (%js-in page (format nil "window.addEventListener('~A', e => Object.defineProperty(e, 'timeStamp', {value: document.querySelector('~A').since + 900}), {capture: true, once: true}), true" event +open-allow+))
             (funcall press page)
             (sleep 0.7)
             (is (eql 0 (funcall ran)) "answered by ~A" event)
             ;; The control: the same press, handled at once.
             (funcall press page)
             (is-true (%within page "document.querySelector('.px-chat-stop').hidden"))
             (is (eql 1 (funcall ran))))))

(test a-key-that-is-held-or-pressed-too-soon-does-not-answer
  (with-scripted-chat (page ran)
    (%hold-clock page)
    (%send-in page "#chat" "buy 1")
    (is-true (%cards-shown page 1))
    (%js-in page (format nil "document.querySelector('~A').focus(), true" +open-allow+))
    (is-true (%js-in page (format nil "document.activeElement.matches('~A')" +open-allow+))
             "a user who has only a keyboard can reach the button while it waits")
    (%key page "keyDown" "Enter" 13)
    (%release-clock page)
    (is-true (%within page (%ready-expression +open-allow+)))
    (dotimes (i 5) (%key page "keyDown" "Enter" 13 t))
    (sleep 0.7)
    (is (eql 0 (funcall ran)))
    (%key page "keyUp" "Enter" 13)
    (%key page "keyDown" "Enter" 13)
    (%key page "keyUp" "Enter" 13)
    (is-true (%within page "document.querySelector('.px-chat-stop').hidden"))
    (is (eql 1 (funcall ran)))))

(test a-card-that-moves-or-is-out-of-view-waits-again
  (with-scripted-chat (page ran)
    (%fill page)
    (%send-in page "#chat" "buy 1")
    (is-true (%cards-shown page 1))
    (is-true (%within page (%ready-expression +open-allow+)))
    ;; Moved: the click comes before the script has looked again, so it has to look itself.
    (is (eql 0 (progn (%js-in page (format nil "document.querySelector('.px-chat-log').scrollTop -= 20, document.querySelector('~A').click(), true" +open-allow+))
                      (sleep 0.3)
                      (funcall ran))))
    (is-true (%within page (%ready-expression +open-allow+)))
    ;; Scrolled out of view, for longer than the wait.
    (%js-in page "document.querySelector('.px-chat-log').scrollTop = 0, true")
    (sleep 1.6)
    (is (null (%js-in page (%ready-expression +open-allow+))))
    (%press page "#chat" "allow")
    (is-true (%within page "document.querySelector('.px-chat-stop').hidden"))
    (is (eql 1 (funcall ran)))))

(test an-open-card-stays-in-view-below-a-long-draft
  (with-scripted-chat (page ran)
    (%send-in page "#chat" "long 1")
    (is-true (%cards-shown page 1))
    (sleep 1)
    (is (< 2900 (%js-in page "document.querySelector('.px-chat-draft').textContent.length")))
    (is-true (%js-in page "(() => { const c = document.querySelector('.px-chat-approval-open').getBoundingClientRect(), l = document.querySelector('.px-chat-log').getBoundingClientRect(); return c.top >= l.top && c.bottom <= l.bottom; })()")
             "the card is out of view")
    (%press page "#chat" "allow")
    (is-true (%within page "document.querySelector('.px-chat-stop').hidden"))
    (is (eql 1 (funcall ran)))
    ;; The transcript is in the order a reload gives.
    (flet ((order () (%js-in page "[...document.querySelectorAll('.px-chat-log > *')].filter(e => !e.hidden).map(e => e.className.split(' ')[1] || 'card').join()")))
      (let ((live (order)))
        (is (equal "px-chat-user,card,px-chat-reply" live))
        (aion/cdp:navigate page (%js-in page "location.href"))
        (is-true (%within page "document.querySelectorAll('.px-chat-reply:not(.px-chat-draft)').length === 1"))
        (is (equal live (order)))))))

(test the-card-shows-any-arguments-but-none-and-stays-short
  (with-scripted-chat (page ran)
    (flet ((shown (json)
             (let ((n (%js-in page "document.querySelectorAll('.px-chat-approval').length")))
               (%send-in page "#chat" (format nil "with ~A" json))
               (is-true (%cards-shown page (1+ n)))
               (%card-text page "#chat" "args")))
           (done ()
             (aion/cdp:click page ".px-chat-stop")
             (is-true (%within page "document.querySelector('.px-chat-stop').hidden"))))
      (dolist (json '("5" "true" "false" "[]" "null" "\"text\""))
        (is (equal json (shown json)) "~A is not shown" json)
        (done))
      (is (null (shown "{}")))
      (done)
      (let* ((json (format nil "[~{~D~^,~}]" (loop for i from 1 to 75 collect i)))
             (whole (praxeon/approvals:visible-text (com.inuoe.jzon:stringify (%json-of json) :pretty t)))
             (cut (shown json)))
        (is (eql 9 (count #\Newline cut)))
        (is (eql 0 (search cut whole)))
        (is (equal (format nil "~D more characters are not shown." (- (length whole) (length cut)))
                   (%card-text page "#chat" "hidden")))
        (is-true (%js-in page "(() => { const t = [...document.querySelectorAll('.px-chat-approval-title')].pop().getBoundingClientRect(), l = document.querySelector('.px-chat-log').getBoundingClientRect(); return t.top >= l.top && t.bottom <= l.bottom; })()")
                 "the title is out of view")
        ;; The focus stays in the card when what had it is removed.
        (let ((show ".px-chat-approval-open .px-chat-approval-show-all"))
          (%js-in page (format nil "document.querySelector('~A').focus(), document.querySelector('~:*~A').click(), true" show))
          (is (equal whole (%card-text page "#chat" "args")))
          (is-true (%js-in page "document.activeElement.matches('.px-chat-approval-open .px-chat-approval-args')")))
        (%press page "#chat" "decline")
        (is-true (%within page "!document.querySelector('.px-chat-approval-open')"))
        (is-true (%js-in page "document.activeElement.matches('.px-chat-approval-note')")
                 "the focus is on ~A" (%js-in page "document.activeElement.className || document.activeElement.tagName"))))))

(test text-cannot-draw-outside-its-own-box
  "Stacked combining marks draw above and below their line, whatever the line's height. This reads the
rules that clip them; it does not look at what is drawn."
  (with-scripted-chat (page ran)
    (%send-in page "#chat" "fill")
    (is-true (%within page "document.querySelectorAll('.px-chat-reply:not(.px-chat-draft)').length === 1"))
    (%send-in page "#chat" "with [1]")
    (is-true (%cards-shown page 1))
    (dolist (part '(".px-chat-user" ".px-chat-reply:not(.px-chat-draft)" ".px-chat-draft"
                    ".px-chat-approval-title" ".px-chat-approval-name" ".px-chat-approval-args"))
      (is (equal "hidden" (%style page part "overflowY")) "~A is not clipped" part)
      (is-true (%js-in page (format nil "(e => e.scrollHeight <= e.clientHeight + 1 || e.hidden)(document.querySelector('~A'))" part))
               "a line of ~A is cut off" part))))

(test a-card-that-is-covered-or-cannot-be-seen-waits
  "Each time the card has been where it is for longer than a second. What hid it goes, and two clicks
land where Allow is, as those of a double click on a dialog's Close button would."
  (dolist (hide '("const d = document.createElement('div'); d.id = 'over'; d.style = 'position:fixed;inset:0;background:#fff'; document.body.append(d)"
                  ;; Over the right edge of the button only.
                  "const d = document.createElement('div'); d.id = 'over'; const r = document.querySelector('.px-chat-approval-allow').getBoundingClientRect(); d.style = `position:fixed;top:${r.top}px;left:${r.right - 5}px;width:40px;height:40px;background:#fff`; document.body.append(d)"
                  "document.getElementById('box').style.visibility = 'hidden'"
                  "document.getElementById('box').style.opacity = '0'"
                  "document.getElementById('box').style.opacity = '0.1'"
                  "Object.defineProperty(document, 'visibilityState', {value: 'hidden', configurable: true})"))
    (with-scripted-chat (page ran)
      (%send-in page "#chat" "buy 1")
      (is-true (%cards-shown page 1))
      (is-true (%within page (%ready-expression +open-allow+)))
      (%js-in page (format nil "(() => { ~A; return true; })()" hide))
      (sleep 1.6)
      (is (null (%js-in page (%ready-expression +open-allow+))) "usable after: ~A" hide)
      (multiple-value-bind (x y) (%at page +open-allow+)
        (%hold-clock page)
        (%js-in page "(() => { document.getElementById('over')?.remove(); document.getElementById('box').style = ''; delete document.visibilityState; return true; })()")
        (flet ((click () (%mouse page "mousePressed" x y) (%mouse page "mouseReleased" x y)))
          (click) (sleep 0.1) (click)
          (sleep 0.5)
          (is (eql 0 (funcall ran)) "answered after: ~A" hide)
          (%release-clock page)
          ;; The control: the same click a second later.
          (is-true (%within page (%ready-expression +open-allow+)))
          (click)
          (is-true (%within page "document.querySelector('.px-chat-stop').hidden"))
          (is (eql 1 (funcall ran))))))))

(test a-card-in-a-shadow-root-can-be-answered
  "The chat, with its styles, is moved into a shadow root inside another. In a closed one the script
cannot see what a click would hit, so nothing becomes usable, as the user guide says."
  (dolist (mode '("open" "closed"))
    (with-scripted-chat (page ran)
      (%js-in page (format nil "(() => { const chat = document.getElementById('chat'), style = document.querySelector('style'); let at = document.getElementById('box'); for (const m of ['open', '~A']) { const host = document.createElement('div'); host.style.height = '100%'; at.append(host); at = host.attachShadow({mode: m}); at.append(style.cloneNode(true)); } at.append(chat); window.inner = at; return true; })()" mode))
      (%js-in page "(() => { inner.querySelector('.px-chat-input').value = 'buy 1'; inner.querySelector('.px-chat-send').click(); return true; })()")
      (is-true (%within page (format nil "!!inner.querySelector('~A')" +open-allow+)))
      (let ((ready (format nil "inner.querySelector('~A').getAttribute('aria-disabled') === 'false'" +open-allow+)))
        (cond ((string= mode "open")
               (is-true (%within page ready))
               (let ((at (%js-in page (format nil "(r => [r.left + r.width / 2, r.top + r.height / 2])(inner.querySelector('~A').getBoundingClientRect())" +open-allow+))))
                 (%mouse page "mousePressed" (aref at 0) (aref at 1))
                 (%mouse page "mouseReleased" (aref at 0) (aref at 1)))
               (is-true (%within page "inner.querySelector('.px-chat-stop').hidden"))
               (is (eql 1 (funcall ran))))
              (t (sleep 1.6)
                 (is (null (%js-in page ready)))))))))

(test a-host-that-takes-the-pointer-from-disabled-elements-does-not-lock-a-card
  (with-scripted-chat (page ran)
    (%js-in page "(() => { const s = document.createElement('style'); s.textContent = '[aria-disabled=true]{pointer-events:none}'; document.head.append(s); return true; })()")
    (%send-in page "#chat" "buy 1")
    (is-true (%cards-shown page 1))
    (%press page "#chat" "allow")
    (is-true (%within page "document.querySelector('.px-chat-stop').hidden"))
    (is (eql 1 (funcall ran)))))

(test a-window-s-inner-size-does-not-decide-what-is-in-view
  "A phone's browser may make it smaller while the user has zoomed in."
  (with-scripted-chat (page ran)
    (%js-in page "(() => { for (const p of ['innerWidth', 'innerHeight']) Object.defineProperty(window, p, {value: 40, configurable: true}); return true; })()")
    (%send-in page "#chat" "buy 1")
    (is-true (%cards-shown page 1))
    (%press page "#chat" "allow")
    (is-true (%within page "document.querySelector('.px-chat-stop').hidden"))
    (is (eql 1 (funcall ran)))))

(test time-in-which-nobody-looked-does-not-count
  "As in a background tab, whose timers run rarely: the page's script stands still for 1.5 seconds."
  (with-scripted-chat (page ran)
    (%send-in page "#chat" "buy 1")
    (is-true (%cards-shown page 1))
    (is-true (%within page (%ready-expression +open-allow+)))
    (%js-in page (format nil "(() => { const b = document.querySelector('~A'), end = performance.now() + 1500; while (performance.now() < end); b.click(); return true; })()" +open-allow+))
    (sleep 0.5)
    (is (eql 0 (funcall ran)))
    (%press page "#chat" "allow")
    (is-true (%within page "document.querySelector('.px-chat-stop').hidden"))
    (is (eql 1 (funcall ran)))))

(test a-card-can-be-answered-in-the-lowest-transcript
  "The text box is as high as the user can make it, in the lowest chat there is."
  (with-scripted-chat (page ran :height 192)
    (%js-in page "document.querySelector('.px-chat-input').style.height = '1000px', true")
    (is (> 40 (%js-in page "document.querySelector('.px-chat-log').clientHeight")))
    (%send-in page "#chat" "buy 1")
    (is-true (%cards-shown page 1))
    (%press page "#chat" "allow")
    (is-true (%within page "document.querySelector('.px-chat-stop').hidden"))
    (is (eql 1 (funcall ran)))))

(test a-card-taller-than-the-pane-is-shown-from-its-start
  (with-scripted-chat (page ran :height 260)
    (%fill page)
    (%send-in page "#chat" (format nil "with [~{~D~^,~}]" (loop for i from 1 to 75 collect i)))
    (is-true (%cards-shown page 1))
    (sleep 1.6)
    (is-true (%js-in page "(() => { const c = document.querySelector('.px-chat-approval-open').getBoundingClientRect(), l = document.querySelector('.px-chat-log').getBoundingClientRect(); return c.height > l.height && Math.abs(c.top - l.top) <= 2; })()"))
    (is (null (%js-in page (%ready-expression +open-allow+))) "a button nobody has seen can be used")
    (%press page "#chat" "allow")
    (is-true (%within page "!document.querySelector('.px-chat-approval-open')"))
    (is (eql 1 (funcall ran)))))
