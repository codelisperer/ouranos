;;;; backend-inheritance-tests.lisp --- on Windows, a CLI session holds no other child's pipe (#1683)
;;;;
;;;; SB-EXT:RUN-PROGRAM makes its child's pipe ends inheritable and then starts the child. On
;;;; Windows, a process that another thread starts between those two steps inherits the ends too,
;;;; unless it is started with a list of the handles it may inherit. The pipe then has no end
;;;; until that other process exits. A CLI session is open for as long as its conversation, so a
;;;; reader of the pipe can wait that long.
;;;;
;;;; These tests do not depend on two threads meeting at the right moment. The test makes a pipe
;;;; end inheritable itself, opens a session, closes its own copy of that end, and then reads the
;;;; pipe. The read ends at once when the CLI did not inherit the end, and only when the CLI exits
;;;; when it did. The CLIs are the stand-ins the other agent-backend tests use.

(cl:in-package #:praxeon/agent-backend/tests)

(in-suite agent-backend)

#+win32
(defun %pipe-ends-while-running-p (start stop)
  "Make a pipe whose write end is inheritable, call START, which starts a process and returns it,
and close this image's copy of the write end. Return whether a read of the pipe then ends within 5
seconds, while the process still runs. STOP is called with the process, however this exits."
  (multiple-value-bind (read-end write-end) (sb-unix:unix-pipe)
    (let ((in (sb-sys:make-fd-stream read-end :input t :element-type '(unsigned-byte 8)
                                              :buffering :full))
          (process nil) (reader nil))
      (unwind-protect
           (progn
             (aion/windows::%set-inheritable read-end nil)
             (aion/windows::%set-inheritable write-end t)
             (unwind-protect (setf process (funcall start))
               (aion/windows::%close-raw write-end))
             (setf reader (sb-thread:make-thread
                           ;; THREAD-LIFETIME: the test's; it ends when the pipe does, which
                           ;; STOP causes at the latest, and is joined below.
                           (lambda ()
                             (aion/dynamic:unblock-interrupts)
                             (read-byte in nil :end))))
             (eq :end (sb-thread:join-thread reader :default :timeout :timeout 5)))
        (when process (funcall stop process))
        (when reader (sb-thread:join-thread reader :default nil :timeout 20))
        (ignore-errors (close in :abort t))))))

#+win32
(test a-process-started-without-a-handle-list-holds-another-child-s-pipe
  "The control for the two tests below: RUN-PROGRAM's child does inherit the pipe end, so the read
does not end while the child runs."
  (is-false (%pipe-ends-while-running-p
             (lambda ()
               (sb-ext:run-program "ping" '("-n" "60" "127.0.0.1")
                                   :search t :wait nil :input nil :output nil :error nil))
             (lambda (process)
               (sb-ext:process-kill process 1)
               (sb-ext:process-wait process)
               (sb-ext:process-close process)))))

#+win32
(test a-claude-code-session-does-not-hold-another-child-s-pipe
  (let ((record (%fresh-record)))
    (unwind-protect
         (is-true (%pipe-ends-while-running-p
                   (lambda () (ab:open-session (%backend "ok" record)))
                   #'ab:close-session))
      (ignore-errors (delete-file record)))))

#+win32
(test a-codex-session-does-not-hold-another-child-s-pipe
  (let ((record (%fresh-record)))
    (unwind-protect
         (is-true (%pipe-ends-while-running-p
                   (lambda () (ab:open-session (%codex "ok" record)))
                   #'ab:close-session))
      (ignore-errors (delete-file record)))))

#+win32
(test a-session-s-cli-is-in-a-job-so-what-it-starts-ends-with-it
  (let ((record (%fresh-record)))
    (unwind-protect
         (dolist (backend (list (%backend "ok" record) (%codex "ok" record)))
           (let* ((session (ab:open-session backend))
                  (process (slot-value session (if (typep session 'cb:claude-session)
                                                   'cb::process
                                                   'cx::process))))
             (unwind-protect
                  (is-true (aion/windows:job-process-job process) "~A" (ab:backend-name backend))
               (ab:close-session session))
             (is (null (aion/windows:job-process-job process)) "~A" (ab:backend-name backend))))
      (ignore-errors (delete-file record)))))

#+win32
(test a-cli-command-that-is-a-batch-file-is-refused
  "cmd.exe would run it, and would read the arguments, the prompt among them, by its own rules."
  (let* ((dir (ab::%private-directory))
         (script (merge-pathnames "cli.cmd" dir))
         (command (list (uiop:native-namestring script))))
    (unwind-protect
         (progn
           (with-open-file (out script :direction :output) (format out "@exit /b 0~%"))
           (dolist (backend (list (cb:make-claude-backend :command command :api-key "sk-test-key")
                                  (cx:make-codex-backend :command command)))
             (let ((refused (handler-case (progn (ab:open-session backend) nil)
                              (ab:backend-not-installed (e) e))))
               (is (typep refused 'ab:backend-not-installed) "~A" (ab:backend-name backend))
               (is (search "batch file" (princ-to-string refused)) "~A" refused))))
      (ignore-errors (delete-file script))
      (ignore-errors (uiop:delete-empty-directory dir)))))
