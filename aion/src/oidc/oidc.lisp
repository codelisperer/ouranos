;;;; oidc.lisp --- aion/oidc: discovery, the code flow, and the checks of an ID token (#1505)
;;;;
;;;; References are to OpenID Connect Core 1.0 ("Core"), Discovery 1.0 and RP-Initiated Logout 1.0.

(cl:in-package #:aion/oidc)

;;; --- the condition ---------------------------------------------------------------------

(define-condition sign-in-refused (error)
  ((reason :initarg :reason :reader sign-in-refused-reason)
   (detail :initarg :detail :reader sign-in-refused-detail)
   (code :initarg :code :initform nil :reader sign-in-refused-code)
   (provider-code :initarg :provider-code :initform nil :reader sign-in-refused-provider-code))
  (:report (lambda (c s)
             (format s "OpenID Connect sign-in refused: ~A~@[ (~A~@[ ~A~])~]"
                     (sign-in-refused-detail c) (sign-in-refused-code c)
                     (sign-in-refused-provider-code c))))
  (:documentation
   "Signalled for every sign-in that does not end in a checked ID token. REASON is a keyword:

  :CONFIGURATION         a setting is missing or wrong
  :PROVIDER-UNREACHABLE  a request to the provider failed, or its answer was not usable
  :METADATA              the provider's discovery document or keys do not check out
  :UNKNOWN-SIGN-IN       the browser came back with a state that is not waiting in its session
  :PROVIDER-ERROR        the provider answered with an OAuth error, such as access_denied
  :TOKEN-EXCHANGE        the token endpoint refused the code
  :ID-TOKEN              the ID token failed a check
  :SIGNATURE-UNAVAILABLE OpenSSL could not be loaded or could not make the check
  :NOT-ALLOWED           the app refused this user (signalled by hyperion/oidc)

CODE is the OAuth `error' the provider sent, or NIL. PROVIDER-CODE is the AADSTS number Entra ID puts
in its error description, or NIL. Both are kept only when they look like codes, and the rest of the
description is dropped, so the report is safe to log."))

(defun %refuse (reason control &rest arguments)
  (error 'sign-in-refused :reason reason :detail (apply #'format nil control arguments)))

(defun %code-like (value)
  "VALUE when it is a short string of letters, digits and _ - ., as an OAuth error code is, or NIL."
  (and (stringp value) (<= 1 (length value) 64)
       (every (lambda (c) (and (< (char-code c) 128) (or (alphanumericp c) (find c "_-.")))) value)
       value))

(defun %aadsts (description)
  "The first AADSTS number in DESCRIPTION, such as \"AADSTS54005\", or NIL."
  (let ((at (and (stringp description) (search "AADSTS" description))))
    (when at
      (let* ((from (+ at 6))
             (end (or (position-if-not #'digit-char-p description :start from) (length description))))
        (and (< 0 (- end from) 12) (subseq description at end))))))

(defun %refuse-with-code (reason detail code description)
  (error 'sign-in-refused :reason reason :detail detail :code (%code-like code)
                          :provider-code (%aadsts description)))

;;; --- small pieces ----------------------------------------------------------------------

(defun %unix-now () (- (get-universal-time) 2208988800))

(defun %base64url (octets)
  (string-right-trim "=" (substitute #\_ #\/ (substitute #\- #\+ (cl-base64:usb8-array-to-base64-string octets)))))

(defun %octets (string) (sb-ext:string-to-octets string :external-format :utf-8))

(defun %base64url-octets (string)
  "The octets STRING encodes in base64url without padding (RFC 7515, section 2), or NIL when it is not
such an encoding: another character, padding, a length no encoding has, or unused bits that are set."
  (when (and (stringp string) (/= 1 (mod (length string) 4)))
    (let ((out (make-array (floor (* 3 (length string)) 4) :element-type '(unsigned-byte 8)))
          (acc 0) (bits 0) (at 0))
      (loop for c across string
            for v = (position c "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_")
            do (unless v (return-from %base64url-octets nil))
               (setf acc (logior (ash acc 6) v))
               (incf bits 6)
               (when (>= bits 8)
                 (decf bits 8)
                 (setf (aref out at) (ldb (byte 8 bits) acc)
                       acc (ldb (byte bits 0) acc))
                 (incf at)))
      (and (zerop acc) out))))

(defun %json-object (string)
  "STRING parsed as a JSON object, a hash table, or NIL."
  (let ((v (ignore-errors (jzon:parse string))))
    (and (hash-table-p v) v)))

(defun %json-object-of-octets (octets)
  (and octets
       (%json-object (handler-case (sb-ext:octets-to-string octets :external-format '(:utf-8 :replacement nil))
                       (error () nil)))))

(defun %list-of-strings (value)
  "The strings in VALUE, a JSON array, as a list. Anything else is the empty list. A Lisp string is a
vector too, so it is ruled out by name."
  (and (vectorp value) (not (stringp value))
       (remove-if-not #'stringp (coerce value 'list))))

(defun %same-secret-p (a b)
  "STRING= in a time that does not depend on where A and B differ."
  (and (stringp a) (stringp b)
       (let ((a (%octets a)) (b (%octets b)))
         (and (= (length a) (length b))
              (zerop (reduce #'logior (map 'list #'logxor a b) :initial-value 0))))))

(defun %host-of (url) (or (ignore-errors (quri:uri-host (quri:uri url))) "?"))

(defun %safe-url-p (url)
  "Whether URL is https, or http to this machine."
  (let* ((uri (and (stringp url) (ignore-errors (quri:uri url))))
         (scheme (and uri (quri:uri-scheme uri)))
         (host (and uri (http:url-host url))))
    (and host (plusp (length host))
         (null (quri:uri-userinfo uri))
         (or (string-equal scheme "https")
             (and (string-equal scheme "http") (http:loopback-host-p host))))))

(defun %with-query (url parameters)
  "URL with PARAMETERS, an alist, added to its query."
  (format nil "~A~A~A" url (if (find #\? url) "&" "?") (quri:url-encode-params parameters)))

;;; --- the provider ----------------------------------------------------------------------

(defstruct (provider (:constructor %make-provider))
  "One OpenID Connect provider and this app's registration there. Make it with MAKE-PROVIDER."
  issuer client-id client-secret redirect-uri post-sign-out-uri scopes parameters
  timeout deadline retry-after clock-skew sign-in-lifetime metadata-lifetime key-refetch-interval ca-path clock
  (lock (sb-thread:make-mutex :name "aion/oidc provider"))
  (metadata nil)                        ; (document . read-at) or NIL
  (keys nil)                            ; (list-of-JWKs . read-at) or NIL
  (failure nil)                         ; (SIGN-IN-REFUSED . when) of the last failed read, or NIL
  (reading (sb-thread:make-mutex :name "aion/oidc reading")))   ; held by the one thread that reads

(defmethod print-object ((p provider) stream)
  (print-unreadable-object (p stream :type t)
    (format stream "~A client ~A" (provider-issuer p) (provider-client-id p))))

(defun make-provider (&key issuer client-id client-secret redirect-uri post-sign-out-uri
                           (scopes '("openid" "profile" "email")) parameters
                           (timeout 10) (deadline 30) (retry-after 5) (clock-skew 60) (sign-in-lifetime 600)
                           (metadata-lifetime 3600) (key-refetch-interval 10) ca-path
                           (clock #'%unix-now))
  "The provider at ISSUER, where this app is registered as CLIENT-ID.

ISSUER is the issuer URL exactly as the provider's tokens state it, for example
https://sso.example/realms/staff for Keycloak; ENTRA-ISSUER builds Microsoft Entra ID's.
CLIENT-SECRET is a string or an AION/SECRET, or NIL for a public client, which PKCE alone protects.
REDIRECT-URI is the app's address for the browser's return, exactly as registered.
POST-SIGN-OUT-URI, when given, is where the provider sends the browser after a sign-out; it must be
registered too. ISSUER and every address the provider names must be https, or http on this machine.

SCOPES must hold \"openid\". PARAMETERS is an alist of further parameters for the authorization
request, such as ((\"prompt\" . \"select_account\")).

TIMEOUT bounds each connect and each read, in seconds, and DEADLINE each whole request, so a provider
that sends a few octets at a time cannot hold a sign-in for longer. A request that goes through this
process's HTTP proxy has only TIMEOUT. When the discovery document or the keys cannot be read, a sign-in
that needs them in the next RETRY-AFTER seconds is refused at once instead of waiting as well; 0 turns
that off. CLOCK-SKEW is how many seconds the provider's
clock may differ from this one. SIGN-IN-LIFETIME is how long a started sign-in may take.
METADATA-LIFETIME is how long the discovery document and the signing keys are kept. A token signed by
a key that is not among them causes one more read of the keys, unless they were read less than
KEY-REFETCH-INTERVAL seconds ago. CA-PATH is a file of trust roots for a provider whose certificate
an internal authority issued. CLOCK returns the time as Unix seconds; tests replace it.

Nothing is requested here. Signals SIGN-IN-REFUSED with :CONFIGURATION for a setting that is wrong."
  (flet ((text (value name)
           (unless (and (stringp value) (plusp (length value)))
             (%refuse :configuration "the ~A is not set" name)))
         (url (value name)
           (unless (%safe-url-p value)
             (%refuse :configuration "the ~A is not an https URL" name))))
    (text issuer "issuer")
    (url issuer "issuer")
    (when (or (find #\? issuer) (find #\# issuer))
      (%refuse :configuration "the issuer has a query or a fragment"))
    (text client-id "client id")
    (url redirect-uri "redirect URI")
    (when post-sign-out-uri (url post-sign-out-uri "post-sign-out URI"))
    (unless (member "openid" scopes :test #'equal)
      (%refuse :configuration "the scopes do not include openid"))
    (when (equal client-secret "") (%refuse :configuration "the client secret is empty")))
  (%make-provider :issuer issuer :client-id client-id
                  :client-secret (if (stringp client-secret) (secret:make-secret client-secret) client-secret)
                  :redirect-uri redirect-uri :post-sign-out-uri post-sign-out-uri
                  :scopes scopes :parameters parameters :timeout timeout
                  :deadline deadline :retry-after retry-after :clock-skew clock-skew
                  :sign-in-lifetime sign-in-lifetime :metadata-lifetime metadata-lifetime
                  :key-refetch-interval key-refetch-interval :ca-path ca-path :clock clock))

(defun entra-issuer (tenant-id)
  "Microsoft Entra ID's issuer for the tenant with TENANT-ID, its directory id. The names \"common\",
\"organizations\" and \"consumers\" are refused: they stand for many tenants, so no token is issued by
them, and accepting any tenant's token would let anyone with a Microsoft account sign in. The tenant that
holds every personal Microsoft account is refused too."
  (unless (and (stringp tenant-id) (= 36 (length tenant-id))
               (loop for c across tenant-id for i from 0
                     always (if (member i '(8 13 18 23)) (char= c #\-) (digit-char-p c 16))))
    (%refuse :configuration "the Entra tenant id is not a directory id, such as 00000000-0000-0000-0000-000000000000"))
  (when (string-equal tenant-id "9188040d-6c67-4c5b-b112-36a304b66dad")
    (%refuse :configuration "the Entra tenant id is the one for personal Microsoft accounts, which anyone can have"))
  (format nil "https://login.microsoftonline.com/~(~A~)/v2.0" tenant-id))

(defun provider-from-environment (&rest options)
  "A provider from the environment variables OIDC_ISSUER, OIDC_CLIENT_ID, OIDC_CLIENT_SECRET,
OIDC_REDIRECT_URI and OIDC_POST_SIGN_OUT_URI, or NIL when none of the first four is set, so that an app
can leave this sign-in switched off. The secret and the last one may be left out. When only some of the
others are set, this signals SIGN-IN-REFUSED naming a missing one, because a half-configured sign-in is
a mistake. OPTIONS go to MAKE-PROVIDER as well, and win over the environment."
  (flet ((env (name) (let ((v (uiop:getenv name))) (and v (plusp (length v)) v))))
    (let ((issuer (env "OIDC_ISSUER")) (client (env "OIDC_CLIENT_ID"))
          (secret (env "OIDC_CLIENT_SECRET")) (redirect (env "OIDC_REDIRECT_URI")))
      (when (or issuer client secret redirect)
        (loop for (value key name) in `((,issuer :issuer "OIDC_ISSUER")
                                        (,client :client-id "OIDC_CLIENT_ID")
                                        (,redirect :redirect-uri "OIDC_REDIRECT_URI"))
              unless (or value (getf options key))
                do (%refuse :configuration "~A is not set, and other OIDC settings are" name))
        (apply #'make-provider
               (append options
                       (list :issuer issuer :client-id client :client-secret secret
                             :redirect-uri redirect
                             :post-sign-out-uri (env "OIDC_POST_SIGN_OUT_URI"))))))))

