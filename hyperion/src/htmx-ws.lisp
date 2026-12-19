;;;; htmx-ws.lisp --- Serve a feed or a channel to htmx's WebSocket extension, and read what it sends (#1551).
;;;;
;;;; The counterpart of hyperion/sse for a page that uses hx-ext="ws":
;;;;
;;;;   <div hx-ext="ws" ws-connect="/live">
;;;;     <div id="price">...</div>
;;;;     <form ws-send><input name="text"></form>
;;;;   </div>
;;;;
;;;; WS-RESPONSE answers the extension's handshake with hyperion/server-uv/websocket. Each item
;;;; from a feed subscription or a channel cursor is rendered to HTML and sent as one text
;;;; message. The extension swaps every top-level element of a message into the page by its id
;;;; (an out-of-band swap), so what RENDER returns must be an element with an id.
;;;;
;;;; WHAT THE BROWSER SENDS. ws-send sends a JSON object: each form field's value, and a
;;;; HEADERS object holding htmx's request headers. PARSE-SENT turns it into a SENT, in which
;;;; every value is a string, as it would be in a form post. A message that is not such an
;;;; object closes the socket with 1007, and nothing reaches the application.
;;;;
;;;; THE ORIGIN AND THE SESSION. The handshake is refused with 403 unless CHECK-ORIGIN accepts
;;;; it, and the default is SAME-ORIGIN-P. Without that check, a page on another site could open
;;;; the socket with this site's cookies, and the socket would act as the user. The session is
;;;; the one WRAP-SESSION put on the handshake request. When STORE is given, each message first
;;;; checks that the session is still in STORE and has not expired, and closes the socket with
;;;; 1008 when it is gone, so signing out ends an open socket at its next message.
;;;;
;;;; ONE THREAD PUSHES FOR EVERY SOCKET. Feeds and channels are read by polling, and a socket
;;;; with a thread of its own would hold a thread while idle, which is the cost an SSE stream
;;;; has and a WebSocket avoids (#1447). So every open socket that has a source is polled by one
;;;; shared thread, every *POLL-MS* milliseconds. The thread starts with the first such socket
;;;; and stops when none is left.

(cl:defpackage #:hyperion/htmx-ws
  (:use #:cl)
  (:local-nicknames (#:wsrv #:hyperion/server-uv/websocket)
                    (#:ws #:aion/websocket)
                    (#:feed #:hyperion/feed)
                    (#:channel #:hyperion/channel)
                    (#:session #:hyperion/session)
                    (#:jzon #:com.inuoe.jzon)
                    (#:log #:aion/log)
                    (#:dyn #:aion/dynamic)
                    (#:bt #:bordeaux-threads))
  (:documentation
   "htmx's WebSocket extension on hyperion/server-uv/websocket.

    (router:route :get \"/live\"
      (lambda (env)
        (htmx-ws:ws-response env
          :source (feed:subscribe prices :hz 4)
          :render (lambda (pair) (format nil \"<span id=\\\"price\\\">~A</span>\" (cdr pair)))
          :on-send (lambda (sent) (save-note (htmx-ws:sent-value sent \"text\")
                                             (htmx-ws:sent-session sent))))))

WS-RESPONSE sends each item of a feed subscription or a channel cursor as HTML, and hands
each message the browser sends with ws-send to ON-SEND as a SENT. The handshake is refused
from another origin, and a message is handled under the session of the page that opened the
socket.")
  (:export #:ws-response #:send-fragment
           #:sent #:sent-p #:sent-values #:sent-value #:sent-all #:sent-headers #:sent-header
           #:sent-session #:sent-websocket
           #:parse-sent #:malformed-message #:malformed-message-reason
           #:*poll-ms*))

(in-package #:hyperion/htmx-ws)

(defparameter *poll-ms* 25
  "How often, in milliseconds, the shared thread polls the open sockets' feeds and channels.
A feed subscription's own rate still decides how often it emits; this only bounds how late an
emission is sent.")

;;; --- what the browser sends --------------------------------------------------

(defstruct (sent (:constructor %make-sent) (:copier nil))
  "One message the browser sent with ws-send, parsed.

VALUES is an alist from field name to a list of strings, in the order the message gave them; a
field that repeats, such as a checkbox group, has more than one. HEADERS is an alist from
header name to string, from the message's HEADERS object. SESSION is the session of the page
that opened the socket, or NIL when the application is not wrapped in WRAP-SESSION. WEBSOCKET
is the socket, for SEND-FRAGMENT."
  (values '() :type list)
  (headers '() :type list)
  (session nil)
  (websocket nil))

(defun sent-all (sent name)
  "Every value of field NAME in SENT, as a list of strings; NIL when the field is absent."
  (cdr (assoc name (sent-values sent) :test #'string=)))

(defun sent-value (sent name)
  "The first value of field NAME in SENT, or NIL. Use SENT-ALL for a field that can repeat."
  (first (sent-all sent name)))

(defun sent-header (sent name)
  "The value of htmx's request header NAME in SENT, compared without case, or NIL."
  (cdr (assoc name (sent-headers sent) :test #'string-equal)))

(define-condition malformed-message (error)
  ((reason :initarg :reason :reader malformed-message-reason))
  (:report (lambda (c stream)
             (format stream "hyperion/htmx-ws: the message is not a JSON object of form values: ~A"
                     (malformed-message-reason c))))
  (:documentation "Signalled by PARSE-SENT for a message that is not what ws-send sends."))

(defun %malformed (format-control &rest args)
  (error 'malformed-message :reason (apply #'format nil format-control args)))

(defun %scalar-string (value name)
  "VALUE as the string a form post would carry: a string as it is, a number as its JSON text,
true and false as their names and null as \"null\". Anything else is refused."
  (cond ((stringp value) value)
        ((eq value t) "true")
        ((null value) "false")
        ((eq value 'null) "null")
        ((integerp value) (format nil "~D" value))
        ((realp value) (jzon:stringify value))
        (t (%malformed "the value of ~S is an object or a nested list" name))))

(defun %field-values (value name)
  (if (and (vectorp value) (not (stringp value)))
      (loop for element across value
            collect (if (and (vectorp element) (not (stringp element)))
                        (%malformed "the value of ~S is a nested list" name)
                        (%scalar-string element name)))
      (list (%scalar-string value name))))

(defun parse-sent (message &key session websocket)
  "MESSAGE, the text ws-send sent, as a SENT. Signals MALFORMED-MESSAGE when MESSAGE is not a
string holding a JSON object, when a field's value is an object or a nested list, or when
HEADERS is present and is not an object of strings. A header whose value is null is left out,
because htmx sends HX-Trigger-Name and HX-Target as null when the element has no name or the
target has no id.

The JSON is read with jzon, so nothing in it is evaluated or interned. Its nesting is limited
to what ws-send produces: an object, holding values, lists of values and the HEADERS object."
  (unless (stringp message)
    (%malformed "it is a binary message"))
  (let ((object (handler-case (jzon:parse message :max-depth 3)
                  (error () (%malformed "it is not valid JSON")))))
    (unless (hash-table-p object)
      (%malformed "it is JSON but not an object"))
    (let ((values '()) (headers '()))
      (maphash
       (lambda (key value)
         (if (string= key "HEADERS")
             (if (hash-table-p value)
                 (maphash (lambda (h v)
                            ;; htmx sends HX-Trigger-Name and HX-Target as null when the
                            ;; element has no name or the target no id: the header is absent.
                            (cond ((eq v 'null))
                                  ((stringp v) (push (cons h v) headers))
                                  (t (%malformed "header ~S is not a string" h))))
                          value)
                 (%malformed "HEADERS is not an object"))
             (push (cons key (%field-values value key)) values)))
       object)
      (%make-sent :values (nreverse values) :headers (nreverse headers)
                  :session session :websocket websocket))))

;;; --- sending -------------------------------------------------------------------

(defun send-fragment (websocket html)
  "Send HTML to the page as one message. The extension swaps each top-level element of it into
the page by its id, so HTML is one or more elements with ids. Signals WEBSOCKET-CLOSED when the
socket is closed."
  (check-type html string)
  (wsrv:send-text websocket html))

(defun %default-render (item)
  "A feed pair's value, or a channel item, which must already be a string of HTML."
  (let ((html (if (consp item) (cdr item) item)))
    (if (stringp html)
        html
        (error "hyperion/htmx-ws: an item rendered to ~S, which is not a string of HTML; pass :RENDER"
               html))))

;;; --- the thread that pushes ----------------------------------------------------

(defstruct (%entry (:constructor %make-entry (websocket source render)))
  websocket source render)

(defvar *lock* (bt:make-lock "hyperion/htmx-ws"))
(defvar *entries* '() "The open sockets that have a source, under *LOCK*.")
(defvar *pusher* nil "The shared thread, or NIL when none is running, under *LOCK*.")

(defun %items (source)
  "The new items SOURCE has, without waiting."
  (etypecase source
    (feed:subscription (values (feed:take source)))
    (channel:cursor
     ;; A reader that fell behind the channel's window starts again from its earliest item;
     ;; for a page, a jump forward is better than a closed socket.
     (handler-bind ((channel:cursor-behind-window
                      (lambda (c) (declare (ignore c)) (invoke-restart 'channel:resync))))
       (channel:poll source)))))

(defun %remove (entry)
  (bt:with-lock-held (*lock*)
    (setf *entries* (remove entry *entries*))))

(defun %push-entry (entry)
  "Send ENTRY's new items. Returns NIL when the entry is finished: its socket closed, or an item
failed to render or send."
  (let ((ws (%entry-websocket entry)))
    (if (not (wsrv:websocket-open-p ws))
        nil
        (handler-case
            (progn
              (dolist (item (%items (%entry-source entry)) t)
                (send-fragment ws (funcall (%entry-render entry) item))))
          (wsrv:websocket-closed () nil)
          (error (e)
            (log:warn "htmx-ws: closing a socket whose item could not be sent"
                      :error (princ-to-string (type-of e)))
            (ignore-errors (wsrv:close-websocket ws :code ws:+internal-error+ :reason "internal error"))
            nil)))))

(defun %pusher-loop ()
  (loop
    (let ((entries (bt:with-lock-held (*lock*)
                     (when (null *entries*)
                       (setf *pusher* nil)
                       (return))
                     (copy-list *entries*))))
      (dolist (entry entries)
        (unless (%push-entry entry)
          (%remove entry)))
      (sleep (/ *poll-ms* 1000.0)))))

(defun %add (entry)
  (bt:with-lock-held (*lock*)
    (push entry *entries*)
    (unless *pusher*
      ;; THREAD-LIFETIME: independent -- one thread serves every open socket, whichever request
      ;; opened it, so no request's bindings belong in it; it ends when no socket is left.
      (setf *pusher* (bt:make-thread (lambda ()
                                       (dyn:unblock-interrupts)
                                       (%pusher-loop))
                                     :name "hyperion/htmx-ws pusher")))))

;;; --- the response --------------------------------------------------------------

(defun %session-live-p (session store)
  (let ((held (session:store-ref store (session:session-id session))))
    (and held (not (session:session-expired-p held)))))

(defun ws-response (env &key source render on-send on-open on-close store
                             (check-origin #'wsrv:same-origin-p)
                             (max-message-octets wsrv:*max-message-octets*))
  "Answer ENV, the handshake htmx's WebSocket extension sends for ws-connect, with a response
triple for hyperion/server-uv.

SOURCE, a feed subscription or a channel cursor, is sent to the page while the socket is open:
each item is passed to RENDER, and the HTML it returns is sent as one message. The default
RENDER sends a feed pair's value, or a channel item, which must then be a string of HTML. One
thread shared by every socket does the sending, so an idle socket holds no worker.

ON-SEND, a function of one SENT, is called for each message the page sends with ws-send. The
SENT carries the message's fields as strings, htmx's headers, the session that WRAP-SESSION put
on the handshake request, and the socket, so ON-SEND can answer with SEND-FRAGMENT. A message
that is not a JSON object of form values closes the socket with 1007 and does not reach
ON-SEND.

STORE, when given, is the session store WRAP-SESSION uses. Each message then first checks that
its session is still in STORE and has not expired, and closes the socket with 1008 when it is
gone. Pass it whenever ON-SEND acts for the user, so that signing out ends an open socket.

ON-OPEN and ON-CLOSE are called with the socket, and ON-CLOSE also with the close code and
reason, as in WEBSOCKET-RESPONSE.

The handshake is refused with 403 unless CHECK-ORIGIN, a function of the Origin header and
ENV, accepts it. The default, SAME-ORIGIN-P, refuses a page on another site, which would
otherwise open the socket with this site's cookies. A message over MAX-MESSAGE-OCTETS closes
the socket with 1009.

server-uv answers the handshake; it is not served by the Clack backends."
  (check-type source (or null feed:subscription channel:cursor))
  (let ((session (session:request-session env))
        (render (or render #'%default-render))
        (entry nil))
    (when (and store (null session))
      (error "hyperion/htmx-ws: :STORE was given but the request has no session; wrap the app in WRAP-SESSION with that store"))
    (wsrv:websocket-response
     env
     :check-origin check-origin
     :max-message-octets max-message-octets
     :on-open (lambda (ws)
                (when on-open (funcall on-open ws))
                (when source
                  (setf entry (%make-entry ws source render))
                  (%add entry)))
     :on-message (lambda (ws message)
                   (cond
                     ((and store (not (%session-live-p session store)))
                      (log:info "htmx-ws: a message after its session ended; closing")
                      (wsrv:close-websocket ws :code ws:+policy-violation+
                                               :reason "the session has ended"))
                     (t
                      (let ((sent (handler-case (parse-sent message :session session
                                                                    :websocket ws)
                                    (malformed-message (c)
                                      (log:info "htmx-ws: a malformed message; closing"
                                                :octets (length message))
                                      (wsrv:close-websocket
                                       ws :code ws:+invalid-payload+
                                          :reason (subseq (malformed-message-reason c)
                                                          0 (min 100 (length (malformed-message-reason c)))))
                                      nil))))
                        (when (and sent on-send)
                          (funcall on-send sent))))))
     :on-close (lambda (ws code reason)
                 (when entry (%remove entry))
                 (when on-close (funcall on-close ws code reason))))))
