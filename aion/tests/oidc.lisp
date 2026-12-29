;;;; oidc.lisp --- aion/oidc against an OpenID provider run in the test image (#1505)
;;;;
;;;; The provider here signs its tokens with ironclad, a different implementation from the OpenSSL
;;;; that checks them. Each test has it behave correctly or do one wrong thing. Its authorization
;;;; endpoint approves at once, so no browser is involved.
;;;;
;;;; libcrypto is required on Linux. On macOS and Windows a machine without it skips these tests.

(cl:defpackage #:aion/oidc/tests
  (:use #:cl #:fiveam)
  (:local-nicknames (#:oidc #:aion/oidc)
                    (#:evp #:aion/evp)
                    (#:th #:aion/test-http)
                    (#:secret #:aion/secret)
                    (#:jzon #:com.inuoe.jzon))
  (:export #:run-tests))

(cl:in-package #:aion/oidc/tests)

(def-suite oidc :description "aion/oidc: discovery, the code flow, and the checks of an ID token.")
(in-suite oidc)

(defun run-tests ()
  (let ((results (run 'oidc)))
    (explain! results)
    (unless (results-status results)
      (error "aion/oidc tests failed: ~{~A~^, ~}"
             (remove-duplicates
              (mapcar (lambda (r) (fiveam::name (fiveam::test-case r)))
                      (remove-if-not #'fiveam::test-failure-p results)))))))

(defun %libcrypto-p () (ignore-errors (evp:sha256 (vector 1)) t))

(defmacro oidc-test (name &body body)
  (let ((doc (and (stringp (first body)) (list (pop body)))))
    `(test ,name ,@doc
       (if (or (%libcrypto-p) (member :linux *features*))
           (progn ,@body)
           (skip "libcrypto (OpenSSL 3) is not installed on this host")))))

;;; --- signing ---------------------------------------------------------------------------

(defun %b64 (octets)
  (string-right-trim "=" (substitute #\_ #\/ (substitute #\- #\+ (cl-base64:usb8-array-to-base64-string octets)))))

(defun %octets (string) (sb-ext:string-to-octets string :external-format :utf-8))

(defun %sha256 (octets)
  (ironclad:digest-sequence :sha256 (coerce octets '(simple-array (unsigned-byte 8) (*)))))

(defun %obj (&rest kv)
  (let ((h (make-hash-table :test #'equal)))
    (loop for (k v) on kv by #'cddr do (setf (gethash k h) v))
    h))

(defstruct key kid algorithm private jwk)

(defun %rsa-key (kid)
  (multiple-value-bind (private public) (ironclad:generate-key-pair :rsa :num-bits 2048)
    (let ((parts (ironclad:destructure-public-key public)))
      (make-key :kid kid :algorithm "RS256" :private private
                :jwk (%obj "kty" "RSA" "use" "sig" "kid" kid "alg" "RS256"
                           "n" (%b64 (ironclad:integer-to-octets (getf parts :n)))
                           "e" (%b64 (ironclad:integer-to-octets (getf parts :e))))))))

(defun %ec-key (kid)
  (multiple-value-bind (private public) (ironclad:generate-key-pair :secp256r1)
    ;; The public point is 4, x and y.
    (let ((point (getf (ironclad:destructure-public-key public) :y)))
      (make-key :kid kid :algorithm "ES256" :private private
                :jwk (%obj "kty" "EC" "use" "sig" "kid" kid "crv" "P-256"
                           "x" (%b64 (subseq point 1 33)) "y" (%b64 (subseq point 33 65)))))))

(defun %rs256 (key message)
  "RSASSA-PKCS1-v1_5 with SHA-256 (RFC 8017, section 8.2.1)."
  (let* ((parts (ironclad:destructure-private-key (key-private key)))
         (n (getf parts :n)) (size (ceiling (integer-length n) 8))
         (info (concatenate 'vector #(#x30 #x31 #x30 #x0d #x06 #x09 #x60 #x86 #x48 #x01 #x65 #x03 #x04 #x02 #x01 #x05 #x00 #x04 #x20)
                            (%sha256 message)))
         (block (concatenate '(simple-array (unsigned-byte 8) (*)) #(0 1)
                             (make-array (- size 3 (length info)) :initial-element 255) #(0) info)))
    (ironclad:integer-to-octets (ironclad:expt-mod (ironclad:octets-to-integer block) (getf parts :d) n)
                                :n-bits (* 8 size))))

(defun %sign (key message)
  (if (string= "RS256" (key-algorithm key))
      (%rs256 key message)
      (ironclad:sign-message (key-private key) (%sha256 message))))

(defun %token (key claims &key (header (%obj "alg" (key-algorithm key) "kid" (key-kid key) "typ" "JWT")))
  (let ((body (format nil "~A.~A" (%b64 (%octets (jzon:stringify header)))
                      (%b64 (%octets (jzon:stringify claims))))))
    (format nil "~A.~A" body (%b64 (%sign key (%octets body))))))

(defvar *rsa* nil "One RSA key for the whole run; making one takes a second or more.")
(defun %rsa () (or *rsa* (setf *rsa* (%rsa-key "rsa-1"))))

;;; --- the test provider -----------------------------------------------------------------

(defconstant +epoch+ 2208988800)
(defun %now () (- (get-universal-time) +epoch+))

(defstruct (op (:constructor make-op (&key (signer (%rsa)) (published (list signer)) twist header
                                         metadata token-error auth-methods)))
  "What the test provider does. TWIST, a function of the claims table, changes the claims before they
are signed; METADATA does the same to the discovery document. HEADER replaces the token's header.
TOKEN-ERROR is a JSON object the token endpoint answers with, with status 400."
  signer published twist header metadata token-error auth-methods
  (base "") (codes (make-hash-table :test #'equal)) (key-reads 0) (metadata-reads 0)
  (exchanges 0) (last-authorization nil) (last-form nil) (lock (sb-thread:make-mutex)))

(defun %json (stream status object)
  (th:write-response stream status '(("Content-Type" . "application/json")) (jzon:stringify object)))

(defun %query (url)
  (let ((q (position #\? url))) (if q (quri:url-decode-params (subseq url (1+ q))) '())))

(defun %get (alist name) (cdr (assoc name alist :test #'equal)))

(defun %metadata (op)
  (let* ((base (op-base op))
         (doc (%obj "issuer" base
                    "authorization_endpoint" (format nil "~A/authorize?tenant=one" base)
                    "token_endpoint" (format nil "~A/token" base)
                    "jwks_uri" (format nil "~A/keys" base)
                    "end_session_endpoint" (format nil "~A/logout" base)
                    "code_challenge_methods_supported" #("plain" "S256"))))
    (when (op-auth-methods op)
      (setf (gethash "token_endpoint_auth_methods_supported" doc) (op-auth-methods op)))
    (when (op-metadata op) (funcall (op-metadata op) doc))
    doc))

(defun %exchange (op stream request)
  (let* ((form (quri:url-decode-params (th:request-body-string request)))
         (grant (gethash (%get form "code") (op-codes op))))
    (incf (op-exchanges op))
    (remhash (%get form "code") (op-codes op))
    (setf (op-last-form op) form
          (op-last-authorization op) (th:request-header request "Authorization"))
    (cond
      ((op-token-error op) (%json stream 400 (op-token-error op)))
      ((null grant) (%json stream 400 (%obj "error" "invalid_grant")))
      ;; PKCE: the verifier must hash to the challenge the authorization request carried.
      ((not (equal (%get grant "code_challenge") (%b64 (%sha256 (%octets (or (%get form "code_verifier") ""))))))
       (%json stream 400 (%obj "error" "invalid_grant" "error_description" "PKCE verification failed")))
      ((not (equal (%get grant "redirect_uri") (%get form "redirect_uri")))
       (%json stream 400 (%obj "error" "invalid_grant" "error_description" "redirect_uri")))
      (t (let ((claims (%obj "iss" (op-base op) "aud" (%get grant "client_id") "sub" "user-7"
                             "exp" (+ (%now) 300) "iat" (%now) "nonce" (%get grant "nonce"))))
           (when (op-twist op) (funcall (op-twist op) claims))
           (%json stream 200
                  (%obj "access_token" "at" "token_type" "Bearer"
                        "id_token" (apply #'%token (op-signer op) claims
                                          (and (op-header op) (list :header (op-header op)))))))))))

(defun %serve (op)
  (lambda (request stream)
    (let* ((path (th:request-path request)) (bare (subseq path 0 (or (position #\? path) (length path)))))
      (sb-thread:with-mutex ((op-lock op))
        (cond ((string= bare "/.well-known/openid-configuration")
               (incf (op-metadata-reads op)) (%json stream 200 (%metadata op)))
              ((string= bare "/keys")
               (incf (op-key-reads op))
               (%json stream 200 (%obj "keys" (map 'vector #'key-jwk (op-published op)))))
              ((string= bare "/token") (%exchange op stream request))
              (t (%json stream 404 (%obj "error" "not_found"))))))))

(defmacro with-op ((op &rest options) &body body)
  (let ((server (gensym "SERVER")))
    `(let ((,op (make-op ,@options)))
       (th:with-server (,server (%serve ,op))
         (setf (op-base ,op) (string-right-trim "/" (th:server-url ,server "/")))
         ,@body))))

(defun %provider (op &rest options)
  (apply #'oidc:make-provider
         (append options (list :issuer (op-base op) :client-id "app" :client-secret "s3cret+/ value"
                               :redirect-uri "http://127.0.0.1:1/return" :key-refetch-interval 0))))

(defun %approve (op url)
  "What the provider does with the authorization request URL: remember it under a new code, and return
the parameters the browser comes back with."
  (let ((request (%query url)) (code (format nil "code-~D" (random 1000000000))))
    (sb-thread:with-mutex ((op-lock op)) (setf (gethash code (op-codes op)) request))
    (list (cons "state" (%get request "state")) (cons "code" code))))

(defun %sign-in (op provider)
  (multiple-value-bind (url pending) (oidc:start-sign-in provider)
    (oidc:finish-sign-in provider pending (%approve op url))))

(defun %refusal (thunk)
  "The SIGN-IN-REFUSED that THUNK signals, or NIL when it returns."
  (handler-case (progn (funcall thunk) nil) (oidc:sign-in-refused (e) e)))

(defmacro is-refused ((reason text) form)
  "FORM is refused with REASON, and TEXT is in the detail, so that a token refused for some other fault
does not pass for the one the test is about."
  `(let ((e (%refusal (lambda () ,form))))
     (is (eq ,reason (and e (oidc:sign-in-refused-reason e))) "~S gave ~A" ',form e)
     (is-true (and e (search ,text (oidc:sign-in-refused-detail e))) "~S gave ~A" ',form e)))

;;; --- a sign-in that works --------------------------------------------------------------

(oidc-test a-sign-in-from-start-to-identity
  (with-op (op)
    (let ((provider (%provider op)))
      (multiple-value-bind (url pending) (oidc:start-sign-in provider :return-to "/reports")
        (let ((q (%query url)))
          (is (equal "one" (%get q "tenant")) "the endpoint's own query is kept")
          (is (equal "code" (%get q "response_type")))
          (is (equal "openid profile email" (%get q "scope")))
          (is (equal "S256" (%get q "code_challenge_method")))
          (is (equal (%b64 (%sha256 (%octets (getf pending :verifier)))) (%get q "code_challenge"))
              "OpenSSL's digest agrees with ironclad's")
          (is (null (search (getf pending :verifier) url)) "the verifier is not in the address"))
        (is (equal "/reports" (getf pending :return-to)))
        (is (equal pending (read-from-string (prin1-to-string pending)))
            "a session store in a database can hold it")
        (let ((identity (oidc:finish-sign-in provider pending (%approve op url))))
          (is (equal "user-7" (oidc:identity-subject identity)))
          (is-true (secret:secretp (oidc:identity-id-token identity)))
          (is (null (search "user-7" (princ-to-string identity))))
          (is (equal (format nil "Basic ~A" (cl-base64:string-to-base64-string "app:s3cret%2B%2F%20value"))
                     (op-last-authorization op))
              "the secret is form-encoded, then sent as HTTP Basic")
          (is (null (%get (op-last-form op) "client_secret"))))))))

(oidc-test the-secret-goes-in-the-form-when-the-provider-asks
  (with-op (op :auth-methods #("client_secret_post"))
    (is-true (%sign-in op (%provider op)))
    (is (null (op-last-authorization op)))
    (is (equal "s3cret+/ value" (%get (op-last-form op) "client_secret"))))
  (with-op (op :auth-methods #("private_key_jwt"))
    (is-refused (:metadata "no client secret") (%sign-in op (%provider op)))
    (is (zerop (op-exchanges op)))))

(oidc-test a-token-signed-with-es256-is-accepted
  (with-op (op :signer (%ec-key "ec-1"))
    (is (equal "user-7" (oidc:identity-subject (%sign-in op (%provider op)))))))

(oidc-test a-token-shaped-like-entra-ids-is-accepted
  "One audience as a string, no azp, and roles at the top level. A working version read the string as a
list of audiences and refused every Entra ID sign-in, because its fixtures were all Keycloak's."
  (with-op (op :twist (lambda (c)
                        (setf (gethash "roles" c) #("auditor" "editor")
                              (gethash "preferred_username" c) "sam@example.org"
                              (gethash "_claim_names" c) (%obj "groups" "src1"))))
    (let ((identity (%sign-in op (%provider op))))
      (is (stringp (oidc:identity-claim identity "aud")) "control: the audience is a string")
      (is (null (oidc:identity-claim identity "azp")))
      (is (equal '("auditor" "editor") (oidc:identity-roles identity)))
      (multiple-value-bind (groups left-out) (oidc:identity-groups identity)
        (is (null groups))
        (is-true left-out "the token says the list of groups was left out")))))

(oidc-test a-token-shaped-like-keycloaks-is-accepted
  (with-op (op :twist (lambda (c)
                        (setf (gethash "aud" c) #("app" "account") (gethash "azp" c) "app"
                              (gethash "realm_access" c) (%obj "roles" #("staff" "auditor"))
                              (gethash "roles" c) #("auditor")
                              (gethash "groups" c) #("/staff")
                              (gethash "organization" c) (%obj "acme" (%obj "id" "1")))))
    (let ((identity (%sign-in op (%provider op))))
      (is (equal '("auditor" "staff") (oidc:identity-roles identity)))
      (is (equal '(("/staff") nil) (multiple-value-list (oidc:identity-groups identity))))
      (is (equal '("acme") (oidc:identity-organizations identity)))))
  (with-op (op :twist (lambda (c) (setf (gethash "organization" c) #("acme" "zeta"))))
    (is (equal '("acme" "zeta") (oidc:identity-organizations (%sign-in op (%provider op)))))))

;;; --- ID tokens that are refused --------------------------------------------------------

(oidc-test an-id-token-with-one-wrong-claim-is-refused
  (dolist (case `(("iss" "https://other.example" "another issuer")
                  ("aud" "other" "another client")
                  ("aud" #("other" "more") "another client")
                  ("aud" 7 "another client")
                  ("aud" #("app" "account") "no azp")
                  ("azp" "other" "azp is another client")
                  ("exp" ,(- (%now) 120) "expired")
                  ("exp" "soon" "no exp")
                  ("iat" ,(+ (%now) 600) "in the future")
                  ("iat" null "no iat")
                  ("nbf" ,(+ (%now) 600) "not valid yet")
                  ("nonce" "another" "nonce")
                  ("nonce" null "nonce")
                  ("sub" null "sub")
                  ("sub" "" "sub")))
    (destructuring-bind (name value text) case
      (with-op (op :twist (lambda (c) (setf (gethash name c) value)))
        (is-refused (:id-token text) (%sign-in op (%provider op)))))))

(oidc-test the-clocks-may-differ-by-the-allowed-skew
  (with-op (op :twist (lambda (c) (setf (gethash "exp" c) (- (%now) 30) (gethash "iat" c) (+ (%now) 30))))
    (is-true (%sign-in op (%provider op)))
    (is-refused (:id-token "expired") (%sign-in op (%provider op :clock-skew 0)))))

(defun %verify (op token) (oidc:verify-id-token (%provider op) token :nonce "n"))

(oidc-test a-token-whose-signature-does-not-match-is-refused
  (with-op (op)
    (let* ((claims (%obj "iss" (op-base op) "aud" "app" "sub" "user-7" "exp" (+ (%now) 300)
                         "iat" (%now) "nonce" "n"))
           (good (%token (%rsa) claims))
           (dots (loop for i from 0 below (length good) when (char= #\. (char good i)) collect i))
           (header (subseq good 0 (first dots)))
           (signature (subseq good (1+ (second dots))))
           (forged (progn (setf (gethash "sub" claims) "admin") (%b64 (%octets (jzon:stringify claims))))))
      (is (equal "user-7" (gethash "sub" (%verify op good))) "control: the unchanged token is accepted")
      (is-refused (:id-token "does not match") (%verify op (format nil "~A.~A.~A" header forged signature)))
      (is-refused (:id-token "does not match") (%verify op (format nil "~A.~A.~A" header forged "")))
      (flet ((with-header (&rest kv)
               (format nil "~A.~A.~A" (%b64 (%octets (jzon:stringify (apply #'%obj kv)))) forged signature)))
        (is-refused (:id-token "algorithm") (%verify op (with-header "alg" "none")))
        (is-refused (:id-token "algorithm") (%verify op (with-header "alg" "None" "kid" "rsa-1")))
        (is-refused (:id-token "algorithm") (%verify op (with-header "alg" "HS256" "kid" "rsa-1")))
        (is-refused (:id-token "algorithm") (%verify op (with-header "kid" "rsa-1")))
        (is-refused (:id-token "critical") (%verify op (with-header "alg" "RS256" "kid" "rsa-1" "crit" #("x"))))
        (is-refused (:id-token "does not publish") (%verify op (with-header "alg" "ES256" "kid" "rsa-1"))))
      (is-refused (:id-token "three parts") (%verify op (format nil "~A.x" good)))
      (is-refused (:id-token "three parts") (%verify op "abc"))
      (is-refused (:id-token "three parts") (%verify op nil))
      (is-refused (:id-token "header") (%verify op (format nil "%%.~A" (subseq good (1+ (first dots))))))
      (is-refused (:id-token "signature is not readable") (%verify op (format nil "~A=" good)))
      (is-refused (:id-token "no nonce") (oidc:verify-id-token (%provider op) good)))))

(oidc-test a-token-signed-by-a-key-the-provider-does-not-publish-is-refused
  (let ((stranger (%ec-key "rsa-1")))
    (with-op (op :signer stranger :published (list (%rsa)))
      (is-refused (:id-token "does not publish") (%sign-in op (%provider op)))))
  (let ((stranger (%ec-key "ec-1")))
    (with-op (op :signer stranger :published (list (%ec-key "ec-1")))
      (is-refused (:id-token "does not match") (%sign-in op (%provider op))))))

(oidc-test a-token-with-no-kid-is-accepted-only-when-one-key-fits
  (with-op (op :header (%obj "alg" "RS256") :published (list (%rsa) (%ec-key "ec-1")))
    (is-true (%sign-in op (%provider op)) "one RSA key and one EC key: only one can sign RS256"))
  (let ((a (%ec-key "a")))
    (with-op (op :signer a :header (%obj "alg" "ES256") :published (list a (%ec-key "b")))
      (is-refused (:id-token "which of the provider's keys") (%sign-in op (%provider op))))))

;;; --- keys and metadata -----------------------------------------------------------------

(oidc-test a-new-signing-key-is-read-once-and-the-documents-are-kept
  (with-op (op)
    (let ((provider (%provider op)) (next (%ec-key "ec-2")))
      (%sign-in op provider)
      (%sign-in op provider)
      (is (= 1 (op-key-reads op)) "the keys are kept")
      (is (= 1 (op-metadata-reads op)) "the discovery document is kept")
      (setf (op-signer op) next (op-published op) (list (%rsa) next))
      (is-true (%sign-in op provider) "a key published since is found")
      (is (= 2 (op-key-reads op)))
      (setf (op-published op) (list (%rsa)) (op-signer op) (%ec-key "ec-3"))
      (is-refused (:id-token "does not publish") (%sign-in op provider))
      (is (= 3 (op-key-reads op)) "an unknown key is looked for once, not again and again"))
    (let ((provider (%provider op :key-refetch-interval 60)) (reads (op-key-reads op)))
      (is-refused (:id-token "does not publish") (%sign-in op provider))
      (is-refused (:id-token "does not publish") (%sign-in op provider))
      (is (= 1 (- (op-key-reads op) reads)) "tokens with unknown keys do not make a read each"))))

(oidc-test the-documents-are-read-again-after-their-lifetime
  (with-op (op)
    (let* ((now 1000) (provider (%provider op :clock (lambda () now) :metadata-lifetime 100)))
      (oidc:discover provider) (oidc:discover provider)
      (is (= 1 (op-metadata-reads op)))
      (setf now 1100)
      (oidc:discover provider)
      (is (= 2 (op-metadata-reads op)))
      (setf now 500)
      (oidc:discover provider)
      (is (= 3 (op-metadata-reads op)) "a clock set back does not keep a document for longer"))))

(oidc-test a-discovery-document-that-does-not-check-out-is-refused
  (flet ((setting (name value) (lambda (doc) (setf (gethash name doc) value))))
    (dolist (case '(("issuer" "https://other.example" "another issuer")
                    ("token_endpoint" "http://sso.example/token" "token_endpoint")
                    ("authorization_endpoint" "javascript:alert(1)" "authorization_endpoint")
                    ("jwks_uri" null "jwks_uri")
                    ("end_session_endpoint" "http://sso.example/logout" "end_session_endpoint")
                    ("code_challenge_methods_supported" #("plain") "S256")))
      (destructuring-bind (name value text) case
        (with-op (op :metadata (setting name value))
          (is-refused (:metadata text) (oidc:start-sign-in (%provider op))))))
    (with-op (op :metadata (lambda (doc) (remhash "code_challenge_methods_supported" doc)))
      (is-true (oidc:start-sign-in (%provider op)) "Entra ID does not list its PKCE methods"))
    (with-op (op)
      (is-refused (:provider-unreachable "404")
                  (oidc:discover (oidc:make-provider :issuer (format nil "~A/other" (op-base op)) :client-id "app"
                                                     :redirect-uri "http://127.0.0.1:1/r"))))))

(oidc-test a-provider-that-does-not-answer-is-refused-and-not-an-error-of-another-type
  (let ((url (th:with-server (server (lambda (request stream) (declare (ignore request stream))))
               (string-right-trim "/" (th:server-url server "/")))))
    (is-refused (:provider-unreachable "127.0.0.1")
                (oidc:discover (oidc:make-provider :issuer url :client-id "app" :timeout 2
                                                   :redirect-uri "http://127.0.0.1:1/r")))))

;;; --- coming back -----------------------------------------------------------------------

(oidc-test the-browsers-return-is-checked-before-the-code-is-used
  (with-op (op)
    (let* ((now 1000) (provider (%provider op :clock (lambda () now))))
      (multiple-value-bind (url pending) (oidc:start-sign-in provider)
        (let ((back (%approve op url)))
          (flet ((finish (p parameters) (oidc:finish-sign-in provider p parameters)))
            (is-refused (:unknown-sign-in "not waiting") (finish nil back))
            (is-refused (:unknown-sign-in "not waiting") (finish pending (acons "state" "x" back)))
            (is-refused (:unknown-sign-in "not waiting") (finish pending '(("code" . "c"))))
            (is-refused (:provider-error "configured issuer") (finish pending (acons "iss" "https://x.example" back)))
            (is-refused (:provider-error "no code") (finish pending (list (first back))))
            (setf now 1600)
            (is-refused (:unknown-sign-in "too long") (finish pending back))))))
    (is (zerop (op-exchanges op)) "no code was sent to the token endpoint"))
  (with-op (op :metadata (lambda (doc) (setf (gethash "authorization_response_iss_parameter_supported" doc) t)))
    (is-refused (:provider-error "configured issuer") (%sign-in op (%provider op)))))

(oidc-test a-provider-error-keeps-its-codes-and-nothing-else
  (with-op (op)
    (let ((provider (%provider op)))
      (multiple-value-bind (url pending) (oidc:start-sign-in provider)
        (let* ((state (first (%approve op url)))
               (e (%refusal (lambda ()
                              (oidc:finish-sign-in provider pending
                                                   (list state '("error" . "access_denied")
                                                         '("error_description" . "AADSTS50105: user sam@example.org")))))))
          (is (eq :provider-error (oidc:sign-in-refused-reason e)))
          (is (equal "access_denied" (oidc:sign-in-refused-code e)))
          (is (equal "AADSTS50105" (oidc:sign-in-refused-provider-code e)))
          (is (null (search "sam" (princ-to-string e)))))
        (let ((e (%refusal (lambda () (oidc:finish-sign-in provider pending
                                                           (list (cons "state" (oidc:pending-state pending))
                                                                 '("error" . "<b>x</b>")))))))
          (is (null (oidc:sign-in-refused-code e)) "a value that is not a code is dropped"))))))

(oidc-test a-refused-code-says-why-and-shows-no-code-or-secret
  (with-op (op :token-error (%obj "error" "invalid_grant"
                                  "error_description" "AADSTS54005: the code code-1 was already redeemed"))
    (let ((e (%refusal (lambda () (%sign-in op (%provider op))))))
      (is (eq :token-exchange (oidc:sign-in-refused-reason e)))
      (is (equal "invalid_grant" (oidc:sign-in-refused-code e)))
      (is (equal "AADSTS54005" (oidc:sign-in-refused-provider-code e)))
      (is (equal "OpenID Connect sign-in refused: the token endpoint answered 400 (invalid_grant AADSTS54005)"
                 (princ-to-string e)))))
  (with-op (op)
    (let ((provider (%provider op)))
      (multiple-value-bind (url pending) (oidc:start-sign-in provider)
        (let ((back (%approve op url)))
          (is-refused (:token-exchange "400")
                      (oidc:finish-sign-in provider (list* :verifier "wrong" pending) back)))))))

;;; --- configuration and signing out -----------------------------------------------------

(test a-wrong-setting-is-refused-when-the-provider-is-made
  (flet ((make (&rest options)
           (apply #'oidc:make-provider
                  (append options '(:issuer "https://sso.example/realms/staff" :client-id "app"
                                    :client-secret "hunter2" :redirect-uri "https://app.example/return")))))
    (is-true (make) "control")
    (is (null (search "hunter2" (format nil "~A ~S" (make) (make)))) "the secret is not printed")
    (is-refused (:configuration "issuer") (make :issuer nil))
    (is-refused (:configuration "issuer") (make :issuer "http://sso.example"))
    (is-refused (:configuration "issuer") (make :issuer "https://user:pw@sso.example"))
    (is-refused (:configuration "query") (make :issuer "https://sso.example?x=1"))
    (is-refused (:configuration "client id") (make :client-id ""))
    (is-refused (:configuration "client secret") (make :client-secret ""))
    (is-refused (:configuration "redirect URI") (make :redirect-uri "http://app.example/return"))
    (is-true (make :redirect-uri "http://localhost:8080/return"))
    (is-true (make :issuer "http://[::1]:8080/realms/x"))
    (is-refused (:configuration "openid") (make :scopes '("email"))))
  (is (equal "https://login.microsoftonline.com/0f0f0f0f-0000-1111-2222-abcdefabcdef/v2.0"
             (oidc:entra-issuer "0F0F0F0F-0000-1111-2222-ABCDEFABCDEF")))
  (is-refused (:configuration "directory id") (oidc:entra-issuer "common"))
  (is-refused (:configuration "personal") (oidc:entra-issuer "9188040D-6c67-4c5b-b112-36a304b66dad")))

;;; --- a provider that misbehaves --------------------------------------------------------

(defmacro with-answers ((provider answer &rest options) &body body)
  "Run BODY with a PROVIDER whose every request is answered by ANSWER, a function of the request and the
stream."
  (let ((server (gensym "SERVER")))
    `(th:with-server (,server ,answer :concurrent t)
       (let ((,provider (oidc:make-provider :issuer (string-right-trim "/" (th:server-url ,server "/"))
                                            :client-id "app" :redirect-uri "http://127.0.0.1:1/return"
                                            ,@options)))
         ,@body))))

(oidc-test a-redirect-from-the-provider-is-not-followed
  (let ((paths '()))
    (with-answers (provider (lambda (request stream)
                              (push (th:request-path request) paths)
                              (th:write-response stream 302 '(("Location" . "/elsewhere")) "")))
      (is-refused (:provider-unreachable "answered 302") (oidc:discover provider))
      (is (equal '("/.well-known/openid-configuration") paths) "~S" paths))))

(oidc-test an-answer-over-a-mebibyte-is-refused
  (with-answers (provider (lambda (request stream)
                            (declare (ignore request))
                            (ignore-errors
                             (th:write-response stream 200 '()
                                                (make-string (+ 1 (* 1024 1024)) :initial-element #\Space)))))
    (is-refused (:provider-unreachable "response-too-large") (oidc:discover provider))))

(oidc-test a-request-ends-at-the-deadline-though-octets-keep-arriving
  (with-answers (provider (lambda (request stream)
                            (declare (ignore request))
                            (ignore-errors
                             (th:write-head stream 200 '(("Content-Length" . "1000")))
                             (dotimes (i 50) (write-byte 32 stream) (finish-output stream) (sleep 0.1))))
                          :deadline 1)
    (let ((start (get-internal-real-time)))
      (is-refused (:provider-unreachable "deadline") (oidc:discover provider))
      (is (< (/ (- (get-internal-real-time) start) internal-time-units-per-second) 4)))))

(oidc-test after-a-failed-read-the-next-one-does-not-wait
  (let ((reads 0) (now 1000))
    (with-answers (provider (lambda (request stream)
                              (declare (ignore request))
                              (incf reads)
                              (th:write-response stream 503 '() ""))
                            :clock (lambda () now) :retry-after 5)
      (is-refused (:provider-unreachable "503") (oidc:discover provider))
      (is-refused (:provider-unreachable "503") (oidc:start-sign-in provider))
      (is (= 1 reads) "refused again without a request")
      (setf now 1005)
      (is-refused (:provider-unreachable "503") (oidc:discover provider))
      (is (= 2 reads) "and asked again once the time has passed"))))

(oidc-test a-provider-that-recovers-is-used-again
  (with-op (op)
    (let* ((now (%now)) (provider (%provider op :clock (lambda () now) :retry-after 5)))
      (setf (op-metadata op) (lambda (doc) (remhash "issuer" doc)))
      (is-refused (:metadata "another issuer") (oidc:discover provider))
      (setf (op-metadata op) nil)
      (is-refused (:metadata "another issuer") (oidc:discover provider))
      (incf now 5)
      (is-true (%sign-in op provider)))))

(oidc-test a-good-read-clears-the-failure
  (with-op (op)
    (let* ((now (%now)) (provider (%provider op :clock (lambda () now) :retry-after 5)))
      (setf (op-metadata op) (lambda (doc) (remhash "issuer" doc)))
      (is-refused (:metadata "another issuer") (oidc:discover provider))
      (is-true (oidc::provider-failure provider) "control")
      (setf (op-metadata op) nil)
      (incf now 5)
      (is-true (oidc:discover provider))
      (is (null (oidc::provider-failure provider))))))

(oidc-test an-empty-key-set-is-remembered-as-a-failure
  (with-op (op :published '())
    (let ((provider (%provider op :retry-after 60)))
      (is-refused (:metadata "no keys") (oidc::%keys provider))
      (is-refused (:metadata "no keys") (oidc::%keys provider))
      (is (= 1 (op-key-reads op))))))

(oidc-test simultaneous-sign-ins-cost-a-silent-provider-one-request
  (dolist (retry-after '(5 0))
    (let ((reads (list 0)))
      (with-answers (provider (lambda (request stream)
                                (declare (ignore request))
                                (sb-ext:atomic-incf (car reads))
                                (sleep 1)
                                (th:write-response stream 503 '() ""))
                              :retry-after retry-after)
        (let* ((start (get-internal-real-time))
               (threads (loop repeat 8 collect (sb-thread:make-thread
                                                (lambda () (%refusal (lambda () (oidc:discover provider)))))))
               (refusals (mapcar (lambda (th) (sb-thread:join-thread th :timeout 30)) threads)))
          (is (every #'identity refusals))
          (is (< (/ (- (get-internal-real-time) start) internal-time-units-per-second) 4))
          (is (= 1 (car reads)) "~D requests with :retry-after ~D" (car reads) retry-after)))))
  (with-op (op)
    (let* ((provider (%provider op))
           (threads (loop repeat 8 collect (sb-thread:make-thread (lambda () (oidc::%keys provider))))))
      (is (every (lambda (th) (sb-thread:join-thread th :timeout 30)) threads))
      (is (equal '(1 1) (list (op-metadata-reads op) (op-key-reads op)))))))

(oidc-test two-published-keys-with-one-kid-are-refused
  (with-op (op :published (list (%rsa) (%rsa-key "rsa-1")))
    (is-refused (:id-token "which of the provider's keys") (%sign-in op (%provider op)))))

#-win32
(test the-environment-gives-a-provider-nothing-or-a-refusal
  (let* ((names '("OIDC_ISSUER" "OIDC_CLIENT_ID" "OIDC_CLIENT_SECRET" "OIDC_REDIRECT_URI" "OIDC_POST_SIGN_OUT_URI"))
         (saved (mapcar #'uiop:getenv names)))
    (flet ((put (name value)
             (if value
                 (uiop:symbol-call :sb-posix :setenv name value 1)
                 (uiop:symbol-call :sb-posix :unsetenv name))))
      (unwind-protect
           (progn
             (dolist (n names) (put n nil))
             (is (null (oidc:provider-from-environment)) "no settings: this sign-in is off")
             (put "OIDC_ISSUER" "https://sso.example")
             (is-refused (:configuration "OIDC_CLIENT_ID") (oidc:provider-from-environment))
             (put "OIDC_CLIENT_ID" "app")
             (is-refused (:configuration "OIDC_REDIRECT_URI") (oidc:provider-from-environment))
             (put "OIDC_REDIRECT_URI" "https://app.example/return")
             (is (equal "app" (oidc:provider-client-id (oidc:provider-from-environment))))
             (is (equal "other" (oidc:provider-client-id (oidc:provider-from-environment :client-id "other")))))
        (mapc #'put names saved)))))

(oidc-test the-sign-out-address-names-the-session-and-the-return
  (with-op (op)
    (let ((q (%query (oidc:sign-out-url (%provider op :post-sign-out-uri "https://app.example/bye")
                                        :id-token (secret:make-secret "tok") :state "s"))))
      (is (equal '(("client_id" . "app") ("id_token_hint" . "tok")
                   ("post_logout_redirect_uri" . "https://app.example/bye") ("state" . "s"))
                 q)))
    (is (equal '(("client_id" . "app")) (%query (oidc:sign-out-url (%provider op) :state "s")))))
  (with-op (op :metadata (lambda (doc) (remhash "end_session_endpoint" doc)))
    (is (null (oidc:sign-out-url (%provider op) :id-token "tok")))))

(test base64url-round-trips-and-refuses-what-is-not-base64url
  (loop for n from 0 to 40
        for octets = (map-into (make-array n :element-type '(unsigned-byte 8)) (lambda () (random 256)))
        do (is (equalp octets (oidc::%base64url-octets (oidc::%base64url octets))) "~D octets" n))
  (dolist (bad '("A" "AAAAA" "AA==" "A+AA" "A/AA" "AB" "AA A" "éAAA" nil 7))
    (is (null (oidc::%base64url-octets bad)) "~S" bad)))
