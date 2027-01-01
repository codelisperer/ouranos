;;;; retrieval/similar.lisp --- embedding a corpus, and similarity retrieval (#138).
;;;;
;;;; The half of praxeon/retrieval that needs an embedding provider. Syncing and exact
;;;; retrieval are in corpus.lisp, in a package that cannot name one.
;;;;
;;;; THE PROVIDER IS PASSED IN, NEVER RESOLVED HERE (#158). An app resolves it once with
;;;; `praxeon/llm:make-embedding-provider-from-env' on the thread that owns the role, and
;;;; handles `praxeon/conditions:no-embedding-provider' there by using exact retrieval alone.
;;;;
;;;; SIMILARITY IS AN EXACT SCAN WITHIN ONE CORPUS in the first build. The query filters on the
;;;; corpus and on the deriver through a b-tree index, and computes the cosine distance of every
;;;; chunk that passes. There is no vector index, so no index can return fewer rows than asked
;;;; after the filter, and a result is COMPLETE whenever every chunk has a current embedding.
;;;; The pull request for #138 reports the scan's time at the first app's corpus sizes.
;;;;
;;;; On SQLite (#369) the embedding is text and the cosine distance is computed here, over the
;;;; same candidates the Postgres query reads: every chunk of the corpus DERIVER embedded.

(in-package #:praxeon/retrieval)

(defun deriver-of (embedder)
  "The deriver recorded with an embedding: the model id and the width, for example
\"voyage-4/1024\". ADR-0002 counts a changed width as a changed deriver.

When a verified model manifest lists the model's file (PRAXEON/MODELS, #1458), the file's SHA-256
follows, as in \"granite-embed/768/sha256:<64 hex digits>\", so embeddings made from another file
under the same model id are stale and are made again."
  (let* ((model (llm:embedding-model-of embedder))
         (digest (llm:model-file-digest model)))
    (format nil "~A/~D~@[/sha256:~A~]"
            (or model (string-downcase (type-of embedder)))
            (llm:embedding-dimensions embedder)
            digest)))

(defun %stale-clause (deriver)
  "Chunks with no current embedding from DERIVER: never embedded, embedded by another model, or
embedded from an input that has since changed because a context was written (#316). A chunk
synced before #316's step 3 has no INPUT_FINGERPRINT, so the last comparison is NULL for it and
its embedding stays current."
  (list :or (list :is-null :embedding_fingerprint)
        (list :is-null :embedding_deriver)
        (list :<> :embedding_deriver deriver)
        (list :<> :embedding_fingerprint :input_fingerprint)))

(defun %check-width (corpus embedder)
  (llm:check-embedding-dimensions embedder (store-dimensions (corpus-store corpus))
                                  :source (format nil "the chunk store ~A"
                                                  (store-table (corpus-store corpus)))))

(setf rc::*sqlite-embedding-reencoder* #'llm:vector-text-octets)

(defun %vector-text (store vector)
  "VECTOR as STORE's embedding column takes it, after refusing one of the wrong width. On
Postgres, the text form pgvector accepts, through mnemosyne's cast. On SQLite, a BLOB of single
floats (PRAXEON/LLM:VECTOR-OCTETS, #425); the error for a wrong width is the same one."
  (when (rc::%sqlite-p store)
    (return-from %vector-text (llm:vector-octets vector (store-dimensions store))))
  (let ((changeset (cs:cast (rc::store-schema-name store) (list :embedding vector) '(:embedding))))
    (unless (cs:changeset-valid-p changeset)
      (error 'praxeon/conditions:deliberation-failure
             :detail (format nil "embedding rejected by cast: ~S" (cs:changeset-errors changeset))))
    (cs:get-change changeset :embedding)))

(defun embed-pending (corpus embedder &key (batch-size 64) document)
  "Embed every chunk of CORPUS that has no embedding from EMBEDDER's current model, as
documents, in batches of BATCH-SIZE texts. Returns the number of chunks embedded.

DOCUMENT, a document's id, embeds only that document's chunks. An app that embeds as it takes each
document in passes it, because a chunk the provider fails on stays pending: without DOCUMENT the next
call, for any document, meets the same chunk and fails too.

What is embedded is the chunk's context, a blank line and its text, or the text alone when it has
no context (#316). The embedding's fingerprint covers exactly that input, so a new context makes
the chunk pending again.

This is also the re-embed after a model change: every chunk whose recorded deriver differs is
pending. A vector is written only if its chunk still holds the text and context that were
embedded, so a chunk replaced by a sync, or given a new context, in the meantime is embedded
next time.
THE PROVIDER IS CALLED WITH NO CORPUS LOCK HELD (#1194). Each batch is read under the corpus
lock and written under it, and the call between them holds neither it nor the database lock, so
a sync of the same corpus, and searches on the same store, run during the call instead of
waiting for the whole rebuild. The guarded write above is what makes that safe: a chunk a sync
replaced during the call is not written, and is pending next time. One run per corpus at a time
is kept by WITH-CORPUS-RUN-LOCK, which syncs do not take, so two runs do not pay for the same
batch. A run for one DOCUMENT waits only for another run for that document (#1609)."
  (unless (typep batch-size '(integer 1))
    (error "praxeon/retrieval: :batch-size must be a positive integer, not ~S" batch-size))
  (%check-width corpus embedder)
  (let* ((store (corpus-store corpus))
         (table (store-table store))
         (deriver (deriver-of embedder))
         (last-id nil)
         (count 0))
    (with-corpus-run-lock (corpus :document document)
      (loop
        (let ((rows (with-corpus-lock (corpus)
                      (rc::%fetch store
                                  (list :select '(:id :text :context :section_fingerprint)
                                        :from (list table)
                                        :where (apply #'corpus-where corpus
                                                      (%stale-clause deriver)
                                                      (append
                                                       (when document
                                                         (list (list := :document_id document)))
                                                       (when last-id (list (list :> :id last-id)))))
                                        :order-by '(:id)
                                        :limit batch-size)))))
          (when (null rows) (return count))
          (let* ((inputs (mapcar (lambda (r) (rc::%embed-input (param:row-value r :context)
                                                                (param:row-value r :text)))
                                 rows))
                 ;; No lock is held here (#1194).
                 (vectors (llm:embed-documents embedder inputs)))
            (with-corpus-lock (corpus)
             (rc::with-db (store)
              (conn:with-transaction ((store-connection store))
                (loop for row in rows
                      for vector in vectors
                      for input in inputs
                      for context = (param:row-value row :context)
                      for fp = (section-fingerprint input)
                      for n = (rc::%run store
                                        (list :update table
                                              :set (list :embedding (%vector-text store vector)
                                                         ;; The fingerprint covers what was
                                                         ;; embedded, context and text
                                                         ;; (ADR-0002).
                                                         :embedding_fingerprint fp
                                                         :input_fingerprint fp
                                                         :embedding_deriver deriver)
                                              :where (corpus-where
                                                      corpus
                                                      (list := :id (param:row-value row :id))
                                                      (list := :section_fingerprint
                                                            (param:row-value row :section_fingerprint))
                                                      (if context
                                                          (list := :context context)
                                                          (list :is-null :context)))))
                      do (when (and (integerp n) (plusp n)) (incf count))))))
            (setf last-id (param:row-value (car (last rows)) :id))))))))

(defun ingest (corpus sections embedder &key (batch-size 64) ledger)
  "SYNC-CORPUS, then INDEX-PENDING, CONTEXTUALIZE-PENDING and EMBED-PENDING. Returns the
SYNC-REPORT and the number embedded. INDEX-PENDING finds nothing to do unless chunks were synced
before #316 or the tokenizer changed, since a sync writes the terms of what it inserts.
CONTEXTUALIZE-PENDING does nothing unless the corpus has a contextualizer and its strategy is
:HYBRID; LEDGER is passed to it. The contexts are written before the embeddings, so no chunk is
embedded twice."
  (let ((report (sync-corpus corpus sections)))
    (index-pending corpus)
    (contextualize-pending corpus :ledger ledger)
    (values report (embed-pending corpus embedder :batch-size batch-size))))

(defvar *between-similar-reads* nil
  "Test seam: a function called between RETRIEVE-SIMILAR's two reads, or NIL. The suite uses it
to commit an embedding from another session at that moment and check that the result still
describes one snapshot.")

(defun %pending-count (corpus deriver &optional filters)
  "Chunks of CORPUS that pass FILTERS and have no embedding from DERIVER."
  (let ((row (first (rc::%fetch (corpus-store corpus)
                                (list :select (list (list :as (list :count :*) :n))
                                      :from (list (store-table (corpus-store corpus)))
                                      :where (apply #'corpus-where corpus (%stale-clause deriver)
                                                    (rc::filter-clauses filters)))))))
    (or (and row (param:row-value row :n)) 0)))

(defgeneric retrieve-similar (corpus embedder query &key limit)
  (:documentation "The LIMIT chunks of CORPUS nearest to QUERY by cosine distance, nearest
first, each with its DISTANCE. QUERY is text: EMBEDDER embeds it as a query, and only chunks
embedded by the same model and width are compared with it, because a vector from one model
compared with vectors from another gives well-formed, meaningless neighbours.

Returns a RETRIEVAL-RESULT. COMPLETE means every chunk of the corpus was a candidate.
TRUNCATED with reason :NOT-EMBEDDED gives the number of chunks that were not, because they have
no embedding from this model yet: the normal state while EMBED-PENDING catches up after a sync
or a model change."))

(defun %sqlite-similar-rows (corpus deriver query-octets limit filters)
  "%SIMILAR-ROWS on SQLite (#425). The chunks DERIVER embedded are read one at a time, with only
their id and embedding, each embedding decoded into one reused array, and the LIMIT nearest kept
as the scan goes, ties by id. Then the passage columns of those LIMIT chunks are read, in the
caller's transaction, so in the same snapshot as the scan.

Before #425's step 1 this read every candidate's passage columns and embedding at once, as text,
and parsed each embedding: a second over 2,400 chunks at width 1024, and out of heap at 10,000. A
chunk written before the re-encode, still in the text form, is read too
(PRAXEON/LLM:STORED-VECTOR)."
  (let* ((query (llm:stored-vector query-octets))
         (buffer (make-array (length query) :element-type 'double-float))
         (nearest (llm:make-nearest limit))
         (skipped 0)
         (store (corpus-store corpus)))
    (rc::with-db (store)
      (q:map-fetch (store-connection store)
                   (lambda (row)
                     ;; A row that cannot be compared -- another width, malformed, or a distance
                     ;; that is not finite -- is skipped and counted, not allowed to fail the
                     ;; search or to take a place among the nearest (#425's review).
                     (let ((d (llm:stored-distance query (param:row-value row :embedding) buffer)))
                       (if d
                           (llm:nearest-offer nearest d (param:row-value row :id) (param:row-value row :id))
                           (incf skipped))))
                   (list :select '(:id :embedding)
                         :from (list (store-table store))
                         :where (apply #'corpus-where corpus
                                       (list := :embedding_deriver deriver)
                                       (list :is-not-null :embedding)
                                       (rc::filter-clauses filters)))
                   :dialect :sqlite))
    (when (plusp skipped)
      (log:warn "praxeon/retrieval: chunks whose stored embedding could not be compared were left out"
                :table (store-table store) :skipped skipped))
    (let* ((kept (llm:nearest-items nearest))   ; (distance . id), nearest first
           (ids (mapcar #'cdr kept))
           (rows (and ids
                      (rc::%fetch store
                                  (list :select rc::+passage-columns+
                                        :from (list (store-table store))
                                        :where (corpus-where corpus (list :in :id ids)))))))
      (mapcar (lambda (entry)
                (list* :distance (car entry)
                       (find (cdr entry) rows :key (lambda (row) (param:row-value row :id))
                                              :test #'string=)))
              kept))))

(defun %similar-rows (corpus deriver vector-text limit &optional filters)
  "The rows of CORPUS's LIMIT chunks nearest VECTOR-TEXT among those DERIVER embedded and FILTERS
(FILTER-CLAUSES) let through, nearest first, with their ID and DISTANCE."
  (when (rc::%sqlite-p (corpus-store corpus))
    (return-from %similar-rows (%sqlite-similar-rows corpus deriver vector-text limit filters)))
  (let ((q:*warn-unindexed-vector-distance* nil)) ; the exact scan is the design
    (rc::%fetch (corpus-store corpus)
                (list :select (append rc::+passage-columns+
                                      (list (list :as (list :<=> :embedding vector-text)
                                                  :distance)))
                      :from (list (store-table (corpus-store corpus)))
                      :where (apply #'corpus-where corpus
                                    (list := :embedding_deriver deriver)
                                    (list :is-not-null :embedding)
                                    (rc::filter-clauses filters))
                      :order-by '(:distance)
                      :limit limit))))

(defmethod retrieve-similar ((corpus corpus) embedder query &key (limit 10))
  (%check-width corpus embedder)
  (let* ((store (corpus-store corpus))
         (deriver (deriver-of embedder))
         (vector-text (%vector-text store (llm:embed-query embedder query)))
         rows pending)
    ;; ONE SNAPSHOT FOR BOTH READS. The candidates and the count of chunks that could not be
    ;; candidates are read in one snapshot (REPEATABLE READ on Postgres). Read separately, an
    ;; EMBED-PENDING committing in between would fill a chunk after the candidate query missed
    ;; it and before the count, and the result would say COMPLETE while leaving that chunk out.
    (rc::with-db (store)
      (conn:with-transaction ((store-connection store))
        (rc::%begin-snapshot store)
        (setf rows (%similar-rows corpus deriver vector-text limit))
        (when *between-similar-reads* (funcall *between-similar-reads*))
        (setf pending (%pending-count corpus deriver))))
    (rc::%make-retrieval-result
     (rc::%rows->passages corpus rows :with-distance t :stage :vector)
     (if (plusp pending)
         (make-truncated :reason :not-embedded :pending pending)
         (make-complete)))))

;;; --- hybrid retrieval (#316) -----------------------------------------------------------

(defparameter *hybrid-candidates* 150
  "How many candidates RETRIEVE-HYBRID takes from each search before merging them, #316's
figure.")

(defparameter *rrf-k* 60
  "The constant K in reciprocal rank fusion: each list contributes 1 / (K + rank).")

(defun %not-ready-count (corpus deriver &optional filters)
  "Chunks of CORPUS that pass FILTERS and that one of the two searches could not consider: no
embedding from DERIVER, or no terms from the current tokenizer."
  (let ((row (first (rc::%fetch (corpus-store corpus)
                                (list :select (list (list :as (list :count :*) :n))
                                      :from (list (store-table (corpus-store corpus)))
                                      :where (apply #'corpus-where corpus
                                                    (list :or (%stale-clause deriver)
                                                          (rc::%unindexed-clause))
                                                    (rc::filter-clauses filters)))))))
    (or (and row (param:row-value row :n)) 0)))

(defparameter *rerank-candidates* 150
  "How many of the merged candidates RETRIEVE-HYBRID gives a reranker, best first, #316's
figure: the article reranked the top 150 and kept 20.")

(defun %rerank-passages (reranker query passages limit)
  "PASSAGES ordered by RERANKER against QUERY, the first LIMIT of them, each with the
reranker's score as its SCORE. What the reranker reads for a passage is what was embedded for
it: its context, a blank line and its text, or its text alone. The reranker is called outside
the database lock."
  (let* ((documents (mapcar (lambda (p) (rc::%embed-input (passage-context p) (passage-text p)))
                            passages))
         (ranking (llm:rerank reranker query documents))
         (by-index (coerce passages 'vector)))
    (loop for (index . score) in ranking
          for i below limit
          collect (let ((p (aref by-index index)))
                    (setf (passage-score p) (coerce score 'double-float)
                          (passage-stage p) :reranked
                          (passage-scores p) (append (passage-scores p)
                                                     (list :reranked (passage-score p))))
                    p))))

(defgeneric retrieve-hybrid (corpus embedder query &key limit locale candidates reranker
                                                        rerank-candidates filters)
  (:documentation "The LIMIT chunks of CORPUS that best match QUERY by embedding similarity and
BM25 together (#316). Each search contributes up to CANDIDATES chunks, and the two rankings are
merged by reciprocal rank fusion (PRAXEON/RETRIEVAL/FUSION), which uses ranks only, so the
distance and the BM25 score never have to be compared. A chunk found by both searches appears
once. Each passage's SCORE is its fused score; its DISTANCE is NIL. LOCALE chooses the stop
words dropped from QUERY for the keyword search, as in RETRIEVE-KEYWORD.

With a RERANKER (a PRAXEON/LLM:RERANKER), the first RERANK-CANDIDATES of the merged chunks
(*RERANK-CANDIDATES*, 150) are reordered by it against QUERY before the first LIMIT are taken,
and each passage's SCORE is the reranker's. Chunks beyond RERANK-CANDIDATES are not returned.

Each passage's PASSAGE-SCORES has the distance, the BM25 score, the fused score and the reranker's
score, each when that step gave the chunk one (#1506).

FILTERS is a plist with any of :DOCUMENT, :SECTION and :LOCALE, each a string or a list of strings,
that restricts the result to the chunks of those documents, sections and locales (#1506). Both
searches apply it before they take their CANDIDATES, so LIMIT chunks are returned when that many
pass, and the completeness below is then about the chunks that pass.

Returns a RETRIEVAL-RESULT. COMPLETE means every chunk was a candidate in both searches.
TRUNCATED counts, as PENDING, the chunks that have no embedding from this model or no terms from
the current tokenizer; its reason is :NOT-EMBEDDED if any chunk lacks an embedding, and
:NOT-INDEXED otherwise."))

(defmethod retrieve-hybrid ((corpus corpus) embedder query
                            &key (limit 20) locale (candidates *hybrid-candidates*) reranker
                                 (rerank-candidates *rerank-candidates*) filters)
  (rc::filter-clauses filters)          ; a filter it cannot use is refused before the provider is called
  (%check-width corpus embedder)
  (let* ((store (corpus-store corpus))
         (deriver (deriver-of embedder))
         ;; The provider is called before the database lock is taken, as in RETRIEVE-SIMILAR.
         (vector-text (%vector-text store (llm:embed-query embedder query)))
         similar keyword not-ready not-embedded)
    (rc::with-db (store)
      (conn:with-transaction ((store-connection store))
        (rc::%begin-snapshot store)
        (setf similar (%similar-rows corpus deriver vector-text candidates filters)
              keyword (rc::%keyword-rows corpus query candidates locale filters)
              not-ready (%not-ready-count corpus deriver filters)
              not-embedded (%pending-count corpus deriver filters))))
    (let* ((by-id (make-hash-table :test #'equal))
           (found (make-hash-table :test #'equal)) ; id -> what the two searches gave it
           (rankings (list (mapcar (lambda (r) (param:row-value r :id)) similar)
                           (mapcar (lambda (r) (param:row-value r :id)) keyword))))
      (dolist (row (append keyword similar))
        (setf (gethash (param:row-value row :id) by-id) row))
      (flet ((note (rows stage column)
               (dolist (row rows)
                 (let ((id (param:row-value row :id)) (n (rc::%row-number row column)))
                   (when n
                     (setf (gethash id found) (append (gethash id found) (list stage n))))))))
        (note similar :vector :distance)
        (note keyword :keyword :score))
      (let* ((rankings (boundary:check-elements rankings 'list
                                                :function 'fusion:fused-ids :argument 'rankings))
             (ids (fusion:fused-ids *rrf-k* rankings))
             (scores (fusion:fused-scores *rrf-k* rankings))
             (n (min (if reranker rerank-candidates limit) (length ids)))
             (passages (rc::%rows->passages corpus
                                            (mapcar (lambda (id) (gethash id by-id))
                                                    (subseq ids 0 n))
                                            :scores (subseq scores 0 n)
                                            :stage :fused
                                            :stage-scores (lambda (row)
                                                            (gethash (param:row-value row :id)
                                                                     found)))))
        (rc::%make-retrieval-result
         (if reranker
             (%rerank-passages reranker query passages limit)
             passages)
         (cond ((zerop not-ready) (make-complete))
               ((plusp not-embedded) (make-truncated :reason :not-embedded :pending not-ready))
               (t (make-truncated :reason :not-indexed :pending not-ready))))))))

;;; --- measuring retrieval on an app's own questions (#316, #1460) --------------------------

(defstruct (eval-question (:constructor make-eval-question
                              (&key query document-id section-id relevant)))
  "A question for EVALUATE-RETRIEVAL: QUERY, and the sections that answer it. RELEVANT is a list
of (document-id . section-id), one for each section that answers it. A question with one
answering section can name it with DOCUMENT-ID and SECTION-ID instead. A section is named in
any locale. Relevance is by section, not by chunk, so a labelled set stays valid when the
corpus is re-chunked."
  query document-id section-id relevant)

(defun eval-question-answers (question)
  "QUESTION's answering sections as a list of (document-id . section-id)."
  (or (eval-question-relevant question)
      (list (cons (eval-question-document-id question) (eval-question-section-id question)))))

(defun %section-key (document-id section-id)
  ;; One string per section, for the metrics, which compare strings. PRIN1 of the pair, so no
  ;; character in either id can make two sections' keys the same.
  (prin1-to-string (list document-id section-id)))

(defun %passage-key (passage)
  (let ((p (passage-provenance passage)))
    (%section-key (provenance-document-id p) (provenance-section-id p))))

(define-condition invalid-eval-question (retrieval-error)
  ((line :initarg :line :reader invalid-eval-question-line)
   (problem :initarg :problem :reader invalid-eval-question-problem))
  (:report (lambda (c s)
             (format s "Line ~D of the labelled questions cannot be used: ~A"
                     (invalid-eval-question-line c) (invalid-eval-question-problem c))))
  (:documentation "A line of the file LOAD-EVAL-QUESTIONS read is not a labelled question. The
report gives the line number and what is wrong, never the line's text."))

(defun %nonempty-string-p (x) (and (stringp x) (plusp (length x))))

(defun %eval-question-from-json (object line)
  (flet ((bad (problem) (error 'invalid-eval-question :line line :problem problem)))
    (unless (hash-table-p object) (bad "it is not a JSON object"))
    (let ((question (gethash "question" object))
          (relevant (gethash "relevant" object)))
      (unless (%nonempty-string-p question) (bad "\"question\" must be a non-empty string"))
      (unless (and (vectorp relevant) (not (stringp relevant)) (plusp (length relevant)))
        (bad "\"relevant\" must be a non-empty array"))
      (make-eval-question
       :query question
       :relevant (loop for item across relevant
                       for i from 0
                       collect (let ((document (and (hash-table-p item) (gethash "document" item)))
                                     (section (and (hash-table-p item) (gethash "section" item))))
                                 (unless (and (%nonempty-string-p document)
                                              (%nonempty-string-p section))
                                   (bad (format nil "\"relevant\" item ~D must be an object with non-empty \"document\" and \"section\" strings" i)))
                                 (cons document section)))))))

(defun load-eval-questions (pathname)
  "The labelled questions in the JSON Lines file at PATHNAME, as a list of EVAL-QUESTIONs in
the file's order. Each line that is not blank is one object:
  {\"question\": \"...\", \"relevant\": [{\"document\": \"...\", \"section\": \"...\"}, ...]}
naming the question and every section that answers it. A line that is not such an object
signals INVALID-EVAL-QUESTION with its line number."
  (with-open-file (in pathname :external-format :utf-8)
    (loop for text = (read-line in nil)
          for line from 1
          while text
          unless (every (lambda (c) (member c '(#\Space #\Tab #\Return))) text)
            collect (%eval-question-from-json
                     (handler-case (jzon:parse text)
                       (error () (error 'invalid-eval-question :line line
                                                               :problem "it is not valid JSON")))
                     line))))

(defun %question-figures (question passages k)
  "Recall@K, reciprocal rank and nDCG@K of PASSAGES for QUESTION, as three values."
  (let ((retrieved (boundary:check-elements (mapcar #'%passage-key passages) 'string
                                            :function 'metrics:recall-at :argument 'retrieved))
        (relevant (boundary:check-elements
                   (mapcar (lambda (answer) (%section-key (car answer) (cdr answer)))
                           (eval-question-answers question))
                   'string :function 'metrics:recall-at :argument 'relevant)))
    (values (metrics:recall-at k retrieved relevant)
            (metrics:reciprocal-rank retrieved relevant)
            (metrics:ndcg-at k retrieved relevant))))

(defun %retrieve-by (strategy corpus embedder query k locale reranker)
  (ecase strategy
    (:similar (retrieve-similar corpus embedder query :limit k))
    (:keyword (retrieve-keyword corpus query :limit k :locale locale))
    (:hybrid (retrieve-hybrid corpus embedder query :limit k :locale locale))
    (:reranked (retrieve-hybrid corpus embedder query :limit k :locale locale
                                                     :reranker reranker))))

(defun evaluate-retrieval (corpus embedder questions
                           &key (k 20) locale reranker
                                (strategies (if reranker
                                                '(:similar :keyword :hybrid :reranked)
                                                '(:similar :keyword :hybrid))))
  "For each of STRATEGIES, how well the top K passages answer QUESTIONS, a list of
EVAL-QUESTIONs (#316, #1460). Returns one plist per strategy:
  (:strategy S :k K :questions N :hits H :recall H/N :section-recall R :mrr M :ndcg D
   :incomplete I)
HITS counts the questions with at least one answering section among the top K, and RECALL is
HITS / N. SECTION-RECALL, MRR and NDCG are the means over the questions of recall@K, reciprocal
rank and nDCG@K (PRAXEON/RETRIEVAL/METRICS), each from 0 to 1, with a section counted once
however many of its chunks were returned. For a question with one answering section,
SECTION-RECALL and RECALL agree. INCOMPLETE counts the questions whose result was TRUNCATED,
which means the corpus was not fully embedded or indexed when the figure was taken. With no
questions, every figure is 0.

The strategies are :SIMILAR (embeddings only), :KEYWORD (BM25 only), :HYBRID (both, merged)
and :RERANKED (:HYBRID, then RERANKER), which is included by default when RERANKER is given.
EMBEDDER is needed for every strategy but :KEYWORD. An app runs this on its own documents and questions
before choosing a default, as the maintainer's rule on #316 requires: a cheaper configuration
becomes the default only if its recall is at least as high. LOAD-EVAL-QUESTIONS reads a
labelled set from a file.

To measure what contexts add, sync the same sections into two corpora, one made with a
:CONTEXTUALIZER and one without, run CONTEXTUALIZE-PENDING and EMBED-PENDING on both, and call
this on each. Every strategy then searches the chunks with their contexts in one and without in
the other."
  (loop for strategy in strategies
        collect (let ((hits 0) (incomplete 0) (recalls '()) (ranks '()) (ndcgs '()))
                  (dolist (question questions)
                    (let ((result (%retrieve-by strategy corpus embedder
                                                (eval-question-query question) k locale
                                                reranker)))
                      (when (truncated-p (retrieval-result-completeness result))
                        (incf incomplete))
                      (multiple-value-bind (recall rank ndcg)
                          (%question-figures question (retrieval-result-passages result) k)
                        (when (plusp recall) (incf hits))
                        (push recall recalls)
                        (push rank ranks)
                        (push ndcg ndcgs))))
                  (list :strategy strategy :k k :questions (length questions) :hits hits
                        :recall (if questions (/ hits (length questions)) 0)
                        :section-recall (metrics:mean (boundary:check-elements recalls 'double-float :function 'metrics:mean :argument 'recalls))
                        :mrr (metrics:mean (boundary:check-elements ranks 'double-float :function 'metrics:mean :argument 'ranks))
                        :ndcg (metrics:mean (boundary:check-elements ndcgs 'double-float :function 'metrics:mean :argument 'ndcgs))
                        :incomplete incomplete))))

;;; --- the entry point a caller searches through ----------------------------------------

(defgeneric retrieve (corpus embedder query &key limit locale reranker)
  (:documentation "The passages of CORPUS that answer QUERY, as a RETRIEVAL-RESULT: the same
type RETRIEVE-SIMILAR and RETRIEVE-EXACT return, with the same COMPLETE and TRUNCATED values.
This is the call an agent's search tool makes (REGISTER-CORPUS-SEARCH), so that how a corpus is
searched can change without changing the tool.

It follows the corpus's strategy (#316), as CORPUS-EFFECTIVE-STRATEGY reports it:
  :WHOLE   RETRIEVE-WHOLE: every chunk, in document order. QUERY and LIMIT are not used.
  :HYBRID  RETRIEVE-HYBRID with LIMIT (default 20), LOCALE and RERANKER, best first. With a
           NIL EMBEDDER, RETRIEVE-KEYWORD, its candidates reordered by RERANKER when there is
           one.
RERANKER is not called for a :WHOLE corpus.
So a small :AUTO corpus returns everything, and returns the best matches once it has grown past
its limit, without the caller changing."))

(defmethod retrieve ((corpus corpus) embedder query &key (limit 20) locale reranker)
  (ecase (corpus-effective-strategy corpus)
    (:whole (retrieve-whole corpus))
    (:hybrid
     (cond (embedder
            (retrieve-hybrid corpus embedder query :limit limit :locale locale
                                                   :reranker reranker))
           (reranker
            (let ((result (retrieve-keyword corpus query :limit *rerank-candidates*
                                                         :locale locale)))
              (rc::%make-retrieval-result
               (%rerank-passages reranker query (retrieval-result-passages result) limit)
               (retrieval-result-completeness result))))
           (t (retrieve-keyword corpus query :limit limit :locale locale))))))