;;; --- requests to the provider ----------------------------------------------------------

(defun %request (provider method url &key headers content)
  "One request to the provider, following no redirect, so a code or the client secret is sent only to
the address the discovery document names."
  (handler-case
      (http:send-request
       (http:make-request :method method :url url :content content
                          :headers (acons "Accept" "application/json" headers)
                          :connect-timeout (provider-timeout provider)
                          :read-timeout (provider-timeout provider)
                          :follow-redirects nil :max-body-bytes (* 1024 1024)
                          :ca-path (provider-ca-path provider))
       '() :deadline (if (http:proxied-p url) nil (provider-deadline provider)))
    (http:http-error (e)
      ;; The class says what went wrong, such as an untrusted certificate, and holds no data.
      (%refuse :provider-unreachable "a request to ~A failed: ~(~A~)" (%host-of url) (type-of e)))))

(defun %get-json (provider url what)
  (let ((response (%request provider :get url)))
    (unless (= 200 (http:response-status response))
      (%refuse :provider-unreachable "~A answered ~D for its ~A" (%host-of url)
               (http:response-status response) what))
    (or (%json-object (http:response-body response))
        (%refuse :provider-unreachable "~A's ~A is not a JSON object" (%host-of url) what))))

(defun %read-metadata (provider)
  "The provider's discovery document, checked. The issuer in it must be the configured one, character
for character (Discovery, section 4.3), or the document describes another provider."
  (let* ((issuer (provider-issuer provider))
         (doc (%get-json provider
                         (format nil "~A/.well-known/openid-configuration" (string-right-trim "/" issuer))
                         "discovery document")))
    (unless (equal issuer (gethash "issuer" doc))
      (%refuse :metadata "the discovery document names another issuer than the configured one"))
    (dolist (name '("authorization_endpoint" "token_endpoint" "jwks_uri"))
      (unless (%safe-url-p (gethash name doc))
        (%refuse :metadata "the discovery document's ~A is not an https URL" name)))
    (let ((end (gethash "end_session_endpoint" doc)))
      (unless (or (null end) (eq end 'null) (%safe-url-p end))
        (%refuse :metadata "the discovery document's end_session_endpoint is not an https URL")))
    (let ((methods (%list-of-strings (gethash "code_challenge_methods_supported" doc))))
      ;; Entra ID supports S256 and does not list it, so only a list without S256 is refused.
      (when (and methods (not (member "S256" methods :test #'string=)))
        (%refuse :metadata "the provider does not support PKCE with S256")))
    doc))

(defun %fresh-p (provider entry seconds)
  (and entry (< -1 (- (funcall (provider-clock provider)) (cdr entry)) seconds)))

(defun %cached (provider reader writer seconds read)
  "The document PROVIDER keeps under READER, an entry (document . read-at), when it is less than SECONDS
old; otherwise what READ, a function, returns, kept through WRITER.

One thread reads at a time. The others wait for it, and take what it read or are refused as it was, so a
provider that does not answer costs all of them one wait and not one each. A refusal is remembered, and
signalled again without a request, for the provider's RETRY-AFTER seconds."
  (flet ((state ()
           (sb-thread:with-mutex ((provider-lock provider))
             (values (funcall reader provider) (provider-failure provider))))
         (keep (entry failure)
           (sb-thread:with-mutex ((provider-lock provider))
             (when entry (funcall writer entry provider))
             (setf (provider-failure provider) failure))))
    (multiple-value-bind (entry failure) (state)
      (cond ((%fresh-p provider entry seconds) (car entry))
            ((%fresh-p provider failure (provider-retry-after provider)) (error (car failure)))
            (t
             (sb-thread:with-mutex ((provider-reading provider))
               (multiple-value-bind (entry-now failure-now) (state)
                 (cond ((and entry-now (not (eq entry-now entry))) (car entry-now))
                       ((and failure-now (not (eq failure-now failure))) (error (car failure-now)))
                       (t
                        (let ((document (handler-bind
                                            ((sign-in-refused
                                               (lambda (e) (keep nil (cons e (funcall (provider-clock provider)))))))
                                          (funcall read))))
                          (keep (cons document (funcall (provider-clock provider))) nil)
                          document))))))))))

(defun discover (provider)
  "The provider's discovery document, a hash table, read once per METADATA-LIFETIME. An app may call
this when it starts, to find a wrong issuer before any user does."
  (%cached provider #'provider-metadata #'(setf provider-metadata) (provider-metadata-lifetime provider)
           (lambda () (%read-metadata provider))))

(defun %keys (provider &optional again)
  "The provider's signing keys, a list of hash tables. With AGAIN they are read again unless they were
read less than KEY-REFETCH-INTERVAL seconds ago."
  ;; Found before the wait for the keys starts, because DISCOVER may have to read as well.
  (let ((url (gethash "jwks_uri" (discover provider))))
    (%cached provider #'provider-keys #'(setf provider-keys)
             (if again (provider-key-refetch-interval provider) (provider-metadata-lifetime provider))
             (lambda ()
               (let ((value (gethash "keys" (%get-json provider url "key set"))))
                 (or (and (vectorp value) (not (stringp value))
                          (remove-if-not #'hash-table-p (coerce value 'list)))
                     (%refuse :metadata "the provider's key set holds no keys")))))))

;;; --- starting --------------------------------------------------------------------------

(defun start-sign-in (provider &key return-to parameters)
  "Start a sign-in. Returns the address to send the browser to, and a PENDING to keep in that browser's
session and give to FINISH-SIGN-IN. PENDING is a plist of strings and integers, so any session store
can hold it. It holds the PKCE verifier and the nonce, so it must not reach the browser or a log.
RETURN-TO, a string, is kept in it for the app. PARAMETERS is an alist added to the provider's own."
  (let* ((metadata (discover provider))
         (state (%base64url (rnd:random-octets 32)))
         (nonce (%base64url (rnd:random-octets 32)))
         (verifier (%base64url (rnd:random-octets 32))))
    (values
     (%with-query
      (gethash "authorization_endpoint" metadata)
      (append (list (cons "response_type" "code")
                    (cons "client_id" (provider-client-id provider))
                    (cons "redirect_uri" (provider-redirect-uri provider))
                    (cons "scope" (format nil "~{~A~^ ~}" (provider-scopes provider)))
                    (cons "state" state)
                    (cons "nonce" nonce)
                    (cons "code_challenge" (%challenge verifier))
                    (cons "code_challenge_method" "S256"))
              (provider-parameters provider) parameters))
     (list :state state :nonce nonce :verifier verifier
           :expires-at (+ (funcall (provider-clock provider)) (provider-sign-in-lifetime provider))
           :return-to return-to))))

(defun %hex-octets (hex)
  (let ((out (make-array (floor (length hex) 2) :element-type '(unsigned-byte 8))))
    (dotimes (i (length out) out)
      (setf (aref out i) (parse-integer hex :start (* 2 i) :end (* 2 (1+ i)) :radix 16)))))

(defun %challenge (verifier)
  "The S256 code challenge for VERIFIER (RFC 7636, section 4.2), hashed by OpenSSL."
  (handler-case (%base64url (%hex-octets (evp:sha256 (%octets verifier))))
    ((or evp:evp-unavailable evp:evp-failed) (e)
      (%refuse :signature-unavailable "~A" e))))

(defun pending-state (pending) "PENDING's `state', which the browser brings back." (getf pending :state))

(defun pending-expired-p (provider pending)
  (<= (getf pending :expires-at 0) (funcall (provider-clock provider))))

;;; --- the ID token ----------------------------------------------------------------------

(defun %candidate-keys (keys kid algorithm)
  "Those of KEYS that may have signed a token with KID and ALGORITHM."
  (remove-if-not
   (lambda (key)
     (flet ((is-or-absent (name value)
              (multiple-value-bind (v present) (gethash name key)
                (or (not present) (equal v value)))))
       (and (if kid (equal kid (gethash "kid" key)) t)
            (is-or-absent "use" "sig")
            (is-or-absent "alg" algorithm)
            (if (string= algorithm "RS256")
                (equal "RSA" (gethash "kty" key))
                (and (equal "EC" (gethash "kty" key)) (equal "P-256" (gethash "crv" key)))))))
   keys))

(defun %find-key (provider kid algorithm)
  "The one key for KID and ALGORITHM. When there is none, the keys are read again once, because a
provider publishes a new key before it signs with it. A token with no kid is accepted only when one
key could have signed it (Core, section 10.1)."
  (let ((found (or (%candidate-keys (%keys provider) kid algorithm)
                   (%candidate-keys (%keys provider t) kid algorithm))))
    (cond ((null found) (%refuse :id-token "the ID token is signed by a key the provider does not publish"))
          ((rest found) (%refuse :id-token "the ID token does not say which of the provider's keys signed it"))
          (t (first found)))))

(defun %signature-good-p (algorithm key message signature)
  (flet ((part (name)
           (or (%base64url-octets (gethash name key))
               (%refuse :metadata "the provider's key has no usable ~A" name))))
    (handler-case
        (if (string= algorithm "RS256")
            (evp:verify-rs256 message signature :n (part "n") :e (part "e"))
            (evp:verify-es256 message signature :x (part "x") :y (part "y")))
      (evp:key-refused (e) (%refuse :metadata "the provider's key is refused: ~A" (evp:key-refused-reason e)))
      ((or evp:evp-unavailable evp:evp-failed) (e) (%refuse :signature-unavailable "~A" e)))))

(defun %signed-claims (provider token)
  "The claims of TOKEN, a compact JSON Web Signature, once its signature is checked."
  (let* ((one (and (stringp token) (position #\. token)))
         (two (and one (position #\. token :start (1+ one)))))
    (unless (and two (not (find #\. token :start (1+ two))))
      (%refuse :id-token "the ID token is not a signed token of three parts"))
    (let* ((header (or (%json-object-of-octets (%base64url-octets (subseq token 0 one)))
                       (%refuse :id-token "the ID token's header is not readable")))
           (signature (or (%base64url-octets (subseq token (1+ two)))
                          (%refuse :id-token "the ID token's signature is not readable")))
           (algorithm (gethash "alg" header))
           (kid (gethash "kid" header)))
      ;; Only these two, whatever the key set or the header says. `none' and the HMAC algorithms,
      ;; which would take the public key as a shared secret, end here.
      (unless (member algorithm '("RS256" "ES256") :test #'equal)
        (%refuse :id-token "the ID token is signed with an algorithm other than RS256 and ES256"))
      (when (nth-value 1 (gethash "crit" header))
        (%refuse :id-token "the ID token's header has a critical extension, and none is supported"))
      (unless (or (null kid) (stringp kid)) (%refuse :id-token "the ID token's kid is not a string"))
      (unless (%signature-good-p algorithm (%find-key provider kid algorithm)
                                 (%octets (subseq token 0 two)) signature)
        (%refuse :id-token "the ID token's signature does not match"))
      (or (%json-object-of-octets (%base64url-octets (subseq token (1+ one) two)))
          (%refuse :id-token "the ID token's claims are not readable")))))

(defun %check-audience (provider claims)
  (let* ((client (provider-client-id provider))
         (aud (gethash "aud" claims))
         (azp (gethash "azp" claims))
         ;; Entra ID sends one audience as a string. A Lisp string is a vector, so without the
         ;; first test it would read as a list of many, and no Entra ID token holds an azp.
         (audiences (if (stringp aud) (list aud) (%list-of-strings aud))))
    (unless (member client audiences :test #'string=)
      (%refuse :id-token "the ID token is for another client"))
    (when (and (rest audiences) (null azp))
      (%refuse :id-token "the ID token has several audiences and no azp"))
    (when (and azp (not (equal azp client)))
      (%refuse :id-token "the ID token's azp is another client"))))

(defun %check-times (provider claims)
  (let ((now (funcall (provider-clock provider))) (skew (provider-clock-skew provider))
        (exp (gethash "exp" claims)) (iat (gethash "iat" claims)))
    (unless (realp exp) (%refuse :id-token "the ID token has no exp"))
    (unless (realp iat) (%refuse :id-token "the ID token has no iat"))
    (unless (< now (+ exp skew)) (%refuse :id-token "the ID token has expired"))
    (unless (<= iat (+ now skew)) (%refuse :id-token "the ID token was issued in the future"))
    (multiple-value-bind (nbf present) (gethash "nbf" claims)
      (when (and present (not (and (realp nbf) (<= nbf (+ now skew)))))
        (%refuse :id-token "the ID token is not valid yet")))))

(defun verify-id-token (provider token &key nonce)
  "The claims of TOKEN, an ID token, as a hash table, once every check has passed (Core, section
3.1.3.7): the signature, by a key the provider publishes; iss, aud and azp; exp, iat and nbf, within the
provider's CLOCK-SKEW; the nonce, which must be NONCE; and sub. Signals SIGN-IN-REFUSED otherwise.
NONCE is required: a token accepted without one could have been taken from another sign-in."
  (unless (stringp nonce) (%refuse :id-token "no nonce was given to check"))
  (let ((claims (%signed-claims provider token)))
    (unless (equal (provider-issuer provider) (gethash "iss" claims))
      (%refuse :id-token "the ID token is from another issuer"))
    (%check-audience provider claims)
    (%check-times provider claims)
    (unless (%same-secret-p nonce (gethash "nonce" claims))
      (%refuse :id-token "the ID token's nonce is not this sign-in's"))
    (let ((sub (gethash "sub" claims)))
      (unless (and (stringp sub) (<= 1 (length sub) 255))
        (%refuse :id-token "the ID token has no usable sub")))
    claims))

;;; --- the identity ----------------------------------------------------------------------

(defstruct (identity (:constructor %make-identity (claims id-token)))
  "A user a provider signed in. CLAIMS is the ID token's claims, a hash table as the provider sent them.
ID-TOKEN is the token itself, an AION/SECRET, for SIGN-OUT-URL."
  claims id-token)

(defmethod print-object ((i identity) stream)
  "Print no claim: they are the user's name and address."
  (print-unreadable-object (i stream :type t :identity t)))

(defun identity-claim (identity name)
  "The claim NAME, such as \"email\", or NIL when it is absent or null."
  (let ((v (gethash name (identity-claims identity)))) (if (eq v 'null) nil v)))

(defun identity-subject (identity)
  "The `sub' claim. With the issuer it names the user for good; an email address or a user name can be
changed, and given to someone else, so an app links its own records to this."
  (identity-claim identity "sub"))

(defun identity-roles (identity)
  "The user's roles, a list of strings: the top-level `roles' claim, where Entra ID puts app roles, and
`realm_access.roles', where Keycloak puts realm roles, without repeats."
  (let ((realm (identity-claim identity "realm_access")))
    (remove-duplicates (append (%list-of-strings (identity-claim identity "roles"))
                               (and (hash-table-p realm) (%list-of-strings (gethash "roles" realm))))
                       :test #'string= :from-end t)))

(defun identity-groups (identity)
  "The strings in the `groups' claim. Entra ID sends group ids there, not names.

The second value is true when the token says the list was left out. Entra ID does that for a user in
more than about 200 groups. The list is then empty although the user has groups, so an app that decides
by group must ask the provider, or have the provider send only the groups assigned to the app."
  (let ((elsewhere (identity-claim identity "_claim_names")))
    (values (%list-of-strings (identity-claim identity "groups"))
            (or (and (hash-table-p elsewhere) (nth-value 1 (gethash "groups" elsewhere)))
                (eq t (identity-claim identity "hasgroups"))))))

(defun identity-organizations (identity)
  "The aliases of the organizations in Keycloak's `organization' claim, a list of strings. Keycloak sends
an array of aliases, or an object with one member per alias, depending on the scope's mapper."
  (let ((v (identity-claim identity "organization")))
    (if (hash-table-p v)
        (loop for alias being the hash-keys of v collect alias)
        (%list-of-strings v))))

;;; --- finishing -------------------------------------------------------------------------

(defun %param (parameters name) (cdr (assoc name parameters :test #'equal)))

(defun %client-authentication (provider metadata)
  "How this client identifies itself to the token endpoint: headers, and form parameters. HTTP Basic
unless the provider's document leaves it out and lists the secret in the form (Core, section 9)."
  (let ((id (provider-client-id provider)) (secret (provider-client-secret provider))
        (methods (%list-of-strings (gethash "token_endpoint_auth_methods_supported" metadata))))
    (cond ((null secret) (values '() (list (cons "client_id" id))))
          ((or (null methods) (member "client_secret_basic" methods :test #'string=))
           ;; Each part is form-encoded before the colon joins them (RFC 6749, section 2.3.1).
           (values (list (cons "Authorization"
                               (format nil "Basic ~A"
                                       (cl-base64:usb8-array-to-base64-string
                                        (%octets (format nil "~A:~A" (quri:url-encode id)
                                                         (quri:url-encode (secret:reveal secret))))))))
                   '()))
          ((member "client_secret_post" methods :test #'string=)
           (values '() (list (cons "client_id" id) (cons "client_secret" (secret:reveal secret)))))
          (t (%refuse :metadata "the provider takes no client secret at its token endpoint")))))

(defun %exchange (provider code verifier)
  "The ID token the token endpoint gives for CODE."
  (let* ((metadata (discover provider)) (endpoint (gethash "token_endpoint" metadata)))
    (multiple-value-bind (headers client) (%client-authentication provider metadata)
      (let* ((response (%request provider :post endpoint :headers headers
                                 :content (append (list (cons "grant_type" "authorization_code")
                                                        (cons "code" code)
                                                        (cons "redirect_uri" (provider-redirect-uri provider))
                                                        (cons "code_verifier" verifier))
                                                  client)))
             (status (http:response-status response))
             (doc (%json-object (http:response-body response))))
        (unless (and (= 200 status) doc)
          (%refuse-with-code :token-exchange (format nil "the token endpoint answered ~D" status)
                             (and doc (gethash "error" doc)) (and doc (gethash "error_description" doc))))
        (let ((token (gethash "id_token" doc)))
          (if (stringp token)
              token
              (%refuse :token-exchange "the token endpoint's answer has no ID token")))))))

(defun finish-sign-in (provider pending parameters)
  "Finish the sign-in PENDING from PARAMETERS, the query parameters the browser came back with, as an
alist of strings. Returns an IDENTITY.

PENDING must come from the session of the browser that came back, and be removed from it first, so that
a state works once and only in the browser that started it. NIL, for a state not waiting there, is
refused. Checked before the code is used: the state, its age, and `iss' (RFC 9207), when the provider
sends it or says that it does. Signals SIGN-IN-REFUSED for anything that does not check out."
  (unless (and pending (%same-secret-p (pending-state pending) (%param parameters "state")))
    (%refuse :unknown-sign-in "this sign-in is not waiting in this browser's session: it was already finished, or it was started in another browser"))
  (when (pending-expired-p provider pending)
    (%refuse :unknown-sign-in "this sign-in took too long; start it again"))
  (let ((iss (%param parameters "iss")))
    (when (if iss
              (not (equal iss (provider-issuer provider)))
              (eq t (gethash "authorization_response_iss_parameter_supported" (discover provider))))
      (%refuse :provider-error "the answer is not from the configured issuer")))
  (when (%param parameters "error")
    (%refuse-with-code :provider-error "the provider did not sign the user in"
                       (%param parameters "error") (%param parameters "error_description")))
  (let ((code (%param parameters "code")))
    (unless (and (stringp code) (plusp (length code)))
      (%refuse :provider-error "the provider's answer has no code"))
    (let ((token (%exchange provider code (getf pending :verifier))))
      (%make-identity (verify-id-token provider token :nonce (getf pending :nonce))
                      (secret:make-secret token)))))

;;; --- signing out -----------------------------------------------------------------------

(defun sign-out-url (provider &key id-token state)
  "The provider's address that ends the user's session there (RP-Initiated Logout), or NIL when the
provider has none. ID-TOKEN, a string or an AION/SECRET, tells it whose session, so it need not ask.
The browser then goes to the provider's POST-SIGN-OUT-URI, when that is set, with STATE."
  (let ((endpoint (gethash "end_session_endpoint" (discover provider)))
        (after (provider-post-sign-out-uri provider)))
    (when (stringp endpoint)
      (%with-query endpoint
                   (append (list (cons "client_id" (provider-client-id provider)))
                           (and id-token
                                (list (cons "id_token_hint" (if (secret:secretp id-token)
                                                                (secret:reveal id-token)
                                                                id-token))))
                           (and after (list (cons "post_logout_redirect_uri" after)))
                           (and after state (list (cons "state" state))))))))
