;;;; postgres.lisp --- the Postgres backend for mnemosyne/conn: the system mnemosyne/postgres (#1427).
;;;;
;;;; Everything in mnemosyne that names the Postgres driver's package, CL-POSTGRES, is in this
;;;; file, so the mnemosyne core loads without the Postgres client, which is the largest part of
;;;; an image that uses only SQLite (about 28 MB of heap, #1427). An app that uses Postgres puts
;;;; "mnemosyne/postgres" in its :depends-on. As in sqlite.lisp, the methods are on the generic
;;;; functions conn.lisp declares, and the file is in conn's package so that it can use conn's
;;;; internal helpers.

(in-package #:mnemosyne/conn)

;;; cl-postgres's settings for opening a connection, which %CALL-WITHIN-SECONDS passes from the
;;; caller's thread to the thread that connects. See *CONNECT-THREAD-SPECIALS*.
(dolist (symbol '(cl-postgres:*ssl-certificate-file* cl-postgres:*ssl-key-file*
                  cl-postgres:*ssl-root-ca-file* #+(and sbcl unix) cl-postgres:*unix-socket-dir*))
  (pushnew symbol *connect-thread-specials*))

(defmethod %set-statement-timeout ((driver (eql :postgres)) connection milliseconds)
  (dbi:do-sql connection (format nil "SET statement_timeout = ~D" milliseconds)))

(defmethod %open-connection ((driver (eql :postgres)) backend &key connect-timeout statement-timeout)
  "Open a Postgres connection for BACKEND within CONNECT-TIMEOUT seconds, and set its
STATEMENT-TIMEOUT. See CONNECT."
  ;; Resolved BEFORE the log line, so the line reports the mode actually used
  ;; rather than the one requested -- a log that says `require' about a plaintext
  ;; connection is worse than no log.
  (let ((ssl (%resolve-ssl backend))
        (host (be:backend-pg-host backend))
        (port (be:backend-pg-port backend)))
    (log:debug "db connect" :backend "postgres" :sslmode (string-downcase (symbol-name ssl))
               :connect-timeout-s connect-timeout :statement-timeout-ms statement-timeout)
    (let ((connection
            (%call-within-seconds
             connect-timeout
             (lambda ()
               (dbi:connect :postgres
                            :database-name (be:backend-pg-database backend)
                            :host          host
                            :port          port
                            :username      (be:backend-pg-user backend)
                            ;; The ONE place mnemosyne turns the password back into plaintext
                            ;; (pre-publication issue 209): the driver needs a String. Everywhere else it stays an
                            ;; opaque SECRET, so no backtrace, log line or printed config can
                            ;; render it. `grep -rn reveal' enumerates the disclosure points.
                            :password      (sec:reveal (be:backend-pg-password backend))
                            :use-ssl       ssl))
             (lambda ()
               (log:warn "db connect timed out" :host host :port port
                         :connect-timeout-s connect-timeout)
               (error 'db-connect-timeout
                      :host host :port port :seconds connect-timeout
                      :message (format nil "connect: no connection to ~A:~D within ~A seconds"
                                       host port connect-timeout)))
             (lambda (late)
               (log:debug "db connect finished after its timeout, closing it"
                          :host host :port port)
               (ignore-errors (dbi:disconnect late))))))
      (handler-bind ((error (lambda (e)
                              (declare (ignore e))
                              (ignore-errors (dbi:disconnect connection)))))
        (%apply-statement-timeout connection statement-timeout))
      connection)))

(defmethod %handle-open-p ((handle cl-postgres:database-connection))
  (cl-postgres:database-open-p handle))

(defparameter +postgres-reset+
  '("CLOSE ALL"
    "SET SESSION AUTHORIZATION DEFAULT"
    "RESET ALL"
    "UNLISTEN *"
    "SELECT pg_advisory_unlock_all()"
    "DISCARD PLANS"
    "DISCARD TEMP"
    "DISCARD SEQUENCES")
  "What %RESET-CONNECTION runs on a Postgres connection after the rollback: the statements
Postgres documents DISCARD ALL as equivalent to, without DEALLOCATE ALL. The advisory-lock
release is the one #325 was ranked for.")

(defmethod %reset-for-reuse ((driver (eql :postgres)) connection)
  ;; A ROLLBACK outside a transaction is answered with a warning, which is muffled: cl-dbi only
  ;; knows about transactions opened by its own WITH-TRANSACTION in the current dynamic extent,
  ;; so it cannot be asked.
  (handler-bind ((warning #'muffle-warning))
    (dbi:do-sql connection "ROLLBACK"))
  (dolist (statement +postgres-reset+)
    (dbi:do-sql connection statement)))
