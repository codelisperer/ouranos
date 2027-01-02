;;;; support.lisp --- what the vendor backends share: running a program briefly, stopping a
;;;; process and the processes it started, and reading JSON objects (#1534, #1546)
;;;;
;;;; These are internal to PRAXEON/AGENT-BACKEND; each backend package imports the ones it uses.

(cl:in-package #:praxeon/agent-backend)

;;; A program BACKEND-STATUS runs gets *STATUS-SECONDS* to answer (#1546). Its output goes to a
;;; file in a directory only this user can read, because a status command such as `claude auth status' can name the account, and
;;; this thread polls the process, so no thread is started. A program that has not ended by then
;;; is ended with the processes it started: SBCL starts each child as the leader of its own
;;; process group (measured), so on Unix the whole group is killed, which also ends the real CLI
;;; behind a wrapper such as npx; on Windows, taskkill /t ends the tree.

(define-condition %cannot-start (error) ()
  (:documentation "The program could not be started."))

(defun %private-directory ()
  "A new directory under the temporary directory that only this user can open."
  (let ((dir (merge-pathnames (format nil "praxeon-status-~36R/" (random (expt 36 10) (make-random-state t)))
                              (uiop:temporary-directory))))
    #-win32 (sb-posix:mkdir (namestring dir) #o700)
    #+win32 (ensure-directories-exist dir)
    dir))

(defun %end-process-tree (process)
  "End PROCESS and the processes it started, and reap it."
  (let ((pid (uiop:process-info-pid process)))
    #-win32 (ignore-errors (sb-posix:killpg pid sb-posix:sigkill))
    #+win32 (ignore-errors (uiop:run-program (list "taskkill" "/f" "/t" "/pid" (princ-to-string pid))
                                             :output nil :error-output nil :ignore-error-status t))
    (when (uiop:process-alive-p process) (ignore-errors (uiop:terminate-process process :urgent t)))
    (uiop:wait-process process)))

(defun %run-briefly (arguments &key environment with-stderr input directory
                                    (seconds *status-seconds*))
  "Run ARGUMENTS, the program and its arguments, for at most SECONDS, in DIRECTORY when it is given,
or, with :PRIVATE, in the new directory only this user can open that holds its output.
Its stdin is closed, or, with INPUT, a string, gives that string and then ends.
Returns its output as a string and its exit code. Its stderr is discarded, or, with WITH-STDERR,
written into the same output, for a program that prints its answer there, as `codex login status'
does. When it has not ended in that time it is ended with the processes it started, and the values
are NIL and :TIMEOUT. Signals %CANNOT-START when the program cannot be started."
  (let* ((dir (%private-directory))
         (out (merge-pathnames "output" dir))
         (in (and input (merge-pathnames "input" dir))))
    (when in
      (with-open-file (stream in :direction :output :external-format :utf-8)
        (write-string input stream)))
    (unwind-protect
         (let ((process (handler-case
                            (apply #'uiop:launch-program arguments
                                   :input in :output out :if-output-exists :supersede
                                   :error-output (if with-stderr :output nil)
                                   (append (and environment (list :environment environment))
                                           (and directory
                                                (list :directory (if (eq directory :private) dir directory)))))
                          (error () (error '%cannot-start))))
               (deadline (+ (get-internal-real-time)
                            (round (* seconds internal-time-units-per-second)))))
           (loop while (and (uiop:process-alive-p process) (< (get-internal-real-time) deadline))
                 do (sleep 0.02))
           (cond ((uiop:process-alive-p process)
                  (%end-process-tree process)
                  (values nil :timeout))
                 (t (let ((code (uiop:wait-process process)))
                      (values (if (probe-file out) (uiop:read-file-string out :external-format :utf-8) "") code)))))
      ;; On Windows a file another process has just closed can stay open for a moment, for
      ;; example while a virus scanner reads it, so removing it is tried for up to a second.
      (loop repeat 20
            do (dolist (file (list out in))
                 (ignore-errors (when (and file (probe-file file)) (delete-file file))))
               (ignore-errors (uiop:delete-empty-directory dir))
            while (uiop:directory-exists-p dir)
            do (sleep 0.05)))))


(defun %object (&rest keys-and-values)
  (let ((table (make-hash-table :test #'equal)))
    (loop for (key value) on keys-and-values by #'cddr
          do (setf (gethash key table) value))
    table))

(defun %get (object &rest path)
  (loop for key in path
        do (setf object (and (hash-table-p object) (gethash key object))))
  object)


;;; --- a session's CLI ------------------------------------------------------------------------
;;;
;;; On Windows the CLI is started with AION/WINDOWS:SPAWN-IN-JOB, which names the handles it
;;; inherits. SB-EXT:RUN-PROGRAM names none, so a CLI it starts also inherits a pipe end that another
;;; thread has made inheritable for its own child at that moment. That pipe then has no end until
;;; the CLI exits, and a CLI runs for as long as its session, so whatever reads the pipe waits that
;;; long (#1683). On Unix, RUN-PROGRAM's child closes every other descriptor before it runs.

(defun %start-cli (backend-name label command arguments directory environment)
  "Start the program (FIRST COMMAND) with ARGUMENTS in DIRECTORY, and return the process, whose
input and output are pipes and whose standard error is discarded. LABEL is the CLI's name in the
detail of the BACKEND-NOT-INSTALLED signalled when it cannot be started. On Windows the process is
in a kill-on-close job, so what it starts ends with the session, or with this image. A CLI that
cannot be put in a job runs without one, which is logged."
  (flet ((not-started (detail)
           (error 'backend-not-installed :backend backend-name :detail detail)))
    (handler-case
        #-win32
        (sb-ext:run-program (first command) arguments
                            :search t :wait nil :directory directory :environment environment
                            :input :stream :output :stream :error nil
                            :external-format :utf-8)
        #+win32
        (multiple-value-bind (process failure)
            (aion/windows:spawn-in-job (first command) arguments
                                       :directory directory :environment environment
                                       :input :stream :output :stream :error nil
                                       :external-format :utf-8 :if-no-job :continue)
          (when failure
            (log:warn "praxeon/agent-backend: the CLI is not in a job object, so a process it starts can outlive its session"
                      :backend backend-name :pid (aion/windows:job-process-pid process)
                      :error (type-of failure)))
          process)
      (error (e)
        (declare (ignorable e))
        #+win32
        (when (and (typep e 'aion/windows:process-not-started)
                   (eq :batch-file (aion/windows:process-not-started-reason e)))
          (not-started (format nil "~A could not be started, because its command is a batch file (.cmd or .bat); give the path of its .exe" label)))
        (not-started (format nil "~A could not be started" label))))))

(defun %cli-pid (process)
  #+win32 (aion/windows:job-process-pid process)
  #-win32 (sb-ext:process-pid process))

(defun %cli-alive-p (process)
  #+win32 (aion/windows:job-process-alive-p process)
  #-win32 (sb-ext:process-alive-p process))

(defun %cli-input (process)
  #+win32 (aion/windows:job-process-input process)
  #-win32 (sb-ext:process-input process))

(defun %cli-output (process)
  #+win32 (aion/windows:job-process-output process)
  #-win32 (sb-ext:process-output process))

(defun %cli-close (process)
  "Release PROCESS, which has exited, and its streams. On Windows its job is closed first, which
ends a process it left behind. Such a process can hold the other end of the output, and closing a
stream that another thread is still reading would wait for it."
  #+win32 (let ((job (shiftf (aion/windows:job-process-job process) nil)))
            (when job (ignore-errors (aion/windows:close-handle job)))
            (aion/windows:job-process-close process))
  #-win32 (sb-ext:process-close process))

(defun %signal-group (process hard)
  "Ask PROCESS, and the processes it started, to stop; with HARD, kill them. SBCL starts each
child as the leader of its own process group (measured), so on Unix the group is signalled, and a
CLI started through a wrapper that does not pass signals on gets the signal itself. On Windows its
job is ended either way, or, when it is in none, its tree with taskkill /f /t. Only call this while
PROCESS has not been reaped, so that its id cannot belong to another process."
  (declare (ignorable hard))
  #-win32 (ignore-errors (sb-posix:killpg (%cli-pid process) (if hard sb-posix:sigkill sb-posix:sigterm)))
  #+win32 (progn
            (unless (aion/windows:job-process-job process)
              (ignore-errors (uiop:run-program (list "taskkill" "/f" "/t" "/pid"
                                                     (princ-to-string (%cli-pid process)))
                                               :output nil :error-output nil :ignore-error-status t)))
            (ignore-errors (aion/windows:job-process-terminate process 1))))

(defun %ended-within-p (process seconds)
  "Wait up to SECONDS for PROCESS to exit. True when it has."
  (loop with deadline = (+ (get-internal-real-time) (round (* seconds internal-time-units-per-second)))
        while (and (%cli-alive-p process) (< (get-internal-real-time) deadline))
        do (sleep 0.05))
  (not (%cli-alive-p process)))

(defun %stop-process (process)
  "Ask PROCESS's group to stop, and kill the group if PROCESS has not exited within
*KILL-SECONDS*. Returns true once PROCESS has exited. Never waits longer than twice
*KILL-SECONDS*, so a CLI that ignores SIGTERM cannot hold the calling thread (#1578)."
  (or (not (%cli-alive-p process))
      (progn (%signal-group process nil)
             (%ended-within-p process *kill-seconds*))
      (progn (%signal-group process t)
             (%ended-within-p process *kill-seconds*))))

;;; --- the app's MCP servers, for a backend that runs their tools itself ---------------------------

(defun %check-server (server)
  (destructuring-bind (&key name command environment) server
    (declare (ignore environment))
    (unless (and (stringp name) (consp command) (every #'stringp command))
      (error "open-session: an MCP server needs :name, a string, and :command, a list of strings"))))

(defparameter +passed-variables+ '(#+win32 "ALLUSERSPROFILE")
  "Variables of this process that each server gets beside the ones PRAXEON/MCP gives it, when the app
gives it none of that name. On Windows ASDF makes one of its directories from ALLUSERSPROFILE, and a
server that loads its code with ASDF stops when it is missing (#1617). It is a path, and no secret.")

(defun %server-environment (environment &optional (variables +passed-variables+))
  "ENVIRONMENT, an alist of a server's variables, with those of VARIABLES that this process has and
ENVIRONMENT does not. Windows does not tell the case of a name apart, so neither does this."
  (append environment
          (loop for name in variables
                for value = (uiop:getenvp name)
                when (and value (not (assoc name environment :test #'string-equal)))
                  collect (cons name value))))

(defun %server-client (server directory &rest limits)
  "A PRAXEON/MCP client for SERVER, one of OPEN-SESSION's MCP-SERVERS. It is started when first used.
LIMITS are MAKE-CONNECTION's options for how long it waits."
  (destructuring-bind (&key name command environment) server
    (mcp:make-client (apply #'mcp:make-connection :name (format nil "mcp__~A" name)
                                                  :command command :directory directory
                                                  :environment (%server-environment environment) limits))))
