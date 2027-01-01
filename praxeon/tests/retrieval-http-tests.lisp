;;;; retrieval-http-tests.lisp --- a corpus searched by a JSON request, and its route (#1506)
;;;;
;;;; The corpus is real, in a fresh SQLite file for each test; praxeon/service's suite runs the same
;;;; code on Postgres. The embedder and the reranker are deterministic stand-ins. The route's tests
;;;; call praxeon/web's app directly, with real grants.

(cl:defpackage #:praxeon/retrieval-http/tests
  (:use #:cl #:fiveam)
  (:local-nicknames (#:rh #:praxeon/retrieval-http)
                    (#:rt #:praxeon/retrieval)
                    (#:llm #:praxeon/llm)
                    (#:cnd #:praxeon/conditions)
                    (#:actor #:praxeon/actor)
                    (#:ceiling #:praxeon/ceiling)
                    (#:web #:praxeon/web)
                    (#:conn #:mnemosyne/conn)
                    (#:be #:mnemosyne/backend)
                    (#:tt #:aion/test-threads)
                    (#:jzon #:com.inuoe.jzon))
  (:export #:run-tests))

(in-package #:praxeon/retrieval-http/tests)

(def-suite retrieval-http :description "A corpus searched by a JSON request (#1506).")
(in-suite retrieval-http)

(defun run-tests () (run! 'retrieval-http))

;;; --- fixtures ---------------------------------------------------------------------------

(defclass word-embedder (llm:embedding-provider)
  ((calls :initform '() :accessor embedder-calls)
   (on-query :initarg :on-query :initform nil :reader embedder-on-query))
  (:documentation "How often a text mentions payouts and refunds, and a constant. It records each
query, and calls ON-QUERY first when it has one."))

(defmethod llm:embedding-dimensions ((p word-embedder)) 3)
(defmethod llm:embedding-model-of ((p word-embedder)) "words")

(defun %count-of (word text)
  (loop with start = 0
        for at = (search word text :start2 start :test #'char-equal)
        while at count t do (setf start (1+ at))))

(defmethod llm:embed ((p word-embedder) text)
  (coerce (list (float (%count-of "payout" text) 1d0) (float (%count-of "refund" text) 1d0) 0.1d0)
          '(simple-array double-float (*))))

(defmethod llm:embed-query :before ((p word-embedder) text)
  (push text (embedder-calls p))
  (when (embedder-on-query p) (funcall (embedder-on-query p))))

(defclass length-reranker (llm:reranker) ()
  (:documentation "Scores a document by its length."))

(defmethod llm:rerank ((r length-reranker) query documents)
  (declare (ignore query))
  (stable-sort (loop for d in documents for i from 0 collect (cons i (length d))) #'> :key #'cdr))

(defun %call-with-corpus (function)
  "Call FUNCTION with a corpus of three chunks in two documents, and its embedder."
  (let ((file (merge-pathnames (format nil "praxeon-retrieval-http-~36R.db"
                                       (random (expt 2 60) (make-random-state t)))
                               (uiop:temporary-directory))))
    (unwind-protect
         (let ((connection (conn:connect (be:make-sqlite (namestring file)))))
           (unwind-protect
                (let ((corpus (rt:make-corpus
                               (rt:make-chunk-store connection :table "chunks" :dimensions 3 :ensure t)
                               "stored-name"))
                      (embedder (make-instance 'word-embedder)))
                  (flet ((sec (document id text)
                           (rt:make-section :document-id document :id id :locale "en" :text text
                                            :locator (format nil "part ~A" id))))
                    (rt:ingest corpus (list (sec "handbook" "1" "Your payout is sent on the first day.")
                                            (sec "handbook" "2" "A refund takes thirty days.")
                                            (sec "faq" "1" "A payout, a payout and another payout."))
                               embedder))
                  (funcall function corpus embedder))
             (conn:disconnect connection)))
      (dolist (suffix '("" "-journal" "-wal" "-shm"))
        (let ((f (probe-file (concatenate 'string (namestring file) suffix))))
          (when f (delete-file f)))))))

(defmacro with-corpus ((corpus embedder) &body body)
  `(%call-with-corpus (lambda (,corpus ,embedder) (declare (ignorable ,corpus ,embedder)) ,@body)))

(defun %json (&rest pairs)
  (let ((object (make-hash-table :test #'equal)))
    (loop for (k v) on pairs by #'cddr do (setf (gethash k object) v))
    object))

(defun %get (object &rest keys)
  (reduce (lambda (o k) (gethash k o)) keys :initial-value object))

;; A function, because IS takes (not (nth-value 1 form)) apart and loses the second value.
(defun %has-key-p (object key) (nth-value 1 (gethash key object)))

(defun %body (response) (jzon:parse (first (third response))))

(defun %ask (handler body &optional caller)
  "HANDLER's answer to BODY, a string or a JSON object, as (values STATUS OBJECT)."
  (let ((response (funcall handler (if (stringp body) body (jzon:stringify body)) caller)))
    (values (first response) (%body response) response)))

(defun %served (corpus embedder &rest keys)
  (apply #'rh:make-served-corpus "docs" corpus embedder keys))

;;; --- the answer -------------------------------------------------------------------------

(test a-search-lists-the-chunks-in-order-with-each-stage-s-score
  (with-corpus (corpus embedder)
    (let* ((handler (rh:make-retrieval-handler (list (%served corpus embedder))))
           (expected (rt:retrieval-result-passages
                      (rt:retrieve-hybrid corpus embedder "refund thirty" :limit 10))))
      (multiple-value-bind (status reply response)
          (%ask handler (%json "query" "refund thirty" "corpus" "docs"))
        (is (= 200 status))
        (is (string= "no-store" (getf (second response) :cache-control)))
        (is (string= "docs" (%get reply "corpus")) "the name it is served under")
        (is (equal '("vector_distance" "bm25" "fused") (coerce (%get reply "stages") 'list))
            "no reranker, so that stage did not run")
        (is (eq t (%get reply "searched_everything")))
        (let ((chunks (coerce (%get reply "chunks") 'list)))
          (is (= 3 (length chunks)))
          (is (equal (mapcar #'rt:passage-id expected) (mapcar (lambda (c) (%get c "id")) chunks)))
          (loop for c in chunks
                for p in expected
                for scores = (rt:passage-scores p)
                do (is (= (getf scores :vector) (%get c "scores" "vector_distance")))
                   (is (= (getf scores :fused) (%get c "scores" "fused")))
                   (is (equal (getf scores :keyword) (gethash "bm25" (%get c "scores"))))
                   (is (not (%has-key-p (%get c "scores") "reranker"))))
          (let ((first (first chunks)))
            (is (string= "handbook" (%get first "document")))
            (is (string= "2" (%get first "section")))
            (is (string= "part 2" (%get first "locator")))
            (is (eq 'null (%get first "sub_locator")))
            (is (string= "en" (%get first "locale")))
            (is (string= "A refund takes thirty days." (%get first "text")))
            (is (realp (%get first "scores" "bm25"))))
          (is (not (%has-key-p (%get (find "faq" chunks :key (lambda (c) (%get c "document"))
                                                        :test #'string=)
                                     "scores")
                               "bm25"))
              "a chunk without the words has no BM25 score, not a zero"))))))

(test a-reranker-s-score-is-in-the-answer-and-decides-the-order
  (with-corpus (corpus embedder)
    (let ((handler (rh:make-retrieval-handler
                    (list (%served corpus embedder :reranker (make-instance 'length-reranker))))))
      (let* ((reply (nth-value 1 (%ask handler (%json "query" "refund" "corpus" "docs" "k" 1))))
             (chunk (elt (%get reply "chunks") 0)))
        (is (find "reranker" (%get reply "stages") :test #'string=))
        (is (= 1 (length (%get reply "chunks"))))
        (is (string= "faq" (%get chunk "document")) "the longest text")
        (is (= (length "A payout, a payout and another payout.") (%get chunk "scores" "reranker")))
        (is (realp (%get chunk "scores" "fused")))))))

(test a-chunk-says-whether-its-corpus-is-untrusted
  (with-corpus (corpus embedder)
    ;; The same stored chunks, as a corpus of the app's own text.
    (let* ((own (rt:make-corpus (rt:corpus-store corpus) (rt:corpus-name corpus) :untrusted nil))
           (handler (rh:make-retrieval-handler
                     (list (%served corpus embedder) (rh:make-served-corpus "own" own embedder)))))
      (flet ((marks (name)
               (map 'list (lambda (c) (gethash "untrusted" c :missing))
                    (%get (nth-value 1 (%ask handler (%json "query" "payout" "corpus" name))) "chunks"))))
        (is (equal '(t t t) (marks "docs")) "a corpus is untrusted unless the app says otherwise")
        (is (equal '(nil nil nil) (marks "own")) "false, and not left out")))))

(test a-search-is-restricted-by-its-filters-and-k
  (with-corpus (corpus embedder)
    (let ((handler (rh:make-retrieval-handler (list (%served corpus embedder)))))
      (flet ((documents (&rest pairs)
               (map 'list (lambda (c) (%get c "document"))
                    (%get (nth-value 1 (%ask handler (apply #'%json "query" "payout" "corpus" "docs" pairs)))
                          "chunks"))))
        (is (= 2 (length (documents "k" 2))))
        (is (equal '("handbook" "handbook")
                   (documents "filters" (%json "document" "handbook"))))
        (is (= 2 (length (documents "filters" (%json "document" (vector "handbook" "faq") "section" "1")))))
        (is (null (documents "filters" (%json "locale" "fr"))))))))

(test a-corpus-can-be-lent-for-each-search
  (with-corpus (corpus embedder)
    (let* ((lent 0)
           (handler (rh:make-retrieval-handler
                     (list (rh:make-served-corpus "docs" (lambda (use) (incf lent) (funcall use corpus))
                                                  embedder)))))
      (is (= 3 (length (%get (nth-value 1 (%ask handler (%json "query" "payout" "corpus" "docs"))) "chunks"))))
      (is (= 1 lent)))))

;;; --- what is refused --------------------------------------------------------------------

(test a-request-that-is-wrong-names-the-field-and-embeds-nothing
  (with-corpus (corpus embedder)
    (let ((handler (rh:make-retrieval-handler (list (%served corpus embedder)))))
      (setf (embedder-calls embedder) '())
      (flet ((refused (field &rest pairs)
               (multiple-value-bind (status reply) (%ask handler (apply #'%json pairs))
                 (is (= 400 status) "~A should be refused, not ~D" field status)
                 (is (equal field (gethash "field" reply)))
                 (is (equal "field_invalid" (gethash "error" reply)))))
             (long (n) (make-string n :initial-element #\a)))
        (refused "query" "corpus" "docs")
        (refused "query" "corpus" "docs" "query" 3)
        (refused "query" "corpus" "docs" "query" "  ")
        (refused "query" "corpus" "docs" "query" (long 4097))
        (refused "query" "corpus" "docs" "query" (format nil "a~Ab" (code-char 0)))
        (refused "corpus" "query" "payout")
        (refused "corpus" "query" "payout" "corpus" "")
        (dolist (k (list 0 -1 51 1.5d0 "5" t nil 'null))
          (refused "k" "query" "payout" "corpus" "docs" "k" k))
        (refused "locale" "query" "payout" "corpus" "docs" "locale" 3)
        (refused "top_k" "query" "payout" "corpus" "docs" "top_k" 3)
        (refused "filters" "query" "payout" "corpus" "docs" "filters" (vector "a"))
        (refused "filters.author" "query" "payout" "corpus" "docs" "filters" (%json "author" "x"))
        (refused "filters.document" "query" "payout" "corpus" "docs" "filters" (%json "document" (vector)))
        (refused "filters.document" "query" "payout" "corpus" "docs" "filters" (%json "document" (vector "a" 3)))
        (refused "filters.document" "query" "payout" "corpus" "docs" "filters" (%json "document" nil))
        (refused "filters.document" "query" "payout" "corpus" "docs"
                 "filters" (%json "document" (make-array 33 :initial-element "a")))
        (refused "filters.section" "query" "payout" "corpus" "docs"
                 "filters" (%json "section" (format nil "a~%b"))))
      (dolist (body (list "" "not json" "[1]" "3"))
        (multiple-value-bind (status reply) (%ask handler body)
          (is (= 400 status))
          (is (equal "body_invalid" (gethash "error" reply)))))
      (is (= 400 (first (funcall handler nil nil))) "no body at all")
      (is (= 413 (%ask handler (%json "query" (make-string 66000 :initial-element #\a) "corpus" "docs"))))
      (is (null (embedder-calls embedder)))
      (is (= 200 (%ask handler (%json "query" (make-string 4096 :initial-element #\a) "corpus" "docs" "k" 50)))
          "control: the largest query and k are taken")
      (is (= 1 (length (embedder-calls embedder)))))))

(test a-corpus-the-caller-may-not-search-looks-like-one-that-does-not-exist
  (with-corpus (corpus embedder)
    (let* ((served (%served corpus embedder))
           (handler (rh:make-retrieval-handler
                     (lambda (name caller)
                       (and (string= name "docs") (equal caller "alice") served)))))
      (setf (embedder-calls embedder) '())
      (flet ((answer (name caller)
               (let ((response (funcall handler (jzon:stringify (%json "query" "payout" "corpus" name)) caller)))
                 (list (first response) (third response)))))
        (is (= 404 (first (answer "docs" "bob"))))
        (is (equal (answer "nothing" "alice") (answer "docs" "bob")) "the same status and the same bytes")
        (is (null (embedder-calls embedder)) "and nothing was embedded, so it takes no longer either")
        (is (= 200 (first (answer "docs" "alice"))) "control: a caller who may")))))

(test a-failure-says-whose-it-was-and-not-what-it-said
  (with-corpus (corpus embedder)
    (flet ((with-failure (condition)
             (multiple-value-bind (status reply)
                 (%ask (rh:make-retrieval-handler
                        (list (%served corpus (make-instance 'word-embedder
                                                             :on-query (lambda () (error condition))))))
                       (%json "query" "payout" "corpus" "docs"))
               (is (not (search "secret" (jzon:stringify reply))))
               (list status (%get reply "error")))))
      (is (equal '(502 "model_server_failed")
                 (with-failure (make-condition 'cnd:provider-request-failed :detail "secret" :status 500))))
      (is (equal '(503 "database_unavailable")
                 (with-failure (make-condition 'conn:db-statement-timeout))))
      (is (equal '(500 "internal_error")
                 (with-failure (make-condition 'simple-error :format-control "secret")))))))

(test one-search-more-than-the-limit-is-told-to-wait
  (with-corpus (corpus embedder)
    (let* ((started (sb-thread:make-semaphore)) (go-on (sb-thread:make-semaphore))
           (handler (rh:make-retrieval-handler
                     (list (%served corpus (make-instance
                                            'word-embedder
                                            :on-query (lambda ()
                                                        (sb-thread:signal-semaphore started)
                                                        (sb-thread:wait-on-semaphore go-on :timeout 60)))))
                     :concurrency 1))
           (body (%json "query" "payout" "corpus" "docs"))
           (first (sb-thread:make-thread (lambda () (%ask handler body)) :name "first search")))
      (is-true (sb-thread:wait-on-semaphore started :timeout 60))
      (multiple-value-bind (status reply response) (%ask handler body)
        (is (= 503 status))
        (is (equal "busy" (%get reply "error")))
        (is (equal "5" (getf (second response) :retry-after))))
      (sb-thread:signal-semaphore go-on 2)
      (is (= 200 (tt:join first)))
      (is (= 200 (%ask handler body)) "the place was given back"))))

(test a-handler-refuses-corpora-it-cannot-serve
  (with-corpus (corpus embedder)
    (signals error (rh:make-retrieval-handler '()))
    (signals error (rh:make-retrieval-handler (list corpus)))
    (signals error (rh:make-retrieval-handler (list (%served corpus embedder) (%served corpus embedder))))
    (signals error (rh:make-retrieval-handler (list (%served corpus embedder)) :concurrency 0))
    (signals error (rh:make-served-corpus "" corpus embedder))
    (signals error (rh:make-served-corpus "docs" "stored-name" embedder))
    (signals error (rh:make-served-corpus "docs" corpus nil))
    (signals error (rh:make-served-corpus "docs" corpus embedder :reranker embedder))))

;;; --- praxeon/web's route ----------------------------------------------------------------

(defun %post (app path &key (body (%json "query" "payout" "corpus" "docs")) authorization headers)
  "APP's answer to a POST of BODY to PATH, as (values STATUS TEXT)."
  (let ((table (make-hash-table :test #'equal)))
    (when authorization (setf (gethash "authorization" table) authorization))
    (loop for (name . value) in headers do (setf (gethash name table) value))
    (destructuring-bind (status headers text)
        (funcall app (hyperion/http:cache-body-string
                      (list :request-method :post :path-info path :headers table
                            :content-type "application/json")
                      (and body (jzon:stringify body))))
      (declare (ignore headers))
      (values status (format nil "~{~A~}" text)))))

(defun %grant-token (private-key principal)
  (ceiling:encode-grant-token
   (jzon:stringify (%json "principal" principal "group" "g" "capabilities" (vector "search")
                          "token_cap" 1000 "call_cap" 10 "audience" "svc"
                          "expires_at" (+ (get-universal-time) 120)))
   private-key))

(test the-route-needs-an-open-session-and-gives-the-handler-its-grant
  (with-corpus (corpus embedder)
    (multiple-value-bind (private public) (aion/signature:generate-key-pair)
      (let* ((made 0)
             (served (%served corpus embedder))
             (app (web:make-app :grant-verifier (ceiling:make-ed25519-verifier public) :audience "svc"
                                :make-agent (lambda (principal grant)
                                              (declare (ignore grant))
                                              (incf made)
                                              (actor:make-agent :name principal))
                                :retrieve (rh:make-retrieval-handler
                                           (lambda (name grant)
                                             (and (string= name "docs")
                                                  (string= "alice" (ceiling:grant-principal grant))
                                                  served))))))
        (flet ((session (principal)
                 (format nil "Session ~A"
                         (%get (jzon:parse (nth-value 1 (%post app "/embed/session"
                                                               :body nil
                                                               :authorization
                                                               (format nil "Grant ~A" (%grant-token private principal)))))
                               "session"))))
          (setf (embedder-calls embedder) '())
          (is (= 401 (%post app "/api/retrieve")))
          (is (= 401 (%post app "/api/retrieve" :authorization "Session not-a-session")))
          (is (= 401 (%post app "/api/retrieve" :body (%json "k" 0))) "the session comes before the fields")
          (is (= 404 (%post app "/api/retrieve" :authorization (session "bob"))))
          (is (null (embedder-calls embedder)))
          (let ((before made))
            (multiple-value-bind (status text) (%post app "/api/retrieve" :authorization (session "alice"))
              (is (= 200 status))
              (is (= 3 (length (%get (jzon:parse text) "chunks")))))
            (is (= before made) "a search makes no agent")))))))

(test the-route-needs-a-conversation-key-and-the-app-s-own-page
  (with-corpus (corpus embedder)
    (let ((app (web:make-app :conversation-key (lambda (env) (gethash "x-user" (getf env :headers)))
                             :make-agent (lambda (key) (actor:make-agent :name key))
                             :surface :service
                             :retrieve (rh:make-retrieval-handler (list (%served corpus embedder))))))
      (is (= 403 (%post app "/api/retrieve")))
      (is (= 200 (%post app "/api/retrieve" :headers '(("x-user" . "alice")))))
      (is (= 403 (%post app "/api/retrieve" :headers '(("x-user" . "alice") ("sec-fetch-site" . "cross-site"))))
          "a page of another site may not search with the user's cookie"))))

(test an-app-that-checks-nobody-cannot-serve-a-corpus
  (with-corpus (corpus embedder)
    (let ((handler (rh:make-retrieval-handler (list (%served corpus embedder))))
          (agent (actor:make-agent :name "a")))
      (signals error (web:make-app :agent agent :retrieve handler))
      (signals error (web:make-app :conversation-key #'identity :make-agent #'identity :retrieve "docs"))
      (is (= 404 (%post (web:make-app :agent agent) "/api/retrieve")) "without :RETRIEVE there is no route"))))

(test start-and-serve-forever-pass-the-handler-to-the-app
  "They build the app through a function that takes the arguments by position. An app that checks
nobody is refused because of its :RETRIEVE, so the refusal shows that the handler reached it. The
server does not exist, so nothing starts if it did not."
  (with-corpus (corpus embedder)
    (let ((handler (rh:make-retrieval-handler (list (%served corpus embedder))))
          (agent (actor:make-agent :name "a")))
      (dolist (entry (list #'web:start #'web:serve-forever))
        (flet ((refusal (&rest keys)
                 (handler-case (progn (apply entry :agent agent :server :no-such-server keys) "")
                   (error (c) (princ-to-string c)))))
          (is (search ":RETRIEVE needs" (refusal :retrieve handler)))
          (is (not (search ":RETRIEVE" (refusal))) "control: without one it fails for another reason"))))))
