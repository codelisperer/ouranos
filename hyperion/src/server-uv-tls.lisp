;;;; server-uv-tls.lisp --- HTTPS for hyperion/server-uv, over the mbedTLS aion/tls binds (#125).
;;;;
;;;; An app makes a CERTIFICATE-SET from a certificate chain and its private key, and passes it
;;;; to HYPERION/SERVER-UV:START as :TLS. Each accepted connection then gets a TLS-TRANSPORT,
;;;; which server-uv calls for every octet it sends or receives (the transport section of
;;;; server-uv.lisp). The transport runs an aion/tls engine on the connection's loop thread:
;;;; ciphertext from the socket is fed to the engine, the handshake and the records run in
;;;; memory, and what the engine writes goes to the socket. The HTTP code sees only plaintext.
;;;;
;;;; What is settled on #125 and enforced here:
;;;; - TLS 1.2 is the minimum and 1.3 is enabled, with forward-secret AEAD suites only (aion/tls
;;;;   sets both on every config). Renegotiation is off. ALPN accepts http/1.1 only, until there
;;;;   is HTTP/2.
;;;; - A handshake that has not finished within *HANDSHAKE-TIMEOUT-MS* ends the connection, so
;;;;   a client that connects and sends nothing cannot hold it open.
;;;; - A failed handshake is logged with the number of failures so far, mbedTLS's description of
;;;;   the error and the remote address. Never key material, never a certificate's contents.
;;;; - A set whose key is not its leaf certificate's key, or whose leaf has expired, is refused
;;;;   when it is made, with the reason.
;;;; - The set records where its certificate and key came from and the certificate's
;;;;   fingerprints, and SERVER-TLS-REPORT returns them with the handshake counts, so a test or
;;;;   an operator can check which certificate a server loaded rather than infer it from a
;;;;   handshake that worked.
;;;; - A set made with :CLIENT-CA requires every client to present a certificate issued by one
;;;;   of those CAs (mutual TLS, aion/tls's :CLIENT-CA, #1452). The request's env then carries
;;;;   the client's leaf certificate and its subject, so the app can tell who connected.
;;;; - A set made with :NAMES presents each entry's certificate to a client that asks for one of
;;;;   its names (SNI), through aion/tls's :SERVER-NAME. A client whose name matches no entry gets
;;;;   the default certificate, or with :SNI-UNKNOWN :REFUSE the unrecognized_name alert, and is
;;;;   counted; the name itself is never logged or kept.
;;;; - RELOAD-CERTIFICATES replaces a running server's set with a new one. New connections get
;;;;   the new set from their next accept, on every loop; a connection keeps the set it was
;;;;   accepted with until it ends; the old set is freed when its last connection ends. A set
;;;;   whose certificate has expired by then is refused with the reason, and the running set
;;;;   stays.

(cl:defpackage #:hyperion/server-uv/tls
  (:use #:cl)
  (:local-nicknames (#:srv #:hyperion/server-uv)
                    (#:tls #:aion/tls)
                    (#:net #:aion/uv/net)
                    (#:uv #:aion/uv)
                    (#:secret #:aion/secret)
                    (#:log #:aion/log))
  (:documentation
   "HTTPS for hyperion/server-uv (#125). MAKE-CERTIFICATE-SET, then pass the set to
HYPERION/SERVER-UV:START as :TLS. SERVER-TLS-REPORT says which certificate a server serves.")
  (:export #:certificate-set #:make-certificate-set #:free-certificate-set
           #:certificate-set-report #:server-tls-report #:reload-certificates
           #:certificate-set-error #:certificate-set-error-reason
           #:*handshake-timeout-ms* #:+alpn-protocols+))

(cl:in-package #:hyperion/server-uv/tls)

(defvar *handshake-timeout-ms* 10000
  "How long a connection may take to finish its TLS handshake, in milliseconds, counted from
when it is accepted. Read when HYPERION/SERVER-UV:START is called, on the caller's thread, so
binding it around START applies to that server.")

(defparameter +alpn-protocols+ '("http/1.1")
  "The application protocols the server accepts through ALPN. A client that offers only others,
such as h2 alone, is refused with the no_application_protocol alert.")

;;; --- certificate sets ------------------------------------------------------------------

(define-condition certificate-set-error (error)
  ((reason :initarg :reason :reader certificate-set-error-reason))
  (:report (lambda (c stream)
             (format stream "hyperion/server-uv/tls: the certificate set was refused: ~A"
                     (certificate-set-error-reason c))))
  (:documentation "MAKE-CERTIFICATE-SET refused what it was given. REASON says why, in words,
and never contains key material."))

(defstruct (%counts (:copier nil))
  "Counts shared by every loop thread, so each slot is a word that SB-EXT:ATOMIC-INCF can
update."
  (handshakes 0 :type sb-ext:word)
  (failures 0 :type sb-ext:word)
  (timeouts 0 :type sb-ext:word)
  (record-failures 0 :type sb-ext:word)
  (unknown-names 0 :type sb-ext:word)
  (live 0 :type sb-ext:word)
  ;; 1 once the set is no longer the one a server gives new connections: RELOAD-CERTIFICATES
  ;; replaced it, or the server stopped. A retired set is freed when LIVE reaches 0.
  (retired 0 :type sb-ext:word)
  ;; 1 once that free has been claimed, so the set is freed once however many threads see it
  ;; retired and unused at the same time.
  (freed 0 :type sb-ext:word))

(defclass certificate-set ()
  ((config :initarg :config :accessor %config)
   (chain :initarg :chain :accessor %chain)
   (key :initarg :key :accessor %key)
   ;; The CA certificates client certificates are verified against, or NIL when the server
   ;; asks for none. The config points at it, so it is freed after the config.
   (client-ca :initarg :client-ca :initform nil :accessor %client-ca)
   ;; The certificates chosen by the name a client asks for (SNI): a list of %NAMED entries.
   ;; The config points at their chains and keys, so they are freed after the config.
   (named :initarg :named :initform nil :accessor %named)
   (sni-unknown :initarg :sni-unknown :initform :default :reader %sni-unknown)
   (record :initarg :record :reader %record)
   (counts :initarg :counts :initform (make-%counts) :reader %counts)
   ;; The %SERVICE of the server this set was given to, by START or RELOAD-CERTIFICATES, or NIL
   ;; while no server has it. RELOAD-CERTIFICATES refuses a set that has one.
   (service :initform nil :accessor %service-of))
  (:documentation "A certificate chain, its private key and the server config made from them,
with a record of where they came from. Made by MAKE-CERTIFICATE-SET. A server given one with
:TLS owns it, and STOP frees it."))

(defmethod print-object ((set certificate-set) stream)
  (print-unreadable-object (set stream :type t :identity t)
    (format stream "~A" (getf (%record set) :leaf-sha256))))

(defun %hex (octets)
  (ironclad:byte-array-to-hex-string octets))

(defun %sha256 (octets)
  (%hex (ironclad:digest-sequence :sha256 (coerce octets '(simple-array (unsigned-byte 8) (*))))))

(defun %iso-time (universal-time)
  (multiple-value-bind (s m h d mo y) (decode-universal-time universal-time 0)
    (format nil "~4,'0D-~2,'0D-~2,'0DT~2,'0D:~2,'0D:~2,'0DZ" y mo d h m s)))

(defun %read-octets (path)
  (with-open-file (in path :element-type '(unsigned-byte 8))
    (let* ((octets (make-array (file-length in) :element-type '(unsigned-byte 8)))
           (n (read-sequence octets in)))
      (subseq octets 0 n))))

(defun %certificate-octets (certificate)
  "CERTIFICATE as octets, and a description of where they came from."
  (typecase certificate
    (pathname (values (%read-octets certificate)
                      (uiop:native-namestring (truename certificate))))
    ((vector (unsigned-byte 8)) (values (copy-seq certificate) "octets"))
    (t (error 'certificate-set-error
              :reason (format nil "the certificate must be a pathname or octets, not a ~(~A~)"
                              (type-of certificate))))))

(defun %key-octets (key)
  "KEY as octets the caller of this may overwrite, and a description of where they came from.
A string is refused rather than guessed at: it could be a path or a PEM text."
  (cond ((pathnamep key) (values (%read-octets key) (uiop:native-namestring (truename key))))
        ((typep key '(vector (unsigned-byte 8))) (values (copy-seq key) "octets"))
        ((secret:secretp key)
         (values (sb-ext:string-to-octets (secret:reveal key) :external-format :utf-8) "secret"))
        (t (error 'certificate-set-error
                  :reason "the key must be a pathname, octets, or an aion/secret:secret holding a PEM key"))))

(defun %crl-octets (crl)
  "CRL, given as a pathname or octets, as octets."
  (typecase crl
    (pathname (%read-octets crl))
    ((vector (unsigned-byte 8)) (copy-seq crl))
    (t (error 'certificate-set-error
              :reason (format nil "the client CRL must be a pathname or octets, not a ~(~A~)"
                              (type-of crl))))))

(defun %check-client-options (client-ca client-crl verify-client)
  "Refuse client-certificate options that cannot work together, before anything is allocated."
  (when (and client-crl (null client-ca))
    (error 'certificate-set-error
           :reason ":client-crl needs :client-ca, the CA certificates that issued the client certificates"))
  (when (and verify-client (null client-ca))
    (error 'certificate-set-error
           :reason ":verify-client needs :client-ca; it runs after a client's certificate has verified against those CAs, never in place of that"))
  (when (and verify-client (not (functionp verify-client)))
    (error 'certificate-set-error
           :reason (format nil ":verify-client must be a function, not a ~(~A~)" (type-of verify-client)))))

;;; A certificate chain and its key, checked against each other and against the clock, with a
;;; record of where they came from. The default certificate and each named one are loaded the
;;; same way.

(defun %load-pair (certificate key password now)
  "Read CERTIFICATE and KEY, parse them, and check that the key is the leaf's and that the leaf
has not expired before NOW. Returns the chain, the private key and a plist recording where they
came from and the leaf's fingerprint and validity. Frees what it made if a check fails, and
overwrites the key octets it read with zeros once mbedTLS has parsed them."
  (multiple-value-bind (cert-octets cert-source) (%certificate-octets certificate)
    (multiple-value-bind (key-octets key-source) (%key-octets key)
      (let ((chain nil) (private nil))
        (handler-bind ((error (lambda (e)
                                (declare (ignore e))
                                (when private (tls:free-private-key private))
                                (when chain (tls:free-certificate-chain chain)))))
          (setf chain (tls:make-certificate-chain cert-octets))
          (unwind-protect (setf private (tls:make-private-key key-octets :password password))
            (fill key-octets 0))
          (unless (tls:certificate-chain-matches-key-p chain private)
            (error 'certificate-set-error
                   :reason "the private key is not the key of the leaf certificate"))
          (let ((leaf (tls:certificate-chain-der chain)))
            (multiple-value-bind (not-before not-after) (tls:certificate-validity leaf)
              (when (< not-after now)
                (error 'certificate-set-error
                       :reason (format nil "the leaf certificate expired at ~A"
                                       (%iso-time not-after))))
              (values chain private
                      (list :certificate-source cert-source
                            :certificate-sha256 (%sha256 cert-octets)
                            :leaf-sha256 (%sha256 leaf)
                            :not-before (%iso-time not-before)
                            :not-after (%iso-time not-after)
                            :key-source key-source)))))))))

;;; Names for SNI. A name is a host name in lower case, or a wildcard of the form *.example.com
;;; that stands for exactly one more label on the left, as RFC 6125 section 6.4.3 allows. A
;;; wildcard needs two labels after the asterisk, so *.com is refused. An IP
;;; address is refused, because RFC 6066 does not allow one in SNI and so no client sends one.

(defstruct (%named (:constructor %make-named (names chain key record)))
  names chain key record)

(defun %host-label-p (label)
  (and (< 0 (length label) 64)
       (every (lambda (c) (or (char<= #\a c #\z) (char<= #\0 c #\9) (char= c #\-))) label)
       (char/= #\- (char label 0))
       (char/= #\- (char label (1- (length label))))))

(defun %check-name (name)
  "NAME in lower case, or a CERTIFICATE-SET-ERROR saying why it cannot be matched by SNI."
  (unless (stringp name)
    (error 'certificate-set-error
           :reason (format nil "a name must be a string, not a ~(~A~)" (type-of name))))
  (let* ((lower (string-downcase name))
         (labels (uiop:split-string lower :separator ".")))
    (when (tls:ip-literal-p lower)
      (error 'certificate-set-error
             :reason (format nil "~A is an IP address, which a client never sends as SNI" name)))
    (unless (and (<= (length lower) 253)
                 (if (string= (first labels) "*")
                     (and (>= (length labels) 3) (every #'%host-label-p (rest labels)))
                     (every #'%host-label-p labels)))
      (error 'certificate-set-error
             :reason (format nil "~A is not a host name, or a wildcard such as *.example.com" name)))
    lower))

(defun %load-named (entries now)
  "Load each entry of :NAMES, as a list of %NAMED. Frees every one already loaded if a later
one is refused."
  (let ((loaded '()) (seen (make-hash-table :test 'equal)))
    (handler-bind ((error (lambda (e)
                            (declare (ignore e))
                            (dolist (n loaded) (%free-named n)))))
      (dolist (entry entries (nreverse loaded))
        (unless (and (consp entry)
                     (or (stringp (first entry)) (consp (first entry)))
                     (ignore-errors (evenp (length (rest entry))))
                     (loop for k in (rest entry) by #'cddr
                           always (member k '(:certificate :key :password))))
          (error 'certificate-set-error
                 :reason "each entry of :names is (NAMES :certificate C :key K), where NAMES is a host name or a list of them, optionally with :password"))
        (destructuring-bind (names &key certificate key password) entry
          (let ((names (mapcar #'%check-name (if (listp names) names (list names)))))
            (when (null names)
              (error 'certificate-set-error :reason "an entry of :names lists no names"))
            (dolist (name names)
              (when (gethash name seen)
                (error 'certificate-set-error
                       :reason (format nil "~A is named by two entries of :names" name)))
              (setf (gethash name seen) t))
            (unless (and certificate key)
              (error 'certificate-set-error
                     :reason (format nil "the entry for ~A needs both :certificate and :key" (first names))))
            (multiple-value-bind (chain private record) (%load-pair certificate key password now)
              (push (%make-named names chain private (list* :names names record)) loaded))))))))

(defun %free-named (named)
  (let ((chain (%named-chain named)) (key (%named-key named)))
    (setf (%named-chain named) nil (%named-key named) nil)
    (when chain (tls:free-certificate-chain chain))
    (when key (tls:free-private-key key))))

(defun %find-named (named name)
  "The entry of NAMED whose names include NAME, in lower case, exactly or by a wildcard for its
first label; NIL if none does."
  (or (find name named :key #'%named-names :test (lambda (n names) (member n names :test #'string=)))
      (let ((dot (position #\. name)))
        (and dot (plusp dot)
             (let ((wild (concatenate 'string "*" (subseq name dot))))
               (find wild named :key #'%named-names
                                :test (lambda (n names) (member n names :test #'string=))))))))

(defun %server-name-function (named sni-unknown counts)
  "The :SERVER-NAME function for aion/tls: the chain and key of the entry of NAMED that NAME
matches; otherwise, counted in COUNTS, NIL for the default certificate or :REFUSE, as
SNI-UNKNOWN says."
  (lambda (name)
    (let ((entry (%find-named named (string-downcase name))))
      (cond (entry (values (%named-chain entry) (%named-key entry)))
            (t (sb-ext:atomic-incf (%counts-unknown-names counts))
               (if (eq sni-unknown :refuse) :refuse nil))))))

(defun make-certificate-set (&key certificate key password client-ca client-crl verify-client
                                  names (sni-unknown :default)
                                  (now (get-universal-time)))
  "A CERTIFICATE-SET for HYPERION/SERVER-UV:START's :TLS.

CERTIFICATE is the chain the server presents, leaf first: a pathname, or octets, PEM or DER.
KEY is the leaf's private key: a pathname, octets, or an AION/SECRET:SECRET holding the PEM
text, such as HADES/CREDENTIALS:FETCH-CREDENTIAL returns. A DER key is given as a pathname or
octets. PASSWORD decrypts an encrypted key.

Signals CERTIFICATE-SET-ERROR, with the reason, when the key is not the leaf certificate's key,
or the leaf certificate expired before NOW. The octets of the key read here are overwritten with
zeros once mbedTLS has parsed them.

CLIENT-CA makes the server require a client certificate (mutual TLS, #1452). It is the CA
certificates that may issue client certificates, as a pathname or octets, PEM or DER. A client
whose certificate does not verify against them, is out of date, or does not allow client
authentication fails the handshake, and the failure is counted and logged as any other. For a
client that is accepted, each request's env has :TLS-CLIENT-CERTIFICATE, the leaf certificate's
DER octets, and :TLS-CLIENT-SUBJECT, its subject as a string such as \"CN=device 7,O=Example\".
AION/TLS:CERTIFICATE-SERIAL reads the serial from the DER. Without CLIENT-CA the server asks for
no client certificate and both keys are NIL.

CLIENT-CRL, a pathname or octets holding one or more CRLs in PEM or DER issued by CLIENT-CA's
certificates, makes a client certificate listed on one of them fail the handshake.

VERIFY-CLIENT is a function of the client's chain, a list of DER octet vectors with the leaf
first. It is called after the chain has verified against CLIENT-CA and CLIENT-CRL, once per
connection, on the connection's loop thread, so it must not block. It accepts the client by
returning true. Returning NIL, or signalling an error, refuses it: the client is sent a
bad_certificate alert and the connection is ended. CLIENT-CRL and VERIFY-CLIENT are refused
without CLIENT-CA.

NAMES gives other certificates, each presented to a client that asks for one of its names in
its ClientHello (SNI, RFC 6066). It is a list of entries (NAMES :CERTIFICATE C :KEY K
:PASSWORD P), where NAMES is a host name or a list of them, and C, K and P are as for
CERTIFICATE, KEY and PASSWORD. A name is matched without regard to case. A wildcard such as
*.example.com matches one more label on the left, so it matches a.example.com and not
example.com or a.b.example.com. A name given exactly wins over a wildcard. Each entry is checked
as the default certificate is, and a name in two entries, an IP address, or a string that is not
a host name is refused. Whether a certificate is valid for the names it is listed under is not
checked here; a client that checks the name refuses one that is not.

A client that sends no name gets CERTIFICATE. A client whose name matches no entry is counted
in the report's :UNKNOWN-NAMES, and SNI-UNKNOWN decides what it gets: :DEFAULT, the default,
presents CERTIFICATE, as most servers do; :REFUSE ends the handshake with the unrecognized_name
alert, which is counted and logged as a failed handshake. Under :REFUSE a name is known only if
an entry of NAMES lists it, so the names CERTIFICATE itself is for are refused unless an entry
lists them too, with the same files if need be. :REFUSE is refused without NAMES. The names a
client asked for are never logged or recorded."
  (%check-client-options client-ca client-crl verify-client)
  (unless (member sni-unknown '(:default :refuse))
    (error 'certificate-set-error
           :reason (format nil ":sni-unknown must be :default or :refuse, not ~S" sni-unknown)))
  (unless (listp names)
    (error 'certificate-set-error :reason ":names must be a list of entries"))
  (when (and (eq sni-unknown :refuse) (null names))
    (error 'certificate-set-error
           :reason ":sni-unknown :refuse needs :names; without them every client that sends a name would be refused"))
  (let ((chain nil) (private nil) (record nil) (named '()) (config nil) (ca nil)
        (ca-octets nil) (ca-source nil) (crl-octets (and client-crl (%crl-octets client-crl)))
        (counts (make-%counts)))
    (when client-ca
      (multiple-value-setq (ca-octets ca-source) (%certificate-octets client-ca)))
    (handler-bind ((error (lambda (e)
                            (declare (ignore e))
                            (when config (tls:free-config config))
                            (when ca (tls:free-certificate-chain ca))
                            (dolist (n named) (%free-named n))
                            (when private (tls:free-private-key private))
                            (when chain (tls:free-certificate-chain chain)))))
      (multiple-value-setq (chain private record) (%load-pair certificate key password now))
      (setf named (%load-named names now))
      (when ca-octets
        (setf ca (tls:make-certificate-chain ca-octets)))
      (setf config (tls:make-server-config
                    chain private :alpn +alpn-protocols+
                                  :client-ca ca
                                  :client-crl crl-octets
                                  :verify-client verify-client
                                  :server-name (and named
                                                    (%server-name-function named sni-unknown counts))))
      (make-instance 'certificate-set
                     :config config :chain chain :key private :client-ca ca
                     :named named :sni-unknown sni-unknown :counts counts
                     :record (append record
                                     (list :client-certificates (if ca :required :none)
                                           :client-ca-source ca-source
                                           :client-ca-sha256 (and ca-octets (%sha256 ca-octets))
                                           :client-crl-sha256 (and crl-octets (%sha256 crl-octets))
                                           :verify-client (and verify-client t)
                                           :names (mapcar #'%named-record named)
                                           :sni-unknown sni-unknown))))))

(defun free-certificate-set (set)
  "Free SET's config, then its client CA certificates, its named certificates and keys, and its
chain and key, because the config points at all of them. Idempotent. Only for a set no server owns: STOP frees the one a server was
given, and a set RELOAD-CERTIFICATES replaced is freed when its last connection ends."
  (let ((config (%config set)) (chain (%chain set)) (key (%key set)) (ca (%client-ca set))
        (named (%named set)))
    (setf (%config set) nil (%chain set) nil (%key set) nil (%client-ca set) nil (%named set) nil)
    (when config (tls:free-config config))
    (when ca (tls:free-certificate-chain ca))
    (dolist (n named) (%free-named n))
    (when chain (tls:free-certificate-chain chain))
    (when key (tls:free-private-key key)))
  (values))

(defun certificate-set-report (set)
  "A plist about SET: where its certificate and key came from, the SHA-256 of the certificate
octets it read and of the leaf certificate's DER, the leaf's validity, whether it requires client
certificates (:CLIENT-CERTIFICATES :REQUIRED or :NONE) with the SHA-256 of the client CA and CRL
octets it read and whether it has a :VERIFY-CLIENT function, the protocols it accepts,
how many handshakes have completed, failed and timed out on it, how many connections ended
because a record failed after the handshake, and how many connections use it now. Nothing in it
is key material.

:NAMES lists the certificates chosen by SNI, one plist per entry of MAKE-CERTIFICATE-SET's
:NAMES, with its :NAMES in lower case and the same provenance keys as the default certificate.
:SNI-UNKNOWN is :DEFAULT or :REFUSE, and :UNKNOWN-NAMES counts the handshakes whose name matched
no entry. A set without :NAMES never asks, so its count stays 0. The names clients asked for are
not kept."
  (let ((counts (%counts set)))
    (append (%record set)
            (list :alpn +alpn-protocols+
                  :handshakes (%counts-handshakes counts)
                  :handshake-failures (%counts-failures counts)
                  :handshake-timeouts (%counts-timeouts counts)
                  :record-failures (%counts-record-failures counts)
                  :unknown-names (%counts-unknown-names counts)
                  :live-connections (%counts-live counts)))))

(defun server-tls-report (server)
  "CERTIFICATE-SET-REPORT for the set SERVER gives new connections: the one it was started with,
or the one the last RELOAD-CERTIFICATES gave it. NIL for a server without TLS or one that has
stopped. The counts are the current set's own, so they start at 0 after a reload."
  (let ((set (srv:server-tls server)))
    (and set (certificate-set-report (%current-set set)))))

;;; --- which set new connections get, and reloading it -----------------------------------

(defstruct (%service (:constructor %make-service (current)) (:copier nil))
  "What one server's loops read at each accept. CURRENT is replaced by RELOAD-CERTIFICATES with
one store, and read by every loop thread without a lock; LOCK only keeps two reloads apart."
  (current nil)
  ;; T once STOP has released the server's TLS, after which a reload is refused. Set and read
  ;; under LOCK.
  (stopped nil)
  (lock (sb-thread:make-mutex :name "hyperion/server-uv/tls reload")))

(defun %current-set (set)
  "The set new connections get on the server SET was started with, or SET itself when no server
has it."
  (let ((service (%service-of set)))
    (if service (%service-current service) set)))

(defun %maybe-free (set)
  "Free SET if it is retired and no connection uses it, once."
  (sb-thread:barrier (:memory))
  (let ((counts (%counts set)))
    (when (and (= 1 (%counts-retired counts))
               (zerop (%counts-live counts))
               (zerop (sb-ext:compare-and-swap (%counts-freed counts) 0 1)))
      (free-certificate-set set))))

(defun %retire (set)
  "SET is no longer given to new connections: free it now if no connection uses it, or else when
the last one ends."
  (setf (%counts-retired (%counts set)) 1)
  (%maybe-free set))

(defun %release (set)
  "A connection under SET has ended."
  (sb-ext:atomic-decf (%counts-live (%counts set)))
  (%maybe-free set))

(defvar *%acquire-counted-hook* nil
  "For tests: NIL, or a function %ACQUIRE calls with the set it has just counted, before it
checks that the set is still current. It runs on a loop thread, so a test sets it globally. A
test uses it to hold an accept at that point while a reload replaces the set (#125's review).")

(defun %acquire (service)
  "The set a new connection is to use, counted as in use. A set is counted before it is checked
to still be current, so a reload that replaces it in between either sees the count and leaves
the set for the connection, or this sees the replacement and tries again with it; a connection
never starts on a set that may be freed."
  (loop
    (let ((set (%service-current service)))
      (sb-ext:atomic-incf (%counts-live (%counts set)))
      (sb-thread:barrier (:memory))
      (when *%acquire-counted-hook*
        (funcall *%acquire-counted-hook* set))
      (if (eq set (%service-current service))
          (return set)
          (%release set)))))

(defun %expired-reason (set now)
  "A sentence naming the first of SET's certificates that expired before NOW, or NIL."
  (flet ((check (chain what)
           (let ((not-after (nth-value 1 (tls:certificate-validity (tls:certificate-chain-der chain)))))
             (when (< not-after now)
               (return-from %expired-reason
                 (format nil "~A expired at ~A" what (%iso-time not-after)))))))
    (check (%chain set) "the leaf certificate")
    (dolist (n (%named set))
      (check (%named-chain n) (format nil "the certificate for ~A" (first (%named-names n)))))
    nil))

(defun reload-certificates (server set &key (now (get-universal-time)))
  "Make SERVER give SET to every connection it accepts from now on, on all its loops, in place
of the set it has (#125). SET is made beforehand by MAKE-CERTIFICATE-SET, which already refuses a
key that is not its leaf certificate's key; here a set with a certificate that has expired before
NOW is refused too, because a set can be made well before it is used. A refusal signals
CERTIFICATE-SET-ERROR with the reason, and SERVER goes on serving the set it had. Connections
already open keep the set they were accepted with, including for the rest of a handshake, and
are not interrupted. The replaced set is freed when the last connection using it ends. SERVER
owns SET from here on, and STOP frees it. Returns SET.

SET must be one no server has been given: a set given to START or to an earlier
RELOAD-CERTIFICATES is refused without being read, as is a freed one. A reload on a server that
has stopped is refused. The counts in SERVER-TLS-REPORT are the new set's, so they start at 0."
  (let* ((started (srv:server-tls server))
         (service (and started (%service-of started))))
    (unless service
      (error "hyperion/server-uv/tls: ~S was not started with :TLS, or has stopped" server))
    (unless (typep set 'certificate-set)
      (error 'certificate-set-error
             :reason (format nil "reload needs a certificate set from MAKE-CERTIFICATE-SET, not ~S" set)))
    (sb-thread:with-mutex ((%service-lock service))
      (when (%service-stopped service)
        (error 'certificate-set-error :reason "the server has stopped"))
      ;; Claimed before anything of SET is read, so a set another server owns, and may free at
      ;; any moment, is refused without touching its certificates.
      (unless (null (sb-ext:compare-and-swap (slot-value set 'service) nil service))
        (error 'certificate-set-error :reason "this certificate set has already been given to a server"))
      (let ((refusal (cond ((null (%config set)) "this certificate set has been freed")
                           (t (%expired-reason set now)))))
        (when refusal
          (setf (%service-of set) nil)
          (error 'certificate-set-error :reason refusal)))
      (let ((old (%service-current service)))
        (setf (%service-current service) set)
        (sb-thread:barrier (:memory))
        (%retire old)
        (log:info "server-uv/tls: certificates reloaded"
                  :leaf-sha256 (getf (%record set) :leaf-sha256)
                  :not-after (getf (%record set) :not-after)
                  :names (length (%named set))
                  :replaced-leaf-sha256 (getf (%record old) :leaf-sha256))))
    set))

;;; --- the transport ---------------------------------------------------------------------

(defclass tls-transport (srv:transport)
  ((set :initarg :set :reader %set)
   (engine :initarg :engine :accessor %engine)
   ;; :HANDSHAKING until the handshake is done, then :OPEN. :PEER-ENDED once the peer's
   ;; close_notify arrived: nothing more is read, and our own close_notify is still to be sent.
   ;; :CLOSED once the handshake or a record failed, the handshake timed out, or we sent
   ;; close_notify, after which nothing more is read or written.
   (state :initform :handshaking :accessor %state)
   (finish :initform nil :accessor %finish)
   (peer-ended :initform nil :accessor %peer-ended)
   (timer :initform nil :accessor %timer)
   (timeout-ms :initarg :timeout-ms :reader %timeout-ms)
   (remote :initform nil :accessor %remote)
   ;; After the handshake, the client's leaf certificate (DER) and its subject, or NIL when
   ;; the server asked for none. Read once, so each request's env does not parse it again.
   (client-leaf :initform nil :accessor %client-leaf)
   (client-subject :initform nil :accessor %client-subject))
  (:documentation "One connection's TLS: an aion/tls engine and its handshake deadline."))

(defmethod srv:tls-transport-maker ((set certificate-set))
  (unless (%config set)
    (error "hyperion/server-uv/tls: this certificate set has been freed"))
  (let ((service (%make-service set)))
    ;; A set serves one server: a second would make the two retire and free each other's set.
    ;; START gives it back with TLS-UNCLAIM if it signals after this.
    (unless (null (sb-ext:compare-and-swap (slot-value set 'service) nil service))
      (error "hyperion/server-uv/tls: this certificate set has already been given to a server"))
    ;; Read here, on the thread that called START: the function below runs on a loop thread,
    ;; where the caller's bindings are not seen.
    (let ((timeout-ms *handshake-timeout-ms*))
      (lambda (conn)
        (declare (ignore conn))
        (let* ((current (%acquire service))
               (engine (handler-bind ((error (lambda (e)
                                               (declare (ignore e))
                                               (%release current))))
                         (tls:make-engine (%config current)))))
          (make-instance 'tls-transport :set current :engine engine :timeout-ms timeout-ms))))))

(defmethod srv:tls-release ((set certificate-set))
  ;; SET is the one START was given. What is freed is the set new connections were getting,
  ;; which is SET unless a reload replaced it; the replaced sets were freed as their last
  ;; connections ended, and STOP calls this after every connection has ended. Under the
  ;; reload lock, so a reload that began before STOP either finished first, and its set is the
  ;; one freed here, or sees the server stopped and refuses.
  (let ((service (%service-of set)))
    (if (null service)
        (%retire set)
        (sb-thread:with-mutex ((%service-lock service))
          (setf (%service-stopped service) t)
          (%retire (%service-current service))))))

(defmethod srv:tls-unclaim ((set certificate-set))
  (setf (%service-of set) nil))

(defun %remote-of (conn)
  (multiple-value-bind (host port) (ignore-errors (net:peer-address conn))
    (if host (format nil "~A:~A" host port) "unknown")))

(defun %stop-timer (tr)
  (let ((timer (%timer tr)))
    (when timer
      (setf (%timer tr) nil)
      (ignore-errors (uv:close-handle timer)))))

(defmethod srv:transport-attach ((tr tls-transport) conn &key finish peer-ended)
  (setf (%finish tr) finish
        (%peer-ended tr) peer-ended
        (%remote tr) (%remote-of conn))
  (let ((timer (uv:make-timer (net:connection-loop conn)
                              (lambda (timer)
                                (declare (ignore timer))
                                (when (eq (%state tr) :handshaking)
                                  (setf (%state tr) :closed)
                                  (let ((n (sb-ext:atomic-incf
                                            (%counts-timeouts (%counts (%set tr))))))
                                    (log:info "server-uv/tls: handshake timed out"
                                              :timeouts (1+ n) :remote (%remote tr)
                                              :timeout-ms (%timeout-ms tr)))
                                  (%stop-timer tr)
                                  (funcall finish))))))
    (setf (%timer tr) timer)
    (uv:start-timer timer :after (%timeout-ms tr))))

(defun %flush (tr conn &rest keys &key on-complete on-error)
  "Send what the engine has written, if anything."
  (declare (ignore on-complete on-error))
  (let ((out (tls:engine-take-output (%engine tr))))
    (when (plusp (length out))
      (apply #'net:write-bytes conn out keys))))

(defun %fail (tr conn condition)
  "The handshake or a record after it failed: send the alert the engine wrote, log, and end the
connection once the alert has gone out, or after the transport's timeout if it cannot go out,
as when the peer has stopped reading and earlier writes are still queued. CONDITION is a
TLS-ERROR, or the error a :VERIFY-CLIENT function signalled, which is logged by its type alone.
A failure during the handshake is counted as a handshake failure, and one after it as a record
failure."
  (let ((handshaking (eq (%state tr) :handshaking))
        (counts (%counts (%set tr))))
    (setf (%state tr) :closed)
    (%stop-timer tr)
    (cond ((not handshaking)
           (let ((n (sb-ext:atomic-incf (%counts-record-failures counts))))
             (log:info "server-uv/tls: a record failed after the handshake"
                       :record-failures (1+ n) :remote (%remote tr)
                       :alert (tls:tls-error-description condition)
                       :code (tls:tls-error-code condition))))
          ((typep condition 'tls:tls-error)
           (let ((n (sb-ext:atomic-incf (%counts-failures counts))))
             (log:info "server-uv/tls: handshake failed"
                       :failures (1+ n) :remote (%remote tr)
                       :alert (tls:tls-error-description condition)
                       :code (tls:tls-error-code condition))))
          (t
           (let ((n (sb-ext:atomic-incf (%counts-failures counts))))
             (log:info "server-uv/tls: handshake failed: :verify-client signalled"
                       :failures (1+ n) :remote (%remote tr)
                       :condition (string (type-of condition)))))))
  (let ((finish (%finish tr))
        ;; The shutdown below completes only once the writes queued before it have gone out,
        ;; which never happens if the peer has stopped reading. This timer ends the connection
        ;; regardless. FINISH runs once however many of these call it, and TRANSPORT-FREE,
        ;; which it calls, closes the timer.
        (timer (uv:make-timer (net:connection-loop conn)
                              (lambda (timer)
                                (declare (ignore timer))
                                (funcall (%finish tr))))))
    (setf (%timer tr) timer)
    (uv:start-timer timer :after (%timeout-ms tr))
    (handler-case
        (progn
          (%flush tr conn)
          (net:shutdown-write conn :on-complete (lambda (&rest _) (declare (ignore _)) (funcall finish))
                                   :on-error (lambda (&rest _) (declare (ignore _)) (funcall finish))))
      (error () (funcall finish)))))

(defun %note-client (tr engine)
  "Keep the client's leaf certificate and subject, when the server asked for one."
  (when (%client-ca (%set tr))
    (let ((leaf (first (tls:engine-peer-certificate-chain-der engine))))
      (when leaf
        (setf (%client-leaf tr) leaf
              (%client-subject tr) (tls:certificate-subject leaf))))))

(defmethod srv:transport-env ((tr tls-transport) conn)
  (declare (ignore conn))
  (list :url-scheme "https"
        :tls-client-certificate (%client-leaf tr)
        :tls-client-subject (%client-subject tr)))

(defmethod srv:transport-receive ((tr tls-transport) conn octets)
  (when (member (%state tr) '(:handshaking :open))
    (let ((engine (%engine tr))
          (handshake-done nil))
      (tls:engine-feed engine octets)
      (handler-case
          (progn
            (when (eq (%state tr) :handshaking)
              ;; ENGINE-HANDSHAKE signals a TLS-ERROR, or the error a :VERIFY-CLIENT function
              ;; signalled to refuse the client. That function is the only code of the app's
              ;; that runs here, so any error from the handshake is a refusal of this client.
              (let ((result (handler-case (tls:engine-handshake engine)
                              (error (e)
                                (%fail tr conn e)
                                (return-from srv:transport-receive nil)))))
                (%flush tr conn)
                (when (eq result :done)
                  (setf (%state tr) :open)
                  (%stop-timer tr)
                  (%note-client tr engine)
                  (sb-ext:atomic-incf (%counts-handshakes (%counts (%set tr))))
                  ;; Return at least an empty vector, below, so that the server starts its
                  ;; idle clock: the handshake timer has stopped, and a client that sends no
                  ;; request would otherwise hold the connection with no deadline at all.
                  (setf handshake-done t))))
            (when (eq (%state tr) :open)
              (let ((plain (tls:engine-read engine)))
                (%flush tr conn)
                (cond ((eq plain :eof)
                       ;; Not :CLOSED: the server answers by shutting down its side, and
                       ;; TRANSPORT-SHUTDOWN-WRITE sends our close_notify only from here or
                       ;; :OPEN.
                       (setf (%state tr) :peer-ended)
                       (funcall (%peer-ended tr))
                       nil)
                      ((plusp (length plain)) plain)
                      (handshake-done plain)
                      (t nil)))))
        (tls:tls-error (e)
          (%fail tr conn e)
          nil)))))

(defmethod srv:transport-write ((tr tls-transport) conn octets &key on-complete on-error)
  (if (eq (%state tr) :open)
      (let ((engine (%engine tr)))
        (dolist (piece (if (listp octets) octets (list octets)))
          (tls:engine-write engine (if (stringp piece)
                                       (sb-ext:string-to-octets piece :external-format :utf-8)
                                       piece)))
        (net:write-bytes conn (tls:engine-take-output engine)
                         :on-complete on-complete :on-error on-error))
      ;; Nothing is written on a connection whose handshake has not finished or that has
      ;; closed. The server does not try to: it writes only in answer to a request, and a
      ;; request arrives only after the handshake.
      (when on-error (funcall on-error (make-condition 'simple-error
                                                       :format-control "the TLS connection is not open"
                                                       :format-arguments '())))))

(defmethod srv:transport-saturated-p ((tr tls-transport) conn)
  (net:saturated-p conn))

(defmethod srv:transport-shutdown-write ((tr tls-transport) conn &key on-complete on-error)
  (when (member (%state tr) '(:open :peer-ended))
    (setf (%state tr) :closed)
    (ignore-errors (tls:engine-close-notify (%engine tr)) (%flush tr conn)))
  (net:shutdown-write conn :on-complete on-complete :on-error on-error))

(defmethod srv:transport-free ((tr tls-transport) conn)
  (declare (ignore conn))
  (setf (%state tr) :closed)
  (%stop-timer tr)
  (let ((engine (%engine tr)))
    (when engine
      (setf (%engine tr) nil)
      (tls:free-engine engine)
      (%release (%set tr)))))
