;;;; mnemosyne.asd --- system definition for Mnemosyne
;;;;
;;;; Mnemosyne: the bitemporal data layer for the codelisperer ecosystem -- an
;;;; Ecto-like schema/query DSL + migrations + connection, backend-neutral behind a
;;;; neutral protocol (the PostgreSQL wire protocol; XTDB 2, which speaks PG wire).
;;;; Named for the Titaness of memory (mother of the Muses): it remembers all of
;;;; history -- valid-time (when a fact was true) AND transaction-time (when the
;;;; system learned it). Typed core in Coalton (schema/query types); effectful
;;;; shell in CL (IO). Praxeon's *Kairos* (budgeted, bitemporal agent memory)
;;;; leverages and extends it.

(defsystem "mnemosyne"
  :description "The bitemporal data layer (Ecto-like) for Common Lisp / Coalton."
  :author "Bob <eternal.recursion@proton.me>"
  :license "MIT"
  :version "0.0.0"
  :depends-on ("coalton"
               "aion/secret"      ; mnemosyne/conn's package names it SEC; postgres.lisp calls sec:reveal
               "aion/log"       ; neutral logging facade (leftward dep: aion is left of mnemosyne)
               "aion/clock"     ; the monotonic clock + v6 ids behind mnemosyne/id (pre-publication issue 96)
               "aion/secret/types" ; the DB password as an opaque field, not a printable String (pre-publication issue 209)
               "aion/dynamic"   ; unblock-interrupts, first in the connect thread (#541, #959)
               "alexandria"
               "dbi"            ; CL-DBI: the DB-independent API (the neutral substrate)
               "quri")          ; percent-decoding for DATABASE_URL (already in the tree, via hyperion)
  ;; NO DATABASE DRIVER (#1427). Each backend is a system of its own, mnemosyne/sqlite and
  ;; mnemosyne/postgres, below, and an application depends on the ones it uses. An image that
  ;; uses only SQLite then carries no Postgres client, which was about 28 MB of its heap. An
  ;; application that names neither still builds, and its first CONNECT signals
  ;; DB-DRIVER-NOT-LOADED, naming the system to add.
  :serial t
  :components ((:module "src"
                :serial t
                :components ((:file "packages")
                             (:file "backend")   ; typed neutral store protocol (Coalton)
                             (:file "field")     ; typed field-type vocabulary (Coalton)
                             (:file "field-shell") ; its refusals, as conditions (CL) -- pre-publication issue 334
                             (:file "entity")    ; typed entity metadata: DTO trait + touch (Coalton)
                             (:file "id")        ; time-ordered UUID/vid + touch! (CL)
                             (:file "url")       ; DATABASE_URL -> a typed Backend (CL)
                             (:file "param")     ; what a bound value MEANS, per backend
                             (:file "conn")      ; connect/exec/query/txn over CL-DBI (CL)
                             (:file "migrate")   ; the migration runner (CL)
                             (:file "query")     ; HoneySQL-style data->SQL builder (CL)
                             (:file "parse")     ; SQL string -> query data (inverse of sql)
                             (:file "derived")   ; staleness of a derived value (CL) -- ADR-0002
                             (:file "schema")    ; Ecto-style schema defs + DDL gen (CL)
                             (:file "ddl")       ; DDL as data: index/drop/alter per dialect (CL)
                             (:file "introspect") ; live table vs defschema: drift as data (CL)
                             (:file "changeset") ; cast + validate + bridge to queries (CL)
                             (:file "mnemosyne"))))
  :in-order-to ((test-op (test-op "mnemosyne/tests"))))

(defsystem "mnemosyne/sqlite"
  :description "Mnemosyne's SQLite backend: the cl-dbi SQLite driver and what mnemosyne does on it."
  :author "Bob <eternal.recursion@proton.me>"
  :license "MIT"
  ;; #1427. An application that uses SQLite depends on this as well as on mnemosyne.
  :depends-on ("mnemosyne"
               "aion/log"       ; the connect line and the library line
               "dbi"
               "dbd-sqlite3"    ; cl-dbi's SQLite driver, over cl-sqlite
               "cffi")          ; sqlite-library.lisp asks which file holds sqlite3_open (#129); already here via cl-sqlite
  :serial t
  :components ((:module "src"
                :serial t
                :components ((:file "sqlite-library") ; which SQLite file is loaded, and its version -- #129
                             (:file "sqlite")))))

(defsystem "mnemosyne/no-driver/tests"
  :description "mnemosyne loads without a database driver, and CONNECT names the system to load (#1427)."
  :author "Bob <eternal.recursion@proton.me>"
  :license "MIT"
  ;; NEITHER BACKEND SYSTEM, deliberately: the suite tests their absence. Adding one here makes
  ;; every check in it fail.
  :depends-on ("mnemosyne" "fiveam")
  :components ((:file "tests/no-driver"))
  :perform (test-op (o c) (uiop:symbol-call :mnemosyne/no-driver/tests :run-tests)))

(defsystem "mnemosyne/postgres"
  :description "Mnemosyne's Postgres backend: the cl-dbi Postgres driver and what mnemosyne does on it."
  :author "Bob <eternal.recursion@proton.me>"
  :license "MIT"
  ;; #1427. An application that uses Postgres depends on this as well as on mnemosyne.
  :depends-on ("mnemosyne"
               "aion/log"       ; the connect line
               "aion/secret"    ; postgres.lisp calls sec:reveal on the backend password
               "dbi"
               "dbd-postgres")  ; PostgreSQL over the WIRE (cl-postgres, no libpq); XTDB 2 rides it
  ;; NOT cl+ssl, deliberately. cl-postgres resolves it at connect time rather than at
  ;; load time, so TLS is available to any image whose APPLICATION depends on it, and
  ;; mnemosyne does not put OpenSSL -- a native library -- on the load path of every
  ;; image that touches a database. Same doctrine as pre-publication issue 139 for the HTTP server; the
  ;; failure it avoids is ADR-0011's (a bundle that dies on a missing .so).
  :components ((:module "src" :components ((:file "postgres")))))


(defsystem "mnemosyne/examples/contacts/tests"
  :description "The contacts example's cast -> validate path (#94)."
  :author "Bob <eternal.recursion@proton.me>"
  :license "MIT"
  ;; DEFINED HERE, WHILE THE APP IT TESTS IS NOT (pre-publication issue 357). `contacts' keeps its own
  ;; contacts.asd and its own cons.lisp deliberately: it is the `cons init contacts
  ;; --template cli' demo, and being a standalone project with its own .asd is the property
  ;; the example exists to demonstrate. So the app system is named for WHAT IT IS and stays
  ;; where it is; only this suite is named for WHERE IT LIVES.
  ;;
  ;; The asymmetry with `hyperion/examples/active-search' is therefore not an inconsistency
  ;; to tidy away: those examples are in-tree and not standalone, so they are named for
  ;; where they live. This one is not. Anyone "fixing" the difference would delete the
  ;; point of the example to make two names match.
  ;;
  ;; WHY THE NAME MATTERS AT ALL: `scripts/check-readme-counts.lisp' attributes a suite to a
  ;; framework by the segment before the first slash. As `contacts/tests' it answered
  ;; `contacts', which has no row in the README Status table, so its checks reached the
  ;; headline total without reaching any row and the table stopped summing to itself -- the
  ;; same signature klio produced. As `mnemosyne/examples/contacts/tests' it answers
  ;; `mnemosyne' and lands in that row, with no change to the checker.
  :depends-on ("contacts" "mnemosyne" "mnemosyne/sqlite" "mnemosyne/postgres" "fiveam")  ; changeset-tests.lisp calls mnemosyne/changeset:
  :serial t
  :components ((:module "examples/contacts/tests"
                :serial t
                :components ((:file "changeset-tests"))))
  :perform (test-op (o c) (uiop:symbol-call :mnemosyne/examples/contacts/tests :run-tests)))

(defsystem "mnemosyne/jobs"
  :description "aion/schedule's job store in a database: schedules, leases and the run log on Postgres or SQLite (#689)."
  :author "Bob <eternal.recursion@proton.me>"
  :license "MIT"
  :version "0.0.0"
  ;; An aux system, so mnemosyne's core does not load the scheduler.
  :depends-on ("mnemosyne" "aion/schedule")
  :components ((:file "src/jobs"))
  :in-order-to ((test-op (test-op "mnemosyne/jobs/tests"))))

(defsystem "mnemosyne/jobs/tests"
  :description "mnemosyne/jobs on SQLite, and on Postgres when MNEMOSYNE_TEST_PG_URL is set (#689)."
  ;; aion/schedule/tests for the store contract the in-memory store is held to.
  :depends-on ("mnemosyne/jobs" "mnemosyne" "mnemosyne/sqlite" "mnemosyne/postgres" "aion/schedule" "aion/schedule/tests" "fiveam")
  :components ((:file "tests/jobs-tests"))
  :perform (test-op (o c) (uiop:symbol-call :mnemosyne/jobs/tests :run-tests)))

(defsystem "mnemosyne/test-template"
  :description "Test support: migrate one SQLite database per test run and copy it for each test."
  :author "Bob <eternal.recursion@proton.me>"
  :license "MIT"
  ;; #1047. An app loads this in its test system only. The copy uses SQLite's backup API
  ;; through cffi, on the database handle cl-sqlite keeps; cl-sqlite arrives with
  ;; mnemosyne/sqlite's dbd-sqlite3, the way that system reads the same handle.
  :depends-on ("mnemosyne" "mnemosyne/sqlite" "dbi" "cffi")
  :components ((:file "tests/test-template")))

(defsystem "mnemosyne/tests"
  :description "Test suite for Mnemosyne."
  :depends-on ("aion/fs" "mnemosyne" "mnemosyne/sqlite" "mnemosyne/postgres" "aion/secret" "aion/clock" "aion/log" "fiveam"   ; entity.lisp and backends.lisp
               "aion/test-threads"    ; pool.lisp joins its threads with a deadline (#325)
               "log4cl"               ; migrate.lisp puts the log's setup back after capturing it (#1046)
               "mnemosyne/test-template")  ; template.lisp (#1047)
  :serial t
  :components ((:module "tests"
                :serial t
                :components ((:file "query")
                             ;; backends FIRST after query (which defines the package):
                             ;; every suite below may be backend-parameterised, and the
                             ;; runner + coverage banner live here (pre-publication issue 176).
                             (:file "backends")
                             (:file "field-type")
                             (:file "schema")
                             (:file "ddl")
                             (:file "jet")          ; the Jet dialect of query (#1061)
                             (:file "introspect")
                             (:file "entity")
                             (:file "url")
                             (:file "param")
                             (:file "one-statement") ; exec refuses two statements (#1170)
                             (:file "sqlite-busy")
                             (:file "sqlite-rewrite")  ; map-query and the in-place re-encode (#425)
                             (:file "pool")         ; uses sqlite-busy's helpers (#325)
                             (:file "timeouts")     ; Postgres connect and statement timeouts (#959)
                             (:file "sqlite-library")
                             (:file "migrate")      ; what MIGRATE logs (#1046)
                             (:file "template")     ; mnemosyne/test-template (#1047)
                             (:file "smoke"))))
  :perform (test-op (o c) (uiop:symbol-call :mnemosyne/tests :run-tests)))
