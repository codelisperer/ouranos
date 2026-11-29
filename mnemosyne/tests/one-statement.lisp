;;;; one-statement.lisp --- EXEC refuses text with more than one statement (#1170)
;;;;
;;;; An app that runs SQL a user has reviewed checks the text itself, and relies on the database
;;;; refusing a second statement as well. On Postgres the server refuses it, because cl-postgres
;;;; sends every statement through the extended protocol, which takes one statement per message;
;;;; on SQLite cl-sqlite refuses it. These tests pin that on each backend, so a driver update that
;;;; moved to Postgres's simple-query protocol, which runs every statement in the text, would fail
;;;; here instead of quietly removing the protection.

(in-package #:mnemosyne/tests)
(in-suite mnemosyne)

(defun %refusal (conn sql &rest params)
  "The DB-ERROR EXEC signals for SQL with PARAMS, or NIL when it did not signal."
  (handler-case (progn (apply #'mnemosyne/conn:exec conn sql params) nil)
    (mnemosyne/conn:db-error (e) e)))

(defun %table-readable-p (conn table)
  (handler-case (progn (mnemosyne/conn:query conn (format nil "SELECT count(*) FROM ~A" table)) t)
    (mnemosyne/conn:db-error () nil)))

(test a-string-with-two-statements-is-refused-and-neither-runs
  "Two statements separated by a semicolon are refused, with and without parameters and as DDL,
and neither runs: no row is added and no table is made. One statement on the same connection
runs, as does one followed only by whitespace or a comment. The error says why. On SQLite the
connection still closes afterwards: cl-sqlite's own
refusal left a statement unfinalized, and WITH-EACH-BACKEND's disconnect then failed with
SQLITE_BUSY."
  (with-each-backend (c)
    (mnemosyne/conn:exec c "DROP TABLE IF EXISTS one_stmt_t")
    (mnemosyne/conn:exec c "DROP TABLE IF EXISTS one_stmt_a")
    (mnemosyne/conn:exec c "DROP TABLE IF EXISTS one_stmt_b")
    (mnemosyne/conn:exec c "CREATE TABLE one_stmt_t (x integer)")
    (let ((refusals
            (list (%refusal c "INSERT INTO one_stmt_t VALUES (1); INSERT INTO one_stmt_t VALUES (2)")
                  (%refusal c "INSERT INTO one_stmt_t VALUES (?); INSERT INTO one_stmt_t VALUES (2)" 3)
                  (%refusal c "CREATE TABLE one_stmt_a (x integer); CREATE TABLE one_stmt_b (x integer)"))))
      (dolist (r refusals)
        (is* (typep r 'mnemosyne/conn:db-error) "two statements were refused: ~S" r)
        (when r
          (let ((report (princ-to-string r)))
            (is* (if (eq *current-dialect* :postgres)
                     (search "42601" report)
                     (search "more than one SQL statement" report))
                 "and the error says why: ~A" report)))))
    (is* (equal '((:|n| 0))
                (mnemosyne/conn:query c "SELECT count(*) AS n FROM one_stmt_t"))
         "neither INSERT ran")
    (is* (not (%table-readable-p c "one_stmt_a")) "the first CREATE did not run")
    (is* (not (%table-readable-p c "one_stmt_b")) "nor the second")
    (mnemosyne/conn:exec c "INSERT INTO one_stmt_t VALUES (7)")
    (is* (equal '((:|n| 1)) (mnemosyne/conn:query c "SELECT count(*) AS n FROM one_stmt_t"))
         "control: one statement runs")
    ;; The SQLite check looks only at text with a semicolon, so these two must still run there.
    (mnemosyne/conn:exec c "INSERT INTO one_stmt_t VALUES (8);")
    (is* (equal '((:|n| 2)) (mnemosyne/conn:query c "SELECT count(*) AS n FROM one_stmt_t"))
         "control: one statement ending in a semicolon runs")
    (is* (equal '((:|s| "a;b")) (mnemosyne/conn:query c "SELECT 'a;b' AS s"))
         "control: a semicolon inside a string literal is not a second statement")
    ;; #1379 review: whitespace or a comment after the one statement is not a second one, on
    ;; either backend, and a non-ASCII literal before it must survive the octet arithmetic.
    (mnemosyne/conn:exec c (format nil "INSERT INTO one_stmt_t VALUES (9);~%"))
    (mnemosyne/conn:exec c "INSERT INTO one_stmt_t VALUES (10); -- note")
    (is* (equal '((:|n| 4)) (mnemosyne/conn:query c "SELECT count(*) AS n FROM one_stmt_t"))
         "control: a trailing newline and a trailing comment run")
    (is* (equal '((:|s| "ünïcødé ✓")) (mnemosyne/conn:query c (format nil "SELECT 'ünïcødé ✓' AS s;~%")))
         "control: a non-ASCII literal before the semicolon comes back whole")
    (is* (typep (%refusal c "SELECT 'ünï' AS s; SELECT 2") 'mnemosyne/conn:db-error)
         "a non-ASCII literal does not hide a second statement")
    (mnemosyne/conn:exec c "DROP TABLE one_stmt_t")))
