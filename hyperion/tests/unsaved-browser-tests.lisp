;;;; unsaved-browser-tests.lisp --- the unsaved-changes guard, run by a real browser with the vendored htmx (#982).
;;;;
;;;; The guard acts on what a browser and htmx do: where a click goes, when htmx sends a request
;;;; and what it reports when the request ends, what happens to a request when htmx restores a
;;;; page from its history. A test of the script's text cannot show any of that, so this file
;;;; serves a page with an autosaving form, the notice region and the guard, and drives it in a
;;;; headless Chrome or Edge through aion/cdp: it types, clicks with the mouse, goes back, and reads
;;;; the page and what reached the server. It skips where no browser is found, as the other browser
;;;; tests here do; the GitHub runners for all three operating systems have Chrome.
;;;;
;;;; The save route answers as *UNSAVED-SAVE-MODE* says: at once with 200 or 500, after a second
;;;; with 200 or 500, or not until the test releases it (a save that never finishes, as far as the
;;;; page can tell). The page's own script records the status of every save XHR that ends in
;;;; window.saveLog, which survives htmx's history restore because it is on window.
;;;;
;;;; The cases, each named in its check:
;;;; - the table the browser runs is +TRANSITIONS+, read back from window.hyperionUnsaved;
;;;; - clean: a link is followed at once;
;;;; - pending: a click sends the save at once, and the link is followed when it succeeds;
;;;; - saving: a click waits, and the link is followed when the save succeeds;
;;;; - failed: #980's notice is shown; a click shows the bar at once, Stay keeps the page, Leave
;;;;   without saving leaves; with the form under data-hyperion-notices="off", the guard's own
;;;;   notice is shown instead;
;;;; - a save that never finishes: the bar appears after the hold timeout (1 s here), Stay (pressed
;;;;   as Escape) marks the form failed, and Leave without saving leaves;
;;;; - htmx requests: one whose target contains the form waits for the save, and one whose target
;;;;   does not is not held;
;;;; - beforeunload: cancelled in pending, saving and failed, not in clean, and a pending save is
;;;;   sent. Those checks dispatch the event from the page's script. Once, a navigation away from
;;;;   a page whose save failed is made through CDP, and the browser's own beforeunload dialog
;;;;   is seen and accepted;
;;;; - back, under the hub's ruling (b): a pending save is sent, a save already sent is answered
;;;;   after htmx has restored the previous page, and a failure after that is shown. The page's
;;;;   main content is hx-history-elt, which htmx's history restore replaces; the notice region,
;;;;   #hyperion-notices, is outside it, and the check says so;
;;;;   Forward then restores the form from htmx's cache marked failed, or clean when the save that
;;;;   was in flight succeeded; a link held when the user went back is not followed later;
;;;; - an outcome applied on Forward is the form's own and covers its newest edit: of two forms
;;;;   with no id that post to one URL, the one whose save failed stays failed; a change typed
;;;;   after Forward stays pending when the older save succeeds; and a change typed after a save
;;;;   was sent, which htmx dropped on Back, leaves the restored form failed;
;;;; - a save whose response replaces its own form (hx-swap outerHTML) releases a held link;
;;;; - an aborted save is failed, and the guard's notice is shown once;
;;;; - a held submit whose replay another listener cancels leaves the page open and guarded, and
;;;;   the same submit not cancelled is followed;
;;;; - the app's indicator: CSS on data-hyperion-save-state shows "Saving" and "Not saved".
;;;;
;;;; The page is served with Content-Security-Policy: script-src 'nonce-guard982', and every script
;;;; on it carries the nonce, the guard's through UNSAVED-CHANGES-GUARD :NONCE.

(in-package #:hyperion/assets/tests)

(in-suite hyperion-assets)

(defparameter +guard-nonce+ "guard982")

(defvar *unsaved-save-mode* :ok
  "How the save route answers: :OK, :FAIL, :SLOW-OK, :SLOW-FAIL or :HANG. :BY-TITLE waits, as
:HANG does, until the test releases it; then a title containing \"fail\" is answered with 500 at
once, and any other title with 200 half a second later, so the failure arrives first.")

(defvar *unsaved-release* nil
  "Set to true to let a :HANG save answer.")

(defvar *unsaved-saves* '()
  "The title field of every save the server received, newest first.")

(defvar *unsaved-lock* (sb-thread:make-mutex :name "unsaved saves"))

(defun %unsaved-received ()
  (sb-thread:with-mutex (*unsaved-lock*) (reverse *unsaved-saves*)))

(defun %unsaved-reset (mode)
  (sb-thread:with-mutex (*unsaved-lock*)
    (setf *unsaved-saves* '()
          *unsaved-save-mode* mode
          *unsaved-release* nil)))

(defparameter +guard-page-script+
  "htmx.config.historyCacheSize = 10;
window.saveLog = [];
(function () {
  var open = XMLHttpRequest.prototype.open;
  XMLHttpRequest.prototype.open = function (m, url) {
    var x = this;
    if (String(url).indexOf('/u/save') >= 0) {
      x.addEventListener('loadend', function () { window.saveLog.push(x.status); });
    }
    return open.apply(this, arguments);
  };
})();
window.cancelSubmits = false;
window.addEventListener('submit', function (e) { if (window.cancelSubmits) e.preventDefault(); });"
  "The page's own script: it records the status of every save that ends, and cancels every submit
while window.cancelSubmits is true, as another submit listener of the app's could.")

(defparameter +guard-page-style+
  ".save-status::after { content: \"Saved\"; }
[data-hyperion-save-state=\"saving\"] .save-status::after { content: \"Saving\"; }
[data-hyperion-save-state=\"failed\"] .save-status::after { content: \"Not saved\"; }"
  "The app's indicator, drawn from data-hyperion-save-state, as the guard's documentation shows.")

(defun %guard-form (delay off &optional outer)
  (spinneret:with-html
    (:div :data-hyperion-notices (when off "off")
      (:form :id "draft" :attrs (hyperion/unsaved:autosave-attributes :delay delay)
             :hx-post "/u/save" :hx-swap (if outer "outerHTML" "none")
        (:input :id "title" :name "title")
        (:span :id "status" :class "save-status")))))

(defun %guard-page (main &key (hold 5))
  "A whole page: the notice region and the guard, outside main#main, which is hx-history-elt; MAIN
writes main's contents."
  (spinneret:with-html-string
    (:doctype)
    (:html
      (:head (:meta :charset "utf-8")
             (:script :nonce +guard-nonce+ :src (assets:url :htmx))
             (:script :nonce +guard-nonce+ (:raw +guard-page-script+))
             (:style (:raw +guard-page-style+)))
      (:body
        (hyperion/notice:notice-region :nonce +guard-nonce+)
        (hyperion/unsaved:unsaved-changes-guard :hold-timeout hold :nonce +guard-nonce+)
        (:main :id "main" :hx-history-elt t (funcall main))
        (:div :id "side" "side-old")))))

(defun %guard-main (delay off &optional outer)
  (lambda ()
    (spinneret:with-html
      (%guard-form delay off outer)
      (:a :id "plain" :href "/u/other" "Other page")
      (:form :id "plain-form" :action "/u/other" :method "get"
        (:input :id "q" :name "q" :value "x")
        (:button :type "submit" :id "plain-submit" "Search"))
      (:button :type "button" :id "replace" :hx-get "/u/frag" :hx-target "#main" "Replace main")
      (:button :type "button" :id "side-refresh" :hx-get "/u/side" :hx-target "#side"
        "Refresh side"))))

(defun %guard-start-main (delay &optional twin)
  (lambda ()
    (spinneret:with-html
      (:p :id "start-marker" "start")
      (:button :type "button" :id "next"
               :hx-get (format nil "/u/~:[form~;twin~]-frag?delay=~D" twin delay)
               :hx-target "#main" :hx-push-url "/u/page2" "Next"))))

(defun %guard-twin-main (delay)
  "Two autosaving forms with no id that post to the same URL, as a list of notes might."
  (lambda ()
    (spinneret:with-html
      (dolist (name '("a" "b"))
        (:form :attrs (hyperion/unsaved:autosave-attributes :delay delay)
               :hx-post "/u/save" :hx-swap "none"
          (:input :id (format nil "title-~A" name) :name "title"))))))

(defun %query-integer (env name default)
  (let ((v (http:query-param env name)))
    (if v (parse-integer v) default)))

(defun %guard-html (body)
  (list 200 (list :content-type "text/html; charset=utf-8"
                  :content-security-policy (format nil "script-src 'nonce-~A'" +guard-nonce+))
        (list body)))

(defun %guard-save (env)
  (let ((title (http:form-param (http:body-string env) "title"))
        (mode *unsaved-save-mode*))
    (sb-thread:with-mutex (*unsaved-lock*) (push (or title "") *unsaved-saves*))
    (when (member mode '(:slow-ok :slow-fail)) (sleep 1))
    (when (member mode '(:hang :by-title))
      (loop repeat 400 until *unsaved-release* do (sleep 0.05)))
    (when (and (eq mode :by-title) (not (search "fail" title)))
      (sleep 0.5))
    (if (or (member mode '(:fail :slow-fail))
            (and (eq mode :by-title) (search "fail" title)))
        (list 500 (list :content-type "text/html; charset=utf-8")
              (list "<html><body><h1>Internal Server Error</h1></body></html>"))
        (list 200 (list :content-type "text/html; charset=utf-8") (list "")))))

(defun %guard-app ()
  (router:to-app
   (router:router
    (assets:mount)
    (router:route :get "/u/page"
                  (lambda (env)
                    (%guard-html (%guard-page (%guard-main (%query-integer env "delay" 60000)
                                                           (http:query-param env "off")
                                                           (http:query-param env "outer"))
                                              :hold (%query-integer env "hold" 5)))))
    (router:route :get "/u/start"
                  (lambda (env)
                    (%guard-html (%guard-page (%guard-start-main (%query-integer env "delay" 60000)
                                                                 (http:query-param env "twin"))))))
    (router:route :get "/u/twin-frag"
                  (lambda (env)
                    (%guard-html (spinneret:with-html-string
                                   (funcall (%guard-twin-main (%query-integer env "delay" 60000)))))))
    (router:route :get "/u/form-frag"
                  (lambda (env)
                    (%guard-html (spinneret:with-html-string
                                   (funcall (%guard-main (%query-integer env "delay" 60000) nil))))))
    (router:route :get "/u/frag" (lambda (env) (declare (ignore env))
                                   (%guard-html "<p id=\"frag-content\">frag-content</p>")))
    (router:route :get "/u/side" (lambda (env) (declare (ignore env)) (%guard-html "side-new")))
    (router:route :get "/u/other" (lambda (env) (declare (ignore env))
                                    (%guard-html "<!doctype html><p id=\"other\">other-page</p>")))
    (router:route :post "/u/save" #'%guard-save))))

;;; --- driving the page -------------------------------------------------------------------------

(defun %navigate-past-beforeunload (page url)
  "Navigate PAGE to URL from a page that has unsaved changes, and return the type of the dialog
the browser opened on the way, which this accepts, or NIL when it opened none within 5 seconds.
Page.navigate does not return while a beforeunload dialog is open, so the navigation runs in its
own thread while this one answers the dialog."
  (aion/cdp:drain-events page)
  ;; INTERRUPTS: a test thread that runs one navigation and ends; nothing interrupts it, and its
  ;; creator is not inside without-interrupts.
  (let* ((navigation (sb-thread:make-thread
                      (lambda () (handler-case (progn (aion/cdp:navigate page url) :loaded)
                                   (error (e) e)))
                      :name "unsaved navigation"))
         (dialog (handler-case
                     (progn (aion/cdp::%wait-for-event
                             page
                             (lambda (e) (string= (aion/cdp:event-method e) "Page.javascriptDialogOpening"))
                             5 "a beforeunload dialog")
                            (let ((e (find "Page.javascriptDialogOpening" (aion/cdp:drain-events page)
                                           :key #'aion/cdp:event-method :test #'string=)))
                              (aion/cdp:json-get (aion/cdp:event-params e) "type")))
                   (aion/cdp:cdp-timeout () nil))))
    (when dialog
      (aion/cdp:send page "Page.handleJavaScriptDialog" :params (aion/cdp:json-object "accept" t)))
    (values dialog (sb-thread:join-thread navigation))))

;; htmx pushes /u/page2 before it swaps the form in, and attaches the form's triggers in its settle
;; step, 20 ms later by default, on a timer. A test that types once the form is in the page can
;; send its keystrokes, and a Back, before that timer runs, and on a busy runner it did: htmx never
;; saw the input or the guard's hyperion:save-now, so no save was sent. htmx removes the class
;; htmx-added from the inserted content in the same step that processes it, so this waits for that.
(defun %next-page (page)
  "Click #next and wait up to 3 seconds for the form's page: the address is /u/page2, the form is
in the page, and htmx has processed it. True when all three hold."
  (aion/cdp:click page "#next")
  (%js-true page "location.pathname === '/u/page2' && document.getElementById('draft') !== null && document.getElementById('draft').closest('.htmx-added') === null" 3))

(defun %js-true (page expression &optional (timeout 5))
  "Wait up to TIMEOUT seconds for EXPRESSION to be truthy in PAGE; true when it was, NIL when the
wait ran out."
  (handler-case (aion/cdp:wait-for page :expression expression :timeout timeout)
    (aion/cdp:cdp-timeout () nil)))

(defun %save-state (page)
  (aion/cdp:attribute-of page "#draft" "data-hyperion-save-state"))

(defun %path (page)
  (aion/cdp:evaluate page "location.pathname"))

(defun %bar-shown-p (page)
  (aion/cdp:evaluate page "!document.getElementById('hyperion-unsaved-bar').hidden"))

(defun %indicator (page)
  (aion/cdp:evaluate page "getComputedStyle(document.getElementById('status'), '::after').content"))

(defun %alert-text (page)
  (aion/cdp:text-of page "#hyperion-notices-alert"))

(defun %open-guard-page (page port query)
  (aion/cdp:navigate page (format nil "http://127.0.0.1:~D/u/page?~A" port query)))

(defun %beforeunload-cancelled-p (page)
  (aion/cdp:evaluate page "(() => { const e = new Event('beforeunload', {cancelable: true}); window.dispatchEvent(e); return e.defaultPrevented; })()"))

(defun %english (key)
  (getf hyperion/unsaved::+english+ key))

(defmacro %with-guard-browser ((page port) &body body)
  `(let ((browser-path (aion/cdp:find-browser)))
     (if (null browser-path)
         (skip "No Chrome or Edge found; set OURANOS_BROWSER to run the unsaved-changes guard page")
         (let ((app (%guard-app)) (,port nil) (handler nil))
           (%unsaved-reset :ok)
           (setf handler (ports:call-with-port
                          (lambda (p)
                            (prog1 (hyperion/server:start app :port p :host "127.0.0.1" :log nil)
                              (setf ,port p)))))
           (unwind-protect
                (aion/cdp:with-browser (browser :executable browser-path)
                  (let ((,page (aion/cdp:new-page browser)))
                    ,@body))
             (setf *unsaved-release* t)
             (ignore-errors (hyperion/server:stop handler))
             (is (ports:await-released ,port) "the port was still accepting after teardown"))))))

(test the-unsaved-changes-guard-holds-navigation-in-a-real-browser
  (%with-guard-browser (page port)
    ;; The table the browser runs is the Lisp table.
    (%open-guard-page page port "")
    (let ((table (aion/cdp:evaluate page "window.hyperionUnsaved.table")))
      (is (hash-table-p table) "window.hyperionUnsaved.table: ~S" table)
      (when (hash-table-p table)
        (is (eql 4 (hash-table-count table)) "four states")
        (dolist (state (hyperion/unsaved:save-states))
          (let ((row (gethash (string-downcase (symbol-name state)) table)))
            (is (and (hash-table-p row) (eql 5 (hash-table-count row))) "~S: ~S" state row)
            (when (hash-table-p row)
              (dolist (event '(:input :request :success :failure :stay))
                (is (equal (string-downcase (symbol-name (hyperion/unsaved:transition state event)))
                           (gethash (string-downcase (symbol-name event)) row))
                    "the browser's table agrees with TRANSITION for ~S ~S" state event)))))))

    ;; clean: a link is followed at once.
    (is (equal "clean" (%save-state page)))
    (is (equal "\"Saved\"" (%indicator page)) "the app's indicator reads the attribute")
    (is-false (%beforeunload-cancelled-p page) "beforeunload is not cancelled in clean")
    (aion/cdp:click page "#plain")
    (is (%js-true page "location.pathname === '/u/other'" 2) "clean: the link was followed")
    (is (null (%unsaved-received)) "and nothing was saved")

    ;; pending: the click sends the save at once, and the link is followed when it succeeds.
    (%unsaved-reset :ok)
    (%open-guard-page page port "delay=60000")
    (aion/cdp:type-text page "#title" "pending-text")
    (is (equal "pending" (%save-state page)))
    (aion/cdp:click page "#plain")
    (is (%js-true page "location.pathname === '/u/other'" 5) "pending: the link was followed after the save")
    (is (equal '("pending-text") (%unsaved-received)) "the pending save was sent at once")

    ;; saving: the click waits for the save, then the link is followed.
    (%unsaved-reset :slow-ok)
    (%open-guard-page page port "delay=0")
    (aion/cdp:type-text page "#title" "saving-text")
    (is (%js-true page "document.getElementById('draft').getAttribute('data-hyperion-save-state') === 'saving'" 2))
    (is (equal "\"Saving\"" (%indicator page)))
    (is-true (%beforeunload-cancelled-p page) "beforeunload is cancelled in saving")
    (aion/cdp:click page "#plain")
    (sleep 0.4)
    (is (equal "/u/page" (%path page)) "saving: the click is held while the save is in flight")
    (is-false (%bar-shown-p page) "and the bar is not shown before the hold timeout")
    (is (%js-true page "location.pathname === '/u/other'" 5) "saving: the link was followed after the save")

    ;; failed: #980's notice, then the bar at once; Stay keeps the page, Leave leaves.
    (%unsaved-reset :fail)
    (%open-guard-page page port "delay=0")
    (aion/cdp:type-text page "#title" "failed-text")
    (is (%js-true page "document.getElementById('draft').getAttribute('data-hyperion-save-state') === 'failed'" 3))
    (is (equal "\"Not saved\"" (%indicator page)))
    (is (search (getf hyperion/notice::+english+ :notice/failed) (%alert-text page))
        "the failure is shown by #980's notice: ~S" (%alert-text page))
    (is-true (%beforeunload-cancelled-p page) "beforeunload is cancelled in failed")
    (aion/cdp:click page "#plain")
    (is (%js-true page "!document.getElementById('hyperion-unsaved-bar').hidden" 1) "failed: the bar is shown at once")
    (is (equal (%english :guard/failed) (aion/cdp:text-of page ".hyperion-unsaved-text")))
    (is (aion/cdp:evaluate page "document.activeElement.classList.contains('hyperion-unsaved-stay')")
        "focus is on Stay")
    (aion/cdp:click page ".hyperion-unsaved-stay")
    (is-false (%bar-shown-p page) "Stay closes the bar")
    (sleep 0.3)
    (is (equal "/u/page" (%path page)) "and keeps the page")
    (aion/cdp:click page "#plain")
    (is (%js-true page "!document.getElementById('hyperion-unsaved-bar').hidden" 1))
    (aion/cdp:click page ".hyperion-unsaved-leave")
    (is (%js-true page "location.pathname === '/u/other'" 3) "Leave without saving leaves")

    ;; failed, with #980's notices turned off for the form: the guard shows its own.
    (%unsaved-reset :fail)
    (%open-guard-page page port "delay=0&off=1")
    (aion/cdp:type-text page "#title" "off-text")
    (is (%js-true page "document.getElementById('draft').getAttribute('data-hyperion-save-state') === 'failed'" 3))
    (sleep 0.2)
    (is (search (%english :guard/failed) (%alert-text page))
        "under data-hyperion-notices=off the guard adds its own notice: ~S" (%alert-text page))
    (is (null (search (getf hyperion/notice::+english+ :notice/failed) (%alert-text page)))
        "and #980 adds none")

    ;; Leaving a page whose save failed, by typing an address: the browser's own dialog asks.
    (multiple-value-bind (dialog navigation)
        (%navigate-past-beforeunload page (format nil "http://127.0.0.1:~D/u/other" port))
      (is (equal "beforeunload" dialog) "the browser opened its beforeunload dialog: ~S" dialog)
      (is (eq :loaded navigation) "and, accepted, the navigation finished: ~S" navigation))

    ;; A save that never finishes: the bar after the hold timeout; Stay marks it failed.
    (%unsaved-reset :hang)
    (%open-guard-page page port "delay=0&hold=1")
    ;; One keystroke: the save never answers, so a later keystroke's save would wait behind it
    ;; and the form would stay pending, never saving. How many keystrokes land before htmx sends
    ;; the first save depends on the machine's speed.
    (aion/cdp:type-text page "#title" "h")
    (is (%js-true page "document.getElementById('draft').getAttribute('data-hyperion-save-state') === 'saving'" 2))
    (aion/cdp:click page "#plain")
    (sleep 0.4)
    (is-false (%bar-shown-p page) "not before the hold timeout")
    (is (%js-true page "!document.getElementById('hyperion-unsaved-bar').hidden" 3)
        "the bar is shown when the hold timeout runs out")
    (is (equal (%english :guard/unsaved) (aion/cdp:text-of page ".hyperion-unsaved-text")))
    (aion/cdp:send page "Input.dispatchKeyEvent"
                   :params (aion/cdp:json-object "type" "keyDown" "key" "Escape" "code" "Escape"
                                                 "windowsVirtualKeyCode" 27))
    (is-false (%bar-shown-p page) "Escape is Stay: it closes the bar")
    (is (equal "failed" (%save-state page)) "and Stay marks a save still in flight failed")
    (aion/cdp:click page "#plain")
    (is (%js-true page "!document.getElementById('hyperion-unsaved-bar').hidden" 1)
        "the next click shows the bar at once")
    (aion/cdp:click page ".hyperion-unsaved-leave")
    (is (%js-true page "location.pathname === '/u/other'" 3) "Leave without saving leaves a save that never finished")
    (setf *unsaved-release* t)
    (sleep 0.2)

    ;; htmx requests: one that would replace the form waits; one that would not is not held.
    (%unsaved-reset :slow-ok)
    (%open-guard-page page port "delay=0")
    (aion/cdp:type-text page "#title" "htmx-text")
    (is (%js-true page "document.getElementById('draft').getAttribute('data-hyperion-save-state') === 'saving'" 2))
    (aion/cdp:click page "#side-refresh")
    (is (%js-true page "document.getElementById('side').textContent === 'side-new'" 0.8)
        "a request whose target does not contain the form is not held")
    (aion/cdp:click page "#replace")
    (sleep 0.3)
    (is (eql 1 (aion/cdp:query page "#draft")) "a request that would replace the form waits for the save")
    (is (%js-true page "document.getElementById('frag-content') !== null" 5)
        "and is issued when the save succeeds")

    ;; beforeunload in pending sends the save.
    (%unsaved-reset :ok)
    (%open-guard-page page port "delay=60000")
    (aion/cdp:type-text page "#title" "unload-text")
    (is-true (%beforeunload-cancelled-p page) "beforeunload is cancelled in pending")
    (is (%js-true page "window.saveLog.length === 1" 3) "and the pending save was sent")
    (is (equal '("unload-text") (%unsaved-received)))

    ;; Back, ruling (b): a save already sent is answered after the restore, and its failure is shown.
    (%unsaved-reset :slow-fail)
    (aion/cdp:navigate page (format nil "http://127.0.0.1:~D/u/start?delay=0" port))
    (is (%next-page page) "the form's page loaded, and htmx has processed the form")
    (aion/cdp:type-text page "#title" "back-text")
    (is (%js-true page "document.getElementById('draft').getAttribute('data-hyperion-save-state') === 'saving'" 2))
    (aion/cdp:evaluate page "history.back()")
    (is (%js-true page "location.pathname === '/u/start' && document.getElementById('start-marker') !== null" 3)
        "htmx restored the previous page into main#main")
    (is (eql 0 (aion/cdp:query page "#draft")) "and the form left the page")
    (is (%js-true page "window.saveLog.indexOf(500) >= 0" 4)
        "the save sent before Back was answered afterwards, not aborted: ~S"
        (aion/cdp:evaluate page "JSON.stringify(window.saveLog)"))
    (is (equal '("back-text") (%unsaved-received)) "and reached the server")
    (is (%js-true page (format nil "document.getElementById('hyperion-notices-alert').textContent.indexOf(~S) >= 0"
                               (%english :guard/lost))
                  2)
        "its failure is shown, in #hyperion-notices-alert: ~S" (%alert-text page))
    (is (aion/cdp:evaluate page "document.getElementById('hyperion-notices-alert').closest('#main') === null")
        "the notice region is outside main#main, the element htmx's history restore replaces")
    (aion/cdp:evaluate page "history.forward()")
    (is (%js-true page "location.pathname === '/u/page2' && document.getElementById('draft') !== null" 3)
        "Forward restores the form's page from htmx's history cache")
    (is (%js-true page "document.getElementById('draft').getAttribute('data-hyperion-save-state') === 'failed'" 2)
        "and the restored form shows that the save answered while it was away failed, not saving: ~S"
        (%save-state page))

    ;; Back, ruling (b): a pending save is sent on popstate, and succeeds with no notice.
    (%unsaved-reset :ok)
    ;; The form Forward restored is failed, so leaving it meets Chrome's beforeunload dialog.
    (%navigate-past-beforeunload page (format nil "http://127.0.0.1:~D/u/start?delay=60000" port))
    (is (%next-page page) "the form's page loaded, and htmx has processed the form")
    (aion/cdp:type-text page "#title" "flushed-text")
    (is (equal "pending" (%save-state page)))
    (aion/cdp:evaluate page "history.back()")
    (is (%js-true page "location.pathname === '/u/start' && document.getElementById('start-marker') !== null" 3))
    (is (%js-true page "window.saveLog.indexOf(200) >= 0" 3)
        "the pending save was sent on Back and answered: ~S"
        (aion/cdp:evaluate page "JSON.stringify(window.saveLog)"))
    (is (equal '("flushed-text") (%unsaved-received)))
    (is (equal "" (%alert-text page)) "and nothing is reported")

    ;; Back while a save is in flight, the save succeeds, then Forward: the cached form is clean.
    (%unsaved-reset :slow-ok)
    (aion/cdp:navigate page (format nil "http://127.0.0.1:~D/u/start?delay=0" port))
    (is (%next-page page) "the form's page loaded, and htmx has processed the form")
    (aion/cdp:type-text page "#title" "forward-text")
    (is (%js-true page "document.getElementById('draft').getAttribute('data-hyperion-save-state') === 'saving'" 2))
    (aion/cdp:evaluate page "history.back()")
    (is (%js-true page "location.pathname === '/u/start' && document.getElementById('start-marker') !== null" 3))
    (is (%js-true page "window.saveLog.indexOf(200) >= 0" 4) "the save was answered after Back")
    (aion/cdp:evaluate page "history.forward()")
    (is (%js-true page "location.pathname === '/u/page2' && document.getElementById('draft') !== null" 3))
    (is (%js-true page "document.getElementById('draft').getAttribute('data-hyperion-save-state') === 'clean'" 2)
        "Forward: the restored form is clean, because its save succeeded while it was away: ~S"
        (%save-state page))
    (is (equal "\"Saved\"" (%indicator page)) "and the indicator says so")
    (is (equal "" (%alert-text page)) "and nothing is reported")

    ;; A link held while saving, then Back: the hold ends, and the link is not followed later.
    (%unsaved-reset :slow-ok)
    (aion/cdp:navigate page (format nil "http://127.0.0.1:~D/u/start?delay=0" port))
    (is (%next-page page) "the form's page loaded, and htmx has processed the form")
    (aion/cdp:type-text page "#title" "held-back-text")
    (is (%js-true page "document.getElementById('draft').getAttribute('data-hyperion-save-state') === 'saving'" 2))
    (aion/cdp:click page "#plain")
    (is (aion/cdp:evaluate page "!!window.hyperionUnsaved && window.hyperionUnsaved.held !== null")
        "the link is held while saving")
    (aion/cdp:evaluate page "history.back()")
    (is (%js-true page "location.pathname === '/u/start' && document.getElementById('start-marker') !== null" 3))
    (is (aion/cdp:evaluate page "!!window.hyperionUnsaved && window.hyperionUnsaved.held === null")
        "Back ends the hold")
    (is (%js-true page "!!window.saveLog && window.saveLog.indexOf(200) >= 0" 4))
    (sleep 0.5)
    (is (equal "/u/start" (%path page)) "and the save's success does not follow the old link")
    (is (aion/cdp:evaluate page "!!document.getElementById('hyperion-unsaved-bar') && document.getElementById('hyperion-unsaved-bar').hidden")
        "and the bar is not shown")

    ;; A save whose swap replaces its own form (hx-swap outerHTML) still releases a held link.
    (%unsaved-reset :ok)
    (%open-guard-page page port "delay=60000&outer=1")
    (aion/cdp:type-text page "#title" "outer-text")
    (is (equal "pending" (%save-state page)))
    (aion/cdp:click page "#plain")
    (is (%js-true page "location.pathname === '/u/other'" 3)
        "the link is followed when the save that replaced its form succeeds, before the 5 s hold timeout")
    (is (equal '("outer-text") (%unsaved-received)))

    ;; An aborted save is failed, and the guard shows a notice, which #980's script does not.
    (%unsaved-reset :hang)
    (%open-guard-page page port "delay=0")
    ;; One keystroke: the save never answers, so a later keystroke's save would wait behind it
    ;; and the form would stay pending, never saving. How many keystrokes land before htmx sends
    ;; the first save depends on the machine's speed.
    (aion/cdp:type-text page "#title" "a")
    (is (%js-true page "document.getElementById('draft').getAttribute('data-hyperion-save-state') === 'saving'" 2))
    (aion/cdp:evaluate page "htmx.trigger('#draft', 'htmx:abort')")
    (is (%js-true page "document.getElementById('draft').getAttribute('data-hyperion-save-state') === 'failed'" 2)
        "the aborted save is failed: ~S" (%save-state page))
    (is (search (%english :guard/failed) (%alert-text page)) "its failure is shown: ~S" (%alert-text page))
    (is (eql 1 (aion/cdp:evaluate page "document.querySelectorAll('#hyperion-notices-alert [data-hyperion-notice]').length"))
        "once")
    (setf *unsaved-release* t)
    (sleep 0.2)

    ;; A held submit whose replay another listener cancels: the page stays, and stays guarded.
    (%unsaved-reset :ok)
    ;; The aborted form is failed, so leaving it meets Chrome's beforeunload dialog.
    (%navigate-past-beforeunload page (format nil "http://127.0.0.1:~D/u/page?delay=60000" port))
    (aion/cdp:type-text page "#title" "cancel-text")
    (aion/cdp:evaluate page "window.cancelSubmits = true")
    (aion/cdp:click page "#plain-submit")
    (is (%js-true page "window.saveLog.indexOf(200) >= 0 && window.hyperionUnsaved.held === null" 3)
        "the submit was held, the save sent, and the replay made")
    (is (equal "/u/page" (%path page)) "the cancelled replay leaves the page open")
    (is (aion/cdp:evaluate page "!!window.hyperionUnsaved && window.hyperionUnsaved.leaving === false")
        "and does not leave the beforeunload warning switched off")
    (aion/cdp:evaluate page "window.cancelSubmits = false")
    (aion/cdp:type-text page "#title" "-more")
    (aion/cdp:click page "#plain-submit")
    (is (%js-true page "location.pathname === '/u/other'" 3)
        "control: the same submit, not cancelled, is followed once the save succeeds")))

(defun %form-state-of (page input-id)
  "The save state of the form that holds the input INPUT-ID."
  (aion/cdp:evaluate page (format nil "document.getElementById('~A').closest('form').getAttribute('data-hyperion-save-state')" input-id)))

(defun %back-to-start (page)
  (aion/cdp:evaluate page "history.back()")
  (%js-true page "location.pathname === '/u/start' && document.getElementById('start-marker') !== null" 3))

(defun %forward-to-page2 (page input-id)
  (aion/cdp:evaluate page "history.forward()")
  (%js-true page (format nil "location.pathname === '/u/page2' && document.getElementById('~A') !== null" input-id) 3))

(test a-save-answered-while-its-page-was-away-applies-only-to-its-own-form-and-edit
  "A save answered after Back is applied to the form when Forward restores it, but only to that
form, and only when the form holds nothing newer than what the save sent. Copilot's two findings on
train 95 (#1404): two forms with no id that post to the same URL shared one outcome, and the
outcome of an older save marked clean a form that had changes the save did not carry."
  (%with-guard-browser (page port)
    ;; Two forms with no id and one save URL: one save fails, then the other succeeds.
    (%unsaved-reset :by-title)
    (aion/cdp:navigate page (format nil "http://127.0.0.1:~D/u/start?delay=60000&twin=1" port))
    (aion/cdp:click page "#next")
    (is (%js-true page "location.pathname === '/u/page2' && document.querySelectorAll('form.htmx-added, .htmx-added form').length === 0 && document.getElementById('title-b') !== null" 3)
        "the page with two forms loaded, and htmx has processed them")
    (aion/cdp:type-text page "#title-a" "fail-a")
    (aion/cdp:type-text page "#title-b" "ok-b")
    (is (equal '("pending" "pending") (list (%form-state-of page "title-a") (%form-state-of page "title-b"))))
    (is (%back-to-start page) "Back restored the start page")
    (setf *unsaved-release* t)
    (is (%js-true page "window.saveLog.length === 2" 4)
        "both saves sent on Back were answered: ~S" (aion/cdp:evaluate page "JSON.stringify(window.saveLog)"))
    (is (equal "[500,200]" (aion/cdp:evaluate page "JSON.stringify(window.saveLog)")) "the failure first, then the success")
    (is (%forward-to-page2 page "title-a") "Forward restored the page with two forms")
    (is (equal "failed" (%form-state-of page "title-a"))
        "the form whose save failed is failed, whatever the other form's save did")
    (is (equal "clean" (%form-state-of page "title-b")) "the form whose save succeeded is clean")
    (is-true (%beforeunload-cancelled-p page) "so leaving the page still warns")

    ;; Typed after Forward while the save sent on Back is still running: its success leaves the
    ;; newer change pending.
    ;; Leaving a form that is not clean sends its save from beforeunload, so the reset waits
    ;; until that save has reached the server and been recorded.
    (%unsaved-reset :ok)
    (%navigate-past-beforeunload page (format nil "http://127.0.0.1:~D/u/start?delay=60000" port))
    (sleep 0.5)
    (%unsaved-reset :hang)
    (is (%next-page page) "the form's page loaded, and htmx has processed the form")
    (aion/cdp:type-text page "#title" "first")
    (is (%back-to-start page) "Back restored the start page")
    (is (%js-true page "window.saveLog.length === 0" 1) "the save sent on Back is still running")
    (is (%forward-to-page2 page "title") "Forward restored the form while its save was running")
    (is (equal "saving" (%save-state page)))
    (aion/cdp:type-text page "#title" "-second")
    (is (equal "pending" (%save-state page)) "typing in the restored form makes it pending")
    (setf *unsaved-release* t)
    (is (%js-true page "window.saveLog.indexOf(200) >= 0" 4) "the older save succeeded")
    (sleep 0.3)
    (is (equal '("first") (%unsaved-received)) "and it carried only what was typed before Back")
    (is (equal "pending" (%save-state page))
        "the restored form keeps the change typed after Forward pending, not clean")
    (is-true (%beforeunload-cancelled-p page) "so leaving the page still warns")

    ;; Typed after a save was sent, then Back: the older save's success does not mark the
    ;; restored form clean.
    ;; Leaving a form that is not clean sends its save from beforeunload, so the reset waits
    ;; until that save has reached the server and been recorded.
    (%unsaved-reset :ok)
    (%navigate-past-beforeunload page (format nil "http://127.0.0.1:~D/u/start?delay=60000" port))
    (sleep 0.5)
    (%unsaved-reset :hang)
    (is (%next-page page) "the form's page loaded, and htmx has processed the form")
    (aion/cdp:type-text page "#title" "sent")
    (aion/cdp:evaluate page "htmx.trigger('#draft', 'hyperion:save-now')")
    (is (%js-true page "document.getElementById('draft').getAttribute('data-hyperion-save-state') === 'saving'" 2))
    (aion/cdp:type-text page "#title" "-queued")
    (is (equal "pending" (%save-state page)))
    (is (%back-to-start page) "Back restored the start page")
    (setf *unsaved-release* t)
    (is (%js-true page "window.saveLog.indexOf(200) >= 0" 4) "the save sent before Back succeeded")
    (sleep 1)
    (let ((received (%unsaved-received)))
      (is (equal "sent" (first received)) "the first save carried what was typed before it: ~S" received)
      (is (%forward-to-page2 page "title") "Forward restored the form")
      (is (equal (if (member "sent-queued" received :test #'equal) "clean" "failed") (%save-state page))
          "the restored form is clean only if the change typed after the first save reached the server: ~S"
          received))))
