;;;; config.lisp --- server and client configurations: protocol range, cipher suites, and the
;;;; certificates and keys they present and trust.
;;;;
;;;; THE PROTOCOL RANGE IS TLS 1.2 TO TLS 1.3 (the maintainer's decision C on #125). mbedTLS 4.x
;;;; has no TLS 1.1 or older at all, so the floor is also the library's; it is set here anyway,
;;;; so the range is stated where it is enforced rather than inherited.
;;;;
;;;; THE CIPHER SUITES ARE A FIXED LIST, NOT mbedTLS'S DEFAULT. mbedTLS 4.1.1 enables 67 suites
;;;; by default (mbedtls_ssl_list_ciphersuites, on this tree's build): 5 for TLS 1.3 and 62 for
;;;; TLS 1.2. Of the 62, 32 use CBC, 19 are pre-shared-key suites without ECDHE, and 4 use CCM-8's
;;;; 64-bit tag. Decision C limits TLS 1.2 to forward-secret AEAD suites, so *CIPHERSUITES* keeps
;;;; the six ECDHE suites with AES-GCM or ChaCha20-Poly1305. For TLS 1.3 it keeps the three
;;;; suites RFC 8446 section 9.1 recommends and leaves out TLS_AES_128_CCM_SHA256 and
;;;; TLS_AES_128_CCM_8_SHA256, which IANA marks not recommended for general use.

(in-package #:aion/tls)

(defparameter *ciphersuites*
  '("TLS1-3-AES-256-GCM-SHA384"
    "TLS1-3-CHACHA20-POLY1305-SHA256"
    "TLS1-3-AES-128-GCM-SHA256"
    "TLS-ECDHE-ECDSA-WITH-AES-256-GCM-SHA384"
    "TLS-ECDHE-RSA-WITH-AES-256-GCM-SHA384"
    "TLS-ECDHE-ECDSA-WITH-CHACHA20-POLY1305-SHA256"
    "TLS-ECDHE-RSA-WITH-CHACHA20-POLY1305-SHA256"
    "TLS-ECDHE-ECDSA-WITH-AES-128-GCM-SHA256"
    "TLS-ECDHE-RSA-WITH-AES-128-GCM-SHA256")
  "The cipher suites every config offers, in preference order, by mbedTLS's names. See the
file header for how they were chosen from mbedTLS 4.1.1's 67 defaults.")

(defun ciphersuite-name (id)
  "mbedTLS's name for the cipher suite with IANA number ID."
  (ensure-loaded)
  (%ssl-get-ciphersuite-name id))

(defun %ciphersuite-array (names)
  "A foreign, zero-terminated int array of the IDs of NAMES, which mbedTLS keeps a pointer
to for as long as the config lives. Signals if a name is unknown to this build: a suite
that silently vanished from the list would change what we offer without saying so."
  (let* ((ids (mapcar (lambda (name)
                        (let ((id (%ssl-get-ciphersuite-id name)))
                          (when (zerop id)
                            (error "aion/tls: this mbedTLS build has no cipher suite named ~A" name))
                          id))
                      names))
         (array (cffi:foreign-alloc :int :count (1+ (length ids)))))
    (loop for id in ids for i from 0 do (setf (cffi:mem-aref array :int i) id))
    (setf (cffi:mem-aref array :int (length ids)) 0)
    array))

(defclass config ()
  ((pointer :initarg :pointer :accessor %pointer)
   (suites :initarg :suites :accessor %suites)
   (endpoint :initarg :endpoint :reader config-endpoint)
   (ciphersuites :initarg :ciphersuites :reader config-ciphersuites)
   ;; Kept reachable, because the mbedtls_ssl_config holds pointers into them.
   (holds :initarg :holds :reader %holds)
   ;; The caller's verifier, or NIL. For a client config from MAKE-VERIFYING-CLIENT-CONFIG it
   ;; decides about the server's chain in place of trusted CAs, during the handshake (#536,
   ;; #1530). For a server config made with :VERIFY-CLIENT it decides about the client's chain
   ;; after mbedTLS has verified it against :CLIENT-CA (#1452).
   (verifier :initarg :verifier :initform nil :reader config-verifier)
   ;; For a server config made with :SERVER-NAME, the function that chooses the certificate for
   ;; the name a client asks for (SNI), or NIL (#125).
   (server-name :initform nil :reader %server-name)
   ;; For a server config made with :SESSION-TICKETS, its ticket context; freed with it.
   (tickets :initform nil :accessor %tickets)
   ;; For a server config made with :CLIENT-CRL, the parsed CRLs; freed with it.
   (crl :initform nil :accessor %crl)
   ;; For a config made with :ALPN, the protocol names it offers, and the foreign
   ;; NULL-terminated array of C strings mbedTLS keeps a pointer to; freed with it (#125).
   (alpn :initform nil :reader config-alpn)
   (alpn-array :initform nil :accessor %alpn-array))
  (:documentation "An mbedtls_ssl_config, owned by this object, for :SERVER or :CLIENT use.
It holds references to the certificate chains and key it was made with, which must not be
freed while it is in use."))

(defun %make-config (endpoint holds)
  (ensure-loaded)
  (let ((p (%config-new)))
    (when (cffi:null-pointer-p p) (error "aion/tls: out of memory allocating a config"))
    (let ((config (make-instance 'config :pointer p :suites nil :endpoint endpoint
                                         :ciphersuites *ciphersuites* :holds holds)))
      (handler-bind ((error (lambda (e) (declare (ignore e)) (free-config config))))
        (%check (%ssl-config-defaults p (if (eq endpoint :server) +is-server+ +is-client+)
                                      +transport-stream+ +preset-default+)
                "mbedtls_ssl_config_defaults")
        (%conf-version-range p +tls-1.2+ +tls-1.3+)
        ;; Off by default in mbedTLS 4.1.1 already; set here so that a change of default
        ;; cannot turn it on (#125). It only exists in TLS 1.2.
        (%ssl-conf-renegotiation p +renegotiation-disabled+)
        (setf (%suites config) (%ciphersuite-array *ciphersuites*))
        (%ssl-conf-ciphersuites p (%suites config)))
      config)))

(defun %check-own-pair (chain key what)
  (unless (certificate-chain-matches-key-p chain key)
    (error "aion/tls: the private key is not the key of the ~A it was given with" what)))

(defun %set-alpn (config protocols)
  "Make CONFIG offer, or for a server accept, the application protocols PROTOCOLS, a list of
strings such as (\"http/1.1\"), in preference order. A server whose list shares nothing with
a client's list that names protocols ends the handshake with the no_application_protocol
alert, as RFC 7301 requires."
  (when protocols
    (dolist (p protocols)
      (unless (and (stringp p) (< 0 (length p) 256) (every (lambda (c) (< 31 (char-code c) 127)) p))
        (error "aion/tls: ~S is not an application protocol name" p)))
    (let ((array (cffi:foreign-alloc :pointer :count (1+ (length protocols)))))
      (loop for p in protocols for i from 0
            do (setf (cffi:mem-aref array :pointer i) (cffi:foreign-string-alloc p)))
      (setf (cffi:mem-aref array :pointer (length protocols)) (cffi:null-pointer))
      (setf (%alpn-array config) array
            (slot-value config 'alpn) (copy-list protocols))
      (%check (%ssl-conf-alpn-protocols (%pointer config) array)
              "mbedtls_ssl_conf_alpn_protocols"))))

(defun %free-alpn (config)
  (let ((array (%alpn-array config)))
    (when array
      (setf (%alpn-array config) nil)
      (loop for i from 0
            for p = (cffi:mem-aref array :pointer i)
            until (cffi:null-pointer-p p)
            do (cffi:foreign-string-free p))
      (cffi:foreign-free array))))

(defun make-server-config (chain key &key session-tickets client-ca client-crl verify-client alpn
                                          server-name)
  "A server config presenting CHAIN, whose first certificate must be KEY's. Refuses a key that
does not match the certificate, before anything is served with it.

KEY must be an EC key, in either form, or an RSA key in PKCS#1 form (a PEM file beginning
-----BEGIN RSA PRIVATE KEY-----). mbedTLS 4.1.1 cannot use an RSA key in PKCS#8 form (-----BEGIN
PRIVATE KEY-----, what `openssl req -newkey rsa' writes) here, and UNSUPPORTED-PRIVATE-KEY is
signalled. Convert one with `openssl rsa -in KEY -traditional -out KEY-PKCS1' (#914).

SESSION-TICKETS, a count, makes the server send that many TLS 1.3 session tickets after each
handshake, as OpenSSL servers and CDNs do; NIL, the default, sends none. Tickets are issued but
nothing here resumes a session from one: this exists so a client's handling of tickets can be
tested against this tree's own server (#536).

CLIENT-CA, a CERTIFICATE-CHAIN of the CA certificates that may issue client certificates, makes
the server require one (mutual TLS, #1452). The handshake then fails with TLS-VERIFY-ERROR unless
the client presents a certificate that verifies against those CAs, is in date, and, if it has an
extended key usage extension, allows :CLIENT-AUTH. Without CLIENT-CA the server asks for no
client certificate, and a client that has one connects without sending it.

CLIENT-CRL, the octets of one or more certificate revocation lists in PEM or DER, issued by
CLIENT-CA's certificates, makes a client certificate listed on one of them fail the same way.

VERIFY-CLIENT is a function of one argument, the client's chain as a list of DER octet vectors,
the leaf first. It is called once per connection, after mbedTLS has verified the chain against
CLIENT-CA and CLIENT-CRL and never in place of that, and before ENGINE-HANDSHAKE reports :DONE. It
accepts the client by returning true. It refuses it by returning NIL, which ENGINE-HANDSHAKE
reports as TLS-VERIFY-ERROR, or by signalling a condition, which ENGINE-HANDSHAKE then signals.
Until it has accepted, the engine reads and writes nothing. CERTIFICATE-SUBJECT and
CERTIFICATE-SERIAL read the leaf.

CLIENT-CRL and VERIFY-CLIENT are refused without CLIENT-CA, so no config can ask for a client
certificate and then accept any certificate.

ALPN, a list of protocol names such as (\"http/1.1\"), is what the server accepts when a
client offers application protocols (#125). A client that offers none is not affected.

SERVER-NAME is a function of one argument that chooses the certificate for the host name a client
asks for in its ClientHello (SNI, RFC 6066), for a server that serves several names with separate
certificates (#125). It is called once per handshake in which the client sends a name, also
when a TLS 1.3 HelloRetryRequest makes the client send a second ClientHello, during
ENGINE-HANDSHAKE and on its thread, with the name as a string exactly as the client sent it, so
it must not block. It returns one of:
- a CERTIFICATE-CHAIN and its PRIVATE-KEY, as two values, to present that chain for this
  handshake. Both must stay unfreed for as long as any engine under this config can still be
  handshaking, and the key must be the chain's leaf's, which is not checked here;
- NIL, to present CHAIN and KEY, as for a client that sends no name;
- :REFUSE, to end the handshake. The client is sent the unrecognized_name alert, and
  ENGINE-HANDSHAKE signals TLS-ERROR with the code of mbedTLS's MBEDTLS_ERR_SSL_UNRECOGNIZED_NAME.
A condition it signals also ends the handshake with that alert, and ENGINE-HANDSHAKE then
signals the condition itself. A client that sends no name gets CHAIN and KEY and the function is
not called."
  (%check-own-pair chain key "certificate")
  (when (and client-crl (null client-ca))
    (error "aion/tls: :CLIENT-CRL needs :CLIENT-CA, the CA certificates the client certificates are verified against"))
  (when (and verify-client (null client-ca))
    (error "aion/tls: :VERIFY-CLIENT needs :CLIENT-CA; it runs after the client's certificate has verified against those CA certificates, never in place of that"))
  (when (and verify-client (not (functionp verify-client)))
    (error "aion/tls: :VERIFY-CLIENT must be a function, not ~S" verify-client))
  (when (and server-name (not (functionp server-name)))
    (error "aion/tls: :SERVER-NAME must be a function, not ~S" server-name))
  (let* ((crl (and client-crl (%make-crl client-crl)))
         (config (handler-bind ((error (lambda (e) (declare (ignore e)) (when crl (%free-crl crl)))))
                   (%make-config :server (list chain key client-ca crl)))))
    (setf (%crl config) crl)
    (setf (slot-value config 'verifier) verify-client)
    (handler-bind ((error (lambda (e) (declare (ignore e)) (free-config config))))
      (cond (client-ca
             (%ssl-conf-authmode (%pointer config) +verify-required+)
             (%ssl-conf-ca-chain (%pointer config) (%pointer client-ca)
                                 (if crl (%pointer crl) (cffi:null-pointer))))
            (t
             (%ssl-conf-authmode (%pointer config) +verify-none+)))
      (%check (%ssl-conf-own-cert (%pointer config) (%pointer chain) (%pointer key))
              "mbedtls_ssl_conf_own_cert")
      (%set-alpn config alpn)
      (when server-name
        (setf (slot-value config 'server-name) server-name)
        (%ssl-conf-sni (%pointer config) (cffi:callback %server-name-callback) (cffi:null-pointer)))
      (when session-tickets
        (check-type session-tickets (integer 1 16))
        (cffi:with-foreign-object (out :pointer)
          (%check (%conf-session-tickets (%pointer config) session-tickets out)
                  "mbedtls_ssl_ticket_setup")
          (setf (%tickets config) (cffi:mem-ref out :pointer)))))
    config))

(defun %client-own-certificate (config own-chain own-key)
  "Make the client CONFIG present OWN-CHAIN, signed for with OWN-KEY, when a server asks for a
certificate. Frees CONFIG and signals if mbedTLS refuses them."
  (when own-chain
    (handler-bind ((error (lambda (e) (declare (ignore e)) (free-config config))))
      (%check (%ssl-conf-own-cert (%pointer config) (%pointer own-chain) (%pointer own-key))
              "mbedtls_ssl_conf_own_cert"))))

(defun %check-client-pair (own-chain own-key)
  (unless (eq (null own-chain) (null own-key))
    (error "aion/tls: :OWN-CHAIN and :OWN-KEY go together; one was given without the other"))
  (when own-chain (%check-own-pair own-chain own-key "client certificate")))

(defun make-client-config (trusted &key own-chain own-key alpn)
  "A client config that trusts the CA certificates in the CERTIFICATE-CHAIN TRUSTED and
requires the server's certificate to verify against them. There is no option to skip
verification: a client that does not check who it is talking to is not using TLS for the
reason TLS exists.

OWN-CHAIN, a CERTIFICATE-CHAIN whose first certificate is OWN-KEY's, is the client certificate
presented to a server that asks for one (mutual TLS, #1452). The two go together, and a key that
is not the certificate's is refused here.

ALPN, a list of protocol names, is offered to the server in that order (#125)."
  (%check-client-pair own-chain own-key)
  (let ((config (%make-config :client (list trusted own-chain own-key))))
    (%ssl-conf-authmode (%pointer config) +verify-required+)
    (%ssl-conf-ca-chain (%pointer config) (%pointer trusted) (cffi:null-pointer))
    (%client-own-certificate config own-chain own-key)
    (handler-bind ((error (lambda (e) (declare (ignore e)) (free-config config))))
      (%set-alpn config alpn))
    config))

(defun make-verifying-client-config (verify &key own-chain own-key)
  "A client config whose decision about the server's certificate is made by VERIFY, a function
the caller supplies, instead of by CA certificates given here. For a platform whose own trust
store and policy should decide, such as Windows through crypt32 (#536).

VERIFY IS REQUIRED. There is no default and no value that accepts everything: anything but a
function is refused here, before a connection can be made with the config. VERIFY is called once
per connection, during the handshake, when the server's Certificate message is processed, with
two arguments: the server's certificate chain as a list of DER octet vectors, the leaf first and
the intermediates the server sent after it, and the HOSTNAME the engine was made with. It accepts
the chain by returning true. It refuses it by signalling a condition, which ENGINE-HANDSHAKE
then signals, or by returning NIL, which ENGINE-HANDSHAKE reports as TLS-VERIFY-ERROR. Either
refusal ends the handshake, and the server is sent a fatal access_denied alert. Until VERIFY has
accepted, the engine reads and writes nothing.

mbedTLS checks nothing about the chain itself here: it is set to verify optionally, with no CA
certificates, so VERIFY sees the chain whatever mbedTLS would have said. The name the server is
asked for (SNI) is still the engine's HOSTNAME.

OWN-CHAIN, a CERTIFICATE-CHAIN whose first certificate is OWN-KEY's, is the client certificate
presented to a server that asks for one (mutual TLS). The two go together, and a key that is not
the certificate's is refused here, as in MAKE-CLIENT-CONFIG. A server that VERIFY refuses never
receives OWN-CHAIN: in TLS 1.2 and TLS 1.3 the server's Certificate message arrives before the
client writes its own, and VERIFY runs when the server's arrives (#1530)."
  (unless (functionp verify)
    (error "aion/tls: a verifying client config needs a function that decides about the server's certificate, not ~S" verify))
  (%check-client-pair own-chain own-key)
  (let ((config (%make-config :client (list own-chain own-key))))
    (setf (slot-value config 'verifier) verify)
    (%ssl-conf-authmode (%pointer config) +verify-optional+)
    (%client-own-certificate config own-chain own-key)
    config))

(defun free-config (config)
  (let ((p (%pointer config)) (suites (%suites config)) (tickets (%tickets config))
        (crl (%crl config)))
    (when p
      (setf (%pointer config) nil)
      (%config-free p))
    (when crl
      (setf (%crl config) nil)
      (%free-crl crl))
    (when tickets
      (setf (%tickets config) nil)
      (%ticket-free tickets))
    (%free-alpn config)
    (when suites
      (setf (%suites config) nil)
      (cffi:foreign-free suites)))
  (values))
