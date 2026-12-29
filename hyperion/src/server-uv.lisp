;;;; server-uv.lisp --- accept, parse, call the handler, write (pre-publication issue 117, commit 3).
;;;;
;;;; The effectful half. hyperion/http1 decides what a message IS; this owns the socket, the
;;;; buffer, the env and the error boundary. No Clack, no Hunchentoot, no Woo anywhere on
;;;; the path -- see docs/adr/0015-ring-calling-convention-without-clack.md.
;;;;
;;;; PERSISTENT CONNECTIONS, pipelining and 100-continue all land here (commit 4); see the
;;;; commentary above %MAX-REQUESTS-PER-CONNECTION for the two limits persistence made
;;;; necessary. A chunked REQUEST body is decoded a step at a time -- see the section on
;;;; chunked request bodies (#374) -- and a chunked RESPONSE is how a streamed body is
;;;; written -- see the streaming section below.
;;;;
;;;; WHERE THE HANDLER RUNS -- the decision, made once, in the open. It runs ON THE LOOP
;;;; THREAD, behind *DISPATCH*. That is right for the desktop-first target (ADR-0002 §4) and
;;;; wrong for a busy server, and the difference is not subtle:
;;;;
;;;;   ONE SLOW HANDLER STALLS EVERY CONNECTION. There is one loop thread. A handler that
;;;;   blocks for a second blocks every other request for that second.
;;;;
;;;;   ANYTHING THAT RE-ENTERS THE LOOP FROM INSIDE A HANDLER DEADLOCKS. An outbound
;;;;   aion/uv HTTP call from a handler is the natural thing an app will eventually try,
;;;;   and it is the thing that will hang. Use a plain blocking client, or wait for M2.
;;;;
;;;; *DISPATCH* exists from this commit rather than being retrofitted in M2, because a
;;;; dispatch point added later is a rewrite of the request path and added now is a funcall.
;;;;
;;;; THE ERROR BOUNDARY IS NOT THE CALLBACK GUARD, and getting this backwards is the failure
;;;; that would be hardest to see. UV:WITH-CALLBACK-GUARD absorbs a condition and returns nil
;;;; -- correct for a binding, whose job is to never let a Lisp condition unwind into C. At a
;;;; REQUEST boundary it is exactly wrong: the guard swallows the error, no response is ever
;;;; written, and the client waits until it times out. A hung request is worse than a crash
;;;; because nothing anywhere says it happened. So this file installs its own HANDLER-CASE
;;;; INSIDE the callback and ABOVE the guard, turning any condition into a 500 with a correct
;;;; Content-Length. The guard stays the backstop it was designed to be.

(cl:defpackage #:hyperion/server-uv
  (:use #:cl)
  (:local-nicknames (#:h1  #:hyperion/http1)
                    (#:boundary #:aion/boundary)
                    (#:uv  #:aion/uv)
                    (#:pool #:aion/pool)
                    (#:net #:aion/uv/net)
                    (#:bt  #:bordeaux-threads)
                    (#:log #:aion/log))
  (:documentation
   "A native HTTP/1.1 server on aion/uv: no Clack, no Hunchentoot, no Woo (pre-publication issue 117, ADR-0015).

    START an app -- an ordinary Ring handler, (lambda (env) -> (status headers body)) --
    and STOP the server it returns. The env is the same nine keys every other hyperion
    backend supplies, so a handler cannot tell which server it is running under; that is
    the whole point of keeping the calling convention while dropping the library.

    A STREAMED BODY is a FUNCTION in body position -- (status headers (lambda (writer) ...))
    -- answered with chunked transfer-encoding, or, for an HTTP/1.0 request, with no
    framing and the connection closed after the body (#1244). The response stays a
    three-list, so no middleware and no interceptor learns that streaming exists, and
    hyperion/server adapts the same shape onto Clack so an application cannot tell which
    backend it is on.

    The handler runs behind *DISPATCH*: on the loop thread by default, on a worker pool
    with POOL-DISPATCH. A streaming app wants the pool -- the file header says why.")
  (:export #:start #:stop #:begin-drain #:draining-p #:pool-dispatch #:*busy-response*
           #:stream-write-failed #:stream-write-failed-reason
           #:*stream-write-timeout-seconds*
           #:*file-chunk-bytes* #:*file-write-observer*
           #:server #:server-p #:server-host #:server-port #:server-tls
           #:transport #:transport-write #:transport-receive #:transport-saturated-p
           #:transport-shutdown-write #:transport-free #:transport-attach #:transport-env
           #:tls-transport-maker #:tls-release #:tls-unclaim
           #:server-loops #:server-loop-connections #:*default-loops* #:*default-scheme*
           #:*dispatch* #:*max-body-octets* #:*max-head-octets* #:*max-chunk-overhead-octets*
           #:*max-buffered-octets* #:server-buffered-octets
           #:*max-requests-per-connection* #:*keep-alive-timeout-ms* #:*inline-dispatch*
           ;; a connection taken over after a 101 (#376)
           #:upgrade #:upgrade-p #:make-upgrade
           #:upgraded #:upgraded-p #:upgraded-write #:upgraded-wait-writable #:upgraded-close
           #:upgraded-after #:upgraded-open-p #:upgraded-on-data #:upgraded-on-close
           #:upgraded-on-drain
           #:upgraded-data
           #:upgraded-closed #:upgraded-closed-reason
           #:*upgraded-read-high-water-octets* #:*upgraded-write-high-water-octets*))

(in-package #:hyperion/server-uv)

;;; --- the body, as a stream, without a temp file ----------------------------
;;;
;;; Hyperion's env contract says :RAW-BODY is a STREAM -- http:parse-multipart and
;;; http:body-octets both READ-SEQUENCE from it. The existing tests fake one with a temp
;;; file, which is fine for a test and unacceptable per request. A Gray stream over the
;;; octets we already hold costs nothing and adds no dependency.

(defclass octet-input-stream (sb-gray:fundamental-binary-input-stream)
  ((octets :initarg :octets :reader %stream-octets)
   (index  :initform 0 :accessor %stream-index))
  (:documentation "A read-once binary input stream over an octet vector we already have."))

(defmethod cl:stream-element-type ((s octet-input-stream))
  ;; CL:, not SB-GRAY:. SB-GRAY inherits this name from COMMON-LISP rather than exporting
  ;; its own, so `sb-gray:stream-element-type' is a READ error -- and a read error, unlike
  ;; the rest of this file, fails before anything is compiled.
  '(unsigned-byte 8))

(defmethod sb-gray:stream-read-byte ((s octet-input-stream))
  (let ((v (%stream-octets s)) (i (%stream-index s)))
    (if (>= i (length v))
        :eof
        (progn (setf (%stream-index s) (1+ i)) (aref v i)))))

(defmethod sb-gray:stream-read-sequence ((s octet-input-stream) seq &optional (start 0) end)
  ;; Defined as well as READ-BYTE: without it SBCL falls back to one generic call per octet,
  ;; and the body readers in hyperion/http are all READ-SEQUENCE.
  ;;
  ;; &OPTIONAL START END, which is SBCL's lambda list for this generic -- not the (start end
  ;; &key) some Gray implementations use. A mismatch is not a warning: DEFMETHOD signals at
  ;; LOAD time with "takes 2 required arguments", so it cannot reach a running server.
  (let* ((v (%stream-octets s))
         (i (%stream-index s))
         (n (min (- (or end (length seq)) start) (- (length v) i))))
    (replace seq v :start1 start :start2 i :end2 (+ i n))
    (setf (%stream-index s) (+ i n))
    (+ start n)))

(defun %body-stream (octets)
  (make-instance 'octet-input-stream :octets octets))

;;; --- the seam --------------------------------------------------------------

(defun %call-handler (app env)
  "APP's response to ENV, or the condition it signalled. SBCL's report that the control stack is
exhausted is a STORAGE-CONDITION and not an ERROR, and an input nested deeply enough causes one in any
recursive reader, so it is caught too. Uncaught it ends the process, not the request."
  (handler-case (funcall app env)
    ((or error storage-condition) (e) e)))

(defvar *inline-dispatch*
  (lambda (app env k)
    (funcall k (%call-handler app env)))
  "The default *DISPATCH*: run the handler inline, on the loop thread.

A NAMED value rather than an anonymous initform, so \"is the installed dispatcher the
inline one?\" is a question that can be asked. %STREAM-RESPONSE asks it, because an SSE
stream under this dispatcher is not a trade-off, it is a dead server -- see there.")

(defvar *dispatch* *inline-dispatch*
  "How a request reaches the handler: (funcall *dispatch* app env K).

CONTINUATION-PASSING, not a call that returns a response, and that is the whole of M2's
concurrency change. A dispatcher runs the handler however it likes and calls K exactly once
with either the response triple or the CONDITION the handler signalled. The default still
runs it inline on the loop thread, so this shape costs a closure and changes no behaviour
until something is threaded through it.

K MAY BE CALLED FROM ANY THREAD. It routes itself onto the loop thread, because
everything it reaches -- the write, the buffer, the timer -- is loop-owned and touching a
uv handle from a foreign thread does not signal, it corrupts. Requiring each dispatcher to
remember UV:SUBMIT would be a rule violated silently; this is a guarantee instead.

K IS CALLED EXACTLY ONCE. Twice would write two responses onto one request, which is
response smuggling with the server supplying both halves. %COMPLETE refuses the second
rather than trusting the dispatcher, because a dispatcher that both signals and calls back
is an easy thing to write by accident.")

(defparameter *busy-response*
  (list 503 (list :content-type "text/plain; charset=utf-8" :retry-after "1")
        (list "Server busy"))
  "What a POOL-DISPATCH answers when the pool refuses the work.

503 with Retry-After, because it is TRUE and it is ACTIONABLE: the server is over capacity
right now and the client may come back. The alternative -- queueing without bound until
something falls over -- turns a condition the operator could act on into latency nobody can
attribute, which is the failure ADR-0016 rejected for streams and aion/pool refuses here.")

(defclass pool-dispatcher ()
  ((pool :initarg :pool :reader %dispatcher-pool)
   (streams :initform (list 0) :reader %dispatcher-streams
            :documentation "In its CAR, how many of POOL's workers open SSE streams hold now.")
   (lock :initform (sb-thread:make-mutex :name "pool-dispatcher") :reader %dispatcher-lock
         :documentation "Held while a request is checked and queued, and while a stream claims
a worker. See %CLAIM-STREAM-WORKER for why the two must not interleave."))
  (:metaclass sb-mop:funcallable-standard-class)
  (:documentation "What POOL-DISPATCH returns: a *DISPATCH* function that also counts the
workers its SSE streams hold (#1447)."))

(defun %stream-workers-held (dispatcher)
  (car (%dispatcher-streams dispatcher)))

(defun %claim-stream-worker (dispatcher)
  "Count one more worker as held by an SSE stream and return T, or return NIL when streams
already hold every worker. Called on the loop thread before the stream's head is written.

UNDER THE DISPATCHER'S LOCK, the same lock a request holds while it is checked and queued.
With several loops, a request on one loop could otherwise pass the check, a stream on another
loop could then take the last worker and queue its body, and the request would be queued
behind that body, waiting for a stream to end: the wait this check exists to prevent. With
the lock, a request is either queued before the claim, and so ahead of the stream's body,
which is queued after it, or checked after the claim, and refused. The lock is held for a
counter test and one TRY-SUBMIT, which does not wait, so a loop thread never waits on it for
long."
  (let ((cell (%dispatcher-streams dispatcher))
        (limit (pool:pool-workers (%dispatcher-pool dispatcher))))
    (when (sb-thread:with-mutex ((%dispatcher-lock dispatcher))
            (when (< (car cell) limit)
              (sb-ext:atomic-incf (car cell))
              t))
      (when (= (car cell) limit)
        (log:warn "server-uv: SSE streams hold every worker; other requests get 503"
                  :workers limit))
      t)))

(defun %release-stream-worker (dispatcher)
  (sb-ext:atomic-decf (car (%dispatcher-streams dispatcher))))

(defun pool-dispatch (pool)
  "A *DISPATCH* that runs handlers on POOL instead of on the loop thread.

  (setf srv:*dispatch* (srv:pool-dispatch (pool:make-pool :size 8)))

THIS IS THE POINT OF M2's FIRST HALF. With the inline default, one slow handler blocks
every connection the loop owns, because there is one loop thread; with this, it occupies
one worker. The continuation routes itself back onto the loop thread, so nothing here
has to remember UV:SUBMIT.

A REFUSAL IS ANSWERED, NOT DROPPED. TRY-SUBMIT returning NIL means the pool is at capacity;
the request gets *BUSY-RESPONSE* immediately. Waiting for a slot would block the loop
thread, which is the exact defect the pool exists to remove -- reintroduced by the
mechanism meant to remove it.

AN OPEN SSE STREAM HOLDS A WORKER FOR AS LONG AS IT IS OPEN (#1447), because its body never
returns. So POOL can hold at most as many open text/event-stream responses as it has
workers. When streams hold every worker, a request would wait in the queue until a stream
ends, which can be hours; instead it gets *BUSY-RESPONSE* at once, and a new SSE stream gets
503 before its head is written. A stream gives its worker back when its body returns, which
for an endless body is the first write after the client has gone. A deployment that needs
more open streams needs more workers (START's :WORKERS)."
  (let ((dispatcher (make-instance 'pool-dispatcher :pool pool)))
    (sb-mop:set-funcallable-instance-function
     dispatcher
     (lambda (app env k)
       ;; Checked and queued under the lock a stream takes to claim a worker; see
       ;; %CLAIM-STREAM-WORKER. K is called after the lock is released.
       (unless (sb-thread:with-mutex ((%dispatcher-lock dispatcher))
                 (and (< (%stream-workers-held dispatcher) (pool:pool-workers pool))
                      (%try-submit pool app env k)))
         (funcall k *busy-response*))))
    dispatcher))

(defun %job-dispatcher (dispatcher)
  "DISPATCHER without the stream check, for work that belongs to a connection already being
served: a streamed body, whose head is written, and an upgraded connection's events. Under a
POOL-DISPATCH that work goes to the pool as before #1447, queued when every worker is busy;
the 503 is for new requests only."
  (if (typep dispatcher 'pool-dispatcher)
      (let ((pool (%dispatcher-pool dispatcher)))
        (lambda (app env k) (%pool-submit pool app env k)))
      dispatcher))

(defun %try-submit (pool app env k)
  "Queue a job on POOL that runs APP on ENV and gives K the result. NIL when POOL refuses it."
  (pool:try-submit pool
                   (lambda ()
                     (funcall k (%call-handler app env)))))

(defun %pool-submit (pool app env k)
  "Run APP on ENV on a worker of POOL and give K the result, or give K *BUSY-RESPONSE* at
once when POOL refuses the job."
  (unless (%try-submit pool app env k)
    (funcall k *busy-response*)))

(defvar *max-body-octets* (* 10 1024 1024)
  "Largest request body accepted, before 413. Policy, therefore here and not in the parser,
which reports the declared length and takes no view on how big is too big. A chunked body is
held to it too, counted as the decoded octets (#374).")

(defvar *max-head-octets* (coalton:coalton h1:max-head-octets)
  "Largest request head accepted, terminator included, before 431 (#375). It starts as the
parser's own default, H1:MAX-HEAD-OCTETS (65,536), read in Coalton's environment because a
Coalton value DEFINE is not a CL variable; writing the number here as well would let the two
drift. A larger value lets a peer hold that much memory per connection before a request is
complete, which is what the limit is for. It also bounds a chunked body's trailer section.")

(defvar *max-chunk-overhead-octets* (* 1024 1024)
  "Most octets a chunked body may spend on framing -- chunk-size lines, the CRLF after each
chunk, and trailers -- before 413 (#374). Without it, a peer sending one octet per chunk holds
about six octets of buffer for each octet of body the cap counts.")

(defvar *max-buffered-octets* nil
  "Most octets of requests one server holds at once, over all its connections, or NIL for an eighth
of the heap (SB-EXT:DYNAMIC-SPACE-SIZE). It counts what has been read and not yet handled, and the
body of each request a handler is working on. *MAX-BODY-OCTETS* bounds one body; without this, enough
clients sending bodies at once, or sending most of one and stopping, filled the heap and ended the
process.

Any other connection whose next octets would pass the limit is answered 503 and closed,
which frees what it held, and the others go on. If a response is already owed on it, it is closed without another answer.
A connection that holds no more than *MAX-HEAD-OCTETS* may pass the limit by up to an eighth of it, so
small requests, a health check among them, are still answered while large bodies fill the limit. While an
answer is owed on a connection, reading from it stops once *MAX-HEAD-OCTETS* of later requests are here.
The limit is never less than what one request of the largest allowed size needs, whatever this is set
to. The heap in use is larger than the count, because buffers are copied as they grow and the old ones
wait for the garbage collector: 51 clients that each sent 49 MB of a body and stopped, against a 4 GB
heap and so a limit of 512 MiB, took the heap to about 2 GB.")

(defun %buffered-limit ()
  (max (or *max-buffered-octets* (floor (sb-ext:dynamic-space-size) 8))
       ;; A chunked body is held as it arrived and decoded at the same time.
       (+ (* 2 *max-body-octets*) *max-chunk-overhead-octets* *max-head-octets* 65536)))

(defstruct (held (:constructor make-held ()) (:copier nil))
  "How many octets of requests a server holds (*MAX-BUFFERED-OCTETS*). Shared by every connection of
one server, on every loop, so it is changed only with ATOMIC-INCF."
  (octets 0 :type sb-ext:word))

;;; --- env synthesis ---------------------------------------------------------
;;;
;;; The keys ADR-0015 enumerates, plus :SERVER-PROTOCOL and :REMOTE-PORT, which a Clack app
;;; reads through hyperion/clack-handler-uv (#373, ADR-0020). This is now a contract we own:
;;; previously Clack defined it and drift was impossible, and a missing key is our bug.

(defun %headers-table (flat)
  "The parser's flat name/value list as the hash table the env promises: lowercased string
keys, EQUAL test, because every reader in hyperion does (gethash (string-downcase name) h)."
  (let ((h (make-hash-table :test #'equal)))
    (loop for (name value) on flat by #'cddr
          do (setf (gethash name h)
                   ;; Repeated field: comma-join, which is what RFC 9110 says a recipient may
                   ;; do and what every reader here expects to see.
                   (let ((prior (gethash name h)))
                     (if prior (concatenate 'string prior ", " value) value))))
    h))

(defun %split-target (target)
  "TARGET into (values path query). The query string excludes the `?', and is NIL when there
is no `?' at all -- distinct from an empty query, which `/x?' really does have."
  (let ((q (position #\? target)))
    (if q
        (values (subseq target 0 q) (subseq target (1+ q)))
        (values target nil))))

(defun %env (head body-octets peer &optional peer-port)
  "The Ring/Lack env for a parsed HEAD and its BODY-OCTETS, from PEER at PEER-PORT."
  (multiple-value-bind (path query) (%split-target (h1:head-target head))
    (let ((headers (%headers-table (h1:head-headers-flat head))))
      (list :request-method (intern (string-upcase (h1:head-method head)) :keyword)
            :path-info path
            :query-string query
            :headers headers
            :content-length (if (h1:head-has-body? head) (h1:head-body-length head) nil)
            :content-type (gethash "content-type" headers)
            :raw-body (and body-octets (%body-stream body-octets))
            :remote-addr peer
            :remote-port peer-port
            ;; :HTTP/1.1 or :HTTP/1.0, the keyword Clack's env uses (#373).
            :server-protocol (intern (h1:head-version head) :keyword)))))

;;; --- writing ---------------------------------------------------------------

(defun %latin1 (string)
  "STRING as octets, one character to one octet.

NOT net:write-bytes' own string path, which encodes UTF-8: a header value above U+007F would
silently become two octets and the Content-Length we just computed would be wrong. The head
is ISO-8859-1 by definition (RFC 9112), so this is the encoding that round-trips it."
  (sb-ext:string-to-octets string :external-format :latin-1))

;;; --- the transport (#125) ----------------------------------------------------
;;;
;;; Every byte server-uv sends or receives goes through the connection's TRANSPORT: %SEND,
;;; %SATURATED-P and %SHUTDOWN-WRITE below, TRANSPORT-RECEIVE in the read callback, and
;;; TRANSPORT-FREE in %FINISH. The plaintext transport passes bytes to aion/uv/net unchanged,
;;; and is what every connection uses unless START was given another. TLS is the other one:
;;; it encrypts in TRANSPORT-WRITE, decrypts in TRANSPORT-RECEIVE, sends close_notify before
;;; the half-close and frees its mbedTLS state in TRANSPORT-FREE, and nothing else in this
;;; file needs to know. A connection's transport is kept in NET:CONNECTION-DATA, because most
;;; of the writers below are given only the connection.

(defclass transport () ()
  (:documentation "How a connection's bytes reach the socket. See the section header."))

(defclass plaintext-transport (transport) ()
  (:documentation "Bytes go to the socket as they are: HTTP without TLS."))

(defparameter +plaintext+ (make-instance 'plaintext-transport)
  "The one plaintext transport. It holds no state, so every connection can share it.")

(defgeneric transport-write (transport conn octets &key on-complete on-error)
  (:documentation "Queue OCTETS, or a list of octet vectors written as one, on CONN.
ON-COMPLETE and ON-ERROR are NET:WRITE-BYTES' callbacks, and run on the loop thread."))

(defgeneric transport-receive (transport conn octets)
  (:documentation "OCTETS arrived on CONN. Returns the octets to serve, or NIL when there are
none yet, as when a TLS record is still incomplete. An empty vector says that CONN is now ready
for a request and none has arrived, as when a TLS handshake has just finished: the server then
starts its idle clock, which NIL does not do."))

(defgeneric transport-saturated-p (transport conn)
  (:documentation "Whether CONN has queued more than it should, so its producer must wait."))

(defgeneric transport-shutdown-write (transport conn &key on-complete on-error)
  (:documentation "End CONN's sending side once what is queued has gone out."))

(defgeneric transport-free (transport conn)
  (:documentation "Release whatever TRANSPORT holds for CONN. Called once, from %FINISH,
before the handle is closed."))

(defgeneric transport-attach (transport conn &key finish peer-ended)
  (:documentation "Called once when CONN is accepted, on its loop thread, before anything is
read. FINISH, a function of no arguments, ends the connection at once, as an error does;
PEER-ENDED, also of no arguments, ends it as the peer's end-of-stream does. A TLS transport
calls FINISH for a handshake that fails or takes too long, and PEER-ENDED for close_notify.")
  (:method ((transport transport) conn &key finish peer-ended)
    (declare (ignore conn finish peer-ended))
    nil))

(defgeneric transport-env (transport conn)
  (:documentation "Keys and values TRANSPORT adds to the env of each request read on CONN, as a
plist, or NIL. Called on CONN's loop thread when a request's env is made. The TLS transport adds
:URL-SCHEME \"https\" and the client's certificate, when the server asked for one.")
  (:method ((transport transport) conn)
    (declare (ignore conn))
    nil))

(defgeneric tls-transport-maker (tls)
  (:documentation "For START's :TLS: a function of an accepted connection that returns its
TRANSPORT. The methods are in the system hyperion/server-uv/tls, which this file does not load,
so that a server without TLS loads no TLS library.")
  (:method (tls)
    (error "hyperion/server-uv: :TLS ~S needs the system hyperion/server-uv/tls loaded, which provides MAKE-CERTIFICATE-SET" tls)))

(defgeneric tls-release (tls)
  (:documentation "Free what START's :TLS holds, once STOP has ended every connection.")
  (:method (tls) (declare (ignore tls)) nil))

(defgeneric tls-unclaim (tls)
  (:documentation "START signalled after TLS-TRANSPORT-MAKER took TLS, so the caller owns it
again: undo what TLS-TRANSPORT-MAKER did to claim it, without freeing it.")
  (:method (tls) (declare (ignore tls)) nil))

(defmethod transport-write ((transport plaintext-transport) conn octets &key on-complete on-error)
  (net:write-bytes conn octets :on-complete on-complete :on-error on-error))

(defmethod transport-receive ((transport plaintext-transport) conn octets)
  (declare (ignore conn))
  octets)

(defmethod transport-saturated-p ((transport plaintext-transport) conn)
  (net:saturated-p conn))

(defmethod transport-shutdown-write ((transport plaintext-transport) conn &key on-complete on-error)
  (net:shutdown-write conn :on-complete on-complete :on-error on-error))

(defmethod transport-free ((transport plaintext-transport) conn)
  (declare (ignore conn))
  nil)

(defun %transport (conn)
  "CONN's transport: the one START gave it, or +PLAINTEXT+."
  (or (net:connection-data conn) +plaintext+))

(defun %send (conn octets &key on-complete on-error)
  "Write OCTETS on CONN through its transport. Every write in this file is a call to this."
  (transport-write (%transport conn) conn octets :on-complete on-complete :on-error on-error))

(defun %saturated-p (conn)
  (transport-saturated-p (%transport conn) conn))

(defun %shutdown-write (conn &key on-complete on-error)
  (transport-shutdown-write (%transport conn) conn :on-complete on-complete :on-error on-error))

(defvar *%transport-maker* nil
  "NIL, or a function of an accepted connection that returns its TRANSPORT. START reads it
once, on the thread that calls START, so a test can bind it around START (#125). The :TLS
option will be the first caller that sets one.")

(defun %body-octets (body)
  "A Ring response body as octets. A string is UTF-8 (what a handler means by a string); an
octet vector passes through; NIL is empty; a PATHNAME is read from disk.

A PATHNAME IS THE CLACK CONTRACT FOR A STATIC FILE (pre-publication issue 273). HYPERION/STATIC returns one for
every file it serves and deliberately does NOT set Content-Length, because Woo and
Hunchentoot sendfile it and set the length themselves. Without a clause here every static
file was a type error and a 500 on :uv -- and it stayed invisible because HYPERION/ASSETS
returns an octet vector, so the embedded-asset path worked and nothing pointed at this.
It is an ADR-0017 precondition: static files are what an app hits first.

A BARE PATHNAME NO LONGER REACHES HERE (pre-publication issue 313). %COMPLETE routes it to
%WRITE-FILE-RESPONSE, which declares Content-Length from the file and writes the body in
bounded pieces -- because this clause holds the whole file in memory once, and
%WRITE-RESPONSE then concatenates head and body, so a file of size N transiently costs about
2N. Fine for the stylesheets and images hyperion/static serves; not fine for a large
download.

What still arrives here is a pathname INSIDE A LIST -- a list body is a sequence of pieces
to concatenate under one length, so there is nothing to stream -- and any caller that
reduces a body to octets itself. Both want the whole thing, so the read stays.

ONLY THE BYTES ACTUALLY READ are returned. FILE-LENGTH is the size when the file was
opened, and a file being rewritten underneath us would otherwise pad the response with
whatever the buffer happened to hold -- the same defect this tree just fixed in
HYPERION/HTTP\'s BODY-STRING, where a short read decoded a tail of NULs and a truncated
body was indistinguishable from an absent one.

A FUNCTION never reaches here any more: %COMPLETE routes a function body to %STREAM-RESPONSE
before calling this. One nested INSIDE a list still signals, because a list body is a
sequence of pieces to concatenate and there is no meaningful length for a piece that has not
been produced yet -- the streaming shape is a function AS the body, not among them."
  (etypecase body
    (null (make-array 0 :element-type '(unsigned-byte 8)))
    (string (sb-ext:string-to-octets body :external-format :utf-8))
    ((vector (unsigned-byte 8)) body)
    (pathname
     (with-open-file (in body :element-type '(unsigned-byte 8) :if-does-not-exist nil)
       (unless in
         (error "hyperion/server-uv: the response body names a file that is not readable: ~A"
                body))
       (let* ((size (file-length in))
              (buf (make-array size :element-type '(unsigned-byte 8)))
              (got (read-sequence buf in)))
         (if (= got size) buf (subseq buf 0 got)))))
    (cons (apply #'concatenate '(vector (unsigned-byte 8))
                 (mapcar #'%body-octets body)))
    (function
     (error "hyperion/server-uv: a function inside a list body is not a stream. A streamed body is the function ITSELF: (status headers (lambda (writer) ...)). See pre-publication issue 117."))))

(defun %body-pieces (body)
  "A Ring response body as a list of octet vectors, for NET:WRITE-BYTES to write as one write.
A list body gives one piece per element, without %BODY-OCTETS' join into a new vector, which
the profile on #430 measured at 5% of the loop thread on a one-element list. Anything else is
%BODY-OCTETS' single vector."
  (if (consp body)
      (loop for piece in body nconc (%body-pieces piece))
      (list (%body-octets body))))

(defun %empty-body-p (body)
  "Whether BODY would write no octets: NIL, an empty string or vector, or a list of those. A
pathname or a function is never empty here, because it is not read to find out."
  (typecase body
    (null t)
    (string (zerop (length body)))
    ((vector (unsigned-byte 8)) (zerop (length body)))
    (cons (every #'%empty-body-p body))
    (t nil)))

(defun %ring-headers-flat (headers)
  "A Ring header plist -- (:content-type \"text/html\") -- as the flat name/value list of
STRINGS h1:ENCODE-HEAD-FLAT takes.

Two conversions, both load-bearing. A KEYWORD becomes its capitalised name, so
:CONTENT-TYPE is `Content-Type' and :X-REQUEST-ID is `X-Request-Id' -- the casing every
other backend puts on the wire, and a name the encoder's TOKEN? check accepts. And every
value is PRINC-TO-STRING'd, because a handler writing (:retry-after 30) means the header
rather than a type error.

THAT SECOND CONVERSION IS NOT COSMETIC, and this was measured rather than assumed. Passing
the Ring plist through unconverted -- keywords where the encoder expects Coalton Strings --
does not signal. With specializations enabled, H1:ENCODE-HEAD reaches COALTON/STRING:REF,
which compiles to an unchecked vector reference, and SBCL dies with a MEMORY FAULT and
`The integrity of this image is possibly compromised'. A crash inside a libuv callback, on
the loop thread, from a header a handler set. So the CL side owes the Coalton side its
promised representation; the boundary does not check, and the failure is not a type error.

Content-Length, Transfer-Encoding and Connection need no special case here: the encoder
drops them from HEADERS and writes them from the arguments, so the framing on the wire
cannot disagree with the bytes that follow."
  (loop for (name value) on headers by #'cddr
        collect (if (stringp name) name (%header-name name))
        collect (if (stringp value) value (princ-to-string value))))

(sb-ext:defglobal **header-names** (make-hash-table :test #'eq)
  "Each keyword header name already written, mapped to its string, Capitalized-Like-This.
Never changed once published: a new name makes a new table (see %HEADER-NAME).")

(sb-ext:defglobal **header-names-lock** (sb-thread:make-mutex :name "server-uv header names"))

(defun %header-name (name)
  "NAME, a header-name symbol, as the string written on the wire, computed once per name
(#1238: the profile had STRING-CAPITALIZE at 2% of CPU, run again on every header of every
response). Read without a lock: the table is never written after it is published, and a new
name is added to a copy that replaces it, under a lock only writers take. Header names are a
small fixed set in practice, so the copies stop after the first requests."
  (or (gethash name **header-names**)
      (sb-thread:with-mutex (**header-names-lock**)
        (or (gethash name **header-names**)
            (let ((string (string-capitalize (symbol-name name)))
                  (copy (make-hash-table :test #'eq
                                         :size (1+ (hash-table-count **header-names**)))))
              (maphash (lambda (k v) (setf (gethash k copy) v)) **header-names**)
              (setf (gethash name copy) string
                    **header-names** copy)
              string)))))

(defun %head-strings (headers encoder)
  "HEADERS as the flat list of strings ENCODER takes, checked element by element.

%RING-HEADERS-FLAT already turns every name and value into a string, and that conversion is
what stopped a handler's header from crashing the loop thread (see its docstring). The check
is here because Coalton does not check a list's elements (#110): if the conversion ever lets
a non-string through, the result is a BOUNDARY-TYPE-ERROR naming the element, not a memory
fault."
  (boundary:check-elements (%ring-headers-flat headers) 'string
                           :function encoder :argument 'headers))

(defun %encode-response (status headers body keep-alive)
  "The response as the list of octet vectors NET:WRITE-BYTES writes, head first; or NIL and the
reason, when a header is one we refuse to send. BODY is an octet vector or a list of them (see
%BODY-PIECES). Pure: it may run on a worker thread (see %PREPARE)."
  (let* ((pieces (if (listp body) body (list body)))
         (head (h1:head-parts-flat status (%head-strings headers 'h1:head-parts-flat)
                                   (loop for piece in pieces sum (length piece))
                                   keep-alive)))
    (if (h1:head-parts-ok? head)
        (cons (%latin1-parts (h1:head-parts-list head)) pieces)
        (values nil (h1:head-parts-reason head)))))

(defun %latin1-parts (parts)
  "PARTS, a list of strings, as one octet vector, one character to one octet, as %LATIN1 does for
one string: the head's parts are copied once, into the vector that is written (#1238). A
character above U+00FF has no ISO-8859-1 octet, and signals as SB-EXT:STRING-TO-OCTETS did."
  (let ((out (make-array (loop for part in parts sum (length part))
                         :element-type '(unsigned-byte 8)))
        (i 0))
    (declare (type fixnum i))
    (dolist (part parts out)
      (loop for c across (the string part)
            for code = (char-code c)
            do (when (> code 255)
                 (error "hyperion/server-uv: the character U+~4,'0X in a response header has no ISO-8859-1 octet"
                        code))
               (setf (aref out i) code)
               (incf i)))))

(defun %write-response (conn status headers body keep-alive)
  "Encode the head, refuse it if it is dangerous, and write head and body in one write. BODY
is an octet vector or a list of them (see %BODY-PIECES). Head and body go to NET:WRITE-BYTES
as pieces, not joined into a new vector first (#430)."
  (multiple-value-bind (pieces reason) (%encode-response status headers body keep-alive)
    (cond
      (pieces
       (%send conn pieces)
       keep-alive)
      (t
       ;; The handler produced a header we will not put on the wire. That is a bug in the
       ;; application, reported as a 500 -- never sanitised, never sent. NIL, because
       ;; H1:ENCODE-ERROR says Connection: close and the socket has to agree with it.
       (log:warn "server-uv: response refused" :reason reason)
       (%send conn (%latin1 (h1:encode-error 500)))
       nil))))

(defun %write-head-only (conn status headers length keep-alive)
  "Answer a HEAD request: the head a GET would get, and no body (RFC 9110 9.3.2). LENGTH is
the body's octet count, sent as Content-Length; :CHUNKED for a streamed body, whose head
says Transfer-Encoding: chunked as a GET's would; or :CLOSE-DELIMITED for a streamed body
asked for over HTTP/1.0, whose head has neither and says Connection: close (#1244). Returns
KEEP-ALIVE, NIL for :CLOSE-DELIMITED, or NIL after a refused header has been answered with a
500, as %WRITE-RESPONSE does.

Nothing after the head is written. On a kept-alive connection the client reads the next
octets as the start of the next response, so a body here would have been taken for one."
  (let ((encoded (case length
                   (:chunked
                    (h1:encode-head-chunked-flat
                     status (%head-strings headers 'h1:encode-head-chunked-flat) keep-alive))
                   (:close-delimited
                    (h1:encode-head-close-delimited-flat
                     status (%head-strings headers 'h1:encode-head-close-delimited-flat)))
                   (t
                    (h1:encode-head-flat
                     status (%head-strings headers 'h1:encode-head-flat) length keep-alive)))))
    (cond
      ((h1:encode-ok? encoded)
       (%send conn (%latin1 (h1:encode-text encoded)))
       (and keep-alive (not (eq length :close-delimited))))
      (t
       (log:warn "server-uv: response refused" :reason (h1:encode-reason encoded))
       (%send conn (%latin1 (h1:encode-error 500)))
       nil))))

(defun %file-size (path)
  "PATH's size in octets, signalling as %WRITE-FILE-RESPONSE does when it cannot be read."
  (with-open-file (in path :element-type '(unsigned-byte 8) :if-does-not-exist nil)
    (unless in
      (error "hyperion/server-uv: the response body names a file that is not readable: ~A"
             path))
    (file-length in)))

(defstruct (encoded (:constructor %make-encoded) (:copier nil))
  "A response encoded on the worker that ran its handler (#430): the octet PIECES to write,
the KEEP-ALIVE they were encoded for, and the handler's RESULT, kept in case the loop has to
encode it again."
  pieces keep-alive result)

(defun %prepare (result keep-alive)
  "RESULT encoded into an ENCODED, or RESULT itself when it is not the plain case.

Runs on the worker thread that ran the handler, so the loop thread only writes (#430): the
profile put encoding the head and body at about 17% of the loop's time, with the workers idle
most of theirs. Only the plain case is taken here, a response triple whose body is a string,
an octet vector or a list of them, with nothing to drop and every header one we send. Anything
else is returned as it is and %COMPLETE handles it on the loop exactly as before: a
condition, a function body (a stream), a bare pathname or an open file stream (a file), a
body on a status that carries none, a header we refuse, or any error while encoding. So this can only do the plain
case's work early, never decide something differently."
  (or (ignore-errors
       (when (and (consp result) (= 3 (length result)))
         (destructuring-bind (status headers body) result
           (unless (or (functionp body) (pathnamep body) (typep body 'file-stream)
                       (upgrade-p body)
                       (and (h1:body-forbidden? status) (not (%empty-body-p body))))
             (let ((pieces (%encode-response status headers
                                             (%body-pieces (if (h1:body-forbidden? status)
                                                               nil
                                                               body))
                                             keep-alive)))
               (when pieces
                 (%make-encoded :pieces pieces :keep-alive keep-alive :result result)))))))
      result))

(defun %write-error (conn status)
  (%send conn (%latin1 (h1:encode-error status))))

(defparameter +crlf-octets+
  (make-array 2 :element-type '(unsigned-byte 8) :initial-contents '(13 10))
  "CRLF as octets. The encoder's own CRLF is Coalton-internal and not exported; the chunk
terminator is the shell's to write, since the shell is what concatenates it with the body
octets the Coalton side never sees.")

;;; --- a streamed body -------------------------------------------------------
;;;
;;; A FUNCTION in body position is a stream: (200 headers (lambda (writer) ...)). The
;;; response stays a three-list, so every interceptor and every middleware keeps
;;; destructuring one shape and none of them learns that streaming exists. hyperion/server
;;; adapts the same shape onto Clack for the other backends, so an application never finds
;;; out which server it is running on -- see ADR-0015 and %STREAM-BODY there.
;;;
;;; THE HEAD IS THE LAST MOMENT ANYTHING CAN BE REFUSED. Once a chunked head is on the wire
;;; there is no status left to change: a handler that signals afterwards cannot be given a
;;; 500, because the client already has a 200. What it gets instead is a connection closed
;;; WITHOUT the terminating chunk -- a truncated message, which every HTTP client reports as
;;; an error. That is the only honest answer, and it is why %STREAM-FINISH distinguishes
;;; ending from aborting rather than treating both as "done".
;;;
;;; AN EMPTY CHUNK IS NEVER WRITTEN. h1:ENCODE-CHUNK-HEADER refuses a zero length because a
;;; zero-length chunk IS the terminator, so writing one mid-stream would end the response
;;; while we believed we were still streaming and everything after it would be read as the
;;; next message. The shell does not even ask: a handler writing "" or NIL is an ordinary
;;; accident and is silently a no-op here.
;;;
;;; BACKPRESSURE IS THE WRITER'S, NOT THE CALLER'S. net:WRITE-BYTES returns as soon as the
;;; write is QUEUED, so a handler looping over a fast source and a slow client would grow the
;;; queue without bound -- unbounded memory presenting as a slow browser, which is exactly
;;; the failure ADR-0016 rejected one layer up. When the connection is saturated the writer
;;; WAITS for the outstanding write to settle before returning, so a producer that never
;;; checks anything still cannot outrun its consumer. On the loop thread it cannot wait --
;;; the thread that would drain the queue is the one that would be blocked -- so it signals
;;; instead; see %STREAM-WAIT.

(defvar *stream-write-timeout-seconds* 30
  "How long a saturated writer waits for one write to settle before giving up on the peer.

A bound rather than a policy: without it a client that stops reading forever holds a worker
forever, which is the resource exhaustion the pool exists to prevent, reached through the
one path that does not go through the pool.")

(define-condition stream-write-failed (error)
  ((reason :initarg :reason :reader stream-write-failed-reason))
  (:report (lambda (c s)
             (format s "hyperion/server-uv: the response stream could not be written: ~A"
                     (stream-write-failed-reason c))))
  (:documentation
   "Signalled INSIDE a streaming body when its writer cannot proceed: the peer is gone, the
stream is already finished, or a saturated write did not settle in time.

An error rather than a return value, because the alternative is a writer whose result a
handler must remember to check -- and a rule that is violated silently is the shape of
failure this file spends most of its length avoiding. A handler that does not handle it
simply stops, which aborts the stream, which the client sees as a truncated message."))

(defstruct (stream-out (:constructor %make-stream-out) (:copier nil) (:conc-name so-))
  conn app state loop keep-alive
  ;; :CHUNKED, or :CLOSE for an HTTP/1.0 request (#1244): the octets are written as they
  ;; are, and the body ends when the connection closes.
  (framing :chunked)
  (open t)          ; may more chunks be written?
  (settled nil))    ; a semaphore, while a saturated write is outstanding

(defun %chunk-octets (chunk)
  "A chunk as octets. A string is UTF-8 -- what a handler means by a string -- and an octet
vector passes through. NIL and empty are NIL, which callers read as `write nothing'."
  (let ((octets (etypecase chunk
                  (null nil)
                  (string (sb-ext:string-to-octets chunk :external-format :utf-8))
                  ((vector (unsigned-byte 8)) chunk))))
    (and octets (plusp (length octets)) octets)))

(defun %stream-emit (so octets)
  "Write one chunk: size line, the octets, CRLF. LOOP THREAD ONLY. With :CLOSE framing, an
HTTP/1.0 request's (#1244), the octets alone.

Three writes would be three small segments on the wire, and the terminating one is exactly
the write Nagle holds -- the 44 ms defect ADR-0011 measured. One write per chunk instead, of
three pieces that NET:WRITE-BYTES copies into one buffer (#430)."
  (when (eq (so-framing so) :close)
    (%send (so-conn so) octets
                     :on-complete (lambda (&rest _) (declare (ignore _))
                                    (%stream-settle so))
                     :on-error (lambda (&rest _) (declare (ignore _))
                                 (%stream-settle so)))
    (return-from %stream-emit))
  (let ((header (h1:encode-chunk-header (length octets))))
    (unless (h1:encode-ok? header)
      ;; Unreachable: %CHUNK-OCTETS has already refused the empty chunk, which is the only
      ;; thing ENCODE-CHUNK-HEADER rejects. Checked rather than assumed, because an
      ;; unframed write here desynchronises the connection instead of failing.
      (error 'stream-write-failed :reason (h1:encode-reason header)))
    (%send (so-conn so)
           (list (%latin1 (h1:encode-text header)) octets +crlf-octets+)
           :on-complete (lambda (&rest _) (declare (ignore _))
                          (%stream-settle so))
           :on-error (lambda (&rest _) (declare (ignore _))
                       (%stream-settle so)))))

(defun %stream-settle (so)
  "One outstanding write finished, however it finished. Wakes a waiting producer."
  (let ((sem (so-settled so)))
    (when sem (bt:signal-semaphore sem))))

(defun %stream-wait (so)
  "Block the PRODUCER until the outstanding write settles, when the connection is saturated.

Called only off the loop thread. On the loop thread this cannot be done and must not be
faked: the thread that would drain the queue is the thread that would be waiting, so
waiting there is a deadlock rather than a delay. The loop-thread path lets the write queue
grow instead -- which is the inline dispatcher's documented cost, not a new one."
  (when (%saturated-p (so-conn so))
    (let ((sem (so-settled so)))
      (unless (bt:wait-on-semaphore sem :timeout *stream-write-timeout-seconds*)
        (error 'stream-write-failed
               :reason "the peer stopped reading and a queued write did not settle")))))

(defun %on-loop (loop thunk what)
  "Run THUNK on LOOP\'s thread -- directly when already on it, by submitting otherwise.
Returns T if it ran or was queued, NIL if it was DROPPED because the loop is closing.

DROPPING IS A DECISION HERE, NOT AN ACCIDENT (pre-publication issue 296). SUBMIT signals LOOP-CLOSED once
CLOSE-LOOP has claimed the loop, and the callers below are all finishing work for a
connection that is going away with it: a response completion, or the end of a streamed
body. There is nowhere to deliver them -- the socket dies with the loop -- so dropping is
correct and this is where that sentence lives.

It is a named function rather than a HANDLER-CASE at each site because an unhandled
condition that happens not to fire looks identical to a deliberate drop until the day it
fires. The suite currently passes WITHOUT any call site handling LOOP-CLOSED, which means
no test reaches a teardown-race submit -- the exact case that produced pre-publication issue 291. So the drop is
written down and tested rather than left to be discovered.

NOT EVERY CALLER MAY DROP. %STREAM-WRITE pairs its submit with a semaphore it then waits
on, so a silent drop there would be a stall rather than a no-op; it converts the refusal
into STREAM-WRITE-FAILED instead. See there."
  (if (uv:loop-thread-p loop)
      (progn (funcall thunk) t)
      (handler-case (progn (uv:submit loop thunk) t)
        (uv:loop-closed ()
          (log:debug "server-uv: dropped work for a closing loop" :what what)
          nil))))

(defun %stream-write (so chunk)
  "The WRITER a streaming body is handed. Callable from whatever thread the body runs on."
  (let ((octets (%chunk-octets chunk)))
    (when octets
      (unless (so-open so)
        (error 'stream-write-failed :reason "the response stream is already finished"))
      (when (conn-state-done (so-state so))
        (setf (so-open so) nil)
        (error 'stream-write-failed :reason "the peer closed the connection"))
      (if (uv:loop-thread-p (so-loop so))
          (%stream-emit so octets)
          (progn
            (setf (so-settled so) (bt:make-semaphore))
            ;; NOT %ON-LOOP: this submit is paired with the semaphore wait below, so a
            ;; silent drop would leave the body blocked until the write timeout for a
            ;; settle that can never come. A refusal here means the server is going down
            ;; under an in-flight stream, which the body should be told about in its own
            ;; vocabulary rather than through a libuv condition.
            (handler-case
                (uv:submit (so-loop so)
                       (lambda ()
                         ;; DONE can become true between the check above and here -- the
                         ;; peer may disconnect while this is in the queue -- so it is
                         ;; re-tested on the thread that owns the answer.
                         (if (conn-state-done (so-state so))
                             (%stream-settle so)
                             (handler-case (%stream-emit so octets)
                               (error () (%stream-settle so))))))
              (uv:loop-closed ()
                (setf (so-open so) nil)
                (error 'stream-write-failed :reason "the server is shutting down")))
            (%stream-wait so))))
    (values)))

(defun %stream-finish (so ok)
  "End the stream. LOOP THREAD ONLY.

OK writes the terminating chunk and the connection may be reused. NOT OK closes WITHOUT it,
which is the whole point: a truncated chunked message is an error to every client, and it is
the only way left to say `this response is wrong' once its head is on the wire.

With :CLOSE framing, an HTTP/1.0 request's (#1244), there is no terminating chunk and the
connection is closed either way, because closing is how that body ends. So an HTTP/1.0
client cannot tell a body that failed after its head from a complete one; HTTP/1.0 gives the
server no way to say so. The failure is still logged."
  (when (so-open so)
    (setf (so-open so) nil)
    (setf (conn-state-streaming (so-state so)) nil)
    (let ((conn (so-conn so)) (state (so-state so)))
      (cond
        ((conn-state-done state) nil)
        ((and ok (eq (so-framing so) :close))
         (%close-after conn state))
        (ok
         (%send conn (%latin1 (coalton:coalton h1:last-chunk)))
         (if (so-keep-alive so)
             (%resume conn (so-app so) state)
             (%close-after conn state)))
        (t
         (log:error "server-uv: streaming body failed after the head was written")
         (%close-after conn state))))))

(defun %sse-response-p (headers)
  "Does this response declare itself an SSE stream? A Content-Type of text/event-stream,
parameters and casing allowed for.

The media type is the ONLY reliable announcement an endless stream makes. A handler cannot
tell us its body never returns, and we cannot find out by asking -- but SSE says so in a
header, by definition, because that is what makes a browser hold the connection open."
  (loop for (name value) on headers by #'cddr
        for n = (if (stringp name) name (symbol-name name))
        when (string-equal "content-type" n)
          return (let ((v (princ-to-string value)))
                   (and (>= (length v) 17)
                        (string-equal "text/event-stream" v :end2 17)))))

(defun %stream-response (conn app state status headers body keep-alive)
  "Answer with a chunked response whose body is produced by BODY, a function of one
argument -- the writer.

AN HTTP/1.0 REQUEST GETS NO CHUNKED FRAMING (#1244). HTTP/1.0 has no chunked transfer
coding, so its client would read the chunk-size lines as part of the body. Its head has no
Transfer-Encoding and no Content-Length, the octets are written as they are, and the
connection closes after the last of them, whatever the request said about keep-alive.

The head is encoded and refused HERE, before anything is written, because it is the last
moment a refusal can still become a 500. After it, the only report available is a truncated
message."
  (let* ((http-1-0 (conn-state-http-1-0 state))
         (keep-alive (and keep-alive (not http-1-0)))
         (dispatcher (%dispatcher state))
         ;; Whether this stream counts against the workers it holds (#1447): an SSE stream
         ;; under a POOL-DISPATCH. A finite streamed body ends on its own and is not counted.
         (counted (and (typep dispatcher 'pool-dispatcher) (%sse-response-p headers)))
         (encoded (if http-1-0
                      (h1:encode-head-close-delimited-flat
                       status (%head-strings headers 'h1:encode-head-close-delimited-flat))
                      (h1:encode-head-chunked-flat
                       status (%head-strings headers 'h1:encode-head-chunked-flat)
                       keep-alive))))
    (cond
      ;; AN SSE STREAM ON THE LOOP THREAD IS NOT A TRADE-OFF, IT IS A DEAD SERVER, and it
      ;; is the one streaming case that is never correct rather than merely costly. A
      ;; finite body on the loop thread stalls other connections for as long as it runs,
      ;; which is the documented M1 cost and is the author's call to make; an SSE body
      ;; never returns, so the loop stops accepting connections FOREVER -- and the symptom,
      ;; "the whole server went unresponsive", points nowhere near the handler that did it.
      ;;
      ;; Refused rather than documented, which is the same move as h1:ENCODE-CHUNK-HEADER
      ;; refusing a zero length: the always-wrong case is made unrepresentable and the
      ;; sometimes-fine one is left alone. Narrow on purpose -- only text/event-stream, and
      ;; only under the inline dispatcher. The condition names the fix, because an operator
      ;; meeting this needs POOL-DISPATCH and not a diagnosis.
      ((and (%sse-response-p headers) (eq (%dispatcher state) *inline-dispatch*))
       (log:error "server-uv: refused an SSE stream on the loop thread"
                  :fix "set *DISPATCH* to (POOL-DISPATCH (POOL:MAKE-POOL ...))")
       (%send conn (%latin1 (h1:encode-error 500)))
       nil)
      ((not (h1:encode-ok? encoded))
       (log:warn "server-uv: streaming response refused" :reason (h1:encode-reason encoded))
       (%send conn (%latin1 (h1:encode-error 500)))
       nil)
      ;; AN SSE STREAM HOLDS A WORKER UNTIL IT ENDS (#1447). When streams already hold every
      ;; worker, the body would wait in the pool's queue behind them, under a 200 head, with
      ;; nothing ever written. Refused before the head instead, while it can still be a 503:
      ;; *BUSY-RESPONSE*, with its Retry-After, as the dispatcher's own refusal sends, and the
      ;; connection closed.
      ((and counted (not (%claim-stream-worker dispatcher)))
       (destructuring-bind (busy-status busy-headers busy-body) *busy-response*
         (%write-response conn busy-status busy-headers (%body-pieces busy-body) nil))
       nil)
      (t
       ;; A claimed worker is given back by the body's continuation below. When the head
       ;; write signals, that continuation is never reached, so the claim is released here.
       (let ((written nil))
         (unwind-protect
              (progn (%send conn (%latin1 (h1:encode-text encoded)))
                     (setf written t))
           (when (and counted (not written))
             (%release-stream-worker dispatcher))))
       (let* ((loop* (net:connection-loop conn))
              (so (%make-stream-out :conn conn :app app :state state :loop loop*
                                    :keep-alive keep-alive
                                    :framing (if http-1-0 :close :chunked)))
              (writer (lambda (chunk) (%stream-write so chunk))))
         ;; THE BODY IS APPLICATION CODE, so it goes through *DISPATCH* like the handler
         ;; did rather than running here on the loop thread. With a pool it occupies one
         ;; worker for the life of the stream; with the inline default it occupies the LOOP
         ;; THREAD for the life of the stream, which is fine for a short finite body and
         ;; fatal for an SSE stream that never ends. That is the M1 trade the file header
         ;; already names, at its sharpest -- a streaming app wants POOL-DISPATCH.
         (funcall (%job-dispatcher dispatcher)
                  (lambda (ignored)
                    (declare (ignore ignored))
                    (funcall body writer))
                  nil
                  (lambda (result)
                    (when counted
                      (%release-stream-worker dispatcher))
                    (let ((ok (not (typep result 'condition))))
                      (unless ok
                        (log:error "server-uv: streaming body signalled"
                                   :condition (log:condition-type result)))
                      (%on-loop loop* (lambda () (%stream-finish so ok))
                                "a streamed response's finish"))))
         ;; :STREAMING, not NIL. The connection is NOT free yet -- the stream owns it until
         ;; %STREAM-FINISH says otherwise -- and NIL would tell %COMPLETE to close it,
         ;; killing the response it had just begun. A third answer rather than a boolean,
         ;; because "keep it" and "close it" are both wrong here.
         :streaming)))))

;;; --- a file body: a known length, written in bounded pieces (pre-publication issue 313) ----------
;;;
;;; THE THIRD RESPONSE PATH, and it exists because neither of the other two is right for a
;;; large static file.
;;;
;;;   %WRITE-RESPONSE reads the whole file (pre-publication issue 273's pathname clause) and then CONCATENATES
;;;   head and body into one buffer, so a file of size N transiently costs about 2N. Right
;;;   for the stylesheets and images hyperion/static serves today; not right the first time
;;;   an app serves a video.
;;;
;;;   %STREAM-RESPONSE is bounded and CHUNKED, which drops Content-Length. A static file is
;;;   the one kind of response whose size is known before a byte is written -- losing it
;;;   costs the client its progress bar and forecloses range requests, and hyperion/static's
;;;   own comment says the backend sets the length precisely because the other backends
;;;   sendfile it.
;;;
;;; So this path is neither: the length from the file, the body copied to the socket in
;;; *FILE-CHUNK-BYTES* pieces, nothing held whole.
;;;
;;; THE PUMP IS DRIVEN BY WRITE COMPLETIONS, not by a producer loop, and that is what makes
;;; it bounded under BOTH dispatchers. A loop would have to wait for the queue to drain, and
;;; on the loop thread it cannot wait -- the thread that would drain the queue is the one
;;; that would be waiting (see %STREAM-WAIT). What the streaming path pays for that with is
;;; an unbounded write queue on the inline dispatcher, which for a file would put the whole
;;; thing in memory again in a different pocket. Here each piece is read only once its
;;; predecessor has left, so at most one piece is ever in flight, on the loop thread or off
;;; it.
;;;
;;; SENDFILE(2) IS THE FURTHER OPTIMISATION and is deliberately not this change: it removes
;;; the copy through user space, while this removes the unbounded memory. Different
;;; properties, and the second should not wait for the first.

(defparameter *file-chunk-bytes* 65536
  "How much of a file response is held in memory at once.

The bound this path exists to provide, so it is a parameter rather than a constant: an
operator serving very large files over fast links may want it larger, and the suite binds it
small to make the chunking observable. 64 KiB is comfortably above a TCP window and small
enough that a hundred concurrent downloads are megabytes rather than gigabytes.")

(defvar *file-write-observer* nil
  "NIL, or a function of one argument -- the octet count of each BODY piece written.

A diagnostic seam, and it is here because otherwise `this response does not hold the file in
memory' is a claim about the code's shape rather than about its behaviour. The largest count
this ever sees is the most the response ever held; on the whole-file path that number is the
file's size, and that is the difference a test can measure. Called on the loop thread, so
whatever it does should be quick.")

(defparameter +no-octets+ (make-array 0 :element-type '(unsigned-byte 8))
  "The empty body. A file of length zero still gets its head written.")

(defstruct (file-out (:constructor %make-file-out) (:copier nil) (:conc-name fo-))
  "One file response in progress: the connection it is being written to, the open stream it
is being read from, and the two numbers whose disagreement matters -- DECLARED, which is on
the wire already, and WRITTEN, which is the only measurement."
  conn app state stream keep-alive
  (declared 0 :type unsigned-byte)
  (written 0 :type unsigned-byte))

(defun %file-chunk (fo)
  "The next piece of the file: up to *FILE-CHUNK-BYTES* octets, never past the declared
length, or NIL when there is nothing left to send.

NEVER PAST THE DECLARED LENGTH, and that is not an optimisation. Content-Length is already
on the wire, so a file that GREW while we were writing it would put octets after the body
the client is counting -- and the client would read them as the beginning of the next
response. A short read is recoverable by closing the connection (see %FILE-FINISH); a long
one is response smuggling with the filesystem supplying the second half."
  (let ((want (min *file-chunk-bytes* (- (fo-declared fo) (fo-written fo)))))
    (when (plusp want)
      (let* ((buf (make-array want :element-type '(unsigned-byte 8)))
             (got (read-sequence buf (fo-stream fo))))
        (cond ((zerop got) nil)
              ((= got want) buf)
              ;; ONLY THE BYTES ACTUALLY READ. The declared length is somebody else's claim
              ;; about the file; READ-SEQUENCE's result is the measurement, and padding the
              ;; difference with whatever the buffer held is how a truncated body becomes
              ;; indistinguishable from a complete one.
              (t (subseq buf 0 got)))))))

(defun %file-emit (fo head-octets)
  "Write one piece and arrange for the next. LOOP THREAD ONLY.

HEAD-OCTETS, on the first call, is coalesced with the first piece into ONE write. Two small
writes would be two segments on the wire and the second is exactly the write Nagle holds --
the 44 ms defect ADR-0011 measured -- so a small file still costs one write, as it did when
the whole body was held in memory."
  (let ((chunk (%file-chunk fo)))
    (if (and (null chunk) (null head-octets))
        (%file-finish fo)
        (let* ((body (or chunk +no-octets+))
               (buffer (if head-octets (list head-octets body) body)))
          (incf (fo-written fo) (length body))
          (when *file-write-observer*
            (funcall *file-write-observer* (length body)))
          (%send (fo-conn fo) buffer
                 :on-complete (lambda (&rest _) (declare (ignore _))
                                (%file-continue fo))
                 :on-error (lambda (&rest _) (declare (ignore _))
                             (%file-finish fo)))))))

(defun %file-continue (fo)
  "One piece has settled; read and write the next. LOOP THREAD ONLY -- a write callback runs
there.

THE HANDLER-CASE IS NOT DECORATION. This runs inside a libuv callback, so a condition
escaping it reaches UV:WITH-CALLBACK-GUARD, which absorbs it -- leaving a half-written
response, an open file and a connection nobody finishes, with nothing anywhere saying so. A
read that fails mid-body ends the response the only way still available once a head is on
the wire: short, and with the connection closed."
  (handler-case
      (if (conn-state-done (fo-state fo))
          (%file-finish fo)
          (%file-emit fo nil))
    (error (e)
      (log:error "server-uv: a file body could not be read"
                 :condition (log:condition-type e))
      (%file-finish fo))))

(defun %file-outcome (fo)
  "What is to be done with the connection now this body is over: :SHORT, :KEEP or :CLOSE.

Its own function because :SHORT is the case a test cannot stage -- it needs a file to shrink
between two reads the server makes microseconds apart -- and a decision that is only
reachable through a filesystem race is a decision nothing checks. The ordering is the claim:
SHORT BEATS KEEP-ALIVE. A truncated message is not made reusable by the client having asked
for reuse."
  (cond ((< (fo-written fo) (fo-declared fo)) :short)
        ((fo-keep-alive fo) :keep)
        (t :close)))

(defun %file-finish (fo)
  "Close the file and settle the connection. LOOP THREAD ONLY, and at most once.

THE SHORT BODY IS THE CASE THIS EXISTS FOR. Content-Length came from FILE-LENGTH -- a claim
about the file at the moment it was opened, and the file belongs to whoever else has it open
too. What was actually sent is WRITTEN. When they disagree, the message we promised is not
the message we sent, so THE CONNECTION CANNOT BE REUSED: a client counting the declared
octets would read the next response's head as this body's tail. Closing is the only report
left, and it is what every client renders as a truncated response -- the same answer
%STREAM-FINISH gives when a chunked body fails after its head."
  (when (fo-stream fo)
    (ignore-errors (close (fo-stream fo)))
    (setf (fo-stream fo) nil)
    (let ((conn (fo-conn fo))
          (state (fo-state fo)))
      ;; The request is finally over -- cleared HERE and not in %COMPLETE, so that
      ;; everything between the head and the last piece is answered to nobody else. A
      ;; pipelined request that arrived meanwhile is in the buffer, and %RESUME below is
      ;; where it gets served.
      (setf (conn-state-in-flight state) nil
            (conn-state-streaming state) nil)
      (if (conn-state-done state)
          nil
          (ecase (%file-outcome fo)
            (:short
             (log:error "server-uv: a file body came up short of its Content-Length"
                        :declared (fo-declared fo) :written (fo-written fo))
             (%close-after conn state))
            (:keep (%resume conn (fo-app fo) state))
            (:close (%close-after conn state)))))))

(defun %write-file-response (conn app state status headers path keep-alive)
  "Answer with the contents of PATH: Content-Length from the file, body in bounded pieces.

PATH is a pathname, which is opened here, or an open octet input FILE-STREAM, which is
closed like one opened here. Content-Length is the stream's FILE-LENGTH, the whole file, so a
stream must be at its start; hyperion/static returns one that is. hyperion/static returns a
stream (#314), because the file it checked has to be the file that is sent: a pathname is
opened again here, after the check, and a link swapped in between would be followed.

Returns :STREAMING -- the response has begun and this path owns the connection until
%FILE-FINISH settles it, exactly as %STREAM-RESPONSE does. %COMPLETE must neither resume nor
close it in the meantime.

The file is opened and the head encoded BEFORE anything is written, because that is the last
moment a refusal can still become a 500. An unreadable file signals here, where %COMPLETE's
handler turns it into a 500; after the head there is no status left to change."
  (let ((stream (if (streamp path)
                    path
                    (open path :element-type '(unsigned-byte 8) :direction :input
                               :if-does-not-exist nil))))
    (unless stream
      (error "hyperion/server-uv: the response body names a file that is not readable: ~A"
             path))
    ;; Until the write callbacks own the stream, this function does: a refusal, or an
    ;; error from FILE-LENGTH, the encoder or the first read, closes it here rather than
    ;; leaving the descriptor to the finalizer.
    (let ((owned-elsewhere nil))
      (unwind-protect
           (%write-file-head conn app state status headers stream keep-alive
                             (lambda () (setf owned-elsewhere t)))
        (unless owned-elsewhere (close stream))))))

(defun %write-file-head (conn app state status headers stream keep-alive hand-off)
  "%WRITE-FILE-RESPONSE's body once STREAM is open. HAND-OFF is called once the first piece
has been read and written, when the write callbacks own STREAM; until then the caller closes
it on the way out."
  (let* ((size (file-length stream))
         (encoded (h1:encode-head-flat status (%head-strings headers 'h1:encode-head-flat)
                                       size keep-alive)))
    (cond
      ((not (h1:encode-ok? encoded))
       ;; Same answer as %WRITE-RESPONSE: a header we will not put on the wire is an
       ;; application bug, reported as a 500 and never sanitised. NIL, because
       ;; H1:ENCODE-ERROR says Connection: close and the socket must agree.
       (log:warn "server-uv: response refused" :reason (h1:encode-reason encoded))
       (%send conn (%latin1 (h1:encode-error 500)))
       nil)
      (t
       ;; THE REQUEST IS STILL IN FLIGHT, and saying so is what keeps a pipelined peer
       ;; from being answered into the middle of this body. %COMPLETE clears the flag
       ;; before it returns, and %RESUME serves the next buffered request as soon as it is
       ;; clear -- so without this the second of two pipelined requests has its head and
       ;; chunks queued BETWEEN this body's pieces. Measured before the fix: a 307200-octet
       ;; file came back with its first wrong octet at 4096, exactly one piece in, and the
       ;; connection then closed. %FILE-FINISH clears it, immediately before deciding what
       ;; becomes of the connection.
       (setf (conn-state-in-flight state) t)
       (let ((fo (%make-file-out :conn conn :app app :state state :stream stream
                                 :keep-alive keep-alive :declared size)))
         ;; The first piece is read inside %FILE-EMIT. Only once it has returned do the
         ;; write callbacks own the stream, and %FILE-FINISH close it.
         (%file-emit fo (%latin1 (h1:encode-text encoded)))
         (funcall hand-off)
         :streaming)))))

;;; --- one connection --------------------------------------------------------
;;;
;;; KEEP-ALIVE, THE PIPELINE DRAIN AND 100-CONTINUE (commit 4). All three are the same
;;; question -- when does a connection end? -- and answering one without the others leaves a
;;; server that is subtly wrong rather than obviously incomplete.
;;;
;;; The buffer now OUTLIVES a request. That is the whole change, and it is where a keep-alive
;;; server gets dangerous: after responding we must discard EXACTLY the head and body we just
;;; served, because anything left behind is read as the beginning of the next request. That
;;; is request smuggling with the attacker supplying both halves, and it is why %DROP-CONSUMED
;;; takes a count computed by the parser rather than by searching the buffer for a terminator.
;;;
;;; TWO LIMITS EXIST BECAUSE PERSISTENCE REMOVED THE ONE THAT USED TO BE FREE. A connection
;;; that closed after one request could not be held open, could not be pipelined without
;;; bound, and could not be starved slowly. Now it can, so:
;;;
;;;   *MAX-REQUESTS-PER-CONNECTION* bounds reuse. Not a resource limit -- reuse is cheap --
;;;   but a liveness one: it returns the accept path to a peer that would otherwise keep a
;;;   worker's attention forever on one socket.
;;;
;;;   *KEEP-ALIVE-TIMEOUT-MS* bounds SILENCE, and is restarted on every chunk, so it is an
;;;   INACTIVITY timeout and not a deadline. A slow upload over a bad link is fine; a peer
;;;   that sends one octet a minute is not. The parser caps how BIG a head may be (431) and
;;;   nothing caps how LONG one may take, which is precisely the slowloris shape.

(defvar *max-requests-per-connection* 100
  "How many requests one connection may serve before we close it anyway.

Policy, and a deliberately unremarkable number. Its job is to guarantee the connection ends,
not to ration anything.")

(defvar *keep-alive-timeout-ms* 5000
  "How long a connection may go silent before we close it.

Restarted on every chunk, so this is inactivity, not a deadline on the request. Two very
different situations reach it, and they get different answers -- see %IDLE-EXPIRE.")

(defun %empty-buffer ()
  (make-array 0 :element-type '(unsigned-byte 8) :adjustable t :fill-pointer 0))

(defstruct (conn-state (:constructor %make-conn-state) (:copier nil))
  (buffer (%empty-buffer))
  (requests 0)
  (continued nil)     ; have we already sent 100 Continue for the request being read?
  (timer nil)
  (done nil)
  ;; A REQUEST IS IN FLIGHT: dispatched, no response written yet. HTTP/1.1 requires
  ;; responses in request order, so while this is set no further request is started even
  ;; if the peer pipelined several -- they wait in the buffer.
  (in-flight nil)
  ;; %RESUME is running. A SYNCHRONOUS dispatcher completes inside %SERVE-ONE and calls
  ;; back into %RESUME, which without this would recurse once per pipelined request.
  (draining nil)
  ;; How the connection ends (#262). SHUTDOWN is NIL, :PENDING while our half-close waits for
  ;; queued writes to flush, or :DONE. PEER-ENDED is set when the peer's end-of-stream
  ;; arrives. CLOSED is set once, by %FINISH, when the handle is closed. LIVE is the server's
  ;; table of open connections, which STOP walks.
  (shutdown nil)
  (peer-ended nil)
  (closed nil)
  (live nil)
  ;; The dispatcher of the server this connection belongs to, when START was given
  ;; :WORKERS (#324), else NIL and *DISPATCH* applies. See %DISPATCHER.
  (dispatch nil)
  ;; A CHUNKED BODY BEING READ (#374), so each read continues where the last one stopped
  ;; instead of decoding the body again. PHASE is NIL when none is, else :SIZE, :DATA,
  ;; :DATA-END or :TRAILERS. POS is the buffer index the next step starts at; DATA holds the
  ;; decoded octets; SIZE is the current chunk's; OVERHEAD counts the framing octets.
  (chunk-phase nil)
  (chunk-pos 0)
  (chunk-data nil)
  (chunk-size 0)
  (chunk-overhead 0)
  ;; The server's drain box, a cons whose CAR is true once BEGIN-DRAIN or a draining STOP has
  ;; run (#388). Shared by every connection of one server, so draining is one SETF.
  (drain (list nil))
  ;; The server's count of octets held, how many of them are this connection's, and how many of
  ;; those are the body of the request in flight. See %SETTLE.
  (held (make-held))
  (held-here 0)
  (body-here 0)
  ;; Reading has stopped because the peer sent more than one request's worth ahead of the answer
  ;; it is owed. See %HOLD-BACK.
  (held-back nil)
  ;; A streamed response is being written on this connection. IN-FLIGHT is already NIL by
  ;; then, so without this an open stream would look like an idle keep-alive connection
  ;; to a draining STOP, which closes those at once (#388).
  (streaming nil)
  ;; The peer's address, (HOST . PORT), asked of the socket on the connection's first request
  ;; and kept (#430). See %PEER.
  (peer nil)
  ;; The request in flight is HTTP/1.0 (#1244). Its streamed body is then sent with no
  ;; Transfer-Encoding and ends when the connection closes, because HTTP/1.0 has no chunked
  ;; transfer coding. Set by %RESPOND for each request; one request is in flight at a time.
  (http-1-0 nil)
  ;; The UPGRADED this connection became after a 101 (#376), or NIL while it speaks HTTP.
  ;; Once set, every read goes to it and none is parsed as HTTP. See %TAKE-OVER.
  (upgraded nil))

;;; The two structures of a connection taken over after a 101 (#376), defined here, before
;;; the functions above %TAKE-OVER that test for them; the section on taking over a connection
;;; explains them.

(defstruct (upgrade (:constructor make-upgrade (on-open &key (write-head t))) (:copier nil))
  "The body of a 101 response that takes over the connection (#376). ON-OPEN is called with
the UPGRADED, as the connection's first event. WRITE-HEAD NIL means the application writes its
own 101 head through UPGRADED-WRITE and server-uv writes none; the Clack handler needs that,
because websocket-driver writes its own head."
  (on-open nil :read-only t)
  (write-head t :read-only t))

(defstruct (upgraded (:constructor %make-upgraded) (:copier nil))
  "A connection taken over from HTTP after a 101 (#376). See the section on taking over a
connection."
  conn state loop dispatch
  (lock (sb-thread:make-mutex :name "server-uv upgraded"))
  (written (sb-thread:make-waitqueue))
  ;; Events not yet delivered, oldest first, each (THUNK . OCTETS), with the last cons.
  (events '())
  (events-tail nil)
  ;; A delivery is queued or running; while it is, a new event is only queued.
  (running nil)
  ;; Octets read and not yet delivered, and whether reading is paused because of them.
  (unread 0)
  (paused nil)
  ;; Octets passed to UPGRADED-WRITE and not yet reported written by libuv.
  (unwritten 0)
  ;; Set on the loop thread by %FINISH. CLOSE-POSTED makes the close event happen once.
  (closed nil)
  (close-posted nil)
  ;; Timers made by UPGRADED-AFTER and not yet fired, closed when the connection is.
  (timers '())
  ;; The application's handlers, set from ON-OPEN or any later event.
  (on-data nil)
  (on-close nil)
  ;; Called once, as an event, when a draining STOP begins, so the layer on this connection
  ;; can tell its peer the server is going away (a WebSocket sends close code 1001). NIL means
  ;; the connection is left open until the drain timeout, as a stream is. DRAIN-POSTED makes
  ;; the event happen once.
  (on-drain nil)
  (drain-posted nil)
  ;; Anything the layer built on this connection wants to keep with it.
  (data nil))

(defun %peer (conn state)
  "The peer's address as (values HOST PORT), or NILs if the socket cannot say. Asked of the
socket once per connection, on its first request, and kept in STATE: a connected socket's
peer does not change, and asking on every request (a getpeername call and a string for the
host) was 2% of the loop thread's time on #430's profile."
  (let ((peer (conn-state-peer state)))
    (unless peer
      (setf peer (multiple-value-bind (host port) (ignore-errors (net:peer-address conn))
                   (cons host port))
            (conn-state-peer state) peer))
    (values (car peer) (cdr peer))))

(defun %dispatcher (state)
  "The dispatcher for a request on the connection whose state is STATE: its server's own,
when that server was started with :WORKERS, else *DISPATCH*."
  (or (conn-state-dispatch state) *dispatch*))

(defun %settle (state)
  "Make the server's count of octets held agree with what STATE's connection holds now: its buffer, a
chunked body being decoded, and the body of the request in flight, which stays until its handler
returns even when the peer has gone. A finished connection's buffer is given up here."
  (when (conn-state-done state)
    (setf (conn-state-buffer state) (%empty-buffer)
          (conn-state-chunk-data state) nil))
  (let* ((now (+ (fill-pointer (conn-state-buffer state))
                 (length (conn-state-chunk-data state))
                 (conn-state-body-here state)))
         (change (- now (conn-state-held-here state))))
    (unless (zerop change)
      (setf (conn-state-held-here state) now)
      (sb-ext:atomic-incf (held-octets (conn-state-held state)) change))))

(defun %answering-p (state)
  "Whether an answer is owed on STATE's connection: a request is with its handler, or a streamed response
is being written."
  (or (conn-state-in-flight state) (conn-state-streaming state)))

(defun %room-for-p (state n)
  "Whether the server may hold N more octets for STATE's connection. An eighth beyond the limit is kept
for connections that hold no more than one head's worth, so a health check is still answered while large
bodies fill the rest."
  (let ((all (+ (held-octets (conn-state-held state)) n)) (limit (%buffered-limit)))
    (or (<= all limit)
        (and (<= (+ (conn-state-held-here state) n) *max-head-octets*)
             (<= all (+ limit (floor limit 8)))))))

(defun %hold-back (conn state)
  "Stop reading from CONN while an answer is owed on it and more than *MAX-HEAD-OCTETS* of later requests
are already here, so one connection cannot take the whole of *MAX-BUFFERED-OCTETS* behind a slow request.
The peer's writes wait. %READ-ON starts reading again."
  (when (and (%answering-p state)
             (not (conn-state-done state))
             (not (conn-state-upgraded state))
             (not (conn-state-held-back state))
             (> (fill-pointer (conn-state-buffer state)) *max-head-octets*))
    (setf (conn-state-held-back state) t)
    (ignore-errors (net:pause-reading conn))))

(defun %read-on (conn state)
  (when (conn-state-held-back state)
    (setf (conn-state-held-back state) nil)
    (unless (conn-state-closed state)
      (ignore-errors (net:resume-reading conn)))))

(defun %append-octets (state chunk)
  (let* ((buf (conn-state-buffer state))
         (old (fill-pointer buf))
         (new (+ old (length chunk))))
    (when (> new (array-dimension buf 0))
      ;; An adjustable array is changed in place, so BUF is still the connection's.
      (adjust-array buf (max new (* 2 (array-dimension buf 0)))))
    (setf (fill-pointer buf) new)
    (replace buf chunk :start1 old)
    buf))

(defun %drop-consumed (state n)
  "Discard the first N octets of the buffer -- exactly one request -- and keep the rest.

EXACTLY N is the security-relevant part, and N comes from the parser (head length) plus the
declared body length. Anything left behind is read as the start of the next request, which
is request smuggling with the attacker supplying both halves; anything dropped that should
not have been silently truncates the pipelined request behind it.

REPLACE on a sequence with itself is defined to behave as if the source were copied first,
so the overlap here is safe rather than merely untested."
  (let* ((buf (conn-state-buffer state))
         (remaining (- (fill-pointer buf) n)))
    (if (> (array-dimension buf 0) (max 65536 (* 4 remaining)))
        ;; A buffer that has grown for a large body is not kept for the life of the connection:
        ;; its empty space is memory %SETTLE does not see.
        (let ((small (%empty-buffer)))
          (loop for i from n below (+ n remaining) do (vector-push-extend (aref buf i) small))
          (setf (conn-state-buffer state) small))
        (progn (replace buf buf :start2 n)
               (setf (fill-pointer buf) remaining)))
    (setf (conn-state-continued state) nil)))

(defun %parse-view (buffer &optional (start 0) (limit *max-head-octets*))
  "BUFFER from START decoded as ISO-8859-1, bounded to LIMIT + 4 octets: the largest head, or
trailer section, the parser will accept.

Bounded on purpose: decoding the whole buffer on every chunk would be quadratic in the body
size, and the parser cannot look past the head anyway. One octet is one character in
ISO-8859-1, so the bound is exact rather than approximate."
  (let ((end (min (length buffer) (+ start limit 4))))
    (sb-ext:octets-to-string (subseq buffer start end) :external-format :latin-1)))

(defun %line-view (buffer start limit)
  "BUFFER from START to just past the first CRLF, or to START + LIMIT + 2 octets if that comes
first, as ISO-8859-1. A chunk-size line is short, so its view is copied at its own length
rather than at the length of the longest line allowed."
  (let* ((fill (length buffer))
         (cap (min fill (+ start limit 2)))
         (cr (position 13 buffer :start start :end cap))
         (end (if (and cr (< (1+ cr) fill) (= 10 (aref buffer (1+ cr))))
                  (+ cr 2)
                  cap)))
    (sb-ext:octets-to-string (subseq buffer start end) :external-format :latin-1)))

(defun %header (head name)
  "The value of header NAME in HEAD, or NIL. NAME must be lowercase -- the parser has already
lowercased every field name, so this is a plain STRING= rather than a case-folding search."
  (loop for (k v) on (h1:head-headers-flat head) by #'cddr
        when (string= k name) return v))

(defun %expectation (head)
  "What the peer's Expect header asks of us: :CONTINUE, :UNKNOWN, or NIL for none.

RFC 9110 is unusually blunt here: a server that does not understand an expectation MUST
answer 417 rather than ignore it. Ignoring it is the tempting reading, and it deadlocks --
the peer is waiting for permission to send a body we are waiting to receive."
  (let ((v (%header head "expect")))
    (cond ((null v) nil)
          ((string-equal "100-continue" (string-trim " " v)) :continue)
          (t :unknown))))

;;; --- the idle clock --------------------------------------------------------

(defun %timer-release (state)
  "Close the connection's timer handle, once. A live timer handle holds the loop open."
  (let ((timer (conn-state-timer state)))
    (when timer
      (setf (conn-state-timer state) nil)
      (ignore-errors (uv:close-handle timer)))))

(defun %idle-cancel (state)
  (let ((timer (conn-state-timer state)))
    (when timer (ignore-errors (uv:stop-timer timer)))))

(defun %idle-arm (conn state)
  "Start, or restart, the inactivity clock. Called whenever we finish a chunk still waiting
for the peer -- mid-request or between requests, which %IDLE-EXPIRE tells apart."
  (unless (conn-state-done state)
    (let ((timer (or (conn-state-timer state)
                     (setf (conn-state-timer state)
                           (uv:make-timer (net:connection-loop conn)
                                          (lambda (tm)
                                            (declare (ignore tm))
                                            (%idle-expire conn state)))))))
      (ignore-errors (uv:start-timer timer :after *keep-alive-timeout-ms*)))))

(defun %idle-expire (conn state)
  "The clock ran out. What that MEANS depends on whether anything is half-read.

An EMPTY buffer is an idle keep-alive connection, which is the ordinary end of a persistent
connection: close it silently, because the peer did nothing wrong and a 408 racing its next
request would be answered against a request we never read.

A NON-EMPTY buffer is a request that started and stopped -- a slow link, or slowloris. 408
names that, and telling the peer beats leaving it to guess."
  (unless (conn-state-done state)
    (setf (conn-state-done state) t)
    (if (plusp (fill-pointer (conn-state-buffer state)))
        (progn
          (log:info "server-uv: request timed out mid-read"
                    :buffered (fill-pointer (conn-state-buffer state)))
          (%write-error conn 408))
        (log:debug "server-uv: idle connection closed"
                   :requests (conn-state-requests state)))
    (%timer-release state)
    (%shutdown conn state)))

;;; --- the end of a connection (#262) ------------------------------------------
;;;
;;; Until #262 nothing here closed a connection's handle. Every path marked the connection done
;;; and at most half-closed it, so each finished connection kept its handle, its socket and its
;;; read buffer until the server stopped, and a server under a 1024-descriptor limit stopped
;;; accepting after about a thousand connections. %FINISH is now the one place a connection is
;;; closed, and every way a connection ends reaches it exactly once:
;;;
;;;   the peer resets, or a read fails   -> %FINISH at once; nothing more can be written
;;;   the peer ends its side             -> %SHUTDOWN, then %FINISH when it completes
;;;   we end it (%CLOSE-AFTER, timeout)  -> %SHUTDOWN, then %FINISH on the peer's end-of-stream
;;;                                         or after *KEEP-ALIVE-TIMEOUT-MS*, whichever is first
;;;   STOP with the connection open      -> %FINISH, on the loop thread, before the loop closes
;;;
;;; THE HALF-CLOSE COMES FIRST ON EVERY ORDERLY PATH, because libuv completes a shutdown only
;;; after the writes queued before it have gone out. Closing the handle directly would cancel
;;; a response still queued. And we do not close the moment our half-close completes: a
;;; socket closed with unread input sends a reset, which can make the peer discard a response
;;; it has received and not yet read. So we wait for its end-of-stream, for a bounded time.

(defun %finish (conn state)
  "End CONN's life: mark it done, release its timer, forget it, and close its handle.
Idempotent, and the only place a connection's handle is closed."
  (unless (conn-state-closed state)
    (setf (conn-state-closed state) t
          (conn-state-done state) t)
    (%settle state)
    (%timer-release state)
    (let ((live (conn-state-live state)))
      (when live (remhash conn live)))
    (let ((transport (%transport conn)))
      (setf (net:connection-data conn) nil)
      (handler-case (transport-free transport conn)
        (error (e)
          (log:warn "server-uv: freeing a connection's transport failed" :condition (type-of e)))))
    (ignore-errors (uv:close-handle conn))
    (let ((u (conn-state-upgraded state)))
      (when u (%upgraded-finished u)))))

(defun %linger (conn state)
  "Our half-close is done and the peer has not ended its side yet. Give it
*KEEP-ALIVE-TIMEOUT-MS* to do so, then close regardless. Does nothing for a connection
already finished, whose timer %FINISH could no longer release."
  (%timer-release state)
  (unless (conn-state-closed state)
    (let ((timer (uv:make-timer (net:connection-loop conn)
                                (lambda (tm)
                                  (declare (ignore tm))
                                  (%finish conn state)))))
      (setf (conn-state-timer state) timer)
      (ignore-errors (uv:start-timer timer :after *keep-alive-timeout-ms*)))))

(defun %shutdown (conn state)
  "Half-close CONN once its queued writes have gone out, then end it: at once if the peer has
already ended its side, otherwise when it does or after a grace period. Once only."
  (%settle state)
  (unless (or (conn-state-closed state) (conn-state-shutdown state))
    (setf (conn-state-shutdown state) :pending)
    ;; The peer's end-of-stream is what ends the connection from here, so it has to be read.
    (%read-on conn state)
    (handler-case
        (%shutdown-write conn
                         :on-complete (lambda (size)
                                        (declare (ignore size))
                                        (setf (conn-state-shutdown state) :done)
                                        ;; Already finished -- by STOP, or by an error
                                        ;; while the shutdown was pending: nothing to
                                        ;; wait for, and a linger timer made now would
                                        ;; never be released.
                                        (unless (conn-state-closed state)
                                          (if (conn-state-peer-ended state)
                                              (%finish conn state)
                                              (%linger conn state))))
                         :on-error (lambda (e)
                                     (declare (ignore e))
                                     (%finish conn state)))
      (error () (%finish conn state)))))

(defun %peer-ended (conn state)
  "The peer's end-of-stream arrived. Nothing further will be read, and a request still in
flight gets no response (%COMPLETE sees DONE), so flush what is queued and close."
  (setf (conn-state-peer-ended state) t
        (conn-state-done state) t)
  (ecase (conn-state-shutdown state)
    ((nil) (%timer-release state) (%shutdown conn state))
    (:pending)                          ; its completion closes, now that the peer has ended
    (:done (%finish conn state))))      ; we were lingering for exactly this

;;; --- serving ---------------------------------------------------------------

(defun %close-after (conn state)
  (setf (conn-state-done state) t)
  (%timer-release state)
  (%shutdown conn state))

(defun %fail (conn state status reason)
  "Answer STATUS and close. Every rejection closes, and not as a convenience: H1:ENCODE-ERROR
always says Connection: close, because once a message could not be parsed the position of the
next one in the stream is unknown and reusing the connection would be guessing."
  (log:info "server-uv: request rejected" :status status :reason reason)
  (%write-error conn status)
  (%close-after conn state))

(defun %resume (conn app state)
  "Start requests from the front of the buffer until one is in flight or none is complete.

THE DRAINING GUARD IS NOT DEFENSIVE, it is load-bearing. With the default inline
dispatcher a request completes INSIDE %SERVE-ONE, and %COMPLETE calls back here; without
the guard that recurses once per pipelined request, so a peer choosing how deeply to
pipeline would be choosing this server's stack depth.

A request that arrives while a streamed response is being written waits in the buffer for its end.

The idle timer is armed only when the connection is genuinely idle -- not while a request
is in flight, because a connection waiting on its own handler is not a peer that has gone
quiet, and closing it for inactivity would be closing it for being busy."
  (unless (conn-state-draining state)
    (setf (conn-state-draining state) t)
    (unwind-protect
         (loop while (and (not (conn-state-done state))
                          (not (%answering-p state))
                          (%serve-one conn app state)))
      (setf (conn-state-draining state) nil))
    (unless (or (conn-state-done state) (%answering-p state))
      (%read-on conn state)
      (%idle-arm conn state))))

(defun %serve (conn app state chunk)
  "A chunk arrived. Start every COMPLETE request now in the buffer, then wait for more.

Draining is what makes pipelining work: a peer may put several requests in one segment, and
a server that handled the first and waited for another chunk would stall until the peer's
next write -- which never comes, because the peer is waiting for the responses."
  (unless (conn-state-done state)
    (let ((upgraded (conn-state-upgraded state)))
      (cond
        ;; Taken over after a 101 (#376): the octets belong to the new protocol.
        (upgraded (%upgraded-data upgraded chunk))
        ((not (%room-for-p state (length chunk)))
         (if (%answering-p state)
             ;; A response is owed or being written, so another one here would be read as its
             ;; answer. Close, which is what a peer that sends this much ahead gets.
             (progn (log:warn "server-uv: connection closed, the server holds too many octets of requests")
                    (%close-after conn state))
             (%fail conn state 503 "the server holds too many octets of requests")))
        (t
         (%append-octets state chunk)
         (%idle-cancel state)
         (%resume conn app state)
         (%settle state)
         (%hold-back conn state))))))

(defun %serve-one (conn app state)
  "Serve at most one request from the front of the buffer.

Returns T when it consumed one and the caller should look for another, NIL when there is
nothing more to do with what we hold -- either the request is incomplete or the connection
is finished."
  (let* ((buffer (conn-state-buffer state))
         (head (h1:parse-head-limited (%parse-view buffer) *max-head-octets*)))
    (cond
      ((h1:head-incomplete? head) nil)          ; read more; NOT an error
      ((h1:head-rejected? head)
       (%fail conn state (h1:head-status head) (h1:head-reason head))
       nil)
      ((eq :unknown (%expectation head))
       ;; MUST be 417, not silence: the peer is waiting for permission to send.
       (%fail conn state 417 "unsupported expectation in the Expect header")
       nil)
      (t
       (let* ((consumed (h1:head-consumed head))
              (declared (if (h1:head-has-body? head) (h1:head-body-length head) 0)))
         (cond
           ((> declared *max-body-octets*)
            (%fail conn state 413 "declared body exceeds the configured cap")
            nil)
           ((h1:head-chunked? head)
            (multiple-value-bind (outcome body end) (%read-chunked conn state consumed)
              (case outcome
                (:complete (%start-request conn app state head body end))
                (:incomplete (%maybe-continue conn state head) nil)
                (t nil))))                ; :REJECTED, already answered and closing
           ((< (fill-pointer buffer) (+ consumed declared))
            (%maybe-continue conn state head)
            nil)
           (t
            (%start-request conn app state head
                            (subseq buffer consumed (+ consumed declared))
                            (+ consumed declared)))))))))

(defun %maybe-continue (conn state head)
  "The body is still arriving. If the peer asked us to confirm before sending it, now is the
moment -- otherwise both ends wait for each other until something times out. Once per
request, hence the flag."
  (when (and (eq :continue (%expectation head))
             (not (conn-state-continued state)))
    (setf (conn-state-continued state) t)
    (%write-interim conn 100)))

(defun %start-request (conn app state head body end)
  "The request whose head is HEAD and whose body is BODY occupies the first END octets of the
buffer: drop them and hand it to the handler. Returns T.

Whether the connection survives is not knowable here -- the handler has not run yet -- so
%COMPLETE decides it and %RESUME picks up any further pipelined requests. The caller's loop
stops on IN-FLIGHT rather than on this value."
  (%drop-consumed state end)
  (incf (conn-state-requests state))
  (setf (conn-state-continued state) nil)
  (let ((wanted (and (h1:head-keep-alive? head)
                     (< (conn-state-requests state) *max-requests-per-connection*)
                     ;; While draining, every response closes its connection, so a client
                     ;; opens its next one where the platform now routes it (#388).
                     (not (car (conn-state-drain state))))))
    (%respond conn app state head body wanted)
    t))

;;; --- a chunked request body (#374) -------------------------------------------
;;;
;;; The parser decides every framing question, one step at a time (hyperion/http1's
;;; PARSE-CHUNK-SIZE-LINE, PARSE-CHUNK-DATA-END and PARSE-TRAILERS). This keeps the position
;;; between reads, copies each chunk's data out of the buffer, and applies the two size caps,
;;; which are policy and so live here.

(defun %chunk-reset (state)
  (setf (conn-state-chunk-phase state) nil
        (conn-state-chunk-pos state) 0
        (conn-state-chunk-data state) nil
        (conn-state-chunk-size state) 0
        (conn-state-chunk-overhead state) 0))

(defun %chunk-framing (state n)
  "Count N framing octets. True while the total is within *MAX-CHUNK-OVERHEAD-OCTETS*."
  (<= (incf (conn-state-chunk-overhead state) n) *max-chunk-overhead-octets*))

(defun %read-chunked (conn state head-end)
  "Decode as much of the chunked body that starts at HEAD-END as the buffer holds.

Returns :INCOMPLETE; :REJECTED, having answered and begun closing; or :COMPLETE, the decoded
body, and the buffer index just past the trailer section."
  (let ((buffer (conn-state-buffer state)))
    (unless (conn-state-chunk-phase state)
      (setf (conn-state-chunk-phase state) :size
            (conn-state-chunk-pos state) head-end
            (conn-state-chunk-data state)
            (make-array 0 :element-type '(unsigned-byte 8) :adjustable t :fill-pointer 0)))
    (flet ((reject (status reason)
             (%chunk-reset state)
             (%fail conn state status reason)
             (return-from %read-chunked :rejected))
           (step-or-return (step)
             (cond ((h1:step-incomplete? step) (return-from %read-chunked :incomplete))
                   ((h1:step-rejected? step)
                    (%chunk-reset state)
                    (%fail conn state (h1:step-status step) (h1:step-reason step))
                    (return-from %read-chunked :rejected))
                   (t step))))
      (loop
        (let ((pos (conn-state-chunk-pos state))
              (data (conn-state-chunk-data state)))
          (ecase (conn-state-chunk-phase state)
            (:size
             (let* ((step (step-or-return
                           (h1:parse-chunk-size-line
                            (%line-view buffer pos (coalton:coalton h1:max-chunk-line-octets)))))
                    (size (h1:step-value step)))
               (unless (%chunk-framing state (h1:step-consumed step))
                 (reject 413 "chunked framing exceeds the configured cap"))
               (when (> (+ (length data) size) *max-body-octets*)
                 (reject 413 "chunked body exceeds the configured cap"))
               (setf (conn-state-chunk-pos state) (+ pos (h1:step-consumed step))
                     (conn-state-chunk-size state) size
                     (conn-state-chunk-phase state) (if (zerop size) :trailers :data))))
            (:data
             (let ((size (conn-state-chunk-size state)))
               (when (< (- (fill-pointer buffer) pos) size)
                 (return-from %read-chunked :incomplete))
               (loop for i from pos below (+ pos size)
                     do (vector-push-extend (aref buffer i) data))
               (setf (conn-state-chunk-pos state) (+ pos size)
                     (conn-state-chunk-phase state) :data-end)))
            (:data-end
             (let ((step (step-or-return
                          (h1:parse-chunk-data-end
                           (sb-ext:octets-to-string
                            (subseq buffer pos (min (fill-pointer buffer) (+ pos 2)))
                            :external-format :latin-1)))))
               (unless (%chunk-framing state (h1:step-consumed step))
                 (reject 413 "chunked framing exceeds the configured cap"))
               (setf (conn-state-chunk-pos state) (+ pos (h1:step-consumed step))
                     (conn-state-chunk-phase state) :size)))
            (:trailers
             (let ((step (step-or-return
                          (h1:parse-trailers (%parse-view buffer pos *max-head-octets*)
                                             *max-head-octets*))))
               (unless (%chunk-framing state (h1:step-consumed step))
                 (reject 413 "chunked framing exceeds the configured cap"))
               (let ((end (+ pos (h1:step-consumed step)))
                     (body (coerce data '(simple-array (unsigned-byte 8) (*)))))
                 (%chunk-reset state)
                 (return-from %read-chunked (values :complete body end)))))))))))

(defun %write-interim (conn status)
  "Write a 1xx interim response. Refusal is impossible for the status we pass, but it is
checked rather than assumed -- an unframed string on the wire desynchronises the connection."
  (let ((encoded (h1:encode-interim status)))
    (when (h1:encode-ok? encoded)
      (%send conn (%latin1 (h1:encode-text encoded))))))

(defun %complete (conn app state result keep-alive &optional head-request)
  "Write the response for the request in flight, then resume the connection.

RUNS ON THE LOOP THREAD, and exactly once per request. RESULT is either the response triple
or the CONDITION the handler signalled -- a list and a condition are never confusable, so
the discrimination needs no wrapper type.

THE ONCE-ONLY GUARD IS NOT PARANOIA. A dispatcher that both signals and calls back is easy
to write by accident, and the consequence is two responses written onto one request, which
is response smuggling with the server supplying both halves. Refusing the second here costs
one test of a flag and does not require every dispatcher to be correct.

Returning early when the connection is already DONE matters for the same reason in the
other direction: a peer that disconnected while its handler ran must not have a response
written into a closed socket."
  (unless (and (conn-state-in-flight state) (not (conn-state-done state)))
    ;; Not written: a second answer to one request, or a peer that has gone. A file-stream
    ;; body is closed now rather than by its finalizer (#314).
    (%close-file-body result))
  (when (conn-state-in-flight state)
    (setf (conn-state-in-flight state) nil
          (conn-state-body-here state) 0)
    (%settle state)
    ;; A request that arrived before a drain began is answered after it: its response still
    ;; closes the connection, and says so (#388).
    (when (car (conn-state-drain state)) (setf keep-alive nil))
    (unless (conn-state-done state)
      ;; Set before the response is written, because a stream can end before this returns, and its end
      ;; clears it.
      (setf (conn-state-streaming state) t)
      (let ((kept
              (cond
                ((typep result 'condition)
                 (log:error "server-uv: handler signalled"
                            :condition (log:condition-type result))
                 (%write-error conn 500)
                 nil)
                ;; Encoded on the worker (#430). Written as it is, unless a drain has turned
                ;; keep-alive off since: then its head says keep-alive and must not, so the
                ;; handler's result is encoded again here, closing.
                ((encoded-p result)
                 (if (and (encoded-keep-alive result) (not keep-alive))
                     (%complete-response conn app state (encoded-result result) keep-alive
                                         head-request)
                     (handler-case
                         (progn (%send conn (encoded-pieces result))
                                (encoded-keep-alive result))
                       (error (e)
                         (log:error "server-uv: response could not be written"
                                    :condition (log:condition-type e))
                         nil))))
                (t (%complete-response conn app state result keep-alive head-request)))))
        ;; THREE ANSWERS, not two. :STREAMING means the response has begun and the stream
        ;; owns the connection until %STREAM-FINISH ends it -- resuming would start the
        ;; next pipelined request underneath a response still being written, and closing
        ;; would truncate the one we just promised.
        (unless (eq kept :streaming) (setf (conn-state-streaming state) nil))
        (cond ((eq kept :streaming))
              ;; :UPGRADED: the connection is no longer HTTP's to resume or close (#376).
              ((eq kept :upgraded))
              (kept (%resume conn app state))
              (t (%close-after conn state)))))))

(defun %close-file-body (result)
  "Close RESULT's body when RESULT is a response triple whose body is a file stream."
  (when (and (consp result) (consp (cdr result)) (consp (cddr result))
             (typep (third result) 'file-stream))
    (close (third result))))

(defun %complete-response (conn app state result keep-alive head-request)
  "Write the response triple RESULT on the loop thread, and return what %COMPLETE resumes on:
true to keep the connection, :STREAMING, or NIL to close it. HEAD-REQUEST is true for a HEAD
request, which gets the head only."
  (handler-case
      (destructuring-bind (status headers body) result
        ;; AN UPGRADE (#376): a 101 that takes the connection away from HTTP.
        (when (upgrade-p body)
          (return-from %complete-response (%take-over conn state status headers body)))
        ;; A 1xx, 204 or 304 carries no body, and the encoder writes no
        ;; Content-Length for one. A body a handler supplied anyway is dropped
        ;; with a warning rather than refused, as Hunchentoot does, so a Clack
        ;; app that works there does not get a 500 here (#373). Writing it would
        ;; be read by the client as the start of the next response.
        (when (h1:body-forbidden? status)
          (unless (%empty-body-p body)
            (log:warn "server-uv: dropped the body of a response whose status carries none"
                      :status status))
          (when (typep body 'file-stream) (close body))
          (setf body nil))
        (cond
          ;; A HEAD REQUEST GETS THE HEAD ONLY, whatever body the handler
          ;; returned: the Content-Length or chunked framing a GET would get,
          ;; and nothing after it. A streamed body's function is not called.
          ;; Hyperion's router strips a HEAD body itself; a Clack app does not.
          ((and head-request (functionp body))
           (%write-head-only conn status headers
                             (if (conn-state-http-1-0 state) :close-delimited :chunked)
                             keep-alive))
          ((and head-request (pathnamep body))
           (%write-head-only conn status headers (%file-size body) keep-alive))
          ;; AN OPEN FILE (#314): what hyperion/static returns, the handle whose path it
          ;; checked. HEAD gets its size, and the stream is closed unread.
          ((and head-request (typep body 'file-stream))
           (unwind-protect
                (%write-head-only conn status headers (file-length body) keep-alive)
             (close body)))
          (head-request
           (%write-head-only conn status headers
                             (length (%body-octets body)) keep-alive))
          ((functionp body)
           (%stream-response conn app state status headers body keep-alive))
          ;; A BARE PATHNAME OR AN OPEN FILE STREAM IS A FILE, and it gets the
          ;; bounded path (pre-publication issue 313): a known Content-Length with
          ;; the body written in pieces. A pathname INSIDE a list still goes
          ;; through %BODY-OCTETS, because a list body is pieces to concatenate
          ;; and there is one length for the lot. hyperion/static returns the
          ;; open file stream it checked (#314), which is the case that matters.
          ((or (pathnamep body) (typep body 'file-stream))
           (%write-file-response conn app state status headers body
                                 keep-alive))
          (t
           (%write-response conn status headers (%body-pieces body)
                            keep-alive))))
    (error (e)
      ;; The RESPONSE was unusable -- a bad shape, a header we refuse to
      ;; send, a body we cannot render. Same answer as a handler that
      ;; signalled, because from the peer's side it is the same event.
      (log:error "server-uv: response could not be written"
                 :condition (log:condition-type e))
      (%write-error conn 500)
      nil)))

(defun %respond (conn app state head body-octets keep-alive)
  "Build the env and hand the request to *DISPATCH*; the response is written by %COMPLETE.

The request boundary described in the file header lives across these two functions now: the
HANDLER-CASE that turns an application error into a 500 has moved INTO the default
dispatcher (where the handler is actually called) and into %COMPLETE (which receives the
condition). It is still inside the callback and above uv's guard, which is the property
that matters -- the guard would swallow the condition and leave the client waiting for a
response that is never written.

The HANDLER-CASE here catches the DISPATCHER failing, not the handler: a pool that cannot
accept work, or a seam somebody rebound badly. Without it that condition escapes into the
callback guard and the request hangs -- the exact failure the boundary exists to prevent,
one level up."
  (setf (conn-state-in-flight state) t
        (conn-state-body-here state) (length body-octets)
        (conn-state-http-1-0 state) (string= "HTTP/1.0" (h1:head-version head)))
  (multiple-value-bind (host port) (%peer conn state)
    (let* ((env (append (%env head (and (plusp (length body-octets)) body-octets) (or host "") port)
                        (transport-env (%transport conn) conn)))
           (head-request (string= "HEAD" (h1:head-method head)))
           (loop* (net:connection-loop conn))
           ;; K ROUTES ITSELF ONTO THE LOOP THREAD, so a dispatcher may call it from
           ;; wherever the work finished. The alternative -- documenting that every
           ;; dispatcher must end with UV:SUBMIT -- is a rule, and a rule that is violated
           ;; silently: touching a uv handle from a foreign thread does not signal, it
           ;; corrupts. Making the continuation safe BY CONSTRUCTION is the same move as
           ;; wrap-session owning the Set-Cookie -- the wrong thing is unavailable rather
           ;; than discouraged. The loop-thread test keeps the inline default free of a
           ;; pointless async hop.
           ;; OFF THE LOOP, the response is encoded before it is handed back (#430), so the
           ;; loop only writes it; see %PREPARE. ON the loop, as with the inline dispatcher,
           ;; there is nothing to move, and RESULT goes to %COMPLETE as it always has.
           (k (lambda (result)
                ;; A HEAD request stays on the loop's path, where its rule is (%COMPLETE-RESPONSE).
                (let ((ready (if (or head-request (uv:loop-thread-p loop*))
                                 result
                                 (%prepare result keep-alive))))
                  (%on-loop loop*
                            (lambda () (%complete conn app state ready keep-alive head-request))
                            "a response completion")))))
      (handler-case
          (funcall (%dispatcher state) app env k)
        (error (e)
          (log:error "server-uv: dispatch failed" :condition (log:condition-type e))
          (funcall k e))))))

;;; --- taking over a connection after a 101 (#376) ------------------------------
;;;
;;; A response whose body is an UPGRADE (MAKE-UPGRADE) takes the connection away from HTTP.
;;; Its status must be 101. server-uv writes the 101 head from the response's headers, unless
;;; the upgrade says the application writes its own; stops parsing HTTP on the connection; and
;;; hands it to the upgrade's ON-OPEN as an UPGRADED, a connection that carries octets both
;;; ways and nothing else. hyperion/server-uv/websocket is built on it, and so is the Clack
;;; handler's :CLACK.IO.
;;;
;;; WHERE THE APPLICATION'S CODE RUNS. Reads arrive on the loop thread. Running the
;;; application there would let one slow message handler stall every connection the loop
;;; owns, which is why handlers run on workers. So everything the application is told about --
;;; ON-OPEN, each read, each write it asked to hear about, its timers, and the close -- is an
;;; EVENT, queued on the connection and delivered through the connection's dispatcher: on the
;;; server's worker pool when it has one, on the loop thread under the inline dispatcher, as a
;;; request's handler would be. One connection's events run one at a time and in order, so the
;;; application never sees two reads at once or a read after the close. An idle upgraded
;;; connection holds no worker, so many open sockets do not occupy the pool.
;;;
;;; BACKPRESSURE IN BOTH DIRECTIONS. Octets read and not yet delivered are counted, and
;;; reading pauses above *UPGRADED-READ-HIGH-WATER-OCTETS* until delivery has caught up to
;;; half of it. Octets written are counted until libuv reports them written, and
;;; UPGRADED-WAIT-WRITABLE blocks a sender on a worker while more than
;;; *UPGRADED-WRITE-HIGH-WATER-OCTETS* are outstanding, so a peer that stops reading cannot make
;;; the server queue without bound.
;;;
;;; WRITING IS SAFE FROM ANY THREAD. UPGRADED-WRITE and UPGRADED-CLOSE move themselves onto the
;;; loop thread as a streamed body's writer does, so writes made from one thread reach the
;;; socket in the order they were made, and a close made after a write is sent after it.

(defvar *upgraded-read-high-water-octets* (* 1024 1024)
  "Octets read from an upgraded connection and not yet delivered to the application, above
which reading pauses until delivery has caught up to half of it (#376).")

(defvar *upgraded-write-high-water-octets* (* 1024 1024)
  "Octets written to an upgraded connection and not yet sent, above which
UPGRADED-WAIT-WRITABLE blocks the sender on a worker thread (#376).")

(defparameter *upgraded-events-per-turn* 64
  "How many of one connection's events a worker delivers before it gives the worker back and
queues the rest again, so one busy connection cannot keep a worker from the others.")

(define-condition upgraded-closed (error)
  ((reason :initarg :reason :reader upgraded-closed-reason))
  (:report (lambda (c s)
             (format s "hyperion/server-uv: the upgraded connection is closed: ~A"
                     (upgraded-closed-reason c))))
  (:documentation "Signalled by UPGRADED-WRITE once the connection is closed, and by
UPGRADED-WAIT-WRITABLE when the peer has not read what was written within its timeout."))

(defun upgraded-open-p (upgraded)
  "Whether UPGRADED's connection is still open."
  (not (upgraded-closed upgraded)))

(defun %upgraded-later (u thunk what)
  "Run THUNK on U's loop thread on a later turn of the loop, never inside the current call,
so a long run of deliveries does not deepen the stack. Dropped when the loop is closing."
  (handler-case (uv:submit (upgraded-loop u) thunk)
    (uv:loop-closed ()
      (log:debug "server-uv: dropped work for a closing loop" :what what))))

(defun %upgraded-post (u thunk &optional (octets 0))
  "Queue THUNK as an event of U, and start a delivery if none is queued or running. OCTETS is
how many read octets the event carries. LOOP THREAD ONLY."
  (let ((start nil))
    (sb-thread:with-mutex ((upgraded-lock u))
      (let ((cell (list (cons thunk octets))))
        (if (upgraded-events u)
            (setf (cdr (upgraded-events-tail u)) cell)
            (setf (upgraded-events u) cell))
        (setf (upgraded-events-tail u) cell))
      (incf (upgraded-unread u) octets)
      (unless (upgraded-running u)
        (setf (upgraded-running u) t
              start t)))
    (when (and (plusp octets)
               (not (upgraded-paused u))
               (not (upgraded-closed u))
               (> (upgraded-unread u) *upgraded-read-high-water-octets*))
      (setf (upgraded-paused u) t)
      (ignore-errors (net:pause-reading (upgraded-conn u))))
    (when start (%upgraded-dispatch u))))

(defun %upgraded-dispatch (u)
  "Hand U's queued events to its dispatcher. LOOP THREAD ONLY. When the pool refuses the work
the events wait and the dispatcher is asked again 10 ms later; if they pile up meanwhile,
reading pauses. Once the connection is closed, only the close event is left to deliver and
the pool may be stopping with the server, so a refusal then delivers on the loop thread."
  (let ((refused nil))
    (handler-case
        (funcall (%job-dispatcher (upgraded-dispatch u))
                 (lambda (env) (declare (ignore env)) (%upgraded-deliver u) nil)
                 nil
                 (lambda (result)
                   (when (eq result *busy-response*) (setf refused t))))
      (error (e)
        (log:error "server-uv: an upgraded connection's events could not be dispatched"
                   :condition (log:condition-type e))
        (setf refused t)))
    (when refused
      (if (upgraded-closed u)
          (%upgraded-deliver u)
          (%upgraded-timer u 10 (lambda () (%upgraded-dispatch u)))))))

(defun %upgraded-deliver (u)
  "Run U's queued events in order, up to *UPGRADED-EVENTS-PER-TURN* of them, on whatever
thread the dispatcher chose. An event that signals is logged and closes the connection."
  (loop repeat *upgraded-events-per-turn*
        do (let ((event (sb-thread:with-mutex ((upgraded-lock u))
                          (let ((cell (pop (upgraded-events u))))
                            (cond (cell (decf (upgraded-unread u) (cdr cell))
                                        (car cell))
                                  (t (setf (upgraded-running u) nil
                                           (upgraded-events-tail u) nil)
                                     nil))))))
             (unless event (return-from %upgraded-deliver))
             (when (and (upgraded-paused u)
                        (<= (upgraded-unread u) (floor *upgraded-read-high-water-octets* 2)))
               (%on-loop (upgraded-loop u)
                         (lambda ()
                           (when (and (upgraded-paused u) (not (upgraded-closed u)))
                             (setf (upgraded-paused u) nil)
                             (ignore-errors (net:resume-reading (upgraded-conn u)))))
                         "an upgraded connection's read resume"))
             (handler-case (funcall event)
               (error (e)
                 (log:error "server-uv: an upgraded connection's handler signalled; closing it"
                            :condition (log:condition-type e))
                 (upgraded-close u)))))
  ;; More are queued: give the worker back and deliver the rest on a new turn.
  (%upgraded-later u (lambda () (%upgraded-dispatch u)) "an upgraded connection's next turn"))

(defun %upgraded-timer (u ms thunk)
  "Call THUNK on the loop thread after MS milliseconds, unless U has closed by then. The timer
is closed when it fires or when U closes. LOOP THREAD ONLY."
  (unless (upgraded-closed u)
    (let ((timer nil))
      (setf timer (uv:make-timer (upgraded-loop u)
                                 (lambda (tm)
                                   (declare (ignore tm))
                                   (setf (upgraded-timers u) (remove timer (upgraded-timers u)))
                                   (ignore-errors (uv:close-handle timer))
                                   (unless (upgraded-closed u) (funcall thunk)))))
      (push timer (upgraded-timers u))
      (uv:start-timer timer :after ms))))

(defun upgraded-after (upgraded ms thunk)
  "Deliver THUNK as an event of UPGRADED after MS milliseconds, unless the connection has
closed by then. Callable from any thread."
  (%on-loop (upgraded-loop upgraded)
            (lambda ()
              (%upgraded-timer upgraded ms (lambda () (%upgraded-post upgraded thunk))))
            "an upgraded connection's timer")
  (values))

(defun %upgraded-written (u octets)
  "OCTETS of U's writes have been sent or dropped. Wakes a sender waiting to write."
  (sb-thread:with-mutex ((upgraded-lock u))
    (decf (upgraded-unwritten u) octets)
    (sb-thread:condition-broadcast (upgraded-written u))))

(defun upgraded-write (upgraded octets &key on-written)
  "Write OCTETS, an octet vector, on UPGRADED. Callable from any thread; never blocks.
ON-WRITTEN, a function of no arguments, is delivered as an event once libuv has sent them.
Signals UPGRADED-CLOSED when the connection is already closed. A write still queued when the
connection closes is dropped, because the peer is gone."
  (when (upgraded-closed upgraded)
    (error 'upgraded-closed :reason "write after close"))
  (let ((n (length octets))
        (conn (upgraded-conn upgraded)))
    (sb-thread:with-mutex ((upgraded-lock upgraded))
      (incf (upgraded-unwritten upgraded) n))
    (unless (%on-loop
             (upgraded-loop upgraded)
             (lambda ()
               (if (or (upgraded-closed upgraded) (conn-state-done (upgraded-state upgraded)))
                   (%upgraded-written upgraded n)
                   (handler-case
                       (%send conn octets
                                        :on-complete (lambda (&rest args)
                                                       (declare (ignore args))
                                                       (%upgraded-written upgraded n)
                                                       (when on-written
                                                         (%upgraded-post upgraded on-written)))
                                        :on-error (lambda (&rest args)
                                                    (declare (ignore args))
                                                    (%upgraded-written upgraded n)))
                     (error ()
                       (%upgraded-written upgraded n)))))
             "an upgraded connection's write")
      (%upgraded-written upgraded n)))
  (values))

(defun upgraded-wait-writable (upgraded &key (timeout *stream-write-timeout-seconds*))
  "Block while more than *UPGRADED-WRITE-HIGH-WATER-OCTETS* written to UPGRADED have not been
sent, for at most TIMEOUT seconds. Returns at once on the loop thread, where waiting would
stop the writes it waits for. When the peer has not read them in time, closes the connection
and signals UPGRADED-CLOSED."
  (unless (uv:loop-thread-p (upgraded-loop upgraded))
    (let* ((deadline (+ (get-internal-real-time) (* timeout internal-time-units-per-second)))
           (timed-out
             (sb-thread:with-mutex ((upgraded-lock upgraded))
               (loop while (and (> (upgraded-unwritten upgraded) *upgraded-write-high-water-octets*)
                                (not (upgraded-closed upgraded)))
                     do (let ((left (/ (- deadline (get-internal-real-time))
                                       internal-time-units-per-second)))
                          (when (<= left 0) (return t))
                          (aion/dynamic:timed-wait (upgraded-written upgraded)
                                                   (upgraded-lock upgraded)
                                                   left))
                     finally (return nil)))))
      (when timed-out
        (upgraded-close upgraded)
        (error 'upgraded-closed
               :reason "the peer stopped reading and the queued writes were not sent"))))
  (values))

(defun upgraded-close (upgraded)
  "Close UPGRADED's connection once the writes made before this call have been sent.
Callable from any thread, and idempotent. The close event follows once it has closed."
  (%on-loop (upgraded-loop upgraded)
            (lambda ()
              (let ((state (upgraded-state upgraded)))
                (unless (conn-state-done state)
                  (%close-after (upgraded-conn upgraded) state))))
            "an upgraded connection's close")
  (values))

(defun %upgraded-data (u chunk)
  "CHUNK was read on U's connection. LOOP THREAD ONLY."
  (%upgraded-post u
                  (lambda ()
                    (let ((f (upgraded-on-data u)))
                      (when f (funcall f u chunk))))
                  (length chunk)))

(defun %upgraded-finished (u)
  "U's connection has been closed, by %FINISH. LOOP THREAD ONLY. Releases its timers, wakes
any sender waiting to write, and delivers the close event, once."
  (setf (upgraded-closed u) t)
  (dolist (timer (upgraded-timers u)) (ignore-errors (uv:close-handle timer)))
  (setf (upgraded-timers u) '())
  (sb-thread:with-mutex ((upgraded-lock u))
    (sb-thread:condition-broadcast (upgraded-written u)))
  (unless (upgraded-close-posted u)
    (setf (upgraded-close-posted u) t)
    (%upgraded-post u (lambda ()
                        (let ((f (upgraded-on-close u)))
                          (when f (funcall f u)))))))

(defun %upgraded-drain (u)
  "A draining STOP has begun. LOOP THREAD ONLY. Queue U's drain event, once. The event reads
UPGRADED-ON-DRAIN when it runs, so a handler set by ON-OPEN, which is queued before it, is the
one called."
  (unless (or (upgraded-drain-posted u) (upgraded-closed u))
    (setf (upgraded-drain-posted u) t)
    (%upgraded-post u (lambda ()
                        (let ((f (upgraded-on-drain u)))
                          (when f (funcall f u)))))))

(defun %take-over (conn state status headers upgrade)
  "Answer with 101 and hand CONN to UPGRADE's ON-OPEN. LOOP THREAD ONLY. Returns :UPGRADED, or
NIL after a 500 when the response cannot take the connection over."
  (let ((encoded (and (eql status 101)
                      (upgrade-write-head upgrade)
                      (h1:encode-switching-protocols-flat
                       (%head-strings headers 'h1:encode-switching-protocols-flat)))))
    (cond
      ((not (eql status 101))
       (log:error "server-uv: a response that takes over the connection needs status 101"
                  :status status)
       (%write-error conn 500)
       nil)
      ((and encoded (not (h1:encode-ok? encoded)))
       (log:warn "server-uv: 101 response refused" :reason (h1:encode-reason encoded))
       (%write-error conn 500)
       nil)
      (t
       (when encoded
         (%send conn (%latin1 (h1:encode-text encoded))))
       ;; HTTP is over on this connection: no idle clock, because the new protocol keeps its
       ;; own, and the octets the peer sent after the request are the new protocol's first.
       (%timer-release state)
       (let* ((u (%make-upgraded :conn conn :state state :loop (net:connection-loop conn)
                                 :dispatch (%dispatcher state)))
              (buffer (conn-state-buffer state))
              (rest (and (plusp (fill-pointer buffer))
                         (coerce buffer '(simple-array (unsigned-byte 8) (*))))))
         (setf (fill-pointer buffer) 0
               (conn-state-upgraded state) u)
         ;; Those octets are the new protocol's now, which has a limit of its own.
         (%settle state)
         (%read-on conn state)
         (%upgraded-post u (lambda () (funcall (upgrade-on-open upgrade) u)))
         (when rest (%upgraded-data u rest))
         :upgraded)))))

;;; --- lifecycle -------------------------------------------------------------

;;; A SERVER RUNS ONE OR MORE LOOPS (#463), each on its own thread with its own connections, so
;;; accepting, reading, parsing and writing can use more than one core. Everything that was
;;; one loop's lives in a SHARD. One worker pool serves every shard: a handler's result reaches
;;; the loop that owns its connection through NET:CONNECTION-LOOP (see %RESPOND).
;;;
;;; How new connections reach the loops is the server's SCHEME:
;;;   :SINGLE     one loop, one listener: what every server was before #463.
;;;   :REUSEPORT  one listener per loop, each bound with SO_REUSEPORT, and the kernel spreads
;;;               connections across them. Linux (and the BSDs); libuv refuses it on macOS and
;;;               Windows.
;;;   :SHARED     one listening socket, a copy of it listening on every loop (NET:LISTEN-COPY);
;;;               whichever loop the kernel wakes accepts. Unix.
;;;   :HANDOFF    the first loop accepts every connection and hands them to the loops in turn,
;;;               itself included (NET:DETACH-SOCKET, NET:ADOPT-TCP-SOCKET). Unix.
;;; Windows runs one loop whatever is asked: moving a socket between loops needs
;;; WSADuplicateSocket there, which is not bound.

(defparameter *default-loops* :auto
  "How many loops a server runs when START is not given :LOOPS: a positive integer, or :AUTO.

:AUTO is one loop when handlers run inline (no :WORKERS and the inline *DISPATCH*), because
several loops would run several handlers at once; otherwise the CPUs this process may use, at
most 4. On Linux that count follows a container's CPU set and cgroup v2 quota (#475; see
%CPU-COUNT), and START logs where it came from as :LOOPS-FROM. Measured on #463 with 8 workers on /tile: on a 4-core Linux host, 1 loop served
31,724 requests/s, 2 served 97,236 and 4 served 112,364 to 119,501; on a 10-core Mac, 1 loop
41,732, 2 loops 64,244 and 4 loops 82,335, with 6 and 8 no better because the load generators
and the kernel had the machine by then. The Linux host could not measure more loops than its 4
cores. So 4 is the most any measurement supports, and one loop per core is what a loop needs to
be worth its thread.")

;;; HOW MANY CPUS THIS PROCESS MAY USE (#475). sysconf reports the machine's online CPUs, and
;;; inside a container on Linux that is the host's, not the container's. A container is limited
;;; in one of two ways, and each has its own place to read it:
;;;   a CPU set     the process's affinity mask, from sched_getaffinity;
;;;   a CPU quota   cgroup v2's cpu.max, "QUOTA PERIOD" or "max PERIOD", which is what
;;;                 docker run --cpus and most platforms' vCPU limits set. The limit that
;;;                 applies is the tightest one on the process's cgroup or any ancestor of it.
;;; The count is the smallest of the three. A file that is missing or unreadable, and every
;;; platform without them, leaves the sysconf count, as before #475. The cgroup files are read
;;; on every Unix, not only Linux: they do not exist on macOS, so nothing changes there, and the
;;; tests can point *CGROUP-ROOT* at a fixture on any Unix host.

(defparameter *cgroup-root* #p"/sys/fs/cgroup/"
  "Where cgroup v2 is mounted. A parameter so a test can point it at a fixture tree.")

(defparameter *self-cgroup-file* #p"/proc/self/cgroup"
  "The file naming this process's cgroup. A parameter for the same reason as *CGROUP-ROOT*.")

(defun %online-cores ()
  "The number of online CPUs, from sysconf(_SC_NPROCESSORS_ONLN), or 1 where it is not known."
  (let ((name #+linux 84 #+darwin 58 #-(or linux darwin) nil))
    (or (and name
             (let ((n (ignore-errors (cffi:foreign-funcall "sysconf" :int name :long))))
               (and n (plusp n) n)))
        1)))

(defun %affinity-count ()
  "The number of CPUs in this process's affinity mask, or NIL where it is not known. Linux only:
other platforms have no sched_getaffinity.

The mask starts at 1024 CPUs, glibc's cpu_set_t, and doubles while the call fails, up to 65536
CPUs. The kernel's mask is sized for the CPU ids the kernel can have, not for the ones online,
so a fixed 1024-CPU buffer fails (EINVAL) on a host with ids past 1023, and the count would
then fall back to sysconf's on the hosts most likely to run in a cpuset. For this process's own
mask, a buffer too small is the only way the call fails, so a failure is retried rather than
its errno read."
  #+linux
  (loop for bytes = 128 then (* 2 bytes)
        while (<= bytes 8192)
        do (cffi:with-foreign-object (mask :uint8 bytes)
             (dotimes (i bytes) (setf (cffi:mem-aref mask :uint8 i) 0))
             (let ((status (ignore-errors
                            (cffi:foreign-funcall "sched_getaffinity" :int 0 :size bytes
                                                                      :pointer mask :int))))
               (when (eql status 0)
                 (let ((n (loop for i below bytes
                                sum (logcount (cffi:mem-aref mask :uint8 i)))))
                   (return (and (plusp n) n)))))))
  #-linux nil)

(defun %parse-cpu-max (text)
  "The CPUs a cgroup v2 cpu.max line allows, as QUOTA over PERIOD rounded up and at least 1, or
NIL when it sets no quota (\"max PERIOD\") or is not a cpu.max line."
  (let* ((fields (remove "" (uiop:split-string (string-trim '(#\Space #\Tab #\Newline) text)
                                               :separator '(#\Space #\Tab))
                         :test #'string=))
         (quota (and (= 2 (length fields))
                     (ignore-errors (parse-integer (first fields)))))
         (period (and quota (ignore-errors (parse-integer (second fields))))))
    (and quota period (plusp quota) (plusp period)
         (max 1 (ceiling quota period)))))

(defun %self-cgroup-path (self-file)
  "This process's cgroup v2 path from SELF-FILE (the \"0::/path\" line), or NIL."
  (with-open-file (in self-file :if-does-not-exist nil)
    (when in
      (loop for line = (read-line in nil) while line
            when (uiop:string-prefix-p "0::" line)
              return (subseq line 3)))))

(defun %cgroup-cpu-limit (&key (root *cgroup-root*) (self-file *self-cgroup-file*))
  "The tightest CPU quota on this process's cgroup and its ancestors, as a whole number of CPUs,
or NIL when none sets one or the files are not there. ROOT is where cgroup v2 is mounted and
SELF-FILE names the process's cgroup under it."
  (let ((path (ignore-errors (%self-cgroup-path self-file))))
    (when path
      (let ((parts (remove "" (uiop:split-string path :separator '(#\/)) :test #'string=))
            (limits '()))
        ;; The cgroup itself, then each ancestor, then the root.
        (loop for n from (length parts) downto 0
              do (let* ((dir (merge-pathnames
                               (format nil "~{~A/~}" (subseq parts 0 n))
                               (uiop:ensure-directory-pathname root)))
                        (text (ignore-errors
                               (uiop:read-file-string (merge-pathnames "cpu.max" dir))))
                        (limit (and text (%parse-cpu-max text))))
                   (when limit (push limit limits))))
        (and limits (reduce #'min limits))))))

(defun %smallest-cpu-count (counts)
  "From COUNTS, an alist of (SOURCE . COUNT-OR-NIL) with the sysconf count first, the smallest
count and its source, as two values. A tie keeps the earlier source."
  (let ((best (first counts)))
    (dolist (entry (rest counts))
      (when (and (cdr entry) (< (cdr entry) (cdr best)))
        (setf best entry)))
    (values (cdr best) (car best))))

(defun %cpu-count ()
  "The CPUs this process may use, and where that count came from (:SYSCONF, :AFFINITY or
:CGROUP), as two values. See the section above."
  (%smallest-cpu-count
   (list (cons :sysconf (%online-cores))
         (cons :affinity (%affinity-count))
         (cons :cgroup #-win32 (ignore-errors (%cgroup-cpu-limit)) #+win32 nil))))

(defun %default-loop-count (workers)
  "The loop count *DEFAULT-LOOPS* gives a server with WORKERS, and where it came from, as two
values; see there. :AUTO is one loop on Windows, which runs one whatever is asked (see the
section header). The second value is :SETTING for an integer *DEFAULT-LOOPS*, :INLINE for the
one loop inline handlers get, :PLATFORM on Windows, and otherwise the source %CPU-COUNT gives."
  (let ((setting *default-loops*))
    (cond ((integerp setting) (values setting :setting))
          #+win32 (t (values 1 :platform))
          ((and (null workers) (eq *dispatch* *inline-dispatch*)) (values 1 :inline))
          (t (multiple-value-bind (cpus source) (%cpu-count)
               (values (min 4 cpus) source))))))

(defvar *one-loop-noted* nil
  "True once this process has logged that a request for several loops runs one here.")

(defun %note-one-loop (requested)
  "Log, once per process, that a server asked for REQUESTED loops runs one on this platform.
Returns true when it logged. Once, because an app that sets HYPERION_LOOPS for every
platform would otherwise log it on every start."
  (unless *one-loop-noted*
    (setf *one-loop-noted* t)
    (log:info "server-uv: this platform runs one event loop per server; the loops asked for are not used"
              :loops-asked requested)
    t))

(defparameter *default-scheme* :auto
  "How connections reach the loops when START is not given :SCHEME. :AUTO is :REUSEPORT on
Linux and :HANDOFF on other Unix (#463).

On macOS, where there is no :REUSEPORT, :HANDOFF gave every loop the same share of connections
(16, 17, 16, 16 of 65 on four loops) where :SHARED left it to the kernel's wake-ups (4, 2, 4, 4,
6, 17, 12, 16 on eight).

On Linux (4-core WSL2, wrk, four loops, #463 comment 5918737234) :REUSEPORT and :HANDOFF served
the same rate, with keep-alive and with Connection: close. :HANDOFF spread connections exactly
evenly, but on short connections it cost about 7% more CPU per request, and its accepting loop
ran at 0.55 cores against 0.38 for the others: that loop is the one that saturates first as the
connection rate grows. :REUSEPORT has no such loop, and its uneven spread (12 to 23 connections
of 64 per loop) did not cost throughput.")

(defun %resolve-scheme (scheme loops)
  "The scheme a server of LOOPS loops runs: :SINGLE for one loop and on Windows."
  (cond ((<= loops 1) :single)
        #+win32 (t :single)
        ((eq scheme :auto) #+linux :reuseport #-linux :handoff)
        (t (check-type scheme (member :reuseport :shared :handoff)) scheme)))

(defstruct (shard (:constructor %make-shard) (:copier nil))
  "One of a server's loops: the loop, its thread, its listener if it has one, and the
connections it owns, CONN -> CONN-STATE, touched only on its thread."
  (index 0)
  loop thread listener
  ;; The listener has been closed, by a draining STOP's second phase, so the third does not
  ;; close it again.
  (listener-closed nil)
  (live (make-hash-table :test 'eq))
  ;; Connections this loop has taken on since START, for measuring the spread (#463).
  ;; Incremented on the loop's thread; read from others as a statistic.
  (accepted 0))

(defstruct (server (:constructor %make-server) (:copier nil))
  shards host port scheme
  ;; The aion/pool the handlers run on when START was given :WORKERS, else NIL (#324).
  workers
  ;; The drain box every connection's state shares; see CONN-STATE-DRAIN (#388).
  (drain (list nil))
  ;; Connections accepted by the first loop and not yet adopted by the loop they were
  ;; handed to (:HANDOFF), in the CAR. They are in no shard's LIVE table meanwhile, so a
  ;; drain counts them here.
  (handoffs (list 0))
  ;; The count every connection's state shares; see *MAX-BUFFERED-OCTETS*.
  (held (make-held))
  ;; START's :TLS, or NIL for plain HTTP (#125). STOP releases it with TLS-RELEASE.
  (tls nil))

(defun server-buffered-octets (server)
  "How many octets of requests SERVER holds now, as *MAX-BUFFERED-OCTETS* counts them."
  (held-octets (server-held server)))

(defun server-loops (server)
  "SERVER's loops, first to last."
  (loop for shard across (server-shards server) collect (shard-loop shard)))

(defun server-loop (server)
  "SERVER's first loop: the only one for a server of one loop. NIL once STOP has run."
  (let ((shards (server-shards server)))
    (and shards (plusp (length shards)) (shard-loop (aref shards 0)))))

(defun server-loop-connections (server)
  "How many connections each of SERVER's loops has taken on since START, first to last: the
spread of connections across its loops (#463)."
  (loop for shard across (server-shards server) collect (shard-accepted shard)))

(defun %make-shards (count tls)
  "A vector of COUNT shards, each with a new loop. START has already claimed TLS when this runs,
and its cleanup is not in place yet, so if making a loop signals, this closes the loops it made
and gives TLS back with TLS-UNCLAIM before the error leaves. Without that, a failed START left
the set claimed, and the next START with it was refused (#125's review)."
  (let ((made '())
        (done nil))
    (unwind-protect
         (prog1 (coerce (loop for i below count
                              collect (let ((l (uv:make-loop)))
                                        (push l made)
                                        (%make-shard :index i :loop l)))
                        'vector)
           (setf done t))
      (unless done
        (dolist (l made) (ignore-errors (uv:close-loop l)))
        (when tls (tls-unclaim tls))))))

(defun start (app &key (host "127.0.0.1") (port 8080) workers loops scheme tls)
  "Serve APP -- a Ring handler, (lambda (env) -> (status headers body)) -- on HOST:PORT.

Returns a SERVER; STOP it. PORT 0 asks the OS to choose, and SERVER-PORT reports what it
chose, which is what makes a test able to run without a fixed port.

WORKERS, when given, is how many threads run this server's handlers: the server makes an
aion/pool of that size, dispatches through POOL-DISPATCH on it, and stops it in STOP (#324).
It applies to this server only; NIL leaves *DISPATCH* in charge, as before.

LOOPS is how many event loops the server runs, each on its own thread (#463); *DEFAULT-LOOPS*
when not given. SCHEME is how new connections reach them, *DEFAULT-SCHEME* when not given;
see the section header. With more than one loop, handlers must run on WORKERS or a pool
*DISPATCH*: the inline dispatcher would run handlers on every loop's thread at once, which is
concurrency an app written for one loop never had, so START refuses it.

TCP_NODELAY is on for every accepted connection (aion/uv/net's default). That is the
structural fix for the residual p99 straggler ADR-0011 recorded and could not reach through
Clack -- owning the socket is what makes it available at all.

TLS, when given, makes the server speak HTTPS: a certificate set from
HYPERION/SERVER-UV/TLS:MAKE-CERTIFICATE-SET, which needs that system loaded (#125). The server
owns the set from the moment START returns, and STOP frees it. If START signals, the caller
still owns it. HYPERION/SERVER-UV/TLS:RELOAD-CERTIFICATES gives a running server a new set."
  (check-type workers (or null (integer 1)))
  (let* ((loops-from (if loops :start-argument nil))
         (requested (or loops (multiple-value-bind (n source) (%default-loop-count workers)
                                (setf loops-from source)
                                n)))
         (scheme (progn (check-type requested (integer 1))
                        (%resolve-scheme (or scheme *default-scheme*) requested)))
         (loops (if (eq scheme :single) 1 requested))
         (drain (list nil))
         (held (make-held))
         (transport-maker (if tls (tls-transport-maker tls) *%transport-maker*))
         (handoffs (list 0))
         (shards (%make-shards loops tls))
         ;; Set below, once the binds have succeeded. The connection callbacks read it only
         ;; after the loop threads start, which is after that.
         (workers-pool nil)
         (dispatch nil)
         (started nil))
    (when (and (> requested 1) (= loops 1))
      (%note-one-loop requested))
    (when (and (> loops 1) (null workers) (eq *dispatch* *inline-dispatch*))
      (map nil (lambda (shard) (ignore-errors (uv:close-loop (shard-loop shard)))) shards)
      (when tls (tls-unclaim tls))
      (error "hyperion/server-uv: ~D loops need :WORKERS (or a pool *DISPATCH*); the inline dispatcher would run handlers on ~:*~D threads at once" loops))
    (labels ((serve-connection (shard conn)
               ;; ON SHARD'S LOOP THREAD: the connection is SHARD's from here on.
               (incf (shard-accepted shard))
               (let ((state (%make-conn-state :live (shard-live shard) :dispatch dispatch
                                              :drain drain :held held)))
                 (setf (gethash conn (shard-live shard)) state)
                 (when transport-maker
                   (setf (net:connection-data conn) (funcall transport-maker conn))
                   (transport-attach (%transport conn) conn
                                     :finish (lambda () (%finish conn state))
                                     :peer-ended (lambda () (%peer-ended conn state))))
                 (net:start-reading
                  conn
                  (lambda (octets connection)
                    (let ((plain (transport-receive (%transport connection) connection octets)))
                      (when plain (%serve connection app state plain))))
                  ;; Both ways the peer can end the connection reach %FINISH, which releases
                  ;; the timer (a live timer holds the loop open) and closes the handle (#262).
                  ;; The orderly one goes through %SHUTDOWN first.
                  :on-end (lambda (connection)
                            (%peer-ended connection state))
                  :on-error (lambda (e connection)
                              (%finish connection state)
                              (log:debug "server-uv: connection error"
                                         :condition (log:condition-type e))))))
             (hand-off (conn next)
               ;; ON THE FIRST LOOP: give CONN to the next shard in turn (:HANDOFF).
               (let ((target (aref shards (mod (sb-ext:atomic-incf (car next)) loops))))
                 (if (zerop (shard-index target))
                     (serve-connection target conn)
                     (let ((fd (net:detach-socket conn)))
                       (sb-ext:atomic-incf (car handoffs))
                       (unless (%on-loop
                                (shard-loop target)
                                (lambda ()
                                  (unwind-protect
                                       (handler-case
                                           (serve-connection target
                                                             (net:adopt-tcp-socket
                                                              (shard-loop target) fd))
                                         (error (e)
                                           (log:debug "server-uv: a handed-off connection could not be adopted"
                                                      :condition (log:condition-type e))))
                                    (sb-ext:atomic-decf (car handoffs))))
                                "a connection handed to another loop")
                         ;; The target loop is closing, so the socket goes nowhere: close it.
                         (cffi:foreign-funcall "close" :int fd :int)
                         (sb-ext:atomic-decf (car handoffs))))))))
      (unwind-protect
           (let* ((first (aref shards 0))
                  (next (list -1))
                  (listener (net:listen-tcp
                             (shard-loop first) host port
                             :reuseport (eq scheme :reuseport)
                             :on-connection (if (eq scheme :handoff)
                                                (lambda (conn) (hand-off conn next))
                                                (lambda (conn) (serve-connection first conn))))))
             (setf (shard-listener first) listener)
             (multiple-value-bind (bound-host bound-port) (net:listener-address listener)
               (loop for shard across shards
                     for i from 0
                     when (plusp i)
                       do (let ((shard shard))
                            (setf (shard-listener shard)
                                  (ecase scheme
                                    (:reuseport
                                     (net:listen-tcp (shard-loop shard) host bound-port
                                                     :reuseport t
                                                     :on-connection (lambda (conn)
                                                                      (serve-connection shard conn))))
                                    (:shared
                                     (net:listen-copy (shard-loop shard) listener
                                                      :on-connection (lambda (conn)
                                                                       (serve-connection shard conn))))
                                    (:handoff nil)))))
               ;; THE WORKER POOL IS MADE AFTER THE BINDS, so a port that is taken starts no
               ;; worker threads.
               (when workers
                 (setf workers-pool (pool:make-pool :size workers :name "server-uv-worker")
                       dispatch (pool-dispatch workers-pool)))
               (loop for shard across shards
                     for i from 0
                     do (setf (shard-thread shard)
                              (uv:start-loop-thread (shard-loop shard)
                                                    :name (if (= loops 1)
                                                              "aion/uv loop"
                                                              (format nil "aion/uv loop ~D" i)))))
               (log:info "server-uv: listening" :host bound-host :port bound-port
                                                :loops loops :loops-from loops-from
                                                :scheme scheme)
               (prog1 (%make-server :shards shards :host bound-host :port bound-port
                                    :scheme scheme :workers workers-pool :drain drain :held held
                                    :handoffs handoffs :tls tls)
                 (setf started t))))
        ;; START has not returned a SERVER, so the caller has nothing to STOP: release what
        ;; was made here. Closing a loop closes its listener and stops its thread if it runs.
        (unless started
          ;; A stuck loop is logged and left unfreed by %CLOSE-SHARD-LOOP. Any other failure is
          ;; logged too, rather than hiding the error that made START fail.
          (loop for shard across shards
                for i from 0
                when shard
                  do (handler-case (%close-shard-loop shard i)
                       (error (e)
                         (log:warn "server-uv: a loop could not be closed after START failed"
                                   :shard i :condition (log:condition-type e)))))
          (when workers-pool
            (%stop-workers workers-pool))
          (when tls (tls-unclaim tls)))))))

(defparameter *stop-wait-seconds* 5
  "How long STOP waits for the loop threads to close the listeners and the open connections
before it closes the loops regardless.")

(defun %close-shard-loop (shard index)
  "Close SHARD's loop, waiting up to *STOP-WAIT-SECONDS* for its thread. Returns T when the loop
was freed. When the thread is still in a callback, the loop is left closed but unfreed (#694):
this logs a warning naming the shard and the thread, and returns NIL. Freeing it then would let
the callback use freed memory when it returns.

The same applies when uv_loop_close still reports the loop busy after its handles were closed
(#877): CLOSE-LOOP warns with LOOP-LEFT-UNFREED, and this logs that warning in place of the
default printout and returns NIL."
  (handler-bind ((uv:loop-thread-still-running
                   (lambda (c)
                     (log:warn "server-uv: a loop thread is still in a callback, so its loop is left unfreed"
                               :shard index
                               :thread (sb-thread:thread-name (uv:loop-thread-still-running-thread c))
                               :timeout-seconds *stop-wait-seconds*)
                     (invoke-restart 'uv:leave-loop-unfreed)))
                 (uv:loop-left-unfreed
                   (lambda (w)
                     (log:warn "server-uv: libuv still reports the loop busy after its handles were closed, so it is left unfreed"
                               :shard index
                               :code (uv:loop-left-unfreed-code w)
                               :open-handles (length (uv:loop-left-unfreed-handles w)))
                     (muffle-warning w))))
    (uv:close-loop (shard-loop shard) :timeout *stop-wait-seconds*))
  (and (uv:loop-freed-p (shard-loop shard)) t))

(defun begin-drain (server)
  "Begin draining SERVER (#388): it keeps accepting and answering, and every response from now
on closes its connection, so a client opens its next one wherever the platform routes it. A
draining STOP calls it too. Idempotent; logged once."
  (unless (car (server-drain server))
    (setf (car (server-drain server)) t)
    (log:info "server-uv: draining; still accepting, and every response now closes its connection"
              :port (server-port server)))
  server)

(defun draining-p (server)
  "Whether BEGIN-DRAIN, or a draining STOP, has run on SERVER."
  (and (car (server-drain server)) t))

(defun %busy-p (state)
  "Whether the connection whose state is STATE is in the middle of something a draining STOP
waits for: a request being handled, a streamed response being written, or part of a request
already received."
  (or (conn-state-in-flight state)
      (conn-state-streaming state)
      ;; A connection taken over after a 101 (#376) is open on the application's terms; a
      ;; draining STOP tells it the server is going away (%UPGRADED-DRAIN) and waits for it to
      ;; close, as it waits for a stream, then closes whatever is left.
      (conn-state-upgraded state)
      (plusp (fill-pointer (conn-state-buffer state)))))

(defun %close-idle (shard)
  "Close every connection of SHARD that is not busy, queue the drain event of every connection
taken over after a 101, and return how many are still open. ON SHARD'S LOOP THREAD. An idle keep-alive connection has nothing to wait for, and while
draining no new request should start on it."
  (let ((idle '()))
    (maphash (lambda (conn state)
               (let ((u (conn-state-upgraded state)))
                 ;; Each check reaches a connection taken over since the last one, too.
                 (when u (%upgraded-drain u)))
               (unless (%busy-p state) (push (cons conn state) idle)))
             (shard-live shard))
    (loop for (conn . state) in idle do (%finish conn state))
    (hash-table-count (shard-live shard))))

(defun %close-listener (shard)
  "Close SHARD's listener, once. ON SHARD'S LOOP THREAD."
  (unless (shard-listener-closed shard)
    (when (shard-listener shard)
      (net:close-listener (shard-listener shard)))
    (setf (shard-listener-closed shard) t)))

(defun %on-every-loop (server thunk what)
  "Call THUNK with each of SERVER's shards on that shard's loop thread, all at once, and
return their values in shard order: NIL for a loop that is closing or does not answer within
*STOP-WAIT-SECONDS*. The loops work in parallel, so a stop takes as long as its slowest loop,
not the sum of them."
  (let ((pending
          (loop for shard across (server-shards server)
                collect (let ((done (sb-thread:make-semaphore))
                              (cell (list nil))
                              (shard shard))
                          (list (%on-loop (shard-loop shard)
                                          (lambda ()
                                            (unwind-protect (setf (car cell) (funcall thunk shard))
                                              (sb-thread:signal-semaphore done)))
                                          what)
                                done cell)))))
    (loop with deadline = (+ (get-internal-real-time)
                             (* *stop-wait-seconds* internal-time-units-per-second))
          for (queued done cell) in pending
          collect (and queued
                       (sb-thread:wait-on-semaphore
                        done :timeout (max 0 (/ (- deadline (get-internal-real-time))
                                                internal-time-units-per-second)))
                       (car cell)))))

(defun %open-connections (counts server)
  "The sum of COUNTS, one per loop, plus the connections being handed between loops; NIL when
a loop did not answer."
  (and (every #'integerp counts)
       (+ (reduce #'+ counts) (car (server-handoffs server)))))

(defun %drain (server timeout)
  "The second phase of a draining STOP (#388): stop accepting on every loop, close idle
connections, and wait up to TIMEOUT seconds for the busy ones to finish. Each finishes by
closing, because the server is draining. Returns how many connections were still open when
it stopped waiting."
  (begin-drain server)
  (let ((open (%open-connections
               (%on-every-loop server
                               (lambda (shard) (%close-listener shard) (%close-idle shard))
                               "a draining stop's listener close")
               server)))
    (log:info "server-uv: stopped accepting; waiting for requests in flight"
              :open (or open 0) :timeout-seconds timeout)
    (loop with deadline = (+ (get-internal-real-time) (* timeout internal-time-units-per-second))
          while (and open (plusp open) (< (get-internal-real-time) deadline))
          do (sleep 0.05)
             (setf open (%open-connections
                         (%on-every-loop server #'%close-idle "a draining stop's idle check")
                         server)))
    (or open 0)))

(defun stop (server &key (drain-timeout 0))
  "Stop SERVER and release its loops. Idempotent.

With DRAIN-TIMEOUT, a number of seconds above zero, STOP drains first (#388): it stops
accepting, closes idle connections, and waits up to DRAIN-TIMEOUT seconds for requests in
flight, streamed responses and connections taken over after a 101 to finish, each closing its
connection as it does; a taken-over connection is first told through UPGRADED-ON-DRAIN, which
is how a WebSocket sends close code 1001. Whatever is still open then is closed. With the
default, 0, it closes everything at once, as it always has.
SERVE-FOREVER passes a timeout on SIGTERM; a grace period before that, still accepting, is
SERVE-FOREVER's (see hyperion/server).

Connections still open are closed through %FINISH, on their loop's thread, before the loop is
closed (#262). CLOSE-LOOP would otherwise close their handles as bare pointers, which never
runs a connection's own close and so never frees its read buffer. Every loop does this at
once (#463)."
  (let ((overdue nil))
    (when (server-shards server)
      (let ((left (when (and (realp drain-timeout) (plusp drain-timeout))
                    (%drain server drain-timeout))))
        (when (and left (plusp left))
          (setf overdue t)
          (log:warn "server-uv: closing connections still open at the drain timeout"
                    :open left :timeout-seconds drain-timeout)))
      ;; A loop already closed by another route leaves nothing to close the listener ON --
      ;; and CLOSE-LOOP below is what frees it in that case. Refusing to stop because a loop
      ;; is already gone would make STOP fail exactly when it has least to do.
      (%on-every-loop server
                      (lambda (shard)
                        (%close-listener shard)
                        (let ((open '()))
                          (maphash (lambda (conn state) (push (cons conn state) open))
                                   (shard-live shard))
                          (loop for (conn . state) in open do (%finish conn state))))
                      "the listener close and the open connections")
      ;; A connection handed between loops is queued on the loop that will adopt it. With
      ;; the listeners closed no more are made, so wait for those to be adopted and closed
      ;; before closing the loops, or a queued one's socket would never be closed.
      (loop with deadline = (+ (get-internal-real-time)
                               (* *stop-wait-seconds* internal-time-units-per-second))
            while (and (plusp (car (server-handoffs server)))
                       (< (get-internal-real-time) deadline))
            do (sleep 0.01))
      (when (plusp (car (server-handoffs server)))
        (%on-every-loop server
                        (lambda (shard)
                          (let ((open '()))
                            (maphash (lambda (conn state) (push (cons conn state) open))
                                     (shard-live shard))
                            (loop for (conn . state) in open do (%finish conn state))))
                        "the connections adopted during stop"))
      ;; A shard whose loop thread is still in a callback is not freed (#694): it is logged,
      ;; left closed but unfreed, and kept, so a later STOP tries it again. The other shards and
      ;; the workers are still stopped, so STOP always returns (#876's review).
      (let ((stuck (loop for shard across (server-shards server)
                         for i from 0
                         unless (%close-shard-loop shard i) collect shard)))
        (setf (server-shards server) (and stuck (coerce stuck 'vector)))))
    (when (server-workers server)
      (%stop-workers (server-workers server) (if overdue 0.1 *stop-wait-seconds*))
      (setf (server-workers server) nil))
    ;; Every connection has been through %FINISH, which freed its transport, unless a shard is
    ;; stuck and kept for a later STOP; its connections may still hold the TLS state.
    (when (and (server-tls server) (null (server-shards server)))
      (let ((tls (server-tls server)))
        (setf (server-tls server) nil)
        (tls-release tls)))
    server))

(defun %stop-workers (workers &optional (wait *stop-wait-seconds*))
  "Stop the worker pool START made for :WORKERS, waiting up to WAIT seconds, *STOP-WAIT-SECONDS*
by default. A draining STOP whose timeout has passed waits only briefly: it has already waited
for the handlers still running, and the drain timeout is the promise it keeps (#388).

POOL:STOP-POOL joins every worker and has no timeout, and a handler that never returns, such
as a server-sent-events body, would make STOP wait for it forever. So the pool is stopped on
a thread of its own, and STOP stops waiting for it after *STOP-WAIT-SECONDS* and says so."
  (let* ((done (sb-thread:make-semaphore))
         ;; THREAD-LIFETIME: independent -- normally joined within *STOP-WAIT-SECONDS*; left
         ;; running, and logged, only when a handler never returns.
         (stopper (sb-thread:make-thread (lambda ()
                                           (aion/dynamic:unblock-interrupts)
                                           (unwind-protect (pool:stop-pool workers)
                                             (sb-thread:signal-semaphore done)))
                                         :name "server-uv-stop-workers")))
    (if (sb-thread:wait-on-semaphore done :timeout wait)
        (sb-thread:join-thread stopper :default nil)
        (log:warn "server-uv: worker threads still busy after stop"
                  :workers (pool:pool-workers workers) :busy (pool:pool-busy workers)
                  :seconds wait))))
