;;;; oauth.lisp --- hyperion/oauth: the routes an app mounts for aion/oauth sign-ins (#527)

(cl:defpackage #:hyperion/oauth
  (:use #:cl)
  (:local-nicknames (#:oauth #:aion/oauth)
                    (#:http #:hyperion/http)
                    (#:log #:aion/log))
  (:import-from #:hyperion/forwarding #:forwarding-response)
  (:documentation
   "The two routes an app mounts for aion/oauth: the page the browser comes back to after a
    sign-in, and the app's client ID metadata document. Each is a Clack handler, a function of
    the request's env. Also FORWARDING-RESPONSE, the response an app gives to the request that
    starts a sign-in when that request is a form POST. aion/oauth itself needs no web server;
    this is the thin layer between.")
  (:export #:sign-in-return-handler #:client-metadata-handler #:forwarding-response))

(cl:in-package #:hyperion/oauth)

(defun %text (status text)
  (list status '(:content-type "text/plain; charset=utf-8") (list text)))

(defun %default-failure (env condition)
  (declare (ignore env))
  (typecase condition
    (oauth:wrong-user (%text 403 (princ-to-string condition)))
    (oauth:oauth-error (%text 400 (princ-to-string condition)))
    (t (%text 500 "The sign-in could not be finished. Go back to the site and try again."))))

(defun sign-in-return-handler (broker &key principal-of on-success on-failure)
  "A Clack handler for BROKER's redirect URI. It passes the query parameters to
AION/OAUTH:FINISH-SIGN-IN, with the principal of the request's app session.

PRINCIPAL-OF is required: a function of the env that returns the principal of the signed-in
user, or NIL. FINISH-SIGN-IN refuses unless it is the principal that started the sign-in, so
one user cannot link their account on the service to another user's.

ON-SUCCESS is a function of (ENV PRINCIPAL CONNECTION) returning the Clack response, such as a
redirect back to the app's settings page; by default, a short page.

ON-FAILURE is a function of (ENV CONDITION) returning the response when FINISH-SIGN-IN signals an
error. CONDITION is an AION/OAUTH:OAUTH-ERROR, whose report never contains a code, a token or a
verifier, or any other error, such as the one a URL check of BROKER signalled or one from its store.
Nothing is known about the report of such an error, so read it before showing it to a user. By
default the response is a 400, or a 403 for WRONG-USER, with the report of an OAUTH-ERROR; and for
any other error a 500 with a fixed sentence. The type of any other error is logged.

An error from PRINCIPAL-OF, ON-SUCCESS or ON-FAILURE is the app's own, and is not handled here."
  (check-type principal-of function)
  (lambda (env)
    (let ((current (funcall principal-of env)))
      (multiple-value-bind (principal connection failure)
          (handler-case (oauth:finish-sign-in broker current
                                              (http:form-alist (or (getf env :query-string) "")))
            (error (e) (values nil nil e)))
        (cond (failure
               (unless (typep failure 'oauth:oauth-error)
                 (log:warn "hyperion/oauth: a sign-in ended with an error"
                           :condition (princ-to-string (type-of failure))))
               (funcall (or on-failure #'%default-failure) env failure))
              (on-success (funcall on-success env principal connection))
              (t (%text 200 (format nil "Signed in to ~A. You can close this page." connection))))))))

(defun client-metadata-handler (broker)
  "A Clack handler that serves BROKER's client ID metadata document, for the route at the
broker's CLIENT-METADATA-URL."
  (lambda (env)
    (declare (ignore env))
    (list 200 '(:content-type "application/json")
          (list (oauth:client-metadata-document broker)))))
