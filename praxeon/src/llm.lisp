;;;; llm.lisp --- LLM provider protocol and an Anthropic implementation
;;;;
;;;; A provider is anything that can COMPLETE a conversation. The protocol is a
;;;; single generic function, COMPLETE, so additional providers -- other vendors,
;;;; a local model, or a future model grown inside Praxeon itself -- slot in
;;;; without touching the actor loop.
;;;;
;;;; The protocol speaks a *provider-neutral* vocabulary. A request carries
;;;; neutral MESSAGES and TOOL-SPECs; the answer comes back as a neutral
;;;; COMPLETION (text + requested TOOL-CALLs + a stop reason). Anthropic-specific
;;;; JSON lives only in the ANTHROPIC method below; the deliberate/act loop never
;;;; sees a vendor wire format, and neither will the next provider.

(cl:in-package #:praxeon/llm)

(defparameter *default-model* "claude-sonnet-5-5"
  "Default model id: Claude Sonnet 5.5, the current Sonnet model on Anthropic's models page
(read 2026-10-17, #764). For heavy agentic tool-use loops prefer a more capable model such as
\"claude-opus-5-5\".")

(defparameter *default-max-tokens* 8192
  "The output-token limit for a completion when the caller passes no :max-tokens. An agent turn
uses it when neither RUN-TURN's :max-tokens nor the agent's MAX-TOKENS slot is set, and reads it
when the turn starts, so a binding around RUN-TURN still applies.

The limit is a ceiling, not a charge: providers bill the output tokens a model generates, so a
higher limit costs nothing for a reply that stays short.

WHY 8,192 (#326). It was 1,024, which cut off ordinary agent work. Everything the model
generates counts against the limit: its text, the arguments of its tool calls (a long document
written through a tool is output), and, on a model that thinks before answering, its thinking.
The default model decides for itself whether to think when a request carries no thinking
setting, and this client sends none. A consuming app raised the limit to 8,192 after its tool
calls were cut off at 1,024. The models praxeon names as defaults accept 8,192:
claude-sonnet-5-5 (*DEFAULT-MODEL*) and claude-opus-5-5 allow up to 128,000 output tokens.
OPENAI-COMPATIBLE has no default model since #1455; for a model whose maximum is lower, pass
:max-tokens or bind this lower.

A reply that uses most of the limit takes correspondingly long to generate. Without streaming
this client reads a response only when it is complete, so a long reply can take longer than
*READ-TIMEOUT*; bind that higher too if it does. A streamed completion (*ON-TEXT*, #984) is read
as it arrives, so the timeout applies to the wait for each piece instead.")

(defparameter *connect-timeout* 10
  "Seconds to wait for the provider TCP/TLS connect before failing. A short bound:
a connect that doesn't complete quickly won't complete.")

(defparameter *read-timeout* 120
  "Seconds to wait for the provider *response* before failing. For a streamed completion
(*ON-TEXT*, #984) it is the wait for each piece of the response, not for the whole of it. Turns a stalled or
half-open connection into a surfaced error (caught by the loop and shown to the
user) instead of an infinite hang that leaves the agent 'thinking' forever. Bind
higher for slow reasoning models if a legitimate long turn ever trips it.")

;;; --------------------------------------------------------------------------
;;; Neutral messages and content parts
;;;
;;; A message is a plist (:role R :content C). CONTENT is either a plain string
;;; or a list of PARTs. A part is a plist tagged by :type -- :text, :tool-use,
;;; or :tool-result -- so one message shape carries ordinary turns, an
;;; assistant's tool requests, and the tool results fed back to it.
;;; --------------------------------------------------------------------------
(defun msg (role content)
  "A message plist. ROLE is \"user\" or \"assistant\"; CONTENT is a string or a
list of content parts."
  (list :role role :content content))

(defun role (m) (getf m :role))
(defun content (m) (getf m :content))

(defun text-part (text &key cache)
  "A neutral text content part. CACHE marks this part as the END of a cacheable
prefix -- see `cache-boundary-p' and the commentary below."
  (if cache
      (list :type :text :text text :cache t)
      (list :type :text :text text)))

;;; --- the cacheable prefix (pre-publication issue 401) ------------------------------------------
;;;
;;; A chat turn resends the whole conversation, so an N-turn conversation costs O(N^2) in
;;; input tokens, and the repeating part -- system prompt, per-user context, every turn but
;;; the last -- is byte-identical every time. Providers that cache a prefix charge roughly a
;;; tenth for a cache read. Measured in a consuming app: a trivial one-line question cost 574
;;; input tokens against an EMPTY history, essentially all of it prefix.
;;;
;;; THE MARKER IS A PROPERTY OF A PART, NOT AN INDEX, and that is the load-bearing choice.
;;; `:cache t' on a part means "the cacheable prefix ends here, inclusive" -- the same
;;; semantics Anthropic's cache_control block carries, so the translation is 1:1 rather than
;;; an interpretation.
;;;
;;; An index or a message count would have been simpler and is wrong for one reason: history
;;; trimming (pre-publication issue 402). A budget that drops an early message SILENTLY MOVES what an index points
;;; at, so a breakpoint meant for the end of the system context ends up mid-conversation and
;;; costs full price on every turn while looking exactly like one that works. A marker
;;; attached to the data cannot be relocated by trimming: either the marked part is still
;;; there, or it was dropped and there is no breakpoint at all -- which the cache counts on
;;; the completion make visible.
;;;
;;; WHICH CONSTRAINS pre-publication issue 402 RATHER THAN THE REVERSE. A cached prefix is only a saving while its
;;; bytes do not change, so a budget that trims from the FRONT defeats caching completely:
;;; every turn writes a new cache entry at 1.25x and reads none. The two features are the
;;; same decision from opposite ends. Whatever pre-publication issue 402 does, the marked prefix has to be PINNED
;;; -- trimming happens after it, never through it.
;;;
;;; FAILING QUIET is requirement 3 and it is the reason this is a hint rather than a request
;;; parameter: a provider with no prefix cache ignores `:cache' entirely and the call still
;;; succeeds. What tells you whether it worked is not an error but
;;; COMPLETION-CACHE-READ-TOKENS, which is NIL on a provider that does not report it and 0 on
;;; one that does and missed.

(defun cache-boundary-p (part)
  "True when PART marks the end of a cacheable prefix (pre-publication issue 401)."
  (and (getf part :cache) t))

(defun tool-use-part (id name input &optional extra-content provider-items)
  "A neutral part recording that the assistant invoked NAME (call id ID) with
INPUT, the structured arguments. EXTRA-CONTENT, when given, is the call's extra_content as the
server sent it (TOOL-CALL-EXTRA-CONTENT), kept as :EXTRA-CONTENT so the OpenAI-compatible
adapter can send it back (#1368). An app that stores a history and reads it back must keep that
key, or the next request to such a server goes without it."
  (append (list :type :tool-use :id id :name name :input input)
          (when extra-content (list :extra-content extra-content))
          ;; #1373: OPENAI-RESPONSES's raw output items for the call, kept as
          ;; :PROVIDER-ITEMS and sent back unchanged.
          (when provider-items (list :provider-items provider-items))))

(defun tool-result-part (tool-use-id content &optional is-error labels)
  "A neutral part carrying the RESULT of the call TOOL-USE-ID back to the model.
CONTENT is a string; IS-ERROR marks a failed application. LABELS, a list of strings, says what kind of
data CONTENT is, for an agent's data policy (ACTOR:LABELLED-RESULT). They are kept in the part, so they
stay with the history, and no provider is sent them."
  (list* :type :tool-result :tool-use-id tool-use-id :content content
         :is-error is-error
         (and labels (list :labels labels))))

;;; --- an image the model is shown (#995) ------------------------------------------------
;;;
;;; An image part is (:type :image :media-type MT :data OCTETS), or (:type :image :url URL) for a
;;; provider that fetches it. It is checked when it is made, so a part that exists is one a
;;; provider can be sent: the bytes are PNG, JPEG, GIF or WebP, read from the bytes themselves
;;; rather than trusted from the caller, and within *MAX-IMAGE-PART-BYTES*. A provider without
;;; vision input refuses a request that carries one before anything is sent
;;; (CHECK-IMAGE-INPUT), and never drops it.
;;;
;;; THE BYTES STAY IN THE MESSAGE AND GO NOWHERE ELSE. An image part in an agent's history is
;;; sent again with every turn, as the conversation is; that is how a model keeps seeing it.
;;; Everything that turns parts into text -- the observer's distillation, the replay of observed
;;; messages, the studio, the token estimate -- sees IMAGE-PART-DESCRIPTION, which says the
;;; media type and size and nothing of the content, so no image reaches memory or a provider
;;; chosen for distillation.

(defvar *max-image-part-bytes* 3932160
  "The largest image, in bytes before encoding, IMAGE-PART accepts: 3932160, which is 5 MiB x 3/4.
Anthropic's limit of 5 MB applies to the base64-encoded image, and base64 makes 4 bytes of every
3, so a raw image at this size encodes to 5 MiB and no more. OpenAI's limit is larger, so a part
within this one can go to either provider (#995, review of #1018).")

(defvar *image-part-tokens* 1600
  "The tokens one image part is estimated at, for budgets and the prompt breakdown, before the
provider reports the real count. Anthropic documents about width x height / 750 tokens, capped
near 1600 for an image it does not shrink; the bytes say nothing useful about it, so the
estimate is this constant rather than a size divided by *CHARS-PER-TOKEN*.")

(defparameter +max-image-url-length+ 2048 "The longest URL IMAGE-PART accepts.")

(defun %sniff-image-type (octets)
  "The media type OCTETS begin with: image/png, image/jpeg, image/gif or image/webp, or NIL."
  (flet ((starts (&rest bytes)
           (and (>= (length octets) (length bytes))
                (loop for b in bytes for i from 0
                      always (or (null b) (= b (aref octets i)))))))
    (cond ((starts #x89 #x50 #x4E #x47 #x0D #x0A #x1A #x0A) "image/png")
          ((starts #xFF #xD8 #xFF) "image/jpeg")
          ((or (starts #x47 #x49 #x46 #x38 #x37 #x61) (starts #x47 #x49 #x46 #x38 #x39 #x61))
           "image/gif")                 ; GIF87a or GIF89a, the two versions there are
          ((starts #x52 #x49 #x46 #x46 nil nil nil nil #x57 #x45 #x42 #x50) "image/webp")
          (t nil))))

(defun %image-refuse (limit control &rest args)
  (error 'praxeon/conditions:image-part-invalid
         :detail (apply #'format nil control args) :limit limit))

(defun image-part (source &key media-type cache)
  "A neutral image content part: a picture shown to the model (#995).

SOURCE is the image's bytes, a vector of (UNSIGNED-BYTE 8), or an https URL for a provider that
fetches images itself. Bytes must be PNG, JPEG, GIF or WebP, which is read from the bytes; a
MEDIA-TYPE, when given, must agree with them. At most *MAX-IMAGE-PART-BYTES* before encoding,
3932160 by default, so the base64 a provider is sent stays within Anthropic's 5 MB. The part
holds its own copy of the bytes, so changing SOURCE afterwards does not change what was checked.
A URL must be https and at most 2048 characters. Anything else signals IMAGE-PART-INVALID, which names the
limit. CACHE marks the end of a cacheable prefix, as for TEXT-PART.

An image can go only in a user message; a provider without vision input refuses the request
(CHECK-IMAGE-INPUT)."
  (let ((part
          (cond
            ((stringp source)
             (unless (and (<= (length source) +max-image-url-length+)
                          (> (length source) 8)
                          (string-equal "https://" source :end2 8))
               (%image-refuse (format nil "an https URL of at most ~D characters"
                                      +max-image-url-length+)
                              "an image URL must be https and at most ~D characters; this one is ~D characters"
                              +max-image-url-length+ (length source)))
             (list :type :image :url source))
            ((typep source '(vector (unsigned-byte 8)))
             (let ((n (length source)))
               (when (zerop n) (%image-refuse nil "the image is empty"))
               (when (> n *max-image-part-bytes*)
                 (%image-refuse (format nil "~D bytes before encoding (*MAX-IMAGE-PART-BYTES*), so that the base64 a provider is sent stays within 5 MB"
                                        *max-image-part-bytes*)
                                "the image is ~D bytes" n))
               (let ((sniffed (%sniff-image-type source)))
                 (unless sniffed
                   (%image-refuse "PNG, JPEG, GIF or WebP"
                                  "the bytes are not a PNG, JPEG, GIF or WebP image"))
                 (when (and media-type (not (string-equal media-type sniffed)))
                   (%image-refuse sniffed "the media type given, ~A, does not match the bytes"
                                  (praxeon/conditions:value-shape media-type)))
                 ;; A copy, always: COERCE returns SOURCE itself when it is already a simple
                 ;; octet vector, and a caller could then change the bytes after the check.
                 (let ((copy (make-array n :element-type '(unsigned-byte 8))))
                   (replace copy source)
                   (list :type :image :media-type sniffed :data copy)))))
            (t (%image-refuse nil "an image's source must be its bytes or an https URL, not ~A"
                              (praxeon/conditions:value-shape source))))))
    (if cache (append part '(:cache t)) part)))

(defun image-part-p (part)
  "True when PART is an image part."
  (eq (getf part :type) :image))

(defun image-part-description (part)
  "What an image part is, as text that holds none of it: \"[image: image/png, 48213 bytes]\", or
\"[image: from a URL]\". Used wherever parts become text (the observer, replay, the studio), so
the image itself goes nowhere but a provider with vision input."
  (if (getf part :url)
      "[image: from a URL]"
      (format nil "[image: ~A, ~D bytes]" (getf part :media-type) (length (getf part :data)))))

(defun %base64 (octets)
  "OCTETS as standard base64 with padding, the encoding both providers' image fields take."
  (let* ((alphabet "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/")
         (n (length octets))
         (out (make-string (* 4 (ceiling n 3)))))
    (loop for i from 0 below n by 3
          for j from 0 by 4
          do (let* ((b0 (aref octets i))
                    (b1 (if (< (+ i 1) n) (aref octets (+ i 1)) 0))
                    (b2 (if (< (+ i 2) n) (aref octets (+ i 2)) 0))
                    (word (logior (ash b0 16) (ash b1 8) b2)))
               (setf (char out j) (char alphabet (ldb (byte 6 18) word))
                     (char out (+ j 1)) (char alphabet (ldb (byte 6 12) word))
                     (char out (+ j 2)) (if (< (+ i 1) n) (char alphabet (ldb (byte 6 6) word)) #\=)
                     (char out (+ j 3)) (if (< (+ i 2) n) (char alphabet (ldb (byte 6 0) word)) #\=))))
    out))

;;; --------------------------------------------------------------------------
;;; Neutral tools and completions
;;; --------------------------------------------------------------------------
(defstruct (tool-spec (:constructor make-tool-spec))
  "A tool advertised to a provider: NAME, human DESCRIPTION, and a JSON-schema
value (a jzon-serializable hash-table, or NIL) describing its arguments."
  (name "" :type string)
  (description "" :type string)
  (schema nil)
  ;; CACHE marks this spec as the end of a cacheable prefix (pre-publication issue 401). Tools sit before the
  ;; system prompt in a provider's prefix ordering, so a breakpoint here caches the tool
  ;; definitions alone -- worth it when the tool set is large and stable and the system
  ;; prompt is not.
  (cache nil)
  ;; VALIDATORS are functions of the returned arguments, each returning NIL when the
  ;; arguments are acceptable or a string describing what is wrong (pre-publication issue 416).
  ;;
  ;; THE FRAMEWORK HOLDS THE MECHANISM AND THE CALLER HOLDS THE VALUES. Length limits and
  ;; required wording are facts about someone else's platform: they differ by destination
  ;; and they change without telling us. A table of those limits in praxeon would be stale
  ;; the week after it was written, and wrong in a way the caller cannot override. So the
  ;; caller passes the predicate and praxeon runs it before returning a result.
  (validators nil :type list)
  ;; CHECK: how much of SCHEMA a returned record must fit (#987). :ALL is everything
  ;; VALIDATE-AGAINST-SCHEMA reads, at every level. :TOP-LEVEL is the required properties and the
  ;; types of the top level's properties, for a caller that keeps the good items of an array and
  ;; drops the bad ones: with :ALL one bad item refuses the whole record.
  (check :all :type (member :all :top-level)))

(defstruct (tool-call (:constructor make-tool-call))
  "A tool invocation the model requested: a call ID, the tool NAME, and the
parsed ARGUMENTS. EXTRA-CONTENT is the call's extra_content object, as parsed JSON, when an
OpenAI-compatible server sent one, and NIL otherwise. praxeon does not read it; it is sent back
unchanged with the call on every later request, because a server can require that. Google's
endpoint puts the model's thought signature there and answers 400 to a call without it (#1368).
PROVIDER-ITEMS is, for OPENAI-RESPONSES, the raw output items this call came with: the reasoning
items before it and its function_call item, sent back unchanged in place of the call (#1373)."
  (id "" :type string)
  (name "" :type string)
  (arguments nil)
  (extra-content nil)
  ;; #1373: the Responses API's raw output items for this call, sent back unchanged.
  (provider-items nil))

(defstruct (completion (:constructor make-completion))
  "The neutral result of a completion: any TEXT the model emitted, the
TOOL-CALLS it requested, a STOP-REASON keyword
\(:end :tool-use :max-tokens :refusal :stop :other), and optional token usage
(INPUT-TOKENS / OUTPUT-TOKENS, NIL when the provider didn't report it -- a neutral
concept: Anthropic input/output_tokens, OpenAI prompt/completion_tokens)."
  (text "" :type string)
  (tool-calls '() :type list)
  (stop-reason :end :type keyword)
  (input-tokens nil)
  (output-tokens nil)
  ;; Prefix-cache accounting (pre-publication issue 401). NIL and 0 are DIFFERENT ANSWERS and the distinction is
  ;; the whole point: NIL means the provider did not report it, 0 means it reported a miss.
  ;; Collapsing them would make a misplaced breakpoint indistinguishable from a provider
  ;; that has no cache -- and a breakpoint one message too late costs full price on every
  ;; turn while looking exactly like one that works. Without these two numbers the feature
  ;; is unfalsifiable from the caller's side: the bill changes and nothing says why.
  (cache-read-tokens nil)
  (cache-write-tokens nil))

;;; --------------------------------------------------------------------------
;;; Protocol
;;; --------------------------------------------------------------------------
(defclass provider () ()
  (:documentation "Abstract base for anything that can complete a conversation."))

(defgeneric complete (provider messages &key system tools max-tokens temperature tool-choice)
  (:documentation "Return a COMPLETION for MESSAGES. SYSTEM is an optional system
prompt; TOOLS is a list of TOOL-SPECs the model may call. Implementations should
signal PRAXEON/CONDITIONS:DELIBERATION-FAILURE (or a subtype) on unrecoverable
error.

TOOL-CHOICE says how the model may use TOOLS, in neutral terms each backend
translates:

  :auto          the model decides. The default, and today's behaviour.
  :none          the model must not call a tool.
  (:tool NAME)   the model must call the tool called NAME.

A provider that cannot honour a forced choice must SIGNAL rather than fall back to
:auto. A silent downgrade returns prose to a caller that is about to treat it as a
record, and nothing downstream can tell the difference until the data is stored."))

;;; --------------------------------------------------------------------------
;;; Where a provider sends its requests (#1034)
;;; --------------------------------------------------------------------------
;;;
;;; An app that must keep a request on this machine checks where the request will go. It asks
;;; PROVIDER-ENDPOINT, which every provider here answers from the same setting its requests are
;;; built from, so the answer cannot differ from the address the request uses. The egress hook
;;; (#988) is to be given the same value, so an app's check and the hook agree.

(defgeneric provider-stay-local (provider)
  (:documentation "True when every request PROVIDER sends must stay on this machine (#1293). Set
with :STAY-LOCAL T when the provider is made; the default is NIL, and a provider class without
the setting answers NIL.

Each request is then sent with aion/http-client's :STAY-LOCAL (#1212): it uses no proxy, it is
refused before anything connects when the endpoint's host is not loopback by
AION/HTTP-CLIENT:LOOPBACK-HOST-P, and a redirect to a host that is not loopback is refused
instead of followed. A refusal is signalled as AION/HTTP-CLIENT:STAY-LOCAL-REFUSED, NOT WRAPPED
IN PROVIDER-REQUEST-FAILED: it means the configuration was broken, not that the provider failed,
so code that retries or falls back to another provider on a provider failure does not do either
on it. Falling back to a remote provider would send the request where the setting forbids.

A PROVIDER WHOSE ENDPOINT IS LOOPBACK STAYS LOCAL WHATEVER THIS SAYS (#1341). Its requests are
made with LOCAL-REQUEST-ARGUMENTS, which gives :STAY-LOCAL T and :FOLLOW-REDIRECTS 0 to a request
to a loopback host, so it uses no proxy and follows no redirect, even one to another loopback
port. This setting still matters for an endpoint that is not loopback: with it, a request there
is refused.")
  (:method ((provider t)) nil))

(defstruct (endpoint (:constructor %make-endpoint (scheme host port)))
  "Where a provider's requests go: SCHEME (\"http\" or \"https\", lowercase), HOST (lowercase,
an IPv6 address without its brackets) and PORT (an integer, the scheme's default when the URL
names none)."
  (scheme "" :type string)
  (host "" :type string)
  (port 0 :type (integer 1 65535)))

(defun parse-endpoint (url &optional (what "the URL"))
  "The ENDPOINT of URL, an http or https URL such as a provider's base URL. Signals an error when
URL is not one, has no host, or names a port that is not a whole number from 1 to 65535. It also
signals for an authority that HTTP clients read in different ways: one that contains a
backslash, whitespace, a control character or more than one @, or a host outside brackets that
contains [, ] or a colon: an IPv6 address must be in brackets, because \"http://::1:/\" has the host
::1 when split at its last colon, and after AION/HTTP-CLIENT:FETCH-PUBLIC has written it out again
it is read as the host \":\" and the port 1. The host has to be the one AION/HTTP-CLIENT:URL-HOST
reads too, because that is the host a request connects to. Some clients treat a backslash as the start of the path, so
\"http://evil.com\\@127.0.0.1/\" goes to evil.com there, while reading the text after the @ as
the host would call it a loopback address.

The error's text is WHAT, which says which URL this is, and the reason. It never holds any of the
URL: a malformed one may carry a password or a key anywhere, or be a key given in the URL's place."
  (flet ((refuse (why)
           (error "praxeon/llm: ~A is not an http or https URL with a host: ~A." what why)))
    (unless (stringp url) (refuse "it is not a string"))
    (let* ((sep (or (search "://" url) (refuse "it has no scheme")))
           (scheme (string-downcase (subseq url 0 sep)))
           (start (+ sep 3))
           (end (or (position-if (lambda (c) (find c "/?#")) url :start start) (length url)))
           (whole (subseq url start end))
           ;; Userinfo, if any, ends at the last @ of the authority.
           (authority (let ((at (position #\@ url :start start :end end :from-end t)))
                        (subseq url (if at (1+ at) start) end)))
           (default (cond ((string= scheme "http") 80)
                          ((string= scheme "https") 443)
                          (t (refuse "its scheme is not http or https")))))
      (when (find-if (lambda (c) (or (char= c #\\) (<= (char-code c) 32) (= (char-code c) 127)))
                     whole)
        (refuse "its authority contains a backslash, whitespace or a control character"))
      (when (> (count #\@ whole) 1)
        (refuse "its authority contains more than one @"))
      (multiple-value-bind (host port-text)
          (if (and (plusp (length authority)) (char= #\[ (char authority 0)))
              (let ((close (or (position #\] authority) (refuse "an IPv6 address has no ]"))))
                (values (subseq authority 1 close)
                        (let ((rest (subseq authority (1+ close))))
                          (cond ((string= rest "") nil)
                                ((char= #\: (char rest 0)) (subseq rest 1))
                                (t (refuse "text follows the IPv6 address"))))))
              (let ((colon (position #\: authority :from-end t)))
                (when (find-if (lambda (c) (find c "[]")) authority)
                  (refuse "a host outside brackets contains [ or ]"))
                (when (and colon (< (position #\: authority) colon))
                  (refuse "an IPv6 address has to be in brackets"))
                (if colon
                    (values (subseq authority 0 colon) (subseq authority (1+ colon)))
                    (values authority nil))))
        (when (string= host "") (refuse "it has no host"))
        (when (or (find #\[ host) (find #\] host))
          (refuse "its host contains [ or ]"))
        (unless (equalp host (http:url-host url))
          (refuse "the HTTP client reads another host in it"))
        (let ((port (cond ((or (null port-text) (string= port-text "")) default)
                          ((and (<= (length port-text) 5) (every #'digit-char-p port-text)
                                (<= 1 (parse-integer port-text) 65535))
                           (parse-integer port-text))
                          (t (refuse "its port is not a number from 1 to 65535")))))
          (%make-endpoint scheme (string-downcase host) port))))))

(defgeneric provider-endpoint (provider)
  (:documentation "The ENDPOINT PROVIDER's requests go to, read from the same setting the request
URL is built from, with defaults applied: an anthropic, openai-compatible, embedding, reranker or
image provider. NIL when where it sends is not known: a provider that runs in this process, or
a provider class that defines no method. A caller deciding whether a request stays on this
machine treats NIL as not on this machine.")
  (:method ((provider t)) nil))

(defgeneric provider-url (provider)
  (:documentation "Two values: the base URL PROVIDER's requests are built from, as text or NIL, and
whether PROVIDER sends over HTTP at all. A provider that runs in this process answers NIL and NIL.
A provider that sends over HTTP answers T as the second value even when its URL is NIL, so a
missing URL is refused while PRAXEON_OFFLINE is on instead of being taken for a provider with no
endpoint (#1459, #1500's review). Used to check the URL before it is parsed, so a URL that does
not parse is refused rather than skipped.")
  (:method ((provider t)) (values nil nil)))

(defun endpoint-loopback-p (endpoint)
  "True when ENDPOINT's host is this machine by its spelling: localhost, an address in
127.0.0.0/8, ::1, or an IPv4-mapped loopback address such as ::ffff:127.0.0.1. A 6to4 or NAT64
address that carries 127.0.0.1, such as 2002:7f00:1:: or 64:ff9b::7f00:1, is NIL, because its
traffic goes through a relay or gateway and leaves the machine (#1211). So is a dotted quad with
a leading zero, which a resolver may read differently. Decided from the text, with no DNS
lookup, so another name that resolves to a loopback address is answered NIL. NIL for NIL.

The rule is aion/http-client's LOOPBACK-HOST-P, the one a request made with :STAY-LOCAL is held
to, so the two cannot disagree about which hosts are this machine."
  (and endpoint (http:loopback-host-p (endpoint-host endpoint)) t))

(defgeneric provider-on-this-machine-p (provider)
  (:documentation "True when the model PROVIDER calls runs on this machine, so that what is sent to it
stays here. An app's data policy reads it (ADR-0004). NIL, the default, when that is not known.

An OpenAI-compatible provider answers from its settings, with no request: its base URL is a loopback
address (ENDPOINT-LOOPBACK-P), and, for Ollama, its model's name is not that of a model Ollama runs in
its cloud. A server on this machine that forwards requests elsewhere cannot be told from one that does
not. OLLAMA-MODEL-LOCATION asks an Ollama server where a model runs.")
  (:method ((provider t)) nil))

(defgeneric supports-tool-choice-p (provider)
  (:documentation "True when PROVIDER can honour a TOOL-CHOICE other than :auto.

Defaults to NIL so a provider that has not said it can do this is refused rather than
silently downgraded. A new backend opts in by defining this, which is a decision someone
makes rather than a default they inherit.")
  (:method ((p provider)) nil))

(defgeneric honours-tool-choice-none-p (provider)
  (:documentation "True when PROVIDER, sent tools with the tool choice :NONE, keeps the model from
calling one (#1318). The actor's wrap-up step relies on this to keep the tools in the request.

A provider that accepts a tool choice does not always apply it, so this is a separate question
from SUPPORTS-TOOL-CHOICE-P. The default is that answer, and a backend that honours a forced
choice but not :NONE says so by defining this. Ollama applies neither, so it answers NIL to
both (#1323).")
  (:method ((p provider)) (supports-tool-choice-p p)))

(defgeneric supports-response-format-p (provider)
  (:documentation "True when PROVIDER can be asked, through COMPLETE-WITH-SCHEMA, for a reply whose
text is a JSON object in a given schema, using the provider's own structured-output setting
rather than a forced tool call (#680).

GENERATE-STRUCTURED uses this only for a provider that cannot force a tool call. Defaults to NIL
for the same reason as SUPPORTS-TOOL-CHOICE-P: a backend opts in by defining it.")
  (:method ((p provider)) nil))

(defgeneric response-format-schema-problem (provider schema)
  (:documentation "Why PROVIDER cannot be sent SCHEMA as response_format, as a string, or NIL when it
can. GENERATE-STRUCTURED (praxeon/structured) calls this before the first request on the
response_format path and signals UNSENDABLE-SCHEMA with the answer (#680). The default is NIL: a
provider that opts in to SUPPORTS-RESPONSE-FORMAT-P and refuses some schemas says which by
defining this.")
  (:method (provider schema)
    (declare (ignore provider schema))
    nil))

(defgeneric complete-with-schema (provider messages spec &key system max-tokens temperature)
  (:documentation "Return a COMPLETION for MESSAGES whose text the provider was asked to make a
JSON object matching SPEC's schema (a TOOL-SPEC; its name and description go with the schema).
No tools are offered. The text is returned as the provider sent it: checking it against the
schema is the caller's job, as GENERATE-STRUCTURED does (#680).

Only a provider whose SUPPORTS-RESPONSE-FORMAT-P is true implements this. The default method
signals DELIBERATION-FAILURE before anything is sent. Its detail names SPEC, so a developer can
tell which call reached a provider without response_format; the name is the app's own
identifier, not a value from a provider or a user.")
  (:method ((p provider) messages spec &key system max-tokens temperature)
    (declare (ignore messages system max-tokens temperature))
    (error 'praxeon/conditions:deliberation-failure
           :detail (format nil "~A cannot be asked for a reply in the schema of ~S"
                           (type-of p) (tool-spec-name spec)))))

(defun check-tool-choice (provider tool-choice)
  "Signal unless PROVIDER can honour TOOL-CHOICE. Returns the choice. :NONE is allowed when
HONOURS-TOOL-CHOICE-NONE-P is true, even where a forced choice is not: Anthropic's newest models
take :NONE and refuse a forced call (#1370)."
  (unless (or (null tool-choice) (eq tool-choice :auto)
              (and (eq tool-choice :none) (honours-tool-choice-none-p provider))
              (supports-tool-choice-p provider))
    (error 'praxeon/conditions:tool-choice-unsupported
           :provider (string (type-of provider))
           :requested tool-choice))
  tool-choice)

(defgeneric supports-image-input-p (provider)
  (:documentation "True when PROVIDER, with its configured model, can be shown an image part (#995).

Defaults to NIL, as SUPPORTS-TOOL-CHOICE-P does, so a backend that has not said it takes images
refuses a request that carries one instead of dropping the image. Anthropic's models all take
images. An OPENAI-COMPATIBLE provider says so per instance, :IMAGE-INPUT, because the same
backend serves models with and without vision: true by default for openai and openrouter,
false for ollama, llama-cpp and meta, whose default models have none. OPENAI-RESPONSES does not
map an image part yet, so it keeps the default and refuses one.")
  (:method ((p provider)) nil))

(defun %image-parts-in (content)
  (and (listp content) (remove-if-not #'image-part-p content)))

(defun check-image-input (provider messages &optional system)
  "Signal IMAGE-INPUT-UNSUPPORTED, before anything is sent, when MESSAGES or SYSTEM carry an image
part that PROVIDER cannot be sent: PROVIDER has no vision input (SUPPORTS-IMAGE-INPUT-P), or the
image is in the system prompt or an assistant message, where no provider takes one. Returns
MESSAGES. COMPLETE's :AROUND calls this for every provider, so a backend cannot forget to."
  (flet ((refuse (detail)
           (error 'praxeon/conditions:image-input-unsupported
                  :provider (string (type-of provider)) :model (model-of provider)
                  :detail detail)))
    (when (%image-parts-in system)
      (refuse "an image in the system prompt, where no provider takes one; put it in a user message"))
    (let ((images 0))
      (dolist (m messages)
        (let ((n (length (%image-parts-in (content m)))))
          (when (and (plusp n) (not (equal (role m) "user")))
            (refuse (format nil "an image in a message whose role is ~A; only a user message can carry one"
                            (praxeon/conditions:value-shape (role m)))))
          (incf images n)))
      (when (and (plusp images) (not (supports-image-input-p provider)))
        (refuse (format nil "~D image part~:P" images)))))
  messages)

(defun %valid-tool-choice-p (tool-choice)
  (or (null tool-choice)
      (member tool-choice '(:auto :none))
      (and (consp tool-choice) (eq (first tool-choice) :tool)
           (stringp (second tool-choice)))))

;;; Observability for every provider, present and future: an :around on the protocol
;;; itself rather than a log call inside each backend, so a new provider is instrumented
;;; the moment it specializes COMPLETE and nobody has to remember to add logging.
;;;
;;; What is logged is deliberately COUNTS AND METADATA ONLY -- never the messages, the
;;; system prompt, or the completion text. Prompts carry whatever the user typed and
;;; whatever context was retrieved for them; that is exactly the data that must not be
;;; copied into a log aggregator. Sizes, model, stop reason, token usage and latency are
;;; what you need to diagnose a slow or expensive call, and none of them leak content.
;;; --------------------------------------------------------------------------
;;; Vendor-specific fields in a request body (#1172)
;;;
;;; Some settings exist for one vendor only: OpenAI's store, or OpenRouter's provider routing,
;;; which can restrict a request to upstream providers that do not collect data. A provider
;;; adds such fields to the JSON body it sends, from two places: its own :EXTRA-BODY, given when
;;; it is made or read from PRAXEON_<IMPL>_EXTRA_BODY, and *EXTRA-BODY*, bound around the calls
;;; that need it. A field in *EXTRA-BODY* replaces the provider's field of the same name.
;;;
;;; Fields are a JSON object, given as a string of JSON or as an EQUAL hash-table with string
;;; keys, whose values COM.INUOE.JZON can write. A field that the provider builds itself, such
;;; as model or messages, is refused, because it is set through COMPLETE's own arguments. A
;;; provider that cannot add fields signals EXTRA-BODY-UNSUPPORTED rather than dropping them.
;;; --------------------------------------------------------------------------

(defvar *extra-body* nil
  "NIL, or fields to add to the JSON body of each request COMPLETE sends (#1172): a string
holding a JSON object, or an EQUAL hash-table with string keys. For example, to ask OpenAI not to
store a request,
  (let ((praxeon/llm:*extra-body* \"{\\\"store\\\": false}\")) (praxeon/llm:complete p messages))
A field here replaces the provider's own PROVIDER-EXTRA-BODY field of the same name. A field the
provider builds itself signals PRAXEON/CONDITIONS:INVALID-EXTRA-BODY. On a provider whose
SUPPORTS-EXTRA-BODY-P is false, COMPLETE signals PRAXEON/CONDITIONS:EXTRA-BODY-UNSUPPORTED
before sending anything.

A child thread made through aion/dynamic inherits it, so the calls of an agent's parallel
children carry the same fields. This is a variable, not a key on COMPLETE, for the reason given
under *RETRY*.")

(aion/dynamic:register-inheritable '*extra-body*)

(defgeneric supports-extra-body-p (provider)
  (:documentation "True when PROVIDER adds *EXTRA-BODY* and PROVIDER-EXTRA-BODY to the requests
it sends (#1172). ANTHROPIC and OPENAI-COMPATIBLE do; a provider class that does not say answers
NIL, and COMPLETE then refuses a call made with *EXTRA-BODY* set.")
  (:method ((provider t)) nil))

(defgeneric provider-extra-body (provider)
  (:documentation "The fields PROVIDER adds to every request body, as an EQUAL hash-table, or NIL
(#1172). Set with :EXTRA-BODY when the provider is made, or from PRAXEON_<IMPL>_EXTRA_BODY.")
  (:method ((provider t)) nil))

(defun %invalid-extra-body (source control &rest arguments)
  (error 'praxeon/conditions:invalid-extra-body
         :source source :reason (apply #'format nil control arguments)))

(defun %extra-body-table (value source)
  "VALUE, extra request fields as a string of JSON or a hash-table, as a new EQUAL hash-table,
or NIL when VALUE is NIL or has no fields. SOURCE names where VALUE came from, for the error.
Signals INVALID-EXTRA-BODY when VALUE is not a JSON object with string keys. The error never
quotes VALUE."
  (let ((table
          (typecase value
            (null nil)
            (string
             (let ((parsed (handler-case (jzon:parse value)
                             (error () (%invalid-extra-body source "it is not valid JSON")))))
               (unless (hash-table-p parsed)
                 (%invalid-extra-body source "it is JSON, but not an object"))
               parsed))
            (hash-table value)
            (t (%invalid-extra-body source "it is ~A, not a string of JSON or a hash-table"
                                    (praxeon/conditions:value-shape value))))))
    (when (and table (plusp (hash-table-count table)))
      (let ((copy (make-hash-table :test #'equal)))
        (maphash (lambda (k v)
                   (unless (stringp k)
                     (%invalid-extra-body source "a key is ~A, not a string"
                                          (praxeon/conditions:value-shape k)))
                   (setf (gethash k copy) v))
                 table)
        copy))))

(defun %field-names (table)
  (sort (loop for k being the hash-keys of table collect k) #'string<))

(defun %add-extra-body (body provider reserved)
  "BODY, a request body, with PROVIDER's PROVIDER-EXTRA-BODY fields and then *EXTRA-BODY*'s added
to it (#1172). RESERVED lists the fields this backend builds itself; naming one signals
INVALID-EXTRA-BODY."
  (flet ((add (table source)
           (when table
             (dolist (name (%field-names table))
               (when (member name reserved :test #'string=)
                 (%invalid-extra-body source "~S is a field this provider builds itself; set it through COMPLETE's arguments"
                                      name))
               (setf (gethash name body) (gethash name table))))))
    (add (provider-extra-body provider) "the provider's :EXTRA-BODY")
    (add (%extra-body-table *extra-body* "PRAXEON/LLM:*EXTRA-BODY*") "PRAXEON/LLM:*EXTRA-BODY*")
    body))

(defun %check-extra-body-supported (provider)
  "Signal EXTRA-BODY-UNSUPPORTED when *EXTRA-BODY* has fields and PROVIDER cannot add them."
  (let ((table (%extra-body-table *extra-body* "PRAXEON/LLM:*EXTRA-BODY*")))
    (when (and table (not (supports-extra-body-p provider)))
      (error 'praxeon/conditions:extra-body-unsupported
             :provider (string-downcase (class-name (class-of provider)))
             :fields (%field-names table)))))

(defmethod complete :around ((p provider) messages
                             &key system tools max-tokens temperature tool-choice)
  (declare (ignorable system))
  ;; Before the log line and before any backend runs: an image a provider cannot take is refused
  ;; here, for every provider, rather than dropped by one that never looks (#995).
  (check-image-input p messages system)
  (let ((start (get-internal-real-time))
        (model (model-of p)))
    (log:debug "llm request" :provider (string (type-of p)) :model model
                             :messages (length messages) :tools (length tools)
                             :system (if system t nil)      ; presence, never the prompt
                             :max-tokens max-tokens :temperature temperature
                             ;; #1172: whether extra fields are set, never their names or values
                             :extra-body (if *extra-body* t nil)
                             ;; the SHAPE of the choice, never a tool name a prompt may have
                             ;; put there -- this log line is metadata only.
                             :tool-choice (cond ((null tool-choice) "auto")
                                                ((keywordp tool-choice) (string-downcase tool-choice))
                                                (t "forced")))
    (%check-extra-body-supported p)
    (%complete-with-retry
     (lambda ()
    (handler-bind
        ((cl:error (lambda (c)
                     ;; :warn, not :error -- a provider failure is often retried or falls
                     ;; back to another provider, so it is not by itself an app error. The
                     ;; caller decides; we just make sure it is never silent.
                     ;;
                     ;; The report of a PROVIDER-REQUEST-FAILED leaves the response body out,
                     ;; and its parts are logged as fields: never the body itself (#719).
                     (cond
                       ((typep c 'praxeon/conditions:completion-cancelled)
                        ;; Not a failure: the caller asked for it (#984). Counts only.
                        (log:info "llm request cancelled" :provider (string (type-of p))
                                                          :model model
                                                          :input-tokens (praxeon/conditions:completion-cancelled-input-tokens c)
                                                          :estimated-output (praxeon/conditions:completion-cancelled-estimated-output c)
                                                          :ms (%ms-since start)))
                       ((typep c 'praxeon/conditions:provider-request-failed)
                        (log:warn "llm request failed" :provider (string (type-of p))
                                                       :model model :condition (log:condition-type c)
                                                       :status (praxeon/conditions:provider-request-failed-status c)
                                                       :error-type (praxeon/conditions:provider-request-failed-error-type c)
                                                       :error-code (praxeon/conditions:provider-request-failed-error-code c)
                                                       :body-length (length (or (praxeon/conditions:provider-request-failed-body c) ""))
                                                       :ms (%ms-since start)))
                       (t
                        (log:warn "llm request failed" :provider (string (type-of p))
                                                       :model model :condition (log:condition-type c)
                                                       :ms (%ms-since start)))))))
      (let ((completion (call-next-method)))
        (log:debug "llm response" :model model
                                  :stop-reason (completion-stop-reason completion)
                                  :input-tokens (completion-input-tokens completion)
                                  :output-tokens (completion-output-tokens completion)
                                  ;; Cache counts on every provider present and future
                                  ;; (pre-publication issue 401), for the same reason the rest is here: a new
                                  ;; backend is instrumented the moment it specializes
                                  ;; COMPLETE. These are counts, so they leak nothing.
                                  :cache-read-tokens (completion-cache-read-tokens completion)
                                  :cache-write-tokens (completion-cache-write-tokens completion)
                                  :tool-calls (length (completion-tool-calls completion))
                                  :text-length (length (completion-text completion))
                                  :ms (%ms-since start))
        completion))))))

(defun %ms-since (start)
  "Milliseconds since START (an internal-real-time reading), rounded."
  (round (* 1000 (- (get-internal-real-time) start)) internal-time-units-per-second))

(defun %identifier-char-p (ch)
  (or (char<= #\a ch #\z) (char<= #\A ch #\Z) (char<= #\0 ch #\9) (find ch "_.-")))

(defun %short-string (x)
  "X as a string when it is a string or an integer of at most 64 characters, each a letter, a
digit or one of _ . -, otherwise NIL. An error type or code is a short identifier, and both are
logged; anything else is not one, and could be text from the body or from a proxy between
praxeon and the service (#727)."
  (let ((s (typecase x
             (string x)
             (integer (princ-to-string x)))))
    (and s (<= 1 (length s) 64) (every #'%identifier-char-p s) s)))

(defun %unknown-tool-choice (value)
  "The UNKNOWN-TOOL-CHOICE for VALUE (#727). Its detail, which the report prints and the warn
line logs, gives VALUE's kind and length; a forced tool's name can come from a prompt."
  (make-condition 'praxeon/conditions:unknown-tool-choice
                  :value value
                  :detail (format nil "unknown tool-choice: ~A"
                                  (praxeon/conditions:value-shape value))))

(defun %provider-error-fields (body)
  "The error type and code in BODY, a service's error JSON, as two values, each NIL when absent.
Anthropic sends {\"type\":\"error\",\"error\":{\"type\":..,\"message\":..}}, with no code;
OpenAI-compatible servers send {\"error\":{\"type\":..,\"code\":..,\"message\":..}}.
Google's OpenAI-compatible endpoint sends a one-element array,
[{\"error\":{\"code\":400,\"message\":..,\"status\":\"INVALID_ARGUMENT\"}}], with no type;
there the status is taken as the type (#1368; the shape was read from the endpoint's own 400 on
2026-11-28). A body that is not JSON, or not of these shapes, gives NIL and NIL. The message is
never read: it can quote the request, and these two values are logged (#719)."
  (let* ((parsed (and (stringp body)
                      (handler-case (jzon:parse body) (error () nil))))
         (envelope (if (and (vectorp parsed) (not (stringp parsed)) (= 1 (length parsed)))
                       (aref parsed 0)
                       parsed))
         (err (and (hash-table-p envelope) (gethash "error" envelope))))
    (if (hash-table-p err)
        (values (%short-string (or (gethash "type" err) (gethash "status" err)))
                (%short-string (gethash "code" err)))
        (values nil nil))))

(defun %request-failure (label e)
  "A PROVIDER-REQUEST-FAILED for the failed HTTP request E, whose report starts with LABEL (#719).

Reads AION/HTTP-CLIENT:HTTP-ERROR rather than decoding dexador conditions directly (pre-publication
issue 202). The response body goes on the condition, where an app reads the service's
explanation of a 400. The detail, which the report prints and praxeon/llm logs, has the status,
the error type and code, and the body's length, never the body (#719): docs/logging.md keeps
payloads out of log lines, and a response body can repeat the request. The service's own message
is left out of the detail for the same reason, since it can quote the request (#1368).

An app reads the explanation from the condition, as PROVIDER-REQUEST-FAILED-BODY:

  (handler-case (llm:complete provider messages)
    (praxeon/conditions:provider-request-failed (c)
      (let ((body (praxeon/conditions:provider-request-failed-body c)))
        ;; BODY is the response text, or NIL when no response came. Show it to the
        ;; developer; do not log it.
        ...)))"
  (if (and (typep e 'http:http-error) (http:http-error-status e))
      (let ((status (http:http-error-status e))
            (body (http:http-error-body e)))
        (multiple-value-bind (type code) (%provider-error-fields body)
          (make-condition 'praxeon/conditions:provider-request-failed
                          :status status :error-type type :error-code code :body body
                          :retry-after (http:http-error-retry-after e)
                          :phase (http:http-error-phase e)
                          :detail (format nil "~A: HTTP ~A~@[, ~A~]~@[, code ~A~], a response body of ~D characters"
                                          label status type code (length (or body ""))))))
      (make-condition 'praxeon/conditions:provider-request-failed
                      ;; No status: a transport failure, whose phase says whether it was sent.
                      :phase (and (typep e 'http:http-error) (http:http-error-phase e))
                      :detail (format nil "~A: ~A" label
                                      (if (typep e 'http:http-error)
                                          (or (http:http-error-detail e) "no response")
                                          e)))))

(defun request-failure (label e)
  "The PROVIDER-REQUEST-FAILED for the failed HTTP request E, as %REQUEST-FAILURE builds it, for a
praxeon module that calls a service itself rather than through COMPLETE (#758). Its report starts
with LABEL and carries the status, error type and code and the body's length, never the body."
  (%request-failure label e))

(defun local-request-arguments (url stay-local)
  "The keyword arguments for AION/HTTP-CLIENT:MAKE-REQUEST that a provider's request to URL is
made with, given the provider's PROVIDER-STAY-LOCAL (#1341).

When URL's host is this machine by the rule ENDPOINT-LOOPBACK-P uses (LOOPBACK-HOST-P, decided
from the text with no lookup), the request is made with :STAY-LOCAL T and :FOLLOW-REDIRECTS 0,
whatever STAY-LOCAL says:
- it uses no proxy, for https as well as http, so HTTPS_PROXY cannot carry it off the machine,
  and the proxy never learns that it was made;
- it follows no redirect. A 3xx is the response, and the provider signals it as a failed request,
  so a server on a local port cannot send the request body to another host or another port.

Otherwise the request is made with :STAY-LOCAL STAY-LOCAL, as before #1341.

Before #1341 a provider at a loopback endpoint followed redirects and used a configured proxy
unless it was made with :STAY-LOCAL T, which still followed a redirect to another loopback port.
Every praxeon provider that sends over HTTP builds its request with these arguments, so the rule
is written once.

WHILE PRAXEON_OFFLINE IS ON (#1459), this first calls CHECK-OFFLINE-URL, which signals
OFFLINE-HOST-REFUSED for a host that is not allowed, and a request to an allowed host that is not
loopback is made with :FOLLOW-REDIRECTS 0 too, so it reaches only the host that was checked.

Signals PARSE-ENDPOINT's error for a URL it refuses. Whether such a URL is on this machine is not
known, so sending it as if it were not would drop the two rules above without a word."
  (check-offline-url url)
  (cond ((endpoint-loopback-p (parse-endpoint url))
         (list :stay-local t :follow-redirects 0))
        ;; While offline, a request reaches only the host CHECK-OFFLINE-URL allowed (#1459).
        ((offline-p) (list :stay-local stay-local :follow-redirects 0))
        (t (list :stay-local stay-local))))

(defun %location-has-scheme-p (location)
  "Whether LOCATION starts with a URI scheme and is therefore absolute: a letter, then letters,
digits, +, - or ., then a colon (RFC 3986, section 3.1). None of those characters is /, ? or #, so
only a colon before the first of them can end a scheme. A relative Location whose query or
fragment holds a URL, such as /v2/x?next=https://example.com/, has no scheme."
  (let ((colon (position #\: location)))
    (flet ((ascii-letter-p (c) (char<= #\a (char-downcase c) #\z)))
      (and colon (plusp colon)
           (ascii-letter-p (char location 0))
           (every (lambda (c) (or (ascii-letter-p c) (digit-char-p c) (find c "+-.")))
                  (subseq location 0 colon))))))

(defun %off-machine-redirect (url status location)
  "The target of a redirect, when STATUS is a 3xx whose LOCATION is not provably on this machine;
NIL otherwise. URL is the request's. A relative LOCATION stays on URL's host. A
protocol-relative one (//host/path) takes URL's scheme. An absolute one, which starts with a
scheme (%LOCATION-HAS-SCHEME-P), is on this machine only when ENDPOINT-LOOPBACK-P accepts it, so one
that does not parse counts as off the machine."
  (when (and (integerp status) (<= 300 status 399) (stringp location) (plusp (length location)))
    (let ((target (cond ((and (> (length location) 1) (string= "//" location :end2 2))
                         (let ((colon (position #\: url)))
                           (concatenate 'string (if colon (subseq url 0 colon) "http") ":"
                                        location)))
                        ((%location-has-scheme-p location) location)
                        (t nil))))
      (and target
           (not (endpoint-loopback-p (ignore-errors (parse-endpoint target))))
           target))))

(defun stay-local-redirect-interceptor (url stay-local)
  "An AION/HTTP-CLIENT interceptor for a provider's request to URL, whose PROVIDER-STAY-LOCAL is
STAY-LOCAL (#1341). Put it after HTTP:ENSURE-2XX in the list given to HTTP:SEND-REQUEST, so that it
sees the response first.

When STAY-LOCAL is true and the response is a redirect whose target is not on this machine, it
signals AION/HTTP-CLIENT:STAY-LOCAL-REFUSED naming that target, as the client does when it is
asked to follow such a redirect. A request made with LOCAL-REQUEST-ARGUMENTS to a loopback URL
follows no redirect, so without this the redirect would reach the caller as an ordinary failed
request, PROVIDER-REQUEST-FAILED, and code that falls back to another provider on a failure
would send the request to the next one, which may not be on this machine. The response is
returned unchanged otherwise. The redirect is never followed in either case."
  (http:make-interceptor
   "stay-local-redirect"
   :leave (lambda (resp)
            (let ((target (and stay-local
                               (%off-machine-redirect url (http:response-status resp)
                                                      (http:header-value
                                                       (http:response-headers resp) "location")))))
              (when target
                (error 'http:stay-local-refused :url target :from url)))
            resp)))

(defun %post-json (url headers payload &key stay-local)
  "One JSON POST through the shared interceptor client, returning the response body.

A non-2xx signals HTTP-ERROR carrying the provider's body, which is what the callers below
turn into a DELIBERATION-FAILURE. Timeouts are the module's own, as before. STAY-LOCAL is the
provider's PROVIDER-STAY-LOCAL; the request is made with LOCAL-REQUEST-ARGUMENTS (#1293, #1341)."
  (http:response-body
   (http:send-request
    (apply #'http:make-request :method :post :url url :headers headers :content payload
                               :connect-timeout *connect-timeout*
                               :read-timeout *read-timeout*
                               (local-request-arguments url stay-local))
    (list (http:ensure-2xx url) (stay-local-redirect-interceptor url stay-local)))))

;;; --------------------------------------------------------------------------
;;; Streaming and cancelling a completion (#984)
;;;
;;; With *ON-TEXT* or *CANCEL* bound, a provider that supports it asks for its reply as a
;;; stream of Server-Sent Events. Each piece of text goes to *ON-TEXT* as it arrives, and the
;;; events are put back together into the JSON the provider would have sent without streaming,
;;; which the same parser reads. So the completion COMPLETE returns is the one it returned
;;; before, tool calls and usage included, and a caller that binds neither sees no change.
;;; --------------------------------------------------------------------------
(defvar *on-text* nil
  "NIL, or a function of one string, called on the calling thread with each piece of the model's
text as it arrives. Binding it makes COMPLETE stream on a provider whose SUPPORTS-STREAMING-P is
true. Pieces of a tool call's arguments are not text and are not passed.")

(defvar *cancel* nil
  "NIL, or an AION/HTTP-CLIENT:REQUEST-CANCEL. Binding it makes COMPLETE stream on a provider
whose SUPPORTS-STREAMING-P is true, over a connection the handle can close: calling
AION/HTTP-CLIENT:CANCEL-REQUEST on it from another thread closes the connection, so the provider
stops generating, and COMPLETE signals PRAXEON/CONDITIONS:COMPLETION-CANCELLED.

The condition carries the token counts the provider had reported, and ESTIMATED-OUTPUT, the
number of UTF-8 octets of model output that had arrived: text, tool names and tool arguments,
counted as each event is read, so a piece read but not yet passed to *ON-TEXT* is counted too.
It is one token per octet. A model's tokenizer turns text into tokens of at least one octet
each, so the octets that arrived are never fewer than the tokens they encode, and the estimate
cannot come out low for them; it comes out about four times high for English text. Tokens the
provider generated but had not sent when the connection closed are not in it, because nothing
here can see them.")

(defvar *retry* nil
  "NIL, the default, or an AION/RETRY:RETRY-POLICY under which COMPLETE, EMBED, EMBED-BATCH,
EMBED-DOCUMENTS, EMBED-QUERY and RERANK try a request again when it fails in a way the policy
retries (#79). With MAKE-RETRY-POLICY's default RETRYABLE, that is a 408, 425, 429, 503 or 529, or
a connection that failed before the request was sent; a service's Retry-After is honoured, and a
wait longer than the policy's MAX-DELAY stops the retrying instead. Each attempt is logged.

NIL makes no change: one request, as before. An app sets it, or binds it around the calls it
wants retried, for example
  (setf praxeon/llm:*retry* (aion/retry:make-retry-policy :max-attempts 4 :name \"llm\"))

The wait sleeps the calling thread, so it must not be used on a libuv loop thread;
AION/RETRY refuses to start there. A call made inside another retried call is not retried again,
so the attempts do not multiply. A streamed completion is retried only while none of its text
has reached *ON-TEXT*: once some has, a second attempt would send the caller the same text
twice.

This is a variable, not a key on COMPLETE, because a key added to COMPLETE's lambda list would
oblige every provider's method to accept it, providers written outside this tree included.")

(defvar *%retrying* nil
  "True inside a call that *RETRY* is already retrying, so a call made inside it is not retried
again.")

(defun %with-retry (thunk)
  "THUNK's values, under *RETRY* when it is set and this is not already inside a retried call."
  (if (and *retry* (not *%retrying*))
      (let ((*%retrying* t))
        (aion/retry:call-with-retry *retry* thunk))
      (funcall thunk)))

(defun %complete-with-retry (thunk)
  "THUNK, one attempt at a completion, under *RETRY*. While a stream's text is being passed to
*ON-TEXT*, a retry is given up once any has been: the caller already has it."
  (if (or (null *retry*) *%retrying* (null *on-text*))
      (%with-retry thunk)
      (let* ((delivered nil)
             (on-text *on-text*)
             (*on-text* (lambda (piece) (setf delivered t) (funcall on-text piece))))
        (handler-bind ((aion/retry:retry-scheduled
                         (lambda (c)
                           (declare (ignore c))
                           (when delivered
                             (invoke-restart 'aion/retry:give-up)))))
          (%with-retry thunk)))))

(defgeneric supports-streaming-p (provider)
  (:documentation "True when PROVIDER streams a completion when *ON-TEXT* or *CANCEL* is bound.
A provider without it completes as usual: *ON-TEXT* receives nothing, and a cancel cannot stop
a call in progress.")
  (:method ((p provider)) nil))

(defun %streaming-p (p)
  (and (or *on-text* *cancel*) (supports-streaming-p p)))

(defstruct (%tally (:constructor %make-tally ()))
  "What a streamed completion has received so far: its text, the octets of model output, and
the token counts the provider has reported, each NIL until it reports one."
  (text (make-string-output-stream))
  (octets 0)
  (input nil) (output nil) (cache-read nil) (cache-write nil))

(defun %count-output (tally string)
  "Add STRING's UTF-8 octets to TALLY's count of model output."
  (when (stringp string)
    (incf (%tally-octets tally)
          (length (sb-ext:string-to-octets string :external-format :utf-8)))))

(defun %take-text (tally string)
  "STRING, a piece of the model's text, is kept, counted, and passed to *ON-TEXT*."
  (when (and (stringp string) (plusp (length string)))
    (write-string string (%tally-text tally))
    (%count-output tally string)
    (when *on-text* (funcall *on-text* string))))

(defun %cancelled (tally)
  (error 'praxeon/conditions:completion-cancelled
         :input-tokens (%tally-input tally) :output-tokens (%tally-output tally)
         :cache-read-tokens (%tally-cache-read tally)
         :cache-write-tokens (%tally-cache-write tally)
         :estimated-output (%tally-octets tally)
         :text (get-output-stream-string (%tally-text tally))))

(defparameter *max-error-body-octets* (* 64 1024)
  "The most octets of a streamed request's error body %READ-TEXT keeps. A provider's error body is
a short JSON object; a server that sends more is not read further.")

(defun %read-text (stream &optional (limit *max-error-body-octets*))
  "STREAM, a binary stream, read to its end or to LIMIT octets, whichever comes first, decoded as
UTF-8."
  (let ((out (make-array 0 :element-type '(unsigned-byte 8) :adjustable t :fill-pointer 0)))
    (loop for b = (and (< (fill-pointer out) limit) (read-byte stream nil nil))
          while b do (vector-push-extend b out))
    (sb-ext:octets-to-string (coerce out '(vector (unsigned-byte 8)))
                             :external-format '(:utf-8 :replacement #\?))))

(defun %error-event (label data)
  "The PROVIDER-REQUEST-FAILED for an error event in a stream, whose data is DATA. The stream's
status was 200, so the failure has no status; its type and code come from DATA as from an error
body, and the detail gives DATA's length, never DATA."
  (multiple-value-bind (type code) (%provider-error-fields data)
    (make-condition 'praxeon/conditions:provider-request-failed
                    :error-type type :error-code code :body data
                    :detail (format nil "~A: an error event in the stream~@[, ~A~]~@[, code ~A~], ~D characters"
                                    label type code (length data)))))

(defun %stream-failure (label detail &rest arguments)
  "The PROVIDER-REQUEST-FAILED for a stream that went wrong after its 200: LABEL, then DETAIL
formatted with ARGUMENTS."
  (make-condition 'praxeon/conditions:provider-request-failed
                  :detail (format nil "~A: ~?" label detail arguments)))

(defun %event-json (label data)
  "DATA, an event's data, parsed as JSON. Data that is not JSON signals PROVIDER-REQUEST-FAILED,
whose report gives DATA's length, never DATA: an event the reader cannot parse may have carried
text or a tool call, and dropping it would return a reply with a piece missing."
  (handler-case (jzon:parse data)
    (error ()
      (error (%stream-failure label "an event in the stream is not JSON, ~D characters"
                              (length data))))))

(defun %ended-early (label tally)
  "The PROVIDER-REQUEST-FAILED for a stream that ended before the provider's end event: the
connection closed early, so the reply may be cut short. The report gives how much output had
arrived, never the output."
  (%stream-failure label "the stream ended before its end event, after ~D octets of output"
                   (%tally-octets tally)))

(defun %tool-input-json (label raw)
  "RAW, a tool call's arguments as streamed, parsed as JSON. Arguments that are not JSON signal
PROVIDER-REQUEST-FAILED with their length, never their text."
  (handler-case (jzon:parse raw)
    (error ()
      (error (%stream-failure label "a tool call's streamed arguments are not JSON, ~D characters"
                              (length raw))))))

(defun %stream-events (url headers payload label tally stay-local on-event)
  "POST PAYLOAD to URL asking for a stream, and call ON-EVENT with the data and event name of
each event until the stream ends. A cancel through *CANCEL* signals COMPLETION-CANCELLED from
TALLY. A failed request, or a status other than 2xx, signals PROVIDER-REQUEST-FAILED as COMPLETE
does, with a report starting with LABEL. The connection is closed on every exit. STAY-LOCAL is
the provider's PROVIDER-STAY-LOCAL; the request is made with LOCAL-REQUEST-ARGUMENTS (#1293,
#1341)."
  (multiple-value-bind (body status headers)
      (handler-case
          (http:open-response-stream
           (apply #'http:make-request :method :post :url url :headers headers :content payload
                                      :connect-timeout *connect-timeout*
                                      :read-timeout *read-timeout*
                                      (local-request-arguments url stay-local))
           :cancel *cancel*)
        (http:request-cancelled () (%cancelled tally))
        ;; A STAY-LOCAL refusal is signalled as itself, not as a provider failure (#1293).
        (http:stay-local-refused (e) (error e))
        (praxeon/conditions:offline-host-refused (e) (error e))  ; #1459, the same rule
        (error (e) (error (%request-failure label e))))
    ;; A redirect off the machine from a provider set to stay local is refused, as
    ;; STAY-LOCAL-REDIRECT-INTERCEPTOR does for a whole completion (#1341).
    (let ((target (and stay-local
                       (%off-machine-redirect url status (http:header-value headers "location")))))
      (when target
        (close body)
        (error 'http:stay-local-refused :url target :from url)))
    (unwind-protect
         (handler-case
             (if (<= 200 status 299)
                 (loop (multiple-value-bind (data event) (http:read-event body)
                         (unless data (return))
                         (funcall on-event data event)))
                 (error (%request-failure label
                                          (make-condition
                                           'http:http-error
                                           :status status :body (%read-text body)
                                           ;; Kept, so a *RETRY* policy honours it (#79).
                                           :retry-after (aion/retry:parse-retry-after
                                                         (http:header-value headers
                                                                            "retry-after"))))))
           (http:request-cancelled () (%cancelled tally))
           (http:http-error (e) (error (%request-failure label e))))
      (close body))))

;;; --------------------------------------------------------------------------
;;; Anthropic
;;; --------------------------------------------------------------------------
(defclass anthropic (provider)
  ((model :initarg :model
          ;; *DEFAULT-MODEL* only outside offline mode (#1455).
          :initform (%model-or-default "anthropic" (%env-for "anthropic" "MODEL") *default-model*
                                       (cons ":MODEL" (%chat-variables "anthropic" "MODEL")))
          :reader anthropic-model)
   (api-key :initarg :api-key
            :initform (%env-for "anthropic" "API_KEY")
            :reader anthropic-api-key)
   (endpoint :initarg :endpoint
             :initform "https://api.anthropic.com/v1/messages"
             :reader anthropic-endpoint)
   (version :initarg :version :initform "2023-06-01" :reader anthropic-version)
   (stay-local :initarg :stay-local :initform nil :reader provider-stay-local)
   ;; #1172: a JSON string or a hash-table when given, an EQUAL hash-table or NIL once made.
   (extra-body :initarg :extra-body
               :initform (%env-for "anthropic" "EXTRA_BODY")
               :reader provider-extra-body))
  (:documentation "The Anthropic Messages API as a Praxeon provider. Authenticates
with an x-api-key from PRAXEON_ANTHROPIC_API_KEY (or PRAXEON_LLM_API_KEY when
PRAXEON_LLM_IMPL is anthropic), billed to that key's API credits. (A
Pro/Max subscription funds Claude.ai and Claude Code, not the raw Messages API, so
there is no subscription-billed path here.)

EXTRA-BODY is fields added to every request body, a string of JSON or a hash-table, read from
PRAXEON_ANTHROPIC_EXTRA_BODY when not passed (#1172). See *EXTRA-BODY*."))

(defmethod provider-url ((p anthropic)) (values (anthropic-endpoint p) t))

(defmethod provider-endpoint ((p anthropic))
  (parse-endpoint (anthropic-endpoint p)))

(defun %extra-body-source (impl)
  (format nil ":EXTRA-BODY or PRAXEON_~A_EXTRA_BODY" (%env-name impl)))

(defmethod initialize-instance :after ((p anthropic) &key)
  (setf (slot-value p 'extra-body)
        (%extra-body-table (slot-value p 'extra-body) (%extra-body-source "anthropic"))))

(defmethod supports-extra-body-p ((p anthropic)) t)

(defun %auth-headers (p)
  "Request headers for provider P: an x-api-key plus the API version."
  `(("x-api-key" . ,(anthropic-api-key p))
    ("anthropic-version" . ,(anthropic-version p))
    ("content-type" . "application/json")))

(defun %anthropic-tool-choice-json (tool-choice)
  "Anthropic's tool_choice object for a neutral TOOL-CHOICE, or NIL to send nothing.

:AUTO SENDS NOTHING. Anthropic's default already is auto, so omitting the key keeps the
request byte-identical to what this backend built before tool-choice existed -- which is the
property that makes every existing agent provably unaffected."
  (cond
    ((or (null tool-choice) (eq tool-choice :auto)) nil)
    ((eq tool-choice :none)
     (let ((ht (make-hash-table :test #'equal)))
       (setf (gethash "type" ht) "none")
       ht))
    ((and (consp tool-choice) (eq (first tool-choice) :tool))
     (let ((ht (make-hash-table :test #'equal)))
       (setf (gethash "type" ht) "tool"
             (gethash "name" ht) (second tool-choice))
       ht))
    (t (error (%unknown-tool-choice tool-choice)))))

(defparameter +anthropic-no-forced-tool-choice-models+
  '("claude-opus-5-5" "claude-sonnet-5-5" "claude-fable-5-1" "claude-fable-5-2"
    "claude-mythos-5-1" "claude-mythos-5-2")
  "The Anthropic model ids, matched as prefixes, that refuse a forced tool choice: tool_choice
{\"type\": \"tool\"} or {\"type\": \"any\"} gets HTTP 400 (\"tool_choice: type \"tool\" and
\"any\" are not supported for this model.\"), on count_tokens and Batches too. {\"type\":
\"auto\"} and {\"type\": \"none\"} are still accepted (#1370).

From Anthropic's tool-use documentation and its model migration notes for Claude Opus 5.5,
Claude Sonnet 5.5, Claude Fable 5.1 and 5.2, and Claude Mythos 5.1 and 5.2, read on
2026-11-28. Those notes say Claude Fable 5 and Claude Opus 5 still accept a forced choice, and do
not list Claude Haiku 5.5. Matched by prefix, so an id with a suffix (a dated snapshot, -fast)
counts. Not measured: no request was sent to these models.")

(defun %refuses-forced-tool-choice-p (model)
  "True when MODEL, an Anthropic model id, is one of +ANTHROPIC-NO-FORCED-TOOL-CHOICE-MODELS+."
  (and (stringp model)
       (some (lambda (prefix) (uiop:string-prefix-p prefix model))
             +anthropic-no-forced-tool-choice-models+)
       t))

(defvar *anthropic-output-format* nil
  "The TOOL-SPEC whose schema ANTHROPIC-REQUEST-BODY sends as output_config.format, or NIL.
Bound by COMPLETE-WITH-SCHEMA for the Anthropic backend (#1370).")

(defparameter +anthropic-built-fields+
  '("model" "max_tokens" "messages" "system" "tools" "temperature" "tool_choice" "stream")
  "The request fields ANTHROPIC-REQUEST-BODY and the streaming path build, which extra fields may
not name (#1172).")

(defun anthropic-request-body (p messages &key system tools
                                            (max-tokens *default-max-tokens*)
                                            temperature tool-choice)
  "The request body this backend sends, as a hash-table.

SEPARATE FROM THE POST so a test can read the JSON that is actually built rather than the
arguments that were passed in. Asserting the arguments would pass whether or not the
translation happened."
  (let ((body (make-hash-table :test #'equal)))
    (setf (gethash "model" body) (anthropic-model p)
          (gethash "max_tokens" body) max-tokens
          (gethash "messages" body)
          (coerce (mapcar #'%message->json messages) 'vector))
    ;; system, tools, and temperature are optional. Only send temperature when
    ;; explicitly asked: current models reject a non-default sampling
    ;; temperature (400), so omitting it is the portable default.
    ;; SYSTEM is a string or a list of neutral parts (pre-publication issue 401). It has to accept parts because
    ;; caching the system prompt is the single largest win available -- the measured case was
    ;; 574 input tokens against an empty history, essentially all of it system and context --
    ;; and Anthropic can only cache it when it is sent as BLOCKS carrying cache_control. A
    ;; plain string stays a plain string, so every existing caller is unaffected.
    (when (and system (plusp (length system)))
      (setf (gethash "system" body) (%anthropic-system-json system)))
    (when tools
      (setf (gethash "tools" body)
            (coerce (mapcar #'%tool-spec->json tools) 'vector)))
    (when temperature
      (setf (gethash "temperature" body) temperature))
    (let ((choice (%anthropic-tool-choice-json tool-choice)))
      (when choice (setf (gethash "tool_choice" body) choice)))
    (%add-extra-body body p +anthropic-built-fields+)
    (when *anthropic-output-format*
      (%add-output-format body *anthropic-output-format*))
    body))

(defun %add-output-format (body spec)
  "Put SPEC's schema into BODY's output_config as format, {\"type\": \"json_schema\", \"schema\":
...}, keeping any other field an app put in output_config through its extra fields, such as
effort. output_config is copied, not changed in place, because the extra fields' table belongs
to the provider and is used again. An output_config from the extra fields that already has a
format signals INVALID-EXTRA-BODY: two formats for one request is a mistake, and either choice
would drop one without saying so."
  (let* ((given (gethash "output_config" body))
         (config (make-hash-table :test #'equal))
         (format (make-hash-table :test #'equal)))
    (when (hash-table-p given)
      (when (nth-value 1 (gethash "format" given))
        (%invalid-extra-body "the extra fields" "~S names a format, which this provider builds itself for a structured reply"
                             "output_config"))
      (maphash (lambda (k v) (setf (gethash k config) v)) given))
    (setf (gethash "type" format) "json_schema"
          (gethash "schema" format) (%anthropic-wire-schema (tool-spec-schema spec))
          (gethash "format" config) format
          (gethash "output_config" body) config)
    body))

;;; --- the schema Anthropic's structured outputs are sent (#1370) ------------------------
;;;
;;; SCHEMA-RECURSION is praxeon/structured's, loaded after this file.
;;;
;;; From Anthropic's structured-outputs documentation, "JSON Schema limitations" and "How SDK
;;; transformation works" (https://platform.claude.com/docs/en/build-with-claude/structured-outputs,
;;; read 2026-11-28). Every object must have additionalProperties set to false; minimum, maximum,
;;; multipleOf, minLength, maxLength and array constraints other than minItems 0 or 1 get HTTP
;;; 400; so do recursive schemas, oneOf, not and an external $ref. Anthropic's SDKs send a copy
;;; with the unsupported constraints removed and written into the field's description, and
;;; additionalProperties false added. %ANTHROPIC-WIRE-SCHEMA does the same.
;;;
;;; Removing the constraints keeps the guarantee praxeon has on the forced-tool path, where
;;; Anthropic does not enforce those keywords on a tool's input_schema either: what checks them
;;; is the spec's own validators, as before. CHECK-SCHEMA-ENFORCEABLE requires a spec declaring
;;; them to have at least one validator; it does not check that the validators cover each one.

(declaim (ftype function schema-recursion))

(defparameter +anthropic-removed-schema-keys+
  '("minimum" "maximum" "exclusiveMinimum" "exclusiveMaximum" "multipleOf"
    "minLength" "maxLength" "maxItems" "uniqueItems")
  "Schema keywords Anthropic's structured outputs refuse, which %ANTHROPIC-WIRE-SCHEMA removes from
the copy it sends and writes into the field's description. minItems is removed too when it is
above 1.")

(defun %schema-object-p (node)
  "True when NODE, a schema, describes an object: its type is or includes \"object\", or it has
properties."
  (let ((type (gethash "type" node)))
    (or (equal type "object")
        (and (vectorp type) (not (stringp type)) (find "object" type :test #'equal))
        (nth-value 1 (gethash "properties" node)))))

(defun %map-subschemas (fn node)
  "Call FN on each subschema of NODE with the path step that reaches it: the schemas in
properties, $defs and definitions, items, and anyOf and allOf."
  (dolist (key '("properties" "$defs" "definitions"))
    (let ((table (gethash key node)))
      (when (hash-table-p table)
        (maphash (lambda (name sub) (when (hash-table-p sub) (funcall fn sub (format nil "~A.~A" key name))))
                 table))))
  (let ((items (gethash "items" node)))
    (cond ((hash-table-p items) (funcall fn items "items"))
          ((and (vectorp items) (not (stringp items)))
           (loop for sub across items for i from 0
                 when (hash-table-p sub) do (funcall fn sub (format nil "items[~D]" i))))))
  (dolist (key '("anyOf" "allOf"))
    (let ((subs (gethash key node)))
      (when (and (vectorp subs) (not (stringp subs)))
        (loop for sub across subs for i from 0
              when (hash-table-p sub) do (funcall fn sub (format nil "~A[~D]" key i)))))))

(defparameter +anthropic-unwalked-schema-keys+
  '("prefixItems" "additionalItems" "contains" "if" "then" "else" "dependentSchemas"
    "dependencies" "propertyNames" "unevaluatedProperties" "unevaluatedItems")
  "Keywords that hold subschemas %MAP-SUBSCHEMAS does not walk. A schema under one of them would
reach Anthropic without being checked or transformed, so a maxLength in it would come back as a
400; a schema that uses one is refused instead. None of praxeon's own schemas does (#1370).")

(defun %anthropic-schema-node-problem (node path)
  "Why NODE, at PATH in a schema, cannot be sent to Anthropic, or NIL."
  (multiple-value-bind (additional present) (gethash "additionalProperties" node)
    (cond
      ((find-if (lambda (key) (nth-value 1 (gethash key node))) +anthropic-unwalked-schema-keys+)
       (format nil "~A uses ~A, which praxeon does not prepare for Anthropic's structured outputs"
               path (find-if (lambda (key) (nth-value 1 (gethash key node)))
                             +anthropic-unwalked-schema-keys+)))
      ((nth-value 1 (gethash "oneOf" node))
       (format nil "~A uses oneOf, which Anthropic's structured outputs refuse (anyOf is accepted)" path))
      ((nth-value 1 (gethash "not" node))
       (format nil "~A uses not, which Anthropic's structured outputs refuse" path))
      ((let ((ref (gethash "$ref" node))) (and (stringp ref) (not (uiop:string-prefix-p "#" ref))))
       (format nil "~A refers to a schema outside it ($ref ~S), which Anthropic's structured outputs refuse"
               path (gethash "$ref" node)))
      ((nth-value 1 (gethash "patternProperties" node))
       (format nil "~A uses patternProperties; Anthropic's structured outputs require every object to list its keys" path))
      ((and present additional)
       (format nil "~A sets additionalProperties to something other than false, which Anthropic's structured outputs refuse" path))
      ((and (%schema-object-p node) (not (nth-value 1 (gethash "properties" node))))
       (format nil "~A is an object with no properties; Anthropic's structured outputs would return only {} for it" path)))))

(defun %anthropic-schema-problem (schema)
  "Why SCHEMA cannot be sent to Anthropic's structured outputs, even after %ANTHROPIC-WIRE-SCHEMA,
or NIL."
  (let ((chain (and (hash-table-p schema) (schema-recursion schema))))
    (if chain
        (format nil "it is recursive (~{~A~^ -> ~} leads back to a schema already on the way), and Anthropic's structured outputs refuse a recursive schema"
                chain)
        (labels ((walk (node path)
                   (or (%anthropic-schema-node-problem node path)
                       (block sub
                         (%map-subschemas (lambda (child step)
                                            (a:when-let ((problem (walk child (format nil "~A.~A" path step))))
                                              (return-from sub problem)))
                                          node)
                         nil))))
          (and (hash-table-p schema) (walk schema "the schema"))))))

(defun %constraint-note (pairs)
  "The removed constraints PAIRS, (key . value) in order, as the note added to a description:
{minimum: 1, maxItems: 40}."
  (format nil "{~{~A~^, ~}}"
          (mapcar (lambda (pair) (format nil "~A: ~A" (car pair) (jzon:stringify (cdr pair)))) pairs)))

(defun %anthropic-wire-schema (schema)
  "A copy of SCHEMA in the form Anthropic's structured outputs take. In each subschema, the
keywords in +ANTHROPIC-REMOVED-SCHEMA-KEYS+, and minItems above 1, are removed and written at the
end of its description as {key: value, ...}; an object with properties and no
additionalProperties gets additionalProperties false. SCHEMA itself is not changed. A schema
%ANTHROPIC-SCHEMA-PROBLEM refuses is not made sendable by this."
  (labels ((copy (node)
             (let ((out (make-hash-table :test #'equal))
                   (removed '()))
               (maphash (lambda (key value)
                          (cond ((member key +anthropic-removed-schema-keys+ :test #'string=)
                                 (push (cons key value) removed))
                                ((and (string= key "minItems") (integerp value) (> value 1))
                                 (push (cons key value) removed))
                                (t (setf (gethash key out) (copy-value key value)))))
                        node)
               (when removed
                 (let ((note (%constraint-note (sort removed #'< :key (lambda (pair) (%removed-rank (car pair))))))
                       (description (gethash "description" node)))
                   (setf (gethash "description" out)
                         (if (and (stringp description) (plusp (length description)))
                             (format nil "~A ~A" description note)
                             note))))
               (when (and (nth-value 1 (gethash "properties" node))
                          (not (nth-value 1 (gethash "additionalProperties" node))))
                 (setf (gethash "additionalProperties" out) nil))
               out))
           (copy-map (table)
             (let ((out (make-hash-table :test #'equal)))
               (maphash (lambda (k v) (setf (gethash k out) (if (hash-table-p v) (copy v) v))) table)
               out))
           (copy-value (key value)
             (cond ((and (member key '("properties" "$defs" "definitions") :test #'string=)
                         (hash-table-p value))
                    (copy-map value))
                   ((and (member key '("items" "anyOf" "allOf") :test #'string=) (hash-table-p value))
                    (copy value))
                   ((and (member key '("items" "anyOf" "allOf") :test #'string=)
                         (vectorp value) (not (stringp value)))
                    (map 'vector (lambda (v) (if (hash-table-p v) (copy v) v)) value))
                   (t value))))
    (if (hash-table-p schema) (copy schema) schema)))

(defun %removed-rank (key)
  "KEY's place in the note: the order of +ANTHROPIC-REMOVED-SCHEMA-KEYS+, minItems last."
  (or (position key +anthropic-removed-schema-keys+ :test #'string=)
      (length +anthropic-removed-schema-keys+)))

(defmethod response-format-schema-problem ((p anthropic) schema)
  (%anthropic-schema-problem schema))

(defmethod supports-tool-choice-p ((p anthropic))
  "False for a model that refuses a forced tool choice (#1370)."
  (not (%refuses-forced-tool-choice-p (anthropic-model p))))

(defmethod honours-tool-choice-none-p ((p anthropic))
  "True for every Anthropic model: {\"type\": \"none\"} is accepted by the models that refuse a
forced choice too, and the actor's wrap-up step (#1318) relies on it. Defined here because the
default is SUPPORTS-TOOL-CHOICE-P, which is NIL for those models (#1370)."
  t)

(defmethod supports-response-format-p ((p anthropic))
  "True: Anthropic takes a schema as output_config.format, its structured outputs (#1370).
GENERATE-STRUCTURED uses it only where SUPPORTS-TOOL-CHOICE-P is NIL, so older models keep the
forced tool call."
  t)

(defmethod complete-with-schema ((p anthropic) messages spec
                                 &key system (max-tokens *default-max-tokens*) temperature)
  "COMPLETE with SPEC's schema sent as output_config.format and no tools. The reply's text is
the JSON object (#1370)."
  (let ((*anthropic-output-format* spec))
    (complete p messages :system system :max-tokens max-tokens :temperature temperature)))

;; Every current Claude model takes images (#995).
(defmethod supports-image-input-p ((p anthropic)) t)

(defmethod complete ((p anthropic) messages
                     &key system tools (max-tokens *default-max-tokens*) temperature
                          tool-choice)
  (check-tool-choice p tool-choice)
  (let ((body (anthropic-request-body p messages :system system :tools tools
                                                 :max-tokens max-tokens
                                                 :temperature temperature
                                                 :tool-choice tool-choice)))
    (if (%streaming-p p)
        (%anthropic-stream p body)
        (let* ((payload (jzon:stringify body))
               (response
                 (handler-case
                     (%post-json (anthropic-endpoint p) (%auth-headers p) payload
                                 :stay-local (provider-stay-local p))
                   ;; A STAY-LOCAL refusal is signalled as itself,
                   ;; not as a provider failure (#1293).
                   (http:stay-local-refused (e) (error e))
                   (praxeon/conditions:offline-host-refused (e) (error e))  ; #1459, the same rule
                   (error (e)
                     (error (%request-failure "Anthropic request failed" e))))))
          (%parse-completion (jzon:parse response))))))

(defmethod supports-streaming-p ((p anthropic)) t)

(defun %anthropic-stream (p body)
  "COMPLETE for P with BODY sent as a stream (#984). The events are put back together into the
response Anthropic sends without streaming, which %PARSE-COMPLETION reads:
  message_start        the input and cache counts (its output count is not a final one);
  content_block_start  a text or tool_use block at an index;
  content_block_delta  text for a text block, or a piece of a tool_use block's input JSON;
  message_delta        the stop reason and the output count;
  error                a failure after the stream began.
  message_stop         the end of the reply.
Other events (ping, content_block_stop, thinking) carry nothing the completion keeps; a thinking
block's text is counted as output for a cancel, since it is billed as output.

A stream that ends without message_stop was cut off, and an event that is not JSON cannot be
read; either signals PROVIDER-REQUEST-FAILED rather than returning what had arrived as the whole
reply."
  (setf (gethash "stream" body) t)
  (let ((tally (%make-tally))
        (blocks '())                    ; (index type id name input-json-stream text-stream start-input)
        (stop-reason nil)
        (stopped nil)
        (label "Anthropic request failed"))
    (flet ((block-at (index) (find index blocks :key #'first)))
      (%stream-events
       (anthropic-endpoint p) (%auth-headers p) (jzon:stringify body) label tally
       (provider-stay-local p)
       (lambda (data event)
         (declare (ignore event))
         (let* ((ev (%event-json label data))
                (type (and (hash-table-p ev) (gethash "type" ev))))
           (cond
             ((equal type "message_stop") (setf stopped t))
             ((equal type "message_start")
              (let* ((message (gethash "message" ev))
                     (usage (and (hash-table-p message) (gethash "usage" message))))
                (when (hash-table-p usage)
                  (setf (%tally-input tally) (gethash "input_tokens" usage)
                        (%tally-cache-read tally) (gethash "cache_read_input_tokens" usage)
                        (%tally-cache-write tally) (gethash "cache_creation_input_tokens" usage)))))
             ((equal type "content_block_start")
              (let ((cb (gethash "content_block" ev)))
                (push (list (gethash "index" ev) (gethash "type" cb) (gethash "id" cb)
                            (gethash "name" cb) (make-string-output-stream)
                            (make-string-output-stream) (gethash "input" cb))
                      blocks)
                (%count-output tally (gethash "name" cb))))
             ((equal type "content_block_delta")
              (let ((delta (gethash "delta" ev))
                    (b (block-at (gethash "index" ev))))
                (a:switch ((gethash "type" delta) :test #'equal)
                  ("text_delta"
                   (let ((text (gethash "text" delta)))
                     (when b (write-string text (sixth b)))
                     (%take-text tally text)))
                  ("input_json_delta"
                   (let ((piece (gethash "partial_json" delta)))
                     (when b (write-string piece (fifth b)))
                     (%count-output tally piece)))
                  ("thinking_delta" (%count-output tally (gethash "thinking" delta))))))
             ((equal type "message_delta")
              (let ((delta (gethash "delta" ev))
                    (usage (gethash "usage" ev)))
                (when (hash-table-p delta)
                  (setf stop-reason (gethash "stop_reason" delta)))
                (when (hash-table-p usage)
                  (setf (%tally-output tally) (gethash "output_tokens" usage))
                  ;; A message_delta may repeat the input and cache counts; the later report wins.
                  (a:when-let ((in (gethash "input_tokens" usage))) (setf (%tally-input tally) in))
                  (a:when-let ((r (gethash "cache_read_input_tokens" usage)))
                    (setf (%tally-cache-read tally) r))
                  (a:when-let ((w (gethash "cache_creation_input_tokens" usage)))
                    (setf (%tally-cache-write tally) w)))))
             ((equal type "error")
              (error (%error-event label data))))))))
    (unless stopped (error (%ended-early label tally)))
    (let ((parsed (make-hash-table :test #'equal))
          (usage (make-hash-table :test #'equal)))
      (setf (gethash "content" parsed)
            (coerce
             (loop for (nil type id name json text start-input) in (sort (copy-list blocks) #'< :key #'first)
                   for ht = (make-hash-table :test #'equal)
                   do (setf (gethash "type" ht) type)
                      (a:switch (type :test #'equal)
                        ("text" (setf (gethash "text" ht) (get-output-stream-string text)))
                        ("tool_use"
                         (let ((raw (get-output-stream-string json)))
                           (setf (gethash "id" ht) id
                                 (gethash "name" ht) name
                                 (gethash "input" ht)
                                 (if (plusp (length raw))
                                     (%tool-input-json label raw)
                                     (or start-input (make-hash-table :test #'equal)))))))
                   collect ht)
             'vector))
      (setf (gethash "stop_reason" parsed) stop-reason)
      (loop for (key value) in `(("input_tokens" ,(%tally-input tally))
                                 ("output_tokens" ,(%tally-output tally))
                                 ("cache_read_input_tokens" ,(%tally-cache-read tally))
                                 ("cache_creation_input_tokens" ,(%tally-cache-write tally)))
            when value do (setf (gethash key usage) value))
      (setf (gethash "usage" parsed) usage)
      (%parse-completion parsed))))

;;; --- request translation: neutral -> Anthropic JSON ---------------------
(defun %anthropic-system-json (system)
  "SYSTEM as Anthropic wants it: a plain string stays a string, a list of neutral parts
becomes a block array (pre-publication issue 401).

Its own function rather than three lines inside COMPLETE, because logic inside COMPLETE can
only be exercised by making a request -- which for this file means spending API credits to
learn whether a `mapcar' ran."
  (if (stringp system)
      system
      (coerce (mapcar #'%part->json system) 'vector)))

(defun %message->json (m)
  (let ((ht (make-hash-table :test #'equal))
        (content (content m)))
    (setf (gethash "role" ht) (role m)
          (gethash "content" ht)
          (if (stringp content)
              content
              (coerce (mapcar #'%part->json content) 'vector)))
    ht))

(defun %part->json (part)
  (let ((ht (make-hash-table :test #'equal)))
    (ecase (getf part :type)
      (:text
       (setf (gethash "type" ht) "text"
             (gethash "text" ht) (getf part :text)))
      (:tool-use
       (setf (gethash "type" ht) "tool_use"
             (gethash "id" ht) (getf part :id)
             (gethash "name" ht) (getf part :name)
             (gethash "input" ht) (or (getf part :input)
                                      (make-hash-table :test #'equal))))
      (:tool-result
       (setf (gethash "type" ht) "tool_result"
             (gethash "tool_use_id" ht) (getf part :tool-use-id)
             (gethash "content" ht) (getf part :content))
       (when (getf part :is-error)
         (setf (gethash "is_error" ht) t)))
      (:image
       ;; {"type":"image","source":{"type":"base64","media_type":..,"data":..}}, or a url source.
       (let ((source (make-hash-table :test #'equal)))
         (if (getf part :url)
             (setf (gethash "type" source) "url"
                   (gethash "url" source) (getf part :url))
             (setf (gethash "type" source) "base64"
                   (gethash "media_type" source) (getf part :media-type)
                   (gethash "data" source) (%base64 (getf part :data))))
         (setf (gethash "type" ht) "image"
               (gethash "source" ht) source))))
    ;; The prefix breakpoint (pre-publication issue 401). Attached to the block the caller marked, because
    ;; Anthropic's cache_control means "cache through this block inclusive" -- which is
    ;; exactly what `:cache t' was defined to mean, so this is a translation and not an
    ;; interpretation. Emitted for ANY part type: a conversation's cacheable prefix commonly
    ;; ends on a tool_result, not on prose.
    (when (cache-boundary-p part)
      (setf (gethash "cache_control" ht) (%ephemeral)))
    ht))

(defun %ephemeral ()
  "Anthropic's cache_control value. Its own object rather than a literal at each site, so
the one place that knows the vendor's spelling of \"cache this\" is one place."
  (let ((ht (make-hash-table :test #'equal)))
    (setf (gethash "type" ht) "ephemeral")
    ht))

(defun %tool-spec->json (spec)
  (let ((ht (make-hash-table :test #'equal)))
    (setf (gethash "name" ht) (tool-spec-name spec)
          (gethash "description" ht) (tool-spec-description spec)
          (gethash "input_schema" ht) (or (tool-spec-schema spec)
                                          (%empty-object-schema)))
    (when (tool-spec-cache spec)
      (setf (gethash "cache_control" ht) (%ephemeral)))
    ht))

(defun %empty-object-schema ()
  "A permissive object schema, for a means registered without one."
  (let ((ht (make-hash-table :test #'equal)))
    (setf (gethash "type" ht) "object"
          (gethash "properties" ht) (make-hash-table :test #'equal))
    ht))

;;; --- response translation: Anthropic JSON -> neutral --------------------
(defun %parse-completion (parsed)
  "Pull neutral text and tool-calls out of an Anthropic Messages response.
PARSED is the jzon hash-table form of the JSON body."
  (let ((content (gethash "content" parsed))
        (text (make-string-output-stream))
        (calls '()))
    (when content
      (map nil
           (lambda (block)
             (let ((type (gethash "type" block)))
               (cond ((equal type "text")
                      (write-string (gethash "text" block) text))
                     ((equal type "tool_use")
                      (push (make-tool-call
                             :id (gethash "id" block)
                             :name (gethash "name" block)
                             :arguments (gethash "input" block))
                            calls)))))
           content))
    (let ((usage (gethash "usage" parsed)))
      (make-completion :text (get-output-stream-string text)
                       :tool-calls (nreverse calls)
                       :stop-reason (%stop-reason (gethash "stop_reason" parsed))
                       :input-tokens (and usage (gethash "input_tokens" usage))
                       :output-tokens (and usage (gethash "output_tokens" usage))
                       ;; `and usage' rather than `or ... 0': a field Anthropic omits stays
                       ;; NIL, and a field it reports as 0 stays 0. Defaulting a missing
                       ;; count to zero would claim the provider said "no cache read" when
                       ;; it said nothing at all, which is the one distinction these two
                       ;; numbers exist to preserve.
                       :cache-read-tokens
                       (and usage (gethash "cache_read_input_tokens" usage))
                       :cache-write-tokens
                       (and usage (gethash "cache_creation_input_tokens" usage))))))

(defun %stop-reason (s)
  (cond ((null s) :end)
        ((equal s "end_turn") :end)
        ((equal s "tool_use") :tool-use)
        ((equal s "max_tokens") :max-tokens)
        ((equal s "refusal") :refusal)
        ((equal s "stop_sequence") :stop)
        (t :other)))

;;; --------------------------------------------------------------------------
;;; OpenAI-compatible provider
;;;
;;; One class for every server that speaks OpenAI's /v1/chat/completions -- a
;;; local runtime (Ollama, LM Studio, llama.cpp) or a hosted aggregator
;;; (OpenRouter, Meta's Model API). Only the base URL, key and default model differ,
;;; plus whether a forced tool choice is accepted; the neutral vocabulary is
;;; translated to/from OpenAI's schema here (tool_calls with JSON-string
;;; arguments, role:"tool" result messages, finish_reason).
;;; --------------------------------------------------------------------------
(defparameter +openai-compatible-impls+
  '(("openai" . nil)
    ("ollama" . "http://localhost:11434/v1")
    ("llama-cpp" . "http://127.0.0.1:8080/v1")
    ("openrouter" . "https://openrouter.ai/api/v1")
    ("meta" . "https://api.meta.ai/v1"))
  "The backends OPENAI-COMPATIBLE serves, each with its default base URL, or NIL for none.

\"openai\" is any OpenAI-compatible server, so it has no default: its base URL is a required
setting, and a missing one signals MISSING-PROVIDER-SETTING rather than reaching some server
by guess. Before #1455 it defaulted to Ollama's address. vLLM is served as \"openai\" with its
own base URL. \"ollama\" and \"llama-cpp\" name one server each and default to that server's
own address: Ollama's port 11434, and llama-server's 127.0.0.1:8080 (#1455).")

(defparameter +openai-compatible-default-models+
  '(("meta" . "muse-wonder-1.0")
    ("openai-responses" . "gpt-6.2-astra"))
  "The default model of each backend that has one of its own: a hosted service that serves its
vendor's own models. Any other backend has no default model, and a provider made for it without
one signals MISSING-PROVIDER-SETTING (#1455). Before #1455 those defaulted to qwen2.5. While
PRAXEON_OFFLINE is on, no default here is used either (see OFFLINE-P).")

(defparameter +openai-compatible-response-format-impls+
  '("meta")
  "The backends SUPPORTS-RESPONSE-FORMAT-P is true for: those that take response_format with type
json_schema. Meta's Model API does (https://dev.meta.ai/docs/structured-output, #680). Others
may too, but GENERATE-STRUCTURED prefers a forced tool call wherever one is supported, so a
backend is listed here only when it cannot force one. Ollama is not listed by name, because it
is also recognised by its port (%OLLAMA-ENDPOINT-P); SUPPORTS-RESPONSE-FORMAT-P adds it.")

(defparameter +openai-compatible-no-recursive-schema-impls+
  '("meta")
  "The backends that return HTTP 400 for a recursive schema in response_format. Meta's Model API
does (https://dev.meta.ai/docs/structured-output, #680). RESPONSE-FORMAT-SCHEMA-PROBLEM reads it.")

(defparameter +openai-compatible-auto-only-impls+
  '("meta")
  "The backends that accept only tool_choice \"auto\". Meta's Model API returns HTTP 400 for
\"none\", \"required\" and a named function (https://dev.meta.ai/docs/tool-calling, #678), so
SUPPORTS-TOOL-CHOICE-P is false for it and a forced choice signals before anything is sent.")

(defparameter +openai-compatible-ignores-tool-choice-impls+
  '("ollama")
  "The backends that accept every tool_choice and apply none of them, so SUPPORTS-TOOL-CHOICE-P
is false for them, and through it HONOURS-TOOL-CHOICE-NONE-P (#1318, #1323). Measured for
Ollama 0.40.16 on 2026-11-21, POST /v1/chat/completions, three requests per setting:

  - one tool and a request to use it: qwen3.5:9b called the tool in 3 of 3 requests with
    tool_choice \"none\", as in 3 of 3 with \"auto\";
  - one tool and a request that does not need it: qwen3.5:9b called it in 0 of 3 requests with
    the tool named, 0 of 3 with \"required\", and 0 of 3 with no tool_choice; gpt-oss:20b in 0
    of 1 with the tool named.

Compared without regard to case. See %OLLAMA-ENDPOINT-P for the base URLs that count as Ollama.")

(defparameter +ollama-port+ 11434
  "The port Ollama listens on by default, and the one the \"ollama\" backend's default base URL
names.")

(defun %ollama-endpoint-p (p)
  "True when P, an OPENAI-COMPATIBLE, is taken to talk to Ollama: its backend is one of
+OPENAI-COMPATIBLE-IGNORES-TOOL-CHOICE-IMPLS+, or its base URL's port is +OLLAMA-PORT+, whatever
the backend is called, because a server on Ollama's port is taken to be Ollama. Ollama behind a
proxy on another port, such as 80 or 443, is not recognised from its URL; make the provider with
:IMPL \"ollama\" there."
  (or (member (oai-impl p) +openai-compatible-ignores-tool-choice-impls+ :test #'string-equal)
      (let ((endpoint (ignore-errors (parse-endpoint (oai-base-url p)))))
        (and endpoint (= +ollama-port+ (endpoint-port endpoint))))))

(defparameter +openai-compatible-image-input-impls+
  '("openai" "openrouter")
  "The backends whose provider takes image parts unless told otherwise (:IMAGE-INPUT). OpenAI's
current chat models and most OpenRouter models have vision input. Ollama's and Meta's default
models do not, so those backends refuse an image until an app names a vision model (#995).")

(defun %oai-default-model (impl)
  "The model OPENAI-COMPATIBLE uses for IMPL when none is configured, or NIL when IMPL has no
default model of its own (#1455)."
  (cdr (assoc impl +openai-compatible-default-models+ :test #'string=)))

(defun %default-oai-impl ()
  "The backend a directly made OPENAI-COMPATIBLE is for: the shared backend when
PRAXEON_LLM_IMPL names one this class serves, otherwise \"openai\"."
  (let ((shared (%shared-impl)))
    (if (assoc shared +openai-compatible-impls+ :test #'string=) shared "openai")))

;;; --------------------------------------------------------------------------
;;; Where an Ollama model runs (#1171)
;;;
;;; A local Ollama server also serves cloud models through the same API, so a loopback base URL
;;; does not mean a model runs on this machine. Ollama reports it: from v0.12.0 (commit 8b894933,
;;; "engine: add remote proxy", 2025-09-17) /api/show and each /api/tags entry carry remote_host
;;; and remote_model, set from the model's config and left out (omitempty) for a local model
;;; (api/types.go; server/routes.go, GetModelInfo; server/model_list.go, describeModelFromManifest).
;;; A cloud model's host is https://ollama.com:443; the hosts a server accepts come from
;;; OLLAMA_REMOTES, "ollama.com" by default (envconfig/config.go). Read from Ollama's source; no
;;; server was measured.
;;; --------------------------------------------------------------------------

(defparameter +ollama-remote-fields-since+ '(0 12 0)
  "The first Ollama release whose /api/show and /api/tags report remote_host: v0.12.0 (#1171).")

(defun %ollama-api-root (base-url)
  "BASE-URL, an OpenAI-compatible base such as http://localhost:11434/v1, as the root Ollama's own
API (/api/...) is under: without a trailing /v1."
  (let ((url (string-right-trim "/" base-url)))
    (if (and (>= (length url) 3) (string-equal "/v1" (subseq url (- (length url) 3))))
        (subseq url 0 (- (length url) 3))
        url)))

(defun %version-at-least-p (version minimum)
  "True when VERSION, a string like \"0.12.3\" or \"0.12.0-rc1\", is MINIMUM, a list of three
integers, or later. NIL for anything that does not start with three numbers."
  (let* ((parts (uiop:split-string (subseq version 0 (or (position #\- version) (length version)))
                                   :separator "."))
         (numbers (ignore-errors (mapcar #'parse-integer parts))))
    (and (= 3 (length numbers))
         (loop for got in numbers for want in minimum
               do (cond ((> got want) (return t)) ((< got want) (return nil)))
               finally (return t)))))

(defun %ollama-tag-name (model)
  "MODEL as /api/tags names it: with \":latest\" added when it has no tag."
  (if (find #\: model) model (concatenate 'string model ":latest")))

(defun %cloud-name-p (model)
  "True when MODEL's tag ends in \"-cloud\" or is \"cloud\", the names Ollama gives its cloud models
in its examples (gpt-oss:120b-cloud). A convention, not a documented rule."
  (let* ((colon (position #\: model :from-end t))
         (tag (and colon (subseq model (1+ colon)))))
    (and tag (or (string-equal tag "cloud")
                 (and (>= (length tag) 6) (string-equal "-cloud" (subseq tag (- (length tag) 6)))))
         t)))

(defun %ollama-json (p method url &optional body)
  "The parsed JSON Ollama answers at URL for P. Signals on a failed request or a non-2xx."
  (jzon:parse
   (http:response-body
    (http:send-request
     (apply #'http:make-request :method method :url url :headers (%oai-headers p)
                                :content (and body (jzon:stringify body))
                                :connect-timeout *connect-timeout* :read-timeout *read-timeout*
                                (local-request-arguments url (provider-stay-local p)))
     (list (http:ensure-2xx url)
           (stay-local-redirect-interceptor url (provider-stay-local p)))))))

(defun %remote-host (entry)
  "ENTRY's remote_host, a string, or NIL when it has none."
  (let ((host (and (hash-table-p entry) (gethash "remote_host" entry))))
    (and (stringp host) (plusp (length host)) host)))

(defun ollama-model-location (provider &optional (model (oai-model provider)))
  "Where MODEL runs, for PROVIDER, an OPENAI-COMPATIBLE or OPENAI-RESPONSES talking to Ollama, as
three values: :LOCAL, :REMOTE or :UNKNOWN; the remote host, or NIL; and a short reason (#1171).

:LOCAL only when all four hold, and UNKNOWN IS NEVER REPORTED AS LOCAL:
  - the server reports a version of v0.12.0 or later (GET /api/version), the first that
    reports remote_host, so that its absence means something;
  - POST /api/show for MODEL succeeds and has no remote_host;
  - GET /api/tags lists MODEL with no remote_host. /api/tags lists only what is on disk, so this
    excludes a cloud reference the server answers by passing /api/show on to ollama.com;
  - PROVIDER's base URL is on this machine (ENDPOINT-LOOPBACK-P). A model local to a server
    elsewhere still runs elsewhere.
:REMOTE when /api/show or /api/tags gives a remote_host, which is the second value, such as
\"https://ollama.com:443\". Also when MODEL's name ends in -cloud and nothing else answered: that
answer comes from the name, not from the server, and the host is NIL.
:UNKNOWN for everything else, with the reason: a server older than v0.12.0 or one reporting no
version, a request that failed or did not return JSON, a model the server does not know or does
not list, or a base URL not on this machine.

THE ANSWER IS ABOUT THE MOMENT IT WAS ASKED. A model can be pulled again, as a cloud reference,
under the same name, so ask again before relying on it later.

Nothing is signalled. When MODEL is not a non-empty string, the answer is :UNKNOWN with the reason
\"no model was given\", and any error while reading PROVIDER's settings or asking the server is an
:UNKNOWN with the error's type as the reason."
  (unless (and (stringp model) (plusp (length model)))
    (return-from ollama-model-location (values :unknown nil "no model was given")))
  (let* ((from-name (lambda (why)
                      (if (%cloud-name-p model)
                          (values :remote nil "the model's name ends in -cloud (from the name, not the server)")
                          (values :unknown nil why)))))
    (handler-case
        (let* ((root (%ollama-api-root (oai-base-url provider)))
               (on-this-machine (endpoint-loopback-p (provider-endpoint provider)))
               (version (gethash "version" (%ollama-json provider :get (concatenate 'string root "/api/version")))))
          (unless (and (stringp version) (%version-at-least-p version +ollama-remote-fields-since+))
            (return-from ollama-model-location
              (funcall from-name (format nil "the server reports version ~A, and remote_host is reported from v0.12.0"
                                         (if (stringp version) version "none")))))
          (let* ((show (%ollama-json provider :post (concatenate 'string root "/api/show")
                                     (let ((h (make-hash-table :test #'equal)))
                                       (setf (gethash "model" h) model)
                                       h)))
                 (shown-host (%remote-host show)))
            (when shown-host
              (return-from ollama-model-location (values :remote shown-host "/api/show reports remote_host")))
            (let* ((tags (%ollama-json provider :get (concatenate 'string root "/api/tags")))
                   (models (and (hash-table-p tags) (gethash "models" tags)))
                   (wanted (%ollama-tag-name model))
                   (entry (and (vectorp models)
                               (find-if (lambda (m)
                                          (and (hash-table-p m)
                                               (or (equal wanted (gethash "name" m))
                                                   (equal wanted (gethash "model" m)))))
                                        models)))
                   (listed-host (%remote-host entry)))
              (cond (listed-host (values :remote listed-host "/api/tags reports remote_host"))
                    ((null entry) (funcall from-name "/api/tags does not list the model, so it is not on the server's disk"))
                    ((%cloud-name-p model) (funcall from-name ""))
                    ((not on-this-machine) (values :unknown nil "the model is local to a server that is not on this machine"))
                    (t (values :local nil "the server lists the model on its disk with no remote_host"))))))
      (error (e)
        (funcall from-name (format nil "the server could not be asked: ~A" (type-of e)))))))

(defclass openai-connection (provider)
  ((impl :initarg :impl :reader oai-impl)
   (model :initarg :model :reader oai-model)
   (base-url :initarg :base-url :reader oai-base-url)
   (api-key :initarg :api-key :reader oai-api-key)
   (stay-local :initarg :stay-local :initform nil :reader provider-stay-local)
   ;; #1172: a JSON string or a hash-table when given, an EQUAL hash-table or NIL once made.
   (extra-body :initarg :extra-body :reader provider-extra-body)
   ;; #1373: a string or NIL.
   (reasoning-effort :initarg :reasoning-effort :reader oai-reasoning-effort))
  (:documentation "What the two OpenAI providers share (#1373): the backend IMPL whose settings
they read, the MODEL, BASE-URL, API-KEY (sent as a Bearer token), STAY-LOCAL, EXTRA-BODY and
REASONING-EFFORT, read from the environment as OPENAI-COMPATIBLE's documentation says. The HTTP
request, its headers and the failure it signals (%REQUEST-FAILURE) are shared too. It is not a
provider on its own; OPENAI-COMPATIBLE (Chat Completions) and OPENAI-RESPONSES (the Responses
API) are."))

(defclass openai-compatible (openai-connection)
  ((impl :initform (%default-oai-impl))
   (image-input :initarg :image-input :reader oai-image-input
                :documentation "Whether the configured model takes image parts (#995). Unless
given, true for the backends in +OPENAI-COMPATIBLE-IMAGE-INPUT-IMPLS+. Pass :IMAGE-INPUT T for
a vision model on Ollama, such as llava, and NIL for a text-only model on OpenAI or OpenRouter."))
  (:documentation "Any OpenAI-compatible chat endpoint as a Praxeon provider.
BASE-URL selects the target (Ollama http://localhost:11434/v1, OpenRouter
https://openrouter.ai/api/v1, ...); API-KEY is sent as a Bearer token when set
\(local servers usually ignore it, hosted ones require it).

IMPL is the backend these settings belong to: \"openai\", \"ollama\", \"llama-cpp\", \"openrouter\" or
\"meta\". A MODEL that is not passed and has no default for IMPL, or a BASE-URL that is not passed
for \"openai\", which has no default, signals MISSING-PROVIDER-SETTING (#1455).
A MODEL, BASE-URL or API-KEY not passed is read for that backend as MAKE-PROVIDER-FROM-ENV
reads it (%ENV-FOR), then defaulted. Unless given, IMPL is the backend PRAXEON_LLM_IMPL names
when that is one of these, so a direct MAKE-INSTANCE with PRAXEON_LLM_IMPL=openrouter uses
the shared PRAXEON_LLM_* settings and OpenRouter's URL, as it did before #291.

EXTRA-BODY is fields added to every request body, a string of JSON or a hash-table (#1172). When
not passed it is read from PRAXEON_<IMPL>_EXTRA_BODY as %ENV-FOR reads a setting, so for
OpenRouter, PRAXEON_OPENROUTER_EXTRA_BODY='{\"provider\": {\"data_collection\": \"deny\"}}'
routes every request only to providers that do not collect data. See *EXTRA-BODY*.

REASONING-EFFORT, a string, is sent as reasoning_effort, and only when set, so a request without
it is the request sent before #1373. When not passed it is read from
PRAXEON_<IMPL>_REASONING_EFFORT as %ENV-FOR reads a setting. praxeon does not check the value:
the values a model accepts differ per model (OpenAI's gpt-5.6-sol takes \"none\", which its
gpt-6.2-sol refuses), and the service's 400 says which. A value that is not a string signals
PRAXEON/CONDITIONS:INVALID-PROVIDER-SETTING when the provider is made."))

(defgeneric %default-base-url (provider impl)
  (:documentation "The base URL PROVIDER uses for backend IMPL when none is configured, or NIL
when IMPL has none, as for the generic \"openai\" backend (#1455).")
  (:method ((p openai-connection) impl)
    (cdr (assoc impl +openai-compatible-impls+ :test #'string=))))

(defmethod initialize-instance :after ((p openai-connection) &key)
  (let ((impl (oai-impl p)))
    (unless (slot-boundp p 'model)
      (setf (slot-value p 'model)
            (%model-or-default impl (%env-for impl "MODEL") (%oai-default-model impl)
                               (cons ":MODEL" (%chat-variables impl "MODEL")))))
    (unless (slot-boundp p 'base-url)
      (setf (slot-value p 'base-url)
            (%setting-or-default impl "base URL" (%env-for impl "BASE_URL")
                                 (%default-base-url p impl)
                                 (cons ":BASE-URL" (%chat-variables impl "BASE_URL")))))
    (unless (slot-boundp p 'api-key)
      (setf (slot-value p 'api-key) (%env-for impl "API_KEY")))
    (setf (slot-value p 'extra-body)
          (%extra-body-table (if (slot-boundp p 'extra-body)
                                 (slot-value p 'extra-body)
                                 (%env-for impl "EXTRA_BODY"))
                             (%extra-body-source impl)))
    (unless (slot-boundp p 'reasoning-effort)
      (setf (slot-value p 'reasoning-effort) (%env-for impl "REASONING_EFFORT")))
    (%check-reasoning-effort (slot-value p 'reasoning-effort) impl)))

(defun %check-reasoning-effort (value impl)
  "Signal INVALID-PROVIDER-SETTING unless VALUE, a reasoning effort, is a string or NIL (#1373)."
  (unless (or (null value) (stringp value))
    (error 'praxeon/conditions:invalid-provider-setting
           :setting (format nil ":REASONING-EFFORT or PRAXEON_~A_REASONING_EFFORT" (%env-name impl))
           :reason (format nil "it is ~A, and must be a string such as \"low\""
                           (praxeon/conditions:value-shape value)))))

(defmethod supports-extra-body-p ((p openai-connection)) t)

(defun %oai-headers (p)
  "The headers of a request from P: JSON, and the key as a Bearer token when there is one."
  (append '(("content-type" . "application/json"))
          (when (oai-api-key p)
            (list (cons "authorization" (format nil "Bearer ~A" (oai-api-key p)))))))

(defun %oai-post (p url body label)
  "POST BODY, a request body, as JSON to URL for P, and return the response parsed. A failed
request signals PROVIDER-REQUEST-FAILED through %REQUEST-FAILURE with a report starting with
LABEL; a STAY-LOCAL refusal is signalled as itself (#1293)."
  (let ((response (handler-case (%post-json url (%oai-headers p) (jzon:stringify body)
                                            :stay-local (provider-stay-local p))
                    (http:stay-local-refused (e) (error e))
                    (praxeon/conditions:offline-host-refused (e) (error e))  ; #1459, the same rule
                    (error (e) (error (%request-failure label e))))))
    (jzon:parse response)))

(defun %oai-chat-url (p)
  (concatenate 'string (oai-base-url p) "/chat/completions"))

(defmethod provider-url ((p openai-connection)) (values (oai-base-url p) t))

(defmethod provider-endpoint ((p openai-connection))
  (parse-endpoint (oai-base-url p)))

(defmethod provider-on-this-machine-p ((p openai-connection))
  (endpoint-loopback-p (ignore-errors (provider-endpoint p))))

(defun ollama-provider-p (provider)
  "True when PROVIDER is the OpenAI-compatible backend made for Ollama."
  (and (typep provider 'openai-compatible) (equalp "ollama" (oai-impl provider))))

(defmethod provider-on-this-machine-p ((p openai-compatible))
  (and (call-next-method)
       (not (and (ollama-provider-p p) (model-of p) (%cloud-name-p (model-of p))))))

(defmethod initialize-instance :after ((p openai-compatible) &key)
  (unless (slot-boundp p 'image-input)
    (setf (slot-value p 'image-input)
          (and (member (oai-impl p) +openai-compatible-image-input-impls+ :test #'string=) t))))

(defun %oai-tool-choice-json (tool-choice)
  "OpenAI's tool_choice value for a neutral TOOL-CHOICE, or NIL to send nothing.

:AUTO SENDS NOTHING, for the same reason as the Anthropic side: the request stays
byte-identical to what this backend built before. Note the shapes differ -- OpenAI takes a
bare string for auto and none and an object naming a FUNCTION, where Anthropic takes an
object in every case. That difference is exactly what the neutral value exists to hide."
  (cond
    ((or (null tool-choice) (eq tool-choice :auto)) nil)
    ((eq tool-choice :none) "none")
    ((and (consp tool-choice) (eq (first tool-choice) :tool))
     (let ((ht (make-hash-table :test #'equal))
           (fn (make-hash-table :test #'equal)))
       (setf (gethash "name" fn) (second tool-choice)
             (gethash "type" ht) "function"
             (gethash "function" ht) fn)
       ht))
    (t (error (%unknown-tool-choice tool-choice)))))

(defvar *oai-response-format* nil
  "The TOOL-SPEC whose schema the next OPENAI-COMPATIBLE request asks for as response_format, or
NIL. Bound only by COMPLETE-WITH-SCHEMA, so that its request goes through COMPLETE and is logged
like any other.")

(defun %oai-response-format-json (spec)
  "OpenAI's response_format value asking for a JSON object in SPEC's schema. strict is not sent:
Meta documents that it defaults to false and that false currently behaves the same as true, and
true would add rules of its own about the schema (https://dev.meta.ai/docs/structured-output)."
  (let ((response-format (make-hash-table :test #'equal))
        (json-schema (make-hash-table :test #'equal)))
    (setf (gethash "name" json-schema) (tool-spec-name spec)
          (gethash "schema" json-schema) (or (tool-spec-schema spec)
                                             (let ((empty (make-hash-table :test #'equal)))
                                               (setf (gethash "type" empty) "object")
                                               empty)))
    (when (plusp (length (tool-spec-description spec)))
      (setf (gethash "description" json-schema) (tool-spec-description spec)))
    (setf (gethash "type" response-format) "json_schema"
          (gethash "json_schema" response-format) json-schema)
    response-format))

(defparameter +max-completion-tokens-hosts+ '("api.openai.com")
  "The hosts to which an OPENAI-COMPATIBLE request sends its output-token limit as
max_completion_tokens rather than max_tokens (#1434). See %OAI-TOKEN-LIMIT-FIELD.")

(defun %oai-token-limit-field (p)
  "The name of the output-token limit in a Chat Completions request from P (#1434):
\"max_completion_tokens\" when P's base URL is on a host in +MAX-COMPLETION-TOKENS-HOSTS+, which is
OpenAI's own API, and \"max_tokens\" for every other server.

OpenAI's API reference for Chat Completions says max_tokens \"is now deprecated in favor of
max_completion_tokens, and is not compatible with o-series models\", and gives max_completion_tokens
no restriction by model (read 2026-12-09); a consuming app measured HTTP 400 unsupported_parameter
for max_tokens on a GPT-5 model too. So every request to OpenAI sends max_completion_tokens. The choice is made by host, not by model name: a list of model names would
need a new entry for each model family OpenAI adds, and a request with the wrong one fails on every
call. The backend name is not used either, because the \"openai\" backend's default base URL is a
local server (+OPENAI-COMPATIBLE-IMPLS+). Other OpenAI-compatible servers, such as Ollama,
OpenRouter and local servers, keep max_tokens, which is what they were sent before #1434. A base URL
that cannot be parsed keeps max_tokens; the request then fails on the URL, as it did before."
  (let ((endpoint (ignore-errors (parse-endpoint (oai-base-url p)))))
    (if (and endpoint
             (member (endpoint-host endpoint) +max-completion-tokens-hosts+ :test #'string-equal))
        "max_completion_tokens"
        "max_tokens")))

(defparameter +openai-built-fields+
  '("model" "max_tokens" "max_completion_tokens" "messages" "tools" "temperature" "tool_choice"
    "response_format" "stream" "stream_options" "reasoning_effort")
  "The request fields OPENAI-REQUEST-BODY and the streaming path build, which extra fields may not
name (#1172).")

(defun openai-request-body (p messages &key system tools
                                         (max-tokens *default-max-tokens*)
                                         temperature tool-choice response-format)
  "The request body this backend sends, as a hash-table. Separate from the POST for the
same reason as the Anthropic one. RESPONSE-FORMAT, a TOOL-SPEC, asks for a reply in its schema
through response_format (#680).

MAX-TOKENS is sent as max_completion_tokens to OpenAI's own API and as max_tokens to every other
server; see %OAI-TOKEN-LIMIT-FIELD (#1434). The streaming path sends this same body.

TEMPERATURE is sent when given, to every server and for every model. Some of OpenAI's reasoning
models refuse a temperature other than the default, and OpenAI's reference says parameter support
\"can differ depending on the model\", so praxeon does not keep its own list of models: the service's HTTP 400 names the parameter, as it does for a
reasoning effort the model does not take (#1434)."
  (let ((body (make-hash-table :test #'equal)))
    (setf (gethash "model" body) (oai-model p)
          (gethash (%oai-token-limit-field p) body) max-tokens
          (gethash "messages" body) (%messages->openai messages system))
    (when tools
      (setf (gethash "tools" body)
            (coerce (mapcar #'%oai-tool-spec tools) 'vector)))
    (when temperature
      (setf (gethash "temperature" body) temperature))
    (let ((choice (%oai-tool-choice-json tool-choice)))
      (when choice (setf (gethash "tool_choice" body) choice)))
    (when response-format
      (setf (gethash "response_format" body) (%oai-response-format-json response-format)))
    ;; Only when set, so a request without it is byte-identical to the one sent before #1373.
    (a:when-let ((effort (oai-reasoning-effort p)))
      (setf (gethash "reasoning_effort" body) effort))
    (%add-extra-body body p +openai-built-fields+)))

(defmethod supports-image-input-p ((p openai-compatible))
  (and (oai-image-input p) t))

(defmethod supports-tool-choice-p ((p openai-compatible))
  (not (or (member (oai-impl p) +openai-compatible-auto-only-impls+ :test #'string=)
           (%ollama-endpoint-p p))))

(defmethod supports-response-format-p ((p openai-compatible))
  (or (and (member (oai-impl p) +openai-compatible-response-format-impls+ :test #'string=) t)
      ;; Ollama cannot force a tool call (+OPENAI-COMPATIBLE-IGNORES-TOOL-CHOICE-IMPLS+), and
      ;; takes response_format with type json_schema on a model that supports structured output.
      ;; Measured on Ollama 0.40.16 (#1323): gpt-oss:20b returned an object matching a
      ;; two-field schema; qwen3.5:9b returned HTTP 501 \"structured output is unavailable\",
      ;; which fails the first request instead of every attempt.
      (and (%ollama-endpoint-p p) t)))

(declaim (ftype function schema-recursion)) ; praxeon/structured, loaded after this file

(defmethod response-format-schema-problem ((p openai-compatible) schema)
  (when (member (oai-impl p) +openai-compatible-no-recursive-schema-impls+ :test #'string=)
    (let ((chain (schema-recursion schema)))
      (when chain
        (format nil "it is recursive (~{~A~^ -> ~} leads back to a schema already on the way), and the ~A backend returns HTTP 400 for a recursive schema"
                chain (oai-impl p))))))

(defmethod complete-with-schema ((p openai-compatible) messages spec
                                 &key system (max-tokens *default-max-tokens*) temperature)
  (unless (supports-response-format-p p)
    (return-from complete-with-schema (call-next-method)))
  (let ((*oai-response-format* spec))
    (complete p messages :system system :max-tokens max-tokens :temperature temperature)))

(defmethod complete ((p openai-compatible) messages
                     &key system tools (max-tokens *default-max-tokens*) temperature
                          tool-choice)
  (check-tool-choice p tool-choice)
  (let ((body (openai-request-body p messages :system system :tools tools
                                              :max-tokens max-tokens
                                              :temperature temperature
                                              :tool-choice tool-choice
                                              :response-format *oai-response-format*)))
    (let* ((url (%oai-chat-url p))
           (label (format nil "OpenAI-compatible request to ~A failed" url)))
      (if (%streaming-p p)
          (%openai-stream body url (%oai-headers p) label :stay-local (provider-stay-local p))
          (%parse-openai (%oai-post p url body label))))))

(defmethod supports-streaming-p ((p openai-compatible)) t)

;;; --------------------------------------------------------------------------
;;; OpenAI's Responses API (#1373)
;;;
;;; POST /v1/responses. OpenAI's GPT-6 models refuse function tools on Chat Completions, and the
;;; Responses API is the only way to use tools with them (a consuming app's measurement of
;;; 2026-11-28, on #1373). The wire format is from OpenAI's API reference and its function-calling,
;;; reasoning and structured-outputs guides on developers.openai.com, and, for the streaming
;;; events, from the openai-python types; read 2026-11-28, and recorded on #1373.
;;;
;;; praxeon owns the history, so every request sends store: false and the whole conversation,
;;; and previous_response_id is never used: it would keep the conversation on OpenAI's servers.
;;; With store false, a reasoning model's reasoning items are returned with their
;;; encrypted_content (include: ["reasoning.encrypted_content"]), and they have to be sent back,
;;; in their positions, on the requests that follow within a tool loop. They travel on the tool
;;; call they came before, as TOOL-CALL-PROVIDER-ITEMS, the way #1368 carries extra_content: the
;;; raw output items, the reasoning items and the function_call item itself, sent back unchanged.
;;; A reasoning item before a final text answer has no later tool call to travel on, and is not
;;; sent back; OpenAI's reasoning guide says reasoning from earlier turns is not needed.
;;; --------------------------------------------------------------------------
(defclass openai-responses (openai-connection)
  ((impl :initform "openai-responses"))
  (:documentation "OpenAI's Responses API as a Praxeon provider (#1373). It shares OPENAI-CONNECTION
with OPENAI-COMPATIBLE: its settings are read for the backend \"openai-responses\", that is
PRAXEON_OPENAI_RESPONSES_{MODEL,API_KEY,BASE_URL,EXTRA_BODY,REASONING_EFFORT}, and PRAXEON_LLM_*
when PRAXEON_LLM_IMPL is openai-responses. PRAXEON_OPENAI_* is not read: an app using both of
OpenAI's APIs sets the key under both names. The base URL defaults to https://api.openai.com/v1.

REASONING-EFFORT is sent as reasoning: {\"effort\": ...}, only when set, and not checked. Each
request sends store: false and include: [\"reasoning.encrypted_content\"]. Structured output
(COMPLETE-WITH-SCHEMA) is the Responses API's text.format with a JSON schema."))

(defmethod %default-base-url ((p openai-responses) impl)
  (declare (ignore impl))
  "https://api.openai.com/v1")

(defun %responses-url (p)
  (concatenate 'string (oai-base-url p) "/responses"))

(defparameter +responses-built-fields+
  '("model" "input" "instructions" "max_output_tokens" "tools" "temperature" "tool_choice"
    "store" "include" "reasoning" "text" "stream" "previous_response_id")
  "The request fields RESPONSES-REQUEST-BODY builds, which extra fields may not name.
previous_response_id is among them although it is never sent, so that :EXTRA-BODY cannot move the
conversation onto OpenAI's servers.")

(defvar *responses-text-format* nil
  "The TOOL-SPEC whose schema the next OPENAI-RESPONSES request asks for as text.format, or NIL.
Bound by COMPLETE-WITH-SCHEMA.")

(defun %responses-tool-choice-json (tool-choice)
  "The Responses API's tool_choice for a neutral TOOL-CHOICE, or NIL to send nothing (:AUTO): a
bare \"none\", or {\"type\": \"function\", \"name\": ...} to force one call."
  (cond
    ((or (null tool-choice) (eq tool-choice :auto)) nil)
    ((eq tool-choice :none) "none")
    ((and (consp tool-choice) (eq (first tool-choice) :tool))
     (let ((ht (make-hash-table :test #'equal)))
       (setf (gethash "type" ht) "function"
             (gethash "name" ht) (second tool-choice))
       ht))
    (t (error (%unknown-tool-choice tool-choice)))))

(defun %responses-tool-spec (spec)
  "A function tool as the Responses API takes it: flat, with no function wrapper. strict is not
sent, as on the chat path."
  (let ((ht (make-hash-table :test #'equal)))
    (setf (gethash "type" ht) "function"
          (gethash "name" ht) (tool-spec-name spec)
          (gethash "description" ht) (tool-spec-description spec)
          (gethash "parameters" ht) (or (tool-spec-schema spec) (%empty-object-schema)))
    ht))

(defun %responses-text-format-json (spec)
  "{\"format\": {\"type\": \"json_schema\", \"name\": ..., \"schema\": ...}} for SPEC. strict is not
sent: it would add OpenAI's strict-mode rules about the schema, and GENERATE-STRUCTURED validates
the reply itself."
  (let ((text (make-hash-table :test #'equal))
        (format (make-hash-table :test #'equal)))
    (setf (gethash "type" format) "json_schema"
          (gethash "name" format) (tool-spec-name spec)
          (gethash "schema" format) (or (tool-spec-schema spec) (%empty-object-schema)))
    (when (plusp (length (tool-spec-description spec)))
      (setf (gethash "description" format) (tool-spec-description spec)))
    (setf (gethash "format" text) format)
    text))

(defun %responses-function-call (part)
  "The function_call input item for PART, a neutral tool-use part that carries no provider items."
  (let ((ht (make-hash-table :test #'equal)))
    (setf (gethash "type" ht) "function_call"
          (gethash "call_id" ht) (getf part :id)
          (gethash "name" ht) (getf part :name)
          (gethash "arguments" ht) (jzon:stringify (or (getf part :input)
                                                       (make-hash-table :test #'equal))))
    ht))

(defun %responses-function-output (part)
  "The function_call_output input item for PART, a neutral tool-result part. A failed call says so
in its output, as on the chat path, because the item has no field for it."
  (let ((ht (make-hash-table :test #'equal)))
    (setf (gethash "type" ht) "function_call_output"
          (gethash "call_id" ht) (getf part :tool-use-id)
          (gethash "output" ht) (if (getf part :is-error)
                                    (concatenate 'string "Error: " (getf part :content))
                                    (getf part :content)))
    ht))

(defun %message->responses-items (m)
  "The input items for one neutral message M. A string content is one message item. Otherwise the
text parts make one message item, each tool-use part its provider items unchanged when it has
them and else a function_call item, and each tool-result part a function_call_output item. The
text is left out when a tool-use part's provider items include the message item it came from."
  (let ((role (role m)) (content (content m)))
    (if (stringp content)
        (let ((ht (make-hash-table :test #'equal)))
          (setf (gethash "role" ht) role (gethash "content" ht) content)
          (list ht))
        (let ((texts '()) (items '())
              ;; When a call carries a message item, that item is the text, in its place among
              ;; the carried items; sending the text again as its own message would send it twice.
              (text-carried (some (lambda (part)
                                    (and (eq (getf part :type) :tool-use)
                                         (some (lambda (item) (equal (gethash "type" item) "message"))
                                               (getf part :provider-items))))
                                  content)))
          (dolist (part content)
            (ecase (getf part :type)
              (:text (push (getf part :text) texts))
              (:tool-use
               (let ((carried (getf part :provider-items)))
                 (if carried
                     (dolist (item carried) (push item items))
                     (push (%responses-function-call part) items))))
              (:tool-result (push (%responses-function-output part) items))))
          (append (when (and texts (not text-carried))
                    (let ((ht (make-hash-table :test #'equal)))
                      (setf (gethash "role" ht) role
                            (gethash "content" ht) (format nil "~{~A~}" (nreverse texts)))
                      (list ht)))
                  (nreverse items))))))

(defun responses-request-body (p messages &key system tools (max-tokens *default-max-tokens*)
                                              temperature tool-choice text-format)
  "The body OPENAI-RESPONSES sends, as a hash-table, separate from the POST so a test can read
it. TEXT-FORMAT, a TOOL-SPEC, asks for a reply in its schema through text.format."
  (let ((body (make-hash-table :test #'equal)))
    (setf (gethash "model" body) (oai-model p)
          (gethash "input" body) (coerce (loop for m in messages
                                               append (%message->responses-items m))
                                         'vector)
          (gethash "max_output_tokens" body) max-tokens
          (gethash "store" body) nil
          (gethash "include" body) (vector "reasoning.encrypted_content"))
    (when (and system (plusp (length system)))
      (setf (gethash "instructions" body) (%system-text system)))
    (when tools
      (setf (gethash "tools" body) (coerce (mapcar #'%responses-tool-spec tools) 'vector)))
    (when temperature
      (setf (gethash "temperature" body) temperature))
    (a:when-let ((choice (%responses-tool-choice-json tool-choice)))
      (setf (gethash "tool_choice" body) choice))
    (a:when-let ((effort (oai-reasoning-effort p)))
      (let ((reasoning (make-hash-table :test #'equal)))
        (setf (gethash "effort" reasoning) effort
              (gethash "reasoning" body) reasoning)))
    (when text-format
      (setf (gethash "text" body) (%responses-text-format-json text-format)))
    (%add-extra-body body p +responses-built-fields+)))

(defun %responses-stop-reason (parsed calls)
  "The neutral stop reason of the Responses API response PARSED, which asked for CALLS."
  (let ((status (gethash "status" parsed))
        (details (gethash "incomplete_details" parsed)))
    (cond ((equal status "incomplete")
           (let ((reason (and (hash-table-p details) (gethash "reason" details))))
             (cond ((equal reason "max_output_tokens") :max-tokens)
                   ((equal reason "content_filter") :refusal)
                   (t :other))))
          (calls :tool-use)
          ((equal status "completed") :end)
          (t :other))))

(defun %parse-responses (parsed)
  "The neutral completion of PARSED, a Responses API response. The text is the output_text of the
message items, in order. Each function_call item is a tool call, carrying as its provider items
the output items since the previous call, reasoning and message items alike, and the
function_call item itself, all unchanged and in their order. The items after the last call go
with the last call, after its function_call item, so a response with calls is carried whole. A
response with no call carries nothing: it is a final answer."
  (let ((text (make-string-output-stream))
        (calls '())
        (pending '())
        (refused nil))
    (let ((output (gethash "output" parsed)))
      (when (and (vectorp output) (not (stringp output)))
        (loop for item across output
              for type = (and (hash-table-p item) (gethash "type" item))
              do (cond
                   ((equal type "reasoning") (push item pending))
                   ((equal type "message")
                    ;; Kept in PENDING too, so a call's provider items are the raw output in
                    ;; order since the previous call: a reasoning item is followed by the item
                    ;; it was produced with (#1377 review).
                    (push item pending)
                    (let ((content (gethash "content" item)))
                      (when (vectorp content)
                        (loop for c across content
                              do (cond ((equal (gethash "type" c) "output_text")
                                        (write-string (or (gethash "text" c) "") text))
                                       ((equal (gethash "type" c) "refusal")
                                        (setf refused t)))))))
                   ((equal type "function_call")
                    (push (make-tool-call
                           :id (or (gethash "call_id" item) "")
                           :name (or (gethash "name" item) "")
                           :arguments (%parse-json-args (gethash "arguments" item))
                           :provider-items (reverse (cons item pending)))
                          calls)
                    (setf pending '()))))))
    ;; What came after the last call, such as text, goes with that call, after its function_call
    ;; item, so the carried items are the whole output and nothing is lost when the text part is
    ;; left out for being carried (#1377 review). A response with no call carries nothing.
    (when (and calls pending)
      (setf (tool-call-provider-items (first calls))
            (append (tool-call-provider-items (first calls)) (reverse pending))))
    (let* ((usage (gethash "usage" parsed))
           (details (and (hash-table-p usage) (gethash "input_tokens_details" usage)))
           (calls (nreverse calls)))
      (make-completion :text (get-output-stream-string text)
                       :tool-calls calls
                       :stop-reason (if refused :refusal (%responses-stop-reason parsed calls))
                       :input-tokens (and (hash-table-p usage) (gethash "input_tokens" usage))
                       :output-tokens (and (hash-table-p usage) (gethash "output_tokens" usage))
                       :cache-read-tokens (and (hash-table-p details) (gethash "cached_tokens" details))
                       :cache-write-tokens nil))))

(defun %responses-stream (p body url label)
  "COMPLETE for P with BODY sent as a stream. The events are typed by their data's type field,
so a stream with or without event: lines reads the same, and a data: [DONE] line is skipped.
Text deltas go to *ON-TEXT*. The response comes whole in response.completed, or
response.incomplete, and is parsed as an unstreamed one is. A response.failed or an error event
signals PROVIDER-REQUEST-FAILED; a stream that ends without response.completed or
response.incomplete was cut off, and signals too, as on the chat path."
  (setf (gethash "stream" body) t)
  (let ((tally (%make-tally))
        (final nil))
    (%stream-events
     url (%oai-headers p) (jzon:stringify body) label tally (provider-stay-local p)
     (lambda (data event)
       (declare (ignore event))
       (unless (equal data "[DONE]")
         (let* ((ev (%event-json label data))
                (type (and (hash-table-p ev) (gethash "type" ev))))
           (cond
             ((equal type "response.output_text.delta") (%take-text tally (gethash "delta" ev)))
             ((equal type "response.function_call_arguments.delta")
              (%count-output tally (gethash "delta" ev)))
             ((member type '("response.completed" "response.incomplete") :test #'equal)
              (setf final (gethash "response" ev)))
             ((equal type "response.failed")
              (let* ((response (gethash "response" ev))
                     (err (and (hash-table-p response) (gethash "error" response))))
                (error (%error-event label (if (hash-table-p err)
                                               (let ((wrapped (make-hash-table :test #'equal)))
                                                 (setf (gethash "error" wrapped) err)
                                                 (jzon:stringify wrapped))
                                               data)))))
             ((equal type "error") (error (%error-event label data))))))))
    (unless (hash-table-p final) (error (%ended-early label tally)))
    (%parse-responses final)))

(defmethod complete ((p openai-responses) messages
                     &key system tools (max-tokens *default-max-tokens*) temperature tool-choice)
  (check-tool-choice p tool-choice)
  (let* ((body (responses-request-body p messages :system system :tools tools
                                                  :max-tokens max-tokens :temperature temperature
                                                  :tool-choice tool-choice
                                                  :text-format *responses-text-format*))
         (url (%responses-url p))
         (label (format nil "OpenAI Responses request to ~A failed" url)))
    (if (%streaming-p p)
        (%responses-stream p body url label)
        (%parse-responses (%oai-post p url body label)))))

(defmethod supports-streaming-p ((p openai-responses)) t)
(defmethod supports-tool-choice-p ((p openai-responses)) t)
(defmethod supports-response-format-p ((p openai-responses)) t)

(defmethod complete-with-schema ((p openai-responses) messages spec
                                 &key system (max-tokens *default-max-tokens*) temperature)
  "COMPLETE with SPEC's schema sent as text.format and no tools; the reply's text is the object."
  (let ((*responses-text-format* spec))
    (complete p messages :system system :max-tokens max-tokens :temperature temperature)))

(defun %openai-stream (body url headers label &key stay-local)
  "COMPLETE for an OpenAI-compatible server with BODY sent as a stream (#984). Each chunk's
choices[0].delta carries a piece of the text or of a tool call, keyed by the call's index; the
finish reason comes with the last of them, and with stream_options.include_usage the usage comes
in a chunk of its own at the end. They are put back together into the response sent without
streaming, which %PARSE-OPENAI reads. The data [DONE] ends the stream; a chunk carrying an
error object is a failure after the stream began.

A stream that ends with neither [DONE] nor a finish reason was cut off, and a chunk that is not
JSON cannot be read; either signals PROVIDER-REQUEST-FAILED rather than returning what had arrived
as the whole reply. A finish reason without [DONE] is accepted, because some OpenAI-compatible
servers close the connection after it; the usage chunk may then be missing."
  (let ((options (make-hash-table :test #'equal)))
    (setf (gethash "include_usage" options) t
          (gethash "stream" body) t
          (gethash "stream_options" body) options))
  (let ((tally (%make-tally))
        (calls '())                     ; (index id name arguments-stream extra-content)
        (finish nil)
        (done nil)
        (usage nil))
    (%stream-events
     url headers (jzon:stringify body) label tally stay-local
     (lambda (data event)
       (declare (ignore event))
       (let ((chunk (if (equal data "[DONE]")
                        (progn (setf done t) nil)
                        (%event-json label data))))
         (when (hash-table-p chunk)
           (when (hash-table-p (gethash "error" chunk))
             (error (%error-event label data)))
           (let* ((choices (gethash "choices" chunk))
                  (choice (and (vectorp choices) (plusp (length choices)) (aref choices 0)))
                  (delta (and (hash-table-p choice) (gethash "delta" choice))))
             (when (hash-table-p delta)
               (%take-text tally (gethash "content" delta))
               (let ((pieces (gethash "tool_calls" delta)))
                 (when (vectorp pieces)
                   (loop for tc across pieces
                         for index = (or (gethash "index" tc) 0)
                         for fn = (gethash "function" tc)
                         for call = (or (find index calls :key #'first)
                                        (let ((new (list index nil nil (make-string-output-stream) nil)))
                                          (push new calls)
                                          new))
                         do (a:when-let ((id (gethash "id" tc))) (setf (second call) id))
                            ;; Kept as sent, from whichever piece of the call carries it (#1368).
                            (a:when-let ((extra (gethash "extra_content" tc)))
                              (setf (fifth call) extra))
                            (when (hash-table-p fn)
                              (a:when-let ((name (gethash "name" fn)))
                                (setf (third call) name)
                                (%count-output tally name))
                              (a:when-let ((args (gethash "arguments" fn)))
                                (when (stringp args)
                                  (write-string args (fourth call))
                                  (%count-output tally args))))))))
             (when (and (hash-table-p choice) (stringp (gethash "finish_reason" choice)))
               (setf finish (gethash "finish_reason" choice))))
           (let ((u (gethash "usage" chunk)))
             (when (hash-table-p u)
               (setf usage u
                     (%tally-input tally) (gethash "prompt_tokens" u)
                     (%tally-output tally) (gethash "completion_tokens" u)
                     (%tally-cache-read tally)
                     (let ((details (gethash "prompt_tokens_details" u)))
                       (and (hash-table-p details) (gethash "cached_tokens" details))))))))))
    (unless (or done finish) (error (%ended-early label tally)))
    (let ((parsed (make-hash-table :test #'equal))
          (choice (make-hash-table :test #'equal))
          (message (make-hash-table :test #'equal)))
      (setf (gethash "content" message) (get-output-stream-string (%tally-text tally)))
      (when calls
        (setf (gethash "tool_calls" message)
              (coerce (loop for (nil id name args extra) in (sort (copy-list calls) #'< :key #'first)
                            collect (let ((tc (make-hash-table :test #'equal))
                                          (fn (make-hash-table :test #'equal)))
                                      (setf (gethash "name" fn) name
                                            (gethash "arguments" fn) (get-output-stream-string args)
                                            (gethash "id" tc) id
                                            (gethash "function" tc) fn)
                                      (when extra (setf (gethash "extra_content" tc) extra))
                                      tc))
                      'vector)))
      (setf (gethash "message" choice) message
            (gethash "finish_reason" choice) finish
            (gethash "choices" parsed) (vector choice))
      (when usage (setf (gethash "usage" parsed) usage))
      (%parse-openai parsed))))

;;; --- request translation: neutral -> OpenAI JSON ------------------------
(defun %system-text (system)
  "SYSTEM as a plain string, whether it arrived as one or as a list of neutral parts (pre-publication issue 401).
Non-text parts are skipped: a system prompt is prose, and silently stringifying a tool_use
block into it would put vendor shapes in front of a model that did not ask for them."
  (if (stringp system)
      system
      (with-output-to-string (s)
        (dolist (part system)
          (when (eq (getf part :type) :text)
            (write-string (getf part :text) s))))))

(defun %oai-msg (role content)
  (let ((ht (make-hash-table :test #'equal)))
    (setf (gethash "role" ht) role (gethash "content" ht) content)
    ht))

(defun %oai-tool-call (id name input &optional extra-content)
  "An assistant tool_calls entry. OpenAI carries arguments as a JSON *string*. EXTRA-CONTENT,
the extra_content the server sent with the call, goes back as it came (#1368)."
  (let ((ht (make-hash-table :test #'equal))
        (fn (make-hash-table :test #'equal)))
    (setf (gethash "name" fn) name
          (gethash "arguments" fn)
          (jzon:stringify (or input (make-hash-table :test #'equal))))
    (setf (gethash "id" ht) id
          (gethash "type" ht) "function"
          (gethash "function" ht) fn)
    (when extra-content (setf (gethash "extra_content" ht) extra-content))
    ht))

(defun %oai-tool-result (tool-call-id content &optional is-error)
  "An OpenAI tool message. Its format has no field that marks a failed call, so a result with
IS-ERROR set says so in its CONTENT instead, which is the only place the model can see it
(#527). Anthropic's format has the field, and its adapter sets is_error."
  (let ((ht (make-hash-table :test #'equal)))
    (setf (gethash "role" ht) "tool"
          (gethash "tool_call_id" ht) tool-call-id
          (gethash "content" ht) (if is-error (concatenate 'string "Error: " content) content))
    ht))

(defun %oai-text-piece (text)
  (let ((ht (make-hash-table :test #'equal)))
    (setf (gethash "type" ht) "text" (gethash "text" ht) text)
    ht))

(defun %oai-image-piece (part)
  "{\"type\":\"image_url\",\"image_url\":{\"url\":U}}, U a data: URL of the bytes or the part's
URL (#995)."
  (let ((ht (make-hash-table :test #'equal))
        (image (make-hash-table :test #'equal)))
    (setf (gethash "url" image)
          (or (getf part :url)
              (format nil "data:~A;base64,~A" (getf part :media-type) (%base64 (getf part :data))))
          (gethash "type" ht) "image_url"
          (gethash "image_url" ht) image)
    ht))

(defun %message->openai (m)
  "Translate one neutral message into a LIST of OpenAI messages (tool results
expand into one role:\"tool\" message each)."
  (let ((role (role m)) (content (content m)))
    (if (stringp content)
        (list (%oai-msg role content))
        (let ((texts '()) (tool-calls '()) (tool-msgs '()) (pieces '()))
          (dolist (part content)
            (ecase (getf part :type)
              (:text (push (getf part :text) texts)
                     (push (%oai-text-piece (getf part :text)) pieces))
              (:image (push (%oai-image-piece part) pieces))
              (:tool-use
               (push (%oai-tool-call (getf part :id) (getf part :name)
                                     (getf part :input) (getf part :extra-content))
                     tool-calls))
              (:tool-result
               (push (%oai-tool-result (getf part :tool-use-id)
                                       (getf part :content)
                                       (getf part :is-error))
                     tool-msgs))))
          ;; Tool results become role:"tool" messages, which hold text only, so an image beside
          ;; them would be lost: refused instead (#995). Anthropic takes that mix.
          (when (and tool-msgs (some #'image-part-p content))
            (error 'praxeon/conditions:image-input-unsupported
                   :provider "OPENAI-COMPATIBLE"
                   :detail "an image in the same message as tool results, which this API sends as text-only tool messages; send the image in a user message of its own"))
          (if tool-msgs
              (nreverse tool-msgs)
              (let ((ht (make-hash-table :test #'equal)))
                (setf (gethash "role" ht) role
                      (gethash "content" ht)
                      ;; With an image, content is an array of parts in their order (#995).
                      ;; Without one it stays one string, so every body built before is
                      ;; unchanged.
                      (cond ((some #'image-part-p content) (coerce (nreverse pieces) 'vector))
                            (texts (format nil "~{~A~}" (nreverse texts)))
                            (t "")))
                (when tool-calls
                  (setf (gethash "tool_calls" ht)
                        (coerce (nreverse tool-calls) 'vector)))
                (list ht)))))))

(defun %messages->openai (messages system)
  ;; FAILING QUIET on the prefix marker (pre-publication issue 401, requirement 3). OpenAI-compatible servers
  ;; have no caller-controlled breakpoint -- caching, where it exists, is automatic and
  ;; server-side -- so `:cache t' is DROPPED here rather than translated or rejected. The
  ;; call succeeds and costs what it costs; what tells a caller the hint went nowhere is
  ;; COMPLETION-CACHE-WRITE-TOKENS coming back NIL, not an error.
  ;;
  ;; A system prompt given as PARTS is flattened to text, because this API takes a string.
  ;; Flattening loses only the marker, which had no destination here anyway.
  (let ((out '()))
    (when (and system (plusp (length system)))
      (push (%oai-msg "system" (%system-text system)) out))
    (dolist (m messages)
      (dolist (om (%message->openai m))
        (push om out)))
    (coerce (nreverse out) 'vector)))

(defun %oai-tool-spec (spec)
  (let ((ht (make-hash-table :test #'equal))
        (fn (make-hash-table :test #'equal)))
    (setf (gethash "name" fn) (tool-spec-name spec)
          (gethash "description" fn) (tool-spec-description spec)
          (gethash "parameters" fn) (or (tool-spec-schema spec)
                                        (%empty-object-schema)))
    (setf (gethash "type" ht) "function"
          (gethash "function" ht) fn)
    ht))

;;; --- response translation: OpenAI JSON -> neutral -----------------------
(defun %parse-json-args (s)
  "Parse an OpenAI tool-call arguments JSON string into a hash-table. No arguments, or an empty
string, is an empty object. A string that is not JSON signals PROVIDER-REQUEST-FAILED, whose report
gives its length and never its text: arguments cut off by the token limit (finish_reason
\"length\") would otherwise reach the tool as an empty object, as if the model had asked for
nothing, where an Anthropic reply cut off the same way signals."
  (if (and (stringp s) (plusp (length s)))
      (handler-case (jzon:parse s)
        (error ()
          (error 'praxeon/conditions:provider-request-failed
                 :detail (format nil "OpenAI-compatible response: a tool call's arguments are not JSON, ~D characters"
                                 (length s)))))
      (make-hash-table :test #'equal)))

(defun %parse-openai (parsed)
  (let* ((choices (gethash "choices" parsed))
         (choice (when (and choices (plusp (length choices))) (elt choices 0)))
         (message (when choice (gethash "message" choice)))
         (raw-text (when message (gethash "content" message)))
         (tool-calls (when message (gethash "tool_calls" message)))
         (calls '()))
    (when tool-calls
      (map nil
           (lambda (tc)
             (let ((fn (gethash "function" tc)))
               (push (make-tool-call
                      :id (or (gethash "id" tc) "")
                      :name (gethash "name" fn)
                      :arguments (%parse-json-args (gethash "arguments" fn))
                      :extra-content (gethash "extra_content" tc))
                     calls)))
           tool-calls))
    (let ((usage (gethash "usage" parsed)))
      (make-completion :text (if (stringp raw-text) raw-text "")
                       :tool-calls (nreverse calls)
                       :stop-reason (%openai-stop-reason
                                     (when choice (gethash "finish_reason" choice)))
                       :input-tokens (and usage (gethash "prompt_tokens" usage))
                       :output-tokens (and usage (gethash "completion_tokens" usage))
                       ;; Cache accounting, where the server offers any (pre-publication issue 401). OpenAI
                       ;; reports automatic caching as prompt_tokens_details.cached_tokens
                       ;; and has no write count at all, so CACHE-WRITE-TOKENS stays NIL
                       ;; here -- which is the honest answer rather than a zero. A local
                       ;; runtime reporting neither leaves both NIL and nothing pretends
                       ;; otherwise.
                       :cache-read-tokens
                       (let ((details (and usage (gethash "prompt_tokens_details" usage))))
                         (and details (gethash "cached_tokens" details)))
                       :cache-write-tokens nil))))

(defun %openai-stop-reason (s)
  (cond ((null s) :end)
        ((equal s "stop") :end)
        ((equal s "tool_calls") :tool-use)
        ((equal s "length") :max-tokens)
        ((equal s "content_filter") :refusal)
        (t :other)))

(defvar *provider-role* nil
  "The agent ROLE currently being resolved from the environment (a string like
\"translate\" or \"scribe\"), or NIL for the global default. Bound by
MAKE-PROVIDER-FROM-ENV so per-agent env vars win -- see %ENV-FOR. This is how one
process runs several agents, each on its own model.

DELIBERATELY NOT CARRIED ACROSS A THREAD BOUNDARY (#158), and not registered with
aion/dynamic. It is not an ambient \"current agent\": MAKE-PROVIDER-FROM-ENV and
MAKE-EMBEDDING-PROVIDER-FROM-ENV each bind it from their own ROLE argument for the length of
that one call, and bind it to NIL when no ROLE is given. So a value inherited by a child
thread would be overwritten before anything read it. A child that needs a role's provider
gets it the way embedding.lisp prescribes: resolve the provider on the thread that owns the
role, and pass the provider in.")

(defun %getenv (name)
  "The value of the environment variable NAME, or NIL when it is unset or empty.
An empty value is treated as unset, so that clearing a variable by setting it to the empty
string does not make an empty model name or key."
  (let ((v (uiop:getenv name)))
    (and v (plusp (length v)) v)))

(defun %shared-impl ()
  "The lowercased name of the backend PRAXEON_LLM_IMPL selects, \"anthropic\" when unset."
  (string-downcase (or (%getenv "PRAXEON_LLM_IMPL") "anthropic")))

(defun %env-name (impl)
  "IMPL, a backend's name, as it appears in a PRAXEON_<IMPL>_ variable: upper case, with each hyphen
an underscore, because a shell variable cannot contain a hyphen. \"openai-responses\" becomes
OPENAI_RESPONSES (#1373); the names without a hyphen are as before."
  (substitute #\_ #\- (string-upcase impl)))

(defun %env-for (impl suffix)
  "The chat setting SUFFIX for backend IMPL, most specific first (#290):
PRAXEON_<ROLE>_<SUFFIX> when a role is being resolved, then PRAXEON_<IMPL>_<SUFFIX>, then
the shared PRAXEON_LLM_<SUFFIX>. The shared level applies only when IMPL is the backend
PRAXEON_LLM_IMPL names, because the shared settings were configured for that backend."
  (or (and *provider-role*
           (%getenv (format nil "PRAXEON_~:@(~A~)_~A" *provider-role* suffix)))
      (%getenv (format nil "PRAXEON_~A_~A" (%env-name impl) suffix))
      (and (string-equal impl (%shared-impl))
           (%getenv (format nil "PRAXEON_LLM_~A" suffix)))))

(defun env-setting (impl suffix &key role)
  "The chat setting SUFFIX (\"API_KEY\", \"MODEL\", ...) for backend IMPL and ROLE, resolved
the way MAKE-PROVIDER-FROM-ENV resolves it (see %ENV-FOR). For code that builds a provider
itself and has to follow the same rules."
  (let ((*provider-role* (and role (string role))))
    (%env-for impl suffix)))

(defun %required-key (impl)
  "The API key for backend IMPL through %ENV-FOR. Signals MISSING-PROVIDER-KEY when IMPL is
not the shared backend and no key applies to it; the error lists the variables that would.
For the shared backend a missing key is left to the request, as before."
  (or (%env-for impl "API_KEY")
      (if (string-equal impl (%shared-impl))
          nil
          (error 'praxeon/conditions:missing-provider-key
                 :impl impl :role *provider-role*
                 :variables (append
                             (and *provider-role*
                                  (list (format nil "PRAXEON_~:@(~A~)_API_KEY" *provider-role*)))
                             (list (format nil "PRAXEON_~A_API_KEY" (%env-name impl))))))))

(defun offline-p ()
  "True when PRAXEON_OFFLINE is on: 1, true, yes or on, in any case (#1455).

While it is on, a chat, embedding or rerank provider made without a model named for it signals
MISSING-PROVIDER-SETTING instead of using its backend's default model, so an offline deployment
runs only the models it named. While it is on, a provider also reaches only an allowed host:
see CHECK-OFFLINE-URL (#1459)."
  (let ((value (%getenv "PRAXEON_OFFLINE")))
    (and value
         (member (string-trim " " value) '("1" "true" "yes" "on") :test #'string-equal)
         t)))

(defun offline-hosts ()
  "The host names PRAXEON_OFFLINE_HOSTS allows while PRAXEON_OFFLINE is on (#1459): a
comma-separated list such as \"llama-chat,llama-embed.rag.svc.cluster.local\", each entry
trimmed and lowercased, with empty entries dropped. Loopback hosts are allowed without an entry."
  (let ((value (%getenv "PRAXEON_OFFLINE_HOSTS")))
    (and value
         (loop for start = 0 then (1+ comma)
               for comma = (position #\, value :start start)
               for entry = (string-downcase (string-trim '(#\Space #\Tab) (subseq value start comma)))
               when (plusp (length entry)) collect entry
               while comma))))

(defun %proxied-p (url)
  "True when a request to URL would go through a configured proxy: dexador has one, from
HTTPS_PROXY or HTTP_PROXY, and aion/http-client's PROXY-ARGUMENTS does not exempt URL from it."
  (and dexador.util:*default-proxy*
       (not (member :proxy (http:proxy-arguments url)))
       t))

(defun check-offline-url (url)
  "Signal PRAXEON/CONDITIONS:OFFLINE-HOST-REFUSED when PRAXEON_OFFLINE is on and a request to URL
would reach a host that is not allowed (#1459). Return URL otherwise. Nothing is checked while
PRAXEON_OFFLINE is off.

The allowed hosts are loopback ones, by ENDPOINT-LOOPBACK-P's rule, and the names in
PRAXEON_OFFLINE_HOSTS (OFFLINE-HOSTS), compared exactly, ignoring case. A URL that does not parse
is refused, because its host cannot be checked. An allowed host that is not loopback is refused
too while a proxy is configured and would be used for it (%PROXIED-P), because the request would
reach the proxy, which is not on the list. A loopback request never uses a proxy
(LOCAL-REQUEST-ARGUMENTS), so a proxy does not matter for it.

Called when each provider is made, and again by LOCAL-REQUEST-ARGUMENTS for each request, so a
provider made before PRAXEON_OFFLINE was turned on is checked too. Decided from the URL's text:
no name is resolved."
  (when (offline-p)
    (let ((endpoint (ignore-errors (parse-endpoint url))))
      (cond ((null endpoint)
             (error 'praxeon/conditions:offline-host-refused :url url :reason :unparseable))
            ((endpoint-loopback-p endpoint))
            ((not (member (endpoint-host endpoint) (offline-hosts) :test #'string-equal))
             (error 'praxeon/conditions:offline-host-refused
                    :url url :host (endpoint-host endpoint) :reason :not-allowed))
            ((%proxied-p url)
             (error 'praxeon/conditions:offline-host-refused
                    :url url :host (endpoint-host endpoint) :reason :proxy)))))
  url)

(defun check-provider-url (url &optional (what "the provider's base URL"))
  "The check a provider's URL gets when the provider is made: CHECK-OFFLINE-URL, and then, for a
URL that is given, PARSE-ENDPOINT, whose error is signalled whether or not PRAXEON_OFFLINE is on.
So a URL whose host cannot be told, such as \"http://::1:11434/v1\" without brackets, is refused
where it was written and not at the first request (#1459). NIL passes while PRAXEON_OFFLINE is off.
WHAT is what the error calls the URL. Returns URL."
  (check-offline-url url)
  (when url (parse-endpoint url what))
  url)

(defun %check-provider (p)
  "CHECK-PROVIDER-URL for where provider P sends (#1459). A provider that does not send over HTTP,
such as one that runs in this process, is not checked (PROVIDER-URL's second value). One that does
is checked even when its URL is NIL, so that while PRAXEON_OFFLINE is on CHECK-OFFLINE-URL refuses a
missing URL as :UNPARSEABLE, as it refuses one that does not parse."
  (multiple-value-bind (url http) (provider-url p)
    (when http
      (check-provider-url url (format nil "the base URL of the ~(~A~) provider" (type-of p)))))
  p)

;;; Each kind of provider is checked when it is made, after every INITIALIZE-INSTANCE method has
;;; filled in its URL: an :AROUND method on the base class runs outside the subclasses' :AFTER
;;; methods, which is where OPENAI-CONNECTION sets its base URL (#1459).
(defmethod initialize-instance :around ((p provider) &key)
  (%check-provider (call-next-method)))

(defun %setting-or-default (impl setting found default variables)
  "FOUND, a setting read for backend IMPL, or else DEFAULT, or else signal
MISSING-PROVIDER-SETTING naming SETTING and VARIABLES. A model's DEFAULT is not used while
PRAXEON_OFFLINE is on; pass it as NIL then (see %MODEL-OR-DEFAULT)."
  (or found
      default
      (error 'praxeon/conditions:missing-provider-setting
             :impl impl :role *provider-role* :setting setting :variables variables)))

(defun %model-or-default (impl found default variables &optional (setting "model"))
  "FOUND, the model read for backend IMPL, or else DEFAULT, except while PRAXEON_OFFLINE is on,
when only FOUND is accepted. Signals MISSING-PROVIDER-SETTING naming SETTING (\"model\",
\"embedding model\" or \"rerank model\") when neither applies (#1455)."
  (cond (found found)
        ((offline-p)
         (error 'praxeon/conditions:missing-provider-setting
                :impl impl :role *provider-role* :setting setting :variables variables
                :offline t))
        (t (%setting-or-default impl setting nil default variables))))

(defun %chat-variables (impl suffix)
  "The variables %ENV-FOR reads for the chat setting SUFFIX of backend IMPL, most specific
first, for a MISSING-PROVIDER-SETTING to list."
  (append (and *provider-role*
               (list (format nil "PRAXEON_~:@(~A~)_~A" *provider-role* suffix)))
          (list (format nil "PRAXEON_~A_~A" (%env-name impl) suffix))
          (and (string-equal impl (%shared-impl))
               (list (format nil "PRAXEON_LLM_~A" suffix)))))

(defun make-openai-from-env (impl &optional default-base-url key-required)
  "An OPENAI-COMPATIBLE provider configured for IMPL (a name like \"openrouter\").
Reads PRAXEON_<IMPL>_{MODEL,API_KEY,BASE_URL} and the shared PRAXEON_LLM_* as %ENV-FOR
describes, then DEFAULT-BASE-URL. The model defaults as %OAI-DEFAULT-MODEL says, and not at all
while PRAXEON_OFFLINE is on. A model or base URL that is needed and has no default signals
MISSING-PROVIDER-SETTING (#1455). KEY-REQUIRED is true for a hosted
service, where a missing key is reported at construction (see %REQUIRED-KEY); a local server
usually needs none."
  (make-instance 'openai-compatible
                 :impl impl
                 :model (%model-or-default impl (%env-for impl "MODEL") (%oai-default-model impl)
                                           (%chat-variables impl "MODEL"))
                 :base-url (%setting-or-default impl "base URL" (%env-for impl "BASE_URL")
                                                default-base-url
                                                (%chat-variables impl "BASE_URL"))
                 :api-key (if key-required
                              (%required-key impl)
                              (%env-for impl "API_KEY"))
                 :reasoning-effort (%env-for impl "REASONING_EFFORT")))

;;; --------------------------------------------------------------------------
;;; Provider selection from the environment
;;;
;;; PRAXEON_LLM_IMPL   picks the implementation (default "anthropic").
;;; PRAXEON_LLM_MODEL  the vendor model id (per-impl; falls back to *default-model*).
;;; PRAXEON_LLM_API_KEY the key (Anthropic x-api-key / OpenAI Bearer).
;;; The PRAXEON_LLM_* settings apply only to the backend PRAXEON_LLM_IMPL names (#290).
;;;
;;; A new vendor is a new PROVIDER class plus a constructor registered here --
;;; the whole selection layer stays provider-neutral.
;;; --------------------------------------------------------------------------
(defvar *provider-impls* '()
  "Alist of lowercased impl name -> a thunk returning a fresh PROVIDER.")

(defun register-provider-impl (name constructor)
  "Register CONSTRUCTOR (a function of no arguments returning a PROVIDER) under
NAME, for PRAXEON_LLM_IMPL selection. Returns NAME."
  (let ((key (string-downcase name)))
    (setf *provider-impls*
          (acons key constructor
                 (remove key *provider-impls* :key #'car :test #'string=))))
  name)

(defun make-provider-from-env (&key role)
  "Construct the provider for an agent ROLE (a string/keyword/symbol naming the agent,
e.g. :translate or \"scribe\"), or the global default when ROLE is NIL. Resolution is
per-role first: the impl comes from PRAXEON_<ROLE>_IMPL else PRAXEON_LLM_IMPL, and the
chosen constructor then reads PRAXEON_<ROLE>_{MODEL,API_KEY,AUTH,BASE_URL,EXTRA_BODY}, then
PRAXEON_<IMPL>_*, then the shared PRAXEON_LLM_* when the role's backend is the shared one
(see %ENV-FOR). So one process can run several agents, each on its
own model/vendor; NIL role reproduces the old single-provider behavior."
  (let* ((*provider-role* (and role (string role)))
         (impl (or (and *provider-role*
                        (%getenv (format nil "PRAXEON_~:@(~A~)_IMPL" *provider-role*)))
                   (%shared-impl)))
         (ctor (cdr (assoc (string-downcase impl) *provider-impls*
                           :test #'string=))))
    (unless ctor
      (error 'praxeon/conditions:deliberation-failure
             :detail (format nil "no LLM impl registered for impl=~A~@[ (role ~A)~]"
                             impl role)))
    (funcall ctor)))

(defun make-anthropic-from-env ()
  "An ANTHROPIC provider from the environment. Reads PRAXEON_ANTHROPIC_{MODEL,
API_KEY}, and the shared PRAXEON_LLM_* when anthropic is the shared backend."
  (make-instance 'anthropic
                 :model (%model-or-default "anthropic" (%env-for "anthropic" "MODEL")
                                           *default-model* (%chat-variables "anthropic" "MODEL"))
                 :api-key (%required-key "anthropic")))

(register-provider-impl "anthropic" #'make-anthropic-from-env)
(register-provider-impl "openai"
                        (lambda () (make-openai-from-env "openai")))
(register-provider-impl "ollama"
                        (lambda () (make-openai-from-env "ollama" "http://localhost:11434/v1")))
;; A llama.cpp llama-server (#1455), which serves /v1/chat/completions, /v1/embeddings and
;; /v1/rerank for the model it was started with. Its default address is 127.0.0.1:8080. No
;; default model: name the one the server was started with, in PRAXEON_LLAMA_CPP_MODEL or
;; PRAXEON_LLM_MODEL.
(register-provider-impl "llama-cpp"
                        (lambda () (make-openai-from-env "llama-cpp" "http://127.0.0.1:8080/v1")))
(register-provider-impl "openrouter"
                        (lambda () (make-openai-from-env "openrouter" "https://openrouter.ai/api/v1" t)))
;; Meta's Model API, OpenAI-compatible at https://api.meta.ai/v1 (#678). Hosted, so the key is
;; required. Its default model is muse-wonder-1.0, and it accepts no forced tool choice.
(register-provider-impl "meta"
                        (lambda () (make-openai-from-env "meta" "https://api.meta.ai/v1" t)))
;; OpenAI's Responses API (#1373). Its own settings, PRAXEON_OPENAI_RESPONSES_*, and a key is
;; required, as for any hosted backend.
(register-provider-impl "openai-responses"
                        (lambda () (make-instance 'openai-responses
                                                  :api-key (%required-key "openai-responses"))))

;;; --------------------------------------------------------------------------
;;; Introspection (provider-neutral)
;;; --------------------------------------------------------------------------
(defgeneric model-of (provider)
  (:documentation "The model id string PROVIDER will use for a completion, or NIL
if it does not advertise one."))
(defmethod model-of ((p provider)) nil)   ; graceful fallback for any provider
(defmethod model-of ((p anthropic)) (anthropic-model p))
(defmethod model-of ((p openai-connection)) (oai-model p))
