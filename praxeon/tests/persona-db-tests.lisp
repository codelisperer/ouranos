;;;; persona-db-tests.lisp --- the database persona store on SQLite and Postgres (#1547).
;;;;
;;;; Every test runs on an in-memory SQLite database, and again on Postgres when
;;;; MNEMOSYNE_TEST_PG_URL is set. RUN-TESTS prints the Postgres coverage in the form
;;;; scripts/verify-tree.lisp reads, so a run without Postgres says so instead of reading as a
;;;; pass.

(cl:defpackage #:praxeon/persona-db/tests
  (:use #:cl #:fiveam)
  (:local-nicknames (#:pdb #:praxeon/persona-db)
                    (#:p #:praxeon/persona)
                    (#:conn #:mnemosyne/conn)
                    (#:be #:mnemosyne/backend)
                    (#:url #:mnemosyne/url))
  (:export #:run-tests))

(in-package #:praxeon/persona-db/tests)

(def-suite persona-db :description "Local persona definitions kept in a database (#1547).")
(def-suite persona-db-postgres :description "The same checks on Postgres.")
(in-suite persona-db)

(defun %pg-url () (uiop:getenv "MNEMOSYNE_TEST_PG_URL"))

(defun run-tests ()
  "Run the SQLite and Postgres suites and print the Postgres coverage in the form
scripts/verify-tree.lisp reads."
  (let* ((sqlite (run 'persona-db))
         (postgres (run 'persona-db-postgres))
         (all (append sqlite postgres)))
    (explain! all)
    (if (%pg-url)
        (format t "~&BACKEND-CHECKS postgres ~D~%"
                (count-if-not (lambda (r) (typep r 'fiveam::test-skipped)) postgres))
        (format t "~&BACKEND-CHECKS postgres SKIPPED (MNEMOSYNE_TEST_PG_URL is not set)~%"))
    (finish-output)
    (results-status all)))

(defun %table ()
  (format nil "praxeon_personas_~36R" (random (expt 2 40) (make-random-state t))))

(defun call-with-sqlite-store (function)
  (let ((c (conn:connect (be:make-sqlite ":memory:"))))
    (unwind-protect (funcall function (pdb:make-db-persona-store c :ensure t))
      (conn:disconnect c))))

(defun call-with-postgres-store (function)
  (if (not (%pg-url))
      (skip "MNEMOSYNE_TEST_PG_URL is not set -- this says nothing about Postgres")
      (let ((c (conn:connect (url:backend-from-url (%pg-url))))
            (table (%table)))
        (unwind-protect (funcall function (pdb:make-db-persona-store c :table table :ensure t))
          (ignore-errors (conn:exec c (format nil "DROP TABLE IF EXISTS ~A" table)))
          (conn:disconnect c)))))

(defmacro backend-test (name (store) &body body)
  "Define NAME/SQLITE in PERSONA-DB and NAME/POSTGRES in PERSONA-DB-POSTGRES, each running BODY
with STORE bound to a fresh store on that backend."
  `(progn
     (test (,(intern (format nil "~A/SQLITE" name)) :suite persona-db)
       (call-with-sqlite-store (lambda (,store) ,@body)))
     (test (,(intern (format nil "~A/POSTGRES" name)) :suite persona-db-postgres)
       (call-with-postgres-store (lambda (,store) ,@body)))))

(defparameter +editor+
  "format: 1
id: editor
locale: en
name: Vera Lind
title: Editor
title[ru]: Редактор
summary: Reads a draft and says what to cut.
accent: #3366cc
means: search, read-document

--- role
You edit drafts for clarity.	✓ naïve

--- must-not
Rewrite the user's sentences.
Invent quotations.
")

(defun editor (&key (name "Vera Lind"))
  (let ((e (p:parse-persona +editor+)))
    (setf (p:persona-name e) name)
    e))

(backend-test a-stored-definition-reads-back-with-its-version (store)
  (let ((e (editor)))
    (setf (p:persona-origin e) :edited
          (p:persona-base-version e) (p:persona-version (editor)))
    (p:persona-put store e)
    (let ((back (p:persona-get store "editor")))
      (is (equal (p:persona-version e) (p:persona-version back)) "the same version")
      (is (equal (p:persona-text e) (p:persona-text back)) "the same canonical text")
      (is (equal "Редактор" (p:localized (p:persona-title back) "ru" "en")))
      (is (eq :edited (p:persona-origin back)))
      (is (equal (p:persona-version (editor)) (p:persona-base-version back))))
    (is (null (p:persona-get store "other")))))

(backend-test putting-an-id-again-replaces-it (store)
  (p:persona-put store (editor))
  (p:persona-put store (editor :name "Vera"))
  (is (equal "Vera" (p:persona-name (p:persona-get store "editor"))))
  (is (equal '("editor") (mapcar #'p:persona-id (p:persona-list store)))))

(backend-test list-is-by-id-and-delete-says-whether-there-was-one (store)
  (let ((b (editor)))
    (setf (p:persona-id b) "b-second" (p:persona-origin b) :authored)
    (p:persona-put store b))
  (p:persona-put store (editor))
  (is (equal '("b-second" "editor") (mapcar #'p:persona-id (p:persona-list store))))
  (is (equal '(:authored :shipped) (mapcar #'p:persona-origin (p:persona-list store))))
  (is-true (p:persona-delete store "editor"))
  (is-false (p:persona-delete store "editor"))
  (is (equal '("b-second") (mapcar #'p:persona-id (p:persona-list store)))))

(backend-test a-library-over-the-database-edits-and-reverts (store)
  (let ((lib (p:make-library :shipped (list (editor)) :store store)))
    (p:edit-persona lib (editor :name "Vera"))
    (is (eq :unchanged (nth-value 1 (p:persona-diff lib "editor"))))
    (let ((authored (p:author-persona lib (editor :name "Mine"))))
      (is (equal "Mine" (p:persona-name (p:resolve-persona lib (p:persona-id authored))))))
    (p:persona-revert lib "editor")
    (is (eq :shipped (p:persona-origin (p:resolve-persona lib "editor"))))))

(defun desk (&key (name "The Desk"))
  (p:parse-team (format nil "format: 1~%id: desk~%locale: en~%name: ~A~%title: Editors~%summary: They edit.~%members: editor~%lead: editor~%~%--- brief~%Работайте вместе.~%" name)))

(defun call-with-team-store (personas function)
  "Call FUNCTION with a store of teams in the database of PERSONAS, a store of personas."
  (let ((table (%table)))
    (unwind-protect (funcall function (pdb:make-db-team-store (pdb::store-source personas) :table table :ensure t))
      (ignore-errors (conn:exec (pdb::store-source personas) (format nil "DROP TABLE IF EXISTS ~A" table))))))

(backend-test a-library-keeps-its-teams-in-the-database (store)
  (call-with-team-store store
    (lambda (teams)
      (let ((lib (p:make-library :shipped (list (editor)) :store store :teams (list (desk)) :team-store teams)))
        (p:edit-team lib (desk :name "Ours"))
        (let ((back (p:resolve-team lib "desk")))
          (is (equal (p:team-text (desk :name "Ours")) (p:team-text back)))
          (is (eq :edited (p:team-origin back)))
          (is (equal (p:team-version (desk)) (p:team-base-version back))))
        (is (eq :unchanged (nth-value 1 (p:team-diff lib "desk"))))
        (let ((id (p:team-id (p:author-team lib (desk :name "Mine")))))
          (is (equal (list "desk" id) (mapcar #'p:team-id (p:list-teams lib))))
          (is-true (p:delete-team lib id)))
        (is (null (p:persona-list store)) "no team is among the personas")
        (p:team-revert lib "desk")
        (is (null (p:persona-list teams)))))))

(test a-store-over-a-pool-borrows-a-connection-for-each-operation
  (let* ((file (namestring (uiop:tmpize-pathname
                            (merge-pathnames (format nil "personas-~36R.db" (random (expt 2 40) (make-random-state t)))
                                             (uiop:temporary-directory)))))
         (pool (conn:make-pool (be:make-sqlite file) :size 3)))
    (unwind-protect
         (let ((store (pdb:make-db-persona-store pool :ensure t)))
           (p:persona-put store (editor))
           (is (equal "Vera Lind" (p:persona-name (p:persona-get store "editor"))))
           (is (<= (conn:pool-open-count pool) 3)))
      (conn:close-pool pool)
      (ignore-errors (delete-file file)))))

(test a-table-name-that-is-not-an-identifier-is-refused
  (signals error (pdb:personas-ddl :table "personas; DROP TABLE x"))
  (signals error (pdb:make-db-persona-store nil :table "")))
