;;;; service-tests.lisp --- the offline question-answering service, end to end (#1517).
;;;;
;;;; One stand-in server on loopback plays every server the deployment runs: a llama-server for
;;;; chat, embeddings and /tokenize, a Text Embeddings Inference reranker, and Apache Tika. The
;;;; database is a real Postgres, named by MNEMOSYNE_TEST_PG_URL; RUN-TESTS prints the coverage
;;;; line scripts/verify-tree.lisp requires, so a run without a database does not read as a pass.
;;;; The service is driven over HTTP, through its own server.

(cl:defpackage #:praxeon/service/tests
  (:use #:cl #:fiveam)
  (:local-nicknames (#:service #:praxeon/service)
                    (#:uv #:hyperion/server-uv)
                    (#:http #:aion/http-client)
                    (#:th #:aion/test-http)
                    (#:conn #:mnemosyne/conn)
                    (#:url #:mnemosyne/url)
                    (#:mig #:mnemosyne/migrate)
                    (#:log #:aion/log)
                    (#:jzon #:com.inuoe.jzon))
  (:export #:run-tests))

(cl:in-package #:praxeon/service/tests)

(def-suite service :description "The offline question-answering service (#1517).")
(def-suite with-database :in service :description "The tests that need Postgres.")
(def-suite without-database :in service :description "The tests that need no database.")

(defun %pg-url () (uiop:getenvp "MNEMOSYNE_TEST_PG_URL"))

(defun run-tests ()
  (let ((offline (run 'without-database))
        (database (run 'with-database)))
    (explain! (append offline database))
    (if (%pg-url)
        (format t "~&BACKEND-CHECKS postgres ~D~%"
                (count-if-not (lambda (r) (typep r 'fiveam::test-skipped)) database))
        (format t "~&BACKEND-CHECKS postgres SKIPPED (MNEMOSYNE_TEST_PG_URL is not set)~%"))
    (finish-output)
    (and (results-status offline) (results-status database))))

;;; --- the environment --------------------------------------------------------------------

(defparameter +settings+
  '("PRAXEON_OFFLINE" "PRAXEON_OFFLINE_HOSTS" "PRAXEON_FIPS" "PRAXEON_MODEL_MANIFEST"
    "PRAXEON_MODEL_DIR" "PRAXEON_LLM_IMPL" "PRAXEON_LLAMA_CPP_MODEL" "PRAXEON_LLAMA_CPP_BASE_URL"
    "PRAXEON_LLAMA_CPP_API_KEY" "PRAXEON_LLM_BASE_URL" "PRAXEON_LLM_MODEL" "PRAXEON_LLM_API_KEY"
    "PRAXEON_EMBED_IMPL" "PRAXEON_EMBED_BASE_URL" "PRAXEON_EMBED_API_KEY" "PRAXEON_EMBED_MODEL"
    "PRAXEON_LLAMA_CPP_EMBED_MODEL" "PRAXEON_EMBED_DIMENSIONS" "PRAXEON_RERANK_IMPL"
    "PRAXEON_RERANK_BASE_URL" "PRAXEON_TEI_BASE_URL" "PRAXEON_TIKA_BASE_URL"
    "PRAXEON_TIKA_OCR_PRESET"
    "PRAXEON_TOKENIZER_BASE_URL" "PRAXEON_CHUNK_TOKENS" "PRAXEON_SERVICE_CONCURRENCY"
    "PRAXEON_SERVICE_INGEST_CONCURRENCY"
    "PRAXEON_SERVICE_HOST" "PRAXEON_SERVICE_PORT" "PRAXEON_SERVICE_PASSAGES" "PRAXEON_SERVICE_RERANK_CANDIDATES"
    "PRAXEON_SERVICE_ANSWER_TOKENS" "PRAXEON_SERVICE_TIMEOUT_SECONDS"
    "PRAXEON_SERVICE_MAX_DOCUMENT_BYTES" "PRAXEON_SERVICE_NAMES"
    "PRAXEON_SERVICE_DRAIN_TIMEOUT_SECONDS" "DATABASE_URL")
  "Every setting the service reads. WITH-SETTINGS unsets the ones a test does not give, so that a
developer's own environment cannot decide a test.")

(defun %call-with-settings (settings thunk)
  (let ((old (mapcar (lambda (name) (cons name (uiop:getenv name))) +settings+)))
    (flet ((put (name value)
             (if value (sb-posix:setenv name value 1) (sb-posix:unsetenv name))))
      (unwind-protect
           (progn
             (loop for name in +settings+
                   do (put name (cdr (assoc name settings :test #'string=))))
             (funcall thunk))
        (loop for (name . value) in old do (put name value))))))

(defmacro with-settings ((settings) &body body)
  "Run BODY with the settings in SETTINGS, an alist, and no others."
  `(%call-with-settings ,settings (lambda () ,@body)))

(defun %with (settings &rest changes)
  "SETTINGS with each name in CHANGES, a plist, given its value; NIL unsets it."
  (append (loop for (name value) on changes by #'cddr collect (cons name value)) settings))

;;; --- the stand-in servers ---------------------------------------------------------------

(defun %json (&rest pairs)
  (let ((object (make-hash-table :test #'equal)))
    (loop for (k v) on pairs by #'cddr do (setf (gethash k object) v))
    object))

(defun %count-of (word text)
  (loop with start = 0
        for at = (search word text :start2 start :test #'char-equal)
        while at count t do (setf start (1+ at))))

(defun %embedding (text)
  "Four numbers: how often TEXT mentions payouts, refunds and privacy, and a constant, so that no
vector is zero."
  (vector (float (%count-of "payout" text)) (float (%count-of "refund" text))
          (float (%count-of "privacy" text)) 0.1))

(defun %pieces (text)
  "TEXT as one token for each word, each with the white space before it, as a tokenizer does."
  (let ((pieces '()) (start 0))
    (loop for i from 1 below (length text)
          when (and (find (char text i) '(#\Space #\Newline))
                    (not (find (char text (1- i)) '(#\Space #\Newline))))
            do (push (subseq text start i) pieces) (setf start i))
    (push (subseq text start) pieces)
    (coerce (nreverse pieces) 'vector)))

(defun %chat-answer (prompt)
  "What the stand-in chat model says: it finds the passage about payouts in the prompt it was sent
and cites its number. It knows nothing of its own, so the answer is right only when the service
retrieved that passage and put it in the prompt."
  (let ((at (search "first business day" prompt)))
    (if (null at)
        "The passages do not say."
        (let ((open (position #\[ prompt :end at :from-end t)))
          (format nil "It is sent on the first business day ~A."
                  (subseq prompt open (1+ (position #\] prompt :start open))))))))

(defun %stand-in (requests &key chat-status before-chat embed-fails-on chat-says before-embed
                              before-tokenize)
  "The handler. It pushes each request onto REQUESTS's car. CHAT-STATUS, when given, is the status
every chat request gets, and BEFORE-CHAT is called before one is answered. CHAT-SAYS, when given, is
a list of the text and the finish reason every chat reply has. An embedding request with
EMBED-FAILS-ON in a text gets a 500. BEFORE-EMBED and BEFORE-TOKENIZE, when given, are called with the
texts, or the text, of an embedding or a tokenizer request before it is answered."
  (lambda (request stream)
    (sb-ext:atomic-push request (car requests))
    (let ((path (th:request-path request)))
      (block answer (labels ((reply (object &optional (status 200))
                 (th:write-response stream status '(("Content-Type" . "application/json"))
                                    (jzon:stringify object)))
               (body () (jzon:parse (th:request-body-string request))))
        (cond
          ((string= path "/v1/embeddings")
           (let ((input (gethash "input" (body))))
             (when before-embed
               (funcall before-embed (if (stringp input) (list input) (coerce input 'list))))
             (when (and embed-fails-on
                        (some (lambda (text) (search embed-fails-on text))
                              (if (stringp input) (vector input) input)))
               (reply (%json "error" "SECRET from the embedding server") 500)
               (return-from answer))
             (reply (%json "data" (coerce (loop for text across (if (stringp input) (vector input) input)
                                                for i from 0
                                                collect (%json "index" i "embedding" (%embedding text)))
                                          'vector)))))
          ((string= path "/tokenize")
           (let ((content (gethash "content" (body))))
             (when before-tokenize (funcall before-tokenize content))
             (reply (%json "tokens" (map 'vector (lambda (p) (%json "id" 1 "piece" p))
                                         (%pieces content))))))
          ((string= path "/v1/chat/completions")
           (when before-chat (funcall before-chat))
           (if chat-status
               (reply (%json "error" "SECRET from the model server") chat-status)
               (let ((prompt (gethash "content" (elt (gethash "messages" (body)) 1))))
                 (reply (%json "choices" (vector (%json "finish_reason" (if chat-says (second chat-says) "stop")
                                                        "message" (%json "role" "assistant"
                                                                         "content" (if chat-says
                                                                                       (first chat-says)
                                                                                       (%chat-answer prompt)))))
                               "usage" (%json "prompt_tokens" 100 "completion_tokens" 9))))))
          ((string= path "/rerank")
           ;; It scores a text by the payouts it mentions.
           (reply (coerce (loop for text across (gethash "texts" (body))
                                for i from 0
                                collect (%json "index" i "score" (float (%count-of "payout" text))))
                          'vector)))
          ((string= path "/rmeta/html")
           ;; The document's bytes are the XHTML Tika would have made of it.
           (let ((text (th:request-body-string request)))
             (if (search "encrypted" text)
                 (reply (%json "error" "SECRET") 422)
                 (reply (vector (if (search "scanned pages" text)
                                    (%json "X-TIKA:content" text "pdf:ocr-page-count" "2")
                                    (%json "X-TIKA:content" text)))))))
          ((string= path "/rmeta/preset/praxeon-ocr/html")
           ;; A scan, as Tika 4.3.0 describes it. The document's bytes say what became of it.
           (let ((text (th:request-body-string request)))
             (reply (vector (%json "tk:content" (format nil "<html><body>~A</body></html>" text)
                                   "Content-Type" "application/pdf" "pdf:ocr-page-count" "1"
                                   "tk:parsed-by-full-set"
                                   (if (search "no tesseract" text)
                                       (vector "org.apache.tika.parser.pdf.PDFParser")
                                       (vector "org.apache.tika.parser.pdf.PDFParser"
                                               "org.apache.tika.parser.ocr.TesseractOCRParser"))
                                   "tk:ocr-warnings" (if (search "too many" text) "skipped:max-pages" ""))))))
          (t (reply (%json "error" "no such path") 404))))))))

(defparameter +handbook+
  "<html><body><h1>Payouts</h1><p>A payout is sent on the first business day of the month.</p><h1>Refunds</h1><p>A refund is issued within thirty days of the request that asked for it.</p><h1>Privacy</h1><p>Privacy matters to us, so we never sell the data you give us.</p></body></html>")

;;; --- the service under test -------------------------------------------------------------

(defun %table-name ()
  (string-downcase (format nil "praxeon_service_~36R_~36R" (sb-posix:getpid)
                           (random (expt 2 32) (make-random-state t)))))

(defun %settings-for (server)
  "The settings of a service whose every server is SERVER."
  (let ((base (string-right-trim "/" (th:server-url server ""))))
    (list (cons "PRAXEON_OFFLINE" "1")
          (cons "PRAXEON_LLM_IMPL" "llama-cpp")
          (cons "PRAXEON_LLAMA_CPP_MODEL" "local-chat")
          (cons "PRAXEON_LLAMA_CPP_BASE_URL" (concatenate 'string base "/v1"))
          (cons "PRAXEON_LLAMA_CPP_API_KEY" "local-key")
          (cons "PRAXEON_EMBED_IMPL" "llama-cpp")
          (cons "PRAXEON_LLAMA_CPP_EMBED_MODEL" "local-embed")
          (cons "PRAXEON_EMBED_DIMENSIONS" "4")
          (cons "PRAXEON_RERANK_IMPL" "tei")
          (cons "PRAXEON_TEI_BASE_URL" base)
          (cons "PRAXEON_TIKA_BASE_URL" base)
          (cons "PRAXEON_CHUNK_TOKENS" "20")
          (cons "DATABASE_URL" (%pg-url)))))

(defun %drop-tables (table)
  (conn:with-connection (c (url:backend-from-url (%pg-url)))
    (dolist (suffix '("" "_terms" "_corpora"))
      (ignore-errors (conn:exec c (format nil "DROP TABLE IF EXISTS ~A~A" table suffix))))))

(defun %ensure-extension ()
  "The service never creates the extension. The test's role is privileged, so it plays the
cluster's administrator here."
  (conn:with-connection (c (url:backend-from-url (%pg-url))) (mig:require-extension c "vector")))

(defun %refusal (settings &key (function 'service:start-service) (table (%table-name)))
  "The code and the reason FUNCTION refuses to start with under SETTINGS, or :STARTED."
  (with-settings (settings)
    (handler-case
        (let ((service (let ((*standard-output* (make-broadcast-stream)))
                         (if (eq function 'service:start-service)
                             (service:start-service :table table)
                             (funcall function table)))))
          (service:stop-service service)
          :started)
      (service:startup-refused (c)
        (values (service:startup-refused-code c) (service:startup-refused-reason c))))))

(defun %call-with-service (function &key changes stand-in)
  "Call FUNCTION with the base URL of a running service and the cons its stand-in server records
requests in. The service is made by the checks after the model manifest's, which need libcrypto
and have tests of their own."
  (%ensure-extension)
  (let ((requests (list nil)) (table (%table-name)))
    (th:with-server (server (apply #'%stand-in requests stand-in) :concurrent t)
      (unwind-protect
           (with-settings ((apply #'%with (%settings-for server) changes))
             (let ((service (praxeon/service::%assemble table)) (handler nil))
               (unwind-protect
                    (progn
                      (setf handler (service:listen-on service :port 0))
                      (funcall function (format nil "http://127.0.0.1:~D" (uv:server-port handler))
                               requests))
                 (when handler (uv:stop handler))
                 (service:stop-service service))))
        (%drop-tables table)))))

(defmacro with-service ((base requests &rest options) &body body)
  `(if (%pg-url)
       (%call-with-service (lambda (,base ,requests) (declare (ignorable ,requests)) ,@body) ,@options)
       (skip "MNEMOSYNE_TEST_PG_URL is not set -- this says nothing about the service")))

(defun %call (method url &key content (type "application/json") headers)
  "The status and the parsed JSON body of the reply."
  (let ((response (http:send-request
                   (http:make-request :method method :url url
                                      :headers (append headers (list (cons "content-type" type)))
                                      :content content :read-timeout 60)
                   '())))
    (values (http:response-status response)
            (let ((body (http:response-body response)))
              (ignore-errors (jzon:parse (if (stringp body) body
                                             (sb-ext:octets-to-string body :external-format :utf-8))))))))

(defun %ingest (base document text &key (query ""))
  (%call :post (format nil "~A/ingest?document=~A~A" base document query)
         :type "application/pdf"
         :content (sb-ext:string-to-octets text :external-format :utf-8)))

(defun %ask (base question)
  (%call :post (concatenate 'string base "/ask") :content (jzon:stringify (%json "question" question))))

(defun %get (object &rest keys)
  (reduce (lambda (o k) (gethash k o)) keys :initial-value object))

(defun %to (path requests)
  (remove path (car requests) :key #'th:request-path :test-not #'string=))

;;; --- a document in, an answer out -------------------------------------------------------

(def-test a-question-is-answered-from-an-ingested-document (:suite with-database)
  (with-service (base requests)
    (multiple-value-bind (status reply) (%ingest base "handbook" +handbook+ :query "&name=handbook.pdf")
      (is (= 200 status))
      (is (string= "handbook" (%get reply "document")))
      (is (string= "added" (%get reply "result")))
      (is (= 3 (%get reply "embedded")) "one chunk under each heading")
      (is (eql 0 (%get reply "pages_not_read"))))
    (is (string= "application/pdf" (th:request-header (first (%to "/rmeta/html" requests)) "Content-Type"))
        "Tika is told the type the caller gave")
    (multiple-value-bind (status reply) (%ask base "When is my payout sent?")
      (is (= 200 status))
      (is (string= "It is sent on the first business day [1]." (%get reply "answer")))
      (is (eq nil (%get reply "truncated")))
      (is (eq t (%get reply "searched_everything")))
      (let* ((chunks (%get reply "chunks"))
             (first (elt chunks 0))
             (ids (map 'list (lambda (c) (%get c "id")) chunks)))
        (is (= 3 (length chunks)) "every passage the model was given is listed")
        (is (= 3 (length (remove-duplicates ids :test #'equal))))
        (is (every #'stringp ids))
        (is (string= "handbook" (%get first "document")))
        (is (string= "Payouts" (%get first "locator")))
        (is (search "first business day" (%get first "text")))
        (is (equal '(t nil nil) (map 'list (lambda (c) (%get c "cited")) chunks))
            "only the passage the answer cites is marked")
        (is (every (lambda (c) (eq t (%get c "untrusted"))) chunks)
            "a document anyone can send is untrusted (#1663)")
        ;; The id is the chunk's own in the store, not a number made for this reply.
        (multiple-value-bind (status again) (%ask base "Tell me about a refund and a payout")
          (is (= 200 status))
          (is (null (set-exclusive-or ids (map 'list (lambda (c) (%get c "id")) (%get again "chunks"))
                                      :test #'equal))))))
    (is (= 2 (length (%to "/rerank" requests))) "each question's passages were reranked")
    (is (every (lambda (r) (equal "Bearer local-key" (th:request-header r "Authorization")))
               (append (%to "/tokenize" requests) (%to "/v1/embeddings" requests)
                       (%to "/v1/chat/completions" requests)))
        "every llama-server request carries the key, /tokenize's too")))

(def-test ingesting-a-document-again-replaces-it (:suite with-database)
  (with-service (base requests)
    (%ingest base "handbook" +handbook+)
    (multiple-value-bind (status reply) (%ingest base "handbook" +handbook+)
      (is (= 200 status))
      (is (string= "unchanged" (%get reply "result")))
      (is (= 0 (%get reply "embedded")) "an unchanged document is not embedded again"))
    (is (string= "replaced"
                 (%get (nth-value 1 (%ingest base "handbook"
                                             "<html><body><p>Only a refund policy now.</p></body></html>"))
                       "result")))
    (let ((chunks (%get (nth-value 1 (%ask base "When is my payout sent?")) "chunks")))
      (is (= 1 (length chunks)) "the old chunks are gone")
      (is (string= "Only a refund policy now." (%get (elt chunks 0) "text"))))))

(def-test with-nothing-ingested-the-model-is-not-asked (:suite with-database)
  (with-service (base requests)
    (multiple-value-bind (status reply) (%ask base "When is my payout sent?")
      (is (= 200 status))
      (is (eq 'null (%get reply "answer")))
      (is (= 0 (length (%get reply "chunks")))))
    (is (null (%to "/v1/chat/completions" requests)))))

;;; --- a search, with each stage's score (#1506) ------------------------------------------

(defun %retrieve (base &rest pairs)
  (%call :post (concatenate 'string base "/retrieve") :content (jzon:stringify (apply #'%json pairs))))

(def-test a-search-returns-each-chunk-with-its-scores (:suite with-database)
  (with-service (base requests)
    (%ingest base "handbook" +handbook+)
    (multiple-value-bind (status reply)
        (%retrieve base "query" "When is my payout sent?" "corpus" "documents" "k" 2)
      (is (= 200 status))
      (is (equal '("vector_distance" "bm25" "fused" "reranker") (coerce (%get reply "stages") 'list)))
      (is (eq t (%get reply "searched_everything")))
      (is (= 2 (length (%get reply "chunks"))))
      (let ((first (elt (%get reply "chunks") 0)))
        (is (string= "handbook" (%get first "document")))
        (is (string= "Payouts" (%get first "sub_locator")))
        (is (eq t (%get first "untrusted")))
        (is (search "first business day" (%get first "text")))
        (is (every (lambda (name) (realp (%get first "scores" name)))
                   '("vector_distance" "bm25" "fused" "reranker")))
        (is (string= (%get first "id")
                     (%get (elt (%get (nth-value 1 (%ask base "When is my payout sent?")) "chunks") 0) "id"))
            "the id is the one an answer's chunks have")))
    (is (= 0 (length (%get (nth-value 1 (%retrieve base "query" "payout" "corpus" "documents"
                                                   "filters" (%json "document" "another")))
                           "chunks"))))
    (is-error (404 "corpus_not_found") (%retrieve base "query" "payout" "corpus" "others"))
    (is-error (400 "field_invalid") (%retrieve base "query" "payout" "corpus" "documents" "k" 0))
    (is-error (413 "request_too_large")
              (%retrieve base "query" (make-string 70000 :initial-element #\a) "corpus" "documents"))
    (is (= 403 (%call :post (concatenate 'string base "/retrieve")
                      :content (jzon:stringify (%json "query" "payout" "corpus" "documents"))
                      :headers '(("origin" . "https://page.example.invalid"))))
        "a web page may not search, as it may not ask")
    (is (= 1 (length (%to "/v1/chat/completions" requests))) "a search asks the chat model nothing")))

(def-test a-search-says-which-server-failed (:suite with-database)
  (with-service (base requests :stand-in '(:embed-fails-on "payout"))
    (is-error (502 "model_server_failed") (%retrieve base "query" "payout" "corpus" "documents"))))

;;; --- scanned documents (#1668) ----------------------------------------------------------

(def-test the-reply-says-how-many-pages-were-not-read (:suite with-database)
  "Without an OCR preset. The document is stored, because the number counts blank pages too."
  (with-service (base requests)
    (flet ((check (pages result text)
             (multiple-value-bind (status reply) (%ingest base "mixed" text)
               (is (= 200 status))
               (is (string= result (%get reply "result")))
               (is (eql pages (%get reply "pages_not_read"))))))
      (check 2 "added" "<p>Payouts are monthly. Two scanned pages follow.</p>")
      (check 2 "unchanged" "<p>Payouts are monthly. Two scanned pages follow.</p>")
      (check 0 "replaced" "<p>Payouts are monthly.</p>"))))

(def-test a-scanned-document-is-read-or-refused (:suite with-database)
  (with-service (base requests :changes '("PRAXEON_TIKA_OCR_PRESET" "praxeon-ocr"))
    (multiple-value-bind (status reply) (%ingest base "scan" "Payouts are sent monthly.")
      (is (= 200 status))
      (is (eql 0 (%get reply "pages_not_read")) "Tesseract read the page that needed it"))
    (is-error (502 "text_recognition_unavailable") (%ingest base "d" "no tesseract"))
    (is-error (422 "document_partly_read") (%ingest base "d" "too many pages"))
    (is-error (422 "document_has_no_text") (%ingest base "d" " "))
    (is (some (lambda (request) (string= "/rmeta/preset/praxeon-ocr/html" (th:request-path request)))
              (car requests))))
  (with-service (base requests :changes '("PRAXEON_TIKA_OCR_PRESET" "another"))
    (is-error (502 "text_recognition_unavailable") (%ingest base "d" "x"))))

;;; --- requests it refuses ----------------------------------------------------------------

(defun %is-error (status code expression-status reply)
  (is (= status expression-status))
  (is (equal code (and (hash-table-p reply) (gethash "error" reply)))))

(defmacro is-error ((status code) form)
  `(multiple-value-bind (s r) ,form (%is-error ,status ,code s r)))

(def-test a-bad-request-is-refused-with-the-reason (:suite with-database)
  (with-service (base requests :changes '("PRAXEON_SERVICE_MAX_DOCUMENT_BYTES" "2000"))
    (let ((ask (concatenate 'string base "/ask")))
      (is-error (400 "document_missing")
                (%call :post (concatenate 'string base "/ingest") :content "x" :type "text/plain"))
      (is-error (400 "body_missing") (%ingest base "d" ""))
      (is-error (413 "document_too_large") (%ingest base "d" (make-string 2001 :initial-element #\a)))
      (is-error (422 "document_unreadable") (%ingest base "d" "encrypted"))
      (is-error (422 "document_has_no_text") (%ingest base "d" "<html><body><p> </p></body></html>"))
      (is-error (400 "question_missing") (%call :post ask :content "not json"))
      (is-error (400 "question_missing") (%call :post ask :content "[1]"))
      (is-error (400 "question_missing") (%call :post ask :content "{\"question\": \"  \"}"))
      (is (= 405 (%call :get ask)))
      (is (= 404 (%call :get (concatenate 'string base "/nothing")))))
    (is (= 0 (length (%get (nth-value 1 (%ask base "anything")) "chunks")))
        "no refused document was stored")))

(def-test a-parameter-with-a-control-character-is-refused-and-reaches-nothing (:suite with-database)
  (with-service (base requests)
    (dolist (query '("document=a&name=a.pdf%0d%0aX-Evil:%201" "document=a&name=%0a" "document=a%00b"
                     "document=a&locale=en%00" "document=a%7f"))
      (is-error (400 "parameter_malformed")
                (%call :post (format nil "~A/ingest?~A" base query) :type "application/pdf"
                                                                    :content (sb-ext:string-to-octets +handbook+))))
    (is (null (%to "/rmeta/html" requests)))
    (dolist (body (list (%json "question" (format nil "a~Cb" (code-char 0)))
                        (%json "question" "a" "locale" (format nil "e~Cn" (code-char 0)))))
      (is-error (400 "question_malformed")
                (%call :post (concatenate 'string base "/ask") :content (jzon:stringify body))))
    (is (= 200 (%ingest base "handbook" +handbook+ :query "&name=handbook.pdf")) "control")))

(def-test a-model-that-gives-no-text-is-an-error-and-not-an-empty-answer (:suite with-database)
  (dolist (case '(("" "length" "PRAXEON_SERVICE_ANSWER_TOKENS") ("  " "stop" "no text")))
    (destructuring-bind (text reason named) case
      (with-service (base requests :stand-in (list :chat-says (list text reason)))
        (%ingest base "handbook" +handbook+)
        (multiple-value-bind (status reply) (%ask base "When is my payout sent?")
          (%is-error 502 "answer_empty" status reply)
          (is (search named (%get reply "message")))))))
  (with-service (base requests :stand-in '(:chat-says ("It is sent on the" "length")))
    (%ingest base "handbook" +handbook+)
    (multiple-value-bind (status reply) (%ask base "When is my payout sent?")
      (is (= 200 status) "an answer that was cut short is still an answer")
      (is (eq t (%get reply "truncated"))))))

(def-test the-number-of-passages-reranked-is-a-setting (:suite with-database)
  (flet ((reranked (&rest changes)
           (with-service (base requests :changes changes)
             (%ingest base "handbook" +handbook+)
             (is (= 200 (%ask base "When is my payout sent?")))
             (length (gethash "texts" (jzon:parse (th:request-body-string
                                                   (first (%to "/rerank" requests)))))))))
    (when (%pg-url)
      (is (= 3 (reranked)) "control: every chunk")
      (is (= 2 (reranked "PRAXEON_SERVICE_RERANK_CANDIDATES" "2" "PRAXEON_SERVICE_PASSAGES" "1")))
      (is (= 3 (reranked "PRAXEON_SERVICE_RERANK_CANDIDATES" "2"))
          "never fewer than the passages the model is given"))))

(def-test a-document-the-embedder-fails-on-stops-no-other (:suite with-database)
  (with-service (base requests :stand-in '(:embed-fails-on "poison"))
    (multiple-value-bind (status reply)
        (%ingest base "bad" "<html><body><p>This poison text is stored.</p></body></html>")
      (%is-error 502 "embedding_failed" status reply)
      (is (equal "bad" (%get reply "document")) "the reply names the document")
      (is (null (search "SECRET" (%get reply "message")))))
    (is (= 200 (%ingest base "handbook" +handbook+)) "another document is not stopped by it")
    (multiple-value-bind (status reply) (%ask base "When is my payout sent?")
      (is (= 200 status))
      (is (eq nil (%get reply "searched_everything")) "the reply says a chunk is not embedded yet"))
    (is-error (502 "embedding_failed")
              (%ingest base "bad" "<html><body><p>This poison text is stored.</p></body></html>"))
    (is (= 200 (%ingest base "bad" "<html><body><p>This text is mended.</p></body></html>")))
    (is (eq t (%get (nth-value 1 (%ask base "When is my payout sent?")) "searched_everything")))))

(def-test a-deeply-nested-document-is-taken-in-and-the-service-goes-on (:suite with-database)
  (with-service (base requests)
    (is (= 200 (%ingest base "deep" (format nil "<html><body>~{~A~}x" (loop repeat 300000 collect "<div>")))))
    (is (= 200 (%ingest base "handbook" +handbook+)))))

(def-test a-document-s-name-can-be-in-any-script (:suite with-database)
  (with-service (base requests)
    (is (= 200 (%ingest base "x" +handbook+ :query "&name=%E4%B8%8A%E6%B5%B7.pdf")))
    (is (string= "attachment; filename*=UTF-8''%E4%B8%8A%E6%B5%B7.pdf"
                 (th:request-header (first (%to "/rmeta/html" requests)) "Content-Disposition")))))

(defun %unfinished-upload (port body)
  "A connection on which all but ten octets of a document of BODY octets were sent, to a Host that is not
allowed. The second value is true when it could not be sent, because the server had closed the connection."
  (let ((socket (usocket:socket-connect "127.0.0.1" port :element-type '(unsigned-byte 8))))
    (handler-case
        (let ((stream (usocket:socket-stream socket)))
          ;; A server that stops reading and does not refuse fails the test, and does not hang it.
          (setf (sb-impl::fd-stream-timeout stream) 5.0)
          (write-sequence (sb-ext:string-to-octets
                           (format nil "POST /ingest?document=x HTTP/1.1~C~CHost: evil.example~C~CContent-Length: ~D~C~C~C~C"
                                   #\Return #\Newline #\Return #\Newline body
                                   #\Return #\Newline #\Return #\Newline))
                          stream)
          (write-sequence (make-array (- body 10) :element-type '(unsigned-byte 8)) stream)
          (finish-output stream)
          (values socket nil))
      (error () (values socket t)))))

(defun %answered-p (socket)
  "Whether the server has answered or closed SOCKET. One that is still waiting for the body has done neither."
  ;; Not SB-BSD-SOCKETS:SOCKET-RECEIVE with :DONTWAIT, which waits on Windows: it returned only when the
  ;; server closed the connection, so every upload counted as refused.
  (and (usocket:wait-for-input socket :timeout 0 :ready-only t) t))

(def-test unfinished-uploads-do-not-fill-the-memory (:suite with-database)
  "Clients that send most of a large document to a Host that is not allowed, and stop. The body is read
before the Host is looked at, so the server's own bound is what holds."
  (let ((saved uv:*max-buffered-octets*) (body 400000) (sockets '()) (refused 0))
    (flet ((close-all ()
             (dolist (s (shiftf sockets '())) (ignore-errors (usocket:socket-close s)))))
      (unwind-protect
           (with-service (base requests :changes (list "PRAXEON_SERVICE_MAX_DOCUMENT_BYTES" (princ-to-string body)))
             ;; The largest allowed body here is the server's default of 10 MiB, which sets the least bound.
             (setf uv:*max-buffered-octets* 1)
             (let* ((limit (hyperion/server-uv::%buffered-limit))
                    (port (parse-integer base :start (1+ (position #\: base :from-end t))))
                    (count (+ 20 (ceiling limit body))))
               (dotimes (i count)
                 (multiple-value-bind (socket failed) (%unfinished-upload port body)
                   (push socket sockets)
                   (when failed (incf refused))))
               (flet ((refused () (max refused (count-if #'%answered-p sockets))))
                 (is-true (loop repeat 100 thereis (plusp (refused)) do (sleep 0.1))
                          "the uploads over the limit were refused, and not held")
                 (is (< (refused) count) "control: those within it are being read, and ~D of ~D were refused"
                     (refused) count))
               (close-all)
               (is (loop repeat 100 thereis (eql 200 (ignore-errors (%ingest base "handbook" +handbook+)))
                         do (sleep 0.1))
                   "the service still takes a document")))
        (close-all)
        (setf uv:*max-buffered-octets* saved)))))

(def-test a-web-page-on-another-origin-is-refused (:suite with-database)
  "The service does not authenticate its callers, so a page the operator visits must not reach it."
  (with-service (base requests)
    (is (= 403 (%call :post (concatenate 'string base "/ask") :content "{\"question\": \"x\"}"
                      :headers '(("origin" . "https://page.example.invalid")))))
    (is (= 403 (%call :post (concatenate 'string base "/ask") :content "{\"question\": \"x\"}"
                      :headers '(("host" . "page.example.invalid"))))
        "nor one that rebinds its own name to this address")
    (is (= 403 (%call :post (concatenate 'string base "/ask") :content "{\"question\": \"x\"}"
                      :headers '(("sec-fetch-site" . "cross-site"))))
        "nor one whose browser says so without an Origin")
    (is (= 200 (%call :post (concatenate 'string base "/ask") :content "{\"question\": \"x\"}"))
        "a program, which sends neither header, is let in")
    (is (= 403 (%call :post (concatenate 'string base "/nothing") :content "x"
                      :headers '(("host" . "page.example.invalid"))))
        "and it is not told which paths there are")
    (is (= 200 (%call :get (concatenate 'string base "/healthz")
                      :headers '(("host" . "10.0.0.7:8080"))))
        "a platform's prober sends the container's address")))

(def-test a-model-server-that-fails-is-a-502-and-its-reply-is-not-repeated (:suite with-database)
  (with-service (base requests :stand-in '(:chat-status 500))
    (%ingest base "handbook" +handbook+)
    (multiple-value-bind (status reply) (%ask base "When is my payout sent?")
      (%is-error 502 "model_server_failed" status reply)
      (is (null (search "SECRET" (jzon:stringify reply)))))))

(def-test when-every-slot-is-taken-a-request-is-refused-and-health-still-answers (:suite with-database)
  (let ((asked (sb-thread:make-semaphore)) (go-on (sb-thread:make-semaphore)))
    (with-service (base requests
                   :changes '("PRAXEON_SERVICE_CONCURRENCY" "1")
                   :stand-in (list :before-chat
                                   (lambda ()
                                     (sb-thread:signal-semaphore asked)
                                     (sb-thread:wait-on-semaphore go-on :timeout 60))))
      (%ingest base "handbook" +handbook+)
      (let ((first (sb-thread:make-thread (lambda () (%ask base "When is my payout sent?")))))
        (is-true (sb-thread:wait-on-semaphore asked :timeout 60))
        (is-error (503 "busy") (%ask base "And my refund?"))
        (is (= 200 (%call :get (concatenate 'string base "/healthz"))))
        (is (= 200 (%call :get (concatenate 'string base "/readyz"))))
        (sb-thread:signal-semaphore go-on)
        (is (= 200 (sb-thread:join-thread first :timeout 60)) "the request being worked on finished")))))

(defun %document-about (word)
  (format nil "<html><body><h1>~A</h1><p>This page is about ~:*~A and nothing else.</p></body></html>" word))

(defun %ingest-in-thread (base id text)
  "A thread that returns the upload's status, or the error it ended with."
  (sb-thread:make-thread (lambda () (handler-case (values (%ingest base id text)) (error (e) e)))))

(defun %call-with-held (function &key hook changes)
  "Call FUNCTION with a service whose stand-in server holds each request at HOOK that has the word Slow in
a text, a function that waits until a request is held, and one that lets every held and later one go."
  (let ((held (sb-thread:make-semaphore)) (go-on (sb-thread:make-semaphore)))
    (with-service (base requests
                   :changes changes
                   :stand-in (list hook (lambda (texts)
                                          (when (some (lambda (text) (search "Slow" text))
                                                      (if (listp texts) texts (list texts)))
                                            (sb-thread:signal-semaphore held)
                                            (sb-thread:wait-on-semaphore go-on :timeout 60)))))
      (unwind-protect
           (funcall function base
                    (lambda () (sb-thread:wait-on-semaphore held :timeout 60))
                    (lambda () (sb-thread:signal-semaphore go-on 100)))
        ;; A check that fails must not leave a request held.
        (sb-thread:signal-semaphore go-on 100)))))

(def-test slow-uploads-do-not-keep-a-question-from-being-answered (:suite with-database)
  "#1609. Every upload slot is held by an embedding server that does not answer."
  (%call-with-held
   (lambda (base held go-on)
     (is (= 200 (%ingest base "handbook" +handbook+)))
     (let ((uploads (loop for i below 2
                          collect (%ingest-in-thread base (format nil "slow-~D" i) (%document-about "Slow")))))
       (is-true (funcall held))
       (is-true (funcall held) "the second upload is embedding too, and is not waiting for the first")
       (is-error (503 "busy") (%ingest base "third" (%document-about "Privacy")))
       (is (= 200 (%ask base "When is my payout sent?")) "a question is still answered")
       (funcall go-on)
       (dolist (upload uploads)
         (is (eql 200 (sb-thread:join-thread upload :timeout 60))))))
   :hook :before-embed))

(def-test an-upload-is-stored-while-another-document-is-being-embedded (:suite with-database)
  (%call-with-held
   (lambda (base held go-on)
     (let ((slow (%ingest-in-thread base "slow" (%document-about "Slow"))))
       (is-true (funcall held))
       (is (= 200 (%ingest base "handbook" +handbook+)))
       (funcall go-on)
       (is (eql 200 (sb-thread:join-thread slow :timeout 60)))))
   :hook :before-embed))

(def-test an-upload-that-waits-too-long-for-another-gets-a-503 (:suite with-database)
  "The first upload holds the corpus's lock, because the tokenizer's server does not answer it."
  (let ((saved praxeon/service::*lock-wait-seconds*))
    (unwind-protect
         (%call-with-held
          (lambda (base held go-on)
            ;; The service's own threads read it, so it is set and not bound.
            (setf praxeon/service::*lock-wait-seconds* 1)
            (let ((slow (%ingest-in-thread base "slow" (%document-about "Slow"))))
              (is-true (funcall held))
              (is-error (503 "busy") (%ingest base "handbook" +handbook+))
              (funcall go-on)
              (is (eql 200 (sb-thread:join-thread slow :timeout 60)))
              (is (= 200 (%ingest base "handbook" +handbook+)) "control: it is taken once the lock is free")))
          :hook :before-tokenize)
      (setf praxeon/service::*lock-wait-seconds* saved))))

(def-test the-log-holds-no-question-answer-or-document-text (:suite with-database)
  (let ((out (make-string-output-stream)))
    (unwind-protect
         (with-service (base requests)
           (log:setup :env :prod :level :debug :stream out)
           (%ingest base "handbook" +handbook+)
           (%ask base "When is my payout sent?"))
      (log:setup :env :dev))
    (when (%pg-url)
      (let ((written (get-output-stream-string out)))
        (is (search "document ingested" written))
        (is (search "question answered" written))
        (is (null (search "payout" written :test #'char-equal)))
        (is (null (search "business day" written)))))))

;;; --- health -----------------------------------------------------------------------------

(def-test readyz-says-when-the-database-stops-answering (:suite with-database)
  (if (not (%pg-url))
      (skip "MNEMOSYNE_TEST_PG_URL is not set -- this says nothing about the service")
      (progn
        (%ensure-extension)
        (let ((requests (list nil)) (table (%table-name)))
          (th:with-server (server (%stand-in requests))
            (unwind-protect
                 (with-settings ((%settings-for server))
                   (let* ((service (praxeon/service::%assemble table))
                          (app (service:service-app service))
                          (env (list :request-method :get :path-info "/readyz"
                                     :headers (make-hash-table :test #'equal))))
                     (is (= 200 (first (funcall app env))))
                     ;; A closed pool stands in for a database that stopped answering.
                     (service:stop-service service)
                     (is (= 503 (first (funcall app env))))
                     (is (= 200 (first (funcall app (list* :path-info "/healthz" env))))
                         "the process itself is still well")))
              (%drop-tables table)))))))

;;; --- refusing to start ------------------------------------------------------------------

(defun %write-models (dir)
  "One model file and its manifest in DIR. Returns the manifest's path."
  (let ((octets (sb-ext:string-to-octets "chat-weights"))
        (manifest (merge-pathnames "manifest.sexp" dir)))
    (with-open-file (out (merge-pathnames "chat.gguf" dir) :direction :output
                                                           :element-type '(unsigned-byte 8))
      (write-sequence octets out))
    (with-open-file (out manifest :direction :output)
      (format out "(:model-manifest (:model :role :chat :model-id \"local-chat\" :path \"chat.gguf\" :size ~D :sha256 ~S :source \"https://example.invalid/m\" :revision \"0123abcd\" :licence \"Apache-2.0\" :origin \"Example developer, US\" :origin-record \"docs/models/m.md\"))"
              (length octets)
              (ironclad:byte-array-to-hex-string (ironclad:digest-sequence :sha256 octets))))
    manifest))

(defun %call-with-models (function)
  (let ((dir (uiop:ensure-directory-pathname
              (merge-pathnames (format nil "praxeon-service-~36R/" (random (expt 36 10) (make-random-state t)))
                               (uiop:temporary-directory)))))
    (ensure-directories-exist dir)
    (unwind-protect (funcall function dir (%write-models dir))
      (uiop:delete-directory-tree dir :validate t))))

(def-test it-refuses-to-start-without-offline-mode (:suite without-database)
  (th:with-server (server (%stand-in (list nil)))
    (multiple-value-bind (code reason) (%refusal (%with (%settings-for server) "PRAXEON_OFFLINE" nil))
      (is (eql 2 code))
      (is (search "PRAXEON_OFFLINE=1" reason)))))

(def-test it-refuses-to-start-on-a-misspelt-fips-setting (:suite without-database)
  (th:with-server (server (%stand-in (list nil)))
    (multiple-value-bind (code reason) (%refusal (%with (%settings-for server) "PRAXEON_FIPS" "required"))
      (is (eql 6 code))
      (is (search "PRAXEON_FIPS" reason)))))

(def-test it-refuses-to-start-without-a-model-manifest (:suite without-database)
  (th:with-server (server (%stand-in (list nil)))
    (multiple-value-bind (code reason) (%refusal (%settings-for server))
      (is (eql 3 code))
      (is (search "PRAXEON_MODEL_MANIFEST" reason)))))

(def-test it-refuses-to-start-when-a-server-is-not-usable (:suite without-database)
  "Each server's host is checked, and each setting is named. These checks come after the model
manifest's, so they are called past it."
  (th:with-server (server (%stand-in (list nil)))
    (flet ((refusal (&rest changes)
             (multiple-value-list
              (%refusal (apply #'%with (%settings-for server) changes)
                        :function 'praxeon/service::%assemble))))
      (loop for (name kind) in '(("PRAXEON_LLAMA_CPP_BASE_URL" "chat provider")
                                 ("PRAXEON_EMBED_BASE_URL" "embedding provider")
                                 ("PRAXEON_TEI_BASE_URL" "reranker")
                                 ("PRAXEON_TIKA_BASE_URL" "Tika parser")
                                 ("PRAXEON_TOKENIZER_BASE_URL" "tokenizer"))
            do (destructuring-bind (code reason) (refusal name "http://elsewhere.example.invalid:8080")
                 (is (eql 4 code) "~A at a host that is not allowed" name)
                 (is (search kind reason) "~A" reason)))
      (is (eql 5 (first (refusal "PRAXEON_LLAMA_CPP_MODEL" nil))) "no chat model is named")
      (is (eql 5 (first (refusal "PRAXEON_EMBED_IMPL" nil))) "no embedding provider is named")
      (loop for (name value) in '(("PRAXEON_TIKA_BASE_URL" nil) ("PRAXEON_SERVICE_PORT" "eighty")
                                  ("PRAXEON_TIKA_OCR_PRESET" "a/b")
                                  ("PRAXEON_SERVICE_CONCURRENCY" "0"))
            do (destructuring-bind (code reason) (refusal name value)
                 (is (eql 8 code) "~A as ~S" name value)
                 (is (search name reason))))
      (destructuring-bind (code reason) (refusal "PRAXEON_SERVICE_HOST" "0.0.0.0")
        (is (eql 8 code))
        (is (search "PRAXEON_SERVICE_NAMES" reason))))))

(def-test it-refuses-to-start-without-a-database (:suite without-database)
  (th:with-server (server (%stand-in (list nil)))
    (flet ((refusal (database-url)
             (multiple-value-list (%refusal (%with (%settings-for server) "DATABASE_URL" database-url)
                                            :function 'praxeon/service::%assemble))))
      (dolist (database-url (list nil "not a url" "sqlite://:memory:"
                                  ;; Port 1 on loopback: nothing listens there.
                                  "postgres://u:hidden-password@127.0.0.1:1/none?sslmode=disable"))
        (destructuring-bind (code reason) (refusal database-url)
          (is (eql 7 code) "~A" database-url)
          (is (search "DATABASE_URL" reason))
          (is (null (search "hidden-password" reason))))))))

(def-test it-refuses-a-database-filled-by-a-model-of-another-width (:suite with-database)
  (if (not (%pg-url))
      (skip "MNEMOSYNE_TEST_PG_URL is not set -- this says nothing about the service")
      (let ((table (%table-name)))
        (%ensure-extension)
        (th:with-server (server (%stand-in (list nil)))
          (flet ((start (width)
                   (multiple-value-list
                    (%refusal (%with (%settings-for server) "PRAXEON_EMBED_DIMENSIONS" width)
                              :function 'praxeon/service::%assemble :table table))))
            (unwind-protect
                 (progn
                   (is (equal '(:started) (start "4")))
                   (destructuring-bind (code reason) (start "5")
                     (is (eql 7 code))
                     (is (search "are vector(4)" reason)))
                   (is (equal '(:started) (start "4")) "and the refusal changed nothing"))
              (%drop-tables table)))))))

(def-test the-model-files-decide-whether-it-starts (:suite with-database)
  (cond
    ((not (%pg-url)) (skip "MNEMOSYNE_TEST_PG_URL is not set -- this says nothing about the service"))
    ((not (or (member :linux *features*)
              (handler-case (aion/evp:libcrypto-version) (aion/evp:evp-unavailable () nil))))
     (skip "libcrypto (OpenSSL 3) is not installed on this host, so no model file can be hashed"))
    (t
     (%ensure-extension)
     (%call-with-models
      (lambda (dir manifest)
        (let ((table (%table-name)))
          (th:with-server (server (%stand-in (list nil)))
            (let ((settings (%with (%settings-for server)
                                   "PRAXEON_MODEL_MANIFEST" (uiop:native-namestring manifest))))
              (unwind-protect
                   (progn
                     (is (eq :started (%refusal settings :table table)))
                     ;; One octet more in the model file, and it is not the file that was reviewed.
                     (with-open-file (out (merge-pathnames "chat.gguf" dir)
                                          :direction :output :if-exists :append
                                          :element-type '(unsigned-byte 8))
                       (write-byte 120 out))
                     (is (eql 3 (%refusal settings :table table))))
                (%drop-tables table))))))))))

(def-test the-names-it-answers-to-are-the-ones-listed (:suite with-database)
  (with-service (base requests :changes '("PRAXEON_SERVICE_NAMES" "praxeon, Praxeon.rag.svc.cluster.local"))
    (flet ((status (host)
             (%call :post (concatenate 'string base "/ask") :content "{\"question\": \"x\"}"
                    :headers (list (cons "host" host)))))
      (dolist (host '("praxeon:8080" "PRAXEON" "praxeon.rag.svc.cluster.local" "[::1]:8080" "localhost:1"))
        (is (= 200 (status host)) "~A" host))
      (dolist (host '("praxeon.example.invalid" "xpraxeon" "10.0.0.7"))
        (is (= 403 (status host)) "~A" host)))))

(def-test a-port-that-is-taken-is-a-refusal-naming-the-setting (:suite with-database)
  (if (not (%pg-url))
      (skip "MNEMOSYNE_TEST_PG_URL is not set -- this says nothing about the service")
      (let ((table (%table-name)))
        (%ensure-extension)
        (th:with-server (server (%stand-in (list nil)))
          (unwind-protect
               ;; The stand-in server is what holds the port.
               (with-settings ((%with (%settings-for server) "PRAXEON_SERVICE_PORT"
                                      (princ-to-string (th:server-port server))))
                 (let ((service (praxeon/service::%assemble table)))
                   (unwind-protect
                        (handler-case (progn (service:serve service) (fail "it served"))
                          (service:startup-refused (c)
                            (is (eql 8 (service:startup-refused-code c)))
                            (is (search "PRAXEON_SERVICE_PORT" (service:startup-refused-reason c)))))
                     (service:stop-service service))))
            (%drop-tables table))))))

;;; --- citations --------------------------------------------------------------------------

(def-test citations-are-read-from-the-answer (:suite without-database)
  (is (equal '(1 3) (service:cited-numbers "Yes [3]. Also [1, 3]." 3)))
  (is (equal '(2) (service:cited-numbers "a [2] b [9] c [0] d [x] e [] f [2" 3))
      "a number that is no passage, and brackets that are not a citation, are left out")
  (is (equal '() (service:cited-numbers "" 3))))
