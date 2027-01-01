;;;; persona-db.lisp --- local persona definitions kept in a database through mnemosyne (#1547).
;;;;
;;;; The same protocol as praxeon/persona's memory store, for an app whose users' edited and
;;;; authored personas must outlive the process. An aux system, like praxeon/results-db, so that
;;;; praxeon's core keeps no datastore of its own. Postgres and SQLite run the same plain SQL.
;;;;
;;;; A ROW HOLDS THE DEFINITION AS ITS CANONICAL TEXT (PERSONA-TEXT), and is read back with
;;;; PARSE-PERSONA, the reader for shipped files. So a stored definition has the version it had
;;;; when it was saved, and there is one reader for definitions, not two. ORIGIN and BASE_VERSION
;;;; are columns of their own because they are not part of the definition.
;;;;
;;;; THE STORE TAKES A CONNECTION OR A POOL, as praxeon/results-db does: over one connection
;;;; every operation holds the store's lock, and over a mnemosyne pool each operation borrows a
;;;; connection for its own extent.

(cl:defpackage #:praxeon/persona-db
  (:use #:cl)
  (:local-nicknames (#:p #:praxeon/persona)
                    (#:conn #:mnemosyne/conn)
                    (#:param #:mnemosyne/param)
                    (#:bt #:bordeaux-threads))
  (:documentation
   "A PRAXEON/PERSONA:PERSONA-STORE in a database through mnemosyne (#1547).
MAKE-DB-PERSONA-STORE over a connection or a pool; :ENSURE creates the table.")
  (:export #:db-persona-store #:make-db-persona-store #:ensure-schema #:personas-ddl #:*table*
           #:db-team-store #:make-db-team-store #:*team-table*))

(in-package #:praxeon/persona-db)

(defvar *table* "praxeon_personas" "Default table name for local persona definitions.")

(defvar *team-table* "praxeon_persona_teams" "Default table name for local team definitions.")

(defclass db-persona-store (p:persona-store)
  ((source :initarg :source :reader store-source)
   (table :initarg :table :reader store-table)
   (lock :initform (bt:make-recursive-lock "praxeon-persona-db") :reader store-lock))
  (:documentation "Local persona definitions in TABLE, over a mnemosyne connection or pool
(SOURCE)."))

(defclass db-team-store (db-persona-store) ()
  (:documentation "Local team definitions in TABLE, a table of the same form as a DB-PERSONA-STORE's."))

(defun call-with-connection (store function)
  "Call FUNCTION with a connection for one operation of STORE: the store's connection under its
lock, or one borrowed from its pool."
  (let ((source (store-source store)))
    (if (conn:poolp source)
        (conn:with-connection (c source) (funcall function c))
        (bt:with-recursive-lock-held ((store-lock store)) (funcall function source)))))

(defmacro with-connection ((var store) &body body)
  `(call-with-connection ,store (lambda (,var) ,@body)))

(defun %check-table-name (table)
  (unless (and (stringp table) (plusp (length table))
               (every (lambda (ch) (or (alphanumericp ch) (char= ch #\_))) table))
    (error "praxeon/persona-db: a table name is letters, digits and underscores, not ~S" table))
  table)

(defun personas-ddl (&key (table *table*))
  "The CREATE TABLE statement for TABLE, the same on Postgres and SQLite, for an app that folds
it into its own migrations instead of calling ENSURE-SCHEMA."
  (format nil "CREATE TABLE IF NOT EXISTS ~A (id TEXT PRIMARY KEY, definition TEXT NOT NULL, origin TEXT NOT NULL, base_version TEXT, updated_at BIGINT NOT NULL)"
          (%check-table-name table)))

(defun ensure-schema (store)
  "Create STORE's table when it is absent. Returns STORE."
  (with-connection (c store)
    (conn:exec c (personas-ddl :table (store-table store))))
  store)

(defun make-db-persona-store (source &key (table *table*) ensure)
  "A persona store in TABLE over SOURCE, a mnemosyne connection or pool. With ENSURE, creates
the table."
  (let ((store (make-instance 'db-persona-store :source source
                                                :table (%check-table-name table))))
    (when ensure (ensure-schema store))
    store))

(defun make-db-team-store (source &key (table *team-table*) ensure)
  "A store of teams in TABLE over SOURCE, for MAKE-LIBRARY's :TEAM-STORE. With ENSURE, creates the table."
  (let ((store (make-instance 'db-team-store :source source :table (%check-table-name table))))
    (when ensure (ensure-schema store))
    store))

(defgeneric read-definition (store text source)
  (:documentation "The definition whose canonical text is TEXT, a row of STORE that SOURCE names.")
  (:method ((store db-persona-store) text source) (p:parse-persona text :source source))
  (:method ((store db-team-store) text source) (p:parse-team text :source source)))

(defgeneric set-provenance (definition origin base-version)
  (:documentation "Give DEFINITION the ORIGIN and the BASE-VERSION its row holds; return it.")
  (:method ((d p:persona) origin base-version)
    (setf (p:persona-origin d) origin (p:persona-base-version d) base-version)
    d)
  (:method ((d p:team) origin base-version)
    (setf (p:team-origin d) origin (p:team-base-version d) base-version)
    d))

(defparameter +origins+ '(:shipped :edited :authored))

(defun %origin-text (origin)
  (unless (member origin +origins+)
    (error "praxeon/persona-db: a definition's origin is one of ~S, not ~S" +origins+ origin))
  (string-downcase (symbol-name origin)))

(defun %row-definition (store row)
  (let* ((id (param:row-value row :id))
         (definition (read-definition store (param:row-value row :definition)
                                      (format nil "~A row ~A" (store-table store) id)))
         (origin (find (param:row-value row :origin) +origins+
                       :key (lambda (o) (string-downcase (symbol-name o))) :test #'equal))
         (base (param:row-value row :base_version)))
    (unless origin
      (error "praxeon/persona-db: the row ~S in ~A has the origin ~S" id (store-table store)
             (param:row-value row :origin)))
    (set-provenance definition origin (and (stringp base) base))))

(defmethod p:persona-get ((store db-persona-store) id)
  (let ((row (first (with-connection (c store)
                      (conn:query c (format nil "SELECT id, definition, origin, base_version FROM ~A WHERE id = ?"
                                            (store-table store))
                                  id)))))
    (and row (%row-definition store row))))

(defmethod p:persona-put ((store db-persona-store) persona)
  (let ((id (p:definition-id persona))
        (text (p:definition-text persona))
        (origin (%origin-text (p:definition-origin persona))))
    (with-connection (c store)
      (conn:exec c (format nil "INSERT INTO ~A (id, definition, origin, base_version, updated_at) VALUES (?, ?, ?, ?, ?) ON CONFLICT (id) DO UPDATE SET definition = excluded.definition, origin = excluded.origin, base_version = excluded.base_version, updated_at = excluded.updated_at"
                           (store-table store))
                 id text origin (p:definition-base-version persona) (get-universal-time))))
  persona)

(defmethod p:persona-list ((store db-persona-store))
  (mapcar (lambda (row) (%row-definition store row))
          (with-connection (c store)
            (conn:query c (format nil "SELECT id, definition, origin, base_version FROM ~A ORDER BY id"
                                  (store-table store))))))

(defmethod p:persona-delete ((store db-persona-store) id)
  (with-connection (c store)
    (let ((n (param:row-value
              (first (conn:query c (format nil "SELECT count(*) AS n FROM ~A WHERE id = ?"
                                           (store-table store))
                                 id))
              :n)))
      (conn:exec c (format nil "DELETE FROM ~A WHERE id = ?" (store-table store)) id)
      (plusp n))))
