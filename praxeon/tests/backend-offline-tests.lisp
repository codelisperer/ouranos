;;;; backend-offline-tests.lisp --- no agent backend is started while PRAXEON_OFFLINE is on (#1459)
;;;;
;;;; The CLIs are the stand-ins the other agent-backend tests use. Each test counts the programs
;;;; this process starts (%STARTS), and has a control with offline mode off, in which the count is
;;;; not 0. On Windows this image cannot write the environment UIOP:GETENV reads, so the tests that
;;;; need the setting are not built there; the code they test is the same on every platform.

(cl:in-package #:praxeon/agent-backend/tests)

(in-suite agent-backend)

(defun %starts (thunk)
  "Call THUNK, and return its value and how many programs it started. UIOP:LAUNCH-PROGRAM starts
them with SB-EXT:RUN-PROGRAM too."
  (let ((count 0))
    (sb-int:encapsulate 'sb-ext:run-program 'count-starts
                        (lambda (function &rest arguments)
                          (incf count)
                          (apply function arguments)))
    (unwind-protect (let ((value (funcall thunk))) (values value count))
      (sb-int:unencapsulate 'sb-ext:run-program 'count-starts))))

(defun %signalled (thunk)
  "The condition THUNK signals, or :RETURNED."
  (handler-case (progn (funcall thunk) :returned) (error (e) e)))

(defun %every-cli-backend (record)
  "Each way praxeon runs a vendor's CLI, as (name . backend)."
  (list (cons "Claude Code on a subscription" (%backend "ok" record :auth :subscription))
        (cons "Claude Code on an API key" (%backend "ok" record))
        (cons "Codex" (%codex "ok" record))))

#-win32
(test offline-no-cli-is-started-for-a-session-or-a-status-check
  "Backends opened directly, not through CHOOSE-BACKEND."
  (with-record (record)
    (loop for (name . backend) in (%every-cli-backend record)
          do (with-parent-variable ("PRAXEON_OFFLINE" "1")
               (multiple-value-bind (condition starts)
                   (%starts (lambda () (%signalled (lambda () (ab:open-session backend)))))
                 (is (typep condition 'ab:backend-offline-refused) "~A: ~A" name condition)
                 (is (not (typep condition 'ab:backend-not-logged-in)) "~A" name)
                 (is (equal (ab:backend-name backend) (ab:backend-error-backend condition)))
                 (is (search "PRAXEON_OFFLINE" (princ-to-string condition)) "~A" condition)
                 (is (eql 0 starts) "~A started ~D programs for a session" name starts))
               (multiple-value-bind (status starts)
                   (%starts (lambda () (ab:backend-status backend)))
                 (is (eq :offline (ab:status-state status)) "~A" name)
                 (is (search "PRAXEON_OFFLINE" (ab:status-note status)))
                 (is (eql 0 starts) "~A started ~D programs for a status check" name starts)))
             ;; Control: with offline mode off, the same calls start programs.
             (with-parent-variable ("PRAXEON_OFFLINE" "0")
               (multiple-value-bind (status starts) (%starts (lambda () (ab:backend-status backend)))
                 (is (eq :ready (ab:status-state status)) "~A" name)
                 (is (plusp starts) "~A" name))
               (multiple-value-bind (session starts) (%starts (lambda () (ab:open-session backend)))
                 (is (eq backend (ab:session-backend session)) "~A" name)
                 (is (plusp starts) "~A" name)
                 (ab:close-session session))))))

#-win32
(test offline-hosts-does-not-let-a-cli-run
  "PRAXEON_OFFLINE_HOSTS lists hosts praxeon may send to. Praxeon does not see where a CLI sends."
  (with-record (record)
    (with-parent-variable ("PRAXEON_OFFLINE" "1")
      (with-parent-variable ("PRAXEON_OFFLINE_HOSTS" "api.anthropic.com,chatgpt.com,claude,codex")
        (loop for (name . backend) in (%every-cli-backend record)
              do (is (typep (%signalled (lambda () (ab:open-session backend)))
                            'ab:backend-offline-refused)
                     "~A" name))))))

#-win32
(test offline-an-open-session-refuses-its-next-turn-and-is-closed
  (dolist (backend (list #'%backend #'%codex))
    (with-record (record)
      (let* ((session (ab:open-session (funcall backend "ok" record)))
             (turns (lambda () (count-if (lambda (line) (uiop:string-prefix-p "turn" line))
                                         (%record-lines record)))))
        (unwind-protect
             (progn
               (ab:send-turn session "before")
               (let ((sent (funcall turns)))
                 (is (plusp sent) "control: the stand-in records a turn")
                 (with-parent-variable ("PRAXEON_OFFLINE" "1")
                   (multiple-value-bind (condition events)
                       (%events-of (lambda () (%signalled (lambda () (ab:send-turn session "during")))))
                     (is (typep condition 'ab:backend-offline-refused) "~A" condition)
                     (is (equal '(:offline)
                                (mapcar (lambda (e) (getf e :state)) (%of-type :backend-state events)))))
                   (is (eql sent (funcall turns)) "the turn did not reach the CLI")))
               ;; Closed, so turning offline mode off again does not bring the session back.
               (let ((condition (%signalled (lambda () (ab:send-turn session "after")))))
                 (is (typep condition 'ab:backend-turn-failed) "~A" condition)))
          (ab:close-session session))))))

(defclass %app-backend (ab:agent-backend) ()
  (:documentation "A backend an app wrote, which says nothing about offline mode."))
(defmethod ab:backend-status ((b %app-backend)) (ab:make-status :ready))
(defmethod ab:open-session ((b %app-backend) &key &allow-other-keys) (list :session b))

(defclass %local-backend (%app-backend) ()
  (:documentation "A backend that says it works offline."))
(defmethod ab:backend-works-offline-p ((b %local-backend)) t)

(test open-session-refuses-an-option-that-does-not-exist
  "The method that refuses a backend offline must not turn the keyword check off for every backend."
  (dolist (backend (list (praxeon/agent-backend/claude:make-claude-backend :command '("no-such-program-praxeon"))
                         (praxeon/agent-backend/codex:make-codex-backend :command '("no-such-program-praxeon"))))
    (is (typep (%signalled (lambda () (ab:open-session backend :max-turn 3))) 'program-error)
        "~A" (ab:backend-name backend))))

#-win32
(test offline-a-backend-is-refused-unless-it-says-it-works-offline
  (let ((app (make-instance '%app-backend :name "app"))
        (local (make-instance '%local-backend :name "local")))
    (with-parent-variable ("PRAXEON_OFFLINE" "1")
      (is (typep (%signalled (lambda () (ab:open-session app))) 'ab:backend-offline-refused))
      (is (equal (list :session local) (ab:open-session local)))
      (is (eq local (ab:first-ready-backend (list app local)))))
    (is (equal (list :session app) (ab:open-session app)) "control: with offline mode off")))

#-win32
(test offline-choose-backend-and-the-summary-say-that-offline-mode-is-why
  (with-record (record)
    (let ((commands (%commands record)) (keys '(:claude "sk-test-key")))
      (with-parent-variable ("PRAXEON_OFFLINE" "1")
        ;; :AUTO, with an API key and every consent given: nothing is chosen.
        (multiple-value-bind (condition starts)
            (%starts (lambda ()
                       (%signalled (lambda ()
                                     (ch:choose-backend :setting :auto :api-keys keys :commands commands
                                                        :consent (constantly t)
                                                        :vendor-consent (constantly t))))))
          (is (typep condition 'ab:no-backend-ready) "~A" condition)
          (is (search "PRAXEON_OFFLINE" (princ-to-string condition)))
          (is (equal '(:offline :offline :offline)
                     (mapcar (lambda (pair) (ab:status-state (cdr pair)))
                             (ab:no-backend-ready-statuses condition))))
          (is (eql 0 starts)))
        ;; A backend the setting names.
        (dolist (setting '("subscription:claude" "subscription:codex" "api-key:claude"))
          (let ((condition (%signalled (lambda () (ch:choose-backend :setting setting :api-keys keys
                                                                     :commands commands)))))
            (is (typep condition 'ch:backend-setup-required) "~A: ~A" setting condition)
            (is (eq :offline (ab:status-state (ch:backend-setup-required-status condition))))
            (is (search "PRAXEON_OFFLINE" (princ-to-string condition)) "~A: ~A" setting condition)))
        (multiple-value-bind (found starts) (%starts (lambda () (ch:detect-backends :commands commands)))
          (is (equal '(:offline :offline) (mapcar #'ch:detection-state found)))
          (is (eql 0 starts))
          (dolist (setting '(:auto "subscription:codex" "api-key:claude"))
            (is (search "PRAXEON_OFFLINE" (ch:detection-summary found :setting setting :api-keys keys))
                "~A" setting))))
      ;; What was found before offline mode was turned on is not reported as usable.
      (let ((found (ch:detect-backends :commands commands)))
        (is (equal "Claude Code will be used." (ch:detection-summary found)) "control")
        (with-parent-variable ("PRAXEON_OFFLINE" "1")
          (is (search "PRAXEON_OFFLINE" (ch:detection-summary found))))))))

(test the-local-backend-says-it-works-offline
  (with-llama (backend server)
    (is (ab:backend-works-offline-p backend))
    (with-local-session (session backend)
      (is (eq backend (ab:session-backend session))))))

#-win32
(test offline-a-local-model-still-runs
  "Its status, a session opened and used while offline, and one that was opened before. No program is
started. Control: an address off this machine is refused, also when PRAXEON_OFFLINE_HOSTS lists it."
  (with-llama (backend server :replies (list (%says "One.") (%says "Two.")))
    (let ((earlier (ab:open-session backend)))
      (with-parent-variable ("PRAXEON_OFFLINE" "1")
        (is (eq :ready (ab:status-state (ab:backend-status backend))))
        (multiple-value-bind (text starts)
            (%starts (lambda ()
                       (with-local-session (session backend)
                         (ab:turn-result-text (ab:send-turn session "Hello?")))))
          (is (equal "One." text))
          (is (eql 0 starts)))
        (is (equal "Two." (ab:turn-result-text (ab:send-turn earlier "Hello?"))))
        (ab:close-session earlier)
        (with-parent-variable ("PRAXEON_OFFLINE_HOSTS" "llama-chat")
          ;; Without the proxy of whoever runs this: with one, making the provider is refused.
          (let* ((dexador.util:*default-proxy* nil)
                 (away (lb:make-local-backend
                       :provider (make-instance 'llm:openai-compatible
                                                :impl "llama-cpp" :model "test-model"
                                                :base-url "http://llama-chat:8080/v1" :api-key nil))))
            (is (typep (%signalled (lambda () (ab:open-session away))) 'error))))))))
