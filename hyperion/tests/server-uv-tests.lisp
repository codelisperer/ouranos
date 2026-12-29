;;;; server-uv-tests.lisp --- the native libuv HTTP server, over a real socket (pre-publication issue 117).
;;;;
;;;; EVERY CHECK HERE GOES THROUGH A TCP SOCKET, on purpose. An in-image call to the handler
;;;; would prove the handler works and nothing about the server: framing, the head the peer
;;;; actually receives, what happens when a request arrives in two pieces, and whether a
;;;; failure produces a response at all are all invisible from inside. This suite is the
;;;; first consumer of hyperion/server-uv, and AGENTS.md is explicit that an exported
;;;; surface without one is how pre-publication issue 177 and pre-publication issue 202 shipped uncovered.
;;;;
;;;; SO THE HANG CASES ARE THE POINT. The file header of server-uv.lisp argues that a
;;;; swallowed condition is worse than a crash because the client just waits; two tests here
;;;; (a signalling handler, a streaming body) exist to make that argument falsifiable. They
;;;; read under a TIMEOUT, so if the server ever goes back to swallowing, the suite fails in
;;;; seconds instead of hanging the gate.

(cl:defpackage #:hyperion/server-uv/tests
  (:use #:cl #:fiveam)
  (:local-nicknames (#:srv  #:hyperion/server-uv)
                    (#:sse  #:hyperion/sse)
                    (#:feed #:hyperion/feed)
                    (#:hsrv #:hyperion/server)      ; the seam commit 5 added
                    (#:sock #:sb-bsd-sockets)
                    (#:bt   #:bordeaux-threads)
                    (#:pool #:aion/pool)
                    (#:uv   #:aion/uv)
                    (#:static #:hyperion/static)
                    (#:ports #:hyperion/test-ports))  ; WITH-DEADLINE (#456)
  (:export #:run-tests))

(in-package #:hyperion/server-uv/tests)

(def-suite server-uv :description "The native libuv HTTP/1.1 server (pre-publication issue 117).")
(in-suite server-uv)

(defun run-tests ()
  "Run the suite; return T on success (for asdf:test-system)."
  (run! 'server-uv))

;;; --- writing requests without writing control characters by hand -----------
;;;
;;; CRLF from CODE-CHAR, never a "\r\n" literal: in Common Lisp that string is the two
;;; characters `r' and `n', which is a bug the parser actually shipped with (see
;;; parser-tests.lisp) and which no type checker can catch.

(defparameter +cr+ (code-char 13))
(defparameter +lf+ (code-char 10))
(defparameter +crlf+ (coerce (list +cr+ +lf+) 'string))

(defun req (&rest lines)
  "LINES joined with CRLF and terminated by the blank line -- a complete request head."
  (format nil "~{~A~A~}~A" (loop for l in lines append (list l +crlf+)) +crlf+))

;;; --- the client ------------------------------------------------------------
;;;
;;; READ-TO-EOF DIED WITH COMMIT 4, and the reason is worth stating because it is the same
;;; mistake this server would make in the other direction. On a persistent connection there
;;; IS no EOF: the server answers and waits for the next request. A client that reads until
;;; the socket closes therefore blocks until the idle timeout, and would make every test in
;;; this file "pass" five seconds at a time.
;;;
;;; So the client FRAMES, exactly as a real one does: read the head, read Content-Length
;;; octets, stop. That also makes it able to read an interim 1xx (no Content-Length, no body)
;;; followed by the real response, which is what the 100-continue tests need.

(defparameter +io-timeout+ 10
  "Seconds a single exchange may take before the suite calls it a hang.

Generous for a loopback request that should finish in microseconds, and the only reason it
is not tighter is that a loaded CI box is slow in ways a hang is not. What matters is that
it is FINITE: the failure this suite most wants to catch is a request that never gets an
answer, and without a deadline that failure looks like a stuck test run.")

(defun %what (request port)
  "How a request is named when it goes unanswered: the first line of REQUEST, and PORT."
  (format nil "~A on port ~D"
          (subseq request 0 (or (position #\Return request) (length request))) port))

(defun %wait-until (predicate &key (seconds +io-timeout+))
  "Call PREDICATE every 5 ms until it returns true or SECONDS have passed. Returns its last value.

The budget is time, not a number of attempts. A fixed count of attempts is a time budget
that shrinks on a slow machine, because each attempt takes longer there."
  (loop with deadline = (+ (get-internal-real-time)
                           (* seconds internal-time-units-per-second))
        for result = (funcall predicate)
        until (or result (> (get-internal-real-time) deadline))
        do (sleep 0.005)
        finally (return result)))

(defparameter +crlfcrlf+ (concatenate 'string +crlf+ +crlf+))

(defun split-crlf (s)
  (loop with start = 0
        for i = (search +crlf+ s :start2 start)
        collect (subseq s start (or i (length s)))
        while i do (setf start (+ i 2))))

(defun header-of (response name)
  "The value of header NAME, or NIL. Case-insensitive on the name, as a client must be."
  (let ((head (subseq response 0 (or (search +crlfcrlf+ response) (length response)))))
    (dolist (line (rest (split-crlf head)))
      (let ((c (position #\: line)))
        (when (and c (string-equal name (subseq line 0 c)))
          (return (string-trim " " (subseq line (1+ c)))))))))

(defun status-of (response)
  "The status code from a response's start line, or NIL if it has no recognisable one."
  (let ((sp (position #\Space response)))
    (when sp (parse-integer response :start (1+ sp) :junk-allowed t))))

(defun body-of (response)
  "Everything after the blank line."
  (let ((end (search +crlfcrlf+ response)))
    (if end (subseq response (+ end 4)) "")))

(defun count-header (response name)
  "How many times NAME appears as a header. Duplicated framing is a wire bug, not a detail."
  (let ((head (subseq response 0 (or (search +crlfcrlf+ response) (length response)))))
    (count-if (lambda (line)
                (let ((c (position #\: line)))
                  (and c (string-equal name (subseq line 0 c)))))
              (rest (split-crlf head)))))

(defun %read-head (stream)
  "Octets up to and including CRLFCRLF, or NIL at end of stream. One byte at a time, which
is fine for a head and is the only way to stop exactly at the boundary without over-reading
into a body -- or into the NEXT response, on a pipelined connection."
  (let ((out (make-array 0 :element-type '(unsigned-byte 8) :adjustable t :fill-pointer 0)))
    (loop
      (let ((b (read-byte stream nil nil)))
        (unless b (return nil))
        (vector-push-extend b out)
        (let ((n (fill-pointer out)))
          (when (and (>= n 4)
                     (= 13 (aref out (- n 4))) (= 10 (aref out (- n 3)))
                     (= 13 (aref out (- n 2))) (= 10 (aref out (- n 1))))
            (return out)))))))

(defun read-response (stream)
  "One complete response -- head plus exactly Content-Length octets -- or NIL at end of
stream. A response with no Content-Length has no body, which is what makes this read a 1xx
interim response correctly rather than hanging on a body that is never coming."
  (let ((head (%read-head stream)))
    (when head
      (let* ((text (sb-ext:octets-to-string (coerce head '(vector (unsigned-byte 8)))
                                            :external-format :latin-1))
             (declared (header-of text "Content-Length"))
             (n (if declared (parse-integer declared) 0))
             (body (make-array n :element-type '(unsigned-byte 8))))
        (when (plusp n) (read-sequence body stream))
        (concatenate 'string text
                     (sb-ext:octets-to-string body :external-format :latin-1))))))

(defparameter +terminator+
  (coerce (list +cr+ +lf+ #\0 +cr+ +lf+ +cr+ +lf+) 'string)
  "CRLF 0 CRLF CRLF -- the end of a chunked message. The leading CRLF is the previous
chunk's, or the head's when there were no data chunks at all.")

(defun read-chunked-response (stream)
  "One CHUNKED response, read to its terminator OR to end of stream.

READ-RESPONSE cannot be used for these: it frames by Content-Length, which a chunked
response deliberately has none of, so it would return the head and none of the body -- a
harness that cannot see the thing under test. Reading to END OF STREAM as well as to the
terminator is what lets a test tell a TRUNCATED stream from a complete one, which is the
distinction the mid-stream failure path exists to produce."
  (let ((octets (make-array 0 :element-type '(unsigned-byte 8)
                              :adjustable t :fill-pointer 0)))
    (loop
      (let ((b (read-byte stream nil nil)))
        (unless b (return))                     ; the peer closed: truncated, or done
        (vector-push-extend b octets)
        (when (and (>= (fill-pointer octets) 7)
                   (string= +terminator+
                            (sb-ext:octets-to-string
                             (coerce (subseq octets (- (fill-pointer octets) 7))
                                     '(vector (unsigned-byte 8)))
                             :external-format :latin-1)))
          (return))))
    (sb-ext:octets-to-string (coerce octets '(vector (unsigned-byte 8)))
                             :external-format :latin-1)))

(defun stream-get (port &rest lines)
  "One request on its own connection, read as a chunked response."
  (let ((s (make-instance 'sock:inet-socket :type :stream :protocol :tcp)))
    (unwind-protect
         (ports:with-deadline (+io-timeout+ (%what (first lines) port))
           (sock:socket-connect s #(127 0 0 1) port)
           (let ((stream (sock:socket-make-stream s :input t :output t
                                                    :element-type '(unsigned-byte 8))))
             (write-sequence (sb-ext:string-to-octets (apply #'req lines)
                                                      :external-format :latin-1)
                             stream)
             (force-output stream)
             (read-chunked-response stream)))
      (ignore-errors (sock:socket-close s)))))

(defun peer-closed-p (stream)
  "Did the server close its end? Reads one octet, which must be the end of stream."
  (null (read-byte stream nil nil)))

(defun converse (port pieces &key (responses 1) (then nil))
  "Open ONE connection to PORT, write PIECES in order, read RESPONSES framed responses, and
optionally run THEN with the still-open stream before closing.

PIECES rather than one string so a test can split a request ACROSS TCP WRITES -- a chunk
boundary is not a message boundary, and that is precisely what a server gets wrong."
  (let ((s (make-instance 'sock:inet-socket :type :stream :protocol :tcp)))
    (unwind-protect
         (ports:with-deadline (+io-timeout+ (%what (first pieces) port))
           (sock:socket-connect s #(127 0 0 1) port)
           (let ((stream (sock:socket-make-stream s :input t :output t
                                                    :element-type '(unsigned-byte 8))))
             (dolist (p pieces)
               (write-sequence (sb-ext:string-to-octets p :external-format :latin-1) stream)
               (force-output stream))
             (let ((got (loop repeat responses collect (read-response stream))))
               (if then (list got (funcall then stream)) got))))
      (ignore-errors (sock:socket-close s)))))

(defun get* (port &rest lines)
  "One request on its own connection, and the response to it."
  (first (converse port (list (apply #'req lines)))))

;;; --- the fixture -----------------------------------------------------------

(defmacro with-server ((port app &rest start-args) &body body)
  "Start APP on an ephemeral port, bind PORT to the one the OS chose, and always stop it.
START-ARGS go to SRV:START, for a test that pins :LOOPS or :WORKERS."
  (let ((s (gensym "SERVER")))
    `(let ((,s (srv:start ,app :port 0 ,@start-args)))
       (unwind-protect (let ((,port (srv:server-port ,s))) ,@body)
         (srv:stop ,s)))))

(defun const-app (status headers body)
  (lambda (env) (declare (ignore env)) (list status headers body)))

(defparameter +ok+ '(:content-type "text/plain; charset=utf-8"))

;;; --- lifecycle -------------------------------------------------------------

(test ephemeral-port-is-reported
  "PORT 0 asks the OS to choose, and the server says which -- the property that lets this
whole suite run without a fixed port and without a race against another test."
  (let ((a (srv:start (const-app 200 +ok+ '("hi")) :port 0))
        (b (srv:start (const-app 200 +ok+ '("hi")) :port 0)))
    (unwind-protect
         (progn
           (is (plusp (srv:server-port a)))
           (is (string= "127.0.0.1" (srv:server-host a))
               "server-host reports the address actually bound")
           (is (/= (srv:server-port a) (srv:server-port b))
               "two ephemeral servers get two ports -- which is what makes this suite safe
to run beside anything else"))
      (srv:stop a)
      (srv:stop b))))

(test stop-is-idempotent-and-actually-stops
  "STOP twice must not signal, and the port must stop answering. A `stop' that leaves the
listener open is the kind of leak a test suite creates thousands of."
  (let* ((server (srv:start (const-app 200 +ok+ '("hi")) :port 0))
         (port (srv:server-port server)))
    (is (string= "hi" (body-of (get* port "GET / HTTP/1.1" "Host: x"))))
    (srv:stop server)
    (finishes (srv:stop server))
    (let ((s (make-instance 'sock:inet-socket :type :stream :protocol :tcp)))
      (unwind-protect
           (is-false (handler-case (progn (sock:socket-connect s #(127 0 0 1) port) t)
                       (error () nil))
                     "a stopped server must not accept connections")
        (ignore-errors (sock:socket-close s))))))

;;; --- the round trip --------------------------------------------------------

(test get-round-trip
  "The whole path: octets in, parsed, handler called, framed response out."
  (with-server (port (const-app 200 +ok+ '("hello")))
    (let ((r (get* port "GET / HTTP/1.1" "Host: x")))
      (is (= 200 (status-of r)))
      (is (string= "hello" (body-of r)))
      (is (string= "5" (header-of r "Content-Length"))
          "Content-Length is MEASURED from the body, not taken on trust")
      (is (string= "keep-alive" (header-of r "Connection"))
          "HTTP/1.1 defaults to a persistent connection, and the response must say so"))))

(test response-header-names-are-capitalised
  "A Ring handler writes :CONTENT-TYPE; the wire must carry `Content-Type'. The keyword is
hyperion's calling convention and the capitalised token is HTTP's."
  (with-server (port (const-app 200 '(:content-type "text/plain" :x-request-id "abc") '("k")))
    (let ((r (get* port "GET / HTTP/1.1" "Host: x")))
      (is (string= "text/plain" (header-of r "Content-Type")))
      (is (search (concatenate 'string "X-Request-Id: abc" +crlf+) r)
          "a multi-word keyword capitalises every word: X-Request-Id"))))

(test non-string-header-values-are-printed
  "(:retry-after 30) means the header, not a type error -- and the encoder's safety check
takes a String, so an unconverted integer would fail a pattern match inside a callback."
  (with-server (port (const-app 503 '(:retry-after 30) '("later")))
    (let ((r (get* port "GET / HTTP/1.1" "Host: x")))
      (is (= 503 (status-of r)))
      (is (string= "30" (header-of r "Retry-After"))))))

(test handler-supplied-framing-headers-are-dropped
  "A handler that sets its own Content-Length must not produce two of them. Disagreeing
framing headers are request smuggling's other half, and the encoder drops them for exactly
that reason -- this proves the shell does not put them back."
  (with-server (port (const-app 200 '(:content-type "text/plain" :content-length "999")
                               '("hello")))
    (let ((r (get* port "GET / HTTP/1.1" "Host: x")))
      (is (= 1 (count-header r "Content-Length")))
      (is (string= "5" (header-of r "Content-Length"))
          "the measured length wins over the one the handler asserted"))))

;;; --- the env ---------------------------------------------------------------

(defun capturing-app (place)
  (lambda (env) (setf (car place) env) (list 200 +ok+ '("ok"))))

(test env-carries-the-ring-keys
  "The nine keys ADR-0015 enumerates. This contract used to be Clack's, so drift was
impossible; now it is ours and a missing key is our bug."
  (let ((seen (list nil)))
    (with-server (port (capturing-app seen))
      (get* port "GET /a/b?x=1&y=2 HTTP/1.1" "Host: example.test"
            "Content-Type: text/plain"))
    (let ((env (car seen)))
      (is (eq :GET (getf env :request-method)))
      (is (string= "/a/b" (getf env :path-info)) "the query is NOT part of path-info")
      (is (string= "x=1&y=2" (getf env :query-string)))
      (is (string= "example.test" (gethash "host" (getf env :headers)))
          "header keys are lowercased, which is what every reader in hyperion looks up")
      (is (string= "text/plain" (getf env :content-type)))
      (is (string= "127.0.0.1" (getf env :remote-addr))))))

(test the-peer-address-is-asked-once-per-connection
  "Two requests on one kept-alive connection see the same :REMOTE-ADDR and :REMOTE-PORT, and
the socket is asked for them once, on the first request, not per request (#430). Counted by
wrapping NET:PEER-ADDRESS for the length of the test."
  (let ((seen '()) (calls 0) (lock (sb-thread:make-mutex)))
    (sb-int:encapsulate 'aion/uv/net:peer-address 'count-peer-address
                        (lambda (f &rest args)
                          (sb-thread:with-mutex (lock) (incf calls))
                          (apply f args)))
    (unwind-protect
         (with-server (port (lambda (env)
                              (sb-thread:with-mutex (lock)
                                (push (cons (getf env :remote-addr) (getf env :remote-port))
                                      seen))
                              (list 200 +ok+ '("ok"))))
           (converse port (list (req "GET /1 HTTP/1.1" "Host: x") (req "GET /2 HTTP/1.1" "Host: x"))
                     :responses 2))
      (sb-int:unencapsulate 'aion/uv/net:peer-address 'count-peer-address))
    (is (= 2 (length seen)))
    (is (= 1 calls) "the peer address was asked ~D times for one connection" calls)
    (is (equal (first seen) (second seen)))
    (is (string= "127.0.0.1" (car (first seen))))
    (is (typep (cdr (first seen)) '(integer 1 65535)))))

(test query-string-distinguishes-absent-from-empty
  "`/x' has no query; `/x?' has an empty one. Collapsing the two loses a distinction a
handler is entitled to see."
  (let ((seen (list nil)))
    (with-server (port (capturing-app seen))
      (get* port "GET /x HTTP/1.1" "Host: h")
      (is-false (getf (car seen) :query-string) "no `?' at all means NIL")
      (get* port "GET /x? HTTP/1.1" "Host: h")
      (is (equal "" (getf (car seen) :query-string)) "a bare `?' means the empty query"))))

(test repeated-header-is-comma-joined
  "RFC 9110 lets a recipient combine repeated fields; the readers in hyperion expect one
value per key. Joining is the choice, and it is checked rather than assumed."
  (let ((seen (list nil)))
    (with-server (port (capturing-app seen))
      (get* port "GET / HTTP/1.1" "Host: h" "Accept: a" "Accept: b"))
    (is (string= "a, b" (gethash "accept" (getf (car seen) :headers))))))

(test post-body-is-a-readable-stream
  "RAW-BODY is a STREAM because http:parse-multipart and http:body-octets READ-SEQUENCE
from it. A vector here would typecheck everywhere and fail at the first upload."
  (let ((got (list nil)))
    (with-server (port (lambda (env)
                         (let* ((n (getf env :content-length))
                                (buf (make-array n :element-type '(unsigned-byte 8))))
                           (read-sequence buf (getf env :raw-body))
                           (setf (car got) (sb-ext:octets-to-string
                                            buf :external-format :utf-8))
                           (list 200 +ok+ (list (car got))))))
      (let ((r (first (converse port (list (concatenate 'string
                                              (req "POST /p HTTP/1.1" "Host: h"
                                                   "Content-Length: 5")
                                                     "abcde"))))))
        (is (string= "abcde" (car got)) "the handler read the body it was sent")
        (is (string= "abcde" (body-of r)))))))

(test a-request-split-across-writes-still-parses
  "A TCP chunk boundary is not a message boundary. Sent one write at a time, with the split
INSIDE the header block and again inside the body."
  (with-server (port (lambda (env)
                       (let* ((n (getf env :content-length))
                              (buf (make-array n :element-type '(unsigned-byte 8))))
                         (read-sequence buf (getf env :raw-body))
                         (list 200 +ok+ (list (sb-ext:octets-to-string
                                               buf :external-format :utf-8))))))
    (let ((r (first (converse port (list (concatenate 'string "POST /p HTTP/1.1" +crlf+ "Ho")
                               (concatenate 'string "st: h" +crlf+ "Content-Length: 5"
                                            +crlf+ +crlf+ "ab")
                                        "cde")))))
      (is (= 200 (status-of r)))
      (is (string= "abcde" (body-of r))))))

;;; --- the failures that must not hang ---------------------------------------

(test a-signalling-handler-answers-500
  "The file header's central claim, made falsifiable. UV:WITH-CALLBACK-GUARD would absorb
this condition and return NIL -- no response written, client waiting until it times out.
The request-boundary HANDLER-CASE is what turns it into an answer."
  (with-server (port (lambda (env) (declare (ignore env)) (error "boom")))
    (let ((r (get* port "GET / HTTP/1.1" "Host: x")))
      (is (= 500 (status-of r)))
      (is (string= (header-of r "Content-Length")
                   (princ-to-string (length (body-of r))))
          "even the error response must be correctly framed"))))

(test a-function-inside-a-list-body-is-still-refused
  "M1 refused every function body; M2 answers the STREAMING shape -- a function AS the body
-- and this is the case that stayed illegal. A list body is a sequence of pieces to
concatenate, and a piece that has not been produced yet has no length to contribute, so
accepting it would produce a wrong Content-Length rather than a stream."
  (with-server (port (const-app 200 +ok+ (list "a" (lambda (writer)
                                                     (declare (ignore writer)) nil))))
    (is (= 500 (status-of (get* port "GET / HTTP/1.1" "Host: x"))))))

(test a-list-body-is-sent-piece-by-piece-under-one-length
  "A list body's pieces go to the socket as they are, without being joined first (#430). The
octets must still arrive in order, strings as UTF-8, with one Content-Length for the lot and
an empty piece and a nested list handled like any other."
  (let* ((accented (coerce (list #\h (code-char #xE9) #\l #\l #\o) 'string)) ; 6 octets
         (octets (make-array 3 :element-type '(unsigned-byte 8) :initial-contents '(65 66 67)))
         (expected (concatenate '(vector (unsigned-byte 8))
                                (sb-ext:string-to-octets accented :external-format :utf-8)
                                octets
                                (sb-ext:string-to-octets "xyz" :external-format :utf-8))))
    (with-server (port (const-app 200 +ok+ (list accented "" octets (list "x" (list "yz")))))
      (let ((r (get* port "GET / HTTP/1.1" "Host: x")))
        (is (= 200 (status-of r)))
        (is (= 12 (length expected)))
        (is (string= "12" (header-of r "Content-Length")))
        (is (equalp expected (sb-ext:string-to-octets (body-of r) :external-format :latin-1)))))))

;;; --- HEAD ------------------------------------------------------------------

(defun raw-exchange (port text)
  "Write TEXT on a new connection and return everything the server sends until it closes, as
latin-1 text. For responses a framed read would misjudge, such as one to HEAD."
  (let ((s (make-instance 'sock:inet-socket :type :stream :protocol :tcp)))
    (unwind-protect
         (ports:with-deadline (+io-timeout+ (%what text port))
           (sock:socket-connect s #(127 0 0 1) port)
           (let ((stream (sock:socket-make-stream s :input t :output t
                                                    :element-type '(unsigned-byte 8))))
             (write-sequence (sb-ext:string-to-octets text :external-format :latin-1) stream)
             (force-output stream)
             (read-all stream)))
      (ignore-errors (sock:socket-close s)))))

(defun head-then-get (port)
  "Pipeline a HEAD and a closing GET on one connection. Returns the two responses as text,
split where the second status line starts, or NIL for the second when only one arrived."
  (let* ((text (raw-exchange port (concatenate 'string
                                               (req "HEAD / HTTP/1.1" "Host: x")
                                               (req "GET / HTTP/1.1" "Host: x"
                                                    "Connection: close"))))
         (second (search "HTTP/1.1 " text :start2 1)))
    (values (subseq text 0 (or second (length text)))
            (and second (subseq text second))
            (count-status-lines text))))

(defun body-after-head (response)
  "The octets of RESPONSE after its head, as text."
  (subseq response (+ 4 (search +crlfcrlf+ response))))

(test a-head-request-gets-the-head-without-the-body
  "A response to HEAD carries no body, whatever the handler returned (RFC 9110 9.3.2), and has
the Content-Length a GET gets. On a kept-alive connection any body octets would be read as the
start of the next response, so a HEAD and a GET are pipelined and exactly two responses must
arrive, the first with nothing after its head."
  (with-server (port (const-app 200 +ok+ (list "hello")))
    (multiple-value-bind (head get lines) (head-then-get port)
      (is (= 2 lines))
      (is (eql 0 (search "HTTP/1.1 200" head)))
      (is (string= "" (body-after-head head)) "the HEAD response carried a body")
      (is-true get "no second response")
      (when get
        (is (string= "hello" (body-after-head get)))
        (is (string= (header-of get "Content-Length") (header-of head "Content-Length"))
            "HEAD's Content-Length ~S is not GET's ~S"
            (header-of head "Content-Length") (header-of get "Content-Length"))))))

(test a-head-request-for-a-file-gets-its-size-and-no-body
  "A bare pathname body answers HEAD with the file's size as Content-Length and nothing else."
  (uiop:with-temporary-file (:pathname path :type "txt")
    (with-open-file (out path :direction :output :if-exists :supersede)
      (write-string "0123456789abcdef" out))
    (with-server (port (const-app 200 +ok+ path))
      (multiple-value-bind (head get lines) (head-then-get port)
        (is (= 2 lines))
        (is (string= "16" (header-of head "Content-Length")))
        (is (string= "" (body-after-head head)))
        (is (and get (string= "0123456789abcdef" (body-after-head get))))))))

(test a-head-request-to-a-streamed-body-writes-the-head-and-calls-nothing
  "A function body on HEAD: the head a GET would get (chunked), no chunks and no terminating
chunk, and the function is not called. The connection stays usable: the pipelined GET that
follows gets the streamed body."
  (let ((calls (list 0)))
    (with-server (port (lambda (env)
                         (list 200 (list :content-type "text/plain")
                               (lambda (writer)
                                 (when (string= "HEAD" (string (getf env :request-method)))
                                   (sb-ext:atomic-incf (car calls)))
                                 (funcall writer "streamed")))))
      (multiple-value-bind (head get lines) (head-then-get port)
        (is (= 2 lines))
        (is (string-equal "chunked" (header-of head "Transfer-Encoding")))
        (is (string= "" (body-after-head head)) "the HEAD response carried chunks")
        (is (and get (search "streamed" get)))
        (is (= 0 (car calls)) "the body function ran for HEAD")))))

(test a-head-request-to-a-bodiless-status-is-unchanged
  "1xx, 204 and 304 carry no body and no Content-Length on any method (#383); HEAD keeps it
so, and a body the handler supplied is still dropped."
  (dolist (status '(204 304))
    (with-server (port (const-app status +ok+ (list "never sent")))
      (multiple-value-bind (head get lines) (head-then-get port)
        (is (= 2 lines) "status ~D" status)
        (is (null (header-of head "Content-Length")) "status ~D has a Content-Length" status)
        (is (string= "" (body-after-head head)) "status ~D carried a body" status)
        (is (and get (string= "" (body-after-head get))) "status ~D: GET carried a body" status)))))

(test a-header-we-refuse-to-send-becomes-500
  "A CR in a header value is response splitting. It is never sanitised and never sent: the
handler produced a bug, and a bug is a 500."
  (with-server (port (const-app 200 (list :x-evil (format nil "a~AbSet-Cookie: c=1" +cr+))
                                '("body")))
    (is (= 500 (status-of (get* port "GET / HTTP/1.1" "Host: x"))))))

;;; --- refusals, and where each status comes from ----------------------------

(test a-malformed-request-gets-the-parsers-status
  "Not just `an error' -- the status the PARSER chose has to reach the wire, or the security
floor is decided in one place and reported from another."
  (with-server (port (const-app 200 +ok+ '("never")))
    (is (= 400 (status-of (get* port "GET / HTTP/1.1" "Ho st: x")))
        "a space in a header name is 400")
    (is (= 505 (status-of (get* port "GET / HTTP/2.0" "Host: x")))
        "an unsupported version is 505, not 400")
    (is (= 501 (status-of (get* port "POST / HTTP/1.1" "Host: x"
                                "Transfer-Encoding: gzip")))
        "a coding other than chunked is 501 -- refusing beats reading the body as a second request")))

(test the-handler-never-runs-for-a-rejected-request
  "A rejection is decided before the application sees anything. If a malformed request could
reach a handler, the parser would be advice rather than a floor."
  (let ((calls (list 0)))
    (with-server (port (lambda (env) (declare (ignore env))
                         (incf (car calls)) (list 200 +ok+ '("x"))))
      (get* port "GET / HTTP/1.1" "Ho st: x")
      (is (= 0 (car calls))))))

(test an-oversized-body-is-413-before-it-is-read
  "The cap is POLICY and lives here, not in the parser. Answered on the declared length, so
the server never buffers the megabytes it is about to refuse."
  ;; SETF, not LET: the handler runs on the LOOP THREAD, and a dynamic binding in SBCL is
  ;; thread-local. A `let' here would rebind it in the test's own thread and the server
  ;; would go on reading the global value -- a test that passes for the wrong reason, or
  ;; more often fails while the code is right.
  (let ((saved srv:*max-body-octets*))
    (unwind-protect
         (progn
           (setf srv:*max-body-octets* 10)
           (with-server (port (const-app 200 +ok+ '("never")))
             (is (= 413 (status-of (get* port "POST /p HTTP/1.1" "Host: h"
                                                 "Content-Length: 100"))))))
      (setf srv:*max-body-octets* saved))))

;;; --- the octets of requests held at once (*MAX-BUFFERED-OCTETS*) ------------

(defun %until (predicate &optional (seconds 10))
  (loop repeat (* 50 seconds) thereis (funcall predicate) do (sleep 0.02)))

(defun %unfinished-post (port sent declared)
  "A socket on which the first SENT octets of a body of DECLARED have been sent."
  (let ((s (make-instance 'sock:inet-socket :type :stream :protocol :tcp)))
    (sock:socket-connect s #(127 0 0 1) port)
    (let ((stream (sock:socket-make-stream s :input t :output t :element-type '(unsigned-byte 8)
                                             :buffering :full :timeout 10)))
      ;; The server may close while this writes, which is what the test looks for.
      (ignore-errors
       (write-sequence (sb-ext:string-to-octets
                        (format nil "POST / HTTP/1.1~C~CHost: x~C~CContent-Length: ~D~C~C~C~C"
                                #\Return #\Newline #\Return #\Newline declared
                                #\Return #\Newline #\Return #\Newline))
                       stream)
       (write-sequence (make-array sent :element-type '(unsigned-byte 8) :initial-element 97) stream)
       (finish-output stream))
      (values s stream))))

(test the-octets-of-unfinished-bodies-are-bounded-over-all-connections
  "Thirty clients each send most of a body and stop. Before the bound the server held all of it, and
enough of them ended the process."
  (let ((body 200000) (limit 1000000) (sockets '()))
    (let ((max-body srv:*max-body-octets*) (max-held srv:*max-buffered-octets*)
          (overhead srv:*max-chunk-overhead-octets*)
          (server nil))
      (unwind-protect
           (progn
             (setf srv:*max-body-octets* body srv:*max-buffered-octets* limit
                   srv:*max-chunk-overhead-octets* 1000
                   server (srv:start (lambda (env)
                                       (list 200 +ok+ (list (princ-to-string (getf env :content-length)))))
                                     :port 0))
             (let ((port (srv:server-port server)) (most 0))
               (dotimes (i 30)
                 (push (multiple-value-list (%unfinished-post port (- body 10) body)) sockets)
                 (setf most (max most (srv:server-buffered-octets server))))
               (%until (lambda () (>= (srv:server-buffered-octets server) (- limit body 65536))) 5)
               (setf most (max most (srv:server-buffered-octets server)))
               (is (<= most limit) "held ~D octets, over the limit of ~D" most limit)
               (is (> most (floor limit 2)) "control: the bodies were held, ~D octets" most)
               ;; Lower the limit under what is held, and the next request, however small, is
               ;; refused and told so.
               (setf srv:*max-buffered-octets* 1)
               (is (= 503 (status-of (get* port "GET / HTTP/1.1" "Host: x"))))
               (dolist (s sockets) (ignore-errors (sock:socket-close (first s))))
               (setf sockets '())
               (is-true (%until (lambda () (zerop (srv:server-buffered-octets server))))
                        "every octet is given back: ~D left" (srv:server-buffered-octets server))
               (is (= 200 (status-of (get* port "GET / HTTP/1.1" "Host: x"))) "and it still serves")))
        (dolist (s sockets) (ignore-errors (sock:socket-close (first s))))
        (when server (srv:stop server))
        (setf srv:*max-body-octets* max-body srv:*max-buffered-octets* max-held
              srv:*max-chunk-overhead-octets* overhead)))))

(test a-connection-that-sends-ahead-of-its-answer-does-not-fill-the-limit
  "One client posts, and while its handler works sends a second body as large as the limit. The rest of
that body waits in the network, another client is answered meanwhile, and both posts are answered."
  (let* ((gate (sb-thread:make-semaphore)) (entered (sb-thread:make-semaphore))
         (max-body srv:*max-body-octets*) (max-held srv:*max-buffered-octets*)
         (overhead srv:*max-chunk-overhead-octets*) (size 8000000) (server nil) (socket nil) (writer nil))
    (unwind-protect
         (progn
           (setf srv:*max-body-octets* size srv:*max-buffered-octets* 1 srv:*max-chunk-overhead-octets* 1000
                 server (srv:start (lambda (env)
                                     (when (equal "/slow" (getf env :path-info))
                                       (sb-thread:signal-semaphore entered)
                                       (sb-thread:wait-on-semaphore gate :timeout 20))
                                     (list 200 +ok+ (list (format nil "got ~D" (getf env :content-length)))))
                                   :port 0 :workers 2))
           (let ((port (srv:server-port server)))
             (multiple-value-bind (s stream) (%unfinished-post port 5 5)
               (declare (ignore stream))
               (sock:socket-close s))
             (setf socket (make-instance 'sock:inet-socket :type :stream :protocol :tcp))
             (sock:socket-connect socket #(127 0 0 1) port)
             (let ((stream (sock:socket-make-stream socket :input t :output t :buffering :full :timeout 20
                                                           :element-type '(unsigned-byte 8))))
               (flet ((post (path n last)
                        (write-sequence (sb-ext:string-to-octets
                                         (format nil "POST ~A HTTP/1.1~C~CHost: x~C~CConnection: ~A~C~CContent-Length: ~D~C~C~C~C"
                                                 path #\Return #\Newline #\Return #\Newline
                                                 (if last "close" "keep-alive") #\Return #\Newline n
                                                 #\Return #\Newline #\Return #\Newline))
                                        stream)
                        (write-sequence (make-array n :element-type '(unsigned-byte 8) :initial-element 97) stream)
                        (finish-output stream)))
                 (post "/slow" 5 nil)
                 (is-true (sb-thread:wait-on-semaphore entered :timeout 10))
                 (setf writer (sb-thread:make-thread (lambda () (ignore-errors (post "/next" size t)))))
                 (sleep 0.5)
                 (is (< (srv:server-buffered-octets server) 500000)
                     "~D octets are held" (srv:server-buffered-octets server))
                 (is (= 200 (status-of (get* port "GET / HTTP/1.1" "Host: x"))) "another client is answered")
                 (sb-thread:signal-semaphore gate)
                 (let ((answer (make-array 0 :element-type 'character :adjustable t :fill-pointer 0)))
                   (loop for b = (ignore-errors (read-byte stream nil nil)) while b
                         do (vector-push-extend (code-char b) answer))
                   (is-true (search "got 5" answer))
                   (is-true (search (format nil "got ~D" size) answer) "the second body arrived whole"))))
             (is-true (%until (lambda () (zerop (srv:server-buffered-octets server)))))))
      (sb-thread:signal-semaphore gate)
      (when socket (ignore-errors (sock:socket-close socket)))
      (when writer (sb-thread:join-thread writer :default nil :timeout 10))
      (when server (srv:stop server))
      (setf srv:*max-body-octets* max-body srv:*max-buffered-octets* max-held
            srv:*max-chunk-overhead-octets* overhead))))

(defun %call-with-early-sender (app head size function)
  "Start a server for APP, send HEAD, and once APP has signalled its first semaphore send SIZE octets more
from another thread. Then let APP go on, through its second semaphore, and call FUNCTION with the server,
the client's stream and the sending thread. APP is called with the env and the two semaphores."
  (let* ((entered (sb-thread:make-semaphore)) (gate (sb-thread:make-semaphore)) (writer nil)
         (server (srv:start (lambda (env) (funcall app env entered gate)) :port 0 :workers 1))
         (socket (make-instance 'sock:inet-socket :type :stream :protocol :tcp)))
    (unwind-protect
         (progn
           (sock:socket-connect socket #(127 0 0 1) (srv:server-port server))
           (let ((stream (sock:socket-make-stream socket :input t :output t :buffering :full :timeout 60
                                                         :element-type '(unsigned-byte 8))))
             (write-sequence (sb-ext:string-to-octets head) stream)
             (finish-output stream)
             (is-true (sb-thread:wait-on-semaphore entered :timeout 10))
             (setf writer (sb-thread:make-thread
                           (lambda ()
                             (ignore-errors
                              (write-sequence (make-array size :element-type '(unsigned-byte 8) :initial-element 97)
                                              stream)
                              (finish-output stream)
                              :sent))))
             (is-true (%until (lambda () (> (srv:server-buffered-octets server) srv:*max-head-octets*)))
                      "control: the server holds octets sent early")
             (sleep 0.3)
             (is (< (srv:server-buffered-octets server) size) "control: and has stopped reading")
             (sb-thread:signal-semaphore gate)
             (funcall function server stream writer)))
      (sb-thread:signal-semaphore gate)
      (ignore-errors (sock:socket-close socket))
      (when writer (sb-thread:join-thread writer :default nil :timeout 10))
      (srv:stop server))))

(test an-upgrade-gets-everything-its-client-sent-early
  "The client sends 9 MB before the 101. All of it reaches the new protocol, and none of it counts as a
request's octets any more although the connection stays open."
  (let ((size 9000000) (got (list 0)))
    (%call-with-early-sender
     (lambda (env entered gate)
       (declare (ignore env))
       (sb-thread:signal-semaphore entered)
       (sb-thread:wait-on-semaphore gate :timeout 20)
       (list 101 (list :upgrade "x-test")
             (srv:make-upgrade
              (lambda (u)
                (setf (srv:upgraded-on-data u) (lambda (u chunk) (declare (ignore u)) (incf (car got) (length chunk))))))))
     (req "GET / HTTP/1.1" "Host: h" "Connection: Upgrade" "Upgrade: x-test")
     size
     (lambda (server stream writer)
       (declare (ignore stream))
       (is (eq :sent (sb-thread:join-thread writer :default nil :timeout 15)))
       (is-true (%until (lambda () (= size (car got)))) "~D of ~D octets arrived" (car got) size)
       (is (= 0 (srv:server-buffered-octets server)))))))

(test a-connection-that-ends-after-its-answer-is-read-to-its-end
  "The client sends 9 MB after a request with Connection: close. Once the answer is out the server reads and
drops the rest, so the client's writes finish now and not when the server gives up waiting."
  (let ((saved srv:*keep-alive-timeout-ms*))
    (unwind-protect
         (progn
           (setf srv:*keep-alive-timeout-ms* 60000)
           (%call-with-early-sender
            (lambda (env entered gate)
              (declare (ignore env))
              (sb-thread:signal-semaphore entered)
              (sb-thread:wait-on-semaphore gate :timeout 20)
              (list 200 +ok+ '("the-answer")))
            (req "GET / HTTP/1.1" "Host: h" "Connection: close")
            9000000
            (lambda (server stream writer)
              (declare (ignore server))
              (is (eq :sent (sb-thread:join-thread writer :default nil :timeout 15)))
              (let ((answer (with-output-to-string (out)
                              (loop for b = (ignore-errors (read-byte stream nil nil)) while b
                                    do (write-char (code-char b) out)))))
                (is-true (search "the-answer" answer))))))
      (setf srv:*keep-alive-timeout-ms* saved))))

(test a-small-request-is-answered-while-large-bodies-fill-the-limit
  (let ((state (hyperion/server-uv::%make-conn-state)) (saved srv:*max-buffered-octets*))
    (unwind-protect
         (let ((limit (progn (setf srv:*max-buffered-octets* 1) (hyperion/server-uv::%buffered-limit))))
           (flet ((room-p (held n)
                    (setf (hyperion/server-uv::held-octets (hyperion/server-uv::conn-state-held state)) held)
                    (hyperion/server-uv::%room-for-p state n)))
             (is-true (room-p (- limit 100) 100))
             (is-true (room-p limit 100) "a small request")
             (is-false (room-p limit (1+ srv:*max-head-octets*)) "a large one")
             (is-false (room-p (+ limit (floor limit 8)) 100) "and small ones are bounded too")
             (setf (hyperion/server-uv::conn-state-held-here state) srv:*max-head-octets*)
             (is-false (room-p limit 100) "nor a connection that already holds a head's worth")))
      (setf srv:*max-buffered-octets* saved))))

(test a-request-that-arrives-during-a-streamed-response-waits-for-its-end
  (let* ((gate (sb-thread:make-semaphore))
         (server (srv:start (lambda (env)
                              (if (equal "/stream" (getf env :path-info))
                                  (list 200 +ok+ (lambda (write)
                                                   (funcall write "first-half ")
                                                   (sb-thread:wait-on-semaphore gate :timeout 10)
                                                   (funcall write "second-half")))
                                  (list 200 +ok+ '("the-next-answer"))))
                            :port 0 :workers 2))
         (socket (make-instance 'sock:inet-socket :type :stream :protocol :tcp)))
    (unwind-protect
         (progn
           (sock:socket-connect socket #(127 0 0 1) (srv:server-port server))
           (let ((stream (sock:socket-make-stream socket :input t :output t :buffering :full :timeout 20
                                                         :element-type '(unsigned-byte 8)))
                 (answer (make-array 0 :element-type 'character :adjustable t :fill-pointer 0)))
             (labels ((get-it (path connection)
                        (write-sequence (sb-ext:string-to-octets
                                         (format nil "GET ~A HTTP/1.1~C~CHost: x~C~CConnection: ~A~C~C~C~C" path
                                                 #\Return #\Newline #\Return #\Newline connection
                                                 #\Return #\Newline #\Return #\Newline))
                                        stream)
                        (finish-output stream))
                      (read-to (text)
                        (loop until (and text (search text answer))
                              for b = (ignore-errors (read-byte stream nil nil)) while b
                              do (vector-push-extend (code-char b) answer))))
               (get-it "/stream" "keep-alive")
               (read-to "first-half")
               (get-it "/next" "close")
               (sleep 0.3)
               (sb-thread:signal-semaphore gate)
               (read-to nil)
               (let ((half (search "second-half" answer)) (next (search "the-next-answer" answer)))
                 (is-true (and half next (< half next)) "the answers came as ~S" answer)))))
      (sb-thread:signal-semaphore gate)
      (ignore-errors (sock:socket-close socket))
      (srv:stop server))))

(test a-body-counts-until-its-handler-returns-even-when-the-client-has-gone
  (let* ((gate (sb-thread:make-semaphore)) (entered (sb-thread:make-semaphore))
         (server (srv:start (lambda (env) (declare (ignore env))
                              (sb-thread:signal-semaphore entered)
                              (sb-thread:wait-on-semaphore gate :timeout 20)
                              (list 200 +ok+ '("done")))
                            :port 0 :workers 1)))
    (unwind-protect
         (let ((socket (%unfinished-post (srv:server-port server) 50000 50000)))
           (is-true (sb-thread:wait-on-semaphore entered :timeout 10))
           (is (= 50000 (srv:server-buffered-octets server)))
           (sock:socket-close socket)
           (sleep 0.3)
           (is (= 50000 (srv:server-buffered-octets server)) "the handler still has the body")
           (sb-thread:signal-semaphore gate)
           (is-true (%until (lambda () (zerop (srv:server-buffered-octets server))))))
      (sb-thread:signal-semaphore gate)
      (srv:stop server))))

(test a-buffer-that-grew-is-not-kept-for-the-life-of-the-connection
  (let ((state (hyperion/server-uv::%make-conn-state)))
    (hyperion/server-uv::%append-octets state (make-array 500000 :element-type '(unsigned-byte 8)))
    (hyperion/server-uv::%append-octets state #(1 2 3))
    (hyperion/server-uv::%drop-consumed state 500000)
    (is (equalp #(1 2 3) (coerce (hyperion/server-uv::conn-state-buffer state) 'simple-vector)))
    (is (< (array-dimension (hyperion/server-uv::conn-state-buffer state) 0) 65536))))

(defun %deep (n) (if (zerop n) 0 (+ 1 (%deep (1- n)))))

(test a-handler-that-exhausts-the-stack-is-a-500-and-the-server-goes-on
  (dolist (start-args '(() (:workers 1)))
    (let ((server (apply #'srv:start (lambda (env)
                                       (if (string= "/deep" (getf env :path-info))
                                           (list 200 +ok+ (list (princ-to-string (%deep 100000000))))
                                           (list 200 +ok+ '("ok"))))
                         :port 0 start-args)))
      (unwind-protect
           (let ((port (srv:server-port server)))
             (is (= 500 (status-of (get* port "GET /deep HTTP/1.1" "Host: x"))))
             (is (= 500 (status-of (get* port "GET /deep HTTP/1.1" "Host: x"))) "and a second time")
             (is (= 200 (status-of (get* port "GET / HTTP/1.1" "Host: x")))))
        (srv:stop server)))))

;;; --- the seam --------------------------------------------------------------

(test dispatch-is-the-seam-it-claims-to-be
  "*DISPATCH* exists from this commit so that M2's worker pool is a rebinding rather than a
rewrite of the request path. A seam nothing has ever been threaded through is a comment."
  (let ((saved srv:*dispatch*)
        (seen (list 0)))
    (unwind-protect
         (progn
           (setf srv:*dispatch*
                 (lambda (app env k) (incf (car seen)) (funcall k (funcall app env))))
           (with-server (port (const-app 200 +ok+ '("through")))
             (is (string= "through" (body-of (get* port "GET / HTTP/1.1" "Host: x"))))
             (is (= 1 (car seen)) "the request went through *DISPATCH*, not around it")))
      (setf srv:*dispatch* saved))))

;;; --- persistence, pipelining and 100-continue (commit 4) -------------------

(defun exchange (port requests)
  "Send REQUESTS one at a time on ONE connection, reading each response before sending the
next. Sequential keep-alive, the way a browser does it -- deliberately distinct from
pipelining, which writes them all before reading anything. The two exercise different halves
of the drain loop and only one of them is what real clients mostly do."
  (let ((s (make-instance 'sock:inet-socket :type :stream :protocol :tcp)))
    (unwind-protect
         (ports:with-deadline (+io-timeout+ (%what (first requests) port))
           (sock:socket-connect s #(127 0 0 1) port)
           (let ((stream (sock:socket-make-stream s :input t :output t
                                                    :element-type '(unsigned-byte 8))))
             (loop for r in requests
                   do (write-sequence (sb-ext:string-to-octets r :external-format :latin-1)
                                      stream)
                      (force-output stream)
                   collect (read-response stream))))
      (ignore-errors (sock:socket-close s)))))

(defun echo-path-app ()
  (lambda (env) (list 200 +ok+ (list (getf env :path-info)))))

(test two-requests-on-one-connection
  "The point of keep-alive. Sequential, and each answer must belong to its own request --
a server that got the drain wrong answers the second with the first one's body."
  (with-server (port (echo-path-app))
    (let ((rs (exchange port (list (req "GET /one HTTP/1.1" "Host: h")
                                   (req "GET /two HTTP/1.1" "Host: h")))))
      (is (= 2 (length rs)))
      (is (= 200 (status-of (first rs))))
      (is (string= "/one" (body-of (first rs))))
      (is (= 200 (status-of (second rs))))
      (is (string= "/two" (body-of (second rs)))))))

(test pipelined-requests-in-one-write-are-both-answered
  "Both requests in ONE segment. This is what the drain loop is for: a server that handled
the first and went back to waiting for a chunk would stall forever, because the peer is
waiting for responses and has nothing left to send."
  (with-server (port (echo-path-app))
    (let ((rs (converse port (list (concatenate 'string
                                                (req "GET /a HTTP/1.1" "Host: h")
                                                (req "GET /b HTTP/1.1" "Host: h")))
                        :responses 2)))
      (is (string= "/a" (body-of (first rs))))
      (is (string= "/b" (body-of (second rs)))))))

(test a-body-does-not-leak-into-the-next-request
  "The smuggling guard. A POST body and the request behind it arrive in one segment; if the
drain discarded anything but exactly head+body, the second request is parsed starting from
the wrong octet -- and an attacker supplies both halves.

IT ASSERTS THE METHOD, and that is the whole test rather than a detail. A control run with
the drain deliberately broken -- discarding the head but not the body -- PASSED an earlier
version of this test that checked only the status and the path. Left in the buffer, `abcde'
glues onto the front of the next request line, `abcdeGET /second HTTP/1.1' splits into three
parts exactly like a real one, and `abcdeGET' is a perfectly legal method token. So the
smuggled request parses, succeeds, and answers the right path. The METHOD is where the
injected octets actually land, and nothing else in the exchange looks wrong."
  (with-server (port (lambda (env)
                       (list 200 +ok+
                             (list (format nil "~A|~A|~A"
                                           (getf env :request-method)
                                           (getf env :path-info)
                                           (or (getf env :content-length) 0))))))
    (let ((rs (converse port (list (concatenate 'string
                                                (req "POST /first HTTP/1.1" "Host: h"
                                                     "Content-Length: 5")
                                                "abcde"
                                                (req "GET /second HTTP/1.1" "Host: h")))
                        :responses 2)))
      (is (string= "POST|/first|5" (body-of (first rs))))
      (is (= 200 (status-of (second rs)))
          "the request after a body must parse, not be read from the middle of one")
      (is (string= "GET|/second|0" (body-of (second rs)))
          "GET, not ABCDEGET: the body must not have survived into the next request line"))))

(test connection-close-is-honoured
  "A peer that says close gets close, and gets it on the wire as well as on the socket."
  (with-server (port (const-app 200 +ok+ '("bye")))
    (destructuring-bind (responses closed)
        (converse port (list (req "GET / HTTP/1.1" "Host: h" "Connection: close"))
                  :then #'peer-closed-p)
      (is (string= "close" (header-of (first responses) "Connection")))
      (is-true closed "the server must actually close, not merely say so"))))

(test http-1-0-is-not-persistent-unless-it-asks
  "HTTP/1.0's default is the opposite of HTTP/1.1's. Getting this backwards leaves a 1.0
client waiting for a close that never comes."
  (with-server (port (const-app 200 +ok+ '("x")))
    (is (string= "close" (header-of (get* port "GET / HTTP/1.0" "Host: h") "Connection")))
    (is (string= "keep-alive"
                 (header-of (get* port "GET / HTTP/1.0" "Host: h" "Connection: keep-alive")
                            "Connection"))
        "a 1.0 client that asks for persistence gets it")))

(test the-request-cap-ends-the-connection
  ;; SETF, not LET: the server reads this on the LOOP THREAD and a dynamic binding in SBCL
  ;; is thread-local, so a LET here would rebind it in the test's thread only.
  (let ((saved srv:*max-requests-per-connection*))
    (unwind-protect
         (progn
           (setf srv:*max-requests-per-connection* 2)
           (with-server (port (echo-path-app))
             (destructuring-bind (responses closed)
                 (converse port (list (concatenate 'string
                                                   (req "GET /a HTTP/1.1" "Host: h")
                                                   (req "GET /b HTTP/1.1" "Host: h")))
                           :responses 2 :then #'peer-closed-p)
               (is (string= "keep-alive" (header-of (first responses) "Connection")))
               (is (string= "close" (header-of (second responses) "Connection"))
                   "the request that reaches the cap says so rather than closing silently")
               (is-true closed))))
      (setf srv:*max-requests-per-connection* saved))))

;;; The two clock cases. They are separate tests because they are separate answers, and a
;;; server that gives one of them in both situations is wrong in a way a single test hides.

(defmacro with-short-idle-clock ((ms) &body body)
  `(let ((saved srv:*keep-alive-timeout-ms*))
     (unwind-protect (progn (setf srv:*keep-alive-timeout-ms* ,ms) ,@body)
       (setf srv:*keep-alive-timeout-ms* saved))))

(test an-idle-connection-is-closed-silently
  "The ordinary end of a persistent connection. The peer did nothing wrong, so it gets no
status -- and a 408 here would race whatever request it is about to send, answering a
request the server never read."
  (with-short-idle-clock (300)
    (with-server (port (const-app 200 +ok+ '("hi")))
      (destructuring-bind (responses after)
          (converse port (list (req "GET / HTTP/1.1" "Host: h"))
                    :then (lambda (stream) (read-response stream)))
        (is (= 200 (status-of (first responses))))
        (is-false after "an idle timeout sends nothing at all -- not even a 408")))))

(test a-half-sent-request-times-out-with-408
  "The slowloris shape: a head that starts and stops. The parser caps how BIG a head may be
and nothing caps how LONG one may take, so the clock is the only thing standing here."
  (with-short-idle-clock (300)
    (with-server (port (const-app 200 +ok+ '("never")))
      (let ((r (first (converse port (list (concatenate 'string
                                                        "GET / HTTP/1.1" +crlf+
                                                        "Host: h" +crlf+))))))
        (is (= 408 (status-of r))
            "a request left half-sent is told, rather than dropped without explanation")))))

(defun echo-body-app ()
  (lambda (env)
    (let* ((n (getf env :content-length))
           (buf (make-array n :element-type '(unsigned-byte 8))))
      (read-sequence buf (getf env :raw-body))
      (list 200 +ok+ (list (sb-ext:octets-to-string buf :external-format :utf-8))))))

(test expect-100-continue-gets-an-interim-then-the-response
  "The peer is waiting for permission to send its body. Answering only after the body
arrives is a deadlock: it waits for us, we wait for it.

EXCHANGE, not CONVERSE, and that distinction is the test. A client that writes the head and
the body together never needs an interim -- writing both and then looking for a 100 tests
nothing, which is exactly the mistake the first version of this test made."
  (with-server (port (echo-body-app))
    (let ((rs (exchange port (list (req "POST /p HTTP/1.1" "Host: h"
                                        "Content-Length: 5" "Expect: 100-continue")
                                   "abcde"))))
      (is (= 100 (status-of (first rs))))
      (is-false (header-of (first rs) "Content-Length")
                "a 1xx carries no Content-Length -- one here would make the client read the real response's head as a body")
      (is (= 200 (status-of (second rs))))
      (is (string= "abcde" (body-of (second rs)))))))

(test no-interim-when-the-body-already-arrived
  "A client that did not wait gets no 100, and that is correct rather than a shortcut: the
interim exists to unblock a peer, and this peer was never blocked. Sending one anyway would
be a spare message the client must be prepared to skip.

Found by getting the test above wrong, which is the only reason it is pinned here."
  (with-server (port (echo-body-app))
    (let ((rs (converse port (list (concatenate 'string
                                                (req "POST /p HTTP/1.1" "Host: h"
                                                     "Content-Length: 5"
                                                     "Expect: 100-continue")
                                                "abcde"))
                        :responses 1)))
      (is (= 200 (status-of (first rs)))
          "the first message back is the real response, not an interim")
      (is (string= "abcde" (body-of (first rs)))))))

(test an-unknown-expectation-is-417
  "RFC 9110 is blunt: an expectation we do not understand MUST be refused, not ignored.
Ignoring it is the tempting reading and it deadlocks the peer."
  (with-server (port (const-app 200 +ok+ '("never")))
    (is (= 417 (status-of (get* port "POST /p HTTP/1.1" "Host: h"
                                "Content-Length: 5" "Expect: the-moon"))))))

;;; --- chosen through hyperion/server (commit 5) -----------------------------
;;;
;;; Everything above tests the server directly. This section tests the JOIN: that
;;; hyperion/server can choose this backend, start it, and stop it, without hyperion core
;;; depending on it. That join is the whole of commit 5, and it is invisible from either
;;; side alone -- which is why this suite loads both systems while the SOURCE still loads
;;; neither the other way round.

(defmacro with-hyperion-server ((port &rest start-args) &body body)
  "Start through HYPERION/SERVER (not SRV:START) and always stop through it. These tests are
about the transport and send `Host: x', so the request guard is off unless START-ARGS name one;
the guard has its own tests (#1037)."
  (let ((h (gensym "HANDLER")))
    `(let ((,h (hsrv:start ,@start-args :server :uv :port 0 :request-guard :none)))
       (unwind-protect (let ((,port (srv:server-port ,h))) ,@body)
         (hsrv:stop ,h)))))

(test default-server-picks-uv-when-it-is-the-only-one-loaded
  "The selection rule, exercised rather than reasoned about. This image loads hyperion (so
`clack' is present) but NO Clack handler, and hyperion/server-uv. Package presence is the
test, so the native server must be both the only option and the chosen one."
  (is (equal '(:uv) (hsrv:available-servers))
      "no Clack HANDLER is loaded here -- clack itself being present must not count")
  (is (eq :uv (hsrv:default-server))))

(test default-server-says-why-it-chose-uv
  "Here libuv loads, so the reason is :PREFERRED and there is no libuv error (#710)."
  (let ((env (uiop:getenv "HYPERION_SERVER")))
    (unwind-protect
         (progn (setf (uiop:getenv "HYPERION_SERVER") "")
                (is (equal '(:uv :preferred nil) (multiple-value-list (hsrv:default-server)))))
      (setf (uiop:getenv "HYPERION_SERVER") (or env "")))))

(test hyperion-server-start-runs-the-native-backend
  "Chosen, started and served through the framework's own entry point."
  (with-hyperion-server (port (const-app 200 +ok+ '("via hyperion/server")) :log nil)
    (let ((r (get* port "GET / HTTP/1.1" "Host: h")))
      (is (= 200 (status-of r)))
      (is (string= "via hyperion/server" (body-of r))))))

(test the-native-path-frames-without-wrap-content-length
  "START deliberately does NOT apply WRAP-CONTENT-LENGTH for a native backend: that wrapper
exists because a Clack handler with no length header falls back to chunked and meets the
delayed-ACK timer (44 ms a request, ADR-0011). The native encoder measures the body itself.
This is the check that makes skipping it safe rather than merely cheaper."
  (with-hyperion-server (port (const-app 200 +ok+ '("hello")) :log nil)
    (let ((r (get* port "GET / HTTP/1.1" "Host: h")))
      (is (string= "5" (header-of r "Content-Length")))
      (is (= 1 (count-header r "Content-Length"))))))

(test the-logging-wrapper-composes-with-the-native-env
  "HYPERION/LOGGING:WRAP is ON by default and reads the env. Our env is now ours rather than
Clack's, so `it works under the other backend' is not evidence about this one."
  (with-hyperion-server (port (const-app 200 +ok+ '("logged")) :log t)
    (let ((r (get* port "GET /some/path?q=1 HTTP/1.1" "Host: h")))
      (is (= 200 (status-of r)))
      (is (string= "logged" (body-of r))))))

(test stop-through-hyperion-server-actually-stops-it
  "STOP dispatches on the handler, because the handler is what callers hold. If it guessed
Clack it would signal here rather than stopping anything."
  (let* ((h (hsrv:start (const-app 200 +ok+ '("x")) :server :uv :port 0 :log nil :request-guard :none))
         (port (srv:server-port h)))
    (is (= 200 (status-of (get* port "GET / HTTP/1.1" "Host: h"))))
    (finishes (hsrv:stop h))
    (let ((s (make-instance 'sock:inet-socket :type :stream :protocol :tcp)))
      (unwind-protect
           (is-false (handler-case (progn (sock:socket-connect s #(127 0 0 1) port) t)
                       (error () nil))
                     "stopped through hyperion/server means actually stopped")
        (ignore-errors (sock:socket-close s))))))

(test debug-is-refused-out-loud-rather-than-ignored
  "There is no debugger to drop into inside a loop callback, so :debug t cannot be honoured.
Accepting it silently would let an operator believe it did something."
  (let ((warned nil) (handler nil))
    (unwind-protect
         (progn
           (handler-bind ((warning (lambda (c) (setf warned t) (muffle-warning c))))
             (setf handler (hsrv:start (const-app 200 +ok+ '("x"))
                                       :server :uv :port 0 :log nil :debug t
                                       :request-guard :none)))
           (is-true warned ":debug t must warn on a native backend"))
      (when handler (hsrv:stop handler)))))

;;; --- the dispatch seam is asynchronous now (M2) ---------------------------
;;;
;;; *DISPATCH* takes a continuation rather than returning a response, which is what lets a
;;; handler run somewhere other than the loop thread. These assert the new contract; that
;;; the REFACTOR changed no behaviour is asserted by every test above still passing
;;; untouched, which is the stronger claim and the reason none of them were edited.

(defun read-all (stream)
  "Everything remaining on STREAM, to end of stream, as latin-1 text."
  (let ((out (make-array 0 :element-type '(unsigned-byte 8) :adjustable t :fill-pointer 0)))
    (loop for b = (read-byte stream nil nil) while b do (vector-push-extend b out))
    (sb-ext:octets-to-string (coerce out '(vector (unsigned-byte 8)))
                             :external-format :latin-1)))

(defun count-status-lines (text)
  "How many HTTP status lines are in TEXT. Counting on the WIRE rather than trusting a
framed read, because the defect being looked for is a second response nobody asked for."
  (loop with n = 0 with start = 0
        for i = (search "HTTP/1.1 " text :start2 start)
        while i do (incf n) (setf start (+ i 9))
        finally (return n)))

(defmacro with-dispatch ((fn) &body body)
  "Run BODY with *DISPATCH* bound to FN, restoring it however BODY leaves."
  (let ((saved (gensym "SAVED")))
    `(let ((,saved srv:*dispatch*))
       (unwind-protect (progn (setf srv:*dispatch* ,fn) ,@body)
         (setf srv:*dispatch* ,saved)))))

(defun threaded-dispatch (&key (delay 0.0))
  "A dispatcher that answers from ANOTHER THREAD after DELAY -- the thing the continuation
exists to make possible, and the thing that was impossible before M2."
  (lambda (app env k)
    (bt:make-thread
     (lambda ()
       (when (plusp delay) (sleep delay))
       (funcall k (handler-case (funcall app env) (error (e) e)))))))

(test a-deferred-dispatcher-still-answers
  ;; K is called long after *DISPATCH* returned, from a thread that is not the loop's, and
  ;; the response still reaches the client. K routes itself; the dispatcher does not have
  ;; to remember UV:SUBMIT, which is a rule that would fail silently by corrupting rather
  ;; than by signalling.
  (with-dispatch ((threaded-dispatch :delay 0.05))
    (with-server (port (const-app 200 +ok+ (list "deferred")))
      (is (string= "deferred" (body-of (get* port "GET / HTTP/1.1" "Host: x")))))))

(test a-deferred-dispatcher-keeps-pipelined-responses-in-order
  ;; HTTP/1.1 has no request ids: responses are matched to requests BY ORDER. A server that
  ;; answered out of order would not merely reorder replies, it would hand each client
  ;; someone else's. So this dispatcher answers with a DECREASING delay, which inverts
  ;; completion order -- if anything but arrival order decided the wire, this would fail.
  (let ((remaining (list 3)))
    (with-dispatch ((lambda (app env k)
                      (let ((delay (* 0.05 (decf (car remaining)))))
                        (bt:make-thread
                         (lambda ()
                           (when (plusp delay) (sleep delay))
                           (funcall k (handler-case (funcall app env) (error (e) e))))))))
      (with-server (port (echo-path-app))
        (let ((rs (converse port (list (concatenate 'string
                                                    (req "GET /a HTTP/1.1" "Host: h")
                                                    (req "GET /b HTTP/1.1" "Host: h")
                                                    (req "GET /c HTTP/1.1" "Host: h")))
                            :responses 3)))
          (is (equal '("/a" "/b" "/c") (mapcar #'body-of rs))
              "answered in ARRIVAL order, not completion order"))))))

(test a-dispatcher-that-calls-back-twice-writes-one-response
  ;; Two responses on one request is response smuggling with the server supplying both
  ;; halves. The guard lives in %COMPLETE rather than in a documented rule, because a
  ;; dispatcher that both signals and calls back is easy to write by accident.
  (with-dispatch ((lambda (app env k)
                    (let ((r (handler-case (funcall app env) (error (e) e))))
                      (funcall k r)
                      (funcall k r))))
    (with-server (port (const-app 200 +ok+ (list "once")))
      (let ((raw (second (converse port (list (req "GET / HTTP/1.1" "Host: x"
                                                   "Connection: close"))
                                   :responses 0 :then #'read-all))))
        (is (= 1 (count-status-lines raw))
            "exactly one status line reached the wire")))))

(test a-dispatcher-that-signals-becomes-a-500
  ;; The DISPATCHER failing is not the handler failing -- a pool that cannot accept work,
  ;; or a seam somebody rebound badly. Without its own boundary that condition escapes into
  ;; uv's callback guard, which absorbs it, and the request hangs until the client gives up.
  (with-dispatch ((lambda (app env k)
                    (declare (ignore app env k))
                    (error "the dispatcher itself is broken")))
    (with-server (port (const-app 200 +ok+ (list "unreached")))
      (is (= 500 (status-of (get* port "GET / HTTP/1.1" "Host: x")))))))

;;; --- the worker pool as a dispatcher (M2) ---------------------------------

(test pool-dispatch-runs-handlers-off-the-loop-thread
  ;; The point of M2's first half. Recorded by the handler itself rather than inferred:
  ;; the thread it ran on must not be the one the loop owns.
  (let ((p (pool:make-pool :size 2 :name "test-pool"))
        (threads (list nil)))
    (unwind-protect
         (with-dispatch ((srv:pool-dispatch p))
           (with-server (port (lambda (env)
                                (declare (ignore env))
                                (push sb-thread:*current-thread* (car threads))
                                (list 200 +ok+ (list "worked"))))
             (is (string= "worked" (body-of (get* port "GET / HTTP/1.1" "Host: x"))))
             (is (search "test-pool" (sb-thread:thread-name (first (car threads))))
                 "it ran on a POOL thread, not on the loop")))
      (pool:stop-pool p))))

(test a-slow-handler-no-longer-blocks-other-connections
  ;; The defect M2 exists to fix, as a test. With the inline dispatcher there is one loop
  ;; thread, so a handler that blocks blocks EVERY connection; with a pool it occupies one
  ;; worker. The gate makes the first request block until the second has been answered --
  ;; which can only happen if the two are not sharing a thread.
  (let ((p (pool:make-pool :size 4 :name "slow-pool"))
        (gate (sb-thread:make-semaphore)))
    (unwind-protect
         (with-dispatch ((srv:pool-dispatch p))
           (with-server (port (lambda (env)
                                (if (string= "/slow" (getf env :path-info))
                                    (progn (sb-thread:wait-on-semaphore gate :timeout 10)
                                           (list 200 +ok+ (list "slow")))
                                    (list 200 +ok+ (list "fast")))))
             (let ((slow (bt:make-thread
                          (lambda () (get* port "GET /slow HTTP/1.1" "Host: x")))))
               ;; the fast request must be answerable while /slow is still parked
               (is (string= "fast" (body-of (get* port "GET /fast HTTP/1.1" "Host: x")))
                   "answered while a handler was blocked -- impossible on one loop thread")
               (sb-thread:signal-semaphore gate)
               (is (string= "slow" (body-of (aion/test-threads:join slow)))))))
      (sb-thread:signal-semaphore gate 10)
      (pool:stop-pool p))))

(test a-full-pool-answers-503-rather-than-queueing-forever
  ;; A refusal is answered, not dropped and not waited for. Waiting for a slot would block
  ;; the loop thread, which is the defect the pool removes, reintroduced by the pool.
  (let ((p (pool:make-pool :size 1 :queue-limit 0 :name "tiny-pool"))
        (gate (sb-thread:make-semaphore)))
    (unwind-protect
         (with-dispatch ((srv:pool-dispatch p))
           (with-server (port (lambda (env)
                                (declare (ignore env))
                                (sb-thread:wait-on-semaphore gate :timeout 10)
                                (list 200 +ok+ (list "eventually"))))
             (let ((parked (bt:make-thread
                            (lambda () (get* port "GET /a HTTP/1.1" "Host: x")))))
               ;; wait until the single worker is genuinely occupied
               (%wait-until (lambda () (= 1 (pool:pool-busy p))))
               (is (= 1 (pool:pool-busy p)))
               (let ((r (get* port "GET /b HTTP/1.1" "Host: x")))
                 (is (= 503 (status-of r)))
                 (is (string= "1" (header-of r "Retry-After"))
                     "and it says when to come back"))
               (sb-thread:signal-semaphore gate)
               (is (= 200 (status-of (aion/test-threads:join parked)))))))
      (sb-thread:signal-semaphore gate 10)
      (pool:stop-pool p))))

;;; --- :workers on start: a worker pool per server (#324) ----------------------------------

(defun %worker-threads ()
  "The live threads a :WORKERS server made for its handlers, by their pool's name."
  (remove-if-not (lambda (th) (search "server-uv-worker" (sb-thread:thread-name th)))
                 (sb-thread:list-all-threads)))

(test workers-on-hyperion-start-keep-a-slow-handler-from-blocking-others
  ;; The #324 defect, through the entry point an app calls. The gate makes /slow wait until
  ;; /fast has been answered, which one handler thread cannot do.
  (let ((gate (sb-thread:make-semaphore)))
    (unwind-protect
         (with-hyperion-server (port (lambda (env)
                                       (if (string= "/slow" (getf env :path-info))
                                           (progn (sb-thread:wait-on-semaphore gate :timeout 10)
                                                  (list 200 +ok+ (list "slow")))
                                           (list 200 +ok+ (list "fast"))))
                                     :log nil :workers 2)
           (let ((slow (bt:make-thread
                        (lambda () (get* port "GET /slow HTTP/1.1" "Host: x")))))
             (is (string= "fast" (body-of (get* port "GET /fast HTTP/1.1" "Host: x")))
                 "answered while another handler was blocked")
             (sb-thread:signal-semaphore gate)
             (is (string= "slow" (body-of (aion/test-threads:join slow))))))
      (sb-thread:signal-semaphore gate 10))))

(test workers-run-handlers-on-the-servers-own-pool-and-leave-dispatch-alone
  (let ((dispatch-before srv:*dispatch*))
  (flet ((handler-thread (workers)
           (let ((ran-on nil))
             (with-hyperion-server (port (lambda (env)
                                           (declare (ignore env))
                                           (setf ran-on (sb-thread:thread-name sb-thread:*current-thread*))
                                           (list 200 +ok+ (list "x")))
                                         :log nil :workers workers)
               (get* port "GET / HTTP/1.1" "Host: x"))
             ran-on)))
    (is (search "server-uv-worker" (handler-thread 2))
        "with :workers the handler ran on the server's worker pool")
    (is (not (search "server-uv-worker" (or (handler-thread nil) "")))
        "control: without it, it did not")
    ;; Compared with its value before, not with the inline default: the property is that no
    ;; server changed it, whatever it was (a run of this suite with a pool *DISPATCH* and
    ;; several loops, #463, sets it).
    (is (eq srv:*dispatch* dispatch-before)
        "and the global *DISPATCH* was not changed by either server"))))

(test start-gives-uv-two-workers-unless-told-otherwise
  "START with no :WORKERS runs the handler on a pool of two, as HYPERION/DESKTOP:RUN-APP and
HYPERION/DEV:SERVE do (#710). Control: :WORKERS NIL, given explicitly, runs it inline."
  (flet ((serve-once (&rest workers)
           (let* ((ran-on nil) (threads 0)
                  (h (apply #'hsrv:start
                            (lambda (env)
                              (declare (ignore env))
                              (setf ran-on (sb-thread:thread-name sb-thread:*current-thread*)
                                    threads (length (%worker-threads)))
                              (list 200 +ok+ (list "x")))
                            :server :uv :port 0 :log nil :request-guard :none workers)))
             (unwind-protect (get* (srv:server-port h) "GET / HTTP/1.1" "Host: x")
               (hsrv:stop h))
             (values ran-on threads))))
    (multiple-value-bind (ran-on threads) (serve-once)
      (is (search "server-uv-worker" (or ran-on "")) "no :workers: the handler ran on the pool")
      (is (= 2 threads) "and the pool has two threads"))
    (is (not (search "server-uv-worker" (or (serve-once :workers nil) "")))
        "control: :workers nil ran it on the loop thread")))

(test stop-ends-the-worker-threads-start-made
  (let ((h (hsrv:start (const-app 200 +ok+ '("x")) :server :uv :port 0 :log nil :workers 3 :request-guard :none)))
    (is (= 200 (status-of (get* (srv:server-port h) "GET / HTTP/1.1" "Host: x"))))
    (is (= 3 (length (%worker-threads))) "control: the server made three worker threads")
    (hsrv:stop h)
    (is (%wait-until (lambda () (null (%worker-threads))))
        "and STOP ended them")))

(test a-start-that-fails-to-bind-leaves-no-worker-threads
  (let ((h (srv:start (const-app 200 +ok+ '("x")) :port 0)))
    (unwind-protect
         (progn
           (is (null (%worker-threads)) "control: no worker threads before")
           (is (typep (nth-value 1 (ignore-errors
                                    (srv:start (const-app 200 +ok+ '("y"))
                                               :port (srv:server-port h) :workers 3)))
                      'error)
               "the port is taken, so the second start fails")
           (is (null (%worker-threads)) "and it left no worker threads behind"))
      (srv:stop h))))

(test stop-does-not-wait-forever-for-a-handler-that-never-returns
  (let ((gate (sb-thread:make-semaphore))
        (entered (sb-thread:make-semaphore)))
    (unwind-protect
         (let* ((srv::*stop-wait-seconds* 0.5)
                (h (hsrv:start (lambda (env)
                                 (declare (ignore env))
                                 (sb-thread:signal-semaphore entered)
                                 (sb-thread:wait-on-semaphore gate :timeout 30)
                                 (list 200 +ok+ (list "late")))
                               :server :uv :port 0 :log nil :workers 1 :request-guard :none))
                (port (srv:server-port h))
                ;; THREAD-LIFETIME: scoped -- its request fails once the server stops, and it
                ;; is joined below.
                (client (bt:make-thread
                         (lambda () (ignore-errors (get* port "GET / HTTP/1.1" "Host: x"))))))
           (is (sb-thread:wait-on-semaphore entered :timeout 10) "control: the handler is running")
           (let ((start (get-internal-real-time)))
             (hsrv:stop h)
             (is (< (/ (- (get-internal-real-time) start) internal-time-units-per-second) 5)
                 "STOP returned without waiting for the handler"))
           (sb-thread:signal-semaphore gate 10)
           (aion/test-threads:join client))
      (sb-thread:signal-semaphore gate 10)
      (%wait-until (lambda () (null (%worker-threads)))))))

;;; --- a streamed body (pre-publication issue 117 M2) ---------------------------------------------
;;;
;;; The framing assertions matter more here than anywhere else in this file. A fixed-length
;;; response that is wrong is one wrong response; a chunked one that is wrong DESYNCHRONISES
;;; the connection, so every request after it is answered against garbage. And the failure
;;; is invisible in a single exchange -- which is why these read the wire rather than the
;;; parsed body, and assert the terminator explicitly.

(defun stream-app (&rest chunks)
  "An app whose body is a FUNCTION -- hyperion's streaming shape."
  (lambda (env)
    (declare (ignore env))
    (list 200 (list :content-type "text/plain; charset=utf-8")
          (lambda (writer) (dolist (c chunks) (funcall writer c))))))

(defun chunk-sizes (response)
  "The declared size of each chunk, in order, read off the wire as hex."
  (let ((body (body-of response)) (sizes '()) (i 0))
    (loop
      (let ((eol (search +crlf+ body :start2 i)))
        (unless eol (return))
        (let ((n (parse-integer body :start i :end eol :radix 16 :junk-allowed t)))
          (unless n (return))
          (push n sizes)
          (when (zerop n) (return))
          (setf i (+ eol 2 n 2)))))
    (nreverse sizes)))

(test a-streamed-body-is-chunked-and-carries-no-length
  (with-server (port (stream-app "alpha" "beta"))
    (let ((r (stream-get port "GET / HTTP/1.1" "Host: x")))
      (is (= 200 (status-of r)))
      (is (string-equal "chunked" (header-of r "Transfer-Encoding")))
      (is-false (header-of r "Content-Length")
                "a length beside chunked framing is two framings that disagree"))))

(test each-chunk-declares-the-length-that-follows-it
  "The invariant ENCODE-HEAD enforces once per response, now once per chunk. Read off the
wire rather than trusted: a size that disagrees with its octets desynchronises everything
after it on the connection."
  (with-server (port (stream-app "alpha" "bb" "0123456789012345"))
    (let ((r (stream-get port "GET / HTTP/1.1" "Host: x")))
      (is (equal '(5 2 16 0) (chunk-sizes r))
          "three chunks of the right sizes, then the terminator"))))

(test a-streamed-body-ends-with-the-terminating-chunk
  "Its absence is not a missing byte, it is a hung client: the peer waits for a chunk that
never comes."
  (with-server (port (stream-app "x"))
    (let ((r (stream-get port "GET / HTTP/1.1" "Host: x")))
      (is-true (search (concatenate 'string +crlf+ "0" +crlf+ +crlf+) (body-of r))
               "the zero-length chunk and the empty trailer section"))))

(test an-empty-write-is-a-no-op-and-not-the-end-of-the-stream
  "THE ONE THAT WOULD BE FOUND IN PRODUCTION. A handler yielding an empty string is an
ordinary accident; writing it as a chunk would end the response while the server believed it
was still streaming, and everything after would be read as the next message."
  (with-server (port (stream-app "a" "" "b" nil "c"))
    (let ((r (stream-get port "GET / HTTP/1.1" "Host: x")))
      (is (equal '(1 1 1 0) (chunk-sizes r))
          "the empty and NIL writes produced no chunk at all, and did not terminate")
      (is-true (search "a" (body-of r)))
      (is-true (search "c" (body-of r)) "the stream continued past the empty write"))))

(test a-multibyte-chunk-declares-its-OCTET-length-not-its-character-count
  "A size in characters would be short by the continuation bytes, and the client would read
the next chunk's size line out of the middle of this one's data."
  (with-server (port (stream-app "n" (string (code-char 233))))
    (let ((r (stream-get port "GET / HTTP/1.1" "Host: x")))
      (is (equal '(1 2 0) (chunk-sizes r))
          "U+00E9 is two octets in UTF-8, and the size line has to say two"))))

(test a-body-that-signals-midstream-truncates-rather-than-completing
  "Once a 200 is on the wire there is no status left to change: the only honest report is a
message that never ends properly. Completing it would tell the client the response was
whole, which is the failure -- a silent truncation the application believes it delivered."
  (with-server (port (lambda (env)
                       (declare (ignore env))
                       (list 200 +ok+ (lambda (writer)
                                        (funcall writer "partial")
                                        (error "boom")))))
    (let ((r (stream-get port "GET / HTTP/1.1" "Host: x")))
      (is (= 200 (status-of r)) "the head was already written; it cannot become a 500")
      (is-true (search "partial" (body-of r)))
      (is-false (search (concatenate 'string +crlf+ "0" +crlf+ +crlf+) (body-of r))
                "NO terminator -- the client must see this as truncated, not complete"))))

;;; --- a streamed body to an HTTP/1.0 client (#1244) -------------------------------------
;;;
;;; HTTP/1.0 has no chunked transfer coding, so an HTTP/1.0 client reads chunk-size lines as
;;; part of the body. Its streamed body is sent with no Transfer-Encoding and no
;;; Content-Length, and its end is the connection closing (RFC 9112 6.3, rule 8). Each test
;;; reads to end of stream, which is how an HTTP/1.0 client reads such a body.

(test an-http-1-0-request-for-a-streamed-body-gets-no-transfer-encoding
  "The body arrives exactly as written, with no chunk-size lines in it, and the connection
closes after it, because closing is the only end an HTTP/1.0 client can recognise."
  (with-server (port (stream-app "alpha" "" "beta" (string (code-char 233))))
    (let ((r (raw-exchange port (req "GET / HTTP/1.0"))))
      (is (= 200 (status-of r)) "~S" r)
      (is-false (header-of r "Transfer-Encoding")
                "an HTTP/1.0 client cannot decode chunked framing: ~S" r)
      (is-false (header-of r "Content-Length")
                "a streamed body has no length to declare")
      (is (string-equal "close" (header-of r "Connection")))
      (is (string= (sb-ext:octets-to-string
                    (sb-ext:string-to-octets (format nil "alphabeta~C" (code-char 233))
                                             :external-format :utf-8)
                    :external-format :latin-1)
                   (body-of r))
          "the body is the written octets and nothing else: ~S" (body-of r)))))

(test an-http-1-0-keep-alive-request-for-a-streamed-body-is-still-closed
  "An HTTP/1.0 client that asks for keep-alive still has no way to find the end of a body of
unknown length except the connection closing, so the server closes it. Before #1244 the
body was chunked and the connection stayed open after it until the idle timeout."
  (with-server (port (stream-app "alpha" "beta"))
    (let ((r (raw-exchange port (req "GET / HTTP/1.0" "Connection: keep-alive"))))
      (is (= 200 (status-of r)) "~S" r)
      (is-false (header-of r "Transfer-Encoding") "~S" r)
      (is (string-equal "close" (header-of r "Connection")))
      (is (string= "alphabeta" (body-of r)) "~S" (body-of r)))))

(test an-http-1-0-head-request-to-a-streamed-body-gets-no-transfer-encoding
  "HEAD gets the head a GET would get, and over HTTP/1.0 that head has no Transfer-Encoding."
  (with-server (port (stream-app "never"))
    (let ((r (raw-exchange port (req "HEAD / HTTP/1.0"))))
      (is (= 200 (status-of r)) "~S" r)
      (is-false (header-of r "Transfer-Encoding") "~S" r)
      (is (string= "" (body-of r)) "the HEAD response carried a body: ~S" r))))

(test an-http-1-1-request-for-a-streamed-body-is-still-chunked
  "The control for the three tests above: the same apps over HTTP/1.1 are chunked, so those
tests are about the request's version and not about the app."
  (with-server (port (stream-app "alpha" "beta"))
    (let ((r (raw-exchange port (req "GET / HTTP/1.1" "Host: x" "Connection: close"))))
      (is (string-equal "chunked" (header-of r "Transfer-Encoding")) "~S" r)
      (is (equal '(5 4 0) (chunk-sizes r))))))

(test a-streamed-response-refuses-a-header-it-would-not-send
  "Response splitting does not become safe because the body is streamed, and refusing is
still possible HERE -- the head has not been written yet, so it can still become a 500."
  (with-server (port (lambda (env)
                       (declare (ignore env))
                       (list 200 (list :x-evil (format nil "a~AbSet-Cookie: c=1" +cr+))
                             (lambda (writer) (funcall writer "never")))))
    (let ((r (get* port "GET / HTTP/1.1" "Host: x")))
      (is (= 500 (status-of r)))
      (is-false (search "never" r) "and nothing the body would have written reached the wire"))))

(test a-connection-survives-a-stream-and-serves-the-next-request
  "The stream owns the connection until it ends, and then gives it back. Getting this wrong
in either direction is invisible in a single exchange: resuming early interleaves the next
response into this one, closing early truncates a stream that was fine."
  (with-server (port (lambda (env)
                       (if (string= "/stream" (getf env :path-info))
                           (list 200 +ok+ (lambda (writer) (funcall writer "streamed")))
                           (list 200 +ok+ '("plain")))))
    ;; Sequential rather than pipelined, and read with two DIFFERENT framings -- the first
    ;; response has no Content-Length to frame by and the second has no terminator. A
    ;; harness that used one reader for both could not tell a correct connection from a
    ;; desynchronised one, which is the only thing this test is for.
    (let ((sock (make-instance 'sock:inet-socket :type :stream :protocol :tcp)))
      (unwind-protect
           (ports:with-deadline (+io-timeout+ (%what "GET /stream, then GET /" port))
             (sock:socket-connect sock #(127 0 0 1) port)
             (let ((st (sock:socket-make-stream sock :input t :output t
                                                     :element-type '(unsigned-byte 8))))
               (flet ((send (line)
                        (write-sequence (sb-ext:string-to-octets
                                         (req line "Host: x") :external-format :latin-1)
                                        st)
                        (force-output st)))
                 (send "GET /stream HTTP/1.1")
                 (let ((first* (read-chunked-response st)))
                   (is-true (search "streamed" first*))
                   (is-true (search (concatenate 'string +crlf+ "0" +crlf+ +crlf+) first*)
                            "the stream ended properly, so the connection is ours again"))
                 (send "GET /plain HTTP/1.1")
                 (let ((second* (read-response st)))
                   (is (= 200 (status-of second*)))
                   (is (string= "plain" (body-of second*))
                       "the second response is the second request's, whole -- not a
fragment of the first, and not offset by a terminator nobody consumed")))))
        (ignore-errors (sock:socket-close sock))))))

;;; --- the one streaming case that is never correct --------------------------

(defun sse-app ()
  (lambda (env)
    (declare (ignore env))
    (list 200 (list :content-type "text/event-stream")
          (lambda (writer) (funcall writer "data: x")))))

(test an-sse-stream-is-refused-on-the-loop-thread
  "A finite body on the loop thread is a documented cost and the author's call. An SSE body
NEVER RETURNS, so under the inline dispatcher the loop stops accepting connections forever
-- and the symptom, `the whole server went unresponsive', points nowhere near the handler
that did it. So the always-wrong case is refused rather than documented, exactly as a
zero-length chunk is. The inline dispatcher and one loop are pinned, because they are the
premise: a server of several loops refuses the inline dispatcher at START (#463)."
  (with-dispatch (srv:*inline-dispatch*)
    (with-server (port (sse-app) :loops 1)
      (is (= 500 (status-of (get* port "GET / HTTP/1.1" "Host: x")))
          "refused BEFORE the head, so it can still be a status rather than a truncation"))))

(test the-same-sse-stream-is-served-once-a-pool-is-dispatching
  "The refusal is about WHERE the body runs, not about SSE -- so it must lift when that
changes. Without this the previous test is satisfied by a server that never streams SSE at
all, which is a different and much worse thing to have built."
  ;; SETF-and-restore, not a dynamic binding. The server runs on its own loop thread, which
  ;; would not see a LET of a special made in this one -- the binding would be invisible
  ;; exactly where it is read, and the test would report the refusal it was written to
  ;; disprove. (It did, once: a false NEGATIVE that looks exactly like a true positive, in a
  ;; test whose whole job is to tell those apart. It would have "confirmed" the guard while
  ;; proving nothing about it.)
  ;;
  ;; %SRV-WITH-GLOBALS in hyperion/tests/server-tests.lisp exists for this same reason and
  ;; says so; this suite has no equivalent, which is why the trap was still here to fall
  ;; into.
  (let ((pool (pool:make-pool :size 2))
        (previous srv:*dispatch*))
    (unwind-protect
         (progn
           (setf srv:*dispatch* (srv:pool-dispatch pool))
           (with-server (port (sse-app))
             (let ((r (stream-get port "GET / HTTP/1.1" "Host: x")))
               (is (= 200 (status-of r)))
               (is-true (search "data: x" r) "~S" r))))
      (setf srv:*dispatch* previous)
      (pool:stop-pool pool))))

(test a-finite-stream-is-still-served-on-the-loop-thread
  "The refusal is narrow ON PURPOSE. A streamed body that ends is legitimate under the
inline dispatcher and must stay that way, or the guard has quietly outlawed streaming."
  (with-server (port (stream-app "a" "b"))
    (is (= 200 (status-of (stream-get port "GET / HTTP/1.1" "Host: x"))))))

;;; --- open SSE streams hold workers (#1447) -----------------------------------

(defun endless-sse-app (stop)
  "/events is an SSE stream that writes a record every 50 ms until (CAR STOP) is true or the
client has gone; anything else answers \"pong\" at once."
  (lambda (env)
    (if (string= "/events" (getf env :path-info))
        (list 200 (list :content-type "text/event-stream")
              (lambda (writer)
                (loop until (car stop)
                      do (funcall writer (format nil "data: x~%~%"))
                         (sleep 0.05))))
        (list 200 +ok+ '("pong")))))

(defun open-sse-stream (port)
  "Open /events on PORT and read until its first record arrives. Returns the socket, still
open, and what was read."
  (let ((s (make-instance 'sock:inet-socket :type :stream :protocol :tcp)))
    (ports:with-deadline (+io-timeout+ (%what "GET /events" port))
      (sock:socket-connect s #(127 0 0 1) port)
      (let ((st (sock:socket-make-stream s :input t :output t :element-type '(unsigned-byte 8))))
        (write-sequence (sb-ext:string-to-octets (req "GET /events HTTP/1.1" "Host: x")
                                                 :external-format :latin-1)
                        st)
        (force-output st)
        (values s (read-until st "data: x"))))))

(test a-request-gets-503-at-once-when-open-sse-streams-hold-every-worker
  "An SSE body never returns, so each open stream holds a worker. With as many streams open as
there are workers, a request used to wait in the pool's queue until a stream ended, with no
answer at all (#1447). It now gets 503 at once, a further stream gets 503 before any head,
and a worker comes back to the pool once a stream's client has gone."
  (let ((stop (list nil))
        (sockets '()))
    (unwind-protect
         (with-server (port (endless-sse-app stop) :workers 2)
           (dotimes (i 2)
             (multiple-value-bind (s got) (open-sse-stream port)
               (push s sockets)
               (is (and (search "200 OK" got) (search "data: x" got))
                   "stream ~D of 2 opened and sent a record: ~S" (1+ i) got)))
           (let* ((start (get-internal-real-time))
                  (r (get* port "GET /ping HTTP/1.1" "Host: x"))
                  (seconds (/ (- (get-internal-real-time) start) internal-time-units-per-second)))
             (is (= 503 (status-of r)) "a plain request while streams hold both workers: ~S" r)
             (is (equal "1" (header-of r "Retry-After")) "the 503 says when to retry: ~S" r)
             (is (< seconds 2) "the 503 came at once, not after a wait: ~,3F s" seconds))
           (is (= 503 (status-of (get* port "GET /events HTTP/1.1" "Host: x")))
               "a request for a third stream is refused before its handler runs")
           ;; The stream's body sees the client has gone at its next write, within 50 ms, and
           ;; its worker returns to the pool.
           (sock:socket-close (pop sockets))
           (let ((status (loop repeat 100
                               for st = (status-of (get* port "GET /ping HTTP/1.1" "Host: x"))
                               when (= 200 st) return st
                               do (sleep 0.05))))
             (is (eql 200 status) "a request is served once one stream has closed")))
      (setf (car stop) t)
      (dolist (s sockets) (ignore-errors (sock:socket-close s))))))

(defun %await (cell what &optional (ready (lambda () (car cell))))
  "Wait until READY, by default (CAR CELL), is true, for at most +IO-TIMEOUT+ seconds, then
signal naming WHAT."
  (loop with deadline = (+ (get-internal-real-time) (* +io-timeout+ internal-time-units-per-second))
        until (funcall ready)
        do (when (> (get-internal-real-time) deadline)
             (error "Timed out waiting for ~A." what))
           (sleep 0.01)))

(defun %send-request (port request)
  "Connect to PORT and send REQUEST. Returns the socket and its stream, nothing read yet."
  (let* ((s (make-instance 'sock:inet-socket :type :stream :protocol :tcp)))
    (sock:socket-connect s #(127 0 0 1) port)
    (let ((st (sock:socket-make-stream s :input t :output t :element-type '(unsigned-byte 8))))
      (write-sequence (sb-ext:string-to-octets request :external-format :latin-1) st)
      (force-output st)
      (values s st))))

(test a-stream-whose-handler-ran-and-found-no-worker-gets-503-with-retry-after
  "A request for a stream is admitted while a worker is free, and its handler runs. By the time
the handler returns, other streams may have claimed every worker. That stream is refused at
the claim, before its head is written, with the same 503 and Retry-After the dispatcher sends,
and its connection is closed (#1447). The handlers of streams S and X are held on gates, so
the order is fixed rather than timed: one stream is open; S's handler starts on the second
worker; X is admitted and queued; S is released and its claim takes the last worker, which
its head arriving shows; then X is released and its claim fails."
  (let* ((stop (list nil)) (gate-s (list nil)) (gate-x (list nil)) (s-running (list nil))
         (app (lambda (env)
                (let ((path (getf env :path-info)))
                  (cond ((string= path "/events-s")
                         (setf (car s-running) t)
                         (%await gate-s "gate S"))
                        ((string= path "/events-x") (%await gate-x "gate X")))
                  (list 200 (list :content-type "text/event-stream")
                        (lambda (writer)
                          (loop until (car stop)
                                do (funcall writer (format nil "data: x~%~%"))
                                   (sleep 0.05)))))))
         (sockets '()))
    (unwind-protect
         (let* ((server (srv:start app :port 0 :workers 2))
                (port (srv:server-port server))
                (pool (srv::server-workers server)))
          (unwind-protect
           (ports:with-deadline (+io-timeout+ (%what "GET /events-x" port))
             (push (open-sse-stream port) sockets)
             (multiple-value-bind (socket-s stream-s)
                 (%send-request port (req "GET /events-s HTTP/1.1" "Host: x"))
               (push socket-s sockets)
               ;; S's handler holds the second worker before X is sent. Sent together, the two
               ;; can reach different loops in either order, and X's handler would take it.
               (%await s-running "S's handler to start")
               (multiple-value-bind (socket-x stream-x)
                   (%send-request port (req "GET /events-x HTTP/1.1" "Host: x"))
                 (push socket-x sockets)
                 ;; X is admitted before S is released: both workers are busy (stream 1's
                 ;; body and S's handler) and X's handler is the one job waiting.
                 (%await (list nil) "X's handler to be queued"
                         (lambda () (and (= 2 (pool:pool-busy pool))
                                         (= 1 (pool:pool-queued pool)))))
                 (setf (car gate-s) t)
                 (is (search "200 OK" (read-until stream-s "200 OK"))
                     "stream S claimed the last worker and its head was written")
                 (setf (car gate-x) t)
                 (let ((r (read-response stream-x)))
                   (is (= 503 (status-of r)) "stream X found no worker at its claim: ~S" r)
                   (is (equal "1" (header-of r "Retry-After"))
                       "its 503 says when to retry, as the dispatcher's does: ~S" r)
                   (is (equal "close" (header-of r "Connection"))
                       "its connection is closed: ~S" r)
                   (is-true (peer-closed-p stream-x) "the server closed X's connection")))))
            (setf (car stop) t (car gate-s) t (car gate-x) t)
            (dolist (s sockets) (ignore-errors (sock:socket-close s)))
            (srv:stop server)))
      (setf (car stop) t (car gate-s) t (car gate-x) t)
      (dolist (s sockets) (ignore-errors (sock:socket-close s))))))

;;; --- SSE end to end: feed -> records -> chunks -> socket -------------------

(defun read-until (stream marker &key (limit 4096))
  "Read from STREAM until MARKER has been seen COUNT times or LIMIT octets have arrived.

An SSE stream NEVER ENDS, so no framing rule can tell a test when to stop -- it has to stop
on what it came to see. LIMIT is the guard that turns a hung server into a failed assertion
instead of a suite that never returns."
  (let ((seen (make-array 0 :element-type 'character :adjustable t :fill-pointer 0)))
    (dotimes (i limit)
      (let ((b (read-byte stream nil nil)))
        (unless b (return))
        (vector-push-extend (code-char b) seen)
        (when (search marker seen) (return))))
    (coerce seen 'string)))

(test an-sse-feed-reaches-the-socket-as-chunked-records
  "The whole path in one test: a feed coalescing per key, a subscription's rate, SSE records,
chunked framing, a real socket. Each layer is tested on its own; this is the one that fails
if two of them disagree about who writes what."
  (let ((pool (pool:make-pool :size 2))
        (previous srv:*dispatch*)
        (prices (feed:make-feed)))
    (unwind-protect
         (progn
           (setf srv:*dispatch* (srv:pool-dispatch pool))
           (feed:publish prices :acme 101)
           (with-server (port (lambda (env)
                                (declare (ignore env))
                                (sse:sse-response
                                 (feed:subscribe prices :hz 50)
                                 :event "price"
                                 :render (lambda (p) (format nil "~A=~A" (car p) (cdr p))))))
             (let ((sock (make-instance 'sock:inet-socket :type :stream :protocol :tcp)))
               (unwind-protect
                    (ports:with-deadline (+io-timeout+ (%what "GET /events" port))
                      (sock:socket-connect sock #(127 0 0 1) port)
                      (let ((st (sock:socket-make-stream sock :input t :output t
                                                              :element-type '(unsigned-byte 8))))
                        (write-sequence (sb-ext:string-to-octets
                                         (req "GET /events HTTP/1.1" "Host: x")
                                         :external-format :latin-1)
                                        st)
                        (force-output st)
                        (let ((got (read-until st "ACME=101")))
                          (is-true (search "text/event-stream" got) "~S" got)
                          (is-true (search "Transfer-Encoding: chunked" got))
                          (is-false (search "Content-Length" got))
                          (is-true (search "event: price" got)
                                   "the record reached the wire, fields and all")
                          (is-true (search "ACME=101" got)))))
                 (ignore-errors (sock:socket-close sock))))))
      (setf srv:*dispatch* previous)
      (pool:stop-pool pool))))


;;; --- work submitted to a loop that is going away (pre-publication issue 296) --------------------
;;;
;;; THE SUITE PASSED WITHOUT ANY OF THIS, which was the finding. No call site handled
;;; LOOP-CLOSED and every test still went green -- meaning nothing here reached a
;;; teardown-race submit, the exact case that produced the modal assertion in pre-publication issue 291. A
;;; refusal nothing reaches is indistinguishable from a refusal that does not work.
;;;
;;; These reach it deterministically rather than by racing: close the loop first, THEN
;;; submit. The race itself is not tested here and should not be -- a green run of a race
;;; proves nothing, and the five-run evidence for the fix belongs with the fix (pre-publication PR 297).

(test on-loop-drops-work-for-a-loop-that-is-closing
  (let ((loop (uv:make-loop))
        (ran nil))
    (uv:close-loop loop)
    (is (null (srv::%on-loop loop (lambda () (setf ran t)) "a test thunk"))
        "a closed loop must report the drop as NIL rather than signalling")
    (is (null ran)
        "and the thunk must not have run -- a drop that runs the work anyway is not a drop")))

(test on-loop-runs-work-for-a-loop-that-is-alive
  ;; THE CONTROL. Without it, an %ON-LOOP that refused everything unconditionally would
  ;; pass the test above.
  (let ((loop (uv:make-loop)))
    (unwind-protect
         (progn
           (uv:start-loop-thread loop)
           (let ((done (bt:make-semaphore)))
             (is (eq t (srv::%on-loop loop (lambda () (bt:signal-semaphore done))
                                      "a test thunk"))
                 "a live loop must accept the work")
             (is-true (bt:wait-on-semaphore done :timeout 5)
                      "and the thunk must actually run on the loop thread")))
      (uv:close-loop loop))))

(test stop-survives-a-loop-that-is-already-closed
  ;; STOP submits the listener close. Once SUBMIT signals on a closed loop, a STOP that
  ;; did not expect it would fail exactly when it has least left to do -- and STOP's own
  ;; docstring claims it is idempotent.
  (let ((server (srv:start (const-app 200 +ok+ (list "x")) :port 0)))
    (uv:close-loop (srv::server-loop server))     ; close it out from under STOP
    (finishes (srv:stop server))
    (finishes (srv:stop server))))
;;; --- a static file, which is a PATHNAME body (pre-publication issue 273) ------------------------
;;;
;;; hyperion/static returns a PATHNAME for every file it serves -- its own comment calls
;;; that "the Clack contract for static files", because Woo and Hunchentoot sendfile it and
;;; set Content-Length themselves. %BODY-OCTETS had no pathname clause, so on :uv every
;;; static file was a type error and a 500. It stayed invisible because hyperion/assets
;;; returns an octet vector, so the embedded-asset path works and nobody noticed.
;;;
;;; An ADR-0017 precondition: static files are what an app hits FIRST on :uv, so this is
;;; the difference between the flip working and every stylesheet 500ing on page load.

(defmacro %with-static-dir ((dir file content) &body forms)
  "A real directory holding a real FILE with CONTENT, deleted afterwards."
  `(let ((,dir (aion/fs:make-temporary-directory "uv-static")))
     (let ((,file (merge-pathnames "hello.txt" ,dir)))
       (with-open-file (out ,file :direction :output :if-exists :supersede)
         (write-string ,content out))
       (unwind-protect (progn ,@forms)
         (ignore-errors (delete-file ,file))
         (ignore-errors (uiop:delete-empty-directory ,dir))))))

(test a-static-file-is-served-with-its-bytes
  (let ((content "Hello from a real file on disk, served by the native server."))
    (%with-static-dir (dir file content)
      (is (uiop:file-exists-p file)
          "precondition: the fixture wrote a real file to disk")
      (with-server (port (lambda (env)
                           (or (static:file-response dir (getf env :path-info) :env env)
                               (list 404 +ok+ (list "not found")))))
        (let ((r (get* port "GET /hello.txt HTTP/1.1" "Host: x")))
          (is (= 200 (status-of r))
              "a static file must not 500 on :uv -- got ~S" (status-of r))
          ;; THE BYTES, not the status. A 200 with an empty body passes a status-only
          ;; test and is exactly the shape a pathname clause gets wrong.
          (is (string= content (body-of r))
              "the file's bytes must arrive; got ~S" (body-of r))
          (is (string= (princ-to-string (length content))
                       (or (header-of r "Content-Length") ""))
              "Content-Length must be the file's length -- static does not set it, the
backend does"))))))

(test a-static-file-stream-answers-head-with-its-size-and-is-closed
  "#314. hyperion/static's body is the open stream of the file it checked. HEAD gets the file's
size as Content-Length and nothing else, GET gets the bytes with the same length, and the
server closes both streams. Control: the HEAD stream is the one the app handed over, still
open when it was handed over."
  (%with-static-dir (dir file "0123456789abcdef")
    (let ((streams '()) (open-when-given '()))
      (with-server (port (lambda (env)
                           (let ((r (static:file-response dir "/hello.txt" :env env)))
                             (push (third r) streams)
                             (push (open-stream-p (third r)) open-when-given)
                             r)))
        (multiple-value-bind (head get lines) (head-then-get port)
          (is (= 2 lines))
          (is (string= "16" (header-of head "Content-Length")))
          (is (string= "" (body-after-head head)) "the HEAD response carried a body")
          (is (and get (string= "0123456789abcdef" (body-after-head get))))
          (is (and get (string= "16" (header-of get "Content-Length"))))))
      (is (= 2 (length streams)))
      (is (every (lambda (s) (typep s 'file-stream)) streams))
      (is (equal '(t t) open-when-given) "control: each stream was open when it was handed over")
      (is-true (loop repeat 200
                     when (notany #'open-stream-p streams) return t
                     do (sleep 0.01))
               "a stream the server was given is still open"))))

;; The two tests below hold the stream in a variable, so its finalizer cannot run and close
;; it: an open stream at the end means the server left it open.

(test a-file-stream-whose-first-read-fails-is-closed
  "#314. A file-stream body whose first read signals -- here a character stream, which
%FILE-CHUNK cannot read octets from -- is answered with a 500 before any head is written, and
the server closes the stream rather than leaving it to its finalizer. Control: the stream was
open when it was handed over."
  (%with-static-dir (dir file "0123456789abcdef")
    (let ((stream nil) (open-when-given nil))
      (with-server (port (lambda (env) (declare (ignore env))
                           (setf stream (open file))
                           (setf open-when-given (open-stream-p stream))
                           (list 200 +ok+ stream)))
        (is (= 500 (status-of (get* port "GET / HTTP/1.1" "Host: x")))))
      (is-true open-when-given "control: the stream was open when it was handed over")
      (is (typep stream 'file-stream))
      (is-false (and stream (open-stream-p stream)) "the server left the stream open")
      (when stream (close stream)))))

(test a-file-stream-answered-after-the-peer-left-is-closed
  "#314. A handler on a worker returns a file-stream body after its client has disconnected.
Nothing is written, and the server closes the stream rather than dropping it to its
finalizer. Control: the stream was open when it was handed over."
  (%with-static-dir (dir file "0123456789abcdef")
    (let ((stream nil) (open-when-given nil) (left nil))
      (with-server (port (lambda (env) (declare (ignore env))
                           (%wait-until (lambda () left))
                           ;; Time for the loop to read the client's FIN and mark the
                           ;; connection done.
                           (sleep 0.3)
                           (setf stream (open file :element-type '(unsigned-byte 8)))
                           (setf open-when-given (open-stream-p stream))
                           (list 200 +ok+ stream))
                         :workers 2)
        (let ((s (make-instance 'sock:inet-socket :type :stream :protocol :tcp)))
          (sock:socket-connect s #(127 0 0 1) port)
          (let ((out (sock:socket-make-stream s :output t :element-type '(unsigned-byte 8))))
            (write-sequence (sb-ext:string-to-octets (req "GET / HTTP/1.1" "Host: x")
                                                     :external-format :latin-1)
                            out)
            (force-output out))
          (sleep 0.1)
          (sock:socket-close s)
          (setf left t))
        (%wait-until (lambda () (and stream (not (open-stream-p stream)))) :seconds 3))
      (is-true open-when-given "control: the stream was open when it was handed over")
      (is (typep stream 'file-stream))
      (is-false (and stream (open-stream-p stream)) "the server left the stream open")
      (when stream (close stream)))))

(test a-static-binary-file-arrives-byte-for-byte
  ;; The clause reads OCTETS. A text-mode read would mangle every byte above 127, and this
  ;; serves images -- where the corruption is invisible in a status code and obvious to a
  ;; browser. All 256 values, so no encoding can round-trip it by accident.
  (let* ((dir (aion/fs:make-temporary-directory "uv-bin"))
         (bytes (make-array 256 :element-type '(unsigned-byte 8))))
    (dotimes (i 256) (setf (aref bytes i) i))
    (let ((file (merge-pathnames "blob.bin" dir)))
      (with-open-file (out file :direction :output :element-type '(unsigned-byte 8)
                                :if-exists :supersede)
        (write-sequence bytes out))
      (unwind-protect
           (with-server (port (lambda (env)
                                (or (static:file-response dir (getf env :path-info) :env env)
                                    (list 404 +ok+ (list "not found")))))
             (let* ((r (get* port "GET /blob.bin HTTP/1.1" "Host: x"))
                    (got (body-of r)))
               (is (= 200 (status-of r)))
               (is (= 256 (length got)) "every byte must arrive, got ~D" (length got))
               ;; The client reads latin-1, so octet N is character code N exactly.
               (is (loop for i below 256 always (= i (char-code (char got i))))
                   "the bytes must arrive unchanged, in order")))
        (ignore-errors (delete-file file))
        (ignore-errors (uiop:delete-empty-directory dir))))))

;;; --- a large static file, in bounded pieces (pre-publication issue 313) --------------------------
;;;
;;; pre-publication issue 273 gave %BODY-OCTETS its pathname clause, which is what makes static files work on
;;; :uv at all. It reads the file WHOLE, and %WRITE-RESPONSE then concatenates head and body
;;; into one buffer, so a file of size N transiently costs about 2N. pre-publication issue 273 said so at the
;;; time and said this half was not covered, which is why it is a separate ticket rather
;;; than a regression.
;;;
;;; The bounded path has to keep the two properties the chunked path would have cost:
;;; Content-Length is still there (a static file is the one response whose size is known
;;; before a byte is written), and the bytes still arrive unchanged. What it adds is that
;;; memory does not scale with the file -- which is a claim about BEHAVIOUR, so it is
;;; measured through *FILE-WRITE-OBSERVER* rather than argued from the shape of the code.

(defmacro with-file-knobs ((&key chunk observer) &body forms)
  "Set *FILE-CHUNK-BYTES* / *FILE-WRITE-OBSERVER* for FORMS, restoring both afterwards.

SETF, NOT LET, and the difference decides whether these tests test anything. The server
reads both of these ON ITS OWN THREAD -- a write callback runs on the loop thread -- and a
dynamic binding established here is visible only to this one. Every assertion below would
have passed against the defaults, which is the shape of a test that cannot fail."
  (let ((old-chunk (gensym "OLD-CHUNK")) (old-observer (gensym "OLD-OBSERVER")))
    `(let ((,old-chunk srv:*file-chunk-bytes*)
           (,old-observer srv:*file-write-observer*))
       (unwind-protect
            (progn
              ,@(when chunk `((setf srv:*file-chunk-bytes* ,chunk)))
              ,@(when observer `((setf srv:*file-write-observer* ,observer)))
              ,@forms)
         (setf srv:*file-chunk-bytes* ,old-chunk
               srv:*file-write-observer* ,old-observer)))))

(defmacro with-file-of-size ((dir file size &key (name "big.bin")) &body forms)
  "A real directory holding a real FILE of SIZE octets, byte N being (mod N 251) -- a prime
so no run of 256 repeats and a swapped or duplicated block is visible. Deleted afterwards."
  (let ((out (gensym "OUT")) (i (gensym "I")))
    ;; A directory no other process can be given (#515). The file-then-directory pattern this
    ;; replaced lost its name to a second suite starting at the same moment.
    `(let ((,dir (aion/fs:make-temporary-directory "uv-bigfile")))
       (let ((,file (merge-pathnames ,name ,dir)))
         (declare (ignorable ,file))
         (with-open-file (,out ,file :direction :output :element-type '(unsigned-byte 8)
                                     :if-exists :supersede)
           (let ((buf (make-array ,size :element-type '(unsigned-byte 8))))
             (dotimes (,i ,size) (setf (aref buf ,i) (mod ,i 251)))
             (write-sequence buf ,out)))
         (unwind-protect (progn ,@forms)
           (ignore-errors (delete-file ,file))
           (ignore-errors (uiop:delete-empty-directory ,dir)))))))

(defun static-app (dir)
  (lambda (env)
    (or (static:file-response dir (getf env :path-info) :env env)
        (list 404 +ok+ (list "not found")))))

(defun octets-received (port request)
  "Send REQUEST on its own connection. Returns (values head-text body-octet-count body-octets
peer-closed-p).

Reads the body ONE OCTET AT A TIME until Content-Length is satisfied or the peer closes,
and returns the count it actually read. READ-SEQUENCE would leave the rest of the buffer
holding whatever it held, so a body that came up SHORT would be indistinguishable from a
complete one -- the defect this file's own client comment warns about, in the one test that
is about exactly that difference."
  (let ((s (make-instance 'sock:inet-socket :type :stream :protocol :tcp)))
    (unwind-protect
         (ports:with-deadline (+io-timeout+ (%what request port))
           (sock:socket-connect s #(127 0 0 1) port)
           (let ((stream (sock:socket-make-stream s :input t :output t
                                                    :element-type '(unsigned-byte 8))))
             (write-sequence (sb-ext:string-to-octets request :external-format :latin-1)
                             stream)
             (force-output stream)
             (let* ((head (%read-head stream))
                    (text (sb-ext:octets-to-string
                           (coerce head '(vector (unsigned-byte 8)))
                           :external-format :latin-1))
                    (declared (header-of text "Content-Length"))
                    (n (if declared (parse-integer declared) 0))
                    (body (make-array 0 :element-type '(unsigned-byte 8)
                                        :adjustable t :fill-pointer 0))
                    (closed nil))
               (loop repeat n
                     for b = (read-byte stream nil nil)
                     do (if b (vector-push-extend b body) (progn (setf closed t) (return))))
               (values text (fill-pointer body) body closed))))
      (ignore-errors (sock:socket-close s)))))

(test a-large-static-file-arrives-whole-with-its-length
  "The two properties the chunked path would have cost: every byte, and Content-Length."
  (let ((size (+ (* 1024 1024) 12345)))     ; not a multiple of the chunk size
    (with-file-of-size (dir file size)
      (is (= size (with-open-file (in file :element-type '(unsigned-byte 8))
                    (file-length in)))
          "precondition: the fixture wrote a file of the size it claims")
      (with-server (port (static-app dir))
        (multiple-value-bind (head got body closed)
            (octets-received port (req "GET /big.bin HTTP/1.1" "Host: x"))
          (is (= 200 (status-of head)))
          (is (string= (princ-to-string size) (or (header-of head "Content-Length") ""))
              "Content-Length must still be the file's length -- keeping it is the whole
reason this is not the chunked path")
          (is-false closed "the body must arrive in full, not end in a closed socket")
          (is (= size got) "every declared octet must arrive; got ~D of ~D" got size)
          (is (loop for i below size always (= (mod i 251) (aref body i)))
              "and the bytes must be the file's, in order"))))))

(test a-large-static-file-is-never-held-whole-in-memory
  "The point of pre-publication issue 313. Measured, not argued: the largest piece the response ever put in
flight, against the size of the file it served."
  (let ((size (* 512 1024))
        (chunk 8192)
        (pieces '()))
    (with-file-of-size (dir file size)
      (with-file-knobs (:chunk chunk :observer (lambda (n) (push n pieces)))
        (with-server (port (static-app dir))
          (multiple-value-bind (head got) (octets-received port (req "GET /big.bin HTTP/1.1"
                                                                    "Host: x"))
            (is (= 200 (status-of head)))
            (is (= size got) "the file still arrives whole"))))
      (let ((largest (reduce #'max pieces :initial-value 0))
            (total (reduce #'+ pieces :initial-value 0)))
        (is (= size total) "the pieces must account for exactly the file: ~D of ~D"
            total size)
        (is (<= largest chunk)
            "no piece may exceed the chunk bound; largest was ~D against ~D" largest chunk)
        (is (>= (/ size largest) 50)
            "memory must not scale with the file: ~D octets served, ~D held at once"
            size largest)
        ;; THE CONTROL. The same measurement on the path this replaces returns the file's
        ;; SIZE, so the instrument above can see the failure it is asserting the absence of
        ;; -- without this line, "largest <= chunk" is satisfied by an observer nobody calls.
        (is (= size (length (hyperion/server-uv::%body-octets file)))
            "the whole-file path holds the whole file, which is what makes the number above
a measurement rather than a shape")))))

(test a-small-static-file-is-still-exactly-one-write
  "Head and first piece are coalesced, so a stylesheet costs one write as it did before.
Two small writes would be two segments, and the second is the write Nagle holds -- the 44 ms
defect ADR-0011 measured."
  (let ((writes 0))
    (with-file-of-size (dir file 64 :name "small.css")
      (with-file-knobs (:observer (lambda (n) (declare (ignore n)) (incf writes)))
        (with-server (port (static-app dir))
          (multiple-value-bind (head got) (octets-received port (req "GET /small.css HTTP/1.1"
                                                                    "Host: x"))
            (is (= 200 (status-of head)))
            (is (= 64 got))))))
    (is (= 1 writes) "one body write for a file that fits in one piece; got ~D" writes)))

(test a-static-file-leaves-the-connection-reusable
  "The file path owns the connection until its last piece settles, then resumes it. If it
resumed early the second request would be answered underneath the first response; if it
never resumed, this would hang until the idle timeout."
  (let ((size (* 300 1024)))
    (with-file-of-size (dir file size)
      (with-file-knobs (:chunk 4096)
        (with-server (port (static-app dir))
          (let ((responses (converse port (list (req "GET /big.bin HTTP/1.1" "Host: x")
                                                (req "GET /big.bin HTTP/1.1" "Host: x"))
                                     :responses 2)))
            (is (= 2 (length responses)))
            (is (every (lambda (r) (= 200 (status-of r))) responses)
                "both requests on one connection must be answered")
            (is (every (lambda (r) (= size (length (body-of r)))) responses)
                "and each with the whole file")
            ;; THE BYTES, not the length, and this is the assertion that catches the defect
            ;; this test found: with the second request served mid-body, the first response
            ;; was still 307200 octets long and its 4097th octet was the second response's
            ;; head. A length-only check passes against a body that has been overwritten.
            (is (every (lambda (r)
                         (let ((b (body-of r)))
                           (loop for i below (length b)
                                 always (= (mod i 251) (char-code (char b i))))))
                       responses)
                "and the bytes of each must be the file's, not another response's")))))))

(test a-file-that-grows-under-us-never-sends-more-than-it-declared
  "Content-Length is a claim made when the file was opened, and the file belongs to whoever
else has it open too. A file that GROWS mid-response must not put the extra octets after the
body -- the client is counting, so it would read them as the next response's head. That is
response smuggling with the filesystem supplying the second half."
  (let* ((size (* 256 1024))
         (grown nil))
    (with-file-of-size (dir file size)
      (with-file-knobs
          (:chunk 4096
           :observer (lambda (n)
                       (declare (ignore n))
                       (unless grown
                         (setf grown t)
                         ;; APPEND, so it is the same inode the server has open -- a
                         ;; :supersede would write a new file and leave the server reading
                         ;; the original, and the test would pass without testing anything.
                         (with-open-file (out file :direction :output
                                                   :element-type '(unsigned-byte 8)
                                                   :if-exists :append)
                           (write-sequence (make-array (* 64 1024)
                                                       :element-type '(unsigned-byte 8)
                                                       :initial-element 255)
                                           out)))))
        (with-server (port (static-app dir))
          ;; Two requests on ONE connection: the second is the assertion that nothing extra
          ;; was left on the wire. A stray octet after the first body would be parsed as the
          ;; start of the second request and the answer would not be a 200.
          (let ((responses (converse port (list (req "GET /big.bin HTTP/1.1" "Host: x")
                                                (req "GET /big.bin HTTP/1.1" "Host: x"))
                                     :responses 2)))
            (is-true grown "control: the file really did grow while the response was running")
            (is (= size (length (body-of (first responses))))
                "exactly the declared octets, not the file's new length")
            (is (= 200 (status-of (second responses)))
                "and the connection is still synchronised: the next request gets a response,
which it could not if extra octets had been written after the body")))))
    (is-true grown)))

(test a-short-file-body-closes-the-connection-rather-than-lying
  "The other direction, and the one a test cannot stage over a socket: a file that SHRANK
leaves the body short of the Content-Length already on the wire. The message we promised is
not the message we sent, so the connection cannot be reused -- a client counting the declared
octets would read the next response's head as this body's tail. %FILE-OUTCOME is the
decision, separated out so the case is reachable without staging a filesystem race; the
socket-level answer to :SHORT is %CLOSE-AFTER, the same close an aborted chunked body gets."
  (let ((short (hyperion/server-uv::%make-file-out :declared 1000 :written 400
                                                   :keep-alive t))
        (whole-keep (hyperion/server-uv::%make-file-out :declared 1000 :written 1000
                                                        :keep-alive t))
        (whole-close (hyperion/server-uv::%make-file-out :declared 1000 :written 1000
                                                         :keep-alive nil)))
    (is (eq :short (hyperion/server-uv::%file-outcome short))
        "a short body is short even when keep-alive was granted -- the truncation decides")
    (is (eq :keep (hyperion/server-uv::%file-outcome whole-keep))
        "a complete body on a keep-alive connection keeps it")
    (is (eq :close (hyperion/server-uv::%file-outcome whole-close))
        "and a complete body on a closing connection closes it")))

;;; --- a taken port, through the seam (#159) ---------------------------------

(test a-taken-port-is-port-in-use-through-the-seam
  ;; The native backend binds in the caller's thread, so a taken port always signalled
  ;; there -- as libuv's UV-ERROR. HYPERION/SERVER:START now translates it, so a caller
  ;; handles one condition whichever backend it runs. The port is bound WITHOUT listening,
  ;; so CHECK-PORT's connect cannot see it and only the bind fails.
  (let* ((squatter (make-instance 'sock:inet-socket :type :stream :protocol :tcp))
         (port (progn (sock:socket-bind squatter #(127 0 0 1) 0)
                      (nth-value 1 (sock:socket-name squatter)))))
    (unwind-protect
         (let ((c (handler-case
                      (let ((h (hsrv:start (const-app 200 +ok+ '("x")) :server :uv
                                                                         :port port :log nil)))
                        (ignore-errors (hsrv:stop h))
                        :started)
                    (hsrv:port-in-use (c) c))))
           (is (typep c 'hsrv:port-in-use) "expected PORT-IN-USE, got ~S" c)
           (when (typep c 'hsrv:port-in-use)
             (is (hsrv:port-in-use-cause c) "libuv's own error must be kept")))
      (sock:socket-close squatter))))

(test the-header-list-is-checked-before-it-enters-the-encoder
  ;; #110: Coalton checks that the header argument is a list, not that its elements are
  ;; strings. %RING-HEADERS-FLAT always makes strings, so it is replaced here with one that
  ;; lets an integer value through -- (:retry-after 30) unconverted. Passed to the encoder
  ;; without the check, that exact list is a memory fault and "The integrity of this image
  ;; is possibly compromised" (measured in a separate process for #110). %WRITE-RESPONSE
  ;; builds the head before it touches the connection, so no connection is needed.
  (let ((real (fdefinition 'hyperion/server-uv::%ring-headers-flat)))
    (unwind-protect
         (progn
           (setf (fdefinition 'hyperion/server-uv::%ring-headers-flat)
                 (lambda (headers) (declare (ignore headers)) (list "Retry-After" 30)))
           (let ((e (handler-case
                        (progn (hyperion/server-uv::%write-response nil 200 '() #() nil) nil)
                      (aion/boundary:boundary-type-error (e) e))))
             (is (typep e 'aion/boundary:boundary-type-error) "%write-response did not signal")
             (is (eql 1 (and e (aion/boundary:boundary-type-error-index e))))
             ;; HEAD-PARTS-FLAT since #1238: the response head is built as parts, which the
             ;; shell copies into octets once, and that function now receives the list.
             (is (eq 'hyperion/http1:head-parts-flat
                     (and e (aion/boundary:boundary-type-error-function e))))))
      (setf (fdefinition 'hyperion/server-uv::%ring-headers-flat) real))))

;;; --- the response head written as parts (#1238) -------------------------------------------

(test the-head-written-as-octets-is-the-head-encode-head-flat-builds
  "#1238: %ENCODE-RESPONSE writes the head from H1:HEAD-PARTS-FLAT, copied once into octets. The
octets must be exactly what encoding H1:ENCODE-HEAD-FLAT's string as ISO-8859-1 gave before, over
the cases that differ: framing headers dropped, a 204 with no Content-Length, Connection: close,
and a value with a non-ASCII ISO-8859-1 character."
  (dolist (case (list (list 200 (list "Content-Type" "text/plain") 5 t)
                      (list 200 (list "Content-Length" "999" "X-A" "1" "Transfer-Encoding" "chunked"
                                      "connection" "upgrade" "X-B" "2")
                            12 nil)
                      (list 204 (list "X-Empty" "") 0 t)
                      (list 404 (list "X-Name" (coerce (list #\a (code-char 233) #\b) 'string)) 3 t)))
    (destructuring-bind (status flat length keep-alive) case
      (let ((parts (hyperion/http1:head-parts-flat status flat length keep-alive))
            (text (hyperion/http1:encode-head-flat status flat length keep-alive)))
        (is-true (hyperion/http1:head-parts-ok? parts) "~S" case)
        (is (equalp (sb-ext:string-to-octets (hyperion/http1:encode-text text) :external-format :latin-1)
                    (hyperion/server-uv::%latin1-parts (hyperion/http1:head-parts-list parts)))
            "the same octets for ~S" case))))
  (is (equal (hyperion/http1:encode-reason (hyperion/http1:encode-head-flat 200 (list "X-A") 0 t))
             (hyperion/http1:head-parts-reason (hyperion/http1:head-parts-flat 200 (list "X-A") 0 t)))
      "and the same refusal for an odd list")
  (signals error (hyperion/server-uv::%latin1-parts (list "X-A: " (string (code-char 8364))))
           "a character with no ISO-8859-1 octet still signals, as the ISO-8859-1 conversion did"))

;;; --- a finished connection releases its handle (#262) --------------------------------
;;;
;;; Until #262 the server never closed a connection's libuv handle. Each finished connection
;;; kept its handle, its socket and its read buffer until the server stopped. Every other test
;;; here starts and stops its own server, and STOP closes the loop and everything on it, so
;;; none of them could see it. These tests keep ONE server running across many connections
;;; and count what the loop still owns.
;;;
;;; COUNT THE POINTERS THE LOOP OWNS. The first measurement of this defect counted
;;; NET:CONNECTION objects in UV:LOOP-OWNED, found none, and read that as "nothing leaks";
;;; the list holds foreign pointers, so that count was always 0.

(defun %owned (server)
  "How many handle pointers SERVER's loop owns: the listener, plus one per live connection
and per live timer."
  (length (uv:loop-owned (srv::server-loop server))))

(defun %open-descriptors ()
  "This process's open file descriptors, counted the platform's own way, or NIL on a
platform this test has no way to count them on (Windows)."
  (let ((dir (cond ((probe-file "/proc/self/fd/") "/proc/self/fd/*")   ; Linux
                   ((probe-file "/dev/fd/") "/dev/fd/*"))))           ; macOS
    (and dir (length (directory dir :resolve-symlinks nil)))))

(defun %finish-one (port how)
  "One connection to PORT, ended in the way HOW names:
  :SERVER-CLOSES -- the request says Connection: close, so the server ends it;
  :CLIENT-CLOSES -- a keep-alive request, then the client closes;
  :CLIENT-RESETS -- the client closes WITHOUT reading the response, which makes its kernel
                    send a reset rather than an orderly close, on every platform we run on."
  (let ((s (make-instance 'sock:inet-socket :type :stream :protocol :tcp)))
    (unwind-protect
         (ports:with-deadline (+io-timeout+ (%what "GET /" port))
           (sock:socket-connect s #(127 0 0 1) port)
           (let ((stream (sock:socket-make-stream s :input t :output t
                                                    :element-type '(unsigned-byte 8))))
             (write-sequence (sb-ext:string-to-octets
                              (if (eq how :server-closes)
                                  (req "GET / HTTP/1.1" "Host: h" "Connection: close")
                                  (req "GET / HTTP/1.1" "Host: h"))
                              :external-format :latin-1)
                             stream)
             (force-output stream)
             (ecase how
               (:server-closes (read-response stream) (peer-closed-p stream))
               (:client-closes (read-response stream))
               (:client-resets (%wait-until (lambda () (listen stream)))))))
      (ignore-errors (sock:socket-close s)))))

(defmacro with-running-server ((server app) &body body)
  `(let ((,server (srv:start ,app :port 0)))
     (unwind-protect (progn ,@body) (srv:stop ,server))))

(test several-hundred-finished-connections-leave-no-handle-or-descriptor-behind
  ;; 300 connections through one server, a third ended each way. Afterwards the loop must own
  ;; exactly what it owned before the first one, and so must the process's descriptor table.
  ;; With several loops (#463), a loop takes one descriptor when it is first handed a
  ;; connection and keeps it until STOP, so each loop gets one connection before the counts
  ;; are taken: what is measured is what 300 more connections leave behind.
  (with-running-server (server (const-app 200 +ok+ '("ok")))
    (dotimes (i (length (srv:server-loops server)))
      (%finish-one (srv:server-port server) :server-closes))
    (sleep 0.2)
    (let ((port (srv:server-port server))
          (handles (%owned server))
          (descriptors (%open-descriptors)))
      (dotimes (i 300)
        (%finish-one port (nth (mod i 3) '(:server-closes :client-closes :client-resets))))
      (is (%wait-until (lambda () (= handles (%owned server))))
          "the loop owned ~D handles before 300 connections and ~D after" handles (%owned server))
      (if descriptors
          (is (%wait-until (lambda () (= descriptors (%open-descriptors))))
              "~D open descriptors before 300 connections and ~D after"
              descriptors (%open-descriptors))
          (skip "no way to count open descriptors on this platform; the handle count above still ran")))))

(test each-way-a-connection-ends-releases-its-handle
  ;; The same property, one path at a time, so a failure names the path.
  (with-short-idle-clock (200)
    (with-running-server (server (const-app 200 +ok+ '("ok")))
      (let ((port (srv:server-port server))
            (handles (%owned server)))
        (dolist (how '(:server-closes :client-closes :client-resets))
          (dotimes (i 5) (%finish-one port how))
          (is (%wait-until (lambda () (= handles (%owned server))))
              "~A: ~D handles before, ~D after" how handles (%owned server)))
        ;; The idle timeout: a keep-alive connection the client leaves open and silent.
        (let ((s (make-instance 'sock:inet-socket :type :stream :protocol :tcp)))
          (unwind-protect
               (ports:with-deadline (+io-timeout+
                                     (%what "GET / (left open for the idle timeout)" port))
                 (sock:socket-connect s #(127 0 0 1) port)
                 (let ((stream (sock:socket-make-stream s :input t :output t
                                                          :element-type '(unsigned-byte 8))))
                   (write-sequence (sb-ext:string-to-octets (req "GET / HTTP/1.1" "Host: h")
                                                            :external-format :latin-1)
                                   stream)
                   (force-output stream)
                   (read-response stream)
                   (is (%wait-until (lambda () (= handles (%owned server))))
                       "idle timeout: ~D handles before, ~D after, with the client still connected"
                       handles (%owned server))))
            (ignore-errors (sock:socket-close s))))))))

(test stopping-the-server-releases-a-connection-still-open
  ;; A connection the client holds open while the server stops. STOP has to close it the way
  ;; every other path does, so its read buffer is freed, rather than leave it to CLOSE-LOOP,
  ;; which closes the bare pointer and never runs the connection's own close.
  (let* ((server (srv:start (const-app 200 +ok+ '("ok")) :port 0))
         (s (make-instance 'sock:inet-socket :type :stream :protocol :tcp))
         (closed '()))
    (unwind-protect
         (ports:with-deadline (+io-timeout+ (%what "GET / (left open while the server stops)"
                                                 (srv:server-port server)))
           (sock:socket-connect s #(127 0 0 1) (srv:server-port server))
           (let ((stream (sock:socket-make-stream s :input t :output t
                                                    :element-type '(unsigned-byte 8))))
             (write-sequence (sb-ext:string-to-octets (req "GET / HTTP/1.1" "Host: h")
                                                      :external-format :latin-1)
                             stream)
             (force-output stream)
             (read-response stream)
             (let ((method (defmethod uv:close-handle :before ((c aion/uv/net:connection))
                             (push c closed))))
               (unwind-protect (srv:stop server)
                 (remove-method #'uv:close-handle method)))
             ;; Not "LOOP-OWNED is empty afterwards": CLOSE-LOOP empties that list whether or not
             ;; anything was closed properly, so it would pass on the defect too.
             (is (= 1 (length closed))
                 "STOP closed ~D connection~:P through the connection's own close" (length closed))))
      (ignore-errors (sock:socket-close s))
      (srv:stop server))))

;;; --- a 429 keeps its status, Retry-After and body (#372) ---------------------------------

(test a-429-arrives-as-429-with-its-retry-after-and-its-body
  "#372 found Woo sending a 429 as an empty 500. The native server writes any code in 100-599,
so this pins that a rate-limit refusal reaches the client whole here too, with the reason phrase
the encoder now names."
  (with-server (port (const-app 429 '(:content-type "text/plain; charset=utf-8" :retry-after "7")
                                '("slow down")))
    (let ((r (get* port "GET / HTTP/1.1" "Host: x" "Connection: close")))
      (is (string= "HTTP/1.1 429 Too Many Requests" (subseq r 0 (search +crlf+ r))))
      (is (equal "7" (header-of r "Retry-After")))
      (is (string= "slow down" (body-of r))))))

;;; --- the head limit is a setting (#375) --------------------------------------

(defmacro with-setting ((place value) &body body)
  "Set PLACE, a server setting read on the loop thread, around BODY. A LET would bind it only
in this thread, which the server never reads it from."
  (let ((saved (gensym "SAVED")))
    `(let ((,saved ,place))
       (setf ,place ,value)
       (unwind-protect (progn ,@body) (setf ,place ,saved)))))

(test the-head-limit-is-a-setting-and-its-default-holds
  (let ((big (format nil "X-Foo: ~A" (make-string 96000 :initial-element #\a))))
    (with-server (port (const-app 200 +ok+ '("ok")))
      (is (= 431 (status-of (get* port "GET / HTTP/1.1" "Host: x" big)))
          "the default, 65,536, refuses a 96,000-octet header value")
      (with-setting (srv:*max-head-octets* 200000)
        (is (= 200 (status-of (get* port "GET / HTTP/1.1" "Host: x" big)))
            "raised, it accepts it")))))

;;; --- a status that carries no body (#373) ------------------------------------

(test a-body-on-a-bodiless-status-is-dropped-and-the-connection-survives
  "A 304 or 204 has no Content-Length and no body. A body the handler supplied is dropped, not
answered with 500, so an app that works on Hunchentoot works here. Writing it would be read as
the next response, so the second request on the connection is the real check."
  (dolist (status '(304 204))
    (with-server (port (lambda (env)
                         (if (string= "/first" (getf env :path-info))
                             (list status '(:etag "\"v1\"") '("this body must not be sent"))
                             (list 200 +ok+ '("second")))))
      (let ((rs (exchange port (list (req "GET /first HTTP/1.1" "Host: x")
                                     (req "GET /second HTTP/1.1" "Host: x")))))
        (is (= status (status-of (first rs))))
        (is (null (header-of (first rs) "Content-Length")) "no Content-Length on ~D" status)
        (is (string= "" (body-of (first rs))))
        (is (eql 0 (search "HTTP/1.1 200" (second rs)))
            "the next octets on the connection are the next response's status line, not the dropped body: ~S"
            (subseq (second rs) 0 (min 40 (length (second rs)))))
        (is (string= "second" (body-of (second rs))))))))

;;; --- chunked request bodies (#374) ------------------------------------------

(defun body-report-app (&optional seen)
  "Answers `content-length|octets|text' for the request body; records each env in SEEN."
  (lambda (env)
    (when seen (push env (car seen)))
    (let* ((rb (getf env :raw-body))
           (octets (if rb
                       (let ((out (make-array 0 :element-type '(unsigned-byte 8)
                                                :adjustable t :fill-pointer 0)))
                         (loop for b = (read-byte rb nil nil) while b do (vector-push-extend b out))
                         out)
                       #())))
      (list 200 +ok+ (list (format nil "~A|~D|~A" (getf env :content-length) (length octets)
                                   (sb-ext:octets-to-string (coerce octets '(vector (unsigned-byte 8)))
                                                            :external-format :latin-1)))))))

(defun chunked-post (&rest body-parts)
  "A chunked POST head, then BODY-PARTS as the body's octets."
  (apply #'concatenate 'string
         (req "POST /up HTTP/1.1" "Host: x" "Transfer-Encoding: chunked")
         body-parts))

(defparameter +hello-world+
  (concatenate 'string "5" +crlf+ "hello" +crlf+ "6" +crlf+ " world" +crlf+ "0" +crlf+ +crlf+))

(test a-chunked-body-reaches-the-handler-decoded
  "The body is the chunks' data joined, and :CONTENT-LENGTH is NIL: a chunked request declares
no length, and a handler reading one would believe a number nobody sent."
  (with-server (port (body-report-app))
    (let ((r (first (converse port (list (chunked-post +hello-world+))))))
      (is (= 200 (status-of r)))
      (is (string= "NIL|11|hello world" (body-of r))))))

(test a-chunked-body-may-arrive-in-any-pieces
  "A TCP segment boundary is not a framing boundary. Each split lands inside a different part:
the size line, its CRLF, the data, the CRLF after it, the last chunk and the final CRLF."
  (with-server (port (body-report-app))
    (let* ((whole (chunked-post +hello-world+))
           (b (+ 4 (search +crlfcrlf+ whole))))      ; where the body starts
      ;; The body is "5" CRLF "hello" CRLF "6" CRLF " world" CRLF "0" CRLF CRLF.
      (dolist (cut (list b                  ; between the head and the body
                         (+ b 1)            ; between the size and its CRLF
                         (+ b 2)            ; inside that CRLF
                         (+ b 5)            ; inside the data
                         (+ b 8)            ; between the data and its CRLF
                         (+ b 9)            ; inside that CRLF
                         (- (length whole) 4) ; between the last chunk's 0 and its CRLF
                         (1- (length whole))))  ; inside the final CRLF
        (let ((r (first (converse port (list (subseq whole 0 cut) (subseq whole cut))))))
          (is (string= "NIL|11|hello world" (body-of r)) "split at ~D: ~S" cut (body-of r)))))))

(test a-request-pipelined-after-a-chunked-body-is-served
  "The body ends exactly where its final CRLF does. One octet either way and the next request
is read from the wrong place, which is request smuggling."
  (with-server (port (body-report-app))
    (let ((rs (converse port (list (concatenate 'string (chunked-post +hello-world+)
                                                (req "GET /next HTTP/1.1" "Host: x")))
                        :responses 2)))
      (is (string= "NIL|11|hello world" (body-of (first rs))))
      (is (= 200 (status-of (second rs))))
      (is (string= "NIL|0|" (body-of (second rs))) "the second request has no body"))))

(test chunk-extensions-and-trailers-are-accepted-and-trailers-do-not-become-headers
  (let ((seen (list nil)))
    (with-server (port (body-report-app seen))
      (let ((r (first (converse port (list (chunked-post "5;ext=1" +crlf+ "hello" +crlf+
                                                         "0" +crlf+ "X-Trailer: t" +crlf+
                                                         "Content-Length: 99" +crlf+ +crlf+))))))
        (is (string= "NIL|5|hello" (body-of r)))))
    (let ((headers (getf (first (car seen)) :headers)))
      (is (null (gethash "x-trailer" headers)) "a trailer is not a header")
      (is (null (gethash "content-length" headers))
          "least of all one that would change the framing"))))

(test a-malformed-chunked-body-is-400-and-the-handler-never-runs
  (let ((ran (list nil)))
    (with-server (port (lambda (env) (declare (ignore env)) (setf (car ran) t)
                         (list 200 +ok+ '("ran"))))
      (dolist (body (list (concatenate 'string "5" +crlf+ "helloX" +crlf+ "0" +crlf+ +crlf+)
                          ;; Only the check for CRLF after the data refuses this one: without
                          ;; it, "XY" is taken as the CRLF and "0" as the last chunk, and the
                          ;; request is accepted with a body the size did not describe.
                          (concatenate 'string "5" +crlf+ "helloXY0" +crlf+ +crlf+)
                          (concatenate 'string "z" +crlf+ "hello" +crlf+ "0" +crlf+ +crlf+)
                          (concatenate 'string "0x5" +crlf+ "hello" +crlf+ "0" +crlf+ +crlf+)
                          (concatenate 'string "5" (string +lf+) "hello" +crlf+ "0" +crlf+ +crlf+)
                          (concatenate 'string "0" +crlf+ "Bad Name: x" +crlf+ +crlf+)))
        (is (= 400 (status-of (first (converse port (list (chunked-post body))))))
            "~S" body)))
    (is (null (car ran)))))

(test chunked-framing-that-disagrees-with-other-framing-is-refused
  (with-server (port (body-report-app))
    (is (= 400 (status-of (get* port "POST / HTTP/1.1" "Host: x" "Content-Length: 5"
                                "Transfer-Encoding: chunked")))
        "Content-Length with Transfer-Encoding is 400")
    (is (= 400 (status-of (get* port "POST / HTTP/1.0" "Transfer-Encoding: chunked")))
        "Transfer-Encoding in HTTP/1.0 is 400")
    (is (= 501 (status-of (get* port "POST / HTTP/1.1" "Host: x"
                                "Transfer-Encoding: gzip, chunked")))
        "a coding other than chunked alone is 501")))

(test a-chunked-body-over-the-cap-is-413
  (with-server (port (body-report-app))
    (with-setting (srv:*max-body-octets* 8)
      (is (= 413 (status-of (first (converse port (list (chunked-post +hello-world+))))))
          "11 octets of body against a cap of 8, found before the data is read")
      (is (= 200 (status-of (first (converse port (list (chunked-post "8" +crlf+ "12345678" +crlf+
                                                                        "0" +crlf+ +crlf+))))))
          "exactly the cap is accepted"))
    (with-setting (srv:*max-chunk-overhead-octets* 20)
      (is (= 413 (status-of (first (converse port (list (chunked-post
                                                         (apply #'concatenate 'string
                                                                (loop repeat 10 collect
                                                                  (concatenate 'string "1" +crlf+ "a" +crlf+)))
                                                         "0" +crlf+ +crlf+))))))
          "one-octet chunks spend more on framing than the cap allows"))))

(test a-chunked-body-can-ask-to-continue
  "Expect: 100-continue applies to a chunked body as to any other: the peer waits for the 100."
  (with-server (port (body-report-app))
    (let ((r (converse port (list (req "POST / HTTP/1.1" "Host: x" "Transfer-Encoding: chunked"
                                       "Expect: 100-continue"))
                       :responses 1
                       :then (lambda (stream)
                               (write-sequence (sb-ext:string-to-octets +hello-world+
                                                                        :external-format :latin-1)
                                               stream)
                               (force-output stream)
                               (read-response stream)))))
      (is (= 100 (status-of (first (first r)))))
      (is (string= "NIL|11|hello world" (body-of (second r)))))))

;;; --- draining on stop (#388) ---------------------------------------------------------
;;;
;;; A server with workers, so a slow handler holds a worker and not the loop, as in a
;;; deployed app. Each test times what STOP does while a request is in flight.

(defmacro with-workers-server ((port server app) &body body)
  "Start APP with two workers on an ephemeral port, bind SERVER and PORT, and always stop it."
  `(let* ((,server (srv:start ,app :port 0 :workers 2))
          (,port (srv:server-port ,server)))
     (unwind-protect (progn ,@body) (srv:stop ,server))))

(defun drain-app (slow-seconds)
  "/slow answers after SLOW-SECONDS; anything else answers at once."
  (lambda (env)
    (if (string= "/slow" (getf env :path-info))
        (progn (sleep slow-seconds) (list 200 +ok+ '("slow")))
        (list 200 +ok+ '("fast")))))

(defparameter +connection-reset-errnos+ '(54 104 10054)
  "ECONNRESET on macOS, Linux and Windows.")

(defun connect-refused-p (port)
  "Whether a new TCP connection to PORT is refused.

A connect that is reset counts as refused. On macOS a connect that lands in the listen queue
just as the listener closes is answered with a reset, and the listener is then gone, which is
what a caller of this asks about. Raised as an error, it ended a run of the grace-period test
below under load (#540)."
  (let ((s (make-instance 'sock:inet-socket :type :stream :protocol :tcp)))
    (unwind-protect
         (handler-case (progn (sock:socket-connect s #(127 0 0 1) port) nil)
           (sock:connection-refused-error () t)
           (sock:socket-error (e)
             (if (member (sock::socket-error-errno e) +connection-reset-errnos+)
                 t
                 (error e))))
      (ignore-errors (sock:socket-close s)))))

(defun %elapsed-since (start)
  (/ (- (get-internal-real-time) start) internal-time-units-per-second))

(test a-draining-stop-lets-a-request-in-flight-finish-and-refuses-new-connections
  (let ((slow nil) (stop-took nil))
    (with-workers-server (port server (drain-app 1.0))
      (let ((client (bt:make-thread
                     (lambda () (setf slow (get* port "GET /slow HTTP/1.1" "Host: x")))
                     :name "drain test: slow request")))
        (sleep 0.3)
        (let* ((start (get-internal-real-time))
               (stopper (bt:make-thread
                         (lambda () (srv:stop server :drain-timeout 5)
                           (setf stop-took (%elapsed-since start)))
                         :name "drain test: stop")))
          (sleep 0.2)
          (is-true (connect-refused-p port) "a new connection is refused once the drain has begun")
          (bt:join-thread client)
          (bt:join-thread stopper))))
    (is (= 200 (status-of slow)) "the request in flight was answered: ~S" slow)
    (is (string= "slow" (body-of slow)))
    (is (string-equal "close" (header-of slow "Connection"))
        "and told the client the connection closes")
    (is (and stop-took (< stop-took 3)) "STOP returned once the request finished, not at the timeout: ~A" stop-took)))

(test a-draining-stop-closes-what-outlasts-its-timeout
  (let ((slow :unset) (stop-took nil))
    (with-workers-server (port server (drain-app 3.0))
      (let ((client (bt:make-thread
                     (lambda () (setf slow (handler-case (get* port "GET /slow HTTP/1.1" "Host: x")
                                             (error () :error))))
                     :name "drain test: slow request")))
        (sleep 0.3)
        (let ((start (get-internal-real-time)))
          (srv:stop server :drain-timeout 0.5)
          (setf stop-took (%elapsed-since start)))
        (bt:join-thread client)))
    (is (member slow '(nil :error)) "the request that outlasted the timeout got no response: ~S" slow)
    (is (< stop-took 2) "STOP returned at the timeout, not when the handler finished: ~A" stop-took)))

(test a-draining-stop-closes-an-idle-keep-alive-connection-at-once
  (let ((stop-took nil) (after :unset))
    (with-workers-server (port server (drain-app 0))
      (converse port (list (req "GET /fast HTTP/1.1" "Host: x"))
                :then (lambda (stream)
                        ;; The connection is open and idle: its request was answered.
                        (let ((start (get-internal-real-time)))
                          (srv:stop server :drain-timeout 5)
                          (setf stop-took (%elapsed-since start)))
                        (setf after (peer-closed-p stream)))))
    (is (< stop-took 1) "an idle connection is nothing to wait for: ~A" stop-took)
    (is-true after "and it was closed")))

(test begin-drain-keeps-accepting-and-closes-each-connection-after-its-response
  (with-workers-server (port server (drain-app 0))
    (is-false (srv:draining-p server))
    (srv:begin-drain server)
    (is-true (srv:draining-p server))
    (let ((r (get* port "GET /fast HTTP/1.1" "Host: x")))
      (is (= 200 (status-of r)) "still accepting and answering")
      (is (string-equal "close" (header-of r "Connection")) "each response now closes its connection"))))

(test stop-without-a-drain-timeout-closes-at-once-as-before
  "The default STOP closes a connection with a request in flight without answering it, as it
did before #388. It still waits for its worker threads (up to *STOP-WAIT-SECONDS*), so the
property is the response, not STOP's duration."
  (let ((slow :unset))
    (with-workers-server (port server (drain-app 2.0))
      (let ((client (bt:make-thread
                     (lambda () (setf slow (handler-case (get* port "GET /slow HTTP/1.1" "Host: x")
                                             (error () :error))))
                     :name "drain test: slow request")))
        (sleep 0.3)
        (srv:stop server)
        (bt:join-thread client)))
    (is (member slow '(nil :error)) "the request in flight got no response: ~S" slow)))

;;; --- SIGTERM to a serve-forever process drains it (#388, acceptance) -------------------
;;;
;;; A real process, so the signal arrives the way a platform sends it. THE SIGNAL GOES ONLY TO
;;; THE CHILD THIS TEST STARTED: the pid in the child's READY line is checked against the pid
;;; of the process launched here, and /bin/kill is given that one number. A child still alive
;;; at the end is terminated by its process handle.

(defun %read-ready (stream seconds)
  "The pid and port from the child's READY line, or NIL if it does not print one in SECONDS."
  (let ((deadline (+ (get-internal-real-time) (* seconds internal-time-units-per-second))))
    (loop while (< (get-internal-real-time) deadline)
          do (let ((line (and (listen stream) (read-line stream nil nil))))
               (cond ((null line) (sleep 0.05))
                     ((uiop:string-prefix-p "READY " line)
                      (destructuring-bind (_ pid port) (uiop:split-string line)
                        (declare (ignore _))
                        (return (values (parse-integer pid) (parse-integer port)))))
                     ((uiop:string-prefix-p "CHILD-ERROR" line) (return nil)))))))

;; Unix only: Windows has no SIGTERM, and serve-forever installs no handler for it there (a
;; supervisor stops a Windows process through a console control event or a service STOP). The
;; drain itself is tested on every OS by the server-level tests above, and the choice of which
;; stop drains by ONLY-SIGTERM-WAITS-THE-GRACE-PERIOD, which sends no signal.
#-win32
(defun %sigterm-drain-check (&optional extra-environment)
  "The acceptance test #388 asks for. The child drains for 1.5 s and has a request 4.5 s long
in flight when SIGTERM arrives: during the grace period the readiness path answers 503 and
another request is answered; after it, a new connection is refused; the request in flight
completes; and the process exits by itself, well within grace plus timeout.
The refusal is checked 2.4 s after /bin/kill returns, so 0.9 s after the grace period ends and
well before the request in flight does (#540). With a 2.5 s request and the check timed from
before /bin/kill started, the check fell in a window about 0.3 s wide, and a slow runner could
reach it before the listener closed.
EXTRA-ENVIRONMENT is added to the child's environment, as \"NAME=value\" strings."
  (let* ((root (merge-pathnames "../" (asdf:system-source-directory "hyperion")))
         (child (uiop:launch-program
                 (list "sbcl" "--dynamic-space-size" "2048" "--script"
                       (namestring (asdf:system-relative-pathname "hyperion" "tests/drain-child.lisp")))
                 :output :stream :error-output nil
                 :environment (append (list (format nil "CL_SOURCE_REGISTRY=~A//~A" (namestring (truename root))
                                                    #+win32 ";" #-win32 ":")
                                            "HYPERION_DRAIN_SECONDS=1.5"
                                            "HYPERION_DRAIN_TIMEOUT_SECONDS=10"
                                            "CHILD_SLOW=4.5")
                                      extra-environment
                                      (remove-if (lambda (e)
                                                   (some (lambda (p) (uiop:string-prefix-p p e))
                                                         '("CL_SOURCE_REGISTRY=" "HYPERION_DRAIN" "CHILD_SLOW="
                                                           "HYPERION_LOOPS=")))
                                                 (sb-ext:posix-environ)))))
         (launched (uiop:process-info-pid child)))
    (unwind-protect
         (multiple-value-bind (pid port) (%read-ready (uiop:process-info-output child) 180)
           (is-true pid "the child printed READY")
           (is (eql launched pid) "READY names the process this test launched, so only it is signalled")
           (when (and pid (eql launched pid))
             (let* ((slow nil)
                    (client (bt:make-thread
                             (lambda () (setf slow (handler-case (get* port "GET /slow HTTP/1.1" "Host: x")
                                                     (error (e) e))))
                             :name "sigterm test: slow request")))
               (sleep 0.3)
               (let ((t0 (get-internal-real-time))
                     (signalled nil))
                 (uiop:run-program (list "/bin/kill" "-TERM" (princ-to-string pid)))
                 ;; The signal has arrived by the time /bin/kill exits, and starting /bin/kill can
                 ;; itself take 0.3 s, so the refusal is timed from here, not from T0 (#540).
                 (setf signalled (get-internal-real-time))
                 (sleep 0.3)
                 (let ((health (get* port "GET /health HTTP/1.1" "Host: x"))
                       (fast (get* port "GET /fast HTTP/1.1" "Host: x")))
                   (is (= 503 (status-of health)) "the readiness path answers 503 while draining")
                   (is (= 200 (status-of fast)) "another request is still answered during the grace period")
                   (is (string-equal "close" (header-of fast "Connection"))
                       "and its connection closes, so the next one goes elsewhere"))
                 (sleep (max 0 (- 2.4 (%elapsed-since signalled))))
                 (is-true (connect-refused-p port) "after the grace period a new connection is refused")
                 (bt:join-thread client)
                 (is (and (stringp slow) (= 200 (status-of slow)) (string= "slow" (body-of slow)))
                     "the request in flight when SIGTERM arrived completed: ~S" slow)
                 (let ((rc (uiop:wait-process child)))
                   (is (eql 0 rc) "the process exited by itself, with 0")
                   (is (< (%elapsed-since t0) 6) "within the grace period plus the request's time: ~,1Fs"
                       (%elapsed-since t0)))))))
      (when (uiop:process-alive-p child)
        (uiop:terminate-process child :urgent t)
        (uiop:wait-process child)))))

#-win32
(test sigterm-drains-a-serve-forever-process
  (%sigterm-drain-check))

#-win32
(test sigterm-drains-a-serve-forever-process-on-four-loops
  "The same, with HYPERION_LOOPS=4 (#463): the grace period, the refusal of new connections and
the request in flight must hold on every loop, whichever one the connections landed on."
  (%sigterm-drain-check '("HYPERION_LOOPS=4")))

(defun %serve-forever-stop-time (reason drain-seconds)
  "How long SERVE-FOREVER on :uv takes to return after its stop function is called with
REASON, the way the signal handler calls it. The installer is replaced, so no signal is sent."
  (let* ((stop-fn nil)
         (ready (sb-thread:make-semaphore))
         (hsrv:*install-signal-handlers* (lambda (request-stop)
                                           (setf stop-fn request-stop)
                                           (lambda () nil)))
         (runner (bt:make-thread
                  (lambda ()
                    (hsrv:serve-forever (const-app 200 +ok+ '("ok"))
                                        :server :uv :port 0 :log nil :banner nil :request-guard :none
                                        :drain-seconds drain-seconds :drain-timeout 1
                                        :on-ready (lambda (s) (declare (ignore s))
                                                    (sb-thread:signal-semaphore ready))))
                  :name "drain test: serve-forever"
                  :initial-bindings `((hsrv:*install-signal-handlers* . ,hsrv:*install-signal-handlers*)
                                      (*standard-output* . ,(make-broadcast-stream))))))
    (sb-thread:wait-on-semaphore ready :timeout 10)
    (let ((start (get-internal-real-time)))
      (funcall stop-fn reason)
      (bt:join-thread runner)
      (%elapsed-since start))))

(test only-sigterm-waits-the-grace-period
  "SIGINT and Ctrl-C mean someone at a terminal wants it stopped; only SIGTERM drains (#388)."
  (let ((sigint (%serve-forever-stop-time :sigint 2))
        (sigterm (%serve-forever-stop-time :sigterm 2)))
    (is (< sigint 1) "SIGINT stops at once: ~,1Fs" sigint)
    (is (<= 2 sigterm 4) "SIGTERM keeps serving for the 2 s grace period first: ~,1Fs" sigterm)))

;;; The grace period ends when its seconds have passed since the signal arrived, not since
;;; SERVE-FOREVER's poll noticed it, and the listener closes then, not on the next poll (#540).
;;; With a 0.4 s poll the two were each up to 0.4 s late, and on a slow macOS runner the 0.1 s
;;; default was enough for SIGTERM-DRAINS-A-SERVE-FOREVER-PROCESS-ON-FOUR-LOOPS to find the
;;; port still accepting after the grace period.

(defparameter +grace-poll+ 1.2
  "The poll interval the grace-period test runs SERVE-FOREVER with. It is long so that each
half of #540's defect, when present, makes the listener close 0.6 s or more late, which is
large next to how late a busy CI runner schedules a thread. A 0.4 s poll left the defect
0.28 s late, and the fixed code once measured 0.16 s late on a macOS runner.")

(defun %grace-refusal-time (offset)
  "Run SERVE-FOREVER on :uv with a 1 s grace period and a +GRACE-POLL+ poll, call its stop
function the way the SIGTERM handler does OFFSET seconds after it is ready, and return how many
seconds after that call new connections are first refused, or NIL if not within 4 s. No signal
is sent."
  (let* ((stop-fn nil)
         (port nil)
         (ready (sb-thread:make-semaphore))
         (hsrv:*install-signal-handlers* (lambda (request-stop)
                                           (setf stop-fn request-stop)
                                           (lambda () nil)))
         (runner (bt:make-thread
                  (lambda ()
                    (hsrv:serve-forever (const-app 200 +ok+ '("ok"))
                                        :server :uv :port 0 :log nil :banner nil :loops 1 :request-guard :none
                                        :drain-seconds 1 :drain-timeout 1
                                        :on-ready (lambda (session)
                                                    (setf port (srv:server-port
                                                                (hsrv::server-session-handler session)))
                                                    (sb-thread:signal-semaphore ready))))
                  :name "grace test: serve-forever"
                  :initial-bindings `((hsrv:*install-signal-handlers* . ,hsrv:*install-signal-handlers*)
                                      (hsrv::*shutdown-poll-interval* . ,+grace-poll+)
                                      (*standard-output* . ,(make-broadcast-stream))))))
    (when (sb-thread:wait-on-semaphore ready :timeout 10)
      (sleep offset)
      (let ((start (get-internal-real-time)))
        (funcall stop-fn :sigterm)
        (prog1 (loop for now = (%elapsed-since start)
                     while (< now 4)
                     do (when (connect-refused-p port) (return now))
                        (sleep 0.01))
          (bt:join-thread runner))))))

(test the-listener-closes-when-the-grace-period-ends-whatever-the-poll-interval
  "With a 1.2 s poll (+GRACE-POLL+), the stop is requested 0.3 s and then 0.6 s into a poll, so
the poll notices it 0.9 s or 0.6 s later, before the 1 s grace period has ended. With the fix
new connections are refused 1 s after the request, and the accepted range is 0.95 s to 1.3 s.
Each half of #540's defect alone makes both runs at least 0.6 s late. A grace period counted
from the notice ends at 1.9 s and 1.6 s. A grace period whose sleep is a whole poll ends one
poll after the notice, at 2.1 s and 1.8 s."
  (dolist (offset '(0.3 0.6))
    (let ((refused (%grace-refusal-time offset)))
      (is (and refused (<= 0.95 refused 1.3))
          "stop ~,2Fs into a ~,1F s poll: ~:[not refused in 4 s~;~:*refused ~,2Fs after~]"
          offset +grace-poll+ refused))))

;;; --- responses encoded on the worker (#430) --------------------------------------------
;;;
;;; With :WORKERS, %PREPARE encodes a plain response on the worker that ran its handler, and
;;; %COMPLETE only writes it. Every other kind of response takes the loop's path as before.
;;; The suite above mostly runs inline, where %PREPARE is skipped, so these run with workers.

(defun completion-kinds (thunk)
  "Call THUNK while recording, for each call to %COMPLETE, whether its result arrived already
encoded: a list of :ENCODED or :RAW, in call order."
  (let ((kinds '()) (lock (sb-thread:make-mutex)))
    (sb-int:encapsulate 'srv::%complete 'record-kind
                        (lambda (f conn app state result &rest more)
                          (sb-thread:with-mutex (lock)
                            (push (if (srv::encoded-p result) :encoded :raw) kinds))
                          (apply f conn app state result more)))
    (unwind-protect (funcall thunk)
      (sb-int:unencapsulate 'srv::%complete 'record-kind))
    (reverse kinds)))

(test with-workers-a-plain-response-reaches-the-loop-already-encoded
  "Where the encoding ran is the property, so it is asserted directly: with workers, a plain
response arrives at %COMPLETE encoded; inline, it arrives as the handler's list, as before."
  (let ((kinds (completion-kinds
                (lambda ()
                  (with-workers-server (port server (const-app 200 +ok+ (list "hello")))
                    (is (string= "hello" (body-of (get* port "GET / HTTP/1.1" "Host: x")))))))))
    (is (equal '(:encoded) kinds) "with workers: ~S" kinds))
  (let ((kinds (completion-kinds
                (lambda ()
                  (with-dispatch (srv:*inline-dispatch*)
                   (with-server (port (const-app 200 +ok+ (list "hello")) :loops 1)
                    (is (string= "hello" (body-of (get* port "GET / HTTP/1.1" "Host: x"))))))))))
    (is (equal '(:raw) kinds) "inline: ~S" kinds)))

(test with-workers-head-still-gets-the-head-only
  (with-workers-server (port server (const-app 200 +ok+ (list "hello")))
    (multiple-value-bind (head get lines) (head-then-get port)
      (is (= 2 lines))
      (is (string= "" (body-after-head head)) "the HEAD response carried a body")
      (is (and get (string= (header-of get "Content-Length") (header-of head "Content-Length")))))))

(test with-workers-a-bodiless-status-carries-no-body-and-no-length
  "1xx, 204 and 304 carry no Content-Length (#383), and a body the handler supplied is dropped.
A response with such a body is left to the loop, which drops it with a warning; one without
is encoded on the worker. Both are checked."
  (dolist (body '(("never sent") nil))
    (dolist (status '(204 304))
      (with-workers-server (port server (const-app status +ok+ body))
        (let ((text (raw-exchange port (concatenate 'string
                                                    (req "GET / HTTP/1.1" "Host: x")
                                                    (req "GET / HTTP/1.1" "Host: x"
                                                         "Connection: close")))))
          (is (= 2 (count-status-lines text)) "status ~D, body ~S" status body)
          (is (null (search "Content-Length" text)) "status ~D, body ~S has a length" status body)
          (is (null (search "never sent" text)) "status ~D: the body was sent" status))))))

(test with-workers-a-streamed-body-stays-on-the-loop-path
  (let ((kinds (completion-kinds
                (lambda ()
                  (with-workers-server (port server (stream-app "one" "two"))
                    (let ((body (body-of (stream-get port "GET / HTTP/1.1" "Host: x"))))
                      ;; The chunked text, framing included: "3 one 3 two 0".
                      (is (and (search "one" body) (search "two" body)) "body: ~S" body)))))))
    (is (equal '(:raw) kinds) "a function body must not be encoded on the worker: ~S" kinds)))

(test with-workers-pipelined-responses-come-back-in-request-order
  (with-workers-server (port server (echo-path-app))
    (let ((rs (converse port (loop for i below 6 collect (req (format nil "GET /r~D HTTP/1.1" i)
                                                             "Host: x"))
                        :responses 6)))
      (is (equal (loop for i below 6 collect (format nil "/r~D" i)) (mapcar #'body-of rs))))))

(test with-workers-a-header-we-refuse-to-send-becomes-500
  (let ((kinds (completion-kinds
                (lambda ()
                  (with-workers-server (port server
                                        (const-app 200 (list :x-evil
                                                             (format nil "a~AbSet-Cookie: c=1" +cr+))
                                                   '("body")))
                    (is (= 500 (status-of (get* port "GET / HTTP/1.1" "Host: x")))))))))
    (is (equal '(:raw) kinds) "a refused header is left to the loop, which answers 500: ~S" kinds)))

;;; --- dev:serve on :uv runs handlers on a worker pool (#432) ---------------------------------

(defun %dev-serve-handler-thread (&rest serve-args)
  "Start hyperion/dev:serve on :uv with SERVE-ARGS on an ephemeral port, answer one request,
stop it, and return the name of the thread the handler ran on. The request guard is off: it
checks the port the server was asked for, and 0 is not the port a request arrives on."
  (let* ((root (uiop:ensure-directory-pathname
                (merge-pathnames (format nil "hyperion-dev-uv-~D-~D" (get-universal-time) (random 100000))
                                 (uiop:temporary-directory))))
         (ran-on nil)
         (d nil))
    (ensure-directories-exist root)
    (unwind-protect
         (let ((*standard-output* (make-broadcast-stream)))
           (setf d (apply #'hyperion/dev:serve
                          (lambda ()
                            (lambda (env)
                              (declare (ignore env))
                              (setf ran-on (sb-thread:thread-name sb-thread:*current-thread*))
                              (list 200 +ok+ (list "x"))))
                          :paths (list root) :server :uv :port 0 :request-guard :none
                          :watch-framework nil :interval 5
                          serve-args))
           (get* (srv:server-port (hyperion/dev::dev-handler d)) "GET / HTTP/1.1" "Host: x")
           ran-on)
      (ignore-errors (hyperion/dev:unwatch d))
      (ignore-errors (aion/fs:delete-tree root)))))

(test dev-serve-on-uv-runs-handlers-on-a-worker-pool
  (is (search "server-uv-worker" (or (%dev-serve-handler-thread :workers 2) ""))
      "with :workers 2 the handler ran on the server's pool")
  (is (search "server-uv-worker" (or (%dev-serve-handler-thread) ""))
      "and with no :workers, dev:serve gives :uv a pool by default")
  (is (not (search "server-uv-worker" (or (%dev-serve-handler-thread :workers nil) "")))
      "control: with :workers nil it ran on the loop thread"))

;;; --- a desktop app on :uv (#472) ---------------------------------------------------------
;;;
;;; hyperion/desktop:run-app gives :uv a worker pool unless told otherwise, because on the loop
;;; thread a handler that waits holds up every other request. These go through RUN-APP itself:
;;; ON-READY runs once the server listens and before any shell starts, sends its requests, and
;;; leaves RUN-APP with THROW, whose unwind stops the server. The launcher must exist for
;;; RUN-APP's up-front check, and is never started.

(defparameter +slow-seconds+ 1.5
  "How long the slow handler in the tests below waits before it answers.")

(defun %desktop-uv-fast-seconds (&rest run-app-args)
  "Start a desktop app on :uv through RUN-APP with RUN-APP-ARGS. While a request to /slow is
waiting in its handler, time a request to /fast, and return the seconds it took.

/fast is sent only once the /slow handler has signalled that it is running, not after a fixed
pause: after a pause, a loaded machine could let /fast reach the single loop first, and the
:workers nil control would then pass or fail by chance (review of train 19, #479). The slow
client is joined with AION/TEST-THREADS:JOIN, which signals if it failed or never finished."
  (let* ((entered (sb-thread:make-semaphore :name "desktop-uv-slow-entered"))
         (app (lambda (env)
                (when (equal (getf env :path-info) "/slow")
                  (sb-thread:signal-semaphore entered)
                  (sleep +slow-seconds+))
                (list 200 +ok+ (list "x")))))
    (catch 'run-app-done
      (apply #'hyperion/desktop:run-app app
             :server :uv :shell :webview :launcher sb-ext:*runtime-pathname*
             :on-ready
             (lambda (url)
               (let* ((port (parse-integer url :start (1+ (position #\: url :from-end t))
                                               :junk-allowed t))
                      (host (format nil "Host: 127.0.0.1:~D" port))
                      (slow (sb-thread:make-thread
                             (lambda () (get* port "GET /slow HTTP/1.1" host))
                             :name "desktop-uv-slow-client")))
                 (unless (sb-thread:wait-on-semaphore entered :timeout 10)
                   (error "/slow did not reach its handler within 10 s"))
                 (let ((start (get-internal-real-time)))
                   (get* port "GET /fast HTTP/1.1" host)
                   (let ((took (/ (- (get-internal-real-time) start)
                                  internal-time-units-per-second)))
                     (aion/test-threads:join slow)
                     (throw 'run-app-done (float took))))))
             run-app-args))))

(defun %desktop-uv-thread-names (&rest run-app-args)
  "Start a desktop app on :uv through RUN-APP with RUN-APP-ARGS, and return the names of the
server's loop and worker threads while it runs, sorted."
  (catch 'run-app-done
    (apply #'hyperion/desktop:run-app (const-app 200 +ok+ '("x"))
           :server :uv :shell :webview :launcher sb-ext:*runtime-pathname*
           :on-ready
           (lambda (url)
             (declare (ignore url))
             (throw 'run-app-done
               (sort (loop for th in (sb-thread:list-all-threads)
                           for name = (or (sb-thread:thread-name th) "")
                           when (or (search "aion/uv loop" name)
                                    (search "server-uv-worker" name))
                             collect name)
                     #'string<)))
           run-app-args)))

(test a-desktop-app-on-uv-runs-one-loop-and-two-workers-by-default
  (let ((names (%desktop-uv-thread-names)))
    (is (equal '("aion/uv loop" "server-uv-worker-0" "server-uv-worker-1") names)
        "run-app's defaults on :uv: ~S" names))
  (let ((names (%desktop-uv-thread-names :workers 3)))
    (is (= 3 (count-if (lambda (n) (search "server-uv-worker" n)) names))
        ":workers 3 given to run-app reached the server: ~S" names))
  #-win32
  (let ((names (%desktop-uv-thread-names :loops 2)))
    (is (equal '("aion/uv loop 0" "aion/uv loop 1")
               (remove-if-not (lambda (n) (search "aion/uv loop" n)) names))
        ":loops 2 given to run-app reached the server: ~S" names)))

(test a-desktop-app-on-uv-answers-while-a-slow-handler-waits
  (let ((took (%desktop-uv-fast-seconds)))
    (is (< took 0.75)
        "with run-app's default workers, /fast took ~,2F s behind a ~A s handler" took +slow-seconds+))
  (let ((took (%desktop-uv-fast-seconds :workers nil)))
    (is (>= took 1.0)
        "control: with :workers nil, /fast waited for the slow handler, took ~,2F s" took)))

;;; --- several loops (#463) -----------------------------------------------------------------
;;;
;;; A server of several loops, with workers because it refuses the inline dispatcher. The
;;; schemes that move sockets between loops are Unix-only; on Windows every server has one loop.

(defmacro with-loops-server ((port server app loops &key (scheme :auto) (workers 4)) &body body)
  "Start APP on LOOPS loops with SCHEME and WORKERS workers on an ephemeral port, bind SERVER
and PORT, and always stop it."
  `(let* ((,server (srv:start ,app :port 0 :workers ,workers :loops ,loops :scheme ,scheme))
          (,port (srv:server-port ,server)))
     (unwind-protect (progn ,@body) (srv:stop ,server))))

(defun open-connections (port n)
  "N sockets connected to PORT, each after one request answered on it, so the server has taken
each one on before this returns. The caller closes them."
  (loop repeat n
        collect (let ((s (make-instance 'sock:inet-socket :type :stream :protocol :tcp)))
                  (ports:with-deadline (+io-timeout+ (%what "GET /" port))
                    (sock:socket-connect s #(127 0 0 1) port)
                    (let ((stream (sock:socket-make-stream s :input t :output t
                                                             :element-type '(unsigned-byte 8))))
                      (write-sequence (sb-ext:string-to-octets (req "GET / HTTP/1.1" "Host: x")
                                                               :external-format :latin-1)
                                      stream)
                      (force-output stream)
                      (read-response stream)))
                  s)))

#-win32
(test handoff-gives-each-loop-its-turn
  "Under :HANDOFF the first loop accepts every connection and gives them out in turn, itself
included, so 40 connections to four loops are ten each (#463)."
  (with-loops-server (port server (const-app 200 +ok+ '("ok")) 4 :scheme :handoff)
    (is (= 4 (length (srv:server-loops server))))
    (let ((sockets (open-connections port 40)))
      (unwind-protect
           (is (equal '(10 10 10 10) (srv:server-loop-connections server))
               "connections per loop: ~S" (srv:server-loop-connections server))
        (mapc #'sock:socket-close sockets)))))

#-win32
(test every-scheme-takes-every-connection-on-some-loop
  "Whatever the scheme, each connection is taken on by exactly one loop: 40 connections are 40
in the per-loop counts. How evenly depends on the scheme and is measured on #463. Only :HANDOFF
(by construction) and :REUSEPORT (the kernel hashes each connection's addresses) are asserted to
use more than one loop. :SHARED leaves it to which loop the kernel wakes, and with connections
arriving one at a time Linux woke the same loop for all 40 (0 0 0 40, #463's first CI run)."
  (dolist (scheme (append '(:shared :handoff) #+linux '(:reuseport)))
    (with-loops-server (port server (const-app 200 +ok+ '("ok")) 4 :scheme scheme)
      (let ((sockets (open-connections port 40)))
        (unwind-protect
             (let ((counts (srv:server-loop-connections server)))
               (is (= 40 (reduce #'+ counts)) "~S: connections per loop ~S" scheme counts)
               (unless (eq scheme :shared)
                 (is (< 1 (count-if #'plusp counts)) "~S: every connection on one loop: ~S"
                     scheme counts))
               ;; Under :SHARED and :REUSEPORT every loop listens: without that, all of them
               ;; would be served by the first loop, which the counts cannot show for :SHARED.
               (unless (eq scheme :handoff)
                 (is (every #'srv::shard-listener (srv::server-shards server))
                     "~S: a loop without a listener" scheme)))
          (mapc #'sock:socket-close sockets))))))

#-win32
(test each-response-is-written-by-the-loop-that-owns-its-connection
  "A handler runs on a worker, and its response must be written on the thread of the loop that
owns the connection, never another loop's or the worker's (#463). Every NET:WRITE-BYTES call is
recorded with whether it ran on its connection's loop, over 40 connections on four loops."
  (let ((calls '()) (lock (sb-thread:make-mutex)))
    (sb-int:encapsulate 'aion/uv/net:write-bytes 'record-owner
                        (lambda (f conn &rest args)
                          (sb-thread:with-mutex (lock)
                            (push (cons (uv:loop-thread-p (aion/uv/net:connection-loop conn))
                                        (aion/uv/net:connection-loop conn))
                                  calls))
                          (apply f conn args)))
    (unwind-protect
         (with-loops-server (port server (const-app 200 +ok+ '("ok")) 4 :scheme :handoff)
           (mapc #'sock:socket-close (open-connections port 40)))
      (sb-int:unencapsulate 'aion/uv/net:write-bytes 'record-owner))
    (is (<= 40 (length calls)) "~D writes recorded" (length calls))
    (is (every #'car calls) "~D of ~D writes ran off their connection's loop"
        (count-if-not #'car calls) (length calls))
    (is (= 4 (length (remove-duplicates (mapcar #'cdr calls))))
        "the writes were spread over ~D loops" (length (remove-duplicates (mapcar #'cdr calls))))))

#-win32
(test a-draining-stop-finishes-requests-in-flight-on-every-loop
  "Under :HANDOFF the n-th connection goes to loop n. The first gets a request answered at once
and the other three a slow one, so when a draining STOP starts the first loop has nothing in
flight and the others each have one. Each slow request must be answered and told the connection
closes, a new connection is refused, and STOP returns once they are done, not at the timeout
(#463, #388). A drain that looked only at the first loop would find nothing to wait for and
close the other three mid-request."
  (let ((results (make-array 4 :initial-element nil)) (stop-took nil))
    (with-loops-server (port server (drain-app 1.0) 4 :scheme :handoff :workers 8)
      (let ((clients (loop for i below 4
                           collect (let ((i i))
                                     (prog1 (bt:make-thread
                                             (lambda () (setf (aref results i)
                                                              (handler-case
                                                                  (get* port (if (zerop i)
                                                                                 "GET /fast HTTP/1.1"
                                                                                 "GET /slow HTTP/1.1")
                                                                        "Host: x")
                                                                (error (e) e))))
                                             :name "multi-loop drain test")
                                       ;; In order, so connection i reaches loop i.
                                       (%wait-until (lambda () (= (1+ i) (reduce #'+ (srv:server-loop-connections server))))))))))
        (sleep 0.3)
        (is (equal '(1 1 1 1) (srv:server-loop-connections server))
            "one request on each loop: ~S" (srv:server-loop-connections server))
        (let* ((start (get-internal-real-time))
               (stopper (bt:make-thread (lambda () (srv:stop server :drain-timeout 5)
                                          (setf stop-took (%elapsed-since start)))
                                        :name "multi-loop drain test: stop")))
          (sleep 0.2)
          (is-true (connect-refused-p port) "a new connection is refused once the drain has begun")
          (mapc #'bt:join-thread clients)
          (bt:join-thread stopper))))
    (is (and (stringp (aref results 0)) (= 200 (status-of (aref results 0))))
        "the first loop's request, answered before the drain: ~S" (aref results 0))
    (loop for i from 1 below 4
          for r = (aref results i)
          do (is (and (stringp r) (= 200 (status-of r)) (string= "slow" (body-of r))
                      (string-equal "close" (header-of r "Connection")))
                 "the slow request on loop ~D: ~S" i r))
    (is (and stop-took (< stop-took 3)) "STOP returned once the requests finished: ~A" stop-took)))

#-win32
(test a-failed-start-of-several-loops-leaves-no-thread-or-listener
  "When START fails after making its loops, it closes them all and starts no workers (#463).
:REUSEPORT fails its first bind where libuv refuses the flag (macOS); elsewhere a port already
bound without SO_REUSEPORT refuses the first loop's bind. Either way START signals, and the
threads, the descriptors (each loop holds some from the moment it is made) and the port are as
they were."
  (let* ((threads (length (sb-thread:list-all-threads)))
         (blocker (make-instance 'sock:inet-socket :type :stream :protocol :tcp))
         ;; After the blocker is made, so its own descriptor is in both counts.
         (descriptors (%open-descriptors)))
    (setf (sock:sockopt-reuse-address blocker) t)
    (sock:socket-bind blocker #(127 0 0 1) 0)
    (sock:socket-listen blocker 5)
    (let ((port (nth-value 1 (sock:socket-name blocker))))
      (unwind-protect
           (progn
             (signals error (srv:start (const-app 200 +ok+ '("ok"))
                                       :port port :workers 2 :loops 4 :scheme :reuseport))
             (is (%wait-until (lambda () (= threads (length (sb-thread:list-all-threads)))))
                 "~D threads before, ~D after" threads (length (sb-thread:list-all-threads)))
             (is (%wait-until (lambda () (= descriptors (%open-descriptors))))
                 "~D open descriptors before, ~D after" descriptors (%open-descriptors)))
        (sock:socket-close blocker)))))

#-win32
(test several-loops-refuse-the-inline-dispatcher
  "The inline dispatcher runs handlers on the loop thread, and with several loops that would be
several handlers at once for an app written for one; START says so instead (#463)."
  (with-dispatch (srv:*inline-dispatch*)
    (signals error (srv:start (const-app 200 +ok+ '("ok")) :port 0 :loops 2))))

(defun %loop-threads ()
  "The live threads named as server-uv names a loop's thread."
  (remove-if-not (lambda (th) (uiop:string-prefix-p "aion/uv loop" (sb-thread:thread-name th)))
                 (sb-thread:list-all-threads)))

#-win32
(test stop-ends-every-loops-thread
  "STOP closes every one of a server's loops, not only the first: a server of four loops starts
four loop threads and leaves none (#463). The port stopping answering does not show this, because
closing a loop's listener and closing the loop are two separate ways it would."
  (let ((before (length (%loop-threads))))
    (let ((server (srv:start (const-app 200 +ok+ '("ok")) :port 0 :workers 2 :loops 4)))
      (is (= (+ before 4) (length (%loop-threads))) "four loop threads started")
      (srv:stop server))
    (is (%wait-until (lambda () (= before (length (%loop-threads)))))
        "~D loop threads before, ~D after STOP" before (length (%loop-threads)))))

#+win32
(test windows-runs-one-loop-and-says-so-once
  "Windows runs one loop per server whatever :LOOPS asks, because moving a socket between loops
needs WSADuplicateSocket there (#463). Two servers asked for four loops each run one, and the
notice that says so is logged once, not on every start."
  (let ((srv::*one-loop-noted* nil) (logged 0))
    (sb-int:encapsulate 'srv::%note-one-loop 'count-notices
                        (lambda (f &rest args)
                          (let ((result (apply f args)))
                            (when result (incf logged))
                            result)))
    (unwind-protect
         (dotimes (i 2)
           (let ((server (srv:start (const-app 200 +ok+ '("ok")) :port 0 :workers 2 :loops 4)))
             (unwind-protect
                  (progn
                    (is (= 1 (length (srv:server-loops server))) "server ~D ran ~D loops"
                        i (length (srv:server-loops server)))
                    (is (= 200 (status-of (get* (srv:server-port server) "GET / HTTP/1.1" "Host: x")))))
               (srv:stop server))))
      (sb-int:unencapsulate 'srv::%note-one-loop 'count-notices))
    (is (= 1 logged) "the notice was logged ~D times for two servers" logged)))

;;; --- the CPU count in a container (#475) -------------------------------------
;;;
;;; The cgroup files are read from *CGROUP-ROOT* and *SELF-CGROUP-FILE*, so these tests build a
;;; fixture tree under a fresh temporary directory and point both at it. START consults the
;;; tree on every Unix host; Windows always runs one loop and never reads it.

(defun %write-text (file text)
  (ensure-directories-exist file)
  (with-open-file (out file :direction :output :if-exists :supersede)
    (write-string text out)))

(defmacro %with-cgroup-tree ((root self-file) (self-line &rest cpu-max) &body forms)
  "A fixture cgroup v2 tree: ROOT is its mount, SELF-FILE names the process's cgroup with
SELF-LINE, and each (DIRECTORY TEXT) in CPU-MAX writes TEXT to DIRECTORY/cpu.max under ROOT
(\"\" for ROOT itself). Deleted afterwards."
  (let ((base (gensym "BASE")))
    `(let* ((,base (aion/fs:make-temporary-directory "uv-cgroup"))
            (,root (merge-pathnames "fs/" ,base))
            (,self-file (merge-pathnames "proc-self-cgroup" ,base)))
       (ensure-directories-exist ,root)
       (unwind-protect
            (progn
              (%write-text ,self-file ,self-line)
              (loop for (dir text) in (list ,@(mapcar (lambda (e) `(list ,@e)) cpu-max))
                    do (%write-text (merge-pathnames "cpu.max" (merge-pathnames dir ,root)) text))
              ,@forms)
         (uiop:delete-directory-tree ,base :validate t :if-does-not-exist :ignore)))))

(test cpu-max-gives-its-quota-over-its-period-rounded-up
  "The three lines #475 names, and lines that set no quota."
  (is (null (srv::%parse-cpu-max (format nil "max 100000~%"))))
  (is (eql 1 (srv::%parse-cpu-max (format nil "100000 100000~%"))))
  (is (eql 2 (srv::%parse-cpu-max (format nil "150000 100000~%"))))
  (is (eql 1 (srv::%parse-cpu-max "50000 100000")) "half a CPU still gets one")
  (is (null (srv::%parse-cpu-max "")))
  (is (null (srv::%parse-cpu-max "100000"))))

(test the-tightest-cpu-quota-on-the-cgroup-or-an-ancestor-applies
  "A process in /a/b. With 1.5 CPUs on /a/b and 1 on /a, the limit is 1. CONTROL: the same tree
with no quota on /a gives /a/b's 2. With no quota anywhere, or no cgroup v2 line at all, there
is no limit."
  (%with-cgroup-tree (root self) ((format nil "0::/a/b~%")
                                  ("a/b/" (format nil "150000 100000~%"))
                                  ("a/" (format nil "100000 100000~%"))
                                  ("" (format nil "max 100000~%")))
    (is (eql 1 (srv::%cgroup-cpu-limit :root root :self-file self))))
  (%with-cgroup-tree (root self) ((format nil "0::/a/b~%")
                                  ("a/b/" (format nil "150000 100000~%"))
                                  ("a/" (format nil "max 100000~%")))
    (is (eql 2 (srv::%cgroup-cpu-limit :root root :self-file self))))
  (%with-cgroup-tree (root self) ((format nil "0::/~%")
                                  ("" (format nil "max 100000~%")))
    (is (null (srv::%cgroup-cpu-limit :root root :self-file self))))
  (%with-cgroup-tree (root self) ((format nil "12:cpu,cpuacct:/a~%")
                                  ("a/" (format nil "100000 100000~%")))
    (is (null (srv::%cgroup-cpu-limit :root root :self-file self))
        "a cgroup v1 line is not read as v2")))

(test the-cpu-count-is-the-smallest-and-names-its-source
  (is (equal '(1 :cgroup)
             (multiple-value-list
              (srv::%smallest-cpu-count '((:sysconf . 8) (:affinity . 8) (:cgroup . 1))))))
  (is (equal '(2 :affinity)
             (multiple-value-list
              (srv::%smallest-cpu-count '((:sysconf . 8) (:affinity . 2) (:cgroup . nil))))))
  (is (equal '(4 :sysconf)
             (multiple-value-list
              (srv::%smallest-cpu-count '((:sysconf . 4) (:affinity . 4) (:cgroup . nil)))))
      "a tie keeps sysconf"))

#-win32
(test auto-loops-follow-a-one-cpu-container-and-start-logs-where-from
  "With a cgroup quota of one CPU, :LOOPS :AUTO with workers is one loop, and the listening log
line says :LOOPS-FROM cgroup. CONTROL: the same tree without the quota gives what sysconf and
the affinity mask give (at most 4), and does not say cgroup."
  (let ((srv:*default-loops* :auto))
    (%with-cgroup-tree (root self) ((format nil "0::/~%")
                                    ("" (format nil "100000 100000~%")))
      (let ((srv::*cgroup-root* root) (srv::*self-cgroup-file* self)
            (out (make-string-output-stream)))
        (is (equal '(1 :cgroup) (multiple-value-list (srv::%default-loop-count 2))))
        (unwind-protect
             (progn
               (aion/log:setup :env :prod :level :info :stream out)
               (let ((server (srv:start (const-app 200 +ok+ '("ok")) :port 0 :workers 2)))
                 (unwind-protect (is (= 1 (length (srv:server-loops server))))
                   (srv:stop server))))
          (aion/log:setup :env :dev :level :warn :stream *standard-output*))
        (let ((log (get-output-stream-string out)))
          (is (search "\"loops-from\":\"cgroup\"" log) "no loops-from cgroup in ~S" log))))
    (%with-cgroup-tree (root self) ((format nil "0::/~%")
                                    ("" (format nil "max 100000~%")))
      (let ((srv::*cgroup-root* root) (srv::*self-cgroup-file* self))
        (multiple-value-bind (n source) (srv::%default-loop-count 2)
          ;; What this host gives without any quota, so the control holds on a one-CPU host
          ;; too, where the count is 1 with or without the cgroup.
          (is (= n (min 4 (srv::%smallest-cpu-count
                           (list (cons :sysconf (srv::%online-cores))
                                 (cons :affinity (srv::%affinity-count))))))
              "~D loops; sysconf ~D, affinity ~D" n (srv::%online-cores) (srv::%affinity-count))
          (is (not (eq :cgroup source))))))))

#+linux
(defun %cpus-allowed-list-count ()
  "The CPUs in this process's Cpus_allowed_list in /proc/self/status, such as 0-3,8,10-11."
  (with-open-file (in "/proc/self/status")
    (loop for line = (read-line in nil) while line
          when (uiop:string-prefix-p "Cpus_allowed_list:" line)
            return (loop for range in (uiop:split-string
                                       (string-trim '(#\Space #\Tab) (subseq line 18))
                                       :separator ",")
                         for dash = (position #\- range)
                         sum (if dash
                                 (1+ (- (parse-integer range :start (1+ dash))
                                        (parse-integer range :end dash)))
                                 1)))))

#+linux
(test the-affinity-count-agrees-with-the-kernels-cpus-allowed-list
  "The CPUs in this process's affinity mask, read through sched_getaffinity, are the CPUs the
kernel lists as allowed in /proc/self/status, a second reading of the same mask. Not nproc,
which current coreutils also limits by the cgroup quota and by OMP_ variables."
  (is (eql (%cpus-allowed-list-count) (srv::%affinity-count)))
  (is (<= (srv::%affinity-count) (srv::%online-cores))))

;;; --- #694 / #876: STOP with a loop thread stuck in a handler --------------------------

(test stop-with-a-loop-thread-stuck-in-a-handler-returns-and-keeps-that-loop
  "A handler run on the loop thread (no :WORKERS) blocks. STOP must still return, leave that
loop closed but unfreed rather than free it under the handler, and keep it, so a later STOP,
once the handler has returned, frees it. Before #876's review the CLOSE-LOOP in STOP signalled
and unwound STOP partway."
  (let ((gate (sb-thread:make-semaphore))
        (entered (sb-thread:make-semaphore))
        (client nil))
    (unwind-protect
         (let* ((srv::*stop-wait-seconds* 0.5)
                (server (srv:start (lambda (env)
                                     (declare (ignore env))
                                     (sb-thread:signal-semaphore entered)
                                     (sb-thread:wait-on-semaphore gate :timeout 30)
                                     (list 200 +ok+ (list "late")))
                                   :port 0))
                (port (srv:server-port server))
                (loop (srv::server-loop server)))
           ;; THREAD-LIFETIME: scoped -- its request ends once the handler is released, and it
           ;; is joined below.
           (setf client (bt:make-thread
                         (lambda () (ignore-errors (get* port "GET / HTTP/1.1" "Host: x")))))
           (is (sb-thread:wait-on-semaphore entered :timeout 10) "control: the handler is running")
           (let ((start (get-internal-real-time)))
             (finishes (srv:stop server))
             (is (< (/ (- (get-internal-real-time) start) internal-time-units-per-second) 10)
                 "STOP returned without waiting for the handler"))
           (is (null (uv:loop-freed-p loop)) "the stuck loop was not freed")
           (is (srv::server-shards server) "the stuck shard is kept for a later STOP")
           (sb-thread:signal-semaphore gate 10)
           (aion/test-threads:join client)
           (setf client nil)
           (finishes (srv:stop server))
           (is (eq :freed (uv:loop-freed-p loop)) "a later STOP frees it")
           (is (null (srv::server-shards server))))
      (sb-thread:signal-semaphore gate 10)
      (when client (ignore-errors (aion/test-threads:join client))))))

;;; --- a request nobody answers (#456) -----------------------------------------
;;;
;;; The server here is a socket that listens and never accepts: the kernel completes the
;;; connection and takes the request, and no response ever comes. That is what a server
;;; regression that stops answering looks like to this suite's client.

(defun %silent-listener ()
  "A listening loopback socket that nothing accepts on, and its port."
  (let ((s (make-instance 'sock:inet-socket :type :stream :protocol :tcp)))
    (setf (sock:sockopt-reuse-address s) t)
    (sock:socket-bind s #(127 0 0 1) 0)
    (sock:socket-listen s 8)
    (values s (nth-value 1 (sock:socket-name s)))))

(defvar *silent-port* nil
  "The port A-REQUEST-NOBODY-ANSWERS sends to, bound by the test that runs it.")

(def-suite unanswered-fixture
  :description "Not in SERVER-UV. Run only by the test below, which counts its results.")

(test (a-request-nobody-answers :suite unanswered-fixture)
  (get* *silent-port* "GET /never HTTP/1.1" "Host: x")
  (pass "never reached: nothing answers"))

(test an-unanswered-request-fails-its-own-test-and-the-run-goes-on
  "#456. A request whose response never arrives used to signal SB-EXT:TIMEOUT, which is not an
ERROR, so FiveAM did not catch it and the image quit, ending the run at that test. Now it is
an ERROR naming the request, recorded as that test's failure.

The inner test runs with the deadline at 1 s instead of +IO-TIMEOUT+. The checks: the inner
run returns, with exactly one result, a failure; its message names the request and the port;
no thread was left running; and the client's socket was closed, which the listener sees as
the end of the stream once it accepts the connection the client left in its queue."
  (multiple-value-bind (listener port) (%silent-listener)
    (unwind-protect
         (let* ((before (sb-thread:list-all-threads))
                (results (let ((*silent-port* port)
                               (+io-timeout+ 1)
                               (*test-dribble* (make-broadcast-stream)))
                           (run 'a-request-nobody-answers)))
                (failures (remove-if-not (lambda (r) (typep r 'fiveam::test-failure)) results)))
           (is (= 1 (length results) (length failures))
               "expected one failed result from the inner run, got ~S" results)
           (when failures
             (let ((reason (fiveam::reason (first failures))))
               (is (search (format nil "no response to GET /never HTTP/1.1 on port ~D" port)
                           reason)
                   "the failure should name the request and the port: ~S" reason)))
           (is (null (set-difference (sb-thread:list-all-threads) before))
               "a thread was left running: ~S"
               (set-difference (sb-thread:list-all-threads) before))
           (let ((server-side (sock:socket-accept listener)))
             (unwind-protect
                  (let ((st (sock:socket-make-stream
                             server-side :input t :element-type '(unsigned-byte 8))))
                    (ports:with-deadline (+io-timeout+ "the client's end of the connection")
                      (loop while (read-byte st nil nil)))
                    (pass "the client closed its socket"))
               (ignore-errors (sock:socket-close server-side)))))
      (ignore-errors (sock:socket-close listener)))))

;;; --- #877: STOP when uv_loop_close still reports a shard's loop busy ----------------

(test stop-logs-a-loop-left-unfreed-and-keeps-that-loop
  "A shard loop that uv_loop_close still reports busy after its handles are closed. CLOSE-LOOP
warns with LOOP-LEFT-UNFREED; %CLOSE-SHARD-LOOP logs and muffles it, so the warning does not
reach STOP's caller, and STOP keeps the unfreed loop. Once the loop can close, a later STOP frees
it. The busy state is made with a timer handle nothing owns and with CLOSE-LOOP's closing step
stubbed out, as in aion/uv's control for #877."
  (let* ((server (srv:start (const-app 200 +ok+ (list "x")) :port 0))
         (loop (srv::server-loop server))
         (handle (cffi:foreign-alloc :char :count (aion/uv/ffi:uv-handle-size aion/uv/ffi:+uv-timer+)))
         (done (sb-thread:make-semaphore))
         (escaped '())
         (out (make-string-output-stream))
         (close-step (fdefinition 'aion/uv::%close-open-handles)))
    (uv:submit loop (lambda ()
                      (aion/uv/ffi:uv-timer-init (uv:loop-pointer loop) handle)
                      (sb-thread:signal-semaphore done)))
    (is (sb-thread:wait-on-semaphore done :timeout 10) "control: the timer was created on the loop")
    (unwind-protect
         (progn
           (setf (fdefinition 'aion/uv::%close-open-handles)
                 (lambda (l) (declare (ignore l)) nil))
           (aion/log:setup :env :prod :level :info :stream out)
           (handler-bind ((uv:loop-left-unfreed (lambda (w) (push w escaped))))
             (finishes (srv:stop server))))
      (setf (fdefinition 'aion/uv::%close-open-handles) close-step)
      (aion/log:setup :env :dev :level :warn :stream *standard-output*))
    (is (null escaped) "the warning was handled inside STOP; ~D reached the caller" (length escaped))
    (let ((log (get-output-stream-string out)))
      (is (search "still reports the loop busy" log) "no log line for the unfreed loop in ~S" log)
      (is (search "\"open-handles\":1" log) "the log line counts the timer: ~S" log))
    (is (null (uv:loop-freed-p loop)) "the busy loop was not freed")
    (is (srv::server-shards server) "the busy shard is kept for a later STOP")
    (finishes (srv:stop server))
    (is (eq :freed (uv:loop-freed-p loop)) "a later STOP frees it")
    (is (null (srv::server-shards server)))
    (cffi:foreign-free handle)))

;;; --- the transport (#125) ----------------------------------------------------
;;;
;;; Every octet server-uv sends or receives goes through the connection's transport, which is
;;; what lets TLS be added as a transport without touching the HTTP code. The first test starts
;;; the server with a transport that counts what passes through it, makes one request of each
;;; kind of response, and compares the counts with what the client sent and received. A write
;;; that reached the socket some other way would make the client's count larger than the
;;; transport's. The second checks that what the server serves is what TRANSPORT-RECEIVE
;;; returned, not what arrived on the socket, which is the property decryption depends on.

(defclass %counting-transport (srv::plaintext-transport)
  ((sent :initform 0 :accessor %sent)
   (received :initform 0 :accessor %received)
   (freed :initform 0 :accessor %freed))
  (:documentation "The plaintext transport, counting octets each way and how often it is
freed. One per connection, so a count belongs to one connection."))

(defun %octet-count (octets)
  "How many octets OCTETS, a vector or a list of vectors, puts on the wire."
  (if (listp octets) (reduce #'+ octets :key #'length) (length octets)))

(defmethod srv::transport-write :before ((tr %counting-transport) conn octets
                                         &key on-complete on-error)
  (declare (ignore conn on-complete on-error))
  (incf (%sent tr) (%octet-count octets)))

(defmethod srv::transport-receive :before ((tr %counting-transport) conn octets)
  (declare (ignore conn))
  (incf (%received tr) (length octets)))

(defmethod srv::transport-free :after ((tr %counting-transport) conn)
  (declare (ignore conn))
  (incf (%freed tr)))

(defun %call-with-transports (class function)
  "Call FUNCTION with a function that returns the transports made so far, while a server
started inside FUNCTION gives each connection a new instance of CLASS."
  (let* ((made '())
         (lock (bt:make-lock "transports"))
         (srv::*%transport-maker*
           (lambda (conn)
             (declare (ignore conn))
             (let ((tr (make-instance class)))
               (bt:with-lock-held (lock) (push tr made))
               tr))))
    (funcall function (lambda () (bt:with-lock-held (lock) (copy-list made))))))

(defun %wire-exchange (port pieces &key between pause)
  "Write PIECES on one new connection, and read until the server closes it. Before each
piece after the first, read until BETWEEN has arrived, when it is given, as a client waiting
for 100 Continue does, and then sleep PAUSE seconds, when it is given, so that the server
reads the pieces separately. Returns (values OCTETS-SENT OCTETS-RECEIVED TEXT-RECEIVED)."
  (let ((s (make-instance 'sock:inet-socket :type :stream :protocol :tcp))
        (sent 0)
        (got (make-string-output-stream)))
    (unwind-protect
         (ports:with-deadline (+io-timeout+ (%what (first pieces) port))
           (sock:socket-connect s #(127 0 0 1) port)
           (let ((stream (sock:socket-make-stream s :input t :output t
                                                    :element-type '(unsigned-byte 8))))
             (loop for (piece . more) on pieces
                   do (let ((octets (sb-ext:string-to-octets piece :external-format :latin-1)))
                        (incf sent (length octets))
                        (write-sequence octets stream)
                        (force-output stream))
                      (when (and more between)
                        (write-string (read-until stream between) got))
                      (when (and more pause)
                        (sleep pause)))
             (write-string (read-all stream) got)))
      (ignore-errors (sock:socket-close s)))
    (let ((text (get-output-stream-string got)))
      (values sent (length text) text))))

(test every-octet-the-server-sends-or-receives-goes-through-the-transport
  "#125: one connection for each kind of response the server writes: a body, the head alone
for HEAD, a streamed body, a file, an interim 100 Continue followed by the response, the 400
for a request that is not HTTP, a streamed body to an HTTP/1.0 client (no chunk framing), the
head alone of one (:CLOSE-DELIMITED), and a 101 whose connection is then written through
UPGRADED-WRITE. The octets each client received equal those its
connection's transport wrote, the octets each client sent equal those the transport received,
and each transport is freed once, when its connection ends."
  (%with-static-dir (dir file "a file body, served through the file pump")
    (is (uiop:file-exists-p file) "the file the pump serves exists")
    (%call-with-transports
     '%counting-transport
     (lambda (made)
       (let ((app (lambda (env)
                    (let ((path (getf env :path-info)))
                      (cond ((string= path "/stream")
                             (funcall (stream-app "alpha" "beta") env))
                            ((string= path "/echo") (funcall (echo-body-app) env))
                            ((string= path "/hello.txt") (funcall (static-app dir) env))
                            ((string= path "/up")
                             (list 101 (list :upgrade "x-test")
                                   (srv:make-upgrade
                                    (lambda (u)
                                      (srv:upgraded-write
                                       u (sb-ext:string-to-octets "taken over"
                                                                  :external-format :latin-1)
                                       :on-written (lambda () (srv:upgraded-close u)))))))
                            (t (list 200 +ok+ (list "plain"))))))))
         (with-server (port app)
           (let ((exchanges
                   (list (list (list (req "GET / HTTP/1.1" "Host: h" "Connection: close")))
                         (list (list (req "HEAD / HTTP/1.1" "Host: h" "Connection: close")))
                         (list (list (req "GET /stream HTTP/1.1" "Host: h" "Connection: close")))
                         (list (list (req "GET /hello.txt HTTP/1.1" "Host: h"
                                          "Connection: close")))
                         (list (list (req "POST /echo HTTP/1.1" "Host: h" "Content-Length: 5"
                                          "Expect: 100-continue" "Connection: close")
                                     "abcde")
                               :between +crlfcrlf+)
                         (list (list (req "NOT A REQUEST LINE")))
                         (list (list (req "GET /stream HTTP/1.0" "Host: h")))
                         (list (list (req "HEAD /stream HTTP/1.0" "Host: h")))
                         (list (list (req "GET /up HTTP/1.1" "Host: h" "Connection: Upgrade"
                                          "Upgrade: x-test")))))
                 (client-sent 0)
                 (client-got 0)
                 (texts '()))
             (dolist (exchange exchanges)
               (multiple-value-bind (sent got text) (apply #'%wire-exchange port exchange)
                 (incf client-sent sent)
                 (incf client-got got)
                 (push text texts)))
             (setf texts (nreverse texts))
             (is (search "plain" (first texts)) "the body: ~S" (first texts))
             (is (search "chunked" (third texts) :test #'char-equal) "the stream: ~S" (third texts))
             (is (search "served through the file pump" (fourth texts))
                 "the file: ~S" (fourth texts))
             (is (and (search "100 Continue" (fifth texts)) (search "abcde" (fifth texts)))
                 "the interim and the echo: ~S" (fifth texts))
             (is (search " 400 " (sixth texts)) "the refusal: ~S" (sixth texts))
             (is (and (search "alphabeta" (seventh texts))
                      (not (search "chunked" (seventh texts) :test #'char-equal)))
                 "the HTTP/1.0 stream, unframed: ~S" (seventh texts))
             (is (and (search " 200 " (eighth texts)) (not (search "alpha" (eighth texts))))
                 "the HTTP/1.0 HEAD of a stream, the head alone: ~S" (eighth texts))
             (is (and (search " 101 " (ninth texts)) (search "taken over" (ninth texts)))
                 "the 101 and what was written after it: ~S" (ninth texts))
             (is (%wait-until (lambda ()
                                (let ((all (funcall made)))
                                  (and (= 9 (length all))
                                       (every (lambda (tr) (plusp (%freed tr))) all)))))
                 "nine connections, each with its own transport, all ended")
             (let ((all (funcall made)))
               (is (= client-got (reduce #'+ all :key #'%sent))
                   "the client received ~D octets and the transports wrote ~D"
                   client-got (reduce #'+ all :key #'%sent))
               (is (= client-sent (reduce #'+ all :key #'%received))
                   "the client sent ~D octets and the transports received ~D"
                   client-sent (reduce #'+ all :key #'%received))
               (is (every (lambda (tr) (= 1 (%freed tr))) all)
                   "each transport is freed once: ~S" (mapcar #'%freed all))))))))))

(defclass %rewriting-transport (srv::plaintext-transport)
  ((held :initform "" :accessor %held
         :documentation "The request head received so far, until it is complete.")
   (passing :initform nil :accessor %passing
            :documentation "True once the head has been rewritten; later octets pass through."))
  (:documentation "The plaintext transport, except that it serves /after! where /before
arrived. A stand-in for decryption: what is served must be what the transport returned. It
holds the request head until the blank line that ends it has arrived, returning NIL until
then, because TCP may deliver /before split across two reads."))

(defmethod srv::transport-receive ((tr %rewriting-transport) conn octets)
  (declare (ignore conn))
  (if (%passing tr)
      octets
      (let ((text (concatenate 'string (%held tr)
                               (sb-ext:octets-to-string octets :external-format :latin-1))))
        (if (not (search +crlfcrlf+ text))
            (progn (setf (%held tr) text) nil)
            (let ((at (search "/before" text)))
              (setf (%held tr) "" (%passing tr) t)
              (sb-ext:string-to-octets
               (if at
                   (concatenate 'string (subseq text 0 at) "/after!"
                                (subseq text (+ at (length "/before"))))
                   text)
               :external-format :latin-1))))))

(test the-server-serves-what-the-transport-received-not-what-arrived
  "#125: a TLS transport decrypts in TRANSPORT-RECEIVE, so the HTTP code must parse what that
returns. Here the transport turns /before into /after!, and the app answers with the path it
was given. The second request arrives in two writes, split inside /before, so the transport
has to hold the first part. The control is the same request with no transport, which is
answered /before."
  (%call-with-transports
   '%rewriting-transport
   (lambda (made)
     (declare (ignore made))
     (with-server (port (echo-path-app))
       (is (string= "/after!" (body-of (get* port "GET /before HTTP/1.1" "Host: h"))))
       (let* ((request (req "GET /before HTTP/1.1" "Host: h" "Connection: close"))
              (split (length "GET /bef"))
              (text (nth-value 2 (%wire-exchange
                                  port (list (subseq request 0 split) (subseq request split))
                                  :pause 0.2))))
         (is (search "/after!" text) "the request split inside /before: ~S" text)))))
  (with-server (port (echo-path-app))
    (is (string= "/before" (body-of (get* port "GET /before HTTP/1.1" "Host: h")))
        "control: without the transport the path arrives as sent")))

;;; --- the request guard on :port 0 (#1037) ------------------------------------------------

(in-suite server-uv)

(test hyperion-start-on-port-0-guards-with-the-port-it-bound
  "HYPERION/SERVER:START guards by default since #1037. With :PORT 0 the origins depend on the
port the operating system chooses, so the guard is built once the server is listening: its own
Host passes, another Host is refused, and so is a cross-site POST. Control: with :REQUEST-GUARD
:NONE the other Host is answered."
  (flet ((status (port method host &rest more)
           (status-of (apply #'get* port (format nil "~A / HTTP/1.1" method)
                             (format nil "Host: ~A" host) "Content-Length: 0" more))))
    (let ((old (uiop:getenv "HYPERION_ORIGINS")))
      (unwind-protect
           (progn
             (setf (uiop:getenv "HYPERION_ORIGINS") "")
             (let* ((h (hsrv:start (const-app 200 +ok+ '("x")) :server :uv :port 0 :log nil))
                    (port (srv:server-port h)))
              (unwind-protect
               (let ((own (format nil "127.0.0.1:~D" port)))
                 (is (= 200 (status port "GET" own)) "the bound port is the server's own")
                 (is (= 200 (status port "GET" (format nil "localhost:~D" port))))
                 (is (= 403 (status port "GET" (format nil "attacker.example:~D" port))))
                 (is (= 403 (status port "POST" own "Sec-Fetch-Site: cross-site")))
                 (is (= 200 (status port "POST" own "Sec-Fetch-Site: same-origin"))))
               (hsrv:stop h)))
             (with-hyperion-server (port (const-app 200 +ok+ '("x")) :log nil :request-guard :none)
               (is (= 200 (status port "GET" (format nil "attacker.example:~D" port)))
                   "control: without the guard another Host is answered")))
        (setf (uiop:getenv "HYPERION_ORIGINS") (or old ""))))))
