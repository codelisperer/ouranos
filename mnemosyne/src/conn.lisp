;;;; conn.lisp --- the effectful CL shell: connect / exec / query / transaction.
;;;;
;;;; The IO side of the neutral store protocol, over CL-DBI. A typed BACKEND
;;;; (mnemosyne/backend, Coalton) says WHICH store and how to reach it; here we open
;;;; the CL-DBI connection, run statements and queries, and scope transactions.
;;;; Postgres speaks the WIRE protocol (CL-DBI's :postgres driver is cl-postgres --
;;;; pure Lisp, no libpq); SQLite is a local file or :memory: for zero-ops dev; XTDB 2
;;;; (PG wire) rides the Postgres path later. Recoverable failure is a DB-ERROR
;;;; condition wrapping the driver's -- the condition system, not return codes. No IO
;;;; leaks into the Coalton core; no globals (a future Atropos component owns lifecycle).

(in-package #:mnemosyne/conn)

(define-condition db-error (error)
  ((message :initarg :message :reader db-error-message)
   (cause   :initarg :cause :initform nil :reader db-error-cause))
  (:report (lambda (c s) (format s "mnemosyne: ~A" (db-error-message c))))
  (:documentation
   "A recoverable database failure, wrapping the underlying driver condition (CAUSE).
Signalled by CONNECT / EXEC / QUERY so callers establish restarts around DB work rather
than parsing return codes."))

(define-condition db-connect-timeout (db-error)
  ((host :initarg :host :reader db-connect-timeout-host)
   (port :initarg :port :reader db-connect-timeout-port)
   (seconds :initarg :seconds :reader db-connect-timeout-seconds))
  (:documentation
   "Signalled by CONNECT when a Postgres connection was not established within the connect
timeout (#959): the server did not answer, or did not finish the handshake, in time. The
message names the host and port and nothing else from the configuration. Within a pool, the
slot the connect had reserved is free again by the time this is signalled."))

(define-condition db-statement-timeout (db-error) ()
  (:documentation
   "Signalled by EXEC, QUERY and MAP-QUERY when Postgres cancelled the statement because it ran
longer than the connection's statement_timeout (SQLSTATE 57014 with the server's \"statement
timeout\" message), whether the timeout came from CONNECT's :STATEMENT-TIMEOUT or from the
server's own setting, such as ALTER ROLE ... SET statement_timeout (#959). The connection is
still usable. A statement cancelled for another reason, such as pg_cancel_backend, is a plain
DB-ERROR."))

(defun %statement-timeout-cause-p (cause)
  "Is CAUSE Postgres cancelling a statement for its statement_timeout? SQLSTATE 57014 is any
cancellation; the server's message is what tells a timeout from pg_cancel_backend. It is in the
server's language, so a server whose lc_messages is not English gives a plain DB-ERROR."
  (and (typep cause 'dbi:dbi-database-error)
       (equal (dbi:database-error-code cause) "57014")
       (search "statement timeout" (princ-to-string cause))
       t))

(defmacro %wrapping-db-errors (context &body body)
  "Run BODY, re-signalling any error as a DB-ERROR tagged with CONTEXT (keeping CAUSE);
an already-DB-ERROR passes through unchanged. A statement timeout is re-signalled as
DB-STATEMENT-TIMEOUT, a subtype."
  (let ((e (gensym)))
    `(handler-case (progn ,@body)
       (db-error (,e) (error ,e))
       (error (,e)
         (error (if (%statement-timeout-cause-p ,e) 'db-statement-timeout 'db-error)
                :message (format nil "~A: ~A" ,context ,e) :cause ,e)))))

(defun %blank-sql-p (text)
  "True when TEXT holds only whitespace and SQL comments: -- to the end of a line, and /* to */
(one left open runs to the end, as SQLite reads it)."
  (let ((i 0) (n (length text)))
    (loop
      (cond ((>= i n) (return t))
            ((member (char text i) '(#\Space #\Tab #\Newline #\Return #\Page)) (incf i))
            ((and (< (1+ i) n) (char= (char text i) #\-) (char= (char text (1+ i)) #\-))
             (setf i (or (position #\Newline text :start i) n)))
            ((and (< (1+ i) n) (char= (char text i) #\/) (char= (char text (1+ i)) #\*))
             (let ((close (search "*/" text :start2 (+ i 2))))
               (setf i (if close (+ close 2) n))))
            (t (return nil))))))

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

(defun %ms-since (start)
  "Milliseconds since START (an internal-real-time reading), rounded."
  (round (* 1000 (- (get-internal-real-time) start)) internal-time-units-per-second))

(defun %ensure-sqlite-directory (path)
  "Create the parent directory of a file-backed SQLite PATH if it does not exist, and
return PATH.

SQLite creates the database *file* but never the *folder*, so an ordinary layout like
\"./data/app.db\" fails a first run with a bare \"unable to open database file\" -- an error
naming neither the path nor the actual cause. Creating the parent is what every consumer
would otherwise write for itself.

The special names (\":memory:\" and SQLite's anonymous-temporary \"\") are not paths and are
left alone. This lives here in the CL shell, NOT in MAKE-SQLITE: that constructor is
Coalton, and the typed core does no IO."
  (if (or (string= path ":memory:") (string= path "")
          (and (> (length path) 5) (string= "file:" (subseq path 0 5))))   ; URI form: leave it
      path
      (let ((dir (uiop:pathname-directory-pathname (uiop:parse-native-namestring path))))
        (when (and dir (not (uiop:directory-exists-p dir)))
          (log:debug "db creating sqlite directory" :dir (namestring dir))
          (ensure-directories-exist dir))
        path)))

(defun %tls-available-p ()
  "Is a TLS implementation loaded in THIS image?

cl-postgres does not depend on cl+ssl; it looks the package up at connect time and
signals \"CL+SSL is not loaded\" if it is absent. So TLS here is a property of what the
application chose to load, exactly like the HTTP server in hyperion (pre-publication issue 139) -- mnemosyne
must not drag cl+ssl (and OpenSSL, a native library) into every image that touches a
database, including desktop bundles, where an unvendorable .so is precisely what
ADR-0011 was about."
  (and (find-package '#:cl+ssl) t))

(defun %local-host-p (host)
  "Whether HOST is this machine: `localhost', `127.0.0.1' or `::1' (the URL parser has already
removed an IPv6 literal's brackets), no host at all, or a Unix socket directory, which is a host
that starts with `/'. The only hosts `prefer' may reach in plaintext (#341)."
  (or (null host)
      (zerop (length host))
      (char= (char host 0) #\/)
      (and (member host '("localhost" "127.0.0.1" "::1") :test #'string-equal) t)))

(defun %resolve-ssl (backend &optional (tls-available (%tls-available-p)))
  "The :USE-SSL keyword to hand the Postgres driver, applying the one rule that matters:
an OPPORTUNISTIC mode may quietly degrade; a GUARANTEED one may never.

  prefer, no library, LOCAL host -> :no, and a warning, so local development keeps
                                   working without cl+ssl. Local is %LOCAL-HOST-P:
                                   localhost, 127.0.0.1, ::1, or a Unix socket.
  prefer, no library, other host -> DB-ERROR, naming the fix (#341). libpq built without
                                   SSL would connect in plaintext here, and this departs
                                   from it on purpose: a URL without `sslmode' means
                                   `prefer', so a deployed app whose image lost cl+ssl
                                   (#337 took it out of Hunchentoot) would otherwise
                                   start sending its database traffic in plaintext across
                                   the network, with a warning as the only sign.
  require/verify-*, no library   -> DB-ERROR. Downgrading here would hand back a
                                   plaintext connection to a caller who asked for an
                                   encrypted one, and it would do so silently, on the
                                   deploy where it matters. An operator who wrote
                                   `sslmode=require' must never get plaintext instead.

TLS-AVAILABLE defaults to probing this image and is an argument so the rule above can be
TESTED rather than asserted -- both branches matter, and which one a test image would
otherwise take depends on whether something else happened to load cl+ssl."
  (let ((mode (be:backend-pg-ssl-driver backend)))
    (cond
      ((string= mode "no") :no)
      (tls-available (intern (string-upcase mode) :keyword))
      ((be:backend-pg-ssl-guaranteed? backend)
       ;; One FORMAT call per line, never a `~' continuation: on a CRLF checkout that
       ;; becomes an illegal `~<Return>' directive and the file fails to compile. See
       ;; AGENTS.md -- this is a rule the tree has already been bitten by.
       (error 'db-error
              :message
              (with-output-to-string (s)
                (format s "sslmode=~A needs TLS, and CL+SSL is not loaded in this image."
                        (be:backend-pg-ssl-mode backend))
                (format s "~%Add \"cl+ssl\" to your application's :depends-on.")
                (format s "~%mnemosyne deliberately does not: that would put OpenSSL on")
                (format s "~% the load path of every image that touches a database.")
                (format s "~%Refusing to connect in plaintext instead."))))
      ((not (%local-host-p (be:backend-pg-host backend)))
       (error 'db-error
              :message
              (with-output-to-string (s)
                (format s "sslmode=~A to ~A, which is not this machine, needs TLS, and CL+SSL is not loaded in this image."
                        (be:backend-pg-ssl-mode backend) (be:backend-pg-host backend))
                (format s "~%Add \"cl+ssl\" to your application's :depends-on, or set sslmode=disable if a plaintext connection to that host is really what you want.")
                (format s "~%Refusing to connect in plaintext instead (#341)."))))
      (t
       (log:warn "db tls unavailable, connecting in plaintext"
                 :requested (be:backend-pg-ssl-mode backend))
       :no))))

(defvar *sqlite-busy-timeout-ms* 5000
  "Milliseconds a SQLite connection waits for another connection's write lock before failing
with BUSY (\"database is locked\"), or NIL to not wait at all.

SQLite's own default is to wait zero time, and mnemosyne used to leave it there (#223). Two
connections writing to one file at the same moment, such as a web server and a worker, or two
request threads, then failed with BUSY at once instead of waiting a few milliseconds for the
other to commit. Read when CONNECT opens the connection; bind it around CONNECT to change it for
one connection.")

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
    (destructuring-bind (&key path version error) (sqlite-library:loaded-library)
      (if error
          (log:info "db sqlite library unknown" :reason error)
          (log:info "db sqlite library" :version version :path path)))))

(defvar *postgres-connect-timeout-seconds* 10
  "Seconds CONNECT waits for a Postgres connection to be established, from the start of the TCP
connect to the end of authentication, before it signals DB-CONNECT-TIMEOUT; or NIL to wait as
long as the operating system does (#959). The default for CONNECT's and MAKE-POOL's
:CONNECT-TIMEOUT.

Without a limit, a server that does not answer, such as one behind a firewall that drops
packets, holds the caller for the operating system's connect limit, about 127 s on Linux, and
inside a pool it holds a slot for that long. Like libpq's connect_timeout, this covers the
whole connect, not only the TCP part.")

(defvar *postgres-statement-timeout-ms* nil
  "Milliseconds a statement may run on a Postgres connection before the server cancels it, or
NIL to leave the server's setting alone (#959). The default for CONNECT's and MAKE-POOL's
:STATEMENT-TIMEOUT. A cancelled statement signals DB-STATEMENT-TIMEOUT.

Applied with SET statement_timeout on each new connection, and again each time a pool takes a
connection back, because the pool's reset runs RESET ALL. A setting made on the server, such as
ALTER ROLE app SET statement_timeout = '30s', also limits connections that do not set one
here, and is the fallback for connections mnemosyne does not open.")

(defparameter +connect-thread-specials+
  '(cl-postgres:*ssl-certificate-file* cl-postgres:*ssl-key-file*
    cl-postgres:*ssl-root-ca-file* #+(and sbcl unix) cl-postgres:*unix-socket-dir*)
  "cl-postgres's settings for opening a connection, which %CALL-WITHIN-SECONDS passes from the
caller's thread to the thread that connects. A new thread sees only global values, so an app
that binds one of these around CONNECT would otherwise connect without it. These four are the
only ones passed. Any other cl-postgres or cl+ssl special, such as cl+ssl's verification
settings, is read on the connecting thread at its global value, so an app that changes one sets
it globally rather than binding it around CONNECT.")

(defun %stop-thread (thread)
  "Ask THREAD to stop, ignoring a thread that has already ended."
  (handler-case (sb-thread:terminate-thread thread)
    (sb-thread:interrupt-thread-error () nil)))

(defun %call-within-seconds (seconds thunk on-timeout on-late)
  "THUNK's value, computed on a thread of its own and waited for at most SECONDS. When SECONDS
pass first, stop the thread and call ON-TIMEOUT, which is expected to signal. If THUNK returns a
value after the caller stopped waiting, whether because SECONDS passed or because the caller was
unwound, ON-LATE is called with it on the thread, to close it. A condition that ends THUNK is
re-signalled in the caller. SECONDS NIL calls THUNK directly.

cl-postgres makes its socket and connects it itself, with no timeout, so a timeout cannot be
given to the socket the way aion/http-client gives one to usocket. The thread is stopped rather
than left to finish, because a server that completed the TCP handshake and then never answers
would hold it forever: the operating system's connect limit covers only the handshake.

Stopping it unwinds out of whatever cl-postgres was doing, and what becomes of the socket
depends on how far it had got. During the TCP connect it is left for the collector: nothing
references it afterwards, and SBCL closes its file descriptor when the socket object is
collected, not at once. From the startup message onwards, authentication and the TLS handshake
included, cl-postgres has established the UNWIND-PROTECT in its INITIATE-CONNECTION whose
cleanup calls ENSURE-SOCKET-IS-CLOSED unless the connection finished, so the unwind closes the
socket. Inside the TLS handshake the thread is in OpenSSL through cl+ssl, and the stop takes
effect when that foreign call returns to Lisp; measured on Linux against a server that answered
the SSL request and then sent nothing, the timeout fired after 1 s and the thread had ended
within 5 s.

The stop is delivered only while THUNK runs, so once THUNK has returned the thread hands its
result over, or closes it, before it can be stopped. ONE WINDOW IS NARROWED AND NOT CLOSED: a
stop that arrives between the connect returning and WITH-LOCAL-INTERRUPTS exiting unwinds with
the connection still on the stack, so V is never set and ON-LATE never sees it. That connection
is closed by cl-postgres's unwind-protect above only while it is still being made; one already
established is dropped, and its socket waits for the collector. Closing this would need the
connect to be stoppable without unwinding it, which TERMINATE-THREAD is not."
  (if (null seconds)
      (funcall thunk)
      (let ((state (list :running))   ; CAR moves once, to :DONE or :ABANDONED, by CAS
            (done (sb-thread:make-semaphore :name "mnemosyne-connect"))
            (value nil)
            (failure nil)
            (thread nil)
            (symbols +connect-thread-specials+)
            (bound (mapcar #'symbol-value +connect-thread-specials+)))
        (setf thread
              ;; THREAD-LIFETIME: this connect's own, and not inheriting the caller's bindings.
              ;; The only ones it needs are cl-postgres's, passed through PROGV below.
              (sb-thread:make-thread
               (lambda ()
                 ;; FIRST, and the timeout depends on it (#541): a thread made inside a caller's
                 ;; WITHOUT-INTERRUPTS can never be interrupted, and the timeout below stops this
                 ;; one with TERMINATE-THREAD, which would then never arrive.
                 (aion/dynamic:unblock-interrupts)
                 (progv symbols bound
                   ;; A stop is taken only inside THUNK. One that arrives after THUNK returned
                   ;; waits until the result has been handed over or, when the caller has given
                   ;; up, closed by ON-LATE. The window where a stop can still lose a connection
                   ;; is narrowed to the instant between the connect returning and the exit from
                   ;; WITH-LOCAL-INTERRUPTS; it is not closed. See the docstring.
                   (sb-sys:without-interrupts
                     (let ((v nil) (e nil))
                       (handler-case (sb-sys:with-local-interrupts (setf v (funcall thunk)))
                         (serious-condition (c) (setf e c)))
                       (setf value v failure e)
                       (if (eq (sb-ext:compare-and-swap (car state) :running :done) :running)
                           (sb-thread:signal-semaphore done)
                           (when v (funcall on-late v)))))))
               :name "mnemosyne-connect"))
        (let ((waited nil))
          (unwind-protect
               (progn
                 (unless (sb-thread:wait-on-semaphore done :timeout seconds)
                   (when (eq (sb-ext:compare-and-swap (car state) :running :abandoned) :running)
                     (%stop-thread thread)
                     (funcall on-timeout))
                   ;; The thread finished between the timeout and the CAS: its result is ready.
                   (sb-thread:wait-on-semaphore done))
                 (setf waited t))
            ;; Unwound while waiting, by an outer deadline for example. If the connect is still
            ;; running, give it up, so a connection it opens later is closed on the thread. If
            ;; it had already handed a connection over, close that one here.
            (unless waited
              (if (eq (sb-ext:compare-and-swap (car state) :running :abandoned) :running)
                  (%stop-thread thread)
                  (when (and (eq (car state) :done) value)
                    (funcall on-late value))))))
        (when failure (error failure))
        value)))

(defun %apply-statement-timeout (connection milliseconds)
  "Set CONNECTION's statement_timeout to MILLISECONDS, when it is a Postgres connection and
MILLISECONDS is not NIL."
  (when (and milliseconds (eq (dbi:connection-driver-type connection) :postgres))
    (dbi:do-sql connection (format nil "SET statement_timeout = ~D" milliseconds))))

(defun connect (backend &key (connect-timeout *postgres-connect-timeout-seconds*)
                             (statement-timeout *postgres-statement-timeout-ms*))
  "Open a CL-DBI connection for BACKEND (a mnemosyne/backend:Backend). Postgres speaks
the wire protocol (cl-postgres, no libpq); SQLite is a local file or \":memory:\" -- and a
file path's parent directory is created if missing (see %ENSURE-SQLITE-DIRECTORY).

TLS follows the backend's own SSL mode; see %RESOLVE-SSL for what happens when the mode
asks for encryption this image cannot provide. Note that the driver's default is
plaintext, so passing nothing here is not neutral -- it actively requests no TLS, which
is why the argument is always supplied.

For Postgres, CONNECT-TIMEOUT is the seconds to wait for the connection, or NIL for no limit;
past it, DB-CONNECT-TIMEOUT is signalled. STATEMENT-TIMEOUT is the milliseconds a statement
may run before the server cancels it, or NIL to leave the server's setting. See
*POSTGRES-CONNECT-TIMEOUT-SECONDS* and *POSTGRES-STATEMENT-TIMEOUT-MS*. SQLite ignores both."
  (check-type connect-timeout (or null (real (0))))
  (check-type statement-timeout (or null (integer 1 2147483647)))
  (%wrapping-db-errors "connect"
    (let ((name (be:backend-name backend)))
      (cond
        ((string= name "sqlite")
         (log:debug "db connect" :backend name :busy-timeout-ms *sqlite-busy-timeout-ms*)
         (%log-sqlite-library-once)
         (dbi:connect :sqlite3
                      :database-name (%ensure-sqlite-directory (be:sqlite-path backend))
                      :busy-timeout *sqlite-busy-timeout-ms*))
        ((string= name "postgres")
         ;; Resolved BEFORE the log line, so the line reports the mode actually used
         ;; rather than the one requested -- a log that says `require' about a plaintext
         ;; connection is worse than no log.
         (let ((ssl (%resolve-ssl backend))
               (host (be:backend-pg-host backend))
               (port (be:backend-pg-port backend)))
           (log:debug "db connect" :backend name :sslmode (string-downcase (symbol-name ssl))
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
        (t (error 'db-error :message (format nil "unknown backend ~S" name)))))))

(defun disconnect (connection)
  "Close CONNECTION."
  (log:debug "db disconnect")
  (dbi:disconnect connection))

(defun connection-open-p (connection)
  "Whether CONNECTION is still open, as far as the client knows. After a DB-ERROR this tells a
lost connection from a failed statement (#636): when Postgres ends the connection, as with
SQLSTATE 57P01 (an administrator's command, a restart or a provider's maintenance), the driver
closes its end, and every later statement fails with \"Connection to database server lost\" and
no SQLSTATE at all, while a statement that fails on a working connection leaves it open. This
reads the client's state and sends nothing, so a connection the server ended while it sat idle
reads as open until it is next used. A SQLite connection always reads as open. A connection
whose driver handle is NIL, or cannot be read, reads as closed, because there is nothing left
to send a statement through (#675)."
  (let ((handle (ignore-errors (dbi:connection-handle connection))))
    (typecase handle
      (null nil)
      (cl-postgres:database-connection (cl-postgres:database-open-p handle))
      (t t))))

(defmacro with-connection ((var source) &body body)
  "Bind VAR to a connection from SOURCE, run BODY, and give the connection back on exit.

SOURCE is a BACKEND or a POOL (see MAKE-POOL). A backend gives a fresh connection that is
DISCONNECTed on exit, as it always has. A pool lends one of its connections for the extent of
BODY and takes it back afterwards; see CALL-WITH-CONNECTION for what happens to it then."
  `(call-with-connection ,source (lambda (,var) ,@body)))

(defun exec (connection sql &rest params)
  "Execute a statement SQL (DDL/DML) with positional PARAMS (\"?\" placeholders); return
the driver's result (typically the affected-row count). (CL-DBI takes the bind params as
a single list.)

SQL is one statement. Text holding more than one, separated by semicolons, is refused before
any of it runs, with or without PARAMS and for DDL too, and signals DB-ERROR. On Postgres the
server refuses it (SQLSTATE 42601), because cl-postgres sends every statement through the
extended protocol, which takes one statement per message; on SQLite mnemosyne refuses it before
the driver does, because the driver leaves a statement open when it does
(%SQLITE-ONE-STATEMENT). One statement followed only by whitespace or comments runs on both. An app may rely on this (#1170); the test
a-string-with-two-statements-is-refused-and-neither-runs pins it on both backends."
  (%wrapping-db-errors "exec"
    (setf sql (%sqlite-one-statement connection sql "exec"))
    (let ((start (get-internal-real-time))
          ;; pre-publication issue 165: what NIL, :TRUE and :FALSE mean is mnemosyne's decision, not the
          ;; driver's -- the drivers disagreed, and one of them corrupted data silently.
          (params (param:to-driver-params params (dbi:connection-driver-type connection))))
      (let ((result (dbi:do-sql connection sql params)))
        ;; SQL text but never PARAMS: bind values are the user data (emails, tokens,
        ;; password hashes) and must not be copied into logs.
        (log:debug "db exec" :sql sql :params (length params)
                             :rows result :ms (%ms-since start))
        result))))

(defun query (connection sql &rest params)
  "Run a SELECT SQL with positional PARAMS and return every row as a plist
(column-keyword -> value)."
  (%wrapping-db-errors "query"
    (setf sql (%sqlite-one-statement connection sql "query"))
    (let ((start (get-internal-real-time))
          ;; pre-publication issue 165: normalised on the way out here too -- a WHERE clause binds values the
          ;; same way an INSERT does, so `(:= :col nil)` must mean the same thing in both.
          (params (param:to-driver-params params (dbi:connection-driver-type connection))))
      (let ((rows (param:from-driver-rows
                   (dbi:fetch-all (dbi:execute (dbi:prepare connection sql) params))
                   (dbi:connection-driver-type connection))))
        (log:debug "db query" :sql sql :params (length params)
                              :rows (length rows) :ms (%ms-since start))
        rows))))

(defun map-query (connection function sql &rest params)
  "Run a SELECT SQL with positional PARAMS and call FUNCTION on each row, a plist as QUERY
returns them. Returns the number of rows.

ON SQLITE THE ROWS ARE READ ONE AT A TIME, as SQLite steps the statement, so a scan over a large
table holds one row (#425). cl-dbi's SQLite driver reads every row into a list at EXECUTE unless
the query is prepared with :STORE NIL, so it is prepared that way here, and its statement is
finalized however this returns, because an unfinalized statement keeps its read snapshot open.
FUNCTION must not run another statement on CONNECTION while the scan is open.

ON POSTGRES THE DRIVER READS EVERY ROW AT EXECUTE, as QUERY does, and this then calls FUNCTION
on each: the same memory as QUERY. Nothing in the tree scans a large Postgres table through
this; a caller that needs it should use a cursor.

A statement that fails part-way, after some rows, signals DB-ERROR here as in QUERY: cl-dbi's
SQLite driver catches the error from sqlite3_step and finalizes the statement, and
sqlite3_finalize returns the same error, which cl-sqlite signals. The test
a-query-that-fails-part-way-signals-and-does-not-return-the-rows-before pins that."
  (%wrapping-db-errors "map-query"
    (setf sql (%sqlite-one-statement connection sql "map-query"))
    (let* ((start (get-internal-real-time))
           (driver (dbi:connection-driver-type connection))
           (params (param:to-driver-params params driver))
           (query (if (eq driver :sqlite3)
                      (dbi:prepare connection sql :store nil)
                      (dbi:prepare connection sql)))
           (n 0))
      (unwind-protect
           (let ((result (dbi:execute query params)))
             (if (eq driver :sqlite3)
                 ;; DBI:FETCH reads the query's field names after every fetch, and an unbuffered
                 ;; query that returns no rows never sets them, so FETCH signals there. The row's
                 ;; values are taken from the driver and named here, once a row exists.
                 (let ((keys nil))
                   (loop for values = (dbi.driver:fetch-using-connection
                                       (dbi.driver:query-connection result) result)
                         while values
                         do (unless keys
                              (setf keys (mapcar (lambda (field) (intern field :keyword))
                                                 (dbi.driver:query-fields result))))
                            (incf n)
                            (funcall function (loop for k in keys for v in values collect k collect v))))
                 (loop for row = (dbi:fetch result)
                       while row
                       do (incf n)
                          (funcall function (param:from-driver-row row driver)))))
        (when (eq driver :sqlite3)
          (dbi:free-query-resources query)))
      (log:debug "db map-query" :sql sql :params (length params) :rows n :ms (%ms-since start))
      n)))

(defmacro with-transaction ((connection &key immediate) &body body)
  "Run BODY inside a transaction on CONNECTION: commit on normal exit, roll back on a
non-local exit, including when the commit itself fails. With IMMEDIATE, an outermost transaction
on SQLite begins with BEGIN IMMEDIATE (#653). See CALL-WITH-TRANSACTION."
  `(call-with-transaction ,connection (lambda () ,@body) :immediate ,immediate))

(defvar *sqlite-begin-immediate* nil
  "True while CALL-WITH-TRANSACTION begins an outermost SQLite transaction with IMMEDIATE.")

(defmethod dbi.driver:begin-transaction :around ((connection dbd.sqlite3:dbd-sqlite3-connection))
  (if *sqlite-begin-immediate*
      (sqlite:execute-non-query (dbi:connection-handle connection) "BEGIN IMMEDIATE")
      (call-next-method)))

(defun call-with-transaction (connection thunk &key immediate)
  "WITH-TRANSACTION's function. A SQLITE COMMIT THAT FAILS IS ROLLED BACK. SQLite refuses a
COMMIT with BUSY while another connection still holds a read lock, and it leaves the transaction
open so the COMMIT can be retried. cl-dbi only rolls back when the body fails, so the
connection used to stay inside that transaction: its later statements ran inside it, and its
write lock kept every other connection from writing. Here the refused transaction is rolled
back and the refusal signalled as a DB-ERROR, so the connection is outside a transaction
afterwards, as after any other failure. Only the outermost WITH-TRANSACTION does this; an inner
one is a savepoint (#400).

IMMEDIATE, ON SQLITE, TAKES THE WRITE LOCK AT BEGIN (#653). A plain BEGIN is deferred: the
transaction takes the write lock at its first write. When it has read first and another
connection holds the write lock, that upgrade fails with SQLITE_BUSY at once, without waiting
for the busy timeout, and in WAL mode with BUSY_SNAPSHOT. BEGIN IMMEDIATE waits for the lock,
within the busy timeout (*SQLITE-BUSY-TIMEOUT-MS*), before the transaction reads anything. On
Postgres and for an inner transaction it changes nothing. The body runs with it unset, so an
outermost transaction the body opens on another connection is not made immediate."
  (let ((outermost (not (dbi:in-transaction connection)))
        (body-done nil))
    (handler-bind ((error (lambda (e)
                            ;; After the body has returned, the only code left is cl-dbi's
                            ;; COMMIT, so an error now is the commit's. An error from the body
                            ;; is left alone: it is not wrapped, and restarts the body
                            ;; established are still there for handlers further out.
                            (when (and body-done outermost)
                              (when (and (eq (dbi:connection-driver-type connection) :sqlite3)
                                         (not (%sqlite-autocommit-p connection)))
                                (log:warn "db commit failed, rolling back")
                                (ignore-errors (dbi:do-sql connection "ROLLBACK")))
                              (unless (typep e 'db-error)
                                (error 'db-error :message (format nil "commit: ~A" e)
                                                 :cause e))))))
      (let ((*sqlite-begin-immediate* (and immediate outermost)))
        (dbi:with-transaction connection
          (let ((*sqlite-begin-immediate* nil))
            (multiple-value-prog1 (funcall thunk)
              (setf body-done t))))))))

;;; --- the pool (#325) ------------------------------------------------------------
;;;
;;; An app that serves requests on more than one thread cannot share one connection: two
;;; threads would interleave statements on one wire, or one would run inside the other's
;;; transaction. The pool holds up to SIZE connections to one backend and lends each to one
;;; thread at a time, for the extent of a WITH-CONNECTION body.
;;;
;;; A CONNECTION GOES BACK ONLY IN A KNOWN STATE. Session state set by one borrower would
;;; otherwise reach the next one, and the case that matters most is a Postgres session-level
;;; advisory lock (praxeon/retrieval's per-corpus lock is one): the lock belongs to the
;;; connection, so a connection returned while holding it would give the lock to whichever
;;; request borrowed it next. So:
;;;
;;;   body exited normally -> %RESET-CONNECTION: roll back any open transaction and, on
;;;                           Postgres, RESET ALL and pg_advisory_unlock_all(). If the reset
;;;                           itself fails, the connection is closed instead.
;;;   body exited by a non-local exit (an error, a THROW, a thread being terminated)
;;;                        -> the connection is closed, not reset. The exit may have come in
;;;                           the middle of a statement, and a wire in that state cannot be
;;;                           reset reliably. The pool opens a new connection when one is
;;;                           next needed.
;;;
;;; SB-THREAD DIRECTLY, as aion/pool does and for its reason: the tree is SBCL-only, and this
;;; wants CONDITION-WAIT with a timeout.

(defvar *checkout-timeout-seconds* 30
  "Seconds a WITH-CONNECTION on a pool waits for a connection when every one is lent out,
before it signals POOL-EXHAUSTED. The default for MAKE-POOL's :CHECKOUT-TIMEOUT.")

(defvar *idle-check-seconds* 30
  "A pooled connection idle for longer than this is pinged before it is lent, and replaced if
the ping fails. The default for MAKE-POOL's :IDLE-CHECK.

Postgres servers, and the proxies in front of managed ones, close connections that have been
idle for a while. Without the check, the first request after a quiet period would fail on a
connection the server had already closed.")

(define-condition pool-exhausted (db-error)
  ((pool :initarg :pool :reader pool-exhausted-pool))
  (:documentation
   "Signalled by WITH-CONNECTION on a pool when no connection became free within the pool's
checkout timeout. A web app answers it with 503."))

(define-condition pool-closed (db-error)
  ((pool :initarg :pool :reader pool-closed-pool))
  (:documentation "Signalled by WITH-CONNECTION on a pool that CLOSE-POOL has closed."))

(defstruct (pool (:constructor %make-pool) (:copier nil) (:predicate poolp))
  "Up to SIZE connections to BACKEND, lent one thread at a time. Make it with MAKE-POOL."
  backend
  (size 1 :type (integer 1))
  (checkout-timeout 30 :type (real 0))
  (idle-check 30 :type (or null (real 0)))
  (connect-timeout nil :type (or null (real (0))))
  (statement-timeout nil :type (or null (integer 1 2147483647)))
  ;; Everything below is read and written with LOCK held.
  (idle '())                                   ; (connection . internal-real-time-returned)
  (open 0 :type unsigned-byte)                 ; lent + idle + being opened
  (closed nil)
  (lock (sb-thread:make-mutex :name "mnemosyne-pool"))
  (freed (sb-thread:make-waitqueue :name "mnemosyne-pool-freed")))

(defmethod print-object ((pool pool) stream)
  ;; The backend holds the password as an opaque SECRET, but a pool printed in a backtrace
  ;; has no reason to show the backend at all.
  (print-unreadable-object (pool stream :type t :identity t)
    (format stream "~A size ~D" (be:backend-name (pool-backend pool)) (pool-size pool))))

(defun make-pool (backend &key (size 10) (checkout-timeout *checkout-timeout-seconds*)
                               (idle-check *idle-check-seconds*)
                               (connect-timeout *postgres-connect-timeout-seconds*)
                               (statement-timeout *postgres-statement-timeout-ms*))
  "A pool of up to SIZE connections to BACKEND. Connections are opened when first needed,
not here, so making a pool does no IO.

CHECKOUT-TIMEOUT is how many seconds WITH-CONNECTION waits for a free connection before it
signals POOL-EXHAUSTED. IDLE-CHECK is how many seconds a connection may sit idle before it is
pinged on its way out, or NIL to never ping.

CONNECT-TIMEOUT and STATEMENT-TIMEOUT are CONNECT's, for every connection the pool opens (#959).
A connect that times out or fails gives its slot back before the condition reaches the caller.
The statement timeout is set again each time a connection comes back, after the reset.

A web server with N worker threads wants SIZE of at least N, or requests wait for each
other's connections. Close the pool with CLOSE-POOL."
  (check-type size (integer 1))
  (check-type checkout-timeout (real 0))
  (check-type idle-check (or null (real 0)))
  (check-type connect-timeout (or null (real (0))))
  (check-type statement-timeout (or null (integer 1 2147483647)))
  (%make-pool :backend backend :size size :checkout-timeout checkout-timeout
              :idle-check idle-check :connect-timeout connect-timeout
              :statement-timeout statement-timeout))

(defun pool-open-count (pool)
  "How many connections POOL has open: lent out, idle, or being opened."
  (sb-thread:with-mutex ((pool-lock pool)) (pool-open pool)))

(defun pool-idle-count (pool)
  "How many of POOL's open connections are idle, waiting to be lent."
  (sb-thread:with-mutex ((pool-lock pool)) (length (pool-idle pool))))

(defun %close-quietly (connection)
  "Disconnect CONNECTION, ignoring a failure: it is being thrown away, and a connection the
server already closed fails to close."
  (handler-case (disconnect connection)
    (error (e) (log:debug "db pool close failed" :condition (type-of e)))))

(defun %seconds-since (start)
  (/ (- (get-internal-real-time) start) internal-time-units-per-second))

(defun %usable-p (connection returned-at pool)
  "Can CONNECTION, idle since RETURNED-AT, be lent? True unless it has been idle longer than
the pool's IDLE-CHECK and a ping says it is dead."
  (let ((check (pool-idle-check pool)))
    (or (null check)
        (<= (%seconds-since returned-at) check)
        (handler-case (and (dbi:ping connection) t)
          (error (e)
            (log:debug "db pool ping failed" :condition (type-of e))
            nil)))))

(defun %release-slot (pool)
  "Forget one open connection that has been closed or never opened, and wake a waiter, who
may now open one."
  (sb-thread:with-mutex ((pool-lock pool))
    (decf (pool-open pool))
    (sb-thread:condition-notify (pool-freed pool))))

(defun %take-or-reserve (pool deadline)
  "With POOL's lock held for its whole extent: return (:IDLE (connection . returned-at)) for an
idle connection, :OPEN when a slot has been reserved for a new connection, :CLOSED when the
pool is closed, or :TIMEOUT when DEADLINE passed with every connection lent out."
  (sb-thread:with-mutex ((pool-lock pool))
    (loop
      (cond
        ((pool-closed pool) (return :closed))
        ((pool-idle pool) (return (list :idle (pop (pool-idle pool)))))
        ((< (pool-open pool) (pool-size pool))
         (incf (pool-open pool))
         (return :open))
        (t
         (let ((left (/ (- deadline (get-internal-real-time)) internal-time-units-per-second)))
           ;; TIMED-WAIT returns holding the lock, also after a timeout (#1267).
           (when (or (<= left 0)
                     (not (aion/dynamic:timed-wait (pool-freed pool) (pool-lock pool) left)))
             (return :timeout))))))))

(defun %open-reserved (pool)
  "Open a connection for a slot %TAKE-OR-RESERVE reserved, releasing the slot if the connect
fails. Outside the lock: a connect is a network round trip, and holding the lock through it
would make every other checkout and return wait for it."
  (let ((connection nil))
    (unwind-protect (setf connection (connect (pool-backend pool)
                                              :connect-timeout (pool-connect-timeout pool)
                                              :statement-timeout (pool-statement-timeout pool)))
      (unless connection (%release-slot pool)))))

(defun %checkout (pool)
  "Take a connection from POOL: an idle one if there is one, a new one if fewer than SIZE are
open, otherwise wait up to the checkout timeout for one to come back. Signals POOL-CLOSED or
POOL-EXHAUSTED."
  (let ((deadline (+ (get-internal-real-time)
                     (round (* (pool-checkout-timeout pool) internal-time-units-per-second)))))
    (loop
      (let ((got (%take-or-reserve pool deadline)))
        (case (if (consp got) (first got) got)
          (:closed
           (error 'pool-closed :pool pool :message "the connection pool is closed"))
          (:timeout
           (error 'pool-exhausted
                  :pool pool
                  :message (format nil "no pooled connection became free within ~A seconds (pool size ~D)"
                                   (pool-checkout-timeout pool) (pool-size pool))))
          (:open (return (%open-reserved pool)))
          (:idle
           (destructuring-bind (connection . returned-at) (second got)
             (when (%usable-p connection returned-at pool)
               (return connection))
             ;; Dead: close it, give its slot back, and go round again. The next pass
             ;; takes another idle connection or opens a new one in the freed slot.
             (%close-quietly connection)
             (%release-slot pool))))))))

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

(defun %reset-connection (connection)
  "Put CONNECTION back into the state a new connection is in, as far as a later borrower can
tell: no open transaction and, on Postgres, no session settings, role, advisory locks,
temporary tables, LISTEN registrations or open cursors. Signals if it cannot.

On Postgres this is every step of DISCARD ALL except DEALLOCATE ALL. cl-dbi keeps the names of
prepared statements it has yet to deallocate and deallocates them during a later PREPARE on the
same connection; after a DEALLOCATE ALL those names no longer exist, and that later PREPARE,
in the next borrower's unrelated query, would fail. See +POSTGRES-RESET+.

The transaction is rolled back whether or not one is open. On Postgres a ROLLBACK outside a
transaction is answered with a warning, which is muffled here; cl-dbi only knows about
transactions opened by its own WITH-TRANSACTION in the current dynamic extent, so it cannot
be asked. SQLite refuses a ROLLBACK outside a transaction, so there the library's own
autocommit flag is asked first."
  (case (dbi:connection-driver-type connection)
    (:postgres
     (handler-bind ((warning #'muffle-warning))
       (dbi:do-sql connection "ROLLBACK"))
     (dolist (statement +postgres-reset+)
       (dbi:do-sql connection statement)))
    (:sqlite3
     (unless (%sqlite-autocommit-p connection)
       (dbi:do-sql connection "ROLLBACK")))
    (t
     (error "no way to reset a ~S connection for reuse"
            (dbi:connection-driver-type connection)))))

(defun %sqlite-autocommit-p (connection)
  "Is the SQLite CONNECTION outside a transaction? sqlite3_get_autocommit, asked of the
database handle cl-sqlite keeps in a slot it does not export."
  (not (zerop (cffi:foreign-funcall "sqlite3_get_autocommit"
                                    :pointer (slot-value (dbi:connection-handle connection)
                                                         'sqlite::handle)
                                    :int))))

(defun %checkin (pool connection clean-exit)
  "Take CONNECTION back into POOL. See the section header for why a non-local exit closes it."
  (let ((keep (and clean-exit
                   (handler-case (progn (%reset-connection connection)
                                        (%apply-statement-timeout connection
                                                                  (pool-statement-timeout pool))
                                        t)
                     (error (e)
                       (log:warn "db pool could not reset a connection, closing it"
                                 :condition (type-of e))
                       nil)))))
    (if (not keep)
        (progn (%close-quietly connection)
               (%release-slot pool))
        (let ((closed nil))
          (sb-thread:with-mutex ((pool-lock pool))
            (if (pool-closed pool)
                (progn (setf closed t) (decf (pool-open pool)))
                (push (cons connection (get-internal-real-time)) (pool-idle pool)))
            (sb-thread:condition-notify (pool-freed pool)))
          (when closed (%close-quietly connection))))))

(defvar *lent* '()
  "The connections lent to this thread, as an alist of (POOL . CONNECTION).

Bound by CALL-WITH-CONNECTION, never set, and a new thread starts with the global value,
empty. So a WITH-CONNECTION nested inside another on the same pool and thread reuses the
outer connection instead of taking a second one; taking a second would deadlock a pool of
one, and would put the inner body outside the outer body's transaction.")

(defgeneric call-with-connection (source function)
  (:documentation
   "Call FUNCTION with a connection from SOURCE, a BACKEND or a POOL, and give it back
afterwards. WITH-CONNECTION is the usual way to call this.")
  (:method ((pool pool) function)
    (let ((outer (cdr (assoc pool *lent* :test #'eq))))
      (if outer
          (funcall function outer)
          (let ((connection (%checkout pool))
                (clean-exit nil))
            (unwind-protect
                 (multiple-value-prog1
                     (let ((*lent* (acons pool connection *lent*)))
                       (funcall function connection))
                   (setf clean-exit t))
              (%checkin pool connection clean-exit))))))
  (:method (backend function)
    (let ((connection (connect backend)))
      (unwind-protect (funcall function connection)
        (disconnect connection)))))

(defun close-pool (pool)
  "Close POOL's idle connections and refuse further checkouts. A connection lent out when
this is called is closed when it comes back. Idempotent."
  (let ((idle '()))
    (sb-thread:with-mutex ((pool-lock pool))
      (setf (pool-closed pool) t
            idle (pool-idle pool)
            (pool-idle pool) '())
      (decf (pool-open pool) (length idle))
      (sb-thread:condition-broadcast (pool-freed pool)))
    (dolist (entry idle) (%close-quietly (car entry)))
    pool))
