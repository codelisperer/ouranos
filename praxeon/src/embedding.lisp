;;;; embedding.lisp --- turning text into a vector, as a provider call (#138, #150).
;;;;
;;;; praxeon owns provider calls. #150 states the reason a consuming app must not make this
;;;; one itself: "no consuming app should be making one directly, and every app that does
;;;; will make it differently."
;;;;
;;;; A SEPARATE HIERARCHY, NOT A CAPABILITY ON `PROVIDER', and the reason is the one
;;;; ADR-0001 records in mnemosyne. `embed' cannot be a generic every PROVIDER answers,
;;;; because ANTHROPIC HAS NO EMBEDDINGS ENDPOINT -- no model to name and no path to call;
;;;; Anthropic's own documentation points at third parties. A generic on PROVIDER would be
;;;; TOTAL IN ITS SIGNATURE AND PARTIAL IN FACT, so "this provider cannot do this" would not
;;;; be something the protocol declines to express -- it would be something it CANNOT
;;;; express, available only as a runtime signal from a method that had to exist.
;;;;
;;;; That is exactly the shape ADR-0001 was written about, one framework over, and the
;;;; answer is the same: make the absence structural. An `anthropic' is not an
;;;; EMBEDDING-PROVIDER, so the call site that needs one cannot be handed it.
;;;;
;;;; WHY NOT A PREDICATE LIKE `SUPPORTS-TOOL-CHOICE-P'. That guards an OPTION on an
;;;; operation the provider performs. This would guard WHETHER THE OPERATION EXISTS AT ALL.
;;;; A predicate makes those look like one question, and a caller who forgets to ask gets a
;;;; runtime signal where they should have had a type nobody offered them.
;;;;
;;;; HOW AN EMBEDDING PROVIDER FINDS ITS SETTINGS (#290). An embedding provider reads
;;;; embedding variables only, never the chat ones (PRAXEON_<ROLE>_<SETTING>,
;;;; PRAXEON_LLM_<SETTING>). For backend X each setting resolves, most specific first:
;;;;   1. PRAXEON_<ROLE>_EMBED_<SETTING>, when a role is being resolved;
;;;;   2. PRAXEON_EMBED_<SETTING>;
;;;;   3. X's own variable: PRAXEON_<X>_API_KEY and PRAXEON_<X>_BASE_URL for the key and the
;;;;      endpoint, PRAXEON_<X>_EMBED_MODEL and PRAXEON_<X>_EMBED_DIMENSIONS for the model
;;;;      and the width (PRAXEON_<X>_MODEL names X's chat model where X also serves chat);
;;;;   4. X's built-in default, which exists for the endpoint, model and width, never for a
;;;;      key.
;;;; There is no default embedding provider: with no PRAXEON_<ROLE>_EMBED_IMPL or
;;;; PRAXEON_EMBED_IMPL, `make-embedding-provider-from-env' signals NO-EMBEDDING-PROVIDER.
;;;;
;;;; THE DIMENSION IS A PROPERTY OF THE DEPLOYMENT, NOT OF THE CODE (#150): "a schema
;;;; hard-coding 1536 has hard-coded OpenAI's text-embedding-3-small". So a provider
;;;; ADVERTISES its width, and a schema declaring a different one is a configuration error
;;;; that can be named at startup. mnemosyne refuses the wrong width again at cast time and
;;;; keeps doing so -- but that error names a column, which is a long way from the variable
;;;; that caused it.
;;;;
;;;; RESOLUTION HAPPENS ON THE CALLING THREAD. `EMBED' TAKES A PROVIDER AND NEVER RESOLVES
;;;; ONE. `make-embedding-provider-from-env' reads `*provider-role*', a special, and #158
;;;; records that nothing currently resolves a provider across a thread boundary -- latent
;;;; rather than live. Memory writes during a fanned-out turn are precisely where that would
;;;; stop being latent: inside a worker the role level falls through to the process-wide
;;;; PRAXEON_EMBED_* level, which is not an error, it is the WRONG MODEL, quietly, for that
;;;; call -- and it surfaces later as a width that does not match the column. Resolve once
;;;; where the role is bound and pass the provider in, and #158 cannot reach this seam at all.

(in-package #:praxeon/llm)

;;; --- the protocol ----------------------------------------------------------
;;;
;;; The class layout (#286):
;;;   EMBEDDING-PROVIDER          the protocol. EMBED, EMBED-BATCH, EMBED-DOCUMENTS,
;;;                               EMBED-QUERY, the width check, and the per-request limits
;;;                               that SPLIT-INTO-BATCHES works within.
;;;   REMOTE-EMBEDDING-PROVIDER   a service reached over HTTP: model, base URL, key and width,
;;;                               the POST with a bearer key, HTTP failures as praxeon
;;;                               conditions, and the `data[].embedding' + `index' reply. A
;;;                               kind that runs a model inside the process subclasses
;;;                               EMBEDDING-PROVIDER directly and does not inherit any of this.
;;;   OPENAI-COMPATIBLE-EMBEDDINGS, VOYAGE-EMBEDDINGS
;;;                               each states its endpoint default, its request body (field
;;;                               names, document/query, truncation), its limits, and its
;;;                               default model and width.

(defclass embedding-provider () ()
  (:documentation "Something that turns text into a vector of numbers.

Deliberately NOT a subclass of PROVIDER, and PROVIDER is deliberately not a subclass of
this. One concrete class may be both if a vendor serves both, but that is a fact about the
vendor rather than about the protocol."))

(defgeneric embed (provider text)
  (:documentation "TEXT as a vector of DOUBLE-FLOATs of length (EMBEDDING-DIMENSIONS PROVIDER).
It does not say whether TEXT is a document or a query; use EMBED-DOCUMENTS or EMBED-QUERY
for retrieval.

PROVIDER is passed, never resolved here -- see the note on #158 at the top of this file."))

(defgeneric embed-batch (provider texts)
  (:documentation "A list of vectors, one per text in TEXTS, in order.

One round trip where the endpoint allows it. Order is part of the contract: callers pair the
results back up with their inputs positionally, and a provider that returned them in
completion order would corrupt every caller silently."))

(defgeneric embed-documents (provider texts)
  (:documentation "A list of vectors, one per text in TEXTS, in order, for texts that will be
stored and searched later (ingest).

A service that embeds documents and queries differently (Voyage's `input_type') is told these
are documents. The texts are sent in as few requests as the provider's limits allow
(EMBEDDING-MAX-TEXTS, EMBEDDING-MAX-TOKENS). Two calls rather than one call with a flag,
following #138's ruling on exact and similarity retrieval (#286)."))

(defgeneric embed-query (provider text)
  (:documentation "The vector for TEXT, a search query, to compare against vectors made by
EMBED-DOCUMENTS. The counterpart of EMBED-DOCUMENTS (#286)."))

(defgeneric embedding-dimensions (provider)
  (:documentation "The width of the vectors PROVIDER produces. A deployment fact (#150)."))

(defgeneric embedding-model-of (provider)
  (:documentation "The model id PROVIDER embeds with, or NIL. The counterpart of MODEL-OF."))

;;; --- model files verified against a manifest (#1458) -------------------------------------

(defvar *model-file-digests* (make-hash-table :test 'equal :synchronized t)
  "Model id to the SHA-256 of the model file verified for it, as SET-MODEL-FILE-DIGESTS left it.")

(defun set-model-file-digests (pairs)
  "Replace the table of verified model files with PAIRS, a list of (MODEL-ID . SHA256) with both
strings (#1458). PRAXEON/MODELS:VERIFY-MODEL-MANIFEST calls this after every listed file has been
verified, so the table holds only digests that were measured. NIL empties it."
  (let ((table (make-hash-table :test 'equal :synchronized t)))
    (loop for (model-id . digest) in pairs
          do (check-type model-id string)
             (check-type digest string)
             (setf (gethash model-id table) digest))
    (setf *model-file-digests* table)
    (hash-table-count table)))

(defun model-file-digest (model-id)
  "The SHA-256 of the model file verified for MODEL-ID, as 64 hex digits, or NIL when no verified
manifest lists it (#1458). PRAXEON/RETRIEVAL:DERIVER-OF adds it to an embedding's deriver, so
embeddings made from another file under the same model id are stale."
  (and (stringp model-id) (values (gethash model-id *model-file-digests*))))

(defgeneric embedding-max-texts (provider)
  (:documentation "The most texts one request to PROVIDER may carry, or NIL for no stated limit."))

(defgeneric embedding-max-tokens (provider)
  (:documentation "The most tokens one request to PROVIDER may carry in total, or NIL for no
stated limit. May depend on the model."))

(defmethod embedding-model-of ((p embedding-provider)) nil)
(defmethod embedding-max-texts ((p embedding-provider)) nil)
(defmethod embedding-max-tokens ((p embedding-provider)) nil)

(defmethod embed-batch ((p embedding-provider) texts)
  "Fallback: one call per text. Correct for any provider, slower than a batching endpoint."
  (mapcar (lambda (text) (embed p text)) texts))

(defmethod embed-documents ((p embedding-provider) texts)
  "Fallback for a kind that does not distinguish documents from queries."
  (embed-batch p texts))

(defmethod embed-query ((p embedding-provider) text)
  "Fallback for a kind that does not distinguish documents from queries."
  (embed p text))

;;; --- the width guard -------------------------------------------------------

(defun %check-width (provider vector &optional source)
  "Signal unless VECTOR is as wide as PROVIDER advertises. Returns VECTOR.

THE PROVIDER IS A CLAIM AND THE VECTOR IS THE MEASUREMENT. A declared width is something
somebody configured; the length that came back is the only thing that was observed, and when
they disagree it is the configuration that is wrong rather than the row."
  (let ((expected (embedding-dimensions provider))
        (actual (length vector)))
    (unless (eql expected actual)
      (error 'praxeon/conditions:embedding-dimension-mismatch
             :provider (or (embedding-model-of provider) (type-of provider))
             :expected expected :actual actual
             :source (or source "the provider's reply")))
    vector))

(defmethod embed :around ((p embedding-provider) text)
  (declare (ignore text))
  ;; Under *RETRY* when an app set one (#79).
  (%check-width p (%with-retry (lambda () (call-next-method)))))

(defmethod embed-batch :around ((p embedding-provider) texts)
  (declare (ignore texts))
  (let ((vectors (%with-retry (lambda () (call-next-method)))))
    (dolist (v vectors vectors) (%check-width p v))))

(defmethod embed-query :around ((p embedding-provider) text)
  (declare (ignore text))
  (%check-width p (%with-retry (lambda () (call-next-method)))))

(defmethod embed-documents :around ((p embedding-provider) texts)
  (declare (ignore texts))
  (let ((vectors (%with-retry (lambda () (call-next-method)))))
    (dolist (v vectors vectors) (%check-width p v))))

(defun check-embedding-dimensions (provider declared &key source)
  "Signal unless PROVIDER produces vectors DECLARED wide. Returns DECLARED.

FOR STARTUP, which is the whole point. A schema declaring `:dimensions 1536' against a
provider configured for a 768-wide model is a configuration error, and this is where it can
still be said in those words. Left to the database it arrives as a cast refusal naming a
column, which is true and unhelpful."
  (let ((actual (embedding-dimensions provider)))
    (unless (eql declared actual)
      (error 'praxeon/conditions:embedding-dimension-mismatch
             :provider (or (embedding-model-of provider) (type-of provider))
             :expected declared :actual actual
             :source (or source "the declared schema"))))
  declared)

;;; --- a vector as text, for a store with no vector type (#425) ------------------
;;;
;;; SQLite has no vector column, so a store on SQLite keeps an embedding as text and computes
;;; similarity in Lisp. The text is pgvector's own form, [x,y,...], so one format serves both
;;; backends and a stored value can be read by eye. These are pure functions; the stores in
;;; praxeon/memory-db and praxeon/retrieval call them.

(defun vector-text (vector &optional dimensions)
  "VECTOR, a sequence of reals, as the text [x,y,...], each number written as a double. With
DIMENSIONS, signals PRAXEON/CONDITIONS:DELIBERATION-FAILURE unless VECTOR has that many
numbers, as mnemosyne's cast does for a pgvector column."
  (when (and dimensions (/= (length vector) dimensions))
    (error 'praxeon/conditions:deliberation-failure
           :detail (format nil "embedding rejected: ~D numbers where the store holds ~D"
                           (length vector) dimensions)))
  (with-standard-io-syntax
    (let ((*read-default-float-format* 'double-float))
      (format nil "[~{~A~^,~}]" (map 'list (lambda (x) (coerce x 'double-float)) vector)))))

(defun parse-vector-text (text)
  "The numbers of TEXT, written by VECTOR-TEXT, as a simple vector of doubles. Signals
PRAXEON/CONDITIONS:DELIBERATION-FAILURE if TEXT is not that form. Reads with *READ-EVAL* off
and accepts only reals."
  (flet ((bad () (error 'praxeon/conditions:deliberation-failure
                        :detail (format nil "a stored embedding is not a vector: ~S"
                                        (subseq text 0 (min 40 (length text)))))))
    (let ((n (length text)))
      (unless (and (> n 1) (char= (char text 0) #\[) (char= (char text (1- n)) #\]))
        (bad))
      (with-standard-io-syntax
        (let ((*read-default-float-format* 'double-float)
              (*read-eval* nil))
          (coerce (loop for start = 1 then (1+ end)
                        for end = (or (position #\, text :start start) (1- n))
                        collect (let ((x (ignore-errors (read-from-string text t nil
                                                                          :start start :end end))))
                                  (if (realp x) (coerce x 'double-float) (bad)))
                        while (< end (1- n)))
                  'simple-vector))))))

(defun cosine-distance (a b)
  "One minus the cosine of the angle between A and B, the value pgvector's <=> computes. A
vector of all zeros has no direction, and its distance from anything is taken as 1.

Two vectors of type (SIMPLE-ARRAY DOUBLE-FLOAT (*)), which DECODE-VECTOR-OCTETS returns, take a
loop with no generic arithmetic; a SQLite store computes this for every candidate (#425)."
  (if (and (typep a '(simple-array double-float (*)))
           (typep b '(simple-array double-float (*))))
      (%cosine-distance-doubles a b)
      (let ((dot 0d0) (na 0d0) (nb 0d0))
        (map nil (lambda (x y)
                   (incf dot (* x y)) (incf na (* x x)) (incf nb (* y y)))
             a b)
        (if (or (zerop na) (zerop nb))
            1d0
            (- 1d0 (/ dot (sqrt (* na nb))))))))

(defun %cosine-distance-doubles (a b)
  (declare (type (simple-array double-float (*)) a b)
           (optimize (speed 3) (safety 1)))
  (let ((dot 0d0) (na 0d0) (nb 0d0))
    (declare (type double-float dot na nb))
    (dotimes (i (min (length a) (length b)))
      (let ((x (aref a i)) (y (aref b i)))
        (incf dot (* x y)) (incf na (* x x)) (incf nb (* y y))))
    (if (or (zerop na) (zerop nb))
        1d0
        (- 1d0 (/ dot (sqrt (* na nb)))))))

;;; --- a vector as single-floats, for a store with no vector type (#425) ------------
;;;
;;; The text form above costs a parse of every number on every read: on SQLite at width 1024,
;;; RETRIEVE-SIMILAR took a second over 2,400 chunks and ran out of heap at 10,000 (#425's
;;; design note). So a SQLite store keeps an embedding as a BLOB of little-endian IEEE single
;;; floats, 4 bytes a number, which is also the precision pgvector stores. Reading one is a
;;; copy, not a parse. STORED-VECTOR still reads the text form, so a store written before the
;;; change keeps working while it is re-encoded.

(defun %single-representable-p (x)
  "Whether X is a real that a single float holds: not NaN or infinite, and no larger in magnitude
than MOST-POSITIVE-SINGLE-FLOAT. Checked before conversion, because converting a larger number
signals SBCL's floating-point overflow, which is not a condition a store expects (#425's review)."
  (and (realp x)
       (not (and (floatp x) (or (sb-ext:float-nan-p x) (sb-ext:float-infinity-p x))))
       (<= (abs x) most-positive-single-float)))

(defun vector-octets (vector &optional dimensions)
  "VECTOR, a sequence of reals, as a BLOB value: each number as a little-endian IEEE single
float, 4 bytes, in a (SIMPLE-ARRAY (UNSIGNED-BYTE 8) (*)). With DIMENSIONS, signals
PRAXEON/CONDITIONS:DELIBERATION-FAILURE unless VECTOR has that many numbers, as VECTOR-TEXT does.
Signals it too for a number a single float cannot hold: NaN, an infinity, or a magnitude above
MOST-POSITIVE-SINGLE-FLOAT."
  (when (and dimensions (/= (length vector) dimensions))
    (error 'praxeon/conditions:deliberation-failure
           :detail (format nil "embedding rejected: ~D numbers where the store holds ~D"
                           (length vector) dimensions)))
  (let ((bad (position-if-not #'%single-representable-p vector)))
    (when bad
      (error 'praxeon/conditions:deliberation-failure
             :detail (format nil "embedding rejected: number ~D is not a finite value a single float holds"
                             bad))))
  (let ((octets (make-array (* 4 (length vector)) :element-type '(unsigned-byte 8))))
    (let ((i 0))
      (map nil (lambda (x)
                 (let ((bits (ldb (byte 32 0) (sb-kernel:single-float-bits (coerce x 'single-float)))))
                   (setf (aref octets i) (ldb (byte 8 0) bits)
                         (aref octets (+ i 1)) (ldb (byte 8 8) bits)
                         (aref octets (+ i 2)) (ldb (byte 8 16) bits)
                         (aref octets (+ i 3)) (ldb (byte 8 24) bits))
                   (incf i 4)))
           vector))
    octets))

(defun decode-vector-octets (octets &optional into)
  "The numbers of OCTETS, written by VECTOR-OCTETS, as a (SIMPLE-ARRAY DOUBLE-FLOAT (*)). With
INTO, an array of that type and of the right length, writes them there and returns it, so a scan
over many rows reuses one array. Signals PRAXEON/CONDITIONS:DELIBERATION-FAILURE if the length of
OCTETS is not a multiple of 4, or INTO has the wrong length."
  (declare (type (simple-array (unsigned-byte 8) (*)) octets))
  (multiple-value-bind (n rest) (floor (length octets) 4)
    (unless (zerop rest)
      (error 'praxeon/conditions:deliberation-failure
             :detail (format nil "a stored embedding is ~D bytes, not a whole number of single floats"
                             (length octets))))
    (let ((out (or into (make-array n :element-type 'double-float))))
      (declare (type (simple-array double-float (*)) out))
      (unless (= (length out) n)
        (error 'praxeon/conditions:deliberation-failure
               :detail (format nil "a stored embedding has ~D numbers where ~D were expected"
                               n (length out))))
      (%decode-singles octets out n)
      out)))

(defun %decode-singles (octets out n)
  "Write the N little-endian single floats in OCTETS into OUT as doubles. On a little-endian host,
every one this tree builds for (x86-64 and arm64), each is read in place as a single float
(SB-SYS:SAP-REF-SINGLE over the pinned array); this is the inner loop of a SQLite similarity scan,
and assembling each number from its four bytes took most of the scan's time (#425). A big-endian
host assembles the bytes."
  (declare (type (simple-array (unsigned-byte 8) (*)) octets)
           (type (simple-array double-float (*)) out)
           (type fixnum n)
           (optimize (speed 3) (safety 1)))
  #+little-endian
  (sb-sys:with-pinned-objects (octets)
    (let ((sap (sb-sys:vector-sap octets)))
      (dotimes (k n out)
        (setf (aref out k) (coerce (sb-sys:sap-ref-single sap (* 4 k)) 'double-float)))))
  #-little-endian
  (dotimes (k n out)
    (let* ((i (* 4 k))
           (bits (logior (aref octets i)
                         (ash (aref octets (+ i 1)) 8)
                         (ash (aref octets (+ i 2)) 16)
                         (ash (aref octets (+ i 3)) 24))))
      (declare (type (unsigned-byte 32) bits))
      (setf (aref out k)
            (coerce (sb-kernel:make-single-float (if (logbitp 31 bits) (- bits #x100000000) bits))
                    'double-float)))))

(defun vector-text-octets (text)
  "The BLOB form (VECTOR-OCTETS) of a vector stored as TEXT in the form VECTOR-TEXT writes, or NIL
when TEXT is not that form. What a SQLite store's re-encode passes to
MNEMOSYNE/MIGRATE:REWRITE-SQLITE-TEXT-VALUES (#425): a malformed value is left as it was, and its
reader reports it as before."
  ;; ANY ERROR, not only DELIBERATION-FAILURE: a re-encode runs on every open, and one value it
  ;; cannot convert must leave that row as text, not stop the store from opening (#425's review).
  (handler-case (vector-octets (parse-vector-text text))
    (error () nil)))

(defun stored-distance (query value &optional buffer)
  "The cosine distance between QUERY, a (SIMPLE-ARRAY DOUBLE-FLOAT (*)), and VALUE, an embedding
as a store keeps it (a BLOB from VECTOR-OCTETS or the text form of VECTOR-TEXT), or NIL when VALUE
cannot be compared with QUERY: it has another number of dimensions, it is malformed, or the
distance is not finite. BUFFER, an array of QUERY's length, is reused to decode a BLOB.

What a scan over stored rows calls for each one, so that one row a store cannot read is skipped
and counted by the caller instead of failing the search or, with a NaN, taking a place among the
nearest (#425's review). Float traps are masked while it runs, so a corrupt value gives NIL
instead of a floating-point trap."
  (handler-case
      (sb-int:with-float-traps-masked (:invalid :overflow :divide-by-zero)
        (let ((stored (etypecase value
                        ((simple-array (unsigned-byte 8) (*))
                         (and (= (length value) (* 4 (length query)))
                              (decode-vector-octets value (and buffer (= (length buffer) (length query))
                                                               buffer))))
                        (string
                         (let ((numbers (parse-vector-text value)))
                           (and (= (length numbers) (length query))
                                (coerce numbers '(simple-array double-float (*)))))))))
          (when stored
            (let ((d (cosine-distance query stored)))
              (and (not (sb-ext:float-nan-p d)) (not (sb-ext:float-infinity-p d)) d)))))
    (error () nil)))

(defun stored-vector (value &optional into)
  "A stored embedding as a (SIMPLE-ARRAY DOUBLE-FLOAT (*)), whichever form it was stored in: a
BLOB from VECTOR-OCTETS, or the text form of VECTOR-TEXT that a SQLite store wrote before #425's
re-encode. INTO is as for DECODE-VECTOR-OCTETS, and is used only for a BLOB."
  (etypecase value
    ((simple-array (unsigned-byte 8) (*)) (decode-vector-octets value into))
    (string (coerce (parse-vector-text value) '(simple-array double-float (*))))))

;;; --- the K nearest, kept while scanning (#425) ---------------------------------
;;;
;;; A store with no vector index ranks its candidates in Lisp. Collecting every candidate and
;;; sorting holds them all at once; this keeps the LIMIT best seen so far, nearest first, ties by
;;; id ascending, the order pgvector's ORDER BY ... , id gives. LIMIT is small (10 to 150 in
;;; praxeon's callers), so the list is kept sorted by insertion: once it is full, a candidate
;;; that is not nearer than the last one costs one comparison.

(defstruct (nearest (:constructor make-nearest (limit)))
  "The LIMIT nearest candidates offered so far. See NEAREST-OFFER and NEAREST-ITEMS."
  (limit 10 :type (integer 0) :read-only t)
  (entries (make-array 0 :adjustable t :fill-pointer t) :read-only t))

(declaim (inline %nearer-p))
(defun %nearer-p (d1 id1 d2 id2)
  (or (< d1 d2) (and (= d1 d2) (string< id1 id2))))

(defun nearest-offer (nearest distance id item)
  "Offer ITEM, at DISTANCE, with ID (a string, for ties) to NEAREST. Keeps it if it is among the
LIMIT nearest so far. Returns NEAREST. A DISTANCE that is NaN or infinite is taken as
MOST-POSITIVE-DOUBLE-FLOAT, the farthest, so it cannot hold a place among the nearest: a NaN
compares false with everything, and in the last place it would make every later candidate look
no nearer."
  (when (or (not (realp distance))
            (and (floatp distance) (or (sb-ext:float-nan-p distance) (sb-ext:float-infinity-p distance))))
    (setf distance most-positive-double-float))
  (let* ((entries (nearest-entries nearest))
         (n (length entries))
         (limit (nearest-limit nearest)))
    (when (and (plusp limit)
               (or (< n limit)
                   (let ((last (aref entries (1- n))))
                     (%nearer-p distance id (first last) (second last)))))
      (let ((at (or (position-if (lambda (e) (%nearer-p distance id (first e) (second e))) entries)
                    n)))
        (when (= n limit) (decf (fill-pointer entries)))
        (vector-push-extend nil entries)
        (replace entries entries :start1 (1+ at) :start2 at :end2 (1- (length entries)))
        (setf (aref entries at) (list distance id item))))
    nearest))

(defun nearest-items (nearest)
  "The items NEAREST kept, nearest first, each as (DISTANCE . ITEM)."
  (map 'list (lambda (e) (cons (first e) (third e))) (nearest-entries nearest)))

;;; --- batching within a provider's limits -----------------------------------

(defun estimate-tokens (text)
  "An upper bound on the number of tokens TEXT becomes: its length in UTF-8 bytes.

A byte-level tokenizer produces at most one token per byte, so batches sized by this estimate
are smaller than they could be, never larger. If a request still exceeds a service's limit, the
service refuses it with an error, which reaches the caller as a DELIBERATION-FAILURE; no kind
here asks a service to shorten a text."
  (loop for ch across text
        sum (let ((code (char-code ch)))
              (cond ((< code #x80) 1)
                    ((< code #x800) 2)
                    ((< code #x10000) 3)
                    (t 4)))))

(defun split-into-batches (texts max-texts max-tokens)
  "TEXTS as a list of batches, in order, each holding at most MAX-TEXTS texts and at most
MAX-TOKENS tokens by ESTIMATE-TOKENS. NIL for either limit means none.

A text whose estimate alone exceeds MAX-TOKENS gets a batch to itself and is sent anyway, so
that the service refuses that text with an error. It is never dropped or shortened here."
  (let ((batches '()) (current '()) (count 0) (tokens 0))
    (dolist (text texts)
      (let ((n (estimate-tokens text)))
        (when (and current
                   (or (and max-texts (>= count max-texts))
                       (and max-tokens (> (+ tokens n) max-tokens))))
          (push (nreverse current) batches)
          (setf current '() count 0 tokens 0))
        (push text current)
        (incf count)
        (incf tokens n)))
    (when current (push (nreverse current) batches))
    (nreverse batches)))

;;; --- a service reached over HTTP ------------------------------------------

(defclass remote-embedding-provider (embedding-provider)
  ((model :initarg :model :reader %remote-model)
   (base-url :initarg :base-url :reader embedding-base-url)
   (api-key :initarg :api-key :initform nil :reader embedding-api-key)
   (dimensions :initarg :dimensions :reader %remote-dimensions)
   (stay-local :initarg :stay-local :initform nil :reader provider-stay-local))
  (:documentation "An embedding service reached over HTTP at BASE-URL/embeddings, with API-KEY
sent as a bearer token when set, replying with OpenAI's `data[].embedding' and `index' shape.
A subclass supplies EMBEDDING-REQUEST-BODY and its limits."))

(defmethod embedding-model-of ((p remote-embedding-provider)) (%remote-model p))
(defmethod embedding-dimensions ((p remote-embedding-provider)) (%remote-dimensions p))

(defgeneric embedding-request-body (provider texts input-type)
  (:documentation "The JSON body, as a hash-table, of one request embedding TEXTS (a vector of
strings). INPUT-TYPE is :DOCUMENT, :QUERY or NIL (not said). Separate from the POST so a test
can read the body that is actually built."))

(defgeneric embedding-post (provider body)
  (:documentation "Send BODY to PROVIDER's endpoint and return the parsed reply. The transport,
as a generic function so that a test can answer in its place without a network."))

(defun %embeddings-url (p)
  (concatenate 'string (embedding-base-url p) "/embeddings"))

(defmethod provider-url ((p remote-embedding-provider)) (values (embedding-base-url p) t))

;; Checked when made, while PRAXEON_OFFLINE is on (#1459); see the method on PROVIDER.
(defmethod initialize-instance :around ((p embedding-provider) &key)
  (%check-offline-provider (call-next-method)))

(defmethod provider-endpoint ((p remote-embedding-provider))
  (parse-endpoint (embedding-base-url p)))

(defmethod embedding-post ((p remote-embedding-provider) body)
  (let* ((payload (jzon:stringify body))
         (url (%embeddings-url p))
         (headers (append '(("content-type" . "application/json"))
                          (when (embedding-api-key p)
                            (list (cons "authorization"
                                        (format nil "Bearer ~A" (embedding-api-key p))))))))
    (handler-case (jzon:parse (%post-json url headers payload
                                          :stay-local (provider-stay-local p)))
      (praxeon/conditions:praxeon-error (e) (error e))
      ;; A STAY-LOCAL refusal is signalled as itself, not as a provider failure (#1293).
      (http:stay-local-refused (e) (error e))
      (error (e)
        (error (%request-failure (format nil "embeddings request to ~A failed" url) e))))))

(defun %embedding-vectors (parsed)
  "The embeddings from a parsed reply, in the order the API reported, as a list of vectors.

SORTED BY `index', NOT TAKEN IN ARRAY ORDER. The field exists because the server does not
promise the array matches the input order, and a batch that came back permuted would attach
every embedding to the wrong text -- silently, and in a store that is then queried by
similarity, which is the one place a wrong answer looks like a plausible one."
  (let* ((data (gethash "data" parsed))
         (rows '()))
    (unless (and data (plusp (length data)))
      (error 'praxeon/conditions:deliberation-failure
             :detail "embeddings reply carried no `data' array"))
    (map nil (lambda (row) (push row rows)) data)
    (mapcar (lambda (row)
              (map '(simple-array double-float (*))
                   (lambda (n) (coerce n 'double-float))
                   (gethash "embedding" row)))
            (sort (nreverse rows) #'<
                  :key (lambda (row) (or (gethash "index" row) 0))))))

(defun %remote-embed (p texts input-type)
  "Vectors for TEXTS, in order, sent in as many requests as P's limits require.
Each reply must carry exactly one vector per text sent; a reply with more or fewer would pair
vectors with the wrong texts, so it is refused."
  (loop for batch in (split-into-batches texts (embedding-max-texts p) (embedding-max-tokens p))
        append (let ((vectors (%embedding-vectors
                               (embedding-post p (embedding-request-body
                                                  p (coerce batch 'vector) input-type)))))
                 (unless (= (length vectors) (length batch))
                   (error 'praxeon/conditions:deliberation-failure
                          :detail (format nil "embeddings reply carried ~D vectors for ~D texts"
                                          (length vectors) (length batch))))
                 vectors)))

(defmethod embed ((p remote-embedding-provider) text)
  (first (%remote-embed p (list text) nil)))

(defmethod embed-batch ((p remote-embedding-provider) texts)
  (%remote-embed p texts nil))

(defmethod embed-documents ((p remote-embedding-provider) texts)
  (%remote-embed p texts :document))

(defmethod embed-query ((p remote-embedding-provider) text)
  (first (%remote-embed p (list text) :query)))

;;; --- OpenAI-compatible embeddings -----------------------------------------

(defclass openai-compatible-embeddings (remote-embedding-provider)
  ((model :initform (%model-or-default "openai" (%getenv "PRAXEON_EMBED_MODEL") nil
                                       '(":MODEL" "PRAXEON_EMBED_MODEL") "embedding model")
          :reader oai-embed-model)
   (base-url :initform (%setting-or-default "openai" "embedding base URL"
                                            (%getenv "PRAXEON_EMBED_BASE_URL") nil
                                            '(":BASE-URL" "PRAXEON_EMBED_BASE_URL"))
             :reader oai-embed-base-url)
   (api-key :initform (%getenv "PRAXEON_EMBED_API_KEY")
            :reader oai-embed-api-key)
   (dimensions :initform 1536
               :reader oai-embed-dimensions))
  (:documentation "Any OpenAI-compatible /embeddings endpoint as an embedding provider.
MODEL and BASE-URL have no defaults (#1455): when not passed and not set in
PRAXEON_EMBED_MODEL and PRAXEON_EMBED_BASE_URL, making one signals MISSING-PROVIDER-SETTING.
It does not distinguish documents from queries, so EMBED-DOCUMENTS and EMBED-QUERY send the
same request as EMBED-BATCH and EMBED.

DIMENSIONS IS REQUIRED IN PRACTICE AND DEFAULTED ONLY FOR THE COMMON CASE. The endpoint does
not announce its width before you call it, so this is a declaration about the deployment,
checked against the first reply rather than trusted."))

(defmethod embedding-max-texts ((p openai-compatible-embeddings))
  "OpenAI's limit on inputs per request."
  2048)

(defmethod embedding-max-tokens ((p openai-compatible-embeddings))
  "OpenAI's limit on tokens summed over one request's inputs."
  300000)

(defmethod embedding-request-body ((p openai-compatible-embeddings) texts input-type)
  (declare (ignore input-type))
  (let ((body (make-hash-table :test #'equal)))
    (setf (gethash "model" body) (oai-embed-model p)
          (gethash "input" body) texts)
    ;; text-embedding-3-* accept a narrower width; older models and most local servers
    ;; ignore it. Sent because when it IS honoured it makes the reply match the declaration
    ;; rather than merely be checked against it.
    (setf (gethash "dimensions" body) (oai-embed-dimensions p))
    body))

;;; --- Voyage AI embeddings (#286) -------------------------------------------

(defparameter *voyage-base-url* "https://api.voyageai.com/v1"
  "Voyage's API base URL. The class appends /embeddings to it.")

(defparameter *voyage-default-dimensions* 1024
  "The width the voyage-4 models return when no output_dimension is sent. pgvector indexes at
most 2,000 dimensions of `vector', so Voyage's 2,048 option cannot be indexed.")

(defparameter *voyage-max-tokens*
  '(("voyage-4-large" . 120000) ("voyage-4" . 320000) ("voyage-4-lite" . 1000000))
  "Voyage's limit on tokens per request, by model. A model not listed here is given the
smallest of these, which can only make its batches smaller than necessary.")

(defclass voyage-embeddings (remote-embedding-provider)
  ;; voyage-4 only outside offline mode (#1455).
  ((model :initform (%model-or-default "voyage" nil "voyage-4" '(":MODEL") "embedding model"))
   (base-url :initform *voyage-base-url*)
   (dimensions :initform *voyage-default-dimensions*))
  (:documentation "Voyage AI's /embeddings endpoint as an embedding provider.

Every request sends `truncation: false'. Voyage's default is to embed only the start of a text
that is too long; with false, such a text is an error instead of a vector for part of it.
EMBED-DOCUMENTS sends `input_type: \"document\"' and EMBED-QUERY `\"query\"', as Voyage's
documentation asks for retrieval. `output_dimension' is sent only when DIMENSIONS is not the
model's default width."))

(defmethod embedding-max-texts ((p voyage-embeddings))
  "Voyage's limit on texts per request."
  1000)

(defmethod embedding-max-tokens ((p voyage-embeddings))
  (or (cdr (assoc (embedding-model-of p) *voyage-max-tokens* :test #'string=))
      (reduce #'min *voyage-max-tokens* :key #'cdr)))

(defmethod embedding-request-body ((p voyage-embeddings) texts input-type)
  (let ((body (make-hash-table :test #'equal)))
    (setf (gethash "model" body) (embedding-model-of p)
          (gethash "input" body) texts
          ;; jzon writes NIL as false.
          (gethash "truncation" body) nil)
    (when input-type
      (setf (gethash "input_type" body) (ecase input-type
                                          (:document "document")
                                          (:query "query"))))
    (unless (eql (embedding-dimensions p) *voyage-default-dimensions*)
      (setf (gethash "output_dimension" body) (embedding-dimensions p)))
    body))

;;; --- selection, mirroring the completion side ------------------------------

(defvar *embedding-impls* '()
  "Alist of lowercased impl name -> a thunk returning a fresh EMBEDDING-PROVIDER.

Its own registry rather than an entry in *PROVIDER-IMPLS*: the two answer different
questions, and a single registry would let PRAXEON_LLM_IMPL select something that cannot
complete, or PRAXEON_EMBED_IMPL something that cannot embed.")

(defun register-embedding-impl (name constructor)
  "Register CONSTRUCTOR (a function of no arguments) under NAME. Returns NAME."
  (let ((key (string-downcase name)))
    (setf *embedding-impls*
          (acons key constructor
                 (remove key *embedding-impls* :key #'car :test #'string=))))
  name)

(defun %embed-env-for (impl setting)
  "The embedding SETTING (\"API_KEY\", \"BASE_URL\", \"MODEL\" or \"DIMENSIONS\") for
backend IMPL, most specific first: PRAXEON_<ROLE>_EMBED_<SETTING>, PRAXEON_EMBED_<SETTING>,
then IMPL's own variable. NIL when none is set; the caller supplies IMPL's default.

IMPL's own variable for the model and the width carries EMBED_ (PRAXEON_OPENAI_EMBED_MODEL),
because PRAXEON_<IMPL>_MODEL is the chat model of a backend that serves both. The key and the
endpoint are the backend's own (PRAXEON_VOYAGE_API_KEY). No chat variable is read (#290)."
  (or (and *provider-role*
           (%getenv (format nil "PRAXEON_~:@(~A~)_EMBED_~A" *provider-role* setting)))
      (%getenv (format nil "PRAXEON_EMBED_~A" setting))
      (%getenv (%embed-impl-variable impl setting))))

(defun %embed-impl-variable (impl setting)
  "IMPL's own variable for the embedding SETTING, such as PRAXEON_OPENAI_EMBED_MODEL or
PRAXEON_LLAMA_CPP_BASE_URL. A hyphen in IMPL is an underscore, as for a chat setting."
  (format nil "PRAXEON_~A_~:[~;EMBED_~]~A" (%env-name impl)
          (member setting '("MODEL" "DIMENSIONS") :test #'string=) setting))

(defun %embed-variables (impl setting)
  "The variables %EMBED-ENV-FOR reads for SETTING of backend IMPL, most specific first, for a
MISSING-PROVIDER-SETTING to list."
  (append (and *provider-role*
               (list (format nil "PRAXEON_~:@(~A~)_EMBED_~A" *provider-role* setting)))
          (list (format nil "PRAXEON_EMBED_~A" setting)
                (%embed-impl-variable impl setting))))

(defun %embed-required-key (impl)
  "The embedding API key for IMPL, or MISSING-PROVIDER-KEY listing the variables that would
supply one. For a hosted backend, where a request without a key cannot succeed."
  (or (%embed-env-for impl "API_KEY")
      (error 'praxeon/conditions:missing-provider-key
             :impl impl :role *provider-role*
             :variables (append
                         (and *provider-role*
                              (list (format nil "PRAXEON_~:@(~A~)_EMBED_API_KEY"
                                            *provider-role*)))
                         (list "PRAXEON_EMBED_API_KEY"
                               (format nil "PRAXEON_~A_API_KEY" (%env-name impl)))))))

(defun make-embedding-provider-from-env (&key role)
  "Construct the embedding provider for ROLE, or the process-wide one when ROLE is NIL.

The backend is named by PRAXEON_<ROLE>_EMBED_IMPL, then PRAXEON_EMBED_IMPL. There is no
default: when neither is set this signals NO-EMBEDDING-PROVIDER before any request, and an app
that can do without embeddings handles it (#290). A name nothing is registered under signals
DELIBERATION-FAILURE.

CALL THIS ON THE THREAD THAT OWNS THE ROLE. It reads `*provider-role*', and #158 records
that a resolution inside a worker thread falls through to the shared level without erroring
-- the wrong model, quietly. Resolve here and pass the provider to EMBED."
  (let* ((*provider-role* (and role (string role)))
         (impl (or (and *provider-role*
                        (%getenv (format nil "PRAXEON_~:@(~A~)_EMBED_IMPL" *provider-role*)))
                   (%getenv "PRAXEON_EMBED_IMPL")))
         (ctor (and impl
                    (cdr (assoc (string-downcase impl) *embedding-impls* :test #'string=)))))
    (unless impl
      (error 'praxeon/conditions:no-embedding-provider :role *provider-role*))
    (unless ctor
      (error 'praxeon/conditions:deliberation-failure
             :detail (format nil "no embedding impl registered for impl=~A~@[ (role ~A)~]"
                             impl role)))
    (funcall ctor)))

(defun make-openai-embeddings-from-env (impl &optional default-base-url key-required)
  "An OPENAI-COMPATIBLE-EMBEDDINGS provider for IMPL, each setting found by %EMBED-ENV-FOR.
There is no default model, and the base URL defaults to DEFAULT-BASE-URL only; a missing one
signals MISSING-PROVIDER-SETTING (#1455). KEY-REQUIRED is true for a hosted service, where a
missing key is reported here rather than by the first request."
  (let ((declared (%embed-env-for impl "DIMENSIONS")))
    (make-instance 'openai-compatible-embeddings
                   :model (%model-or-default impl (%embed-env-for impl "MODEL") nil
                                             (%embed-variables impl "MODEL") "embedding model")
                   :base-url (%setting-or-default impl "embedding base URL"
                                                  (%embed-env-for impl "BASE_URL")
                                                  default-base-url
                                                  (%embed-variables impl "BASE_URL"))
                   :api-key (if key-required
                                (%embed-required-key impl)
                                (%embed-env-for impl "API_KEY"))
                   :dimensions (if declared (parse-integer declared) 1536))))

(defun make-voyage-embeddings-from-env ()
  "A VOYAGE-EMBEDDINGS provider, each setting found by %EMBED-ENV-FOR. A key is required:
PRAXEON_<ROLE>_EMBED_API_KEY, PRAXEON_EMBED_API_KEY or PRAXEON_VOYAGE_API_KEY."
  (let ((declared (%embed-env-for "voyage" "DIMENSIONS")))
    (make-instance 'voyage-embeddings
                   :model (%model-or-default "voyage" (%embed-env-for "voyage" "MODEL") "voyage-4"
                                             (%embed-variables "voyage" "MODEL") "embedding model")
                   :base-url (or (%embed-env-for "voyage" "BASE_URL") *voyage-base-url*)
                   :api-key (%embed-required-key "voyage")
                   :dimensions (if declared
                                   (parse-integer declared)
                                   *voyage-default-dimensions*))))

(register-embedding-impl "openai" (lambda () (make-openai-embeddings-from-env "openai")))
(register-embedding-impl "ollama"
                         (lambda () (make-openai-embeddings-from-env
                                     "ollama" "http://localhost:11434/v1")))
;; llama.cpp's llama-server serves /v1/embeddings (#1455). Start one with --embeddings and the
;; embedding model, and name that model in PRAXEON_EMBED_MODEL or PRAXEON_LLAMA_CPP_EMBED_MODEL.
;; Its default address is the chat server's, 127.0.0.1:8080; a second server on another port is
;; set with PRAXEON_EMBED_BASE_URL.
(register-embedding-impl "llama-cpp"
                         (lambda () (make-openai-embeddings-from-env
                                     "llama-cpp" "http://127.0.0.1:8080/v1")))
(register-embedding-impl "openrouter"
                         (lambda () (make-openai-embeddings-from-env
                                     "openrouter" "https://openrouter.ai/api/v1" t)))
(register-embedding-impl "voyage" #'make-voyage-embeddings-from-env)
