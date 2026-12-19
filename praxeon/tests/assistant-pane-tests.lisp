;;;; assistant-pane-tests.lisp --- praxeon/assistant-pane (#1544)
;;;;
;;;; The pane is called as a server would call it, with a Clack env built here. Turns use an echo
;;;; responder, or one that signals the conditions a backend would, so nothing calls a model.

(cl:defpackage #:praxeon/assistant-pane/tests
  (:use #:cl #:fiveam)
  (:local-nicknames (#:ap #:praxeon/assistant-pane)
                    (#:actor #:praxeon/actor))
  (:export #:run-tests #:assistant-pane))

(in-package #:praxeon/assistant-pane/tests)

(def-suite assistant-pane :description "praxeon/assistant-pane (#1544)")
(in-suite assistant-pane)

(defun run-tests () (run! 'assistant-pane))

;;; --- calling the pane -------------------------------------------------------------------

(defun %call (app method path &key query json)
  "Call APP with METHOD and PATH, and return (values STATUS HEADERS BODY). JSON, a string, is
sent as the body."
  (let ((env (list :request-method method :path-info path :query-string query
                   :headers (make-hash-table :test 'equal)
                   :content-type (and json "application/json"))))
    (when json (setf env (hyperion/http:cache-body-string env json)))
    (destructuring-bind (status headers body) (funcall app env)
      (values status headers
              (cond ((functionp body) body)
                    ((and (consp body) (stringp (first body))) (format nil "~{~A~}" body))
                    (t body))))))

(defun %status-of (app path &key query)
  (values (%call app :get path :query query)))

(defun %env (&optional query)
  (list :request-method :get :path-info "/" :query-string query
        :headers (make-hash-table :test 'equal)))

(defparameter *personas*
  '((:id "alpha" :version 3 :name "Alpha" :title "Planner" :summary "Plans the work."
     :accent "#2942ff" :initials "AL")
    (:id "beta" :version "2" :name "Beta" :title "Editor" :summary "Edits drafts."
     :accent "#ffd84d" :icon "pencil")
    (:id "gamma_1" :name "Gamma" :accent "#00d1b2" :initials "G")))

(define-condition fake-signed-out (error) ()
  (:report "The backend is signed out for secret@example.com; run login."))

(define-condition fake-limit (error) ((reset :initarg :reset :reader fake-limit-reset))
  (:report "Usage limit reached for secret@example.com."))

(defun %classify (c)
  (typecase c
    (fake-signed-out :logged-out)
    (fake-limit (list :usage-limit (fake-limit-reset c)))
    (t nil)))

(defun %pane (&rest keys &key (made (list 0)) &allow-other-keys)
  "An assistant pane over *PERSONAS*, keyed on the `who' parameter, whose turn answers \"ID:
MESSAGE\" from the persona's agent's name. The message \"signed-out\" signals FAKE-SIGNED-OUT and
\"limit\" FAKE-LIMIT with a reset an hour on. MADE is a one-element list counting agents made.
KEYS go to MAKE-ASSISTANT-PANE, ahead of these defaults, since of two equal keywords in one call
the leftmost is used."
  (let ((keys (copy-list keys)))
    (remf keys :made)
    (apply #'ap:make-assistant-pane
           (append
            keys
            (list :personas *personas*
                  :agent-for (lambda (id) (incf (car made)) (actor:make-agent :name id))
                  :conversation-key (lambda (env) (hyperion/http:query-param env "who"))
                  :classify-error #'%classify
                  :responder (lambda (agent message locale)
                               (declare (ignore locale))
                               (cond ((string= message "signed-out") (error 'fake-signed-out))
                                     ((string= message "limit")
                                      (error 'fake-limit :reset (+ (get-universal-time) 3600)))
                                     (t (format nil "~A: ~A" (actor:agent-name agent) message)))))))))

(defun %say (app persona text &key (who "u"))
  (values (%call app :post (format nil "/assistant/p/~A/api/message" persona)
                 :query (format nil "who=~A" who)
                 :json (format nil "{\"message\":\"~A\"}" text))))

(defun %page (app persona &key (who "u"))
  (nth-value 2 (%call app :get (format nil "/assistant/p/~A/" persona)
                      :query (format nil "who=~A" who))))

(defun %status-html (app &key (who "u"))
  (nth-value 2 (%call app :get "/assistant/status" :query (format nil "who=~A" who))))

(defun %attr-in (html name)
  "The value of the first NAME=\"…\" or NAME=… attribute in HTML, or NIL."
  (let* ((dom (plump:parse html))
         (found nil))
    (plump:traverse dom (lambda (node)
                          (when (and (null found) (plump:element-p node)
                                     (plump:attribute node name))
                            (setf found (plump:attribute node name)))))
    found))

(defun %render (a env)
  (let ((spinneret:*html-style* :tree))
    (spinneret:with-html-string (ap:assistant-pane a env))))

;;; --- what make-assistant-pane accepts ------------------------------------------------------

(test make-assistant-pane-refuses-what-it-cannot-serve
  "A bad id, prefix, persona, option key or settings link is refused when the pane is made, with
the persona's fault named. Control: *PERSONAS* and the defaults are accepted."
  (flet ((refused (&rest keys) (signals error (apply #'%pane keys)))
         (persona (&rest changes)
           (let ((p (copy-list (first *personas*))))
             (loop for (k v) on changes by #'cddr do (setf (getf p k) v))
             (list p))))
    (refused :id "1pane")
    (refused :id "has space")
    (refused :prefix "assistant")
    (refused :prefix "/")
    (refused :prefix "/assistant/")
    (refused :prefix "/a//b")
    (refused :personas (persona :id "has space"))
    (refused :personas (persona :id "a/b"))
    (refused :personas (persona :id ""))
    (refused :personas (persona :id "../x"))
    (refused :personas (persona :accent "blue"))
    (refused :personas (persona :accent "#12345"))
    (refused :personas (persona :name nil))
    (refused :personas (persona :icon "pencil"))   ; and its :initials
    (refused :personas (persona :initials "ABC"))
    (refused :personas (persona :initials nil))
    (refused :personas (list (first *personas*) (first *personas*)))
    (refused :web-options '(:prefix "/x"))
    (refused :web-options '(:conversation-key nil))
    (refused :pane-options '(:title "x"))
    (refused :settings-href "javascript:alert(1)")
    (refused :status-texts '(:hello "x"))
    (refused :agent-for 42)
    (refused :default-persona "no such/id"))
  (finishes (%pane))
  (finishes (%pane :prefix "/app/assistant" :id "helper_2"
                   :web-options '(:theme-css "body{}" :transport :sse)
                   :pane-options '(:state :docked :states (:docked :minimized)))))

;;; --- the host page -----------------------------------------------------------------------

(test the-picker-shows-exactly-the-personas-it-was-given
  "The picker lists the request's personas, in their order, with the default selected, and
nothing else. A :PERSONAS function gives each request its own list: a persona one caller may not
see is not in that caller's picker. With one persona there is no select, only its name."
  (let* ((a (%pane :default-persona "beta"
                   :personas (lambda (env)
                               (if (equal (hyperion/http:query-param env "who") "operator")
                                   *personas*
                                   (subseq *personas* 0 2)))))
         (user (plump:parse (%render a (%env "who=u"))))
         (operator (plump:parse (%render a (%env "who=operator")))))
    (flet ((options (dom)
             (map 'list (lambda (o) (plump:attribute o "value"))
                  (plump:get-elements-by-tag-name dom "option"))))
      (is (equal '("alpha" "beta") (options user)))
      (is (equal '("alpha" "beta" "gamma_1") (options operator)))
      (let ((selected (remove-if-not (lambda (o) (plump:attribute o "selected"))
                                     (coerce (plump:get-elements-by-tag-name user "option") 'list))))
        (is (equal '("beta") (mapcar (lambda (o) (plump:attribute o "value")) selected))))
      (let ((alpha (find "alpha" (coerce (plump:get-elements-by-tag-name user "option") 'list)
                         :key (lambda (o) (plump:attribute o "value")) :test #'equal)))
        (is (equal "Plans the work." (plump:attribute alpha "title")))
        (is (equal "#2942ff" (plump:attribute alpha "data-accent")))
        (is (equal "#ffffff" (plump:attribute alpha "data-text")) "white reads on a dark accent")
        (is (equal "AL" (plump:attribute alpha "data-initials"))))
      (is (equal "#000000" (%attr-in (%render (%pane :personas (list (second *personas*)))
                                              (%env))
                                     "data-text"))
          "black reads on a light accent"))
    (let ((one (plump:parse (%render (%pane :personas (list (third *personas*))) (%env)))))
      (is (zerop (length (plump:get-elements-by-tag-name one "select"))))
      (is (search "Gamma" (plump:serialize one nil))))))

(test the-pane-is-hyperion-s-floating-pane-loading-the-body-under-the-prefix
  "The pane is FLOATING-PANE's, with the app's title and options, and its body loads from
PREFIX/body when it is first opened, unless the app says otherwise."
  (let* ((html (%render (%pane :title "Helper" :prefix "/app/assistant" :id "helper"
                               :pane-options '(:state :docked :launcher-label "Ask"))
                        (%env)))
         (dom (plump:parse html)))
    (is (search "Helper" html))
    (is (equal "docked" (%attr-in html "data-state")))
    (is (equal "/app/assistant/body" (%attr-in html "hx-get")))
    (is (equal "hy-pane-open once" (%attr-in html "hx-trigger")))
    (is (search "Ask" html))
    (is (= 1 (count "helper" (coerce (plump:get-elements-by-tag-name dom "section") 'list)
                    :key (lambda (s) (plump:attribute s "id")) :test #'equal)))))

(test the-body-has-the-default-persona-s-iframe-and-the-status-line
  (let* ((a (%pane :default-persona "beta"))
         (body (nth-value 2 (%call (ap:assistant-pane-app a) :get "/assistant/body" :query "who=u")))
         (dom (plump:parse body))
         (frames (plump:get-elements-by-tag-name dom "iframe")))
    (is (= 1 (length frames)) "one iframe, the active persona's: ~S" body)
    (is (equal "/assistant/p/beta/" (plump:attribute (elt frames 0) "src")))
    (is (equal "beta" (plump:attribute (elt frames 0) "data-persona")))
    (is (equal "2" (plump:attribute (elt frames 0) "data-persona-version")))
    (is (equal "Beta" (plump:attribute (elt frames 0) "title")))
    (is (equal "ready" (%attr-in body "data-state")))
    (is (equal "/assistant/status" (%attr-in body "hx-get"))))
  (let ((none (nth-value 2 (%call (ap:assistant-pane-app (%pane :personas (lambda (env) (declare (ignore env)) '())))
                                  :get "/assistant/body"))))
    (is (search "No assistant is available." none))
    (is (null (search "<iframe" none)))))

;;; --- the personas' apps ------------------------------------------------------------------

(test a-persona-id-that-is-not-valid-or-not-offered-answers-404-and-makes-nothing
  "A path under PREFIX/p/ whose id is not [A-Za-z0-9_-]+, or names a persona this request was not
offered, is 404, and no app or agent is made for it. Control: an offered persona's page is 200,
and makes its app once, whatever path under it is asked for."
  (let* ((made (list 0))
         (a (%pane :made made
                   :personas (lambda (env)
                               (if (equal (hyperion/http:query-param env "who") "operator")
                                   *personas*
                                   (subseq *personas* 0 2)))))
         (app (ap:assistant-pane-app a))
         (apps (lambda () (hash-table-count (ap::%a-apps a)))))
    (dolist (path '("/assistant/p/a.b/" "/assistant/p/../" "/assistant/p/" "/assistant/p//api/progress"
                    "/assistant/p/has%20space/" "/assistant/p/nobody/" "/assistant/p/gamma_1/"
                    "/assistant/p/gamma_1/api/progress" "/assistant/p/ALPHA/"))
      (is (eql 404 (%status-of app path :query "who=u")) "~A was answered" path))
    (is (zerop (funcall apps)) "an app was made for a path that is not an offered persona")
    (is (zerop (car made)) "an agent was made")
    (is (eql 200 (%status-of app "/assistant/p/alpha/" :query "who=u")))
    (is (eql 200 (%status-of app "/assistant/p/alpha" :query "who=u")))
    (is (eql 200 (%status-of app "/assistant/p/alpha/api/progress" :query "who=u")))
    (is (= 1 (funcall apps)))
    (is (eql 200 (%status-of app "/assistant/p/gamma_1/" :query "who=operator"))
        "control: the operator is offered gamma_1")
    (is (= 2 (funcall apps)))
    (is (eql 403 (%status-of app "/assistant/p/alpha/" :query "nobody=1"))
        "no user key: praxeon/web refuses the request, as it does for any app")))

(test each-persona-keeps-its-own-conversation-with-each-user
  "A message to one persona is in that persona's transcript for that user, and not in another
persona's, or in the same persona's for another user. Each persona's agent is its own."
  (let* ((made (list 0))
         (app (ap:assistant-pane-app (%pane :made made))))
    (is (eql 200 (%say app "alpha" "hello")))
    (is (search "alpha: hello" (%page app "alpha")) "the reply came from the alpha agent")
    (is (null (search "hello" (%page app "beta"))) "beta's transcript has alpha's message")
    (is (null (search "hello" (%page app "alpha" :who "v"))) "another user sees the message")
    (is (eql 200 (%say app "beta" "there")))
    (is (search "beta: there" (%page app "beta")))
    (is (= 3 (car made)) "one agent per user and persona: ~D" (car made))))

(test every-url-a-persona-s-page-writes-is-under-its-prefix
  "The persona's chat page writes its routes under PREFIX/p/ID, as praxeon/web's :PREFIX makes it."
  (let ((page (%page (ap:assistant-pane-app (%pane)) "alpha")))
    (dolist (needle '("/api/" "/_hyperion/"))
      (loop with start = 0
            for at = (search needle page :start2 start)
            while at
            do (is (string= "/assistant/p/alpha" page :start2 (max 0 (- at 18)) :end2 at)
                   "~A outside the persona's prefix: ~S" needle
                   (subseq page (max 0 (- at 40)) (min (length page) (+ at 20))))
               (setf start (1+ at))))
    (is (search "/assistant/p/alpha/api/message" page))))

;;; --- the backend's state ------------------------------------------------------------------

(test a-turn-that-ends-signed-out-or-at-a-usage-limit-shows-on-the-status-line
  "A turn whose error CLASSIFY-ERROR calls signed out shows the signed-out text, for that user only,
until CLEAR-BACKEND-STATE. A usage limit shows its text with the reset time, and ends at that time.
The status line never shows the condition's own words. Control: another error shows nothing."
  (let* ((now (get-universal-time))
         (clock (list now))
         (a (%pane :clock (lambda () (car clock)) :settings-href "/settings"))
         (app (ap:assistant-pane-app a)))
    (%say app "alpha" "ordinary")
    (is (equal "ready" (%attr-in (%status-html app) "data-state")))
    (%say app "alpha" "signed-out")
    (let ((html (%status-html app)))
      (is (equal "logged-out" (%attr-in html "data-state")))
      (is (search "Sign in to use the assistant." html))
      (is (equal "/settings" (%attr-in html "href")))
      (is (null (search "secret@example.com" html)) "the condition's words reached the page"))
    (is (equal "ready" (%attr-in (%status-html app :who "v") "data-state")) "another user is not signed out")
    (ap:clear-backend-state a "u")
    (is (equal "ready" (%attr-in (%status-html app) "data-state")))
    (%say app "beta" "limit")
    (let ((html (%status-html app)))
      (is (equal "usage-limit" (%attr-in html "data-state")))
      (is (search "Usage limit reached. It resets at" html))
      (is-true (%attr-in html "datetime") "the reset time is a <time>")
      (is (plusp (parse-integer (%attr-in html "data-reset"))))
      (is (null (search "secret@example.com" html))))
    (setf (car clock) (+ now 7200))
    (is (equal "ready" (%attr-in (%status-html app) "data-state")) "the limit outlived its reset")))

(test the-status-function-is-asked-when-the-body-loads-and-not-on-each-poll
  "STATUS is called when the body loads, and :NOT-INSTALLED or :LOGGED-OUT shows its text with the
settings link; :READY and :UNKNOWN show nothing, and a STATUS that signals shows the error text.
The status line's poll does not call it."
  (let* ((answer (list :not-installed))
         (calls (list 0))
         (a (%pane :status (lambda (env) (declare (ignore env)) (incf (car calls))
                             (if (eq (car answer) :signal) (error "status failed") (car answer)))
                   :settings-href "/settings"
                   :status-texts '(:not-installed "Install it first.")))
         (app (ap:assistant-pane-app a))
         (body (lambda () (nth-value 2 (%call app :get "/assistant/body" :query "who=u")))))
    (let ((html (funcall body)))
      (is (equal "not-installed" (%attr-in html "data-state")))
      (is (search "Install it first." html) "the app's own text")
      (is (search "href=\"/settings\"" html)))
    (is (= 1 (car calls)))
    (%status-html app)
    (%status-html app)
    (is (= 1 (car calls)) "the poll called STATUS")
    (dolist (case '((:logged-out . "logged-out") (:ready . "ready") (:unknown . "ready")
                    (:signal . "error")))
      (setf (car answer) (car case))
      (is (equal (cdr case) (%attr-in (funcall body) "data-state")) "~S" (car case)))))

;;; --- routing, the script and the styles -------------------------------------------------------

(test wrap-assistant-pane-sends-only-the-prefix-to-the-pane
  (let ((app (ap:wrap-assistant-pane (%pane)
                                     (lambda (env) (declare (ignore env))
                                       (list 200 '(:content-type "text/plain") (list "host"))))))
    (is (search "data-state" (nth-value 2 (%call app :get "/assistant/status" :query "who=u"))))
    (is (equal "host" (nth-value 2 (%call app :get "/"))))
    (is (equal "host" (nth-value 2 (%call app :get "/assistantx/status"))))
    (is (equal "host" (nth-value 2 (%call app :get "/other/assistant/status"))))
    (is (eql 404 (%status-of app "/assistant/nothing")))))

(test the-script-and-styles-are-served-under-the-prefix
  "The script is PANE-JS and ASSISTANT-PANE-JS; it keeps every use of storage in a try and sends no
message between frames. The kit's stylesheet and the assistant's are served under the prefix."
  (let* ((app (ap:assistant-pane-app (%pane)))
         (js (nth-value 2 (%call app :get "/assistant/assistant-pane.js")))
         (flat (remove-if (lambda (c) (member c '(#\Space #\Newline #\Return #\Tab))) js)))
    (is (search "window.hyPaneStart=" flat))
    (is (search "window.hyAssistantStart=" flat))
    (is (null (search "postMessage" js)) "no message crosses between the frames")
    (is (search "try{returnwindow.localStorage.getItem(" flat))
    (is (search "try{returnwindow.localStorage.setItem(" flat))
    (is (search "@layer hy-assistant" (nth-value 2 (%call app :get "/assistant/assistant-pane.css"))))
    (is (eql 200 (%status-of app (format nil "/assistant~A" (hyperion/assets:url :kit)))))
    (let ((head (let ((spinneret:*html-style* :tree))
                  (spinneret:with-html-string (ap:assistant-pane-head (%pane))))))
      (is (search (format nil "/assistant~A" (hyperion/assets:url :kit)) head))
      (is (search "/assistant/assistant-pane.js" head)))))

;;; --- the host page in a real browser --------------------------------------------------------

(defparameter *browser-scenario* "
var r = [];
function log(k, v) { r.push(k + '=' + v); document.getElementById('results').textContent = r.join(' '); }
function frames() { return Array.from(document.querySelectorAll('[data-hy-assistant-frames] iframe')); }
function shown() { return frames().filter(function (f) { return !f.hidden; }).map(function (f) { return f.getAttribute('data-persona'); }).join(','); }
function avatar() { return document.querySelector('.hy-assistant-avatar'); }
function pick(id) { var s = document.querySelector('[data-hy-assistant-picker]'); s.value = id; s.dispatchEvent(new Event('change', {bubbles: true})); }
function saved() { try { return localStorage.getItem('hy-assistant:hy-assistant'); } catch (e) { return 'refused'; } }
var steps = [
  function () {
    log('frames', frames().length); log('shown', shown());
    log('avatar', avatar().textContent + ',' + avatar().style.getPropertyValue('--hy-assistant-accent'));
    log('inert', !!document.querySelector('[data-hy-assistant-frames]').inert);
    log('select', document.querySelector('[data-hy-assistant-picker]').value);
    log('state', document.querySelector('[data-hy-assistant-status]').getAttribute('data-state'));
  },
  function () {
    pick('beta');
    log('after-pick', frames().length + ',' + shown());
    log('beta-src', frames()[1] ? frames()[1].getAttribute('src') : 'none');
    log('beta-avatar', avatar().getAttribute('data-icon') + ',' + avatar().style.getPropertyValue('--hy-assistant-accent'));
    log('saved', saved());
  },
  function () {
    pick('alpha');
    log('back', frames().length + ',' + shown());
    log('htmx', !!window.htmx); log('done', 'yes');
  }
];
var i = 0;
function next() {
  if (i < steps.length) {
    try { steps[i++](); } catch (e) { log('error-' + i, String(e.message).replace(/ /g, '_')); }
    setTimeout(next, 400);
  }
}
document.addEventListener('DOMContentLoaded', function () { setTimeout(next, 1500); });
")

(defparameter *remember-seed*
  "try { localStorage.setItem('hy-assistant:hy-assistant', 'beta'); } catch (e) {}"
  "Run before the pane's script: the browser was left on beta last time.")

(defun %host-page (pane env &key seed (scenario *browser-scenario*))
  (spinneret:with-html-string
    (:doctype)
    (:html
      (:head (:meta :charset "utf-8")
             (:script :src (hyperion/assets:url :htmx))
             (when seed (:script (:raw seed)))
             (ap:assistant-pane-head pane))
      (:body
        (:main "The host app's page.")
        (ap:assistant-pane pane env)
        (:pre :id "results")
        (:script (:raw scenario))))))

(defun %browser-results (pane path &key seed)
  "Serve a host page with PANE at PATH, run the browser on it, and return what it logged, or
:NO-BROWSER."
  (let ((browser (aion/cdp:find-browser)))
    (if (null browser)
        :no-browser
        (let* ((host (hyperion/router:to-app
                      (hyperion/router:router
                       (hyperion/assets:mount)
                       (hyperion/router:route
                        :get path
                        (lambda (env)
                          (list 200 '(:content-type "text/html; charset=utf-8")
                                (list (%host-page pane env :seed seed))))))))
               (port nil)
               (handler (hyperion/test-ports:call-with-port
                         (lambda (p)
                           (prog1 (hyperion/server:start (ap:wrap-assistant-pane pane host)
                                                         :port p :host "127.0.0.1" :log nil)
                             (setf port p))))))
          (unwind-protect
               (hyperion/assets/tests::%kit-results
                (hyperion/assets/tests::%run-browser browser
                                                     (format nil "http://127.0.0.1:~D~A" port path)))
            (ignore-errors (hyperion/server:stop handler)))))))

(defun %browser-pane (&rest keys)
  (apply #'%pane :conversation-key (constantly "u") :pane-options '(:load :at-once) keys))

(test the-host-page-switches-personas-in-a-real-browser
  "The pane's body loads with the default persona's iframe and avatar; picking another persona
makes its iframe, shows it, paints its avatar and remembers it; picking the first again shows the
iframe that was kept, without making another."
  (let ((results (%browser-results (%browser-pane) "/host")))
    (if (eq results :no-browser)
        (skip "No Chrome or Edge found; set OURANOS_BROWSER to run the host page")
        (flet ((saw (key) (cdr (assoc key results :test #'string=))))
          (is (equal "yes" (saw "done")) "the page ran every step: ~S" results)
          (is (null (remove-if-not (lambda (p) (search "error" (car p))) results))
              "a step threw: ~S" results)
          (is (equal "1" (saw "frames")))
          (is (equal "alpha" (saw "shown")))
          (is (equal "AL,#2942ff" (saw "avatar")))
          (is (equal "false" (saw "inert")))
          (is (equal "alpha" (saw "select")))
          (is (equal "ready" (saw "state")))
          (is (equal "2,beta" (saw "after-pick")))
          (is (equal "/assistant/p/beta/" (saw "beta-src")))
          (is (equal "pencil,#ffd84d" (saw "beta-avatar")))
          (is (equal "beta" (saw "saved")))
          (is (equal "2,alpha" (saw "back")) "picking alpha again made another iframe")
          (is (equal "true" (saw "htmx")))))))

(test the-host-page-remembers-the-persona-and-blocks-the-chat-while-signed-out
  "A browser left on beta opens on beta. While STATUS says signed out, the chats are inert, so
nothing can be typed, and the status line says so."
  (let ((results (%browser-results (%browser-pane :status (lambda (env) (declare (ignore env)) :logged-out))
                                   "/host" :seed *remember-seed*)))
    (if (eq results :no-browser)
        (skip "No Chrome or Edge found; set OURANOS_BROWSER to run the host page")
        (flet ((saw (key) (cdr (assoc key results :test #'string=))))
          (is (null (remove-if-not (lambda (p) (search "error" (car p))) results))
              "a step threw: ~S" results)
          (is (equal "beta" (saw "select")) "the remembered persona was not restored")
          (is (equal "beta" (saw "shown")))
          (is (equal "true" (saw "inert")) "the chats were not made inert")
          (is (equal "logged-out" (saw "state")))))))

(test the-example-page-has-the-pane-with-both-personas
  "The example's page has the pane, its picker lists the example's two personas, and the pane's
status line follows the example's *BACKEND*."
  (let ((app (praxeon/examples/assistant-pane:example-app)))
    (let ((page (nth-value 2 (%call app :get "/"))))
      (is (search "class=hy-pane" page))
      (is (search "value=planner" page))
      (is (search "value=editor" page))
      (is (search "/assistant/assistant-pane.js" page)))
    (let ((praxeon/examples/assistant-pane:*backend* :logged-out))
      (is (equal "logged-out" (%attr-in (nth-value 2 (%call app :get "/assistant/body"))
                                        "data-state"))))
    (is (eql 200 (%status-of app "/assistant/p/planner/")))))
