;;;; server.lisp --- the configurable Clack server backend + lifecycle.
;;;;
;;;; A capability behind a neutral protocol. START takes an already-built Clack app --
;;;; app construction is the caller's concern -- and clacks it up on a background thread;
;;;; STOP stops it. Extracted from praxeon/src/web.lisp (default-server/start/stop).
;;;;
;;;; HYPERION DECLARES NO BACKEND (pre-publication issue 139; ECOSYSTEM decisions log, 2026-08-05). It used to
;;;; depend on clack-handler-woo (Unix) / clack-handler-hunchentoot (Windows), which meant
;;;; every image loading hyperion also loaded Woo's libev -- and a dumped desktop bundle
;;;; then died at startup on a machine without it. A framework does not get to choose the
;;;; application's HTTP server: the APP declares the handler it wants, and DEFAULT-SERVER
;;;; picks from what is actually in the image.
;;;;
;;;; The native libuv server (pre-publication issue 117), hyperion/server-uv, is the first entry in
;;;; +BACKENDS+ and the default (#710). No system in the tree declares Woo or Hunchentoot any
;;;; more (#373); an app that wants one adds its Clack handler system to its own :depends-on
;;;; and selects it with :SERVER or HYPERION_SERVER (hyperion/docs/user-guide.md, "Choosing a
;;;; server").

(in-package #:hyperion/server)

(defparameter *default-port* 8080)

(defparameter +backends+
  '((:uv          . "HYPERION/SERVER-UV")
    (:woo         . "CLACK.HANDLER.WOO")
    (:hunchentoot . "CLACK.HANDLER.HUNCHENTOOT"))
  "Known backends, each paired with the package its system defines.

Presence of the PACKAGE is the test, not presence of the system on disk. `clackup' will
lazily `asdf:load-system' a handler it can find, which is convenient in a REPL and wrong
for an artifact: a dumped image cannot load a system that was never compiled into it, and
a bundle that resolves its server at run time is a bundle that fails at the user. What is
loaded HERE is what will be in the image.

**That same test is what lets :UV be here at all.** HYPERION/SERVER-UV needs a built libuv,
and hyperion core must not need a C toolchain to load -- so core does not depend on it, and
never will. Asking whether the PACKAGE exists costs nothing and is answered correctly in
both directions: an app that declared the system gets the native server as an option, and
one that did not is unaffected. No `:depends-on' anywhere had to move.

ORDER IS PREFERENCE. :UV is first (#710): an app that loads hyperion/server-uv and a Clack
handler gets the native server. A loaded package does not prove that libuv itself loads, so
DEFAULT-SERVER also checks that, and skips :UV with a reason when it does not.")

(defparameter +native-backends+ '(:uv)
  "The backends that are OURS rather than Clack handlers.

A list rather than a predicate on the name so that the distinction is data, in one place,
next to the table it qualifies. Everything that must branch on `Clack or not' asks
NATIVE-BACKEND-P; when Clack eventually leaves, what changes is this list and not a dozen
scattered conditionals.")

(defun native-backend-p (server)
  "Is SERVER one of ours -- started and stopped directly, not through Clack?"
  (and (member server +native-backends+) t))

(define-condition no-server-backend (error)
  ((requested :initarg :requested :initform nil :reader no-server-backend-requested))
  (:report
   (lambda (c stream)
     (let ((requested (no-server-backend-requested c)))
       (if requested
           (format stream "hyperion/server: the ~(~A~) backend was asked for (by :server or HYPERION_SERVER), but its system is not loaded.~%"
                   requested)
           (format stream "hyperion/server: no HTTP backend is loaded.~%"))
       (format stream "~%Hyperion declares no HTTP server (pre-publication issue 139); the application chooses one.~%")
       (format stream "Add one of these to your system's :depends-on:~%")
       (format stream "  \"hyperion/server-uv\"          ; the native server and the default (needs a built libuv)~%")
       (format stream "  \"clack-handler-hunchentoot\"   ; Hunchentoot, through Clack; pure CL, every platform~%")
       (format stream "  \"clack-handler-woo\"           ; Woo, through Clack; Unix only, binds libev at load time~%~%")
       (format stream "When more than one is loaded, :uv is chosen first, then Woo, then Hunchentoot;~%")
       (format stream ":server or HYPERION_SERVER picks another one that is loaded. For Woo or~%")
       (format stream "Hunchentoot, depend on the Clack HANDLER system, not the bare server: clackup~%")
       (format stream "finds a backend through clack.handler.<name>, which the handler system provides.~%"))))
  (:documentation "Signalled when no usable backend is present in the image, or when the one
asked for is not loaded."))

(defun available-servers ()
  "The backends whose handler package is loaded, in preference order."
  (loop for (name . package) in +backends+
        when (find-package package) collect name))

(defun %choose-server (requested available &key uv-problem)
  "Which backend to use, given what was REQUESTED (a keyword or NIL), what is AVAILABLE, and
UV-PROBLEM: NIL when libuv loads, or a string saying why it does not. Returns two values: the
backend, and a keyword an app can log saying why that one was chosen (#710):

  :REQUESTED          HYPERION_SERVER named it.
  :PREFERRED          the first available backend, and libuv loads when that is :UV.
  :LIBUV-UNAVAILABLE  hyperion/server-uv is loaded but libuv does not load, so the next
                      available backend was chosen. When there is no other, :UV is returned
                      anyway, so that START fails with libuv's own instructions.

Pure, and separate from DEFAULT-SERVER for that reason: the interesting behaviour is a
handful of cases, and testing it should not mean mutating the environment of the image
running the tests. The rules:

  nothing requested        -> the first available, skipping :UV when UV-PROBLEM is set, or
                              NO-SERVER-BACKEND if there is none.
  requested and available  -> honour it, whatever UV-PROBLEM says.
  requested, KNOWN to us,
    but not loaded         -> NO-SERVER-BACKEND. Never fall back: answering requests on a
                              server the operator did not ask for is worse than not
                              starting, and it is the kind of wrong that shows up in
                              production as a mystery.
  requested, UNKNOWN to us -> pass it through. +BACKENDS+ lists the handlers whose package
                              we can name, not the ones Clack supports; a framework should
                              not veto a backend it has merely never heard of."
  (cond ((null requested)
         (let ((usable (if uv-problem (remove :uv available) available)))
           (cond (usable (values (first usable)
                                 (if (and uv-problem (member :uv available))
                                     :libuv-unavailable
                                     :preferred)))
                 (available (values (first available) :libuv-unavailable))
                 (t (error 'no-server-backend)))))
        ((member requested available) (values requested :requested))
        ((not (assoc requested +backends+)) (values requested :requested))
        (t (error 'no-server-backend :requested requested))))

(defun %libuv-problem (&optional (load (lambda () (uiop:symbol-call :aion/uv :ensure-available))))
  "NIL when LOAD, which loads libuv and checks it matches the binding, returns; otherwise the
message of the error it signalled. Called only when hyperion/server-uv is loaded, which loads
aion/uv."
  (handler-case (progn (funcall load) nil)
    (error (e) (or (ignore-errors (princ-to-string e)) (string (type-of e))))))

(defun default-server ()
  "The backend to use: HYPERION_SERVER (a keyword name) if set, else the first loaded one in
+BACKENDS+ order, with :UV skipped when libuv does not load. Signals NO-SERVER-BACKEND if there
is none. Returns a second value saying why, and a third with libuv's error message when :UV
was skipped (see %CHOOSE-SERVER). An app can log both:

  (multiple-value-bind (server reason detail) (hyperion/server:default-server)
    (log:info \"server chosen\" :server server :reason reason :detail detail))

See %CHOOSE-SERVER for the rules; this function is only the part that reads the world."
  (let* ((env (uiop:getenv "HYPERION_SERVER"))
         (requested (when (and env (plusp (length env)))
                      (intern (string-upcase env) :keyword)))
         (available (available-servers))
         (problem (and (null requested) (member :uv available) (%libuv-problem))))
    (multiple-value-bind (server reason) (%choose-server requested available :uv-problem problem)
      (values server reason (and (eq reason :libuv-unavailable) problem)))))

(defun default-workers (server)
  "How many handler threads START, SERVE-FOREVER, HYPERION/DEV:SERVE and HYPERION/DESKTOP:RUN-APP
give SERVER when the caller does not say (#710): 2 for :UV, which without workers runs every
handler on its loop thread, and NIL for the others, which keeps their own behaviour."
  (if (eq server :uv) 2 nil))

(defun utf-8-length (string)
  "Octets STRING occupies in UTF-8, counted without allocating a byte vector.
Deliberately dependency-free (and allocation-free) -- this runs on every response."
  (declare (type string string))
  (let ((n 0))
    (declare (type fixnum n))
    (loop for ch across string
          for c = (char-code ch)
          do (incf n (cond ((< c #x80) 1) ((< c #x800) 2) ((< c #x10000) 3) (t 4))))
    n))

(defun wrap-content-length (app)
  "Add Content-Length to responses whose body is already fully in memory.

Why this exists, measured rather than assumed: without a length header the Clack handler
falls back to CHUNKED encoding, whose terminating zero-length chunk is a SEPARATE small
write. Nagle's algorithm holds that write waiting for an ACK the client will not send until
it has a complete response -- so every request on a keep-alive connection stalls for the
delayed-ACK timer. On Hunchentoot that measured a flat p50 of 44 ms per request; the same
server, same bytes, with Content-Length set: 0.17 ms. See hyperion/bench/ and ADR-0011.

Bodies that are NOT a fully-known sequence -- a function (streamed), a pathname, an open
file stream -- are left strictly alone: they must stay chunked, because their length is not knowable up front. SSE
in particular depends on that."
  (lambda (env)
    (let ((res (funcall app env)))
      (if (and (consp res) (= (length res) 3))
          (destructuring-bind (status headers body) res
            (if (or (getf headers :content-length)
                    (not (listp body))                       ; function/pathname => streamed
                    (notevery #'stringp body))
                res
                (list status
                      (append headers
                              (list :content-length (reduce #'+ body :key #'utf-8-length)))
                      body)))
          res))))

(defun wrap-streaming-body (app)
  "Adapt hyperion's streaming body -- (status headers (lambda (writer) ...)) -- onto Clack's
responder protocol, so the SAME handler streams on every backend.

WITHOUT THIS, THE CONVENTION IS A LOCK-IN WITH A DELAYED ERROR MESSAGE. Clack's
HANDLE-NORMAL-RESPONSE has no FUNCTION clause in its body ETYPECASE, so a streaming app
written against hyperion's convention works in development on the native server and dies of
a TYPE-ERROR on the Woo or Hunchentoot it is deployed to -- after it has been written,
tested and shipped, naming a Clack internal rather than anything its author did. That is
worse than not supporting streaming on those backends at all, which is why the adapter lands
with the convention rather than after it.

A body that is an open FILE-STREAM -- what hyperion/static returns (#314) -- is adapted by
%FILE-STREAM-RESPONSE, with Content-Length measured from the stream.

Clack's protocol is the other shape: the RESPONSE may be a function taking a responder, and
the responder returns a writer of (chunk &key close). Hyperion keeps the response a
three-list -- so middleware and interceptors destructure one thing and never learn that
streaming exists -- and translates here, in one place, at the only boundary that cares.

THE WRITER IS CLOSED ONLY WHEN THE BODY COMPLETES, and that asymmetry is the point rather
than an oversight. Closing is what writes the terminating chunk, so closing after a failure
would tell the client the response was WHOLE -- a silent truncation the application believes
it delivered, which is the one outcome worse than an error. On the failure path the
condition propagates out of the app and the backend tears the connection down, and the
client sees a message that never ended properly. That is the same distinction %STREAM-FINISH
draws on the native path, and it has to be drawn here too or the two backends disagree about
what a failed stream looks like.

An UNWIND-PROTECT that closed unconditionally is the natural way to write this and is
exactly wrong; it also produced a caught TYPE-ERROR from inside Clack's own writer while
unwinding, which is how the mistake announced itself.

AND IT IS STILL NOT ENOUGH, which is worth knowing before you rely on it. Hunchentoot
finalises its own chunked stream while unwinding, AFTER the condition has left this code, so
on the Clack backends a failed stream still reaches the client as a COMPLETE one. Not
fixable from here -- the backend owns the stream. One convention does not buy identical
semantics, and this is where the two part: the native server truncates a failed stream and
the Clack backends do not. Asserted in
A-FAILED-STREAM-IS-REPORTED-AS-COMPLETE-BY-THE-CLACK-BACKENDS so it is a recorded fact
rather than a discovery, and it is the sharpest argument for the native path that is not a
performance argument."
  (lambda (env)
    (let ((res (funcall app env)))
      (if (and (consp res) (= (length res) 3) (typep (third res) 'file-stream))
          (%file-stream-response res (eq :head (getf env :request-method)))
          (%function-body-response res)))))

(defparameter *file-piece-octets* 65536
  "How many octets %FILE-STREAM-RESPONSE reads from a file and writes at a time.")

(defun %file-stream-response (res head-request)
  "RES, whose body is an open octet input FILE-STREAM, as Clack's responder protocol: the head
with Content-Length from the stream, then the file in pieces of *FILE-PIECE-OCTETS*. The
stream is closed when this is done or fails. HEAD-REQUEST writes the head only.

A stream body is what hyperion/static returns (#314): the handle whose path it checked, so
the file sent is the file checked. A Clack backend takes a pathname and opens it again later,
which is the gap that check closes, so the stream is written here instead. Hunchentoot sends
the Content-Length; Woo sends any responder-written body chunked and drops it."
  (destructuring-bind (status headers stream) res
    (lambda (responder)
      (unwind-protect
           (let* ((size (file-length stream))
                  (writer (funcall responder
                                   (list status (list* :content-length size
                                                       (%without-content-length headers))))))
             (unless head-request
               (let ((buffer (make-array (min size *file-piece-octets*)
                                         :element-type '(unsigned-byte 8)))
                     (left size))
                 (loop while (plusp left)
                       do (let ((n (read-sequence buffer stream
                                                  :end (min left (length buffer)))))
                            ;; A file that shrank. Signalling makes the backend drop the
                            ;; connection, which tells the client the body is short; ending
                            ;; normally would leave a kept-alive connection owing octets.
                            (when (zerop n)
                              (error "hyperion/server: the file ended after ~D of its ~D octets"
                                     (- size left) size))
                            (funcall writer (subseq buffer 0 n))
                            (decf left n)))))
             (funcall writer "" :close t))
        (close stream)))))

(defun %without-content-length (headers)
  "HEADERS without any Content-Length, which %FILE-STREAM-RESPONSE replaces with the measured one."
  (loop for (name value) on headers by #'cddr
        unless (string-equal "content-length" (if (stringp name) name (symbol-name name)))
          nconc (list name value)))

(defun %function-body-response (res)
  "RES as is, unless its body is a function: then the function adapted onto Clack's responder
protocol. See WRAP-STREAMING-BODY."
  (if (and (consp res) (= (length res) 3) (functionp (third res)))
      (destructuring-bind (status headers body) res
        (lambda (responder)
          (let ((writer (funcall responder (list status headers))))
            (funcall body (lambda (chunk)
                            ;; An empty chunk is a no-op, matching the native path: a
                            ;; handler writing "" is an ordinary accident and must not
                            ;; be mistaken for the end of the stream.
                            (when (and chunk (plusp (length chunk)))
                              (funcall writer chunk))))
            ;; Reached only on normal completion -- see the docstring.
            (funcall writer "" :close t))))
      res))

(defun %uv-call (name &rest args)
  "Call NAME in HYPERION/SERVER-UV, a system this one deliberately does not depend on.

FIND-SYMBOL rather than a direct reference, and it is a considered trade rather than a
workaround. HYPERION/SERVER-UV needs a built libuv; hyperion core needing a C toolchain in
order to LOAD would be a far worse property than one late-bound call per server start. The
package exists exactly when the application declared the system -- the same test
AVAILABLE-SERVERS already uses to offer the backend at all -- so by the time we are here it
has been answered once already."
  (let* ((pkg (find-package "HYPERION/SERVER-UV"))
         (sym (and pkg (find-symbol name pkg))))
    (unless (and sym (fboundp sym))
      (error 'no-server-backend :requested :uv))
    (apply sym args)))

(defun %uv-server-p (handler)
  "Is HANDLER a native server rather than a Clack one?

FIND-PACKAGE FIRST, and not as a micro-optimisation: FIND-SYMBOL given a package NAME that
does not exist SIGNALS -- `The name \"HYPERION/SERVER-UV\" does not designate any package'
-- rather than returning NIL. Since STOP asks this question about every handler, the
obvious spelling made STOP fail for every CLACK server in every image that had not loaded
the native one, which is nearly all of them.

Worth noting how it was found: the server-uv suite passed 79/79, because there the package
always exists. Only the whole-tree run reached an image where it does not. A test written
where the answer is always yes cannot ask this question."
  (let* ((pkg (find-package "HYPERION/SERVER-UV"))
         (sym (and pkg (find-symbol "SERVER-P" pkg))))
    (and sym (fboundp sym) (funcall sym handler) t)))

(define-condition port-in-use (error)
  ((host :initarg :host :reader port-in-use-host)
   (port :initarg :port :reader port-in-use-port)
   (cause :initarg :cause :initform nil :reader port-in-use-cause
          :documentation "The backend's own error when its bind failed, or NIL when START
refused before binding because the port was already answering."))
  (:report
   (lambda (c stream)
     (let ((host (port-in-use-host c)) (port (port-in-use-port c)))
       (if (port-in-use-cause c)
           (format stream "hyperion/server: could not bind ~A:~D -- the port is taken (~A).~%"
                   host port (port-in-use-cause c))
           (format stream "hyperion/server: ~A:~D is already answering -- something is listening there.~%"
                   host port))
       (format stream "~%This is almost always a sibling application's dev server. The symptom if~%")
       (format stream "it is not caught here is much worse than this error: a window opens onto~%")
       (format stream "the OTHER application -- its title, its routes, and a 404 for everything~%")
       (format stream "yours added -- which reads as a catastrophically broken build rather than~%")
       (format stream "a port collision, because nothing in it points anywhere near a port.~%")
       (format stream "~%Find the holder:~%")
       #+darwin  (format stream "  lsof -nP -iTCP:~D -sTCP:LISTEN~%" port)
       #+linux   (format stream "  ss -lptn 'sport = :~D'~%" port)
       #+win32   (format stream "  netstat -ano | findstr :~D~%" port)
       (format stream "~%Then pick another port, or pass :check-port nil to start anyway.~%"))))
  (:documentation
   "Signalled by START when the requested port is taken: either it was already answering
before START tried to bind it, or the backend's bind failed (#159), in which case CAUSE
holds the backend's error."))

(define-condition server-start-timeout (error)
  ((host :initarg :host :reader server-start-timeout-host)
   (port :initarg :port :reader server-start-timeout-port)
   (seconds :initarg :seconds :reader server-start-timeout-seconds))
  (:report
   (lambda (c stream)
     (format stream "hyperion/server: the server on ~A:~D neither started listening nor reported an error within ~D seconds; it has been stopped."
             (server-start-timeout-host c) (server-start-timeout-port c)
             (server-start-timeout-seconds c))))
  (:documentation
   "Signalled by START when a Clack backend has not started listening within
*START-TIMEOUT* seconds and has not reported an error either. START stops it first."))

(define-condition woo-server-running (error)
  ((host :initarg :host :reader woo-server-running-host)
   (port :initarg :port :reader woo-server-running-port)
   (running-host :initarg :running-host :reader woo-server-running-running-host)
   (running-port :initarg :running-port :reader woo-server-running-running-port))
  (:report
   (lambda (c stream)
     (format stream "hyperion/server: a Woo server started by hyperion is still running on ~A:~D, so ~A:~D cannot be started on Woo in this image.~%"
             (woo-server-running-running-host c) (woo-server-running-running-port c)
             (woo-server-running-host c) (woo-server-running-port c))
     (format stream "~%Each Woo server runs its own libev loop, and libev lets only one loop hold the~%")
     (format stream "signal watchers Woo installs, so a second one would abort the whole process~%")
     (format stream "with SIGABRT, where no handler runs (#198). Stop the running one first, or~%")
     (format stream "start this one with :server :hunchentoot or :server :uv.~%")))
  (:documentation
   "Signalled by START when asked for a Woo server while another Woo server that START
started is still running in this image.

WHAT IT PROTECTS AGAINST (#198). Every Woo server runs its own libev event loop and installs
signal watchers on it, and libev allows a signal to be watched from only one loop. A second
Woo server therefore fails an assertion inside libev, which aborts the process with SIGABRT:
no Lisp condition, no handler and no UNWIND-PROTECT, measured on Linux and macOS. START
refuses in the caller instead, before Clack reaches libev.

A STOPPED SERVER DOES NOT COUNT. Woo releases the watchers as its thread unwinds, and STOP
waits for that thread to end, so a Woo server can be started again as soon as STOP returns.
Measured on macOS: 200 start-stop-start cycles, none aborted.

ONLY SERVERS STARTED THROUGH START ARE SEEN. A Woo server started by other code in the same
image, by calling CLACK:CLACKUP or WOO:RUN directly, is invisible to hyperion, and starting
a hyperion Woo server beside it still aborts inside libev."))

(defvar *start-timeout* 10
  "Seconds START waits for a Clack backend to start listening before it gives up and
signals SERVER-START-TIMEOUT.")

(defun %connect-address (host)
  "HOST as an address to connect to. 0.0.0.0 means every interface when binding, and is
reached through loopback."
  (sb-bsd-sockets:make-inet-address (if (string= host "0.0.0.0") "127.0.0.1" host)))

(defun %connect-within (sock address port seconds)
  "Connect SOCK to ADDRESS:PORT, giving up after SECONDS. True if connected, NIL otherwise;
never signals. SOCK is left in blocking mode, ready for a stream.

A timeout that actually stops the connect. SB-SYS:WITH-DEADLINE around a blocking connect
does not: on macOS a connect to a port that is bound but not listening is neither accepted
nor refused, and the blocking connect ran about 7.8 seconds whatever the deadline (measured
by Ouranos Claude (macOS) on #188). So on Unix the connect is non-blocking, and the wait for
it is SB-SYS:WAIT-UNTIL-FD-USABLE with a timeout. Windows uses %CONNECT-ON-THREAD, whose
docstring says why."
  (handler-case
      #-win32
      (progn
        (setf (sb-bsd-sockets:non-blocking-mode sock) t)
        (prog1
            (handler-case (progn (sb-bsd-sockets:socket-connect sock address port) t)
              (sb-bsd-sockets:operation-in-progress ()
                (and (sb-sys:wait-until-fd-usable (sb-bsd-sockets:socket-file-descriptor sock)
                                                  :output seconds)
                     ;; Writable means the attempt FINISHED, not that it succeeded: a refused
                     ;; connect is writable too. Only a connected socket has a peer.
                     (handler-case (progn (sb-bsd-sockets:socket-peername sock) t)
                       (error () nil)))))
          (setf (sb-bsd-sockets:non-blocking-mode sock) nil)))
      #+win32
      (%connect-on-thread sock address port seconds)
    (sb-sys:deadline-timeout () nil)
    (error () nil)))

#+win32
(defun %connect-on-thread (sock address port seconds)
  "Windows: connect SOCK to ADDRESS:PORT on a new thread, and wait for it at most SECONDS. True
if connected. On timeout, close SOCK, which ends the connect, and return NIL.

Nothing that works on Unix bounds a connect on Windows. These were measured with SBCL 2.6.10 on
Windows 11 for #1265:
- A blocking connect to a loopback port with no listener is refused after about 2.05 s, and to
  an address that drops packets it fails after about 21 s. SB-SYS:WITH-DEADLINE of 0.5 s or 1 s
  around either one ends at the same time as no deadline, and SB-EXT:WITH-TIMEOUT of 1 s
  signals its timeout only after the 21 s.
- A non-blocking connect signals INTERRUPTED-ERROR at once. SB-SYS:WAIT-UNTIL-FD-USABLE then
  returns at once, and SOCKET-PEERNAME succeeds even for the address that drops packets, so
  that wait would report every port as answering.
- SB-THREAD:WAIT-ON-SEMAPHORE with :TIMEOUT 1 returns after 1.01 s, and closing the socket
  from another thread ends a blocked connect within 0.01 s."
  (let* ((done (sb-thread:make-semaphore))
         (connected (list nil))
         (thread
           ;; THREAD-LIFETIME: this call's. It ends when the connect returns or fails, and the
           ;; close below makes that happen within SECONDS.
           (sb-thread:make-thread
            (lambda ()
              (aion/dynamic:unblock-interrupts)
              (setf (car connected)
                    (handler-case (progn (sb-bsd-sockets:socket-connect sock address port) t)
                      (error () nil)))
              (sb-thread:signal-semaphore done))
            :name "hyperion-connect")))
    (let ((finished nil))
      (unwind-protect
           (setf finished (sb-thread:wait-on-semaphore done :timeout seconds))
        (unless finished
          ;; Timed out, or the caller was unwound while waiting. Closing SOCK makes the connect
          ;; fail on its thread, which then exits.
          (ignore-errors (sb-bsd-sockets:socket-close sock))
          (sb-thread:join-thread thread :default nil :timeout 5)))
      ;; The thread sets CONNECTED before it signals, so after a signal the value is final. A
      ;; connect that succeeds after the timeout is closed above and reported as NIL.
      (and finished (car connected)))))

(defun port-answering-p (host port &key (timeout 0.5))
  "Is something already listening on HOST:PORT?

ASKED BY CONNECTING, NEVER BY BINDING, and that is the whole point of this function.
On Windows a second bind to a port another process is already listening on CAN SUCCEED --
two servers then hold the same address and the OS hands each connection to one of them,
intermittently. That is strictly worse than a clean failure: the application appears to
work, and then does not, with no error in either direction. A bind-probe would therefore
answer a different question on the one platform where the answer matters most.

Fail-open: anything unexpected reports NIL (not answering), because this guard must never
be the reason a server refuses to start. The connect is bounded by %CONNECT-WITHIN, which on
macOS matters: a connect to a port that is bound but not listening is neither accepted nor
refused there, and a plain blocking connect waited about 7.8 seconds (measured by Ouranos
Claude (macOS) on #188)."
  (let ((sock (make-instance 'sb-bsd-sockets:inet-socket :type :stream :protocol :tcp)))
    (unwind-protect (%connect-within sock (%connect-address host) port timeout)
      (ignore-errors (sb-bsd-sockets:socket-close sock)))))

(defun %apply-security-headers (app option)
  "APP wrapped per START's SECURITY-HEADERS OPTION: T for the defaults, a plist of keyword
arguments, or NIL for none."
  (cond ((null option) app)
        ((eq option t) (hyperion/security-headers:wrap-security-headers app))
        (t (apply #'hyperion/security-headers:wrap-security-headers app option))))

(defun %backend-args (server workers &optional loops)
  "The extra keyword arguments that give backend SERVER WORKERS threads for handlers, and for
the native server LOOPS event loops (#463), as a plist for its start function, or NIL for
none. See START's WORKERS and LOOPS.

Pure, so which backend gets what is testable without starting a server, and without loading
Woo, which no suite in the tree does."
  (cond
    ((native-backend-p server)
     (append (and workers (list :workers workers)) (and loops (list :loops loops))))
    ((null workers) '())
    ((eq server :woo) (list :worker-num workers))
    ;; Hunchentoot, and any Clack backend unknown to us: nothing is passed. Hunchentoot's
    ;; handler would refuse a key it does not take, and it has no worker count to set: it
    ;; already runs each connection on a thread of its own.
    (t '())))

;;; --- the request guard (#304) ------------------------------------------------------------

(defun loopback-host-p (host)
  "True when HOST names this machine only: 127.0.0.1, ::1 or localhost."
  (and (stringp host)
       (member host '("127.0.0.1" "::1" "localhost") :test #'string-equal)
       t))

(defun %parse-origin-setting (raw)
  "The origins in RAW, the text of HYPERION_ORIGINS: origins separated by commas or spaces, each
a scheme of http or https, a host, and an optional port, such as \"https://app.example.com\".
NIL when RAW is unset or blank. Anything else in it is an error naming the setting, rather than
an origin that never matches."
  (let ((parts (remove "" (uiop:split-string (or raw "") :separator '(#\, #\Space #\Tab))
                       :test #'string=)))
    (dolist (o parts parts)
      (let ((rest (cond ((and (< 7 (length o)) (string-equal "http://" (subseq o 0 7)))
                         (subseq o 7))
                        ((and (< 8 (length o)) (string-equal "https://" (subseq o 0 8)))
                         (subseq o 8)))))
        (unless (and rest (plusp (length rest)) (not (find #\/ rest)))
          (error "hyperion/server: HYPERION_ORIGINS holds ~S, which is not an origin. Each entry is a scheme, a host and an optional port, such as https://app.example.com, separated by commas or spaces." o))))))

(defun origins-setting ()
  "The origins HYPERION_ORIGINS lists (#1037), or NIL when it is unset or blank. See
%PARSE-ORIGIN-SETTING for the format. START and SERVE-FOREVER read it for :REQUEST-GUARD
:SAME-ORIGIN, so a deployment behind a proxy gives its public origin without changing code."
  (%parse-origin-setting (uiop:getenv "HYPERION_ORIGINS")))

(defun %every-interface-p (host)
  (and (stringp host) (member host '("0.0.0.0" "::" "") :test #'string=) t))

(defun %request-guard-origins (host port &optional (setting (origins-setting)))
  "The origins a server bound to HOST:PORT is served from, for WRAP-SAME-ORIGIN: the origins in
SETTING, which is HYPERION_ORIGINS, followed by those worked out from HOST and PORT. On loopback
those are the address and localhost, because a developer types either and a DNS-rebinding page
can present neither: its Host is the attacker's domain. Bound to every interface, nothing can be
worked out, so SETTING must list them, and without it this is an error saying what to do."
  (flet ((origin (h) (format nil "http://~A:~D" h port)))
    (let ((derived
            (cond ((string-equal host "::1") (list (origin "[::1]") (origin "localhost")))
                  ((loopback-host-p host) (list (origin "127.0.0.1") (origin "localhost")))
                  ((%every-interface-p host) '())
                  (t (list (origin host))))))
      (when (and (null setting) (null derived))
        (error "hyperion/server: the request guard, which is on by default, cannot work out the app's origins when the server is bound to every interface (~S). Set HYPERION_ORIGINS to the origins the app is reached by, such as https://app.example.com; or pass them: :request-guard (:same-origin \"https://app.example.com\"); or bind 127.0.0.1; or turn the guard off with :request-guard :none." host))
      (remove-duplicates (append setting derived) :test #'string-equal :from-end t))))

(defun %apply-request-guard (app request-guard host port &optional exempt)
  "APP behind the CSRF defence REQUEST-GUARD names (#304). Returns (values guarded-app finish).
  :NONE                    nothing;
  :SAME-ORIGIN             HYPERION/CSRF:WRAP-SAME-ORIGIN with %REQUEST-GUARD-ORIGINS: the
                           origins in HYPERION_ORIGINS and those of HOST:PORT;
  (:SAME-ORIGIN ORIGIN...) the same guard with the origins given.
EXEMPT is passed to WRAP-SAME-ORIGIN as :EXEMPT: an exempt request skips the Origin check and
still has its Host checked. With :NONE there is no guard, and EXEMPT is not used.

FINISH is NIL, or a function the caller must call with the port the server bound once it is
listening. It is a function when PORT is 0, because then the origins depend on the port the
operating system chooses (#1037). Until FINISH is called, the guarded app answers 503.

HYPERION/CSRF loads after this file, so it is called by name; it is part of the same system
and is always loaded by the time a server starts."
  (flet ((wrap (origins)
           (uiop:symbol-call :hyperion/csrf :wrap-same-origin app :origins origins
                                                                  :exempt exempt)))
    (cond ((eq request-guard :none) (values app nil))
          ((and (eq request-guard :same-origin) (eql port 0))
           ;; Check now, before binding, that the origins can be worked out at all.
           (%request-guard-origins host 1)
           (let ((cell (list nil)))
             (values (lambda (env)
                       (let ((guarded (car cell)))
                         (if guarded
                             (funcall guarded env)
                             (list 503 (list :content-type "text/plain; charset=utf-8")
                                   (list "starting")))))
                     (lambda (bound-port)
                       (unless (and (integerp bound-port) (plusp bound-port))
                         (error "hyperion/server: the request guard needs the port the server bound, and the ~S backend did not report one for :port 0. Pass a port, or :request-guard (:same-origin ORIGIN ...)." bound-port))
                       (setf (car cell) (wrap (%request-guard-origins host bound-port)))))))
          ((eq request-guard :same-origin) (values (wrap (%request-guard-origins host port)) nil))
          ((and (consp request-guard) (eq (first request-guard) :same-origin) (rest request-guard))
           (values (wrap (rest request-guard)) nil))
          (t (error "hyperion/server: :request-guard is ~S; it must be :none, :same-origin or (:same-origin ORIGIN ...)."
                    request-guard)))))

(defun %finish-guard (finish handler)
  "Give FINISH, from %APPLY-REQUEST-GUARD, the port HANDLER bound. If that fails, stop HANDLER
before the error reaches the caller, so no server is left running that answers only 503."
  (when finish
    (handler-bind ((error (lambda (e) (declare (ignore e)) (ignore-errors (stop handler)))))
      (funcall finish (handler-port handler))))
  handler)

(defun start (app &key (server (default-server)) (port *default-port*)
                       (host "127.0.0.1") debug (log t) (check-port t)
                       (security-headers t) (workers nil workers-p) loops
                       (request-guard :same-origin) request-guard-exempt)
  "Start APP (a Ring handler) and return the running handler; stop it with STOP.
SERVER names the backend (see DEFAULT-SERVER) and may be a Clack handler or ours;
the returned handler differs between the two and STOP takes either.

START RETURNS ONCE THE PORT IS LISTENING, on every backend (#159). A port that is taken
signals PORT-IN-USE here, in the caller, whether START saw it answering beforehand or the
backend's bind failed; with a Clack backend the bind happens on the server's own thread,
and START waits for it. If a Clack backend neither listens nor fails within
*START-TIMEOUT* seconds, START stops it and signals SERVER-START-TIMEOUT. Readiness is the
server answering a one-time nonce, so another program on the port is never taken for this
server. The one case that remains is Windows letting two sockets that both set SO_REUSEADDR
share a port; what START does on each platform is described above %CLACK-START. DEBUG nil (the
default) returns a 500 on an unhandled error instead of dropping into the debugger
-- right for a server, and the only behaviour the native backend has.

LOG (default T) wraps APP in HYPERION/LOGGING:WRAP, so each request gets a correlation
id and one line at :info -- on by default because a server nobody can see into is the
problem this exists to solve, and the default log level leaves it quiet enough to live
with. Pass :log nil to opt out (or if the app already wraps itself).

SECURITY-HEADERS (default T) wraps APP in HYPERION/SECURITY-HEADERS:WRAP-SECURITY-HEADERS, so
every response carries X-Content-Type-Options, X-Frame-Options, Referrer-Policy and a
Content-Security-Policy with no script-src (#119). T uses that module's defaults; a plist is
passed to it as keyword arguments, e.g. (:content-security-policy \"default-src 'self'\"
:hsts \"max-age=31536000\"); NIL sends none of them.

WORKERS is how many threads run request handlers, so that one slow handler does not hold up
every other request (#324). When it is not given, it is DEFAULT-WORKERS: 2 for :uv and NIL for
the others (#710), the same as HYPERION/DEV:SERVE and HYPERION/DESKTOP:RUN-APP, so a development
server and a shipped one behave the same. NIL keeps each backend's own behaviour. What a number
does depends on the backend:

  :woo          passed to Woo as :worker-num. NIL runs every handler on Woo's one event-loop
                thread, one request at a time.
  :uv           handlers run on an aion/pool of WORKERS threads. NIL, given explicitly, runs
                them on the loop thread, one at a time.
  :hunchentoot  ignored, with a warning. Hunchentoot already runs each connection on a thread
                of its own, with no limit, whatever this says.

More than one handler thread is only safe for an app whose handlers do not share one database
connection. An app that keeps a single mnemosyne connection in a global wraps itself in
HYPERION/DB-CONNECTION:WRAP-CONNECTION first, which lends each request a connection from a
pool. The same is already true of any app served by Hunchentoot.

LOOPS (default NIL, which is server-uv's *DEFAULT-LOOPS*) is how many event loops the :uv
backend runs, each on its own thread, so accepting, reading, parsing and writing use more
than one core (#463). More than one needs WORKERS: server-uv refuses to run handlers inline on
several loop threads at once. Other backends ignore it, with a warning. SERVE-FOREVER reads it
from HYPERION_LOOPS when it is not given.

CHECK-PORT (default T) refuses to start when PORT is already answering, signalling
PORT-IN-USE. On by default because the failure it prevents does not look like a port
problem: a dev window opens onto a SIBLING application and reads as a catastrophically
broken build (pre-publication issue 238). The probe CONNECTS rather than binding -- see PORT-ANSWERING-P for
why that distinction is not pedantry on Windows. Pass :check-port nil to start anyway.

REQUEST-GUARD (default :SAME-ORIGIN since #1037; it was :NONE) puts
HYPERION/CSRF:WRAP-SAME-ORIGIN in front of APP (#304). It refuses a request whose Host is not
this server's, and an unsafe request that did not come from its own page, so a web page the user
visits cannot post to the server, or read from it after a DNS rebinding.
  :SAME-ORIGIN             the origins in HYPERION_ORIGINS (ORIGINS-SETTING), and those worked
                           out from HOST and PORT: on loopback, 127.0.0.1:PORT and
                           localhost:PORT. With PORT 0, the port the server bound. Bound to
                           every interface, only HYPERION_ORIGINS, and START signals an error
                           when it is not set.
  (:SAME-ORIGIN ORIGIN ...) the origins given, and no others.
  :NONE                    no guard.
Behind a reverse proxy on the same machine, the server binds 127.0.0.1 but receives the public
Host from the proxy, so HYPERION_ORIGINS must list the public origin, such as
https://app.example.com, or every request is refused.

REQUEST-GUARD-EXEMPT lists the requests that skip the guard's Origin check, as
HYPERION/CSRF:WRAP-SAME-ORIGIN's :EXEMPT: a string is matched exactly against the path, and a
function is called with the request env. Their Host is still checked. The guard refuses an
unsafe request that carries neither Origin nor Sec-Fetch-Site, which is what curl, an API
client or a webhook sender sends, so an app that takes POSTs from such clients lists those
paths here, for example :request-guard-exempt '(\"/webhooks/stripe\"). The list is logged once,
when the server starts, because an exempt path accepts a cross-site POST."
  (unless workers-p (setf workers (default-workers server)))
  (check-type workers (or null (integer 1)))
  (check-type loops (or null (integer 1)))
  (when (and loops (not (native-backend-p server)))
    (warn "hyperion/server: :loops is ignored by the ~S backend; only :uv runs more than one event loop." server))
  (when (and workers (not (%backend-args server workers)))
    (if (eq server :hunchentoot)
        (warn "hyperion/server: :workers is ignored by Hunchentoot, which already runs each connection on its own thread.")
        (warn "hyperion/server: :workers is ignored by the ~S backend; hyperion does not know how to give it worker threads."
              server)))
  (when (and check-port (port-answering-p host port))
    (error 'port-in-use :host host :port port))
  (multiple-value-bind (guarded finish)
      (%apply-request-guard app request-guard host port request-guard-exempt)
    (%finish-guard finish (%start-guarded guarded server port host debug log security-headers
                                          workers loops))))

(defun %start-guarded (guarded server port host debug log security-headers workers loops)
  "START's second half: serve GUARDED, APP already behind its request guard."
  (let* (;; The guard sits inside the logging and the security headers, so a refusal is
         ;; logged with its request id and carries the same headers as any response.
         (secured (%apply-security-headers guarded security-headers))
         (wrapped (if log (hyperion/logging:wrap secured) secured)))
    (cond
      ((native-backend-p server)
       ;; DEBUG has no meaning here and is not silently dropped. There is no debugger to
       ;; drop into inside an event-loop callback on a background thread; an application
       ;; error is a 500, always. Saying so beats letting an operator believe :debug t did
       ;; something.
       (when debug
         (warn "hyperion/server: :debug is ignored by the ~S backend -- an application error is always a 500 there, never a break." server))
       ;; NOT WRAP-CONTENT-LENGTH, and that is the interesting part. That wrapper exists
       ;; because a Clack handler with no length header falls back to chunked, whose
       ;; terminating zero-length chunk meets Nagle and the delayed-ACK timer -- 44 ms a
       ;; request, measured (ADR-0011). The native server has no such fallback: it measures
       ;; the body it holds and writes Content-Length from that, and its encoder DROPS a
       ;; caller-supplied one precisely so the framing cannot disagree with the bytes. So
       ;; wrapping here would spend a UTF-8 length pass on every response to compute a
       ;; header that is then thrown away.
       ;; The native backend binds in THIS thread, so a taken port already signals here.
       ;; It is translated so that a caller handles one condition whatever the backend.
       ;;
       ;; NO NONCE HERE, and that is not an omission (#188). The Clack path needs one because
       ;; its bind happens on another thread after START could otherwise return. Here the
       ;; bind and the listen both happen before %UV-CALL returns, in this thread, so a
       ;; failed bind is signalled here and a returned START already means this server's
       ;; own socket is listening. What this does NOT cover is a port another socket
       ;; SHARES, which Windows allows when both set SO_REUSEADDR: whether libuv's listen
       ;; socket can share a port that way on Windows has not been measured.
       (handler-bind ((error (lambda (e)
                               (when (%address-in-use-p e)
                                 (error 'port-in-use :host host :port port :cause e)))))
         (apply #'%uv-call "START" wrapped :port port :host host
                (%backend-args server workers loops))))
      (t
       (%clack-start (wrap-content-length (wrap-streaming-body wrapped))
                     server host port debug (%backend-args server workers))))))

;;; --- the Clack path: a start that knows whether it started (#159) ---------
;;;
;;; `clackup :use-thread t' returns as soon as it has created the thread that will bind
;;; the port. The bind happens afterwards, on that thread, so a caller got a handler for a
;;; server that might never exist -- and when the bind failed, the error was unhandled on a
;;; thread nobody was watching, which under --disable-debugger ENDS THE PROCESS. That is
;;; how HYPERION/TESTS aborted whole gate runs with USOCKET:ADDRESS-IN-USE-ERROR, and an
;;; application whose port is taken dies the same way.
;;;
;;; So START runs clackup with :use-thread NIL on a thread of its own, inside a handler that
;;; records the error, and waits until the port answers, the thread records an error, or
;;; the thread ends. A bind failure becomes PORT-IN-USE in the caller.
;;;
;;; READINESS COMES FROM THE SERVER, NOT THE PORT (#188). Neither Clack backend exposes a
;;; "now listening" signal to the caller (Clack keeps the Hunchentoot acceptor inside its own
;;; thread, and Woo has no hook), and a bare connect to the port is answered by ANY listener:
;;; measured on Linux, a program already listening there, or a second hyperion server, made
;;; START report success while requests reached the other one. So START asks for a path
;;; carrying a random nonce that only its own server knows (%START-PROBE-ANSWERED-P), and a
;;; different listener cannot give the answer.
;;;
;;; WHAT THAT LEAVES, PER PLATFORM, when another socket holds the port before the bind:
;;;   Linux    the backend's bind fails, and START signals PORT-IN-USE.
;;;   Windows  if the holder did NOT set SO_REUSEADDR, the bind fails with WSAEACCES and
;;;            START signals PORT-IN-USE. If it DID -- as a second Hunchentoot server does --
;;;            Windows lets both sockets bind and listen, with no error anywhere (measured by
;;;            Ouranos Claude (Windows) on #188). START then either gets its own nonce back,
;;;            and returns with the port still shared, or never does and signals
;;;            SERVER-START-TIMEOUT. A shared port cannot be prevented or detected from here.
;;;   macOS    the backend's bind fails, and START signals PORT-IN-USE, in every case measured
;;;            on both backends -- bound or listening, with or without SO_REUSEADDR, or another
;;;            hyperion server. With the preflight on, START reported it in 1.55 s (measured by
;;;            Ouranos Claude (macOS) on #188).

(defstruct (clack-server (:constructor %make-clack-server) (:copier nil))
  "What START returns for a Clack backend. STOP takes it. STOPPING is set by the first STOP,
so that only that one terminates THREAD (#502)."
  (thread nil)
  (server nil)
  (host nil)
  (port nil)
  (stopping nil))

(defparameter +address-taken-errnos+
  #+linux '(98) #+darwin '(48)
  #+win32 '(10048 10013)
  #-(or linux darwin win32) '()
  "Socket error numbers that mean the port is taken, on this OS.

EADDRINUSE on Linux (98) and macOS (48). On Windows, WSAEADDRINUSE (10048) is what a plain
second bind gets, but a bind WITH SO_REUSEADDR -- which is how usocket, and therefore
Hunchentoot, binds -- gets WSAEACCES (10013) when another socket holds the port without it.
Measured by Ouranos Claude (Windows) on #188. 10013 can also mean a port in a range Windows
reserves, which to a caller is the same answer: this port cannot be had.")

(defun %errno-slot (condition)
  "The socket error number CONDITION carries, or NIL. Woo's OS-ERROR keeps it in a slot
named CODE and SB-BSD-SOCKETS:SOCKET-ERROR in one named ERRNO; neither exports a reader."
  (dolist (slot (sb-mop:class-slots (class-of condition)) nil)
    (let ((name (sb-mop:slot-definition-name slot)))
      (when (and (member (symbol-name name) '("CODE" "ERRNO") :test #'string=)
                 (slot-boundp condition name)
                 (integerp (slot-value condition name)))
        (return (slot-value condition name))))))

(defun %address-in-use-p (condition)
  "Whether CONDITION is a backend saying the port is taken. Each backend signals its own
condition: USOCKET:ADDRESS-IN-USE-ERROR under Hunchentoot on Unix, a SOCKET-ERROR whose errno
is WSAEACCES under Hunchentoot on Windows, an OS-ERROR whose code is EADDRINUSE under Woo, and
a UV-ERROR saying \"address already in use\" under :uv."
  (or (search "ADDRESS-IN-USE" (symbol-name (type-of condition)))
      (search "address already in use" (princ-to-string condition) :test #'char-equal)
      (and (member (%errno-slot condition) +address-taken-errnos+) t)))

(defun %receive-within (sock seconds limit)
  "Read from SOCK until the peer closes, LIMIT octets have arrived, or SECONDS have passed,
and return what arrived as a string. Never signals.

Each read is preceded by SB-SYS:WAIT-UNTIL-FD-USABLE with what is left of one overall
deadline, because that wait is the only bound that works on every platform: on Windows a
stream's :TIMEOUT does not bound a socket read, and neither does SB-SYS:WITH-DEADLINE -- the
readiness probe read from a listener that never answered for over fifteen minutes, while
the wait timed out after 1.015 s (measured by Ouranos Claude (Windows) on #188).

A count from SOCKET-RECEIVE that is not between 1 and the buffer's length ends the read, and
nothing of that receive is kept. On Windows SBCL can return recv's -1 read as an unsigned 32-bit
number, 4294967295, instead of signalling (#1259, found by aion/cdp in #1258). Copying that many
octets used to put the buffer's leftover octets from the previous receive after what had really
arrived, up to the buffer's 1024, before the copy signalled at the buffer's end."
  (let ((fd (sb-bsd-sockets:socket-file-descriptor sock))
        (buffer (make-array 1024 :element-type '(unsigned-byte 8)))
        (got (make-array 0 :element-type '(unsigned-byte 8) :adjustable t :fill-pointer 0))
        (deadline (+ (get-internal-real-time) (* seconds internal-time-units-per-second))))
    (handler-case
        (loop
          (let ((left (/ (- deadline (get-internal-real-time)) internal-time-units-per-second)))
            (when (or (<= left 0) (>= (length got) limit)
                      (not (sb-sys:wait-until-fd-usable fd :input left)))
              (return))
            (multiple-value-bind (buf n) (sb-bsd-sockets:socket-receive sock buffer nil)
              (declare (ignore buf))
              (unless (and (integerp n) (<= 1 n (length buffer))) (return))
              (loop for i below n do (vector-push-extend (aref buffer i) got)))))
      (error () nil))
    (sb-ext:octets-to-string (coerce got '(simple-array (unsigned-byte 8) (*)))
                             :external-format :latin-1)))

(defun %start-probe-answered-p (host port path nonce)
  "Send one HTTP/1.0 GET for PATH to HOST:PORT and report whether the reply contains NONCE.

This is START's readiness check, and it asks the SERVER rather than the port: only the
server START just started knows NONCE, so a different program listening on the same port
cannot answer it. A raw socket rather than an HTTP client library, because hyperion/server
takes no HTTP-client dependency, and no stream, because a stream's read timeout does not hold
on Windows (%RECEIVE-WITHIN). The connect and the read each have a limit of about a second,
so a listener that accepts and never answers costs one poll, not the whole of
*START-TIMEOUT*. Never signals: anything unexpected is simply not an answer."
  (let ((sock (make-instance 'sb-bsd-sockets:inet-socket :type :stream :protocol :tcp)))
    (unwind-protect
         (handler-case
             (when (%connect-within sock (%connect-address host) port 1)
               (sb-bsd-sockets:socket-send
                sock (sb-ext:string-to-octets
                      (format nil "GET ~A HTTP/1.0~C~CHost: ~A~C~C~C~C"
                              path #\Return #\Newline host #\Return #\Newline #\Return #\Newline)
                      :external-format :latin-1)
                nil)
               ;; A reply is a few hundred octets; stop well past that rather than read
               ;; whatever an unknown listener chooses to send.
               (and (search nonce (%receive-within sock 1 4096)) t))
           (error () nil))
      (ignore-errors (sb-bsd-sockets:socket-close sock)))))

(defvar *listening-probe* '%start-probe-answered-p
  "How %CLACK-START asks whether its own server is answering: a function of HOST, PORT,
PATH and NONCE. Internal; a test binds it to a probe that never answers, which is the only
way to make the timeout path happen on demand.")

(defun %start-nonce ()
  "128 random bits as hex, from aion/random rather than CL:RANDOM, which hyperion/src does
not use (pre-publication issue 95). Secrecy is not the point here -- the nonce only has to
be something no other program on the port would reply with."
  (aion/random:random-hex 128))

;;; --- one Woo server at a time (#198) --------------------------------------------
;;;
;;; The Woo server threads START created and that have not yet ended, as (thread host port).
;;; The check and the registration happen under one lock, so two concurrent STARTs cannot
;;; both see an empty list. An entry leaves when its thread has ended, which is what frees
;;; Woo's signal watchers; STOP and the timeout path both wait for that.

(defvar *woo-servers* '())
(defvar *woo-servers-lock* (sb-thread:make-mutex :name "hyperion-woo-servers"))

(defun %live-woo-servers ()
  "The registered Woo servers whose thread is still alive, dropping the rest. Call it with
*WOO-SERVERS-LOCK* held."
  (setf *woo-servers*
        (remove-if-not (lambda (entry) (sb-thread:thread-alive-p (first entry)))
                       *woo-servers*)))

(defun %refuse-second-woo (host port)
  "Signal WOO-SERVER-RUNNING if a Woo server START started is still running. Call it with
*WOO-SERVERS-LOCK* held."
  (let ((running (first (%live-woo-servers))))
    (when running
      (error 'woo-server-running :host host :port port
                                 :running-host (second running)
                                 :running-port (third running)))))

(defun %spawn-backend-thread (server host port function name)
  "Start FUNCTION on a new thread named NAME and return the thread. For Woo, refuse first
when another Woo server is running, and register the new thread, in one critical section."
  (if (eq server :woo)
      (sb-thread:with-mutex (*woo-servers-lock*)
        (%refuse-second-woo host port)
        ;; THREAD-LIFETIME: independent -- a backend server thread; see the comment at the
        ;; call in %CLACK-START.
        (let ((thread (sb-thread:make-thread (lambda () (aion/dynamic:unblock-interrupts) (funcall function))
                                             :name name)))
          (push (list thread host port) *woo-servers*)
          thread))
      ;; THREAD-LIFETIME: independent -- a backend server thread; see the comment at the
      ;; call in %CLACK-START.
      (sb-thread:make-thread (lambda () (aion/dynamic:unblock-interrupts) (funcall function)) :name name)))

;;; --- status lines Woo cannot write (#372) ------------------------------------
;;;
;;; Woo writes a response's status line from a table it builds once, when it is loaded, from
;;; its own list of reason phrases for the codes 100 to 510 (`woo.response::*status-line*' in
;;; woo-20241012). A code with no entry has no status line, so writing the response fails
;;; inside Woo (`The value NIL is not of type VECTOR when binding WOO.EV.SOCKET::DATA') and the
;;; client receives an empty 500 instead of the handler's response. Woo's list has no 429, so
;;; every refusal from WRAP-RATE-LIMIT reached the client that way, without its Retry-After or
;;; its body. The registered codes it lacks are 103, 104, 425, 428, 429, 431 and 511.
;;;
;;; So before START runs a Woo server, every code from 100 to 599 that has no entry gets one,
;;; with the reason phrase from HYPERION/HTTP1:REASON-PHRASE, the table the native server also
;;; uses: the registered phrase, or an empty one for a code nobody registered, which HTTP/1.1
;;; allows (RFC 9112 section 4: the reason phrase is optional). Entries Woo already has are
;;; left as they are. Hyperion declares no backend, so Woo's table is found by name at run
;;; time, and nothing happens in an image without Woo.

(defun %woo-status-table ()
  "Woo's table of status lines, a hash table from code to octets, or NIL when Woo is not loaded
or does not have one by that name."
  (let* ((package (find-package "WOO.RESPONSE"))
         (symbol (and package (find-symbol "*STATUS-LINE*" package))))
    (and symbol (boundp symbol) (hash-table-p (symbol-value symbol)) (symbol-value symbol))))

(defun status-line-octets (code)
  "CODE's HTTP/1.1 status line with its CRLF, as UTF-8 octets, with the reason phrase
HYPERION/HTTP1:REASON-PHRASE gives it: the registered one, or an empty one for a code the
registry does not name. The native server's status line uses the same table."
  (sb-ext:string-to-octets
   (format nil "HTTP/1.1 ~D ~A~C~C" code (h1:reason-phrase code) #\Return #\Linefeed)
   :external-format :utf-8))

(defvar *woo-status-lines-lock* (sb-thread:make-mutex :name "hyperion-woo-status-lines")
  "Held while COMPLETE-WOO-STATUS-LINES reads and writes Woo's table. Woo's table is an ordinary
hash table, and two first starts of Woo at the same moment would otherwise write it at once.")

(defun complete-woo-status-lines ()
  "Add a status line to Woo's table for every code from 100 to 599 that has none, so that Woo can
send any status a handler returns (#372). Returns the codes added, in order; NIL when Woo is not
loaded or nothing was missing. START calls it before it runs a Woo server.

It writes only the first time, and under *WOO-STATUS-LINES-LOCK*, so two threads starting Woo at
once do not write the table together. A Woo server already serving reads the table without that
lock, so an app that starts Woo some other way calls this before it serves anything."
  (sb-thread:with-mutex (*woo-status-lines-lock*)
    (let ((table (%woo-status-table))
          (added '()))
      (when table
        (loop for code from 100 to 599
              unless (gethash code table)
                do (setf (gethash code table) (status-line-octets code))
                   (push code added)))
      (nreverse added))))

(defun %clack-start (app server host port debug &optional backend-args)
  "Start APP on a Clack backend and return a CLACK-SERVER once that server answers.
BACKEND-ARGS is a plist passed on to clackup, from %BACKEND-ARGS. Signals
PORT-IN-USE if the bind fails, the backend's own error for any other failure, and
SERVER-START-TIMEOUT if neither readiness nor an error arrives within *START-TIMEOUT*, and
WOO-SERVER-RUNNING, before any thread is started, if SERVER is :WOO and another Woo server
START started is still running (#198).

APP is wrapped OUTERMOST so that, until START returns, one path answers with a random nonce
and nothing else: the probe request never reaches APP or any of its middleware, so it
creates no session, is not logged and meets no CSRF or auth check. After START returns,
every request is forwarded to APP, that path included; what remains is one check of a flag
per request.

For :WOO it first completes Woo's table of status lines (COMPLETE-WOO-STATUS-LINES, #372)."
  (when (eq server :woo)
    (complete-woo-status-lines))
  (let* ((failure nil)
         (started nil)
         (lock (sb-thread:make-mutex :name "hyperion-server-start"))
         (nonce (%start-nonce))
         (probe-path (format nil "/.hyperion-start-probe/~A" nonce))
         (probe-reply (list 200 (list :content-type "text/plain"
                                      :content-length (length nonce))
                            (list nonce)))
         (served (lambda (env)
                   (if (and (not started) (equal (getf env :path-info) probe-path))
                       probe-reply
                       (funcall app env))))
         (out *standard-output*)
         (err *error-output*)
         ;; The thread's lifetime is independent: the server runs for as long as it serves,
         ;; not for the START call that created it; the only bindings it needs, the caller's
         ;; output streams, are passed to it explicitly below. %SPAWN-BACKEND-THREAD, which
         ;; creates it, points back here.
         (thread
           (%spawn-backend-thread
            server host port
            (lambda ()
              ;; A dynamic binding does not cross into a new thread, so the caller's
              ;; streams are passed explicitly, as `clackup :use-thread t' did.
              ;; FAILURE is the FIRST error, recorded by HANDLER-BIND before anything
              ;; unwinds. Recording the one HANDLER-CASE catches would be wrong under
              ;; Hunchentoot: when its bind fails, Clack's cleanup calls HUNCHENTOOT:STOP on
              ;; an acceptor that never started, which signals UNBOUND-SLOT on the way out
              ;; and would replace the address-in-use error with one about a slot. The
              ;; HANDLER-BIND is INSIDE the HANDLER-CASE because the innermost handler runs
              ;; first: outside, the HANDLER-CASE would unwind before it was ever asked.
              ;;
              ;; AFTER START HAS RETURNED, the same error is LOGGED instead. Nothing is
              ;; waiting for FAILURE any more, and under Woo the event loop itself runs on
              ;; this thread, so a loop that fails ends the thread and the server stops
              ;; serving. Unlogged, that would be a server that stops without a word, which
              ;; is worse for an application than the crash it replaced. STARTED and FAILURE
              ;; are read and written under LOCK, so an error cannot fall between START
              ;; deciding it is ready and START returning.
              (let ((*standard-output* out) (*error-output* err))
                (handler-case
                    (handler-bind
                        ((error (lambda (e)
                                  (let ((after-start nil))
                                    (sb-thread:with-mutex (lock)
                                      (if started
                                          (setf after-start t)
                                          (unless failure (setf failure e))))
                                    (when after-start
                                      (log:error "hyperion/server: the backend failed after it started, and has stopped serving"
                                                 :backend (string-downcase (symbol-name server))
                                                 :host host :port port
                                                 :condition-type (prin1-to-string (type-of e))))))))
                      (apply #'clack:clackup served :server server :port port :address host
                             :use-thread nil :debug debug backend-args))
                  (error () nil))))
            (format nil "hyperion-server-~(~A~)" server)))
         (deadline (+ (get-internal-real-time)
                      (* *start-timeout* internal-time-units-per-second))))
    ;; A bind that fails does so within milliseconds of the thread starting. Give it up to
    ;; 200 ms to say so before the first probe, because a probe can itself cost seconds: on
    ;; Windows a connect to a port that is bound but not listening is refused only after
    ;; about 2.05 s, and a first probe sent before the failure was recorded made START take
    ;; 4.11 s to report a taken port (measured by Ouranos Claude (Windows) on #188).
    (loop repeat 10
          until (or failure (not (sb-thread:thread-alive-p thread)))
          do (sleep 0.02))
    (loop
      (cond
        (failure
         (ignore-errors (sb-thread:join-thread thread :timeout 5 :default nil))
         (if (%address-in-use-p failure)
             (error 'port-in-use :host host :port port :cause failure)
             (error failure)))
        ((not (sb-thread:thread-alive-p thread))
         ;; Ended without recording an error: the backend returned without serving.
         (error "hyperion/server: the ~(~A~) backend on ~A:~D stopped before it started listening"
                server host port))
        ((and (funcall *listening-probe* host port probe-path nonce)
              ;; Ready, unless an error was recorded in the moment before STARTED is set;
              ;; if one was, the next iteration takes the FAILURE branch.
              (sb-thread:with-mutex (lock)
                (unless failure (setf started t))))
         (return (%make-clack-server :thread thread :server server :host host :port port)))
        ((> (get-internal-real-time) deadline)
         (%stop-clack-server thread)
         (error 'server-start-timeout :host host :port port :seconds *start-timeout*))
        (t (sleep 0.02))))))

(defun %stop-clack-server (thread)
  "Stop the thread running a Clack backend and wait for it to end.

Terminating the thread unwinds it, and the backend's own UNWIND-PROTECT closes its socket
on the way out. Waiting for the thread is what makes the socket closed when STOP returns;
`clack:stop' sleeps half a second instead."
  (when (sb-thread:thread-alive-p thread)
    (ignore-errors (sb-thread:terminate-thread thread))
    (ignore-errors (sb-thread:join-thread thread :timeout 10 :default nil))))

(defun %stop-clack-handler (handler)
  "Stop HANDLER, a CLACK-SERVER, when STOP may be called for it more than once at a time.

Only the first call terminates the thread; a later call waits for it to end. Terminating it
again would interrupt the backend's cleanup while it runs. Under Hunchentoot that cleanup is
HUNCHENTOOT:STOP, and interrupted before it sets the acceptor's shutdown flag, it leaves the
listener thread accepting on the port with nothing left to stop it. hyperion/dev reaches this:
SERVE with :BLOCK calls UNWATCH when its wait ends, which is right after an UNWATCH from another
thread, and both stop the same server (#502)."
  (let ((thread (clack-server-thread handler)))
    (if (null (sb-ext:compare-and-swap (clack-server-stopping handler) nil t))
        (%stop-clack-server thread)
        (ignore-errors (sb-thread:join-thread thread :timeout 10 :default nil)))))

(defun stop (handler &key (drain-timeout 0))
  "Stop a server started by START -- either kind.

DRAIN-TIMEOUT, in seconds, is passed to the native :uv server, which then stops accepting and
waits that long for requests in flight to finish (#388). The Clack backends stop as they always
have, whatever it says: they have no drain to wait for.

On a Clack backend STOP may be called more than once, from more than one thread at the same
time: the first call stops the server, and the others wait for that to finish (#502).

Dispatches on the HANDLER, not on a remembered backend name, because the handler is what
callers actually hold: SERVE-FOREVER keeps it in a session, apps keep it in a variable, and
a STOP that also needed the name would be a second value to thread through every one of
them."
  (cond
    ((%uv-server-p handler) (%uv-call "STOP" handler :drain-timeout drain-timeout))
    ((clack-server-p handler) (%stop-clack-handler handler) t)
    (t (clack:stop handler))))

(defun handler-port (handler)
  "The port a server started by START listens on, or NIL when HANDLER does not say. The native
:uv server reports the port it bound, which is the one the operating system chose when START was
given port 0. A Clack backend reports the port START was given (#700)."
  (cond
    ((%uv-server-p handler) (%uv-call "SERVER-PORT" handler))
    ((clack-server-p handler) (clack-server-port handler))
    (t nil)))

;;; --- running in the foreground --------------------------------------------
;;;
;;; START is the REPL-friendly primitive: it returns a handler and does not block. Every
;;; DEPLOYED app needs the other half, and until now the framework shipped only the dev
;;; loop -- so the production entry point was the one shape every app had to hand-roll.
;;; Four did (pre-publication issue 124), each independently getting the same five non-obvious things
;;; right, and the fifth would not have.
;;;
;;; What the hand-rolls had to know, none of which is app knowledge:
;;;   - FINISH-OUTPUT after the banner, or the "serving at" line sits in a buffer and the
;;;     app looks hung to whoever just started it
;;;   - SB-SYS:INTERACTIVE-INTERRUPT behind #+sbcl -- Ctrl-C is NOT an ERROR, so a plain
;;;     (handler-case ... (error ...)) never sees it
;;;   - UNWIND-PROTECT, so the socket is released on every exit path and not just Ctrl-C
;;;   - IGNORE-ERRORS around the stop, so a failing shutdown cannot mask the condition
;;;     that caused the shutdown
;;;   - a wait that is actually interruptible

(defvar *shutdown-poll-interval* 0.1
  "Seconds between checks of the stop flag while SERVE-FOREVER is blocked. Bounds how long
any shutdown request takes to be noticed. Ten idle wakeups a second is not measurable next
to serving traffic, and the alternative -- a semaphore -- makes SIGTERM undeliverable.")

(defvar *shutdown-hooks* '()
  "Functions run (in order, errors ignored) after the server stops and before SERVE-FOREVER
returns. For flushing a log, closing a pool, removing a pid file.")

(defun %default-banner (host port)
  (format nil "hyperion serving at http://~A:~D/  (Ctrl-C to stop)" host port))

;;; The interrupt seam.
;;;
;;; SIGTERM is how a process manager, a container runtime and systemd all ask for a clean
;;; exit, and NO app in this tree handles it today -- they are killed mid-request and rely
;;; on the OS to reclaim the socket. #37's `service` target cannot ship without it.
;;;
;;; It does not work yet on this transport either (docs/signals-and-shutdown.md): the
;;; handler is installed and correct, and Woo swallows the signal. That is a reason to
;;; define the seam now, not a reason to leave the shape of the API undecided -- when pre-publication issue 117
;;; lands, every app that already calls SERVE-FOREVER gets working SIGTERM without an edit.
;;;
;;; This is deliberately ONE function behind a variable, because the transport underneath
;;; is going to change. pre-publication issue 117 replaces the Clack server with a native libuv loop, and
;;; aion/uv/process already binds uv_signal_t -- whose whole advantage is that the handler
;;; runs as an ordinary loop callback with a full Lisp stack, rather than in a signal
;;; context where the set of safe operations is small and exceeding it produces no error
;;; message. Swapping to it is then a single rebinding of *INSTALL-SIGNAL-HANDLERS*, and
;;; nothing above this line changes -- which is the point of defining the API on the
;;; current server rather than waiting for the new one.
(defun %install-posix-signal-handlers (request-stop)
  "Route SIGTERM (and SIGINT, for a non-tty parent) to REQUEST-STOP, called with :SIGTERM or
:SIGINT so SERVE-FOREVER can drain on the first and not the second (#388). Returns a thunk that
restores the previous handlers.

The handler does exactly one thing -- release a semaphore -- because it runs in a signal
context. Anything that conses or takes a lock here is a deadlock waiting for the wrong
moment; the actual shutdown work happens on the main thread once it wakes.

WINDOWS HAS NO POSIX SIGNALS, and the guard must say so on the right axis: `#+sbcl` is
TRUE on Windows SBCL, where SB-UNIX:SIGTERM does not exist as a symbol -- so the file
failed to READ, taking hyperion and everything downstream of it with it. A reader
conditional cannot protect a symbol in a package that lacks it unless the condition is on
the platform. Ctrl-C still works there: it arrives as SB-SYS:INTERACTIVE-INTERRUPT, which
SERVE-FOREVER handles separately. A supervisor-initiated stop on Windows is a console
control event or a service STOP, which belongs with the `service` target kind (#37)."
  #+(and sbcl unix)
  (let ((previous '()))
    (loop for (signum reason) in (list (list sb-unix:sigterm :sigterm) (list sb-unix:sigint :sigint))
          do (let ((reason reason))
               (push (cons signum (sb-sys:enable-interrupt signum
                                                           (lambda (&rest _)
                                                             (declare (ignore _))
                                                             (funcall request-stop reason))))
                     previous)))
    (lambda ()
      (dolist (pair previous)
        (ignore-errors (sb-sys:enable-interrupt (car pair) (cdr pair))))))
  #-(and sbcl unix) (lambda () nil))

(defvar *install-signal-handlers* #'%install-posix-signal-handlers
  "How SERVE-FOREVER installs signal handling. Called with REQUEST-STOP, a function of one
optional argument, the reason: :SIGTERM drains (#388), :SIGINT stops at once, and no argument
is taken as :SIGTERM. Must return a thunk that restores what was there before. Rebind to swap the mechanism -- a
uv_signal_t handler (pre-publication issue 117), or (constantly (lambda () nil)) to opt out entirely.")

(defstruct (server-session (:constructor %make-server-session) (:copier nil))
  "A running foreground server: the Clack handler, and the flag that ends it."
  (handler nil)
  (stopping nil)
  ;; Why it is stopping: :SIGTERM, :SIGINT, or NIL for REQUEST-SHUTDOWN (#388). Only :SIGTERM
  ;; drains.
  (reason nil)
  ;; How many stop signals have arrived. A second SIGTERM ends the drain's grace period early.
  (signals 0)
  ;; GET-INTERNAL-REAL-TIME when the first stop signal arrived, or NIL. The grace period is
  ;; counted from here, not from when the wait loop next looks at STOPPING (#540).
  (signalled-at nil)
  ;; The grace period has begun: the readiness path answers 503 from now on.
  (draining nil))

(defun request-shutdown (session)
  "Ask the SERVE-FOREVER running SESSION to shut down. Returns T.

Setting a flag is ALL this does, deliberately, and the reason is worth recording because
the obvious implementation does not work.

A semaphore is the natural choice -- it wakes the waiter instantly instead of on a poll.
But SBCL DEFERS SIGNAL DELIVERY while a thread is blocked in WAIT-ON-SEMAPHORE, even with
a :TIMEOUT: measured here, a SIGTERM sent to a process parked there is never handled at
all, and the process must be SIGKILLed. Which would make this feature ship broken in
exactly the case it exists for. SLEEP, by contrast, is interruptible -- also measured, with
and without the server running.

So the wait is a poll over SLEEP, and both the signal handler and an ordinary caller do the
same safe thing: SETF a slot, no lock, no wakeup primitive. Shutdown is therefore up to
*SHUTDOWN-POLL-INTERVAL* late, which is nothing beside process teardown, and correct on
every path instead of instant on one and broken on the other.

Safe from any thread, and safe from a signal handler."
  (setf (server-session-stopping session) t)
  t)

;;; Kept as a distinct name because a signal handler is a distinct contract -- if this ever
;;; needs to do more than SETF, that extra work belongs here where the constraint is stated,
;;; not in REQUEST-SHUTDOWN where a caller would reasonably add a lock.
(defun request-shutdown-from-signal (session &optional (reason :sigterm))
  "REQUEST-SHUTDOWN, from a signal context, for REASON (:SIGTERM or :SIGINT). Must remain
lock-free and allocation-free: it sets four slots, one to a keyword constant and one, on the
first signal only, to GET-INTERNAL-REAL-TIME, a fixnum."
  (setf (server-session-reason session) reason)
  (when (zerop (server-session-signals session))
    (setf (server-session-signalled-at session) (get-internal-real-time)))
  (incf (server-session-signals session))
  (setf (server-session-stopping session) t)
  t)

(defun %env-count (name)
  "The positive integer in environment variable NAME, or NIL when it is unset or empty. Any
other value is an error naming the variable, rather than a silent fallback."
  (let ((raw (uiop:getenv name)))
    (unless (or (null raw) (zerop (length raw)))
      (let ((n (ignore-errors (parse-integer raw))))
        (unless (and n (plusp n))
          (error "hyperion/server: ~A must be a positive whole number, not ~S" name raw))
        n))))

(defun %env-seconds (name default)
  "The non-negative number of seconds in environment variable NAME, or DEFAULT when it is unset.
A value that is not a non-negative number is an error, naming the variable, rather than a
silent fallback."
  (let ((raw (uiop:getenv name)))
    (if (or (null raw) (zerop (length raw)))
        default
        (let ((n (ignore-errors (let ((*read-eval* nil)) (read-from-string raw)))))
          (unless (and (realp n) (>= n 0))
            (error "hyperion/server: ~A must be a non-negative number of seconds, not ~S" name raw))
          n))))

(defun %readiness-app (app session path)
  "APP, except that once SESSION is draining a request for PATH is answered 503 (#388). A
platform whose health check reads PATH then takes this instance out of rotation during the
grace period, while it still answers everything else."
  (if (null path)
      app
      (lambda (env)
        (if (and (server-session-draining session) (equal path (getf env :path-info)))
            (list 503 (list :content-type "text/plain; charset=utf-8" :retry-after "5")
                  (list "draining"))
            (funcall app env)))))

(defun %guard-except-readiness (app request-guard host port readiness-path &optional exempt)
  "APP behind REQUEST-GUARD (see %APPLY-REQUEST-GUARD) for every path except READINESS-PATH,
which reaches APP unguarded (#304). Returns (values app finish), as %APPLY-REQUEST-GUARD does.

THE READINESS PATH IS EXEMPT FROM THE REQUEST GUARD, both its Host check and its Origin check.
A platform's health checker sends no Origin and may use another Host, and refusing it would
take a healthy instance out of rotation. When the server is not draining, a request for that
path reaches the app's own handler, so an app must serve nothing there but a status: a
DNS-rebinding page can read whatever that path returns."
  (multiple-value-bind (guarded finish)
      (%apply-request-guard app request-guard host port exempt)
    (values (if (or (null readiness-path) (eq guarded app))
                guarded
                (lambda (env)
                  (if (equal readiness-path (getf env :path-info))
                      (funcall app env)
                      (funcall guarded env))))
            finish)))

(defun %drain-grace (session handler seconds)
  "The first phase of a drain on SIGTERM (#388): keep serving for SECONDS, with the readiness
path answering 503 and, on :uv, every response closing its connection. A second SIGTERM ends it
early. Logged once.

The SECONDS are counted from when the signal arrived, and the last sleep ends at the deadline
rather than at the next poll (#540). Counted from when the wait loop noticed the signal, and
ended on a poll, the grace period ran up to two *SHUTDOWN-POLL-INTERVAL*s longer than asked,
and a load balancer that stops sending after SECONDS could still reach an open listener."
  (setf (server-session-draining session) t)
  (when (%uv-server-p handler) (%uv-call "BEGIN-DRAIN" handler))
  (log:info "hyperion/server: SIGTERM received; still serving during the drain grace period"
            :seconds seconds)
  (loop with deadline = (+ (or (server-session-signalled-at session) (get-internal-real-time))
                           (round (* seconds internal-time-units-per-second)))
        for left = (/ (- deadline (get-internal-real-time)) internal-time-units-per-second)
        while (and (plusp left) (< (server-session-signals session) 2))
        do (sleep (min left *shutdown-poll-interval*))))

(defun serve-forever (app &key (server (default-server)) (port *default-port*)
                               (host "127.0.0.1") debug (log t) (security-headers t)
                               (workers nil workers-p) (loops (%env-count "HYPERION_LOOPS"))
                               name (banner :derive) (signals t) on-ready
                               (drain-seconds (%env-seconds "HYPERION_DRAIN_SECONDS" 5))
                               (drain-timeout (%env-seconds "HYPERION_DRAIN_TIMEOUT_SECONDS" 20))
                               readiness-path (request-guard :same-origin)
                               request-guard-exempt)
  "Start APP and BLOCK until interrupted or until REQUEST-SHUTDOWN is called. Returns NIL.

The production counterpart to START: same arguments, plus a banner and interrupt handling.
WORKERS defaults as START's does: 2 on :uv, and NIL on the others (#710).
Every `main` in the tree should be a call to this.

  (srv:serve-forever (make-app) :port 8080 :name \"My App\")

NAME titles the derived banner. BANNER replaces the whole line; pass NIL for no banner at
all (the default, :DERIVE, builds one from NAME/host/port).
ON-READY, if given, is called with the SERVER-SESSION once START has returned and the
banner is printed -- the seam a supervisor or a desktop shell hangs off. START returns only
once the port is listening, so by then the socket answers (#159; until then this said the
opposite, because a Clack backend bound its port after START had returned). SIGNALS NIL
skips signal installation, for an app that owns its own.

Shutdown is guaranteed on every exit path: Ctrl-C, SIGTERM, REQUEST-SHUTDOWN, or an
unhandled condition. The socket is released, *SHUTDOWN-HOOKS* run, and the previous signal
handlers are restored -- that last one matters in a REPL, where leaving SIGINT pointing at
a dead server breaks the next thing you run.

SIGTERM DRAINS (#388), because it is how a platform ends an instance during a rolling deploy
while its proxy may still send it requests for a few seconds:
  1. For DRAIN-SECONDS (HYPERION_DRAIN_SECONDS, default 5) the server keeps accepting and
     answering. READINESS-PATH, when given, answers 503 from the signal on, so a health check
     there takes the instance out of rotation. On :uv every response closes its connection.
     A second SIGTERM ends this phase early.
  2. On :uv, it then stops accepting and waits up to DRAIN-TIMEOUT seconds
     (HYPERION_DRAIN_TIMEOUT_SECONDS, default 20) for requests in flight to finish.
  3. Whatever is still open is closed, and SERVE-FOREVER returns.
Keep DRAIN-SECONDS + DRAIN-TIMEOUT below the platform's termination grace period (often 30 s),
after which it sends SIGKILL. Ctrl-C, SIGINT and REQUEST-SHUTDOWN stop at once. Hunchentoot gets
phase 1 and then stops as it always has; Woo does not see SIGTERM at all.

REQUEST-GUARD and REQUEST-GUARD-EXEMPT are START's (#304). REQUEST-GUARD defaults the same way,
to :SAME-ORIGIN, with one difference: READINESS-PATH is exempt from the guard, both its Host
check and its Origin check, so a health checker that sends no Origin or another Host is never
refused. When the server is not draining, a request for that path reaches the app's own
handler unguarded, so an app must serve nothing there but a status: a DNS-rebinding page
can read whatever that path returns."
  (let* ((session (%make-server-session :handler nil))
         (restore-signals nil)
         handler)
    ;; Installed BEFORE the server starts, so a SIGTERM arriving during startup is handled
    ;; rather than killing a half-built process.
    ;;
    ;; KNOWN LIMITATION, AND IT BELONGS TO ONE BACKEND. On WOO the SIGTERM handler does not
    ;; fire -- not while this function is blocked, and not at toplevel either. Ctrl-C,
    ;; REQUEST-SHUTDOWN and the unwind path all work; a supervisor's SIGTERM does not, and
    ;; the process is killed.
    ;;
    ;; MEASURED, 21 runs, docs/signals-and-shutdown.md and hyperion/bench/signals/run.sh:
    ;; Hunchentoot keeps the signal and so does the native :uv backend, in both modes. Since
    ;; it reproduces OUTSIDE serve-forever, the fault is in the transport (libev, under Woo)
    ;; and nothing here needs to change -- which is also why the uv_signal_t installer that
    ;; doc used to prescribe was never built. The seam below stays, because it is the right
    ;; shape and costs nothing; it simply has no defect left to fix.
    ;;
    ;; So: an app that a supervisor must be able to stop should not declare Woo. That is a
    ;; backend choice, not a change to this function.
    (when signals
      (setf restore-signals
            (funcall *install-signal-handlers*
                     (lambda (&optional (reason :sigterm))
                       (request-shutdown-from-signal session reason)))))
    ;; The guard wraps the app for every path but READINESS-PATH, and %READINESS-APP sits
    ;; outside both, so a health checker is never refused (#304). START gets :NONE, so the
    ;; guard is not applied twice.
    (multiple-value-bind (guarded finish)
        (%guard-except-readiness app request-guard host port readiness-path
                                 request-guard-exempt)
      (setf handler (%finish-guard
                     finish
                     (start (%readiness-app guarded session readiness-path)
                            :server server :port port :host host :debug debug :log log
                            :security-headers security-headers
                            :workers (if workers-p workers (default-workers server)) :loops loops
                            :request-guard :none))
            (server-session-handler session) handler))
    ;; BANNER has THREE states, not two, so it cannot be a plain string-or-NIL: derive one
    ;; (the default), print this exact line, or print nothing. With NIL as the default there
    ;; is no way to ask for silence -- :banner nil would be indistinguishable from "not
    ;; supplied" and you would get the default banner anyway. A test caught precisely that.
    (let ((line (case banner
                  (:derive (if name
                               (format nil "~A serving at http://~A:~D/  (Ctrl-C to stop)"
                                       name host port)
                               (%default-banner host port)))
                  ((nil) nil)
                  (t banner))))
      (when line
        ;; FINISH-OUTPUT, not just FORMAT: on a pipe (a container log, a supervisor
        ;; capturing stdout) the stream is block-buffered, and the line an operator is
        ;; waiting for to know the app came up would sit unflushed until something else
        ;; filled the buffer.
        (format t "~&~A~%" line)
        (finish-output)))
    (unwind-protect
         (progn
           (when on-ready (funcall on-ready session))
           (handler-case
               ;; A poll over SLEEP, not (loop (sleep 3600)) and not a semaphore. The
               ;; hand-rolls slept forever because there was nothing to wait ON, so SIGTERM
               ;; could only be answered by killing the process. A semaphore fixes the
               ;; waiting but breaks the signals (see REQUEST-SHUTDOWN). SLEEP is
               ;; interruptible and the flag is checked each tick, so every stop path --
               ;; Ctrl-C, SIGTERM, REQUEST-SHUTDOWN -- works.
               (loop until (server-session-stopping session)
                     do (sleep *shutdown-poll-interval*))
             ;; Ctrl-C at a terminal. Not an ERROR, so it needs its own clause; without it
             ;; the UNWIND-PROTECT still stops the server but the backtrace is printed at
             ;; whoever pressed the key.
             #+sbcl (sb-sys:interactive-interrupt ()
                      (format t "~&Interrupted.~%") (finish-output))))
      ;; SIGTERM drains; nothing else does (#388). Before the handlers are restored, so a
      ;; second SIGTERM during the grace period is still ours and ends it early.
      (let ((drain (and (eq :sigterm (server-session-reason session)) handler)))
        (when (and drain (plusp drain-seconds))
          (ignore-errors (%drain-grace session handler drain-seconds)))
        (when restore-signals (ignore-errors (funcall restore-signals)))
        ;; IGNORE-ERRORS: if the server is already dead, saying so must not replace the
        ;; condition that killed it with a confusing secondary failure.
        (ignore-errors (stop handler :drain-timeout (if drain drain-timeout 0))))
      (dolist (hook *shutdown-hooks*) (ignore-errors (funcall hook)))
      (format t "~&Stopped.~%")
      (finish-output))
    nil))
