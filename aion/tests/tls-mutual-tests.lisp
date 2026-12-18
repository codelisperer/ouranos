;;;; tls-mutual-tests.lisp --- aion/tls: a server that requires a client certificate (#1452).
;;;;
;;;; Same rules as tls-tests.lisp: every key, certificate and CRL is made here, in memory, for
;;;; this run, by the mbedTLS under test, and every refusal has a success beside it that differs
;;;; in one thing.
;;;;
;;;; THE CRLs ARE WRITTEN OUT BY HAND. mbedTLS parses CRLs but cannot write one, so
;;;; %ISSUE-CRL below encodes RFC 5280's CertificateList in DER and signs it with the CA's key
;;;; through mbedtls_pk_sign. The issuer name is copied from the CA certificate's own DER rather
;;;; than re-encoded, because mbedTLS matches a CRL to its CA by comparing those octets.

(in-package #:aion/tls/tests)

(in-suite tls)

;;; --- the client side of the PKI ------------------------------------------------------

(defvar *client-pki* nil)

(defun client-pki ()
  "A plist: :ca-key :ca-pem for the CA that issues client certificates; :key and :cert-pem for a
client certificate it issued, with serial #(1 2 3 4 5); :other-key :other-pem for a CA the
server does not trust."
  (or *client-pki*
      (setf *client-pki*
            (let* ((ca-key (tls:generate-private-key))
                   (ca-pem (tls:issue-certificate :subject "CN=aion/tls client CA" :subject-key ca-key :ca t))
                   (other-key (tls:generate-private-key))
                   (other-pem (tls:issue-certificate :subject "CN=aion/tls other client CA"
                                                     :subject-key other-key :ca t))
                   (key (tls:generate-private-key))
                   (cert-pem (tls:issue-certificate :subject "CN=client one,O=aion tests" :subject-key key
                                                    :issuer "CN=aion/tls client CA" :issuer-key ca-key
                                                    :serial #(1 2 3 4 5))))
              (list :ca-key ca-key :ca-pem ca-pem :other-key other-key :other-pem other-pem
                    :key key :cert-pem cert-pem)))))

(defun client-certificate (&rest keys &key (subject "CN=client two") (issuer "CN=aion/tls client CA")
                                          (issuer-key (getf (client-pki) :ca-key)) &allow-other-keys)
  "A new key and a certificate for it, issued by ISSUER with ISSUER-KEY (the client CA by default),
as two values. KEYS go to ISSUE-CERTIFICATE."
  (let ((key (tls:generate-private-key))
        (rest (loop for (k v) on keys by #'cddr
                    unless (member k '(:subject :issuer :issuer-key)) append (list k v))))
    (values key (apply #'tls:issue-certificate :subject subject :subject-key key
                       :issuer issuer :issuer-key issuer-key rest))))

(defun mutual-server-config (&rest keys)
  "A server config for the server certificate of PKI that requires a client certificate from the
client CA. KEYS go to MAKE-SERVER-CONFIG."
  (apply #'tls:make-server-config (tls:make-certificate-chain (getf (pki) :cert-pem)) (getf (pki) :key)
         :client-ca (tls:make-certificate-chain (getf (client-pki) :ca-pem))
         keys))

(defun mutual-client-config (&optional (cert-pem (getf (client-pki) :cert-pem))
                                       (key (getf (client-pki) :key)))
  "A client config trusting the server's CA that presents CERT-PEM with KEY, or no certificate when
CERT-PEM is NIL."
  (if cert-pem
      (tls:make-client-config (tls:make-certificate-chain (getf (pki) :ca-pem))
                              :own-chain (tls:make-certificate-chain cert-pem) :own-key key)
      (client-config)))

(defmacro with-mutual-engines ((client server client-config server-config) &body body)
  `(let* ((,client (tls:make-engine ,client-config :hostname "localhost"))
          (,server (tls:make-engine ,server-config)))
     (unwind-protect (progn ,@body)
       (tls:free-engine ,client)
       (tls:free-engine ,server))))

(defun refused-on-both-ends (client server)
  "Run the handshake between CLIENT and SERVER, expecting the server to refuse the client.
Returns two values: the condition the server's ENGINE-HANDSHAKE signalled (NIL if the handshake
finished without one), and what the client got when it then tried to read: a condition, or the
octets it read. Only the server's failures are caught here. A failure on the client's side
before the server has refused goes to the test, which then fails, because it would mean the
client gave up first and the server's refusal was never tested."
  (let ((server-error
          (loop repeat 50
                do (let ((c (tls:engine-handshake client)))
                     (move client server)
                     (let ((s (handler-case (tls:engine-handshake server)
                                (error (e) (return e)))))
                       (move server client)
                       (when (and (eq c :done) (eq s :done)) (return nil))))
                finally (error "the handshake did not finish in 50 rounds"))))
    ;; The alert the server wrote when it refused is still in its output.
    (move server client)
    (values server-error
            (handler-case (progn (when (eq (tls:engine-handshake client) :done)
                                   (tls:engine-read client)))
              (tls:tls-error (e) e)))))

(defun der-of (pem) (tls:certificate-chain-der (tls:make-certificate-chain pem)))

;;; --- DER, for writing CRLs -----------------------------------------------------------

(defun der (tag &rest contents)
  "A DER TLV: TAG, the definite length of CONTENTS (octet vectors, concatenated), and them."
  (let* ((body (apply #'concatenate '(vector (unsigned-byte 8)) contents))
         (n (length body))
         (length (if (< n 128)
                     (list n)
                     (let ((octets (loop for v = n then (ash v -8) while (plusp v)
                                         collect (logand v #xff))))
                       (cons (logior #x80 (length octets)) (reverse octets))))))
    (concatenate '(vector (unsigned-byte 8)) (list tag) length body)))

(defun der-elements (octets &key (start 0) (end (length octets)))
  "The TLVs from START to END of OCTETS, as a list of (start . end) pairs, each covering the
whole TLV."
  (loop with i = start
        while (< i end)
        collect (let* ((first (aref octets (1+ i)))
                       (header (if (< first 128) 2 (+ 2 (logand first #x7f))))
                       (n (if (< first 128)
                              first
                              (loop with v = 0
                                    for k from 0 below (logand first #x7f)
                                    do (setf v (+ (ash v 8) (aref octets (+ i 2 k))))
                                    finally (return v))))
                       (tlv-end (+ i header n)))
                  (prog1 (list i (+ i header) tlv-end) (setf i tlv-end)))))

(defun certificate-subject-der (der)
  "The subject Name of the certificate DER, as its own DER TLV."
  (destructuring-bind (start content end) (first (der-elements der))
    (declare (ignore start end))
    (let* ((tbs (first (der-elements der :start content)))
           (fields (der-elements der :start (second tbs) :end (third tbs)))
           ;; version [0], serial, signature algorithm, issuer, validity, subject.
           (subject (sixth fields)))
      (subseq der (first subject) (third subject)))))

(defun utc-time (universal-time)
  (multiple-value-bind (s mi h d mo y) (decode-universal-time universal-time 0)
    (der #x17 (octets (format nil "~2,'0D~2,'0D~2,'0D~2,'0D~2,'0D~2,'0DZ" (mod y 100) mo d h mi s)))))

(defparameter +ecdsa-with-sha256+
  (der #x30 (der #x06 #(#x2A #x86 #x48 #xCE #x3D #x04 #x03 #x02)))
  "AlgorithmIdentifier for ecdsa-with-SHA256 (RFC 5758), with no parameters.")

(cffi:defcfun ("psa_hash_compute" %psa-hash-compute) :int
  (alg :uint32) (input :pointer) (input-length :size) (hash :pointer) (hash-size :size)
  (hash-length :pointer))
(cffi:defcfun ("mbedtls_pk_sign" %pk-sign) :int
  (pk :pointer) (md :int) (hash :pointer) (hash-length :size) (sig :pointer) (sig-size :size)
  (sig-length :pointer))

(defun sign-sha256 (key octets)
  "An ECDSA signature by KEY over the SHA-256 of OCTETS, DER-encoded as X.509 carries it."
  (cffi:with-foreign-objects ((in :unsigned-char (max 1 (length octets)))
                              (hash :unsigned-char 32) (hash-length :size)
                              (sig :unsigned-char 256) (sig-length :size))
    (dotimes (i (length octets)) (setf (cffi:mem-aref in :unsigned-char i) (aref octets i)))
    ;; PSA_ALG_SHA_256 and MBEDTLS_MD_SHA256.
    (assert (zerop (%psa-hash-compute #x02000009 in (length octets) hash 32 hash-length)))
    (assert (zerop (%pk-sign (aion/tls::%pointer key) #x09 hash 32 sig 256 sig-length)))
    (aion/tls::%foreign-octets sig (cffi:mem-ref sig-length :size))))

(defun issue-crl (ca-pem ca-key serials &key (this-update (- (get-universal-time) 3600))
                                             (next-update (+ (get-universal-time) 86400)))
  "A DER CRL signed by CA-KEY for the CA certificate CA-PEM, listing SERIALS (each the octets of
a certificate's serial, as CERTIFICATE-SERIAL returns them) as revoked."
  (let ((tbs (der #x30
                  +ecdsa-with-sha256+
                  (certificate-subject-der (der-of ca-pem))
                  (utc-time this-update)
                  (utc-time next-update)
                  (apply #'der #x30
                         (mapcar (lambda (serial) (der #x30 (der #x02 serial) (utc-time this-update)))
                                 serials)))))
    (der #x30 tbs +ecdsa-with-sha256+
         (der #x03 #(0) (sign-sha256 ca-key tbs)))))

;;; --- tests ---------------------------------------------------------------------------

(define-condition not-this-client (error) ()
  (:documentation "What the server's function signals in THE-SERVER-S-FUNCTION-REFUSING-REFUSES-THE-CLIENT."))

(test a-client-with-a-certificate-from-the-client-ca-connects-and-the-server-sees-who-it-is
  (let ((seen '()))
    (with-mutual-engines (c s (mutual-client-config)
                          (mutual-server-config
                           :verify-client (lambda (chain)
                                            (push (list (tls:certificate-subject (first chain))
                                                        (tls:certificate-serial (first chain)))
                                                  seen)
                                            t)))
      (is (eq t (handshake c s)))
      (tls:engine-write c (octets "hello"))
      (move c s)
      (is (equal "hello" (text (tls:engine-read s))) "application data flows once accepted")
      (let ((chain (tls:engine-peer-certificate-chain-der s)))
        (is (= 1 (length chain)) "the server engine reports the client's chain")
        (is (equalp (der-of (getf (client-pki) :cert-pem)) (first chain))
            "and it is the certificate the client presented, octet for octet")
        (is (equal "CN=client one, O=aion tests" (tls:certificate-subject (first chain))))
        (is (equalp #(1 2 3 4 5) (tls:certificate-serial (first chain)))))
      (is (equalp '(("CN=client one, O=aion tests" #(1 2 3 4 5))) seen)
          "the server's function was called once, with the client's chain: ~S" seen))))

(test a-client-presenting-no-certificate-is-refused
  (with-mutual-engines (c s (mutual-client-config nil) (mutual-server-config))
    (multiple-value-bind (server-error client-result) (refused-on-both-ends c s)
      (is (typep server-error 'tls:tls-verify-error) "the server refuses, got ~S" server-error)
      (is (typep client-result 'tls:tls-error) "and the client is told, got ~S" client-result))))

(defun check-refused (cert-pem key what)
  (with-mutual-engines (c s (mutual-client-config cert-pem key) (mutual-server-config))
    (multiple-value-bind (server-error client-result) (refused-on-both-ends c s)
      (is (typep server-error 'tls:tls-verify-error)
          "the server refuses a client certificate that is ~A, got ~S" what server-error)
      (is (typep client-result 'tls:tls-error)
          "and the client is told, rather than reading data, got ~S" client-result))))

(test a-self-signed-client-certificate-is-refused
  (let* ((key (tls:generate-private-key))
         (pem (tls:issue-certificate :subject "CN=client one,O=aion tests" :subject-key key)))
    (check-refused pem key "self-signed")))

(test a-client-certificate-from-another-ca-is-refused
  (multiple-value-bind (key pem) (client-certificate :issuer "CN=aion/tls other client CA"
                                                     :issuer-key (getf (client-pki) :other-key))
    (check-refused pem key "from a CA the server does not trust")))

(test an-expired-client-certificate-is-refused
  (multiple-value-bind (key pem) (client-certificate :not-before (- (get-universal-time) (* 10 86400))
                                                     :not-after (- (get-universal-time) 86400))
    (check-refused pem key "expired")))

(test a-client-certificate-that-allows-only-server-auth-is-refused
  (multiple-value-bind (key pem) (client-certificate :extended-key-usage '(:server-auth))
    (check-refused pem key "for server authentication only"))
  ;; Control: the same, allowing client authentication, connects.
  (multiple-value-bind (key pem) (client-certificate :extended-key-usage '(:client-auth))
    (with-mutual-engines (c s (mutual-client-config pem key) (mutual-server-config))
      (is (eq t (handshake c s))))))

(test a-revoked-client-certificate-is-refused-and-one-not-on-the-crl-is-not
  (multiple-value-bind (key pem) (client-certificate :serial #(7 7 7))
    (let ((serial (tls:certificate-serial (der-of pem)))
          (ca-pem (getf (client-pki) :ca-pem))
          (ca-key (getf (client-pki) :ca-key)))
      (is (equalp #(7 7 7) serial))
      ;; Control first: a CRL from the same CA that lists another serial changes nothing.
      (with-mutual-engines (c s (mutual-client-config pem key)
                            (mutual-server-config :client-crl (issue-crl ca-pem ca-key (list #(9 9 9)))))
        (is (eq t (handshake c s)) "a certificate not on the CRL connects"))
      (with-mutual-engines (c s (mutual-client-config pem key)
                            (mutual-server-config :client-crl (issue-crl ca-pem ca-key (list serial))))
        (multiple-value-bind (server-error client-result) (refused-on-both-ends c s)
          (is (typep server-error 'tls:tls-verify-error) "the server refuses it, got ~S" server-error)
          (is (and (typep server-error 'tls:tls-verify-error)
                   (search "revoked" (tls:tls-error-description server-error)))
              "and says it was revoked: ~A" server-error)
          (is (typep client-result 'tls:tls-error) "and the client is told, got ~S" client-result))))))

(test the-server-s-function-refusing-refuses-the-client
  (with-mutual-engines (c s (mutual-client-config) (mutual-server-config :verify-client (constantly nil)))
    (multiple-value-bind (server-error client-result) (refused-on-both-ends c s)
      (is (typep server-error 'tls:tls-verify-error) "NIL from the function is a verify error, got ~S"
          server-error)
      ;; The function runs after mbedTLS has finished the handshake, so the alert telling the
      ;; client is aion/tls's own. Without it the client reads nothing and waits.
      (is (typep client-result 'tls:tls-error)
          "and the client is told, rather than reading nothing, got ~S" client-result))
    ;; Nothing is read or written after the refusal.
    (tls:engine-take-output s)
    (move c s)
    (signals tls:tls-error (tls:engine-read s))
    (signals tls:tls-error (tls:engine-write s (octets "no")))
    (is (zerop (length (tls:engine-take-output s))) "and the server wrote nothing to the client"))
  (with-mutual-engines (c s (mutual-client-config)
                        (mutual-server-config :verify-client (lambda (chain)
                                                               (declare (ignore chain))
                                                               (error 'not-this-client))))
    (multiple-value-bind (server-error client-result) (refused-on-both-ends c s)
      (is (typep server-error 'not-this-client) "the function's own condition, got ~S" server-error)
      (is (typep client-result 'tls:tls-error) "and the client is told, got ~S" client-result))))

(test a-server-without-client-ca-asks-for-no-certificate
  (with-mutual-engines (c s (mutual-client-config) (server-config))
    (is (eq t (handshake c s)) "a client that has a certificate still connects")
    (is (null (tls:engine-peer-certificate-chain-der s)) "and did not send it")))

(test the-constructors-refuse-incomplete-or-mismatched-arguments
  (let ((chain (tls:make-certificate-chain (getf (pki) :cert-pem)))
        (key (getf (pki) :key))
        (client-chain (tls:make-certificate-chain (getf (client-pki) :cert-pem)))
        (trusted (tls:make-certificate-chain (getf (pki) :ca-pem))))
    (signals error (tls:make-server-config chain key :verify-client (constantly t)))
    (signals error (tls:make-server-config chain key
                                           :client-crl (issue-crl (getf (client-pki) :ca-pem)
                                                                  (getf (client-pki) :ca-key) '())))
    (signals error (tls:make-server-config chain key :client-ca trusted :verify-client t))
    (signals error (tls:make-client-config trusted :own-chain client-chain))
    (signals error (tls:make-client-config trusted :own-key (getf (client-pki) :key)))
    (signals error (tls:make-client-config trusted :own-chain client-chain :own-key key))
    ;; A verifying client cannot present a certificate at all, even a matching one: its verifier
    ;; runs only after the certificate would have been sent.
    (signals error (tls:make-verifying-client-config (constantly t) :own-chain client-chain
                                                     :own-key (getf (client-pki) :key)))
    ;; Controls: the same arguments, complete and matching, are accepted.
    (is (typep (tls:make-client-config trusted :own-chain client-chain :own-key (getf (client-pki) :key))
               'tls:config))
    (is (typep (tls:make-server-config chain key :client-ca trusted :verify-client (constantly t))
               'tls:config))))

(test issue-certificate-writes-extended-key-usage-only-when-asked
  (let ((key (tls:generate-private-key)))
    (flet ((usages (&rest eku)
             (let ((der (der-of (apply #'tls:issue-certificate :subject "CN=eku" :subject-key key
                                       (and eku (list :extended-key-usage eku))))))
               (list (tls:certificate-allows-usage-p der :server-auth)
                     (tls:certificate-allows-usage-p der :client-auth)))))
      (is (equal '(t t) (usages)) "no extension allows both")
      (is (equal '(nil t) (usages :client-auth)))
      (is (equal '(t nil) (usages :server-auth)))
      (is (equal '(t t) (usages :server-auth :client-auth))))
    (signals error (tls:issue-certificate :subject "CN=eku" :subject-key key
                                          :extended-key-usage '(:code-signing)))))

(test certificate-subject-reads-a-subject-longer-than-1024-characters
  "A client certificate's subject can be any length, for example through many attributes.
CERTIFICATE-SUBJECT read it into a fixed buffer of 1024 octets and signalled for a longer one,
which made hyperion's server close a client it had verified (#125's review). The short subject
beside it is the control."
  (let ((key (tls:generate-private-key)))
    (unwind-protect
         (flet ((subject-of (subject)
                  (tls:certificate-subject
                   (der-of (tls:issue-certificate :subject subject :subject-key key)))))
           ;; Five different attributes, because mbedTLS's certificate writer keeps one value
           ;; for each attribute type. Each value is 210 characters, under mbedTLS's limit of
           ;; 256 for one value.
           (let* ((parts (loop for name in '("CN" "O" "OU" "L" "ST")
                               for letter across "coulst"
                               collect (format nil "~A=~A" name (make-string 210 :initial-element letter))))
                  (written (format nil "~{~A~^,~}" parts))
                  (expected (format nil "~{~A~^, ~}" parts)))
             (is (< 1024 (length expected)) "the subject is ~D characters" (length expected))
             (is (equal expected (subject-of written)))
             (is (equal "CN=short, O=aion tests" (subject-of "CN=short,O=aion tests"))
                 "control: a short subject")))
      (tls:free-private-key key))))

;;; --- serials in DER's shortest form (#1519) ----------------------------------------------
;;;
;;; ISSUE-CERTIFICATE once kept a leading zero octet in about one serial in 256, and OpenSSL
;;; refuses to load such a certificate while mbedTLS reads it. The default serial's octets come
;;; through TLS::*%SERIAL-SOURCE*, so these tests give it the first octets that need fixing on
;;; every run.

(defun %der-minimal-positive-p (serial)
  "Whether SERIAL, the content octets of a DER INTEGER, is a positive number in the fewest
octets: a zero first octet only before an octet with its top bit set, and no top bit set in the
first octet."
  (and (plusp (length serial))
       (if (zerop (aref serial 0))
           (and (> (length serial) 1) (logbitp 7 (aref serial 1)))
           (not (logbitp 7 (aref serial 0))))))

(defun %fixed-octets (first)
  "Sixteen octets: FIRST, then #x11 for the rest."
  (let ((octets (make-array 16 :element-type '(unsigned-byte 8) :initial-element #x11)))
    (replace octets first)
    octets))

(defun %self-signed (&rest keys)
  "The PEM of a self-signed CA certificate issued with KEYS."
  (let ((key (tls:generate-private-key)))
    (unwind-protect
         (apply #'tls:issue-certificate :subject "CN=serial test" :subject-key key :ca t keys)
      (tls:free-private-key key))))

(defun %serial-from-source (first)
  "The serial of a certificate issued with no :SERIAL while the random octets start with FIRST."
  (let ((tls::*%serial-source* (lambda (n) (assert (= n 16)) (%fixed-octets first))))
    (tls:certificate-serial (der-of (%self-signed)))))

(defparameter +first-octets-that-needed-fixing+
  '((#x00 #x01) (#x00 #x00) (#x80 #x01) (#x80 #x80) (#xff #xff) (#xc0 #x00) (#x3f #x01) (#x7f #x00))
  "The first two random octets of a default serial. Before #1519, the first four gave a serial
with a leading zero octet that DER does not allow.")

(test a-default-serial-is-in-der-s-shortest-form-whatever-the-random-octets-are
  (dolist (first +first-octets-that-needed-fixing+)
    (let ((serial (%serial-from-source first)))
      (is (%der-minimal-positive-p serial)
          "random octets starting ~{~2,'0X~^ ~} gave serial ~{~2,'0X~^ ~}"
          first (coerce serial 'list))
      (is (= 16 (length serial)) "the serial is 16 octets, got ~D" (length serial))
      (is (<= #x40 (aref serial 0) #x7f) "the first octet is between #x40 and #x7F, got ~2,'0X"
          (aref serial 0))
      ;; Provenance: the octets after the first are the source's, so the serial came from it.
      (is (equalp (subseq (%fixed-octets first) 1) (subseq serial 1))
          "the serial after its first octet is the random octets after theirs"))))

(test a-given-serial-is-written-in-der-s-shortest-form
  (flet ((serial-for (octets) (tls:certificate-serial (der-of (%self-signed :serial octets)))))
    (is (equalp #(1 2 3 4 5) (serial-for #(1 2 3 4 5)))
        "control: a serial already in that form is kept")
    (is (equalp #(1 2) (serial-for #(0 1 2))) "a needless leading zero octet is dropped")
    (is (equalp #(1 2) (serial-for #(0 0 0 1 2))) "and so are several")
    (is (equalp #(0 #x80 1) (serial-for #(#x80 1)))
        "a first octet with its top bit set gets a zero before it")
    (is (equalp #(0 #x80 1) (serial-for #(0 0 #x80 1))) "and only the one zero octet it needs")
    (is (equalp (make-array 20 :initial-element #x7f)
                (serial-for (make-array 20 :element-type '(unsigned-byte 8) :initial-element #x7f)))
        "control: 20 octets are allowed")
    (signals error (%self-signed :serial #(0 0)))
    (signals error (%self-signed :serial (make-array 20 :element-type '(unsigned-byte 8)
                                                         :initial-element #x80)))))

(defun %openssl ()
  "\"openssl\" when that program runs on this machine, else NIL."
  (handler-case
      (progn (uiop:run-program '("openssl" "version") :output nil :error-output nil) "openssl")
    (error () nil)))

(defun %openssl-reads-der-p (der)
  "Whether `openssl x509` loads the certificate DER, and what it printed."
  (uiop:with-temporary-file (:stream out :pathname path :type "der" :direction :output
                             :element-type '(unsigned-byte 8))
    (write-sequence der out)
    :close-stream
    (multiple-value-bind (output error-output code)
        (uiop:run-program (list "openssl" "x509" "-inform" "DER" "-noout" "-serial"
                                "-in" (uiop:native-namestring path))
                          :output :string :error-output :string :ignore-error-status t)
      (values (eql 0 code) (concatenate 'string output error-output)))))

(test openssl-loads-certificates-whose-random-serial-needed-fixing
  "OpenSSL is the reader that refused these certificates, so ask it. The control takes a
certificate it loads and puts a needless zero octet into its serial, in place of the serial's
first octet so that no length changes, and checks that OpenSSL refuses that: this check can see
the failure #1519 is about. OpenSSL does not check the signature when it only loads the
certificate, so the change to the signed octets does not matter here."
  (if (null (%openssl))
      (skip "openssl is not on this machine, so only the encoding was checked")
      (progn
        (dolist (first +first-octets-that-needed-fixing+)
          (let ((tls::*%serial-source* (lambda (n) (declare (ignore n)) (%fixed-octets first))))
            (multiple-value-bind (ok said) (%openssl-reads-der-p (der-of (%self-signed)))
              (is (eq t ok) "openssl loads the certificate from random octets ~{~2,'0X~^ ~}: ~A"
                  first said))))
        (let* ((serial (%fixed-octets '(#x11 #x01)))
               (der (copy-seq (der-of (%self-signed :serial serial))))
               (at (search serial der)))
          (is (eq t (%openssl-reads-der-p der)) "control: openssl loads the certificate as issued")
          (is (integerp at) "the serial's octets are found in the certificate")
          (when at
            (setf (aref der at) 0)
            (multiple-value-bind (ok said) (%openssl-reads-der-p der)
              (is (not ok) "openssl refuses the serial 00 01 11 ..., which DER does not allow: ~A"
                  said)))))))
