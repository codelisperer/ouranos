;;;; rerank.lisp --- ordering search candidates by how well they answer a query, as a provider
;;;; call (#316).
;;;;
;;;; A reranker reads a query and a list of candidate passages together and scores each passage
;;;; against the query. That is slower than comparing vectors, so it runs on the few hundred
;;;; candidates a search has already found, and it orders them better than the search did.
;;;; Anthropic's contextual-retrieval article measured the share of queries whose answer was not
;;;; in the top 20 chunks falling from 2.9% to 1.9% when a reranker was added to contextual
;;;; embeddings and BM25.
;;;;
;;;; A SEPARATE HIERARCHY, NOT A CAPABILITY ON `PROVIDER', for the reason embedding.lisp gives:
;;;; Anthropic has no rerank endpoint, so a chat provider must not be something a caller can
;;;; hand where a reranker is needed.
;;;;
;;;; HOW A RERANKER FINDS ITS SETTINGS, following #290's rules for embeddings. For backend X each
;;;; setting resolves, most specific first:
;;;;   1. PRAXEON_<ROLE>_RERANK_<SETTING>, when a role is being resolved;
;;;;   2. PRAXEON_RERANK_<SETTING>;
;;;;   3. X's own variable: PRAXEON_<X>_API_KEY and PRAXEON_<X>_BASE_URL for the key and the
;;;;      endpoint, PRAXEON_<X>_RERANK_MODEL for the model;
;;;;   4. X's built-in default, which exists for the endpoint and the model, never for a key.
;;;; There is no default reranker: with no PRAXEON_<ROLE>_RERANK_IMPL or PRAXEON_RERANK_IMPL,
;;;; `make-reranker-from-env' signals NO-RERANKER.

(in-package #:praxeon/llm)

;;; --- the protocol ----------------------------------------------------------

(defclass reranker () ()
  (:documentation "Anything that can order texts by how well each answers a query. A separate
hierarchy from PROVIDER and EMBEDDING-PROVIDER; see this file's commentary."))

(defgeneric rerank (reranker query documents)
  (:documentation "DOCUMENTS, a list of strings, ordered by how well each answers QUERY, best
first, as a list of (INDEX . SCORE) conses. INDEX is the document's position in DOCUMENTS and
SCORE its relevance, a real number, higher being better. Every document appears exactly once.
A reply that names a document twice, leaves one out or names one that was not sent signals
PRAXEON/CONDITIONS:DELIBERATION-FAILURE."))

(defgeneric reranker-model-of (reranker)
  (:documentation "The model a reranker uses, or NIL when it has none to name.")
  (:method ((r reranker)) nil))

(defun %check-ranking (ranking count)
  "Signal unless RANKING holds each index below COUNT exactly once, each with a real score."
  (let ((seen (make-array count :initial-element nil)))
    (dolist (entry ranking)
      (let ((index (car entry)))
        (unless (and (integerp index) (< -1 index count) (realp (cdr entry))
                     (not (aref seen index)))
          (error 'praxeon/conditions:deliberation-failure
                 :detail (format nil "rerank reply entry ~S is not a new index below ~D with a score"
                                 entry count)))
        (setf (aref seen index) t)))
    (unless (every #'identity seen)
      (error 'praxeon/conditions:deliberation-failure
             :detail (format nil "rerank reply scored ~D of the ~D documents sent"
                             (count t seen) count)))
    ranking))

(defmethod rerank :around ((r reranker) query documents)
  (check-type query string)
  (if (null documents)
      '()
      (let ((start (get-internal-real-time))
            ;; Under *RETRY* when an app set one (#79).
            (ranking (%check-ranking (%with-retry (lambda () (call-next-method)))
                                     (length documents))))
        ;; Counts only, never the query or the documents, as for a completion.
        (log:debug "rerank" :reranker (string (type-of r)) :model (reranker-model-of r)
                            :documents (length documents) :ms (%ms-since start))
        ranking)))

;;; --- Voyage AI's rerank endpoint -------------------------------------------

(defparameter *voyage-rerank-limits*
  '(("rerank-2.5"      8000 32000 600000)
    ("rerank-2.5-lite" 8000 32000 600000)
    ("rerank-2"        4000 16000 600000)
    ("rerank-2-lite"   4000 16000 600000)
    ("rerank-1"        2000  8000 300000)
    ("rerank-lite-1"   1000  4000 300000))
  "Voyage's limits by model, as read from its rerank API reference on 2026-09-29: the query's
tokens, the query's and one document's tokens together, and the tokens of one request, counted
as the query's tokens times the number of documents plus every document's. Each request also
takes at most 1,000 documents. A model not listed here is given the smallest of these limits.")

(defparameter *voyage-rerank-max-documents* 1000
  "Voyage's limit on documents per rerank request.")

(defclass voyage-reranker (reranker)
  ;; rerank-2.5 only outside offline mode (#1455).
  ((model :initarg :model
          :initform (%model-or-default "voyage" nil "rerank-2.5" '(":MODEL") "rerank model")
          :reader reranker-model)
   (base-url :initarg :base-url :initform *voyage-base-url* :reader reranker-base-url)
   (api-key :initarg :api-key :initform nil :reader reranker-api-key))
  (:documentation "Voyage AI's /rerank endpoint as a reranker.

Every request sends `truncation: false'. Voyage's default shortens a query or a document that is
over the model's limit and scores what is left; with false, such a request is an error instead
of a score for part of a document. Requests are split to stay within the documents and total
tokens a request may carry, estimated with ESTIMATE-TOKENS, which never undercounts."))

(defmethod reranker-model-of ((r voyage-reranker)) (reranker-model r))

(defun %voyage-rerank-total-limit (model)
  (third (rest (or (assoc model *voyage-rerank-limits* :test #'string=)
                   (first (last *voyage-rerank-limits*))))))

(defgeneric rerank-request-body (reranker query documents)
  (:documentation "The JSON body, as a hash-table, of one request scoring DOCUMENTS (a vector of
strings) against QUERY. Separate from the POST so a test can read the body that is built."))

(defgeneric rerank-post (reranker body)
  (:documentation "Send BODY to RERANKER's endpoint and return the parsed reply. The transport,
as a generic function so that a test can answer in its place without a network."))

(defmethod rerank-request-body ((r voyage-reranker) query documents)
  (let ((body (make-hash-table :test #'equal)))
    (setf (gethash "query" body) query
          (gethash "documents" body) documents
          (gethash "model" body) (reranker-model r)
          ;; jzon writes NIL as false.
          (gethash "truncation" body) nil)
    body))

(defun %rerank-url (r)
  (concatenate 'string (reranker-base-url r) "/rerank"))

(defmethod provider-url ((r voyage-reranker)) (values (reranker-base-url r) t))

;; Checked when made, while PRAXEON_OFFLINE is on (#1459); see the method on PROVIDER.
(defmethod initialize-instance :around ((r reranker) &key)
  (%check-offline-provider (call-next-method)))

(defmethod provider-endpoint ((r voyage-reranker))
  (parse-endpoint (reranker-base-url r)))

(defmethod rerank-post ((r voyage-reranker) body)
  (let* ((payload (jzon:stringify body))
         (url (%rerank-url r))
         (headers (append '(("content-type" . "application/json"))
                          (when (reranker-api-key r)
                            (list (cons "authorization"
                                        (format nil "Bearer ~A" (reranker-api-key r))))))))
    (handler-case (jzon:parse (%post-json url headers payload))
      (praxeon/conditions:praxeon-error (e) (error e))
      (error (e)
        (error (%request-failure (format nil "rerank request to ~A failed" url) e))))))

(defun %rerank-batches (query documents max-documents max-tokens)
  "DOCUMENTS as a list of (START . BATCH), in order, each BATCH within MAX-DOCUMENTS and within
MAX-TOKENS counted as the query's tokens once per document plus the documents' own. A document
that alone exceeds the limit is sent in a batch of its own, so that the service refuses it."
  (let ((q (estimate-tokens query))
        (batches '()) (current '()) (start 0) (count 0) (tokens 0))
    (loop for document in documents
          for i from 0
          for n = (+ q (estimate-tokens document))
          do (when (and current (or (>= count max-documents) (> (+ tokens n) max-tokens)))
               (push (cons start (nreverse current)) batches)
               (setf current '() start i count 0 tokens 0))
             (push document current)
             (incf count)
             (incf tokens n))
    (when current (push (cons start (nreverse current)) batches))
    (nreverse batches)))

(defmethod rerank ((r voyage-reranker) query documents)
  (let ((ranking '()))
    (dolist (batch (%rerank-batches query documents *voyage-rerank-max-documents*
                                    (%voyage-rerank-total-limit (reranker-model r))))
      (let ((data (gethash "data" (rerank-post r (rerank-request-body
                                                  r query (coerce (cdr batch) 'vector))))))
        (unless (vectorp data)
          (error 'praxeon/conditions:deliberation-failure
                 :detail "rerank reply carried no `data' array"))
        (setf ranking (nconc (%batch-ranking batch data "relevance_score") ranking))))
    (%ranking-by-score ranking)))

(defun %batch-ranking (batch rows score-key)
  "The (INDEX . SCORE) entries of one batch's reply ROWS, a vector of objects carrying `index' and
SCORE-KEY, with each index moved from its position in the request to its position in the whole
list. BATCH is (OFFSET . DOCUMENTS), as %RERANK-BATCHES makes it.

EACH BATCH IS CHECKED AGAINST ITS OWN LENGTH BEFORE THE OFFSET IS ADDED. The :AROUND method's
check sees only the combined ranking, and shifted indexes can pass it while being wrong: with four
documents in requests of two, replies naming 0 and 2, then -1 and 1, shift to 0, 2, 1 and 3,
which covers the whole list once while one request named a document it was not sent and the
other a negative index."
  (let ((entries (loop for row across rows
                       collect (if (hash-table-p row)
                                   (cons (gethash "index" row) (gethash score-key row))
                                   (cons nil nil)))))
    (%check-ranking entries (length (cdr batch)))
    (mapcar (lambda (e) (cons (+ (car batch) (car e)) (cdr e))) entries)))

(defun %ranking-by-score (ranking)
  "RANKING, a list of (INDEX . SCORE) gathered from one or more requests, best score first, ties
in document order. Scores from separate requests are comparable: each is the model's relevance of
one document to the query, not a rank within its request. A malformed entry is left for the
:AROUND method to refuse, so a list holding one is returned unsorted."
  (if (every (lambda (e) (realp (cdr e))) ranking)
      (stable-sort (sort ranking #'< :key (lambda (e) (if (integerp (car e)) (car e) -1)))
                   #'> :key #'cdr)
      ranking))

;;; --- Text Embeddings Inference (#1456) ------------------------------------
;;;
;;; Hugging Face's Text Embeddings Inference (TEI) serves a reranker model at POST <base>/rerank.
;;; The body has `query' and `texts', and the reply is a JSON array of objects carrying `index'
;;; and `score' (RerankRequest and Rank in router/src/http/types.rs, read at TEI v1.10.1). Its
;;; router listens on port 3000 by default.

(defparameter *tei-rerank-max-documents* 32
  "Documents per request. TEI refuses a request with more texts than its --max-client-batch-size,
32 by default at v1.10.1.")

(defclass tei-reranker (reranker)
  ((base-url :initarg :base-url :initform "http://127.0.0.1:3000" :reader reranker-base-url)
   (model :initarg :model :initform nil :reader reranker-model)
   (api-key :initarg :api-key :initform nil :reader reranker-api-key)
   (max-documents :initarg :max-documents :initform *tei-rerank-max-documents*
                  :reader tei-reranker-max-documents)
   (stay-local :initarg :stay-local :initform nil :reader provider-stay-local))
  (:documentation "A Text Embeddings Inference server ranking with a reranker model, reached at
BASE-URL/rerank, on this machine or the deployment's network. See the commentary above this class
for the request and reply.

MODEL IS NOT SENT. TEI ranks with the one model it was started with. MODEL names it for the logs
only, and may be NIL. API-KEY, when set, is sent as a bearer token, which TEI checks when started
with --api-key. Requests carry at most MAX-DOCUMENTS documents each. STAY-LOCAL is
PROVIDER-STAY-LOCAL (#1293).

`TRUNCATE: FALSE' IS SENT, NOT LEFT TO THE SERVER. TEI truncates an input over the model's limit
unless the request says otherwise: it uses the request's `truncate' when present and its own
--auto-truncate, true by default, when not (router/src/http/server.rs, read at v1.10.1). A
truncated document is scored on its beginning alone, so an answer later in it is missed without
any sign. With false, TEI refuses the request instead, as the Voyage reranker does with
`truncation: false'."))

(defmethod reranker-model-of ((r tei-reranker)) (reranker-model r))

(defmethod rerank-request-body ((r tei-reranker) query documents)
  (let ((body (make-hash-table :test #'equal)))
    (setf (gethash "query" body) query
          (gethash "texts" body) documents
          ;; jzon writes NIL as false.
          (gethash "truncate" body) nil)
    body))

(defmethod provider-endpoint ((r tei-reranker))
  (parse-endpoint (reranker-base-url r)))

;; Sends over HTTP, so PRAXEON_OFFLINE checks BASE-URL when the reranker is made, as it does for
;; the Voyage reranker (#1459, #1493's review).
(defmethod provider-url ((r tei-reranker)) (values (reranker-base-url r) t))

(defmethod rerank-post ((r tei-reranker) body)
  (let* ((payload (jzon:stringify body))
         (url (%rerank-url r))
         (headers (append '(("content-type" . "application/json"))
                          (when (reranker-api-key r)
                            (list (cons "authorization"
                                        (format nil "Bearer ~A" (reranker-api-key r))))))))
    (handler-case (jzon:parse (%post-json url headers payload
                                          :stay-local (provider-stay-local r)))
      (praxeon/conditions:praxeon-error (e) (error e))
      ;; A STAY-LOCAL refusal is signalled as itself, not as a provider failure (#1293).
      (http:stay-local-refused (e) (error e))
      (error (e)
        (error (%request-failure (format nil "rerank request to ~A failed" url) e))))))

(defmethod rerank ((r tei-reranker) query documents)
  (let ((ranking '()))
    (dolist (batch (%rerank-batches query documents (tei-reranker-max-documents r)
                                    most-positive-fixnum))
      (let ((rows (rerank-post r (rerank-request-body r query (coerce (cdr batch) 'vector)))))
        (unless (vectorp rows)
          (error 'praxeon/conditions:deliberation-failure
                 :detail "TEI rerank reply was not an array of {index, score}"))
        (setf ranking (nconc (%batch-ranking batch rows "score") ranking))))
    (%ranking-by-score ranking)))

;;; --- selection -------------------------------------------------------------

(defvar *reranker-impls* '()
  "Alist of lowercased impl name -> a function of no arguments returning a fresh RERANKER.")

(defun register-reranker-impl (name constructor)
  "Register CONSTRUCTOR (a function of no arguments) under NAME. Returns NAME."
  (let ((key (string-downcase name)))
    (setf *reranker-impls*
          (acons key constructor (remove key *reranker-impls* :key #'car :test #'string=))))
  name)

(defun %rerank-env-for (impl setting)
  "The reranker SETTING (\"API_KEY\", \"BASE_URL\" or \"MODEL\") for backend IMPL, most
specific first; see this file's commentary. NIL when none is set."
  (or (and *provider-role*
           (%getenv (format nil "PRAXEON_~:@(~A~)_RERANK_~A" *provider-role* setting)))
      (%getenv (format nil "PRAXEON_RERANK_~A" setting))
      (%getenv (%rerank-impl-variable impl setting))))

(defun %rerank-impl-variable (impl setting)
  "IMPL's own variable for the reranker SETTING, such as PRAXEON_VOYAGE_RERANK_MODEL. A hyphen in
IMPL is an underscore, as for a chat setting."
  (format nil "PRAXEON_~A_~:[~;RERANK_~]~A" (%env-name impl) (string= setting "MODEL") setting))

(defun %rerank-variables (impl setting)
  "The variables %RERANK-ENV-FOR reads for SETTING of backend IMPL, most specific first."
  (append (and *provider-role*
               (list (format nil "PRAXEON_~:@(~A~)_RERANK_~A" *provider-role* setting)))
          (list (format nil "PRAXEON_RERANK_~A" setting)
                (%rerank-impl-variable impl setting))))

(defun make-reranker-from-env (&key role)
  "Construct the reranker for ROLE, or the process-wide one when ROLE is NIL. The backend is
named by PRAXEON_<ROLE>_RERANK_IMPL, then PRAXEON_RERANK_IMPL. There is no default: when neither
is set this signals NO-RERANKER before any request, and an app that can search without one
handles it. A name nothing is registered under signals DELIBERATION-FAILURE. Call it on the
thread that owns the role, as MAKE-EMBEDDING-PROVIDER-FROM-ENV says."
  (let* ((*provider-role* (and role (string role)))
         (impl (or (and *provider-role*
                        (%getenv (format nil "PRAXEON_~:@(~A~)_RERANK_IMPL" *provider-role*)))
                   (%getenv "PRAXEON_RERANK_IMPL")))
         (ctor (and impl
                    (cdr (assoc (string-downcase impl) *reranker-impls* :test #'string=)))))
    (unless impl
      (error 'praxeon/conditions:no-reranker :role *provider-role*))
    (unless ctor
      (error 'praxeon/conditions:deliberation-failure
             :detail (format nil "no reranker impl registered for impl=~A~@[ (role ~A)~]"
                             impl role)))
    (funcall ctor)))

(defun make-voyage-reranker-from-env ()
  "A VOYAGE-RERANKER, each setting found by %RERANK-ENV-FOR. A key is required:
PRAXEON_<ROLE>_RERANK_API_KEY, PRAXEON_RERANK_API_KEY or PRAXEON_VOYAGE_API_KEY."
  (make-instance
   'voyage-reranker
   :model (%model-or-default "voyage" (%rerank-env-for "voyage" "MODEL") "rerank-2.5"
                             (%rerank-variables "voyage" "MODEL") "rerank model")
   :base-url (or (%rerank-env-for "voyage" "BASE_URL") *voyage-base-url*)
   :api-key (or (%rerank-env-for "voyage" "API_KEY")
                (error 'praxeon/conditions:missing-provider-key
                       :impl "voyage" :role *provider-role*
                       :variables (append
                                   (and *provider-role*
                                        (list (format nil "PRAXEON_~:@(~A~)_RERANK_API_KEY"
                                                      *provider-role*)))
                                   (list "PRAXEON_RERANK_API_KEY" "PRAXEON_VOYAGE_API_KEY"))))))

(register-reranker-impl "voyage" #'make-voyage-reranker-from-env)

(defun make-tei-reranker-from-env ()
  "A TEI-RERANKER, each setting found by %RERANK-ENV-FOR, the base URL defaulting to TEI's own
address, http://127.0.0.1:3000. No key and no model are required: a local server usually has
neither, and ranks with the model it was started with."
  (make-instance 'tei-reranker
                 :base-url (or (%rerank-env-for "tei" "BASE_URL") "http://127.0.0.1:3000")
                 :model (%rerank-env-for "tei" "MODEL")
                 :api-key (%rerank-env-for "tei" "API_KEY")))

(register-reranker-impl "tei" #'make-tei-reranker-from-env)

;;; llama.cpp's llama-server, started with --reranking (#1222), takes the same request at
;;; POST <base>/rerank and answers it in TEI's format. A body with `texts' sets is_tei_format, and
;;; the reply is then a bare array of objects carrying `index' and `score' (server-context.cpp and
;;; format_response_rerank in server-common.cpp, read at the pinned v1.2.0, 7b923e60). It ignores
;;; `truncate'. It does not truncate a rerank input either: an input longer than the physical batch
;;; is refused with "input (N tokens) is too large to process", which a reranker reports as the
;;; request failing. So a TEI-RERANKER serves llama-server unchanged, and this backend differs
;;; only in its default address and in which variables it reads.

(defun make-llama-cpp-reranker-from-env ()
  "A TEI-RERANKER for a llama-server started with --reranking and a reranker model (#1222). Each
setting is found by %RERANK-ENV-FOR: the base URL in PRAXEON_RERANK_BASE_URL or
PRAXEON_LLAMA_CPP_BASE_URL, defaulting to llama-server's own address, http://127.0.0.1:8080. No key
and no model are required: llama-server serves the one model it was started with, and checks a key
only when started with --api-key. PRAXEON_LLAMA_CPP_BASE_URL is also the llama-cpp chat backend's,
so a reranking server separate from the chat server is named in PRAXEON_RERANK_BASE_URL."
  (make-instance 'tei-reranker
                 :base-url (or (%rerank-env-for "llama-cpp" "BASE_URL") "http://127.0.0.1:8080")
                 :model (%rerank-env-for "llama-cpp" "MODEL")
                 :api-key (%rerank-env-for "llama-cpp" "API_KEY")))

(register-reranker-impl "llama-cpp" #'make-llama-cpp-reranker-from-env)
