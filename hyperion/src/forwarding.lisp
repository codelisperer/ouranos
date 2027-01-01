;;;; forwarding.lisp --- hyperion/forwarding: send a browser to another site from a form POST (#1181)

(cl:defpackage #:hyperion/forwarding
  (:use #:cl)
  (:documentation
   "FORWARDING-RESPONSE, a page that sends the browser on to another address. A system of its own, and not
part of hyperion/oauth where it began, so that hyperion/oidc can use it without loading aion/oauth, whose
PKCE digest is not OpenSSL's (praxeon/docs/fips.md). hyperion/oauth still exports the same function.")
  (:export #:forwarding-response))

(cl:in-package #:hyperion/forwarding)

(defun %escape-attribute (string)
  "STRING with &, <, >, \" and ' replaced by character references, so that it can be written
inside a quoted HTML attribute or as text."
  (with-output-to-string (out)
    (loop for c across string
          do (case c
               (#\& (write-string "&amp;" out))
               (#\< (write-string "&lt;" out))
               (#\> (write-string "&gt;" out))
               (#\" (write-string "&quot;" out))
               (#\' (write-string "&#39;" out))
               (t (write-char c out))))))

(defun %http-url-p (url)
  (let ((colon (position #\: url)))
    (and colon
         (member (subseq url 0 colon) '("https" "http") :test #'string-equal)
         (eql (1+ colon) (search "//" url :start2 (1+ colon))))))

(defun forwarding-response (url &key (link-text "Continue to sign in"))
  "A Clack response that sends the browser on to URL: a 200 HTML page with a meta refresh to
URL and a visible link to it, for a browser that does not follow the refresh.

Use it to answer a form POST that starts a sign-in, in place of a 303 to the authorization
server. When the app's Content-Security-Policy has form-action 'self', the browser applies
that directive to the target of a redirect that follows a form submission as well, and blocks
a redirect to another host without showing anything on the page (#1181). A meta refresh is a
navigation, not a form submission, so form-action does not apply to it.

URL is normally what AION/OAUTH:START-SIGN-IN returned. It must be an http or https URL;
anything else signals an error, so a javascript: URL cannot reach the link. It is written
into the page with &, <, >, \" and ' escaped. LINK-TEXT is escaped the same way.

The response carries Cache-Control: no-store, because the page contains the authorization
URL with the sign-in's state and PKCE challenge, and Referrer-Policy: no-referrer, so the
browser does not send the address of the app's page to the authorization server.
HYPERION/SECURITY-HEADERS leaves both in place, because it never replaces a header the
response already has."
  (check-type url string)
  (check-type link-text string)
  (unless (%http-url-p url)
    (error "forwarding-response: ~S is not an http or https URL." url))
  (let ((href (%escape-attribute url))
        (text (%escape-attribute link-text)))
    (list 200
          '(:content-type "text/html; charset=utf-8"
            :cache-control "no-store"
            :referrer-policy "no-referrer")
          (list (with-output-to-string (out)
                  (format out "<!doctype html>~%<html><head><meta charset=\"utf-8\">~%")
                  (format out "<meta http-equiv=\"refresh\" content=\"0; url=~A\">~%" href)
                  (format out "<title>~A</title></head>~%" text)
                  (format out "<body><p><a href=\"~A\">~A</a></p></body></html>~%"
                          href text))))))
