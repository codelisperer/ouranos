;;;; agent-backend-tests.lisp --- praxeon/agent-backend and the Claude Code backend (#1534)
;;;;
;;;; The Claude backend's tests start tests/fake-claude.lisp in place of the CLI, with this
;;;; image's SBCL, so nothing here calls a model or needs the CLI. The fake writes the messages
;;;; the real CLI writes, in the shapes measured on Claude Code 2.1.349, and records the
;;;; arguments and environment it was started with, which the tests read back.

(cl:defpackage #:praxeon/agent-backend/tests
  (:use #:cl #:fiveam)
  (:local-nicknames (#:ab #:praxeon/agent-backend)
                    (#:cb #:praxeon/agent-backend/claude)
                    (#:cx #:praxeon/agent-backend/codex)
                    (#:ch #:praxeon/agent-backend/choice)
                    (#:lb #:praxeon/agent-backend/local)
                    (#:ex #:praxeon/examples/any-backend)
                    (#:llm #:praxeon/llm)
                    (#:th #:aion/test-http)
                    (#:actor #:praxeon/actor)
                    (#:evt #:praxeon/event)
                    (#:turn #:praxeon/turn)
                    (#:jzon #:com.inuoe.jzon))
  (:export #:run-tests))

(cl:in-package #:praxeon/agent-backend/tests)

(def-suite agent-backend :description "praxeon/agent-backend: the protocol, the Claude Code backend and the codex backend.")
(in-suite agent-backend)

(defun run-tests ()
  (let ((results (run 'agent-backend)))
    (explain! results)
    (unless (results-status results)
      (error "praxeon/agent-backend tests failed: ~{~A~^; ~}"
             (mapcar (lambda (r)
                       (let ((reason (substitute #\Space #\Newline
                                                 (princ-to-string (fiveam::reason r)))))
                         (format nil "~A: ~A" (fiveam::name (fiveam::test-case r))
                                 (subseq reason 0 (min 200 (length reason))))))
                     (remove-if-not #'fiveam::test-failure-p results))))))

;;; --- the fake CLI ---------------------------------------------------------------------------

(defparameter *fake*
  (asdf:system-relative-pathname :praxeon "tests/fake-claude.lisp"))

(defparameter *missing* '("praxeon-no-such-cli-program"))

(defun %quicklisp-setup ()
  (namestring (merge-pathnames "setup.lisp"
                               (symbol-value (find-symbol "*QUICKLISP-HOME*" "QL")))))

(defun %fresh-record ()
  (merge-pathnames (format nil "praxeon-fake-claude-~36R.log"
                           (random (expt 36 10) (make-random-state t)))
                   (uiop:temporary-directory)))

(defun %backend (mode record &key (api-key "sk-test-key") (auth :api-key))
  (apply #'cb:make-claude-backend
         :command (list (namestring sb-ext:*runtime-pathname*)
                        "--core" (namestring sb-ext:*core-pathname*)
                        "--script" (namestring *fake*)
                        (%quicklisp-setup) mode (namestring record))
         :auth auth
         (if (eq auth :api-key) (list :api-key api-key) '())))

(defmacro with-parent-variable ((name value) &body body)
  "Run BODY with the environment variable NAME set to VALUE in this process, on Unix, and put it
back after. On Windows BODY runs with the environment as it is."
  #-win32
  `(let ((before (uiop:getenv ,name)))
     (sb-posix:setenv ,name ,value 1)
     (unwind-protect (progn ,@body)
       (if before (sb-posix:setenv ,name before 1) (sb-posix:unsetenv ,name))))
  #+win32
  `(progn ,value ,@body))

(defun %record-lines (record)
  "What the stand-in recorded, without the \"version\" line each --version adds (#1578), so a
test that no session started can still ask for an empty record."
  (and (probe-file record)
       (remove "version" (uiop:read-file-lines record) :test #'equal)))

(defun %arguments (record)
  "The CLI arguments the fake recorded, in order."
  (loop for line in (%record-lines record)
        when (uiop:string-prefix-p "arg " line) collect (subseq line 4)))

(defmacro with-session ((session mode record &rest open-keys) &body body)
  "Run BODY with SESSION open on a fake CLI in MODE, recording to RECORD, and close it after."
  `(let* ((,record (%fresh-record))
          (,session (ab:open-session (%backend ,mode ,record) ,@open-keys)))
     (unwind-protect (progn ,@body)
       (ab:close-session ,session)
       (ignore-errors (delete-file ,record)))))

;;; --- making a backend and asking its status ------------------------------------------------

(test the-claude-backend-runs-on-a-login-or-an-api-key-and-nothing-else
  (is (eq :subscription (cb:claude-backend-auth (cb:make-claude-backend :auth :subscription))))
  (is (eq :api-key (cb:claude-backend-auth (cb:make-claude-backend :auth :api-key))))
  (signals error (cb:make-claude-backend :auth :something-else))
  ;; A login and a key at once would leave which one the CLI uses to the CLI.
  (signals error (cb:make-claude-backend :auth :subscription :api-key "k")))

(test backend-status-reports-each-state
  (let ((record (%fresh-record)))
    (is (eq :not-installed
            (ab:status-state (ab:backend-status
                              (cb:make-claude-backend :command '("/no/such/claude-program")
                                                      :api-key "k")))))
    (is (eq :unknown (ab:status-state (ab:backend-status (%backend "no-version" record)))))
    (let ((logged-out (ab:backend-status (%backend "ok" record :api-key nil))))
      (is (eq :logged-out (ab:status-state logged-out)))
      (is (equal "2.1.349" (ab:status-version logged-out))))
    ;; A key given as a function that returns an empty string is no key.
    (is (eq :logged-out (ab:status-state (ab:backend-status (%backend "ok" record :api-key (lambda () ""))))))
    (let ((ready (ab:backend-status (%backend "ok" record :api-key (lambda () "sk-test")))))
      (is (eq :ready (ab:status-state ready)))
      (is (equal "2.1.349" (ab:status-version ready))))
    ;; --version starts no session.
    (is (null (%record-lines record)))))

(test first-ready-backend-keeps-the-apps-order-and-signals-when-none-is-ready
  (let* ((record (%fresh-record))
         (missing (cb:make-claude-backend :command '("/no/such/claude-program") :api-key "k"
                                          :name "missing"))
         (keyless (%backend "ok" record :api-key nil))
         (first (%backend "ok" record))
         (second (%backend "ok" record)))
    (is (eq first (ab:first-ready-backend (list missing keyless first second))))
    (let ((failure (handler-case (progn (ab:first-ready-backend (list missing keyless)) nil)
                     (ab:no-backend-ready (e) e))))
      (is (typep failure 'ab:no-backend-ready))
      (is (equal '(:not-installed :logged-out)
                 (mapcar (lambda (pair) (ab:status-state (cdr pair)))
                         (and failure (ab:no-backend-ready-statuses failure))))))))

(test open-session-refuses-without-a-key-and-with-both-system-prompts
  (let ((record (%fresh-record)))
    (signals ab:backend-not-logged-in (ab:open-session (%backend "ok" record :api-key nil)))
    (signals ab:backend-option-unsupported
      (ab:open-session (%backend "ok" record) :system-prompt "a" :append-system-prompt "b"))
    ;; Neither started the CLI.
    (is (null (%record-lines record)))))

;;; --- turns ----------------------------------------------------------------------------------

(test a-session-runs-turns-on-one-process-and-reports-each-turns-usage
  (let ((events '()))
    (with-session (session "ok" record)
      (evt:with-observer ((lambda (event) (push event events)))
        (let ((one (ab:send-turn session "first"))
              (two (ab:send-turn session "second")))
          (is (equal "answer 1: first" (ab:turn-result-text one)))
          (is (equal "answer 2: second" (ab:turn-result-text two)))
          (is (equal "sess-1" (ab:turn-result-session-id one)))
          (is (equal "sess-1" (ab:session-id session)))
          ;; The turn's own counts, not the session's running total.
          (is (eql 63 (ab:turn-result-output two)))
          (is (eql 4 (ab:turn-result-input two)))
          (is (eql 8659 (ab:turn-result-cache-read two)))
          (is (eql 145 (ab:turn-result-cache-write two)))
          (is (< (abs (- 0.00014749d0 (ab:turn-result-cost two))) 1d-12))
          (is (eql 2 (ab:turn-result-steps two)))))
      (let ((lines (%record-lines record)))
        (is (= 1 (count "args" lines :test #'equal)))
        (is (member "turn 2" lines :test #'equal))))
    (let ((types (mapcar #'evt:event-type (reverse events))))
      (is (= 1 (count :backend-session types)))
      (is (= 2 (count :tool-call types)))
      (is (= 2 (count :tool-result types)))
      (is (= 2 (count :usage types)))
      (is (= 2 (count :text-delta types))))
    (let ((call (find :tool-call events :key #'evt:event-type)))
      (is (equal "mcp__app__lookup" (evt:event-get call :name)))
      (is (equal "x" (gethash "q" (evt:event-get call :arguments)))))
    (is (equal "found" (evt:event-get (find :tool-result events :key #'evt:event-type) :content)))))

(test the-cli-gets-no-tools-settings-or-servers-but-the-apps
  (with-session (session "ok" record
                 :mcp-servers (list (list :name "app" :command '("serve" "--stdio")
                                          :environment '(("A" . "1"))))
                 :allowed-tools '("mcp__app__lookup" "mcp__app__send")
                 :model "haiku" :append-system-prompt "Be brief." :max-turns 4)
    (ab:send-turn session "hello")
    (let ((arguments (%arguments record)))
      (flet ((after (flag) (second (member flag arguments :test #'equal))))
        (is (equal "" (after "--tools")))
        (is (equal "" (after "--setting-sources")))
        (is (equal "{\"disableAllHooks\": true}" (after "--settings")))
        (is (member "--strict-mcp-config" arguments :test #'equal))
        (is (member "--disable-slash-commands" arguments :test #'equal))
        (is (member "--no-session-persistence" arguments :test #'equal))
        (is (equal "haiku" (after "--model")))
        (is (equal "Be brief." (after "--append-system-prompt")))
        (is (equal "4" (after "--max-turns")))
        (is (equal '("--allowedTools" "mcp__app__lookup" "mcp__app__send")
                   (last arguments 3)))
        (let ((config (jzon:parse (after "--mcp-config"))))
          (is (equal "serve" (gethash "command" (gethash "app" (gethash "mcpServers" config)))))
          (is (equalp #("--stdio") (gethash "args" (gethash "app" (gethash "mcpServers" config)))))
          (is (equal "1" (gethash "A" (gethash "env" (gethash "app" (gethash "mcpServers" config)))))))))))

(test resume-replaces-no-session-persistence
  "The stand-in keeps no transcripts, so it refuses the resume as the real CLI refuses an id it
has none for, and the turn fails (#1578)."
  (with-session (session "ok" record :resume "sess-0")
    (signals ab:backend-turn-failed (ab:send-turn session "again"))
    (is (member "resume-refused" (%record-lines record) :test #'equal))
    (let ((arguments (%arguments record)))
      (is (equal "sess-0" (second (member "--resume" arguments :test #'equal))))
      (is (not (member "--no-session-persistence" arguments :test #'equal))))))

(test the-cli-gets-the-api-key-and-none-of-this-processs-anthropic-settings
  (with-session (session "ok" record)
    (ab:send-turn session "hello")
    (is (member "env ANTHROPIC_API_KEY=sk-test-key" (%record-lines record) :test #'equal))))

#-win32
(test anthropic-and-claude-code-variables-are-left-out-of-the-clis-environment
  (sb-posix:setenv "ANTHROPIC_BASE_URL" "http://127.0.0.1:9/elsewhere" 1)
  (sb-posix:setenv "PRAXEON_AB_TEST" "kept" 1)
  (unwind-protect
       (with-session (session "ok" record)
         (ab:send-turn session "hello")
         (let ((lines (%record-lines record)))
           (is (member "env ANTHROPIC_BASE_URL=none" lines :test #'equal))
           ;; Control: a variable with another name is passed.
           (is (member "env PRAXEON_AB_TEST=kept" lines :test #'equal))))
    (sb-posix:unsetenv "ANTHROPIC_BASE_URL")
    (sb-posix:unsetenv "PRAXEON_AB_TEST")))

(test a-cli-about-to-use-other-credentials-ends-the-session
  (with-session (session "subscription" record)
    (signals ab:backend-auth-mismatch (ab:send-turn session "hello"))
    ;; The session is over: a second turn is refused without writing to the CLI.
    (signals ab:backend-turn-failed (ab:send-turn session "again"))
    (is (= 1 (count "turn 1" (%record-lines record) :test #'equal)))
    (is (not (member "turn 2" (%record-lines record) :test #'equal)))))

(test failures-become-conditions-that-say-which
  (with-session (session "auth" record)
    (signals ab:backend-not-logged-in (ab:send-turn session "x")))
  (with-session (session "limit" record)
    (let ((failure (handler-case (progn (ab:send-turn session "x") nil)
                     (ab:backend-usage-limit (e) e))))
      (is (typep failure 'ab:backend-usage-limit))
      (is (eql (+ 1800000000 2208988800) (and failure (ab:backend-usage-limit-resets-at failure))))
      (is (equal "five_hour" (and failure (ab:backend-usage-limit-window failure))))))
  (with-session (session "max-turns" record)
    (let ((failure (handler-case (progn (ab:send-turn session "x") nil)
                     (ab:backend-turn-failed (e) e))))
      (is (eq :max-turns (and failure (ab:backend-turn-failed-reason failure))))))
  (with-session (session "exit" record)
    (let ((failure (handler-case (progn (ab:send-turn session "x") nil)
                     (ab:backend-turn-failed (e) e))))
      (is (eq :exited (and failure (ab:backend-turn-failed-reason failure)))))))

(test a-json-schema-returns-the-record
  (with-session (session "schema" record
                 :json-schema (let ((h (make-hash-table :test #'equal)))
                                (setf (gethash "type" h) "object")
                                h))
    (let ((result (ab:send-turn session "x")))
      (is (eql 42 (gethash "answer" (ab:turn-result-structured result))))
      (is (equal "{\"type\":\"object\"}"
                 (second (member "--json-schema" (%arguments record) :test #'equal)))))))

(test cancelling-from-another-thread-ends-the-turn
  (with-session (session "hang" record)
    (let* ((started (get-internal-real-time))
           (canceller (sb-thread:make-thread
                       (lambda () (sleep 2) (ab:cancel-session-turn session))
                       :name "cancel the fake CLI's turn"))
           (failure (handler-case (progn (ab:send-turn session "x") nil)
                      (ab:backend-turn-failed (e) e))))
      (sb-thread:join-thread canceller)
      (is (eq :cancelled (and failure (ab:backend-turn-failed-reason failure))))
      ;; Well before the fake's 60 seconds.
      (is (< (/ (- (get-internal-real-time) started) internal-time-units-per-second) 30)))))

(defun %await (predicate &key (timeout 30))
  "Wait up to TIMEOUT seconds for PREDICATE to return true. Returns its value, or NIL."
  (loop with deadline = (+ (get-internal-real-time) (* timeout internal-time-units-per-second))
        for value = (funcall predicate)
        when value return value
        while (< (get-internal-real-time) deadline)
        do (sleep 0.05)))

(defun %recorded-pid-when-ready (record)
  "The pid the stand-in records in stubborn mode, waiting up to 30 seconds for it."
  (loop repeat 300
        for pid = (%recorded-pid record)
        when pid return pid
        do (sleep 0.1)))

(defun %in-thread (seconds function)
  "Call FUNCTION on a new thread with the Claude backend's deadlines at 1 second, and wait up to
SECONDS for it. Returns its value, or :TIMEOUT. A thread binds its own deadlines, because a
dynamic binding does not reach a new thread."
  (sb-thread:join-thread
   (sb-thread:make-thread (lambda ()
                            (aion/dynamic:unblock-interrupts)
                            (let ((cb:*kill-seconds* 1) (cb::*close-seconds* 1))
                              (handler-case (funcall function) (error (e) e)))))
   :default :timeout :timeout seconds))

(defmacro with-turn-cancel ((cancel canceller-form) &body body)
  "Run BODY with *TURN-CANCEL* bound to CANCEL, a new handle, and CANCELLER-FORM run on a thread of its
own meanwhile."
  (let ((thread (gensym "THREAD")))
    `(let* ((,cancel (actor:make-turn-cancel))
            ;; THREAD-LIFETIME: the test's; joined below.
            (,thread (sb-thread:make-thread (lambda ()
                                              (aion/dynamic:unblock-interrupts)
                                              ,canceller-form))))
       (unwind-protect (let ((actor:*turn-cancel* ,cancel)) ,@body)
         (sb-thread:join-thread ,thread :default nil :timeout 40)))))

(defun %turn-outcome (session text)
  "The reply of a turn, or the REASON it failed with."
  (handler-case (ab:turn-result-text (ab:send-turn session text))
    (ab:backend-turn-failed (e) (ab:backend-turn-failed-reason e))))

(defun %await-line (record line)
  (%await (lambda () (member line (%record-lines record) :test #'equal))))

(test cancelling-the-turn-s-handle-interrupts-the-cli-and-keeps-the-conversation
  "#1562: CANCEL-TURN on the handle bound around SEND-TURN ends the turn. The same process then takes
the next turn, which no late cancel reaches, though its handle is bound too."
  (with-session (session "long-turn" record)
    (let ((process (cb::%session-process session)))
      (with-turn-cancel (cancel (progn (%await-line record "turn 1") (actor:cancel-turn cancel)))
        (let ((started (get-internal-real-time)))
          (is (eq :cancelled (%turn-outcome session "a long one")))
          (is (< (/ (- (get-internal-real-time) started) internal-time-units-per-second) 20))))
      (is (member "interrupt" (%record-lines record) :test #'equal))
      (is (ab:session-open-p session))
      (let ((actor:*turn-cancel* (actor:make-turn-cancel)))
        (is (equal "answer 2: next" (%turn-outcome session "next")))
        ;; Nothing of a turn that has ended is left on the handle.
        (is (null (actor::turn-cancel-hooks actor:*turn-cancel*)))
        (actor:cancel-turn actor:*turn-cancel*))
      (is (equal "answer 3: more" (%turn-outcome session "more")))
      (is (eq process (cb::%session-process session)))
      (is (sb-ext:process-alive-p process)))))

(test cancel-session-turn-on-its-own-interrupts-the-turn-as-well
  "With no handle bound: the turn fails as cancelled, not with the CLI's error_during_execution."
  (with-session (session "long-turn" record)
    ;; THREAD-LIFETIME: the test's; joined below.
    (let ((canceller (sb-thread:make-thread
                      (lambda ()
                        (aion/dynamic:unblock-interrupts)
                        (%await-line record "turn 1")
                        (ab:cancel-session-turn session)))))
      (is (eq :cancelled (%turn-outcome session "a long one")))
      (is (not (eq :timeout (sb-thread:join-thread canceller :default :timeout :timeout 30))))
      (is (ab:session-open-p session)))))

(test an-interrupt-the-cli-reads-too-early-is-sent-again
  (with-session (session "deaf-once" record)
    (with-turn-cancel (cancel (progn (%await-line record "turn 1") (actor:cancel-turn cancel)))
      (is (eq :cancelled (%turn-outcome session "a long one"))))
    (is (<= 2 (count "interrupt" (%record-lines record) :test #'equal)))
    (is (ab:session-open-p session))
    (is (equal "answer 2: next" (%turn-outcome session "next")))))

(test a-cli-that-does-not-answer-the-interrupt-is-stopped
  "The stand-in reads nothing more during its turn, so its process is ended (#1562)."
  (with-session (session "hang" record)
    (let ((process (cb::%session-process session))
          (started (get-internal-real-time)))
      (with-turn-cancel (cancel (progn (%await-line record "turn 1") (actor:cancel-turn cancel)))
        (is (eq :cancelled (%turn-outcome session "x"))))
      ;; Well before the stand-in's 60 seconds.
      (is (< (/ (- (get-internal-real-time) started) internal-time-units-per-second) 30))
      (is (not (ab:session-open-p session)))
      (is (not (sb-ext:process-alive-p process))))))

(test a-turn-whose-handle-is-already-cancelled-is-not-sent
  (with-session (session "long-turn" record)
    (let ((actor:*turn-cancel* (actor:make-turn-cancel)))
      (actor:cancel-turn actor:*turn-cancel*)
      (is (eq :cancelled (%turn-outcome session "x"))))
    (is (equal "answer 1: next" (%turn-outcome session "next")))))

(test a-cancel-with-no-turn-in-progress-leaves-the-session-as-it-is
  (with-session (session "long-turn" record)
    (is (equal "answer 1: a" (%turn-outcome session "a")))
    (ab:cancel-session-turn session)
    (is (equal "answer 2: b" (%turn-outcome session "b")))
    (is (not (member "interrupt" (%record-lines record) :test #'equal)))))

(defclass %late-session ()
  ((calls :initform 0 :accessor %late-calls)
   (stopped :initform (sb-thread:make-semaphore) :reader %late-stopped)
   (heeds :initarg :heeds :reader %late-heeds)
   (deadline :initform nil :accessor %late-deadline))
  (:documentation "A session that does nothing on a cancel before the HEEDS'th for its turn, and one
that has no backend to name."))
(defmethod ab:cancel-session-turn ((s %late-session))
  (setf (%late-deadline s) ab:*kill-seconds*)
  (when (>= (incf (%late-calls s)) (%late-heeds s)) (sb-thread:signal-semaphore (%late-stopped s))))
(defmethod ab:send-turn ((s %late-session) text)
  (sb-thread:wait-on-semaphore (%late-stopped s) :timeout 20)
  (ab:make-turn-result :text text))

(test send-turn-cancels-again-until-the-turn-ends-and-shows-no-reply-after-a-cancel
  "The first two cancels are lost, as one is that comes before the backend has recorded its turn. The
session then returns a reply all the same, and SEND-TURN still says the turn was cancelled."
  (let ((session (make-instance '%late-session :heeds 3))
        (ab:*kill-seconds* 7))
    (with-turn-cancel (cancel (progn (sleep 0.2) (actor:cancel-turn cancel)))
      (is (eq :cancelled (%turn-outcome session "x"))))
    ;; The cancel runs on another thread, under the deadline bound around SEND-TURN.
    (is (eql 7 (%late-deadline session)))
    (is (eql 3 (%late-calls session)))
    (sleep 1)
    (is (eql 3 (%late-calls session)) "a cancel came after the turn had ended")))

(test closing-a-cli-that-ignores-sigterm-kills-it-and-returns
  "#1578: a CLI that ignores SIGTERM and does not exit at the end of its input is killed once
*KILL-SECONDS* have passed, so CLOSE-SESSION returns, and the thread that closes it, such as the
assistant's reaper, is not held."
  #+win32 (skip "SIGTERM is a Unix signal; on Windows the tree is ended with taskkill /f /t")
  #-win32
  (let* ((record (%fresh-record))
         (session (ab:open-session (%backend "stubborn" record)))
         (pid (%recorded-pid-when-ready record)))
    (unwind-protect
         (let ((started (get-internal-real-time)))
           (is (integerp pid) "the stand-in recorded no pid")
           (is (eq session (%in-thread 20 (lambda () (ab:close-session session)))))
           (is (< (/ (- (get-internal-real-time) started) internal-time-units-per-second) 10))
           (is (and pid (not (%process-running-p pid))) "the stand-in ~A is still running" pid))
      (when (and pid (%process-running-p pid)) (ignore-errors (sb-posix:kill pid 9)))
      (ignore-errors (delete-file record)))))

(test cancelling-a-turn-ends-a-cli-that-ignores-sigterm
  "#1578: CANCEL-SESSION-TURN kills a CLI that ignores SIGTERM, so a turn past its deadline
ends."
  #+win32 (skip "SIGTERM is a Unix signal; on Windows the tree is ended with taskkill /f /t")
  #-win32
  (let* ((record (%fresh-record))
         (session (ab:open-session (%backend "stubborn" record)))
         (pid nil))
    (unwind-protect
         (let ((turn (sb-thread:make-thread
                      (lambda ()
                        (aion/dynamic:unblock-interrupts)
                        (handler-case (progn (ab:send-turn session "x") :answered)
                          (ab:backend-turn-failed (e) (ab:backend-turn-failed-reason e)))))))
           (setf pid (%recorded-pid-when-ready record))
           (is (%await (lambda () (member "turn 1" (%record-lines record) :test #'equal))))
           (%in-thread 20 (lambda () (ab:cancel-session-turn session)))
           (is (eq :cancelled (sb-thread:join-thread turn :default :timeout :timeout 20))))
      (when (and pid (%process-running-p pid)) (ignore-errors (sb-posix:kill pid 9)))
      (ignore-errors (ab:close-session session))
      (ignore-errors (delete-file record)))))

(test cancelling-a-turn-ends-a-cli-behind-a-wrapper-that-does-not-pass-signals-on
  "#1578: the CLI started through a wrapper, here /bin/sh running it as a child rather than in
its place, gets the signal too, because its whole process group is signalled. Before, the
wrapper alone was stopped, the CLI kept its output open, and the turn ran to the stand-in's 60
seconds."
  #+win32 (skip "process groups are a Unix measurement; taskkill /t covers Windows")
  #-win32
  (let* ((record (%fresh-record))
         (session (ab:open-session
                   (cb:make-claude-backend
                    :api-key "sk-test-key"
                    :command (list "/bin/sh" "-c" "\"$0\" \"$@\"; exit $?"
                                   (namestring sb-ext:*runtime-pathname*)
                                   "--core" (namestring sb-ext:*core-pathname*)
                                   "--script" (namestring *fake*)
                                   (%quicklisp-setup) "hang" (namestring record))))))
    (unwind-protect
         (let ((turn (sb-thread:make-thread
                      (lambda ()
                        (aion/dynamic:unblock-interrupts)
                        (handler-case (progn (ab:send-turn session "x") :answered)
                          (ab:backend-turn-failed (e) (ab:backend-turn-failed-reason e))))))
               (started (get-internal-real-time)))
           (is (%await (lambda () (member "turn 1" (%record-lines record) :test #'equal))))
           (%in-thread 20 (lambda () (ab:cancel-session-turn session)))
           (is (eq :cancelled (sb-thread:join-thread turn :default :timeout :timeout 45)))
           (is (< (/ (- (get-internal-real-time) started) internal-time-units-per-second) 30)))
      (ignore-errors (ab:close-session session))
      (ignore-errors (delete-file record)))))

(test the-log-never-holds-the-turns-text
  (let ((log (make-string-output-stream))
        (appenders (copy-list (log4cl:logger-appenders log4cl:*root-logger*)))
        (level (log4cl:logger-log-level log4cl:*root-logger*))
        (layout aion/log:*layout*))
    (unwind-protect
         (progn (aion/log:setup :env :dev :level :info :stream log)
                (with-session (session "ok" record)
                  (ab:send-turn session "text-5c1d")))
      (log4cl:remove-all-appenders log4cl:*root-logger*)
      (dolist (appender appenders) (log4cl:add-appender log4cl:*root-logger* appender))
      (log4cl:set-log-level log4cl:*root-logger* level)
      (setf aion/log:*layout* layout))
    (let ((text (get-output-stream-string log)))
      (is (search "praxeon/agent-backend: turn" text))
      (is (not (search "text-5c1d" text)))
      (is (not (search "sk-test-key" text))))))

;;; --- the user's own login (:auth :subscription), the maintainer's ruling on #1534 ---------

(test a-subscription-session-runs-on-the-login-and-the-cli-gets-no-api-key
  (with-parent-variable ("ANTHROPIC_API_KEY" "sk-from-the-parent")
    (let* ((record (%fresh-record))
           (session (ab:open-session (%backend "subscription" record :auth :subscription))))
      (unwind-protect
           (progn
             (is (equal "on the subscription" (ab:turn-result-text (ab:send-turn session "hello"))))
             (let ((lines (%record-lines record)))
               (is (member "env ANTHROPIC_API_KEY=none" lines :test #'equal))
               (is (member "would-call-api" lines :test #'equal))))
        (ab:close-session session)
        (ignore-errors (delete-file record))))))

(test a-subscription-session-ends-when-the-cli-is-about-to-use-an-api-key
  ;; The other direction of A-CLI-ABOUT-TO-USE-OTHER-CREDENTIALS-ENDS-THE-SESSION: here the app
  ;; asked for the login, and the CLI reports a key.
  (let* ((record (%fresh-record))
         (session (ab:open-session (%backend "ok" record :auth :subscription))))
    (unwind-protect
         (let ((failure (handler-case (progn (ab:send-turn session "hello") nil)
                          (ab:backend-auth-mismatch (e) e))))
           (is (typep failure 'ab:backend-auth-mismatch))
           (is (equal "none" (and failure (ab:backend-auth-mismatch-expected failure))))
           (is (equal "ANTHROPIC_API_KEY" (and failure (ab:backend-auth-mismatch-actual failure))))
           (signals ab:backend-turn-failed (ab:send-turn session "again"))
           (is (not (member "turn 2" (%record-lines record) :test #'equal))))
      (ab:close-session session)
      (ignore-errors (delete-file record)))))

(defun %recorded-pid (record)
  "The process id the fake recorded with \"pid N\", or NIL."
  (loop for line in (%record-lines record)
        when (uiop:string-prefix-p "pid " line) return (parse-integer line :start 4)))

(defun %linux-process-state (pid)
  "The state letter Linux reports for PID in /proc/PID/stat, such as R, S or Z, or NIL."
  (let ((stat (ignore-errors (uiop:read-file-string (format nil "/proc/~D/stat" pid)))))
    (and stat
         (let ((end (search ") " stat :from-end t)))
           (and end (< (+ end 2) (length stat)) (char stat (+ end 2)))))))

(defun %process-running-p (pid)
  "True when a process with id PID exists and has not exited. A zombie, a process that has
exited and waits for its parent to collect it, has exited: an orphan killed with its group stays
one until whatever adopted it reaps it (#1578). On Windows, where this is not asked, NIL."
  #-win32 (and (eql 0 (sb-unix:unix-kill pid 0))   ; 0 when the process exists, -1 when it does not
               (not (member (%linux-process-state pid) '(#\Z #\X))))
  #+win32 (progn pid nil))

(test a-cli-that-never-answers-is-ended-and-the-status-is-unknown
  "#1546: BACKEND-STATUS gives each program it runs *STATUS-SECONDS*. A stand-in that never exits,
on --version and on `auth status', is ended, and the state is :UNKNOWN within the deadline."
  (let ((ab:*status-seconds* 2))
    (dolist (case '(("version-hang" :api-key) ("status-hang" :subscription)))
      (destructuring-bind (mode auth) case
        (let* ((record (%fresh-record))
               (start (get-internal-real-time))
               (status (ab:backend-status (%backend mode record :auth auth)))
               (seconds (/ (- (get-internal-real-time) start) internal-time-units-per-second))
               (pid (%recorded-pid record)))
          (is (eq :unknown (ab:status-state status)) "~A: ~S" mode (ab:status-state status))
          (is (< seconds 4) "~A took ~,1F seconds" mode seconds)
          ;; The control for the timing: the stand-in really was waiting, not gone at once.
          (is (>= seconds 2) "~A answered after ~,1F seconds, before the deadline" mode seconds)
          (is (integerp pid) "~A recorded no pid" mode)
          #-win32 (is (not (%process-running-p pid)) "~A's process ~A is still running" mode pid)
          (ignore-errors (delete-file record)))))))

(test a-status-check-that-does-not-answer-ends-the-processes-it-started
  "#1578: a CLI started through a wrapper, such as npx, is a child of the process BACKEND-STATUS
starts, in its process group. At the deadline the whole group is ended, so the child does not
outlive the check. The wrapper here is /bin/sh, whose background child stays in its group, as a
wrapper's does; a child the SBCL stand-in started would not, because SBCL puts every child in a
new group."
  #+win32 (skip "process groups are a Unix measurement; taskkill /t covers Windows")
  #-win32
  (let* ((ab:*status-seconds* 2)
         (record (%fresh-record))
         (backend (cb:make-claude-backend
                   :api-key "sk-test-key"
                   :command (list "/bin/sh" "-c"
                                  (format nil "sleep 3600 & echo \"child $!\" >> '~A'; wait"
                                          (namestring record))
                                  "wrapper"))))
    (is (eq :unknown (ab:status-state (ab:backend-status backend))))
    (let ((child (loop for line in (%record-lines record)
                       when (uiop:string-prefix-p "child " line) return (parse-integer line :start 6))))
      (is (integerp child) "the wrapper recorded no child")
      ;; Once killed, the orphaned child is reaped by init, which can take a moment, so this waits
      ;; up to 5 seconds for it to be gone.
      (is (and child (%await (lambda () (not (%process-running-p child))) :timeout 5))
          "the wrapper's child ~A is still running, in state ~A" child
          (or (%linux-process-state child) "unknown"))
      (when (and child (%process-running-p child)) (ignore-errors (sb-posix:kill child 9))))
    (ignore-errors (delete-file record))))

(test a-status-check-writes-its-output-where-only-this-user-can-read-it
  "#1578: `auth status' can name the account, so its output goes to a 0700 directory, which is
removed afterwards."
  (let ((dir (cb::%private-directory)))
    (unwind-protect
         (progn
           (is (uiop:directory-exists-p dir))
           #-win32 (is (= #o700 (logand #o777 (sb-posix:stat-mode (sb-posix:stat (namestring dir)))))))
      (uiop:delete-empty-directory dir)))
  (let* ((before (directory (merge-pathnames "praxeon-status-*/" (uiop:temporary-directory))))
         (record (%fresh-record)))
    (is (eq :ready (ab:status-state (ab:backend-status (%backend "ok" record :auth :subscription)))))
    (is (equal (length before)
               (length (directory (merge-pathnames "praxeon-status-*/" (uiop:temporary-directory)))))
        "a status check left its directory behind")
    (ignore-errors (delete-file record))))

(test subscription-status-asks-the-cli-whether-it-is-signed-in
  (with-parent-variable ("ANTHROPIC_API_KEY" "sk-from-the-parent")
    (let ((record (%fresh-record)))
      (unwind-protect
           (progn
             (is (eq :ready (ab:status-state (ab:backend-status (%backend "ok" record :auth :subscription)))))
             (is (eq :logged-out
                     (ab:status-state (ab:backend-status (%backend "logged-out" record :auth :subscription)))))
             (is (eq :unknown
                     (ab:status-state (ab:backend-status (%backend "status-junk" record :auth :subscription)))))
             ;; The CLI is asked without the parent's key, so it answers about the login.
             (is (equal '("auth-status ANTHROPIC_API_KEY=none")
                        (remove-duplicates (%record-lines record) :test #'equal)))
             ;; Nothing the answer carried besides loggedIn reaches the status.
             (let ((ready (ab:backend-status (%backend "ok" record :auth :subscription))))
               (is (null (ab:status-note ready)))))
        (ignore-errors (delete-file record))))))

(test a-cli-that-is-not-signed-in-signals-backend-not-logged-in
  (let* ((record (%fresh-record))
         (session (ab:open-session (%backend "logged-out" record :auth :subscription))))
    (unwind-protect
         (signals ab:backend-not-logged-in (ab:send-turn session "hello"))
      (ab:close-session session)
      (ignore-errors (delete-file record)))))
