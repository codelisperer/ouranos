;;;; sqlite.lisp --- the SQLite backend for mnemosyne/conn: the system mnemosyne/sqlite (#1427).
;;;;
;;;; Everything in mnemosyne that names the SQLite driver's packages (cl-sqlite's SQLITE and
;;;; SQLITE-FFI, and dbd-sqlite3's DBD.SQLITE3) is in this file, so the mnemosyne core loads with
;;;; no SQLite driver. An app that uses SQLite puts "mnemosyne/sqlite" in its :depends-on; one
;;;; that does not is delivered without the driver. The methods here are on the generic
;;;; functions conn.lisp declares, and the file is in conn's package so that it can use conn's
;;;; internal helpers, as the code did when it was part of conn.lisp.

(in-package #:mnemosyne/conn)

(defvar *sqlite-library-logged* nil
  "True once CONNECT has logged which SQLite library this image uses (#129). Once per image,
because the library cannot change while the image runs.")

(defun %log-sqlite-library-once ()
  "Log, at :info and once per image, the SQLite library file and version the first SQLite
connection runs on. Logged when things work, not only when they fail: a working connection
through the wrong library looks exactly like one through the right library, and this line is
where the difference shows."
  (unless *sqlite-library-logged*
    (setf *sqlite-library-logged* t)
    (destructuring-bind (&key path version error) (mnemosyne/sqlite-library:loaded-library)
      (if error
          (log:info "db sqlite library unknown" :reason error)
          (log:info "db sqlite library" :version version :path path)))))

(defun %sqlite-one-statement (connection sql context)
  "SQL as it is to be given to the driver on CONNECTION, after checking that it is one statement
(#1170). On anything but SQLite, and for text with no semicolon, it is SQL unchanged.

On SQLite, SQL is prepared once with sqlite3_prepare_v2, the text after the first statement is
read, and the statement is always finalized. When that text is only whitespace and comments, as
in \"x;\" followed by a newline or by \"-- note\", the result is SQL up to the end of the first
statement, so the driver does not refuse it; Postgres runs such text too. When anything else
follows, DB-ERROR is signalled before anything is sent, saying the text holds more than one
statement.

Why here and not in the driver: cl-sqlite refuses any text at all after the first statement, but
signals without finalizing the statement it prepared, so the connection keeps an open statement
and closing it later fails with SQLITE_BUSY (\"unable to close due to unfinalized statements\"),
and its reason is in the condition's report and not in the field cl-dbi copies, so the error
reads \"DB Error: NIL (Code: NIL)\".

The text is passed to SQLite as its own UTF-8 octets, and sqlite3_prepare_v2 reports where the
first statement ends as a position in them; it is turned back into a character position by
decoding those octets, never by assuming one octet per character. Text SQLite cannot prepare is
left to the driver, which reports its own error."
  (if (not (and (find #\; sql)
                (eq (dbi:connection-driver-type connection) :sqlite3)))
      sql
      (let* ((db (slot-value (dbi:connection-handle connection) 'sqlite::handle))
             (octets (sb-ext:string-to-octets sql :external-format :utf-8))
             (length (length octets))
             (end nil))
        (cffi:with-foreign-pointer (text (1+ length))
          (dotimes (i length) (setf (cffi:mem-aref text :uint8 i) (aref octets i)))
          (setf (cffi:mem-aref text :uint8 length) 0)
          (cffi:with-foreign-objects ((statement :pointer) (tail :pointer))
            (setf (cffi:mem-ref statement :pointer) (cffi:null-pointer))
            (let ((code (sqlite-ffi:sqlite3-prepare db text -1 statement tail)))
              (unwind-protect
                   (when (eq code :ok)
                     (setf end (- (cffi:pointer-address (cffi:mem-ref tail :pointer))
                                  (cffi:pointer-address text))))
                (unless (cffi:null-pointer-p (cffi:mem-ref statement :pointer))
                  (sqlite-ffi:sqlite3-finalize (cffi:mem-ref statement :pointer)))))))
        (if (or (null end) (>= end length))
            sql
            (let ((rest (sb-ext:octets-to-string octets :external-format :utf-8 :start end)))
              (if (%blank-sql-p rest)
                  (sb-ext:octets-to-string octets :external-format :utf-8 :end end)
                  (error 'db-error
                         :message (format nil "~A: SQL string contains more than one SQL statement, and SQLite runs one statement per call" context))))))))

(defmethod %one-statement ((driver (eql :sqlite3)) connection sql context)
  (%sqlite-one-statement connection sql context))

(defmethod %prepare-for-scan ((driver (eql :sqlite3)) connection sql)
  ;; cl-dbi's SQLite driver reads every row into a list at EXECUTE unless the query is prepared
  ;; with :STORE NIL; see MAP-QUERY.
  (dbi:prepare connection sql :store nil))

(defmethod %open-connection ((driver (eql :sqlite)) backend &key &allow-other-keys)
  "Open a SQLite connection to BACKEND's file, or to \":memory:\". CONNECT's timeouts are for
Postgres and are ignored here."
  (log:debug "db connect" :backend "sqlite" :busy-timeout-ms *sqlite-busy-timeout-ms*)
  (%log-sqlite-library-once)
  (dbi:connect :sqlite3
               :database-name (%ensure-sqlite-directory (be:sqlite-path backend))
               :busy-timeout *sqlite-busy-timeout-ms*))

(defmethod dbi.driver:begin-transaction :around ((connection dbd.sqlite3:dbd-sqlite3-connection))
  (if *sqlite-begin-immediate*
      (sqlite:execute-non-query (dbi:connection-handle connection) "BEGIN IMMEDIATE")
      (call-next-method)))

(defun %sqlite-autocommit-p (connection)
  "Is the SQLite CONNECTION outside a transaction? sqlite3_get_autocommit, asked of the
database handle cl-sqlite keeps in a slot it does not export."
  (not (zerop (cffi:foreign-funcall "sqlite3_get_autocommit"
                                    :pointer (slot-value (dbi:connection-handle connection)
                                                         'sqlite::handle)
                                    :int))))

(defmethod %reset-for-reuse ((driver (eql :sqlite3)) connection)
  ;; SQLite refuses a ROLLBACK outside a transaction, so the library's own autocommit flag is
  ;; asked first.
  (unless (%sqlite-autocommit-p connection)
    (dbi:do-sql connection "ROLLBACK")))

(defmethod %roll-back-failed-commit ((driver (eql :sqlite3)) connection)
  ;; SQLite leaves the transaction open after a COMMIT it refused with BUSY; see
  ;; CALL-WITH-TRANSACTION.
  (unless (%sqlite-autocommit-p connection)
    (log:warn "db commit failed, rolling back")
    (ignore-errors (dbi:do-sql connection "ROLLBACK"))))
