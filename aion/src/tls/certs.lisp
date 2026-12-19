;;;; certs.lisp --- errors, private keys and certificate chains.
;;;;
;;;; Keys and certificates are read FROM OCTETS, not from paths inside C. The caller reads the
;;;; file, so what was loaded is exactly the bytes the caller holds, and a server can report
;;;; the path, a hash of those bytes and the certificate's fingerprint (#125, section 7).
;;;;
;;;; OWNERSHIP IS EXPLICIT. Each object owns one mbedTLS context and frees it in its FREE-
;;;; function, which is idempotent. There are no finalizers: a config holds pointers into the
;;;; chain and key it was given, so freeing either behind its back from the GC would leave the
;;;; config pointing at freed memory. A config keeps its chain and key reachable instead.

(in-package #:aion/tls)

;;; --- errors ------------------------------------------------------------------------

(define-condition tls-error (error)
  ((code :initarg :code :reader tls-error-code)
   (operation :initarg :operation :reader tls-error-operation)
   (description :initarg :description :reader tls-error-description))
  (:report (lambda (c stream)
             (format stream "~A failed: ~A (mbedTLS error -0x~4,'0X)"
                     (tls-error-operation c) (tls-error-description c)
                     (- (tls-error-code c)))))
  (:documentation "An mbedTLS function returned an error. CODE is its negative return value;
DESCRIPTION is mbedtls_strerror's text for it."))

(define-condition tls-truncated (tls-error)
  ()
  (:report (lambda (c stream)
             (declare (ignore c))
             (format stream "the TLS connection ended without close_notify, so the data read so far may be incomplete")))
  (:documentation "The transport under a TLS-STREAM reached end of file before the peer sent
close_notify. The data read so far may have been cut short by an attacker or a dropped
connection, so it is not reported as an ordinary end of file.

Signalled with a TREAT-AS-END-OF-FILE restart. A caller whose protocol frames its own
messages, so that it can tell a complete message from a partial one, may invoke it:

    (handler-bind ((aion/tls:tls-truncated #'aion/tls:treat-as-end-of-file))
      (read-reply stream))"))

(defun treat-as-end-of-file (&optional condition)
  "Invoke the TREAT-AS-END-OF-FILE restart of CONDITION (a TLS-TRUNCATED), so the read that
signalled it returns end of file. Usable directly as a HANDLER-BIND handler."
  (let ((r (find-restart 'treat-as-end-of-file condition)))
    (when r (invoke-restart r))))

(define-condition tls-verify-error (tls-error)
  ((flags :initarg :flags :reader tls-verify-error-flags))
  (:report (lambda (c stream)
             (format stream "~A failed: the peer's certificate did not verify: ~A"
                     (tls-error-operation c) (tls-error-description c))))
  (:documentation "The handshake failed because the peer's certificate chain did not verify.
FLAGS are mbedTLS's verification flags; DESCRIPTION is mbedtls_x509_crt_verify_info's text."))

(define-condition unsupported-private-key (tls-error)
  ()
  (:report (lambda (c stream)
             (declare (ignore c))
             (write-string
              (concatenate
               'string
               "PKCS#8 RSA keys aren't supported by mbedTLS 4.1.1; convert with openssl rsa "
               "-traditional (#914). The key is an RSA key in PKCS#8 form (a PEM file beginning "
               "-----BEGIN PRIVATE KEY-----). Convert it with: openssl rsa -in KEY -traditional "
               "-out KEY-PKCS1, which writes the same key as -----BEGIN RSA PRIVATE KEY-----.")
              stream)))
  (:documentation "KEY cannot be checked against its certificate, because it is an RSA key in
PKCS#8 form and mbedtls_pk_check_pair in mbedTLS 4.1.1 (TF-PSA-Crypto 1.1.1) returns
PSA_ERROR_INVALID_ARGUMENT for every such key, whether or not it is the certificate's (#914). The
same key in PKCS#1 form works, and so does an EC key in either form. TF-PSA-Crypto commit
841da2ad fixes this upstream; when a release carrying it is pinned, this restriction goes."))

(defparameter +pkcs8-rsa-check-status+ -135
  "What mbedtls_pk_check_pair returns for an RSA key in PKCS#8 form in mbedTLS 4.1.1:
PSA_ERROR_INVALID_ARGUMENT. Measured on Windows for #914: the matching key in PKCS#8 form gives
-135, the same key in PKCS#1 form gives 0, and a key that does not match (PKCS#1 RSA, or EC) gives
-16128, MBEDTLS_ERR_PK_TYPE_MISMATCH. A PKCS#8 RSA key that does not match also gives -135.")

(defparameter +psa-status-names+
  '((-132 . "PSA_ERROR_GENERIC_ERROR") (-133 . "PSA_ERROR_NOT_PERMITTED")
    (-134 . "PSA_ERROR_NOT_SUPPORTED") (-135 . "PSA_ERROR_INVALID_ARGUMENT")
    (-136 . "PSA_ERROR_INVALID_HANDLE") (-137 . "PSA_ERROR_BAD_STATE")
    (-138 . "PSA_ERROR_BUFFER_TOO_SMALL") (-139 . "PSA_ERROR_ALREADY_EXISTS")
    (-140 . "PSA_ERROR_DOES_NOT_EXIST") (-141 . "PSA_ERROR_INSUFFICIENT_MEMORY")
    (-142 . "PSA_ERROR_INSUFFICIENT_STORAGE") (-143 . "PSA_ERROR_INSUFFICIENT_DATA")
    (-144 . "PSA_ERROR_SERVICE_FAILURE") (-145 . "PSA_ERROR_COMMUNICATION_FAILURE")
    (-146 . "PSA_ERROR_STORAGE_FAILURE") (-147 . "PSA_ERROR_HARDWARE_FAILURE")
    (-148 . "PSA_ERROR_INSUFFICIENT_ENTROPY") (-149 . "PSA_ERROR_INVALID_SIGNATURE")
    (-150 . "PSA_ERROR_INVALID_PADDING") (-151 . "PSA_ERROR_CORRUPTION_DETECTED")
    (-152 . "PSA_ERROR_DATA_CORRUPT") (-153 . "PSA_ERROR_DATA_INVALID"))
  "PSA status codes, from tf-psa-crypto/include/psa/crypto_values.h in mbedTLS 4.1.1.")

(defun %psa-status-name (code)
  "PSA's name for status CODE, or NIL if CODE is not one of PSA's error statuses."
  (cdr (assoc code +psa-status-names+)))

(defun %strerror (code)
  "A description of the negative return value CODE. PSA statuses are small negative numbers
that mbedtls_strerror does not know and splits into meaningless high and low parts, so they
are named from +PSA-STATUS-NAMES+ instead."
  (or (%psa-status-name code)
      (cffi:with-foreign-object (buf :char 256)
        (%mbedtls-strerror code buf 256)
        (cffi:foreign-string-to-lisp buf))))

(defun %check (code operation)
  "Signal TLS-ERROR unless CODE is 0 or positive. Returns CODE."
  (when (minusp code)
    (error 'tls-error :code code :operation operation :description (%strerror code)))
  code)

;;; --- foreign octets ------------------------------------------------------------------

(defun %pem-p (octets)
  (let ((head "-----BEGIN"))
    (and (>= (length octets) (length head))
         (loop for i below (length head) always (= (aref octets i) (char-code (char head i)))))))

(defmacro %with-foreign-octets ((pointer length octets) &body body)
  "Bind POINTER to a foreign copy of OCTETS and LENGTH to the length to pass with it.

A PEM input gets a terminating NUL, and LENGTH COUNTS IT: mbedTLS's PEM parsers require
exactly that, and a PEM buffer passed without it is read as DER and refused."
  (let ((o (gensym "OCTETS")) (n (gensym "N")) (pem (gensym "PEM")))
    `(let* ((,o (coerce ,octets '(simple-array (unsigned-byte 8) (*))))
            (,pem (%pem-p ,o))
            (,n (length ,o))
            (,length (if ,pem (1+ ,n) ,n)))
       (cffi:with-foreign-object (,pointer :unsigned-char (max 1 ,length))
         (loop for i below ,n do (setf (cffi:mem-aref ,pointer :unsigned-char i) (aref ,o i)))
         (when ,pem (setf (cffi:mem-aref ,pointer :unsigned-char ,n) 0))
         ,@body))))

(defun %foreign-octets (pointer length)
  (let ((v (make-array length :element-type '(unsigned-byte 8))))
    (loop for i below length do (setf (aref v i) (cffi:mem-aref pointer :unsigned-char i)))
    v))

(defun %write-pem (writer operation &optional (size 16384))
  "Call WRITER with a buffer and its size; it fills the buffer with NUL-terminated PEM.
Returns the PEM as octets, without the NUL."
  (cffi:with-foreign-object (buf :unsigned-char size)
    (%check (funcall writer buf size) operation)
    (let ((n (loop for i from 0 below size
                   until (zerop (cffi:mem-aref buf :unsigned-char i))
                   finally (return i))))
      (%foreign-octets buf n))))

;;; --- private keys ------------------------------------------------------------------

(defclass private-key ()
  ((pointer :initarg :pointer :accessor %pointer))
  (:documentation "A private key, in an mbedtls_pk_context this object owns."))

(defun %new-key ()
  (ensure-loaded)
  (let ((p (%pk-new)))
    (when (cffi:null-pointer-p p) (error "aion/tls: out of memory allocating a key"))
    (make-instance 'private-key :pointer p)))

(defun make-private-key (octets &key password)
  "A PRIVATE-KEY parsed from OCTETS, PEM or DER. PASSWORD, a string, decrypts an encrypted key."
  (let ((key (%new-key)))
    (handler-bind ((error (lambda (e) (declare (ignore e)) (free-private-key key))))
      (%with-foreign-octets (p n octets)
        (if password
            (let ((pw (sb-ext:string-to-octets password :external-format :utf-8)))
              (cffi:with-foreign-object (pwp :unsigned-char (max 1 (length pw)))
                (loop for i below (length pw) do (setf (cffi:mem-aref pwp :unsigned-char i) (aref pw i)))
                (%check (%pk-parse-key (%pointer key) p n pwp (length pw)) "mbedtls_pk_parse_key")))
            (%check (%pk-parse-key (%pointer key) p n (cffi:null-pointer) 0) "mbedtls_pk_parse_key"))))
    key))

(defun generate-private-key ()
  "A new ECDSA private key on P-256."
  (let ((key (%new-key)))
    (handler-bind ((error (lambda (e) (declare (ignore e)) (free-private-key key))))
      (%check (%pk-generate-ec-p256 (%pointer key)) "ouranos_tls_pk_generate_ec_p256"))
    key))

(defun private-key-pem (key)
  "KEY written as PEM, as octets."
  (%write-pem (lambda (buf size) (%pk-write-key-pem (%pointer key) buf size))
              "mbedtls_pk_write_key_pem"))

(defun free-private-key (key)
  (let ((p (%pointer key)))
    (when p
      (setf (%pointer key) nil)
      (%pk-free p)))
  (values))

;;; --- certificate chains ----------------------------------------------------------

(defclass certificate-chain ()
  ((pointer :initarg :pointer :accessor %pointer))
  (:documentation "One or more X.509 certificates, in an mbedtls_x509_crt this object owns.
The first is the leaf."))

(defun make-certificate-chain (octets)
  "A CERTIFICATE-CHAIN parsed from OCTETS: one DER certificate, or any number of PEM ones.
The first certificate is the one ENGINE-PEER-CERTIFICATE-DER and CERTIFICATE-CHAIN-DER
report, and, for a server, the one it presents."
  (ensure-loaded)
  (let* ((p (%crt-new))
         (chain (make-instance 'certificate-chain :pointer p)))
    (when (cffi:null-pointer-p p) (error "aion/tls: out of memory allocating a certificate"))
    (handler-bind ((error (lambda (e) (declare (ignore e)) (free-certificate-chain chain))))
      (%with-foreign-octets (buf n octets)
        ;; A positive return is the number of PEM certificates that failed to parse. Any
        ;; failure is a failure: a chain missing an intermediate is not a chain to serve.
        (let ((rc (%x509-crt-parse p buf n)))
          (%check rc "mbedtls_x509_crt_parse")
          (when (plusp rc)
            (error 'tls-error :code 0 :operation "mbedtls_x509_crt_parse"
                              :description (format nil "~D of the certificates did not parse" rc))))))
    chain))

(defun %crt-pointer-der (crt)
  (cffi:with-foreign-object (len :size)
    (let ((p (%crt-der crt len)))
      (%foreign-octets p (cffi:mem-ref len :size)))))

;;; --- a certificate's validity, read from its DER (#125) -----------------------------------
;;;
;;; mbedTLS parses the validity into mbedtls_x509_crt, but that structure's layout depends on
;;; the build, so it is read here from the DER instead. Only the path to the validity is
;;; walked: Certificate SEQUENCE, tbsCertificate SEQUENCE, the optional [0] version, the
;;; serial number, the signature algorithm, the issuer, then validity SEQUENCE { notBefore,
;;; notAfter }, each a UTCTime or a GeneralizedTime (RFC 5280 4.1).

(defun %der-element (der start)
  "The DER element at START in DER: (values TAG CONTENT-START CONTENT-END)."
  (let ((end (length der)))
    (flet ((byte-at (i)
             (if (< i end) (aref der i) (error "aion/tls: the certificate's DER ends early"))))
      (let* ((tag (byte-at start))
             (first (byte-at (1+ start))))
        (if (< first 128)
            (values tag (+ start 2) (+ start 2 first))
            (let ((count (logand first 127)) (length 0))
              (when (or (zerop count) (> count 4))
                (error "aion/tls: the certificate's DER has a length form this reader does not take"))
              (dotimes (i count) (setf length (+ (* length 256) (byte-at (+ start 2 i)))))
              (let ((content (+ start 2 count)))
                (when (> (+ content length) end)
                  (error "aion/tls: the certificate's DER ends early"))
                (values tag content (+ content length)))))))))

(defun %der-time (der tag start end)
  "The universal time of the UTCTime (tag #x17) or GeneralizedTime (#x18) from START to END."
  (let* ((text (map 'string #'code-char (subseq der start end)))
         (digits (string-right-trim "Z" text)))
    (unless (and (char= #\Z (char text (1- (length text))))
                 (every #'digit-char-p digits)
                 (= (length digits) (if (= tag #x17) 12 14)))
      (error "aion/tls: ~S is not a certificate time this reader takes" text))
    (flet ((num (from to) (parse-integer digits :start from :end to)))
      (let* ((long (= tag #x18))
             (year (if long (num 0 4) (let ((yy (num 0 2))) (if (< yy 50) (+ 2000 yy) (+ 1900 yy)))))
             (at (if long 4 2)))
        (encode-universal-time (num (+ at 8) (+ at 10)) (num (+ at 6) (+ at 8))
                               (num (+ at 4) (+ at 6)) (num (+ at 2) (+ at 4))
                               (num at (+ at 2)) year 0)))))

(defun certificate-validity (der)
  "The validity of the certificate in DER octets: (values NOT-BEFORE NOT-AFTER), universal
times. Signals when DER is not a certificate this reader can walk."
  (multiple-value-bind (tag cert-start) (%der-element der 0)
    (unless (= tag #x30) (error "aion/tls: this is not a DER certificate"))
    (multiple-value-bind (tag tbs-start) (%der-element der cert-start)
      (unless (= tag #x30) (error "aion/tls: this is not a DER certificate"))
      (let ((at tbs-start))
        (flet ((skip ()
                 (multiple-value-bind (tag start end) (%der-element der at)
                   (declare (ignore start))
                   (setf at end)
                   tag)))
          ;; The version, [0] EXPLICIT, is present in a version 2 or 3 certificate.
          (when (= (%der-element der at) #xa0) (skip))
          (skip)                        ; serialNumber
          (skip)                        ; signature
          (skip)                        ; issuer
          (multiple-value-bind (tag start) (%der-element der at)
            (unless (= tag #x30) (error "aion/tls: the certificate has no validity where expected"))
            (multiple-value-bind (t1 s1 e1) (%der-element der start)
              (multiple-value-bind (t2 s2 e2) (%der-element der e1)
                (unless (and (member t1 '(#x17 #x18)) (member t2 '(#x17 #x18)))
                  (error "aion/tls: the certificate's validity is not two times"))
                (values (%der-time der t1 s1 e1) (%der-time der t2 s2 e2))))))))))

(defun certificate-chain-der (chain)
  "The DER octets of CHAIN's first certificate."
  (%crt-pointer-der (%pointer chain)))

(defun certificate-chain-matches-key-p (chain key)
  "Whether KEY is the private key for CHAIN's first certificate.

Signals UNSUPPORTED-PRIVATE-KEY when KEY is an RSA key in PKCS#8 form, which mbedTLS 4.1.1 cannot
check: it reports such a key as wrong whether or not it matches, so NIL would be a false answer
(#914)."
  (let ((code (%crt-check-key (%pointer chain) (%pointer key))))
    (when (= code +pkcs8-rsa-check-status+)
      (error 'unsupported-private-key :code code :operation "mbedtls_pk_check_pair"
                                      :description (%strerror code)))
    (zerop code)))

(defun free-certificate-chain (chain)
  (let ((p (%pointer chain)))
    (when p
      (setf (%pointer chain) nil)
      (%crt-free p)))
  (values))

(defmacro %with-certificate ((pointer der) &body body)
  "Bind POINTER to an mbedTLS certificate parsed from the octets DER for the extent of BODY."
  (let ((chain (gensym "CHAIN")))
    `(let ((,chain (make-certificate-chain ,der)))
       (unwind-protect (let ((,pointer (%pointer ,chain))) ,@body)
         (free-certificate-chain ,chain)))))

(defun certificate-subject (der)
  "The subject distinguished name of the certificate DER, as a string such as
\"CN=Client, O=Example\". DER is one certificate's octets, such as an element of
ENGINE-PEER-CERTIFICATE-CHAIN-DER or of the chain a :VERIFY-CLIENT function is given. PEM is
accepted too; the first certificate is read.

The buffer for the text starts at 1024 octets and is doubled while mbedTLS reports it too
small, up to eight times the length of DER. mbedTLS writes at most three characters for each
octet of an attribute's value, plus a short name and a separator for each attribute, so the
subject of a certificate fits in that. mbedTLS also reports \"too small\" when one attribute's
value, as written, is longer than its own limit of 256 characters (MBEDTLS_X509_MAX_DN_NAME_SIZE).
No buffer cures that, so that case signals TLS-ERROR once the buffer reaches the limit."
  (%with-certificate (crt der)
    (loop with limit = (max 1024 (* 8 (length der)))
          for size = 1024 then (* 2 size)
          do (cffi:with-foreign-object (buf :char size)
               (let ((code (%crt-subject crt buf size)))
                 (unless (and (= code +err-x509-buffer-too-small+) (< size limit))
                   (%check code "mbedtls_x509_dn_gets")
                   (return (cffi:foreign-string-to-lisp buf))))))))

(defun certificate-serial (der)
  "The serial number of the certificate DER, as the octets the certificate encodes it with, most
significant first. DER is as for CERTIFICATE-SUBJECT."
  (%with-certificate (crt der)
    (cffi:with-foreign-object (len :size)
      (let ((p (%crt-serial crt len)))
        (%foreign-octets p (cffi:mem-ref len :size))))))

(defparameter +extended-key-usage-oids+
  '((:server-auth . #(#x2B #x06 #x01 #x05 #x05 #x07 #x03 #x01))
    (:client-auth . #(#x2B #x06 #x01 #x05 #x05 #x07 #x03 #x02)))
  "id-kp-serverAuth and id-kp-clientAuth (RFC 5280 section 4.2.1.12), DER-encoded without
their tag and length.")

(defun certificate-allows-usage-p (der usage)
  "Whether the certificate DER may be used for USAGE, :SERVER-AUTH or :CLIENT-AUTH, by its
extended key usage extension. A certificate without that extension allows every usage, as RFC
5280 says, and mbedTLS checks it the same way during a handshake."
  (let ((oid (or (cdr (assoc usage +extended-key-usage-oids+))
                 (error "aion/tls: ~S is not :SERVER-AUTH or :CLIENT-AUTH" usage))))
    (%with-certificate (crt der)
      (cffi:with-foreign-object (p :unsigned-char (length oid))
        (dotimes (i (length oid)) (setf (cffi:mem-aref p :unsigned-char i) (aref oid i)))
        (zerop (%x509-crt-check-eku crt p (length oid)))))))

;;; --- certificate revocation lists --------------------------------------------------

(defclass certificate-revocation-list ()
  ((pointer :initarg :pointer :accessor %pointer))
  (:documentation "One or more CRLs, in an mbedtls_x509_crl this object owns."))

(defun %make-crl (octets)
  "A CERTIFICATE-REVOCATION-LIST parsed from OCTETS: one DER CRL, or any number of PEM ones."
  (ensure-loaded)
  (let* ((p (%crl-new))
         (crl (make-instance 'certificate-revocation-list :pointer p)))
    (when (cffi:null-pointer-p p) (error "aion/tls: out of memory allocating a CRL"))
    (handler-bind ((error (lambda (e) (declare (ignore e)) (%free-crl crl))))
      (%with-foreign-octets (buf n octets)
        (%check (%x509-crl-parse p buf n) "mbedtls_x509_crl_parse")))
    crl))

(defun %free-crl (crl)
  (let ((p (%pointer crl)))
    (when p
      (setf (%pointer crl) nil)
      (%crl-free p)))
  (values))

;;; --- issuing certificates ----------------------------------------------------------

(defun %validity-string (universal-time)
  "YYYYMMDDHHMMSS in UTC, the form mbedtls_x509write_crt_set_validity takes."
  (multiple-value-bind (s mi h d mo y) (decode-universal-time universal-time 0)
    (format nil "~4,'0D~2,'0D~2,'0D~2,'0D~2,'0D~2,'0D" y mo d h mi s)))

;; Serials. RFC 5280 section 4.1.2.2 makes the serial a positive INTEGER, and DER writes an
;; INTEGER in the fewest octets: a leading zero octet is allowed only before an octet whose top
;; bit is set, where it keeps the number positive. mbedtls_x509write_crt_set_serial_raw writes
;; the octets it is given as they are, and mbedTLS reads a serial with a needless leading zero,
;; but OpenSSL 3 refuses to load the certificate (#1519).

(defvar *%serial-source* 'aion/random:random-octets
  "For tests: a function of one argument, N, that returns the N octets a default serial is made
from. It is AION/RANDOM:RANDOM-OCTETS. A test binds it to return fixed octets, so that the first
octets that need changing are tried on every run, not once in 256.")

(defun %random-serial ()
  "Sixteen octets from *%SERIAL-SOURCE* with the first one set between #x40 and #x7F. The top bit
clear keeps the serial positive, and the next bit set means the first octet is never zero, so the
octets are already DER's shortest form for their number. 126 of the 128 bits stay random."
  (let ((octets (coerce (funcall *%serial-source* 16) '(vector (unsigned-byte 8)))))
    (setf (aref octets 0) (logior #x40 (logand (aref octets 0) #x3f)))
    octets))

(defun %der-serial (octets)
  "OCTETS, read as an unsigned number with the most significant octet first, written the way DER
writes that number as a positive INTEGER: without leading zero octets, and with one zero octet put
back before a first octet whose top bit is set. Signals when the number is zero, which RFC 5280
does not allow as a serial, and when the result is longer than the 20 octets RFC 5280 allows."
  (let ((start (position-if #'plusp octets)))
    (unless start
      (error "aion/tls: a certificate serial must be a positive number, and ~S is zero" octets))
    (let* ((body (coerce (subseq octets start) '(vector (unsigned-byte 8))))
           (der (if (logbitp 7 (aref body 0))
                    (concatenate '(vector (unsigned-byte 8)) #(0) body)
                    body)))
      (when (> (length der) 20)
        (error "aion/tls: a certificate serial may be at most 20 octets once encoded, and ~S is ~D"
               octets (length der)))
      der)))

(defun issue-certificate (&key subject subject-key issuer issuer-key
                               (not-before (- (get-universal-time) 3600))
                               (not-after (+ (get-universal-time) (* 30 86400)))
                               dns-name ipv4 ca serial extended-key-usage)
  "A certificate for SUBJECT-KEY, signed by ISSUER-KEY, as PEM octets.

SUBJECT and ISSUER are distinguished names such as \"CN=Test CA\". Leave ISSUER and
ISSUER-KEY out for a self-signed certificate. CA true makes it a CA certificate, which may
sign others and CRLs; otherwise it is a leaf for DNS-NAME and IPV4 (a vector of four octets), its
subject alternative names. NOT-BEFORE and NOT-AFTER are universal times; the defaults are an hour
ago and thirty days from now.

SERIAL is a vector of octets, read as an unsigned number with the most significant octet first.
The certificate carries that number in DER's shortest form: leading zero octets are dropped, and a
zero octet is added before a first octet whose top bit is set. A zero serial, or one longer than
20 octets once written, signals. Left out, the serial is 16 random octets with the first between
#x40 and #x7F.

EXTENDED-KEY-USAGE is a list of :SERVER-AUTH and :CLIENT-AUTH. Given, the certificate carries an
extended key usage extension naming those, and a peer that checks it accepts the certificate
only for them: a server certificate needs :SERVER-AUTH, a client certificate :CLIENT-AUTH. NIL,
the default, writes no such extension, which allows every usage.

For tests and for an operator's own CA. It writes only what those need: version 3, SHA-256,
basic constraints, key usage, subject alternative names and extended key usage."
  (ensure-loaded)
  ;; Checked before the writer is allocated: an error between %X509WRITE-NEW and the
  ;; UNWIND-PROTECT below would leak the writer, which the Lisp GC cannot free.
  (dolist (usage extended-key-usage)
    (unless (member usage '(:server-auth :client-auth))
      (error "aion/tls: an extended key usage must be :SERVER-AUTH or :CLIENT-AUTH, not ~S" usage)))
  (let* (;; From the OS generator, not CL:RANDOM, whose state can be recovered from its output
         ;; (aion/random's own header, pre-publication issue 95). A CA's serials are meant to be
         ;; unpredictable. Made before the writer, because %DER-SERIAL signals on a bad SERIAL.
         (serial (if serial (%der-serial serial) (%random-serial)))
         (ctx (%x509write-new))
         (issuer (or issuer subject))
         (issuer-key (or issuer-key subject-key))
         (op "issue-certificate"))
    (when (cffi:null-pointer-p ctx) (error "aion/tls: out of memory allocating a certificate writer"))
    (unwind-protect
         (progn
           (%x509write-set-version ctx +x509-crt-version-3+)
           (%x509write-set-md-alg ctx +md-sha256+)
           (%x509write-set-subject-key ctx (%pointer subject-key))
           (%x509write-set-issuer-key ctx (%pointer issuer-key))
           (%check (%x509write-set-subject-name ctx subject) op)
           (%check (%x509write-set-issuer-name ctx issuer) op)
           (%check (%x509write-set-validity ctx (%validity-string not-before)
                                            (%validity-string not-after))
                   op)
           (cffi:with-foreign-object (sp :unsigned-char (length serial))
             (dotimes (i (length serial)) (setf (cffi:mem-aref sp :unsigned-char i) (aref serial i)))
             (%check (%x509write-set-serial-raw ctx sp (length serial)) op))
           (%check (%x509write-set-basic-constraints ctx (if ca 1 0) -1) op)
           (%check (%x509write-set-key-usage ctx (if ca
                                                     ;; cRLSign too, or mbedTLS refuses every CRL
                                                     ;; the CA signs as not signed by it (#1452).
                                                     (logior +ku-key-cert-sign+ +ku-crl-sign+
                                                             +ku-digital-signature+)
                                                     +ku-digital-signature+))
                   op)
           (when extended-key-usage
             (%check (%x509write-set-eku ctx (if (member :server-auth extended-key-usage) 1 0)
                                         (if (member :client-auth extended-key-usage) 1 0))
                     op))
           (when (or dns-name ipv4)
             (cffi:with-foreign-object (ip :unsigned-char 4)
               (when ipv4 (dotimes (i 4) (setf (cffi:mem-aref ip :unsigned-char i) (aref ipv4 i))))
               (cffi:with-foreign-string (dns (or dns-name ""))
                 (%check (%x509write-set-san ctx (if dns-name dns (cffi:null-pointer))
                                             (if ipv4 ip (cffi:null-pointer)))
                         op))))
           (%write-pem (lambda (buf size) (%x509write-crt-pem ctx buf size))
                       "mbedtls_x509write_crt_pem"))
      (%x509write-free ctx))))
