;;;; tls-tests.lisp --- aion/tls: the loader, keys and certificates, configs, the engine and
;;;; the blocking stream (#125, step 2).
;;;;
;;;; NO OPENSSL, AND NO CERTIFICATE IN THE TREE. Every key and certificate here is made by the
;;;; mbedTLS under test, in memory, for this run, so nothing expires in the tree and no private
;;;; key is committed. The one exception is the RSA tests for #914: mbedTLS here generates only
;;;; EC keys, so they read the RSA test pair aion/tests/fixtures/http-client already holds.
;;;;
;;;; BOTH DIRECTIONS OF EVERY CONTROL. A handshake that succeeds proves little by itself; each
;;;; success here has a refusal beside it that differs in one thing: a client trusting the
;;;; wrong CA, a client asking for the wrong name, a key that is not the certificate's, a TLS
;;;; 1.2 client offering only a CBC suite, and a client offering only TLS 1.1. The TLS 1.1 client
;;;; is not mbedTLS at all: its ClientHello is written out octet by octet below, because
;;;; mbedTLS 4.x cannot speak TLS 1.1 and so could not be the client for that test.

(cl:defpackage #:aion/tls/tests
  (:use #:cl #:fiveam)
  (:local-nicknames (#:tls #:aion/tls)
                    (#:sock #:sb-bsd-sockets))
  (:export #:run-tests))

(in-package #:aion/tls/tests)

(def-suite tls :description "aion/tls over the mbedTLS this tree builds.")
(in-suite tls)

(defun run-tests () (run! 'tls))

;;; --- a CA and a server certificate, made once per run ------------------------------------

(defvar *pki* nil)

(defun pki ()
  "A plist: :ca-key :ca-pem, :other-ca-pem (a CA that signed nothing we serve), :key and
:cert-pem for a server named localhost and 127.0.0.1, signed by the first CA."
  (or *pki*
      (setf *pki*
            (let* ((ca-key (tls:generate-private-key))
                   (ca-pem (tls:issue-certificate :subject "CN=aion/tls test CA" :subject-key ca-key :ca t))
                   (other-key (tls:generate-private-key))
                   (other-pem (tls:issue-certificate :subject "CN=aion/tls other CA" :subject-key other-key :ca t))
                   (key (tls:generate-private-key))
                   (cert-pem (tls:issue-certificate :subject "CN=localhost" :subject-key key
                                                    :issuer "CN=aion/tls test CA" :issuer-key ca-key
                                                    :dns-name "localhost" :ipv4 #(127 0 0 1))))
              (list :ca-key ca-key :ca-pem ca-pem :other-ca-pem other-pem :key key :cert-pem cert-pem)))))

(defun server-config ()
  (tls:make-server-config (tls:make-certificate-chain (getf (pki) :cert-pem)) (getf (pki) :key)))

(defun client-config (&key (ca :ca-pem))
  (tls:make-client-config (tls:make-certificate-chain (getf (pki) ca))))

(defun move (from to)
  (let ((octets (tls:engine-take-output from)))
    (when (plusp (length octets)) (tls:engine-feed to octets))))

(defun handshake (client server)
  "Run CLIENT's and SERVER's handshakes against each other until both are done. Returns T,
or signals whichever side's failure comes first."
  (loop repeat 50
        do (let ((c (tls:engine-handshake client)))
             (move client server)
             (let ((s (tls:engine-handshake server)))
               (move server client)
               (when (and (eq c :done) (eq s :done)) (return-from handshake t)))))
  (error "the handshake did not finish in 50 rounds"))

(defmacro with-engines ((client server &key (client-config '(client-config))
                                            (hostname "localhost"))
                        &body body)
  `(let* ((,client (tls:make-engine ,client-config :hostname ,hostname))
          (,server (tls:make-engine (server-config))))
     (unwind-protect (progn ,@body)
       (tls:free-engine ,client)
       (tls:free-engine ,server))))

(defun octets (string) (sb-ext:string-to-octets string :external-format :utf-8))
(defun text (octets) (sb-ext:octets-to-string octets :external-format :utf-8))

;;; --- the library --------------------------------------------------------------------

(test the-library-is-our-build
  (tls:ensure-loaded)
  (let ((path (tls:mbedtls-path)))
    ;; Provenance, not presence: which file loaded, so a system mbedTLS found first cannot pass.
    (is (search "vendor/mbedtls/lib/" (substitute #\/ #\\ path))
        "loaded ~A, not the tree's own build" path))
  (is (= tls:+shim-version+ (aion/tls::%shim-version)))
  (is (plusp (aion/tls::%threading-kind)) "a library with threading off must not be accepted"))

(defun libuv-path ()
  (probe-file (merge-pathnames
               #+darwin "vendor/libuv/lib/libuv.1.dylib"
               #+windows "vendor/libuv/lib/libuv.dll"
               #-(or darwin windows) "vendor/libuv/lib/libuv.so.1"
               (uiop:pathname-parent-directory-pathname (asdf:system-source-directory :aion)))))

(test a-library-without-our-c-is-refused
  ;; libuv loads as a shared library and has none of our C, so it stands in for a system
  ;; mbedTLS. It is loaded beside ours and asked about directly: the loader never reloads the
  ;; library in use, because every key and config points into it (see LOAD-MBEDTLS).
  (let ((libuv (libuv-path)))
    (if (null libuv)
        (skip "no built libuv to stand in for a foreign library")
        (let ((path (uiop:native-namestring libuv)))
          (cffi:load-foreign-library path)
          (let ((reason (aion/tls::%build-mismatch path)))
            (is (and reason (search "ouranos_tls_shim_version" reason))
                "a library without our C is refused, and the refusal says why: ~S" reason))
          (is (null (aion/tls::%build-mismatch (tls:mbedtls-path)))
              "and our own library is not")))))

(test a-candidate-whose-check-signals-leaves-nothing-loaded
  ;; The half of #282's Windows failure that moved it far from its cause. The library check
  ;; signalled (a TYPE-ERROR on Windows), but the loader had already recorded the library, so
  ;; every later caller got a library nobody had initialised and failed on another thread
  ;; with PSA_ERROR_SERVICE_FAILURE. Here the check is made to signal for a candidate, libuv,
  ;; so our own library, already loaded for the other tests, is never touched.
  (let ((libuv (libuv-path)))
    (if (null libuv)
        (skip "no built libuv to stand in for a candidate")
        (let ((saved-env (uiop:getenv "AION_TLS_LIBRARY"))
              (real-check (fdefinition 'aion/tls::%build-mismatch)))
          (unwind-protect
               (let ((aion/tls::*library* nil)
                     (aion/tls::*path* nil))
                 (setf (uiop:getenv "AION_TLS_LIBRARY") (uiop:native-namestring libuv))
                 (setf (fdefinition 'aion/tls::%build-mismatch)
                       (lambda (path) (declare (ignore path)) (error "the check itself failed")))
                 (is (typep (handler-case (progn (tls:load-mbedtls) nil) (error (e) e)) 'error)
                     "a check that signals makes the load signal")
                 (is (and (null (tls:mbedtls-loaded-p)) (null (tls:mbedtls-path)))
                     "and leaves no library recorded as loaded")
                 (setf (fdefinition 'aion/tls::%build-mismatch) real-check)
                 (is (typep (handler-case (progn (tls:load-mbedtls) nil) (error (e) e))
                            'tls:mbedtls-mismatch)
                     "the next load refuses the same candidate with a clear error")
                 (is (null (tls:mbedtls-loaded-p))
                     "and still records nothing, rather than handing out an uninitialised library"))
            (setf (fdefinition 'aion/tls::%build-mismatch) real-check)
            (setf (uiop:getenv "AION_TLS_LIBRARY") (or saved-env "")))
          (is (search "vendor/mbedtls/lib/" (substitute #\/ #\\ (tls:mbedtls-path)))
              "and the library the other tests use is still the one loaded")))))

(test loading-again-keeps-the-library-in-use
  (let ((before (tls:mbedtls-path)))
    (is (equal before (tls:load-mbedtls)))
    (let ((key (tls:generate-private-key)))
      (is-true key "keys can still be made after a second load")
      (tls:free-private-key key))))

(test a-psa-status-is-reported-by-name
  ;; mbedtls_strerror does not know PSA's statuses and printed -144 as two unknown codes.
  (is (string= "PSA_ERROR_SERVICE_FAILURE" (aion/tls::%strerror -144)))
  (is (search "SSL" (aion/tls::%strerror (- #x7880))) "an mbedTLS code still gets mbedTLS's text"))

;;; --- keys and certificates -------------------------------------------------------------

(test a-certificate-matches-its-own-key-and-no-other
  (let ((chain (tls:make-certificate-chain (getf (pki) :cert-pem))))
    (unwind-protect
         (progn
           (is-true (tls:certificate-chain-matches-key-p chain (getf (pki) :key)))
           (is-false (tls:certificate-chain-matches-key-p chain (getf (pki) :ca-key))
                     "the CA's key is not the server certificate's key"))
      (tls:free-certificate-chain chain))))

(test a-key-survives-a-pem-round-trip
  (let* ((pem (tls:private-key-pem (getf (pki) :key)))
         (back (tls:make-private-key pem))
         (chain (tls:make-certificate-chain (getf (pki) :cert-pem))))
    (unwind-protect
         (progn
           (is (search "-----BEGIN" (text pem)))
           (is-true (tls:certificate-chain-matches-key-p chain back)))
      (tls:free-private-key back)
      (tls:free-certificate-chain chain))))

(test a-server-config-refuses-a-key-that-is-not-the-certificates
  (let ((chain (tls:make-certificate-chain (getf (pki) :cert-pem))))
    (unwind-protect
         (signals error (tls:make-server-config chain (getf (pki) :ca-key)))
      (tls:free-certificate-chain chain))))

;;; --- RSA keys in PKCS#8 and PKCS#1 form (#914) --------------------------------------------

(defun %fixture-octets (name)
  "The octets of NAME in aion/tests/fixtures/http-client/."
  (with-open-file (in (asdf:system-relative-pathname
                       :aion (format nil "tests/fixtures/http-client/~A" name))
                      :element-type '(unsigned-byte 8))
    (let* ((octets (make-array (file-length in) :element-type '(unsigned-byte 8)))
           (n (read-sequence octets in)))
      (subseq octets 0 n))))

(defmacro %with-rsa-pair ((chain key key-file) &body body)
  "CHAIN, pinned-test.crt, and KEY, read from KEY-FILE, freed after BODY."
  `(let ((,chain (tls:make-certificate-chain (%fixture-octets "pinned-test.crt")))
         (,key (tls:make-private-key (%fixture-octets ,key-file))))
     (unwind-protect (progn ,@body)
       (tls:free-private-key ,key)
       (tls:free-certificate-chain ,chain))))

(test a-pkcs8-rsa-server-key-is-refused-with-a-condition-that-says-how-to-convert-it
  "#914: mbedTLS 4.1.1 cannot check an RSA key in PKCS#8 form against its certificate, even the
right key. Before, MAKE-SERVER-CONFIG said the key was not the certificate's, which was false;
now it signals UNSUPPORTED-PRIVATE-KEY, whose message names the openssl command that converts it."
  (is (eql 0 (search "-----BEGIN PRIVATE KEY-----" (text (%fixture-octets "pinned-test.key"))))
      "pinned-test.key is in PKCS#8 form")
  (%with-rsa-pair (chain key "pinned-test.key")
    (let ((c (handler-case (progn (tls:make-server-config chain key) nil)
               (tls:unsupported-private-key (c) c))))
      (is-true c "make-server-config did not signal UNSUPPORTED-PRIVATE-KEY")
      (when c
        (is (search "openssl rsa -traditional" (princ-to-string c)) "~A" c)
        (is (search "#914" (princ-to-string c)) "~A" c)))
    (signals tls:unsupported-private-key (tls:certificate-chain-matches-key-p chain key))))

(test the-same-rsa-key-in-pkcs1-form-serves-a-handshake
  "#914, the control for the test above, differing only in the key's form: pinned-test-pkcs1.key
is pinned-test.key converted with openssl rsa -traditional. It matches the certificate, makes a
server config, and the server completes a handshake and carries data."
  (is (eql 0 (search "-----BEGIN RSA PRIVATE KEY-----"
                     (text (%fixture-octets "pinned-test-pkcs1.key"))))
      "pinned-test-pkcs1.key is in PKCS#1 form")
  (%with-rsa-pair (chain key "pinned-test-pkcs1.key")
    (is-true (tls:certificate-chain-matches-key-p chain key))
    (let* ((client (tls:make-engine (tls:make-verifying-client-config (constantly t))
                                    :hostname "pinned.test"))
           (server (tls:make-engine (tls:make-server-config chain key))))
      (unwind-protect
           (progn
             (is-true (handshake client server))
             (tls:engine-write client (octets "over an RSA key"))
             (move client server)
             (is (string= "over an RSA key" (text (tls:engine-read server)))))
        (tls:free-engine client)
        (tls:free-engine server)))))

(test a-key-that-is-not-the-rsa-certificates-is-still-reported-as-not-matching
  "#914: the new condition is for the PKCS#8 form only. A key that is not the RSA certificate's
(here an EC key) still makes CERTIFICATE-CHAIN-MATCHES-KEY-P answer NIL, and MAKE-SERVER-CONFIG
signals an error that is not UNSUPPORTED-PRIVATE-KEY."
  (let ((chain (tls:make-certificate-chain (%fixture-octets "pinned-test.crt"))))
    (unwind-protect
         (progn
           (is-false (tls:certificate-chain-matches-key-p chain (getf (pki) :key)))
           (let ((c (handler-case (progn (tls:make-server-config chain (getf (pki) :key)) nil)
                      (error (c) c))))
             (is-true c)
             (is-false (typep c 'tls:unsupported-private-key))))
      (tls:free-certificate-chain chain))))

(test garbage-is-not-a-certificate
  (signals tls:tls-error (tls:make-certificate-chain (octets "not a certificate at all"))))

;;; --- the engine -------------------------------------------------------------------------

(test a-client-that-trusts-the-ca-completes-a-handshake-and-exchanges-data
  (with-engines (client server)
    (is-true (handshake client server))
    (is (= tls:+tls-1.3+ (tls:engine-version client)) "TLS 1.3 when both sides offer it")
    (is (member (tls:engine-ciphersuite client) tls:*ciphersuites* :test #'string=)
        "negotiated ~A, which is not on the list" (tls:engine-ciphersuite client))
    (tls:engine-write client (octets "hello from the client"))
    (move client server)
    (is (string= "hello from the client" (text (tls:engine-read server))))
    (tls:engine-write server (octets "and back"))
    (move server client)
    (is (string= "and back" (text (tls:engine-read client))))))

(test the-client-sees-exactly-the-certificate-the-server-was-given
  ;; Provenance: which certificate arrived, not that a handshake succeeded.
  (with-engines (client server)
    (handshake client server)
    (let ((chain (tls:make-certificate-chain (getf (pki) :cert-pem))))
      (unwind-protect
           (is (equalp (tls:certificate-chain-der chain) (tls:engine-peer-certificate-der client)))
        (tls:free-certificate-chain chain)))))

(test a-client-that-trusts-another-ca-is-refused
  (with-engines (client server :client-config (client-config :ca :other-ca-pem))
    (let ((e (handler-case (progn (handshake client server) nil)
               (tls:tls-error (e) e))))
      (is (typep e 'tls:tls-verify-error) "a certificate-verification failure, got ~A" e)
      (is (and (typep e 'tls:tls-verify-error) (plusp (tls:tls-verify-error-flags e)))))))

(test a-client-asking-for-another-name-is-refused
  (with-engines (client server :hostname "not-localhost.example")
    (is (typep (handler-case (progn (handshake client server) nil) (tls:tls-error (e) e))
               'tls:tls-verify-error))))

(test a-client-engine-without-a-hostname-is-refused
  (let ((config (client-config)))
    (signals error (tls:make-engine config))))

(test close-notify-reaches-the-peer-as-end-of-file
  (with-engines (client server)
    (handshake client server)
    (tls:engine-close-notify client)
    (move client server)
    (is (eq :eof (tls:engine-read server)))))

(test a-record-split-across-feeds-is-read-whole
  (with-engines (client server)
    (handshake client server)
    (tls:engine-write client (octets "split record"))
    (let ((wire (tls:engine-take-output client)))
      (tls:engine-feed server wire :end 5)
      (is (zerop (length (tls:engine-read server))) "nothing is readable from part of a record")
      (tls:engine-feed server wire :start 5)
      (is (string= "split record" (text (tls:engine-read server)))))))

;;; --- the protocol range and the cipher suites (decision C on #125) --------------------------

(defun tls-1.2-client-config ()
  "A client config limited to TLS 1.2. Set before any engine is made from it:
mbedtls_ssl_setup takes the version range from the config when the engine is made, so a
range set afterwards has no effect."
  (let ((config (client-config)))
    (aion/tls::%conf-version-range (aion/tls::%pointer config) tls:+tls-1.2+ tls:+tls-1.2+)
    config))

(test a-tls-1.2-client-gets-an-ecdhe-aead-suite
  (with-engines (client server :client-config (tls-1.2-client-config))
    (handshake client server)
    (is (= tls:+tls-1.2+ (tls:engine-version server)))
    (let ((suite (tls:engine-ciphersuite server)))
      (is (and (search "ECDHE" suite)
               (or (search "GCM" suite) (search "CHACHA20-POLY1305" suite)))
          "TLS 1.2 negotiated ~A" suite))))

(test a-tls-1.2-client-offering-only-cbc-is-refused
  ;; mbedTLS 4.1.1 enables 32 CBC suites for TLS 1.2 by default; ours offers none. The control
  ;; is the test above, the same client with the default list.
  (let* ((config (client-config))
         (p (aion/tls::%pointer config)))
    (aion/tls::%conf-version-range p tls:+tls-1.2+ tls:+tls-1.2+)
    (let ((suites (aion/tls::%ciphersuite-array '("TLS-ECDHE-ECDSA-WITH-AES-128-CBC-SHA256"))))
      (unwind-protect
           (progn
             (aion/tls::%ssl-conf-ciphersuites p suites)
             (with-engines (client server :client-config config)
               (signals tls:tls-error (handshake client server))))
        ;; The config still points at SUITES, so it is freed first.
        (tls:free-config config)
        (cffi:foreign-free suites)))))

(defun tls-1.1-client-hello ()
  "A ClientHello offering TLS 1.1 and nothing later: legacy version 0x0302, no
supported_versions extension, one TLS 1.1 cipher suite. Written out by hand, from RFC 4346
section 7.4.1.2, because no client we have can offer TLS 1.1."
  (let* ((body (concatenate '(vector (unsigned-byte 8))
                            #(#x03 #x02)                              ; client_version: TLS 1.1
                            (make-array 32 :element-type '(unsigned-byte 8) :initial-element 7) ; random
                            #(#x00)                                   ; session_id: empty
                            #(#x00 #x02 #xC0 #x09)                    ; one suite: ECDHE-ECDSA-AES128-CBC-SHA
                            #(#x01 #x00)))                            ; compression: null
         (n (length body))
         (handshake (concatenate '(vector (unsigned-byte 8))
                                 (vector 1 0 (ash n -8) (logand n #xff)) body))
         (m (length handshake)))
    (concatenate '(vector (unsigned-byte 8))
                 (vector #x16 #x03 #x01 (ash m -8) (logand m #xff)) handshake)))

(test a-client-offering-only-tls-1.1-is-refused
  (let ((server (tls:make-engine (server-config))))
    (unwind-protect
         (progn
           (tls:engine-feed server (tls-1.1-client-hello))
           (signals tls:tls-error (tls:engine-handshake server))
           (let ((out (tls:engine-take-output server)))
             (is (and (plusp (length out)) (= #x15 (aref out 0)))
                 "and the client is sent an alert record, got ~S" out)))
      (tls:free-engine server))))

(test a-well-formed-tls-1.2-hello-from-the-same-writer-is-not-refused-for-its-form
  ;; The control for the test above: the same hand-written hello with the version changed to
  ;; TLS 1.2 and an ECDHE-GCM suite gets past the version check, so the refusal above is about
  ;; the version and not about the hand-written octets. (It still fails later, because it
  ;; offers no curves or signature algorithms, which is not what this checks.)
  (let ((hello (tls-1.1-client-hello))
        (server (tls:make-engine (server-config))))
    (setf (aref hello 10) #x03)                       ; client_version: TLS 1.2
    (setf (aref hello 46) #xC0 (aref hello 47) #x2B)  ; ECDHE-ECDSA-AES128-GCM-SHA256
    (unwind-protect
         (let ((e (handler-case (progn (tls:engine-feed server hello) (tls:engine-handshake server) nil)
                    (tls:tls-error (e) e))))
           (is (or (null e) (/= (tls:tls-error-code e) aion/tls::+err-bad-protocol-version+))
               "refused for its version, which was not the change: ~A" e))
      (tls:free-engine server))))

;;; --- the blocking stream, over real TCP ------------------------------------------------

(test a-tls-stream-carries-data-both-ways-over-tcp
  (let* ((listener (make-instance 'sock:inet-socket :type :stream :protocol :tcp))
         (server-result nil))
    (setf (sock:sockopt-reuse-address listener) t)
    (sock:socket-bind listener #(127 0 0 1) 0)
    (sock:socket-listen listener 1)
    (let* ((port (nth-value 1 (sock:socket-name listener)))
           (thread (sb-thread:make-thread
                    (lambda ()
                      (let* ((conn (sock:socket-accept listener))
                             (raw (sock:socket-make-stream conn :input t :output t
                                                                :element-type '(unsigned-byte 8)))
                             (s (tls:make-tls-stream raw (server-config))))
                        (let ((buf (make-array 5 :element-type '(unsigned-byte 8))))
                          (read-sequence buf s)
                          (setf server-result (text buf))
                          (write-sequence (octets "world") s)
                          (force-output s)
                          (close s))))
                    :name "tls-stream test server")))
      (unwind-protect
           (let* ((conn (make-instance 'sock:inet-socket :type :stream :protocol :tcp)))
             (sock:socket-connect conn #(127 0 0 1) port)
             (let* ((raw (sock:socket-make-stream conn :input t :output t
                                                       :element-type '(unsigned-byte 8)))
                    (s (tls:make-tls-stream raw (client-config) :hostname "localhost")))
               (write-sequence (octets "hello") s)
               (force-output s)
               (let ((buf (make-array 5 :element-type '(unsigned-byte 8))))
                 (read-sequence buf s)
                 (is (string= "world" (text buf))))
               (is (eq :eof (read-byte s nil :eof)) "the server's close_notify ends the stream")
               (close s)))
        ;; JOIN signals, naming the thread, if the server has not finished in time. A
        ;; server thread still running when the listener closes could write after the
        ;; assertion below and make it racy. The listener is closed whether JOIN returns or
        ;; signals, so a timed-out server does not leave it open for the rest of the suite.
        (unwind-protect (aion/test-threads:join thread)
          (sock:socket-close listener)))
      (is (equal "hello" server-result)))))

(defun %truncating-server (listener)
  "A thread that accepts one TLS connection on LISTENER, sends \"world\", and closes the
socket WITHOUT close_notify (CLOSE :ABORT T frees the engine and closes the transport)."
  (sb-thread:make-thread
   (lambda ()
     (let* ((conn (sock:socket-accept listener))
            (raw (sock:socket-make-stream conn :input t :output t
                                               :element-type '(unsigned-byte 8)))
            (s (tls:make-tls-stream raw (server-config))))
       (write-sequence (octets "world") s)
       (force-output s)
       (close s :abort t)))
   :name "tls-stream truncating server"))

(defmacro %with-truncating-server ((stream) &body body)
  "BODY with STREAM a client TLS-STREAM to a %TRUNCATING-SERVER."
  `(let ((listener (make-instance 'sock:inet-socket :type :stream :protocol :tcp)))
     (setf (sock:sockopt-reuse-address listener) t)
     (sock:socket-bind listener #(127 0 0 1) 0)
     (sock:socket-listen listener 1)
     (let ((thread (%truncating-server listener)))
       (unwind-protect
            (let ((conn (make-instance 'sock:inet-socket :type :stream :protocol :tcp)))
              (sock:socket-connect conn #(127 0 0 1) (nth-value 1 (sock:socket-name listener)))
              (let ((,stream (tls:make-tls-stream
                              (sock:socket-make-stream conn :input t :output t
                                                            :element-type '(unsigned-byte 8))
                              (client-config) :hostname "localhost")))
                (unwind-protect (progn ,@body)
                  (close ,stream :abort t))))
         (unwind-protect (aion/test-threads:join thread)
           (sock:socket-close listener))))))

(test a-transport-that-ends-without-close-notify-is-not-a-clean-end-of-file
  ;; The review finding on #282: this used to read as end of file, so a caller could take
  ;; data cut short by a dropped connection or an attacker for a complete reply.
  (%with-truncating-server (s)
    (let ((buf (make-array 5 :element-type '(unsigned-byte 8))))
      (read-sequence buf s)
      (is (string= "world" (text buf)) "the data sent before the drop still arrives"))
    (is (typep (handler-case (progn (read-byte s nil :eof) nil)
                 (tls:tls-truncated (c) c))
               'tls:tls-truncated))))

(test treat-as-end-of-file-lets-a-caller-accept-a-truncated-stream
  (%with-truncating-server (s)
    (let ((buf (make-array 5 :element-type '(unsigned-byte 8))))
      (read-sequence buf s))
    (is (eq :eof (handler-bind ((tls:tls-truncated #'tls:treat-as-end-of-file))
                   (read-byte s nil :eof))))))

;;; --- nothing is left behind --------------------------------------------------------------

(test freed-engines-leave-nothing-in-the-registry
  (let ((before (hash-table-count aion/tls::*engines*)))
    (dotimes (i 20)
      (with-engines (client server) (handshake client server)))
    (is (= before (hash-table-count aion/tls::*engines*)))))

(defun %vendored-tls-candidates (candidates)
  "The entries of CANDIDATES in the source tree's vendor/mbedtls."
  (remove-if-not (lambda (c) (search "vendor/mbedtls/lib/" (substitute #\/ #\\ c))) candidates))

(test a-bundle-does-not-search-the-source-tree-for-mbedtls
  "#472: a desktop app's image has AION/PLATFORM:*SEARCH-SOURCE-TREE* NIL, so mbedTLS's search
leaves out vendor/mbedtls, which exists only where the app was built."
  (let ((tree (let ((aion/platform:*search-source-tree* t))
                (%vendored-tls-candidates (aion/tls::%candidates)))))
    (if (null tree)
        (skip "aion's source directory is unknown here, so there is no vendored path to leave out")
        (progn
          (is-true tree "control: by default the source tree is searched")
          (let ((aion/platform:*search-source-tree* nil))
            (is (null (%vendored-tls-candidates (aion/tls::%candidates)))
                "in a bundle it is not: ~S" (aion/tls::%candidates)))))))

(defun %mbedtls-loaded-in-a-fresh-image (search-source-tree)
  "Start a fresh image that loads aion/tls, sets AION/PLATFORM:*SEARCH-SOURCE-TREE* to
SEARCH-SOURCE-TREE, and loads mbedTLS with AION_TLS_LIBRARY empty. Returns the path it loaded,
or :FAILED. A fresh image, because in this one mbedTLS is already loaded for the other tests,
and on Windows loading a library by its bare name returns a module of that name that is already
loaded, without searching."
  (let ((out (uiop:run-program
              (list (uiop:native-namestring sb-ext:*runtime-pathname*)
                    "--noinform" "--no-userinit" "--no-sysinit" "--non-interactive"
                    "--eval" "(require :asdf)"
                    "--eval" (format nil "(load ~S)"
                                     (uiop:native-namestring
                                      (merge-pathnames "quicklisp/setup.lisp" (user-homedir-pathname))))
                    "--eval" "(let ((*standard-output* (make-broadcast-stream))) (asdf:load-system :aion/tls))"
                    "--eval" "(setf (uiop:getenv \"AION_TLS_LIBRARY\") \"\")"
                    "--eval" (format nil "(setf aion/platform:*search-source-tree* ~:[nil~;t~])" search-source-tree)
                    "--eval" "(format t \"~&LOADED ~A~%\" (handler-case (aion/tls:load-mbedtls) (error () :failed)))")
              :output :string :error-output nil :ignore-error-status t)))
    (let ((line (find-if (lambda (l) (uiop:string-prefix-p "LOADED " l))
                         (uiop:split-string out :separator '(#\Newline #\Return)))))
      (if (null line)
          (list :no-answer out)
          (let ((value (subseq line 7)))
            (if (string-equal value "FAILED") :failed value))))))

(test a-bundle-without-its-mbedtls-does-not-load-the-source-trees
  "#472: with no copy beside the image and a vendor/mbedtls copy present, a bundle's image fails
to load mbedTLS, or loads one that is not the tree's, where any other image loads the tree's."
  (let ((tree (remove-if-not #'probe-file
                             (let ((aion/platform:*search-source-tree* t))
                               (%vendored-tls-candidates (aion/tls::%candidates))))))
    (if (null tree)
        (skip "no built mbedTLS in vendor/ here, so nothing to leave out")
        (let ((bundle (%mbedtls-loaded-in-a-fresh-image nil))
              (other (%mbedtls-loaded-in-a-fresh-image t)))
          (flet ((from-tree-p (path)
                   (and (stringp path)
                        (search "vendor/mbedtls/lib/" (substitute #\/ #\\ path)))))
            (is (and (not (consp bundle)) (not (from-tree-p bundle)))
                "a bundle's image must not load the source tree's mbedTLS: ~S" bundle)
            (is (from-tree-p other)
                "control: any other image loads the vendored copy: ~S" other))))))

;;; --- a client whose certificate decision is the caller's (#536) ----------------------

(defun %recording-verifier (answer)
  "A verifier that records the chain and hostname it was given and returns ANSWER. Returns
(values VERIFIER CALLS), where CALLS is a one-element list holding the calls, newest first."
  (let ((calls (list '())))
    (values (lambda (chain hostname) (push (list chain hostname) (car calls)) answer)
            calls)))

(test a-verifying-client-config-needs-a-verifier
  "There is no default and no value that accepts everything: anything but a function is
refused when the config is made."
  (dolist (bad (list nil t :accept "yes"))
    (signals error (tls:make-verifying-client-config bad))))

(test a-verifier-that-accepts-completes-the-handshake-and-sees-the-chain
  "The verifier is called once, with the server's DER chain, leaf first, and the engine's
hostname; once it accepts, data flows. The server here sends its certificate and the CA's, so
the intermediate a real server sends arrives as the second element."
  (multiple-value-bind (verify calls) (%recording-verifier t)
    (let* ((client (tls:make-engine (tls:make-verifying-client-config verify) :hostname "localhost"))
           (served (tls:make-certificate-chain
                    (concatenate '(vector (unsigned-byte 8)) (getf (pki) :cert-pem) (getf (pki) :ca-pem))))
           (server (tls:make-engine (tls:make-server-config served (getf (pki) :key)))))
      (unwind-protect
           (progn
             (is-true (handshake client server))
             (is (= 1 (length (car calls))) "the verifier ran ~D times" (length (car calls)))
             (destructuring-bind (chain hostname) (first (car calls))
               (is (string= "localhost" hostname))
               (is (= 2 (length chain)) "the chain had ~D certificates" (length chain))
               (let ((leaf (tls:make-certificate-chain (getf (pki) :cert-pem)))
                     (ca (tls:make-certificate-chain (getf (pki) :ca-pem))))
                 (unwind-protect
                      (progn (is (equalp (tls:certificate-chain-der leaf) (first chain)) "the leaf is first")
                             (is (equalp (tls:certificate-chain-der ca) (second chain)) "the intermediate follows"))
                   (tls:free-certificate-chain leaf)
                   (tls:free-certificate-chain ca))))
             (tls:engine-write client (octets "after the verifier"))
             (move client server)
             (is (string= "after the verifier" (text (tls:engine-read server)))))
        (tls:free-engine client)
        (tls:free-engine server)))))

(test a-verifier-that-returns-nil-refuses-and-nothing-is-sent
  (multiple-value-bind (verify calls) (%recording-verifier nil)
    (with-engines (client server :client-config (tls:make-verifying-client-config verify))
      (is (typep (handler-case (progn (handshake client server) nil) (tls:tls-error (e) e))
                 'tls:tls-verify-error))
      (is (= 1 (length (car calls))))
      ;; The server is told: the client's output holds a fatal alert, and the server's next read
      ;; fails on it instead of waiting (#1452).
      (move client server)
      (signals tls:tls-error (tls:engine-read server))
      (signals tls:tls-error (tls:engine-write client (octets "must not be sent")))
      (signals tls:tls-error (tls:engine-read client)))))

(define-condition %test-refusal (error) ())

(test a-condition-the-verifier-signals-reaches-the-caller
  "A typed refusal, such as Windows reporting an untrusted root, arrives as itself, not as a
generic TLS error."
  (with-engines (client server
                 :client-config (tls:make-verifying-client-config
                                 (lambda (chain hostname) (declare (ignore chain hostname))
                                   (error '%test-refusal))))
    (signals %test-refusal (handshake client server))
    (signals tls:tls-error (tls:engine-read client))))

(test a-verifying-client-ignores-what-mbedtls-would-say-and-asks-the-verifier
  "The config has no CA certificates, so mbedTLS alone would refuse every chain; the handshake
still completes when the verifier accepts. And the name the server is asked for is still the
engine's: a verifier given another hostname is told that one."
  (multiple-value-bind (verify calls) (%recording-verifier t)
    (with-engines (client server :client-config (tls:make-verifying-client-config verify)
                                 :hostname "not-localhost.example")
      (is-true (handshake client server))
      (is (string= "not-localhost.example" (second (first (car calls))))))))

;;; --- input behind a TLS 1.3 session ticket is read without waiting (#536) ----------------
;;;
;;; mbedTLS 4.1.1 handles a TLS 1.3 session ticket over several calls of mbedtls_ssl_read,
;;; returning WANT-READ while records the server sent after it are still in the engine's input.
;;; Measured against example.com, which sends two tickets and then its response in one segment.
;;; mbedTLS-to-mbedTLS never shows it, because aion/tls's servers send no tickets, so these
;;; replay the measured sequence with %SSL-READ replaced, consuming the engine's input as the real
;;; call would.

(defun %engine-with-input (n)
  "A client engine with N octets fed, and nothing else done to it."
  (let ((engine (tls:make-engine (client-config) :hostname "localhost")))
    (tls:engine-feed engine (make-array n :element-type '(unsigned-byte 8) :initial-element 0))
    engine))

(defmacro %with-ssl-read ((script) &body body)
  "Run BODY with AION/TLS::%SSL-READ replaced. SCRIPT is a list of steps, one per call: (CONSUME
CODE), where CONSUME octets of the engine's input are taken and CODE returned, or (CONSUME
:DATA N) for N octets of plaintext. After the script, every call returns WANT-READ."
  `(let ((original (fdefinition 'aion/tls::%ssl-read))
         (steps ,script)
         (calls 0))
     (declare (ignorable calls))
     (unwind-protect
          (progn
            (setf (fdefinition 'aion/tls::%ssl-read)
                  (lambda (ssl buf len)
                    (declare (ignore ssl len))
                    (incf calls)
                    (destructuring-bind (&optional (consume 0) (code aion/tls::+err-want-read+) n)
                        (pop steps)
                      (let ((e *scripted-engine*))
                        (incf (aion/tls::%in-start e) consume))
                      (if (eq code :data)
                          (progn (dotimes (i n) (setf (cffi:mem-aref buf :unsigned-char i) 65)) n)
                          code))))
            ,@body)
       (setf (fdefinition 'aion/tls::%ssl-read) original))))

(defvar *scripted-engine* nil)

(test data-behind-a-session-ticket-is-read-without-waiting-for-the-network
  "The sequence measured against example.com: the ticket's record read with WANT-READ, the ticket
reported, WANT-READ reading nothing, the second ticket reported, then the response. ENGINE-READ
returns the response. Before #536 it returned nothing at the first WANT-READ, and the stream then
waited on a connection the server had closed."
  (let ((*scripted-engine* (%engine-with-input 100)))
    (unwind-protect
         (%with-ssl-read ((list (list 30 aion/tls::+err-want-read+)
                                (list 0 aion/tls::+err-received-new-session-ticket+)
                                (list 0 aion/tls::+err-want-read+)
                                (list 0 aion/tls::+err-received-new-session-ticket+)
                                (list 70 :data 5)))
           (let ((got (tls:engine-read *scripted-engine*)))
             (is (equalp (make-array 5 :element-type '(unsigned-byte 8) :initial-element 65) got)
                 "got ~S" got)))
      (tls:free-engine *scripted-engine*))))

(test engine-read-stops-asking-when-input-is-never-consumed
  "With input unread and every call returning WANT-READ and reading nothing, ENGINE-READ returns
empty after +MAX-IDLE-READS+ calls rather than looping."
  (let ((*scripted-engine* (%engine-with-input 100)))
    (unwind-protect
         (let ((count 0)
               (original (fdefinition 'aion/tls::%ssl-read)))
           (unwind-protect
                (progn
                  (setf (fdefinition 'aion/tls::%ssl-read)
                        (lambda (ssl buf len) (declare (ignore ssl buf len))
                          (incf count) aion/tls::+err-want-read+))
                  (is (zerop (length (tls:engine-read *scripted-engine*))))
                  (is (= aion/tls::+max-idle-reads+ count) "~D calls" count))
             (setf (fdefinition 'aion/tls::%ssl-read) original)))
      (tls:free-engine *scripted-engine*))))

(test a-client-reads-data-a-tls-1.3-server-sent-after-its-session-tickets
  "The same pattern against this tree's own server, deterministically: a server that sends two
TLS 1.3 session tickets after the handshake, as OpenSSL does, then a response. The client's
input then holds the tickets and the response together, and ENGINE-READ must return the
response. The reads are recorded, to show the tickets were really there: mbedTLS reports
RECEIVED-NEW-SESSION-TICKET for them."
  (let* ((codes '())
         (client (tls:make-engine (client-config) :hostname "localhost"))
         (server (tls:make-engine (tls:make-server-config
                                   (tls:make-certificate-chain (getf (pki) :cert-pem))
                                   (getf (pki) :key) :session-tickets 2)))
         (original (fdefinition 'aion/tls::%ssl-read)))
    (unwind-protect
         (progn
           (is-true (handshake client server))
           (is (= tls:+tls-1.3+ (tls:engine-version client)))
           (tls:engine-write server (octets "after the tickets"))
           (move server client)
           (setf (fdefinition 'aion/tls::%ssl-read)
                 (lambda (ssl buf len) (let ((n (funcall original ssl buf len))) (push n codes) n)))
           (let ((got (tls:engine-read client)))
             (setf (fdefinition 'aion/tls::%ssl-read) original)
             (is (member aion/tls::+err-received-new-session-ticket+ codes)
                 "no session ticket was seen; the reads returned ~S" (reverse codes))
             (is (string= "after the tickets" (text got)) "got ~S after reads ~S" got (reverse codes))))
      (setf (fdefinition 'aion/tls::%ssl-read) original)
      (tls:free-engine client)
      (tls:free-engine server))))

(test a-server-config-refuses-a-ticket-count-out-of-range
  (dolist (bad '(0 17 :many))
    (signals error (tls:make-server-config (tls:make-certificate-chain (getf (pki) :cert-pem))
                                           (getf (pki) :key) :session-tickets bad))))

(test nine-tickets-in-one-record-do-not-stop-the-read
  "The hub's review of #913: several tickets can share one record, so after the record is read
none of them consumes input. Each must count as progress; counted as idle, nine of them ended
the loop at +MAX-IDLE-READS+ with the response still buffered."
  (let ((*scripted-engine* (%engine-with-input 100)))
    (unwind-protect
         (%with-ssl-read ((append (list (list 30 aion/tls::+err-want-read+))
                                  (loop repeat 9
                                        append (list (list 0 aion/tls::+err-received-new-session-ticket+)
                                                     (list 0 aion/tls::+err-want-read+)))
                                  (list (list 70 :data 5))))
           (let ((got (tls:engine-read *scripted-engine*)))
             (is (= 5 (length got)) "got ~S" got)))
      (tls:free-engine *scripted-engine*))))

(test a-client-reads-data-sent-after-nine-session-tickets
  "Against this tree's own server sending nine TLS 1.3 tickets, then a response."
  (let* ((client (tls:make-engine (client-config) :hostname "localhost"))
         (server (tls:make-engine (tls:make-server-config
                                   (tls:make-certificate-chain (getf (pki) :cert-pem))
                                   (getf (pki) :key) :session-tickets 9))))
    (unwind-protect
         (progn
           (is-true (handshake client server))
           (tls:engine-write server (octets "after nine tickets"))
           (move server client)
           (is (string= "after nine tickets" (text (tls:engine-read client)))))
      (tls:free-engine client)
      (tls:free-engine server))))

(test an-ip-literal-is-told-apart-from-a-host-name
  "F3: what aion/tls sends no SNI for, under a caller's verifier."
  (dolist (ip '("127.0.0.1" "::1" "2001:db8::1" "10.0.0.255"))
    (is-true (tls:ip-literal-p ip) "~A" ip))
  (dolist (name '("example.com" "pinned.test" "1.2.3" "1.2.3.4.5" "a.b.c.d"))
    (is-false (tls:ip-literal-p name) "~A" name)))

;;; --- a certificate's validity, read from its DER (#125) ---------------------------------

(test certificate-validity-reads-the-dates-the-certificate-was-issued-with
  "Both encodings RFC 5280 uses: UTCTime for a year before 2050, GeneralizedTime from 2050."
  (let ((key (tls:generate-private-key)))
    (unwind-protect
         (dolist (dates (list (list (encode-universal-time 0 0 12 1 3 2026 0)
                                    (encode-universal-time 30 15 9 2 4 2027 0))
                              (list (encode-universal-time 0 0 0 1 1 2049 0)
                                    (encode-universal-time 59 59 23 31 12 2051 0))))
           (destructuring-bind (not-before not-after) dates
             (let ((chain (tls:make-certificate-chain
                           (tls:issue-certificate :subject "CN=dates" :subject-key key
                                                  :not-before not-before :not-after not-after))))
               (unwind-protect
                    (multiple-value-bind (before after)
                        (tls:certificate-validity (tls:certificate-chain-der chain))
                      (is (= not-before before) "not-before ~D, read ~D" not-before before)
                      (is (= not-after after) "not-after ~D, read ~D" not-after after))
                 (tls:free-certificate-chain chain)))))
      (tls:free-private-key key)))
  (signals error (tls:certificate-validity (coerce #(1 2 3) '(vector (unsigned-byte 8)))))
  (signals error (tls:certificate-validity (coerce #(#x30 #x82 #xff) '(vector (unsigned-byte 8))))))

;;; --- choosing the certificate by the name the client asks for (SNI, #125) ---------------

(defun %named-pair (name)
  "A certificate chain for NAME, signed by the test CA, and its key, as two values."
  (let* ((key (tls:generate-private-key))
         (pem (tls:issue-certificate :subject (format nil "CN=~A" name) :subject-key key
                                     :issuer "CN=aion/tls test CA" :issuer-key (getf (pki) :ca-key)
                                     :dns-name name)))
    (values (tls:make-certificate-chain pem) key)))

(defmacro %with-sni-config ((config calls pairs answer) &body body)
  "Run BODY with CONFIG, a server config that presents the localhost certificate and has a
server-name function. PAIRS is an alist of a.test's and b.test's chains and keys, as lists
(NAME CHAIN KEY). The function pushes each name it is given onto (CAR CALLS) and returns what
ANSWER, a function of the name and PAIRS, returns."
  `(let* ((,pairs (mapcar (lambda (name)
                            (multiple-value-bind (chain key) (%named-pair name)
                              (list name chain key)))
                          '("a.test" "b.test")))
          (,calls (list '()))
          (,config (tls:make-server-config
                    (tls:make-certificate-chain (getf (pki) :cert-pem)) (getf (pki) :key)
                    :server-name (lambda (name)
                                   (push name (car ,calls))
                                   (funcall ,answer name ,pairs)))))
     (declare (ignorable ,calls ,pairs))
     (unwind-protect (progn ,@body)
       (tls:free-config ,config)
       (loop for (nil chain key) in ,pairs
             do (tls:free-certificate-chain chain) (tls:free-private-key key)))))

(defun %by-name (name pairs)
  "A server-name answer: the chain and key for NAME from PAIRS, or NIL for any other name."
  (let ((pair (assoc name pairs :test #'string=)))
    (if pair (values (second pair) (third pair)) nil)))

(defun %connect (server-config client-config hostname)
  "Handshake a new client engine under CLIENT-CONFIG asking for HOSTNAME with a new server
engine under SERVER-CONFIG. Returns the DER of the leaf the client received, or the condition
the first failing side signalled. When the server failed first, the second value is the
condition the client's next ENGINE-HANDSHAKE signals once it has read what the server sent, or
NIL if the client was not told."
  (let ((client (tls:make-engine client-config :hostname hostname))
        (server (tls:make-engine server-config)))
    (unwind-protect
         (handler-case (progn (handshake client server)
                              (values (tls:engine-peer-certificate-der client) nil))
           (error (e)
             (move server client)
             (values e (handler-case (progn (tls:engine-handshake client) nil)
                         (error (e2) e2)))))
      (tls:free-engine client)
      (tls:free-engine server))))

(test a-server-name-function-chooses-the-certificate-for-each-name
  "Clients asking for a.test and b.test each get that name's certificate, checked by the leaf's
DER, and the function sees each name as the client sent it."
  (%with-sni-config (config calls pairs #'%by-name)
    (let ((trusting (client-config)))
      (unwind-protect
           (dolist (name '("a.test" "b.test"))
             (let ((received (%connect config trusting name))
                   (expected (tls:certificate-chain-der (second (assoc name pairs :test #'string=)))))
               (is (equalp expected received) "~A: received ~A" name received)))
        (tls:free-config trusting)))
    (is (equal '("b.test" "a.test") (car calls)) "the function was given ~S" (car calls))))

(test a-hello-retry-request-does-not-call-the-server-name-function-twice
  "The server accepts only secp384r1 for key exchange, and the mbedTLS client's first key share is
x25519, so the server answers the first ClientHello with a HelloRetryRequest and mbedTLS runs the
SNI callback again for the second one. The function is still called once, and the client still
gets a.test's certificate."
  (%with-sni-config (config calls pairs #'%by-name)
    ;; mbedtls_ssl_conf_groups keeps the pointer, so the list lives as long as the config.
    (let ((groups (cffi:foreign-alloc :uint16 :initial-contents '(#x0018 0)))
          (trusting (client-config)))
      (unwind-protect
           (progn
             (cffi:foreign-funcall "mbedtls_ssl_conf_groups"
                                   :pointer (aion/tls::%pointer config) :pointer groups :void)
             (let ((received (%connect config trusting "a.test")))
               (is (equalp (tls:certificate-chain-der (second (assoc "a.test" pairs :test #'string=)))
                           received)
                   "received ~A" received)))
        (tls:free-config trusting)
        (cffi:foreign-free groups)))
    (is (equal '("a.test") (car calls)) "the function was given ~S" (car calls))))

(defun %leaf-der-of-pem (pem)
  (let ((chain (tls:make-certificate-chain pem)))
    (unwind-protect (tls:certificate-chain-der chain) (tls:free-certificate-chain chain))))

(defun %accept-any (chain hostname)
  (declare (ignore chain hostname))
  t)

(test a-client-that-sends-no-name-gets-the-default-and-the-function-is-not-called
  "A client connecting by IP address sends no SNI (RFC 6066 allows only host names), so the
server presents the certificate its config was made with."
  (%with-sni-config (config calls pairs #'%by-name)
    (let ((accepting (tls:make-verifying-client-config #'%accept-any)))
      (unwind-protect
           (is (equalp (%leaf-der-of-pem (getf (pki) :cert-pem))
                       (%connect config accepting "127.0.0.1")))
        (tls:free-config accepting)))
    (is (null (car calls)) "the function was called with ~S" (car calls))))

(test a-name-the-function-answers-nil-for-gets-the-default
  (%with-sni-config (config calls pairs #'%by-name)
    (let ((accepting (tls:make-verifying-client-config #'%accept-any)))
      (unwind-protect
           (is (equalp (%leaf-der-of-pem (getf (pki) :cert-pem))
                       (%connect config accepting "c.test")))
        (tls:free-config accepting)))
    (is (equal '("c.test") (car calls)))))

(test a-name-the-function-refuses-ends-the-handshake-with-unrecognized-name
  "Both directions: the server reports MBEDTLS_ERR_SSL_UNRECOGNIZED_NAME, and the client is told
by an alert rather than left waiting."
  (%with-sni-config (config calls pairs (lambda (name pairs)
                                          (declare (ignore pairs))
                                          (if (string= name "c.test") :refuse nil)))
    (let ((accepting (tls:make-verifying-client-config #'%accept-any))
          (client nil) (server nil))
      (unwind-protect
           (progn
             (setf client (tls:make-engine accepting :hostname "c.test")
                   server (tls:make-engine config))
             (is (eq :want-read (tls:engine-handshake client)))
             (move client server)
             (let ((e (handler-case (progn (tls:engine-handshake server) nil) (tls:tls-error (e) e))))
               (is (and e (= (- #x7800) (tls:tls-error-code e))) "the server signalled ~A" e))
             (move server client)
             (let ((e (handler-case (progn (tls:engine-handshake client) nil) (tls:tls-error (e) e))))
               (is (typep e 'tls:tls-error) "the client was not told; it got ~A" e)))
        (when client (tls:free-engine client))
        (when server (tls:free-engine server))
        (tls:free-config accepting)))))

(define-condition %test-name-refusal (error) ())

(test a-condition-the-server-name-function-signals-reaches-the-caller-of-the-handshake
  (%with-sni-config (config calls pairs (lambda (name pairs)
                                          (declare (ignore name pairs))
                                          (error '%test-name-refusal)))
    (let ((trusting (client-config)))
      (unwind-protect
           (multiple-value-bind (failure told) (%connect config trusting "a.test")
             (is (typep failure '%test-name-refusal) "the first failure was ~A" failure)
             (is (typep told 'tls:tls-error) "the client was not told; it got ~A" told))
        (tls:free-config trusting)))))

(test a-server-name-function-that-returns-something-else-ends-the-handshake
  (%with-sni-config (config calls pairs (lambda (name pairs)
                                          (declare (ignore name pairs))
                                          :default))
    (let ((trusting (client-config)))
      (unwind-protect
           (is (typep (%connect config trusting "a.test") 'simple-error))
        (tls:free-config trusting)))))

(test a-server-name-that-is-not-a-function-is-refused
  (let ((chain (tls:make-certificate-chain (getf (pki) :cert-pem))))
    (unwind-protect
         (dolist (bad (list t :refuse "a.test"))
           (signals error (tls:make-server-config chain (getf (pki) :key) :server-name bad)))
      (tls:free-certificate-chain chain))))
