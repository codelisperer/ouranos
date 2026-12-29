;;;; stay-local-tests.lisp --- a provider whose every request must stay on this machine (#1293)
;;;;
;;;; A provider made with :STAY-LOCAL T sends each request with aion/http-client's :STAY-LOCAL
;;;; (#1212). The client refuses a request to a host that is not loopback, before anything
;;;; connects, and a redirect to one. These tests check that the setting reaches the request,
;;;; and that the refusal reaches the caller as AION/HTTP-CLIENT:STAY-LOCAL-REFUSED, not wrapped
;;;; in PROVIDER-REQUEST-FAILED: the refusal means the configuration was broken, not that the
;;;; provider failed, so a caller that falls back to another provider on a provider failure must
;;;; not fall back on it. That the request then uses no proxy is aion/http-client's to test, and
;;;; it does (#1212).
;;;;
;;;; The hosts that are not loopback are names under .invalid and are never connected to: the
;;;; refusal comes before any lookup.

(cl:in-package #:praxeon/tests)

(def-suite llm-stay-local
  :description "praxeon/llm: a provider whose requests must stay on this machine (#1293)."
  :in praxeon)
(in-suite llm-stay-local)

(defparameter +stay-local-openai-reply+
  "{\"choices\":[{\"index\":0,\"finish_reason\":\"stop\",
     \"message\":{\"role\":\"assistant\",\"content\":\"local answer\"}}],
    \"usage\":{\"prompt_tokens\":3,\"completion_tokens\":2}}")

(defun %stay-local-server (&key (status 200) (body +stay-local-openai-reply+) location)
  "A handler answering every request with STATUS and BODY, plus a Location header when LOCATION
is given."
  (lambda (request stream)
    (declare (ignore request))
    (aion/test-http:write-response stream status
                                   (append '(("Content-Type" . "application/json"))
                                           (and location `(("Location" . ,location))))
                                   body)))

(defun %outcome (thunk)
  "What calling THUNK did: (:RETURNED value), or (:SIGNALLED condition)."
  (handler-case (list :returned (funcall thunk))
    (error (e) (list :signalled e))))

(defun %refused-p (outcome)
  (and (eq :signalled (first outcome))
       (typep (second outcome) 'aion/http-client:stay-local-refused)))

(defparameter +local-v1+ "http://127.0.0.1:8080/v1"
  "A base URL for a provider these tests make and never send a request with. Since #1455 the
generic \"openai\" backend and OPENAI-COMPATIBLE-EMBEDDINGS have no default base URL.")

(test provider-stay-local-is-nil-unless-set
  "Every provider class that sends requests over HTTP takes :STAY-LOCAL, and the default is NIL,
which keeps each request as it was. A provider class that has no such setting answers NIL."
  (is (null (llm:provider-stay-local (make-instance 'llm:anthropic :api-key "k" :model "m"))))
  (is (null (llm:provider-stay-local (make-instance 'llm:openai-compatible :model "m"
                                                                           :base-url +local-v1+))))
  (is (null (llm:provider-stay-local (make-instance 'llm:openai-compatible-embeddings
                                                    :model "m" :base-url +local-v1+))))
  (is (eq t (llm:provider-stay-local
             (make-instance 'llm:anthropic :api-key "k" :model "m" :stay-local t))))
  (is (eq t (llm:provider-stay-local (make-instance 'llm:openai-compatible :model "m"
                                                                           :base-url +local-v1+
                                                                           :stay-local t))))
  (is (eq t (llm:provider-stay-local (make-instance 'llm:openai-compatible-embeddings
                                                    :model "m" :base-url +local-v1+
                                                    :stay-local t))))
  (is (null (llm:provider-stay-local (make-instance 'llm:provider)))))

(test a-stay-local-provider-whose-endpoint-is-not-loopback-signals-the-refusal-itself
  "Each provider class, set to stay local and pointed at a host that is not loopback, signals
STAY-LOCAL-REFUSED, and not PROVIDER-REQUEST-FAILED, for a whole completion, a streamed one, and
an embedding. Control: without the setting, a failed request to a local server is still a
PROVIDER-REQUEST-FAILED."
  (let ((messages (list (llm:msg "user" "hi")))
        (cases
          (list (cons "anthropic"
                      (make-instance 'llm:anthropic :api-key "k" :model "m" :stay-local t
                                                    :endpoint "https://api.example.invalid/v1/messages"))
                (cons "openai-compatible"
                      (make-instance 'llm:openai-compatible :model "m" :stay-local t
                                                            :base-url "http://api.example.invalid/v1")))))
    (loop for (name . p) in cases
          do (let ((whole (%outcome (lambda () (llm:complete p messages))))
                   (streamed (%outcome (lambda ()
                                         (let ((llm:*on-text* (lambda (piece)
                                                                (declare (ignore piece)))))
                                           (llm:complete p messages))))))
               (is-true (%refused-p whole) "~A, whole: ~S" name whole)
               (is-true (%refused-p streamed) "~A, streamed: ~S" name streamed))))
  (let ((outcome (%outcome (lambda ()
                             (llm:embed (make-instance 'llm:openai-compatible-embeddings
                                                       :model "m" :stay-local t
                                                       :base-url "http://api.example.invalid/v1")
                                        "text")))))
    (is-true (%refused-p outcome) "embeddings: ~S" outcome))
  (aion/test-http:with-server (s (%stay-local-server :status 500 :body "{}"))
    (let ((outcome (%outcome (lambda ()
                               (llm:complete (make-instance 'llm:openai-compatible
                                                            :model "m"
                                                            :base-url (aion/test-http:server-url s "/v1"))
                                             (list (llm:msg "user" "hi")))))))
      (is (typep (second outcome) 'cnd:provider-request-failed)
          "control: a 500 is still a provider failure: ~S" outcome))))

(defun %complete-with-fallback (providers messages)
  "The fallback an app writes: try each of PROVIDERS in turn, moving to the next when one
signals PROVIDER-REQUEST-FAILED, and return the first completion."
  (loop for (p . rest) on providers
        do (handler-case (return (llm:complete p messages))
             (cnd:provider-request-failed (e)
               (unless rest (error e))))))

(test a-fallback-chain-does-not-pass-a-stay-local-refusal-to-the-next-provider
  "An app falls back to its next provider when one signals PROVIDER-REQUEST-FAILED. The first
provider is set to stay local and its request is refused; the next one stands for a remote
provider and records what it receives. The refusal reaches the app, and the next provider
receives nothing, because falling back to a remote provider would send the conversation off the
machine that the setting was there to keep it on. Control: when the first provider fails in an
ordinary way, a 500 from a local server, the chain does fall through."
  (let ((messages (list (llm:msg "user" "private"))))
    (aion/test-http:with-server (next (%stay-local-server))
      (let* ((remote (make-instance 'llm:openai-compatible
                                    :model "m" :base-url (aion/test-http:server-url next "/v1")))
             (outcome (%outcome
                       (lambda ()
                         (%complete-with-fallback
                          (list (make-instance 'llm:openai-compatible
                                               :model "m" :stay-local t
                                               :base-url "http://api.example.invalid/v1")
                                remote)
                          messages)))))
        (is-true (%refused-p outcome) "the refusal reaches the app: ~S" outcome)
        (is (= 0 (length (aion/test-http:server-requests next)))
            "the next provider received ~D requests"
            (length (aion/test-http:server-requests next))))
      (aion/test-http:with-server (failing (%stay-local-server :status 500 :body "{}"))
        (let ((before (length (aion/test-http:server-requests next))))
          (is (equal "local answer"
                     (llm:completion-text
                      (%complete-with-fallback
                       (list (make-instance 'llm:openai-compatible
                                            :model "m" :stay-local t
                                            :base-url (aion/test-http:server-url failing "/v1"))
                             (make-instance 'llm:openai-compatible
                                            :model "m"
                                            :base-url (aion/test-http:server-url next "/v1")))
                       messages)))
              "control: an ordinary failure falls through")
          (is (= (1+ before) (length (aion/test-http:server-requests next)))))))))

(test a-stay-local-refusal-is-not-retried
  "With *RETRY* set, a refused request is made once: the refusal is not a temporary failure, and
retrying it could only be refused again."
  (let ((scheduled 0)
        (llm:*retry* (aion/retry:make-retry-policy :max-attempts 3 :base-delay 0 :name "test")))
    (let ((outcome
            (handler-bind ((aion/retry:retry-scheduled (lambda (c) (declare (ignore c))
                                                         (incf scheduled))))
              (%outcome (lambda ()
                          (llm:complete (make-instance 'llm:openai-compatible
                                                       :model "m" :stay-local t
                                                       :base-url "http://api.example.invalid/v1")
                                        (list (llm:msg "user" "hi"))))))))
      (is-true (%refused-p outcome) "~S" outcome)
      (is (= 0 scheduled) "retries scheduled: ~D" scheduled))))

;;; --- the image providers (#1302) -----------------------------------------------------------
;;;
;;; OPENAI-IMAGES and GOOGLE-IMAGES send the prompt too, so they take :STAY-LOCAL the same way.
;;; Each case below runs for both classes; the reply a local server answers with is each
;;; provider's own, from image-tests and image-google-tests.

(defun %stay-local-image-providers (base-url-for &key stay-local)
  "An OPENAI-IMAGES and a GOOGLE-IMAGES provider, as (name . provider) pairs, made with
STAY-LOCAL and the base URL (funcall BASE-URL-FOR name)."
  (list (cons "openai"
              (praxeon/image:make-openai-images :api-key "k" :stay-local stay-local
                                                :base-url (funcall base-url-for "openai")))
        (cons "google"
              (praxeon/image:make-google-images :api-key "k" :stay-local stay-local
                                                :base-url (funcall base-url-for "google")))))

(defun %stay-local-image-reply (name)
  (if (equal name "openai") (%image-reply) (%google-reply)))

(defun %generate (provider)
  (praxeon/image:generate-image provider "a lighthouse at dusk"))

(test an-image-provider-takes-stay-local-and-the-default-is-nil
  "Both image provider classes answer PROVIDER-STAY-LOCAL: NIL unless set, and T when set
through MAKE-*, *-FROM-ENV or MAKE-INSTANCE."
  (is (null (llm:provider-stay-local (praxeon/image:make-openai-images :api-key "k"))))
  (is (null (llm:provider-stay-local (praxeon/image:make-google-images :api-key "k"))))
  (is (eq t (llm:provider-stay-local
             (praxeon/image:make-openai-images :api-key "k" :stay-local t))))
  (is (eq t (llm:provider-stay-local
             (praxeon/image:make-google-images :api-key "k" :stay-local t))))
  (is (eq t (llm:provider-stay-local
             (praxeon/image:openai-images-from-env :api-key "k" :stay-local t))))
  (is (eq t (llm:provider-stay-local
             (praxeon/image:google-images-from-env :api-key "k" :stay-local t))))
  (is (eq t (llm:provider-stay-local
             (make-instance 'praxeon/image:openai-images :api-key "k" :stay-local t)))))

(test a-stay-local-image-provider-whose-endpoint-is-not-loopback-signals-the-refusal-itself
  "Each image provider, set to stay local with a base URL whose host is not loopback, signals
STAY-LOCAL-REFUSED: not IMAGE-REQUEST-FAILED, which would tell the agent to try again later, and
not PROVIDER-REQUEST-FAILED. Control: without the setting, a 500 from a local server is still a
provider failure."
  (loop for (name . p) in (%stay-local-image-providers
                           (lambda (name) (format nil "https://~A.example.invalid/v1" name))
                           :stay-local t)
        do (let ((outcome (%outcome (lambda () (%generate p)))))
             (is-true (%refused-p outcome) "~A: ~S" name outcome)
             (is-false (typep (second outcome) 'praxeon/image:image-request-failed) "~A" name)
             (is-false (typep (second outcome) 'cnd:provider-request-failed) "~A" name)))
  (aion/test-http:with-server (s (%stay-local-server :status 500 :body "{}"))
    (loop for (name . p) in (%stay-local-image-providers
                             (lambda (name) (declare (ignore name))
                               (aion/test-http:server-url s "/v1")))
          do (let ((outcome (%outcome (lambda () (%generate p)))))
               (is (typep (second outcome) 'cnd:provider-request-failed)
                   "control, ~A: a 500 is still a provider failure: ~S" name outcome)))))

;;; --- a provider at a loopback endpoint: no redirect and no proxy (#1341) -------------------
;;;
;;; Since #1341 a provider whose endpoint is loopback, by ENDPOINT-LOOPBACK-P's rule, makes every
;;; request with :STAY-LOCAL T and :FOLLOW-REDIRECTS 0 (LLM:LOCAL-REQUEST-ARGUMENTS), whatever
;;; the provider's own :STAY-LOCAL says. So it follows no redirect, to any host or path, and it
;;; sends nothing through the proxy HTTPS_PROXY configures, for https as well as http. The cases
;;; are the calls that carry a user's text or prompt: an embedding, a whole completion, a
;;; streamed completion, and both image providers.
;;;
;;; Before #1341, a same-origin 307 was followed with the body, and an https request to a
;;; loopback endpoint went to the proxy as a CONNECT, unless the provider was made with
;;; :STAY-LOCAL T. Each test below failed on that code; each also has a control that shows its
;;; setup can see the thing it says did not happen.

(defparameter +stay-local-embedding-reply+
  "{\"object\":\"list\",\"data\":[{\"object\":\"embedding\",\"index\":0,\"embedding\":[0.1,0.2,0.3]}],
    \"model\":\"m\",\"usage\":{\"prompt_tokens\":1,\"total_tokens\":1}}")

(defun %stay-local-embedder (base-url &key stay-local)
  (make-instance 'llm:openai-compatible-embeddings :model "m" :base-url base-url :dimensions 3
                                                   :stay-local stay-local))

(defun %stay-local-chat (base-url &key stay-local)
  (make-instance 'llm:openai-compatible :model "m" :base-url base-url :stay-local stay-local))

(defun %stay-local-calls (base-url &key stay-local)
  "Each call that sends a user's text or prompt, as (name . thunk), from a provider at BASE-URL
made with STAY-LOCAL: an embedding, a whole completion, a streamed completion, and an image from
each image provider."
  (append
   (list (cons "embeddings"
               (lambda () (llm:embed (%stay-local-embedder base-url :stay-local stay-local)
                                     "a private paragraph")))
         (cons "chat"
               (lambda () (llm:complete (%stay-local-chat base-url :stay-local stay-local)
                                        (list (llm:msg "user" "a private paragraph")))))
         (cons "streamed chat"
               (lambda () (let ((llm:*on-text* (lambda (piece) (declare (ignore piece)))))
                            (llm:complete (%stay-local-chat base-url :stay-local stay-local)
                                          (list (llm:msg "user" "a private paragraph")))))))
   (loop for (name . p) in (%stay-local-image-providers (lambda (name) (declare (ignore name))
                                                          base-url)
                                                        :stay-local stay-local)
         collect (let ((p p))
                   (cons (format nil "~A images" name) (lambda () (%generate p)))))))

(defun %redirecting-server (location-for &key (reply +stay-local-embedding-reply+))
  "A handler that answers a request under /v1/ with a 307 to (funcall LOCATION-FOR path), and any
other request with REPLY."
  (lambda (request stream)
    (let ((path (aion/test-http:request-path request)))
      (if (eql 0 (search "/v1/" path))
          (aion/test-http:write-response stream 307
                                         `(("Location" . ,(funcall location-for path))) "")
          (aion/test-http:write-response stream 200 '(("Content-Type" . "application/json"))
                                         reply)))))

(test llm-local-request-arguments-decides-by-the-endpoint-s-host
  "A loopback URL gets :STAY-LOCAL T and :FOLLOW-REDIRECTS 0 whatever the provider's setting; any
other URL gets the provider's setting and nothing else. One that does not parse is refused, because
whether it is on this machine is not known (#1600's re-review); before, it was sent as if it were not."
  (dolist (url '("http://127.0.0.1:8080/v1" "https://localhost/v1" "http://[::1]:11434/v1"))
    (dolist (stay-local '(nil t))
      (is (equal '(:stay-local t :follow-redirects 0) (llm:local-request-arguments url stay-local))
          "~A, stay-local ~A" url stay-local)))
  (dolist (url '("https://api.example.invalid/v1" "http://192.168.1.5:8080/v1"))
    (dolist (stay-local '(nil t))
      (is (equal (list :stay-local stay-local) (llm:local-request-arguments url stay-local))
          "~A, stay-local ~A" url stay-local)))
  (dolist (url '("not a url" "http://::1:11434/v1"))
    (dolist (stay-local '(nil t))
      (signals error (llm:local-request-arguments url stay-local) "~A, stay-local ~A" url stay-local))))

(test a-provider-at-a-loopback-endpoint-follows-no-redirect
  "A local server answers each call with a 307: to a host off the machine, to a second local
server, and to another path on itself. For every call, with :STAY-LOCAL off and on, the redirect
is not followed: the server receives the one request, and the second local server receives
nothing. The 307 is signalled as PROVIDER-REQUEST-FAILED, except that a provider made with
:STAY-LOCAL T signals AION/HTTP-CLIENT:STAY-LOCAL-REFUSED, naming the target, for the redirect off
the machine, as it did before #1341 (Copilot's review of #1491).

Control: the same server's same-origin 307, sent by aion/http-client with its default of
following redirects, is followed and answered, so a followed redirect would have been seen. On the
code before #1341, the same-origin case returned a vector for the embedding."
  (aion/test-http:with-server (target (%stay-local-server :body +stay-local-embedding-reply+))
    (let ((locations
            (list (cons "a host off the machine"
                        (lambda (path) (format nil "https://elsewhere.example.invalid~A" path)))
                  (cons "a second local server"
                        (lambda (path) (aion/test-http:server-url target path)))
                  (cons "another path on the same server"
                        (lambda (path) (format nil "/v2/~A" (subseq path 4))))
                  ;; A relative Location whose query holds a URL stays on the server: not refused
                  ;; with :STAY-LOCAL T, so a caller's retries and fallbacks still apply (train
                  ;; 113's review).
                  (cons "a path on the same server whose query names another host"
                        (lambda (path)
                          (format nil "/v2/~A?next=https://elsewhere.example.invalid/"
                                  (subseq path 4)))))))
      (loop for (where . location-for) in locations
            do (dolist (stay-local '(nil t))
                 (aion/test-http:with-server (s (%redirecting-server location-for))
                   (loop for (name . call) in (%stay-local-calls (aion/test-http:server-url s "/v1")
                                                                 :stay-local stay-local)
                         do (let* ((before (length (aion/test-http:server-requests s)))
                                   (outcome (%outcome call))
                                   (received (- (length (aion/test-http:server-requests s)) before))
                                   (refused (and stay-local
                                                 (string= where "a host off the machine"))))
                              (if refused
                                  (is (and (%refused-p outcome)
                                           (eql 0 (search "https://elsewhere.example.invalid/v1/"
                                                          (aion/http-client:stay-local-refused-url
                                                           (second outcome)))))
                                      "~A, 307 to ~A, stay-local T: refused, naming the target: ~S"
                                      name where outcome)
                                  (is (typep (second outcome) 'cnd:provider-request-failed)
                                      "~A, 307 to ~A, stay-local ~A: the 307 is the answer: ~S"
                                      name where stay-local outcome))
                              (is (= 1 received)
                                  "~A, 307 to ~A, stay-local ~A: the server received ~D requests"
                                  name where stay-local received))))))
      (is (= 0 (length (aion/test-http:server-requests target)))
          "the second local server received ~D requests"
          (length (aion/test-http:server-requests target)))))
  (aion/test-http:with-server (s (%redirecting-server (lambda (path)
                                                        (format nil "/v2/~A" (subseq path 4)))))
    (let ((response (aion/http-client:send-request
                     (aion/http-client:make-request :method :post
                                                    :url (aion/test-http:server-url s "/v1/embeddings")
                                                    :content "{}")
                     '())))
      (is (= 200 (aion/http-client:response-status response))
          "control: a request made without LOCAL-REQUEST-ARGUMENTS follows the same-origin 307")
      (is (= 2 (length (aion/test-http:server-requests s)))
          "control: the server saw the request and the followed one"))))

(test llm-off-machine-redirect-reads-the-location-against-the-request
  "Which redirect targets count as off the machine: a relative Location stays on the request's
host; a protocol-relative one takes its scheme; an absolute one is off the machine unless it is
loopback, and so is one that does not parse. A status that is not 3xx is never a redirect."
  (let ((url "http://127.0.0.1:8080/v1/chat/completions"))
    (dolist (location '("/v2/x" "x" "http://localhost:9/x" "https://[::1]/x" "//127.0.0.1:9/x"
                        ;; A URL in a relative Location's query or fragment is not its target.
                        "/v2/x?next=https://elsewhere.example.invalid/"
                        "x?u=http://elsewhere.example.invalid/" "#https://elsewhere.example.invalid/"
                        "?next=https://elsewhere.example.invalid/"))
      (is (null (llm::%off-machine-redirect url 307 location)) "~S stays on the machine" location))
    (dolist (location '("https://elsewhere.example.invalid/x" "//elsewhere.example.invalid/x"
                        "http://192.168.1.5/x" "http://evil.example\\@127.0.0.1/x"
                        "HTTPS://elsewhere.example.invalid/x" "git+ssh://elsewhere.example.invalid/x"))
      (is (stringp (llm::%off-machine-redirect url 307 location)) "~S is off the machine" location))
    (is (equal "http://elsewhere.example.invalid/x"
               (llm::%off-machine-redirect url 302 "//elsewhere.example.invalid/x"))
        "a protocol-relative Location takes the request's scheme")
    (is (null (llm::%off-machine-redirect url 200 "https://elsewhere.example.invalid/x"))
        "a 200 with a Location is not a redirect")
    (is (null (llm::%off-machine-redirect url 307 nil)) "a 3xx without a Location names nothing")))

(test a-fallback-chain-does-not-pass-on-a-stay-local-provider-redirected-off-the-machine
  "An app falls back to its next provider on PROVIDER-REQUEST-FAILED. The first provider is set to
stay local and its local server redirects off the machine; the next provider records what it
receives. The refusal reaches the app and the next provider receives nothing. Control: the same
chain whose first provider is not set to stay local falls through, because that redirect is then
an ordinary failure (Copilot's review of #1491)."
  (let ((messages (list (llm:msg "user" "private"))))
    (aion/test-http:with-server (next (%stay-local-server))
      (aion/test-http:with-server (s (%redirecting-server
                                      (lambda (path)
                                        (format nil "https://elsewhere.example.invalid~A" path))))
        (let* ((remote (make-instance 'llm:openai-compatible
                                      :model "m" :base-url (aion/test-http:server-url next "/v1")))
               (outcome (%outcome
                         (lambda ()
                           (%complete-with-fallback
                            (list (%stay-local-chat (aion/test-http:server-url s "/v1") :stay-local t)
                                  remote)
                            messages)))))
          (is-true (%refused-p outcome) "the refusal reaches the app: ~S" outcome)
          (is (= 0 (length (aion/test-http:server-requests next)))
              "the next provider received ~D requests"
              (length (aion/test-http:server-requests next)))
          (is (equal "local answer"
                     (llm:completion-text
                      (%complete-with-fallback
                       (list (%stay-local-chat (aion/test-http:server-url s "/v1")) remote)
                       messages)))
              "control: without :STAY-LOCAL the redirect is an ordinary failure and the chain falls through")
          (is (= 1 (length (aion/test-http:server-requests next)))))))))

(defun %unused-local-port ()
  "A port on 127.0.0.1 that nothing listens on: one a test server was given and then gave up."
  (let ((s (aion/test-http:start-server (lambda (request stream)
                                          (declare (ignore request stream))))))
    (prog1 (aion/test-http:server-port s)
      (aion/test-http:stop-server s))))

(test a-provider-at-an-https-loopback-endpoint-sends-nothing-to-the-proxy
  "An https endpoint on 127.0.0.1 with a proxy configured, as HTTPS_PROXY configures it: dexador
reads HTTPS_PROXY into DEXADOR.UTIL:*DEFAULT-PROXY* when it loads, so the test binds that, as
aion/http-client's own test does. The proxy is a local server that records what it receives. The
endpoint is a port nothing listens on, so a direct request fails to connect, and the test reads
only where the request went. With :STAY-LOCAL off and on, no call sends anything to the proxy.

Control: an https endpoint that is not loopback sends each call to the proxy, as a CONNECT, so the
proxy would have seen a proxied request. A streamed completion is left out of the control, because
its connection is opened directly for every host. On the code before #1341, the loopback endpoint did too
when :STAY-LOCAL was off.

Skipped on Windows, where dexador's WinHTTP backend never uses *DEFAULT-PROXY* (#914), so the
control could not see the proxy used."
  (if (uiop:os-windows-p)
      (skip "WinHTTP ignores dexador's *DEFAULT-PROXY* (#914)")
      (aion/test-http:with-server (proxy (%stay-local-server :status 502 :body "proxy"))
        (let ((dexador.util:*default-proxy* (aion/test-http:server-url proxy ""))
              (endpoint (format nil "https://127.0.0.1:~D/v1" (%unused-local-port))))
          (flet ((proxied () (length (aion/test-http:server-heads proxy))))
            (dolist (stay-local '(nil t))
              (loop for (name . call) in (%stay-local-calls endpoint :stay-local stay-local)
                    do (let ((outcome (%outcome call)))
                         (is (eq :signalled (first outcome))
                             "~A, stay-local ~A: nothing listens there, so the call cannot succeed: ~S"
                             name stay-local outcome)
                         (is (= 0 (proxied)) "~A, stay-local ~A: the proxy received ~D requests"
                             name stay-local (proxied)))))
            ;; Not the streamed chat: AION/HTTP-CLIENT:OPEN-RESPONSE-STREAM opens its connection
            ;; directly and follows no redirect, for every host, so it never uses the proxy and
            ;; there is nothing for a control to show.
            (loop for (name . call) in (remove "streamed chat"
                                               (%stay-local-calls "https://api.example.invalid/v1")
                                               :key #'car :test #'string=)
                  do (let ((before (proxied)))
                       (%outcome call)
                       (is (= (1+ before) (proxied))
                           "control, ~A: an endpoint that is not loopback goes to the proxy" name)
                       (is-true (search "CONNECT" (or (first (aion/test-http:server-heads proxy)) ""))
                                "control, ~A: as a CONNECT: ~S"
                                name (first (aion/test-http:server-heads proxy))))))))))
