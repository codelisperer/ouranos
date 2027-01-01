;;;; retrieval-http.lisp --- a search of a corpus, asked for and answered in JSON (#1506)
;;;;
;;;; What an HTTP route that searches a corpus does between its request's body and its reply: it
;;;; reads and checks the JSON, finds the corpus the caller may search, runs RETRIEVE-HYBRID, and
;;;; writes the chunks with what each stage of the search gave them. It neither reads a socket nor
;;;; decides who the caller is. Two programs put a route in front of it: praxeon/web, at
;;;; POST /api/retrieve, and praxeon/service, at POST /retrieve.
;;;;
;;;; It depends on praxeon/retrieval and not on hyperion, because praxeon/service does not load
;;;; hyperion (src/service.lisp says why).
;;;;
;;;; WHICH CORPORA. The app names the ones it serves, and can decide for each caller. A corpus that
;;;; does not exist, one that is not served and one this caller may not search get the same 404 with
;;;; the same body, before anything is embedded or read from the database.
;;;;
;;;; WHAT IS REFUSED. A field it does not know is a 400, as is one of the wrong type or size. A
;;;; misspelt filter that was ignored would return chunks the caller meant to leave out.
;;;;
;;;; LOGGING. Counts, durations and a refusal's code: never the query, a filter's value or a chunk.

(cl:defpackage #:praxeon/retrieval-http
  (:use #:cl)
  (:local-nicknames (#:rt #:praxeon/retrieval)
                    (#:llm #:praxeon/llm)
                    (#:cnd #:praxeon/conditions)
                    (#:conn #:mnemosyne/conn)
                    (#:log #:aion/log)
                    (#:jzon #:com.inuoe.jzon))
  (:documentation "A search of a corpus as a JSON request and reply, with each chunk's score from
every stage (#1506). MAKE-RETRIEVAL-HANDLER makes the handler praxeon/web's :RETRIEVE takes.")
  (:export #:make-retrieval-handler #:answer-retrieval
           #:served-corpus #:make-served-corpus #:served-corpus-name
           #:*max-body-octets* #:*max-query-characters* #:*max-filter-values*
           #:*default-k* #:*max-k*))

(cl:in-package #:praxeon/retrieval-http)

(defparameter *max-body-octets* 65536 "The most octets a request's body may have.")
(defparameter *max-query-characters* 4096 "The most characters a request's query may have.")
(defparameter *max-filter-values* 32 "The most values one filter may list.")
(defparameter *default-k* 10 "How many chunks a request that names no k gets, at most.")
(defparameter *max-k* 50 "The most chunks a request may ask for.")

;;; --- the corpora an app serves ----------------------------------------------------------

(defstruct (served-corpus (:constructor %make-served-corpus (name source embedder reranker)))
  "A corpus that requests may search. MAKE-SERVED-CORPUS makes one."
  name source embedder reranker)

(defun make-served-corpus (name source embedder &key reranker)
  "The corpus SOURCE, served under NAME, the string a request gives as its `corpus'.

SOURCE is a PRAXEON/RETRIEVAL:CORPUS, or a function of one argument, a function, that calls it with
a corpus and returns what it returns. Use the second with a connection pool, so that each search
takes a connection of its own and gives it back. EMBEDDER is the embedding provider the corpus was
embedded with. RERANKER, a PRAXEON/LLM:RERANKER, orders the merged candidates when it is given."
  (unless (and (stringp name) (plusp (length name)))
    (error "praxeon/retrieval-http: a served corpus needs a name, a non-empty string, not ~S" name))
  (unless (typep source '(or rt:corpus function))
    (error "praxeon/retrieval-http: ~S needs a corpus, or a function that calls its argument with one, not ~S"
           name source))
  (unless (typep embedder 'llm:embedding-provider)
    (error "praxeon/retrieval-http: ~S needs an embedding provider, not ~S" name embedder))
  (unless (typep reranker '(or null llm:reranker))
    (error "praxeon/retrieval-http: :RERANKER for ~S must be a reranker or NIL, not ~S" name reranker))
  (%make-served-corpus name source embedder reranker))

(defun %call-with-corpus (served function)
  (let ((source (served-corpus-source served)))
    (if (functionp source) (funcall source function) (funcall function source))))

(defun %find-corpus (corpora name caller)
  "The SERVED-CORPUS that CORPORA gives CALLER for NAME, or NIL."
  (if (listp corpora)
      (find name corpora :key #'served-corpus-name :test #'string=)
      (let ((served (funcall corpora name caller)))
        (check-type served (or null served-corpus))
        served)))

;;; --- refusals ---------------------------------------------------------------------------

(define-condition refused (error)
  ((status :initarg :status :reader refused-status)
   (code :initarg :code :reader refused-code)
   (message :initarg :message :reader refused-message)
   (field :initarg :field :initform nil :reader refused-field))
  (:documentation "The request cannot be answered. MESSAGE is for the caller, and holds nothing the
caller did not send except names and limits. FIELD is the name of the request's field at fault."))

(defun %refuse (status code field control &rest arguments)
  (error 'refused :status status :code code :field field
                  :message (apply #'format nil control arguments)))

(defun %bad-field (field control &rest arguments)
  (error 'refused :status 400 :code "field_invalid" :field field
                  :message (apply #'format nil control arguments)))

(defun %object (&rest pairs)
  "A JSON object of the keys and values in PAIRS."
  (let ((object (make-hash-table :test #'equal)))
    (loop for (key value) on pairs by #'cddr do (setf (gethash key object) value))
    object))

(defun %reply (status object &rest headers)
  (list status
        (list* :content-type "application/json; charset=utf-8" :cache-control "no-store"
               :x-content-type-options "nosniff" headers)
        (list (jzon:stringify object))))

(defun %refusal-reply (c)
  (apply #'%reply (refused-status c)
         (apply #'%object "error" (refused-code c) "message" (refused-message c)
                (when (refused-field c) (list "field" (refused-field c))))
         (when (= 503 (refused-status c)) '(:retry-after "5"))))

;;; --- the request ------------------------------------------------------------------------

(defun %known-fields (object names prefix)
  "Refuse when OBJECT has a key that is not one of NAMES."
  (loop for key being the hash-keys of object
        unless (member key names :test #'equal)
          ;; The reply names a field the caller sent, cut short, since a key can be long.
          do (%bad-field (format nil "~A~A" prefix (subseq key 0 (min 64 (length key))))
                         "There is no such field. ~:[A request~;A filter~] takes ~{~A~^, ~}."
                         (plusp (length prefix)) names)))

(defun %control-character-p (text)
  (find-if (lambda (c) (or (< (char-code c) 32) (= 127 (char-code c)))) text))

(defun %blank-p (text)
  (every (lambda (c) (member c '(#\Space #\Tab #\Newline #\Return #\Page))) text))

(defun %text-field (field value)
  "VALUE, a non-empty string with no control character in it."
  (unless (and (stringp value) (plusp (length value)))
    (%bad-field field "~A must be a non-empty string." field))
  (when (%control-character-p value)
    (%bad-field field "~A holds a control character." field))
  value)

(defun %filter-values (field value)
  "The strings of a filter's VALUE, one string or an array of them."
  (if (stringp value)
      (list (%text-field field value))
      (progn
        (unless (and (vectorp value) (<= 1 (length value) *max-filter-values*))
          (%bad-field field "~A must be a string, or an array of 1 to ~D strings." field
                      *max-filter-values*))
        (map 'list (lambda (v) (%text-field field v)) value))))

(defun %filters (value)
  "The filters in VALUE, the request's `filters', as the plist RETRIEVE-HYBRID takes."
  (unless (hash-table-p value) (%bad-field "filters" "filters must be an object."))
  (%known-fields value '("document" "section" "locale") "filters.")
  (loop for (name key) in '(("document" :document) ("section" :section) ("locale" :locale))
        for (given present) = (multiple-value-list (gethash name value))
        when present
          append (list key (%filter-values (format nil "filters.~A" name) given))))

(defun %parsed (body)
  "The JSON object in BODY: octets, a string, or NIL when the request had none."
  (when (> (length (if (stringp body) (sb-ext:string-to-octets body :external-format :utf-8) body))
           *max-body-octets*)
    (%refuse 413 "request_too_large" nil "The request's body may have at most ~D octets."
             *max-body-octets*))
  (let ((object (and (plusp (length body)) (ignore-errors (jzon:parse body)))))
    (unless (hash-table-p object)
      (%refuse 400 "body_invalid" nil "Send a JSON object with query and corpus."))
    object))

(defun %request (body)
  "The request in BODY, checked: a plist of :QUERY, :CORPUS, :K, :LOCALE and :FILTERS."
  (let ((object (%parsed body)))
    (%known-fields object '("query" "corpus" "k" "locale" "filters") "")
    (flet ((field (name) (gethash name object)))
      (let ((query (field "query")))
        (unless (and (stringp query) (not (%blank-p query)))
          (%bad-field "query" "query must be a string that is not blank."))
        (when (> (length query) *max-query-characters*)
          (%bad-field "query" "query may have at most ~D characters." *max-query-characters*))
        (when (find (code-char 0) query)
          (%bad-field "query" "query holds a NUL.")))
      (multiple-value-bind (k k-p) (field "k")
        (when (and k-p (not (typep k `(integer 1 ,*max-k*))))
          (%bad-field "k" "k must be a whole number from 1 to ~D." *max-k*))
        (multiple-value-bind (locale locale-p) (field "locale")
          (multiple-value-bind (filters filters-p) (field "filters")
            (list :query (field "query")
                  :corpus (%text-field "corpus" (field "corpus"))
                  :k (if k-p k (min *default-k* *max-k*))
                  :locale (and locale-p (%text-field "locale" locale))
                  :filters (and filters-p (%filters filters)))))))))

;;; --- the reply --------------------------------------------------------------------------

(defparameter +score-names+
  '((:vector . "vector_distance") (:keyword . "bm25") (:fused . "fused") (:reranked . "reranker"))
  "The reply's name for each score in PASSAGE-SCORES. The first says distance because it is the one
figure where lower is better.")

(defun %finite-p (number)
  (not (or (sb-ext:float-nan-p number) (sb-ext:float-infinity-p number))))

(defun %scores-object (passage)
  (let ((scores (rt:passage-scores passage)))
    (apply #'%object
           (loop for (stage . name) in +score-names+
                 for score = (getf scores stage)
                 ;; JSON has no way to write a NaN, which the distance of a zero vector is.
                 when (and score (%finite-p score)) append (list name score)))))

(defun %chunk-object (passage)
  (let ((from (rt:passage-provenance passage)))
    (flet ((text (value) (or value 'null)))
      (%object "id" (rt:passage-id passage)
               "document" (rt:provenance-document-id from)
               "section" (rt:provenance-section-id from)
               "locator" (text (rt:provenance-locator from))
               "sub_locator" (text (rt:provenance-sub-locator from))
               "locale" (text (rt:provenance-locale from))
               "text" (rt:passage-text passage)
               ;; A client that puts the text in a model's prompt has to know (#907, #1663).
               "untrusted" (and (rt:passage-untrusted passage) t)
               "scores" (%scores-object passage)))))

(defun %milliseconds-since (start)
  (round (* 1000 (- (get-internal-real-time) start)) internal-time-units-per-second))

(defun %search (served request)
  (let ((k (getf request :k))
        (reranker (served-corpus-reranker served)))
    (%call-with-corpus
     served
     (lambda (corpus)
       (rt:retrieve-hybrid corpus (served-corpus-embedder served) (getf request :query)
                           :limit k :locale (getf request :locale) :filters (getf request :filters)
                           :reranker reranker
                           ;; Fewer candidates than K would leave the reply short of chunks.
                           :candidates (max k rt:*hybrid-candidates*)
                           :rerank-candidates (max k rt:*rerank-candidates*))))))

(defun answer-retrieval (body corpora &optional caller)
  "Answer the search that BODY asks for, as a Ring response. BODY is the request's body, as octets
or a string, or NIL. CORPORA and CALLER are as for MAKE-RETRIEVAL-HANDLER.

A request that is refused is answered. An error from the database or from a provider is signalled
to the caller, which knows how its other routes answer one."
  (handler-case
      (let* ((start (get-internal-real-time))
             (request (%request body))
             (served (or (%find-corpus corpora (getf request :corpus) caller)
                         (%refuse 404 "corpus_not_found" "corpus" "There is no such corpus.")))
             (result (%search served request))
             (passages (rt:retrieval-result-passages result))
             (completeness (rt:retrieval-result-completeness result)))
        (log:info "praxeon/retrieval-http: search answered"
                  :chunks (length passages) :k (getf request :k)
                  :ms (%milliseconds-since start))
        (%reply 200
                (%object "corpus" (getf request :corpus)
                         "stages" (map 'vector #'cdr (if (served-corpus-reranker served)
                                                         +score-names+
                                                         (butlast +score-names+)))
                         ;; False while some chunk has no embedding or no terms yet.
                         "searched_everything" (rt:complete-p completeness)
                         "chunks" (map 'vector #'%chunk-object passages))))
    (refused (c)
      (log:info "praxeon/retrieval-http: request refused" :reason (refused-code c))
      (%refusal-reply c))))

(defun make-retrieval-handler (corpora &key (concurrency 4))
  "The handler praxeon/web's MAKE-APP takes as :RETRIEVE: a function of a request's body and its
caller that returns the response.

CORPORA is a list of SERVED-CORPUS (MAKE-SERVED-CORPUS), which every caller may search, or a
function of a corpus's name and the caller that returns the SERVED-CORPUS, or NIL when there is none
or this caller may not search it. The caller is what the route found the request to come from: in
praxeon/web the session's grant, or the conversation key.

At most CONCURRENCY searches run at once, and one more is answered 503, so searches waiting for a
model server cannot hold every thread of the web server. A model server or the reranker failing is
answered 502, the database failing 503, and anything else 500. Each says only which it was; the log
has the condition's type."
  (unless (or (functionp corpora)
              (and (consp corpora) (every #'served-corpus-p corpora)))
    (error "praxeon/retrieval-http: the corpora must be a list of served corpora (MAKE-SERVED-CORPUS) or a function of a name and a caller, not ~S" corpora))
  (when (and (consp corpora)
             (/= (length corpora)
                 (length (remove-duplicates corpora :key #'served-corpus-name :test #'string=))))
    (error "praxeon/retrieval-http: two served corpora have the same name."))
  (unless (typep concurrency '(integer 1))
    (error "praxeon/retrieval-http: :CONCURRENCY must be a whole number, at least 1, not ~S" concurrency))
  (let ((slots (sb-thread:make-semaphore :name "praxeon-retrieval-http" :count concurrency)))
    (flet ((failed (c status code message)
             (log:warn "praxeon/retrieval-http: search failed" :condition (log:condition-type c))
             (%refusal-reply (make-condition 'refused :status status :code code :message message))))
      (lambda (body caller)
        (if (not (sb-thread:try-semaphore slots))
            (%refusal-reply
             (make-condition 'refused :status 503 :code "busy"
                                      :message "As many searches as are allowed at once are running. Try again shortly."))
            (unwind-protect
                 (handler-case (answer-retrieval body corpora caller)
                   (conn:db-error (c)
                     (failed c 503 "database_unavailable" "The database did not answer."))
                   ;; Of praxeon's conditions, the one a provider's failure signals. Another, such as
                   ;; a corpus whose width does not match its embedder's, is this server's fault.
                   (cnd:deliberation-failure (c)
                     (failed c 502 "model_server_failed" "A model server failed."))
                   ;; An exhausted control stack is not an ERROR.
                   ((or error storage-condition) (c)
                     (failed c 500 "internal_error" "The search failed.")))
              (sb-thread:signal-semaphore slots)))))))
