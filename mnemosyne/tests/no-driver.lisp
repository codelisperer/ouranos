;;;; no-driver.lisp --- mnemosyne loads without a database driver, and CONNECT says which to load (#1427)
;;;;
;;;; This suite's system, mnemosyne/no-driver/tests, depends on mnemosyne and fiveam and on
;;;; neither backend system, and the gate runs every suite in an image of its own, so no driver is
;;;; loaded in the image these checks run in. That absence is what they test, which is why they
;;;; are not in mnemosyne/tests: that suite loads both backends, so it cannot see a core that
;;;; quietly brings a driver back.

(cl:defpackage #:mnemosyne/no-driver/tests
  (:use #:cl #:fiveam)
  (:local-nicknames (#:conn #:mnemosyne/conn)
                    (#:url #:mnemosyne/url))
  (:export #:run-tests))

(in-package #:mnemosyne/no-driver/tests)

(def-suite no-driver
  :description "The mnemosyne core, loaded with neither mnemosyne/sqlite nor mnemosyne/postgres.")
(in-suite no-driver)

(defparameter +driver-packages+
  '("SQLITE" "SQLITE-FFI" "DBD.SQLITE3" "CL-POSTGRES" "DBD.POSTGRES")
  "The packages of cl-sqlite, dbd-sqlite3, cl-postgres and dbd-postgres.")

(defparameter +driver-systems+ '("dbd-sqlite3" "dbd-postgres" "cl-postgres" "sqlite"))

(defun %loaded-driver-packages ()
  (remove-if-not #'find-package +driver-packages+))

(defun %refusal (database-url)
  "The DB-DRIVER-NOT-LOADED that CONNECT signals for DATABASE-URL, or NIL if it signals nothing.
Any other condition is left to fail the test that called this."
  (handler-case
      (let ((connection (conn:connect (url:backend-from-url database-url))))
        (ignore-errors (conn:disconnect connection))
        nil)
    (conn:db-driver-not-loaded (c) c)))

(test the-mnemosyne-system-declares-no-database-driver
  ;; Read from the system definition, so a driver added back to mnemosyne's :depends-on fails
  ;; here by name, before the size of an image shows it.
  (let ((declared (asdf:system-depends-on (asdf:find-system "mnemosyne"))))
    (is (notany (lambda (d) (and (stringp d) (uiop:string-prefix-p "dbd-" d))) declared)
        "mnemosyne declares ~S" declared)))

(test loading-mnemosyne-loads-no-driver-package
  (is (null (%loaded-driver-packages))
      "after loading mnemosyne alone, these driver packages exist: ~S" (%loaded-driver-packages)))

(test connect-to-sqlite-without-its-system-names-mnemosyne/sqlite
  (let ((c (%refusal "sqlite://:memory:")))
    (is (typep c 'conn:db-driver-not-loaded))
    (when c
      (is (typep c 'conn:db-error) "an app's handler for DB-ERROR also sees this")
      (is (equal "sqlite" (conn:db-driver-not-loaded-backend c)))
      (is (equal "mnemosyne/sqlite" (conn:db-driver-not-loaded-system c)))
      (is (search "\"mnemosyne/sqlite\"" (princ-to-string c))
          "the report names the system to add: ~A" c))))

(test connect-to-postgres-without-its-system-names-mnemosyne/postgres
  ;; Port 1 on the loopback: were a driver to try, it would fail to connect, which is a different
  ;; condition from the one asserted, so the test cannot pass by reaching a server.
  (let ((c (%refusal "postgres://user:pw@127.0.0.1:1/db")))
    (is (typep c 'conn:db-driver-not-loaded))
    (when c
      (is (equal "postgres" (conn:db-driver-not-loaded-backend c)))
      (is (equal "mnemosyne/postgres" (conn:db-driver-not-loaded-system c)))
      (is (search "\"mnemosyne/postgres\"" (princ-to-string c))
          "the report names the system to add: ~A" c))))

(test a-refused-connect-loads-no-driver
  ;; cl-dbi loads a driver it is asked for by name, through ASDF (DBI:CONNECT :SQLITE3 loads
  ;; dbd-sqlite3). That works where the tree's sources are and fails in a delivered image, so
  ;; CONNECT must refuse before cl-dbi is asked. If it did not, this image would gain the driver
  ;; here and the refusal tests above would not have seen it.
  (%refusal "sqlite://:memory:")
  (%refusal "postgres://user:pw@127.0.0.1:1/db")
  (is (null (%loaded-driver-packages))
      "after the refused connects, these driver packages exist: ~S" (%loaded-driver-packages))
  (dolist (system +driver-systems+)
    (is (not (asdf:component-loaded-p system)) "ASDF has loaded ~A" system)))

(defun run-tests ()
  (run! 'no-driver))
