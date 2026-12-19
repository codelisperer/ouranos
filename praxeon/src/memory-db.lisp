;;;; memory-db.lisp --- observational memory in a database, with similarity recall (#138).
;;;;
;;;; AN AUX SYSTEM, AND THE DAG IS NOT THE REASON. mnemosyne sits to praxeon's LEFT, so
;;;; `praxeon -> mnemosyne' is a leftward dependency the DAG permits outright. Recording
;;;; "the DAG forbids it" would be recording something false, and the next person to check
;;;; would find the dependency legal and reasonably reopen a decision that was right for a
;;;; different reason.
;;;;
;;;; What forbids it is the design rule, stated twice in places that already bind. pre-publication issue 258's
;;;; deliverable 2, which this work descends from: "a praxeon-side seam for storing and
;;;; querying embeddings inside a workflow, WITHOUT PRAXEON GROWING A DATASTORE OF ITS OWN."
;;;; And praxeon/CLAUDE.md: "anything an agent sends or stores externally reaches praxeon as
;;;; an injected seam, never a dependency." praxeon's core `:depends-on' is ("aion/log") and
;;;; nothing else; web, web-search and elise are already aux. A database-backed memory store
;;;; is the hermes shape -- something an agent stores externally, reaching praxeon through a
;;;; protocol praxeon owns.
;;;;
;;;; THE SCHEMA IS BUILT AT RUNTIME, WHICH IS THE POINT RATHER THAN AN INCONVENIENCE (#150).
;;;; A vector column carries its width in its type, and that width follows from which
;;;; embedding model an operator configured. A literal `(:embedding :vector :dimensions
;;;; 1536)' in a DEFSCHEMA has hard-coded OpenAI's text-embedding-3-small into the schema.
;;;; So the width comes from the injected provider and the schema is assembled from it.
;;;;
;;;; WRITES GO THROUGH cast -> validate -> insert!, the path AGENTS.md names for external
;;;; input, which is also what renders a vector into the form pgvector accepts -- measured,
;;;; not assumed: a Lisp list bound as a parameter reaches Postgres as array syntax and is
;;;; refused. THE QUERY VECTOR GOES THROUGH `cast' TOO, so the width refusal that protects
;;;; stored rows protects the search argument with the same code.
;;;;
;;;; THE INDEX MATCHES THE OPERATOR IT SERVES. `<=>' is cosine distance, so the HNSW index
;;;; is built with `vector_cosine_ops'. pre-publication issue 258's named trap is that an index built for one
;;;; distance operator does not serve a query written with another -- no error, correct
;;;; rows, and a sequential scan over the whole table. Choosing both in one file is how they
;;;; are kept in agreement.
;;;;
;;;; ON SQLITE (#425) there is no vector type. The embedding is stored as text in pgvector's
;;;; form ([x,y,...], PRAXEON/LLM:VECTOR-TEXT), and RECALL-SIMILAR reads the subject's current
;;;; observations with their embeddings and ranks them by cosine distance in Lisp. That is an
;;;; exact scan over one subject's observations, which is what an index would narrow to on
;;;; Postgres anyway at one user's scale. There is no index and no extension to check.

(cl:defpackage #:praxeon/memory-db
  (:use #:cl)
  (:local-nicknames (#:mem #:praxeon/memory)
                    (#:llm #:praxeon/llm)
                    (#:ctx #:praxeon/context)
                    (#:q #:mnemosyne/query)
                    (#:cs #:mnemosyne/changeset)
                    (#:param #:mnemosyne/param)
                    (#:schema #:mnemosyne/schema)
                    (#:ddl #:mnemosyne/ddl)
                    (#:mig #:mnemosyne/migrate)
                    (#:conn #:mnemosyne/conn)
                    (#:bt #:bordeaux-threads))
  (:documentation
   "Observational memory persisted through mnemosyne, with similarity recall over pgvector,
    or on SQLite over embeddings stored as text (#425).

    Implements praxeon/memory's store protocol, so a caller swaps it for the in-memory store
    without changing. Adds RECALL-SIMILAR, which the in-memory store does not answer.")
  (:export #:db-memory-store #:make-db-memory-store
           #:ensure-schema #:check-vector-extension #:store-schema #:store-table #:store-dimensions
           #:*table*))

(in-package #:praxeon/memory-db)

(defvar *table* "praxeon_observations"
  "Default table name.")

(defun %schema-fields (dimensions dialect)
  "The observation columns, with the embedding sized for the configured provider. On SQLite
the embedding is a BLOB of single floats (#425; text before it).

Underscores rather than hyphens: a field name becomes a SQL identifier unquoted, and
`valid-from' is not one."
  `((:id           :string  :primary t)
    (:subject      :string  :required t)
    (:content      :text    :required t)
    (:kind         :string)
    (:value        :float)
    (:tokens       :integer)
    (:valid_from   :integer)
    (:recorded_at  :integer)
    (:supersedes   :string)
    (:superseded_by :string)
    (:superseded_at :integer)
    ;; PROVENANCE AS REAL COLUMNS (#150), not a blob: "which conversation" has to be
    ;; answerable as a query -- show me everything this conversation put in the store, so a
    ;; member disputing one claim can see the rest from the same turn.
    (:source_conversation :string)
    (:source_turn  :integer)
    (:source_at    :integer)
    ;; THE SCOPE AND THE WINDOW (#317). THREAD is NULL for a fact about the subject and a
    ;; thread's id for an observation of that thread; SOURCE_THROUGH is the last turn of the
    ;; window an observation came from. Added to an existing table by ENSURE-SCHEMA.
    (:thread       :string)
    (:source_through :integer)
    ;; The ids a condensed observation replaces, comma-separated (#317, step B).
    (:condensed_from :text)
    ;; True when the observation came from untrusted content (#317's taint ruling). NULL, read as
    ;; false, on every row written before the column existed and on every trusted one.
    (:untrusted :boolean)
    ;; On SQLite, which has no vector type, single floats in a BLOB (#425). A table made before
    ;; #425 declares the column TEXT; SQLite keeps a BLOB in it as it is, so it is not altered.
    ,(if (eq dialect :sqlite)
         '(:embedding :binary)
         `(:embedding :vector :dimensions ,dimensions))))

;;; THE OBSERVER'S PROGRESS ON EACH THREAD (#317), one row per subject and thread, in a table of
;;; its own beside the observations: see PRAXEON/MEMORY:THREAD-PROGRESS for why it is recorded
;;; rather than worked out from them. SKIPPED is the windows given up on, "FROM-THROUGH-TRIES"
;;; joined by commas, with "-closed" after a closed one.
(defparameter +progress-fields+
  '((:id         :string  :primary t)
    (:subject    :string  :required t)
    (:thread     :string  :required t)
    (:observed   :integer :required t)
    (:skipped    :text)
    (:updated_at :integer)))

(defun %progress-table (table) (format nil "~A_progress" table))

(defun %progress-id (subject thread)
  "One key for a subject and a thread. The subject's length comes first, so no pair of strings
gives another pair's key."
  (format nil "~D:~A~A" (length subject) subject thread))

;;; --- the store --------------------------------------------------------------

(defclass db-memory-store (mem:memory-store)
  ((source :initarg :source :reader store-source)
   (dialect :initarg :dialect :initform :postgres :reader store-dialect)
   (table :initarg :table :initform *table* :reader store-table)
   (embedder :initarg :embedder :reader store-embedder)
   (dimensions :initarg :dimensions :reader store-dimensions)
   (schema :initarg :schema :reader store-schema)
   (schema-name :initarg :schema-name :reader store-schema-name)
   (progress-schema :initarg :progress-schema :reader store-progress-schema)
   ;; Recursive because SUPERSEDE and CONDENSE hold it around REMEMBER, so the check that what
   ;; they replace is still current and the writes that replace it are one step.
   (lock :initform (bt:make-recursive-lock "praxeon-memory-db") :reader store-lock)
   ;; :UNKNOWN until the first similarity recall on Postgres reads the extension's version,
   ;; then T when pgvector has iterative index scans (0.8 or later) and NIL otherwise (#482).
   (iterative-scan :initform :unknown :accessor store-iterative-scan))
  (:documentation "Observations in a mnemosyne-backed table, embedded on write. See %WITH-STORE
for how each operation gets its connection."))

;;; --- one connection per operation (#653) ---------------------------------------------
;;;
;;; OVER A POOL, each operation borrows a connection for its extent, and a write on Postgres also
;;; holds the store's lock, taken after the connection, so no writer holds the lock while it waits
;;; for one (the order hyperion/auth-db uses, #371). A write on SQLite holds the database's write
;;; lock instead (below). praxeon/observe writes on a thread of its own, so it
;;; borrows a connection of its own: an app's transaction on its request thread cannot contain
;;; the observer's writes, and the observer's COMMIT cannot end the app's transaction. Before,
;;; with one connection shared, cl-dbi saw the app's transaction only on the app's thread, so
;;; on Postgres the observer's COMMIT committed it and on SQLite its BEGIN was refused (#651).
;;; A store call on the app's own thread, inside its CONN:WITH-CONNECTION on the same pool, uses
;;; that thread's lent connection and is part of the app's transaction.
;;;
;;; OVER ONE CONNECTION, every operation, reads included, holds the store's lock, and the store
;;; is safe only when nothing else uses that connection.
;;;
;;; ON SQLITE every pooled connection waits up to mnemosyne's busy timeout for the database's
;;; write lock (MNEMOSYNE/CONN:*SQLITE-BUSY-TIMEOUT-MS*, 5000 ms by default, set on every
;;; connection mnemosyne opens). The store's own transactions, which read before they write, begin
;;; IMMEDIATE, so they wait for the lock at BEGIN rather than failing at once when they first
;;; write behind another connection's write transaction (the hub's review of #654).
;;;
;;; ON SQLITE OVER A POOL A WRITE TAKES THE DATABASE'S WRITE LOCK, NOT THE STORE'S LOCK. It runs in
;;; a transaction that begins IMMEDIATE, or in a savepoint when its connection already has one open.
;;; A savepoint inside an app's CONN:WITH-TRANSACTION that has not written yet is inside a
;;; transaction that began deferred, so it takes the write lock only at its first write, and if
;;; another connection commits a write in between, that write can fail with SQLITE_BUSY instead
;;; of waiting.
;;; SQLite allows one writer at a time, so that lock serializes the store's writes, in this process
;;; and in others. Holding the store's lock as well made a cycle that only the busy timeout broke
;;; (Copilot's review of train 47): an app's transaction on its own pooled connection keeps the
;;; database's write lock after its first REMEMBER returns; the observer took the store's lock and
;;; waited in BEGIN IMMEDIATE for the app to commit; the app's next REMEMBER waited for the store's
;;; lock. Now the observer waits in BEGIN IMMEDIATE holding nothing the app needs, the app's writes
;;; go on, and the observer begins once the app commits. On Postgres there is no such lock, so the
;;; store's lock is still taken after the connection.
;;;
;;; AN OPERATION INSIDE ANOTHER on the same thread, as SUPERSEDE's REMEMBER, a window's
;;; transaction or an app's :PROMOTE callback inside it, uses the connection already held, so it
;;; stays in the same transaction and does not wait for itself (the hub's ruling on #653).

(defvar *held* '()
  "An alist of (store . connection), one entry for each store whose operation runs on this
thread, so an operation of one store inside an operation of another, and back, reuses each
store's connection (the hub's review of #654).")

(defun store-connection (store)
  "The connection the running operation of STORE holds; over one connection, that connection."
  (cond ((assoc store *held* :test #'eq) (cdr (assoc store *held* :test #'eq)))
        ((conn:poolp (store-source store))
         (error "praxeon/memory-db: no connection is held; run the operation inside %WITH-STORE"))
        (t (store-source store))))

(defun %call-with-write-lock (connection function)
  "FUNCTION in a transaction on CONNECTION that begins IMMEDIATE, so it holds SQLite's write lock,
or in a savepoint when CONNECTION already has a transaction open on this thread. When that
transaction began deferred and has not written yet, the savepoint takes the write lock only at
its first write, which can fail with SQLITE_BUSY instead of waiting if another connection
commits a write in between."
  (conn:with-transaction (connection :immediate t) (funcall function)))

(defun %call-with-store (store function exclusive)
  (let ((source (store-source store)))
    (cond ((assoc store *held* :test #'eq)
           (cond ((not exclusive) (funcall function))
                 ((and (conn:poolp source) (eq (store-dialect store) :sqlite))
                  (%call-with-write-lock (store-connection store) function))
                 (t (bt:with-recursive-lock-held ((store-lock store)) (funcall function)))))
          ((conn:poolp source)
           ;; CONNECTION FIRST, THEN THE LOCK (the hub's ruling on #653).
           (conn:with-connection (c source)
             (let ((*held* (acons store c *held*)))
               (cond ((not exclusive) (funcall function))
                     ((eq (store-dialect store) :sqlite) (%call-with-write-lock c function))
                     (t (bt:with-recursive-lock-held ((store-lock store)) (funcall function)))))))
          (t
           (bt:with-recursive-lock-held ((store-lock store))
             (let ((*held* (acons store source *held*)))
               (funcall function)))))))

(defmacro %with-store ((store &key exclusive) &body body)
  "Run BODY with a connection held for STORE (#653): borrowed from its pool for BODY's extent, or
its one connection. EXCLUSIVE, for a write, also holds the store's lock, taken after the
connection, except on SQLite over a pool, where it holds the database's write lock instead; over
one connection the store's lock is always held. Inside another operation of STORE on this thread,
the connection already held is used."
  `(%call-with-store ,store (lambda () ,@body) ,exclusive))

(defun make-db-memory-store (connection &key embedder (table *table*) (dialect :postgres)
                                          ensure)
  "A store over CONNECTION: an open mnemosyne connection, or a mnemosyne pool (#653).
EMBEDDER is an LLM:EMBEDDING-PROVIDER and decides the width.

A POOL IS WHAT AN APP THAT ALSO USES THE DATABASE PASSES, usually the pool it gives
HYPERION/DB-CONNECTION:WRAP-CONNECTION. Over one connection nothing else may use it: an app that
opens a transaction on it while praxeon/observe writes has that transaction committed by the
observer on Postgres, and the observer's writes refused on SQLite (#651).

ON SQLITE every connection the pool opens waits up to mnemosyne's busy timeout for the
database's write lock: MNEMOSYNE/CONN:*SQLITE-BUSY-TIMEOUT-MS*, 5000 ms by default. The store's
own transactions begin IMMEDIATE, so they wait at BEGIN (#653).

EMBEDDER IS INJECTED, NOT RESOLVED HERE. `make-embedding-provider-from-env' reads
`*provider-role*', and #158 records that resolving across a thread boundary falls through to
the shared level without erroring -- the wrong model, quietly. Resolve it where the role is
bound and hand it in; then no path through this store can resolve one."
  (check-type table string)
  (unless embedder
    (error "praxeon/memory-db: an embedder is required -- the column's width comes from it"))
  (unless (member dialect '(:postgres :sqlite))
    (error "praxeon/memory-db: :dialect is :postgres or :sqlite, not ~S" dialect))
  (let* ((dimensions (llm:embedding-dimensions embedder))
         ;; The dialect is in the name because the schema differs by dialect: a Postgres and a
         ;; SQLite store over tables of the same name must not replace each other's schema.
         (name (intern (format nil "~:@(~A~)-~A" table dialect) '#:praxeon/memory-db))
         (sch (schema:register-schema
               (schema:make-schema name table (%schema-fields dimensions dialect))))
         (progress (schema:register-schema
                    (schema:make-schema (intern (format nil "~:@(~A~)-PROGRESS-~A" table dialect) '#:praxeon/memory-db)
                                        (%progress-table table) +progress-fields+)))
         (store (make-instance 'db-memory-store
                               :source connection :dialect dialect :table table
                               :embedder embedder :dimensions dimensions
                               :schema sch :schema-name name :progress-schema progress)))
    (when ensure (ensure-schema store))
    store))

(defun store-ddl (store)
  "Every statement this store's table needs, in order. Returns a list of SQL strings."
  (let ((table (store-table store)))
    (append
     ;; No CREATE EXTENSION here (#138). The extension is a deployment fact, and on a managed
     ;; Postgres the application's role usually cannot create it. ENSURE-SCHEMA checks that it
     ;; is present instead; see CHECK-VECTOR-EXTENSION.
     (list (schema:schema-ddl (store-schema store) :dialect (store-dialect store))
           (schema:schema-ddl (store-progress-schema store) :dialect (store-dialect store)))
     ;; THE INDEX IS BUILT FOR THE OPERATOR THIS STORE QUERIES WITH. `<=>' is cosine, so
     ;; vector_cosine_ops. An index built for a different operator is not an error and not
     ;; slow-and-obvious -- it is correct rows and a sequential scan (pre-publication issue 258).
     (when (eq (store-dialect store) :postgres)
       (list (ddl:ddl (list :create-index
                            :name (intern (string-upcase
                                           (format nil "~A_embedding_idx" table)) :keyword)
                            :on (intern (string-upcase table) :keyword)
                            :columns '(:embedding)
                            :using :hnsw
                            :opclass :vector_cosine_ops)
                      :dialect (store-dialect store))
             ;; A SUBJECT'S OWN ROWS HAVE AN INDEX OF THEIR OWN (#482). An HNSW scan applies the
             ;; WHERE clause to the nearest rows of the whole table, so when a subject's current
             ;; rows in its scope are a small part of the table, the scan can end with fewer than
             ;; LIMIT of them, or none. With this index the planner reads the subject's rows and
             ;; ranks them exactly when they are few, which is the case where the HNSW scan comes
             ;; up short. It is on SUBJECT alone, not on THREAD too, because this statement runs
             ;; before ENSURE-SCHEMA adds THREAD to a table made before #317.
             (ddl:ddl (list :create-index
                            :name (intern (string-upcase
                                           (format nil "~A_subject_idx" table)) :keyword)
                            :on (intern (string-upcase table) :keyword)
                            :columns '(:subject))
                      :dialect (store-dialect store)))))))

(defun check-vector-extension (connection)
  "Signal PRAXEON/CONDITIONS:VECTOR-EXTENSION-MISSING unless the `vector' extension is
installed in CONNECTION's database. Reads pg_extension and never creates it (#138)."
  (unless (mig:extension-present-p connection "vector")
    (error 'praxeon/conditions:vector-extension-missing
           :database (param:row-value (first (conn:query connection
                                                         "SELECT current_database() AS db"))
                                      :db))))

(defparameter +added-columns+ '((:thread . :string) (:source_through . :integer) (:condensed_from . :text)
                                (:untrusted . :boolean))
  "Columns added after a table may already exist, with their schema field types: the thread scope,
the window's last turn, the ids an observation was condensed from, and whether it came from
untrusted content (#317). ENSURE-SCHEMA adds each one a table lacks.")

(defun %add-column-sql (store name type)
  "The ALTER TABLE statement adding column NAME of field TYPE to STORE's table, in mnemosyne's
own types for the dialect, so a migrated column matches what a new table gets (on SQLite an
:integer is INTEGER; mnemosyne's introspection reports anything else as drift). On Postgres it
says ADD COLUMN IF NOT EXISTS, which needs no catalogue query and cannot race another process
starting at the same moment."
  (let ((sql (ddl:ddl (list :alter-table (intern (string-upcase (store-table store)) :keyword)
                            (list :add-column name type))
                      :dialect (string-downcase (symbol-name (store-dialect store))))))
    (if (eq (store-dialect store) :postgres)
        (let ((at (search "ADD COLUMN " sql)))
          (concatenate 'string (subseq sql 0 (+ at 11)) "IF NOT EXISTS " (subseq sql (+ at 11))))
        sql)))

(defun %sqlite-columns (store)
  "The lowercased names of the columns STORE's SQLite table has."
  (mapcar (lambda (row) (string-downcase (param:row-value row :name)))
          (conn:query (store-connection store) (format nil "PRAGMA table_info(~A)" (store-table store)))))

(defun %has-column-p (store column)
  "Whether STORE's table exists and has COLUMN (a lowercase name)."
  (if (eq (store-dialect store) :sqlite)
      (and (member column (%sqlite-columns store) :test #'string=) t)
      (and (conn:query (store-connection store)
                       "SELECT 1 AS one FROM information_schema.columns WHERE table_schema = current_schema() AND table_name = ? AND column_name = ?"
                       (string-downcase (store-table store)) column)
           t)))

(defun ensure-schema (store &key legacy-untrusted)
  "Create the table, its index and the observer's progress table (#317) if they are not there,
and add the columns +ADDED-COLUMNS+ names to a table made before them. Returns STORE. On Postgres the `vector' extension must
already be installed; see CHECK-VECTOR-EXTENSION. On SQLite, embeddings still in the text form are
re-encoded as single floats (#425).

LEGACY-UNTRUSTED, for a table made before observations recorded whether they came from untrusted
content: when this call is the one that adds the UNTRUSTED column, every thread observation
already in the table is marked untrusted, since nothing recorded which of them were. Facts about
the subject (THREAD NULL) are left as they are. Without it, those rows read as trusted. It does
nothing once the column exists, so later calls cannot mark new trusted rows (#906's review).

EVERY READ NEEDS THOSE COLUMNS, not only a thread's: a read of the subject's facts selects them
and filters on THREAD IS NULL. So an app must run this at start, or add the columns in its own
migration, before it reads from a table made before #317."
  (%with-store (store :exclusive t)
    (when (eq (store-dialect store) :postgres)
      (check-vector-extension (store-connection store)))
    (let ((backfill (and legacy-untrusted (not (%has-column-p store "untrusted")))))
      (dolist (statement (store-ddl store))
        (conn:exec (store-connection store) statement))
      (let ((have (and (eq (store-dialect store) :sqlite) (%sqlite-columns store))))
        (loop for (name . type) in +added-columns+
              unless (member (string-downcase (symbol-name name)) have :test #'string=)
                ;; Postgres answers an existing column with a notice, which the driver signals as
                ;; a warning; it is the expected case on every start after the first.
                do (handler-bind ((warning #'muffle-warning))
                     (handler-case (conn:exec (store-connection store)
                                              (%add-column-sql store name type))
                       ;; ON SQLITE, ANOTHER PROCESS MAY ADD THE COLUMN between the read of the
                       ;; columns above and this statement; SQLite has no IF NOT EXISTS for it. A
                       ;; failure is accepted only when the column is there afterwards.
                       (error (e)
                         (unless (and (eq (store-dialect store) :sqlite)
                                      (member (string-downcase (symbol-name name))
                                              (%sqlite-columns store) :test #'string=))
                           (error e)))))))
        ;; THE BACK-FILL, only on the call that added the column (LEGACY-UNTRUSTED above).
        (when backfill
          (q:run (store-connection store)
                 (list :update (store-table store) :set (list :untrusted t)
                       :where (list :is-not-null :thread))
                 :dialect (store-dialect store)))))
  ;; OUTSIDE THE EXCLUSIVE BLOCK: on SQLite over a pool that block is one IMMEDIATE transaction,
  ;; and the re-encode commits batch by batch so the write lock is never held for the whole table
  ;; (#425's review). A non-exclusive hold borrows a connection and opens no transaction.
  (when (eq (store-dialect store) :sqlite)
    (%with-store (store) (%reencode-sqlite-embeddings store)))
  store)

(defun %reencode-sqlite-embeddings (store)
  "Rewrite STORE's embeddings that are still text into BLOBs of single floats (#425),
idempotently, one transaction per batch so SQLite's write lock is held for one batch at a time:
see MNEMOSYNE/MIGRATE:REWRITE-SQLITE-TEXT-VALUES. A store half re-encoded when a process stopped
opens as before, because RECALL-SIMILAR reads both forms, and the next ENSURE-SCHEMA finishes the
job."
  (multiple-value-bind (rewritten left)
      (mig:rewrite-sqlite-text-values (store-connection store) (store-table store) "id" "embedding"
                                      #'llm:vector-text-octets)
    (when (plusp (+ rewritten left))
      (log:info "praxeon/memory-db: SQLite embeddings re-encoded from text to single floats"
                :table (store-table store) :rewritten rewritten :left left))))

;;; --- rows <-> observations ---------------------------------------------------

;;; The local case-insensitive reader that lived here is now MNEMOSYNE/PARAM:ROW-VALUE
;;; (pre-publication issue 489) -- this store's `%row-get' was the fourth independent copy of it, and the defect
;;; it was written for was found HERE: GETF missed every column because the driver interns
;;; keys lowercase, every column read back as its default, and every count assertion passed.
;;;
;;; The shared one SIGNALS on a key that matches nothing, where this returned NIL. That is
;;; the behaviour worth having and it is safe here: every key below is a column this store's
;;; own schema declares, and +COLUMNS+ selects all of them. A miss would mean the table is
;;; not the one this store made -- which is worth a condition rather than an observation
;;; silently restored with an empty subject.

(defun %row->observation (row)
  (mem::%make-observation
   :id (or (param:row-value row :id) "")
   :subject (or (param:row-value row :subject) "")
   :content (or (param:row-value row :content) "")
   :kind (let ((k (param:row-value row :kind)))
           (if (and k (plusp (length k))) (intern (string-upcase k) :keyword) :observation))
   :value (or (param:row-value row :value) 1)
   :tokens (or (param:row-value row :tokens) 0)
   :valid-from (or (param:row-value row :valid_from) 0)
   :recorded-at (or (param:row-value row :recorded_at) 0)
   :supersedes (param:row-value row :supersedes)
   :superseded-by (param:row-value row :superseded_by)
   :superseded-at (param:row-value row :superseded_at)
   ;; READ BACK FROM THE COLUMNS, never reconstructed from the content. #138's hard rule:
   ;; "the traceable provenance is never reconstructed from the rendered text" -- a citation
   ;; parsed back out of prose is a guess about what the model was told, not a record of
   ;; what was stored.
   :thread (let ((th (param:row-value row :thread))) (and (stringp th) th))
   :condensed-from (let ((ids (param:row-value row :condensed_from)))
                     (and (stringp ids) (plusp (length ids)) (uiop:split-string ids :separator ",")))
   :provenance (mem:make-provenance (or (param:row-value row :source_conversation) "")
                                    (or (param:row-value row :source_turn) 0)
                                    :at (param:row-value row :source_at)
                                    :through (param:row-value row :source_through)
                                    ;; Postgres returns T or NIL, SQLite 1, 0 or NIL.
                                    :untrusted (let ((u (param:row-value row :untrusted)))
                                                 (and u (not (eql u 0)) t)))))

(defparameter +columns+
  '(:id :subject :content :kind :value :tokens :valid_from :recorded_at
    :supersedes :superseded_by :superseded_at
    :source_conversation :source_turn :source_at :thread :source_through :condensed_from
    :untrusted)
  "What a read selects. NOT the embedding: it is large, it is never shown to anyone, and
selecting it would pull a megabyte of floats through every recall to be discarded.")

(defun %vector-text (store vector &key (field :embedding))
  "VECTOR as STORE's embedding column takes it: on Postgres the text form pgvector accepts,
through mnemosyne's own cast. On SQLite, where the column has no vector type and a cast would
take any value, a BLOB of single floats, PRAXEON/LLM:VECTOR-OCTETS, which does the width check
instead (#425).

THE QUERY VECTOR IS CAST LIKE A STORED ONE, on purpose. Casting is where a wrong width is
refused, and a search argument of the wrong width is the same misconfiguration as a stored
row of the wrong width -- it should not reach the database to be refused there in the
language of columns."
  (when (eq (store-dialect store) :sqlite)
    (return-from %vector-text (llm:vector-octets vector (store-dimensions store))))
  (let ((changeset (cs:cast (store-schema-name store) (list field vector) (list field))))
    (unless (cs:changeset-valid-p changeset)
      (error 'praxeon/conditions:deliberation-failure
             :detail (format nil "embedding rejected by cast: ~S" (cs:changeset-errors changeset))))
    (cs:get-change changeset field)))

;;; --- the protocol ------------------------------------------------------------

(defun %now () (get-universal-time))

(defvar *prepared* '()
  "An alist of (STORE . TABLE), each TABLE a hash table from content to the embedding STORE's
embedder computed for it before the store's lock was taken: by CALL-WITH-STORE-TRANSACTION for
the REMEMBERs and SUPERSEDEs inside the transaction (the hub's review of #645), and by SUPERSEDE
for the REMEMBER it calls under the lock. The embedding model is a network call, and a request's
read waits for the lock (#462's third review: 997 ms behind a 1 s embedder).

AN EMBEDDING IS USED ONLY BY THE STORE THAT PREPARED IT. Inside store A's transaction, a REMEMBER
on store B of the same text embeds it with B's embedder: A's vector comes from another model, and
may have another width (Copilot's review of train 47).")

(defun %prepared-embedding (store content)
  "The embedding of CONTENT that STORE's embedder computed earlier in this dynamic extent, or NIL."
  (loop for (owner . table) in *prepared*
        when (eq owner store)
          do (let ((embedding (gethash content table)))
               (when embedding (return embedding)))))

(defun %prepare (store contents)
  "*PREPARED* with an entry for STORE holding the embeddings of CONTENTS, computed in one call to
STORE's embedder, except those already prepared for STORE."
  (let ((missing (remove-if (lambda (c) (%prepared-embedding store c))
                            (remove-duplicates contents :test #'string=))))
    (if (null missing)
        *prepared*
        (let ((table (make-hash-table :test #'equal)))
          (loop for content in missing
                for embedding in (llm:embed-documents (store-embedder store) missing)
                do (setf (gethash content table) embedding))
          (acons store table *prepared*)))))

(defmethod mem:remember ((store db-memory-store) subject content
                         &key provenance (kind :observation) (value 1) tokens valid-from thread)
  (mem:check-provenance provenance "remember" subject)
  (let* ((id (format nil "obs-~36R-~36R" (get-universal-time) (random (expt 2 32))))
         (now (%now))
         (embedding (or (%prepared-embedding store content)
                        (first (llm:embed-documents (store-embedder store) (list content)))))
         (observation (mem::%make-observation
                       :id id :subject subject :content content :kind kind :value value
                       :tokens (or tokens (max 1 (ceiling (length content) 4)))
                       :valid-from (or valid-from now) :recorded-at now
                       :thread thread :provenance provenance)))
    (%with-store (store :exclusive t)
      ;; AN UNRECORDED SOURCE TIME IS OMITTED, NOT CAST. `cast' refuses NIL for an integer
      ;; field -- correctly, because NIL is not an integer -- and the tempting fixes are
      ;; both wrong: coercing it to 0 invents a time, and widening the column's type to
      ;; accept NIL would make every integer field in the tree accept a non-integer. A field
      ;; simply absent from the params is absent from the INSERT, so the column is NULL
      ;; because nothing was written to it. That is the same distinction the value carries
      ;; in Lisp, kept intact through the write rather than restored afterwards.
      (let* ((at (mem:provenance-at provenance))
             (through (mem:provenance-through provenance))
             (changeset (cs:cast (store-schema-name store)
                                 (append
                                  (list :id id :subject subject :content content
                                        :kind (string-downcase (symbol-name kind))
                                        :value (float value 1.0d0)
                                        :tokens (mem:observation-tokens observation)
                                        :valid_from (mem:observation-valid-from observation)
                                        :recorded_at now
                                        :source_conversation (mem:provenance-conversation provenance)
                                        :source_turn (mem:provenance-turn provenance)
                                        :embedding (if (eq (store-dialect store) :sqlite)
                                                       (%vector-text store embedding)
                                                       embedding))
                                  (when at (list :source_at at))
                                  (when through (list :source_through through))
                                  (when thread (list :thread thread))
                                  ;; Written only when true, as THREAD and SOURCE_THROUGH are only
                                  ;; when present; an absent value is NULL, which reads as false.
                                  (when (mem:provenance-untrusted provenance) (list :untrusted t)))
                                 (append
                                  '(:id :subject :content :kind :value :tokens
                                    :valid_from :recorded_at :embedding
                                    :source_conversation :source_turn)
                                  (when at '(:source_at))
                                  (when through '(:source_through))
                                  (when thread '(:thread))
                                  (when (mem:provenance-untrusted provenance) '(:untrusted))))))
        (cs:insert! changeset (store-connection store) :dialect (store-dialect store))))
    observation))

(defmethod mem:supersede ((store db-memory-store) observation content
                          &key provenance kind value tokens valid-from)
  (mem:check-provenance provenance "supersede" (mem:observation-subject observation))
  ;; THE CHECK AND THE WRITES ARE ONE STEP (#462's second review). Under the store's lock no
  ;; other thread of this process can supersede OBSERVATION between the check and the update,
  ;; and in one transaction a failure part-way through, or a thread ended by STOP-OBSERVER,
  ;; leaves neither the replacement nor a half-made link behind. Another process is held off
  ;; by the UPDATE itself, which only changes a row that is still current and must change one.
  ;; The embedding is computed first, outside the lock, unless this store prepared it already, as
  ;; a window's transaction does for a correction (Copilot's review of train 47).
  (let ((*prepared* (%prepare store (list content))))
    (%with-store (store :exclusive t)
      (conn:with-transaction ((store-connection store) :immediate t)
        (let ((row (first (q:fetch (store-connection store)
                                   (list :select '(:superseded_by)
                                         :from (list (store-table store))
                                         :where (list := :id (mem:observation-id observation)))
                                   :dialect (store-dialect store)))))
          (unless row
            (error 'praxeon/conditions:praxeon-error
                   :detail (format nil "cannot supersede ~A: it is not in this store" (mem:observation-id observation))))
          (when (param:row-value row :superseded_by)
            (error 'praxeon/conditions:praxeon-error
                   :detail (format nil "~A was already superseded by ~A" (mem:observation-id observation)
                                   (param:row-value row :superseded_by)))))
        (let ((replacement (mem:remember store (mem:observation-subject observation) content
                                         :thread (mem:observation-thread observation)
                                         :provenance provenance
                                         :kind (or kind (mem:observation-kind observation))
                                         :value (or value (mem:observation-value observation))
                                         :tokens tokens :valid-from valid-from)))
          (unless (eql 1 (q:run (store-connection store)
                                (list :update (store-table store)
                                      :set (list :superseded_by (mem:observation-id replacement)
                                                 :superseded_at (mem:observation-recorded-at replacement))
                                      :where (list :and (list := :id (mem:observation-id observation))
                                                   (list :is-null :superseded_by)))
                                :dialect (store-dialect store)))
            (error 'praxeon/conditions:praxeon-error
                   :detail (format nil "~A was superseded by another process meanwhile" (mem:observation-id observation))))
          (q:run (store-connection store)
                 (list :update (store-table store)
                       :set (list :supersedes (mem:observation-id observation))
                       :where (list := :id (mem:observation-id replacement)))
                 :dialect (store-dialect store))
          (setf (mem:observation-superseded-by observation) (mem:observation-id replacement)
                (mem:observation-superseded-at observation) (mem:observation-recorded-at replacement)
                (mem:observation-supersedes replacement) (mem:observation-id observation))
          replacement)))))

(defmethod mem:condense ((store db-memory-store) sources content
                         &key provenance kind value tokens valid-from)
  (mem:check-provenance provenance "condense")
  (when (null sources)
    (error 'praxeon/conditions:praxeon-error :detail "nothing to condense"))
  (mem::%check-distinct-sources sources)
  ;; THE CHECK AND THE WRITES ARE ONE STEP, as in SUPERSEDE. The operation holds the store's
  ;; connection and, for a write, its lock or SQLite's write lock (%WITH-STORE, #653), so no other
  ;; thread of this process can supersede a source between the check and the update, and in one
  ;; transaction, begun IMMEDIATE, a failure part-way through leaves neither the new row nor a
  ;; superseded source behind. Each UPDATE changes a source only while it is still current and
  ;; must change one, which holds off another process. The embedding is computed first, outside
  ;; the lock, as SUPERSEDE's is.
  (let ((*prepared* (%prepare store (list content))))
  (%with-store (store :exclusive t)
    (conn:with-transaction ((store-connection store) :immediate t)
      (let* ((first (first sources))
             (held (mem:observations-of store (mem:observation-subject first)
                                        :thread (mem:observation-thread first))))
        ;; The same refusals as the in-memory store: every source current, here, in one scope.
        (dolist (o sources)
          (unless (find (mem:observation-id o) held :key #'mem:observation-id :test #'string=)
            (error 'praxeon/conditions:praxeon-error
                   :detail (format nil "cannot condense ~A: it is not a current observation in this scope"
                                   (mem:observation-id o)))))
        (let ((new (mem:remember store (mem:observation-subject first) content
                                 :thread (mem:observation-thread first)
                                 :provenance (mem:inherit-taint provenance sources)
                                 :kind (or kind (mem:condensed-kind sources))
                                 :value (or value (mem:condensed-value sources))
                                 :tokens tokens :valid-from valid-from))
              (ids (mapcar #'mem:observation-id sources)))
          (dolist (id ids)
            (unless (eql 1 (q:run (store-connection store)
                                  (list :update (store-table store)
                                        :set (list :superseded_by (mem:observation-id new)
                                                   :superseded_at (mem:observation-recorded-at new))
                                        :where (list :and (list := :id id) (list :is-null :superseded_by)))
                                  :dialect (store-dialect store)))
              (error 'praxeon/conditions:praxeon-error
                     :detail (format nil "cannot condense ~A: it was superseded by another process meanwhile" id))))
          (q:run (store-connection store)
                 (list :update (store-table store)
                       :set (list :condensed_from (format nil "~{~A~^,~}" ids))
                       :where (list := :id (mem:observation-id new)))
                 :dialect (store-dialect store))
          (setf (mem:observation-condensed-from new) ids)
          (dolist (o sources)
            (setf (mem:observation-superseded-by o) (mem:observation-id new)
                  (mem:observation-superseded-at o) (mem:observation-recorded-at new)))
          new))))))

(defun %where-current (subject as-of include-superseded &optional thread)
  "The WHERE clause for a subject's observations in the scope THREAD names: NIL for facts about
the subject, a thread's id for that thread, :ALL for both.

AS-OF answers what the store believed then: recorded by then, and superseded only if the
supersession had happened by then. A row superseded LATER was still current at that time,
which is the whole point of keeping the old one."
  (let ((clauses (list (list := :subject subject))))
    (cond ((eq thread :all))
          ((null thread) (push (list :is-null :thread) clauses))
          (t (push (list := :thread thread) clauses)))
    (when as-of
      (push (list :<= :recorded_at as-of) clauses))
    (unless include-superseded
      (push (if as-of
                (list :or (list :is-null :superseded_by) (list :> :superseded_at as-of))
                (list :is-null :superseded_by))
            clauses))
    (if (rest clauses) (cons :and (nreverse clauses)) (first clauses))))

(defmethod mem:observations-of ((store db-memory-store) subject &key as-of include-superseded thread)
  (%with-store (store)
    (mapcar #'%row->observation
            (q:fetch (store-connection store)
                     (list :select +columns+
                           :from (list (store-table store))
                           :where (%where-current subject as-of include-superseded thread)
                           :order-by '(:recorded_at))
                     :dialect (store-dialect store)))))

(defun %rank-as-value (observations)
  "OBSERVATIONS, nearest first, with VALUE set from rank. Returns them.

WHY THE RANK HAS TO BE CARRIED. The database ranks by distance; `ctx:assemble' then selects
what fits the budget BY VALUE and emits chronologically. Left alone, those two steps
disagree: the ranking is computed, discarded, and the budget keeps whichever rows happened
to carry a high value -- so a distant observation can displace the nearest one, and the
result still looks like a plausible answer. Found by a test asserting the nearest came back,
which it did not.

So proximity becomes the value the budget selects on. The EMITTED order stays chronological,
the same as RECALL, because that is a presentation choice and a prompt reads better in time
order; what proximity decides is WHICH observations are there at all."
  (let ((n (length observations)))
    (loop for o in observations
          for rank from 0
          do (setf (mem:observation-value o) (- n rank)))
    observations))

(defun %assemble (observations budget kind)
  "OBSERVATIONS through the same budgeted assembly the in-memory store uses.

Memory competes for prompt space on the same terms as everything else rather than on terms
of its own -- which is why this is ctx:assemble and not a LIMIT."
  (let ((wanted (if kind
                    (remove-if-not (lambda (o) (eq (mem:observation-kind o) kind)) observations)
                    observations))
        (context (ctx:make-context :budget budget)))
    (dolist (o wanted)
      ;; THE SHARED CONSTRUCTOR (#150), not a second copy. This store had its own inline
      ;; version of the same five fields; a citation added to one and not the other is
      ;; exactly the drift that produces a store whose items can be cited and another
      ;; whose cannot, for no reason a caller could predict.
      (ctx:add-item context (mem:observation->ctx-item o)))
    (ctx:assemble context)))

(defmethod mem:recall ((store db-memory-store) subject &key (budget 1000) kind as-of thread)
  (%assemble (mem:observations-of store subject :as-of as-of :thread thread) budget kind))

;;; --- complete HNSW scans (#482) --------------------------------------------------

(defun %iterative-scan-p (store)
  "Whether STORE's Postgres has pgvector's iterative index scans, which came in 0.8. Read from
pg_extension once per store."
  (when (eq (store-iterative-scan store) :unknown)
    (setf (store-iterative-scan store)
          (let* ((row (first (conn:query (store-connection store)
                                         "SELECT extversion FROM pg_extension WHERE extname = 'vector'")))
                 (version (and row (param:row-value row :extversion)))
                 (parts (and version (mapcar (lambda (p) (or (parse-integer p :junk-allowed t) 0))
                                             (uiop:split-string version :separator ".")))))
            (and parts (or (> (first parts) 0) (>= (or (second parts) 0) 8))))))
  (store-iterative-scan store))

(defun %call-with-local-settings (store settings thunk)
  "Call THUNK with each (NAME . VALUE) of SETTINGS set for the current transaction, and each put
back as it was afterwards. Must run inside a transaction.

PUT BACK, NOT LEFT TO THE TRANSACTION'S END (#625's review). Inside the app's own
CONN:WITH-TRANSACTION the store's transaction is a savepoint, and a local setting made in a
released savepoint lasts until the app's transaction ends, so every later query of the app's
would run with it. On a normal exit a failed restore is signalled; on a non-local exit it is
ignored, because the transaction or savepoint is then rolled back, which undoes the settings. A
setting that did not exist before, as pgvector's do not until the library is loaded, is put back
to its default."
  (let* ((c (store-connection store))
         (old (mapcar (lambda (setting)
                        (cons (car setting)
                              (param:row-value
                               (first (conn:query c "SELECT current_setting(?, true) AS v"
                                                  (car setting)))
                               :v)))
                      settings))
         (finished nil))
    (flet ((restore ()
             (dolist (o old)
               (if (cdr o)
                   (conn:query c "SELECT set_config(?, ?, true) AS v" (car o) (cdr o))
                   ;; A SETTING THAT DID NOT EXIST BEFORE (#625's review): on a connection that has
                   ;; not loaded pgvector yet, hnsw.iterative_scan reads as NULL, and the query
                   ;; loads the library, which makes it an enum that refuses "". Its default is
                   ;; what the connection had. The names are this file's constants.
                   (conn:exec c (format nil "SET LOCAL ~A TO DEFAULT" (car o)))))))
      (dolist (setting settings)
        (conn:query c "SELECT set_config(?, ?, true) AS v" (car setting) (cdr setting)))
      (unwind-protect (multiple-value-prog1 (funcall thunk) (setf finished t))
        (if finished (restore) (ignore-errors (restore)))))))

(defmacro %with-complete-hnsw-scan ((store) &body body)
  "Run BODY, a similarity query on STORE's Postgres, so that an HNSW index scan keeps going until
it has LIMIT rows that pass the WHERE clause (#482).

WHY. pgvector's HNSW scan collects the nearest HNSW.EF_SEARCH rows of the whole table (40 by
default) and only then applies the WHERE clause. Measured on pgvector 0.8.6 with 16 dimensions:
one subject with 20,050 current rows and :LIMIT 100 got 40 rows back; with the index used for a
subject holding 50 of 20,051 rows, or 50 current rows beside 20,000 superseded ones, it got none.
HNSW.ITERATIVE_SCAN = strict_order makes the scan go on past EF_SEARCH, keeping the order exact,
and the same three cases then return 100, 20 and 20.

IT IS NOT EXACT IN EVERY CASE. An iterative scan stops after HNSW.MAX_SCAN_TUPLES rows (20,000 by
default) or at its memory limit, so a subject holding 50 of 100,051 rows still came back with 10
when the index was forced. %POSTGRES-NEAREST runs the query again without index scans when the
result is short, which is exact.

The setting is made for a transaction this opens, or for a savepoint inside the app's own
CONN:WITH-TRANSACTION, and put back as it was after BODY (%CALL-WITH-LOCAL-SETTINGS). On pgvector
before 0.8 there is no iterative scan and BODY runs as it is. From pgvector 1.0, strict_order is
the default (#1488), so the setting changes nothing unless the connection's default is another
value, as after ALTER DATABASE ... SET hnsw.iterative_scan = off."
  (let ((s (gensym "STORE")))
    `(let ((,s ,store))
       (if (%iterative-scan-p ,s)
           (conn:with-transaction ((store-connection ,s))
             (%call-with-local-settings ,s '(("hnsw.iterative_scan" . "strict_order"))
                                        (lambda () ,@body)))
           (progn ,@body)))))

(defmethod mem:recall-similar ((store db-memory-store) subject embedding
                               &key (budget 1000) kind as-of (limit 20) thread)
  "Nearest by COSINE distance, then budgeted.

TWO STAGES, AND THE ORDER MATTERS. The database ranks by distance and takes LIMIT rows,
because that is the part an index can serve; the budget is applied afterwards in the same
assembly every other context source uses. Budgeting first would mean fetching everything to
throw most of it away, and ranking in Lisp would mean the index served nothing.

ONE SCOPE: THREAD :ALL is refused, as RECALL refuses it, since a recall builds a prompt (#317)."
  (when (eq thread :all)
    (error 'praxeon/conditions:praxeon-error
           :detail "recall-similar takes one scope: NIL for the subject's facts, or a thread's id; :all is for observations-of"))
  (let ((rows (if (eq (store-dialect store) :sqlite)
                  (%sqlite-nearest store subject embedding as-of limit thread)
                  (%postgres-nearest store subject embedding as-of limit thread))))
    (%assemble (%rank-as-value (mapcar #'%row->observation rows)) budget kind)))

(defun %postgres-nearest (store subject embedding as-of limit thread)
  "RECALL-SIMILAR's ranking on Postgres: the LIMIT current observations of SUBJECT in THREAD's
scope nearest EMBEDDING by cosine distance, nearest first.

FIRST AS THE INDEX ALLOWS, THEN EXACTLY WHEN THAT CAME UP SHORT (#482). The query runs with an
iterative HNSW scan (%WITH-COMPLETE-HNSW-SCAN). That scan still stops at HNSW.MAX_SCAN_TUPLES or
its memory limit, so when it returns fewer than LIMIT rows, the query runs again with index
scans turned off, and sequential and bitmap scans on, for its transaction. HNSW cannot serve it
then, because pgvector's index has no bitmap scan, and the planner reads the subject's rows
through the subject index's bitmap scan, or the table, and ranks every one. A subject with fewer
than LIMIT observations in scope pays for that second query on every recall; it reads only the
subject's rows."
  (flet ((nearest ()
           (q:fetch (store-connection store)
                    (list :select +columns+
                          :from (list (store-table store))
                          :where (%where-current subject as-of nil thread)
                          :order-by (list (list (list :<=> :embedding (%vector-text store embedding))))
                          :limit limit)
                    :dialect (store-dialect store))))
    (%with-store (store)
      (let ((rows (%with-complete-hnsw-scan (store) (nearest))))
        (if (< (length rows) limit)
            (conn:with-transaction ((store-connection store))
              ;; Sequential and bitmap scans are turned on as well as index scans off, so that the
              ;; session's own planner settings cannot leave the HNSW scan as the only plan left:
              ;; with sequential scans off too, the planner chose it anyway on macOS and Windows CI
              ;; and returned 1 row of 20 (#625's first CI run).
              (%call-with-local-settings store '(("enable_indexscan" . "off")
                                                 ("enable_seqscan" . "on")
                                                 ("enable_bitmapscan" . "on"))
                                         #'nearest))
            rows)))))

(defun %sqlite-nearest (store subject embedding as-of limit &optional thread)
  "RECALL-SIMILAR's ranking on SQLite (#425): the subject's current observations, read one at a
time with their embeddings, the LIMIT nearest EMBEDDING by cosine distance kept as the scan goes,
nearest first, ties by id. The query vector is checked for width as a stored one is. An
observation with no embedding sorts after every other, as NULL does in Postgres's ascending ORDER
BY. REMEMBER always writes one, so that case needs a row written some other way. An embedding
still in the text form of a store written before #425's re-encode is read too. One of another
width than the query, or one that cannot be read, is left out and counted in a warning."
  (let* ((query (llm:stored-vector (%vector-text store embedding)))
         (buffer (make-array (length query) :element-type 'double-float))
         (nearest (llm:make-nearest limit))
         (skipped 0))
    (%with-store (store)
      (q:map-fetch (store-connection store)
                   (lambda (row)
                     (let ((stored (param:row-value row :embedding)))
                       (if (null stored)
                           (llm:nearest-offer nearest most-positive-double-float (param:row-value row :id) row)
                           ;; A row of another width (an embedder changed), malformed, or with a
                           ;; distance that is not finite is skipped and counted, in either form,
                           ;; not compared over a shorter length or allowed to fail the recall
                           ;; (#425's review).
                           (let ((d (llm:stored-distance query stored buffer)))
                             (if d
                                 (llm:nearest-offer nearest d (param:row-value row :id) row)
                                 (incf skipped))))))
                   (list :select (append +columns+ '(:embedding))
                         :from (list (store-table store))
                         :where (%where-current subject as-of nil thread))
                   :dialect :sqlite))
    (when (plusp skipped)
      (log:warn "praxeon/memory-db: observations whose stored embedding could not be compared were left out"
                :table (store-table store) :skipped skipped))
    (mapcar #'cdr (llm:nearest-items nearest))))

(defmethod mem:forget ((store db-memory-store) observation)
  (%with-store (store :exclusive t)
    ;; THE UNLINK AND THE DELETE ARE ONE TRANSACTION (Copilot's review of train 47), or a savepoint
    ;; inside one already open. A pooled read takes no lock, and between the two statements it
    ;; would see the predecessor and its replacement both current, which is true neither before
    ;; nor after FORGET.
    (conn:with-transaction ((store-connection store) :immediate t)
      (%forget-rows store observation))))

(defun %forget-rows (store observation)
  "FORGET's two statements, on the connection STORE's operation holds."
  ;; Unlink the forward pointer first, or a surviving predecessor claims to be superseded
  ;; by something no longer there and can never be current again. Same rule as the
  ;; in-memory store; stated here because the storage does not enforce it.
  (q:run (store-connection store)
         (list :update (store-table store)
               ;; NIL, not :NULL. In this DSL a keyword is an IDENTIFIER, so `:null'
               ;; would render as the bare word null -- which Postgres happens to read as
               ;; the literal, making it right by accident. NIL is a value and binds as
               ;; SQL NULL through the parameter path, which is right on purpose.
               :set (list :superseded_by nil :superseded_at nil)
               :where (list := :superseded_by (mem:observation-id observation)))
         :dialect (store-dialect store))
  (let ((n (q:run (store-connection store)
                  (list :delete-from (store-table store)
                        :where (list := :id (mem:observation-id observation)))
                  :dialect (store-dialect store))))
    (and (integerp n) (plusp n))))

(defmethod mem:forget-subject :around ((store db-memory-store) subject)
  ;; THE STORE'S LOCK IS HELD AROUND EVERY METHOD, the :BEFORE that praxeon/observe adds to
  ;; refuse while an observer runs included, so no run can start between that check and the
  ;; deletion (#462's eighth review). The in-memory store does the same.
  (declare (ignore subject))
  (%with-store (store :exclusive t) (call-next-method)))

(defmethod mem:forget-subject ((store db-memory-store) subject)
  "ERASURE, NOT SUPERSESSION -- the rows are gone, including from :as-of views (#150). The
deletion and the progress rows' new marks are one transaction (#462's eighth review). Inside a
transaction the app opened with CONN:WITH-TRANSACTION in the same dynamic extent, it is a
savepoint. A transaction the app began with a raw BEGIN is not seen: on SQLite this call then
signals and changes nothing, and on Postgres its COMMIT would end the app's transaction."
  (conn:with-transaction ((store-connection store) :immediate t)
    (let* ((cited (mem::%last-cited-by-thread
                   (mem:observations-of store subject :include-superseded t :thread :all)))
           (n (q:run (store-connection store)
                     (list :delete-from (store-table store)
                           :where (list := :subject subject))
                     :dialect (store-dialect store))))
      ;; THE PROGRESS TABLE MAY NOT EXIST: an app with its own migrations needs it only to use
      ;; praxeon/observe. It is looked for first rather than a failed delete caught, because on
      ;; Postgres a failed statement would abort a transaction the app wrapped around this call.
      ;; Each of the subject's progress rows keeps its mark and loses its skipped windows, the
      ;; only part of it that described the conversation (#462, the maintainer's ruling).
      (when (%table-exists-p store (%progress-table (store-table store)))
        (q:run (store-connection store)
               (list :update (%progress-table (store-table store))
                     :set (list :skipped "" :updated_at (get-universal-time))
                     :where (list := :subject subject))
               :dialect (store-dialect store))
        ;; A thread whose observations cite messages past its stored mark, or that has no
        ;; record, gets that mark. Without the progress table there is no observer to protect.
        (mem::%raise-marks store subject cited))
      (if (integerp n) n 0))))

(defun %table-exists-p (store table)
  "Whether TABLE exists in STORE's database, found the way an unquoted name in a statement is: on
Postgres through the search path (TO_REGCLASS), on SQLite without regard to case."
  (not (null (conn:query (store-connection store)
                         (if (eq (store-dialect store) :sqlite)
                             (format nil "SELECT name FROM sqlite_master WHERE type = 'table' AND name = '~A' COLLATE NOCASE" table)
                             (format nil "SELECT 1 AS present WHERE to_regclass('~A') IS NOT NULL" table))))))

(defun %skipped->text (skipped)
  "SKIPPED as \"FROM-THROUGH-TRIES\" entries joined by commas, with \"-closed\" after a closed one."
  (format nil "~{~A~^,~}"
          (mapcar (lambda (e) (format nil "~D-~D-~D~:[~;-closed~]" (first e) (second e) (third e)
                                      (eq (fourth e) :closed)))
                  skipped)))

(defun %text->skipped (text)
  (when (and text (plusp (length text)))
    (loop for entry in (uiop:split-string text :separator ",")
          collect (destructuring-bind (from through tries &optional status)
                      (uiop:split-string entry :separator "-")
                    (append (mapcar #'parse-integer (list from through tries))
                            (when (equal status "closed") (list :closed)))))))

(defmethod mem:thread-progress ((store db-memory-store) subject thread)
  (let ((row (%with-store (store)
               (first (q:fetch (store-connection store)
                               (list :select '(:observed :skipped)
                                     :from (list (%progress-table (store-table store)))
                                     :where (list := :id (%progress-id subject thread)))
                               :dialect (store-dialect store))))))
    (if row
        (values (param:row-value row :observed) (%text->skipped (param:row-value row :skipped)))
        (values nil nil))))

(defmethod mem:record-thread-progress ((store db-memory-store) subject thread mark skipped)
  (let ((text (%skipped->text skipped)))
    (%with-store (store :exclusive t)
      (q:run (store-connection store)
             (list :insert-into (%progress-table (store-table store))
                   :values (list (list :id (%progress-id subject thread) :subject subject :thread thread
                                       :observed mark :skipped text :updated_at (get-universal-time)))
                   :on-conflict '(:id)
                   :do-update (list :observed mark :skipped text :updated_at (get-universal-time)))
             :dialect (store-dialect store))))
  mark)

;;; --- transactions (#529) ---------------------------------------------------------------

(defmethod mem:store-transactions-p ((store db-memory-store)) t)

(defmethod mem:call-with-store-transaction ((store db-memory-store) thunk
                                            &key subject thread contents)
  "THUNK in one transaction on STORE's connection, under the store's recursive lock, so a
callback inside THUNK that reads or writes the store re-enters it (#529). On SQLite over a pool
the transaction's write lock takes the place of the store's lock (see %WITH-STORE). CONTENTS, the texts
THUNK will write, are embedded before the lock is taken. SUPERSEDE opens a transaction of its
own, which becomes a savepoint inside this one; the other writes, REMEMBER, FORGET and
RECORD-THREAD-PROGRESS among them, run in this transaction directly (Copilot's review of #645).

The transaction runs on the connection %WITH-STORE holds: over a pool, one borrowed for it, or,
on the app's own thread inside its CONN:WITH-CONNECTION on the same pool, the app's (#653). On
SQLite an outermost transaction begins IMMEDIATE, so it waits for the database's write lock,
within the busy timeout, before it reads.

CALLED INSIDE CONN:WITH-TRANSACTION ON THE SAME THREAD, this is a savepoint, and a rollback of
the outer transaction undoes what it wrote. That holds only on the thread that opened the outer
transaction: cl-dbi records an open transaction per thread, not per connection. praxeon/observe
writes on a thread of its own, so its window transaction is never a savepoint inside an app's
transaction. Over a pool it also runs on a connection of its own, so the app's transaction and
the observer's are separate. Over one connection shared with an app, the observer's BEGIN and
COMMIT go to the app's connection: on Postgres its COMMIT commits the app's transaction, and on
SQLite its BEGIN is refused (#651). So an app that also uses the database makes the store over
its pool."
  (declare (ignore subject thread))
  ;; THE EMBEDDINGS ARE COMPUTED FIRST, outside the lock and the transaction (the hub's review of
  ;; #645). The embedding model is a network call; inside, every read of the store would wait for
  ;; it, and on SQLite the database's write lock would be held meanwhile. A REMEMBER inside THUNK
  ;; whose content is not among CONTENTS still embeds where it is.
  (let ((*prepared* (%prepare store contents)))
    (%with-store (store :exclusive t)
      (conn:with-transaction ((store-connection store) :immediate t)
        (funcall thunk)))))
