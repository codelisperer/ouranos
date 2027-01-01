;;;; s3.lisp --- the S3-compatible blob backend.
;;;;
;;;; ONE backend covers every managed provider an app is likely to meet -- AWS S3,
;;;; DigitalOcean Spaces, Cloudflare R2, Backblaze B2, Wasabi, and MinIO locally -- because
;;;; they all speak the same REST dialect and the same SigV4 signature. What differs is the
;;;; endpoint, the region string and whether the bucket is a subdomain or a path prefix,
;;;; and those are configuration rather than code.
;;;;
;;;; Signing is implemented here in CL and not in the Coalton core. It is pure string work
;;;; and the temptation to type it is real, but mnemosyne's own precedent settles it: the
;;;; SQL builder (query.lisp), the DDL emitter (ddl.lisp) and the SQL parser (parse.lisp)
;;;; are all CL, because serializing to somebody else's wire format is shell work. What
;;;; belongs in the typed core is the VOCABULARY -- which is why the key rules and the
;;;; private/public distinction are in blob-key.lisp and this file has neither.

(cl:in-package #:hermes/blob)

(defclass s3-store (store)
  ((endpoint :initarg :endpoint :reader s3-endpoint
             :documentation "Host, no scheme -- e.g. \"s3.amazonaws.com\", \"nyc3.digitaloceanspaces.com\".")
   (region :initarg :region :initform "us-east-1" :reader s3-region)
   (access-key :initarg :access-key :reader s3-access-key)
   (secret-key :initarg :secret-key :reader s3-secret-key)
   (session-token :initarg :session-token :initform nil :reader s3-session-token)
   (secure :initarg :secure :initform t :reader s3-secure-p)
   (endpoint-approved-local
    :initform nil :reader s3-endpoint-approved-local
    :documentation
    "THE HOST of this store's endpoint, when the endpoint is plaintext and that host resolves to
a loopback, private or link-local address, and NIL otherwise. A plaintext request to it is then
sent with no proxy and follows no redirect (#1091); see PROXY-ARGUMENTS for why this is a
recorded verdict rather than a lookup on the send path, and for why it is a host rather than T.

NO INITARG, AND RECOMPUTED ON EVERY INITIALIZATION. It had an initarg, and S3-STORE is exported,
so a caller could hand this slot a host of their choosing:

  (make-instance 'hermes/blob:s3-store :endpoint \"public.example:80\" :secure nil
                 :path-style t :endpoint-approved-local \"public.example\" ...)

sent signed requests to a public host in plaintext with :PROXY NIL, which is the leak this slot
exists to prevent. Recomputing also means REINITIALIZE-INSTANCE cannot leave a verdict standing
that belonged to an endpoint the store no longer has (the review of #1134).")
   (path-style :initarg :path-style :initform nil :reader s3-path-style-p
               :documentation
               "Address the bucket as a PATH (endpoint/bucket/key) rather than as a
subdomain (bucket.endpoint/key). MinIO and most local test doubles need this; AWS prefers
virtual-host style.")
   (public-base-url :initarg :public-base-url :initform nil :reader s3-public-base-url)
   (upload-acl :initarg :upload-acl :initform :none :reader s3-upload-acl
               :documentation
               ":NONE or :PRIVATE: whether UPLOAD-URL signs `x-amz-acl: private' (#796). See
MAKE-S3-STORE."))
  (:documentation "A blob store on any S3-compatible object store."))

(defun %require-setting (value name)
  (if (and value (plusp (length value)))
      value
      (error 'blob-configuration-error :missing name)))

(defun %normalize-endpoint (endpoint)
  "ENDPOINT with surrounding whitespace removed: the one normalisation applied before anything
checks or stores an endpoint. MAKE-S3-STORE and REINITIALIZE-INSTANCE both call it, so a store
holds the same value whichever way it got its endpoint (#1151)."
  (string-trim '(#\Space #\Tab #\Newline #\Return) endpoint))

(defun make-s3-store (&key endpoint region access-key secret-key session-token
                           (secure t secure-p) path-style public-base-url upload-acl)
  "An S3-STORE, defaulting every setting from the environment.

ENDPOINT is MNEMOSYNE_S3_ENDPOINT (default \"s3.amazonaws.com\"), REGION is MNEMOSYNE_S3_REGION
(default \"us-east-1\"), ACCESS-KEY and SECRET-KEY are MNEMOSYNE_S3_ACCESS_KEY and
MNEMOSYNE_S3_SECRET_KEY, SESSION-TOKEN is MNEMOSYNE_S3_SESSION_TOKEN, PATH-STYLE is
MNEMOSYNE_S3_PATH_STYLE=true and PUBLIC-BASE-URL is MNEMOSYNE_S3_PUBLIC_BASE_URL.
SECURE, whether requests and signed URLs use https, is MNEMOSYNE_S3_SECURE, and true when that
is unset; see %SECURE-SETTING (#124). A local S3 double such as MinIO on localhost:9000 is
reached with MNEMOSYNE_S3_SECURE=false and MNEMOSYNE_S3_PATH_STYLE=true.
UPLOAD-ACL is :NONE (the default) or :PRIVATE, or MNEMOSYNE_S3_UPLOAD_ACL: whether UPLOAD-URL
signs `x-amz-acl: private'. Set :PRIVATE for a bucket that honours ACLs, such as DigitalOcean
Spaces or an AWS bucket with ACLs enabled, and leave :NONE for an AWS bucket with ACLs disabled
or Cloudflare R2; see %UPLOAD-ACL-SETTING (#796).

Credentials are checked HERE rather than at first use, so a deploy missing a secret dies
at boot with the variable's name instead of on the first upload a member attempts.

The MNEMOSYNE_ prefix on these variables is historical: the blob store began in mnemosyne and
moved to hermes, and the deployed names were kept rather than renamed. They are hermes settings."
  (let ((endpoint (or endpoint (%setting "MNEMOSYNE_S3_ENDPOINT") "s3.amazonaws.com"))
        (region (or region (%setting "MNEMOSYNE_S3_REGION") "us-east-1"))
        (access-key (or access-key (%setting "MNEMOSYNE_S3_ACCESS_KEY")))
        (secret-key (or secret-key (%setting "MNEMOSYNE_S3_SECRET_KEY"))))
    ;; The endpoint is required FIRST, so an empty one is reported as the missing setting it is,
    ;; naming MNEMOSYNE_S3_ENDPOINT on its own. Only then is its shape judged: an empty value is
    ;; a setting nobody filled in, and a malformed one is a setting filled in wrongly, and the
    ;; two deserve different sentences (the review of #1090).
    ;; TRIMMED ONCE, HERE, and the trimmed value is what is both checked and stored. The checks
    ;; used to trim their own copy while the store kept the raw string, so " 127.0.0.1" passed
    ;; the checks and then every request was built from a URL with a space in it (the review of
    ;; #1090). One normalisation, before anything looks at the value.
    (let* ((endpoint (%normalize-endpoint (%require-setting endpoint "MNEMOSYNE_S3_ENDPOINT")))
           (path-style (or path-style
                           (let ((v (%setting "MNEMOSYNE_S3_PATH_STYLE")))
                             (and v (string-equal v "true"))))))
      ;; THE SHAPE AND USERINFO CHECKS RUN BEFORE ANYTHING RESOLVES A NAME. They were below
      ;; %SECURE-SETTING, which calls %LOCAL-ENDPOINT-P and so performs a DNS lookup, meaning a
      ;; malformed endpoint was looked up before being refused. The store was never built, so it
      ;; failed safe, but a value this code is about to reject should not be sent to a resolver
      ;; first (the review of #1090).
      (%check-endpoint-shape endpoint)
      (%check-endpoint-url endpoint)
      (let ((secure (%secure-setting secure secure-p endpoint path-style)))
        (make-instance 's3-store
                       :endpoint endpoint
                       :region region
                       :access-key (%require-setting access-key "MNEMOSYNE_S3_ACCESS_KEY")
                       :secret-key (%require-setting secret-key "MNEMOSYNE_S3_SECRET_KEY")
                       :session-token (or session-token (%setting "MNEMOSYNE_S3_SESSION_TOKEN"))
                       :secure secure
                       :path-style path-style
                       :public-base-url (or public-base-url
                                            (%setting "MNEMOSYNE_S3_PUBLIC_BASE_URL"))
                       :upload-acl (%upload-acl-setting upload-acl))))))

(defparameter +endpoint-forbidden+ '("://" "/" "?" "#" "@")
  "Substrings an S3 endpoint may not contain (#1089). An endpoint is an authority -- a host with
an optional port -- and nothing else. Each of these either moves the host somewhere this check
would not look, or makes the request URL mean something other than what the setting appears to
say.")

(defun %check-endpoint-shape (endpoint)
  "Signal BLOB-CONFIGURATION-ERROR unless ENDPOINT is a bare host with an optional port (#1089).

WHY THE SHAPE IS CHECKED AND NOT ONLY THE HOST. The request URL is built as the scheme, then
\"://\", then the endpoint as it stands (%S3-URL through %S3-HOST), so whatever the endpoint
contains lands in the middle of a URL. The first fix for #1089 read the endpoint with QURI, the
parser dexador uses, but read the ENDPOINT rather than the URL the request is built from, and
the adversarial review found that these are not the same string:

  evil.com://127.0.0.1        the check read the scheme \"evil.com\" and the host 127.0.0.1 and
                              allowed plaintext, while the request URL was
                              http://evil.com://127.0.0.1/bkt/k and dexador connected to
                              evil.com:80
  bucket.evil.com://localhost the same thing through the virtual-host form
  http://127.0.0.1:9000       the request URL became http://http://127.0.0.1:9000/..., whose
                              host is \"http\" -- an endpoint carrying a scheme never worked,
                              although an earlier docstring of mine said it did

Using dexador's parser was not enough, because it was handed a different string. Two things hold
now: an endpoint may not contain the pieces that make a URL mean something else, and the host is
read from the shape a PATH-STYLE request is built from. Both matter -- the shape check is what
keeps the host check's input honest -- so a later reader should not drop either as redundant.

PATH-STYLE IS PART OF THAT CLAIM AND NOT AN ASIDE. In virtual-host style %S3-HOST builds
\"BUCKET.ENDPOINT\", which is a different DNS name from the endpoint and resolves wherever its
resolver says, so no check here can speak for it. That is why %SECURE-SETTING requires path-style
for a plaintext store. An earlier version of this docstring said the host was read from the shape
the request is built from without that qualification, which was false for virtual-host style."
  (let ((endpoint (and endpoint (string-trim " " endpoint))))
    ;; NO REFUSAL HERE REPEATS THE VALUE. An endpoint may carry a password -- that is one of the
    ;; things being refused -- and these reports reach logs and terminals. Every branch printed
    ;; it with ~S until the review of #1094, so "AKIA:PASSWORD@127.0.0.1:9000" put the password
    ;; in the report. The same mistake was fixed in hermes core's Twilio check one review
    ;; earlier, and this copy was missed.
    (flet ((refuse (why)
             (error 'blob-configuration-error
                    :missing (format nil "MNEMOSYNE_S3_ENDPOINT to be a host with an optional port, such as s3.amazonaws.com or localhost:9000. ~A" why))))
      (when (or (null endpoint) (zerop (length endpoint)))
        (refuse "The value is empty."))
      (when (some (lambda (c) (member c '(#\Space #\Tab #\Newline #\Return) :test #'char=))
                  endpoint)
        (refuse "The value contains whitespace."))
      (when (search "://" endpoint)
        (refuse "The value contains \"://\". The scheme comes from MNEMOSYNE_S3_SECURE and is put in front of this value, so a scheme here would appear twice in the request URL and the host would not be the one named."))
      (let ((bad (find-if (lambda (piece) (search piece endpoint)) +endpoint-forbidden+)))
        (when bad
          (refuse (format nil "The value contains ~S, which belongs to the rest of a URL rather than to a host." bad))))
      ;; AN IPv6 LITERAL CANNOT BE AN ENDPOINT AT ALL, in either spelling. This branch catches the
      ;; unbracketed form and %CHECK-ENDPOINT-URL catches the bracketed one, and the advice this
      ;; message used to give -- write it as [::1]:9000 -- produced a store that could not send a
      ;; request. Measured against a listener genuinely accepting on [::1]:
      ;;
      ;;   dex:request "http://[::1]:37753/"  ->  USOCKET:NS-HOST-NOT-FOUND-ERROR
      ;;
      ;; quri hands usocket the host with its brackets still attached and no such name exists, so
      ;; the connection is never attempted. That is also why hermes core refuses a bracketed host
      ;; for a credential URL, and it is the same rule here now (#1106).
      ;;
      ;; A BARE IPv6 ADDRESS IS REFUSED, WHATEVER THE MODE. An endpoint of "::1" passed every
      ;; check when MNEMOSYNE_S3_SECURE was unset, because the plaintext rule never ran, and
      ;; produced the request URL "https://::1/bkt/k" -- which QURI reads as the host ":" with
      ;; port 1, so it could never have connected. The plaintext path already refused it for a
      ;; different reason, which is why this went unnoticed (the review of #1094). Two or more
      ;; colons and no leading bracket is an IPv6 address written without its brackets.
      (when (and (not (char= #\[ (char endpoint 0)))
                 (let ((first (position #\: endpoint)))
                   (and first (position #\: endpoint :start (1+ first)))))
        (refuse "The value looks like an IPv6 address written without brackets. A request URL built from it has no usable host. Writing it WITH brackets does not work either -- see %CHECK-ENDPOINT-URL -- so use a name that resolves to the address, or an IPv4 address.")))))

(defun %endpoint-url (endpoint)
  "ENDPOINT as the URL a request would be built from: the scheme, \"://\", then the endpoint.

THE SCHEME IS ALWAYS PREPENDED, never conditionally. A blob endpoint is a bare authority such as
\"localhost:9000\", and QURI reads that as the scheme \"localhost\" with no host at all, so an
endpoint has to be given a scheme before it is parsed. An earlier version prepended one only
when the endpoint had no \"://\" of its own, which is exactly how evil.com://127.0.0.1 got past
the check: see %CHECK-ENDPOINT-SHAPE, which now refuses such an endpoint."
  (let ((endpoint (and endpoint (string-trim " " endpoint))))
    (and endpoint (concatenate 'string "http://" endpoint))))

(defun %endpoint-host (endpoint)
  "ENDPOINT's host, without a port, as QURI reads it out of the URL the request is built from:
\"localhost:9000\" gives \"localhost\" and \"[::1]:9000\" gives \"::1\". NIL when there is no host.

THIS USED TO PARSE THE ENDPOINT ITSELF, AND THAT WAS THE FIRST DEFECT IN #1089. It took the text
up to the first slash and, when that began with \"[\", returned what was inside the brackets. An
endpoint may carry userinfo before an \"@\", and when the userinfo was a bracketed IPv6 address,
stripping the brackets consumed the \"@\" with it: for \"[::1]@example.com\" it returned \"::1\",
which %LOCAL-ENDPOINT-P allowed as loopback while dexador connected to example.com."
  (http:url-host (%endpoint-url endpoint)))
(defun %check-endpoint-url (endpoint)
  "Signal BLOB-CONFIGURATION-ERROR unless ENDPOINT, read as the URL a request is built from, is
one this store may send its signed requests to (#1106). Returns the parsed URI.

THE RULE IS AION/HTTP-CLIENT:CREDENTIAL-URL-REFUSAL, shared with every hermes provider that sends
a credential to a configured URL. It replaces the copy that lived here: a userinfo check written
out in this file, beside hermes core's own. The two copies of this rule acquired three different
holes between them, each a case the other's fix had already closed (#1089, and the reviews of
#1084 and #1090), which is why the rule now has one home. The condition stays this file's,
because hermes/blob does not depend on hermes core and must not start to -- that is what
CREDENTIAL-URL-REFUSAL returning a reason rather than signalling is for.

WHAT IT CONTRIBUTES HERE: the parse, userinfo before an at-sign, a scheme inside the endpoint, a
control character, a bracketed IPv6 host, and a missing host. Of those, userinfo is the one worth
naming -- dexador connects to the host AFTER the at-sign, so an endpoint of that shape sends this
store's signed requests, and any session token, to that host, over TLS if the store is secure,
which hides the redirection rather than preventing it.

THE SCHEME PASSED IS HTTPS, DELIBERATELY, so that the shared rule's plaintext branch does not
fire here. Whether this store may use plaintext is decided by %SECURE-SETTING, and that decision
has an exception the shared rule knows nothing about: :SECURE NIL passed in code is allowed
without a locality check at all, because it is a deliberate choice written by whoever owns the
code and it is the workaround #124 was filed with. Letting the shared rule judge plaintext here
would refuse that case and take the workaround away. %SECURE-SETTING keeps the locality refusal,
with the message that names the environment variable.

%CHECK-ENDPOINT-SHAPE still runs first, and still belongs here: it is about the BARE AUTHORITY
form -- no scheme, no path, no at-sign, brackets on an IPv6 address -- which is a rule about what
this setting is allowed to look like rather than about URLs in general, and the shared rule cannot
express it."
  (let ((url (and endpoint (concatenate 'string "https://" (string-trim " " endpoint)))))
    (multiple-value-bind (reason uri)
        (credential-url-refusal url
                                :setting "MNEMOSYNE_S3_ENDPOINT"
                                :example "s3.amazonaws.com"
                                :credential "this store's signed requests and any session token"
                                :appends-path t)
      (when reason
        (error 'blob-configuration-error :missing reason))
      uri)))

(defun %local-endpoint-p (endpoint)
  "Whether ENDPOINT names something only this machine or this network can reach, so sending it
requests in plaintext does not put them on the public internet.

THE RULE IS AION/HTTP-CLIENT:LOCAL-HOST-P, not a copy written here. It was a copy until #1082,
and so was hermes core's for a Twilio API base, and the two acquired different holes: a
bracketed IPv6 userinfo got past one, a scheme inside the endpoint got past the other, and a
bucket label in front of the host got past both (#1089, the review of #1084). A rule that
decides whether credentials may travel in the clear is the last rule that should exist twice.

The host comes from %ENDPOINT-HOST, which reads the URL a request is built from with the parser
dexador parses it with. An endpoint whose host cannot be determined is not local (#1089)."
  (let ((host (%endpoint-host endpoint)))
    (and host (http:local-host-p host))))

(defun %secure-setting (value supplied-p endpoint path-style)
  "The store's SECURE: VALUE when :SECURE was passed, else MNEMOSYNE_S3_SECURE, else T.


The variable is read as true or false without regard to case, and unset means true, so plaintext
http has to be asked for. Any other value signals BLOB-CONFIGURATION-ERROR rather than picking a
default, so a misspelling cannot quietly change the store to http, and cannot quietly leave a
local double unreachable either.

MNEMOSYNE_S3_SECURE=false IS REFUSED FOR AN ENDPOINT THAT IS NOT LOCAL (the hub's review of
#970). Without that, one environment variable turned a store still aimed at the default
s3.amazonaws.com into one that sent its signed requests, and any session token, in plaintext
across the internet. See %LOCAL-ENDPOINT-P. A caller that passes :SECURE NIL in code is not
checked: that is a deliberate choice written by whoever owns the code, and it is the workaround
#124 was filed with; the environment is the surface an operator changes without one.

This reads oppositely from MNEMOSYNE_S3_PATH_STYLE beside it, where unset means NIL. That is
deliberate: for path-style the safe default is off, and for secure it is on."
  (if supplied-p
      (and value t)
      (let ((v (%setting "MNEMOSYNE_S3_SECURE")))
        (cond ((null v) t)
              ((string-equal v "true") t)
              ((string-equal v "false")
               ;; PLAINTEXT REQUIRES PATH-STYLE, because in virtual-host style the request does
               ;; not go to the endpoint at all: %S3-HOST builds "BUCKET.ENDPOINT", a different
               ;; DNS name, and nothing here can say where that resolves. The check approved
               ;; 127.0.0.1 while the request went to bkt.127.0.0.1, and 10.1.2.3, LOCALHOST and
               ;; a Compose name behaved the same way -- whoever controls the resolver or the
               ;; search domain chooses where that name points. This has been so since #970 and
               ;; was found in the review of #1090. Path-style sends the request to the endpoint
               ;; itself, which is the host this check is about, so the two agree again.
               (unless path-style
                 (error 'blob-configuration-error
                        :missing (format nil "MNEMOSYNE_S3_PATH_STYLE=true when MNEMOSYNE_S3_SECURE=false. In virtual-host style the request goes to the DNS name BUCKET.~A rather than to ~S, and nothing can say where that name resolves, so a plaintext store must address the endpoint itself. A local S3 double such as MinIO wants path-style anyway"
                                         endpoint endpoint)))
               (unless (%local-endpoint-p endpoint)
                 (error 'blob-configuration-error
                        :missing (format nil "MNEMOSYNE_S3_SECURE=false, which sends every request in plaintext, and MNEMOSYNE_S3_ENDPOINT is ~S, which is not a loopback, private or link-local address. Plaintext is for a local S3 double; point the endpoint at one, or pass :secure nil in code if this is really what you want"
                                         endpoint)))
               nil)
              (t (error 'blob-configuration-error
                        :missing (format nil "MNEMOSYNE_S3_SECURE must be true or false, not ~S" v)))))))

(defun %slot-snapshot (object)
  "Every slot of OBJECT as (NAME . (VALUE)) when bound and (NAME) when unbound, for
%RESTORE-SLOTS. Read through the MOP so that a slot added to the class later is covered without
anyone remembering to add it here.

THERE IS A SECOND COPY in hermes core's protocol.lisp, deliberately: this system does not depend
on hermes core and must not start to, and this is eight lines of mechanism rather than a rule
about where a credential may go."
  (mapcar (lambda (slot)
            (let ((name (sb-mop:slot-definition-name slot)))
              (if (slot-boundp object name)
                  (cons name (list (slot-value object name)))
                  (list name))))
          (sb-mop:class-slots (class-of object))))

(defun %restore-slots (object snapshot)
  "Put OBJECT's slots back as %SLOT-SNAPSHOT recorded them, unbinding the ones that were unbound."
  (dolist (entry snapshot)
    (if (cdr entry)
        (setf (slot-value object (car entry)) (second entry))
        (slot-makunbound object (car entry)))))

(defmethod shared-initialize :around ((s s3-store) slot-names &rest initargs
                                     &key &allow-other-keys)
  "Recompute ENDPOINT-APPROVED-LOCAL from the endpoint the store actually ends up with (#1091).

THIS IS THE ONLY PLACE THE SLOT IS SET, which is what makes it a verdict rather than a value a
caller can assert. It had an initarg and S3-STORE is exported, so a caller could pass a host of
their choosing and have signed requests sent to a public host in plaintext with no proxy; and a
REINITIALIZE-INSTANCE that moved the endpoint left the old verdict behind. Both are closed by
computing it here, after CALL-NEXT-METHOD has assigned the slots, on every initialization (the
review of #1134).

A SECURE STORE RESOLVES NOTHING. The verdict is only consulted for a plaintext request, so there
is no reason to look up the endpoint of a store that will not send one, and the common case pays
nothing for this.

IT ALSO REFUSES AN ENDPOINT, on every initialization, which this docstring used to deny: the
shape check and the shared URL rule run here as well as in MAKE-S3-STORE (Copilot's review of
#1140), so MAKE-INSTANCE and REINITIALIZE-INSTANCE both signal BLOB-CONFIGURATION-ERROR for an
endpoint the constructor would refuse. What MAKE-INSTANCE still does not do is the constructor's
reading of the environment and its credential requirements; those stay in MAKE-S3-STORE.

A store whose endpoint is accepted but not local simply gets NIL and keeps whatever proxy is
configured.

A REFUSAL LEAVES EVERY SLOT AS IT WAS, not only the endpoint and the verdict. CALL-NEXT-METHOD
assigns all the initargs before the checks run, so a refused
(reinitialize-instance store :secure nil :endpoint \"u:pw@x\") had already made the store
plaintext; restoring only the endpoint and the verdict left a plaintext store at a local name with
no approval, whose signed requests then went through HTTP_PROXY in the clear (#1091, the hub's
review of #1140). Every slot is snapshotted before CALL-NEXT-METHOD and all of them are put back."
  (declare (ignore slot-names initargs))
  ;; THE ENDPOINT CHECKS RUN HERE TOO, not only in MAKE-S3-STORE, because REINITIALIZE-INSTANCE
  ;; does not go through the constructor. A store built with a good endpoint could be moved to a
  ;; refused one afterwards:
  ;;
  ;;   (reinitialize-instance store :endpoint "[::1]:9000")
  ;;
  ;; assigned a bracketed IPv6 endpoint -- which #1106 refuses, because a URL built from it
  ;; cannot be connected to -- with no refusal at all, because this method only recomputed
  ;; locality (Copilot's review of #1140).
  ;;
  ;; THEY ALSO STAY IN THE CONSTRUCTOR, deliberately, and that is not a duplicate for the sake
  ;; of it: MAKE-S3-STORE runs them BEFORE %SECURE-SETTING, which resolves a name, so a malformed
  ;; endpoint is refused without being sent to a resolver first (#1090, and the test
  ;; THE-ENDPOINT-IS-JUDGED-BEFORE-ANY-NAME-IS-LOOKED-UP). Running them only here would put them
  ;; after that lookup and lose the ordering. They are idempotent and neither resolves a name --
  ;; %CHECK-ENDPOINT-URL asks about an https URL, so the locality branch does not fire -- so the
  ;; second run costs nothing.
  ;;
  ;; A REFUSAL LEAVES THE STORE AS IT WAS, which is #1129's property for the providers and the
  ;; same reasoning here: a caller may handle the error and carry on, and the next request would
  ;; go wherever the slot now points. The previous endpoint and verdict are put back by a
  ;; HANDLER-BIND that then declines, so the condition reaches the caller unchanged.
  ;; EVERY SLOT, NOT A LIST OF THEM. The first version restored the endpoint and the verdict by
  ;; name, and SECURE -- assigned by the same CALL-NEXT-METHOD -- was not on the list. Naming
  ;; the slots to restore is a list someone has to keep complete as the class grows, and the
  ;; slot it missed was the one that decides plaintext.
  (let ((snapshot (%slot-snapshot s)))
    (setf (slot-value s 'endpoint-approved-local) nil)
    (handler-bind ((error (lambda (c)
                            (declare (ignore c))
                            (%restore-slots s snapshot))))
      (let ((instance (call-next-method)))
        ;; THE ENDPOINT IS STORED TRIMMED BEFORE IT IS CHECKED, as MAKE-S3-STORE does. This
        ;; method used to check trimmed copies and leave the slot as given, so
        ;; (reinitialize-instance store :endpoint " 127.0.0.1:9000 ") passed both checks and every
        ;; URL was then built with the spaces in it (Copilot's review of #1150, #1151). The
        ;; local-endpoint approval below reads the slot, so it sees the trimmed value too.
        (when (and (slot-boundp s 'endpoint) (stringp (s3-endpoint s)))
          (setf (slot-value s 'endpoint) (%normalize-endpoint (s3-endpoint s))))
        (when (slot-boundp s 'endpoint)
          (%check-endpoint-shape (s3-endpoint s))
          (%check-endpoint-url (s3-endpoint s)))
        (setf (slot-value s 'endpoint-approved-local)
              (let* ((secure (or (not (slot-boundp s 'secure)) (s3-secure-p s)))
                     (endpoint (and (not secure)
                                    (slot-boundp s 'endpoint)
                                    (s3-endpoint s)))
                     (host (and endpoint (%endpoint-host endpoint))))
                (and host (http:local-host-p host) host)))
        instance))))

(defun %upload-acl-setting (value)
  "The store's UPLOAD-ACL: VALUE when given, else MNEMOSYNE_S3_UPLOAD_ACL, else :NONE.

:PRIVATE makes UPLOAD-URL sign `x-amz-acl: private', so a client cannot ask for a public
object. Set it for a bucket that honours ACLs, such as DigitalOcean Spaces or an AWS bucket
with ACLs enabled. Leave it :NONE for an AWS bucket with ACLs disabled, the default for a new
AWS bucket, which refuses an upload naming `private' with 400 AccessControlListNotSupported,
and for Cloudflare R2, which does not implement the header (the maintainer's ruling on #796)."
  (let ((value (or value
                   (let ((v (%setting "MNEMOSYNE_S3_UPLOAD_ACL")))
                     (and v (plusp (length v))
                          (cond ((string-equal v "private") :private)
                                ((string-equal v "none") :none)
                                (t v))))
                   :none)))
    (unless (member value '(:none :private))
      (error 'blob-configuration-error
             :missing (format nil "MNEMOSYNE_S3_UPLOAD_ACL or :upload-acl must be private or none, not ~S"
                              value)))
    value))

(register-store "s3" #'make-s3-store)

(defmethod store-name ((s s3-store)) "s3")

;;; --- SigV4 primitives ------------------------------------------------------

(defun %octets (string)
  (sb-ext:string-to-octets string :external-format :utf-8))

(defun %sha256-hex (data)
  (ironclad:byte-array-to-hex-string
   (ironclad:digest-sequence :sha256 (if (stringp data) (%octets data) data))))

(defun %hmac-sha256 (key data)
  (let ((h (ironclad:make-hmac key :sha256)))
    (ironclad:update-hmac h (if (stringp data) (%octets data) data))
    (ironclad:hmac-digest h)))

(defun %uri-encode (string &key (encode-slash t))
  "Percent-encode STRING per AWS's rules.

NOT the same as generic URL encoding, and the difference is the classic source of
signature-mismatch bugs: AWS leaves `-' `_' `.' and `~' alone, encodes EVERYTHING else
including space (as %20, never `+'), and uses UPPERCASE hex. ENCODE-SLASH is NIL for the
canonical URI, where path separators must survive, and T for query values."
  (with-output-to-string (out)
    (loop for byte across (%octets string)
          for ch = (code-char byte)
          do (cond ((or (char<= #\A ch #\Z) (char<= #\a ch #\z) (char<= #\0 ch #\9)
                        (find ch "-_.~"))
                    (write-char ch out))
                   ((and (eql ch #\/) (not encode-slash))
                    (write-char ch out))
                   (t (format out "%~2,'0X" byte))))))

(defun %amz-dates (&optional (universal-time (get-universal-time)))
  "(values \"YYYYMMDDTHHMMSSZ\" \"YYYYMMDD\") in UTC."
  (multiple-value-bind (sec min hour day month year)
      (decode-universal-time universal-time 0)
    (values (format nil "~4,'0D~2,'0D~2,'0DT~2,'0D~2,'0D~2,'0DZ" year month day hour min sec)
            (format nil "~4,'0D~2,'0D~2,'0D" year month day))))

(defun %credential-scope (date region)
  (format nil "~A/~A/s3/aws4_request" date region))

(defun %signing-key (secret date region)
  "The derived key: HMAC chained over date, region, service, terminator."
  (let* ((k (%hmac-sha256 (%octets (concatenate 'string "AWS4" secret)) date))
         (k (%hmac-sha256 k region))
         (k (%hmac-sha256 k "s3")))
    (%hmac-sha256 k "aws4_request")))

(defun %canonical-query (params)
  "PARAMS (an alist of string.string) encoded and sorted by key, as SigV4 requires."
  (let ((sorted (sort (copy-list params) #'string< :key #'car)))
    (format nil "~{~A~^&~}"
            (mapcar (lambda (p) (format nil "~A=~A" (%uri-encode (car p)) (%uri-encode (cdr p))))
                    sorted))))

(defun %string-to-sign (amz-date scope canonical-request)
  (format nil "AWS4-HMAC-SHA256~%~A~%~A~%~A" amz-date scope (%sha256-hex canonical-request)))

;;; --- addressing ------------------------------------------------------------

(defun %s3-host (store bucket)
  (if (s3-path-style-p store)
      (s3-endpoint store)
      (format nil "~A.~A" bucket (s3-endpoint store))))

(defun %s3-path (store bucket key)
  "The canonical URI path -- always starting with `/', with the key encoded but its
separators intact."
  (if (s3-path-style-p store)
      (format nil "/~A/~A" bucket (%uri-encode key :encode-slash nil))
      (format nil "/~A" (%uri-encode key :encode-slash nil))))

(defun %s3-url (store bucket key &optional query)
  (format nil "~A://~A~A~@[?~A~]"
          (if (s3-secure-p store) "https" "http")
          (%s3-host store bucket)
          (if (and (null key) (s3-path-style-p store))
              (format nil "/~A" bucket)
              (if (null key) "/" (%s3-path store bucket key)))
          query))

;;; --- signed requests -------------------------------------------------------

(defun %signed-headers (store bucket key method &key (payload-hash "UNSIGNED-PAYLOAD")
                                                     (query "") extra-headers)
  "The header alist for a signed request, Authorization included.

Payload hash defaults to UNSIGNED-PAYLOAD: over HTTPS the transport already protects the
body, and requiring a hash would mean reading the whole object before sending a byte of
it. PUT-BLOB passes the real hash anyway, because it has spooled the object and therefore
knows it for free."
  (multiple-value-bind (amz-date date) (%amz-dates)
    (let* ((host (%s3-host store bucket))
           (path (if key (%s3-path store bucket key)
                     (if (s3-path-style-p store) (format nil "/~A" bucket) "/")))
           (base-headers (append (list (cons "host" host)
                                       (cons "x-amz-content-sha256" payload-hash)
                                       (cons "x-amz-date" amz-date))
                                 (when (s3-session-token store)
                                   (list (cons "x-amz-security-token"
                                               (s3-session-token store))))
                                 extra-headers))
           (sorted (sort (copy-list base-headers) #'string< :key #'car))
           (canonical-headers (format nil "~{~A~}"
                                      (mapcar (lambda (h)
                                                (format nil "~A:~A~%"
                                                        (string-downcase (car h))
                                                        (string-trim " " (cdr h))))
                                              sorted)))
           (signed-list (format nil "~{~A~^;~}"
                                (mapcar (lambda (h) (string-downcase (car h))) sorted)))
           (canonical-request (format nil "~A~%~A~%~A~%~A~%~A~%~A"
                                      method path query canonical-headers
                                      signed-list payload-hash))
           (scope (%credential-scope date (s3-region store)))
           (signature (ironclad:byte-array-to-hex-string
                       (%hmac-sha256 (%signing-key (s3-secret-key store) date
                                                   (s3-region store))
                                     (%string-to-sign amz-date scope canonical-request)))))
      (append base-headers
              (list (cons "Authorization"
                          (format nil "AWS4-HMAC-SHA256 Credential=~A/~A, SignedHeaders=~A, Signature=~A"
                                  (s3-access-key store) scope signed-list signature)))))))

(defconstant +max-error-body-bytes+ 65536
  "The most of an error response's body kept as a condition's DETAIL. An S3 error document is a
few hundred bytes; this bounds what a misbehaving store or proxy can make the image hold.")

(defun %error-body (body)
  "BODY as an error response's DETAIL. A stream is read up to +MAX-ERROR-BODY-BYTES+ and closed;
anything else is returned as it is.

Never signals. It runs inside %S3-REQUEST's handler for an HTTP error, where an error from
reading or closing the stream would escape as itself rather than as BLOB-BACKEND-ERROR, so a
body that cannot be read becomes a DETAIL saying so (#796)."
  (if (streamp body)
      (handler-case
          (unwind-protect
               (let* ((buffer (make-array +max-error-body-bytes+ :element-type '(unsigned-byte 8)))
                      (n (read-sequence buffer body)))
                 (subseq buffer 0 n))
            (ignore-errors (close body :abort t)))
        (error (e)
          (format nil "the error response's body could not be read: ~A" e)))
      body))

(defun %s3-request (store bucket key method &key content content-type query
                                                 payload-hash extra-headers want-stream)
  "Perform a signed S3 request, translating transport failure into the blob protocol."
  (let* ((headers (%signed-headers store bucket key method
                                   :payload-hash (or payload-hash "UNSIGNED-PAYLOAD")
                                   :query (or query "")
                                   :extra-headers
                                   (append (when content-type
                                             (list (cons "content-type" content-type)))
                                           extra-headers)))
         (url (%s3-url store bucket key (and query (plusp (length query)) query))))
    (multiple-value-bind (body status resp-headers)
        (handler-case
            ;; THE PROXY DECISION COMES FROM AION, not from dexador's default. This backend
            ;; calls dexador directly rather than through AION/HTTP-CLIENT:SEND-REQUEST, so it
            ;; does not pick up what %DEX-ARGS passes, and when #1091 was first fixed there this
            ;; path was left sending plaintext requests for a LOCAL endpoint to whatever
            ;; HTTPS_PROXY named -- the signed Authorization header and any session token with
            ;; them -- while a comment and the CHANGELOG said hermes/blob was covered (the
            ;; review of #1094).
            ;;
            ;; APPROVED-LOCAL carries the verdict this store recorded when it was made, which is
            ;; what covers an endpoint that is a NAME: PROXY-ARGUMENTS resolves nothing, so
            ;; without this a plaintext store at a Compose service name such as "minio:9000" was
            ;; approved for plaintext at configuration time and then still sent its signed
            ;; requests, and any session token, to HTTP_PROXY in the clear (#1091).
            ;;
            ;; THE HEADERS ARE CHECKED HERE for the same reason: SEND-REQUEST would refuse a value
            ;; with a line break in it, and dexador writes it as it is.
            (call-with-approved-local-host
             (s3-endpoint-approved-local store)
             (lambda ()
               (check-headers headers)
               (apply #'dex:request url :method method :headers headers :content content
                                        :want-stream want-stream :force-binary t
                                        :keep-alive nil
                                        (http:proxy-arguments url))))
          (dex:http-request-failed (e)
            (let ((status (dex:response-status e))
                  ;; With WANT-STREAM the error's body is an open stream on the connection.
                  ;; Read what is needed of it and close it here, or a ranged read past the end
                  ;; (416) holds its socket until the stream is garbage-collected (#796).
                  (detail (%error-body (dex:response-body e))))
              (if (member status '(403 404))
                  ;; 403 is folded into NOT-FOUND deliberately: a bucket configured to
                  ;; deny listing answers a missing key with 403, and a caller asking
                  ;; "is this photo there" must not have to know which policy the bucket
                  ;; happens to run to read the answer.
                  (error 'blob-not-found :bucket bucket :key key)
                  (error 'blob-backend-error :bucket bucket :key key :status status
                                             :detail detail))))
          (error (e)
            (error 'blob-backend-error :bucket bucket :key key
                                       :detail (princ-to-string e))))
      (values body status resp-headers))))

;;; --- operations ------------------------------------------------------------

(defmethod put-blob ((s s3-store) bucket key stream &key content-type metadata cache-control)
  ;; Spool to a temp file first. S3 needs Content-Length and (for a signed payload) the
  ;; body's SHA-256 BEFORE the first byte goes out, and neither is knowable from a stream
  ;; without reading it. Spooling is how we get both while still never holding the object
  ;; in memory -- the alternative, buffering it into a vector, is the exact failure this
  ;; module exists to avoid.
  ;; Default the type ONCE, and report the same value we sent. Defaulting at the request
  ;; and returning the caller's raw argument made the BLOB-META a lie whenever CONTENT-TYPE
  ;; was NIL -- it said "unknown" while the stored object was octet-stream, so the meta a
  ;; caller wrote into a row disagreed with what a later BLOB-METADATA would read back.
  (let ((content-type (or content-type "application/octet-stream")))
    (uiop:with-temporary-file (:stream out :pathname tmp :element-type '(unsigned-byte 8)
                               :direction :output :keep t)
      (multiple-value-bind (size checksum) (%copy-stream-with-digest stream out)
        (finish-output out)
        (close out)
        (unwind-protect
             (progn
               (%s3-request s bucket key :put
                            :content tmp
                            :content-type content-type
                            :payload-hash checksum
                            :extra-headers
                            ;; The checksum is stored with the object, so BLOB-METADATA can report
                            ;; it later. Before #810 it was only sent as the payload hash, and
                            ;; BLOB-METADATA returned NIL for every blob. "sha256" is reserved, so
                            ;; the app's METADATA cannot send a second one.
                            (append
                             (list (cons "x-amz-meta-sha256" checksum))
                             (when cache-control (list (cons "cache-control" cache-control)))
                             (loop for (mk . mv) in metadata
                                   collect (cons (format nil "x-amz-meta-~A" (string-downcase mk))
                                                 mv))))
               (log:debug "blob put" :backend "s3" :bucket bucket :bytes size)
               (make-blob-meta key size content-type checksum (get-universal-time)))
          (uiop:delete-file-if-exists tmp))))))

(defmethod get-blob ((s s3-store) bucket key)
  ;; VALUES of one, deliberately. %S3-REQUEST also returns the status and the response
  ;; headers, and letting them through here would make the S3 backend's GET-BLOB a
  ;; different function from the filesystem's -- a caller doing (values (get-blob ...))
  ;; or passing it on would silently get extra values from one backend and not the other.
  ;; The protocol says "an octet input stream"; that is what comes back.
  (values (%s3-request s bucket key :get :want-stream t)))

(defmethod delete-blob ((s s3-store) bucket key)
  ;; S3 answers 204 for a key that was never there, so this is already idempotent; the
  ;; handler covers a bucket policy that turns the same case into a 404.
  (handler-case (progn (%s3-request s bucket key :delete) t)
    (blob-not-found () t)))

(defmethod blob-exists-p ((s s3-store) bucket key)
  (handler-case (progn (%s3-request s bucket key :head) t)
    (blob-not-found () nil)))

(defparameter +http-months+
  '("Jan" "Feb" "Mar" "Apr" "May" "Jun" "Jul" "Aug" "Sep" "Oct" "Nov" "Dec")
  "Month names as an HTTP date writes them.")

(defun %parse-http-date (text)
  "An HTTP date as S3 sends Last-Modified (\"Wed, 21 Oct 2015 07:28:00 GMT\", RFC 7231's
IMF-fixdate) as a universal time, or NIL when TEXT is not one."
  (ignore-errors
   (let* ((parts (remove "" (uiop:split-string text :separator " ") :test #'string=))
          (day (parse-integer (second parts)))
          (month (1+ (position (third parts) +http-months+ :test #'string=)))
          (year (parse-integer (fourth parts)))
          (hms (mapcar #'parse-integer (uiop:split-string (fifth parts) :separator ":"))))
     (and (= 6 (length parts)) (string= "GMT" (sixth parts)) (= 3 (length hms))
          (encode-universal-time (third hms) (second hms) (first hms) day month year 0)))))

(defun %meta-from-headers (key headers)
  "The BLOB-META a HEAD or GET of KEY answered with HEADERS describes (#826)."
  (flet ((hdr (name) (gethash name headers)))
    (make-blob-meta key
                    (or (ignore-errors (parse-integer (or (hdr "content-length") "0"))) 0)
                    (hdr "content-type")
                    ;; The ETag is the MD5 for a single-part upload and something else
                    ;; entirely for a multipart one, so it is NOT our SHA-256 checksum.
                    ;; Report the checksum PUT-BLOB recorded, or nothing: an object stored
                    ;; before #810, or uploaded directly by a client, has none.
                    (hdr "x-amz-meta-sha256")
                    (let ((lm (hdr "last-modified"))) (and (stringp lm) (%parse-http-date lm)))
                    (let ((etag (hdr "etag"))) (and etag (string-trim "\"" etag))))))

(defmethod blob-metadata ((s s3-store) bucket key)
  (multiple-value-bind (body status headers) (%s3-request s bucket key :head)
    (declare (ignore body status))
    (%meta-from-headers key headers)))

(defun %if-match-headers (if-match)
  "The If-Match header for IF-MATCH, an ETag with or without its quotes, or NIL."
  (when if-match
    (list (cons "if-match" (format nil "\"~A\"" (string-trim "\"" if-match))))))

(defmethod open-blob ((s s3-store) bucket key &key if-match)
  ;; One GET carrying If-Match, so the check and the read are the same request: S3 answers 412,
  ;; and sends nothing, when the object's ETag is not IF-MATCH.
  (multiple-value-bind (body status headers)
      (handler-case (%s3-request s bucket key :get :want-stream t
                                                   :extra-headers (%if-match-headers if-match))
        (blob-backend-error (e)
          (if (eql 412 (blob-backend-error-status e))
              (error 'blob-precondition-failed :bucket bucket :key key)
              (error e))))
    (declare (ignore status))
    (values body (%meta-from-headers key headers))))

(defun %presign (&key method host path access-key secret-key session-token region
                      amz-date date expires-in headers query-params)
  "A query-signed SigV4 URL's path and query, as (values path-and-query canonical-request).

PURE: every input is an argument, the clock included (AMZ-DATE and DATE), so it can be checked
against AWS's published example rather than only for shape (#770). HEADERS is an alist of the
headers the client will send besides host, such as content-type and content-length; each one
is signed, so the provider refuses the request if the client sends a different value.
QUERY-PARAMS is an alist of further query parameters, signed with the rest: a multipart part's
partNumber and uploadId, so a part URL cannot be pointed at another part or upload."
  (let* ((scope (%credential-scope date region))
         (all-headers (sort (cons (cons "host" host)
                                  (mapcar (lambda (h) (cons (string-downcase (car h)) (cdr h))) headers))
                            #'string< :key #'car))
         (signed-list (format nil "~{~A~^;~}" (mapcar #'car all-headers)))
         (params (append (list (cons "X-Amz-Algorithm" "AWS4-HMAC-SHA256")
                               (cons "X-Amz-Credential" (format nil "~A/~A" access-key scope))
                               (cons "X-Amz-Date" amz-date)
                               (cons "X-Amz-Expires" (princ-to-string expires-in))
                               (cons "X-Amz-SignedHeaders" signed-list))
                         (when session-token
                           (list (cons "X-Amz-Security-Token" session-token)))
                         query-params))
         (query (%canonical-query params))
         (canonical-headers (format nil "~{~A~}"
                                    (mapcar (lambda (h) (format nil "~A:~A~%" (car h) (string-trim " " (cdr h))))
                                            all-headers)))
         (canonical-request (format nil "~A~%~A~%~A~%~A~%~A~%UNSIGNED-PAYLOAD"
                                    method path query canonical-headers signed-list))
         (signature (ironclad:byte-array-to-hex-string
                     (%hmac-sha256 (%signing-key secret-key date region)
                                   (%string-to-sign amz-date scope canonical-request)))))
    (values (format nil "~A?~A&X-Amz-Signature=~A" path query signature)
            canonical-request)))

(defun %presigned-url (store bucket key method expires-in &key headers query-params
                                                                 (universal-time (get-universal-time)))
  "A presigned URL for METHOD on BUCKET/KEY, valid for EXPIRES-IN seconds from UNIVERSAL-TIME."
  (multiple-value-bind (amz-date date) (%amz-dates universal-time)
    (format nil "~A://~A~A"
            (if (s3-secure-p store) "https" "http")
            (%s3-host store bucket)
            (%presign :method method :host (%s3-host store bucket) :path (%s3-path store bucket key)
                      :access-key (s3-access-key store) :secret-key (s3-secret-key store)
                      :session-token (s3-session-token store) :region (s3-region store)
                      :amz-date amz-date :date date :expires-in expires-in :headers headers
                      :query-params query-params))))

(defmethod blob-url ((s s3-store) bucket key &key expires-in)
  (if (null expires-in)
      (let ((base (s3-public-base-url s)))
        (unless (and base (plusp (length base)))
          (error 'blob-unsupported :bucket bucket :key key
                                   :operation "unsigned URLs (no public base URL configured)"))
        (let ((sep (if (eql #\/ (char base (1- (length base)))) "" "/")))
          (format nil "~A~A~A" base sep (%uri-encode key :encode-slash nil))))
      (%presigned-url s bucket key "GET" expires-in)))

(defconstant +max-single-put-bytes+ (* 5 1024 1024 1024)
  "5 GiB, the largest object S3 accepts in a single PUT. Larger files need a multipart upload.")

(defun %upload-acl-headers (store)
  "The x-amz-acl header UPLOAD-URL signs on STORE, as an alist: one entry or none."
  (when (eq (s3-upload-acl store) :private)
    (list (cons "x-amz-acl" "private"))))

(defmethod upload-url ((s s3-store) bucket key &key expires-in content-type content-length max-bytes)
  ;; A presigned PUT. Content-Type and Content-Length are SIGNED when given, so S3 refuses a
  ;; request whose values differ: the type cannot be swapped, and with the length signed the
  ;; size cap checked in the :BEFORE method holds for the bytes that arrive (#770).
  (when (and content-length (> content-length +max-single-put-bytes+))
    (error 'blob-upload-refused :bucket bucket :key key :reason :too-large-for-single-put
                                :size content-length :limit +max-single-put-bytes+))
  ;; Trimmed here, once, so the value returned in the target's headers is the value signed:
  ;; %PRESIGN trims spaces when it builds the canonical request.
  ;; On a store made with :UPLOAD-ACL :PRIVATE, x-amz-acl: private is signed too, so a client
  ;; cannot add x-amz-acl: public-read to a bucket that honours ACLs. Measured on MinIO (#796):
  ;; with the header signed, public-read is refused with 403 and a missing header with 400.
  (let* ((content-type (and content-type (string-trim " " content-type)))
         (acl-header (%upload-acl-headers s))
         (headers (append (when content-type (list (cons "content-type" content-type)))
                          (when content-length (list (cons "content-length" (princ-to-string content-length))))
                          acl-header))
         (url (%presigned-url s bucket key "PUT" expires-in :headers headers)))
    ;; The URL is a credential: never logged. The key is the server's own (the docs require
    ;; it), so it is logged with the expiry and the cap.
    (log:info "blob upload URL issued" :backend "s3" :bucket bucket :key key
                                       :expires-in expires-in :content-length content-length
                                       :max-bytes max-bytes :upload-acl (s3-upload-acl s))
    (make-upload-target url "PUT"
                        (append (when content-type (list (cons "Content-Type" content-type)))
                                acl-header)
                        expires-in content-length)))

(defmethod read-blob-range ((s s3-store) bucket key &key (start 0) (length 512) if-match)
  (if (zerop length)
      ;; No range asks for zero bytes, so ask whether the blob exists instead: a missing key
      ;; signals BLOB-NOT-FOUND here as it does on every other store (#796). With IF-MATCH the
      ;; HEAD's ETag is compared too (#826).
      (if if-match
          (progn (%check-if-match bucket key if-match (blob-meta-etag (blob-metadata s bucket key))
                                  'blob-precondition-failed)
                 (make-array 0 :element-type '(unsigned-byte 8)))
          (if (blob-exists-p s bucket key)
              (make-array 0 :element-type '(unsigned-byte 8))
              (error 'blob-not-found :bucket bucket :key key)))
      (handler-case
          (multiple-value-bind (body status)
              (%s3-request s bucket key :get :want-stream t
                           :extra-headers
                           (cons (cons "range" (format nil "bytes=~D-~D" start (+ start length -1)))
                                 (%if-match-headers if-match)))
            ;; 206 is the range. 200 means the store, or a proxy in front of it, ignored Range
            ;; and is sending the whole object, so skip to START and read only LENGTH bytes;
            ;; closing the stream then drops the rest unread (#796).
            (unwind-protect (%read-range body (if (= status 206) 0 start) length)
              (close body)))
        (blob-backend-error (e)
          (case (blob-backend-error-status e)
            ;; 416: START is at or past the end, including any START on an empty object.
            (416 (make-array 0 :element-type '(unsigned-byte 8)))
            ;; 412: the object no longer has the ETag IF-MATCH named (#826).
            (412 (error 'blob-precondition-failed :bucket bucket :key key))
            (t (error e)))))))

;;; --- listing ---------------------------------------------------------------

(defconstant +max-entity-name-length+ 12
  "The longest text between `&' and `;' that %XML-DECODE reads as an entity. The longest name it
decodes is `#x10FFFF' plus a few leading zeros; a `;' further away cannot close an entity, and
not looking further keeps decoding linear in a string with many `&' and no `;'.")

(defun %numeric-reference (name)
  "The character the numeric reference NAME stands for (NAME is the text between `&' and `;',
starting with `#'), or NIL. Only `#' and ASCII decimal digits, or `#x' (a lowercase x, as XML
requires) and ASCII hex digits, with no sign and no space, and only a code point XML allows:
not 0, not a surrogate (D800-DFFF), which has no UTF-8 encoding, and not beyond the last code
point (#813)."
  (let* ((hex (and (>= (length name) 2) (char= #\x (char name 1))))
         (radix (if hex 16 10))
         (digits (subseq name (if hex 2 1))))
    ;; ASCII digits only: on SBCL DIGIT-CHAR-P and PARSE-INTEGER also accept other Unicode
    ;; decimal digits, such as Arabic-Indic ones, which XML does not.
    (when (and (plusp (length digits))
               (every (lambda (c) (find c (if hex "0123456789abcdefABCDEF" "0123456789"))) digits))
      (let ((code (parse-integer digits :radix radix)))
        (when (and (< 0 code char-code-limit) (not (<= #xD800 code #xDFFF)))
          (code-char code))))))

(defun %xml-decode (string)
  "Decode the five XML predefined entities and numeric character references (&#34; and &#x22;),
in one pass, so an escaped reference such as `&amp;#34;' is decoded once, to `&#34;'. Anything
that is not exactly one of those is kept as written. Keys we write cannot contain them (the
key alphabet excludes `&' and `<'), but a bucket may hold objects written by something else,
and the sweep must not mistake a mis-decoded key for an orphan. MinIO writes the quotes around
an ETag as `&#34;' (measured on MinIO 2025-04-22), so an ETag read without this is not the ETag."
  (with-output-to-string (out)
    (loop with i = 0
          while (< i (length string))
          do (let* ((amp (position #\& string :start i))
                    (window (and amp (min (length string) (+ amp 2 +max-entity-name-length+))))
                    (semi (and amp (position #\; string :start amp :end window))))
               (write-string string out :start i :end (or amp (length string)))
               (unless amp (return))
               (let* ((name (and semi (subseq string (1+ amp) semi)))
                      (char (cond ((null name) nil)
                                  ((string= name "lt") #\<) ((string= name "gt") #\>)
                                  ((string= name "quot") #\") ((string= name "apos") #\')
                                  ((string= name "amp") #\&)
                                  ((and (plusp (length name)) (char= #\# (char name 0)))
                                   (%numeric-reference name)))))
                 (if char
                     (progn (write-char char out) (setf i (1+ semi)))
                     ;; Not an entity we decode: keep the `&' as it is and go on after it.
                     (progn (write-char #\& out) (setf i (1+ amp)))))))))

(defun %replace-all (string part replacement)
  (with-output-to-string (out)
    (loop with part-length = (length part)
          for old-pos = 0 then (+ pos part-length)
          for pos = (search part string :start2 old-pos)
          do (write-string string out :start old-pos :end (or pos (length string)))
             (when pos (write-string replacement out))
          while pos)))

(defun %xml-values (body tag)
  "Every <TAG>…</TAG> text node in BODY, in order.

A deliberate four-line scanner rather than an XML dependency: ListObjectsV2 is the only
XML this module ever reads, we need exactly two element names from it, and the shape is
fixed by the S3 API. A parser would be a dependency to justify in docs/dependencies.md
for no behaviour we would gain."
  (let ((open (format nil "<~A>" tag))
        (close (format nil "</~A>" tag))
        (out '())
        (pos 0))
    (loop for start = (search open body :start2 pos)
          while start
          do (let ((end (search close body :start2 (+ start (length open)))))
               (unless end (return))
               (push (%xml-decode (subseq body (+ start (length open)) end)) out)
               (setf pos (+ end (length close)))))
    (nreverse out)))

(defmethod list-blobs ((s s3-store) bucket &key prefix)
  (let ((keys '())
        (tail nil)
        (token nil))
    (loop
      (let* ((params (append (list (cons "list-type" "2"))
                             (when prefix (list (cons "prefix" prefix)))
                             (when token (list (cons "continuation-token" token)))))
             (query (%canonical-query params))
             (body (%s3-request s bucket nil :get :query query))
             (text (if (stringp body) body (sb-ext:octets-to-string body :external-format :utf-8))))
        ;; Splice each page onto a TAIL POINTER. (APPEND KEYS PAGE) copies everything
        ;; accumulated so far on every page, so listing a bucket was quadratic in the
        ;; object count -- and SWEEP-ORPHANS is the caller, i.e. the one that meets the
        ;; big buckets by definition. NCONC is not the fix either; it walks KEYS just
        ;; the same. The page lists are freshly consed by %XML-VALUES, so splicing them
        ;; destructively is safe -- nothing else holds a reference.
        (let ((page (%xml-values text "Key")))
          (when page
            (if tail (setf (cdr tail) page) (setf keys page))
            (setf tail (last page))))
        (let ((truncated (first (%xml-values text "IsTruncated")))
              (next (first (%xml-values text "NextContinuationToken"))))
          ;; Paging is followed to the end rather than capped. A silent top-N here would
          ;; make SWEEP-ORPHANS delete only what it happened to see and report success.
          (if (and truncated (string-equal truncated "true") next)
              (setf token next)
              (return)))))
    keys))

;;; --- CORS (#770) -----------------------------------------------------------
;;;
;;; A browser upload to a bucket is a cross-origin PUT, so the bucket needs a CORS rule naming
;;; the app's origin. Without one the browser stops the request and the app sees a network
;;; error and nothing else, which is why CHECK-BUCKET-CORS exists.

(defun %base64 (octets)
  "OCTETS in standard base64 with padding (RFC 4648 section 4). S3's Content-MD5 needs it, and
this module declares no base64 dependency for one call."
  (let ((alphabet "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"))
    (with-output-to-string (out)
      (loop for i from 0 below (length octets) by 3
            for n = (- (length octets) i)
            for b0 = (aref octets i)
            for b1 = (if (> n 1) (aref octets (+ i 1)) 0)
            for b2 = (if (> n 2) (aref octets (+ i 2)) 0)
            for triple = (logior (ash b0 16) (ash b1 8) b2)
            do (write-char (char alphabet (ldb (byte 6 18) triple)) out)
               (write-char (char alphabet (ldb (byte 6 12) triple)) out)
               (write-char (if (> n 1) (char alphabet (ldb (byte 6 6) triple)) #\=) out)
               (write-char (if (> n 2) (char alphabet (ldb (byte 6 0) triple)) #\=) out)))))

(defun %xml-escape (string)
  (%replace-all (%replace-all (%replace-all (%replace-all (%replace-all string "&" "&amp;") "<" "&lt;")
                                            ">" "&gt;") "\"" "&quot;") "'" "&apos;"))

(defun %cors-xml (origins methods allowed-headers max-age-seconds &optional expose-headers)
  "The CORSConfiguration document for one rule."
  (with-output-to-string (out)
    (format out "<CORSConfiguration><CORSRule>")
    (dolist (o origins) (format out "<AllowedOrigin>~A</AllowedOrigin>" (%xml-escape o)))
    (dolist (m methods) (format out "<AllowedMethod>~A</AllowedMethod>" (%xml-escape m)))
    (dolist (h allowed-headers) (format out "<AllowedHeader>~A</AllowedHeader>" (%xml-escape h)))
    (dolist (h expose-headers) (format out "<ExposeHeader>~A</ExposeHeader>" (%xml-escape h)))
    (format out "<MaxAgeSeconds>~D</MaxAgeSeconds></CORSRule></CORSConfiguration>" max-age-seconds)))

(defmethod put-bucket-cors ((s s3-store) bucket &key origins (methods '("PUT"))
                                                      (allowed-headers '("Content-Type" "x-amz-acl"))
                                                      (max-age-seconds 3000) expose-headers)
  (let* ((body (%octets (%cors-xml origins methods allowed-headers max-age-seconds expose-headers)))
         (md5 (%base64 (ironclad:digest-sequence :md5 body))))
    ;; PutBucketCors requires Content-MD5 (or an x-amz-checksum header) over the body.
    (%s3-request s bucket nil :put :query "cors=" :content body :content-type "application/xml"
                                   :payload-hash (%sha256-hex body)
                                   :extra-headers (list (cons "content-md5" md5)))
    (log:info "bucket CORS rule set" :backend "s3" :bucket bucket :origins (length origins))
    t))

(defun %wildcard-match-p (pattern string &key case-insensitive)
  "Does STRING match PATTERN, where PATTERN may hold one `*' standing for any run of characters,
as S3 allows in AllowedOrigin and AllowedHeader?"
  (let* ((test (if case-insensitive #'char-equal #'char=))
         (star (position #\* pattern)))
    (if (null star)
        (and (= (length pattern) (length string)) (every test pattern string))
        (let ((head (subseq pattern 0 star))
              (tail (subseq pattern (1+ star))))
          (and (>= (length string) (+ (length head) (length tail)))
               (every test head (subseq string 0 (length head)))
               (every test tail (subseq string (- (length string) (length tail)))))))))

(defun %cors-rules (xml)
  "Each <CORSRule> in XML as a plist (:origins :methods :headers)."
  (loop for rule in (%xml-values xml "CORSRule")
        collect (list :origins (%xml-values rule "AllowedOrigin")
                      :methods (%xml-values rule "AllowedMethod")
                      :headers (%xml-values rule "AllowedHeader"))))

(defun %cors-verdict (rules origin method headers)
  "The CHECK-BUCKET-CORS answer for parsed RULES. Pure, so each verdict is tested directly."
  (flet ((origin-ok (r) (some (lambda (p) (%wildcard-match-p p origin)) (getf r :origins)))
         (method-ok (r) (member method (getf r :methods) :test #'string=))
         (headers-ok (r) (every (lambda (h) (some (lambda (p) (%wildcard-match-p p h :case-insensitive t))
                                                  (getf r :headers)))
                                headers)))
    (cond ((null rules) :no-cors-configuration)
          ((some (lambda (r) (and (origin-ok r) (method-ok r) (headers-ok r))) rules) :allowed)
          ((notany #'origin-ok rules) :origin-not-allowed)
          ((notany (lambda (r) (and (origin-ok r) (method-ok r))) rules) :method-not-allowed)
          (t :header-not-allowed))))

(defmethod check-bucket-cors ((s s3-store) bucket origin
                              &key (method "PUT")
                                   ;; The headers UPLOAD-URL's target carries on this store.
                                   (headers (cons "Content-Type" (mapcar #'car (%upload-acl-headers s)))))
  (let ((xml (handler-case
                 (let ((body (%s3-request s bucket nil :get :query "cors=")))
                   (if (stringp body) body (sb-ext:octets-to-string body :external-format :utf-8)))
               ;; A bucket with no CORS configuration answers 404 NoSuchCORSConfiguration,
               ;; which %S3-REQUEST reports as BLOB-NOT-FOUND.
               (blob-not-found () ""))))
    (%cors-verdict (%cors-rules xml) origin method headers)))

;;; --- multipart uploads (#770) ----------------------------------------------

(defun %body-text (body)
  (if (stringp body) body (sb-ext:octets-to-string body :external-format :utf-8)))

(defun %create-multipart-upload (s bucket key content-type &optional extra-headers)
  "CreateMultipartUpload for BUCKET/KEY, returning the upload id. EXTRA-HEADERS carry the object's
metadata and ACL when a multipart copy sets them (#804)."
  (let* ((text (%body-text (%s3-request s bucket key :post :query "uploads="
                                        :content (make-array 0 :element-type '(unsigned-byte 8))
                                        :content-type content-type
                                        :payload-hash (%sha256-hex "")
                                        :extra-headers extra-headers)))
         (upload-id (first (%xml-values text "UploadId"))))
    (unless upload-id
      (error 'blob-backend-error :bucket bucket :key key :detail "CreateMultipartUpload returned no UploadId"))
    upload-id))

(defmethod start-multipart-upload ((s s3-store) bucket key &key (content-type "application/octet-stream"))
  (let ((upload-id (%create-multipart-upload s bucket key content-type)))
    (log:info "multipart upload started" :backend "s3" :bucket bucket :key key)
    upload-id))

(defmethod multipart-part-url ((s s3-store) bucket key upload-id part-number &key expires-in content-length)
  ;; partNumber and uploadId are SIGNED query parameters, so this URL carries this part of this
  ;; upload and nothing else. As for UPLOAD-URL, the URL itself is never logged.
  (let ((url (%presigned-url s bucket key "PUT" expires-in
                             :headers (when content-length
                                        (list (cons "content-length" (princ-to-string content-length))))
                             :query-params (list (cons "partNumber" (princ-to-string part-number))
                                                 (cons "uploadId" upload-id)))))
    (log:debug "multipart part URL issued" :backend "s3" :bucket bucket :key key
                                           :part part-number :expires-in expires-in
                                           :content-length content-length)
    (make-upload-target url "PUT" nil expires-in content-length)))

(defun %complete-xml (parts)
  "The CompleteMultipartUpload document, parts in ascending order as S3 requires."
  (with-output-to-string (out)
    (format out "<CompleteMultipartUpload>")
    (dolist (p (sort (copy-list parts) #'< :key #'car))
      (format out "<Part><PartNumber>~D</PartNumber><ETag>~A</ETag></Part>" (car p) (%xml-escape (cdr p))))
    (format out "</CompleteMultipartUpload>")))

(defmethod complete-multipart-upload ((s s3-store) bucket key upload-id parts)
  (let* ((body (%octets (%complete-xml parts)))
         (text (%body-text (%s3-request s bucket key :post
                                        :query (%canonical-query (list (cons "uploadId" upload-id)))
                                        :content body :content-type "application/xml"
                                        :payload-hash (%sha256-hex body)))))
    ;; CompleteMultipartUpload can answer 200 and still fail, with an <Error> document as the body
    ;; (a part too small, a wrong ETag). A 200 is not success until the body says so.
    (when (search "<Error>" text)
      (error 'blob-backend-error :bucket bucket :key key :status 200
                                 :detail (first (%xml-values text "Code"))))
    (log:info "multipart upload completed" :backend "s3" :bucket bucket :key key :parts (length parts))
    t))

(defmethod abort-multipart-upload ((s s3-store) bucket key upload-id)
  (handler-case (progn (%s3-request s bucket key :delete
                                    :query (%canonical-query (list (cons "uploadId" upload-id))))
                       t)
    ;; NoSuchUpload: already completed or aborted, which is the outcome asked for.
    (blob-not-found () t)))

(defmethod list-multipart-parts ((s s3-store) bucket key upload-id)
  (let ((parts '()) (marker nil))
    (loop
      (let* ((text (%body-text (%s3-request s bucket key :get
                                            :query (%canonical-query
                                                    (append (list (cons "uploadId" upload-id))
                                                            (when marker (list (cons "part-number-marker" marker))))))))
             (truncated (first (%xml-values text "IsTruncated")))
             (next (first (%xml-values text "NextPartNumberMarker"))))
        (dolist (part (%xml-values text "Part"))
          (push (list (parse-integer (first (%xml-values part "PartNumber")))
                      (first (%xml-values part "ETag"))
                      (parse-integer (first (%xml-values part "Size"))))
                parts))
        (if (and truncated (string-equal truncated "true") next (not (equal next marker)))
            (setf marker next)
            (return))))
    (sort (nreverse parts) #'< :key #'first)))

;;; --- server-side copy (#804) ------------------------------------------------
;;;
;;; CopyObject up to 5 GiB, a multipart copy (UploadPartCopy) above it. Every request is
;;; conditional on the source's ETag as read at the start, so a source replaced between the app's
;;; verification and the copy, or partway through a multipart copy, fails with 412
;;; (BLOB-SOURCE-CHANGED) rather than copying, or mixing in, a different object.

(defvar *%copy-multipart-threshold* +max-single-put-bytes+
  "TEST-ONLY. A source larger than this many bytes is copied in parts. It is S3's CopyObject
limit; a test binds it lower to exercise the multipart path on a small object.")

(defvar *%copy-part-size* (* 512 1024 1024)
  "TEST-ONLY. The smallest part a multipart copy uses; parts grow so that no copy needs more
than 10000. S3 requires 5 MiB to 5 GiB per part. A test binds it lower, never below 5 MiB on a
real store.")

(defun %copy-source (bucket key)
  "The x-amz-copy-source value: /BUCKET/KEY, the key percent-encoded with its slashes kept."
  (format nil "/~A/~A" bucket (%uri-encode key :encode-slash nil)))

(defun %source-head (s bucket key)
  "The source's (values size etag content-type user-metadata checksum) from one HEAD request.
USER-METADATA is the app's x-amz-meta-* entries, without the store's own sha256."
  (multiple-value-bind (body status headers) (%s3-request s bucket key :head)
    (declare (ignore body status))
    (flet ((hdr (name) (gethash name headers)))
      (values (or (ignore-errors (parse-integer (or (hdr "content-length") "0"))) 0)
              (hdr "etag")
              (hdr "content-type")
              (let ((user '()))
                (maphash (lambda (name value)
                           (when (and (> (length name) 11)
                                      (string-equal "x-amz-meta-" name :end2 11)
                                      (not (string-equal name "x-amz-meta-sha256")))
                             (push (cons (subseq name 11) value) user)))
                         headers)
                (sort user #'string< :key #'car))
              (hdr "x-amz-meta-sha256")))))

(defun %object-headers (s user-metadata checksum)
  "The x-amz-meta-* and x-amz-acl headers an object is created with by a copy that sets them."
  (append (loop for (name . value) in user-metadata
                collect (cons (format nil "x-amz-meta-~A" (string-downcase name)) value))
          (when checksum (list (cons "x-amz-meta-sha256" checksum)))
          (%upload-acl-headers s)))

(defun %copy-request (s src-bucket src-key dst-bucket dst-key &rest args)
  "%S3-REQUEST for a CopyObject or UploadPartCopy into DST-BUCKET/DST-KEY, with its failures read
as a copy's: 412 is BLOB-SOURCE-CHANGED, 501 is BLOB-UNSUPPORTED, and a 404 names the source when
the source is gone (else the destination, whose bucket is then missing). A 200 whose body is an
<Error> document is a failure too. Returns the body as text."
  (let ((text (handler-case (%body-text (apply #'%s3-request s dst-bucket dst-key :put args))
                (blob-backend-error (e)
                  (case (blob-backend-error-status e)
                    (412 (error 'blob-source-changed :bucket src-bucket :key src-key))
                    (501 (error 'blob-unsupported
                                :bucket src-bucket :key src-key
                                :operation "server-side copy (copy through get-blob and put-blob)"))
                    (t (error e))))
                (blob-not-found ()
                  ;; %S3-REQUEST folds 403 into BLOB-NOT-FOUND. With the source still there, the
                  ;; copy was refused (missing GetObject or PutObject, a KMS denial) or the
                  ;; destination bucket is missing; reporting the destination as not found would
                  ;; read as "the upload vanished" to a quarantine flow.
                  (if (blob-exists-p s src-bucket src-key)
                      (error 'blob-backend-error
                             :bucket dst-bucket :key dst-key
                             :detail "copy refused (403) or destination bucket missing")
                      (error 'blob-not-found :bucket src-bucket :key src-key))))))
    ;; CopyObject and UploadPartCopy can answer 200 with an <Error> document as the body.
    (when (search "<Error>" text)
      (let ((code (first (%xml-values text "Code"))))
        (if (equal code "PreconditionFailed")
            (error 'blob-source-changed :bucket src-bucket :key src-key :status 200)
            (error 'blob-backend-error :bucket dst-bucket :key dst-key :status 200 :detail code))))
    text))

(defun %copy-part-ranges (size part-size)
  "The inclusive byte ranges (first . last) a multipart copy of SIZE bytes uses: parts of at least
PART-SIZE, grown so there are no more than 10000, the last one shorter."
  (let ((part (max part-size (ceiling size 10000))))
    (loop for first from 0 below size by part
          collect (cons first (1- (min size (+ first part)))))))

(defun %copy-single (s src-bucket src-key dst-bucket dst-key source replace
                     new-type new-user checksum)
  "CopyObject. COPY keeps the source's type, metadata and checksum as they are; REPLACE sends the
new ones, with the source's checksum sent again."
  (%copy-request s src-bucket src-key dst-bucket dst-key
                 :content (make-array 0 :element-type '(unsigned-byte 8))
                 :payload-hash (%sha256-hex "")
                 :content-type (when replace new-type)
                 :extra-headers
                 (append source
                         (list (cons "x-amz-metadata-directive" (if replace "REPLACE" "COPY")))
                         (if replace
                             (%object-headers s new-user checksum)
                             (%upload-acl-headers s)))))

(defun %copy-part (s src-bucket src-key dst-bucket dst-key source upload-id number range)
  "UploadPartCopy of the source's bytes RANGE, (first . last), as part NUMBER. Returns its ETag."
  (let ((text (%copy-request s src-bucket src-key dst-bucket dst-key
                             :content (make-array 0 :element-type '(unsigned-byte 8))
                             :payload-hash (%sha256-hex "")
                             :query (%canonical-query
                                     (list (cons "partNumber" (princ-to-string number))
                                           (cons "uploadId" upload-id)))
                             :extra-headers
                             (append source
                                     (list (cons "x-amz-copy-source-range"
                                                 (format nil "bytes=~D-~D"
                                                         (car range) (cdr range))))))))
    (first (%xml-values text "ETag"))))

(defun %copy-multipart (s src-bucket src-key dst-bucket dst-key source ranges
                        new-type new-user checksum)
  "A multipart copy of RANGES. It creates the object afresh, so it always sets the type,
metadata, checksum and ACL itself, and it aborts the upload on any failure, so no parts are left
behind to be billed."
  (let ((upload-id (%create-multipart-upload s dst-bucket dst-key new-type
                                             (%object-headers s new-user checksum)))
        (completed nil))
    (unwind-protect
         (let ((parts (loop for range in ranges
                            for number from 1
                            collect (cons number (%copy-part s src-bucket src-key dst-bucket dst-key
                                                             source upload-id number range)))))
           (complete-multipart-upload s dst-bucket dst-key upload-id parts)
           (setf completed t))
      (unless completed
        (ignore-errors (abort-multipart-upload s dst-bucket dst-key upload-id))))))

(defmethod copy-blob ((s s3-store) src-bucket src-key dst-bucket dst-key
                      &key content-type metadata if-match)
  (let ((same (%same-location-p src-bucket src-key dst-bucket dst-key)))
    (if (and same (not content-type) (not metadata))
        ;; Nothing to copy and nothing to change: one HEAD, which also reports a missing blob.
        (let ((meta (blob-metadata s src-bucket src-key)))
          (%check-if-match src-bucket src-key if-match (blob-meta-etag meta))
          meta)
        (multiple-value-bind (size etag src-type src-user checksum)
            (%source-head s src-bucket src-key)
          ;; Every copy request is conditional on the source's ETag, so a store that answers the
          ;; HEAD without one cannot be copied from safely; without this check the header would
          ;; read "NIL" and every copy would fail as BLOB-SOURCE-CHANGED.
          (unless (and etag (plusp (length etag)))
            (error 'blob-backend-error
                   :bucket src-bucket :key src-key
                   :detail "the source has no ETag, so the copy cannot be made conditional on it"))
          ;; The app's IF-MATCH is checked against the HEAD's ETag before anything is sent, and
          ;; every copy request is conditional on that same ETag, so the copy is of the checked
          ;; bytes.
          (%check-if-match src-bucket src-key if-match etag)
          (let* ((replace (or content-type metadata same))
                 (new-type (or content-type src-type "application/octet-stream"))
                 (new-user (or metadata src-user))
                 (source (list (cons "x-amz-copy-source" (%copy-source src-bucket src-key))
                               (cons "x-amz-copy-source-if-match" etag)))
                 (ranges (when (> size *%copy-multipart-threshold*)
                           (%copy-part-ranges size *%copy-part-size*))))
            (if ranges
                (%copy-multipart s src-bucket src-key dst-bucket dst-key source ranges
                                 new-type new-user checksum)
                (%copy-single s src-bucket src-key dst-bucket dst-key source replace
                              new-type new-user checksum))
            (log:info "blob copied" :backend "s3" :src-bucket src-bucket :dst-bucket dst-bucket
                                    :bytes size :mode (if ranges :multipart :single)
                                    :parts (if ranges (length ranges) 1)
                                    :metadata-directive (if replace :replace :copy))
            (blob-metadata s dst-bucket dst-key))))))
