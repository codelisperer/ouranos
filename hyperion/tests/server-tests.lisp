;;;; server-tests.lisp --- the blocking foreground entry (pre-publication issue 124).
;;;;
;;;; A blocking function is awkward to test by definition: the obvious test starts it and
;;;; then has nothing to do but wait. REQUEST-SHUTDOWN is what makes it tractable -- the
;;;; test runs SERVE-FOREVER on a background thread, exercises the real socket, and ends it
;;;; deterministically. Nothing here sleeps hoping the server came up; it polls for the
;;;; port, so the suite is not slower than it has to be and does not flake on a loaded
;;;; machine.
;;;;
;;;; Helpers are %SRV-prefixed: every *-tests.lisp shares the one HYPERION/TESTS package.

(in-package #:hyperion/tests)

(def-suite server :description "The blocking foreground server entry." :in hyperion)
(in-suite server)

(defun %srv-await (predicate &key (timeout 5) (interval 0.02))
  "Poll PREDICATE until true or TIMEOUT seconds elapse. Returns what it last saw."
  (let ((deadline (+ (get-internal-real-time)
                     (* timeout internal-time-units-per-second))))
    (loop for v = (funcall predicate)
          when v return v
          when (> (get-internal-real-time) deadline) return nil
          do (sleep interval))))

(defun %srv-spawn-serve-forever (out &rest options)
  "Run SERVE-FOREVER on a new thread, printing to OUT, on a candidate port. Returns
(values THREAD PORT SESSION) once ON-READY has fired, or with SESSION NIL if it did not
within 10 seconds.

The port may have been taken since it was chosen (#159). START then signals PORT-IN-USE on
the server's thread, so the handler below catches it THERE -- unhandled on that thread it
would end the whole test image -- and another candidate is tried, up to PORTS:+ATTEMPTS+.
OPTIONS go to SERVE-FOREVER; this helper supplies :PORT, :LOG and :ON-READY."
  (loop for attempt from 1
        do (let* ((port (ports:candidate-port))
                  (ready (sb-thread:make-semaphore :name "test-ready"))
                  (session nil)
                  (failure nil)
                  (thread (sb-thread:make-thread
                           (lambda ()
                             (let ((*standard-output* out))
                               (handler-case
                                   (apply #'srv:serve-forever (%srv-ok-app)
                                          :port port :log nil
                                          :on-ready (lambda (s)
                                                      (setf session s)
                                                      (sb-thread:signal-semaphore ready))
                                          options)
                                 (srv:port-in-use (c)
                                   (setf failure c)
                                   (sb-thread:signal-semaphore ready)))))
                           :name "hyperion-test-server")))
             (sb-thread:wait-on-semaphore ready :timeout 10)
             (cond (session (return (values thread port session)))
                   (failure
                    (sb-thread:join-thread thread :timeout 10 :default nil)
                    (when (>= attempt ports:+attempts+) (error failure)))
                   (t (return (values thread port nil)))))))

(defmacro %srv-with-globals (bindings &body body)
  "Like LET over special variables, but by SETF-and-restore rather than dynamic binding.

SERVE-FOREVER runs on a background thread in these tests, and in SBCL a dynamic binding is
THREAD-LOCAL -- a LET here would be invisible over there, and the server would quietly use
the global value while the test asserted against its own. That is a real trap for any test
that configures a special variable and then exercises it on another thread."
  (let ((saved (loop for (place nil) in bindings collect (gensym))))
    `(let ,(loop for s in saved for (place nil) in bindings collect `(,s ,place))
       (unwind-protect
            (progn ,@(loop for (place value) in bindings collect `(setf ,place ,value))
                   ,@body)
         ,@(loop for s in saved for (place nil) in bindings collect `(setf ,place ,s))))))

(defun %srv-ok-app ()
  (lambda (env) (declare (ignore env))
    (list 200 (list :content-type "text/plain") (list "ok"))))

(defmacro %srv-with-serving ((session-var port-var &rest options) &body body)
  "Run SERVE-FOREVER on a background thread; bind PORT-VAR and the SERVER-SESSION captured
via :on-ready. Shuts down and joins on exit, whatever BODY does."
  (let ((thread (gensym)) (banner (gensym)))
    `(let ((,banner (make-string-output-stream)))
       (multiple-value-bind (,thread ,port-var ,session-var)
           (%srv-spawn-serve-forever ,banner ,@options)
         (unwind-protect
              (progn
                (is-true ,session-var "server never became ready")
                ,@body)
           (when ,session-var (ignore-errors (srv:request-shutdown ,session-var)))
           (ignore-errors (sb-thread:join-thread ,thread :timeout 10))
           ;; AND WAIT FOR THE SOCKET, not just for the thread. Asserted rather than merely
           ;; awaited: a port still accepting ten seconds after shutdown is a leak.
           (is (ports:await-released ,port-var)
               "the port was still accepting after teardown -- the next test's free port is not free"))))))

;;; --- the thing that was missing -------------------------------------------

(test serve-forever-blocks-serves-and-stops-on-request
  ;; The whole point: it does not return while serving, it serves, and asking it to stop
  ;; both returns control AND releases the socket.
  (%srv-with-serving (session port)
    (is (srv:server-session-p session))
    ;; START returns once the port is listening (#159), so this could assert at once. The
    ;; poll is kept because a poll that succeeds immediately costs nothing.
    (is (%srv-await (lambda () (ports:listening-p port)))
        "the server should be accepting connections")
    (srv:request-shutdown session)
    (is (ports:await-released port)
        "the port must be released after shutdown")))

(test the-socket-is-released-even-when-the-body-errors
  ;; UNWIND-PROTECT, not merely a handler on the interrupt. A server that leaks its port on
  ;; an unexpected exit makes the NEXT start fail with "address already in use", which is a
  ;; confusing way to find out about the first failure. ON-READY runs inside the protected
  ;; form, so signalling there exercises exactly that path.
  (let* ((port (ports:candidate-port))
         (thread (sb-thread:make-thread
                  (lambda ()
                    (let ((*standard-output* (make-string-output-stream)))
                      (ignore-errors
                       (srv:serve-forever (%srv-ok-app) :port port :log nil
                                          :on-ready (lambda (s) (declare (ignore s))
                                                      (error "boom"))))))
                  :name "hyperion-test-server-err")))
    (ignore-errors (sb-thread:join-thread thread :timeout 10))
    (is (ports:await-released port)
        "the port must be released even on an unhandled condition")))

(test the-banner-is-printed-and-flushed
  (let ((out (make-string-output-stream)))
    (multiple-value-bind (thread port session)
        (%srv-spawn-serve-forever out :name "Test App")
      (when session (srv:request-shutdown session))
      (ignore-errors (sb-thread:join-thread thread :timeout 10))
      ;; The socket, not just the thread (#159) -- these two teardowns never waited.
      (is (ports:await-released port)
          "the port was still accepting after teardown -- the next test's free port is not free")
      (let ((text (get-output-stream-string out)))
        (is (search "Test App" text) "the NAME should title the banner")
        (is (search (princ-to-string port) text) "the banner should name the port")
        (is (search "Stopped." text) "shutdown should be announced")))))

(test a-nil-banner-prints-nothing-of-its-own
  (let ((out (make-string-output-stream)))
    (multiple-value-bind (thread port session)
        (%srv-spawn-serve-forever out :banner nil)
      (when session (srv:request-shutdown session))
      (ignore-errors (sb-thread:join-thread thread :timeout 10))
      ;; The socket, not just the thread (#159) -- these two teardowns never waited.
      (is (ports:await-released port)
          "the port was still accepting after teardown -- the next test's free port is not free")
      (is (not (search "serving at" (get-output-stream-string out)))))))


;;; --- the control for the teardown guard (#159) ------------------------------

(test the-release-check-reports-a-port-that-is-still-accepting
  "THE CONTROL FOR EVERY TEARDOWN ABOVE. Each one now asserts `ports:await-released', and a
guard that has only ever been seen to pass is indistinguishable from one that cannot fail --
especially this one, whose subject is a race nobody can provoke on demand.

So it is driven the other way: with a server deliberately UP, the check must report NIL rather
than time out into a true. That is deterministic -- no race, no sleep tuned to a machine -- and
it is the only direction of this guard that can be made to happen on purpose."
  (%srv-with-serving (session port)
    (is (srv:server-session-p session))
    (is (%srv-await (lambda () (ports:listening-p port)))
        "the server should be accepting before this asks about release")
    ;; A short timeout on purpose: the question is what it answers while a listener is there,
    ;; and ten seconds of it answering the same thing would only be slower.
    (is (null (ports:await-released port :timeout 0.5))
        "the release check returned true while the port was still accepting")))

;;; --- shutdown hooks --------------------------------------------------------

(test shutdown-hooks-run-after-the-server-stops
  (let ((ran '()))
    (%srv-with-globals ((srv:*shutdown-hooks*
                         (list (lambda () (push :first ran))
                               (lambda () (error "a broken hook"))
                               (lambda () (push :third ran)))))
      (%srv-with-serving (session port)
        (srv:request-shutdown session)
        (%srv-await (lambda () (member :third ran)))))
    ;; a hook that signals must not stop the others -- shutdown is best-effort by design
    (is (member :first ran))
    (is (member :third ran))))

;;; --- the interrupt seam ----------------------------------------------------

(test signal-installation-goes-through-the-seam-and-is-restored
  ;; The seam exists so pre-publication issue 117 can swap uv_signal_t in with one rebinding. Test it as the
  ;; contract it is: called with a thunk, returns a restorer, restorer is invoked.
  (let ((installed 0) (restored 0) (request-stop nil))
    (%srv-with-globals ((srv:*install-signal-handlers*
                         (lambda (thunk)
                           (incf installed)
                           (setf request-stop thunk)
                           (lambda () (incf restored)))))
      (%srv-with-serving (session port)
        (is (= 1 installed) "the seam should be used, not bypassed")
        (is (functionp request-stop) "the seam receives a request-stop thunk")
        ;; and that thunk really does end the server -- this is the SIGTERM path, minus
        ;; the signal
        (funcall request-stop)))
    (is (= 1 restored) "the previous handlers must be restored on exit")))

(test signals-nil-skips-installation-entirely
  (let ((installed 0))
    (%srv-with-globals ((srv:*install-signal-handlers*
                         (lambda (thunk) (declare (ignore thunk))
                           (incf installed) (lambda () nil))))
      (%srv-with-serving (session port :signals nil)
        (srv:request-shutdown session)))
    (is (= 0 installed))))

;;; --- pre-publication issue 238: refuse a port that is already answering ---------------------------
;;;
;;; The collision this prevents does not look like a port problem. A dev window opens onto
;;; a SIBLING application -- its title, its routes, and a 404 for everything yours added --
;;; which reads as a catastrophically broken build, because nothing in the symptom points
;;; anywhere near a port. Two consuming apps independently wrote this same connect-probe
;;; and the same error message, which is the usual sign it belongs one level down.

(defun %listening-socket (port)
  "A real listening socket on PORT, so the probe is tested against the thing it probes."
  (let ((s (make-instance 'sb-bsd-sockets:inet-socket :type :stream :protocol :tcp)))
    (setf (sb-bsd-sockets:sockopt-reuse-address s) t)
    (sb-bsd-sockets:socket-bind s (sb-bsd-sockets:make-inet-address "127.0.0.1") port)
    (sb-bsd-sockets:socket-listen s 5)
    s))

(test port-answering-p-detects-a-listener-and-only-a-listener
  (let* ((port 8899)
         (sock (%listening-socket port)))
    (unwind-protect
         (progn
           (is-true (hyperion/server:port-answering-p "127.0.0.1" port)
                    "a port with a listener on it must read as answering")
           ;; The negative half, on a DIFFERENT port, so the positive result above cannot
           ;; be an artefact of the probe simply always returning true.
           (is-false (hyperion/server:port-answering-p "127.0.0.1" (1+ port))
                     "a port with nothing on it must read as free"))
      (ignore-errors (sb-bsd-sockets:socket-close sock)))))

(defun %unbound-loopback-port ()
  "A loopback port that nothing is bound to: bound once to learn a free number, then closed."
  (let ((s (make-instance 'sb-bsd-sockets:inet-socket :type :stream :protocol :tcp)))
    (unwind-protect
         (progn
           (sb-bsd-sockets:socket-bind s (sb-bsd-sockets:make-inet-address "127.0.0.1") 0)
           (nth-value 1 (sb-bsd-sockets:socket-name s)))
      (sb-bsd-sockets:socket-close s))))

(defun %hyperion-connect-threads ()
  "The live threads %CONNECT-WITHIN started for a connect. Windows only starts them; on Linux and
macOS this is always empty."
  (remove-if-not (lambda (thread) (equal (sb-thread:thread-name thread) "hyperion-connect"))
                 (sb-thread:list-all-threads)))

(defun %seconds-since (start)
  (/ (- (get-internal-real-time) start) internal-time-units-per-second))

(test port-answering-p-on-a-free-port-returns-within-its-timeout
  ;; #1265: on Windows a connect to a loopback port with no listener is refused only after about
  ;; 2.05 s, and SB-SYS:WITH-DEADLINE did not shorten it, so this took 2.05 s with a 0.5 s
  ;; timeout. Every START asks this about a port that is usually free.
  (let ((port (%unbound-loopback-port))
        (start (get-internal-real-time)))
    (is-false (hyperion/server:port-answering-p "127.0.0.1" port :timeout 0.5)
              "a port nothing is bound to reads as free")
    (let ((elapsed (%seconds-since start)))
      (is (< elapsed 1.5) "within about the 0.5 s timeout, not Windows' 2.05 s refusal: ~,2F s"
          elapsed))
    ;; Checked at once, with no wait: the connect's thread must have ended before the call
    ;; returned, not some time after.
    (is (null (%hyperion-connect-threads)) "and the thread that was connecting has ended: ~S"
        (%hyperion-connect-threads))))

(test port-answering-p-unwound-while-waiting-ends-its-connect
  ;; #1265: a caller unwound during the wait, here by an outer deadline, which does interrupt a
  ;; semaphore wait on Windows. The timeout is 5 s, so on Windows the call can only return in
  ;; time through the unwind, and the connect's thread must be gone when it does.
  (let* ((port (%unbound-loopback-port))
         (start (get-internal-real-time))
         (outcome (handler-case
                      (sb-sys:with-deadline (:seconds 0.2)
                        (hyperion/server:port-answering-p "127.0.0.1" port :timeout 5))
                    (sb-sys:deadline-timeout () :outer-deadline)))
         (elapsed (%seconds-since start)))
    (is (null outcome) "it reports the port as not answering: ~S" outcome)
    (is (< elapsed 1.5) "it returned soon after the 0.2 s outer deadline: ~,2F s" elapsed)
    (is (null (%hyperion-connect-threads)) "and the thread that was connecting has ended: ~S"
        (%hyperion-connect-threads))))

(test start-refuses-a-port-that-is-already-answering
  (let* ((port 8898)
         (sock (%listening-socket port)))
    (unwind-protect
         (signals hyperion/server:port-in-use
           (hyperion/server:start (lambda (env) (declare (ignore env))
                                    (list 200 '(:content-type "text/plain") '("x")))
                                  :port port))
      (ignore-errors (sb-bsd-sockets:socket-close sock)))))

(test the-refusal-names-the-address-and-how-to-find-the-holder
  ;; A guard that refuses without saying what to do next just moves the confusion.
  (let ((text (princ-to-string
               (make-condition 'hyperion/server:port-in-use :host "127.0.0.1" :port 8080))))
    (is (search "127.0.0.1" text))
    (is (search "8080" text))
    (is (search "check-port nil" text) "it must name its own escape hatch: ~S" text)))

(test the-preflight-is-overridable
  ;; A caller who knows better -- a test harness, a deliberate second binder -- must be
  ;; able to say so. CHECK-PORT NIL must not consult the probe at all.
  (let* ((port 8897)
         (sock (%listening-socket port)))
    (unwind-protect
         ;; Not asserting a successful start (that needs a backend and would bind for real);
         ;; asserting only that the refusal is NOT what comes back.
         (handler-case
             (progn (hyperion/server:start
                     (lambda (env) (declare (ignore env)) nil)
                     :port port :check-port nil)
                    (is-true t "started without consulting the probe"))
           ;; PORT-IN-USE can now come from the backend's own bind (#159), which is correct
           ;; here: the port IS taken. The preflight's refusal carries no CAUSE; a failed
           ;; bind carries the backend's error. Only the first means the preflight ran.
           (hyperion/server:port-in-use (c)
             (is-true (hyperion/server:port-in-use-cause c)
                      ":check-port nil still ran the preflight"))
           (error () (is-true t "failed for some other reason, which is fine here")))
      (ignore-errors (sb-bsd-sockets:socket-close sock)))))

;;; --- START's Clack path, served without a third-party handler (#373) -------------------
;;;
;;; START has two paths: the native :uv server, called directly, and every other backend,
;;; started through clack:clackup on a thread of START's own (%CLACK-START). The tests below
;;; are about the second path. They used to run it on Hunchentoot, which this suite declared;
;;; since #373 no system in the tree declares a third-party Clack handler.
;;;
;;; hyperion/clack-handler-uv is a Clack handler like any other: clackup finds CLACK.HANDLER.UV
;;; by name and calls its RUN. START sends :uv down its native path only because :UV is in
;;; +NATIVE-BACKENDS+, which is data. So %CLACK-PATH-START binds that list to NIL and starts
;;; :uv, and START then takes the Clack path end to end: WRAP-STREAMING-BODY, the readiness
;;; nonce, the backend thread, and STOP's Clack branch. What it does not cover is anything
;;; particular to Hunchentoot or Woo themselves.

(defun %clack-path-start (app &rest args &key workers &allow-other-keys)
  "START APP through START's Clack path, served by hyperion/clack-handler-uv. ARGS are START's,
without :SERVER. :WORKERS defaults to NIL, so START gives the handler nothing and does not warn."
  (let ((srv::+native-backends+ '()))
    (apply #'srv:start app :server :uv :workers workers
           (uiop:remove-plist-keys '(:server :workers) args))))

(test the-clack-path-helper-really-takes-the-clack-path
  "The control for every test that uses %CLACK-PATH-START: the handler it returns is a Clack
server, and the same call without the binding returns a native one. If this fails, the Clack
path tests below are testing the native server."
  (let ((h (ports:call-with-port (lambda (p) (%clack-path-start (%srv-ok-app) :port p :log nil)))))
    (unwind-protect
         (progn
           (is-true (srv::clack-server-p h) "the Clack path did not return a Clack server")
           (is-false (srv::%uv-server-p h)))
      (srv:stop h)))
  (let ((h (ports:call-with-port
            (lambda (p) (srv:start (%srv-ok-app) :port p :server :uv :log nil :workers nil)))))
    (unwind-protect (is-true (srv::%uv-server-p h) "control: plain START on :uv is native")
      (srv:stop h))))

;;; --- the streaming shim, on a real Clack backend (pre-publication issue 117 M2) ------------------
;;;
;;; THIS IS THE HALF THAT WOULD OTHERWISE GO UNTESTED. hyperion's streaming convention is a
;;; FUNCTION in body position -- (status headers (lambda (writer) ...)) -- and the native
;;; server implements it directly. Clack's protocol is a different shape entirely: the
;;; RESPONSE may be a function taking a responder, which returns the writer. Clack's own
;;; HANDLE-NORMAL-RESPONSE has no FUNCTION clause in its body ETYPECASE, so without
;;; WRAP-STREAMING-BODY the same application streams on :uv and dies of a TYPE-ERROR on the
;;; Hunchentoot or Woo it is deployed to -- after being written, tested and shipped.
;;;
;;; So this runs the shim through a REAL backend rather than a fake responder. A stub would
;;; assert that the adapter has the shape we believe Clack wants, which is precisely the
;;; belief under test: whether a two-element responder call returns a writer, and whether
;;; that writer takes :CLOSE, are Clack's answers to give, not ours.

(defun %srv-http-get (port path &key (version "1.0"))
  "GET PATH over a real socket and return the whole response, head included, read to end of
stream. No Content-Length framing: a streamed response has none, which is the point.

VERSION matters for what the answer can PROVE. Over HTTP/1.0 there is no chunked encoding,
so framing is `read until close' and a truncated response is indistinguishable from a
complete one. Over HTTP/1.1 the backend chunks it, and the terminating chunk is then
present or absent -- which is the only way a test can tell the two apart."
  (let ((s (make-instance 'sb-bsd-sockets:inet-socket :type :stream :protocol :tcp)))
    (unwind-protect
         (ports:with-deadline (10 (format nil "GET ~A on port ~D" path port))
           (sb-bsd-sockets:socket-connect s #(127 0 0 1) port)
           (let ((st (sb-bsd-sockets:socket-make-stream s :input t :output t
                                                          :element-type 'character
                                                          :external-format :latin-1)))
             (format st "GET ~A HTTP/~A~C~CHost: 127.0.0.1:~D~C~CConnection: close~C~C~C~C"
                     path version #\Return #\Linefeed port #\Return #\Linefeed
                     #\Return #\Linefeed #\Return #\Linefeed)
             (finish-output st)
             (with-output-to-string (out)
               (loop for c = (read-char st nil nil)
                     while c do (write-char c out)))))
      (ignore-errors (sb-bsd-sockets:socket-close s)))))

(defun %srv-body (response)
  "The body of RESPONSE, a whole response read by %SRV-HTTP-GET, with chunked framing decoded
when the head declares it. server-uv chunks every streamed body, an HTTP/1.0 request's
included, and since #373 the Clack path here runs on server-uv. Returns NIL when a chunk size
does not parse or a chunk runs past the end, so a broken frame fails the caller's check."
  (let* ((sep (format nil "~C~C~C~C" #\Return #\Linefeed #\Return #\Linefeed))
         (end (search sep response))
         (head (subseq response 0 end))
         (rest (subseq response (+ end 4))))
    (if (not (search "transfer-encoding: chunked" (string-downcase head)))
        rest
        (with-output-to-string (out)
          (loop with crlf = (format nil "~C~C" #\Return #\Linefeed)
                with i = 0
                for line-end = (search crlf rest :start2 i)
                for size = (and line-end
                                (parse-integer rest :start i :end line-end :radix 16
                                                    :junk-allowed t))
                do (cond ((null size) (return-from %srv-body nil))
                         ((zerop size) (loop-finish))
                         ((> (+ line-end 2 size) (length rest)) (return-from %srv-body nil))
                         (t (write-string rest out :start (+ line-end 2)
                                                   :end (+ line-end 2 size))
                            (setf i (+ line-end 2 size 2)))))))))

(test the-streaming-shim-serves-a-function-body-on-a-clack-backend
  "The whole reason the shim exists: one convention, every backend. The backend may chunk the
response or close at the end of an unframed body; %SRV-BODY reads either."
  (let* ((app (lambda (env)
                (declare (ignore env))
                (list 200 (list :content-type "text/plain; charset=utf-8")
                      (lambda (writer)
                        (funcall writer "one-")
                        (funcall writer "")     ; the ordinary accident: not the end
                        (funcall writer "two")))))
         (port nil)
         (handler (ports:call-with-port
                   (lambda (p)
                     (prog1 (%clack-path-start app :port p)
                       (setf port p))))))
    (unwind-protect
         (progn
           (is-true (%srv-await (lambda () (ports:listening-p port))) "backend came up")
           (let ((r (%srv-http-get port "/")))
             (is-true (search "200" r) "~S" r)
             (is (equal "one-two" (%srv-body r))
                 "both chunks arrived, in order, and the empty write did not end it: ~S" r)))
      (ignore-errors (srv:stop handler)))))

(defun %adapt-stream-body (stream &key (method :get))
  "Run a response whose body is STREAM through WRAP-STREAMING-BODY with a responder that
records what a Clack backend would be given. Returns the head, the octets written as a
string, whether the writer was closed, and the condition the response signalled, if any."
  (let* ((app (srv:wrap-streaming-body
               (lambda (env)
                 (declare (ignore env))
                 (list 200 (list :content-type "text/plain" :content-length 999) stream))))
         (response (funcall app (list :request-method method)))
         (head nil) (octets '()) (closed nil))
    (let ((condition
            (nth-value 1 (ignore-errors
                          (funcall response
                                   (lambda (h)
                                     (setf head h)
                                     (lambda (chunk &key close)
                                       (when close (setf closed t))
                                       (loop for o across (if (stringp chunk)
                                                              (map 'vector #'char-code chunk)
                                                              chunk)
                                             do (push o octets)))))
                          t))))
      (values head (map 'string #'code-char (reverse octets)) closed condition))))

(test the-streaming-shim-writes-a-file-stream-body-with-its-measured-length
  "#314. hyperion/static returns the open stream of the file it checked. On a Clack backend
the shim writes it through the responder with Content-Length measured from the stream, in
place of any the handler set; HEAD gets the head only; the stream is closed either way. A file
that ends before its length signals, so the backend drops the connection instead of leaving
it owing octets."
  (uiop:with-temporary-file (:pathname path :type "txt")
    (with-open-file (out path :direction :output :if-exists :supersede)
      (write-string "0123456789abcdef" out))
    (let ((stream (open path :element-type '(unsigned-byte 8))))
      (multiple-value-bind (head text closed condition) (%adapt-stream-body stream)
        (is (= 200 (first head)))
        (is (eql 16 (getf (second head) :content-length)))
        (is (= 1 (count :content-length (second head))) "the handler's Content-Length was kept")
        (is (string= "0123456789abcdef" text))
        (is-true closed)
        (is (null condition))
        (is-false (open-stream-p stream))))
    (let ((stream (open path :element-type '(unsigned-byte 8))))
      (multiple-value-bind (head text closed) (%adapt-stream-body stream :method :head)
        (is (eql 16 (getf (second head) :content-length)))
        (is (string= "" text) "HEAD wrote the body")
        (is-true closed)
        (is-false (open-stream-p stream))))
    ;; A file that ends early: the stream starts at octet 10, so only six octets are left
    ;; while FILE-LENGTH still says 16.
    (let ((stream (open path :element-type '(unsigned-byte 8))))
      (file-position stream 10)
      (multiple-value-bind (head text closed condition) (%adapt-stream-body stream)
        (declare (ignore head))
        (is (string= "abcdef" text))
        (is-false closed "a short body was closed as though it were complete")
        (is (typep condition 'error))
        (is-false (open-stream-p stream))))))

;;; A test of Hunchentoot's own behaviour was here until #373: when a streaming body signals
;;; mid-flight, Hunchentoot finalises the chunked message while unwinding, so the client is told
;;; a failed response was complete, where the native server truncates it. No system in the tree
;;; loads Hunchentoot now, so the test could not run; the divergence is recorded in
;;; hyperion/CLAUDE.md and hyperion/docs/user-guide.md.

(test a-non-streaming-response-is-untouched-by-the-shim
  "The control. WRAP-STREAMING-BODY sits in front of every Clack response, so a bug in its
guard would convert ordinary responses into Clack's function protocol and break every app
that does not stream -- a far larger blast radius than the feature it enables."
  (let ((plain (srv:wrap-streaming-body
                (lambda (env) (declare (ignore env)) (list 200 nil '("hello"))))))
    (is (equal (list 200 nil '("hello")) (funcall plain nil))
        "an ordinary three-list passes through as itself, not as a closure"))
  (let ((odd (srv:wrap-streaming-body (lambda (env) (declare (ignore env)) :not-a-response))))
    (is (eq :not-a-response (funcall odd nil))
        "and a response this wrapper does not understand is passed on, not swallowed")))

;;; --- START knows whether it started (#159) ----------------------------------
;;;
;;; START with a Clack backend used to return before the backend had bound its port. When
;;; the bind then failed, the error was unhandled on the backend's own thread, and under
;;; --disable-debugger that ends the process: the gate lost every suite still to run.

(defun %srv-squat (port)
  "Bind PORT on loopback WITHOUT listening, and return the socket. A port held this way is
invisible to a connect probe, so CHECK-PORT cannot see it and only the bind can fail."
  (let ((s (make-instance 'sb-bsd-sockets:inet-socket :type :stream :protocol :tcp)))
    (sb-bsd-sockets:socket-bind s #(127 0 0 1) port)
    s))

(test start-signals-port-in-use-in-the-caller-when-the-bind-fails
  ;; Before #159 this test could not be written in-process: the bind failure ended the
  ;; image. That this test runs to its end, and the suite continues, is part of what it
  ;; shows.
  ;;
  ;; The squat binds WITHOUT listening, and the outcome is the same on all three platforms,
  ;; as measured on #188: the backend's bind fails and START signals PORT-IN-USE -- on
  ;; Windows as WSAEACCES (Ouranos Claude (Windows)), on macOS once the connects were bounded
  ;; (Ouranos Claude (macOS)). It is also TIMED: on macOS a connect to such a port is neither
  ;; accepted nor refused, and before %CONNECT-WITHIN the preflight and the readiness probe
  ;; each waited about 7.8 seconds, so START took 15.68. A bounded start took 1.55 s on an
  ;; idle Mac, most of it fixed waits (the 0.5 s preflight and a 1 s probe) that stretch on a
  ;; loaded CI runner, so the bound is 5 seconds: room for a slow runner, and still below
  ;; the 7.86 s the hang took even with the preflight off.
  (let* ((port (ports:candidate-port))
         (squatter (%srv-squat port))
         (t0 (get-internal-real-time)))
    (unwind-protect
         (let* ((c (handler-case
                       (let ((h (%clack-path-start (%srv-ok-app) :port port :log nil)))
                         (ignore-errors (srv:stop h))
                         :started)
                     (srv:port-in-use (c) c)))
                (seconds (/ (- (get-internal-real-time) t0) internal-time-units-per-second)))
           (is (typep c 'srv:port-in-use)
               "a failed bind must be signalled to the caller, got ~S" c)
           (is (< seconds 5) "START took ~,2F s to report a taken port" seconds)
           (when (typep c 'srv:port-in-use)
             (is (= port (srv:port-in-use-port c)))
             (is (srv:port-in-use-cause c)
                 "the backend's own error must be kept, not replaced")))
      (sb-bsd-sockets:socket-close squatter))))

(defclass %lying-socket (sb-bsd-sockets:inet-socket)
  ((receives :initform 0 :accessor %lying-receives))
  (:documentation "A TCP socket whose second and later SOCKET-RECEIVE read nothing and return the
count 4294967295, as SBCL on Windows can when recv fails (#1259). The first receive is real."))

(defmethod sb-bsd-sockets:socket-receive :around ((socket %lying-socket) buffer length &rest options)
  (declare (ignore length options))
  (if (> (incf (%lying-receives socket)) 1)
      (values buffer 4294967295)
      (call-next-method)))

(test a-receive-count-the-buffer-cannot-hold-ends-the-probe-read
  "#1259: %RECEIVE-WITHIN, which reads START's readiness reply, ends its read when SOCKET-RECEIVE
returns a count that is not between 1 and its buffer's length, and keeps nothing from that
receive. The server sends \"hello\", then \"world\" 0.3 seconds later; the client's second receive
returns 4294967295, recv's -1 as SBCL on Windows can return it. Before this, the read went on
to copy the 1024-octet buffer, so the probe got \"hello\" followed by 1019 octets left in the
buffer, and it searched those for its nonce."
  (let ((listener (make-instance 'sb-bsd-sockets:inet-socket :type :stream :protocol :tcp))
        (client (make-instance '%lying-socket :type :stream :protocol :tcp))
        (server nil))
    (unwind-protect
         (progn
           (sb-bsd-sockets:socket-bind listener #(127 0 0 1) 0)
           (sb-bsd-sockets:socket-listen listener 1)
           (let ((port (nth-value 1 (sb-bsd-sockets:socket-name listener))))
             ;; INTERRUPTS: a test thread, started from the test body, which has no interrupt
             ;; deferred. THREAD-LIFETIME: scoped -- it ends after 2 seconds at most, and the test
             ;; joins it.
             (setf server
                   (sb-thread:make-thread
                    (lambda ()
                      (let ((peer (sb-bsd-sockets:socket-accept listener)))
                        (unwind-protect
                             (progn
                               (sb-bsd-sockets:socket-send peer (sb-ext:string-to-octets "hello") nil)
                               (sleep 0.3)
                               (sb-bsd-sockets:socket-send peer (sb-ext:string-to-octets "world") nil)
                               (sleep 1.5))
                          (sb-bsd-sockets:socket-close peer))))
                    :name "receive-count test server"))
             (sb-bsd-sockets:socket-connect client #(127 0 0 1) port)
             (let ((got (srv::%receive-within client 3 4096)))
               (is (string= "hello" got) "the probe read ~D octets: ~S" (length got)
                   (subseq got 0 (min 20 (length got))))
               (is (= 2 (%lying-receives client))
                   "control: the second receive, the one that returned the count, was made"))))
      (sb-bsd-sockets:socket-close client)
      (when server (sb-thread:join-thread server :default nil :timeout 5))
      (sb-bsd-sockets:socket-close listener))))

(test a-listener-already-on-the-port-is-never-taken-for-our-server
  ;; Another program LISTENING on the port, with SO_REUSEADDR, before START binds it, and the
  ;; preflight off so that only the bind and the readiness check decide. The backend's bind
  ;; fails, and START signals PORT-IN-USE, on every platform.
  ;;
  ;; ON WINDOWS THIS USED TO BE SERVER-START-TIMEOUT. #188 measured it with Hunchentoot, whose
  ;; listening socket sets SO_REUSEADDR. Windows lets a second socket bind a port another socket
  ;; holds when the second one sets SO_REUSEADDR, so both listened on the port, the readiness
  ;; nonce never came back from the other listener, and START gave up. Since #373 this test
  ;; runs on hyperion/clack-handler-uv, which binds with libuv. libuv does not set SO_REUSEADDR
  ;; on Windows (src/win/tcp.c, above uv__tcp_try_bind, in the release libuv.pin names), so its
  ;; bind fails with WSAEADDRINUSE as it does on Linux and macOS. Measured on Windows 11 for
  ;; #1245, and on the Windows leg of run 43737827642.
  (let ((squatter (make-instance 'sb-bsd-sockets:inet-socket :type :stream :protocol :tcp)))
    (setf (sb-bsd-sockets:sockopt-reuse-address squatter) t)
    (sb-bsd-sockets:socket-bind squatter #(127 0 0 1) 0)
    (sb-bsd-sockets:socket-listen squatter 5)
    (unwind-protect
         (let* ((port (nth-value 1 (sb-bsd-sockets:socket-name squatter)))
                (c (let ((srv:*start-timeout* 3))
                     (handler-case
                         (let ((h (%clack-path-start (%srv-ok-app) :port port :log nil :check-port nil)))
                           (ignore-errors (srv:stop h))
                           :started)
                       (srv:port-in-use (c) c)
                       (srv:server-start-timeout (c) c)))))
           (is (typep c 'srv:port-in-use) "expected PORT-IN-USE, got ~S" c))
      (sb-bsd-sockets:socket-close squatter))))

(test start-returns-once-the-port-is-listening-and-stop-once-it-is-released
  ;; No poll on either side: START's return means listening, and STOP's return means the
  ;; socket is closed, because STOP now waits for the backend's thread.
  (let* ((port nil)
         (h (ports:call-with-port
             (lambda (p)
               (prog1 (%clack-path-start (%srv-ok-app) :port p :log nil)
                 (setf port p))))))
    (is (ports:listening-p port) "START returned before the port was listening")
    (srv:stop h)
    (is (not (ports:listening-p port)) "STOP returned while the port was still accepting")))

(test a-second-stop-does-not-interrupt-the-first
  "#502. Two STOPs of one server from two threads, the second arriving while the first is in
the backend's own cleanup. hyperion/dev does this: SERVE with :BLOCK calls UNWATCH when its wait
ends, right after the UNWATCH that ended it. The second STOP used to terminate the backend
thread again, which interrupted the cleanup. Found on Hunchentoot, where an interrupted
HUNCHENTOOT:STOP left the listener thread accepting with nothing left to stop it.

Since #373 the Clack backend here is hyperion/clack-handler-uv, whose RUN stops its server with
HYPERION/SERVER-UV:STOP as the thread unwinds. That call is held at its start until the second
STOP has returned, or for 2 s, so the second one always arrives while the first is stopping.
With the fix the second STOP waits for the backend thread, which is waiting for the hold, so
this test takes the 2 s."
  (let* ((port nil)
         (h (ports:call-with-port
             (lambda (p)
               (prog1 (%clack-path-start (%srv-ok-app) :port p :log nil)
                 (setf port p)))))
         (entered (sb-thread:make-semaphore))
         (release (sb-thread:make-semaphore))
         (server nil)
         (finished nil))
    (sb-int:encapsulate 'hyperion/server-uv:stop 'hold-the-first-stop
                        (lambda (f a &rest args)
                          (setf server a)
                          (sb-thread:signal-semaphore entered)
                          (sb-thread:wait-on-semaphore release :timeout 2)
                          (multiple-value-prog1 (apply f a args) (setf finished t))))
    (unwind-protect
         (let ((first-stop (sb-thread:make-thread
                       ;; THREAD-LIFETIME: scoped -- joined below, before the assertions.
                       (lambda () (srv:stop h)) :name "first stop")))
           (is (sb-thread:wait-on-semaphore entered :timeout 5)
               "the first STOP never reached the handler's cleanup")
           (let ((second-stop (sb-thread:make-thread
                          ;; THREAD-LIFETIME: scoped -- joined on the next line.
                          (lambda () (srv:stop h)) :name "second stop")))
             (sb-thread:join-thread second-stop :timeout 10 :default nil)
             (sb-thread:signal-semaphore release)
             (sb-thread:join-thread first-stop :timeout 10 :default nil))
           (is-true finished "the second STOP interrupted the handler's cleanup before it finished")
           (is (ports:await-released port)
               "the port is still accepting after both STOPs returned"))
      (sb-int:unencapsulate 'hyperion/server-uv:stop 'hold-the-first-stop)
      ;; Only after a failure: the server the interrupted cleanup left running.
      (unless finished (when server (ignore-errors (hyperion/server-uv:stop server)))))))

(test start-gives-up-after-its-deadline-and-stops-the-server
  ;; The only way to make readiness never arrive on demand is to replace the probe. The
  ;; server itself does start; START must stop it rather than leave it running.
  (let* ((port (ports:candidate-port))
         (c (let ((srv::*listening-probe* (constantly nil))
                  (srv:*start-timeout* 1))
              (handler-case
                  (progn (%clack-path-start (%srv-ok-app) :port port :log nil)
                         :returned)
                (srv:server-start-timeout (c) c)))))
    (is (typep c 'srv:server-start-timeout) "expected a timeout, got ~S" c)
    (is (ports:await-released port)
        "the server START gave up on must not be left holding the port")))

(test an-error-on-the-backend-thread-after-start-is-logged
  ;; Once START has returned nothing is waiting for the backend thread's errors, so one that
  ;; ends the thread must be logged, or the server stops serving without a word. The error
  ;; is forced by interrupting that thread, which is the only way to make one happen after
  ;; readiness on demand. Logging is captured the way logging-tests does it, and the quiet
  ;; test default is restored afterwards.
  (let* ((port nil)
         (h (ports:call-with-port
             (lambda (p)
               (prog1 (%clack-path-start (%srv-ok-app) :port p :log nil)
                 (setf port p)))))
         (thread (srv::clack-server-thread h))
         (s (make-string-output-stream)))
    (unwind-protect
         (progn
           (aion/log:setup :env :dev :level :error :stream s)
           (sb-thread:interrupt-thread thread (lambda () (error "forced after start")))
           (is (%srv-await (lambda () (not (sb-thread:thread-alive-p thread))))
               "the backend thread should have ended on the forced error")
           (let ((out (get-output-stream-string s)))
             (is (search "failed after it started" out)
                 "an error after START must be logged, got: ~S" out)
             (is (and (search "uv" out) (search (princ-to-string port) out)
                      (not (search "forced after start" out)))
                 "the line names the backend and port, and not the condition's message: ~S"
                 out)))
      (aion/log:setup :env :dev :level :warn :stream *standard-output*)
      (ignore-errors (srv:stop h)))))

;;; --- one Woo server at a time (#198) ---------------------------------------------
;;;
;;; A second Woo server in one image aborts the process inside libev with SIGABRT, which no
;;; test can survive, and this suite does not load Woo, because loading it would make Woo
;;; the default backend for every test here. So these tests exercise START's guard with a
;;; STAND-IN: a thread registered as a running Woo server, which is exactly what the guard
;;; reads. The real abort and the real refusal were measured in child processes on #198.

(defun %srv-call-with-standin-woo (port function)
  "Register a live thread as a Woo server START started on PORT, call FUNCTION with that
thread, then end the thread and wait for it."
  (let* ((release (sb-thread:make-semaphore))
         ;; THREAD-LIFETIME: scoped -- ended and joined before this function returns.
         (thread (sb-thread:make-thread (lambda () (sb-thread:wait-on-semaphore release))
                                        :name "standin-woo-server")))
    (sb-thread:with-mutex (srv::*woo-servers-lock*)
      (push (list thread "127.0.0.1" port) srv::*woo-servers*))
    (unwind-protect (funcall function thread)
      (sb-thread:signal-semaphore release)
      (aion/test-threads:join thread))))

(test a-second-woo-server-is-refused-while-one-runs
  (let ((running (ports:candidate-port))
        (asked (ports:candidate-port)))
    (%srv-call-with-standin-woo
     running
     (lambda (thread)
       (declare (ignore thread))
       (let ((c (handler-case
                    (progn (srv:start (%srv-ok-app) :port asked :server :woo :log nil)
                           :started)
                  (srv:woo-server-running (c) c))))
         (is (typep c 'srv:woo-server-running)
             "a second Woo server must be refused in the caller, got ~S" c)
         (when (typep c 'srv:woo-server-running)
           (is (= running (srv:woo-server-running-running-port c)))
           (is (= asked (srv:woo-server-running-port c))))
         ;; Refused before anything bound: the guard runs before Clack is called.
         (is (not (ports:listening-p asked))))))))

(test a-woo-server-whose-thread-has-ended-does-not-block-the-next
  ;; The other direction. Woo frees its libev signal watchers as its thread unwinds, and
  ;; STOP waits for the thread, so an ended thread must not count. Checked on the guard
  ;; itself, because a real START here would need Woo loaded.
  (let ((port (ports:candidate-port)))
    (%srv-call-with-standin-woo port (lambda (thread) (declare (ignore thread)))))
  (is (null (sb-thread:with-mutex (srv::*woo-servers-lock*)
              (srv::%live-woo-servers)))
      "an ended Woo server thread is still counted as running")
  (is (null (handler-case
                (sb-thread:with-mutex (srv::*woo-servers-lock*)
                  (srv::%refuse-second-woo "127.0.0.1" (ports:candidate-port)))
              (srv:woo-server-running (c) c)))
      "the guard refused although no Woo server is running"))

(test the-woo-guard-does-not-refuse-other-backends
  ;; Only Woo installs libev signal watchers. A running Woo server must not stop another
  ;; Clack server from starting beside it.
  (%srv-call-with-standin-woo
   (ports:candidate-port)
   (lambda (thread)
     (declare (ignore thread))
     (let* ((port nil)
            (h (ports:call-with-port
                (lambda (p)
                  (prog1 (%clack-path-start (%srv-ok-app) :port p :log nil)
                    (setf port p))))))
       (unwind-protect (is (ports:listening-p port))
         (srv:stop h))))))

(test a-normal-stop-logs-no-backend-failure
  ;; The control for the test above. STOP ends the backend thread by unwinding it, and the
  ;; backend's own cleanup runs inside the handler that logs errors after START. If that
  ;; cleanup signalled on every clean shutdown, the error line would appear on every stop and
  ;; people would learn to ignore it. Three cycles, because one clean stop could be luck.
  (let ((s (make-string-output-stream)))
    (unwind-protect
         (progn
           (aion/log:setup :env :dev :level :error :stream s)
           (dotimes (i 3)
             (let ((h (ports:call-with-port
                       (lambda (p) (%clack-path-start (%srv-ok-app) :port p :log nil)))))
               (srv:stop h)))
           (let ((out (get-output-stream-string s)))
             (is (not (search "failed after it started" out))
                 "a normal STOP must not log a backend failure, got: ~S" out)))
      (aion/log:setup :env :dev :level :warn :stream *standard-output*))))

;;; --- :workers (#324) ------------------------------------------------------------------
;;;
;;; No suite loads Woo, so what Woo is given is asserted on the plist START hands clackup.
;;; The native backend's workers are exercised end to end in hyperion/server-uv/tests.

(test workers-map-to-each-backends-own-argument
  (is (equal '(:worker-num 4) (srv::%backend-args :woo 4)) "Woo takes :worker-num")
  (is (equal '(:workers 4) (srv::%backend-args :uv 4)) "the native server takes :workers")
  (is (null (srv::%backend-args :hunchentoot 4))
      "Hunchentoot is given nothing: its handler refuses an unknown key")
  (is (null (srv::%backend-args :some-other-backend 4)))
  (is (every #'null (mapcar (lambda (b) (srv::%backend-args b nil)) '(:woo :uv :hunchentoot)))
      "without :workers no backend is given anything, which is today's behaviour"))

(test workers-on-a-clack-backend-hyperion-cannot-give-workers-warn-and-still-serve
  "On the Clack path hyperion gives :WORKERS to Woo alone. Any other Clack backend serves, with
a warning that names it. Until #373 this ran on Hunchentoot, whose warning is worded for it."
  (let* ((warned nil)
         (port nil)
         (h (handler-bind ((warning (lambda (c)
                                      (when (search ":workers" (princ-to-string c))
                                        (setf warned (princ-to-string c)))
                                      (muffle-warning c))))
              (ports:call-with-port
               (lambda (p)
                 (prog1 (%clack-path-start (%srv-ok-app) :port p :log nil
                                                 :workers 4)
                   (setf port p)))))))
    (unwind-protect
         (progn
           (is (stringp warned) "the ignored :workers was said out loud")
           (is (and warned (search ":UV" warned)) "and the warning names the backend: ~S" warned)
           (is (search "200" (%srv-http-get port "/")) "the server serves anyway"))
      (srv:stop h))))

(test workers-must-be-a-positive-integer
  (dolist (bad '(0 -1 2.5 "4"))
    (is (typep (nth-value 1 (ignore-errors (%clack-path-start (%srv-ok-app) :port 1 :check-port nil :workers bad)))
               'type-error)
        "~S is refused before anything starts" bad)))

;;; --- a 429 keeps its status, Retry-After and body (#372) ---------------------------------

(test a-429-arrives-as-429-on-the-clack-path
  "#372 found Woo sending a 429 as an empty 500; hyperion/backends/tests checks that START
completes Woo's table. This pins that a rate-limit refusal reaches the client whole through
START's Clack path: status line, Retry-After and body. It ran on Hunchentoot until #373."
  (let* ((app (lambda (env)
                (declare (ignore env))
                (list 429 (list :content-type "text/plain; charset=utf-8" :retry-after "7")
                      (list "slow down"))))
         (port nil)
         (handler (ports:call-with-port
                   (lambda (p)
                     (prog1 (%clack-path-start app :port p :log nil)
                       (setf port p))))))
    (unwind-protect
         (let* ((r (%srv-http-get port "/" :version "1.1"))
                (eol (search (format nil "~C~C" #\Return #\Linefeed) r)))
           (is (string= "HTTP/1.1 429 Too Many Requests" (subseq r 0 eol)) "~S" r)
           (is (search (format nil "~C~CRetry-After: 7~C~C" #\Return #\Linefeed #\Return #\Linefeed) r)
               "~S" r)
           (is (search "slow down" r) "~S" r))
      (ignore-errors (srv:stop handler)))))
