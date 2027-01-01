;;;; flow.lisp --- discovery, registration, sign-in, refresh and disconnect

(cl:in-package #:aion/oauth)

;;; --- conditions ------------------------------------------------------------------------

(define-condition oauth-error (error)
  ((detail :initarg :detail :initform nil :reader oauth-error-detail))
  (:report (lambda (c s) (format s "aion/oauth: ~A" (oauth-error-detail c))))
  (:documentation "The root of aion/oauth's errors. DETAIL never holds a token, a code or a
verifier."))

(define-condition url-refused (oauth-error) ()
  (:documentation "A URL a server supplied is not https, and not http on a loopback address."))

(define-condition metadata-refused (oauth-error) ()
  (:documentation "No metadata document could be found, or the one found did not check out:
a protected resource whose `resource' is not the server's URI, an authorization server whose
`issuer' is not the issuer it was fetched for, or one that does not offer PKCE with S256."))

(define-condition no-client (oauth-error) ()
  (:documentation "The authorization server offers no way for this app to get a client id:
none was pre-registered for it, it does not take client ID metadata documents or the app
publishes none, and it offers no dynamic registration."))

(define-condition unknown-sign-in (oauth-error) ()
  (:documentation "FINISH-SIGN-IN got a `state' that is not waiting here. Either the sign-in
expired or was already finished, or it was started on another instance of the app, which
needs a store the instances share."))

(define-condition wrong-user (oauth-error) ()
  (:documentation "The browser came back in a session whose principal is not the one that
started the sign-in. The code is not redeemed, so one user cannot link their account on the
service to another user."))

(define-condition sign-in-failed (oauth-error)
  ((code :initarg :code :initform nil :reader sign-in-failed-code))
  (:documentation "The sign-in did not produce tokens. CODE is the OAuth error code when the
server gave one that can be trusted; a response whose `iss' did not match gives none."))

(define-condition refresh-failed (oauth-error) ()
  (:documentation "A refresh could not reach the authorization server, or got an answer that
was not a token. The stored tokens are kept, because the failure may be temporary. A refresh
the server refused with `invalid_grant', `invalid_client' or `unauthorized_client' is not
this: those tokens are deleted, and ACCESS-TOKEN returns NIL."))

;;; --- the broker ------------------------------------------------------------------------

(defstruct (broker (:constructor make-broker
                       (&key store redirect-uri (client-name "aion/oauth client")
                             (application-type "web") client-metadata-url pre-registered
                             (timeout 30) (sign-in-lifetime 600) (metadata-lifetime 3600)
                             (metadata-grace 60) url-checks
                             (address-policy #'http:address-category)
                             (resolve #'http:resolve-host))))
  "What an app's sign-ins share.

STORE implements the store protocol. REDIRECT-URI is where the browser comes back, the app's
route for FINISH-SIGN-IN. CLIENT-NAME is what an authorization server shows the user.
APPLICATION-TYPE is sent with a dynamic registration: \"web\" for an app served from a host,
\"native\" for a desktop app or a localhost redirect. CLIENT-METADATA-URL is the https URL
where the app publishes its client ID metadata document (CLIENT-METADATA-DOCUMENT), or NIL.
PRE-REGISTERED is an alist of (ISSUER . CLIENT-ID) for clients registered by hand. TIMEOUT, in
seconds, bounds each connect and each read of a request, and the whole request is given up
after TIMEOUT + 1 seconds (see %WITHIN). SIGN-IN-LIFETIME is how long a started sign-in waits.
ADDRESS-POLICY and RESOLVE are passed to FETCH-PUBLIC; tests use them to allow 127.0.0.1.
URL-CHECKS is a list of functions, each called with the URL of a request before the request is
made and before its host is looked up, and with each issuer DISCOVER considers. A CHECK REFUSES BY
SIGNALLING AN ERROR. ITS RETURN VALUE IS IGNORED, so a predicate that answers NIL for a URL it does
not like refuses nothing. The error stops the request and reaches the caller as itself. The
authorization endpoint START-SIGN-IN returns is not checked, because the user's browser goes there
and the broker does not. ADD-URL-CHECK adds a check to a broker already made. An app uses them to
hold the broker to a rule of its own about where it may send, such as praxeon's offline mode
(#1459), which this system does not know about.

METADATA-LIFETIME is how many seconds the protected-resource metadata a token was issued under
is kept before ACCESS-TOKEN fetches it again to check that the resource still names the same
authorization server. It is also fetched again after the server refuses a token, and after a
sign-in. When that fetch fails, the expired answer is used for METADATA-GRACE seconds more,
and never renewed; after that ACCESS-TOKEN signals OAUTH-ERROR until a fetch succeeds."
  store redirect-uri client-name application-type client-metadata-url pre-registered
  timeout sign-in-lifetime metadata-lifetime metadata-grace address-policy resolve
  (url-checks '())
  (metadata-cache (make-hash-table :test #'equal))
  ;; key -> how many times its entry was forgotten; see %CURRENT-ISSUERS.
  (metadata-generations (make-hash-table :test #'equal))
  (metadata-lock (sb-thread:make-mutex :name "aion/oauth metadata cache"))
  ;; host -> how many requests to it were given up at their deadline and are still running.
  (abandoned (make-hash-table :test #'equalp))
  (abandoned-lock (sb-thread:make-mutex :name "aion/oauth abandoned requests")))

(defun add-url-check (broker check)
  "Call CHECK, a function or its name, with the URL of every request BROKER makes from now on, as
its URL-CHECKS says: CHECK refuses a URL by signalling an error, and its return value is ignored.
Adding the same one again changes nothing; give the name of a global function and not #'NAME, so
that it is still the same one after the function is redefined. Returns BROKER."
  (sb-ext:atomic-update (broker-url-checks broker) (lambda (checks) (adjoin check checks)))
  broker)

(defun %check-allowed (broker url)
  "Call BROKER's URL-CHECKS with URL. Whatever one of them signals passes through."
  (dolist (check (broker-url-checks broker)) (funcall check url)))

;;; --- URLs ------------------------------------------------------------------------------

(defun %loopback-host-p (host)
  (member host '("127.0.0.1" "localhost" "::1" "[::1]") :test #'string-equal))

(defun %default-port-p (scheme port)
  (or (null port)
      (and (string-equal scheme "https") (= port 443))
      (and (string-equal scheme "http") (= port 80))))

(defun canonical-resource (url)
  "URL as the canonical URI of a resource (RFC 8707, and the MCP specification): the scheme
and host lower-cased, the default port and any fragment dropped, and no trailing slash on the
path."
  (let* ((uri (quri:uri url))
         (scheme (string-downcase (or (quri:uri-scheme uri) "")))
         (host (string-downcase (or (quri:uri-host uri) "")))
         (port (quri:uri-port uri))
         (path (string-right-trim "/" (or (quri:uri-path uri) "")))
         (query (quri:uri-query uri)))
    (format nil "~A://~A~:[:~D~;~*~]~A~@[?~A~]"
            scheme host (%default-port-p scheme port) port path query)))

(defun %resource-covers-p (claimed resource)
  "True when CLAIMED, a canonical resource URI, may stand for RESOURCE, the canonical URI of the
server being connected to: it is RESOURCE itself, or it has the same scheme, host and port and
no query, and its path is RESOURCE's path or a prefix of it that ends at a / boundary. The empty
path counts, so https://host covers https://host/mcp; https://host/mc and https://host/mcp-other do
not cover it, and neither does a longer path or another origin (#1169).

THIS IS A DELIBERATE DEPARTURE FROM RFC 9728 SECTION 3.3, which requires the metadata's
resource to be identical to the URL the client requested. Servers built on the MCP TypeScript
SDK publish metadata whose resource is the server's origin alone, because that SDK's client
accepts exactly this prefix rule (checkResourceAllowed), so such servers never see a refusal
from it. The maintainer ruled on 2026-11-07 to accept the same rule here. What it allows is
narrow: the claimed resource must be on the server's own origin, so a claim can only widen the
resource to an ancestor path there, never move it to another origin. This restricts what the
metadata CLAIMS, not where it is served: a resource_metadata URL from the 401 may be on another
https host, and %RESOURCE-METADATA accepts that as before (Copilot's review of #1176)."
  (or (string= claimed resource)
      (let ((c (quri:uri claimed))
            (r (quri:uri resource)))
        (and (equal (quri:uri-scheme c) (quri:uri-scheme r))
             (equal (quri:uri-host c) (quri:uri-host r))
             (eql (quri:uri-port c) (quri:uri-port r))
             (null (quri:uri-query c))
             (let ((cp (or (quri:uri-path c) ""))
                   (rp (or (quri:uri-path r) "")))
               (or (string= cp "")
                   ;; THE SAME PATH, with the query left off: a claim of /mcp covers a server URL
                   ;; of /mcp?transport=stream (Copilot's review of #1176).
                   (string= cp rp)
                   (and (< (length cp) (length rp))
                        (string= cp rp :end2 (length cp))
                        (char= #\/ (char rp (length cp))))))))))

(defun %check-url (url what)
  "Signal URL-REFUSED unless URL is https, or http on a loopback host. WHAT names it."
  (let* ((uri (and (stringp url) (ignore-errors (quri:uri url))))
         (scheme (and uri (quri:uri-scheme uri)))
         (host (and uri (quri:uri-host uri))))
    (unless (and host (or (string-equal scheme "https")
                          (and (string-equal scheme "http") (%loopback-host-p host))))
      (error 'url-refused :detail (format nil "the ~A is not an https URL" what)))
    url))

(defparameter *max-abandoned-requests* 8
  "How many requests to one host may be given up at their deadline and still be running before
a broker refuses new requests to that host. At this many, a request to the host signals
OAUTH-ERROR without being sent, until some of them finish, so a server that keeps streaming past
every deadline cannot make the broker hold one thread per request without bound. The count is
per host, so one slow authorization server does not stop sign-in and refresh with any other.
Requests made at the same moment can each pass the check before any of them is counted, so
concurrent requests can go a few past it.")

(defun %abandoned-change (broker host delta)
  (sb-thread:with-mutex ((broker-abandoned-lock broker))
    (let ((n (+ delta (gethash host (broker-abandoned broker) 0))))
      (if (plusp n)
          (setf (gethash host (broker-abandoned broker)) n)
          (remhash host (broker-abandoned broker)))
      n)))

(defun %within (broker host seconds thunk)
  "Call THUNK, one request to HOST, on a thread of its own and return its value, or signal
OAUTH-ERROR when it has not finished within SECONDS. The transport's connect and read timeouts
bound each wait, but not a server that keeps sending a byte now and then; this bounds the whole
request, and so how long a refresh holds its lock (#544).

A request given up this way keeps running on its thread, with its connection open, until the
server finishes or the transport ends it. Nothing sends it again. BROKER counts such requests
per host. Each one, however it ends, takes itself off the count and logs how it ended, with the
caller's log context, and at *MAX-ABANDONED-REQUESTS* still running for HOST a new request to
HOST is refused without being sent. This follows PRAXEON/MCP's %SEND-WITHIN."
  (let ((context log:*context*)
        (running (sb-thread:with-mutex ((broker-abandoned-lock broker))
                   (gethash host (broker-abandoned broker) 0))))
    (when (>= running *max-abandoned-requests*)
      (error 'oauth-error
             :detail (format nil "~D earlier requests to ~A are still running after their deadline, so no new request was sent" running host)))
    (let* ((none '#:none)
           (state (list :waiting))
           (started (get-internal-real-time))
           (thread (sb-thread:make-thread
                    ;; THREAD-LIFETIME: continuation -- it performs this request for the
                    ;; caller, so it carries the caller's log context and nothing else.
                    (lambda ()
                      (aion/dynamic:unblock-interrupts)
                      (let ((log:*context* context)
                            (outcome (list :ended)))
                        (unwind-protect
                             (setf outcome (handler-case (list :ok (funcall thunk))
                                             (error (e) (list :error e))))
                          ;; In the cleanup, so that a thread ended by anything still settles
                          ;; the count.
                          (unless (eq :waiting (sb-ext:compare-and-swap (car state) :waiting :done))
                            (%abandoned-change broker host -1)
                            (log:info "aion/oauth: a request given up at its deadline finished"
                                      :host host
                                      :status (case (first outcome) (:ok :answered) (:error :failed) (t :ended))
                                      :ms (round (* 1000 (- (get-internal-real-time) started))
                                                 internal-time-units-per-second))))
                        outcome))
                    :name "aion/oauth request")))
      (multiple-value-bind (outcome why) (sb-thread:join-thread thread :timeout seconds :default none)
        (cond
          ((and (eq outcome none) (not (eq why :timeout)))
           (error 'oauth-error :detail (format nil "the request to ~A ended without a result" host)))
          ((eq outcome none)
           ;; Counted before the mark, and the count taken back when the mark fails, so the
           ;; thread's decrement can never come before this increment.
           (%abandoned-change broker host 1)
           (cond ((eq :waiting (sb-ext:compare-and-swap (car state) :waiting :abandoned))
                  (log:warn "aion/oauth: request given up at its deadline" :host host :seconds seconds)
                  (error 'oauth-error
                         :detail (format nil "~A did not answer within ~D seconds" host seconds)))
                 (t
                  ;; It ended in the moment between the deadline and the mark.
                  (%abandoned-change broker host -1)
                  (let ((late (sb-thread:join-thread thread :default none)))
                    (cond ((and (consp late) (eq (first late) :ok)) (second late))
                          ((and (consp late) (eq (first late) :error)) (error (second late)))
                          (t (error 'oauth-error :detail (format nil "the request to ~A failed" host))))))))
          ((eq (first outcome) :ok) (second outcome))
          (t (error (second outcome))))))))

(defun %fetch (broker method url &key content headers)
  "One request to URL, a URL from a server, through FETCH-PUBLIC: the address is checked and
the connection pinned to it, and no redirect is followed, so a code, a refresh token or client
metadata is never sent anywhere else. BROKER's URL-CHECKS run first, on the caller's thread, so a
URL one of them refuses costs no request and no DNS query.

FETCH-PUBLIC pins the connection on every platform, Windows included since #536, so there is no
fallback that connects without the check (#295). A PINNED-CONNECT-UNSUPPORTED from a platform
that cannot pin is passed on as itself."
  (%check-allowed broker url)
  (handler-case
      (%within broker (%host-of url) (1+ (broker-timeout broker))
               (lambda ()
                 (http:fetch-public url :method method :headers headers :content content
                                        :max-redirects 0 :max-body-bytes (* 1024 1024)
                                        :connect-timeout (broker-timeout broker)
                                        :read-timeout (broker-timeout broker)
                                        :address-policy (broker-address-policy broker)
                                        :resolve (broker-resolve broker))))
    (http:pinned-connect-unsupported (e) (error e))
    (http:too-many-redirects ()
      (error 'oauth-error :detail (format nil "~A answered with a redirect, which is not followed"
                                          (%host-of url))))
    (http:fetch-refused (e)
      (error 'url-refused :detail (format nil "~A was refused: ~(~A~)" (http:fetch-refused-host e)
                                          (http:fetch-refused-reason e))))
    (http:http-error ()
      (error 'oauth-error :detail (format nil "a request to ~A failed" (%host-of url))))))

(defun %host-of (url) (or (ignore-errors (quri:uri-host (quri:uri url))) "?"))

(defun %json-object (response)
  (and (= 200 (http:response-status response))
       (let ((v (ignore-errors (jzon:parse (http:response-body response)))))
         (and (hash-table-p v) v))))

(defun %get-json (broker url)
  (%json-object (%fetch broker :get url :headers '(("Accept" . "application/json")))))

(defun %strings (value)
  (and (vectorp value) (not (stringp value))
       (remove-if-not #'stringp (coerce value 'list))))

;;; --- WWW-Authenticate ------------------------------------------------------------------

(defun %bearer-start (header)
  "Where the Bearer scheme's name starts in HEADER, a WWW-Authenticate value, or NIL. Only a
scheme name counts: outside a quoted string, at the start of the value or after a comma, and
followed by a space, a tab, a comma or the end. The word inside an earlier challenge's quoted
parameter, or a parameter named bearer, is not the scheme (#547)."
  (let ((n (length header)) (i 0) (at-start t))
    (loop while (< i n)
          do (let ((c (char header i)))
               (cond
                 ((char= c #\")
                  ;; Skip the quoted string, with its backslash escapes.
                  (incf i)
                  (loop while (and (< i n) (char/= #\" (char header i)))
                        do (when (char= #\\ (char header i)) (incf i))
                           (incf i))
                  (incf i)
                  (setf at-start nil))
                 ((member c '(#\Space #\Tab)) (incf i))
                 ((char= c #\,) (setf at-start t) (incf i))
                 ((and at-start
                       (<= (+ i 6) n)
                       (string-equal "bearer" header :start2 i :end2 (+ i 6))
                       (or (= (+ i 6) n) (member (char header (+ i 6)) '(#\Space #\Tab #\,))))
                  (return-from %bearer-start i))
                 (t (setf at-start nil) (incf i)))))
    nil))

(defun parse-challenge (header)
  "The parameters of the Bearer challenge in HEADER, a WWW-Authenticate value, as an alist of
lower-cased names to values, or NIL. The Bearer challenge is found by %BEARER-START, so the
word bearer inside another challenge's quoted parameter does not count."
  (when (stringp header)
    (let ((start (%bearer-start header)))
      (when start
        (let ((i (+ start 6)) (n (length header)) (params '()))
          (loop
            (loop while (and (< i n) (member (char header i) '(#\Space #\Tab #\,))) do (incf i))
            (when (>= i n) (return))
            (let ((eq (position #\= header :start i)))
              (unless eq (return))
              (let ((name (string-downcase (string-trim " " (subseq header i eq))))
                    (value nil))
                (when (find #\Space name) (return))   ; the next scheme's name
                (setf i (1+ eq))
                (if (and (< i n) (char= #\" (char header i)))
                    (let ((out (make-string-output-stream)))
                      (incf i)
                      (loop while (and (< i n) (char/= #\" (char header i)))
                            do (when (and (char= #\\ (char header i)) (< (1+ i) n)) (incf i))
                               (write-char (char header i) out)
                               (incf i))
                      (incf i)
                      (setf value (get-output-stream-string out)))
                    (let ((end (or (position #\, header :start i) n)))
                      (setf value (string-trim " " (subseq header i end)) i end)))
                (push (cons name value) params))))
          (nreverse params))))))

;;; --- discovery -------------------------------------------------------------------------

(defstruct metadata
  "What discovery found and checked. RESOURCE is the canonical URI, ISSUER the authorization
server chosen. SCOPES is the protected resource's scopes_supported; CHALLENGE-SCOPE the 401's
scope parameter. AS-SCOPES is the authorization server's scopes_supported."
  resource issuer authorization-endpoint token-endpoint registration-endpoint
  revocation-endpoint scopes as-scopes challenge-scope cimd-p iss-required metadata-url)

(defun %well-known (url suffix)
  "The well-known URL for SUFFIX at URL's origin, with URL's path inserted after it when there
is one (RFC 8414 section 3.1, RFC 9728 section 3.1)."
  (let* ((uri (quri:uri url))
         (path (string-right-trim "/" (or (quri:uri-path uri) "")))
         (port (quri:uri-port uri))
         (scheme (quri:uri-scheme uri)))
    (format nil "~A://~A~:[:~D~;~*~]/.well-known/~A~A"
            scheme (quri:uri-host uri) (%default-port-p scheme port) port suffix path)))

(defun %resource-metadata (broker resource challenge)
  "The protected-resource metadata for RESOURCE, a canonical URI, and the URL it was read from,
and as a third value the canonical resource the metadata claims, which is the value a sign-in
sends as the RFC 8707 resource parameter and keys its token set on.

The claim is accepted when %RESOURCE-COVERS-P allows it: the resource itself, or the same origin
with a path that is a prefix of RESOURCE's at a / boundary, including the origin alone. THAT IS A
DELIBERATE DEPARTURE FROM RFC 9728 SECTION 3.3, which requires an exact match when the metadata
URL came from the 401's resource_metadata parameter. Servers built on the MCP TypeScript SDK
publish metadata whose resource is only their origin, and that SDK's client accepts it, so this
client refused servers every other MCP client connects to (#1169). Any other claim is refused
with METADATA-REFUSED."
  (let* ((from-challenge (cdr (assoc "resource_metadata" challenge :test #'string=)))
         (candidates (if from-challenge
                         (list from-challenge)
                         (remove-duplicates
                          (list (%well-known resource "oauth-protected-resource")
                                (%well-known (canonical-resource
                                              (let ((u (quri:uri resource)))
                                                (format nil "~A://~A~@[:~D~]"
                                                        (quri:uri-scheme u) (quri:uri-host u)
                                                        (quri:uri-port u))))
                                             "oauth-protected-resource"))
                          :test #'string= :from-end t))))
    (dolist (url candidates
                 (error 'metadata-refused :detail "no protected resource metadata was found"))
      (%check-url url "protected resource metadata URL")
      (let ((doc (%get-json broker url)))
        (when doc
          (let* ((claimed (gethash "resource" doc))
                 (canonical (and (stringp claimed) (ignore-errors (canonical-resource claimed)))))
            (unless (and canonical (%resource-covers-p canonical resource))
              (error 'metadata-refused
                     :detail "the protected resource metadata names a different resource"))
            (return (values doc url canonical))))))))

(defun %as-metadata-urls (issuer)
  (let* ((uri (quri:uri issuer))
         (path (string-right-trim "/" (or (quri:uri-path uri) ""))))
    (if (plusp (length path))
        (list (%well-known issuer "oauth-authorization-server")
              (%well-known issuer "openid-configuration")
              (format nil "~A/.well-known/openid-configuration" (string-right-trim "/" issuer)))
        (list (%well-known issuer "oauth-authorization-server")
              (%well-known issuer "openid-configuration")))))

(defun %as-metadata (broker issuer)
  "ISSUER's metadata, checked: its `issuer' is identical to ISSUER, and it offers S256."
  (%check-url issuer "authorization server")
  (dolist (url (%as-metadata-urls issuer) nil)
    (let ((doc (%get-json broker url)))
      (when doc
        (unless (equal (gethash "issuer" doc) issuer)
          (error 'metadata-refused
                 :detail "the authorization server metadata names a different issuer"))
        (unless (member "S256" (%strings (gethash "code_challenge_methods_supported" doc))
                        :test #'string=)
          (error 'metadata-refused :detail "the authorization server does not offer PKCE with S256"))
        (return doc)))))

(defun discover (broker resource-url &key challenge expected-issuer)
  "Find and check the authorization server for the protected resource at RESOURCE-URL.
CHALLENGE is the WWW-Authenticate value of the 401 that started this, or NIL. EXPECTED-ISSUER,
when given, is the only issuer accepted. Returns a METADATA.

An issuer that BROKER's URL-CHECKS refuse is passed over for the next one. When none checks out,
the first such refusal is signalled as itself, because it says what to change."
  (%check-url resource-url "protected resource")
  (let* ((resource (canonical-resource resource-url))
         (params (parse-challenge challenge))
         (prm-url nil)
         (prm (multiple-value-bind (doc url claimed) (%resource-metadata broker resource params)
                (setf prm-url url
                      ;; The claimed resource, which may be an ancestor of the URL on the same
                      ;; origin (#1169), is what the sign-in sends and keys the tokens on.
                      resource claimed)
                doc))
         (issuers (%strings (gethash "authorization_servers" prm)))
         (issuers (if expected-issuer
                      (remove expected-issuer issuers :test-not #'string=)
                      issuers))
         (refusal nil))
    (dolist (issuer issuers
                    (if refusal
                        (error refusal)
                        (error 'metadata-refused :detail "no authorization server checked out")))
      (let ((doc (and (handler-case (progn (%check-allowed broker issuer) t)
                        (error (e) (setf refusal (or refusal e)) nil))
                      (ignore-errors (%as-metadata broker issuer)))))
        (when doc
          (flet ((endpoint (name &optional required)
                   (let ((url (gethash name doc)))
                     (cond ((stringp url) (%check-url url name))
                           (required (error 'metadata-refused
                                            :detail (format nil "the metadata has no ~A" name)))))))
            (return
              (make-metadata
               :resource resource :issuer issuer :metadata-url prm-url
               :authorization-endpoint (endpoint "authorization_endpoint" t)
               :token-endpoint (endpoint "token_endpoint" t)
               :registration-endpoint (endpoint "registration_endpoint")
               :revocation-endpoint (endpoint "revocation_endpoint")
               :scopes (%strings (gethash "scopes_supported" prm))
               :as-scopes (%strings (gethash "scopes_supported" doc))
               :challenge-scope (cdr (assoc "scope" params :test #'string=))
               :cimd-p (eq t (gethash "client_id_metadata_document_supported" doc))
               :iss-required (eq t (gethash "authorization_response_iss_parameter_supported"
                                            doc))))))))))

;;; --- the client id ---------------------------------------------------------------------

(defun %object (&rest kv)
  (let ((h (make-hash-table :test #'equal)))
    (loop for (k v) on kv by #'cddr do (setf (gethash k h) v))
    h))

(defun client-metadata-document (broker)
  "The JSON of this app's client ID metadata document, to publish at the broker's
CLIENT-METADATA-URL. Its client_id is that URL, as the specification requires."
  (jzon:stringify
   (%object "client_id" (broker-client-metadata-url broker)
            "client_name" (broker-client-name broker)
            "redirect_uris" (vector (broker-redirect-uri broker))
            "grant_types" (vector "authorization_code" "refresh_token")
            "response_types" (vector "code")
            "token_endpoint_auth_method" "none"
            "application_type" (broker-application-type broker))))

(defun %client-metadata-url-p (url)
  "Whether URL can identify a client ID metadata document: an https URL with a path."
  (let ((uri (and (stringp url) (ignore-errors (quri:uri url)))))
    (and uri (string-equal "https" (quri:uri-scheme uri))
         (let ((path (quri:uri-path uri))) (and path (> (length path) 1))))))

(defun %client-id (broker metadata)
  "The client id to use with METADATA's issuer, in the specification's order: pre-registered,
a client ID metadata document, one registered earlier, then a dynamic registration."
  (let ((issuer (metadata-issuer metadata))
        (store (broker-store broker))
        (redirect (broker-redirect-uri broker)))
    (or (cdr (assoc issuer (broker-pre-registered broker) :test #'string=))
        (and (metadata-cimd-p metadata) (%client-metadata-url-p (broker-client-metadata-url broker))
             (broker-client-metadata-url broker))
        (get-client store issuer redirect)
        (let ((endpoint (metadata-registration-endpoint metadata)))
          (unless endpoint
            (error 'no-client :detail (format nil "no way to get a client id from ~A" issuer)))
          (let* ((response (%fetch broker :post endpoint
                                   :headers '(("Content-Type" . "application/json")
                                              ("Accept" . "application/json"))
                                   :content (jzon:stringify
                                             (%object "client_name" (broker-client-name broker)
                                                      "redirect_uris" (vector redirect)
                                                      "grant_types" (vector "authorization_code"
                                                                            "refresh_token")
                                                      "response_types" (vector "code")
                                                      "token_endpoint_auth_method" "none"
                                                      "application_type"
                                                      (broker-application-type broker)))))
                 (doc (and (<= 200 (http:response-status response) 299)
                           (ignore-errors (jzon:parse (http:response-body response)))))
                 (id (and (hash-table-p doc) (gethash "client_id" doc))))
            (unless (stringp id)
              (error 'no-client :detail (format nil "registration with ~A failed (status ~D)"
                                                issuer (http:response-status response))))
            (put-client store issuer redirect id)
            (log:info "aion/oauth: client registered" :issuer issuer)
            id)))))

;;; --- PKCE and state --------------------------------------------------------------------

(defun %base64url (octets)
  (string-right-trim "=" (substitute #\_ #\/ (substitute #\- #\+ (cl-base64:usb8-array-to-base64-string octets)))))

(defun %random-token () (%base64url (rnd:random-octets 32)))

(defun %challenge (verifier)
  (%base64url (ironclad:digest-sequence :sha256 (sb-ext:string-to-octets verifier :external-format :ascii))))

(defun %scope-list (string)
  (and (stringp string) (remove "" (uiop:split-string string :separator " ") :test #'string=)))

;;; --- sign-in ---------------------------------------------------------------------------

(defun start-sign-in (broker principal connection resource-url &key challenge scopes
                                                                     expected-issuer)
  "Begin a sign-in for PRINCIPAL to CONNECTION (a name), whose server is at RESOURCE-URL.
Returns the URL to send PRINCIPAL's browser to, and the list of scopes it requests, so the
app can show them first. An app calls this from an action the user took, never from a turn.

CHALLENGE is the WWW-Authenticate value that showed a sign-in is needed, if there was one.
SCOPES, when given, are the scopes this connection needs. Otherwise the challenge's scope is
used, then the protected resource's scopes_supported. The scopes of an earlier sign-in to the
same connection are kept, so a step-up for more scope does not lose what was granted."
  (unless principal
    (error 'wrong-user :detail "a sign-in needs the principal of a signed-in user"))
  (let* ((metadata (discover broker resource-url :challenge challenge
                                                  :expected-issuer expected-issuer))
         (client-id (%client-id broker metadata))
         (earlier (let ((ts (get-token (broker-store broker) principal connection)))
                    (and ts (%scope-list (token-set-scope ts)))))
         (wanted (or scopes (%scope-list (metadata-challenge-scope metadata))
                     (metadata-scopes metadata)))
         (wanted (remove-duplicates (append earlier wanted) :test #'string= :from-end t))
         (wanted (if (and (member "offline_access" (metadata-as-scopes metadata) :test #'string=)
                          (not (member "offline_access" wanted :test #'string=)))
                     (append wanted (list "offline_access"))
                     wanted))
         (state (%random-token))
         (verifier (%random-token)))
    (put-pending (broker-store broker) state
                 (make-pending :principal principal :connection connection
                                :resource (metadata-resource metadata)
                                :issuer (metadata-issuer metadata)
                                :client-id client-id
                                :verifier (secret:make-secret verifier)
                                :token-endpoint (metadata-token-endpoint metadata)
                                :revocation-endpoint (metadata-revocation-endpoint metadata)
                                :iss-required (metadata-iss-required metadata)
                                :scope (format nil "~{~A~^ ~}" wanted)
                                :metadata-url (metadata-metadata-url metadata)
                                :expires-at (+ (get-universal-time)
                                               (broker-sign-in-lifetime broker))))
    (log:info "aion/oauth: sign-in started" :connection connection :issuer (metadata-issuer metadata))
    (values (format nil "~A~:[?~;&~]~A" (metadata-authorization-endpoint metadata)
                    (find #\? (metadata-authorization-endpoint metadata))
                    (quri:url-encode-params
                     (append (list (cons "response_type" "code")
                                   (cons "client_id" client-id)
                                   (cons "redirect_uri" (broker-redirect-uri broker)))
                             (when wanted (list (cons "scope" (format nil "~{~A~^ ~}" wanted))))
                             (list (cons "state" state)
                                   (cons "code_challenge" (%challenge verifier))
                                   (cons "code_challenge_method" "S256")
                                   (cons "resource" (metadata-resource metadata))))))
            wanted)))

(defun %param (parameters name)
  (cdr (assoc name parameters :test #'string=)))

(defun %token-set-from (response pending &optional old)
  "A TOKEN-SET from a token endpoint's RESPONSE. OLD is the set being refreshed: its refresh
token is kept when the server did not rotate it."
  (let* ((doc (and (= 200 (http:response-status response))
                   (ignore-errors (jzon:parse (http:response-body response)))))
         (access (and (hash-table-p doc) (gethash "access_token" doc)))
         (type (and (hash-table-p doc) (gethash "token_type" doc))))
    ;; A token this client cannot send as Bearer, such as a DPoP one, would only fail later.
    (unless (and (stringp access) (plusp (length access))
                 (stringp type) (string-equal type "Bearer"))
      (return-from %token-set-from nil))
    (let ((refresh (gethash "refresh_token" doc))
          (expires-in (gethash "expires_in" doc)))
      (make-token-set
       :access (secret:make-secret access)
       :refresh (cond ((stringp refresh) (secret:make-secret refresh))
                      (old (token-set-refresh old)))
       :expires-at (and (integerp expires-in) (+ (get-universal-time) expires-in))
       :scope (let ((s (gethash "scope" doc)))
                (if (stringp s) s (if old (token-set-scope old) (pending-scope pending))))
       :resource (if old (token-set-resource old) (pending-resource pending))
       :issuer (if old (token-set-issuer old) (pending-issuer pending))
       :client-id (if old (token-set-client-id old) (pending-client-id pending))
       :token-endpoint (if old (token-set-token-endpoint old) (pending-token-endpoint pending))
       :revocation-endpoint (if old (token-set-revocation-endpoint old)
                                (pending-revocation-endpoint pending))
       :metadata-url (if old (token-set-metadata-url old) (pending-metadata-url pending))))))

(defun %error-code-of (response)
  (let ((doc (ignore-errors (jzon:parse (http:response-body response)))))
    (and (hash-table-p doc) (let ((e (gethash "error" doc))) (and (stringp e) e)))))

(defun finish-sign-in (broker principal parameters)
  "Finish a sign-in from PARAMETERS, the query parameters the browser came back with, as an
alist of strings. PRINCIPAL is the principal of the app session the browser came back in; it
must be the one that started the sign-in. Returns the principal and the connection's name.

Checked before the code is redeemed: the `state' is waiting here and has not expired
(UNKNOWN-SIGN-IN); the principal matches (WRONG-USER); and `iss', when present or required, is
the issuer recorded when the sign-in started (RFC 9207). On an `iss' mismatch the response's
error fields are not used. Then the code is exchanged, with the PKCE verifier and `resource',
and the tokens are stored."
  (let ((pending (let ((state (%param parameters "state")))
                   (and (stringp state) (take-pending (broker-store broker) state)))))
    (when (or (null pending) (< (pending-expires-at pending) (get-universal-time)))
      (error 'unknown-sign-in
             :detail "this sign-in is not waiting here: it expired, it was already finished, or it was started on another instance of the app, which needs a store the instances share"))
    (unless (and principal (equal principal (pending-principal pending)))
      (error 'wrong-user :detail "the sign-in came back in another user's session, or in none"))
    (let ((iss (%param parameters "iss")))
      (when (if iss
                (not (string= iss (pending-issuer pending)))
                (pending-iss-required pending))
        (error 'sign-in-failed :detail "the authorization response's iss is not the expected issuer")))
    (let ((error-code (%param parameters "error")))
      (when error-code
        (error 'sign-in-failed :code error-code
                               :detail (format nil "the authorization server answered ~A" error-code))))
    (let ((code (%param parameters "code")))
      (unless (stringp code)
        (error 'sign-in-failed :detail "the authorization response has no code"))
      (let* ((response (%fetch broker :post (pending-token-endpoint pending)
                               :headers '(("Accept" . "application/json"))
                               :content (list (cons "grant_type" "authorization_code")
                                              (cons "code" code)
                                              (cons "redirect_uri" (broker-redirect-uri broker))
                                              (cons "client_id" (pending-client-id pending))
                                              (cons "code_verifier"
                                                    (secret:reveal (pending-verifier pending)))
                                              (cons "resource" (pending-resource pending)))))
             (token-set (%token-set-from response pending)))
        (unless token-set
          (error 'sign-in-failed :code (%error-code-of response)
                                 :detail (format nil "the token endpoint answered ~D"
                                                 (http:response-status response))))
        ;; Under the refresh lock, so a refresh of the old tokens still running cannot overwrite
        ;; or delete the new ones afterwards.
        (call-with-refresh-lock (broker-store broker) (list principal (pending-connection pending))
                                (lambda ()
                                  (put-token (broker-store broker) principal
                                             (pending-connection pending) token-set)))
        (%forget-metadata broker token-set)
        (log:info "aion/oauth: sign-in finished" :connection (pending-connection pending))
        (values principal (pending-connection pending))))))

;;; --- tokens in use ---------------------------------------------------------------------

(defparameter *expiry-margin* 30
  "Seconds before its expiry at which an access token is refreshed rather than sent.")

(defun %usable (token-set resource)
  "TOKEN-SET's access token when it was issued for RESOURCE and has not expired."
  (and token-set
       (%resource-covers-p (token-set-resource token-set) resource)
       (let ((at (token-set-expires-at token-set)))
         (or (null at) (> at (+ (get-universal-time) *expiry-margin*))))
       (secret:reveal (token-set-access token-set))))

(defun refresh (broker principal connection resource-url &key rejected)
  "Refresh PRINCIPAL's tokens for CONNECTION and return the new access token, or NIL when there
is nothing to refresh with or the server refused (invalid_grant, invalid_client or
unauthorized_client, after which the tokens are deleted; after invalid_client a client
registered dynamically is forgotten too, when it is the one these tokens were issued to, so the
next sign-in registers a new one). REJECTED is an access token
the resource server just refused: a token other than it, stored by a refresh that ran while
this one waited for the lock, is returned without another refresh. Refreshes of one token run
one at a time (CALL-WITH-REFRESH-LOCK). Signals REFRESH-FAILED when the server could not be
reached, or gave any other answer that was not a token."
  (let ((store (broker-store broker))
        (resource (canonical-resource resource-url)))
    (when rejected (%forget-metadata broker (get-token store principal connection)))
    (call-with-refresh-lock
     store (list principal connection)
     (lambda ()
       (let ((current (get-token store principal connection)))
         (cond
           ((or (null current) (not (%resource-covers-p (token-set-resource current) resource)))
            nil)
           ((let ((usable (%usable current resource)))
              (and usable (not (equal usable rejected))))
            (secret:reveal (token-set-access current)))
           ((null (token-set-refresh current)) nil)
           (t
            (let ((response
                    (handler-case
                        (%fetch broker :post (token-set-token-endpoint current)
                                :headers '(("Accept" . "application/json"))
                                :content (list (cons "grant_type" "refresh_token")
                                               (cons "refresh_token"
                                                     (secret:reveal (token-set-refresh current)))
                                               (cons "client_id" (token-set-client-id current))
                                               ;; The resource the tokens were issued for, which
                                               ;; may be the server's origin (#1169).
                                               (cons "resource" (token-set-resource current))))
                      (http:pinned-connect-unsupported (e) (error e))
                      (oauth-error ()
                        (error 'refresh-failed :detail "the token endpoint could not be reached")))))
              (let ((renewed (%token-set-from response nil current)))
                (cond (renewed
                       (put-token store principal connection renewed)
                       (log:info "aion/oauth: tokens refreshed" :connection connection)
                       (secret:reveal (token-set-access renewed)))
                      ;; The grant is spent, or the client is no longer accepted: these tokens
                      ;; will never refresh, so they are deleted and the next call asks the user
                      ;; to sign in. A client the server no longer knows is forgotten as well,
                      ;; or every later sign-in would reuse it and fail.
                      ((member (%error-code-of response)
                               '("invalid_grant" "invalid_client" "unauthorized_client")
                               :test #'equal)
                       ;; Only the client these tokens were issued to: DELETE-CLIENT compares the
                       ;; id itself, so a client registered after it, by another user's sign-in,
                       ;; stays.
                       (when (equal "invalid_client" (%error-code-of response))
                         (delete-client store (token-set-issuer current) (broker-redirect-uri broker)
                                        (token-set-client-id current)))
                       (delete-token store principal connection)
                       (log:info "aion/oauth: refresh refused, tokens deleted" :connection connection)
                       nil)
                      (t (error 'refresh-failed
                                :detail (format nil "the token endpoint answered ~D"
                                                (http:response-status response))))))))))))))

(defun %fetch-issuers (broker token-set)
  "The issuers TOKEN-SET's protected-resource metadata names now, and T; or NIL and NIL when the
metadata could not be read. Only a 200 with a JSON object body is an answer. A document that
names another resource is an answer too: it names no issuer for this one. Whether it names this
one is %RESOURCE-COVERS-P, the rule discovery uses (#1169)."
  (let ((url (token-set-metadata-url token-set)))
    (handler-case
        (progn
          (%check-url url "protected resource metadata URL")
          (let ((doc (%get-json broker url)))
            (if doc
                (values (and (let ((claimed (gethash "resource" doc)))
                               (and (stringp claimed)
                                    (%resource-covers-p (canonical-resource claimed)
                                                        (token-set-resource token-set))))
                             (%strings (gethash "authorization_servers" doc)))
                        t)
                (values nil nil))))
      (http:pinned-connect-unsupported (e) (error e))
      (oauth-error () (values nil nil)))))

;; The answer depends on the token set's resource as well as on the document: a document that
;; names another resource names no issuer for this one. So the key holds both, and an answer
;; read for one resource is never used for another that shares the metadata URL.
(defun %metadata-key (token-set)
  (list (token-set-metadata-url token-set) (token-set-resource token-set)))

(sb-ext:defglobal *%after-issuer-fetch* nil
  "NIL, or a function called after %CURRENT-ISSUERS has fetched and before it stores. FOR TESTS
ONLY: it lets a test hold a fetch at the point where a %FORGET-METADATA can overtake it.")

(defun %current-issuers (broker token-set)
  "The authorization servers TOKEN-SET's resource names now, from its protected-resource
metadata. An answer is kept for the broker's METADATA-LIFETIME. When a fetch fails, an expired
answer is used for METADATA-GRACE seconds after it expired and is not renewed; past that, or
with no answer at all, this signals OAUTH-ERROR, which fails the call rather than asking the
user to sign in again."
  (let* ((key (%metadata-key token-set))
         (cache (broker-metadata-cache broker))
         (now (get-universal-time))
         (generation nil)
         (cached (sb-thread:with-mutex ((broker-metadata-lock broker))
                   (setf generation (gethash key (broker-metadata-generations broker) 0))
                   (gethash key cache))))
    (if (and cached (> (cdr cached) now))
        (car cached)
        (multiple-value-bind (issuers ok) (%fetch-issuers broker token-set)
          (when *%after-issuer-fetch* (funcall *%after-issuer-fetch*))
          (cond (ok
                 ;; Stored only when the entry was not forgotten while this fetch ran. A fetch
                 ;; that began before a refused token's %FORGET-METADATA would otherwise store
                 ;; the list read before it, over the one read after it, for a whole lifetime.
                 (sb-thread:with-mutex ((broker-metadata-lock broker))
                   (when (eql generation (gethash key (broker-metadata-generations broker) 0))
                     (setf (gethash key cache) (cons issuers (+ now (broker-metadata-lifetime broker))))))
                 issuers)
                ((and cached (> (+ (cdr cached) (broker-metadata-grace broker)) now))
                 (car cached))
                (t (error 'oauth-error :detail "the protected resource metadata could not be read")))))))

(defun %forget-metadata (broker token-set)
  (when (and token-set (token-set-metadata-url token-set))
    (sb-thread:with-mutex ((broker-metadata-lock broker))
      (remhash (%metadata-key token-set) (broker-metadata-cache broker))
      (incf (gethash (%metadata-key token-set) (broker-metadata-generations broker) 0)))))

(defun access-token (broker principal connection resource-url)
  "PRINCIPAL's access token for CONNECTION, refreshed first when it has expired, or NIL when
there is none. A token is returned only for the resource it was issued for, and only while that
resource's protected-resource metadata still names the authorization server that issued it, so
a connection whose URL or authorization server changed gets NIL, and its user signs in again.
The metadata is kept for the broker's METADATA-LIFETIME, so this costs a request only when the
cache has expired or the server has refused a token."
  (%check-url resource-url "protected resource")
  (let* ((resource (canonical-resource resource-url))
         (current (get-token (broker-store broker) principal connection)))
    (cond ((null current) nil)
          ((not (%resource-covers-p (token-set-resource current) resource)) nil)
          ((not (member (token-set-issuer current) (%current-issuers broker current)
                        :test #'equal))
           nil)
          ((%usable current resource))
          (t (refresh broker principal connection resource-url)))))

(defun disconnect (broker principal connection)
  "Revoke PRINCIPAL's tokens for CONNECTION at the authorization server when it offers a
revocation endpoint (RFC 7009), and delete them either way. A revocation that fails, that the
server refuses, or that a URL-CHECK of BROKER's stops, is logged and does not stop the deletion. Runs under the refresh lock, so a
refresh still running cannot store rotated tokens after the disconnect.

A TOKEN THE STORE CANNOT READ IS DELETED TOO (#1175). When GET-TOKEN answers NIL, because the
store's key was rotated or the row is damaged, there is no token to revoke, so no revocation is
sent; DELETE-TOKEN is still called, under the same lock, so the user can always remove the
connection. A store's DELETE-TOKEN is therefore called when there may be no row, and must not
fail then."
  (let ((store (broker-store broker)))
    (call-with-refresh-lock
     store (list principal connection)
     (lambda ()
       (let ((current (get-token store principal connection)))
         (when current
           ;; Revocation needs the token; with none readable it is skipped (#1175).
           (let ((endpoint (token-set-revocation-endpoint current))
                 (token (or (token-set-refresh current) (token-set-access current))))
             (when endpoint
               (handler-case
                   (let ((response (%fetch broker :post endpoint
                                           :content (list (cons "token" (secret:reveal token))
                                                          (cons "token_type_hint"
                                                                (if (token-set-refresh current)
                                                                    "refresh_token"
                                                                    "access_token"))
                                                          (cons "client_id"
                                                                (token-set-client-id current))))))
                     (unless (<= 200 (http:response-status response) 299)
                       (log:warn "aion/oauth: revocation refused" :connection connection
                                                                  :status (http:response-status response))))
                 ;; Including PINNED-CONNECT-UNSUPPORTED on Windows: the tokens are deleted.
                 (error () (log:warn "aion/oauth: revocation failed" :connection connection))))))
         ;; Deleted whether or not the token could be read (#1175).
         (delete-token store principal connection))))
    t))
