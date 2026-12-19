;;;; chat-fragment-tests.lisp --- the chat fragment for a host app's own page (#1544)
;;;;
;;;; praxeon/chat-ui's CHAT-FRAGMENT is a chat a host app puts in its own page, styled only through
;;;; custom properties and driven by CHAT-FRAGMENT-JS against praxeon/web's service routes. The
;;;; static tests read the HTML and the stylesheet. The browser test serves a page that loads the
;;;; vendored Bulma, as a host app's page does, with two fragments: #themed, inside an element
;;;; that sets --px-chat-accent and --px-chat-radius, and #plain, which sets nothing and so takes
;;;; Bulma's variables. Each talks to its own praxeon/web app with :SURFACE :SERVICE under a
;;;; prefix. The page also has a host rule that gives every button display:inline-flex, as
;;;; Bulma's .button does, to check that the hidden attribute still hides the Stop button. Like
;;;; the other browser tests here, it SKIPS when no browser is found.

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

(test the-fragment-s-stylesheet-styles-only-the-fragment
  (let ((css (praxeon/chat-ui:chat-fragment-css)))
    (is (plusp (length (%css-selectors css))))
    (dolist (s (%css-selectors css))
      (is (eql 0 (search ".px-chat" s)) "a selector outside the fragment: ~S" s))
    (is (null (search "@layer" css))
        "a layered rule loses to every unlayered Bulma rule, whatever its specificity")
    (is (null (search "@import" css)))
    (dolist (property '("--px-chat-accent" "--px-chat-radius" "--px-chat-font" "--px-chat-text"
                        "--px-chat-bg" "--px-chat-reply-bg" "--px-chat-border"
                        "--bulma-link" "--bulma-radius" "--bulma-text" "--bulma-border"))
      (is (search (format nil "var(~A" property) css) "the stylesheet does not read ~A" property))))

