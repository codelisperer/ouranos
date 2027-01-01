;;;; endpoint-tests.lisp --- where each provider sends its requests (#1034).
;;;;
;;;; PROVIDER-ENDPOINT is how an app checks that a request stays on this machine, so these tests
;;;; check three things: that URLs are read the way a request uses them, that every provider
;;;; class answers (with its defaults), and that the URL each provider builds for its requests
;;;; has the scheme, host and port the function reports. No request is sent.

(cl:in-package #:praxeon/tests)

(def-suite endpoint :description "Where each provider sends its requests (#1034)." :in praxeon)
(in-suite endpoint)

(defun %endpoint-list (e)
  (and e (list (llm:endpoint-scheme e) (llm:endpoint-host e) (llm:endpoint-port e))))

(test parse-endpoint-reads-the-scheme-host-and-port-a-request-uses
  (flet ((reads (url want)
           (is (equal want (%endpoint-list (llm:parse-endpoint url))) "~A" url)))
    (reads "http://localhost:11434/v1" '("http" "localhost" 11434))
    (reads "https://API.Example.COM/v1" '("https" "api.example.com" 443))
    (reads "http://api.example.com" '("http" "api.example.com" 80))
    (reads "HTTP://127.0.0.1:8080" '("http" "127.0.0.1" 8080))
    (reads "http://[::1]:8080/v1" '("http" "::1" 8080))
    (reads "https://[::1]/v1" '("https" "::1" 443))
    (reads "https://user:p%40ss@host.example:8443/x?y=1#z" '("https" "host.example" 8443))
    (reads "http://host.example:/v1" '("http" "host.example" 80))
    (reads "http://host.example/v1?next=http://other:9/" '("http" "host.example" 80))
    (reads "http://host.example/a@b\\c d" '("http" "host.example" 80)))
  (dolist (bad (list "ftp://host.example/" "localhost:11434" "http:///v1" "http://:80/v1"
                     "http://host.example:0/" "http://host.example:65536/"
                     "http://host.example:12a/" "http://[::1/v1" "http://[::1]x/v1" nil
                     ;; Authorities that HTTP clients read in different ways, each with a loopback
                     ;; address in it (#1042's review).
                     "http://evil.com\\@127.0.0.1/" "http://a@b@127.0.0.1/" "http://]127.0.0.1[/"
                     "http://evil.com 127.0.0.1/" (format nil "http://127.0.0.1~C/" #\Tab)
                     (format nil "http://evil.com~C@127.0.0.1/" (code-char 127))))
    (signals error (llm:parse-endpoint bad) "~S" bad)))

(test endpoint-loopback-p-answers-for-localhost-127-0-0-0-8-and-1
  (flet ((loopback (host) (llm:endpoint-loopback-p (llm:parse-endpoint
                                                     (if (find #\: host)
                                                         (format nil "http://[~A]/" host)
                                                         (format nil "http://~A/" host))))))
    (dolist (host '("localhost" "LOCALHOST" "127.0.0.1" "127.255.0.9" "::1" "0:0:0:0:0:0:0:1"
                    "::ffff:127.0.0.1"))
      (is-true (loopback host) "~A is a loopback address" host))
    (dolist (host '("api.example.com" "10.0.0.1" "128.0.0.1" "126.255.255.255" "::2"
                    "::ffff:10.0.0.1" "localhost.example.com" "127.0.0.1.nip.io" "0.0.0.0"))
      (is (null (loopback host)) "~A is not a loopback address" host)))
  (is (null (llm:endpoint-loopback-p nil)) "an unknown endpoint is not on this machine"))

(test endpoint-loopback-p-is-false-for-6to4-and-nat64-addresses-that-carry-127-0-0-1
  "Traffic to a 6to4 or NAT64 address goes through a relay or a gateway, so it leaves the machine
whatever IPv4 address it carries (#1211). An IPv4-mapped address does not, and stays true: that
is the control, in the same form and with the same inner address."
  (flet ((loopback (host)
           (llm:endpoint-loopback-p (llm:parse-endpoint (format nil "http://[~A]:11434/" host)))))
    (dolist (host '("64:ff9b::7f00:1"         ; NAT64, the well-known prefix 64:ff9b::/96
                    "64:ff9b::127.0.0.1"
                    "64:ff9b:1::7f00:1"       ; NAT64, the local-use prefix 64:ff9b:1::/48
                    "2002:7f00:1::"           ; 6to4, 2002::/16
                    "2002:7f00:0001:0:0:0:0:1"))
      (is (null (loopback host)) "~A leaves the machine" host))
    (is-true (loopback "::ffff:127.0.0.1"))
    (is-true (loopback "::ffff:7f00:1"))))

(test endpoint-loopback-p-is-false-for-a-dotted-quad-with-a-leading-zero
  "A resolver may read 0127.0.0.1 as octal, so the spelling does not say which host it is."
  (is (null (llm:endpoint-loopback-p (llm:parse-endpoint "http://0127.0.0.1:11434/"))))
  (is-true (llm:endpoint-loopback-p (llm:parse-endpoint "http://127.0.0.1:11434/"))))

(defun %every-provider ()
  "One of each provider class, as (name provider endpoint request-url): the endpoint it should
report and the URL it builds for a request."
  (let ((anthropic (make-instance 'llm:anthropic :api-key "k"))
        (anthropic-local (make-instance 'llm:anthropic :api-key "k"
                                                       :endpoint "http://127.0.0.1:8001/v1/messages"))
        (oai (make-instance 'llm:openai-compatible :impl "ollama" :model "m" :api-key "k"
                                                   :base-url "http://[::1]:11434/v1"))
        (embed (make-instance 'llm:openai-compatible-embeddings :model "m"
                              :base-url "https://embed.example.com:8443/v1"))
        (voyage (make-instance 'llm:voyage-embeddings :api-key "k"))
        (rerank (make-instance 'llm:voyage-reranker :api-key "k"))
        (image (praxeon/image:make-openai-images :api-key "k" :base-url "http://localhost:9000/v1"))
        (google (praxeon/image:make-google-images :api-key "k")))
    (list (list "anthropic, default" anthropic '("https" "api.anthropic.com" 443)
                (llm::anthropic-endpoint anthropic))
          (list "anthropic, local" anthropic-local '("http" "127.0.0.1" 8001)
                (llm::anthropic-endpoint anthropic-local))
          (list "openai-compatible" oai '("http" "::1" 11434) (llm::%oai-chat-url oai))
          (list "openai-compatible embeddings" embed '("https" "embed.example.com" 8443)
                (llm::%embeddings-url embed))
          (list "voyage embeddings, default" voyage '("https" "api.voyageai.com" 443)
                (llm::%embeddings-url voyage))
          (list "voyage reranker, default" rerank '("https" "api.voyageai.com" 443)
                (llm::%rerank-url rerank))
          (list "openai images" image '("http" "localhost" 9000)
                (praxeon/image::%openai-images-url image "/images/generations"))
          (list "google images, default" google '("https" "generativelanguage.googleapis.com" 443)
                (praxeon/image::%google-images-url google)))))

(test every-provider-reports-its-endpoint-with-defaults-applied
  (loop for (name provider want) in (%every-provider)
        do (is (equal want (%endpoint-list (llm:provider-endpoint provider)))
               "~A reports ~S" name (%endpoint-list (llm:provider-endpoint provider)))))

(defun %quri-endpoint-list (url)
  "URL's scheme, host and port as quri reads it, in the form %ENDPOINT-LIST returns. quri is what
aion/http-client parses a request's URL with, so this is where the request goes."
  (let ((q (quri:uri url)))
    (list (string-downcase (quri:uri-scheme q))
          (string-downcase (string-trim "[]" (quri:uri-host q)))
          (or (quri:uri-port q) (if (string-equal (quri:uri-scheme q) "https") 443 80)))))

(test the-url-a-provider-builds-goes-to-the-endpoint-it-reports
  "An app's check and the request must not disagree, so the endpoint is compared with the URL
the provider actually builds for a request, read both by PARSE-ENDPOINT and by quri, the parser
the request is sent with."
  (loop for (name provider nil url) in (%every-provider)
        do (is (equalp (llm:parse-endpoint url) (llm:provider-endpoint provider))
               "~A builds ~A, but reports ~S" name url
               (%endpoint-list (llm:provider-endpoint provider)))
           (is (equal (%quri-endpoint-list url) (%endpoint-list (llm:provider-endpoint provider)))
               "~A builds ~A, which quri reads as ~S, but reports ~S" name url
               (%quri-endpoint-list url) (%endpoint-list (llm:provider-endpoint provider)))))

(test a-provider-whose-destination-is-unknown-reports-nil
  "A provider class with no method, such as one that runs in this process, answers NIL, and NIL
is not a loopback endpoint, so a check that requires one refuses it."
  (let ((p (make-instance 'scripted :script '())))
    (is (null (llm:provider-endpoint p)))
    (is (null (llm:endpoint-loopback-p (llm:provider-endpoint p))))))

(test parse-endpoint-refuses-a-url-whose-host-the-http-client-reads-differently
  "The review of #1600. Splitting an authority by hand and QURI, which a request's URL is parsed
with, disagree about these. An address in brackets, a user name and capitals are read alike, and
are accepted. A sweep over generated authorities checks the property itself: what is accepted has
the host the request goes to, read from the URL as FETCH-PUBLIC writes it out again before it
connects. PARSE-ENDPOINT compares with URL-HOST, so comparing with that here would prove nothing."
  (dolist (bad '("http://::1:/" "http://::1:" "http://::1/" "http://0::1:80/"
                 "https://localhost@::1:" "https://@0::1:" "https://[localhost@localhost"
                 "https://[evil.com@localhost/" "https://[@127.0.0.1" "https://bücher.example/v1"
                 "https://[[127.0.0.1]" "https://[::1[]"))
    (signals error (llm:parse-endpoint bad) "~A" bad))
  (loop for (url host) in '(("http://[::1]:9000/x" "::1") ("https://user@LocalHost:80/" "localhost")
                            ("https://allowed.example" "allowed.example"))
        do (is (equal host (llm:endpoint-host (llm:parse-endpoint url))) "~A" url))
  (let ((tokens #("localhost" "127.0.0.1" "::1" "evil.com" ":" "@" "[" "]" "%40" "/" "?" "#" "80" "."))
        (accepted 0) (differing '()))
    (labels ((sweep (depth authority)
               (let* ((url (concatenate 'string "http://" authority))
                      (endpoint (ignore-errors (llm:parse-endpoint url))))
                 (when endpoint
                   (incf accepted)
                   (unless (equal (%endpoint-list endpoint)
                                  (ignore-errors
                                   (%quri-endpoint-list (aion/http-client::%encoded-url url))))
                     (push url differing))))
               (when (plusp depth)
                 (loop for token across tokens
                       do (sweep (1- depth) (concatenate 'string authority token))))))
      (sweep 3 ""))
    (is (null differing) "~S" differing)
    (is (< 300 accepted) "the sweep reached accepted URLs: ~D" accepted)))

(test parse-endpoint-puts-none-of-the-url-in-its-error
  "The last check of #1600. A malformed URL can carry a secret anywhere, before or after a # or ?,
and a key may be given in the URL's place."
  (dolist (url '("http://me:sec-ret@::1:80/v1" "http://::1:80/v1?key=sec-ret"
                 "http://u:pa#sec-ret@host/v1" "http://sec-ret:pa#ss@host/v1"
                 "http://sec-ret:pa?ss@host/v1" "sk-ant-sec-ret" "sec-ret://host/v1"
                 "http://host.example:sec-ret/v1" "http://[sec-ret/v1" "http://a@sec-ret@host/v1"))
    (dolist (parse (list #'llm:parse-endpoint #'llm:check-provider-url
                         (lambda (url) (llm:local-request-arguments url nil))
                         (lambda (url) (make-instance 'llm:openai-compatible :model "m" :base-url url))))
      (let ((text (handler-case (progn (funcall parse url) nil) (error (e) (princ-to-string e)))))
        (is (stringp text) "~A is refused" url)
        (is (null (search "sec-ret" (or text ""))) "~A" text))))
  (is (search "the base URL of the openai-compatible provider"
              (handler-case (progn (make-instance 'llm:openai-compatible :model "m" :base-url "nowhere") "")
                (error (e) (princ-to-string e))))
      "the error says which provider's URL it is"))
