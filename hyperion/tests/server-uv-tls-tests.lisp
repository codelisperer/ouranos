;;;; server-uv-tls-tests.lisp --- HTTPS in hyperion/server-uv, over real sockets (#125).
;;;;
;;;; Every success here has a refusal beside it that differs in one thing, because a test that
;;;; checks only that a request worked cannot tell TLS from plaintext on the same port. The
;;;; certificates are made in each run by aion/tls, in a directory that has never existed
;;;; before, so nothing in the tree expires and no private key is committed. The client is
;;;; aion/tls's blocking stream over an sb-bsd-sockets connection, and one test uses curl,
;;;; which is not mbedTLS, so a disagreement between our server and another client can show.

(cl:defpackage #:hyperion/server-uv/tls/tests
  (:use #:cl #:fiveam)
  (:local-nicknames (#:srv #:hyperion/server-uv)
                    (#:https #:hyperion/server-uv/tls)
                    (#:tls #:aion/tls)
                    (#:secret #:aion/secret)
                    (#:sock #:sb-bsd-sockets)
                    (#:ports #:hyperion/test-ports))
  (:export #:run-tests))

(cl:in-package #:hyperion/server-uv/tls/tests)

(def-suite server-uv-tls :description "HTTPS in hyperion/server-uv (#125).")
(in-suite server-uv-tls)

(defun run-tests ()
  "Run the suite; return T on success (for asdf:test-system)."
  (run! 'server-uv-tls))

(defparameter +io-timeout+ 10)

;;; --- certificates ----------------------------------------------------------------------

(defstruct (pki (:constructor %make-pki) (:copier nil))
  "A CA, a server certificate for localhost and 127.0.0.1 that it signed, a second CA that
signed nothing, and where they were written."
  dir ca-pem other-ca-pem cert-path key-path cert-pem key-pem)

(defun %write-octets (path octets)
  (with-open-file (out path :direction :output :element-type '(unsigned-byte 8)
                            :if-exists :supersede)
    (write-sequence octets out))
  path)

(defun make-pki (&key (not-after (+ (get-universal-time) (* 30 86400)))
                      (not-before (- (get-universal-time) 3600)))
  "A fresh PKI in a directory of its own."
  (let* ((dir (aion/fs:make-temporary-directory "uv-tls"))
         (ca-key (tls:generate-private-key))
         (other-key (tls:generate-private-key))
         (server-key (tls:generate-private-key)))
    (unwind-protect
         (let* ((ca-pem (tls:issue-certificate :subject "CN=Test CA" :subject-key ca-key :ca t))
                (other-pem (tls:issue-certificate :subject "CN=Other CA" :subject-key other-key :ca t))
                (cert-pem (tls:issue-certificate :subject "CN=localhost" :subject-key server-key
                                                 :issuer "CN=Test CA" :issuer-key ca-key
                                                 :dns-name "localhost" :ipv4 #(127 0 0 1)
                                                 :not-before not-before :not-after not-after))
                (key-pem (tls:private-key-pem server-key)))
           (%make-pki :dir dir :ca-pem ca-pem :other-ca-pem other-pem
                     :cert-pem cert-pem :key-pem key-pem
                     :cert-path (%write-octets (merge-pathnames "server.pem" dir) cert-pem)
                     :key-path (%write-octets (merge-pathnames "server.key" dir) key-pem)))
      (tls:free-private-key ca-key)
      (tls:free-private-key other-key)
      (tls:free-private-key server-key))))

(defun %sha256 (octets)
  (ironclad:byte-array-to-hex-string
   (ironclad:digest-sequence :sha256 (coerce octets '(simple-array (unsigned-byte 8) (*))))))

(defun %leaf-der (pem)
  (let ((chain (tls:make-certificate-chain pem)))
    (unwind-protect (tls:certificate-chain-der chain)
      (tls:free-certificate-chain chain))))

;;; --- the server and the client ----------------------------------------------------------

(defun %app (env)
  (declare (ignore env))
  (list 200 '(:content-type "text/plain") (list "hello over tls")))

(defmacro with-https-server ((server port set &key (app '#'%app)) &body body)
  "Start APP, %APP by default, with :TLS SET on an ephemeral port, and always stop it. STOP
frees SET."
  `(let* ((,server (srv:start ,app :port 0 :tls ,set))
          (,port (srv:server-port ,server)))
     (unwind-protect (progn ,@body)
       (srv:stop ,server))))

(defun %connect (port)
  (let ((s (make-instance 'sock:inet-socket :type :stream :protocol :tcp)))
    (sock:socket-connect s #(127 0 0 1) port)
    (values s (sock:socket-make-stream s :input t :output t :element-type '(unsigned-byte 8)))))

(defun %read-all (stream)
  (let ((out (make-array 0 :element-type '(unsigned-byte 8) :adjustable t :fill-pointer 0)))
    (loop for b = (read-byte stream nil nil) while b do (vector-push-extend b out))
    (sb-ext:octets-to-string (coerce out '(simple-array (unsigned-byte 8) (*)))
                             :external-format :latin-1)))

(defparameter +request+
  (format nil "GET / HTTP/1.1~C~CHost: localhost~C~CConnection: close~C~C~C~C"
          #\Return #\Newline #\Return #\Newline #\Return #\Newline #\Return #\Newline))

(defun %accept-any-chain (chain hostname)
  (declare (ignore chain hostname))
  t)

(defun https-get (port trusted-pem &key (hostname "localhost") alpn own-cert-pem own-key accept-any)
  "GET / over TLS, trusting the CA certificates in TRUSTED-PEM, and presenting OWN-CERT-PEM with
the private key OWN-KEY when they are given and the server asks. ACCEPT-ANY true makes the client
accept whatever certificate the server presents, so a test can see which one that was, and makes
an IP address as HOSTNAME send no name at all. Returns (values RESPONSE-TEXT
PEER-CERTIFICATE-DER ALPN-PROTOCOL). Signals the handshake's TLS-ERROR."
  (let ((trusted (tls:make-certificate-chain trusted-pem))
        (own (and own-cert-pem (tls:make-certificate-chain own-cert-pem))))
    (unwind-protect
         (let ((config (if accept-any
                           (tls:make-verifying-client-config #'%accept-any-chain)
                           (tls:make-client-config trusted :alpn alpn :own-chain own :own-key own-key))))
           (unwind-protect
                (multiple-value-bind (socket stream) (%connect port)
                  (unwind-protect
                       (ports:with-deadline (+io-timeout+ "an HTTPS GET")
                         ;; Closed on every exit: a refusal can signal after the handshake, on
                         ;; the first read, and an unclosed stream leaves its engine registered.
                         (let ((tls-stream (tls:make-tls-stream stream config :hostname hostname)))
                           (unwind-protect
                                (let ((engine (tls:tls-stream-engine tls-stream)))
                                  (write-sequence (sb-ext:string-to-octets +request+ :external-format :latin-1)
                                                  tls-stream)
                                  (force-output tls-stream)
                                  (let ((peer (tls:engine-peer-certificate-der engine))
                                        (protocol (tls:engine-alpn-protocol engine))
                                        (text (%read-all tls-stream)))
                                    (values text peer protocol)))
                             (ignore-errors (close tls-stream)))))
                    (ignore-errors (sock:socket-close socket))))
             (tls:free-config config)))
      (when own (tls:free-certificate-chain own))
      (tls:free-certificate-chain trusted))))

(defun %raw-exchange (port octets)
  "Send OCTETS on a new plain TCP connection and return everything the server sends back until
it closes, as octets."
  (multiple-value-bind (socket stream) (%connect port)
    (unwind-protect
         (ports:with-deadline (+io-timeout+ "a raw exchange")
           (write-sequence octets stream)
           (force-output stream)
           (let ((out (make-array 0 :element-type '(unsigned-byte 8) :adjustable t :fill-pointer 0)))
             (handler-case (loop for b = (read-byte stream nil nil) while b do (vector-push-extend b out))
               (stream-error () nil))
             (coerce out '(simple-array (unsigned-byte 8) (*)))))
      (ignore-errors (sock:socket-close socket)))))

(defun %wait-until (predicate &key (seconds +io-timeout+))
  (loop with deadline = (+ (get-internal-real-time) (* seconds internal-time-units-per-second))
        for result = (funcall predicate)
        until (or result (> (get-internal-real-time) deadline))
        do (sleep 0.01)
        finally (return result)))

(defun %report-value (server key)
  (getf (https:server-tls-report server) key))

;;; --- the tests -------------------------------------------------------------------------

(test a-client-that-trusts-the-ca-gets-the-page-over-tls
  (let* ((pki (make-pki))
         (set (https:make-certificate-set :certificate (pki-cert-path pki) :key (pki-key-path pki))))
    (with-https-server (server port set)
      (multiple-value-bind (text peer protocol)
          (https-get port (pki-ca-pem pki) :alpn '("h2" "http/1.1"))
        (is (search "200" text) "the status: ~S" text)
        (is (search "hello over tls" text) "the body: ~S" text)
        (is (equal "http/1.1" protocol) "ALPN chose http/1.1 from h2 and http/1.1: ~S" protocol)
        (is (equalp (%leaf-der (pki-cert-pem pki)) peer) "the client received our certificate"))
      (is (%wait-until (lambda () (= 1 (%report-value server :handshakes))))
          "one handshake completed: ~S" (https:server-tls-report server)))))

(test a-client-that-trusts-another-ca-is-refused-at-verification
  (let* ((pki (make-pki))
         (set (https:make-certificate-set :certificate (pki-cert-path pki) :key (pki-key-path pki))))
    (with-https-server (server port set)
      (let ((e (handler-case (progn (https-get port (pki-other-ca-pem pki)) nil)
                 (tls:tls-error (e) e)
                 (ports:no-response (e) e))))
        (is (typep e 'tls:tls-verify-error)
            "a certificate-verification failure, not a timeout or another error: ~A" e))
      (is (search "200" (https-get port (pki-ca-pem pki)))
          "control: the same server answers a client that trusts its CA"))))

(test a-client-asking-for-another-name-is-refused
  (let* ((pki (make-pki))
         (set (https:make-certificate-set :certificate (pki-cert-path pki) :key (pki-key-path pki))))
    (with-https-server (server port set)
      (is (typep (handler-case (progn (https-get port (pki-ca-pem pki) :hostname "elsewhere.test") nil)
                   (tls:tls-error (e) e))
                 'tls:tls-verify-error)
          "the certificate names localhost, not elsewhere.test"))))

(test plaintext-http-to-the-tls-port-gets-no-http-response
  "The control without which TLS cannot be told apart from plaintext on the same port: an HTTP
request in the clear gets no HTTP response, and the handshake failure is counted."
  (let* ((pki (make-pki))
         (set (https:make-certificate-set :certificate (pki-cert-path pki) :key (pki-key-path pki))))
    (with-https-server (server port set)
      (let* ((reply (%raw-exchange port (sb-ext:string-to-octets +request+ :external-format :latin-1)))
             (text (sb-ext:octets-to-string reply :external-format :latin-1)))
        (is (null (search "HTTP/1.1" text)) "no HTTP response: ~S" text)
        ;; IS-TRUE, not IS: IS evaluates each argument of the form to report it, and (AREF
        ;; REPLY 0) on an empty reply is an error rather than a false.
        (is-true (or (zerop (length reply)) (= #x15 (aref reply 0)))
                 "nothing, or a TLS alert record: ~S" reply))
      (is (%wait-until (lambda () (= 1 (%report-value server :handshake-failures))))
          "the failure is counted: ~S" (https:server-tls-report server)))
    (let ((plain (srv:start #'%app :port 0)))
      (unwind-protect
           (is (search "HTTP/1.1 200"
                       (sb-ext:octets-to-string
                        (%raw-exchange (srv:server-port plain)
                                       (sb-ext:string-to-octets +request+ :external-format :latin-1))
                        :external-format :latin-1))
               "control: the same request to a server without TLS is answered")
        (srv:stop plain)))))

(defun %tls-1.1-client-hello ()
  "A ClientHello offering TLS 1.1 and nothing later, written out by hand as in aion/tls's tests,
because no client we have can offer TLS 1.1."
  (let* ((body (concatenate '(vector (unsigned-byte 8))
                            #(#x03 #x02)
                            (make-array 32 :element-type '(unsigned-byte 8) :initial-element 7)
                            #(#x00)
                            #(#x00 #x02 #xC0 #x09)
                            #(#x01 #x00)))
         (n (length body))
         (handshake (concatenate '(vector (unsigned-byte 8))
                                 (vector 1 0 (ash n -8) (logand n #xff)) body))
         (m (length handshake)))
    (concatenate '(vector (unsigned-byte 8))
                 (vector #x16 #x03 #x01 (ash m -8) (logand m #xff)) handshake)))

(test a-client-offering-only-tls-1.1-is-refused-with-an-alert
  (let* ((pki (make-pki))
         (set (https:make-certificate-set :certificate (pki-cert-path pki) :key (pki-key-path pki))))
    (with-https-server (server port set)
      (let ((reply (%raw-exchange port (%tls-1.1-client-hello))))
        (is-true (and (plusp (length reply)) (= #x15 (aref reply 0)))
                 "the server answers with an alert record: ~S" reply))
      (is (%wait-until (lambda () (= 1 (%report-value server :handshake-failures))))
          "and counts the failure"))))

(test a-client-offering-only-h2-is-refused
  "ALPN accepts http/1.1 only, so a client that offers h2 and nothing else is refused. The
control is the first test, where a client offering h2 and http/1.1 gets http/1.1."
  (let* ((pki (make-pki))
         (set (https:make-certificate-set :certificate (pki-cert-path pki) :key (pki-key-path pki))))
    (with-https-server (server port set)
      (is (typep (handler-case (progn (https-get port (pki-ca-pem pki) :alpn '("h2")) nil)
                   (tls:tls-error (e) e))
                 'tls:tls-error)))))

(test the-report-says-which-certificate-the-server-loaded
  "Provenance (#125's acceptance): the fingerprint of the certificate the client received equals
the one SERVER-TLS-REPORT gives and the SHA-256 of the leaf in the file the test wrote, and the
report names that file."
  (let* ((pki (make-pki))
         (set (https:make-certificate-set :certificate (pki-cert-path pki) :key (pki-key-path pki))))
    (with-https-server (server port set)
      (multiple-value-bind (text peer) (https-get port (pki-ca-pem pki))
        (declare (ignore text))
        (let ((report (https:server-tls-report server)))
          (is (equal (%sha256 peer) (getf report :leaf-sha256)) "received = reported: ~S" report)
          (is (equal (%sha256 (%leaf-der (pki-cert-pem pki))) (getf report :leaf-sha256))
              "reported = the leaf the test wrote")
          (is (equal (%sha256 (pki-cert-pem pki)) (getf report :certificate-sha256))
              "the octets read are the file's")
          (is (equal (uiop:native-namestring (truename (pki-cert-path pki)))
                     (getf report :certificate-source))
              "the source is the file: ~S" (getf report :certificate-source))
          (is (equal (uiop:native-namestring (truename (pki-key-path pki)))
                     (getf report :key-source))))))))

(test a-key-given-as-a-secret-serves-and-is-never-printed
  (let* ((pki (make-pki))
         (key-text (sb-ext:octets-to-string (pki-key-pem pki) :external-format :utf-8))
         (set (https:make-certificate-set :certificate (pki-cert-pem pki)
                                          :key (secret:make-secret key-text))))
    (with-https-server (server port set)
      (is (search "200" (https-get port (pki-ca-pem pki))))
      (let ((report (https:server-tls-report server)))
        (is (equal "secret" (getf report :key-source)))
        (is (equal "octets" (getf report :certificate-source)))
        (is (null (search "PRIVATE KEY" (format nil "~S ~S" set report)))
            "neither the set's printed form nor the report holds the key")))))

(test a-mismatched-or-expired-certificate-set-is-refused-with-its-reason
  (let* ((pki (make-pki))
         (other (make-pki))
         (old (make-pki :not-before (- (get-universal-time) (* 3 86400))
                        :not-after (- (get-universal-time) 86400))))
    (let ((e (handler-case (progn (https:make-certificate-set :certificate (pki-cert-path pki)
                                                              :key (pki-key-path other))
                                  nil)
               (https:certificate-set-error (e) e))))
      (is (and e (search "not the key" (https:certificate-set-error-reason e)))
          "a key from another certificate: ~A" e))
    (let ((e (handler-case (progn (https:make-certificate-set :certificate (pki-cert-path old)
                                                              :key (pki-key-path old))
                                  nil)
               (https:certificate-set-error (e) e))))
      (is (and e (search "expired" (https:certificate-set-error-reason e)))
          "an expired leaf: ~A" e))
    (let ((set (https:make-certificate-set :certificate (pki-cert-path pki) :key (pki-key-path pki))))
      (is (typep set 'https:certificate-set) "control: the matching, current pair is accepted")
      (https:free-certificate-set set))))

(test a-client-that-sends-nothing-is-closed-at-the-handshake-timeout
  "The hub's ruling on #125: a client that connects and sends nothing cannot hold a connection
open. With the handshake timeout at 300 ms, the server closes such a connection in well under
the 5 s keep-alive timeout, and counts it. The control is the same silent client on a server
without TLS, whose connection is still open after a second. The keep-alive timeout is left at
its default, because it is read on the loop thread, where a binding here is not seen."
  (let* ((pki (make-pki))
         (set (https:make-certificate-set :certificate (pki-cert-path pki) :key (pki-key-path pki)))
         (https:*handshake-timeout-ms* 300))
    (is (= 5000 srv:*keep-alive-timeout-ms*) "the keep-alive timeout this test is measured against")
    (with-https-server (server port set)
      (multiple-value-bind (socket stream) (%connect port)
        (unwind-protect
             (let ((start (get-internal-real-time)))
               (is (null (ports:with-deadline (5 "a silent TLS client")
                           (handler-case (read-byte stream nil nil) (stream-error () nil))))
                   "the server closed the connection")
               (is (< (/ (- (get-internal-real-time) start) internal-time-units-per-second) 4)
                   "within the handshake timeout, not the keep-alive timeout"))
          (ignore-errors (sock:socket-close socket))))
      (is (%wait-until (lambda () (= 1 (%report-value server :handshake-timeouts))))
          "the timeout is counted: ~S" (https:server-tls-report server))
      (is (%wait-until (lambda () (zerop (%report-value server :live-connections))))
          "and its engine freed"))
    (let ((plain (srv:start #'%app :port 0)))
      (unwind-protect
           (multiple-value-bind (socket stream) (%connect (srv:server-port plain))
             (unwind-protect
                  (is (typep (handler-case (ports:with-deadline (1 "a silent plain client")
                                             (read-byte stream nil nil))
                               (ports:no-response (e) e))
                             'ports:no-response)
                      "control: without TLS the silent connection is still open after a second")
               (ignore-errors (sock:socket-close socket))))
        (srv:stop plain)))))

(test every-engine-is-freed-when-its-connection-ends
  (let* ((pki (make-pki))
         (set (https:make-certificate-set :certificate (pki-cert-path pki) :key (pki-key-path pki))))
    (with-https-server (server port set)
      (dotimes (i 5) (https-get port (pki-ca-pem pki)))
      (ignore-errors (https-get port (pki-other-ca-pem pki)))
      (is (%wait-until (lambda () (zerop (%report-value server :live-connections))))
          "no engine is left after six connections end: ~S" (https:server-tls-report server))
      (is (= 5 (%report-value server :handshakes)))
      (is (= 1 (%report-value server :handshake-failures))))))

(test a-failed-handshake-is-logged-without-certificate-or-key-material
  (let* ((pki (make-pki))
         (set (https:make-certificate-set :certificate (pki-cert-path pki) :key (pki-key-path pki)))
         (out (make-string-output-stream)))
    (unwind-protect
         (progn
           (aion/log:setup :env :prod :level :info :stream out)
           (with-https-server (server port set)
             (%raw-exchange port (%tls-1.1-client-hello))
             (%wait-until (lambda () (= 1 (%report-value server :handshake-failures))))))
      (aion/log:setup :env :dev :level :warn :stream *standard-output*))
    (let ((text (get-output-stream-string out)))
      (is (search "handshake failed" text) "the failure is logged: ~A" text)
      (is (search "\"failures\":1" text) "with its count: ~A" text)
      (is (search "127.0.0.1" text) "and the remote address: ~A" text)
      (is (null (search "BEGIN" text)) "no PEM: ~A" text)
      (is (null (search (subseq (%sha256 (%leaf-der (pki-cert-pem pki))) 0 16) text))
          "and nothing from the certificate"))))

;;; --- a client that is not mbedTLS ------------------------------------------------------

(defun %curl ()
  (let ((exe (if (uiop:os-windows-p) "curl.exe" "curl")))
    (and (ignore-errors (zerop (nth-value 2 (uiop:run-program (list exe "--version")
                                                               :ignore-error-status t))))
         exe)))

(test curl-completes-a-request-with-the-test-ca
  "Every other check here has mbedTLS on both ends, and a producer checking its own output
cannot find a disagreement with a different consumer. curl, given the test CA with --cacert,
gets the page; given the other CA, it is refused."
  (let ((curl (%curl)))
    (if (null curl)
        (skip "curl is not on this machine, so no client but mbedTLS was tried")
        (let* ((pki (make-pki))
               (set (https:make-certificate-set :certificate (pki-cert-path pki) :key (pki-key-path pki)))
               (ca (%write-octets (merge-pathnames "ca.pem" (pki-dir pki)) (pki-ca-pem pki)))
               (other (%write-octets (merge-pathnames "other.pem" (pki-dir pki)) (pki-other-ca-pem pki))))
          (with-https-server (server port set)
            (flet ((curl (cafile)
                     (multiple-value-bind (out err code)
                         ;; Windows' curl uses Schannel, which by default also asks whether
                         ;; the certificate was revoked, and a test CA publishes no revocation
                         ;; list, so the answer is "unknown" and curl refuses (exit 60, measured
                         ;; here). --ssl-no-revoke skips only that question; the chain is still
                         ;; verified against --cacert.
                         (uiop:run-program (append (list curl "-sS" "--max-time" "10" "--noproxy" "*"
                                                         "--cacert" (uiop:native-namestring cafile))
                                                   (when (uiop:os-windows-p) (list "--ssl-no-revoke"))
                                                   (list (format nil "https://localhost:~D/" port)))
                                           :output :string :error-output :string
                                           :ignore-error-status t)
                       (values out err code))))
              (multiple-value-bind (out err code) (curl ca)
                (is (and (eql 0 code) (search "hello over tls" out))
                    "curl with the test CA: exit ~A, ~S, ~S" code out err))
              (multiple-value-bind (out err code) (curl other)
                (is (not (eql 0 code))
                    "control: curl with the other CA is refused: exit ~A, ~S, ~S" code out err))))))))

;;; --- client certificates (mutual TLS, #1452) --------------------------------------------

(defstruct (client-pki (:constructor %make-client-pki) (:copier nil))
  "A CA that issues client certificates, written to CA-PATH, with its key; a client certificate
it issued, with serial #(7 7 7), for the subject \"CN=device one,O=uv tls tests\"; a second one
it issued, for \"CN=device two\"; and a client certificate from a CA the server does not trust."
  ca-key ca-pem ca-path one-key one-pem two-key two-pem stranger-key stranger-pem)

(defun make-client-pki (dir)
  (let* ((ca-key (tls:generate-private-key))
         (ca-pem (tls:issue-certificate :subject "CN=Client CA" :subject-key ca-key :ca t))
         (stranger-ca-key (tls:generate-private-key))
         (one-key (tls:generate-private-key))
         (two-key (tls:generate-private-key))
         (stranger-key (tls:generate-private-key)))
    (unwind-protect
         (flet ((client (subject key &key (issuer "CN=Client CA") (issuer-key ca-key) serial)
                  (apply #'tls:issue-certificate :subject subject :subject-key key
                         :issuer issuer :issuer-key issuer-key
                         :extended-key-usage '(:client-auth)
                         (and serial (list :serial serial)))))
           (%make-client-pki
            :ca-key ca-key :ca-pem ca-pem
            :ca-path (%write-octets (merge-pathnames "client-ca.pem" dir) ca-pem)
            :one-key one-key :one-pem (client "CN=device one,O=uv tls tests" one-key :serial #(7 7 7))
            :two-key two-key :two-pem (client "CN=device two" two-key)
            :stranger-key stranger-key
            :stranger-pem (client "CN=device one,O=uv tls tests" stranger-key
                                  :issuer "CN=Client CA" :issuer-key stranger-ca-key)))
      (tls:free-private-key stranger-ca-key))))

(defun free-client-pki (c)
  (dolist (k (list (client-pki-ca-key c) (client-pki-one-key c) (client-pki-two-key c)
                   (client-pki-stranger-key c)))
    (tls:free-private-key k)))

(defmacro with-pkis ((pki cpki) &body body)
  `(let* ((,pki (make-pki))
          (,cpki (make-client-pki (pki-dir ,pki))))
     (unwind-protect (progn ,@body)
       (free-client-pki ,cpki))))

(defun %who-app (env)
  "Answers with what the env says about the connection: the scheme and the client's subject."
  (list 200 '(:content-type "text/plain")
        (list (format nil "scheme=~A subject=~A certificate=~A"
                      (getf env :url-scheme) (getf env :tls-client-subject)
                      (let ((der (getf env :tls-client-certificate)))
                        (if der (%sha256 der) "none"))))))

(defun %mutual-set (pki cpki &rest keys)
  (apply #'https:make-certificate-set :certificate (pki-cert-path pki) :key (pki-key-path pki)
         :client-ca (client-pki-ca-path cpki) keys))

(defun %refused-p (thunk)
  "Whether THUNK, a client request, failed with a TLS error rather than being answered. Returns
the response text as a second value when it was answered."
  (handler-case (values nil (funcall thunk))
    (tls:tls-error () t)
    (end-of-file () t)
    (stream-error () t)))

(test a-server-with-a-client-ca-admits-a-client-certificate-from-it-and-the-app-reads-the-subject
  "#125 with #1452: :CLIENT-CA makes the server require a client certificate. A client presenting
one the client CA issued is answered, and the env carries the certificate and its subject. The
control is the same client without a certificate, which is refused before the app is called."
  (with-pkis (pki cpki)
    (let ((calls 0))
      (with-https-server (server port (%mutual-set pki cpki)
                          :app (lambda (env) (incf calls) (%who-app env)))
        (let ((text (https-get port (pki-ca-pem pki) :own-cert-pem (client-pki-one-pem cpki)
                                                     :own-key (client-pki-one-key cpki))))
          (is (search "subject=CN=device one, O=uv tls tests" text) "the subject: ~S" text)
          (is (search "scheme=https" text) "the scheme: ~S" text)
          (is (search (format nil "certificate=~A" (%sha256 (%leaf-der (client-pki-one-pem cpki))))
                      text)
              "the certificate in the env is the one the client presented: ~S" text))
        (is (= 1 calls) "the app was called for the admitted client")
        (is (%refused-p (lambda () (https-get port (pki-ca-pem pki))))
            "a client with no certificate is refused")
        (is (= 1 calls) "the app was not called for the refused client")
        (is (%wait-until (lambda () (= 1 (%report-value server :handshake-failures))))
            "the refusal is counted: ~S" (https:server-tls-report server))
        (is (eq :required (%report-value server :client-certificates)))))))

(test a-client-certificate-from-another-ca-is-refused-and-one-from-the-client-ca-is-not
  "The two clients present certificates with the same subject, from different CAs."
  (with-pkis (pki cpki)
    (with-https-server (server port (%mutual-set pki cpki) :app #'%who-app)
      (is (%refused-p (lambda () (https-get port (pki-ca-pem pki)
                                            :own-cert-pem (client-pki-stranger-pem cpki)
                                            :own-key (client-pki-stranger-key cpki))))
          "a certificate from a CA the server does not trust is refused")
      (multiple-value-bind (refused text)
          (%refused-p (lambda () (https-get port (pki-ca-pem pki)
                                            :own-cert-pem (client-pki-one-pem cpki)
                                            :own-key (client-pki-one-key cpki))))
        (is (not refused) "control: the client CA's certificate is admitted")
        (is (search "device one" (or text "")) "the response: ~S" text)))))

(test without-a-client-ca-the-server-asks-for-no-certificate-and-the-env-has-none
  "A server made without :CLIENT-CA answers a client that has a certificate, does not receive
it, and the env says so. The scheme is still https."
  (with-pkis (pki cpki)
    (let ((set (https:make-certificate-set :certificate (pki-cert-path pki) :key (pki-key-path pki))))
      (with-https-server (server port set :app #'%who-app)
        (let ((text (https-get port (pki-ca-pem pki) :own-cert-pem (client-pki-one-pem cpki)
                                                     :own-key (client-pki-one-key cpki))))
          (is (search "scheme=https subject=NIL certificate=none" text) "the env: ~S" text))
        (is (eq :none (%report-value server :client-certificates)))
        (is (null (%report-value server :client-ca-sha256)))))))

(test verify-client-decides-after-the-ca-check-and-a-signalling-one-refuses-without-stopping-the-server
  "A :VERIFY-CLIENT that admits device one and refuses device two by returning NIL, then one that
signals for device two. After each refusal the next client is still served, which shows the
signalled error did not escape into the server's read callback."
  (with-pkis (pki cpki)
    (flet ((get-as (port pem key)
             (%refused-p (lambda () (https-get port (pki-ca-pem pki) :own-cert-pem pem :own-key key)))))
      (let ((seen '()))
        (with-https-server (server port (%mutual-set pki cpki
                                                     :verify-client
                                                     (lambda (chain)
                                                       (let ((subject (tls:certificate-subject (first chain))))
                                                         (push subject seen)
                                                         (search "device one" subject))))
                            :app #'%who-app)
          (is (not (get-as port (client-pki-one-pem cpki) (client-pki-one-key cpki)))
              "the function admits device one")
          (is (get-as port (client-pki-two-pem cpki) (client-pki-two-key cpki))
              "the function refuses device two by returning NIL")
          (is (not (get-as port (client-pki-one-pem cpki) (client-pki-one-key cpki)))
              "device one is still admitted after the refusal")
          (is (eq t (%report-value server :verify-client)))
          (is (= 3 (length seen)) "the function was called once per client: ~S" seen)
          (is (get-as port (client-pki-stranger-pem cpki) (client-pki-stranger-key cpki))
              "a certificate from another CA is refused")
          (is (= 3 (length seen)) "before the function was called: ~S" seen)))
      (with-https-server (server port (%mutual-set pki cpki
                                                   :verify-client
                                                   (lambda (chain)
                                                     (when (search "device two"
                                                                   (tls:certificate-subject (first chain)))
                                                       (error "device two is not allowed"))
                                                     t))
                          :app #'%who-app)
        (is (get-as port (client-pki-two-pem cpki) (client-pki-two-key cpki))
            "a function that signals refuses device two")
        (is (%wait-until (lambda () (= 1 (%report-value server :handshake-failures))))
            "the refusal is counted: ~S" (https:server-tls-report server))
        (is (not (get-as port (client-pki-one-pem cpki) (client-pki-one-key cpki)))
            "the server goes on serving: device one is admitted after it")))))

(test a-client-certificate-on-the-client-crl-is-refused-and-one-not-on-it-is-not
  "Device one's serial is #(7 7 7). The control is a CRL from the same CA listing another serial."
  (with-pkis (pki cpki)
    (flet ((get-one (crl)
             (with-https-server (server port (%mutual-set pki cpki :client-crl crl) :app #'%who-app)
               (%refused-p (lambda () (https-get port (pki-ca-pem pki)
                                                 :own-cert-pem (client-pki-one-pem cpki)
                                                 :own-key (client-pki-one-key cpki)))))))
      (is (not (get-one (aion/tls/tests::issue-crl (client-pki-ca-pem cpki) (client-pki-ca-key cpki)
                                                    (list #(9 9 9)))))
          "a CRL that lists another serial changes nothing")
      (is (get-one (aion/tls/tests::issue-crl (client-pki-ca-pem cpki) (client-pki-ca-key cpki)
                                               (list #(7 7 7))))
          "a CRL that lists device one's serial refuses it"))))

(test client-certificate-options-without-a-client-ca-are-refused-with-the-reason
  (let ((pki (make-pki)))
    (flet ((reason (&rest keys)
             (handler-case (progn (https:free-certificate-set
                                   (apply #'https:make-certificate-set :certificate (pki-cert-path pki)
                                          :key (pki-key-path pki) keys))
                                  nil)
               (https:certificate-set-error (e) (https:certificate-set-error-reason e)))))
      (is (search ":client-crl needs :client-ca" (or (reason :client-crl #(1 2 3)) "")))
      (is (search ":verify-client needs :client-ca" (or (reason :verify-client (constantly t)) "")))
      (is (null (reason)) "control: the same set without them is made"))
    (let ((cpki (make-client-pki (pki-dir pki))))
      (unwind-protect
           (is (search ":verify-client must be a function"
                       (or (handler-case (progn (https:free-certificate-set
                                                 (%mutual-set pki cpki :verify-client t))
                                                nil)
                             (https:certificate-set-error (e) (https:certificate-set-error-reason e)))
                           "")))
        (free-client-pki cpki)))))

(test the-report-names-the-client-ca-it-read
  (with-pkis (pki cpki)
    (let ((set (%mutual-set pki cpki)))
      (unwind-protect
           (let ((report (https:certificate-set-report set)))
             (is (equal (%sha256 (client-pki-ca-pem cpki)) (getf report :client-ca-sha256)))
             (is (equal (uiop:native-namestring (truename (client-pki-ca-path cpki)))
                        (getf report :client-ca-source)))
             (is (null (getf report :client-crl-sha256)))
             (is (null (getf report :verify-client))))
        (https:free-certificate-set set)))))

;;; --- after the handshake: silence, close_notify, and a bad record ----------------------

(defmacro with-tls-client ((engine raw) port trusted-pem &body body)
  "Connect to PORT and finish a TLS handshake trusting TRUSTED-PEM, then run BODY with ENGINE
bound to the client's engine and RAW to the plain TCP stream under it, so BODY can write and
read records itself. Always closes the socket and frees what it made."
  (let ((trusted (gensym "TRUSTED")) (config (gensym "CONFIG")) (socket (gensym "SOCKET"))
        (tls (gensym "TLS")))
    `(let ((,trusted (tls:make-certificate-chain ,trusted-pem)))
       (unwind-protect
            (let ((,config (tls:make-client-config ,trusted)))
              (unwind-protect
                   (multiple-value-bind (,socket ,raw) (%connect ,port)
                     (unwind-protect
                          (let* ((,tls (ports:with-deadline (+io-timeout+ "a TLS handshake")
                                         (tls:make-tls-stream ,raw ,config :hostname "localhost"
                                                                           :close-underlying nil)))
                                 (,engine (tls:tls-stream-engine ,tls)))
                            (declare (ignorable ,engine))
                            (unwind-protect (progn ,@body)
                              (ignore-errors (tls:free-engine ,engine))))
                       (ignore-errors (sock:socket-close ,socket))))
                (tls:free-config ,config)))
         (tls:free-certificate-chain ,trusted)))))

(defun %drain-raw (stream seconds what)
  "Every octet STREAM delivers until the server closes it, waiting at most SECONDS."
  (ports:with-deadline (seconds what)
    (let ((out (make-array 0 :element-type '(unsigned-byte 8) :adjustable t :fill-pointer 0)))
      (handler-case (loop for b = (read-byte stream nil nil) while b do (vector-push-extend b out))
        (stream-error () nil))
      (coerce out '(simple-array (unsigned-byte 8) (*))))))

(test a-client-that-finishes-the-handshake-and-sends-nothing-is-closed-at-the-keep-alive-timeout
  "The handshake timer stops when the handshake finishes, so the server's idle clock has to start
then. Without it, a client that never sends a request would hold its connection and its engine
with no deadline. The keep-alive timeout is left at its default of 5 s, for the reason given in
the handshake-timeout test above."
  (let* ((pki (make-pki))
         (set (https:make-certificate-set :certificate (pki-cert-path pki) :key (pki-key-path pki))))
    (is (= 5000 srv:*keep-alive-timeout-ms*) "the keep-alive timeout this test is measured against")
    (with-https-server (server port set)
      (with-tls-client (engine raw) port (pki-ca-pem pki)
        (let ((start (get-internal-real-time)))
          (is (typep (handler-case (%drain-raw raw 9 "a silent client after its handshake")
                       (ports:no-response (e) e))
                     '(simple-array (unsigned-byte 8) (*)))
              "the server closed the connection")
          (is (< (/ (- (get-internal-real-time) start) internal-time-units-per-second) 8)
              "at the keep-alive timeout")))
      (is (%wait-until (lambda () (zerop (%report-value server :live-connections))))
          "and its engine was freed: ~S" (https:server-tls-report server)))))

(test a-client-close-notify-is-answered-with-the-server-close-notify
  "A client that ends the connection cleanly gets the server's close_notify back, so it can tell
a clean end from a truncated one. The client reads it as :EOF from ENGINE-READ; a bare TCP end
reads as no data at all."
  (let* ((pki (make-pki))
         (set (https:make-certificate-set :certificate (pki-cert-path pki) :key (pki-key-path pki))))
    (with-https-server (server port set)
      (with-tls-client (engine raw) port (pki-ca-pem pki)
        (tls:engine-close-notify engine)
        (write-sequence (tls:engine-take-output engine) raw)
        (force-output raw)
        (let ((back (%drain-raw raw +io-timeout+ "the server's answer to close_notify")))
          (is (plusp (length back)) "the server sent something before it closed")
          (tls:engine-feed engine back)
          (let ((read (handler-case (tls:engine-read engine) (error (e) e))))
            (is (eq :eof read) "the client read the server's close_notify: ~S" read))))
      (is (%wait-until (lambda () (zerop (%report-value server :live-connections)))))
      (is (zerop (%report-value server :record-failures))))))

(defparameter +large-body-octets+ (* 32 1024 1024)
  "Larger than the loopback socket buffers on the hosts measured, so that a client that does not
read leaves most of a response this size queued on the server.")

(defun %large-app (env)
  (declare (ignore env))
  (list 200 '(:content-type "application/octet-stream")
        (list (make-array +large-body-octets+ :element-type '(unsigned-byte 8) :initial-element 97))))

(test a-bad-record-after-the-handshake-ends-the-connection-even-with-writes-queued
  "A client asks for a large response, does not read it, and then sends a record the server
cannot decrypt. The server ends the connection within its TLS timeout, although its shutdown
cannot complete while the response is still queued, and counts a record failure, not a
handshake failure. Only the Linux run tests the deadline: with the deadline removed this test
failed on Linux and passed on Windows, where the shutdown completed 0.27 s after the bad record
with the response still unread. The counts are tested on every host."
  (let* ((pki (make-pki))
         (set (https:make-certificate-set :certificate (pki-cert-path pki) :key (pki-key-path pki)))
         (https:*handshake-timeout-ms* 300))
    (with-https-server (server port set :app #'%large-app)
      (with-tls-client (engine raw) port (pki-ca-pem pki)
        (tls:engine-write engine (sb-ext:string-to-octets
                                  (format nil "GET / HTTP/1.1~C~CHost: localhost~C~C~C~C"
                                          #\Return #\Newline #\Return #\Newline #\Return #\Newline)
                                  :external-format :latin-1))
        (write-sequence (tls:engine-take-output engine) raw)
        (force-output raw)
        (sleep 1)
        ;; An application-data record of 32 octets that no key decrypts.
        (write-sequence (concatenate '(vector (unsigned-byte 8))
                                     #(#x17 #x03 #x03 #x00 #x20)
                                     (make-array 32 :element-type '(unsigned-byte 8) :initial-element 0))
                        raw)
        (force-output raw)
        (is (%wait-until (lambda () (= 1 (%report-value server :record-failures))) :seconds 5)
            "the bad record is counted: ~S" (https:server-tls-report server))
        (is (%wait-until (lambda () (zerop (%report-value server :live-connections))) :seconds 3)
            "the connection ended while the client still held it: ~S"
            (https:server-tls-report server))
        (is (zerop (%report-value server :handshake-failures)) "not as a handshake failure")))))

;;; --- the certificate chosen by the name the client asks for (SNI, #125) -------------------

(defstruct (sni-pki (:constructor %make-sni-pki) (:copier nil))
  "A PKI as MAKE-PKI makes, plus certificates its CA signed for a.test, b.test and *.wild.test,
each written to files of its own. FILES is an alist of (NAME CERT-PATH KEY-PATH CERT-PEM)."
  pki files)

(defun make-sni-pki ()
  (let* ((pki (make-pki))
         (ca-key (tls:generate-private-key))
         (ca-pem (tls:issue-certificate :subject "CN=SNI test CA" :subject-key ca-key :ca t)))
    ;; MAKE-PKI does not keep its CA's key, so the named certificates have a CA of their own,
    ;; and the PKI's CA-PEM becomes both CAs, so one trusted list verifies every certificate here.
    (setf (pki-ca-pem pki) (concatenate '(vector (unsigned-byte 8)) (pki-ca-pem pki) ca-pem))
    (unwind-protect
         (%make-sni-pki
          :pki pki
          :files (loop for name in '("a.test" "b.test" "*.wild.test")
                       for file in '("a" "b" "wild")
                       collect (let* ((key (tls:generate-private-key))
                                      (pem (tls:issue-certificate :subject (format nil "CN=~A" name)
                                                                  :subject-key key
                                                                  :issuer "CN=SNI test CA"
                                                                  :issuer-key ca-key
                                                                  :dns-name name)))
                                 (unwind-protect
                                      (list name
                                            (%write-octets (merge-pathnames (format nil "~A.pem" file) (pki-dir pki)) pem)
                                            (%write-octets (merge-pathnames (format nil "~A.key" file) (pki-dir pki))
                                                           (tls:private-key-pem key))
                                            pem)
                                   (tls:free-private-key key)))))
      (tls:free-private-key ca-key))))

(defun %sni-file (sni name)
  (rest (assoc name (sni-pki-files sni) :test #'string=)))

(defun %sni-set (sni &rest keys)
  "A certificate set presenting the localhost certificate by default and each of SNI's named
certificates for its name, plus KEYS."
  (let ((pki (sni-pki-pki sni)))
    (apply #'https:make-certificate-set
           :certificate (pki-cert-path pki) :key (pki-key-path pki)
           :names (loop for (name cert key) in (sni-pki-files sni)
                        collect (list name :certificate cert :key key))
           keys)))

(defun %peer-for (port sni hostname &rest keys)
  "The leaf certificate's DER the server presented to a client asking for HOSTNAME."
  (nth-value 1 (apply #'https-get port (pki-ca-pem (sni-pki-pki sni)) :hostname hostname keys)))

(test each-name-gets-its-own-certificate-and-a-wildcard-covers-one-label
  "Checked by the leaf the client received, with a client that verifies the certificate against
the name, so a wrong certificate would also fail the handshake."
  (let* ((sni (make-sni-pki)) (set (%sni-set sni)))
    (with-https-server (server port set)
      (is (equalp (%leaf-der (third (%sni-file sni "a.test"))) (%peer-for port sni "a.test")))
      (is (equalp (%leaf-der (third (%sni-file sni "b.test"))) (%peer-for port sni "b.test")))
      (is (equalp (%leaf-der (third (%sni-file sni "*.wild.test"))) (%peer-for port sni "x.wild.test"))
          "*.wild.test covers x.wild.test")
      (is (equalp (%leaf-der (third (%sni-file sni "a.test"))) (%peer-for port sni "A.Test"))
          "names are matched without regard to case")
      (is (equalp (%leaf-der (pki-cert-pem (sni-pki-pki sni))) (%peer-for port sni "localhost"))
          "control: a name no entry lists gets the default certificate")
      (is (equalp (%leaf-der (pki-cert-pem (sni-pki-pki sni)))
                  (%peer-for port sni "y.x.wild.test" :accept-any t))
          "*.wild.test does not cover two labels")
      (is (= 2 (%report-value server :unknown-names))
          "localhost and y.x.wild.test are counted as unknown: ~S" (https:server-tls-report server)))))

(test a-client-that-sends-no-name-gets-the-default-and-is-not-counted
  (let* ((sni (make-sni-pki)) (set (%sni-set sni :sni-unknown :refuse)))
    (with-https-server (server port set)
      (is (equalp (%leaf-der (pki-cert-pem (sni-pki-pki sni)))
                  (%peer-for port sni "127.0.0.1" :accept-any t))
          "an IP address is sent as no name, and gets the default even under :refuse")
      (is (zerop (%report-value server :unknown-names)))
      (is (zerop (%report-value server :handshake-failures))))))

(test under-refuse-an-unknown-name-is-refused-counted-and-not-logged
  (let* ((sni (make-sni-pki)) (set (%sni-set sni :sni-unknown :refuse))
         (out (make-string-output-stream)))
    (unwind-protect
         (progn
           (aion/log:setup :env :prod :level :info :stream out)
           (with-https-server (server port set)
             (let ((e (handler-case (progn (%peer-for port sni "c.test" :accept-any t) nil)
                        (tls:tls-error (e) e)
                        (ports:no-response (e) e))))
               (is (and (typep e 'tls:tls-error) (not (typep e 'tls:tls-verify-error)))
                   "the client is told by an alert, not left to time out or fail verification: ~A" e))
             (is (%wait-until (lambda () (= 1 (%report-value server :handshake-failures))))
                 "the refusal is counted as a failed handshake: ~S" (https:server-tls-report server))
             (is (= 1 (%report-value server :unknown-names)))
             (is (eq :refuse (%report-value server :sni-unknown)))
             (is (equalp (%leaf-der (third (%sni-file sni "b.test"))) (%peer-for port sni "b.test"))
                 "control: a listed name is still served under :refuse")))
      (aion/log:setup :env :dev :level :warn :stream *standard-output*))
    (let ((text (get-output-stream-string out)))
      (is (search "handshake failed" text) "the refusal is logged: ~A" text)
      (is (null (search "c.test" text)) "without the name the client asked for: ~A" text))))

(test the-report-says-which-certificate-each-name-loaded
  (let* ((sni (make-sni-pki)) (set (%sni-set sni)))
    (with-https-server (server port set)
      (let ((peer (%peer-for port sni "b.test"))
            (named (%report-value server :names)))
        (is (= 3 (length named)) "three entries: ~S" named)
        (let ((b (find "b.test" named :key (lambda (e) (first (getf e :names))) :test #'string=)))
          (destructuring-bind (cert-path key-path pem) (%sni-file sni "b.test")
            (is (equal (%sha256 peer) (getf b :leaf-sha256)) "received = reported: ~S" b)
            (is (equal (%sha256 pem) (getf b :certificate-sha256)) "the octets read are the file's")
            (is (equal (uiop:native-namestring (truename cert-path)) (getf b :certificate-source)))
            (is (equal (uiop:native-namestring (truename key-path)) (getf b :key-source)))))
        (is (eq :default (%report-value server :sni-unknown)))))))

(test certificate-sets-with-names-that-cannot-work-are-refused-with-the-reason
  (let* ((sni (make-sni-pki))
         (pki (sni-pki-pki sni)))
    (destructuring-bind (a-cert a-key a-pem) (%sni-file sni "a.test")
      (declare (ignore a-pem))
      (flet ((reason (&rest keys)
               (handler-case (progn (https:free-certificate-set
                                     (apply #'https:make-certificate-set
                                            :certificate (pki-cert-path pki) :key (pki-key-path pki) keys))
                                    nil)
                 (https:certificate-set-error (e) (https:certificate-set-error-reason e)))))
        (is (search "two entries" (or (reason :names `(("a.test" :certificate ,a-cert :key ,a-key)
                                                       ("A.TEST" :certificate ,a-cert :key ,a-key)))
                                      "")))
        (is (search "IP address" (or (reason :names `(("127.0.0.1" :certificate ,a-cert :key ,a-key))) "")))
        (is (search "not a host name" (or (reason :names `(("*.test" :certificate ,a-cert :key ,a-key))) ""))
            "a wildcard needs two labels after it")
        (is (search "not a host name" (or (reason :names `(("a..test" :certificate ,a-cert :key ,a-key))) "")))
        (is (search "not the key" (or (reason :names `(("a.test" :certificate ,a-cert
                                                                 :key ,(pki-key-path pki))))
                                      ""))
            "an entry's key is checked against its certificate")
        (is (search "needs both" (or (reason :names `(("a.test" :certificate ,a-cert))) "")))
        (is (search "needs :names" (or (reason :sni-unknown :refuse) "")))
        (is (search ":sni-unknown must be" (or (reason :sni-unknown :drop) "")))
        (is (search "each entry" (or (reason :names `(("a.test" "intranet" :certificate ,a-cert :key ,a-key)))
                                     ""))
            "names not gathered into one list leave an odd keyword list")
        (is (null (reason :names `((("a.test" "intranet") :certificate ,a-cert :key ,a-key))
                          :sni-unknown :refuse))
            "control: a list of names, one of them a single label, is accepted")))))

(test curl-asking-for-a-name-gets-that-names-certificate
  "A client that is not mbedTLS sends its name and verifies the answer against it: curl asking
for a.test, with the name resolved to this server, completes only if the server chose a.test's
certificate, because the default one names localhost. Under :refuse, curl asking for c.test is
refused."
  (let ((curl (%curl)))
    (if (null curl)
        (skip "curl is not on this machine, so no client but mbedTLS was tried")
        (let* ((sni (make-sni-pki))
               (pki (sni-pki-pki sni))
               (set (%sni-set sni :sni-unknown :refuse))
               (ca (%write-octets (merge-pathnames "cas.pem" (pki-dir pki)) (pki-ca-pem pki))))
          (with-https-server (server port set)
            (flet ((curl (name)
                     (uiop:run-program (append (list curl "-sS" "--max-time" "10" "--noproxy" "*"
                                                     "--cacert" (uiop:native-namestring ca)
                                                     "--resolve" (format nil "~A:~D:127.0.0.1" name port))
                                               (when (uiop:os-windows-p) (list "--ssl-no-revoke"))
                                               (list (format nil "https://~A:~D/" name port)))
                                       :output :string :error-output :string
                                       :ignore-error-status t)))
              (multiple-value-bind (out err code) (curl "a.test")
                (is (and (eql 0 code) (search "hello over tls" out))
                    "curl asking for a.test: exit ~A, ~S, ~S" code out err))
              (multiple-value-bind (out err code) (curl "c.test")
                (is (not (eql 0 code))
                    "control: curl asking for c.test is refused: exit ~A, ~S, ~S" code out err))))))))

;;; --- reloading the certificates of a running server (#125) -----------------------------

(defun %read-response (stream)
  "Read one HTTP/1.1 response from STREAM, which must carry a Content-Length, and return its
status line and its body as strings, leaving the connection open for the next request."
  (let ((head (make-array 0 :element-type '(unsigned-byte 8) :adjustable t :fill-pointer 0)))
    (loop until (and (>= (length head) 4)
                     (equalp (subseq head (- (length head) 4)) #(13 10 13 10)))
          do (let ((b (read-byte stream nil nil)))
               (unless b (error "the connection ended inside a response's head"))
               (vector-push-extend b head)))
    (let* ((text (sb-ext:octets-to-string (coerce head '(simple-array (unsigned-byte 8) (*)))
                                          :external-format :latin-1))
           (at (search "content-length:" text :test #'char-equal))
           (length (and at (parse-integer text :start (+ at 15) :junk-allowed t)))
           (body (make-array (or length 0) :element-type '(unsigned-byte 8))))
      (unless length (error "the response has no Content-Length: ~S" text))
      (read-sequence body stream)
      (values (subseq text 0 (search (coerce '(#\Return #\Newline) 'string) text))
              (sb-ext:octets-to-string body :external-format :latin-1)))))

(defparameter +keep-alive-request+
  (format nil "GET / HTTP/1.1~C~CHost: localhost~C~C~C~C"
          #\Return #\Newline #\Return #\Newline #\Return #\Newline))

(defun %request-on (tls-stream)
  "Send a keep-alive GET on TLS-STREAM and return the response's status line and body."
  (write-sequence (sb-ext:string-to-octets +keep-alive-request+ :external-format :latin-1) tls-stream)
  (force-output tls-stream)
  (ports:with-deadline (+io-timeout+ "a response on a kept-alive connection")
    (%read-response tls-stream)))

(defun %set-freed-p (set)
  "True once SET's mbedTLS state has been freed."
  (null (https::%config set)))

(defun %live-engines ()
  (sb-thread:with-mutex (aion/tls::*engines-lock*) (hash-table-count aion/tls::*engines*)))

(test a-reload-serves-new-connections-the-new-set-and-frees-the-old-one-after-its-last-connection
  "Two PKIs with different CAs, so a client that trusts only one of them can tell which
certificate it was given. A connection opened before the reload completes two more requests on
the certificate it was accepted with; a new connection is given the new certificate, and a
client trusting only the old CA is refused; the old set is freed only when the old connection
ends, and the new one at STOP, with the count of live engines back where it started."
  (let* ((engines-before (%live-engines))
         (one (make-pki)) (two (make-pki))
         (first-set (https:make-certificate-set :certificate (pki-cert-path one) :key (pki-key-path one)))
         (second-set (https:make-certificate-set :certificate (pki-cert-path two) :key (pki-key-path two))))
    (with-https-server (server port first-set)
      (let ((trusted (tls:make-certificate-chain (pki-ca-pem one))))
        (unwind-protect
             (let ((config (tls:make-client-config trusted)))
               (unwind-protect
                    (multiple-value-bind (socket stream) (%connect port)
                      (unwind-protect
                           (let ((old (ports:with-deadline (+io-timeout+ "a TLS handshake")
                                        (tls:make-tls-stream stream config :hostname "localhost"))))
                             (is (search "200" (%request-on old)) "the first request")
                             (is (eq second-set (https:reload-certificates server second-set)))
                             (multiple-value-bind (status body) (%request-on old)
                               (is (and (search "200" status) (string= "hello over tls" body))
                                   "a request on the old connection after the reload: ~S ~S" status body))
                             (is (search "200" (%request-on old)) "and another")
                             (is (equalp (%leaf-der (pki-cert-pem one))
                                         (tls:engine-peer-certificate-der (tls:tls-stream-engine old)))
                                 "the old connection still has the first certificate")
                             (multiple-value-bind (text peer) (https-get port (pki-ca-pem two))
                               (is (search "hello over tls" text))
                               (is (equalp (%leaf-der (pki-cert-pem two)) peer)
                                   "a new connection gets the second certificate"))
                             (is (typep (handler-case (progn (https-get port (pki-ca-pem one)) nil)
                                          (tls:tls-error (e) e))
                                        'tls:tls-error)
                                 "control: a new client that trusts only the first CA is refused")
                             (is (equal (%sha256 (%leaf-der (pki-cert-pem two)))
                                        (%report-value server :leaf-sha256))
                                 "the report is about the second set")
                             (is (not (%set-freed-p first-set))
                                 "the first set is kept while a connection uses it")
                             (ignore-errors (close old)))
                        (ignore-errors (sock:socket-close socket))))
                 (tls:free-config config)))
          (tls:free-certificate-chain trusted)))
      (is (%wait-until (lambda () (%set-freed-p first-set)))
          "the first set is freed once its last connection has ended")
      (is (not (%set-freed-p second-set)) "the second set is still being served"))
    (is (%set-freed-p second-set) "STOP freed the second set")
    (is (= engines-before (%live-engines))
        "live engines: ~D before, ~D after" engines-before (%live-engines))))

(test a-reload-with-no-connections-open-frees-the-old-set-at-once
  (let* ((one (make-pki)) (two (make-pki))
         (first-set (https:make-certificate-set :certificate (pki-cert-path one) :key (pki-key-path one)))
         (second-set (https:make-certificate-set :certificate (pki-cert-path two) :key (pki-key-path two))))
    (with-https-server (server port first-set)
      (is (search "hello over tls" (https-get port (pki-ca-pem one))))
      (is (%wait-until (lambda () (zerop (%report-value server :live-connections)))))
      (https:reload-certificates server second-set)
      (is (%set-freed-p first-set))
      (is (equalp (%leaf-der (pki-cert-pem two)) (nth-value 1 (https-get port (pki-ca-pem two))))))))

(test a-reload-that-is-refused-leaves-the-running-set-serving
  "A set whose key is not its certificate's key cannot be made, so it never reaches the server.
A set that was current when it was made and has expired by the reload, a set already given to a
server, a freed set and something that is not a set are each refused with the reason, and the
first certificate is still served after every refusal."
  (let* ((one (make-pki)) (two (make-pki))
         (expired (make-pki :not-before (- (get-universal-time) (* 3 86400))
                            :not-after (- (get-universal-time) 86400)))
         (first-set (https:make-certificate-set :certificate (pki-cert-path one) :key (pki-key-path one))))
    (flet ((reason-of (thunk)
             (handler-case (progn (funcall thunk) nil)
               (https:certificate-set-error (e) (https:certificate-set-error-reason e)))))
      (with-https-server (server port first-set)
        (let ((reason (reason-of (lambda ()
                                   (https:reload-certificates
                                    server (https:make-certificate-set :certificate (pki-cert-path two)
                                                                       :key (pki-key-path one)))))))
          (is (and reason (search "not the key" reason)) "a mismatched key: ~S" reason))
        (let* ((stale (https:make-certificate-set :certificate (pki-cert-path expired)
                                                  :key (pki-key-path expired)
                                                  :now (- (get-universal-time) (* 2 86400))))
               (reason (reason-of (lambda () (https:reload-certificates server stale)))))
          (is (and reason (search "expired" reason)) "an expired certificate: ~S" reason)
          (is (not (%set-freed-p stale)) "a refused set stays the caller's, unfreed")
          (https:free-certificate-set stale))
        (let ((reason (reason-of (lambda () (https:reload-certificates server first-set)))))
          (is (and reason (search "already" reason)) "the set already being served: ~S" reason))
        (let ((freed (https:make-certificate-set :certificate (pki-cert-path two) :key (pki-key-path two))))
          (https:free-certificate-set freed)
          (let ((reason (reason-of (lambda () (https:reload-certificates server freed)))))
            (is (and reason (search "freed" reason)) "a freed set: ~S" reason)))
        (is (reason-of (lambda () (https:reload-certificates server :not-a-set)))
            "something that is not a set")
        (is (equalp (%leaf-der (pki-cert-pem one)) (nth-value 1 (https-get port (pki-ca-pem one))))
            "the first certificate is still served")
        (is (not (%set-freed-p first-set)))
        (let ((current (https:make-certificate-set :certificate (pki-cert-path two) :key (pki-key-path two))))
          (https:reload-certificates server current)
          (is (equalp (%leaf-der (pki-cert-pem two)) (nth-value 1 (https-get port (pki-ca-pem two))))
              "control: a current set from the same files is accepted and served"))))))

(test a-reload-on-a-server-with-several-loops-reaches-new-connections-on-every-loop
  "Under :HANDOFF the first loop hands accepted connections to the loops in turn, so eight
connections after the reload reach both loops, and each is given the new certificate. Windows
runs one loop per server, so there the test checks one loop."
  (let* ((one (make-pki)) (two (make-pki))
         (first-set (https:make-certificate-set :certificate (pki-cert-path one) :key (pki-key-path one)))
         (second-set (https:make-certificate-set :certificate (pki-cert-path two) :key (pki-key-path two)))
         (server (srv:start #'%app :port 0 :tls first-set :loops 2 :workers 2 :scheme :handoff))
         (port (srv:server-port server))
         (loops #+win32 1 #-win32 2))
    (unwind-protect
         (progn
           (is (= loops (length (srv:server-loop-connections server))) "the server runs ~D loops" loops)
           (dotimes (i 4)
             (is (equalp (%leaf-der (pki-cert-pem one)) (nth-value 1 (https-get port (pki-ca-pem one))))))
           (https:reload-certificates server second-set)
           (let ((before (srv:server-loop-connections server)))
             (dotimes (i 8)
               (is (equalp (%leaf-der (pki-cert-pem two)) (nth-value 1 (https-get port (pki-ca-pem two))))
                   "connection ~D after the reload" i))
             (let ((after (srv:server-loop-connections server)))
               (is (every #'< before after)
                   "every loop took new connections after the reload: ~S then ~S" before after))))
      (srv:stop server))
    (is (%set-freed-p first-set))
    (is (%set-freed-p second-set))))

(test a-reload-during-a-handshake-leaves-that-connection-on-the-set-it-was-accepted-with
  "The connection is accepted, which is when its set is chosen, before the client sends its
ClientHello. The reload happens then, and the handshake that follows still presents the first
certificate, and the first set is kept until that connection ends."
  (let* ((one (make-pki)) (two (make-pki))
         (first-set (https:make-certificate-set :certificate (pki-cert-path one) :key (pki-key-path one)))
         (second-set (https:make-certificate-set :certificate (pki-cert-path two) :key (pki-key-path two))))
    (with-https-server (server port first-set)
      (let ((trusted (tls:make-certificate-chain (pki-ca-pem one))))
        (unwind-protect
             (let ((config (tls:make-client-config trusted)))
               (unwind-protect
                    (multiple-value-bind (socket stream) (%connect port)
                      (unwind-protect
                           (progn
                             (is (%wait-until (lambda () (= 1 (%report-value server :live-connections))))
                                 "the server accepted the connection before any TLS was sent")
                             (https:reload-certificates server second-set)
                             (is (zerop (%report-value server :live-connections))
                                 "the report is about the second set, which no connection uses yet")
                             (let ((tls-stream (ports:with-deadline (+io-timeout+ "a TLS handshake")
                                                 (tls:make-tls-stream stream config :hostname "localhost"))))
                               (is (equalp (%leaf-der (pki-cert-pem one))
                                           (tls:engine-peer-certificate-der (tls:tls-stream-engine tls-stream)))
                                   "the handshake after the reload presented the first certificate")
                               (is (search "200" (%request-on tls-stream)))
                               (is (not (%set-freed-p first-set)) "and the first set is kept meanwhile")
                               (ignore-errors (close tls-stream))))
                        (ignore-errors (sock:socket-close socket))))
                 (tls:free-config config)))
          (tls:free-certificate-chain trusted)))
      (is (%wait-until (lambda () (%set-freed-p first-set)))
          "the first set is freed once that connection has ended"))))

(test a-set-serves-one-server-and-a-failed-start-gives-it-back
  (let* ((one (make-pki))
         (set (https:make-certificate-set :certificate (pki-cert-path one) :key (pki-key-path one))))
    (is (typep (handler-case (progn (srv:stop (srv:start #'%app :host "999.0.0.1" :port 0 :tls set)) nil)
                 (error (e) e))
               'error)
        "control: a START that cannot bind signals")
    (with-https-server (server port set)
      (is (equalp (%leaf-der (pki-cert-pem one)) (nth-value 1 (https-get port (pki-ca-pem one))))
          "the set the failed START was given starts a server afterwards")
      (let ((second (handler-case (progn (srv:stop (srv:start #'%app :port 0 :tls set)) nil)
                      (error (e) e))))
        (is (and second (search "already" (princ-to-string second)))
            "a second server with the same set is refused: ~A" second))
      (is (equalp (%leaf-der (pki-cert-pem one)) (nth-value 1 (https-get port (pki-ca-pem one))))
          "and the first server still serves it")
      (srv:stop server)
      (let* ((two (make-pki))
             (late (https:make-certificate-set :certificate (pki-cert-path two) :key (pki-key-path two))))
        (is (typep (handler-case (progn (https:reload-certificates server late) nil) (error (e) e))
                   'error)
            "a reload after STOP is refused")
        (is (not (%set-freed-p late)) "and the set stays the caller's")
        (https:free-certificate-set late)))
    (is (%set-freed-p set))))

;;; --- found in review of #125 -----------------------------------------------------------

(test an-accept-that-counted-a-set-a-reload-then-replaced-retries-on-the-new-set
  "An accept counts the current set as in use and then checks that it is still current. Here
the accept is held between the two, the set is replaced and retired by a reload, and then the
accept goes on. It finds the set replaced, lets go of it, which frees it, and uses the new set.
The other reload tests cannot see this: each reloads before the accept or after it has finished.
Without the check, the connection would start on the replaced set."
  (let* ((engines-before (%live-engines))
         (one (make-pki)) (two (make-pki))
         (first-set (https:make-certificate-set :certificate (pki-cert-path one) :key (pki-key-path one)))
         (second-set (https:make-certificate-set :certificate (pki-cert-path two) :key (pki-key-path two)))
         (counted (sb-thread:make-semaphore :name "accept counted the first set"))
         (resume (sb-thread:make-semaphore :name "accept may go on"))
         (held nil)
         (result nil))
    (with-https-server (server port first-set)
      (setf https::*%acquire-counted-hook*
            (lambda (set)
              (when (and (eq set first-set) (not held))
                (setf held t)
                (sb-thread:signal-semaphore counted)
                (sb-thread:wait-on-semaphore resume :timeout +io-timeout+))))
      (unwind-protect
           (let ((client
                   ;; INTERRUPTS: a test thread that makes one request and ends; nothing
                   ;; interrupts it.
                   (sb-thread:make-thread
                    (lambda ()
                      (setf result (multiple-value-list
                                    (ignore-errors (https-get port (pki-ca-pem two) :accept-any t)))))
                    :name "held client")))
             (is (sb-thread:wait-on-semaphore counted :timeout +io-timeout+)
                 "the accept was held after it counted the first set")
             (https:reload-certificates server second-set)
             (is (not (%set-freed-p first-set))
                 "the reload left the first set alone, because the held accept had counted it")
             (sb-thread:signal-semaphore resume)
             (sb-thread:join-thread client :default nil :timeout (* 2 +io-timeout+))
             (is (search "hello over tls" (or (first result) "")) "the response: ~S" (first result))
             (is (equalp (%leaf-der (pki-cert-pem two)) (second result))
                 "the held accept used the second set")
             (is (%set-freed-p first-set) "the first set was freed when the accept let go of it")
             (is (= 1 (https::%counts-freed (https::%counts first-set))) "and it was freed once"))
        (setf https::*%acquire-counted-hook* nil)
        (sb-thread:signal-semaphore resume))
      (is (not (%set-freed-p second-set)) "the second set is being served"))
    (is (%set-freed-p second-set) "STOP freed the second set")
    (is (= engines-before (%live-engines))
        "live engines: ~D before, ~D after" engines-before (%live-engines))))

(defun %long-subject-parts ()
  "Five different attributes of 210 characters each. mbedTLS's certificate writer keeps one value
for each attribute type, and refuses a value over 256 characters."
  (loop for name in '("CN" "O" "OU" "L" "ST")
        for letter across "doulst"
        collect (format nil "~A=~A" name (make-string 210 :initial-element letter))))

(test a-client-certificate-with-a-subject-over-1024-characters-is-admitted-and-the-app-reads-it
  "The server reads the subject of a verified client's certificate once the handshake is done.
A subject over 1023 characters made that read signal, and the server closed the client as a
record failure. The client with a short subject from the same CA is the control."
  (with-pkis (pki cpki)
    (let* ((parts (%long-subject-parts))
           (expected (format nil "~{~A~^, ~}" parts))
           (key (tls:generate-private-key)))
      (unwind-protect
           (let ((pem (tls:issue-certificate :subject (format nil "~{~A~^,~}" parts)
                                             :subject-key key
                                             :issuer "CN=Client CA" :issuer-key (client-pki-ca-key cpki)
                                             :extended-key-usage '(:client-auth))))
             (is (< 1023 (length expected)) "the subject is ~D characters" (length expected))
             (with-https-server (server port (%mutual-set pki cpki) :app #'%who-app)
               (multiple-value-bind (refused text)
                   (%refused-p (lambda () (https-get port (pki-ca-pem pki) :own-cert-pem pem :own-key key)))
                 (is (not refused) "the client with the long subject is answered")
                 (is (search (format nil "subject=~A certificate=" expected) (or text ""))
                     "the app reads the whole subject"))
               (multiple-value-bind (refused text)
                   (%refused-p (lambda () (https-get port (pki-ca-pem pki)
                                                     :own-cert-pem (client-pki-one-pem cpki)
                                                     :own-key (client-pki-one-key cpki))))
                 (is (not refused) "control: the short subject is answered")
                 (is (search "subject=CN=device one, O=uv tls tests" (or text ""))))
               (is (zerop (%report-value server :record-failures))
                   "no connection ended as a record failure: ~S" (https:server-tls-report server))))
        (tls:free-private-key key)))))

(test a-start-whose-loop-cannot-be-made-gives-the-set-back
  "START claims the set before it makes its loops. When making a loop signals, START has to give
the set back, or the next START with that set is refused as already given to a server. The
failure is forced on the first loop, and where a server runs two loops, on the second too."
  (let* ((one (make-pki))
         (set (https:make-certificate-set :certificate (pki-cert-path one) :key (pki-key-path one))))
    (dolist (fail-at #+win32 '(1) #-win32 '(1 2))
      (let ((calls 0))
        (sb-int:encapsulate 'aion/uv:make-loop 'fail-for-test
                            (lambda (f &rest args)
                              (if (= (incf calls) fail-at)
                                  (error "forced: no loop ~D" fail-at)
                                  (apply f args))))
        (unwind-protect
             (let ((e (handler-case (progn (srv:stop (srv:start #'%app :port 0 :tls set
                                                                       :loops 2 :workers 1))
                                           nil)
                        (error (e) e))))
               (is (and e (search "forced" (princ-to-string e)))
                   "START signalled the forced failure at loop ~D: ~A" fail-at e))
          (sb-int:unencapsulate 'aion/uv:make-loop 'fail-for-test))))
    (is (not (%set-freed-p set)) "the set is still the caller's, unfreed")
    (with-https-server (server port set)
      (is (equalp (%leaf-der (pki-cert-pem one)) (nth-value 1 (https-get port (pki-ca-pem one))))
          "the set starts a server after the failed STARTs"))
    (is (%set-freed-p set))))

(test a-client-refused-after-its-handshake-leaves-no-engine-registered
  "Under TLS 1.3 a client without a certificate finishes its side of the handshake, and the
server's refusal reaches it on its first read. HTTPS-GET has to close its stream then too, or
the client's engine stays registered."
  (with-pkis (pki cpki)
    (with-https-server (server port (%mutual-set pki cpki))
      (let ((before (%live-engines)))
        (is (%refused-p (lambda () (https-get port (pki-ca-pem pki))))
            "a client with no certificate is refused")
        (is (%wait-until (lambda () (= before (%live-engines))))
            "live engines: ~D before, ~D after" before (%live-engines))
        (is (%wait-until (lambda () (= 1 (%report-value server :handshake-failures))))
            "the refusal is counted: ~S" (https:server-tls-report server))))))
