;;;; packages.lisp --- Mnemosyne blob-store package definitions.
;;;;
;;;; Package-per-module, as everywhere else in the tree:
;;;;   hermes/blob-key -- the typed, IO-free core (Coalton): what a KEY may be, and
;;;;                         whether a blob is private or public.
;;;;   hermes/blob     -- the effectful shell (CL): the neutral store protocol, the
;;;;                         filesystem and S3-compatible backends, and the sweep.
;;;;
;;;; These live in the `hermes/blob' AUX system rather than in mnemosyne core, so that
;;;; the S3 backend's HTTP dependency is not on the load path of every image that merely
;;;; touches a database. Same doctrine as core's refusal to depend on cl+ssl.

;;; --- the typed core (Coalton) --------------------------------------------
(cl:defpackage #:hermes/blob-key
  (:use #:coalton #:coalton-prelude)
  (:local-nicknames (#:str #:coalton-library/string)
                    (#:char #:coalton-library/char)
                    (#:list #:coalton-library/list)
                    (#:iter #:coalton-library/iterator))
  (:documentation
   "The IO-free core of the blob store: the KEY vocabulary and the private/public
    distinction. A key names a byte-range in someone else's storage and is very often
    built from user input, so what a key may be is a type question and not a matter of
    each backend's care. No IO -- put/get/delete live in the CL shell.")
  (:export
   ;; why a key was rejected -- an ADT, so the caller can branch on the reason
   #:Key-Fault #:Key-Empty #:Key-Too-Long #:Key-Absolute #:Key-Trailing-Slash
   #:Key-Dot-Segment #:Key-Empty-Segment #:Key-Backslash #:Key-Bad-Char
   #:key-fault-message #:max-key-length
   #:validate-blob-key
   ;; CL-facing boundary (monomorphic wrappers)
   #:blob-key-ok? #:blob-key-fault-message
   ;; visibility: an ADT rather than a boolean, because the two differ in what URL
   ;; they can produce, not merely in a flag
   #:Blob-Visibility #:Blob-Private #:Blob-Public
   #:blob-visibility-name #:blob-visibility-public? #:parse-blob-visibility
   #:blob-visibility-or-private))

;;; --- the effectful shell (CL) --------------------------------------------
(cl:defpackage #:hermes/blob
  (:use #:cl)
  (:local-nicknames (#:k #:hermes/blob-key)
                    (#:clock #:aion/clock)
                    (#:log #:aion/log)
                    ;; ADDRESS-CATEGORY and RESOLVE-HOST, to decide whether an endpoint a
                    ;; plaintext store is aimed at is one only this machine or network can
                    ;; reach (#970).
                    ;; LOCAL-HOST-P and URL-HOST too since #1082: the rule for whether an
                    ;; endpoint may be sent requests in the clear, and the host-from-a-URL
                    ;; reading it takes, used to be written here and in hermes core both.
                    (#:http #:aion/http-client))
  ;; CALL-WITH-APPROVED-LOCAL-HOST is not exported from aion/http-client -- a plaintext request
  ;; may only skip a proxy on a verdict the framework reached, never on one a caller asserts
  ;; (#1091) -- so it is imported here by name, which puts this reach into aion's internals in
  ;; this file rather than in a double colon at the call site (the final review of #1134).
  (:import-from #:aion/http-client #:call-with-approved-local-host #:check-headers
                ;; The URL rule itself, shared with hermes core's providers (#1106). It returns a
                ;; reason rather than signalling, which is what lets this system use it without
                ;; depending on hermes core for a condition.
                #:credential-url-refusal)
  (:documentation
   "The neutral blob-store protocol and its backends. Bytes live in object storage; rows
    hold metadata and a storage key, never the bytes. STORE is a class, and PUT-BLOB /
    GET-BLOB / DELETE-BLOB / BLOB-EXISTS-P / BLOB-METADATA / BLOB-URL / LIST-BLOBS are
    generics over it, so a new provider is a new class and one REGISTER-STORE.")
  (:export
   ;; conditions -- the failure protocol
   #:blob-error #:blob-error-bucket #:blob-error-key
   #:blob-not-found #:blob-invalid-key #:blob-invalid-key-fault
   #:blob-invalid-metadata #:blob-invalid-metadata-name #:blob-invalid-metadata-fault
   #:blob-backend-error #:blob-backend-error-status #:blob-backend-error-detail
   #:blob-configuration-error #:blob-configuration-error-missing
   #:blob-unsupported #:blob-unsupported-operation
   #:blob-precondition-failed #:blob-source-changed
   #:blob-upload-refused #:blob-upload-refused-reason #:blob-upload-refused-size
   #:blob-upload-refused-limit
   ;; the store protocol
   #:store #:store-name
   #:put-blob #:get-blob #:delete-blob #:blob-exists-p #:blob-metadata #:blob-url
   #:list-blobs #:with-blob-stream #:open-blob
   ;; server-side copy (#804)
   #:copy-blob #:move-blob
   ;; a public copy of an image for a link-preview card (#830)
   #:public-image-url #:delete-public-images #:strip-image-metadata
   #:blob-image-refused #:blob-image-refused-reason #:blob-image-refused-size
   #:blob-image-refused-limit #:*public-image-cache-control*
   ;; direct uploads from a client (#770)
   #:upload-url #:read-blob-range
   #:upload-target #:make-upload-target #:upload-target-p #:upload-target-url
   #:upload-target-method #:upload-target-headers #:upload-target-expires-in
   #:upload-target-content-length
   #:put-bucket-cors #:check-bucket-cors
   #:start-multipart-upload #:multipart-part-url #:complete-multipart-upload
   #:abort-multipart-upload #:list-multipart-parts
   ;; blob metadata (what a row should hold)
   #:blob-meta #:make-blob-meta #:blob-meta-p
   #:blob-meta-key #:blob-meta-size #:blob-meta-content-type
   #:blob-meta-checksum #:blob-meta-last-modified #:blob-meta-etag
   ;; backend registry + environment selection
   #:register-store #:store-from-env #:*store*
   ;; orphan reconciliation
   #:sweep-orphans
   ;; the backends
   #:filesystem-store #:make-filesystem-store #:filesystem-store-root
   #:s3-store #:make-s3-store))
