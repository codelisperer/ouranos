;;;; oidc.lisp --- hyperion/oidc: the routes that sign an app's users in with OpenID Connect (#1505)

(cl:defpackage #:hyperion/oidc
  (:use #:cl)
  (:local-nicknames (#:oidc #:aion/oidc)
                    (#:secret #:aion/secret)
                    (#:log #:aion/log)
                    (#:session #:hyperion/session)
                    (#:http #:hyperion/http)
                    (#:forwarding #:hyperion/forwarding))
  (:documentation
   "The three routes an app mounts to sign its users in through an OpenID Connect provider, such as
Keycloak or Microsoft Entra ID: one that starts the sign-in, one the browser comes back to, and one
that signs out. Each is a Clack handler, a function of the request's env, and runs inside
hyperion/session's WRAP-SESSION. The app decides who may sign in, and what its session holds, in one
function of the checked identity. Also checks of the signed-in user's roles, groups and organizations
for route handlers. aion/oidc does the protocol work and needs no web server.")
  (:export #:sign-in-handler #:sign-in-return-handler #:sign-out-handler
           #:signed-in-p #:subject #:has-role-p #:in-group-p #:groups-left-out-p #:in-organization-p #:wrap-require))

(cl:in-package #:hyperion/oidc)

;;; What a session holds. Keywords, strings, integers and lists only, because a session store in a
;;; database writes the values out and reads them back.
(defconstant +pending-key+ :hyperion.oidc/pending
  "A list of the sign-ins started in this session and not finished, newest first.")
(defconstant +user-key+ :hyperion.oidc/user
  "A plist about the signed-in user: :ISSUER :SUBJECT :ROLES :GROUPS :GROUPS-LEFT-OUT :ORGANIZATIONS.")
(defconstant +id-token-key+ :hyperion.oidc/id-token
  "The ID token, kept to name the session to the provider at sign-out.")

(defparameter *max-pending* 5
  "How many unfinished sign-ins one session keeps, so that two tabs can sign in at once and a session
does not grow without limit. The oldest is dropped.")

(defun %session (env)
  (or (session:request-session env)
      (error "hyperion/oidc: the request has no session. Put this handler inside hyperion/session's WRAP-SESSION.")))

(defun %text (status text)
  (list status '(:content-type "text/plain; charset=utf-8" :cache-control "no-store") (list text)))

(defun %redirect (url)
  (list 302 (list :location url :cache-control "no-store" :referrer-policy "no-referrer") '("")))

(defun %local-path (value)
  "VALUE when it is a path on this site, such as \"/reports?year=2026\", or NIL. A value that a browser
could read as another site, which starts with // or holds a backslash or a control character, is not."
  (and (stringp value) (<= 1 (length value) 2048)
       (char= #\/ (char value 0))
       (not (and (> (length value) 1) (char= #\/ (char value 1))))
       (every (lambda (c) (and (< 32 (char-code c) 127) (char/= c #\\))) value)
       value))

(defun %default-failure (env condition)
  "403 for a user who may not sign in, and 400 for the rest. The page gives no reason beyond the
provider's error code: the condition's report is in the log."
  (declare (ignore env))
  (case (oidc:sign-in-refused-reason condition)
    (:not-allowed (%text 403 "You are signed in with your provider, but this account may not use this site."))
    (:unknown-sign-in (%text 400 "This sign-in is no longer waiting. Go back to the site and sign in again."))
    (t (%text 400 (format nil "The sign-in did not finish~@[ (~A)~]. Go back to the site and try again."
                          (oidc:sign-in-refused-code condition))))))

(defun %failed (env condition on-failure)
  (log:warn "hyperion/oidc: sign-in refused"
            :reason (oidc:sign-in-refused-reason condition)
            :detail (oidc:sign-in-refused-detail condition)
            :code (oidc:sign-in-refused-code condition)
            :provider-code (oidc:sign-in-refused-provider-code condition))
  (funcall (or on-failure #'%default-failure) env condition))

(defun sign-in-handler (provider &key on-failure)
  "A Clack handler that starts a sign-in with PROVIDER, an AION/OIDC:PROVIDER: it redirects the browser
to the provider. Mount it for GET. A `return_to' query parameter that is a path on this site is where
the browser goes after the sign-in; any other value is ignored. ON-FAILURE is as in
SIGN-IN-RETURN-HANDLER.

To start a sign-in from a form POST on a page whose Content-Security-Policy has form-action 'self', link
to this route instead of posting to it: a browser applies form-action to the redirect too (#1181)."
  (lambda (env)
    (let ((session (%session env)))
      (handler-case
          (multiple-value-bind (url pending)
              (oidc:start-sign-in provider :return-to (%local-path (http:query-param env "return_to")))
            (let ((waiting (cons pending (remove-if (lambda (p) (oidc:pending-expired-p provider p))
                                                    (session:session-get session +pending-key+)))))
              (session:session-set session +pending-key+
                                   (subseq waiting 0 (min *max-pending* (length waiting)))))
            (%redirect url))
        (oidc:sign-in-refused (e) (%failed env e on-failure))))))

(defun %take-pending (session state)
  "The sign-in with STATE waiting in SESSION, now removed from it, or NIL."
  (let* ((waiting (session:session-get session +pending-key+))
         (found (find-if (lambda (p) (equal state (oidc:pending-state p))) waiting)))
    (when found
      (session:session-set session +pending-key+ (remove found waiting)))
    found))

(defun %user (provider identity)
  (multiple-value-bind (groups left-out) (oidc:identity-groups identity)
    (list :issuer (oidc:provider-issuer provider)
          :subject (oidc:identity-subject identity)
          :roles (oidc:identity-roles identity)
          :groups groups
          :groups-left-out (and left-out t)
          :organizations (oidc:identity-organizations identity))))

(defun %end-session (store session)
  (session:reset-session session)
  (session:kill-session store session))

(defun sign-in-return-handler (provider store &key session-data on-success on-failure (after "/"))
  "A Clack handler for PROVIDER's redirect URI. It finishes the sign-in and signs the browser's session
in, in STORE, the session store the app gave WRAP-SESSION.

SESSION-DATA is required. It is a function of (ENV IDENTITY) called once every check has passed, and it
decides who may sign in. It returns two values: a plist to keep in the session, such as (:USER-ID 42),
and true to allow the user. NIL as the second value refuses them, with the reason :NOT-ALLOWED. So the
app writes (values (list :user-id id) t), and a function that forgets the second value lets nobody in.
Link the app's own user record to the issuer and AION/OIDC:IDENTITY-SUBJECT, not to an email address.

The session gets a new id (HYPERION/SESSION:SIGN-IN-ANEW!), so an id someone planted before the sign-in is
worth nothing after it. Everything it held is dropped, whoever was signed in before and however they
signed in, so it holds what SESSION-DATA returned for this sign-in and nothing older. To carry something
over, such as the basket of a visitor who was not signed in, SESSION-DATA reads it from ENV's session and
returns it with the rest. The session also keeps the user's roles, groups and organizations for HAS-ROLE-P
and the others, as they were at this sign-in; a change at the provider is seen at the next one.

Sign-ins started in this session and not finished stay, for their SIGN-IN-LIFETIME, so that two tabs can
sign in at once. That leaves one attack open. Someone who planted a session id in this browser before the
sign-in can have started a sign-in of their own in that session, and a link they then send would sign this
browser in as them. They see nothing of the user's; the user might enter data into their account.

When SESSION-DATA refuses the user, the browser is signed out here: a session it had is removed, because
the person at the browser is now someone the app does not allow. A return that fails any other check
leaves the session as it was, so that a made-up link cannot sign anyone out.

ON-SUCCESS is a function of (ENV IDENTITY) returning the Clack response. The default redirects to the
sign-in's return_to, or else to AFTER. ON-FAILURE is a function of (ENV CONDITION), an
AION/OIDC:SIGN-IN-REFUSED, returning the response. Its report holds no token, code or secret, and is
logged as a warning before ON-FAILURE is called.

The browser comes back by a link from another site, so the session cookie must be SameSite=Lax, which
is WRAP-SESSION's default. With Strict the cookie is not sent and every sign-in is refused as
:UNKNOWN-SIGN-IN."
  (check-type session-data function)
  (lambda (env)
    (let* ((session (%session env))
           (parameters (http:form-alist (or (getf env :query-string) "")))
           (pending (%take-pending session (cdr (assoc "state" parameters :test #'equal)))))
      (handler-case
          (let ((identity (oidc:finish-sign-in provider pending parameters)))
            (multiple-value-bind (data allowed) (funcall session-data env identity)
              (unless allowed
                (%end-session store session)
                (error 'oidc:sign-in-refused :reason :not-allowed
                                             :detail "the app does not allow this user"))
              ;; The sign-ins started in other tabs stay, so that two tabs can sign in at once. They
              ;; were started in this session, which is not proof that this browser started them: see
              ;; the docstring.
              (let ((waiting (remove-if (lambda (p) (oidc:pending-expired-p provider p))
                                        (session:session-get session +pending-key+))))
                (apply #'session:sign-in-anew! store env
                       (append (and waiting (list +pending-key+ waiting))
                               (list +user-key+ (%user provider identity)
                                     +id-token-key+ (secret:reveal (oidc:identity-id-token identity)))
                               data)))
              (log:info "hyperion/oidc: signed in" :issuer (oidc:provider-issuer provider))
              (if on-success
                  (funcall on-success env identity)
                  (%redirect (or (getf pending :return-to) after)))))
        (oidc:sign-in-refused (e) (%failed env e on-failure))))))

(defun sign-out-handler (provider store &key (after "/") (at-provider t))
  "A Clack handler that signs the user out: it removes the browser's session from STORE, then sends the
browser to the provider to end the session there too, when PROVIDER has an address for that. Mount it
for POST, inside WRAP-CSRF, so that another site cannot sign the user out.

The app's session always ends, even when the provider cannot be reached. With a memory store that
includes the session a sign-in in another request has given this browser while this one runs, if it was
stored by the time this removes the old one. A sign-in that stores its session later stays signed in, and so
does any with a database store, where nothing connects the new session to the old one. With AT-PROVIDER NIL only the
app's session ends, and the next sign-in may need no password. AFTER is the path the browser goes to
when it is not sent to the provider. When it is, the provider decides where it goes next: to the
provider's POST-SIGN-OUT-URI when that is set and registered."
  (lambda (env)
    (let* ((session (%session env))
           (token (session:session-get session +id-token-key+)))
      (%end-session store session)
      (let ((url (and at-provider token
                      (handler-case (oidc:sign-out-url provider :id-token token)
                        (oidc:sign-in-refused (e)
                          (log:warn "hyperion/oidc: signed out here only"
                                    :reason (oidc:sign-in-refused-reason e)
                                    :detail (oidc:sign-in-refused-detail e))
                          nil)))))
        (if url
            ;; A page, not a redirect: form-action 'self' would block a redirect that follows a
            ;; form POST to another site, and show nothing (#1181).
            (forwarding:forwarding-response url :link-text "Continue to finish signing out")
            (list 303 (list :location after :cache-control "no-store") '("")))))))

;;; --- checks for route handlers ---------------------------------------------------------

(defun %signed-in-user (env)
  (let ((session (session:request-session env)))
    (and session (session:session-get session +user-key+))))

(defun signed-in-p (env) "Whether the request's session was signed in through these routes."
  (and (%signed-in-user env) t))

(defun subject (env)
  "The signed-in user's subject at the provider, and its issuer; or NIL."
  (let ((user (%signed-in-user env))) (values (getf user :subject) (getf user :issuer))))

(defun %holds (env key value)
  (and (stringp value) (member value (getf (%signed-in-user env) key) :test #'string=) t))

(defun has-role-p (env role)
  "Whether the signed-in user had ROLE at sign-in. Names are compared exactly, case included."
  (%holds env :roles role))

(defun in-group-p (env group)
  "Whether the signed-in user was in GROUP at sign-in. Keycloak may send a path, such as \"/staff\", and
Entra ID sends a group's id. NIL for every group when the provider left the list out: see
GROUPS-LEFT-OUT-P."
  (%holds env :groups group))

(defun groups-left-out-p (env)
  "Whether the provider said at sign-in that it left the user's groups out of the token, as Entra ID does
for a user in more than about 200. IN-GROUP-P is then NIL for a group the user is in."
  (and (getf (%signed-in-user env) :groups-left-out) t))

(defun in-organization-p (env organization)
  "Whether the signed-in user was in ORGANIZATION, a Keycloak organization's alias, at sign-in."
  (%holds env :organizations organization))

(defun wrap-require (app rule &key on-refused)
  "APP, a handler, for signed-in users for whom RULE, a function of the env, is true:

    (wrap-require #'reports (lambda (env) (or (has-role-p env \"auditor\") (in-group-p env \"/staff\"))))

Anyone else gets 401 when not signed in and 403 when signed in. ON-REFUSED, a function of the env,
returns another response, such as a redirect to the sign-in route."
  (check-type rule function)
  (lambda (env)
    (cond ((and (signed-in-p env) (funcall rule env)) (funcall app env))
          (on-refused (funcall on-refused env))
          ((signed-in-p env) (%text 403 "This account may not use this page."))
          (t (%text 401 "Sign in to use this page.")))))
