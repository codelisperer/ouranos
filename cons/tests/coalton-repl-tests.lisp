;;;; coalton-repl-tests.lisp --- the multi-line rule (cons/coalton-repl:input-complete-p).
;;;;
;;;; Its own package + suite, and its own test SYSTEM (cons/coalton-repl/tests): the core
;;;; cons suite depends on `cons` alone and stays Coalton-free, exactly as cons core does.
;;;;
;;;; What is worth testing here is the READER's judgement of "finished", because two front
;;;; ends bind to it -- the desktop app's input box (which mirrors it in JS) and any CLI
;;;; REPL cons grows. The cases below are the ones a paren-counter gets wrong.

(cl:defpackage #:cons/coalton-repl/tests
  (:use #:cl #:fiveam)
  (:documentation "Test suite for the headless Coalton REPL engine.")
  (:local-nicknames (#:repl #:cons/coalton-repl))
  (:export #:run-tests))
(in-package #:cons/coalton-repl/tests)

(def-suite coalton-repl :description "cons/coalton-repl engine tests.")
(in-suite coalton-repl)

(defun run-tests ()
  "Run the cons/coalton-repl suite; return T when every test passes."
  (fiveam:run! 'coalton-repl))

(test complete-forms-are-complete
  "A finished form submits -- one atom, one list, or trailing whitespace."
  (is-true (repl:input-complete-p "(+ 1 2)"))
  (is-true (repl:input-complete-p "42"))
  (is-true (repl:input-complete-p "(define (square x) (* x x))"))
  (is-true (repl:input-complete-p (format nil "(+ 1~%   2)")))
  (is-true (repl:input-complete-p (format nil "(+ 1 2)~%  "))))

(test unfinished-forms-keep-typing
  "An unclosed list, string, or block comment is the Enter-opens-a-line case."
  (is-false (repl:input-complete-p "(+ 1 2"))
  (is-false (repl:input-complete-p "(define (square x)"))
  (is-false (repl:input-complete-p (format nil "(define (f x)~%  (* x")))
  (is-false (repl:input-complete-p "(<> \"hello"))
  (is-false (repl:input-complete-p "#| open comment")))

(test parens-that-are-not-structure
  "Parens inside a string, a #\\char literal, or a ; comment are not structure --
this is where a naive counter reports the wrong answer."
  (is-true (repl:input-complete-p "(<> \"a)b\" \"c\")"))
  (is-false (repl:input-complete-p "(<> \"a(b\""))
  (is-true (repl:input-complete-p "#\\("))
  (is-true (repl:input-complete-p "(list #\\( #\\))"))
  (is-false (repl:input-complete-p (format nil "(list 1 ; a ) comment~%"))))

(test finished-but-wrong-is-complete
  "Text that can never read cleanly still SUBMITS -- eval-input reports the error.
Calling it incomplete would trap the user in a box that refuses to send."
  (is-true (repl:input-complete-p "(1 . . 2)"))
  (is-true (repl:input-complete-p ")"))
  (is-true (repl:input-complete-p "(+ 1 2))")))

(test completeness-reads-to-the-end-not-just-the-first-form
  "An input may hold SEVERAL forms. Stopping at the first would submit a `declare` the
moment its own paren closed, with the `define` under it still half-typed -- which is the
exact keystroke sequence that makes type annotations writable."
  (is-true (repl:input-complete-p
            (format nil "(declare f (Integer -> Integer))~%(define (f x) x)")))
  (is-false (repl:input-complete-p
             (format nil "(declare f (Integer -> Integer))~%(define (f x)")))
  (is-false (repl:input-complete-p (format nil "(+ 1 2)~%(* 3")))
  (is-true (repl:input-complete-p (format nil "(+ 1 2)~%(* 3 4)"))))

(test blank-is-complete
  "Nothing typed is not an unfinished form; the front end decides whether to send it."
  (is-true (repl:input-complete-p ""))
  (is-true (repl:input-complete-p (format nil "   ~%  ~A" #\Tab))))

(test probe-does-not-evaluate
  "#. must not fire while someone is still typing: *read-eval* is off for the probe.
The reader-error counts as complete, and eval-input reads it for real afterwards."
  (let ((fired nil))
    (declare (ignorable fired))
    (is-true (repl:input-complete-p "#.(error \"read-eval fired during the probe\")"))))

;;; --- evaluation: several forms per input ------------------------------------
;;;
;;; These actually compile Coalton, so they are slower than the reader tests above. They
;;; earn it: a `declare` reaching its `define` is the difference between the REPL's
;;; definitions being annotated or silently polymorphic (~47x on arithmetic-heavy code).

(defun %ev (session src)
  (repl:eval-input session src))

(test declare-reaches-its-define
  "The regression this exists to prevent: `declare` and `define` in ONE input compile in
one coalton-toplevel. Compiled separately, Coalton rejects the declare as an orphan."
  (let* ((s (repl:make-session "COALTON-REPL-TESTS-DECLARE"))
         (r (%ev s (format nil "(declare tw (Integer -> Integer))~%(define (tw x) (* 2 x))"))))
    (is (eq :definition (repl:result-kind r))
        "expected a definition, got ~A: ~A" (repl:result-kind r) (repl:result-message r))
    ;; declare + define name one thing, and it is reported once.
    (is (string-equal "TW" (repl:result-message r)))
    (let ((call (%ev s "(tw 21)")))
      (is (eq :value (repl:result-kind call)))
      (is (string= "42" (repl:result-value call))))))

(test several-forms-evaluate-in-order-and-the-last-value-wins
  "Definitions register, and the value reported is the last expression's -- the one the
reader is actually asking about."
  (let* ((s (repl:make-session "COALTON-REPL-TESTS-SEVERAL"))
         (r (%ev s (format nil "(define (inc x) (+ 1 x))~%(inc 1)~%(inc 41)"))))
    (is (eq :value (repl:result-kind r)))
    (is (string= "42" (repl:result-value r)))))

(test a-definition-only-input-reports-every-name
  (let* ((s (repl:make-session "COALTON-REPL-TESTS-NAMES"))
         (r (%ev s (format nil "(define one 1)~%(define two 2)"))))
    (is (eq :definition (repl:result-kind r)))
    (is (search "ONE" (string-upcase (repl:result-message r))))
    (is (search "TWO" (string-upcase (repl:result-message r))))))

(test a-broken-form-is-an-error-result-not-a-signal
  (let* ((s (repl:make-session "COALTON-REPL-TESTS-ERR"))
         (r (%ev s "(this-name-is-not-defined-anywhere 1)")))
    (is (eq :error (repl:result-kind r)))
    (is (plusp (length (repl:result-message r))))))

(test session-package-is-used-for-reading
  "Given a SESSION, symbols intern where eval-input would put them, not in *package*."
  (let* ((s (repl:make-session "COALTON-REPL-TESTS-SESSION"))
         (name (repl:session-package-name s)))
    (is-true (repl:input-complete-p "(a-symbol-only-this-test-mentions)" s))
    (is-true (find-symbol "A-SYMBOL-ONLY-THIS-TEST-MENTIONS" name))))

;;; --- forms that end the process, and stopping an evaluation (#355) -----------
;;;
;;; The maintainer typed (exit) into the desktop REPL and it sat "evaluating". The engine now
;;; returns :EXIT-REQUESTED for the ordinary ways of leaving, without evaluating anything, and
;;; a front end decides what that means. A long evaluation can be stopped by a time limit or
;;; by CANCEL-EVALUATION, and the session keeps working.

(defun %loop-forever ()
  "An input that never finishes on its own."
  "(lisp (-> Integer) () (cl:loop (cl:sleep 0.02)))")

(test exit-and-quit-are-requests-not-evaluations
  (let ((s (repl:make-session "COALTON-REPL-TESTS-EXIT")))
    (dolist (in '("(exit)" "(quit)" "(exit 3)"
                  "(lisp (-> Integer) () (sb-ext:exit))"
                  "(lisp (-> Integer) () (sb-ext:exit :abort cl:t))"
                  "(lisp (-> Integer) () (uiop:quit 0))"
                  "(lisp (-> Integer) () (cl:funcall 'sb-ext:exit))"))
      (let ((r (%ev s in)))
        (is (eq :exit-requested (repl:result-kind r))
            "~S should be an exit request, got ~S: ~A" in (repl:result-kind r)
            (repl:result-message r))))))

(test an-exit-request-evaluates-nothing-else-in-the-input
  (let ((s (repl:make-session "COALTON-REPL-TESTS-EXIT-NOTHING")))
    (is (eq :exit-requested (repl:result-kind (%ev s "(define before-exit 1) (exit)"))))
    (is (eq :error (repl:result-kind (%ev s "before-exit")))
        "the definition in the same input must not have run")
    ;; The control: the same definition alone does define it.
    (is (eq :definition (repl:result-kind (%ev s "(define before-exit 1)"))))
    (is (string= "1" (repl:result-value (%ev s "before-exit"))))))

(test a-name-that-only-contains-exit-is-evaluated
  (let ((s (repl:make-session "COALTON-REPL-TESTS-EXIT-NAMES")))
    (is (eq :definition (repl:result-kind (%ev s "(define (exit-code n) (+ n 1))"))))
    (is (string= "8" (repl:result-value (%ev s "(exit-code 7)"))))
    (is-false (repl:process-ending-p (list '(cl:list :exit 'cl-user::exit-status))
                                     (find-package "COALTON-REPL-TESTS-EXIT-NAMES")))))

(defun %seconds-since (start)
  (/ (- (get-internal-real-time) start) internal-time-units-per-second))

(test the-time-limit-stops-an-evaluation-and-the-session-goes-on
  (let* ((s (repl:make-session "COALTON-REPL-TESTS-LIMIT"))
         (start (get-internal-real-time))
         (r (repl:eval-input s (%loop-forever) :time-limit 1)))
    (is (eq :error (repl:result-kind r)))
    (is (search "time limit" (repl:result-message r)) "message: ~A" (repl:result-message r))
    (is (< (%seconds-since start) 5) "stopped after ~,1F s" (%seconds-since start))
    (is (string= "42" (repl:result-value (%ev s "(* 6 7)"))) "the session evaluates again")))

(defun %in-a-deferred-step (thunk)
  "Call THUNK inside SB-SYS:WITHOUT-INTERRUPTS with an interrupt to this thread deferred, the
state in which a thread made by THUNK inherits a mask with SBCL's deferrable signals blocked
(#541). As in aion/dynamic's tests: another thread interrupts this one, and the interrupt waits
for the step to end."
  (sb-sys:without-interrupts
    (let ((me sb-thread:*current-thread*))
      (sb-thread:join-thread
       ;; THREAD-LIFETIME: scoped -- it sends one interrupt and is joined here.
       ;; INTERRUPTS: not needed -- it only sends an interrupt, and is joined at once.
       (sb-thread:make-thread (lambda () (sb-thread:interrupt-thread me (lambda () nil)))
                              :name "deferred-step interrupter"))
      (sleep 0.2))
    (funcall thunk)))

(test the-time-limit-stops-an-evaluation-started-while-an-interrupt-is-deferred
  "#896. EVAL-INPUT called inside a step while an interrupt to its caller is deferred, as a
server's request thread can call it. The evaluation's thread unblocks interrupts first, so the
time limit's interrupt reaches it and the evaluation stops. Without that, on Linux and macOS the
thread inherited the blocked mask, ignored the interrupt, and was left running.

On a :SB-SAFEPOINT build (SBCL for Windows) a new thread does not take its creator's mask, so
this passes there with or without the call."
  (let* ((s (repl:make-session "COALTON-REPL-TESTS-DEFERRED"))
         (start (get-internal-real-time))
         (r (%in-a-deferred-step (lambda () (repl:eval-input s (%loop-forever) :time-limit 1)))))
    (is (eq :error (repl:result-kind r)))
    (is (search "time limit" (repl:result-message r))
        "the time limit did not stop the evaluation: ~A" (repl:result-message r))
    (is (< (%seconds-since start) 5) "stopped after ~,1F s" (%seconds-since start))))

(test ignore-errors-in-the-users-code-does-not-swallow-the-stop
  (let ((r (repl:eval-input (repl:make-session "COALTON-REPL-TESTS-IGNORE")
                            "(lisp (-> Integer) () (cl:loop (cl:ignore-errors (cl:sleep 0.02))))"
                            :time-limit 1)))
    (is (eq :error (repl:result-kind r)))
    (is (search "time limit" (repl:result-message r)) "message: ~A" (repl:result-message r))))

(test a-running-evaluation-can-be-cancelled
  (let* ((s (repl:make-session "COALTON-REPL-TESTS-CANCEL"))
         (result nil)
         (thread (sb-thread:make-thread (lambda () (setf result (%ev s (%loop-forever)))))))
    (unwind-protect
         (progn
           (sleep 1)
           (let ((busy (%ev s "(+ 1 1)")))
             (is (eq :error (repl:result-kind busy)))
             (is (search "still running" (repl:result-message busy))
                 "a second input while one runs is refused: ~A" (repl:result-message busy)))
           (is-true (repl:cancel-evaluation s))
           (sb-thread:join-thread thread :default nil :timeout 10)
           (is (and result (eq :error (repl:result-kind result))))
           (is (and result (search "cancelled" (repl:result-message result)))
               "result: ~A" (and result (repl:result-message result)))
           (is (string= "42" (repl:result-value (%ev s "(* 6 7)"))) "the session evaluates again")
           (is-false (repl:cancel-evaluation s) "nothing is running to cancel"))
      (when (sb-thread:thread-alive-p thread)
        (repl:cancel-evaluation s)
        (sb-thread:join-thread thread :default nil :timeout 10)))))

(test a-cancel-the-moment-the-evaluation-thread-exists-is-caught
  "#1411. A cancel sent as soon as the evaluation's thread exists can run in that thread before
the thread's own function starts, because SBCL's thread start unmasks signals first. Before
the fix nothing handled it there, and with the debugger disabled the process ended: measured
on macOS arm64, 50 such cancels out of 50 escaped. For the length of this test the process's
debugger hook counts an escaped EVALUATION-STOPPED and ends only that thread, so an escape
fails a check here instead of ending the test process."
  (let* ((s (repl:make-session "COALTON-REPL-TESTS-EARLY-CANCEL"))
         (escaped 0)
         (lock (sb-thread:make-mutex :name "escaped count"))
         (old-hook sb-ext:*invoke-debugger-hook*)
         (results '()))
    (unwind-protect
         (progn
           (setf sb-ext:*invoke-debugger-hook*
                 (lambda (condition hook)
                   (declare (ignore hook))
                   (when (typep condition 'repl::evaluation-stopped)
                     (sb-thread:with-mutex (lock) (incf escaped)))
                   (sb-thread:abort-thread)))
           (dotimes (i 10)
             (let* ((result nil)
                    (caller (sb-thread:make-thread
                             (lambda () (setf result (%ev s (%loop-forever))))
                             :name "early-cancel caller")))
               (loop until (or (repl::session-worker s)
                               (not (sb-thread:thread-alive-p caller))))
               (repl:cancel-evaluation s)
               (sb-thread:join-thread caller :default nil :timeout 30)
               (push result results))))
      (setf sb-ext:*invoke-debugger-hook* old-hook))
    (is (= 0 escaped) "~D of 10 cancels reached no handler" escaped)
    (is (= 10 (count-if (lambda (r)
                          (and r (eq :error (repl:result-kind r))
                               (search "cancelled" (repl:result-message r))))
                        results))
        "every evaluation returned the cancelled result: ~S"
        (mapcar (lambda (r) (and r (repl:result-message r))) results))
    (is (string= "42" (repl:result-value (%ev s "(* 6 7)"))) "the session evaluates again")))

;;; The finish side of #1411. The interrupt a stop sends runs %STOP-OR-RECORD in the evaluation's
;;; thread, so calling it directly in this thread is what the interrupt does, at a moment the test
;;; chooses instead of one the scheduler does. Each case below would have signalled
;;; EVALUATION-STOPPED with no handler before the fix.

(defun %cancelled-result-p (r)
  (and (repl:result-p r) (eq :error (repl:result-kind r))
       (search "cancelled" (repl:result-message r))))

(test a-stop-before-the-handler-is-in-place-is-recorded-and-acted-on
  (let ((stop (repl::%make-stop))
        (called nil))
    (finishes (repl::%stop-or-record stop :cancelled nil))
    (is (equal '(:cancelled nil) (repl::%stop-request stop)) "recorded, not signalled")
    (let ((r (repl::%call-stoppably stop "early" (lambda () (setf called t) :never))))
      (is-true (%cancelled-result-p r) "the recorded stop became the cancelled result: ~S" r)
      (is-false called "the evaluation did not run after a stop was already requested")
      (is-false (repl::%stop-armed stop)))))

(test a-stop-after-the-handler-has-returned-is-only-recorded
  (let ((stop (repl::%make-stop))
        (done (repl::%make-result :kind :value :input "done" :value "1")))
    (is (eq done (repl::%call-stoppably stop "done" (lambda () done))))
    (is-false (repl::%stop-armed stop) "disarmed once the handler has returned")
    (finishes (repl::%stop-or-record stop :cancelled nil))
    (finishes (repl::%stop-or-record stop :time-limit 3))
    (is (equal '(:time-limit 3) (repl::%stop-request stop)) "recorded, not signalled")))

;;; Copilot's review of train 106 (#1426): the version of the next test before this one caught the
;;; second stop with a HANDLER-CASE inside the thunk's cleanup, so a stop that escaped
;;; %CALL-STOPPABLY there could not have failed it. This version has no handler of its own: every
;;; stop is sent by INTERRUPT-THREAD to a real worker, and the process's debugger hook counts each
;;; EVALUATION-STOPPED that no handler caught.

(defun %wait-until (predicate)
  "Wait up to ten seconds for PREDICATE to return true, and return what it returned last."
  (loop repeat 10000
        for value = (funcall predicate)
        until value
        do (sleep 0.001)
        finally (return value)))

(test repeated-stops-during-and-after-the-unwind-reach-no-debugger
  "A worker evaluates a thunk that waits forever. The first stop unwinds it, and the worker then
waits in the thunk's own UNWIND-PROTECT cleanup, which has no handler. Three more stops are sent
while it waits there, and three after %CALL-STOPPABLY has returned. None may reach the debugger,
and the worker returns the cancelled result. With the check of ARMED taken out of
%STOP-OR-RECORD, the three stops after the return reach the debugger."
  (let* ((stop (repl::%make-stop))
         (escaped 0)
         (lock (sb-thread:make-mutex :name "escaped count"))
         (old-hook sb-ext:*invoke-debugger-hook*)
         (in-cleanup (sb-thread:make-semaphore :name "in the thunk's cleanup"))
         (returned (sb-thread:make-semaphore :name "%call-stoppably returned"))
         (finish (sb-thread:make-semaphore :name "worker may end"))
         (result nil)
         (reached-cleanup nil)
         (worker nil))
    (unwind-protect
         (progn
           (setf sb-ext:*invoke-debugger-hook*
                 (lambda (condition hook)
                   (declare (ignore hook))
                   (when (typep condition 'repl::evaluation-stopped)
                     (sb-thread:with-mutex (lock) (incf escaped)))
                   (sb-thread:abort-thread)))
           (setf worker
                 (sb-thread:make-thread
                  (lambda ()
                    (aion/dynamic:unblock-interrupts)
                    (setf result
                          (repl::%call-stoppably
                           stop "unwind"
                           (lambda ()
                             (unwind-protect (loop (sleep 0.01))
                               (sb-thread:signal-semaphore in-cleanup)
                               (sleep 2)))))
                    (sb-thread:signal-semaphore returned)
                    (sb-thread:wait-on-semaphore finish :timeout 10))
                  :name "repeated-stops worker"))
           (setf (repl::%stop-thread stop) worker)
           (%wait-until (lambda () (repl::%stop-armed stop)))
           (repl::%interrupt-worker stop :cancelled nil)
           (when (setf reached-cleanup (sb-thread:wait-on-semaphore in-cleanup :timeout 10))
             (dotimes (i 3)
               (repl::%interrupt-worker stop :cancelled nil)
               (sleep 0.01)))
           (when (sb-thread:wait-on-semaphore returned :timeout 10)
             (dotimes (i 3)
               (repl::%interrupt-worker stop :cancelled nil)
               (sleep 0.01)))
           (sb-thread:signal-semaphore finish)
           (sb-thread:join-thread worker :default nil :timeout 10))
      (setf sb-ext:*invoke-debugger-hook* old-hook)
      (when (and worker (sb-thread:thread-alive-p worker))
        (sb-thread:terminate-thread worker)))
    (is-true reached-cleanup "the first stop unwound the thunk into its cleanup")
    (is (= 0 escaped) "~D stop~:P reached the debugger" escaped)
    (is-true (%cancelled-result-p result) "the worker returned the cancelled result: ~S" result)
    (is-false (repl::%stop-armed stop) "disarmed after the unwind")))
