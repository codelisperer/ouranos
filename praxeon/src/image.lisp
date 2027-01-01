;;;; image.lisp --- image generation behind a neutral protocol, and a generate-image means (#758).
;;;;
;;;; An app gives an agent the means "generate-image". The model calls it with a prompt and,
;;;; optionally, a shape and a quality. The means asks an IMAGE-PROVIDER for the image, hands
;;;; the result to a function the app supplies, and tells the model what was made in a few
;;;; words. The model never sees the image bytes: a means returns a string to the model, and
;;;; the bytes belong to the app, which stores and serves them (praxeon persists nothing).
;;;;
;;;; THE BYTES ARE PASSED THROUGH AS THE PROVIDER SENT THEM. They are decoded from base64 and
;;;; never re-encoded, so provenance metadata a provider embeds in the file, such as C2PA,
;;;; reaches the app unchanged.
;;;;
;;;; A CONTENT-POLICY REFUSAL IS A TYPED RESULT. IMAGE-REFUSED is a TOOL-ERROR-RESULT, so inside a
;;;; turn the model is told the request was refused and can explain that, and the turn goes on.
;;;; A caller of GENERATE-IMAGE outside a turn handles IMAGE-REFUSED like any condition. Any other
;;;; failed request is PROVIDER-REQUEST-FAILED, as for the chat providers (#719). When the
;;;; service is busy (429), fails on its side (5xx) or does not answer, the failure is an
;;;; IMAGE-REQUEST-FAILED, and inside a turn the means turns it into an error result that tells
;;;; the model to try again later, so the turn goes on. Nothing is retried automatically.
;;;;
;;;; COST. The app chooses which qualities the model may ask for (REGISTER's :QUALITIES), and the
;;;; tool schema offers only those. A request for any other quality is refused before it is sent.
;;;;
;;;; USAGE. Each request that succeeds emits one :IMAGE-USAGE event through praxeon/event, with
;;;; the provider, the model, the number of images, the size and quality the provider reports,
;;;; the token counts it reports, :COST when it is known, and the call's :ID, :PRINCIPAL and
;;;; :AGENT as on :TOOL-RESULT. OpenAI reports no cost, so for a model in *OPENAI-IMAGE-PRICES*
;;;; praxeon computes one from the token counts and OpenAI's published per-token prices, and the
;;;; event says so with :ESTIMATED T. For a model not in the table :COST is absent rather than 0.
;;;; A refused or failed request emits no :IMAGE-USAGE event, because the provider reports no
;;;; usage with an error; whether a provider charges for a refused request is its own policy,
;;;; which praxeon cannot see.
;;;;
;;;; LOGGING follows docs/logging.md: kinds, counts, lengths, status and durations. The prompt,
;;;; the revised prompt and the image bytes are never logged.
;;;;
;;;; REFERENCE IMAGES. A request can carry reference images, to edit an image or to make a
;;;; variation of it or a new image in its style, and a mask marking the part of the first one
;;;; to replace. OpenAI takes these at /images/edits as multipart/form-data. Its /images/variations
;;;; served only DALL-E, which OpenAI shut down on 2026-05-12, so a variation is an edit whose
;;;; prompt asks for one. Inside a turn the model names reference images by the references the app
;;;; gave it, and the app's RESOLVE-REFERENCE turns each into bytes, so the model reaches only the
;;;; images the app lets it.
;;;;
;;;; PROVIDERS. OpenAI's Image API is here; Google's Gemini API is in image-google.lisp. Each
;;;; reads only its own key variables, so a key set up for one vendor is never sent to another.

(cl:defpackage #:praxeon/image
  (:use #:cl)
  (:local-nicknames (#:actor #:praxeon/actor)
                    (#:cnd #:praxeon/conditions)
                    (#:evt #:praxeon/event)
                    (#:llm #:praxeon/llm)
                    (#:http #:aion/http-client)
                    (#:jzon #:com.inuoe.jzon)
                    (#:b64 #:cl-base64)
                    (#:log #:aion/log))
  (:export
   ;; the protocol
   #:image-provider #:image-provider-name #:image-model-of #:generate-images
   #:image-request #:make-image-request #:image-request-prompt #:image-request-size
   #:image-request-quality #:image-request-count #:image-request-references
   #:image-request-mask
   #:reference-image #:make-reference-image #:reference-image-octets
   #:reference-image-media-type #:reference-image-name #:*max-reference-bytes*
   #:*max-reference-total-bytes*
   #:*max-references* #:image-input-invalid
   #:image-result #:image-result-octets #:image-result-media-type
   #:image-result-revised-prompt #:image-result-provider #:image-result-model
   #:image-result-size #:image-result-quality #:image-result-cost
   #:image-result-cost-estimated-p
   #:generate-image #:image-provider-max-references #:image-provider-accepts-mask-p
   ;; a refusal, and a reply with no image for another reason
   #:image-refused #:image-refused-provider #:image-refused-code #:image-refused-stage
   #:image-refused-categories
   #:image-not-made #:image-not-made-provider #:image-not-made-reason
   ;; the service busy, failing or not answering
   #:image-request-failed #:image-request-failed-kind #:image-request-failed-retry-after
   ;; OpenAI
   #:openai-images #:make-openai-images #:openai-images-from-env #:image-post
   #:openai-image-request-body #:openai-image-edit-body #:edit-body-fields #:edit-body-files
   #:*openai-image-model* #:*openai-images-base-url*
   #:*openai-images-read-timeout* #:*max-bytes-per-image*
   #:*openai-image-prices* #:openai-image-cost
   ;; Google (image-google.lisp)
   #:google-images #:make-google-images #:google-images-from-env #:google-image-request-body
   #:*google-image-model* #:*google-images-base-url* #:*google-max-references*
   #:*google-image-prices* #:google-image-cost
   ;; the means
   #:register #:register-openai-image #:register-google-image #:*description*))

(cl:in-package #:praxeon/image)

;;; --- the protocol -------------------------------------------------------------------------

(defclass image-provider () ()
  (:documentation "A service that turns a prompt into images. A backend subclasses this and
supplies a method for GENERATE-IMAGES, IMAGE-PROVIDER-NAME and IMAGE-MODEL-OF."))

;;; Checked when made, while PRAXEON_OFFLINE is on (#1459): the provider's URL must name an allowed
;;; host. An :AROUND method, so it runs after every INITIALIZE-INSTANCE method has filled the URL in.
;;; A provider that sends over HTTP is checked even when its URL is NIL (LLM:PROVIDER-URL's second
;;; value), so a missing URL is refused rather than skipped.
(defmethod initialize-instance :around ((p image-provider) &key)
  (let ((p (call-next-method)))
    (multiple-value-bind (url http) (llm:provider-url p)
      (when http (llm:check-provider-url url)))
    p))

(defgeneric image-provider-name (provider)
  (:documentation "The provider's name, a lowercase string such as \"openai\", for events and
logs."))

(defgeneric image-model-of (provider)
  (:documentation "The model PROVIDER sends requests to, as a string."))

(defgeneric generate-images (provider request)
  (:documentation "Ask PROVIDER for the images REQUEST describes. Returns two values: a list of
IMAGE-RESULTs, and a plist of what the provider reported about the request, with the keys
:SIZE, :QUALITY, :INPUT-TOKENS, :OUTPUT-TOKENS and :COST, each present only when known, and
:ESTIMATED T when the backend computed :COST from a price table rather than the provider
reporting it. :COST is in US dollars.
Signals IMAGE-REFUSED for a content-policy refusal and PROVIDER-REQUEST-FAILED for any other
failed request. Call GENERATE-IMAGE rather than this: it emits the usage event and logs."))

(defstruct (image-request (:constructor make-image-request
                              (&key prompt (size :auto) (quality :auto) (count 1)
                                    references mask)))
  "What to generate. PROMPT is a string. SIZE is :SQUARE, :PORTRAIT, :LANDSCAPE, :AUTO or a
\"WIDTHxHEIGHT\" string the provider accepts. QUALITY is :LOW, :MEDIUM, :HIGH or :AUTO, or a
string the provider accepts. COUNT is the number of images. REFERENCES is a list of
REFERENCE-IMAGEs the new images are made from, such as an image to edit, or NIL to generate
from the prompt alone. MASK is a REFERENCE-IMAGE whose transparent pixels mark the part of the
first reference to replace, or NIL."
  prompt size quality count references mask)

;;; --- reference images ---------------------------------------------------------------------

(define-condition image-input-invalid (cnd:tool-error-result) ()
  (:documentation "A reference image or a mask cannot be sent, so no request was made (#758).
TEXT says why, without the image's contents.

It is a TOOL-ERROR-RESULT with outcome :NOT-RUN, so inside a turn the model is told why the
image could not be used and the turn goes on. A caller of GENERATE-IMAGE outside a turn handles
it as any condition."))

(defun %invalid (control &rest args)
  (error 'image-input-invalid :outcome :not-run
                              :text (apply #'format nil control args)))

(defparameter *max-reference-bytes* (* 50 1024 1024)
  "The largest reference image or mask, in bytes. OpenAI's Image API reference gives under 50 MB
for each image and mask sent to /images/edits.")

(defparameter *max-references* 16
  "The most reference images one request may send. OpenAI's Image API reference allows up to 16
for its GPT Image models. A provider that takes fewer says so with
IMAGE-PROVIDER-MAX-REFERENCES.")

(defgeneric image-provider-max-references (provider)
  (:documentation "The most reference images PROVIDER takes in one request.")
  (:method ((provider t)) *max-references*))

(defgeneric image-provider-accepts-mask-p (provider)
  (:documentation "True when PROVIDER takes a mask with its reference images. A provider that
does not refuses a request with one, as IMAGE-INPUT-INVALID, before anything is sent.")
  (:method ((provider t)) t))

(defparameter *max-reference-total-bytes* (* 64 1024 1024)
  "The most bytes of reference images and mask together in one request. Sixteen files of 50 MB
would be 800 MB, held in memory twice while the request is built, so this bounds what one call
can make the image hold. An app that edits larger images can raise it.")

(defun %octets-start-with-p (octets prefix &optional (start 0))
  (and (<= (+ start (length prefix)) (length octets))
       (every #'= prefix (subseq octets start (+ start (length prefix))))))

(defun %sniff-media-type (octets)
  "The media type the first bytes of OCTETS show: image/png, image/jpeg or image/webp, or NIL."
  (cond ((%octets-start-with-p octets #(137 80 78 71 13 10 26 10)) "image/png")
        ((%octets-start-with-p octets #(255 216 255)) "image/jpeg")
        ((and (%octets-start-with-p octets #(82 73 70 70))            ; RIFF
              (%octets-start-with-p octets #(87 69 66 80) 8))         ; WEBP
         "image/webp")))

(defstruct (reference-image (:constructor %make-reference-image (octets media-type name)))
  "An image sent with a request, as a reference to edit or to make a variation of, or as a mask.
OCTETS are the file's bytes and MEDIA-TYPE is read from those bytes. NAME labels the image in the
reasons IMAGE-INPUT-INVALID gives and is never sent: the provider is given a file name praxeon
makes, such as image-1.png. Make one with MAKE-REFERENCE-IMAGE."
  octets media-type name)

(defun make-reference-image (octets &key (name "image"))
  "A REFERENCE-IMAGE of OCTETS, a vector of (unsigned-byte 8). Its media type is read from the
file's own first bytes, not taken from the caller, because a provider refuses a file whose
declared type is wrong. Signals IMAGE-INPUT-INVALID unless OCTETS are a PNG, JPEG or WebP file
of at most *MAX-REFERENCE-BYTES*. NAME labels the image in those reasons; it is not sent."
  (unless (and (typep octets '(vector (unsigned-byte 8))) (plusp (length octets)))
    (%invalid "The image ~S is empty or is not a file's bytes, so it was not sent." name))
  (when (> (length octets) *max-reference-bytes*)
    (%invalid "The image ~S is ~D bytes, over the limit of ~D, so it was not sent."
              name (length octets) *max-reference-bytes*))
  (let ((type (%sniff-media-type octets)))
    (unless type
      (%invalid "The image ~S is not a PNG, JPEG or WebP file, so it was not sent." name))
    (%make-reference-image octets type name)))

(defun %extension (image)
  (subseq (reference-image-media-type image) (length "image/")))

(defun %u32 (octets start)
  (logior (ash (aref octets start) 24) (ash (aref octets (+ start 1)) 16)
          (ash (aref octets (+ start 2)) 8) (aref octets (+ start 3))))

(defun %png-info (octets)
  "The width, height and whether it has an alpha channel, of the PNG file OCTETS, as three values,
read from its IHDR chunk and, for transparency given separately, a tRNS chunk before the image
data. NIL when the header cannot be read."
  (when (and (>= (length octets) 33)
             (%octets-start-with-p octets (map 'vector #'char-code "IHDR") 12))
    (let ((width (%u32 octets 16))
          (height (%u32 octets 20))
          (color-type (aref octets 25)))
      (values width height
              (and (or (member color-type '(4 6))     ; grey with alpha, colour with alpha
                       (%png-has-chunk-before-data-p octets "tRNS"))
                   t)))))

(defun %png-has-chunk-before-data-p (octets name)
  "True when the PNG file OCTETS has a chunk called NAME after its header and before its first
IDAT chunk. Each chunk is a 4-byte length, a 4-byte name, the data and a 4-byte checksum."
  (do ((at 33)) ((> (+ at 8) (length octets)) nil)
    (let ((kind (map 'string #'code-char (subseq octets (+ at 4) (+ at 8)))))
      (cond ((equal kind name) (return t))
            ((equal kind "IDAT") (return nil))
            (t (incf at (+ 12 (%u32 octets at))))))))

(defun %type-name (x)
  "The type of X on one line, for an error message that must not print X itself."
  (let ((*print-pretty* nil))
    (princ-to-string (type-of x))))

(defun %check-inputs (references mask &optional provider)
  "Signal IMAGE-INPUT-INVALID unless REFERENCES and MASK can be sent together, to PROVIDER when it
is given: no more references than it takes, and a mask only when it takes one. A REFERENCES or
MASK of the wrong type is a programming error, signalled as an ERROR that names the type it got
and never prints the object, which can be a 50 MB vector."
  (unless (listp references)
    (error "REFERENCES must be a list of REFERENCE-IMAGEs, not a ~A." (%type-name references)))
  (let ((bad (position-if-not #'reference-image-p references)))
    (when bad
      (error "REFERENCES must be REFERENCE-IMAGEs made with MAKE-REFERENCE-IMAGE; element ~D of ~D is a ~A."
             bad (length references) (%type-name (nth bad references)))))
  (when (and mask (not (reference-image-p mask)))
    (error "MASK must be a REFERENCE-IMAGE made with MAKE-REFERENCE-IMAGE, not a ~A."
           (%type-name mask)))
  (let ((max (if provider (image-provider-max-references provider) *max-references*)))
    (when (> (length references) max)
      (%invalid "~D reference images were given and at most ~D can be sent, so none were sent."
                (length references) max)))
  (when (and mask provider (not (image-provider-accepts-mask-p provider)))
    (%invalid "The ~A image provider takes no mask. Describe in the prompt which part to change, and leave the mask out."
              (image-provider-name provider)))
  (let ((total (reduce #'+ (if mask (cons mask references) references)
                       :key (lambda (r) (length (reference-image-octets r))))))
    (when (> total *max-reference-total-bytes*)
      (%invalid "The reference images and mask come to ~D bytes, over the limit of ~D for one request, so none were sent."
                total *max-reference-total-bytes*)))
  (when mask
    (unless references
      (%invalid "A mask marks part of a reference image to replace, and no reference image was given."))
    (let ((first (first references)))
      (unless (and (equal "image/png" (reference-image-media-type mask))
                   (equal "image/png" (reference-image-media-type first)))
        (%invalid "A mask and the image it applies to, the first reference, must both be PNG files."))
      (multiple-value-bind (mw mh alpha) (%png-info (reference-image-octets mask))
        (multiple-value-bind (iw ih) (%png-info (reference-image-octets first))
          (unless (and mw iw)
            (%invalid "The mask or the first reference image is not a readable PNG file."))
          (unless (and (= mw iw) (= mh ih))
            (%invalid "The mask is ~Dx~D and the first reference image is ~Dx~D; they must be the same size."
                      mw mh iw ih))
          (unless alpha
            (%invalid "The mask has no alpha channel, so it cannot mark which part to replace.")))))))

(defstruct (image-result (:constructor %make-image-result))
  "One generated image. OCTETS are the file's bytes as the provider sent them, and MEDIA-TYPE
their type, such as \"image/png\". REVISED-PROMPT is the prompt the provider says it used, or
NIL. SIZE and QUALITY are as the provider reported them, or NIL. COST is this image's share of
the request's cost in US dollars, as a rational: the request's cost divided evenly among its
images. It is NIL when the cost is not known. COST-ESTIMATED-P is true when praxeon computed COST
from a price table rather than the provider reporting it."
  octets media-type revised-prompt provider model size quality cost cost-estimated-p)

(define-condition image-refused (cnd:tool-error-result)
  ((provider :initarg :provider :initform nil :reader image-refused-provider)
   (code :initarg :code :initform nil :reader image-refused-code)
   (stage :initarg :stage :initform nil :reader image-refused-stage)
   (categories :initarg :categories :initform '() :reader image-refused-categories))
  (:report (lambda (c stream)
             (format stream "The ~A image provider refused the request under its content policy~@[ (code ~A)~]~@[ at the ~A stage~]~@[, categories: ~{~A~^, ~}~]."
                     (image-refused-provider c) (image-refused-code c) (image-refused-stage c)
                     (image-refused-categories c))))
  (:documentation "The provider refused to generate the image under its content policy (#758).

CODE is the provider's error code, such as \"moderation_blocked\". STAGE is where the provider
says it refused, such as \"input\" or \"output\", or NIL. CATEGORIES are the coarse labels it
gave, such as \"violence\", as strings. None of them holds the prompt.

It is a TOOL-ERROR-RESULT, so when the generate-image means signals it inside a turn the model
is told, in TEXT, that the request was refused and why, and the turn goes on. A caller of
GENERATE-IMAGE outside a turn handles it as any condition."))

(define-condition image-not-made (cnd:tool-error-result)
  ((provider :initarg :provider :initform nil :reader image-not-made-provider)
   (reason :initarg :reason :initform nil :reader image-not-made-reason))
  (:report (lambda (c stream)
             (format stream "The ~A image provider finished without an image~@[ (~A)~]."
                     (image-not-made-provider c) (image-not-made-reason c))))
  (:documentation "The provider answered without an image, for a reason that is not a refusal
under its content policy, such as Google's NO_IMAGE or IMAGE_OTHER finish reason (#758). REASON is
the provider's own short identifier, or NIL.

It is a TOOL-ERROR-RESULT with outcome :ERROR, because the request ran and may have been charged,
so inside a turn the model is told no image was made and the turn goes on."))

(defun %not-made (provider reason)
  (error 'image-not-made
         :provider provider :reason reason :outcome :error
         :text (format nil "The ~A image provider finished without making an image~@[ (reason ~A)~]. No image was made. Rephrase the request or try again, and tell the user if it keeps happening."
                       provider reason)))

(define-condition image-request-failed (cnd:provider-request-failed)
  ((kind :initarg :kind :initform nil :reader image-request-failed-kind)
   (retry-after :initarg :retry-after :initform nil :reader image-request-failed-retry-after))
  (:documentation "An image request failed in a way that may pass if it is tried again later.

KIND is :RATE-LIMITED for a 429, :SERVER-ERROR for a 5xx, and :NO-ANSWER when no response
arrived, such as after the read timeout or when the connection failed. RETRY-AFTER is the number
of seconds the service's Retry-After header asked the caller to wait, or NIL when it sent none or
sent a date.

It is a PROVIDER-REQUEST-FAILED, so a caller outside a turn handles it as before. Inside a turn
the generate-image means turns it into a TOOL-ERROR-RESULT, so the model can tell the user to try
again and the turn goes on. Praxeon does not retry the request. It answers AION/RETRY's
TRANSIENCE and RETRY-AFTER (#79), so an app that wants a retry can run GENERATE-IMAGE under
AION/RETRY:WITH-RETRY and have the service's Retry-After honoured."))

(defmethod aion/retry:transience ((c image-request-failed))
  "From KIND (#79): a 429 is :TRANSIENT, since the service refused the request without making
anything; a 5xx is what AION/HTTP-CLIENT:STATUS-TRANSIENCE says of its status, so a 503 is
:TRANSIENT and a 500 :UNKNOWN; and no answer at all is :UNKNOWN, since the service may have made
the image, and charged for it, before the connection was lost."
  (case (image-request-failed-kind c)
    (:rate-limited :transient)
    (:server-error (aion/http-client:status-transience (cnd:provider-request-failed-status c) nil))
    (:no-answer :unknown)))

(defmethod aion/retry:retry-after ((c image-request-failed))
  "The seconds the service's Retry-After header asked for, or NIL (#79)."
  (image-request-failed-retry-after c))

(defun %refusal-text (provider code stage categories)
  (format nil "The ~A image provider refused to create this image under its content policy~@[ (code ~A)~]~@[ at the ~A stage~]~@[; categories: ~{~A~^, ~}~]. No image was made. Tell the user it was refused, and do not retry the same request."
          provider code stage categories))

(defun %size-name (size)
  "SIZE as text for an event or a log: a keyword downcased, a string as is."
  (if (keywordp size) (string-downcase (symbol-name size)) size))

(defun generate-image (provider prompt &key (size :auto) (quality :auto) (count 1)
                                            references mask
                                            (id actor:*tool-call-id*)
                                            (principal actor:*principal*) agent)
  "Generate COUNT images from PROMPT with PROVIDER. Returns a list of IMAGE-RESULTs.

SIZE is :SQUARE, :PORTRAIT, :LANDSCAPE, :AUTO or a \"WIDTHxHEIGHT\" string; QUALITY is :LOW,
:MEDIUM, :HIGH or :AUTO, or a string the provider accepts. COUNT is from 1 to 10, the range
OpenAI's Image API accepts.

REFERENCES is a list of up to *MAX-REFERENCES* REFERENCE-IMAGEs to make the new images from: an
image to edit, or images whose subjects or style the prompt refers to. A variation of an image is
a request with that image as the reference and a prompt asking for a variation. MASK is a PNG
REFERENCE-IMAGE with an alpha channel, the size of the first reference, whose transparent pixels
mark the part of that image to replace. Signals IMAGE-INPUT-INVALID, before any request, when
they cannot be sent together.

Emits one :IMAGE-USAGE event for a request that succeeded, carrying ID, PRINCIPAL and AGENT
(the agent's name) as a :TOOL-RESULT event does; ID and PRINCIPAL default to the running tool
call's. Signals IMAGE-REFUSED for a content-policy refusal, IMAGE-REQUEST-FAILED when the
service is busy, fails on its side or does not answer, and PROVIDER-REQUEST-FAILED for any other
failure."
  (check-type prompt string)
  (check-type count (integer 1 10))
  (%check-inputs references mask provider)
  (let ((request (make-image-request :prompt prompt :size size :quality quality :count count
                                     :references references :mask mask))
        (name (image-provider-name provider))
        (model (image-model-of provider))
        (start (get-internal-real-time)))
    (flet ((ms () (round (* 1000 (- (get-internal-real-time) start))
                         internal-time-units-per-second)))
      (log:debug "image request" :provider name :model model :count count
                                 :size (%size-name size) :quality (%size-name quality)
                                 :prompt-length (length prompt)
                                 :references (length references)
                                 :reference-bytes (reduce #'+ references
                                                          :key (lambda (r) (length (reference-image-octets r))))
                                 :mask (and mask t))
      (multiple-value-bind (results reported)
          (handler-bind
              ((image-refused
                 (lambda (c)
                   (log:warn "image request refused" :provider name :model model
                                                     :code (image-refused-code c)
                                                     :stage (image-refused-stage c) :ms (ms))))
               (cnd:provider-request-failed
                 (lambda (c)
                   (log:warn "image request failed" :provider name :model model
                                                    :status (cnd:provider-request-failed-status c)
                                                    :error-type (cnd:provider-request-failed-error-type c)
                                                    :error-code (cnd:provider-request-failed-error-code c)
                                                    :ms (ms)))))
            (generate-images provider request))
        (log:debug "image response" :provider name :model model :count (length results)
                                   :bytes (reduce #'+ results
                                                  :key (lambda (r) (length (image-result-octets r))))
                                   :media-type (and results (image-result-media-type (first results)))
                                   :ms (ms))
        (apply #'evt:emit :image-usage
               :id id :principal principal :agent agent
               :provider name :model model :count (length results)
               (append (list :size (or (getf reported :size) (%size-name size))
                             :quality (or (getf reported :quality) (%size-name quality)))
                       ;; Present only for an edit, so a ledger can tell edits from generations.
                       (and references (list :references (length references)))
                       ;; Present only when a mask was sent (#946).
                       (and mask (list :mask t))
                       (loop for key in '(:input-tokens :output-tokens :cost :estimated)
                             for value = (getf reported key)
                             when value append (list key value))))
        results))))

;;; --- OpenAI -------------------------------------------------------------------------------

(defparameter *openai-image-model* "gpt-image-2.5-flare"
  "The OpenAI image model used when none is given. GPT Image 2.5 Flare, the variant OpenAI's
image-generation guide recommends for everyday generation, confirmed by the maintainer as praxeon's
default (2026-10-18). An app can pass any other model id as :MODEL, or set PRAXEON_IMAGE_MODEL: for
example gpt-image-1-mini, at about a quarter of the per-token price, until OpenAI shuts it down
on 2026-12-01. gpt-image-1 shuts down on 2026-10-23, and gpt-image-1.5 and chatgpt-image-latest
on 2026-12-01; OpenAI lists the 2.5 models as their replacements. upstream.sexp pins this value.")

(defparameter *openai-images-base-url* "https://api.openai.com/v1"
  "OpenAI's API base URL. The provider appends /images/generations to it.")

(defparameter *openai-sizes*
  '((:square . "1024x1024") (:portrait . "1024x1536") (:landscape . "1536x1024") (:auto . "auto"))
  "The size OpenAI is sent for each shape keyword. A string size is sent as given.")

(defparameter *refusal-codes* '("moderation_blocked" "content_policy_violation")
  "The error codes with which OpenAI's image API refuses a request under its content policy.
gpt-image models send moderation_blocked; content_policy_violation is DALL-E's.")

(defparameter *openai-images-read-timeout* 120
  "Seconds to wait for OpenAI's reply before the request is IMAGE-REQUEST-FAILED with kind
:NO-ANSWER. A high-quality image can take over a minute; inside a turn the user is waiting, so
the wait is bounded. MAKE-OPENAI-IMAGES and REGISTER-OPENAI-IMAGE take :READ-TIMEOUT.")

(defclass openai-images (image-provider)
  ((api-key :initarg :api-key :reader openai-images-api-key)
   (model :initarg :model :initform *openai-image-model* :reader image-model-of)
   (base-url :initarg :base-url :initform *openai-images-base-url* :reader openai-images-base-url)
   (read-timeout :initarg :read-timeout :initform *openai-images-read-timeout*
                 :reader openai-images-read-timeout)
   (connect-timeout :initarg :connect-timeout :initform 30 :reader openai-images-connect-timeout)
   (stay-local :initarg :stay-local :initform nil :reader llm:provider-stay-local))
  (:documentation "OpenAI's Image API, POST BASE-URL/images/generations, as an image provider.
API-KEY is sent as a bearer token. READ-TIMEOUT and CONNECT-TIMEOUT are in seconds; READ-TIMEOUT
defaults to *OPENAI-IMAGES-READ-TIMEOUT*. A reply is read up to *MAX-BYTES-PER-IMAGE* for each
image asked for; a longer one is PROVIDER-REQUEST-FAILED.

STAY-LOCAL true makes every request stay on this machine, as for the chat providers (#1293): it
uses no proxy, is refused before anything connects when BASE-URL's host is not loopback, and a
redirect off the machine is refused instead of followed. The refusal is
AION/HTTP-CLIENT:STAY-LOCAL-REFUSED, signalled as itself and not as a provider failure."))

(defparameter *max-bytes-per-image* (* 24 1024 1024)
  "The most bytes of reply read for each image requested. An image arrives as base64 inside JSON,
so the reply is about a third larger than the file. The largest documented size, 1536x1024, is
6.3 MB at four bytes a pixel before any compression and about 8.4 MB as base64, so 24 MB is far
above any image the API's documented sizes produce, and stops a reply that never ends from
filling the heap.")

(defmethod image-provider-name ((p openai-images)) "openai")

(defun %getenv (name)
  (let ((v (uiop:getenv name)))
    (and v (plusp (length v)) v)))

(defvar *warned-of-image-api-key* nil
  "True once the deprecated PRAXEON_IMAGE_API_KEY has been read and warned of, so the warning is
logged once per image, not on every request.")

(defun %env-key ()
  "The OpenAI image key from the environment: PRAXEON_OPENAI_API_KEY, then the deprecated
PRAXEON_IMAGE_API_KEY. NIL when neither is set.

PRAXEON_IMAGE_API_KEY does not say which vendor it is for, so a key meant for another provider
could be put there and sent to OpenAI. It is still read, after PRAXEON_OPENAI_API_KEY, and the
first time it supplies the key a warning names PRAXEON_OPENAI_API_KEY as its replacement. It
goes away in a later release."
  (or (%getenv "PRAXEON_OPENAI_API_KEY")
      (let ((key (%getenv "PRAXEON_IMAGE_API_KEY")))
        (when (and key (not *warned-of-image-api-key*))
          (setf *warned-of-image-api-key* t)
          (log:warn "PRAXEON_IMAGE_API_KEY is deprecated and will be removed; set PRAXEON_OPENAI_API_KEY instead"
                    :provider "openai"))
        key)))

(defun %key (api-key api-key-p &optional (env-key #'%env-key))
  "The key to use: API-KEY when given, otherwise what ENV-KEY, a function of no arguments, finds
in the environment. Each provider passes a function that reads only its own variables, so one
vendor's key is never sent to another. A given key that is NIL or the empty string is no key; it
never falls back to the environment, because the app chose it."
  (let ((key (if api-key-p api-key (funcall env-key))))
    (and (stringp key) (plusp (length key)) key)))

(defun %openai-images-url (p path)
  (concatenate 'string (openai-images-base-url p) path))

(defmethod llm:provider-endpoint ((p openai-images))
  (llm:parse-endpoint (openai-images-base-url p)))

(defmethod llm:provider-url ((p openai-images)) (values (openai-images-base-url p) t))

(defun make-openai-images (&key (api-key nil api-key-p) model base-url read-timeout stay-local)
  "An OPENAI-IMAGES provider. An API-KEY that is given is used, NIL included; the environment
is read only when none is given (PRAXEON_OPENAI_API_KEY, then the deprecated
PRAXEON_IMAGE_API_KEY, which logs a warning once). A given key of NIL or \"\" is no key. MODEL defaults to PRAXEON_IMAGE_MODEL, then *OPENAI-IMAGE-MODEL*;
BASE-URL to PRAXEON_IMAGE_BASE_URL, then *OPENAI-IMAGES-BASE-URL*; READ-TIMEOUT, in seconds, to
*OPENAI-IMAGES-READ-TIMEOUT*. STAY-LOCAL is as for the class, default NIL (#1302). Signals
MISSING-PROVIDER-KEY when there is no key, because every request would fail."
  (let ((key (%key api-key api-key-p)))
    (unless key
      (error 'cnd:missing-provider-key
             :impl "openai images"
             :variables (if api-key-p
                            '(":API-KEY")
                            '("PRAXEON_OPENAI_API_KEY" "PRAXEON_IMAGE_API_KEY"))))
    (make-instance 'openai-images
                   :api-key key
                   :model (or model (%getenv "PRAXEON_IMAGE_MODEL") *openai-image-model*)
                   :base-url (or base-url (%getenv "PRAXEON_IMAGE_BASE_URL")
                                 *openai-images-base-url*)
                   :read-timeout (or read-timeout *openai-images-read-timeout*)
                   :stay-local stay-local)))

(defun openai-images-from-env (&key (api-key nil api-key-p) model base-url read-timeout
                                     stay-local)
  "An OPENAI-IMAGES provider as MAKE-OPENAI-IMAGES builds it, or NIL when there is no key, so a
caller can leave the means unregistered rather than register one that cannot work."
  (let ((key (%key api-key api-key-p)))
    (and key (make-openai-images :api-key key :model model :base-url base-url
                                 :read-timeout read-timeout :stay-local stay-local))))

(defun openai-image-request-body (provider request)
  "The JSON body, as a hash table, of the request for REQUEST. Separate from the POST so a test
can read the body that is built."
  (let ((body (make-hash-table :test #'equal))
        (size (image-request-size request))
        (quality (image-request-quality request)))
    (setf (gethash "model" body) (image-model-of provider)
          (gethash "prompt" body) (image-request-prompt request)
          (gethash "n" body) (image-request-count request)
          (gethash "size" body) (if (stringp size)
                                    size
                                    (or (cdr (assoc size *openai-sizes*))
                                        (error "~S is not an image size: use ~{~S~^, ~} or a \"WIDTHxHEIGHT\" string."
                                               size (mapcar #'car *openai-sizes*))))
          (gethash "quality" body) (if (stringp quality)
                                       quality
                                       (string-downcase (symbol-name quality))))
    body))

(defstruct (edit-body (:constructor %make-edit-body (fields files count)))
  "The body of a request to OpenAI's /images/edits, before it is encoded as multipart/form-data.
FIELDS is an alist of (NAME . STRING), FILES an alist of (NAME . REFERENCE-IMAGE) in the order
they are sent, and COUNT the number of images asked for."
  fields files count)

(defun openai-image-edit-body (provider request)
  "The EDIT-BODY of the request for REQUEST, which has reference images: the same fields as
OPENAI-IMAGE-REQUEST-BODY's, each reference as an image[] part in order, then the mask, if any,
as the mask part. Separate from the POST so a test can read the body that is built."
  (let ((json (openai-image-request-body provider request)))
    (%make-edit-body
     (loop for name in '("model" "prompt" "n" "size" "quality")
           collect (cons name (princ-to-string (gethash name json))))
     (append (mapcar (lambda (r) (cons "image[]" r)) (image-request-references request))
             (and (image-request-mask request) (list (cons "mask" (image-request-mask request)))))
     (image-request-count request))))

(defun %utf-8 (string)
  (sb-ext:string-to-octets string :external-format :utf-8))

(defun %random-boundary ()
  (format nil "praxeon-~A" (aion/random:random-hex 128)))

(defun %boundary (contents &optional (candidate #'%random-boundary))
  "A multipart boundary that occurs in none of CONTENTS, the octets of every field value and file
the body will carry. The prompt is among them, so a prompt cannot end a part early and add a
field of its own. 128 bits from the OS generator make a clash unlikely; the check makes it
impossible. CANDIDATE, a function of no arguments, proposes each boundary to try; a test passes
one that proposes a clash first."
  (loop for boundary = (funcall candidate)
        for marker = (%utf-8 boundary)
        unless (some (lambda (c) (search marker c)) contents)
          return boundary))

(defun %file-name (name index image)
  "The file name the provider is given for IMAGE: image-1.png for the first image[] part, and so
on, or mask.png. Only the extension matters to OpenAI, and a name praxeon makes cannot carry a
quote or a line break from the app or the model into the part's header."
  (if (equal name "mask")
      (format nil "mask.~A" (%extension image))
      (format nil "image-~D.~A" index (%extension image))))

(defun %multipart (body &optional (candidate #'%random-boundary))
  "BODY, an EDIT-BODY, encoded as multipart/form-data. Returns the octets and the content-type
header that names their boundary, as two values. The parts are encoded once, their total size
is added up, and they are copied into one array of that size, so a large image is copied once.
CANDIDATE is as for %BOUNDARY."
  (let* ((fields (mapcar (lambda (f) (cons (car f) (%utf-8 (cdr f)))) (edit-body-fields body)))
         (files (edit-body-files body))
         (boundary (%boundary (append (mapcar #'cdr fields)
                                      (mapcar (lambda (f) (reference-image-octets (cdr f))) files))
                              candidate))
         (crlf (%utf-8 (format nil "~C~C" #\Return #\Newline)))
         (chunks '()))
    (flet ((add (octets) (push octets chunks))
           (header (control &rest args)
             (%utf-8 (apply #'format nil control args))))
      (loop for (name . value) in fields
            do (add (header "--~A~C~CContent-Disposition: form-data; name=\"~A\"~C~C~C~C"
                            boundary #\Return #\Newline name #\Return #\Newline #\Return #\Newline))
               (add value)
               (add crlf))
      (loop for (name . image) in files
            for index from 1
            do (add (header "--~A~C~CContent-Disposition: form-data; name=\"~A\"; filename=\"~A\"~C~CContent-Type: ~A~C~C~C~C"
                            boundary #\Return #\Newline name (%file-name name index image)
                            #\Return #\Newline (reference-image-media-type image)
                            #\Return #\Newline #\Return #\Newline))
               (add (reference-image-octets image))
               (add crlf))
      (add (header "--~A--~C~C" boundary #\Return #\Newline)))
    (let* ((chunks (nreverse chunks))
           (out (make-array (reduce #'+ chunks :key #'length) :element-type '(unsigned-byte 8)))
           (at 0))
      (dolist (c chunks)
        (replace out c :start1 at)
        (incf at (length c)))
      (values out (format nil "multipart/form-data; boundary=~A" boundary)))))

(defgeneric image-post (provider body)
  (:documentation "Send BODY to PROVIDER and return the parsed JSON reply. The transport, as a
generic function so that a test can answer in its place."))

(defun %refusal-details (body)
  "The stage and categories from the error JSON BODY of a refusal, as two values. Only short
identifiers are kept, because anything longer could carry the request."
  (let* ((parsed (and (stringp body) (handler-case (jzon:parse body) (error () nil))))
         (err (and (hash-table-p parsed) (gethash "error" parsed)))
         (details (and (hash-table-p err) (gethash "moderation_details" err))))
    (flet ((short (x) (and (stringp x) (<= (length x) 32)
                           (every (lambda (ch) (or (alphanumericp ch) (find ch "-_."))) x)
                           x)))
      (if (hash-table-p details)
          (values (short (gethash "moderation_stage" details))
                  (let ((cats (gethash "categories" details)))
                    (and (vectorp cats) (remove nil (map 'list #'short cats)))))
          (values nil '())))))

(defun %unexpected-reply (what &optional (label "openai images"))
  "A PROVIDER-REQUEST-FAILED for a 2xx reply that is not the documented shape. WHAT says how; it
never quotes the reply, which can repeat the request. LABEL names the provider in the report."
  (make-condition 'cnd:provider-request-failed
                  :detail (format nil "~A: the reply ~A" label what)))

(defun %parse-reply (text &optional (label "openai images"))
  "TEXT, a reply body, parsed as JSON, or PROVIDER-REQUEST-FAILED when it is not JSON."
  (handler-case (jzon:parse text)
    (error () (error (%unexpected-reply (format nil "is not JSON (~D characters)" (length text))
                                        label)))))

(defun %retry-after-seconds (value)
  "The Retry-After header VALUE as a whole number of seconds, or NIL when it is absent or is an
HTTP date rather than a number of seconds."
  (and (stringp value)
       (let ((n (ignore-errors (parse-integer (string-trim " " value)))))
         (and n (>= n 0) n))))

(defun %failure-kind (e status)
  "The IMAGE-REQUEST-FAILED kind for the HTTP-ERROR E with STATUS, or NIL when trying again
later would not help, such as for a 400 or a reply over the size limit."
  (cond ((eql status 429) :rate-limited)
        ((and status (<= 500 status 599)) :server-error)
        ((and (null status) (not (typep e 'http:response-too-large))) :no-answer)))

(defun %request-failed (e retry-after &optional (label "openai images"))
  "The condition to signal for the failed HTTP request E that is not a refusal: an
IMAGE-REQUEST-FAILED when trying again later may help, otherwise PROVIDER-REQUEST-FAILED.
LABEL names the provider in the report."
  (let* ((failure (llm:request-failure label e))
         (status (cnd:provider-request-failed-status failure))
         (kind (%failure-kind e status)))
    (if kind
        (make-condition 'image-request-failed
                        :kind kind :retry-after (%retry-after-seconds retry-after)
                        :status status
                        :error-type (cnd:provider-request-failed-error-type failure)
                        :error-code (cnd:provider-request-failed-error-code failure)
                        :body (cnd:provider-request-failed-body failure)
                        :detail (cnd:praxeon-error-detail failure))
        failure)))

(defmethod image-post ((p openai-images) body)
  "BODY is a hash table, sent as JSON to /images/generations, or an EDIT-BODY, sent as
multipart/form-data to /images/edits."
  (multiple-value-bind (content content-type path count)
      (if (edit-body-p body)
          (multiple-value-bind (octets type) (%multipart body)
            ;; A body of octets with a multipart/ type: aion/http-client sends it as given, on
            ;; every backend (#828). It used to need a leading space here to get past dexador's
            ;; own multipart handling on Linux and macOS.
            (values octets type "/images/edits" (edit-body-count body)))
          (values (jzon:stringify body) "application/json" "/images/generations"
                  (gethash "n" body)))
    (%image-post p (%openai-images-url p path)
                 content content-type count)))

(defun %send (label url headers content &key read-timeout connect-timeout max-body-bytes
                                              refusal stay-local)
  "POST CONTENT to URL with HEADERS and return the reply parsed as JSON. LABEL names the provider
in reports. A failed request signals IMAGE-REQUEST-FAILED when trying again later may help and
PROVIDER-REQUEST-FAILED otherwise, unless REFUSAL, a function of that PROVIDER-REQUEST-FAILED,
returns a condition to signal in its place, such as an IMAGE-REFUSED.

STAY-LOCAL is the provider's PROVIDER-STAY-LOCAL; the request is made with
LLM:LOCAL-REQUEST-ARGUMENTS, so a loopback URL follows no redirect and uses no proxy (#1302, #1341). Its refusal,
AION/HTTP-CLIENT:STAY-LOCAL-REFUSED, is an HTTP-ERROR, so it is caught first and signalled as
itself: it means the configuration was broken, and as an IMAGE-REQUEST-FAILED it would tell the
agent to try again later."
  (let ((retry-after nil))
    (handler-case
        (%parse-reply
         (http:response-body
          (http:send-request
           (apply #'http:make-request :method :post :url url :headers headers :content content
                                      :read-timeout read-timeout :connect-timeout connect-timeout
                                      :max-body-bytes max-body-bytes
                                      (llm:local-request-arguments url stay-local))
           ;; Leave stages run last to first, so the header is read before ENSURE-2XX signals.
           (list (http:ensure-2xx label)
                 ;; Before ENSURE-2XX: a redirect off the machine is refused (#1341).
                 (llm:stay-local-redirect-interceptor url stay-local)
                 (http:make-interceptor
                  "retry-after"
                  :leave (lambda (resp)
                           (setf retry-after (http:header-value (http:response-headers resp)
                                                                "retry-after"))
                           resp)))))
         label)
      (http:stay-local-refused (e) (error e))
      (http:http-error (e)
        (error (or (and refusal (funcall refusal (llm:request-failure label e)))
                   (%request-failed e retry-after label)))))))

(defun %openai-refusal (failure)
  "An IMAGE-REFUSED for the failed OpenAI request FAILURE when its error code is a content-policy
refusal, otherwise NIL."
  (when (member (cnd:provider-request-failed-error-code failure) *refusal-codes* :test #'equal)
    (multiple-value-bind (stage categories)
        (%refusal-details (cnd:provider-request-failed-body failure))
      (let ((code (cnd:provider-request-failed-error-code failure)))
        (make-condition 'image-refused :provider "openai" :code code :stage stage
                                       :categories categories :outcome :error
                                       :text (%refusal-text "openai" code stage categories))))))

(defun %image-post (p url content content-type count)
  (%send "openai images" url
         (list (cons "content-type" content-type)
               (cons "authorization" (format nil "Bearer ~A" (openai-images-api-key p))))
         content
         :read-timeout (openai-images-read-timeout p)
         :connect-timeout (openai-images-connect-timeout p)
         :max-body-bytes (* *max-bytes-per-image* (max 1 (or count 1)))
         :refusal #'%openai-refusal
         :stay-local (llm:provider-stay-local p)))

(defun %media-type (format)
  (cond ((equal format "jpeg") "image/jpeg")
        ((equal format "webp") "image/webp")
        (t "image/png")))

(defun %reported (parsed key)
  (let ((v (gethash key parsed)))
    (and (stringp v) v)))

(defun %decode-image (encoded &optional (label "openai images"))
  "The octets ENCODED, a base64 string, stands for, or PROVIDER-REQUEST-FAILED when it is not
base64. LABEL names the provider in the report."
  (handler-case (b64:base64-string-to-usb8-array encoded)
    (error () (error (%unexpected-reply "has an image that is not valid base64" label)))))

(defparameter *openai-image-prices*
  ;; US dollars per million tokens, from https://developers.openai.com/api/docs/pricing, table
  ;; "Image generation models", Standard. upstream.sexp pins each row with the date it was read.
  ;; A price the page does not list is left out of its row, never guessed. A model's shutdown
  ;; date is its upstream.sexp entry's :retires; the row stays, so a request made before that
  ;; date can still be priced.
  ;; The gpt-image-2.6 rows were read on 2026-11-29 (#1374). The page now shows them in the
  ;; "Images" table under "Multimodal models", Standard tab, as one Image row (input $8, output
  ;; $30) and one Text row (input $5, no output price), and lists no text output rate for them.
  '(("gpt-image-2.6-sunburst" :text-input 5 :image-input 8 :image-output 30)
    ("gpt-image-2.6-flare" :text-input 5 :image-input 8 :image-output 30)
    ("gpt-image-2" :text-input 5 :image-input 8 :image-output 30)
    ("gpt-image-2.5-flare" :text-input 5 :image-input 8 :image-output 30)
    ("gpt-image-2.5-sunburst" :text-input 5 :image-input 8 :image-output 30)
    ("gpt-image-1.5" :text-input 5 :image-input 8 :text-output 10 :image-output 32)
    ("gpt-image-1-mini" :text-input 2 :image-input 5/2 :image-output 8)
    ("gpt-image-1" :text-input 5 :image-input 10 :image-output 40)
    ("chatgpt-image-latest" :text-input 5 :image-input 8 :text-output 10 :image-output 32))
  "OpenAI's image model prices, as (MODEL . PRICES). PRICES is a plist of US dollars per million
tokens: :TEXT-INPUT, :IMAGE-INPUT, :IMAGE-OUTPUT and, when OpenAI lists it, :TEXT-OUTPUT. The
prices are exact rationals, so 5/2 is $2.50.

OpenAI publishes these per token, not per image: what an image costs depends on the tokens it
used, which the reply reports. OPENAI-IMAGE-COST turns those counts into a cost. An app that
bills from it should treat the result as an estimate (:ESTIMATED T on :IMAGE-USAGE). Each
approximation it makes raises the estimate rather than lowering it: cached input is priced at the
full input rate, and a count the reply does not split is priced at the higher of its two rates.
It is only as accurate as the token counts the reply reports.")

(defun %price-for (model)
  (cdr (assoc model *openai-image-prices* :test #'equal)))

(defun openai-image-cost (model reported)
  "The cost in US dollars, as a rational, of a request to MODEL whose usage was REPORTED, a plist
with :INPUT-TOKENS and :OUTPUT-TOKENS and, when the reply split them, :INPUT-TEXT-TOKENS,
:INPUT-IMAGE-TOKENS, :OUTPUT-TEXT-TOKENS and :OUTPUT-IMAGE-TOKENS. NIL when MODEL is not in
*OPENAI-IMAGE-PRICES* or the reply gave no token counts.

When the reply splits a count into text and image tokens, each part is priced at its own rate.
When it does not, the whole count is priced at the higher of the two rates. Output text tokens
are priced at :TEXT-OUTPUT, or at :IMAGE-OUTPUT when OpenAI lists no text output price."
  (let ((prices (%price-for model)))
    (flet ((n (key) (getf reported key))
           (rate (key) (getf prices key)))
      (let ((input (n :input-tokens))
            (output (n :output-tokens))
            (text-output (or (rate :text-output) (rate :image-output))))
        (when (and prices (integerp input) (integerp output))
          (/ (+ (if (and (n :input-text-tokens) (n :input-image-tokens))
                    (+ (* (n :input-text-tokens) (rate :text-input))
                       (* (n :input-image-tokens) (rate :image-input)))
                    (* input (max (rate :text-input) (rate :image-input))))
                (if (and (n :output-text-tokens) (n :output-image-tokens))
                    (+ (* (n :output-text-tokens) text-output)
                       (* (n :output-image-tokens) (rate :image-output)))
                    (* output (max text-output (rate :image-output)))))
             1000000))))))

(defun %usage-counts (usage)
  "The token counts in the reply's USAGE object, as a plist. A count that is not an integer is
left out."
  (flet ((count-of (table key name)
           (let ((v (and (hash-table-p table) (gethash name table))))
             (and (integerp v) (list key v)))))
    (let ((in (and (hash-table-p usage) (gethash "input_tokens_details" usage)))
          (out (and (hash-table-p usage) (gethash "output_tokens_details" usage))))
      (append (count-of usage :input-tokens "input_tokens")
              (count-of usage :output-tokens "output_tokens")
              (count-of in :input-text-tokens "text_tokens")
              (count-of in :input-image-tokens "image_tokens")
              (count-of out :output-text-tokens "text_tokens")
              (count-of out :output-image-tokens "image_tokens")))))

(defmethod generate-images ((p openai-images) request)
  (let* ((parsed (image-post p (if (image-request-references request)
                                   (openai-image-edit-body p request)
                                   (openai-image-request-body p request))))
         (parsed (if (hash-table-p parsed)
                     parsed
                     (error (%unexpected-reply "is not a JSON object"))))
         (data (gethash "data" parsed))
         (counts (%usage-counts (gethash "usage" parsed)))
         (cost (openai-image-cost (image-model-of p) counts))
         (media-type (%media-type (%reported parsed "output_format")))
         (size (%reported parsed "size"))
         (quality (%reported parsed "quality")))
    (unless (and (vectorp data) (not (stringp data)) (plusp (length data)))
      (error (%unexpected-reply "has no images in data")))
    (values
     (map 'list
          (lambda (item)
            (let ((encoded (and (hash-table-p item) (gethash "b64_json" item))))
              (unless (stringp encoded)
                (error (%unexpected-reply "has an image with no b64_json")))
              (%make-image-result
               :octets (%decode-image encoded)
               :media-type media-type
               :revised-prompt (let ((r (gethash "revised_prompt" item)))
                                 (and (stringp r) (plusp (length r)) r))
               :provider "openai" :model (image-model-of p)
               :size size :quality quality
               :cost (and cost (/ cost (length data))) :cost-estimated-p (and cost t))))
          data)
     (append (and size (list :size size))
             (and quality (list :quality quality))
             (loop for (key value) on counts by #'cddr
                   when (member key '(:input-tokens :output-tokens))
                     append (list key value))
             (and cost (list :cost cost :estimated t))))))

;;; --- the means ----------------------------------------------------------------------------

(defparameter *description*
  "Create an image from a text description. Describe the image fully in the prompt: subject,
style, composition, colours and any text it must contain. The image is delivered to the user;
you are told only that it was made. Optionally choose a shape and a quality from the values the
input schema lists.")

(defparameter *reference-description*
  " To edit an image, or to make a variation of it or a new image in its style, give its
reference in reference_images, exactly as you were told it, and say in the prompt what to
change or keep.")

(defparameter *mask-description*
  " To change only part of the first reference image, give in mask the reference of a PNG the
same size whose transparent pixels mark the part to change.")

(defparameter *sizes* '(:square :portrait :landscape :auto)
  "The shapes the means can offer the model.")

(defparameter *qualities* '(:low :medium :high :auto)
  "The qualities the means can offer the model. REGISTER's :QUALITIES picks among them.")

(defun %names (keywords)
  (mapcar (lambda (k) (string-downcase (symbol-name k))) keywords))

(defun %enum (values description)
  (let ((h (make-hash-table :test 'equal)))
    (setf (gethash "type" h) "string"
          (gethash "enum" h) (coerce values 'vector)
          (gethash "description" h) description)
    h))

(defun %references-property (max-references)
  (let ((items (make-hash-table :test 'equal))
        (h (make-hash-table :test 'equal)))
    (setf (gethash "type" items) "string")
    (setf (gethash "type" h) "array"
          (gethash "items" h) items
          (gethash "maxItems" h) max-references
          (gethash "description" h)
          (format nil "Up to ~D images to make the new image from, each given by the reference you were told for it: an image created earlier or one the user provided. Leave out to create an image from the prompt alone."
                  max-references))
    h))

(defun %mask-property ()
  (let ((h (make-hash-table :test 'equal)))
    (setf (gethash "type" h) "string"
          (gethash "description" h)
          "The reference of a PNG image with transparency, the same size as the first image in reference_images, whose transparent pixels mark the part of that image to change. Only with reference_images. Leave out to let the prompt alone say what to change.")
    h))

(defun %schema (qualities default-size default-quality &optional max-references mask)
  "The JSON input schema: a required PROMPT, an optional SIZE, and an optional QUALITY offering
only QUALITIES. Each description names the value used when the model gives none. With
MAX-REFERENCES, an optional REFERENCE_IMAGES array of at most that many strings, and with MASK
as well, an optional MASK string (#946)."
  (let ((prompt (make-hash-table :test 'equal))
        (props (make-hash-table :test 'equal))
        (schema (make-hash-table :test 'equal)))
    (setf (gethash "type" prompt) "string"
          (gethash "description" prompt) "A full description of the image to create.")
    (setf (gethash "prompt" props) prompt
          (gethash "size" props)
          (%enum (%names *sizes*)
                 (format nil "The image's shape. auto lets the provider choose. Default: ~(~A~)."
                         default-size))
          (gethash "quality" props)
          (%enum (%names qualities)
                 (format nil "Higher quality takes longer and costs more. Default: ~(~A~)."
                         default-quality)))
    (when max-references
      (setf (gethash "reference_images" props) (%references-property max-references))
      (when mask
        (setf (gethash "mask" props) (%mask-property))))
    (setf (gethash "type" schema) "object"
          (gethash "properties" schema) props
          (gethash "required" schema) (vector "prompt"))
    schema))

(defun %choice (args name allowed default)
  "The argument NAME from the tool ARGS as a keyword in ALLOWED, or DEFAULT when it is absent.
Any other value is refused with an error result naming the allowed values, before any request,
so a quality the app did not allow is never sent."
  (let ((v (gethash name args)))
    (if (null v)
        default
        (or (and (stringp v) (find v allowed :key #'symbol-name :test #'string-equal))
            (error 'cnd:tool-error-result
                   :outcome :not-run
                   :text (format nil "generate-image: ~A must be one of ~{~A~^, ~}. No image was made."
                                 name (%names allowed)))))))

(defun %retry-text (c)
  "What the model is told when the image request failed with the IMAGE-REQUEST-FAILED C."
  (let ((wait (image-request-failed-retry-after c)))
    (format nil "~A No image was made. ~:[Try again shortly~;Try again in about ~:*~D seconds~], and tell the user if it keeps failing."
            (ecase (image-request-failed-kind c)
              (:rate-limited "The image service is busy and refused the request for now (HTTP 429).")
              (:server-error (format nil "The image service failed on its side (HTTP ~A)."
                                     (cnd:provider-request-failed-status c)))
              (:no-answer "The image service did not answer in time, or could not be reached."))
            wait)))

(defparameter *revised-prompt-chars* 400
  "The most characters of the provider's revised prompt the model is shown. The model wrote the
prompt, so it needs only enough to see what changed; the whole of it is in the IMAGE-RESULT.")

(defun %summary (result reference)
  (let* ((revised (image-result-revised-prompt result))
         (cut (and revised (> (length revised) *revised-prompt-chars*))))
    (format nil "Created an image (~A, ~D bytes~@[, ~A~])~@[ and delivered it as ~A~].~@[ The provider revised the prompt to: ~A~]~:[~;… (cut at ~D of ~D characters)~]"
            (image-result-media-type result) (length (image-result-octets result))
            (image-result-size result) reference
            (if cut (subseq revised 0 *revised-prompt-chars*) revised)
            cut *revised-prompt-chars* (and revised (length revised)))))

(defun %resolve-references (args resolve max)
  "The REFERENCE-IMAGEs the tool ARGS name in reference_images, through RESOLVE, each reference
once however often it is named, so a repeated reference is neither resolved nor sent twice, and
each image once even when two references resolve to it. A second value pairs each reference with
its image, so a mask naming one of them is not resolved again. Refuses the call before any
request, as
a :NOT-RUN error result, when the list is not a list of strings, names more than MAX different
references, names one RESOLVE does not know, or RESOLVE returns something other than a
REFERENCE-IMAGE for it.

The images resolved so far are added up as each one arrives, and the call is refused as soon as
the total would pass *MAX-REFERENCE-TOTAL-BYTES*, so the means stops resolving instead of reading
every image first. RESOLVE still reads each image it returns, so a resolver should check an
image's stored size before reading it."
  (let ((given (gethash "reference_images" args)))
    (flet ((refuse (control &rest args)
             (error 'cnd:tool-error-result
                    :outcome :not-run
                    :text (format nil "generate-image: ~? No image was made." control args))))
      (cond ((null given) '())
            ((not (and (vectorp given) (not (stringp given)) (every #'stringp given)))
             (refuse "reference_images must be a list of references."))
            (t
             (let ((refs (remove-duplicates (coerce given 'list) :test #'string= :from-end t)))
               (when (> (length refs) max)
                 (refuse "reference_images must name at most ~D references." max))
               (let ((images '()) (known '()) (total 0))
                 (dolist (ref refs (values (nreverse images) (nreverse known)))
                   (let ((image (funcall resolve ref)))
                     (cond ((null image)
                            (refuse "~S is not an image reference you were given. Use a reference exactly as you were told it." ref))
                           ((not (reference-image-p image))
                            (refuse "the image ~S could not be read." ref)))
                     (push (cons ref image) known)
                     ;; Two references to one stored image send it once.
                     (unless (find (reference-image-octets image) images
                                   :key #'reference-image-octets :test #'eq)
                       (incf total (length (reference-image-octets image)))
                       (when (> total *max-reference-total-bytes*)
                         (refuse "the reference images come to more than ~D bytes, the limit for one request."
                                 *max-reference-total-bytes*))
                       (push image images)))))))))))

(defun %resolve-mask (args resolve provider references known)
  "The REFERENCE-IMAGE the tool ARGS name in mask, through RESOLVE, the resolver reference_images
uses, so the app decides which references a model may reach, as for reference images. NIL when
ARGS name no mask. KNOWN pairs each reference already resolved for reference_images with its
image (%RESOLVE-REFERENCES), and a mask naming one of them reuses that image instead of resolving
it again (#946's review).

Refused before RESOLVE is called, so the app reads no image for a call that cannot be sent: with
IMAGE-INPUT-INVALID when PROVIDER takes no mask or REFERENCES is empty, and as a :NOT-RUN error
result when mask is not a string. Refused after it, as a :NOT-RUN error result, when RESOLVE does
not know the reference or returns something other than a REFERENCE-IMAGE. MAKE-REFERENCE-IMAGE,
which made the image, has checked its byte length and that it is a PNG, JPEG or WebP file;
GENERATE-IMAGE then checks that it is a PNG with an alpha channel, the same width and height as
the first reference (#946)."
  (let ((given (gethash "mask" args)))
    (flet ((refuse (control &rest args)
             (error 'cnd:tool-error-result
                    :outcome :not-run
                    :text (format nil "generate-image: ~? No image was made." control args))))
      (cond ((null given) nil)
            ((not (stringp given))
             (refuse "mask must be one reference, as a string."))
            ((not (image-provider-accepts-mask-p provider))
             (%invalid "The ~A image provider takes no mask. Describe in the prompt which part to change, and leave the mask out."
                       (image-provider-name provider)))
            ((null references)
             (%invalid "A mask marks part of a reference image to replace, and no reference image was given."))
            ((assoc given known :test #'string=)
             (cdr (assoc given known :test #'string=)))
            (t
             (let ((image (funcall resolve given)))
               (cond ((null image)
                      (refuse "~S is not an image reference you were given. Use a reference exactly as you were told it." given))
                     ((not (reference-image-p image))
                      (refuse "the image ~S could not be read." given))
                     (t image))))))))

(defun register (agent provider &key on-image (name "generate-image") capability source
                                     (qualities *qualities*) default-quality (default-size :auto)
                                     resolve-reference (max-references 4) confirm
                                     (requires-user-intent nil requires-user-intent-p))
  "Register the generate-image means on AGENT, generating with PROVIDER, an IMAGE-PROVIDER.
Returns NAME.

ON-IMAGE is required: a function of one IMAGE-RESULT that stores or shows the image and returns
a short string the model may see as a reference to it, such as an id, or NIL. The model is told
the media type, the size in bytes, that reference and the revised prompt, never the bytes.
CAPABILITY and SOURCE are as for ACTOR:REGISTER-MEANS.

QUALITIES is the list of qualities the model may ask for, from :LOW, :MEDIUM, :HIGH and :AUTO,
so an app can bound what an image costs: '(:LOW :MEDIUM) never sends :HIGH. The tool schema
offers only these, and a call asking for any other is refused before a request is made.
DEFAULT-QUALITY is used when the model names none; it must be in QUALITIES, and defaults to
:AUTO when :AUTO is allowed and otherwise to the first of QUALITIES. DEFAULT-SIZE, one of
:SQUARE, :PORTRAIT, :LANDSCAPE and :AUTO, is used when the model names no shape.

When the service is busy, fails on its side or does not answer (IMAGE-REQUEST-FAILED), the
model is told so in an error result and the turn goes on; the request is not retried.

RESOLVE-REFERENCE lets the model edit an image or make a variation of it, and, when PROVIDER
takes a mask (IMAGE-PROVIDER-ACCEPTS-MASK-P), name a mask through the same resolver (#946): the
schema then offers mask, the reference of a PNG with transparency the size of the first reference
image. A provider that takes no mask is not offered it, and a mask the model gives anyway is
refused with IMAGE-INPUT-INVALID before any request, telling the model why. It is a function of one
string, a reference the model gives in reference_images, that returns a REFERENCE-IMAGE (see
MAKE-REFERENCE-IMAGE) or NIL when the reference is not one this model may use. The references
are the app's: the strings ON-IMAGE returned for images made earlier, or ids the app gave the
model for images the user provided, and the app decides which ones a model may reach. Only with
RESOLVE-REFERENCE does the schema offer reference_images, of at most MAX-REFERENCES, from 1 to
*MAX-REFERENCES*. A reference RESOLVE-REFERENCE does not know, or more than MAX-REFERENCES, is
refused before any request, as is an image that is not a PNG, JPEG or WebP file. The resolved
images are added up as they arrive and the call is refused once they pass
*MAX-REFERENCE-TOTAL-BYTES*, but RESOLVE-REFERENCE reads each image it returns, so it should
check an image's stored size, and return NIL for one over *MAX-REFERENCE-BYTES*, before reading
its bytes.

An image spends the user's allowance, so by default the means is registered with
:REQUIRES-USER-INTENT (#827): a call the model makes after a web page or search result was read
in the turn is refused as not run, because that content may have asked for it. Pass
:REQUIRES-USER-INTENT NIL to allow such calls.

CONFIRM is passed to ACTOR:REGISTER-MEANS (#1189): NIL, the default, runs each call as usual; T
or a function of the arguments returning an estimate plist holds every call for the user's
confirmation; :AFTER-UNTRUSTED holds a call only once untrusted content has entered the turn
(#1185). REQUIRES-USER-INTENT then defaults as REGISTER-MEANS's does for that value: true, except
with :AFTER-UNTRUSTED, where it defaults to NIL, because refusing the call would leave nothing to
hold. Passing :REQUIRES-USER-INTENT true with :AFTER-UNTRUSTED signals an error.

An app normally calls REGISTER-OPENAI-IMAGE, which registers nothing when there is no key."
  (check-type provider image-provider)
  (unless (or (null resolve-reference) (functionp resolve-reference))
    (error "REGISTER's :RESOLVE-REFERENCE must be a function, not ~S." resolve-reference))
  (unless (typep max-references `(integer 1 ,(image-provider-max-references provider)))
    (error "REGISTER's :MAX-REFERENCES must be from 1 to ~D, not ~S."
           (image-provider-max-references provider) max-references))
  (unless (functionp on-image)
    (error "REGISTER needs :ON-IMAGE, a function that receives each generated image; without one the image would be made, paid for and lost."))
  (unless (and qualities (listp qualities) (subsetp qualities *qualities*))
    (error "REGISTER's :QUALITIES must be a non-empty list of ~{~S~^, ~}, not ~S." *qualities* qualities))
  (let ((default-quality (or default-quality
                             (if (member :auto qualities) :auto (first qualities)))))
    (unless (member default-quality qualities)
      (error "REGISTER's :DEFAULT-QUALITY ~S is not one of its :QUALITIES ~S." default-quality qualities))
    (unless (member default-size *sizes*)
      (error "REGISTER's :DEFAULT-SIZE must be one of ~{~S~^, ~}, not ~S." *sizes* default-size))
    (%register agent provider on-image name capability source
               qualities default-quality default-size
               resolve-reference (and resolve-reference max-references)
               (if requires-user-intent-p
                   requires-user-intent
                   (not (eq confirm :after-untrusted)))
               confirm)))

(defun %register (agent provider on-image name capability source
                  qualities default-quality default-size resolve-reference max-references
                  requires-user-intent &optional confirm)
  (actor:register-means
   agent name (cond ((null resolve-reference) *description*)
                    ((image-provider-accepts-mask-p provider)
                     (concatenate 'string *description* *reference-description* *mask-description*))
                    (t (concatenate 'string *description* *reference-description*)))
   (lambda (args)
     (let ((prompt (gethash "prompt" args)))
       ;; Refused before any request, as an error result the model can correct: an empty
       ;; prompt would cost a round trip and come back as a failed request that ends the turn.
       (unless (and (stringp prompt)
                    (plusp (length (string-trim '(#\Space #\Tab #\Newline #\Return #\Page)
                                                prompt))))
         (error 'cnd:tool-error-result :outcome :not-run
                                       :text "generate-image needs a prompt describing the image."))
     (let* ((size (%choice args "size" *sizes* default-size))
            (quality (%choice args "quality" qualities default-quality))
            (known '())
            (references (and resolve-reference
                             (multiple-value-bind (images pairs)
                                 (%resolve-references args resolve-reference max-references)
                               (setf known pairs)
                               images)))
            (mask (and resolve-reference
                       (%resolve-mask args resolve-reference provider references known)))
            (results
              (handler-bind
                  ((image-request-failed
                     (lambda (c)
                       ;; :UNKNOWN when the request may have reached the service and been
                       ;; charged; a 429 was refused before any work was done.
                       (error 'cnd:tool-error-result
                              :outcome (if (eq :rate-limited (image-request-failed-kind c))
                                           :not-run
                                           :unknown)
                              :text (%retry-text c)))))
                (generate-image provider prompt :size size :quality quality
                                                :references references :mask mask
                                                :agent (actor:agent-name agent)))))
       (format nil "~{~A~^~%~}"
               (mapcar (lambda (r) (%summary r (funcall on-image r))) results)))))
   ;; The function below checks its arguments itself, and takes more than the schema says: a size in
   ;; any case, and an image named twice, which counts once (#987).
   :check-arguments nil
   :schema (%schema qualities default-size default-quality max-references
                    (image-provider-accepts-mask-p provider))
   :capability capability :source source :requires-user-intent requires-user-intent
   :confirm confirm))

(defun register-openai-image (agent &key on-image (api-key nil api-key-p) model base-url
                                         read-timeout stay-local (name "generate-image")
                                         capability source
                                         (qualities *qualities*) default-quality
                                         (default-size :auto) resolve-reference
                                         (max-references 4) confirm
                                         (requires-user-intent nil requires-user-intent-p))
  "Register the generate-image means on AGENT with OpenAI's Image API, when there is a key.
Returns NAME, or NIL when there is no key, in which case nothing is registered. This is the way
to register it: a means without a key could only fail.

The key is API-KEY when given, NIL included, and otherwise PRAXEON_OPENAI_API_KEY, then the
deprecated PRAXEON_IMAGE_API_KEY. A given key of NIL or \"\" is no key, and nothing is registered; an
empty string is logged at warn, because it usually means the app's key setting is blank.
ON-IMAGE, QUALITIES, DEFAULT-QUALITY, DEFAULT-SIZE, RESOLVE-REFERENCE, MAX-REFERENCES, CONFIRM
and REQUIRES-USER-INTENT are as for REGISTER. MODEL, BASE-URL, READ-TIMEOUT and STAY-LOCAL are
as for MAKE-OPENAI-IMAGES."
  (when (and api-key-p (equal api-key ""))
    (log:warn "generate-image not registered: the :api-key given is the empty string"
              :name name))
  (let ((provider (if api-key-p
                      (openai-images-from-env :api-key api-key :model model :base-url base-url
                                              :read-timeout read-timeout :stay-local stay-local)
                      (openai-images-from-env :model model :base-url base-url
                                              :read-timeout read-timeout :stay-local stay-local))))
    (and provider
         (apply #'register agent provider :on-image on-image :name name
                                         :capability capability :source source
                                         :qualities qualities :default-quality default-quality
                                         :default-size default-size
                                         :resolve-reference resolve-reference
                                         :max-references max-references
                                         :confirm confirm
                                         ;; Only when given, so REGISTER decides the default
                                         ;; from CONFIRM in one place (#1189).
                                         (when requires-user-intent-p
                                           (list :requires-user-intent requires-user-intent))))))
