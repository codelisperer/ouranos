;;;; sse-browser-tests.lisp --- htmx's SSE extension, run by a real browser against sse-response (#1479).
;;;;
;;;; hyperion vendors htmx's SSE extension so that a page can follow a hyperion/sse stream with
;;;; attributes alone. This file serves such a page and drives it in a headless Chrome or Edge
;;;; through aion/cdp. The page loads the vendored htmx and the vendored extension and has no
;;;; script of its own. Inside an element with hx-ext="sse" and sse-connect="/events":
;;;; - #tick has sse-swap="tick", so each record's data replaces its content;
;;;; - #runs has hx-get="/runs" and hx-trigger="sse:tick", so each record makes htmx fetch /runs.
;;;;
;;;; /events is HYPERION/SSE:SSE-RESPONSE over a feed subscription, with :EVENT "tick". The test
;;;; publishes to the feed from Lisp and waits for the page to show each value, which is the
;;;; property an app relies on: the page changes when the server publishes, with no reload and
;;;; no JavaScript written for it.
;;;;
;;;; CONTROL: /plain is the same page without the extension's script. It must make no request
;;;; to /events and must still show "waiting" after the feed has a value, which shows that the
;;;; extension is what makes the page follow the stream.
;;;;
;;;; Closing the browser closes the stream. The stream's body notices at its next write, so the
;;;; test publishes until the body returns, and checks that it did: a body that never returns
;;;; holds a worker until the server stops.
;;;;
;;;; Like the other browser tests here, it SKIPS when no browser is found.

(in-package #:hyperion/assets/tests)

(in-suite hyperion-assets)

(defvar *sse-feed* nil
  "The feed /events streams.")

(defvar *sse-runs* (list 0)
  "How many times /runs has been fetched, in the car, for ATOMIC-INCF.")

(defvar *sse-ended* (list nil)
  "Set to T, in the car, when the stream's body returns.")

(defvar *sse-connects* (list 0)
  "How many requests /events has had, in the car, for ATOMIC-INCF.")

(defun %sse-page (&key (extension t))
  "The page. Without EXTENSION it loads htmx alone, for the control."
  (format nil "<!doctype html>
<html><head><meta charset=\"utf-8\">
<script src=\"~A\"></script>
~@[<script src=\"~A\"></script>~]
</head>
<body>
<div hx-ext=\"sse\" sse-connect=\"/events\">
  <div id=\"tick\" sse-swap=\"tick\">waiting</div>
  <div id=\"runs\" hx-get=\"/runs\" hx-trigger=\"sse:tick\" hx-swap=\"innerHTML\">runs-0</div>
</div>
</body></html>"
          (assets:url :htmx) (and extension (assets:url :htmx-sse))))

(defun %sse-app ()
  (router:to-app
   (router:router
    (assets:mount)
    (router:route :get "/sse" (lambda (env) (declare (ignore env)) (%html (%sse-page))))
    (router:route :get "/plain"
                  (lambda (env) (declare (ignore env)) (%html (%sse-page :extension nil))))
    (router:route :get "/runs"
                  (lambda (env) (declare (ignore env))
                    ;; ATOMIC-INCF returns the value before the increment, so add one: the Nth
                    ;; fetch answers runs-N.
                    (%html (format nil "runs-~D" (1+ (sb-ext:atomic-incf (car *sse-runs*)))))))
    (router:route :get "/events"
                  (lambda (env)
                    (declare (ignore env))
                    (sb-ext:atomic-incf (car *sse-connects*))
                    (destructuring-bind (status headers body)
                        (hyperion/sse:sse-response (hyperion/feed:subscribe *sse-feed* :hz 20)
                                                   :event "tick")
                      (list status headers
                            (lambda (writer)
                              (unwind-protect (funcall body writer)
                                (setf (car *sse-ended*) t))))))))))

(defun %sse-within (page expression)
  "True when the JavaScript EXPRESSION becomes truthy in PAGE within 10 seconds."
  (handler-case (progn (aion/cdp:wait-for page :expression expression :timeout 10) t)
    (aion/cdp:cdp-timeout () nil)))

(defun %sse-shows (page id text)
  "True when the element with ID shows TEXT within 10 seconds."
  (%sse-within page (format nil "document.getElementById('~A').textContent === '~A'" id text)))

(test a-page-with-only-htmx-attributes-follows-an-sse-response
  (let ((browser-path (aion/cdp:find-browser)))
    (if (null browser-path)
        (skip "No Chrome or Edge found; set OURANOS_BROWSER to run the SSE extension page")
        (let ((app (%sse-app)) (port nil) (handler nil))
          (setf *sse-feed* (hyperion/feed:make-feed)
                *sse-runs* (list 0)
                *sse-ended* (list nil)
                *sse-connects* (list 0))
          (hyperion/feed:publish *sse-feed* :tick "first")
          ;; One worker for the open stream, and more for the page, its scripts and /runs.
          (setf handler (ports:call-with-port
                         (lambda (p)
                           (prog1 (hyperion/server:start app :port p :host "127.0.0.1" :log nil
                                                             :workers 4)
                             (setf port p)))))
          (unwind-protect
               (progn
                 (aion/cdp:with-browser (browser :executable browser-path)
                   (let ((page (aion/cdp:new-page browser)))
                     ;; Control: without the extension's script nothing connects or changes.
                     (aion/cdp:navigate page (format nil "http://127.0.0.1:~D/plain" port))
                     (is-true (aion/cdp:evaluate page "typeof htmx === 'object'")
                              "the control page loaded htmx")
                     (sleep 1.5)
                     (is (equal '(0 "waiting") (list (car *sse-connects*)
                                                     (aion/cdp:text-of page "#tick")))
                         "without the extension, the page made no request to /events and #tick did not change")
                     (aion/cdp:navigate page (format nil "http://127.0.0.1:~D/sse" port))
                     (is-true (aion/cdp:evaluate page "typeof htmx === 'object'")
                              "the page loaded htmx")
                     (is-true (aion/cdp:evaluate page "Array.from(document.scripts).every(s => s.src !== '')")
                              "every script on the page is loaded from a file, so it has none of its own")
                     ;; The stream starts with the feed's current value (:FROM :START).
                     (is-true (%sse-shows page "tick" "first")
                         "sse-swap shows the value the feed held when the page connected: ~S"
                         (aion/cdp:text-of page "#tick"))
                     (hyperion/feed:publish *sse-feed* :tick "second")
                     (is-true (%sse-shows page "tick" "second")
                         "sse-swap shows a value published after the page connected: ~S"
                         (aion/cdp:text-of page "#tick"))
                     ;; Each record makes htmx fetch /runs, so its count is at least two.
                     (is-true (%sse-within page "parseInt(document.getElementById('runs').textContent.slice(5)) >= 2")
                         "hx-trigger=\"sse:tick\" fetched /runs on each record: ~S, ~D fetches"
                         (aion/cdp:text-of page "#runs") (car *sse-runs*))))
                 ;; The browser is closed. Publish until the body's write fails and it returns.
                 (loop for i from 0 below 100
                       until (car *sse-ended*)
                       do (hyperion/feed:publish *sse-feed* :tick (format nil "after-~D" i))
                          (sleep 0.1))
                 (is-true (car *sse-ended*)
                          "the stream's body returned after the browser closed the stream"))
            (ignore-errors (hyperion/server:stop handler))
            (is (ports:await-released port) "the port was still accepting after teardown"))))))
