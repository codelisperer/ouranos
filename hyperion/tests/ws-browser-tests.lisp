;;;; ws-browser-tests.lisp --- htmx's WebSocket extension, run by a real browser against hyperion/htmx-ws (#1551).
;;;;
;;;; hyperion vendors htmx's WebSocket extension so that a page can receive HTML over a
;;;; WebSocket and send a form over it with attributes alone. This file serves such a page and
;;;; drives it in a headless Chrome or Edge through aion/cdp. The page loads the vendored htmx
;;;; and the vendored extension and has no script of its own. Inside an element with
;;;; hx-ext="ws" and ws-connect="/live":
;;;; - #tick is replaced by each fragment the server sends from a feed;
;;;; - a form with ws-send sends its field over the socket, and the server answers with a
;;;;   fragment that replaces #echo.
;;;;
;;;; The app is wrapped in WRAP-SESSION, and /live is HYPERION/HTMX-WS:WS-RESPONSE with that
;;;; store, so the test can check that the form's value was read under the session the page got
;;;; its cookie for: the store holds one session, and ON-SEND saw that session's id.
;;;;
;;;; CONTROL: /plain is the same page without the extension's script. It must make no handshake
;;;; to /live and must still show "waiting" after the feed has a value, which shows that the
;;;; extension is what connects the page.
;;;;
;;;; Like the other browser tests here, it SKIPS when no browser is found.

(in-package #:hyperion/assets/tests)

(in-suite hyperion-assets)

(defvar *ws-feed* nil "The feed /live sends.")
(defvar *ws-handshakes* (list 0) "How many handshakes /live has had, in the car, for ATOMIC-INCF.")
(defvar *ws-sent* (list nil) "What ON-SEND saw, newest first, in the car: (text session-id).")

(defun %ws-page (&key (extension t))
  "The page. Without EXTENSION it loads htmx alone, for the control."
  (format nil "<!doctype html>
<html><head><meta charset=\"utf-8\">
<script src=\"~A\"></script>
~@[<script src=\"~A\"></script>~]
</head>
<body>
<div hx-ext=\"ws\" ws-connect=\"/live\">
  <div id=\"tick\">waiting</div>
  <div id=\"echo\">none</div>
  <form id=\"f\" ws-send><input name=\"text\" value=\"from-the-page\"></form>
</div>
</body></html>"
          (assets:url :htmx) (and extension (assets:url :htmx-ws))))

(defun %ws-app (store)
  (hyperion/session:wrap-session
   (router:to-app
    (router:router
     (assets:mount)
     (router:route :get "/ws" (lambda (env) (declare (ignore env)) (%html (%ws-page))))
     (router:route :get "/plain"
                   (lambda (env) (declare (ignore env)) (%html (%ws-page :extension nil))))
     (router:route :get "/live"
                   (lambda (env)
                     (sb-ext:atomic-incf (car *ws-handshakes*))
                     (hyperion/htmx-ws:ws-response
                      env
                      :source (hyperion/feed:subscribe *ws-feed* :hz 20)
                      :render (lambda (pair)
                                (format nil "<div id=\"tick\">~A</div>" (cdr pair)))
                      :store store
                      :on-send (lambda (sent)
                                 (let ((text (hyperion/htmx-ws:sent-value sent "text")))
                                   (push (list text (hyperion/session:session-id
                                                     (hyperion/htmx-ws:sent-session sent)))
                                         (car *ws-sent*))
                                   (hyperion/htmx-ws:send-fragment
                                    (hyperion/htmx-ws:sent-websocket sent)
                                    (format nil "<div id=\"echo\">got ~A</div>" text)))))))))
   store))

(test a-page-with-only-htmx-attributes-uses-a-websocket
  (let ((browser-path (aion/cdp:find-browser)))
    (if (null browser-path)
        (skip "No Chrome or Edge found; set OURANOS_BROWSER to run the WebSocket extension page")
        (let* ((store (hyperion/session:make-memory-store))
               (app (%ws-app store)) (port nil) (handler nil))
          (setf *ws-feed* (hyperion/feed:make-feed)
                *ws-handshakes* (list 0)
                *ws-sent* (list nil))
          (hyperion/feed:publish *ws-feed* :tick "first")
          (setf handler (ports:call-with-port
                         (lambda (p)
                           (prog1 (hyperion/server:start app :server :uv :port p :host "127.0.0.1"
                                                             :log nil :workers 4)
                             (setf port p)))))
          (unwind-protect
               (aion/cdp:with-browser (browser :executable browser-path)
                 (let ((page (aion/cdp:new-page browser)))
                   ;; Control: without the extension's script nothing connects or changes.
                   (aion/cdp:navigate page (format nil "http://127.0.0.1:~D/plain" port))
                   (is-true (aion/cdp:evaluate page "typeof htmx === 'object'")
                            "the control page loaded htmx")
                   (sleep 1.5)
                   (is (equal '(0 "waiting") (list (car *ws-handshakes*)
                                                   (aion/cdp:text-of page "#tick")))
                       "without the extension, the page made no handshake to /live and #tick did not change")
                   (aion/cdp:navigate page (format nil "http://127.0.0.1:~D/ws" port))
                   (is-true (aion/cdp:evaluate page "Array.from(document.scripts).every(s => s.src !== '')")
                            "every script on the page is loaded from a file, so it has none of its own")
                   (is-true (%sse-shows page "tick" "first")
                            "the feed's value when the page connected replaced #tick: ~S"
                            (aion/cdp:text-of page "#tick"))
                   (hyperion/feed:publish *ws-feed* :tick "second")
                   (is-true (%sse-shows page "tick" "second")
                            "a value published after the page connected replaced #tick: ~S"
                            (aion/cdp:text-of page "#tick"))
                   (aion/cdp:evaluate page "document.getElementById('f').requestSubmit(), true")
                   (is-true (%sse-shows page "echo" "got from-the-page")
                            "ws-send sent the form, and the server's answer replaced #echo: ~S"
                            (aion/cdp:text-of page "#echo"))
                   (let ((sessions (hyperion/session:store-list store)))
                     (is (= 1 (length sessions)) "the page has one session")
                     (is (equal (list (list "from-the-page"
                                            (hyperion/session:session-id (first sessions))))
                                (car *ws-sent*))
                         "ON-SEND read the form under the page's session: ~S" (car *ws-sent*)))))
            (ignore-errors (hyperion/server:stop handler))
            (is (ports:await-released port) "the port was still accepting after teardown"))))))
