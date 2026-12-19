;;;; web-prefix-tests.lisp --- an app served under a path prefix (#1544)
;;;;
;;;; An app can serve several praxeon/web apps, one per persona for example, each under its own
;;;; prefix on the host app's origin. These tests check the conditions that arrangement depends
;;;; on: the app writes no URL outside its prefix, answers nothing outside it, refuses a prefix it
;;;; cannot serve, shares no session, stream ticket or running turn with an app under another
;;;; prefix, scopes its lang cookie to its prefix, and may be framed by its own origin only. The
;;;; refusal of a write from another site is tested here too, with a prefix and without. The apps
;;;; are the echo and grant apps of web-tests.lisp.

(cl:in-package #:praxeon/web/tests)

(in-suite praxeon-web)

(defparameter *prefix-needles* '("/api/" "/embed/" "/embed.js" "/_hyperion/")
  "The paths of an app's own routes and of its vendored assets.")

(defun %outside-prefix (text prefix)
  "Each occurrence in TEXT of one of *PREFIX-NEEDLES* that does not come right after PREFIX, as
(needle . the 40 characters before it), and the number of occurrences found in all."
  (let ((outside '()) (found 0))
    (dolist (needle *prefix-needles*)
      (loop with start = 0
            for at = (search needle text :start2 start)
            while at
            do (incf found)
               (let ((before (max 0 (- at (length prefix)))))
                 (unless (and (>= at (length prefix))
                              (string= prefix text :start2 before :end2 at))
                   (push (cons needle (subseq text (max 0 (- at 40)) at)) outside)))
               (setf start (1+ at))))
    (values outside found)))

(defun %prefixed-grant-app (public-key prefix &rest keys)
  "A grant app for audience \"svc\", streaming, embeddable from *EMBED-ORIGINS*, under PREFIX."
  (apply #'%grant-app public-key :prefix prefix :transport :sse :embed-origins *embed-origins*
         keys))

(defun %blocking-keyed-app (prefix)
  "An app under PREFIX with one conversation per `who' parameter, whose turn waits until it is
cancelled, or for ten seconds."
  (web:make-app :prefix prefix
                :conversation-key (lambda (env) (hyperion/http:query-param env "who"))
                :make-agent (lambda (key) (actor:make-agent :name key))
                :responder (lambda (agent message locale)
                             (declare (ignore agent message locale))
                             ;; A responder that returns a reply after a cancel has it
                             ;; published, so a stopped turn returns NIL.
                             (flet ((cancelled-p ()
                                      (and actor:*turn-cancel*
                                           (actor:turn-cancelled-p actor:*turn-cancel*))))
                               (loop repeat 500 until (cancelled-p) do (sleep 0.02))
                               (if (cancelled-p) nil "done")))))

(defun %session-under (app prefix private-key)
  "A session id from APP's session exchange under PREFIX, for a grant made with PRIVATE-KEY, or NIL."
  (multiple-value-bind (status headers body)
      (%call app :post (format nil "~A/embed/session" prefix)
             :authorization (format nil "Grant ~A" (%grant-token private-key)))
    (declare (ignore headers))
    (and (eql status 200) (gethash "session" (com.inuoe.jzon:parse body)))))

(defun %ticket-under (app prefix authorization)
  "A stream ticket from APP under PREFIX for the session in AUTHORIZATION, or NIL."
  (multiple-value-bind (status headers body)
      (%call app :post (format nil "~A/embed/stream-ticket" prefix) :authorization authorization)
    (declare (ignore headers))
    (and (eql status 200) (gethash "ticket" (com.inuoe.jzon:parse body)))))

(defun %say-under (app prefix text)
  (values (%call app :post (format nil "~A/api/message" prefix)
                 :json (format nil "{\"message\":\"~A\"}" text))))

(test an-app-under-a-prefix-writes-no-url-outside-it
  "Every URL to one of the app's routes or assets that the page, a poll, the embed panel, the embed
loader and a stream event write starts with the prefix. Control: the same app with no prefix writes
those URLs, so the scan has something to find."
  (multiple-value-bind (priv pub) (aion/signature:generate-key-pair)
    (let ((prefix "/assistant/helper")
          (app (%prefixed-grant-app pub "/assistant/helper"))
          (plain (%prefixed-grant-app pub "")))
      (flet ((bodies (a p)
               (let* ((auth (format nil "Session ~A" (%session-under a p priv)))
                      (ticket (%ticket-under a p auth)))
                 (is-true ticket "~S: no stream ticket" p)
                 (list
                  (cons :page (nth-value 2 (%call a :get (format nil "~A/" p) :authorization auth)))
                  (cons :poll (nth-value 2 (%call a :get (format nil "~A/api/progress" p)
                                                  :authorization auth)))
                  (cons :panel (nth-value 2 (%call a :get (format nil "~A/embed/panel" p))))
                  (cons :loader (nth-value 2 (%call a :get (format nil "~A/embed.js" p))))
                  (cons :stream (first (%read-stream
                                        (nth-value 2 (%call a :get (format nil "~A/api/events" p)
                                                            :query (format nil "ticket=~A" ticket))))))))))
        (dolist (part (bodies app prefix))
          (multiple-value-bind (outside found) (%outside-prefix (or (cdr part) "") prefix)
            (is (plusp found) "~A: no URL of the app's found, so this checked nothing" (car part))
            (is (null outside) "~A writes URLs outside ~A: ~S" (car part) prefix outside)))
        (dolist (part (bodies plain ""))
          (is (plusp (nth-value 1 (%outside-prefix (or (cdr part) "") "")))
              "control, ~A: the unprefixed app wrote none of its URLs" (car part))
          (is (null (search prefix (or (cdr part) "")))
              "control, ~A: the unprefixed app wrote the prefix" (car part)))))))

(defun %status (app path)
  "The status APP answers a GET of PATH with. The body is not read, so it may be octets."
  (first (funcall app (list :request-method :get :path-info path
                            :headers (make-hash-table :test 'equal)))))

(test an-app-under-a-prefix-answers-only-under-it
  "The prefix alone and the prefix with `/' are the chat page, the routes and the vendored assets
answer under the prefix, and a path outside it is 404, including one that only starts with the
prefix's characters."
  (let* ((prefix "/assistant/helper")
         (app (%echo-app :prefix prefix)))
    (is (eql 200 (nth-value 0 (%call app :get prefix))))
    (is (eql 200 (nth-value 0 (%call app :get (format nil "~A/" prefix)))))
    (is (eql 200 (nth-value 0 (%call app :get (format nil "~A/api/progress" prefix)))))
    (is (eql 200 (%status app (format nil "~A~A" prefix (hyperion/assets:url :htmx)))))
    (is (eql 200 (%say-under app prefix "hello")))
    (dolist (outside (list "/" "/api/progress" "/api/message" (hyperion/assets:url :htmx)
                           "/assistant" "/assistant/helperx" "/assistant/helperx/api/progress"
                           "/other/assistant/helper/"))
      (is (eql 404 (%status app outside)) "~A was answered" outside))
    (is (eql 404 (nth-value 0 (%call app :post "/api/message"
                                     :json "{\"message\":\"hi\"}"))))))

(test make-app-refuses-a-prefix-it-cannot-serve
  "A prefix that is not empty starts with `/', does not end with one, and has segments of letters,
digits, `-', `_' and `.' that are not only dots. :DEV, whose poller reads fixed paths, is refused
with a prefix. Control: the prefixes the pane uses are accepted."
  (dolist (bad (list "p" "/p/" "/" "/p//x" "/.." "/p/." "/p/ x" "/p?x" "/p#x" "/p%2fx"
                     (format nil "/~A" (code-char 233)) 42 nil))
    (signals error (%echo-app :prefix bad) "~S was accepted" bad))
  (signals error (%echo-app :prefix "/p" :dev t))
  (dolist (good (list "" "/p" "/assistant/helper" "/a-b_c.d/e1" "/x/v1.2"))
    (finishes (%echo-app :prefix good))))

(test two-apps-under-two-prefixes-share-no-session-ticket-or-turn
  "Two grant apps made with the same key and audience, under two prefixes: a session or stream
ticket from one is refused by the other. Two keyed apps under two prefixes, each running a turn
for the same key: Stop in one ends that turn as stopped, and the other keeps running. Control:
the session, the ticket and Stop each work in the app that issued them."
  (multiple-value-bind (priv pub) (aion/signature:generate-key-pair)
    (let* ((a (%prefixed-grant-app pub "/pane/a"))
           (b (%prefixed-grant-app pub "/pane/b"))
           (session (%session-under a "/pane/a" priv))
           (auth (format nil "Session ~A" session)))
      (is-true session)
      (is (eql 200 (nth-value 0 (%call a :post "/pane/a/api/message" :authorization auth
                                       :json "{\"message\":\"hi\"}")))
          "control: a's session in a")
      (is (eql 401 (nth-value 0 (%call b :post "/pane/b/api/message" :authorization auth
                                       :json "{\"message\":\"hi\"}")))
          "a's session was accepted by b")
      (is (eql 401 (nth-value 0 (%call b :post "/pane/b/embed/stream-ticket" :authorization auth)))
          "b gave a stream ticket for a's session")
      (let ((ticket (%ticket-under a "/pane/a" auth)))
        (is-true ticket "control: a gives a ticket for its own session")
        (is (eql 401 (nth-value 0 (%call b :get "/pane/b/api/events"
                                         :query (format nil "ticket=~A" ticket))))
            "b opened a stream with a's ticket"))))
  (let ((a (%blocking-keyed-app "/pane/a"))
        (b (%blocking-keyed-app "/pane/b")))
    (flet ((poll (app prefix)
             ;; From the start of the transcript, with the conversation's epoch, as %POLL does.
             (let* ((path (format nil "~A/api/progress" prefix))
                    (epoch (%epoch-in (nth-value 2 (%call app :get path :query "who=u")))))
               (nth-value 2 (%call app :get path :query (format nil "who=u&after=~A:0" epoch)))))
           (send (app prefix)
             (nth-value 0 (%call app :post (format nil "~A/api/message" prefix) :query "who=u"
                                 :form "message=wait"))))
      (is (eql 200 (send a "/pane/a")))
      (is (eql 200 (send b "/pane/b")))
      (is-true (await (lambda () (and (%stop-shown-p (poll a "/pane/a"))
                                      (%stop-shown-p (poll b "/pane/b")))))
               "both turns should be running")
      (is (eql 200 (nth-value 0 (%call a :post "/pane/a/api/cancel" :query "who=u"))))
      (is-true (await (lambda () (search "Stopped." (poll a "/pane/a"))))
               "control: Stop in a did not stop a's turn")
      (sleep 0.2)
      (let ((other (poll b "/pane/b")))
        (is-true (%stop-shown-p other) "Stop in a ended b's turn")
        (is (null (search "Stopped." other)) "b's turn shows as stopped"))
      (%call b :post "/pane/b/api/cancel" :query "who=u")
      (is-true (await (lambda () (search "Stopped." (poll b "/pane/b"))))))))

(test the-lang-cookie-of-an-app-under-a-prefix-has-the-prefix-as-its-path
  "A ?lang= choice in an app under a prefix sets the lang cookie with the prefix as its Path, so it
does not change the language of the host app or of an app under another prefix. Control: an app
with no prefix sets it on /, and a request without ?lang= sets none."
  (let* ((dictionary (hyperion/i18n:make-dictionary
                      (com.inuoe.jzon:parse "{\"en\":{},\"es\":{}}")))
         (prefixed (web:make-app :agent (quiet-agent) :dictionary dictionary :prefix "/pane/a"))
         (plain (web:make-app :agent (quiet-agent) :dictionary dictionary)))
    (flet ((cookie (app path query)
             (multiple-value-bind (status headers) (%call app :get path :query query)
               (is (eql 200 status) "~A?~A was ~A" path query status)
               (getf headers :set-cookie))))
      (let ((set (cookie prefixed "/pane/a/" "lang=es")))
        (is (search "lang=es;" set) "~S" set)
        (is (search "Path=/pane/a;" set) "the cookie is not kept to the prefix: ~S" set))
      (let ((set (cookie plain "/" "lang=es")))
        (is (search "Path=/;" set) "control: ~S" set))
      (is (null (cookie prefixed "/pane/a/" nil)) "a request without ?lang= set the cookie"))))

(defun %counting-app (counter &rest keys)
  "An app whose turn adds 1 to (CAR COUNTER) and answers \"ok\". KEYS go to MAKE-APP."
  (apply #'web:make-app
         :responder (lambda (agent message locale)
                      (declare (ignore agent message locale))
                      (sb-ext:atomic-incf (car counter))
                      "ok")
         keys))

(defun %post-message (app prefix headers)
  (values (%call app :post (format nil "~A/api/message" prefix)
                 :json "{\"message\":\"hi\"}" :headers headers)))

(test a-write-from-another-site-is-refused-and-starts-no-turn
  "A POST from a page of another origin, by Sec-Fetch-Site or, without it, by an Origin that is not
the Host, is 403 and runs no turn, with a prefix and without one. Controls: the same POST from
this origin, from a program that sends neither header, and with an Authorization credential, which
a browser never adds by itself, is not refused; and a cross-site GET of the page is answered."
  (dolist (prefix '("" "/assistant/helper"))
    (let* ((counter (list 0))
           (app (if (string= prefix "")
                    (%counting-app counter)
                    (%counting-app counter :prefix prefix))))
      (dolist (headers '((("sec-fetch-site" . "cross-site"))
                         (("sec-fetch-site" . "same-site"))
                         (("sec-fetch-site" . "none"))
                         (("origin" . "https://evil.example") ("host" . "app.example"))
                         (("origin" . "null") ("host" . "app.example"))
                         ;; Sec-Fetch-Site decides when both are sent.
                         (("sec-fetch-site" . "cross-site") ("origin" . "https://app.example")
                          ("host" . "app.example"))))
        (is (eql 403 (%post-message app prefix headers))
            "prefix ~S, ~S was answered" prefix headers))
      (is (eql 403 (nth-value 0 (%call app :post (format nil "~A/api/cancel" prefix)
                                       :headers '(("sec-fetch-site" . "cross-site")))))
          "prefix ~S: a cross-site Stop was answered" prefix)
      (is (eql 0 (car counter)) "prefix ~S: a refused request ran ~D turn(s)" prefix (car counter))
      ;; Controls.
      (dolist (headers '((("sec-fetch-site" . "same-origin"))
                         (("origin" . "https://app.example") ("host" . "app.example"))
                         ()))
        (is (eql 200 (%post-message app prefix headers))
            "control, prefix ~S: ~S refused" prefix headers))
      (is (eql 3 (car counter)) "control, prefix ~S: ~D turns ran" prefix (car counter))
      (is (not (eql 403 (nth-value 0 (%call app :post (format nil "~A/embed/session" prefix)
                                            :authorization "Grant not-a-valid-token"
                                            :headers '(("sec-fetch-site" . "cross-site"))))))
          "control, prefix ~S: a cross-site request with a Grant credential was refused" prefix)
      (is (eql 200 (nth-value 0 (%call app :get (if (string= prefix "") "/" prefix)
                                       :headers '(("sec-fetch-site" . "cross-site")))))
          "control, prefix ~S: a cross-site GET of the page was refused" prefix))))

(test an-app-under-a-prefix-may-be-framed-by-this-origin-only
  "Behind hyperion/server's default security headers, which forbid framing, an app under a prefix
says that this origin may frame it and no other, once each. Control: the same app with no prefix
keeps the default, DENY."
  (let ((under (hyperion/security-headers:wrap-security-headers
                (%echo-app :prefix "/assistant/helper")))
        (root (hyperion/security-headers:wrap-security-headers (%echo-app))))
    (multiple-value-bind (status headers) (%call under :get "/assistant/helper")
      (is (eql 200 status))
      (is (equal "SAMEORIGIN" (getf headers :x-frame-options)) "~S" headers)
      (is (search "frame-ancestors 'self'" (or (getf headers :content-security-policy) ""))
          "~S" (getf headers :content-security-policy))
      (is (= 1 (loop for (k nil) on headers by #'cddr count (eq k :x-frame-options)))
          "two X-Frame-Options headers: ~S" headers))
    (multiple-value-bind (status headers) (%call root :get "/")
      (is (eql 200 status))
      (is (equal "DENY" (getf headers :x-frame-options)) "control: ~S" headers))))
