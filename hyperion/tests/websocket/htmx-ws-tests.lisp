;;;; htmx-ws-tests.lisp --- hyperion/htmx-ws over real sockets (#1551).
;;;;
;;;; Every check that involves a socket goes through TCP to a running server-uv, with the small
;;;; client from hyperion/server-uv/websocket/tests. A browser's ws-send is played by sending
;;;; the JSON text it sends; the page with the real extension is driven in
;;;; hyperion/assets/tests (ws-browser-tests.lisp), where a browser is available.
;;;;
;;;; The origin test has its control in the same test: the same handshake from the page's own
;;;; origin is accepted, so the 403 is about the origin and not about the request.

(cl:defpackage #:hyperion/htmx-ws/tests
  (:use #:cl #:fiveam)
  (:local-nicknames (#:hws #:hyperion/htmx-ws)
                    (#:srv #:hyperion/server-uv)
                    (#:wsrv #:hyperion/server-uv/websocket)
                    (#:ws #:aion/websocket)
                    (#:c #:hyperion/server-uv/websocket/tests)
                    (#:feed #:hyperion/feed)
                    (#:channel #:hyperion/channel)
                    (#:session #:hyperion/session))
  (:export #:run-tests))

(in-package #:hyperion/htmx-ws/tests)

(def-suite htmx-ws :description "hyperion/htmx-ws: htmx's WebSocket extension on server-uv (#1551).")
(in-suite htmx-ws)

(defun run-tests ()
  (let ((result (run 'htmx-ws)))
    (explain! result)
    (results-status result)))

;;; --- parsing what ws-send sends ------------------------------------------------

(test parse-sent-reads-form-values-as-strings
  (let ((sent (hws:parse-sent
               "{\"text\":\"hi\",\"tag\":[\"a\",\"b\"],\"n\":3,\"x\":1.5,\"ok\":true,\"no\":false,\"z\":null,\"HEADERS\":{\"HX-Request\":\"true\",\"HX-Trigger\":\"f\"}}")))
    (is (equal "hi" (hws:sent-value sent "text")))
    (is (equal '("a" "b") (hws:sent-all sent "tag")) "a repeated field keeps every value, in order")
    (is (equal "3" (hws:sent-value sent "n")) "a number becomes its text, as in a form post")
    (is (equal "1.5" (hws:sent-value sent "x")))
    (is (equal '("true" "false" "null")
               (list (hws:sent-value sent "ok") (hws:sent-value sent "no") (hws:sent-value sent "z"))))
    (is (null (hws:sent-value sent "HEADERS")) "HEADERS is not a field")
    (is (equal "f" (hws:sent-header sent "hx-trigger")) "headers are read without case")
    (is (null (hws:sent-value sent "absent")))))

(test parse-sent-refuses-what-ws-send-never-sends
  (dolist (bad '("not json" "[1,2]" "\"a string\"" "{\"a\":{\"b\":\"c\"}}" "{\"a\":[[\"b\"]]}"
                 "{\"HEADERS\":\"x\"}" "{\"HEADERS\":{\"h\":1}}" "{\"a\":[{\"b\":1}]}"))
    (signals hws:malformed-message (hws:parse-sent bad) "~S is refused" bad))
  (signals hws:malformed-message (hws:parse-sent (c:utf8 "{}")) "a binary message is refused")
  ;; Control: the smallest message ws-send can send is accepted.
  (is (null (hws:sent-values (hws:parse-sent "{}")))))

(test parse-sent-reads-the-headers-htmx-really-sends
  ;; htmx 2.0.11's getHeaders sets HX-Trigger-Name from the element's name attribute and
  ;; HX-Target from the target's id, and each is null when the attribute is absent. A form with
  ;; no name sends both as null, so a parser that required a string refused every such form
  ;; (the browser test on #1552's first run). This is that message, as the extension builds it.
  (let ((sent (hws:parse-sent
               "{\"text\":\"from-the-page\",\"HEADERS\":{\"HX-Request\":\"true\",\"HX-Trigger\":\"f\",\"HX-Trigger-Name\":null,\"HX-Target\":null,\"HX-Current-URL\":\"http://127.0.0.1/ws\"}}")))
    (is (equal "from-the-page" (hws:sent-value sent "text")))
    (is (equal "f" (hws:sent-header sent "HX-Trigger")))
    (is (null (hws:sent-header sent "HX-Trigger-Name")) "a null header is absent")
    (is (null (assoc "HX-Target" (hws:sent-headers sent) :test #'string=))
        "a null header is not kept")))

(test parse-sent-does-not-use-the-lisp-reader
  (let ((sent (hws:parse-sent "{\"a\":\"#.(error \\\"read-eval\\\")\",\"b\":\"#+sbcl x\"}")))
    (is (equal "#.(error \"read-eval\")" (hws:sent-value sent "a")))
    (is (equal "#+sbcl x" (hws:sent-value sent "b")))))

;;; --- a server --------------------------------------------------------------------

(defmacro with-server ((port app) &body body)
  (let ((s (gensym "SERVER")))
    `(let ((,s (srv:start ,app :port 0 :workers 2)))
       (unwind-protect (let ((,port (srv:server-port ,s))) ,@body)
         (srv:stop ,s)))))

(defun text-of (frame)
  (and frame (= (first frame) ws:+text+)
       (sb-ext:octets-to-string (second frame) :external-format :utf-8)))

(defun read-text (client)
  (text-of (c:read-frame client)))

(defun send-text (client string)
  (c:send-frame client ws:+text+ (c:utf8 string)))

(defun session-cookie (head)
  "The session id from HEAD's Set-Cookie, or NIL."
  (let ((v (c:header-of head "Set-Cookie")))
    (when (and v (eql 0 (search session:*cookie-name* v)))
      (subseq v (1+ (length session:*cookie-name*)) (position #\; v)))))

(defun live-app (store &rest keys &key make-source &allow-other-keys)
  "/page is a plain page, so the browser gets its session cookie there; /live is WS-RESPONSE
with KEYS. Both are inside WRAP-SESSION with STORE. MAKE-SOURCE, when given, is called for each
handshake to make that socket's source, as a handler does: a subscription or cursor read by two
sockets would split its items between them."
  (remf keys :make-source)
  (session:wrap-session
   (lambda (env)
     (if (string= (getf env :path-info) "/page")
         (list 200 '(:content-type "text/html") '("<p>page</p>"))
         (apply #'hws:ws-response env
                (append (and make-source (list :source (funcall make-source))) keys))))
   store))

;;; --- the origin and the handshake -------------------------------------------------

(test a-handshake-from-another-origin-is-refused
  (with-server (port (live-app (session:make-memory-store)))
    (c:with-client (cl port :path "/live" :extra '("Origin: http://evil.example"))
      (is (= 403 (c:status-of (c:client-head cl))) "another site's page may not open the socket"))
    ;; Control: the same handshake from the page's own origin opens.
    (c:with-client (cl port :path "/live" :extra '("Origin: http://127.0.0.1"))
      (is (= 101 (c:status-of (c:client-head cl))) "the page's own origin may"))))

;;; --- sending a feed and a channel ---------------------------------------------------

(test a-feed-is-sent-as-html-fragments
  (let ((f (feed:make-feed)))
    (feed:publish f :price "10")
    (with-server (port (live-app (session:make-memory-store)
                                 :make-source (lambda () (feed:subscribe f :hz 50))
                                 :render (lambda (pair)
                                           (format nil "<span id=\"price\">~A</span>" (cdr pair)))))
      (c:with-client (cl port :path "/live" :extra '("Origin: http://127.0.0.1"))
        (is (= 101 (c:status-of (c:client-head cl))))
        (is (equal "<span id=\"price\">10</span>" (read-text cl))
            "the feed's value when the page connected")
        (feed:publish f :price "11")
        (is (equal "<span id=\"price\">11</span>" (read-text cl))
            "a value published after the page connected")))))

(test a-channel-is-sent-item-by-item
  (let ((ch (channel:make-channel)))
    (with-server (port (live-app (session:make-memory-store)
                                 :make-source (lambda () (channel:subscribe ch))))
      (c:with-client (cl port :path "/live" :extra '("Origin: http://127.0.0.1"))
        (is (= 101 (c:status-of (c:client-head cl))))
        ;; The cursor starts at the end, so publish once the socket is registered.
        (c:wait-until (lambda () (plusp (length hws::*entries*))))
        (channel:publish ch "<li id=\"a\">a</li>")
        (channel:publish ch "<li id=\"b\">b</li>")
        (is (equal "<li id=\"a\">a</li>" (read-text cl)))
        (is (equal "<li id=\"b\">b</li>" (read-text cl)))))))

;;; --- ws-send under the page's session -------------------------------------------------

(test ws-send-is-read-under-the-pages-session
  (let* ((store (session:make-memory-store))
         (got '())
         (app (live-app store
                        :store store
                        :on-send (lambda (sent)
                                   (push (list (hws:sent-value sent "text")
                                               (session:session-id (hws:sent-session sent)))
                                         got)
                                   (hws:send-fragment (hws:sent-websocket sent)
                                                      (format nil "<p id=\"echo\">~A</p>"
                                                              (hws:sent-value sent "text")))))))
    (with-server (port app)
      (let ((id (c:with-client (page port :path "/page")
                  (session-cookie (c:client-head page)))))
        (is-true id "the page gave the browser a session cookie")
        (c:with-client (cl port :path "/live"
                                :extra (list "Origin: http://127.0.0.1"
                                             (format nil "Cookie: ~A=~A" session:*cookie-name* id)))
          (is (= 101 (c:status-of (c:client-head cl))))
          (send-text cl "{\"text\":\"hello\",\"HEADERS\":{\"HX-Request\":\"true\"}}")
          (is (equal "<p id=\"echo\">hello</p>" (read-text cl)) "the answer to ws-send")
          (is (equal (list (list "hello" id)) got)
              "ON-SEND saw the field and the session of the page that opened the socket"))))))

(test a-malformed-message-closes-with-1007-and-does-not-reach-on-send
  (let ((calls 0))
    (with-server (port (live-app (session:make-memory-store)
                                 :on-send (lambda (sent) (declare (ignore sent)) (incf calls))))
      (c:with-client (cl port :path "/live" :extra '("Origin: http://127.0.0.1"))
        (send-text cl "[\"not\",\"an\",\"object\"]")
        (let ((frame (c:read-frame cl)))
          (is (= ws:+close+ (first frame)))
          (is (= ws:+invalid-payload+ (c:close-code-of frame)))))
      ;; Control: a well-formed message on a fresh socket does reach ON-SEND.
      (c:with-client (cl port :path "/live" :extra '("Origin: http://127.0.0.1"))
        (send-text cl "{\"text\":\"x\"}")
        (is-true (c:wait-until (lambda () (= calls 1))))))))

(test a-message-after-sign-out-closes-with-1008
  (let* ((store (session:make-memory-store))
         (calls 0)
         (app (live-app store :store store
                              :on-send (lambda (sent) (declare (ignore sent)) (incf calls)))))
    (with-server (port app)
      (let ((id (c:with-client (page port :path "/page") (session-cookie (c:client-head page)))))
        (c:with-client (cl port :path "/live"
                                :extra (list "Origin: http://127.0.0.1"
                                             (format nil "Cookie: ~A=~A" session:*cookie-name* id)))
          (send-text cl "{\"text\":\"before\"}")
          (is-true (c:wait-until (lambda () (= calls 1))) "a message while signed in is handled")
          (session:kill-session store id)
          (send-text cl "{\"text\":\"after\"}")
          (let ((frame (c:read-frame cl)))
            (is (= ws:+close+ (first frame)))
            (is (= ws:+policy-violation+ (c:close-code-of frame))))
          (is (= 1 calls) "the message after sign-out did not reach ON-SEND"))))))

(test store-without-a-session-is-an-error-at-the-handshake
  (signals error (hws:ws-response (list :headers (make-hash-table :test #'equal))
                                  :store (session:make-memory-store))))

;;; --- the shared thread ----------------------------------------------------------------

(test one-thread-pushes-and-it-stops-with-the-last-socket
  (let ((f (feed:make-feed)))
    (feed:publish f :n "0")
    (with-server (port (live-app (session:make-memory-store)
                                 :make-source (lambda () (feed:subscribe f :hz 50))
                                 :render (lambda (p) (format nil "<b id=\"n\">~A</b>" (cdr p)))))
      (let ((a (c:ws-connect port :path "/live" :extra '("Origin: http://127.0.0.1")))
            (b (c:ws-connect port :path "/live" :extra '("Origin: http://127.0.0.1"))))
        (unwind-protect
             (progn
               (is (equal "<b id=\"n\">0</b>" (read-text a)))
               (is (equal "<b id=\"n\">0</b>" (read-text b)))
               (is (= 2 (length hws::*entries*)) "both sockets are registered")
               (is-true hws::*pusher* "the shared thread is running")
               (is (= 1 (count-if (lambda (th) (equal "hyperion/htmx-ws pusher"
                                                      (sb-thread:thread-name th)))
                                  (sb-thread:list-all-threads)))
                   "two sockets share one thread"))
          (c:client-close a)
          (c:client-close b))
        (is-true (c:wait-until (lambda () (null hws::*pusher*)))
                 "the thread stopped once no socket was left")))))