(test the-fragment-s-html-has-its-own-classes-and-the-host-s-words
  (let ((html (praxeon/chat-ui:chat-fragment :api "/assistant/p/lead" :id "chat-1"
                                             :labels '(:send "Ask" :stopped "Halted \"now\""))))
    (dolist (part '("class=px-chat " "id=chat-1" "data-px-chat-api=\"/assistant/p/lead\""
                    "class=px-chat-log" "class=px-chat-input" "class=px-chat-send"
                    "class=px-chat-stop" ">Ask</button>" ">Stop</button>"))
      (is (search part html) "~S is not in ~A" part html))
    (is (search "Halted &quot;now&quot;" html) "a label is escaped in its attribute: ~A" html)
    (dolist (bulma '("\"button" "button " "is-primary" "\"field" "\"control" "\"textarea"))
      (is (null (search (format nil "class=~A" (string-left-trim "\"" bulma)) html))
          "the fragment uses Bulma's class ~A" bulma)))
  (signals error (praxeon/chat-ui:chat-fragment :api "/a" :labels '(:nope "x")))
  (signals error (praxeon/chat-ui:chat-fragment :api "/a" :labels '(:send 1)))
  (signals error (praxeon/chat-ui:chat-fragment :api nil)))

;;; --- in a browser, on a page with Bulma ---------------------------------------------------

(defun %fragment-responder (agent message locale)
  "Answers \"echo: MESSAGE\". For the message \"wait\" it runs until the turn is cancelled, or
for 20 seconds, as a turn blocked on a model call would."
  (declare (ignore agent locale))
  (if (string= message "wait")
      (let ((deadline (+ (get-internal-real-time) (* 20 internal-time-units-per-second))))
        (loop until (or (actor:turn-cancelled-p actor:*turn-cancel*)
                        (> (get-internal-real-time) deadline))
              do (sleep 0.02))
        nil)
      (format nil "echo: ~A" message)))

(defun %fragment-service (prefix)
  (web:make-app :prefix prefix :surface :service :agent-name "Echo"
                :conversation-key (lambda (env) (declare (ignore env)) "viewer")
                :make-agent (lambda (key) (declare (ignore key)) (quiet-agent))
                :responder #'%fragment-responder))

(defun %fragment-page ()
  (format nil "<!doctype html>
<html><head><meta charset=\"utf-8\">
<link rel=\"stylesheet\" href=\"~A\">
<style>~A
#themed-box{--px-chat-accent:rgb(1, 2, 3);--px-chat-radius:7px;height:420px}
#plain-box{height:300px}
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

(defun %fragment-host-app ()
  (let ((a (%fragment-service "/a"))
        (b (%fragment-service "/b"))
        (assets (hyperion/router:to-app (hyperion/router:router (hyperion/assets:mount)))))
    (lambda (env)
      (let ((path (getf env :path-info)))
        (cond ((string= path "/page")
               (list 200 '(:content-type "text/html; charset=utf-8") (list (%fragment-page))))
              ((eql 0 (search "/a/" path)) (funcall a env))
              ((eql 0 (search "/b/" path)) (funcall b env))
              (t (funcall assets env)))))))

(defun %js-in (page expression)
  (aion/cdp:evaluate page expression))

(defun %within (page expression &optional (seconds 10))
  "True when EXPRESSION becomes truthy in PAGE within SECONDS."
  (handler-case (progn (aion/cdp:wait-for page :expression expression :timeout seconds) t)
    (aion/cdp:cdp-timeout () nil)))

(defun %style (page selector property)
  (%js-in page (format nil "getComputedStyle(document.querySelector('~A')).~A" selector property)))

(test the-fragment-on-a-page-with-bulma-takes-the-host-s-theme-and-runs-a-turn-and-a-stop
  (let ((browser-path (aion/cdp:find-browser)))
    (if (null browser-path)
        (skip "No Chrome or Edge found; set OURANOS_BROWSER to run the chat fragment page")
        (let ((port nil) (handler nil))
          (setf handler (hyperion/test-ports:call-with-port
                         (lambda (p)
                           (prog1 (hyperion/server:start (%fragment-host-app)
                                                         :port p :host "127.0.0.1" :log nil
                                                         :workers 8)
                             (setf port p)))))
          (unwind-protect
               (aion/cdp:with-browser (browser :executable browser-path)
                 (let ((page (aion/cdp:new-page browser)))
                   (aion/cdp:navigate page (format nil "http://127.0.0.1:~D/page" port))
                   (is-true (%within page "getComputedStyle(document.body).getPropertyValue('--bulma-link') !== ''")
                            "the page did not load Bulma")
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
                   ;; The plain one takes Bulma's.
                   (is (equal (%js-in page "(() => { const s = document.createElement('span'); s.style.color = 'var(--bulma-link)'; document.body.appendChild(s); const c = getComputedStyle(s).color; s.remove(); return c; })()")
                              (%style page "#plain .px-chat-send" "backgroundColor"))
                       "the plain fragment's Send button is not Bulma's link colour")
                   (is (equal "6px" (%style page "#plain .px-chat-input" "borderTopLeftRadius"))
                       "the plain fragment's corners are not Bulma's radius (0.375rem)")
                   ;; A turn: the message and its reply, as text.
                   (aion/cdp:type-text page "#themed .px-chat-input" "hello <b>there</b>")
                   (aion/cdp:click page "#themed .px-chat-send")
                   (is-true (%within page "[...document.querySelectorAll('#themed .px-chat-reply')].some(e => e.textContent === 'echo: hello <b>there</b>')")
                            "the reply did not appear: ~S" (aion/cdp:text-of page "#themed .px-chat-log"))
                   (is (equal "hello <b>there</b>" (aion/cdp:text-of page "#themed .px-chat-user")))
                   (is (eql 0 (%js-in page "document.querySelectorAll('#themed .px-chat-log b').length"))
                       "a message was put in the page as HTML")
                   (is (equal "rgb(1, 2, 3)" (%style page "#themed .px-chat-user" "backgroundColor")))
                   (is (equal "" (%js-in page "document.querySelector('#themed .px-chat-input').value"))
                       "the box was not cleared after the message was sent")
                   (is (equal "" (aion/cdp:text-of page "#plain .px-chat-log"))
                       "the other fragment's conversation shows this one's messages")
                   ;; Stop: shown while a turn runs, and the turn ends as stopped.
                   (aion/cdp:type-text page "#themed .px-chat-input" "wait")
                   (aion/cdp:click page "#themed .px-chat-send")
                   (is-true (%within page "getComputedStyle(document.querySelector('#themed .px-chat-stop')).display !== 'none'")
                            "the Stop button did not appear while the turn ran")
                   (aion/cdp:click page "#themed .px-chat-stop")
                   (is-true (%within page "[...document.querySelectorAll('#themed .px-chat-note')].some(e => e.textContent === 'Stopped.')")
                            "the stopped turn was not shown: ~S" (aion/cdp:text-of page "#themed .px-chat-log"))
                   (is-true (%within page "getComputedStyle(document.querySelector('#themed .px-chat-stop')).display === 'none'")
                            "the Stop button stayed after the turn ended")
                   ;; Reloaded, the fragment shows the conversation so far.
                   (aion/cdp:navigate page (format nil "http://127.0.0.1:~D/page" port))
                   (is-true (%within page "[...document.querySelectorAll('#themed .px-chat-reply')].some(e => e.textContent === 'echo: hello <b>there</b>')")
                            "the transcript was not shown again after a reload")))
            (ignore-errors (hyperion/server:stop handler)))))))
