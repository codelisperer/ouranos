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
                do (let ((outcome (%outcome call)))
                     (is (eq :signalled (first outcome)) "~A: the call fails: ~S" name outcome)))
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
