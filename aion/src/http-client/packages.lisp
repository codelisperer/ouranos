;;;; packages.lisp --- aion/http-client.

(cl:defpackage #:aion/http-client
  (:use #:cl)
  (:documentation
   "An interceptor-shaped HTTP client for one outbound call (pre-publication issue 202).

    ENTER stages build the request (auth, content type), a single dexador round-trip is the
    one effect at the edge, LEAVE stages process the response in reverse so the outermost
    stage wraps everything. The same shape as `aion/interceptor`, in CL rather than Coalton
    because the stages here are effectful by nature.

    It lives in aion for the reason `aion/interceptor` does (pre-publication issue 177): the shape is
    request-response, not web. It had already been reimplemented twice before it moved --
    once inside hermes as an internal, once as three raw `dex:post` calls in praxeon with
    hand-rolled error decoding -- which is the same evidence that settled where the
    interceptor pipeline belonged.

    WHAT CHANGED IN THE MOVE, and why it could not be verbatim: the original signalled
    hermes' DELIVERY-FAILURE, a *messaging* condition, from a general HTTP client. That
    vocabulary in its failure path is precisely what made it unreusable, so it signals
    HTTP-ERROR here and a messaging caller translates at its own boundary.

    REDIRECTS are dexador's, capped by the request's FOLLOW-REDIRECTS (NIL follows none). A
    URL a user supplied goes through FETCH-PUBLIC instead, which follows redirects itself and
    checks every hop's address (#295).

    NOT YET: retry. Re-running the effect is the hard part of an interceptor client, and it is
    a correctness question rather than a convenience -- a retried POST that creates a second
    charge is the failure mode -- so it is designed alongside idempotency keys rather than
    bolted on.")
  (:export #:request #:make-request #:request-p
           #:request-method #:request-url #:request-headers #:request-content
           #:request-connect-timeout #:request-read-timeout
           #:request-follow-redirects #:request-max-body-bytes
           #:request-connect-address #:request-ca-path
           ;; a request that must not leave this machine (#1212)
           #:request-stay-local #:loopback-host-p
           #:stay-local-refused #:stay-local-refused-url #:stay-local-refused-from
           #:stay-local-refused-address
           #:request-malformed
           #:response #:make-response #:response-p
           #:response-status #:response-headers #:response-body #:response-bytes
           #:responsep
           #:interceptor #:make-interceptor #:interceptor-name
           #:interceptor-enter #:interceptor-leave
           #:add-header #:ensure-2xx
           #:send-request #:header-value
           #:http-error #:http-error-status #:http-error-body #:http-error-label
           #:http-error-detail #:http-error-retry-after #:http-error-phase
           #:+transient-statuses+ #:+unknown-statuses+ #:status-transience
           ;; fetching a URL a user supplied (#295)
           #:fetch-public #:*fetch-public-max-body-bytes*
           #:address-category #:parse-address #:address-string #:resolve-host
           ;; The one rule for whether a host may be sent requests in the clear, and the
           ;; host-from-a-URL reading it takes, shared by hermes core and hermes/blob (#1082).
           #:local-host-p #:url-host #:proxy-arguments #:proxied-p #:credential-url-refusal
           #:response-too-large #:response-too-large-limit
           #:pinned-connect-unsupported
           ;; a pinned connection's certificate, refused by the OS (#536)
           #:certificate-rejected #:certificate-rejected-host #:certificate-rejected-verdict
           #:certificate-rejected-code #:certificate-expired #:certificate-untrusted-root
           #:certificate-name-mismatch #:certificate-revoked #:certificate-revocation-unknown
           #:certificate-distrusted #:certificate-chain-incomplete #:certificate-wrong-usage
           #:malformed-response
           #:fetch-refused #:fetch-refused-url #:fetch-refused-host #:fetch-refused-address
           #:fetch-refused-reason
           #:too-many-redirects #:too-many-redirects-url #:too-many-redirects-limit
           #:fetch-deadline-exceeded #:fetch-deadline-exceeded-url
           #:fetch-deadline-exceeded-deadline
           #:request-deadline-exceeded
           ;; a response read as it arrives, and cancelling it (#984)
           #:open-response-stream #:read-event #:*max-event-octets*
           #:request-cancel #:make-request-cancel #:request-cancel-p
           #:cancel-request #:request-cancelled-p #:request-cancelled))
