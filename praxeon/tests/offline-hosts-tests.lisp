;;;; offline-hosts-tests.lisp --- while PRAXEON_OFFLINE is on, a provider reaches only an allowed host (#1459)
;;;;
;;;; With PRAXEON_OFFLINE on, every provider's URL is checked when the provider is made and again
;;;; when each request is built (LLM:CHECK-OFFLINE-URL). The allowed hosts are loopback ones and
;;;; the names in PRAXEON_OFFLINE_HOSTS. Anything else signals
;;;; PRAXEON/CONDITIONS:OFFLINE-HOST-REFUSED, which is not a PROVIDER-REQUEST-FAILED.
;;;;
;;;; Hosts under .invalid are never connected to: each refusal comes before any connection. The
;;;; host "localhost." (with the trailing dot) resolves to this machine on Linux but is not
;;;; loopback by its spelling, so it stands for a host that is reachable and not allowed.

(cl:in-package #:praxeon/tests)

(def-suite llm-offline-hosts
  :description "praxeon/llm: while PRAXEON_OFFLINE is on, a provider reaches only an allowed host (#1459)."
  :in praxeon)
(in-suite llm-offline-hosts)

(defun %offline-refusal (thunk)
  "The REASON and HOST of the OFFLINE-HOST-REFUSED that THUNK signals, as a list, or
(:RETURNED) when it signals nothing. Any other condition is returned as (:OTHER condition)."
  (handler-case (progn (funcall thunk) (list :returned))
    (cnd:offline-host-refused (c)
      (list (cnd:offline-host-refused-reason c) (cnd:offline-host-refused-host c)))
    (error (e) (list :other e))))

(defun %offline-providers (url)
  "One provider of each class that sends over HTTP, as (name . thunk making it at URL)."
  (list (cons "openai-compatible"
              (lambda () (make-instance 'llm:openai-compatible :model "m" :base-url url)))
        (cons "anthropic"
              (lambda () (make-instance 'llm:anthropic :api-key "k" :model "m"
                                                       :endpoint (format nil "~A/messages" url))))
        (cons "openai-compatible-embeddings"
              (lambda () (make-instance 'llm:openai-compatible-embeddings :model "m" :base-url url)))
        (cons "voyage-embeddings"
              (lambda () (make-instance 'llm:voyage-embeddings :api-key "k" :model "m"
                                                               :base-url url)))
        (cons "voyage-reranker"
              (lambda () (make-instance 'llm:voyage-reranker :api-key "k" :model "m"
                                                             :base-url url)))
        (cons "tei-reranker"
              (lambda () (make-instance 'llm:tei-reranker :base-url url)))
        (cons "openai-images"
              (lambda () (praxeon/image:make-openai-images :api-key "k" :base-url url)))
        (cons "google-images"
              (lambda () (praxeon/image:make-google-images :api-key "k" :base-url url)))))

(test offline-hosts-reads-a-comma-separated-list
  (with-model-env (("PRAXEON_OFFLINE_HOSTS" " Llama-Chat , ,llama-embed.rag.svc.cluster.local,"))
    (is (equal '("llama-chat" "llama-embed.rag.svc.cluster.local") (llm:offline-hosts))))
  (with-model-env ()
    (is (null (llm:offline-hosts)) "unset is no hosts")))

(test check-offline-url-allows-loopback-and-listed-hosts-and-refuses-the-rest
  (with-model-env (("PRAXEON_OFFLINE" "1") ("PRAXEON_OFFLINE_HOSTS" "llama-chat"))
    (dolist (url '("http://127.0.0.1:8080/v1" "https://localhost/v1" "http://[::1]:8080/v1"
                   "http://llama-chat:8080/v1" "https://LLAMA-CHAT/v1"))
      (is (equal url (llm:check-offline-url url)) "~A is allowed" url))
    (is (equal '(:not-allowed "api.example.invalid")
               (%offline-refusal (lambda () (llm:check-offline-url "https://api.example.invalid/v1")))))
    (is (equal '(:not-allowed "llama-chat.evil.invalid")
               (%offline-refusal (lambda () (llm:check-offline-url "http://llama-chat.evil.invalid/v1"))))
        "an entry matches the whole host, not a prefix")
    (is (equal '(:not-allowed "localhost.")
               (%offline-refusal (lambda () (llm:check-offline-url "http://localhost.:8080/v1"))))
        "a name that resolves to this machine is not loopback by its spelling")
    (is (equal '(:unparseable nil)
               (%offline-refusal (lambda () (llm:check-offline-url "not a url"))))))
  ;; Control: while PRAXEON_OFFLINE is off nothing is checked.
  (with-model-env ()
    (is (equal "https://api.example.invalid/v1" (llm:check-offline-url "https://api.example.invalid/v1")))
    (is (equal "not a url" (llm:check-offline-url "not a url")))))

(test check-offline-url-refuses-a-listed-host-that-a-proxy-would-carry
  "A listed host that is not loopback is refused while a proxy is configured and would be used for
it, because the request would reach the proxy. Plain http to a private address is not proxied by
aion/http-client, and loopback never is, so neither is refused. Control: with no proxy the listed
host is allowed."
  (with-model-env (("PRAXEON_OFFLINE" "1") ("PRAXEON_OFFLINE_HOSTS" "llama-chat,10.0.0.5"))
    (let ((dexador.util:*default-proxy* "http://127.0.0.1:9"))
      (is (equal '(:proxy "llama-chat")
                 (%offline-refusal (lambda () (llm:check-offline-url "https://llama-chat/v1")))))
      (is (equal '(:proxy "llama-chat")
                 (%offline-refusal (lambda () (llm:check-offline-url "http://llama-chat/v1")))))
      (is (equal "http://10.0.0.5:8080/v1" (llm:check-offline-url "http://10.0.0.5:8080/v1")))
      (is (equal "https://127.0.0.1/v1" (llm:check-offline-url "https://127.0.0.1/v1"))))
    (let ((dexador.util:*default-proxy* nil))
      (is (equal "https://llama-chat/v1" (llm:check-offline-url "https://llama-chat/v1"))
          "control: with no proxy the listed host is allowed"))))

(test offline-every-provider-class-is-checked-when-it-is-made
  "Each provider class, made with MAKE-INSTANCE or its MAKE- function: a hosted URL is refused while
PRAXEON_OFFLINE is on; a loopback URL and a listed name are made. Control: with PRAXEON_OFFLINE
off the hosted URL is made too."
  (with-model-env (("PRAXEON_OFFLINE" "1") ("PRAXEON_OFFLINE_HOSTS" "llama-chat"))
    (let ((dexador.util:*default-proxy* nil))
      (loop for (name . make) in (%offline-providers "https://api.example.invalid/v1")
            do (is (equal '(:not-allowed "api.example.invalid") (%offline-refusal make))
                   "~A at a hosted URL is refused" name))
      (dolist (url '("http://127.0.0.1:8080/v1" "http://llama-chat:8080/v1"))
        (loop for (name . make) in (%offline-providers url)
              do (is (equal '(:returned) (%offline-refusal make)) "~A at ~A is made" name url)))))
  (with-model-env ()
    (loop for (name . make) in (%offline-providers "https://api.example.invalid/v1")
          do (is (equal '(:returned) (%offline-refusal make))
                 "control: ~A at a hosted URL is made while offline is off" name))))

(test offline-a-provider-from-the-environment-is-checked-and-the-llama-cpp-default-passes
  (with-model-env (("PRAXEON_OFFLINE" "1") ("PRAXEON_LLM_IMPL" "llama-cpp")
                   ("PRAXEON_LLAMA_CPP_MODEL" "m"))
    (is (equal '(:returned) (%offline-refusal #'llm:make-provider-from-env))
        "llama-cpp's default address is loopback"))
  (with-model-env (("PRAXEON_OFFLINE" "1") ("PRAXEON_LLM_IMPL" "openai") ("PRAXEON_LLM_MODEL" "m")
                   ("PRAXEON_LLM_BASE_URL" "https://api.example.invalid/v1"))
    (is (equal '(:not-allowed "api.example.invalid") (%offline-refusal #'llm:make-provider-from-env))
        "a mistyped or hosted base URL fails when the provider is made")))

(test offline-a-provider-made-before-offline-was-turned-on-is-refused-at-its-request
  "A provider made while PRAXEON_OFFLINE was off, at a hosted URL, is refused when it sends after
PRAXEON_OFFLINE is turned on: for a whole completion, a streamed one, an Anthropic completion and
an embedding. The
refusal is signalled as itself, not as PROVIDER-REQUEST-FAILED, so a fallback chain does not pass
the request on. Control: the same provider with PRAXEON_OFFLINE still off is not refused by this
check; it fails to connect, as a provider failure."
  (let (chat claude embedder)
    (with-model-env ()
      (setf chat (make-instance 'llm:openai-compatible :model "m"
                                                       :base-url "http://api.example.invalid/v1")
            claude (make-instance 'llm:anthropic :api-key "k" :model "m"
                                                 :endpoint "http://api.example.invalid/v1/messages")
            embedder (make-instance 'llm:openai-compatible-embeddings
                                    :model "m" :base-url "http://api.example.invalid/v1")))
    (with-model-env (("PRAXEON_OFFLINE" "1"))
      (let ((calls (list (cons "chat" (lambda () (llm:complete chat (list (llm:msg "user" "hi")))))
                         (cons "anthropic" (lambda () (llm:complete claude (list (llm:msg "user" "hi")))))
                         (cons "streamed chat"
                               (lambda () (let ((llm:*on-text* (lambda (piece) (declare (ignore piece)))))
                                            (llm:complete chat (list (llm:msg "user" "hi"))))))
                         (cons "embeddings" (lambda () (llm:embed embedder "text"))))))
        (loop for (name . call) in calls
              do (is (equal '(:not-allowed "api.example.invalid") (%offline-refusal call))
                     "~A: refused at its request" name))))
    (with-model-env ()
      (let ((outcome (%offline-refusal (lambda () (llm:complete chat (list (llm:msg "user" "hi")))))))
        (is (and (eq :other (first outcome))
                 (typep (second outcome) 'cnd:provider-request-failed))
            "control: with offline off the request is sent and fails as a provider failure: ~S"
            outcome)))))

(test offline-requests-to-an-allowed-host-follow-no-redirect
  "While PRAXEON_OFFLINE is on, a request to an allowed host that is not loopback is made with
:FOLLOW-REDIRECTS 0, as a loopback request always is. Control: with PRAXEON_OFFLINE off the same
URL keeps the client's own redirect handling."
  (with-model-env (("PRAXEON_OFFLINE" "1") ("PRAXEON_OFFLINE_HOSTS" "llama-chat"))
    (let ((dexador.util:*default-proxy* nil))
      (is (equal '(:stay-local nil :follow-redirects 0)
                 (llm:local-request-arguments "http://llama-chat:8080/v1/x" nil)))))
  (with-model-env ()
    (is (equal '(:stay-local nil) (llm:local-request-arguments "http://llama-chat:8080/v1/x" nil)))))

(test offline-a-loopback-provider-redirected-to-a-host-that-is-not-allowed-sends-nothing-there
  "The ruling's combined case (#1341, #1459): PRAXEON_OFFLINE on, a provider at a loopback endpoint,
and its server answers 307 to a host that is not allowed. The target is a second local server
reached as localhost. (with the trailing dot), which resolves to this machine but is not loopback
by its spelling. It receives nothing, for an embedding and a completion. Control: a request made
without the provider's arguments follows the same 307 to that server, so a followed redirect would
have been seen. The control is skipped where localhost. does not resolve."
  (aion/test-http:with-server (target (%stay-local-server :body +stay-local-embedding-reply+))
    (let ((location-for (lambda (path)
                          (format nil "http://localhost.:~D~A"
                                  (aion/test-http:server-port target) path))))
      (aion/test-http:with-server (s (%redirecting-server location-for))
        (with-model-env (("PRAXEON_OFFLINE" "1"))
          (loop for (name . call) in (subseq (%stay-local-calls (aion/test-http:server-url s "/v1")) 0 3)
                do (let* ((before (length (aion/test-http:server-requests s)))
                          (outcome (%outcome call)))
                     (is (eq :signalled (first outcome)) "~A: the call fails: ~S" name outcome)
                     ;; The provider reached its own server and received the 307, so the failure
                     ;; is the 307 and not an error before any request (#1500's review).
                     (is (= 1 (- (length (aion/test-http:server-requests s)) before))
                         "~A: the provider's server received ~D requests" name
                         (- (length (aion/test-http:server-requests s)) before))))
          (is (= 0 (length (aion/test-http:server-requests target)))
              "the target received ~D requests" (length (aion/test-http:server-requests target))))
        (if (null (ignore-errors (usocket:get-hosts-by-name "localhost.")))
            (skip "localhost. does not resolve here, so the control cannot reach the target")
            (let ((response (aion/http-client:send-request
                             (aion/http-client:make-request
                              :method :get :url (aion/test-http:server-url s "/v1/embeddings"))
                             '())))
              (is (= 200 (aion/http-client:response-status response))
                  "control: a plain request follows the 307 to the target")
              (is (= 1 (length (aion/test-http:server-requests target))))))))))

;;; The check a pull request's review asked for (#1500): a provider at a listed host that is not
;;; loopback, sending to a real server, and that server answering with a redirect.
(test offline-a-provider-at-a-listed-host-follows-no-redirect
  "While PRAXEON_OFFLINE is on, a provider at a listed host that is not loopback by its spelling
receives a redirect and does not follow it. The host is localhost. (with the trailing dot), listed
in PRAXEON_OFFLINE_HOSTS, so the requests reach a local server through a name the check treats as
a remote one. The server answers each /v1/ request with a 307 to another path on itself, which
answers 200. The redirect stays on the same origin because aion/http-client never follows a
request that has a body to another origin (#1139), whatever PRAXEON_OFFLINE says, so a same-origin
redirect is the one offline mode changes.

Offline, each of an embedding, a completion and a streamed completion reaches the server once and
fails on the 307. Control: with PRAXEON_OFFLINE off, the embedding and the completion each reach
the server twice, the second time at the redirected path. A streamed completion follows no
redirect in either mode, so it is not in the control. Skipped where localhost. does not resolve."
  (if (null (ignore-errors (usocket:get-hosts-by-name "localhost.")))
      (skip "localhost. does not resolve here, so a provider cannot reach a local server by that name")
      (let ((port nil))
        (aion/test-http:with-server (s (%redirecting-server
                                        (lambda (path) (format nil "http://localhost.:~D/moved~A" port path))))
          (setf port (aion/test-http:server-port s))
          (let ((base (format nil "http://localhost.:~D/v1" port))
                (received (lambda () (length (aion/test-http:server-requests s)))))
            (with-model-env (("PRAXEON_OFFLINE" "1") ("PRAXEON_OFFLINE_HOSTS" "localhost."))
              (loop for (name . call) in (subseq (%stay-local-calls base) 0 3)
                    do (let* ((before (funcall received))
                              (outcome (%outcome call)))
                         (is (eq :signalled (first outcome)) "~A: the call fails on the 307: ~S" name outcome)
                         (is (not (typep (second outcome) 'cnd:offline-host-refused))
                             "~A: localhost. is listed, so the host is not refused: ~S" name outcome)
                         (is (= 1 (- (funcall received) before))
                             "offline, ~A: the server received ~D requests" name (- (funcall received) before)))))
            (with-model-env ()
              (loop for (name . call) in (subseq (%stay-local-calls base) 0 2)
                    do (let ((before (funcall received)))
                         (%outcome call)
                         (is (= 2 (- (funcall received) before))
                             "control, ~A: with offline off the server received ~D requests, the 307 and the path it named"
                             name (- (funcall received) before))))))))))

(test offline-a-provider-that-sends-over-http-with-no-url-is-refused-when-made
  "A provider that sends over HTTP and is made with no URL is refused while PRAXEON_OFFLINE is on,
as :UNPARSEABLE, instead of being taken for a provider with no endpoint (#1500's review). The
condition's report says what is wrong. A provider that does not send over HTTP answers NIL as
LLM:PROVIDER-URL's second value and is not checked. Control: with PRAXEON_OFFLINE off the same
providers are made."
  (let ((makers (list (cons "openai-compatible"
                            (lambda () (make-instance 'llm:openai-compatible :model "m" :base-url nil)))
                      (cons "openai-images"
                            (lambda () (make-instance 'praxeon/image::openai-images :api-key "k"
                                                                                   :base-url nil)))
                      (cons "google-images"
                            (lambda () (make-instance 'praxeon/image::google-images :api-key "k"
                                                                                   :base-url nil))))))
    (with-model-env (("PRAXEON_OFFLINE" "1"))
      (loop for (name . make) in makers
            do (is (equal '(:unparseable nil) (%offline-refusal make)) "~A with no URL" name))
      (let ((report (handler-case (progn (llm:check-offline-url nil) "")
                      (cnd:offline-host-refused (c) (princ-to-string c)))))
        (is (search "PRAXEON_OFFLINE_HOSTS" report) "the :UNPARSEABLE report says what is wrong: ~S"
            report)))
    (is (equal '(nil nil) (multiple-value-list (llm:provider-url (make-instance 'standard-object))))
        "an object that does not send over HTTP answers NIL and NIL")
    (with-model-env ()
      (loop for (name . make) in makers
            do (is (eq :returned (first (%offline-refusal make))) "control: ~A is made offline-off"
                   name)))))

(test offline-a-fallback-chain-does-not-pass-on-a-refused-provider
  "An app falls back to its next provider on PROVIDER-REQUEST-FAILED. The first provider was made
before PRAXEON_OFFLINE was turned on, at a host that is not allowed; the next is a local server
that records what it receives. The refusal reaches the app and the next provider receives
nothing, because the refusal is not a provider failure. Control: with PRAXEON_OFFLINE off the
first provider fails to connect, an ordinary failure, and the chain falls through to the next."
  (let ((messages (list (llm:msg "user" "private")))
        (first-provider (with-model-env ()
                          (make-instance 'llm:openai-compatible
                                         :model "m" :base-url "http://api.example.invalid/v1"))))
    (aion/test-http:with-server (next (%stay-local-server))
      (let ((local (make-instance 'llm:openai-compatible
                                  :model "m" :base-url (aion/test-http:server-url next "/v1"))))
        (with-model-env (("PRAXEON_OFFLINE" "1"))
          (is (equal '(:not-allowed "api.example.invalid")
                     (%offline-refusal (lambda () (%complete-with-fallback (list first-provider local)
                                                                           messages)))))
          (is (= 0 (length (aion/test-http:server-requests next)))
              "the next provider received ~D requests" (length (aion/test-http:server-requests next))))
        (with-model-env ()
          (is (equal "local answer"
                     (llm:completion-text (%complete-with-fallback (list first-provider local) messages)))
              "control: with offline off the chain falls through")
          (is (= 1 (length (aion/test-http:server-requests next)))))))))

;;; --- the callers that are not providers (#1459) ----------------------------------------------
;;;
;;; Web search, both web-page readers, the OTLP trace exporter and the MCP client send requests
;;; too. The exporter and the MCP client are tested in their own suites, trace-tests.lisp and
;;; mcp-tests.lisp, because praxeon/tests does not load them.

(defun %call-with-tavily-key (thunk)
  "Call THUNK with TAVILY_API_KEY set to a test value, restoring it after."
  (let ((saved (uiop:getenv "TAVILY_API_KEY"))
        (set (%emb-env-fn "SETENV"))
        (unset (%emb-env-fn "UNSETENV")))
    (unwind-protect (progn (funcall set "TAVILY_API_KEY" "tvly-test-1459" 1) (funcall thunk))
      (if saved (funcall set "TAVILY_API_KEY" saved 1) (funcall unset "TAVILY_API_KEY")))))

(defparameter +offline-tavily-search-reply+
  "{\"answer\":\"The local answer.\",\"results\":[{\"title\":\"T\",\"url\":\"https://docs.example/a\",\"content\":\"c\"}]}")

(test offline-web-search-is-refused-before-it-sends-unless-its-endpoint-is-allowed
  "While PRAXEON_OFFLINE is on, TAVILY-SEARCH refuses an endpoint whose host is not allowed before
anything is sent, and sends to one that is (a stub on 127.0.0.1). Control: with PRAXEON_OFFLINE off
the same hosted endpoint is not refused by this check; it fails to connect instead."
  (with-model-env (("PRAXEON_OFFLINE" "1"))
    (let ((praxeon/web-search:*endpoint* "http://api.example.invalid/search"))
      (is (equal '(:not-allowed "api.example.invalid")
                 (%offline-refusal (lambda () (praxeon/web-search:tavily-search "q")))))))
  (aion/test-http:with-server (s (lambda (request stream)
                                   (declare (ignore request))
                                   (aion/test-http:write-response
                                    stream 200 '(("Content-Type" . "application/json"))
                                    +offline-tavily-search-reply+)))
    (with-model-env (("PRAXEON_OFFLINE" "1"))
      (%call-with-tavily-key
       (lambda ()
         (let ((praxeon/web-search:*endpoint* (aion/test-http:server-url s "/search")))
           (is (search "The local answer." (praxeon/web-search:tavily-search "q"))
               "an allowed endpoint is sent to")
           (is (= 1 (length (aion/test-http:server-requests s)))))))))
  (with-model-env ()
    (%call-with-tavily-key
     (lambda ()
       (let* ((praxeon/web-search:*endpoint* "http://api.example.invalid/search")
              (outcome (%offline-refusal (lambda () (praxeon/web-search:tavily-search "q")))))
         (is (eq :other (first outcome))
             "control: with offline off the request is attempted: ~S" outcome))))))

(defun %recording-resolver (calls)
  "A resolver that records each host it is asked about in the car of the cons CALLS and resolves
every host to 10.0.0.5, an address that is not public, so nothing is ever connected to."
  (lambda (host)
    (push host (car calls))
    (list (aion/http-client:parse-address "10.0.0.5"))))

(test offline-public-fetch-refuses-every-page-before-looking-up-its-host
  "While PRAXEON_OFFLINE is on, PUBLIC-FETCH refuses a public page with OFFLINE-HOST-REFUSED, through
READ-WEB-PAGE and through READ-PAGE, before its resolver is asked about the host, so not even a DNS
query is sent. Control: with PRAXEON_OFFLINE off the resolver is asked, and the page is refused by
the reader's own rule for addresses that are not public."
  (let* ((calls (list '()))
         (reader (wp:make-public-fetch :resolve (%recording-resolver calls))))
    (with-model-env (("PRAXEON_OFFLINE" "1"))
      (is (equal '(:not-allowed "docs.example")
                 (%offline-refusal (lambda () (wp:read-web-page reader "https://docs.example/terms")))))
      (is (equal '(:not-allowed "docs.example")
                 (%offline-refusal (lambda () (wp:read-page reader "https://docs.example/terms")))))
      (is (null (car calls)) "the resolver was asked about ~S" (car calls)))
    (with-model-env ()
      (is (eq :not-public (%unreadable-reason
                           (lambda () (wp:read-web-page reader "https://docs.example/terms"))))
          "control: refused as an address that is not public")
      (is (equal '("docs.example") (car calls)) "control: the resolver was asked"))))

(test offline-tavily-extract-is-checked-when-made-and-when-it-reads
  "While PRAXEON_OFFLINE is on, a TAVILY-EXTRACT reader refuses an endpoint whose host is not
allowed when it is made. One made before offline mode was turned on is refused when it reads. An
endpoint on 127.0.0.1 is allowed and is sent the request. Control: with PRAXEON_OFFLINE off the
reader is made at the hosted endpoint."
  (let ((hosted "http://api.example.invalid/extract")
        (resolve (%page-resolver :docs.example "93.184.216.34")))
    (with-model-env (("PRAXEON_OFFLINE" "1"))
      (is (equal '(:not-allowed "api.example.invalid")
                 (%offline-refusal (lambda () (wp:make-tavily-extract :api-key "k" :endpoint hosted))))))
    (let ((reader (with-model-env ()
                    (wp:make-tavily-extract :api-key "k" :endpoint hosted :resolve resolve))))
      (is (typep reader 'wp:tavily-extract) "control: made with offline off")
      (with-model-env (("PRAXEON_OFFLINE" "1"))
        (is (equal '(:not-allowed "api.example.invalid")
                   (%offline-refusal (lambda () (wp:read-web-page reader "https://docs.example/terms")))))))
    (aion/test-http:with-server
        (s (%tavily-reply 200 "{\"results\":[{\"url\":\"https://docs.example/terms\",\"raw_content\":\"# Terms\\n\\nYou may cancel.\",\"images\":[]}],\"failed_results\":[]}"))
      (with-model-env (("PRAXEON_OFFLINE" "1"))
        (is (search "You may cancel."
                    (wp:read-web-page (wp:make-tavily-extract :api-key "k" :resolve resolve
                                                              :endpoint (aion/test-http:server-url s "/extract"))
                                      "https://docs.example/terms")))
        (is (= 1 (length (aion/test-http:server-requests s))))))))

;;; --- every send site in praxeon/src is checked ----------------------------------------------

(defparameter +offline-send-pattern+
  "\\((?:http|aion/http-client):(?:send-request|fetch-public|open-response-stream)\\b"
  "A call to one of aion/http-client's three functions that send a request.")

(defparameter +offline-check-pattern+
  "check-offline-url|local-request-arguments|;+ *OFFLINE:"
  "What marks a send site as checked: either call, or a comment beginning OFFLINE: that says why
the site needs no check of its own.")

(defun %top-level-forms (text)
  "TEXT split into top-level forms: each starts at a line whose first character is an open
parenthesis, and runs to the next such line. Comments above a form belong to the form before."
  (let ((starts (loop for i from 0 below (length text)
                      when (and (char= #\( (char text i)) (or (zerop i) (char= #\Newline (char text (1- i)))))
                        collect i)))
    (loop for (start end) on starts
          collect (subseq text start (or end (length text))))))

(defun %unchecked-send-sites (files)
  "FILES is a list of (name . text). Returns two values: the names of the top-level forms that send
a request and carry no offline check, as \"file: first line\", and the number of forms that send."
  (let ((unchecked '()) (sending 0))
    (loop for (name . text) in files
          do (dolist (form (%top-level-forms text))
               (when (cl-ppcre:scan +offline-send-pattern+ form)
                 (incf sending)
                 (unless (cl-ppcre:scan +offline-check-pattern+ form)
                   (push (format nil "~A: ~A" name (subseq form 0 (or (position #\Newline form) (length form))))
                         unchecked)))))
    (values (nreverse unchecked) sending)))

(test offline-every-form-in-praxeon-src-that-sends-a-request-is-checked
  "Every top-level form in praxeon/src that calls SEND-REQUEST, FETCH-PUBLIC or OPEN-RESPONSE-STREAM
also calls CHECK-OFFLINE-URL or LOCAL-REQUEST-ARGUMENTS, or carries a comment beginning OFFLINE:
saying why it needs no check of its own (#1459). A new caller that sends without the check fails
here. The count of forms that send is a floor, 11 when this was written, so that a sweep which
found no files cannot pass. Control: a form that sends with no check is named, and the same form
with the check is not."
  (let* ((root (asdf:system-relative-pathname :praxeon "src/"))
         (files (mapcar (lambda (p) (cons (enough-namestring p root) (uiop:read-file-string p)))
                        (directory (merge-pathnames "**/*.lisp" root)))))
    (multiple-value-bind (unchecked sending) (%unchecked-send-sites files)
      (is (null unchecked) "forms that send with no offline check: ~{~%  ~A~}" unchecked)
      (is (<= 11 sending) "only ~D forms that send were found" sending)))
  (let ((bare "(defun f (u)
  (http:send-request (http:make-request :url u) '()))
")
        (checked "(defun f (u)
  (llm:check-offline-url u)
  (http:send-request (http:make-request :url u) '()))
"))
    (is (equal '("x.lisp: (defun f (u)") (%unchecked-send-sites (list (cons "x.lisp" bare))))
        "control: a send with no check is named")
    (is (null (%unchecked-send-sites (list (cons "x.lisp" checked))))
        "control: the same send with the check is not")))

(test a-provider-whose-url-has-no-certain-host-is-refused-when-made
  "The re-review of #1600: with offline mode off, http://::1:11434/v1 was sent without the rules for
this machine, because the parse error was ignored. It is refused when the provider is made, and by
LOCAL-REQUEST-ARGUMENTS for a URL that reaches it another way."
  (with-model-env ()
    (loop for (name . make) in (%offline-providers "http://::1:11434/v1")
          do (signals error (funcall make) "~A" name))
    (loop for (name . make) in (%offline-providers "http://[::1]:11434/v1")
          do (is-true (funcall make) "~A at an address in brackets is made" name))
    (is (equal '(:stay-local t :follow-redirects 0)
               (llm:local-request-arguments "http://[::1]:11434/v1" nil)))
    (signals error (llm:local-request-arguments "http://::1:11434/v1" nil))))
