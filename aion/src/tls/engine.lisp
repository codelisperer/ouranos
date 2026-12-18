;;;; engine.lisp --- one TLS connection over memory buffers.
;;;;
;;;; mbedTLS reads and writes through two callbacks set with mbedtls_ssl_set_bio. Ours never
;;;; touch a socket. RECEIVE takes ciphertext from the engine's input buffer, which
;;;; ENGINE-FEED fills, and answers MBEDTLS_ERR_SSL_WANT_READ when it is empty. SEND appends
;;;; ciphertext to the output buffer, which ENGINE-TAKE-OUTPUT empties. The caller moves the
;;;; ciphertext: hyperion/server-uv over libuv, TLS-STREAM over a Lisp stream, a test from one
;;;; engine to another.
;;;;
;;;; ONE THREAD AT A TIME PER ENGINE. An engine is not locked. The server uses each engine
;;;; only on its loop thread, and a TLS-STREAM only on the thread using the stream. mbedTLS's
;;;; own shared state (PSA) is thread-safe, because ouranos_tls_config.h switches threading on
;;;; and the loader refuses a library built without it.

(in-package #:aion/tls)

;;; --- the callbacks and the registry they find engines through -------------------------

(defvar *engines* (make-hash-table) "Engine id -> ENGINE, for the callbacks.")
(defvar *engines-lock* (sb-thread:make-mutex :name "aion/tls engines"))
(defvar *next-engine-id* 0)

(defun %engine-by-id (id)
  (sb-thread:with-mutex (*engines-lock*) (gethash id *engines*)))

(defclass engine ()
  ((id :initarg :id :reader %id)
   (ssl :initarg :ssl :accessor %ssl)
   (context :initarg :context :accessor %context)   ; foreign intptr holding ID, passed to C
   (config :initarg :config :reader %config)
   (in :initform (make-array 0 :element-type '(unsigned-byte 8) :adjustable t :fill-pointer 0)
       :accessor %in)
   (in-start :initform 0 :accessor %in-start)
   (out :initform (make-array 0 :element-type '(unsigned-byte 8) :adjustable t :fill-pointer 0)
        :accessor %out)
   (peer-closed :initform nil :accessor %peer-closed)
   (hostname :initarg :hostname :initform nil :reader %hostname)
   ;; For a config with a verifier: T once it has accepted the peer's chain (#536, #1452).
   (verified :initform nil :accessor %verified)
   ;; On a client whose config has a verifier: the condition for a refusal the verifier made
   ;; during the handshake, held until ENGINE-HANDSHAKE can signal it outside mbedTLS's frames
   ;; (#1530).
   (verifier-condition :initform nil :accessor %verifier-condition)
   ;; A condition the config's server-name function signalled, held until ENGINE-HANDSHAKE can
   ;; signal it outside mbedTLS's frames (#125).
   (server-name-condition :initform nil :accessor %server-name-condition)
   ;; The name the server-name callback was first given in this handshake, and what it
   ;; returned to mbedTLS, as (NAME . CODE). A TLS 1.3 HelloRetryRequest makes mbedTLS run the
   ;; callback again for the second ClientHello; the cached answer is returned instead of
   ;; calling the server-name function twice (#125).
   (server-name-answer :initform nil :accessor %server-name-answer))
  (:documentation "One TLS connection, client or server by its config, over memory buffers."))

(cffi:defcallback %bio-send :int ((context :pointer) (buf :pointer) (len :size))
  (let ((engine (%engine-by-id (cffi:mem-ref context :intptr))))
    (if (null engine)
        -1
        (let ((out (%out engine)))
          (dotimes (i len) (vector-push-extend (cffi:mem-aref buf :unsigned-char i) out))
          len))))

(cffi:defcallback %bio-recv :int ((context :pointer) (buf :pointer) (len :size))
  (let ((engine (%engine-by-id (cffi:mem-ref context :intptr))))
    (if (null engine)
        -1
        (let* ((in (%in engine))
               (start (%in-start engine))
               (available (- (fill-pointer in) start)))
          (if (zerop available)
              +err-want-read+
              (let ((n (min len available)))
                (dotimes (i n) (setf (cffi:mem-aref buf :unsigned-char i) (aref in (+ start i))))
                (setf (%in-start engine) (+ start n))
                ;; Compact once everything fed has been consumed, so a long connection does not
                ;; keep every record it ever received.
                (when (= (%in-start engine) (fill-pointer in))
                  (setf (fill-pointer in) 0 (%in-start engine) 0))
                n))))))

;;; --- choosing a certificate by the name the client asks for (SNI, #125) ------------------

(defvar *running-engine* nil
  "The engine whose mbedtls_ssl_handshake or mbedtls_ssl_read is running on this thread. The
server-name callback runs inside one of those calls, on the same thread, and finds its engine
here.")

(defun %sni-name (name len)
  "The LEN octets at NAME as a string, one character per octet. A host name in SNI is ASCII
(RFC 6066 section 3); any other octet becomes the character with that code, so it cannot match
an ASCII name."
  (let ((s (make-string len)))
    (dotimes (i len s)
      (setf (char s i) (code-char (cffi:mem-aref name :unsigned-char i))))))

(defun %choose-certificate (engine ssl name)
  "Ask ENGINE's config's server-name function about NAME and act on the answer. Returns 0 to go
on with the handshake, or a non-zero value to end it with the unrecognized_name alert."
  (multiple-value-bind (chain key) (funcall (%server-name (%config engine)) name)
    (cond ((null chain) 0)
          ((eq chain :refuse) -1)
          ((and (typep chain 'certificate-chain) (typep key 'private-key)
                (%pointer chain) (%pointer key))
           (let ((code (%ssl-set-hs-own-cert ssl (%pointer chain) (%pointer key))))
             (if (zerop code) 0 (%check code "mbedtls_ssl_set_hs_own_cert"))))
          (t (error "aion/tls: a server-name function must return a certificate chain and its key, NIL or :REFUSE, not ~S and ~S"
                    chain key)))))

(cffi:defcallback %server-name-callback :int
    ((p :pointer) (ssl :pointer) (name :pointer) (len :size))
  (declare (ignore p))
  (let ((engine *running-engine*))
    (if (or (null engine) (null (%ssl engine)) (not (cffi:pointer-eq ssl (%ssl engine))))
        -1
        (let ((name (%sni-name name len))
              (answer (%server-name-answer engine)))
          (cond
            ;; The second ClientHello after a HelloRetryRequest. The certificate chosen the
            ;; first time is still in the handshake's list (mbedtls_ssl_set_hs_own_cert keeps
            ;; it until the handshake ends), so the earlier code is all that is needed. RFC
            ;; 8446 section 4.1.2 lets the second ClientHello change only a few named
            ;; extensions, and server_name is not one of them, so a different name is refused.
            (answer (if (string= name (car answer)) (cdr answer) -1))
            (t
             (let ((code
                     ;; Nothing may unwind through mbedTLS's frames, which would leave the
                     ;; context half-updated. A condition is kept on the engine, and
                     ;; ENGINE-HANDSHAKE signals it once mbedTLS has returned.
                     (handler-case (%choose-certificate engine ssl name)
                       (serious-condition (c)
                         (setf (%server-name-condition engine) c)
                         -1))))
               (setf (%server-name-answer engine) (cons name code))
               code)))))))

;;; --- a client's verifier, run while the server's certificate is being processed (#1530) ----
;;;
;;; mbedTLS calls the verify callback set with mbedtls_ssl_set_verify once for each certificate
;;; of the chain it built, the leaf last, at depth 0. On a client that happens while the
;;; server's Certificate message is processed, which in TLS 1.2 and TLS 1.3 alike is before the
;;; client writes a Certificate message of its own. Running the verifier there means a server it
;;; refuses never receives the client's certificate.
;;;
;;; The config verifies optionally with no CA certificates, so the chain mbedTLS built has no
;;; trusted root and is made only of what the server sent. The leaf is the first certificate the
;;; server sent, and the certificates after it in that list are the rest of what it sent, which
;;; is the chain ENGINE-PEER-CERTIFICATE-CHAIN-DER returns once the handshake is over.
;;;
;;; A non-zero return from the callback ends the handshake even with optional verification, and
;;; mbedTLS then sends the server a fatal access_denied alert. A zero return with flags set would
;;; not: optional verification ignores flags, so refusing through the flags would let the
;;; handshake go on.

(defun %crt-list-der (crt)
  "The DER octets of CRT and of every certificate after it in its list, as a list."
  (loop for c = crt then (%crt-next c)
        until (cffi:null-pointer-p c)
        collect (%crt-pointer-der c)))

(cffi:defcallback %verify-callback :int
    ((context :pointer) (crt :pointer) (depth :int) (flags :pointer))
  (declare (ignore flags))
  (let ((engine (%engine-by-id (cffi:mem-ref context :intptr))))
    (cond ((null engine) +err-x509-fatal-error+)
          ((/= depth 0) 0)
          ((%verified engine) 0)
          (t
           ;; Nothing may unwind through mbedTLS's frames. A refusal, or a condition the verifier
           ;; signals, is kept on the engine, and ENGINE-HANDSHAKE signals it once mbedTLS has
           ;; returned.
           (handler-case
               (let ((chain (%crt-list-der crt)))
                 (cond ((%call-verifier engine chain)
                        (setf (%verified engine) t)
                        0)
                       (t
                        (setf (%verifier-condition engine) (%refusal-condition engine chain))
                        +err-x509-fatal-error+)))
             (serious-condition (c)
               (setf (%verifier-condition engine) c)
               +err-x509-fatal-error+))))))

;;; --- making and freeing ----------------------------------------------------------------

(defun make-engine (config &key hostname)
  "A new ENGINE for one connection under CONFIG. For a client, HOSTNAME is the name the
server's certificate must be valid for; it is required, because without it mbedTLS would
accept any certificate the trusted CAs signed, for any name."
  (ensure-loaded)
  (when (and (eq (config-endpoint config) :client) (null hostname))
    (error "aion/tls: a client engine needs the HOSTNAME the server's certificate must name"))
  (let* ((ssl (%ssl-new))
         (id (sb-thread:with-mutex (*engines-lock*) (incf *next-engine-id*)))
         (context (cffi:foreign-alloc :intptr :initial-element id))
         (engine (make-instance 'engine :id id :ssl ssl :context context :config config
                                        :hostname hostname)))
    (when (cffi:null-pointer-p ssl) (error "aion/tls: out of memory allocating a connection"))
    (sb-thread:with-mutex (*engines-lock*) (setf (gethash id *engines*) engine))
    (handler-bind ((error (lambda (e) (declare (ignore e)) (free-engine engine))))
      (%check (%ssl-setup ssl (%pointer config)) "mbedtls_ssl_setup")
      ;; mbedTLS sends SNI from the name set here and also verifies against it. RFC 6066 does
      ;; not allow an IP address as SNI, so with a caller's verifier, which does the name
      ;; check itself and gets HOSTNAME from the engine, an IP literal is not set at all. A
      ;; config that trusts CA certificates needs the name set to verify it, and mbedTLS has no
      ;; way to verify against a name it does not also send.
      (when (and hostname (not (and (config-verifier config) (ip-literal-p hostname))))
        (%check (%ssl-set-hostname ssl hostname) "mbedtls_ssl_set_hostname"))
      ;; A client's verifier runs while the server's certificate is processed (#1530). A server's
      ;; verifier, from :VERIFY-CLIENT, still runs after the handshake: it decides only about a
      ;; chain that has already verified against :CLIENT-CA, and mbedTLS calls this callback
      ;; before it has decided that.
      (when (and (config-verifier config) (eq (config-endpoint config) :client))
        (%ssl-set-verify ssl (cffi:callback %verify-callback) context))
      (%ssl-set-bio ssl context (cffi:callback %bio-send) (cffi:callback %bio-recv)
                    (cffi:null-pointer)))
    engine))

(defun ip-literal-p (name)
  "Whether NAME is an IP address rather than a host name: four dot-separated decimal numbers, or
anything holding a colon (an IPv6 address, without the brackets a URL puts round it)."
  (or (find #\: name)
      (let ((parts (uiop:split-string name :separator ".")))
        (and (= 4 (length parts))
             (every (lambda (p) (and (plusp (length p)) (every #'digit-char-p p))) parts)))))

(defun free-engine (engine)
  "Free ENGINE's mbedTLS context. Idempotent. Its config is not freed."
  (let ((ssl (%ssl engine)) (context (%context engine)))
    (sb-thread:with-mutex (*engines-lock*) (remhash (%id engine) *engines*))
    (when ssl (setf (%ssl engine) nil) (%ssl-free ssl))
    (when context (setf (%context engine) nil) (cffi:foreign-free context)))
  (values))

;;; --- moving ciphertext -----------------------------------------------------------------

(defun engine-feed (engine octets &key (start 0) (end (length octets)))
  "Give ENGINE ciphertext the peer sent: OCTETS from START to END."
  (let ((in (%in engine)))
    (loop for i from start below end do (vector-push-extend (aref octets i) in)))
  (values))

(defun engine-output-pending-p (engine)
  (plusp (fill-pointer (%out engine))))

(defun engine-take-output (engine)
  "The ciphertext ENGINE has produced for the peer since the last call, as a fresh octet
vector, possibly empty. The caller must send it, in order."
  (let* ((out (%out engine))
         (octets (make-array (fill-pointer out) :element-type '(unsigned-byte 8))))
    (replace octets out)
    (setf (fill-pointer out) 0)
    octets))

;;; --- the connection --------------------------------------------------------------------

(defun %handshake-error (engine code)
  "The condition for a handshake that failed with CODE: TLS-VERIFY-ERROR when the peer's
certificate did not verify, with mbedTLS's own description of why, else TLS-ERROR.

mbedTLS 4.1.1 fails a handshake over the peer's certificate with one of three codes, and sets
verification flags with each: X509_CERT_VERIFY_FAILED for a chain that does not verify;
SSL_NO_CLIENT_CERTIFICATE, with BADCERT_MISSING, on a server that requires a client certificate
and got none; and SSL_BAD_CERTIFICATE, with BADCERT_EXT_KEY_USAGE, for a certificate whose
extended key usage does not allow its use (measured for #1452). All three are TLS-VERIFY-ERROR."
  (let ((flags (%ssl-get-verify-result (%ssl engine))))
    (if (and (member code (list +err-x509-cert-verify-failed+ +err-no-client-certificate+
                                +err-bad-certificate+))
             (plusp flags))
        (make-condition 'tls-verify-error
                        :code code :operation "mbedtls_ssl_handshake" :flags flags
                        :description (cffi:with-foreign-object (buf :char 512)
                                       (%x509-crt-verify-info buf 512 "" flags)
                                       (string-trim '(#\Newline #\Space)
                                                    (cffi:foreign-string-to-lisp buf))))
        (make-condition 'tls-error :code code :operation "mbedtls_ssl_handshake"
                                   :description (%strerror code)))))

(defun engine-handshake (engine)
  "Advance the handshake with whatever ciphertext has been fed. Returns :DONE once it has
finished, or :WANT-READ when it needs more from the peer. Either way, send
ENGINE-TAKE-OUTPUT afterwards. Signals TLS-ERROR, or TLS-VERIFY-ERROR, if it fails; the
alert telling the peer so is then in the output."
  (let ((code (let ((*running-engine* engine)) (%ssl-handshake (%ssl engine)))))
    (cond ((zerop code) (%run-verifier engine) :done)
          ((or (= code +err-want-read+) (= code +err-want-write+)) :want-read)
          ((%verifier-condition engine)
           (let ((c (%verifier-condition engine)))
             (setf (%verifier-condition engine) nil)
             (error c)))
          ((%server-name-condition engine)
           (let ((c (%server-name-condition engine)))
             (setf (%server-name-condition engine) nil)
             (error c)))
          (t (error (%handshake-error engine code))))))

(defun engine-peer-certificate-chain-der (engine)
  "The DER octets of every certificate the peer presented, the leaf first, as a list; NIL if
it presented none."
  (loop for crt = (%ssl-get-peer-cert (%ssl engine)) then (%crt-next crt)
        until (cffi:null-pointer-p crt)
        collect (%crt-pointer-der crt)))

(defun %peer-word (engine)
  "\"server\" for a client engine, whose peer is a server, and \"client\" for a server engine."
  (if (eq (config-endpoint (%config engine)) :client) "server" "client"))

(defun %send-refusal-alert (engine)
  "Queue a fatal bad_certificate alert in ENGINE's output. The verifier runs after mbedTLS has
finished the handshake, so mbedTLS has sent the peer no alert of its own, and a peer that is not
told waits for data that never comes (#1452). Its result is ignored: the refusal being reported
matters more than whether the alert could be written."
  (ignore-errors
   (%ssl-send-alert-message (%ssl engine) +alert-level-fatal+ +alert-bad-certificate+)))

(defun %call-verifier (engine chain)
  "Whether ENGINE's config's verifier accepts CHAIN, a list of DER octet vectors, leaf first. A
client's verifier is also given the engine's hostname. An empty CHAIN is refused without asking."
  (let ((verify (config-verifier (%config engine))))
    (and chain
         (if (eq (config-endpoint (%config engine)) :client)
             (funcall verify chain (%hostname engine))
             (funcall verify chain)))))

(defun %refusal-condition (engine chain)
  "The TLS-VERIFY-ERROR for a verifier that refused CHAIN by returning NIL, or for a peer that
presented no chain."
  (make-condition 'tls-verify-error
                  :code 0 :operation "the caller's certificate verifier" :flags 0
                  :description (if chain
                                   (format nil "the verifier refused the ~A's certificate chain"
                                           (%peer-word engine))
                                   (format nil "the ~A presented no certificate"
                                           (%peer-word engine)))))

(defun %run-verifier (engine)
  "Once the handshake is over, for an engine whose config has a verifier that has not yet
accepted: give it the peer's chain, and mark the engine verified only when it accepts. A client's
verifier has normally run already, during the handshake (#1530); this covers a handshake in which
mbedTLS processed no certificate from the server. A condition the verifier signals goes to the
caller. When it refuses, either way, a fatal alert for the peer is in the output."
  (when (and (config-verifier (%config engine)) (not (%verified engine)))
    (let* ((chain (engine-peer-certificate-chain-der engine))
           (accepted nil))
      (unwind-protect
           (setf accepted (%call-verifier engine chain))
        (unless accepted (%send-refusal-alert engine)))
      (unless accepted
        (error (%refusal-condition engine chain))))
    (setf (%verified engine) t)))

(defun %require-verified (engine)
  (when (and (config-verifier (%config engine)) (not (%verified engine)))
    (error 'tls-error :code 0 :operation "aion/tls"
                      :description (format nil "the ~A's certificate has not been accepted by the verifier"
                                           (%peer-word engine)))))

(defun engine-handshake-done-p (engine)
  (plusp (%handshake-over (%ssl engine))))

(defconstant +max-idle-reads+ 8
  "How many calls of mbedtls_ssl_read in a row may read nothing, with fed input still unread,
before ENGINE-READ stops asking. See the comment in ENGINE-READ.")

(defun engine-read (engine)
  "Decrypt what has been fed. Returns the plaintext as an octet vector, possibly empty when
a whole record has not arrived yet, or :EOF once the peer has sent close_notify."
  (%require-verified engine)
  (let ((result (make-array 0 :element-type '(unsigned-byte 8) :adjustable t :fill-pointer 0)))
    (cffi:with-foreign-object (buf :unsigned-char 16384)
      (loop with idle = 0
            do
        (let* ((before (%in-start engine))
               (n (let ((*running-engine* engine)) (%ssl-read (%ssl engine) buf 16384))))
          (cond ((plusp n)
                 (dotimes (i n) (vector-push-extend (cffi:mem-aref buf :unsigned-char i) result)))
                ;; WANT-READ does not always mean the fed ciphertext is used up. A TLS 1.3 server
                ;; may send session tickets after the handshake (OpenSSL sends two). mbedTLS
                ;; 4.1.1 handles a ticket over several calls of mbedtls_ssl_read, measured
                ;; against example.com: WANT-READ having read the ticket's record, then
                ;; RECEIVED-NEW-SESSION-TICKET, then WANT-READ again reading nothing, while the
                ;; response's records were still unread here. Returning at the first WANT-READ
                ;; made the caller wait on the network for data it already had, and a server
                ;; that closed after its response was reported as a truncated stream (#536).
                ;; So read again while fed input is still unread, or while mbedTLS says it holds
                ;; input it has not processed (mbedtls_ssl_check_pending). A call that reads
                ;; nothing and reports no ticket counts as idle, and after +MAX-IDLE-READS+ of
                ;; them in a row this returns, so mbedTLS refusing the input for good cannot
                ;; loop here.
                ((or (= n +err-want-read+) (= n +err-want-write+))
                 (if (= (%in-start engine) before) (incf idle) (setf idle 0))
                 (unless (and (< idle +max-idle-reads+)
                              (or (< (%in-start engine) (fill-pointer (%in engine)))
                                  (plusp (%ssl-check-pending (%ssl engine)))))
                   (return)))
                ;; A TLS 1.3 server may send session tickets after the handshake. We keep no
                ;; sessions, so a ticket is read and dropped. A ticket is progress: several can
                ;; share one record, so none of them reads input, and counting them as idle
                ;; stopped the loop after +MAX-IDLE-READS+ tickets with the response still
                ;; buffered (the hub's review of #913).
                ((= n +err-received-new-session-ticket+) (setf idle 0))
                ((or (zerop n) (= n +err-peer-close-notify+))
                 (setf (%peer-closed engine) t)
                 (return))
                (t (%check n "mbedtls_ssl_read"))))))
    (if (and (zerop (length result)) (%peer-closed engine))
        :eof
        (coerce result '(simple-array (unsigned-byte 8) (*))))))

(defun engine-write (engine octets &key (start 0) (end (length octets)))
  "Encrypt OCTETS from START to END. The ciphertext is in ENGINE-TAKE-OUTPUT afterwards.
All of it is consumed: SEND never refuses, so mbedtls_ssl_write only returns short when a
record is full, and the loop writes the rest."
  (%require-verified engine)
  (let ((n (- end start)))
    (when (plusp n)
      (cffi:with-foreign-object (buf :unsigned-char n)
        (loop for i from 0 below n do (setf (cffi:mem-aref buf :unsigned-char i) (aref octets (+ start i))))
        (let ((done 0))
          (loop while (< done n)
                do (let ((w (%ssl-write (%ssl engine) (cffi:inc-pointer buf done) (- n done))))
                     (cond ((plusp w) (incf done w))
                           ((or (= w +err-want-read+) (= w +err-want-write+))
                            (error "aion/tls: mbedtls_ssl_write asked to wait, which a memory buffer never needs"))
                           (t (%check w "mbedtls_ssl_write")))))))))
  (values))

(defun engine-close-notify (engine)
  "Tell the peer we are closing. The alert is in ENGINE-TAKE-OUTPUT afterwards."
  (let ((code (%ssl-close-notify (%ssl engine))))
    (unless (or (zerop code) (= code +err-want-read+) (= code +err-want-write+))
      (%check code "mbedtls_ssl_close_notify")))
  (values))

(defun engine-version (engine)
  "The negotiated protocol version, as +TLS-1.2+ or +TLS-1.3+."
  (%version-number (%ssl engine)))

(defun engine-alpn-protocol (engine)
  "The application protocol the handshake agreed on, such as \"http/1.1\", or NIL when the
client offered none (#125)."
  (let ((p (%ssl-get-alpn-protocol (%ssl engine))))
    (unless (cffi:null-pointer-p p) (cffi:foreign-string-to-lisp p))))

(defun engine-ciphersuite (engine)
  "mbedTLS's name for the negotiated cipher suite."
  (%ssl-get-ciphersuite (%ssl engine)))

(defun engine-peer-certificate-der (engine)
  "The DER octets of the certificate the peer presented, or NIL if it presented none."
  (let ((crt (%ssl-get-peer-cert (%ssl engine))))
    (unless (cffi:null-pointer-p crt) (%crt-pointer-der crt))))
