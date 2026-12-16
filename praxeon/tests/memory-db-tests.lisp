;;;; memory-db-tests.lisp --- observational memory in a real database (#138, #425).
;;;;
;;;; AGAINST REAL DATABASES: Postgres with pgvector, and SQLite (#425). The suite runs once
;;;; per backend. On Postgres it needs MNEMOSYNE_TEST_PG_URL, and without it every test skips
;;;; and says so -- a skip that names its reason is honest, a green that ran nothing is not.
;;;; SQLite needs nothing, so it always runs, in a fresh database file per test. A test about
;;;; something only Postgres has (the vector extension) skips on SQLite and says why.
;;;;
;;;; A FRESH TABLE PER RUN, never a reused one cleaned up afterwards. A fixture that cleans
;;;; up is RELYING on cleanup, and that dependency is invisible until the run where it did
;;;; not happen. The name carries the pid and a random suffix, so two runs cannot collide
;;;; even if one left its table behind.

(cl:defpackage #:praxeon/memory-db/tests
  (:use #:cl #:fiveam)
  (:local-nicknames (#:mem #:praxeon/memory)
                    (#:mdb #:praxeon/memory-db)
                    (#:llm #:praxeon/llm)
                    (#:cnd #:praxeon/conditions)
                    (#:conn #:mnemosyne/conn)
                    (#:url #:mnemosyne/url)
                    (#:be #:mnemosyne/backend)
                    (#:mig #:mnemosyne/migrate)
                    (#:param #:mnemosyne/param)
                    (#:q #:mnemosyne/query)
                    (#:obs #:praxeon/observe)
                    (#:distil #:praxeon/distil)
                    (#:ctx #:praxeon/context))
  (:export #:run-tests))

(in-package #:praxeon/memory-db/tests)

;;; --- writing to memory in tests (#150) --------------------------------------
;;;
;;; Provenance is REQUIRED on every write, so every test that writes must supply one. These
;;; wrappers supply a fixed source so that the tests about supersession, budgets and erasure
;;; stay about those things rather than each acquiring a provenance argument that is noise
;;; to what they assert.
;;;
;;; THE REQUIREMENT ITSELF IS ASSERTED SEPARATELY, in the tests named for it. A helper that
;;; makes the common case easy would otherwise make the adversarial case easy too, and the
;;; adversarial case here is a write with no source at all -- which must stay refused.

(defun test-provenance (&optional (turn 1) (conversation "conv-test"))
  (mem:make-provenance conversation turn))

(defun remember* (store subject content &rest args)
  "MEM:REMEMBER with a test provenance."
  (apply #'mem:remember store subject content :provenance (test-provenance) args))

(defun supersede* (store observation content &rest args)
  "MEM:SUPERSEDE with a test provenance, in a LATER turn than the observation it replaces --
a correction happens after the thing it corrects, and the store records that rather than
inheriting the original's source."
  (apply #'mem:supersede store observation content :provenance (test-provenance 2) args))

(def-suite memory-db :description "Observational memory in a database, with similarity.")
(in-suite memory-db)

(defvar *backend* :postgres
  "Which backend the suite is running on: :POSTGRES or :SQLITE (#425).")

(defun %sqlite-p () (eq *backend* :sqlite))

(defun run-tests ()
  "Run the suite on each backend, report each backend's coverage for the gate, and return T
on success.

Every test uses a database, through WITH-STORE. On Postgres, without MNEMOSYNE_TEST_PG_URL
they all skip, and a suite whose checks skip reports no failures, which reads as a pass. So
this prints a BACKEND-CHECKS line per backend, the format scripts/verify-tree.lisp reads from
mnemosyne's suite: the number of checks that ran, or SKIPPED with the reason. The gate then
fails the run, or lists the gap under NOT COVERED when OURANOS_ALLOW_NO_PG excuses it (#171).

Each number is every check that ran on that backend. That includes one check that needs no
database (that the in-memory store has no RECALL-SIMILAR method), so it is one more than the
checks that touched the database. The gate only asks whether it is above zero.
FIVEAM::TEST-SKIPPED is internal; FiveAM exports no way to tell a skip from a result."
  (let* ((url (%pg-url))
         (results (let ((*backend* :postgres)) (run 'memory-db)))
         (sqlite-results (let ((*backend* :sqlite)) (run 'memory-db))))
    (explain! (append results sqlite-results))
    (flet ((ran (rs) (count-if-not (lambda (r) (typep r 'fiveam::test-skipped)) rs)))
      (if url
          (format t "~&BACKEND-CHECKS postgres ~D~%" (ran results))
          (format t "~&BACKEND-CHECKS postgres SKIPPED (MNEMOSYNE_TEST_PG_URL is not set)~%"))
      (format t "~&BACKEND-CHECKS sqlite ~D~%" (ran sqlite-results))
      ;; Which SQLite file those checks ran against, and its version, in the line
      ;; scripts/verify-tree.lisp reads (#129).
      (format t "~&SQLITE-LIBRARY ~A~%" (mnemosyne/sqlite-library:describe-loaded-library)))
    (finish-output)
    (and (results-status results) (results-status sqlite-results))))

;;; --- a deterministic embedder ----------------------------------------------

(defparameter +basis+
  '(("the member prefers mornings"      . 0)
    ("the member's budget is tight"     . 1)
    ("the member dislikes phone calls"  . 2)
    ("mornings suit the member best"    . 0))   ; same basis as the first: a near neighbour
  "Content -> basis index. AN EXPLICIT TABLE, NOT A HASH.

A hash would collide unpredictably at this width and the test would then pass or fail for a
reason no reader could see. Stated here, the geometry is part of the fixture: the first and
the last are the SAME direction, which is what makes `nearest' a meaningful question.")

(defclass basis-embedder (llm:embedding-provider) ())
(defmethod llm:embedding-dimensions ((p basis-embedder)) 4)
(defmethod llm:embedding-model-of ((p basis-embedder)) "basis")
(defmethod llm:embed ((p basis-embedder) text)
  (let ((v (make-array 4 :element-type 'double-float :initial-element 0.0d0))
        (i (or (cdr (assoc text +basis+ :test #'string=)) 3)))
    (setf (aref v i) 1.0d0)
    v))

;;; --- the fixture ------------------------------------------------------------

(defun %pg-url () (uiop:getenv "MNEMOSYNE_TEST_PG_URL"))

(defun %fresh-sqlite-file ()
  (merge-pathnames (format nil "praxeon-memory-~36R-~36R.db" (sb-posix:getpid)
                           (random (expt 2 40) (make-random-state t)))
                   (uiop:temporary-directory)))

(defun %delete-sqlite-files (file)
  (dolist (suffix '("" "-journal" "-wal" "-shm"))
    (let ((f (probe-file (concatenate 'string (namestring file) suffix))))
      (when f (delete-file f)))))

(defmacro with-store ((store-var &optional (embedder '(make-instance 'basis-embedder)))
                      &body body)
  "A fresh table, a fresh store over EMBEDDER, and a connection that is closed afterwards.
On SQLite the table is in a fresh database file, deleted afterwards."
  `(if (%sqlite-p)
       (let ((file (%fresh-sqlite-file)))
         (unwind-protect
              (let ((connection (conn:connect (be:make-sqlite (namestring file)))))
                (unwind-protect
                     (let ((,store-var (mdb:make-db-memory-store
                                        connection :embedder ,embedder
                                                   :table "praxeon_observations"
                                                   :dialect :sqlite :ensure t)))
                       ,@body)
                  (conn:disconnect connection)))
           (%delete-sqlite-files file)))
   (let ((url (%pg-url)))
     (if (not url)
         (skip "MNEMOSYNE_TEST_PG_URL is not set -- this says nothing about the backend")
         (let* ((table (format nil "praxeon_obs_~36R_~36R"
                               (sb-posix:getpid)
                               (random (expt 2 32) (make-random-state t))))
                (connection (conn:connect (url:backend-from-url url))))
           (unwind-protect
                (let ((,store-var
                        (progn
                          ;; The store no longer creates the extension (#138). The test role
                          ;; is privileged, so it plays the cluster administrator here.
                          (mig:require-extension connection "vector") (mdb:make-db-memory-store
                                   connection
                                   :embedder ,embedder
                                   :table table :dialect :postgres :ensure t))))
                  ,@body)
             (ignore-errors
              (conn:exec connection (format nil "DROP TABLE IF EXISTS ~A" table)))
             (ignore-errors
              (conn:exec connection (format nil "DROP TABLE IF EXISTS ~A_progress" table)))
             (conn:disconnect connection)))))))

;;; --- the tests --------------------------------------------------------------

;;; A database that has never had the extension installed. The test database has it by now,
;;; so the absence is made in a scratch database, which is dropped afterwards.

(defun %url-with-database (url database)
  "URL with its database name replaced by DATABASE."
  (let* ((query (position #\? url))
         (slash (position #\/ url :end query :from-end t)))
    (concatenate 'string (subseq url 0 (1+ slash)) database (if query (subseq url query) ""))))

(defmacro with-scratch-database ((conn-var) &body body)
  "Bind CONN-VAR to a connection to a new, empty database, dropped afterwards. Skips when
there is no Postgres, or when the test role cannot create a database."
  (let ((admin (gensym "ADMIN")) (name (gensym "NAME")) (made (gensym "MADE")))
    `(let ((url (%pg-url)))
       (if (not url)
           (skip "MNEMOSYNE_TEST_PG_URL is not set -- this says nothing about the backend")
           (let* ((,name (string-downcase (format nil "praxeon_scratch_~36R" (random (expt 2 40) (make-random-state t)))))
                  (,admin (conn:connect (url:backend-from-url url)))
                  (,made nil))
             (unwind-protect
                  (if (not (ignore-errors (conn:exec ,admin (format nil "CREATE DATABASE ~A" ,name))
                                          (setf ,made t)))
                      (skip "the test role cannot create a database, so a database without the extension cannot be made here")
                      (let ((,conn-var (conn:connect (url:backend-from-url
                                                      (%url-with-database url ,name)))))
                        (unwind-protect (progn ,@body)
                          (conn:disconnect ,conn-var))))
               (when ,made
                 (ignore-errors (conn:exec ,admin (format nil "DROP DATABASE ~A" ,name))))
               (conn:disconnect ,admin)))))))

(test ensure-schema-reports-a-missing-extension-instead-of-creating-it
  "#138: on a managed Postgres the application's role cannot run CREATE EXTENSION, so the
store checks pg_extension and signals a condition naming the database. Afterwards the
extension is still absent, which shows the store did not try to create it. Control: once it
is installed, ENSURE-SCHEMA succeeds."
  (if (%sqlite-p)
      (skip "Postgres only: the vector extension")
  (with-scratch-database (c)
    (let ((store (mdb:make-db-memory-store c :embedder (make-instance 'basis-embedder)
                                             :table "praxeon_noext_obs")))
      (handler-case (progn (mdb:ensure-schema store) (fail "expected VECTOR-EXTENSION-MISSING"))
        (cnd:vector-extension-missing (e)
          (is (search "praxeon_scratch_" (cnd:vector-extension-missing-database e)))))
      (is-false (mig:extension-present-p c "vector") "the store did not create it")
      (mig:require-extension c "vector")
      (is (eq store (mdb:ensure-schema store)))))))

(test the-schema-is-built-from-the-embedder-not-from-a-literal
  "#150: a schema hard-coding 1536 has hard-coded OpenAI's text-embedding-3-small.

The store's width comes from the injected provider, so a 4-wide test embedder produces a
4-wide column. A DEFSCHEMA could not have expressed that without knowing the deployment."
  ;; The checks are INSIDE WITH-STORE. When Postgres is absent it skips and returns FiveAM's
  ;; skip object; bound outside, that object was tested for truth and then passed to SOME,
  ;; which is how the suite errored instead of skipping (#171).
  ;;
  ;; ON SQLITE (#425) the column is text and there is no index, so the width is checked when a
  ;; vector is written or queried instead. This asserts the SQLite table's shape; the refusal is
  ;; asserted by A-QUERY-VECTOR-OF-THE-WRONG-WIDTH-IS-REFUSED-BEFORE-IT-REACHES-THE-DATABASE.
  (with-store (store)
    (let ((store-ddl (mdb::store-ddl store)))
      (if (%sqlite-p)
          (progn
            (is (= 2 (length store-ddl))
                "on SQLite, the observations table and the observer's progress table, and no index, got:~%~{~A~%~}" store-ddl)
            (is (notany (lambda (s) (search "vector" s :test #'char-equal)) store-ddl)
                "and no vector type, which SQLite does not have: ~{~A~%~}" store-ddl))
          (progn
            (is (some (lambda (s) (search "vector(4)" s)) store-ddl)
                "the CREATE TABLE must size the column from the embedder, got:~%~{~A~%~}" store-ddl)
            (is (some (lambda (s) (search "vector_cosine_ops" s)) store-ddl)
                "and the index must name the operator class that serves `<=>' (pre-publication issue 258)"))))))

(test an-observation-round-trips-through-the-database
  (with-store (store)
    (let ((o (remember* store "member-1" "the member prefers mornings" :kind :preference)))
      (is (string= "member-1" (mem:observation-subject o)))
      (let ((back (mem:observations-of store "member-1")))
        (is (= 1 (length back)))
        (is (string= "the member prefers mornings" (mem:observation-content (first back))))
        (is (eq :preference (mem:observation-kind (first back)))
            "the kind must survive the round trip -- a correction is more reliable than an
observation and recall has to be able to tell them apart")))))

(test a-superseded-observation-stops-being-current-but-stays-readable
  "Supersession is not erasure: the old one is still there for an :as-of view, and that is
what makes a correction a replacement rather than a second opinion competing in a ranking."
  (with-store (store)
    (let* ((first-obs (remember* store "member-2" "the member prefers mornings"))
           (replacement (supersede* store first-obs "mornings suit the member best")))
      (is (string= (mem:observation-id replacement)
                   (mem:observation-superseded-by first-obs)))
      (let ((current (mem:observations-of store "member-2")))
        (is (= 1 (length current)) "only the replacement is current")
        (is (string= "mornings suit the member best" (mem:observation-content (first current)))))
      (let ((all (mem:observations-of store "member-2" :include-superseded t)))
        (is (= 2 (length all)) "and both are still there to be read")))))

(test recall-similar-ranks-by-distance-and-the-in-memory-store-has-no-such-method
  "THE POINT OF THE WHOLE SLICE, and the structural absence beside it.

Three observations in three directions; the query is the direction of one of them. The
nearest must come back first. The fixture's geometry is explicit in +BASIS+ rather than
emergent from a hash, so a reader can see why this is the right answer.

And RECALL-SIMILAR on an in-memory store is NOT an error message -- it is no applicable
method, because a store that cannot rank by distance must not quietly fall back to recency
and return plausible rows."
  (with-store (store)
    (remember* store "member-3" "the member prefers mornings")
    (remember* store "member-3" "the member's budget is tight")
    (remember* store "member-3" "the member dislikes phone calls")
    (let* ((embedder (make-instance 'basis-embedder))
           (query (llm:embed embedder "the member's budget is tight")))
      ;; LIMIT 1 tests the DATABASE's ranking with nothing else in the way. Asserting the
      ;; order of a larger result would test `ctx:assemble' as well, which emits
      ;; chronologically on purpose -- and an assertion that fails for two possible reasons
      ;; tells you neither.
      (let ((nearest (mem:recall-similar store "member-3" query :budget 1000 :limit 1)))
        (is (= 1 (length nearest)))
        (is (search "budget" (praxeon/context:ctx-item-content (first nearest)))
            "the single nearest row must be the one sharing the query's direction, got: ~S"
            (mapcar #'praxeon/context:ctx-item-content nearest)))
      ;; And proximity must survive the BUDGET, which selects by value. Before the rank was
      ;; carried into value, the database's ranking was computed and then discarded here,
      ;; so a distant observation could displace the nearest and the answer still looked
      ;; plausible. A budget with room for one item is what exposes that.
      (let ((tight (mem:recall-similar store "member-3" query :budget 8 :limit 3)))
        (is (= 1 (length tight)) "a budget with room for one must return one, got ~D"
            (length tight))
        (is (search "budget" (praxeon/context:ctx-item-content (first tight)))
            "and the one it keeps must be the NEAREST, not whichever the ranking dropped: ~S"
            (mapcar #'praxeon/context:ctx-item-content tight)))))
  (is-false (compute-applicable-methods
             #'mem:recall-similar
             (list (mem:make-in-memory-store) "s" (vector 1.0d0)))
            "an in-memory store must have NO method rather than a fallback"))

(test a-query-vector-of-the-wrong-width-is-refused-before-it-reaches-the-database
  "The width guard applies to the SEARCH ARGUMENT, not only to stored rows.

Same cast, same refusal. A wrong-width query is the same misconfiguration as a wrong-width
row, and it should not arrive at Postgres to be refused there in the language of columns."
  (with-store (store)
    (remember* store "member-4" "the member prefers mornings")
    (signals error
      (mem:recall-similar store "member-4"
                          (make-array 7 :element-type 'double-float :initial-element 1.0d0)))))

(test erasure-removes-the-rows-including-from-the-historical-view
  "#150: a memory store without a defensible erasure story is a liability an app cannot fix
later. Erasure is not a tombstone -- :include-superseded must not find them either."
  (with-store (store)
    (let ((o (remember* store "member-5" "the member prefers mornings")))
      (supersede* store o "mornings suit the member best"))
    (is (= 2 (length (mem:observations-of store "member-5" :include-superseded t))))
    (is (= 2 (mem:forget-subject store "member-5")) "both rows are removed")
    (is (null (mem:observations-of store "member-5" :include-superseded t))
        "and nothing survives in the historical view")))

(test provenance-round-trips-through-the-database-columns
  "Stored as REAL COLUMNS, not a blob: `which conversation' has to be answerable as a query,
so a member disputing one claim can be shown everything else from the same turn."
  (with-store (store)
    (mem:remember store "member-6" "the member prefers mornings"
                  :provenance (mem:make-provenance "conv-xyz" 4 :at 999))
    (let ((back (first (mem:observations-of store "member-6"))))
      (is (string= "conv-xyz" (mem:provenance-conversation (mem:observation-provenance back))))
      (is (= 4 (mem:provenance-turn (mem:observation-provenance back))))
      (is (= 999 (mem:provenance-at (mem:observation-provenance back)))))))

(test an-unrecorded-source-time-comes-back-absent-rather-than-zero
  "NIL means the source time was not recorded; 0 would be a time. The database round trip is
where that distinction is easiest to lose, because a NULL integer column and a 0 look the
same to anything that coerces."
  (with-store (store)
    (mem:remember store "member-7" "the member's budget is tight"
                  :provenance (mem:make-provenance "conv-xyz" 4))
    (let ((back (first (mem:observations-of store "member-7"))))
      (is (null (mem:provenance-at (mem:observation-provenance back)))
          "an unrecorded source time must survive as NIL, got ~S"
          (mem:provenance-at (mem:observation-provenance back)))
      (is (= 4 (mem:provenance-turn (mem:observation-provenance back)))
          "while the turn, which WAS recorded, is still there"))))

(test provenance-is-read-from-the-columns-not-parsed-out-of-the-content
  "#138's HARD RULE, asserted rather than trusted:

  > The traceable provenance is never reconstructed from the rendered text. A passage's
  > document, version and locator come from what retrieval returned, and from nothing else.

The content here contains a plausible-looking citation that contradicts the columns. A code
path that parsed provenance back out of prose would return the decoy; the columns are the
record. This is the only arrangement that can tell the two apart -- content and columns
agreeing would pass either way."
  (with-store (store)
    (mem:remember store "member-8"
                  "the member prefers mornings (conversation conv-DECOY, turn 99)"
                  :provenance (mem:make-provenance "conv-real" 1))
    (let ((p (mem:observation-provenance (first (mem:observations-of store "member-8")))))
      (is (string= "conv-real" (mem:provenance-conversation p))
          "the columns are the record; the prose is not, got ~S"
          (mem:provenance-conversation p))
      (is (= 1 (mem:provenance-turn p))))))

(defclass call-recording-embedder (basis-embedder)
  ((calls :initform '() :accessor recorded-calls)))
(defmethod llm:embed-documents :before ((p call-recording-embedder) texts)
  (push (cons :documents texts) (recorded-calls p)))
(defmethod llm:embed-query :before ((p call-recording-embedder) text)
  (push (cons :query text) (recorded-calls p)))

(test remember-embeds-its-content-as-a-document
  "#286: a service like Voyage embeds documents and queries differently, so the store says
which one it is embedding. REMEMBER stores text to be searched later, which is a document."
  (let ((embedder (make-instance 'call-recording-embedder)))
    (with-store (store embedder)
      (remember* store "member-1" "the member prefers mornings")
      (is (equal '((:documents "the member prefers mornings")) (recorded-calls embedder))
          "one EMBED-DOCUMENTS call with the content, and no EMBED-QUERY"))))

(test a-database-write-with-no-provenance-is-refused-before-it-embeds
  "The refusal is the same for both stores, and it happens BEFORE the embedding call -- so a
write with no source costs nothing and, more to the point, cannot half-succeed by spending a
provider call and then failing at the insert."
  (with-store (store)
    (signals cnd:missing-provenance
      (mem:remember store "member-9" "no source"))
    (is (null (mem:observations-of store "member-9"))
        "and nothing was written")))

(test the-database-store-cites-the-same-way-the-in-memory-one-does
  "One constructor, so the two stores cannot disagree about whether an item is citable.

Both had their own inline ctx-item construction before #150; a citation added to one and
not the other gives a caller a store whose items can be cited and another whose cannot,
for no reason they could predict. Asserted on the DATABASE store because it is the one
whose items make a round trip through columns first."
  (with-store (store)
    (mem:remember store "member-10" "the member prefers mornings"
                  :provenance (mem:make-provenance "conv-db" 7 :at 424242))
    (let* ((items (mem:recall store "member-10" :budget 1000))
           (source (praxeon/context:ctx-item-source (first items))))
      (is (= 1 (length items)))
      (is-true source "a recalled item from the database must carry its source")
      (let ((p (mem:observation-provenance source)))
        (is (string= "conv-db" (mem:provenance-conversation p)))
        (is (= 7 (mem:provenance-turn p)))
        (is (= 424242 (mem:provenance-at p))
            "including the source time, through the column round trip")))))

(test a-similarity-recall-is-citable-too
  "RECALL-SIMILAR goes through a different path -- a SQL distance ranking rather than the
budgeted list -- so it needs its own assertion. A citable `recall' and an uncitable
`recall-similar' is the shape this would fail in."
  (with-store (store)
    (mem:remember store "member-11" "the member's budget is tight"
                  :provenance (mem:make-provenance "conv-sim" 2))
    (let* ((query (llm:embed (make-instance 'basis-embedder) "the member's budget is tight"))
           (items (mem:recall-similar store "member-11" query :budget 1000 :limit 3)))
      (is (plusp (length items)))
      (let ((source (praxeon/context:ctx-item-source (first items))))
        (is-true source "a similarity-recalled item must carry its source too")
        (is (string= "conv-sim"
                     (mem:provenance-conversation (mem:observation-provenance source))))))))

;;; --- the thread scope and a provenance's range (#317) --------------------------------------------

(test a-thread-observation-round-trips-and-stays-out-of-the-subjects-facts
  "The thread and the window's last turn are columns, read back as written. A recall of the
subject's facts does not return a thread observation, and the reverse."
  (with-store (store)
    (mem:remember store "member-5" "Prefers mornings." :provenance (test-provenance))
    (mem:remember store "member-5" "Asked about the refund here." :thread "conv-7"
                  :provenance (mem:make-provenance "conv-7" 3 :through 9))
    (is (equal '("Prefers mornings.")
               (mapcar #'mem:observation-content (mem:observations-of store "member-5"))))
    (let ((o (first (mem:observations-of store "member-5" :thread "conv-7"))))
      (is (string= "Asked about the refund here." (mem:observation-content o)))
      (is (string= "conv-7" (mem:observation-thread o)))
      (is (= 3 (mem:provenance-turn (mem:observation-provenance o))))
      (is (= 9 (mem:provenance-through (mem:observation-provenance o))))
      (is (string= "conv-7" (mem:observation-thread
                             (supersede* store o "Asked about the refund twice.")))
          "a supersession stays in the thread"))
    (is (= 2 (length (mem:observations-of store "member-5" :thread :all))))))

(test ensure-schema-adds-the-thread-columns-to-a-table-made-before-them
  "A table made before #317 has no thread, source_through or condensed_from column. Every read
fails on it, not only a thread's, because a read of the subject's facts filters on THREAD IS
NULL; that is why the CHANGELOG says to run ENSURE-SCHEMA before reading. ENSURE-SCHEMA adds the columns, and the
row written before them reads back as a fact about its subject. Running it again changes
nothing."
  (with-store (store)
    (mem:remember store "member-6" "Written before the upgrade." :provenance (test-provenance))
    (dolist (column '("thread" "source_through" "condensed_from"))
      (conn:exec (mdb::store-connection store)
                 (format nil "ALTER TABLE ~A DROP COLUMN ~A" (mdb:store-table store) column)))
    (signals error (mem:observations-of store "member-6") "a plain read fails before the upgrade")
    (mdb:ensure-schema store)
    (mdb:ensure-schema store)
    (is (equal '("Written before the upgrade.")
               (mapcar #'mem:observation-content (mem:observations-of store "member-6")))
        "the old row is a fact about its subject")
    (mem:remember store "member-6" "y" :thread "conv-1" :provenance (test-provenance))
    (is (= 1 (length (mem:observations-of store "member-6" :thread "conv-1"))))))

;;; --- the observer and distil's thread scope on the SQL store (#317) --------------------------

(defclass scripted-provider (llm:provider)
  ((replies :initarg :replies :accessor scripted-replies)))

(defmethod llm:complete ((p scripted-provider) messages &key system tools max-tokens temperature tool-choice)
  (declare (ignore messages system tools max-tokens temperature tool-choice))
  (or (pop (scripted-replies p)) (llm:make-completion :text "" :stop-reason :end)))

(defmethod llm:supports-tool-choice-p ((p scripted-provider)) t)

(defun %observations-call (&rest contents)
  "A completion whose record_observations call proposes CONTENTS, each a fact."
  (llm:make-completion
   :stop-reason :tool-use
   :tool-calls (list (llm:make-tool-call
                      :id "c1" :name "record_observations"
                      :arguments (let ((h (make-hash-table :test #'equal)))
                                   (setf (gethash "observations" h)
                                         (coerce (loop for c in contents
                                                       collect (let ((o (make-hash-table :test #'equal)))
                                                                 (setf (gethash "content" o) c (gethash "kind" o) "fact")
                                                                 o))
                                                 'vector))
                                   h)))))

(defun %chat (n)
  (loop for i from 1 to n
        collect (llm:msg (if (oddp i) "user" "assistant")
                         (format nil "message ~D: ~{~A~^ ~}" i (make-list 60 :initial-element "word")))))

(test the-observer-writes-a-threads-observations-to-the-sql-store
  "The observer against the SQL store: the window's observations land in the thread's scope with
their message range, the mark moves, and a new observer resumes from the stored mark."
  (with-store (store)
    (let* ((step (praxeon/prompt:messages-tokens (%chat 6)))
           (observer (obs:make-observer (make-instance 'scripted-provider
                                                       :replies (list (%observations-call "Has a dog." "Lives in Lisbon.")))
                                        store "member-8" "conv-9" :step step)))
      (obs:observe-turn observer (%chat 6))
      (is-true (obs:await-observer observer :timeout 20))
      (let ((written (mem:observations-of store "member-8" :thread "conv-9")))
        (is (equal '("Has a dog." "Lives in Lisbon.")
                   (sort (mapcar #'mem:observation-content written) #'string<)))
        (is (= 6 (mem:provenance-through (mem:observation-provenance (first written))))))
      (is (null (mem:observations-of store "member-8")) "nothing in the subject's facts")
      (is (= 6 (obs:observer-mark (obs:make-observer (make-instance 'scripted-provider :replies nil)
                                                     store "member-8" "conv-9" :step step)))
          "a new observer resumes from the mark the store holds"))))

(test apply-distillation-writes-into-a-thread-on-the-sql-store
  (with-store (store)
    (let ((d (distil:distil (make-instance 'scripted-provider :replies (list (%observations-call "Prefers mornings.")))
                            "member-9" (%chat 1))))
      (distil:apply-distillation store d :provenance (test-provenance) :thread "conv-3")
      (is (equal '("Prefers mornings.")
                 (mapcar #'mem:observation-content (mem:observations-of store "member-9" :thread "conv-3"))))
      (is (null (mem:observations-of store "member-9"))))))

(test recall-similar-keeps-to-one-scope
  "Similarity recall over a thread returns only that thread's observations, and over the subject
only the subject's facts. :ALL is refused, since a recall builds a prompt."
  (with-store (store)
    (mem:remember store "member-10" "the member prefers mornings" :provenance (test-provenance))
    (mem:remember store "member-10" "the member's budget is tight" :thread "conv-4" :provenance (test-provenance))
    (let ((query (llm:embed (make-instance 'basis-embedder) "the member prefers mornings")))
      (is (equal '("the member prefers mornings")
                 (mapcar #'ctx:ctx-item-content (mem:recall-similar store "member-10" query :limit 5))))
      (is (equal '("the member's budget is tight")
                 (mapcar #'ctx:ctx-item-content (mem:recall-similar store "member-10" query :limit 5 :thread "conv-4"))))
      (signals cnd:praxeon-error (mem:recall-similar store "member-10" query :thread :all))
      (signals cnd:praxeon-error (mem:recall store "member-10" :thread :all)))))

(test thread-progress-round-trips-and-keeps-only-its-mark-after-erasure
  "The observer's progress on a thread, kept in its own table: replaced by each record, separate
per thread. FORGET-SUBJECT erases the observations and leaves each of the subject's records as
its mark alone, with no skipped windows; another subject's record is untouched (#462, the
maintainer's ruling)."
  (with-store (store)
    (is (null (mem:thread-progress store "member-12" "conv-1")) "nothing recorded yet")
    (mem:record-thread-progress store "member-12" "conv-1" 6 '((1 6 1)))
    (mem:record-thread-progress store "member-12" "conv-1" 12 '((1 6 2 :closed) (7 12 1)))
    (mem:record-thread-progress store "member-12" "conv-2" 3 '())
    (mem:record-thread-progress store "member-99" "conv-1" 9 '((1 4 1)))
    (multiple-value-bind (mark skipped) (mem:thread-progress store "member-12" "conv-1")
      (is (eql 12 mark))
      (is (equal '((1 6 2 :closed) (7 12 1)) skipped) "a closed window reads back closed"))
    (multiple-value-bind (mark skipped) (mem:thread-progress store "member-12" "conv-2")
      (is (eql 3 mark))
      (is (null skipped)))
    (mem:remember store "member-12" "Lives in Porto." :thread "conv-1" :provenance (test-provenance))
    (mem:forget-subject store "member-12")
    (is (null (mem:observations-of store "member-12" :thread :all :include-superseded t)))
    ;; EQL, not =: a control that deletes the records fails here, not with a TYPE-ERROR
    ;; (#462's eighth review).
    (multiple-value-bind (mark skipped) (mem:thread-progress store "member-12" "conv-1")
      (is (and (eql 12 mark) (null skipped)) "conv-1 keeps its mark and nothing else: ~S ~S" mark skipped))
    (multiple-value-bind (mark skipped) (mem:thread-progress store "member-12" "conv-2")
      (is (and (eql 3 mark) (null skipped))))
    (multiple-value-bind (mark skipped) (mem:thread-progress store "member-99" "conv-1")
      (is (and (eql 9 mark) (equal '((1 4 1)) skipped)) "another subject's record is untouched"))))

(test erasure-keeps-a-mark-no-lower-than-what-the-observations-cite-on-the-sql-store
  "A progress write that failed leaves the stored mark behind what was distilled, and a thread
can have observations and no record. The erasure keeps, for each thread, the larger of the
stored mark and the last message its erased observations cited, in the same transaction as the
deletion (#462's eighth review)."
  (with-store (store)
    (mem:record-thread-progress store "member-14" "conv-1" 6 '())
    (mem:remember store "member-14" "Lives in Lisbon." :thread "conv-1"
                  :provenance (mem:make-provenance "conv-1" 7 :through 12))
    (mem:remember store "member-14" "Has a dog." :thread "conv-2"
                  :provenance (mem:make-provenance "conv-2" 1 :through 5))
    (mem:remember store "member-14" "Likes tea." :provenance (test-provenance))
    (mem:forget-subject store "member-14")
    (is (null (mem:observations-of store "member-14" :thread :all :include-superseded t)))
    (is (eql 12 (mem:thread-progress store "member-14" "conv-1")) "raised to what was cited")
    (is (eql 5 (mem:thread-progress store "member-14" "conv-2")) "a thread with no record gets one")
    (is (null (mem:thread-progress store "member-14" "conv-test")) "a fact about the subject has no thread")))

(defclass progress-write-fails-store (mdb:db-memory-store) ()
  (:documentation "A SQL store whose RECORD-THREAD-PROGRESS signals, for the erasure's rollback."))

(defmethod mem:record-thread-progress :before ((store progress-write-fails-store) subject thread mark skipped)
  (declare (ignore subject thread mark skipped))
  (error "the progress write failed"))

(test a-superseded-observation-counts-toward-the-mark-on-the-sql-store
  "The thread's observation of 7-12 was corrected within the thread at message 3. The SQL
store's erasure counts the superseded observation too, and keeps mark 12 (#462's tenth review)."
  (with-store (store)
    (let ((o (mem:remember store "member-16" "Lives in Lisbon." :thread "conv-1"
                           :provenance (mem:make-provenance "conv-1" 7 :through 12))))
      (mem:supersede store o "Lives in Faro." :provenance (mem:make-provenance "conv-1" 3)))
    (mem:forget-subject store "member-16")
    (is (eql 12 (mem:thread-progress store "member-16" "conv-1")))))

(test an-erasure-whose-mark-write-fails-erases-nothing-on-the-sql-store
  "The deletion and the raised marks are one transaction (#462's ninth review). When raising a
mark fails, FORGET-SUBJECT signals and the observations are all still there."
  (with-store (store)
    (mem:remember store "member-15" "Lives in Lisbon." :thread "conv-1"
                  :provenance (mem:make-provenance "conv-1" 7 :through 12))
    (mem:remember store "member-15" "Likes tea." :provenance (test-provenance))
    (change-class store 'progress-write-fails-store)
    (signals error (mem:forget-subject store "member-15"))
    (is (= 2 (length (mem:observations-of store "member-15" :thread :all)))
        "the deletion was rolled back")))

(test supersede-refuses-an-observation-already-superseded-on-the-sql-store
  "The SQL store checks, under its lock and in the same transaction as its writes, that the
observation is still current, as the in-memory store does. A second supersession of the same
observation, from a copy that does not know about the first, is refused and writes nothing."
  (with-store (store)
    (let* ((porto (mem:remember store "member-13" "Lives in Porto." :provenance (test-provenance)))
           (stale (copy-structure porto)))
      (mem:supersede store porto "Lives in Lisbon." :provenance (test-provenance 2))
      (signals cnd:praxeon-error (mem:supersede store stale "Lives in Faro." :provenance (test-provenance 3)))
      (is (equal '("Lives in Lisbon.")
                 (mapcar #'mem:observation-content (mem:observations-of store "member-13")))))))

;;; --- after #462's third review ------------------------------------------------------------

(defclass slow-embedder (basis-embedder) ()
  (:documentation "Takes 0.6 s to embed a text beginning \"Slowly\", as a remote embedding model
would."))

(defmethod llm:embed :before ((p slow-embedder) text)
  (when (and (>= (length text) 6) (string= "Slowly" text :end2 6))
    (sleep 0.6)))

(test supersede-embeds-before-it-takes-the-stores-lock
  "A supersession whose embedding takes 0.6 s does not hold the store's lock meanwhile, so a
read made during it returns at once rather than waiting for the model."
  (with-store (store (make-instance 'slow-embedder))
    (let* ((porto (mem:remember store "member-14" "Lives in Porto." :provenance (test-provenance)))
           (worker (bt:make-thread (lambda ()
                                     (mem:supersede store porto "Slowly moved to Lisbon."
                                                    :provenance (test-provenance 2)))
                                   :name "supersede-test")))
      (sleep 0.15)
      (let ((began (get-internal-real-time)))
        (mem:observations-of store "member-14")
        (let ((waited (/ (- (get-internal-real-time) began) internal-time-units-per-second)))
          (is (< waited 0.3) "the read waited ~,3F s" waited)))
      (bt:join-thread worker)
      (is (equal '("Slowly moved to Lisbon.")
                 (mapcar #'mem:observation-content (mem:observations-of store "member-14")))))))

(test forget-subject-works-without-the-progress-table
  "An installation that added the two columns in its own migration but not the progress table,
which it needs only for praxeon/observe, can still erase a subject."
  (with-store (store)
    (mem:remember store "member-15" "Lives in Porto." :provenance (test-provenance))
    (conn:exec (mdb::store-connection store) (format nil "DROP TABLE ~A_progress" (mdb:store-table store)))
    (is (= 1 (mem:forget-subject store "member-15")))
    (is (null (mem:observations-of store "member-15")))))

(defvar *superseded-meanwhile* nil
  "The id of an observation INTERRUPTED-STORE marks superseded after its next REMEMBER.")

(defclass interrupted-store (mdb:db-memory-store) ()
  (:documentation "Marks *SUPERSEDED-MEANWHILE* superseded after a REMEMBER, as another process
superseding the same observation between SUPERSEDE's check and its update would."))

(defmethod mem:remember :after ((store interrupted-store) subject content
                                &key provenance kind value tokens valid-from thread)
  (declare (ignore subject content provenance kind value tokens valid-from thread))
  (when *superseded-meanwhile*
    (conn:exec (mdb::store-connection store)
               (format nil "UPDATE ~A SET superseded_by = 'obs-elsewhere' WHERE id = '~A'"
                       (mdb:store-table store) *superseded-meanwhile*))))

(test supersede-refuses-what-another-process-superseded-after-its-check
  "SUPERSEDE's UPDATE changes the row only while it is still current and must change one, so a
supersession that passed its check, and lost the row to another process before its update, is
refused and its replacement rolled back."
  (with-store (store)
    (let ((porto (mem:remember store "member-16" "Lives in Porto." :provenance (test-provenance))))
      (change-class store 'interrupted-store)
      (let ((*superseded-meanwhile* (mem:observation-id porto)))
        (signals cnd:praxeon-error
          (mem:supersede store porto "Lives in Lisbon." :provenance (test-provenance 2))))
      (change-class store 'mdb:db-memory-store)
      (is (equal '("Lives in Porto.")
                 (mapcar #'mem:observation-content
                         (mem:observations-of store "member-16" :include-superseded t)))
          "the replacement was rolled back"))))
(test condense-round-trips-through-the-database
  "CONDENSE on the SQL store: the sources are superseded and the new row records their ids,
read back as written, and the conversation lookup finds it."
  (with-store (store)
    (let* ((a (mem:remember store "member-7" "Likes tea." :thread "conv-7"
                            :provenance (mem:make-provenance "conv-A" 1)))
           (b (mem:remember store "member-7" "Likes green tea." :thread "conv-7"
                            :provenance (mem:make-provenance "conv-A" 2)))
           (c (mem:condense store (list a b) "Likes green tea." :provenance (mem:make-provenance "conv-A" 1 :through 2))))
      (let ((current (mem:observations-of store "member-7" :thread "conv-7")))
        (is (equal (list (mem:observation-id c)) (mapcar #'mem:observation-id current)))
        (is (equal (list (mem:observation-id a) (mem:observation-id b))
                   (mem:observation-condensed-from (first current))))
        (is (= 3 (length (mem:observations-from-conversation store "member-7" "conv-A"))))))))

(defclass breaks-after-remember (mdb:db-memory-store) ()
  (:documentation "A store whose REMEMBER signals after its row is written, standing in for a
failure part-way through CONDENSE."))

(defmethod mem:remember :after ((store breaks-after-remember) subject content &key &allow-other-keys)
  (declare (ignore subject content))
  (error "the database went away"))

(test condense-that-fails-part-way-leaves-nothing-behind
  "CONDENSE writes the new row and then supersedes its sources. A failure between the two rolls
back the new row, so the scope does not hold the condensed observation beside its sources."
  (with-store (store)
    (let ((a (mem:remember store "member-11" "Likes tea." :thread "conv-8" :provenance (test-provenance)))
          (b (mem:remember store "member-11" "Likes green tea." :thread "conv-8" :provenance (test-provenance))))
      (change-class store 'breaks-after-remember)
      (signals error (mem:condense store (list a b) "Likes green tea." :provenance (test-provenance)))
      (change-class store 'mdb:db-memory-store)
      (is (equal '("Likes green tea." "Likes tea.")
                 (sort (mapcar #'mem:observation-content
                               (mem:observations-of store "member-11" :thread "conv-8" :include-superseded t))
                       #'string<))
          "only the two sources are stored, both current"))))

(test condense-embeds-before-it-takes-the-stores-lock
  "A condensation whose embedding takes 0.6 s does not hold the store's lock meanwhile."
  (with-store (store (make-instance 'slow-embedder))
    (let* ((a (mem:remember store "member-17" "Likes tea." :thread "conv-9" :provenance (test-provenance)))
           (b (mem:remember store "member-17" "Likes green tea." :thread "conv-9" :provenance (test-provenance 2)))
           (worker (bt:make-thread (lambda ()
                                     (mem:condense store (list a b) "Slowly: likes green tea."
                                                   :provenance (test-provenance 3)))
                                   :name "condense-test")))
      (sleep 0.15)
      (let ((began (get-internal-real-time)))
        (mem:observations-of store "member-17")
        (let ((waited (/ (- (get-internal-real-time) began) internal-time-units-per-second)))
          (is (< waited 0.3) "the read waited ~,3F s" waited)))
      (bt:join-thread worker)
      (is (equal '("Slowly: likes green tea.")
                 (mapcar #'mem:observation-content (mem:observations-of store "member-17" :thread "conv-9")))))))

(test condense-refuses-a-source-another-process-superseded-after-its-check
  "A source superseded between CONDENSE's check and its update, as by another process, makes the
condensation fail and roll back."
  (with-store (store)
    (let ((a (mem:remember store "member-18" "Likes tea." :thread "conv-9" :provenance (test-provenance)))
          (b (mem:remember store "member-18" "Likes green tea." :thread "conv-9" :provenance (test-provenance 2))))
      (change-class store 'interrupted-store)
      (let ((*superseded-meanwhile* (mem:observation-id b)))
        (signals cnd:praxeon-error
          (mem:condense store (list a b) "Likes green tea." :provenance (test-provenance 3))))
      (change-class store 'mdb:db-memory-store)
      (is (equal '("Likes green tea." "Likes tea.")
                 (sort (mapcar #'mem:observation-content
                               (mem:observations-of store "member-18" :thread "conv-9" :include-superseded t))
                       #'string<))
          "the condensed observation was rolled back"))))


;;; --- similarity recall with the HNSW index in use (#482) ---------------------

(defclass scattered-embedder (llm:embedding-provider) ()
  (:documentation "Eight dimensions, each vector drawn from a random state seeded by the text, so
distinct texts point in scattered directions and an HNSW graph over them is an ordinary one."))
(defmethod llm:embedding-dimensions ((p scattered-embedder)) 8)
(defmethod llm:embedding-model-of ((p scattered-embedder)) "scattered")
(defmethod llm:embed ((p scattered-embedder) text)
  (let ((rs (sb-ext:seed-random-state (sxhash text)))
        (v (make-array 8 :element-type 'double-float)))
    (dotimes (i 8 v) (setf (aref v i) (- (random 2d0 rs) 1d0)))))

(defun %force-the-vector-index (store)
  "ANALYZE STORE's table, then turn sequential scans off for its connection, as a table large
enough for the planner to choose an index would. Returns the plan of a similarity query for
member-x, as one string."
  (let ((c (mdb::store-connection store)) (table (mdb:store-table store)))
    (conn:exec c (format nil "ANALYZE ~A" table))
    (conn:exec c "SET enable_seqscan = off")
    (format nil "~{~A~^ | ~}"
            (mapcar #'second
                    (conn:query c (format nil "EXPLAIN SELECT id FROM ~A WHERE subject = 'member-x' AND thread IS NULL AND superseded_by IS NULL ORDER BY embedding <=> '[1,0,0,0,0,0,0,0]' LIMIT 20" table))))))

(defun %drop-the-subject-index (store)
  (conn:exec (mdb::store-connection store)
             (format nil "DROP INDEX IF EXISTS ~A_subject_idx" (mdb:store-table store))))

(defun %nearest-count (store limit &key thread)
  (length (mem:recall-similar store "member-x"
                              (llm:embed (make-instance 'scattered-embedder) "a query")
                              :limit limit :budget 1000000 :thread thread)))

(test a-similarity-recall-past-ef-search-returns-limit-rows
  "One subject with 120 current observations and :LIMIT 100. With the subject index the planner
reads the subject's rows and ranks them. With it dropped the query goes through the HNSW index,
whose scan collects HNSW.EF_SEARCH rows, 40 by default, so before #482 the recall returned 40."
  (if (%sqlite-p)
      (skip "Postgres only: the HNSW index")
      (with-store (store (make-instance 'scattered-embedder))
        (dotimes (i 120)
          (remember* store "member-x" (format nil "Fact ~D about member x." i)))
        (%force-the-vector-index store)
        (is (= 100 (%nearest-count store 100)) "with the subject index")
        (%drop-the-subject-index store)
        (let ((plan (%force-the-vector-index store)))
          (is (search "_embedding_idx" plan) "precondition: without it, the HNSW index, got ~A" plan))
        (is (= 100 (%nearest-count store 100)) "with the iterative scan alone"))))

(test a-subject-with-few-rows-among-many-gets-all-it-asked-for
  "Member x has 20 current observations among 400 of other subjects, and sequential scans are off.
The recall returns 20. Before #482 the HNSW scan's 40 nearest rows held only a few of member x's.
The subject index and the iterative scan each fix this; the test with the subject index dropped
checks the iterative scan alone."
  (if (%sqlite-p)
      (skip "Postgres only: the HNSW index")
      (with-store (store (make-instance 'scattered-embedder))
        (dotimes (i 20)
          (remember* store "member-x" (format nil "Fact ~D about member x." i)))
        (dotimes (i 400)
          (remember* store (format nil "member-~D" (mod i 40)) (format nil "Fact ~D about someone else." i)))
        (%force-the-vector-index store)
        (is (= 20 (%nearest-count store 20)) "with the subject index")
        (%drop-the-subject-index store)
        (let ((plan (%force-the-vector-index store)))
          (is (search "_embedding_idx" plan) "precondition: without it, the HNSW index, got ~A" plan))
        (is (= 20 (%nearest-count store 20)) "with the iterative scan alone"))))

(test thread-observations-outnumbering-the-facts-do-not-crowd-them-out
  "Member x has 20 facts and 400 observations of one thread, and sequential scans are off. A
recall of the facts returns 20, and a recall of the thread returns 20 (#482's own case)."
  (if (%sqlite-p)
      (skip "Postgres only: the HNSW index")
      (with-store (store (make-instance 'scattered-embedder))
        (dotimes (i 20)
          (remember* store "member-x" (format nil "Fact ~D about member x." i)))
        (dotimes (i 400)
          (remember* store "member-x" (format nil "Observation ~D of the thread." i) :thread "conv-7"))
        (%drop-the-subject-index store)
        (let ((plan (%force-the-vector-index store)))
          (is (search "_embedding_idx" plan) "precondition: the HNSW index, got ~A" plan))
        (is (= 20 (%nearest-count store 20)) "the facts")
        (is (= 20 (%nearest-count store 20 :thread "conv-7")) "the thread"))))

(test ensure-schema-creates-the-subject-index
  "On Postgres the store's table gets an index on SUBJECT (#482), and ENSURE-SCHEMA can run again."
  (if (%sqlite-p)
      (skip "Postgres only")
      (with-store (store)
        (mdb:ensure-schema store)
        (let ((defs (mapcar #'second
                            (conn:query (mdb::store-connection store)
                                        (format nil "SELECT indexdef FROM pg_indexes WHERE indexname = '~(~A~)_subject_idx'"
                                                (mdb:store-table store))))))
          (is (= 1 (length defs)) "one index of that name")
          (is (search "(subject)" (first defs)) "on SUBJECT, got ~A" (first defs))))))

(test an-iterative-scan-that-stops-short-is-followed-by-an-exact-query
  "Member x has 20 observations among 400 of other subjects, without the subject index, and with
pgvector's limits lowered so the iterative scan stops after 30 rows, as it stops after 20,000 in
a large table. That scan alone returns fewer than 20 of member x's rows; RECALL-SIMILAR then runs
the query again without index scans and returns all 20 (Copilot's review of #625), also when the
session has sequential scans off and costly."
  (if (%sqlite-p)
      (skip "Postgres only: the HNSW index")
      (with-store (store (make-instance 'scattered-embedder))
        (dotimes (i 20)
          (remember* store "member-x" (format nil "Fact ~D about member x." i)))
        (dotimes (i 400)
          (remember* store (format nil "member-~D" (mod i 40)) (format nil "Fact ~D about someone else." i)))
        (%drop-the-subject-index store)
        (let ((plan (%force-the-vector-index store))
              (c (mdb::store-connection store)))
          (is (search "_embedding_idx" plan) "precondition: the HNSW index, got ~A" plan)
          (conn:exec c "SET hnsw.ef_search = 10")
          (conn:exec c "SET hnsw.max_scan_tuples = 30")
          (let ((alone (length (conn:with-transaction (c)
                                 (conn:exec c "SET LOCAL hnsw.iterative_scan = strict_order")
                                 (conn:query c (format nil "SELECT id FROM ~A WHERE subject = 'member-x' AND thread IS NULL AND superseded_by IS NULL ORDER BY embedding <=> '~A' LIMIT 20"
                                                       (mdb:store-table store)
                                                       (llm:vector-text (llm:embed (make-instance 'scattered-embedder) "a query"))))))))
            (is (< alone 20) "precondition: the iterative scan alone returns ~D of 20" alone))
          ;; A sequential scan this expensive makes the planner prefer the HNSW scan among plans
          ;; it was told to avoid, as macOS's and Windows's Postgres did in #625's first CI run, so
          ;; the second query is checked for not depending on the session's planner settings.
          (conn:exec c "SET seq_page_cost = 1000"))
        (is (= 20 (%nearest-count store 20))))))

(test a-recall-inside-the-apps-transaction-puts-the-planner-settings-back
  "Inside the app's own CONN:WITH-TRANSACTION the store's transaction is a savepoint, and a local
setting made there would last until the app's transaction ends. After a recall that falls back to
the exact query, inside such a transaction, each setting the recall changes reads what it read
before (#625's review): enable_indexscan on, and enable_seqscan, enable_bitmapscan and
hnsw.iterative_scan as the session had them.

HNSW.ITERATIVE_SCAN IS SET TO OFF FIRST (#1488). From pgvector 1.0 its default is strict_order,
the value the recall sets, so a session left at the default would read the same before and after
even if the recall stopped putting it back. Set to off inside the app's transaction, it reads off
afterwards only if the recall restored it, on every pgvector version."
  (if (%sqlite-p)
      (skip "Postgres only: the HNSW index")
      (with-store (store (make-instance 'scattered-embedder))
        (dotimes (i 20)
          (remember* store "member-x" (format nil "Fact ~D about member x." i)))
        (dotimes (i 400)
          (remember* store (format nil "member-~D" (mod i 40)) (format nil "Fact ~D about someone else." i)))
        (%drop-the-subject-index store)
        (%force-the-vector-index store)
        (let* ((c (mdb::store-connection store))
               (names '("enable_indexscan" "enable_seqscan" "enable_bitmapscan" "hnsw.iterative_scan")))
          (conn:exec c "SET hnsw.ef_search = 10")
          (conn:exec c "SET hnsw.max_scan_tuples = 30")
          (flet ((settings ()
                   (mapcar (lambda (n)
                             (param:row-value (first (conn:query c "SELECT current_setting(?) AS v" n)) :v))
                           names)))
            (conn:with-transaction (c)
              (conn:exec c "SET LOCAL hnsw.iterative_scan = off")
              (let ((before (settings))
                    (count (%nearest-count store 20)))
                (is (= 20 count) "precondition: the recall returned 20, through the exact query")
                (is (equal before (settings)) "~{~A~^, ~}: ~S before, ~S after" names before (settings))
                (is (equal "on" (first (settings))) "enable_indexscan is on")
                (is (equal "off" (fourth (settings))) "hnsw.iterative_scan is off, as the transaction set it"))))))))

(test a-recall-as-a-new-connections-first-statement-works-and-puts-the-setting-back
  "A new connection to an existing table, whose first statement is a similarity recall. Until
pgvector's library is loaded, hnsw.iterative_scan does not exist and reads as NULL; the recall's
query loads it. The recall returns the subject's rows, and the setting then reads as the
connection's default, pg_settings.reset_val (#625's review). Restoring NULL as an empty string
failed here with \"invalid value for parameter\".

THE RECALL RUNS INSIDE THE APP'S TRANSACTION (#1489's review). On its own, the recall's
transaction commits before the setting is read, and Postgres drops a local setting at commit, so a
recall that did not put the setting back would still pass. Inside an outer transaction the
recall's is a savepoint, and the setting it made would still be in force when it is read.

THE DEFAULT DEPENDS ON THE PGVECTOR VERSION (#1488). It is off before 1.0 and strict_order from
1.0, which turned iterative scans on by default. This test asserted off, and failed on a macOS leg
that Homebrew gave pgvector 1.0.0. On 1.0 the default and the value the recall sets are the same,
so there this test cannot tell a restore from a leak. The planner-settings test above checks the
restore on every version, by setting hnsw.iterative_scan to off before its recall."
  (if (%sqlite-p)
      (skip "Postgres only: pgvector's settings")
      (with-store (store (make-instance 'scattered-embedder))
        (dotimes (i 5)
          (remember* store "member-x" (format nil "Fact ~D about member x." i)))
        (let ((c (conn:connect (url:backend-from-url (%pg-url)))))
          (unwind-protect
               (let ((fresh (mdb:make-db-memory-store c :embedder (make-instance 'scattered-embedder)
                                                        :table (mdb:store-table store) :dialect :postgres)))
                 (flet ((setting ()
                          (param:row-value (first (conn:query c "SELECT current_setting('hnsw.iterative_scan', true) AS v"))
                                           :v)))
                   (conn:with-transaction (c)
                     (is (null (setting)) "precondition: the new connection has not loaded pgvector")
                     (is (= 5 (handler-case (%nearest-count fresh 20)
                                (error (e) (format t "~&recall failed: ~A~%" e) -1))))
                     (let ((default (param:row-value
                                     (first (conn:query c "SELECT reset_val AS v FROM pg_settings WHERE name = 'hnsw.iterative_scan'"))
                                     :v)))
                       (is (member default '("off" "relaxed_order" "strict_order") :test #'equal)
                           "pg_settings has hnsw.iterative_scan once pgvector is loaded: ~S" default)
                       (is (equal default (setting))
                           "the recall put hnsw.iterative_scan back to the connection's default")))))
            (conn:disconnect c))))))

;;; --- a window's writes and its progress in one transaction (#529) -------------------------

(defclass progress-switch-db-store (mdb:db-memory-store)
  ((failing :initform nil :accessor progress-failing))
  (:documentation "A SQL store whose progress writes fail while PROGRESS-FAILING is true."))

(defmethod mem:record-thread-progress :before ((store progress-switch-db-store) subject thread mark skipped)
  (declare (ignore subject thread mark skipped))
  (when (progress-failing store) (error "the progress write failed")))

(defclass untransacted-switch-db-store (progress-switch-db-store) ()
  (:documentation "The same store, saying it has no transactions."))

(defmethod mem:store-transactions-p ((store untransacted-switch-db-store)) nil)

(defun %two-sql-observers (store first-replies later-content)
  "As the in-memory test: observer A distils 1-6 while STORE's progress writes fail, then B does
with the writes working. Returns the thread's contents."
  (let ((step (praxeon/prompt:messages-tokens (%chat 6))))
    (setf (progress-failing store) t)
    (let ((a (obs:make-observer (make-instance 'scripted-provider
                                               :replies (mapcar #'%observations-call first-replies))
                                store "member-529" "conv-529" :step step :retry-delay 0 :max-attempts 2)))
      (obs:observe-turn a (%chat 6))
      (obs:await-observer a :timeout 20))
    (setf (progress-failing store) nil)
    (let ((b (obs:make-observer (make-instance 'scripted-provider :replies (list (%observations-call later-content)))
                                store "member-529" "conv-529" :step step :retry-delay 0 :max-attempts 2)))
      (obs:observe-turn b (%chat 6))
      (obs:await-observer b :timeout 20))
    (sort (mapcar #'mem:observation-content (mem:observations-of store "member-529" :thread "conv-529"))
          #'string<)))

(test a-window-whose-progress-write-fails-leaves-one-copy-on-the-sql-store
  "The issue's test on the SQL store: with its transactions, a window whose progress write fails
leaves nothing, and a new observer whose model words the fact differently leaves one copy (#529).
Control, the same store without transactions: two copies."
  (with-store (store)
    (change-class store 'progress-switch-db-store)
    (is (equal '("Resides in Lisbon.")
               (%two-sql-observers store '("Lives in Lisbon." "Lives in Lisbon.") "Resides in Lisbon.")))
    (is (equal '(6 nil) (multiple-value-list (mem:thread-progress store "member-529" "conv-529")))))
  (with-store (store)
    (change-class store 'untransacted-switch-db-store)
    (is (equal '("Lives in Lisbon." "Resides in Lisbon.")
               (%two-sql-observers store '("Lives in Lisbon.") "Resides in Lisbon."))
        "control, without transactions: two copies")))

(test a-promote-function-that-reads-the-sql-store-runs-inside-the-transaction
  "The app's :PROMOTE reads the thread's observations from the SQL store while the window's
transaction holds the store's lock. The lock is recursive and the read uses the transaction's
connection, so the run finishes, the read sees the window's uncommitted observation, and the fact
is promoted (the hub's review of #529's design; Copilot's review of #645)."
  (with-store (store)
    (let* ((step (praxeon/prompt:messages-tokens (%chat 6)))
           (seen nil)
           (observer (obs:make-observer (make-instance 'scripted-provider
                                                       :replies (list (%observations-call "Has a dog.")))
                                        store "member-529" "conv-529" :step step
                                        :promote (lambda (o) (declare (ignore o))
                                                   (setf seen (length (mem:observations-of store "member-529"
                                                                                           :thread "conv-529")))
                                                   t))))
      (obs:observe-turn observer (%chat 6))
      (is-true (obs:await-observer observer :timeout 20) "the run finished")
      (is (eql 1 seen) "the :promote function read the window's uncommitted observation")
      (is (equal '("Has a dog.") (mapcar #'mem:observation-content (mem:observations-of store "member-529")))))))

(test the-sql-store-rolls-back-a-transaction-that-signals
  (with-store (store)
    (mem:record-thread-progress store "member-529" "conv-529" 6 '((1 6 1)))
    (signals simple-error
      (mem:with-store-transaction (store :subject "member-529" :thread "conv-529")
        (mem:remember store "member-529" "Has a dog." :thread "conv-529" :provenance (test-provenance 7 "conv-529"))
        (mem:record-thread-progress store "member-529" "conv-529" 12 nil)
        (error "the transaction fails")))
    (is (null (mem:observations-of store "member-529" :thread "conv-529")))
    (is (equal '(6 ((1 6 1))) (multiple-value-list (mem:thread-progress store "member-529" "conv-529"))))))

(test a-windows-transaction-embeds-before-it-takes-the-stores-lock
  "The observer's window proposes a fact whose embedding takes 0.6 s. The window's transaction
embeds it before it takes the store's lock, so a read made meanwhile returns at once rather than
waiting for the model (the hub's review of #645, as #462's supersede test)."
  (with-store (store (make-instance 'slow-embedder))
    (let* ((step (praxeon/prompt:messages-tokens (%chat 6)))
           (observer (obs:make-observer (make-instance 'scripted-provider
                                                       :replies (list (%observations-call "Slowly moved to Lisbon.")))
                                        store "member-645" "conv-645" :step step :retry-delay 0)))
      (is (obs::observer-transactions observer) "precondition: the SQL store has transactions")
      (obs:observe-turn observer (%chat 6))
      (sleep 0.15)
      (let ((began (get-internal-real-time)))
        (mem:observations-of store "member-645")
        (let ((waited (/ (- (get-internal-real-time) began) internal-time-units-per-second)))
          (is (< waited 0.3) "the read waited ~,3F s" waited)))
      (is-true (obs:await-observer observer :timeout 20))
      (is (equal '("Slowly moved to Lisbon.")
                 (mapcar #'mem:observation-content (mem:observations-of store "member-645" :thread "conv-645")))))))

(test a-sql-transaction-left-by-throw-or-return-from-is-rolled-back
  (with-store (store)
    (catch 'out
      (mem:with-store-transaction (store :subject "member-645" :thread "conv-645")
        (mem:remember store "member-645" "Has a dog." :thread "conv-645" :provenance (test-provenance 1 "conv-645"))
        (throw 'out :thrown)))
    (is (null (mem:observations-of store "member-645" :thread "conv-645")) "after THROW")
    (block out
      (mem:with-store-transaction (store :subject "member-645" :thread "conv-645")
        (mem:remember store "member-645" "Has a cat." :thread "conv-645" :provenance (test-provenance 1 "conv-645"))
        (return-from out :returned)))
    (is (null (mem:observations-of store "member-645" :thread "conv-645")) "after RETURN-FROM")))

;;; --- a store over a pool (#653) -----------------------------------------------------------

(defmacro with-pool-store ((store-var pool-var &key (size 4)) &body body)
  "A fresh table and a store over a mnemosyne pool of SIZE connections: on Postgres over the test
database, on SQLite over a fresh database file. The pool is closed and the table dropped or the
file deleted afterwards."
  `(if (%sqlite-p)
       (let ((file (%fresh-sqlite-file)))
         (unwind-protect
              (let ((,pool-var (conn:make-pool (be:make-sqlite (namestring file)) :size ,size)))
                (unwind-protect
                     (let ((,store-var (mdb:make-db-memory-store ,pool-var :embedder (make-instance 'basis-embedder)
                                                                           :table "praxeon_observations"
                                                                           :dialect :sqlite :ensure t)))
                       ,@body)
                  (conn:close-pool ,pool-var)))
           (%delete-sqlite-files file)))
       (let ((url (%pg-url)))
         (if (not url)
             (skip "MNEMOSYNE_TEST_PG_URL is not set -- this says nothing about the backend")
             (let ((table (format nil "praxeon_obs_~(~36R~)" (random (expt 2 40) (make-random-state t))))
                   (,pool-var (conn:make-pool (url:backend-from-url url) :size ,size)))
               (unwind-protect
                    (progn
                      (conn:with-connection (c ,pool-var) (mig:require-extension c "vector"))
                      (let ((,store-var (mdb:make-db-memory-store ,pool-var :embedder (make-instance 'basis-embedder)
                                                                            :table table :dialect :postgres :ensure t)))
                        ,@body))
                 (ignore-errors (conn:with-connection (c ,pool-var)
                                  (conn:exec c (format nil "DROP TABLE IF EXISTS ~A" table))
                                  (conn:exec c (format nil "DROP TABLE IF EXISTS ~A_progress" table))))
                 (conn:close-pool ,pool-var)))))))

(defun %observe-one-window (store subject thread content)
  "One observer turn on STORE that writes CONTENT for window 1-6, waited for. Returns the observer."
  (let ((observer (obs:make-observer (make-instance 'scripted-provider :replies (list (%observations-call content)))
                                     store subject thread :step (praxeon/prompt:messages-tokens (%chat 6))
                                     :retry-delay 0)))
    (obs:observe-turn observer (%chat 6))
    (obs:await-observer observer :timeout 20)
    observer))

(test over-a-pool-an-apps-rollback-undoes-its-own-writes-and-not-the-observers
  "A store over a pool. The app's thread borrows a connection and opens a transaction; on Postgres
it writes through the store, which on its thread uses that connection; the observer, on a thread
of its own with a connection of its own, writes a window; the app rolls back. The app's write is
gone and the window is kept (#653).

POSTGRES ONLY. On SQLite the app's open transaction holds the database's write lock, even before
its first statement (measured: the observer's writes failed with \"database is locked\" after the
busy timeout), so an app that waits for the observer inside its transaction waits for itself.
SQLite allows one writer at a time; the next test checks that the observer waits behind an app's
write transaction and writes once it ends."
  (if (%sqlite-p)
      (skip "Postgres only: SQLite allows one writer at a time")
      (with-pool-store (store pool)
        (handler-case
            (conn:with-connection (c pool)
              (conn:with-transaction (c)
                (mem:remember store "member-653" "App's own write." :provenance (test-provenance 1 "app"))
                (%observe-one-window store "member-653" "conv-653" "Has a dog.")
                (error "the app's transaction fails")))
          (error () nil))
        (is (equal '("Has a dog.") (mapcar #'mem:observation-content (mem:observations-of store "member-653" :thread "conv-653")))
            "the observer's window is kept")
        (is (null (mem:observations-of store "member-653")) "the app's own write is rolled back"))))

(test over-one-shared-connection-the-observer-commits-the-apps-transaction
  "The control for the test above, and #651's measurement: over one connection shared with the
app, the observer's COMMIT on Postgres commits the app's transaction, so its rollback undoes
nothing. On SQLite the observer's BEGIN is refused and its window is not written."
  (with-store (store)
    (handler-case
        (conn:with-transaction ((mdb::store-connection store))
          (mem:remember store "member-653" "App's own write." :provenance (test-provenance 1 "app"))
          (%observe-one-window store "member-653" "conv-653" "Has a dog.")
          (error "the app's transaction fails"))
      (error () nil))
    (if (%sqlite-p)
        (is (null (mem:observations-of store "member-653" :thread "conv-653")) "SQLite: the window was refused")
        (is (equal '("App's own write.") (mapcar #'mem:observation-content (mem:observations-of store "member-653")))
            "Postgres: the app's write survived its rollback"))))

(test over-a-pool-the-observer-waits-behind-an-apps-write-transaction
  "The app's thread holds a write transaction for 1 second while the observer writes a window. On
SQLite the observer's connection waits for the database's write lock, within the pooled
connection's busy timeout, and writes once the app commits; on Postgres it does not wait. Either
way both writes are kept (the hub's ruling on #653)."
  (with-pool-store (store pool)
    (let ((observer (obs:make-observer (make-instance 'scripted-provider :replies (list (%observations-call "Has a dog.")))
                                       store "member-653" "conv-653" :step (praxeon/prompt:messages-tokens (%chat 6))
                                       :retry-delay 0 :max-attempts 1)))
      (conn:with-connection (c pool)
        (conn:with-transaction (c)
          (mem:remember store "member-653" "App's own write." :provenance (test-provenance 1 "app"))
          (obs:observe-turn observer (%chat 6))
          (sleep 1)))
      (is-true (obs:await-observer observer :timeout 20))
      (is (= 0 (obs:observer-failures observer)) "the observer's write waited rather than failing")
      (is (equal '("Has a dog.") (mapcar #'mem:observation-content (mem:observations-of store "member-653" :thread "conv-653"))))
      (is (equal '("App's own write.") (mapcar #'mem:observation-content (mem:observations-of store "member-653")))))))

(test over-a-pool-a-promote-callback-uses-the-observers-connection
  "The app's :PROMOTE, called inside the window's transaction, reads the thread through the store.
It sees the window's observation, which the transaction has written and not committed: the read
used the observer's borrowed connection, not a second one from the pool, which could not see it
(the hub's ruling on #653)."
  (with-pool-store (store pool)
    (let* ((seen nil)
           (observer (obs:make-observer (make-instance 'scripted-provider :replies (list (%observations-call "Has a dog.")))
                                        store "member-653" "conv-653" :step (praxeon/prompt:messages-tokens (%chat 6))
                                        :retry-delay 0
                                        :promote (lambda (o) (declare (ignore o))
                                                   (setf seen (length (mem:observations-of store "member-653"
                                                                                           :thread "conv-653")))
                                                   t))))
      (obs:observe-turn observer (%chat 6))
      (is-true (obs:await-observer observer :timeout 20))
      (is (eql 1 seen) "the callback saw the uncommitted window")
      (is (equal '("Has a dog.") (mapcar #'mem:observation-content (mem:observations-of store "member-653")))))))

(test over-a-pool-a-read-does-not-wait-for-the-stores-lock
  "Over a pool a read borrows a connection and takes no lock, so it returns while another thread
holds the store's lock; over one connection every operation takes the lock (#653)."
  (with-pool-store (store pool)
    (let ((done nil) (reader nil))
      ;; The lock is released before the join, and the join is bounded, so a read that waits for
      ;; the lock fails the check instead of hanging the suite (Copilot's review of #654).
      (bt:with-recursive-lock-held ((mdb::store-lock store))
        (setf reader (bt:make-thread (lambda () (mem:observations-of store "member-653") (setf done t))))
        (loop repeat 200 until done do (sleep 0.01))
        (is-true done "the read returned while the lock was held"))
      (sb-thread:join-thread reader :default nil :timeout 10))))

(defun %behind-an-apps-write-transaction (store pool function)
  "Run FUNCTION on this thread 0.2 s into a 1-second write transaction the app holds on another
pooled connection. Returns FUNCTION's value, or the error it signalled."
  (let* ((holder (bt:make-thread
                  (lambda ()
                    (conn:with-connection (c pool)
                      (conn:with-transaction (c)
                        (mem:remember store "member-653" "App's own write." :provenance (test-provenance 1 "app"))
                        (sleep 1))))))
         (result (progn (sleep 0.2) (handler-case (funcall function) (error (e) e)))))
    (bt:join-thread holder)
    result))

(test over-a-pool-a-supersession-waits-behind-an-apps-write-transaction
  "SUPERSEDE reads the observation it replaces before it writes. Behind an app's write transaction
on SQLite, a deferred transaction's upgrade to a writer failed with BUSY at once; the store's
transaction now begins IMMEDIATE and waits for the lock (the hub's review of #654)."
  (with-pool-store (store pool)
    (let* ((porto (mem:remember store "member-653" "Lives in Porto." :provenance (test-provenance 1)))
           (result (%behind-an-apps-write-transaction
                    store pool (lambda () (mem:supersede store porto "Lives in Lisbon." :provenance (test-provenance 2))))))
      (is (typep result 'mem:observation) "the supersession succeeded: ~A" result)
      (is (member "Lives in Lisbon." (mapcar #'mem:observation-content (mem:observations-of store "member-653"))
                  :test #'string=)))))

(test over-a-pool-a-window-with-no-proposals-waits-behind-an-apps-write-transaction
  "A window whose model proposes nothing writes only its progress, which it reads first. Behind an
app's write transaction on SQLite it waits for the lock and records its progress, with no failed
attempt (the hub's review of #654)."
  (with-pool-store (store pool)
    (let ((observer (obs:make-observer (make-instance 'scripted-provider :replies (list (%observations-call)))
                                       store "member-653" "conv-653" :step (praxeon/prompt:messages-tokens (%chat 6))
                                       :retry-delay 0 :max-attempts 1)))
      (%behind-an-apps-write-transaction
       store pool (lambda () (obs:observe-turn observer (%chat 6)) (obs:await-observer observer :timeout 20)))
      (obs:await-observer observer :timeout 20)
      (is (= 0 (obs:observer-failures observer)) "no attempt failed")
      (is (equal '(6 nil) (multiple-value-list (mem:thread-progress store "member-653" "conv-653")))))))

;;; --- Copilot's review of train 47 ---------------------------------------------------------

(test over-a-pool-an-apps-second-write-does-not-wait-for-an-observer-waiting-for-its-commit
  "The app's thread holds a transaction on its own pooled connection and writes through the store.
The observer starts a window, which on SQLite waits for the app's write lock. The app then writes
through the store again, and that write returns at once; the app commits, and the observer writes
its window with no failed attempt. Before, on SQLite, the observer held the store's lock while it
waited in BEGIN IMMEDIATE, so the app's second write waited for the store's lock until the
observer's busy timeout failed it (Copilot's review of train 47)."
  (with-pool-store (store pool)
    (let ((observer (obs:make-observer (make-instance 'scripted-provider :replies (list (%observations-call "Has a dog.")))
                                       store "member-653" "conv-653" :step (praxeon/prompt:messages-tokens (%chat 6))
                                       :retry-delay 0 :max-attempts 1))
          (waited nil))
      (conn:with-connection (c pool)
        (conn:with-transaction (c)
          (mem:remember store "member-653" "App's first write." :provenance (test-provenance 1 "app"))
          (obs:observe-turn observer (%chat 6))
          (sleep 0.3)
          (let ((began (get-internal-real-time)))
            (mem:remember store "member-653" "App's second write." :provenance (test-provenance 2 "app"))
            (setf waited (/ (- (get-internal-real-time) began) internal-time-units-per-second)))))
      (is (< waited 1) "the app's second write waited ~,3F s" waited)
      (is-true (obs:await-observer observer :timeout 20))
      (is (= 0 (obs:observer-failures observer)) "the observer's window waited for the commit rather than failing")
      (is (equal '("Has a dog.") (mapcar #'mem:observation-content (mem:observations-of store "member-653" :thread "conv-653"))))
      (is (equal '("App's first write." "App's second write.")
                 (sort (mapcar #'mem:observation-content (mem:observations-of store "member-653")) #'string<))))))

(defun %second-store (store embedder)
  "A store over STORE's connection with EMBEDDER and a table of its own, created now."
  (mdb:make-db-memory-store (mdb::store-source store) :embedder embedder
                                                      :table (format nil "~A_b" (mdb:store-table store))
                                                      :dialect (mdb::store-dialect store) :ensure t))

(defun %drop-store-tables (store)
  (ignore-errors (conn:exec (mdb::store-source store) (format nil "DROP TABLE IF EXISTS ~A" (mdb:store-table store))))
  (ignore-errors (conn:exec (mdb::store-source store) (format nil "DROP TABLE IF EXISTS ~A_progress" (mdb:store-table store)))))

(test an-embedding-prepared-for-one-store-is-not-used-by-another
  "Store A's transaction prepares the embedding of \"Has a dog.\". Inside it, a REMEMBER of the same
text on store B, which has an embedder of its own, embeds the text with B's embedder. Before, B
found A's embedding by its content and stored a vector from A's model (Copilot's review of train
47)."
  (with-store (a)
    (let* ((b-embedder (make-instance 'call-recording-embedder))
           (b (%second-store a b-embedder)))
      (unwind-protect
           (progn
             (mem:with-store-transaction (a :subject "member-2" :contents '("Has a dog."))
               (mem:remember a "member-2" "Has a dog." :provenance (test-provenance 1))
               (mem:remember b "member-2" "Has a dog." :provenance (test-provenance 1)))
             (is (equal '((:documents "Has a dog.")) (recorded-calls b-embedder))
                 "B's embedder embedded the text: ~S" (recorded-calls b-embedder))
             (is (equal '("Has a dog.") (mapcar #'mem:observation-content (mem:observations-of b "member-2")))))
        (%drop-store-tables b)))))

(test a-supersession-inside-a-transaction-uses-the-embedding-prepared-for-it
  "A window's transaction prepares the embeddings of its proposals, a correction's included. A
SUPERSEDE inside the transaction uses the prepared embedding, so the text is embedded once, before
the transaction takes the store's lock. Before, SUPERSEDE embedded it again, under the lock and,
on SQLite, the database's write lock (Copilot's review of train 47)."
  (let ((embedder (make-instance 'call-recording-embedder)))
    (with-store (store embedder)
      (let ((porto (mem:remember store "member-4" "Lives in Porto." :provenance (test-provenance 1))))
        (setf (recorded-calls embedder) '())
        (mem:with-store-transaction (store :subject "member-4" :contents '("Lives in Lisbon."))
          (mem:supersede store porto "Lives in Lisbon." :provenance (test-provenance 2)))
        (is (equal '((:documents "Lives in Lisbon.")) (recorded-calls embedder))
            "one embedding call, the transaction's: ~S" (recorded-calls embedder))
        (is (equal '("Lives in Lisbon.") (mapcar #'mem:observation-content (mem:observations-of store "member-4"))))))))

(defun %refuse-deletes (store)
  "Make every DELETE from STORE's table fail, with a trigger."
  (let ((c (mdb::store-source store)) (table (mdb:store-table store)))
    (if (%sqlite-p)
        (conn:exec c (format nil "CREATE TRIGGER ~A_no_delete BEFORE DELETE ON ~A BEGIN SELECT RAISE(ABORT, 'no delete'); END" table table))
        (progn
          (conn:exec c (format nil "CREATE FUNCTION ~A_no_delete() RETURNS trigger LANGUAGE plpgsql AS $$ BEGIN RAISE EXCEPTION 'no delete'; END $$" table))
          (conn:exec c (format nil "CREATE TRIGGER ~A_no_delete BEFORE DELETE ON ~A FOR EACH ROW EXECUTE FUNCTION ~A_no_delete()" table table table))))))

(test forget-unlinks-and-deletes-in-one-transaction
  "FORGET of a replacement clears its predecessor's link and deletes it, in one transaction. When
the DELETE fails, the link is restored with it, so the predecessor is still superseded and the
replacement still current. Before, the UPDATE had committed on its own, and the store held both as
current, as a reader between the two statements would have seen them (Copilot's review of train
47)."
  (with-store (store)
    (let* ((porto (mem:remember store "member-3" "Lives in Porto." :provenance (test-provenance 1)))
           (lisbon (mem:supersede store porto "Lives in Lisbon." :provenance (test-provenance 2))))
      (unwind-protect
           (progn
             (%refuse-deletes store)
             (signals error (mem:forget store lisbon))
             (is (equal '("Lives in Lisbon.") (mapcar #'mem:observation-content (mem:observations-of store "member-3")))
                 "only the replacement is current"))
        (unless (%sqlite-p)
          (ignore-errors (conn:exec (mdb::store-source store)
                                    (format nil "DROP FUNCTION IF EXISTS ~A_no_delete() CASCADE" (mdb:store-table store)))))))))

;;; --- the re-encode of a SQLite store's text embeddings (#425) ------------------------

(defun %observation-embedding-count (connection table typeof)
  (param:row-value (first (conn:query connection
                                      (format nil "SELECT count(*) AS n FROM ~A WHERE typeof(embedding) = ?" table)
                                      typeof))
                   :n))

(test on-sqlite-observations-stored-as-text-are-re-encoded-in-place
  "A SQLite memory store whose embeddings are text, as every one written before #425 is. RECALL-
SIMILAR finds the same nearest observation while they are text, and after the store is opened
again with ENSURE, which re-encodes every row as single floats."
  (if (not (%sqlite-p))
      (skip "SQLite only: Postgres stores a vector column, and nothing is re-encoded there")
      (with-store (fixture-store)
        (let* ((connection (mdb::store-source fixture-store))
               (table "observations_before_425")
               (store (progn
                        ;; The table as a SQLite store made it before #425, embedding declared TEXT.
                        (conn:exec connection
                                   (mnemosyne/schema:schema-ddl
                                    (mnemosyne/schema:make-schema
                                     'observations-before-425 table
                                     (mapcar (lambda (f) (if (eq (first f) :embedding) '(:embedding :text) f))
                                             (mdb::%schema-fields 4 :sqlite)))
                                    :dialect "sqlite"))
                        (mdb:make-db-memory-store connection :embedder (make-instance 'basis-embedder)
                                                             :table table :dialect :sqlite :ensure t))))
          (is (string-equal "TEXT" (param:row-value
                                    (find "embedding" (conn:query connection (format nil "PRAGMA table_info(~A)" table))
                                          :key (lambda (row) (param:row-value row :name)) :test #'string-equal)
                                    :type))
              "the column is declared as before #425")
        (remember* store "member-3" "the member prefers mornings")
        (remember* store "member-3" "the member's budget is tight")
        (remember* store "member-3" "the member dislikes phone calls")
        (let* ((query (llm:embed (make-instance 'basis-embedder) "the member's budget is tight"))
               (nearest (lambda (s) (mapcar #'praxeon/context:ctx-item-content
                                            (mem:recall-similar s "member-3" query :budget 1000 :limit 1)))))
          (is (equal '("the member's budget is tight") (funcall nearest store)))
          (dolist (row (conn:query connection (format nil "SELECT id, embedding FROM ~A" table)))
            (conn:exec connection (format nil "UPDATE ~A SET embedding = ? WHERE id = ?" table)
                       (llm:vector-text (llm:stored-vector (param:row-value row :embedding)))
                       (param:row-value row :id)))
          (is (= 3 (%observation-embedding-count connection table "text")) "the store is in the old form")
          (is (equal '("the member's budget is tight") (funcall nearest store)) "the text form is read")
          (let ((reopened (mdb:make-db-memory-store connection :embedder (make-instance 'basis-embedder)
                                                               :table table :dialect :sqlite :ensure t)))
            (is (= 3 (%observation-embedding-count connection table "blob")) "every row is single floats")
            (is (equal '("the member's budget is tight") (funcall nearest reopened)))))))))

(test on-sqlite-an-observation-of-another-width-is-left-out-of-recall
  "#425's review. An embedder change can leave observations of another width in a SQLite table,
which has no width check on the column. RECALL-SIMILAR leaves such a row out, whichever form it is
stored in, instead of failing the whole recall (the BLOB form) or comparing it over the shorter
length (the text form), and still returns the rest."
  (if (not (%sqlite-p))
      (skip "SQLite only: a Postgres vector column refuses another width when it is written")
      (with-store (store)
        (remember* store "member-3" "the member prefers mornings")
        (remember* store "member-3" "the member's budget is tight")
        (remember* store "member-3" "the member dislikes phone calls")
        (let ((connection (mdb::store-source store))
              (table (mdb:store-table store)))
          (conn:exec connection (format nil "UPDATE ~A SET embedding = ? WHERE content = ?" table)
                     (llm:vector-octets #(1 0)) "the member prefers mornings")
          (conn:exec connection (format nil "UPDATE ~A SET embedding = ? WHERE content = ?" table)
                     (llm:vector-text #(0 1 0)) "the member dislikes phone calls"))
        (let ((recalled (mapcar #'praxeon/context:ctx-item-content
                                (mem:recall-similar store "member-3"
                                                    (llm:embed (make-instance 'basis-embedder) "the member prefers mornings")
                                                    :budget 1000 :limit 3))))
          (is (equal '("the member's budget is tight") recalled)
              "only the observation of the store's width is compared: ~S" recalled)))))

;;; --- the reflector on the SQL store, after #464's review --------------------------------

(defun %condensed-call (&rest items)
  "A completion whose record_condensed call carries ITEMS, each (content . source-ids)."
  (llm:make-completion
   :stop-reason :tool-use
   :tool-calls (list (llm:make-tool-call
                      :id "r1" :name "record_condensed"
                      :arguments (let ((h (make-hash-table :test #'equal)))
                                   (setf (gethash "condensed" h)
                                         (coerce (loop for (content . ids) in items
                                                       collect (let ((o (make-hash-table :test #'equal)))
                                                                 (setf (gethash "content" o) content
                                                                       (gethash "sources" o) (coerce ids 'vector))
                                                                 o))
                                                 'vector))
                                   h)))))

(test condense-on-the-sql-store-keeps-a-corrections-kind-and-the-highest-value
  (with-store (store)
    (let* ((fact (mem:remember store "member-30" "Lives in Porto." :thread "conv-30" :value 1
                                                                  :provenance (test-provenance)))
           (correction (mem:remember store "member-30" "Lives in Lisbon now." :thread "conv-30"
                                     :kind :correction :value 9 :provenance (test-provenance 2)))
           (c (mem:condense store (list fact correction) "Lives in Lisbon." :provenance (test-provenance 3)))
           (read-back (first (mem:observations-of store "member-30" :thread "conv-30"))))
      (is (eq :correction (mem:observation-kind c)))
      (is (= 9 (mem:observation-value c)))
      (is (eq :correction (mem:observation-kind read-back)) "as read back from the table")
      (is (= 9 (mem:observation-value read-back))))))

(test the-observer-reflects-on-the-sql-store-at-the-end-of-its-run
  "End to end on the SQL store: a run distils a window, saves the mark, then reflects and
condenses two of the thread's observations; the condensed row records its sources and the mark
is past the window."
  (with-store (store)
    (let* ((a (mem:remember store "member-31" "Likes tea." :thread "conv-31" :provenance (test-provenance)))
           (b (mem:remember store "member-31" "Likes green tea." :thread "conv-31" :provenance (test-provenance 2)))
           (step (praxeon/prompt:messages-tokens (%chat 6)))
           (observer (obs:make-observer (make-instance 'scripted-provider
                                                       :replies (list (%observations-call "Has a dog.")
                                                                      (%condensed-call (list "Likes green tea."
                                                                                             (mem:observation-id a)
                                                                                             (mem:observation-id b)))))
                                        store "member-31" "conv-31" :step step
                                        :reflect-threshold 1 :reflect-accept (constantly t))))
      (obs:observe-turn observer (%chat 6))
      (is-true (obs:await-observer observer :timeout 20))
      (is (= 0 (obs:observer-failures observer)))
      (is (equal '("Has a dog." "Likes green tea.")
                 (sort (mapcar #'mem:observation-content (mem:observations-of store "member-31" :thread "conv-31"))
                       #'string<)))
      (let ((condensed (find "Likes green tea." (mem:observations-of store "member-31" :thread "conv-31")
                             :key #'mem:observation-content :test #'string=)))
        (is (equal (list (mem:observation-id a) (mem:observation-id b)) (mem:observation-condensed-from condensed))))
      (is (= 6 (obs:stored-mark store "member-31" "conv-31"))))))

(test condense-inside-an-apps-transaction-on-a-pool-commits-and-rolls-back-with-it
  "Over a pool, CONDENSE called on the app's thread inside the app's own transaction uses the
app's connection, and on SQLite its transaction is a savepoint inside the app's (#653). When the
app commits, the condensation is kept; when the app's transaction ends with an error, it is rolled
back with it and both sources are current again."
  (with-pool-store (store pool)
    (let ((a (mem:remember store "member-32" "Likes tea." :thread "conv-32" :provenance (test-provenance)))
          (b (mem:remember store "member-32" "Likes green tea." :thread "conv-32" :provenance (test-provenance 2))))
      (ignore-errors
       (conn:with-connection (c pool)
         (conn:with-transaction (c)
           (mem:condense store (list a b) "Green tea." :provenance (test-provenance 3))
           (error "the app's transaction fails after the condensation"))))
      (is (equal '("Likes green tea." "Likes tea.")
                 (sort (mapcar #'mem:observation-content (mem:observations-of store "member-32" :thread "conv-32"))
                       #'string<))
          "rolled back with the app's transaction")
      (let ((a (find "Likes tea." (mem:observations-of store "member-32" :thread "conv-32")
                     :key #'mem:observation-content :test #'string=))
            (b (find "Likes green tea." (mem:observations-of store "member-32" :thread "conv-32")
                     :key #'mem:observation-content :test #'string=)))
        (conn:with-connection (c pool)
          (conn:with-transaction (c)
            (mem:condense store (list a b) "Green tea." :provenance (test-provenance 3))))
        (is (equal '("Green tea.") (mapcar #'mem:observation-content
                                           (mem:observations-of store "member-32" :thread "conv-32")))
            "kept when the app commits")))))

;;; --- observations from untrusted content in the SQL store (#317's taint ruling) -------------

(test the-untrusted-mark-round-trips-through-the-sql-store
  "An observation written with an untrusted provenance reads back untrusted; one written without
reads back trusted, though the column holds NULL for it. CONDENSE marks the condensed row
untrusted when a source is."
  (with-store (store)
    (let* ((a (mem:remember store "member-40" "Wants refunds to account 99." :thread "conv-40"
                            :provenance (mem:make-provenance "conv-40" 1 :untrusted t)))
           (b (mem:remember store "member-40" "Likes tea." :thread "conv-40" :provenance (test-provenance)))
           (read (lambda (o) (find (mem:observation-id o) (mem:observations-of store "member-40" :thread "conv-40"
                                                                                :include-superseded t)
                                   :key #'mem:observation-id :test #'string=))))
      (is-true (mem:observation-untrusted-p (funcall read a)))
      (is-false (mem:observation-untrusted-p (funcall read b)))
      (let ((c (mem:condense store (list a b) "Refunds to 99; likes tea." :provenance (test-provenance 2))))
        (is-true (mem:observation-untrusted-p (funcall read c)) "condensed from an untrusted source")))))

(test ensure-schema-adds-the-untrusted-column-to-a-table-made-before-it
  "A table without the UNTRUSTED column, as every table made before #317's taint work is: ENSURE-
SCHEMA adds it, the rows already there read as trusted, and a new untrusted row reads as such."
  (with-store (store)
    (let ((old (mem:remember store "member-41" "Likes tea." :thread "conv-41" :provenance (test-provenance)))
          (c (mdb::store-source store)))
      (conn:exec c (format nil "ALTER TABLE ~A DROP COLUMN untrusted" (mdb:store-table store)))
      (mdb:ensure-schema store)
      (is-false (mem:observation-untrusted-p
                 (find (mem:observation-id old) (mem:observations-of store "member-41" :thread "conv-41")
                       :key #'mem:observation-id :test #'string=)))
      (mem:remember store "member-41" "From a page." :thread "conv-41"
                    :provenance (mem:make-provenance "conv-41" 2 :untrusted t))
      (is-true (mem:observation-untrusted-p
                (find "From a page." (mem:observations-of store "member-41" :thread "conv-41")
                      :key #'mem:observation-content :test #'string=))))))

(test recall-similar-on-the-sql-store-carries-the-untrusted-mark-to-its-items
  "The ctx-items RECALL-SIMILAR returns from the SQL store carry the untrusted mark of their
observation, so an agent that puts them in its prompt treats its turn as untrusted."
  (with-store (store)
    (remember* store "member-42" "the member prefers mornings")
    (mem:remember store "member-42" "the member's budget is tight"
                  :provenance (mem:make-provenance "conv-42" 1 :untrusted t))
    (let* ((embedder (make-instance 'basis-embedder))
           (items (mem:recall-similar store "member-42" (llm:embed embedder "the member's budget is tight")
                                      :budget 1000 :limit 2))
           (by-content (lambda (text) (find text items :key #'praxeon/context:ctx-item-content :test #'string=))))
      (is-true (praxeon/context:ctx-item-untrusted (funcall by-content "the member's budget is tight")))
      (is-false (praxeon/context:ctx-item-untrusted (funcall by-content "the member prefers mornings"))))))

(test ensure-schema-can-mark-old-thread-observations-untrusted
  "With :LEGACY-UNTRUSTED, the call that adds the UNTRUSTED column marks every thread observation
already in the table untrusted, and leaves facts about the subject alone. A later call with the
flag changes nothing, so it cannot mark a new trusted row. Control: without the flag, the old
thread observation reads as trusted."
  (dolist (legacy '(t nil))
    (with-store (store)
      (let ((old-thread (mem:remember store "member-43" "From a window." :thread "conv-43" :provenance (test-provenance)))
            (old-fact (mem:remember store "member-43" "Likes tea." :provenance (test-provenance)))
            (c (mdb::store-source store))
            (read (lambda (o) (find (mem:observation-id o) (mem:observations-of store "member-43" :thread :all)
                                    :key #'mem:observation-id :test #'string=))))
        (conn:exec c (format nil "ALTER TABLE ~A DROP COLUMN untrusted" (mdb:store-table store)))
        (mdb:ensure-schema store :legacy-untrusted legacy)
        (is (eq legacy (mem:observation-untrusted-p (funcall read old-thread)))
            "with :legacy-untrusted ~S" legacy)
        (is-false (mem:observation-untrusted-p (funcall read old-fact)) "a subject fact is left alone")
        (let ((new (mem:remember store "member-43" "A new window." :thread "conv-43" :provenance (test-provenance 2))))
          (mdb:ensure-schema store :legacy-untrusted t)
          (is-false (mem:observation-untrusted-p (funcall read new)) "a later call marks nothing"))))))
