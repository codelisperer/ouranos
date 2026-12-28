;;;; choice-tests.lisp --- the backend setting, detection, the fallback order and consent (#1546)
;;;;
;;;; The CLIs are the stand-ins the other agent-backend tests use, tests/fake-claude.lisp and
;;;; tests/fake-codex.lisp, given to CHOOSE-BACKEND and DETECT-BACKENDS as COMMANDS. A vendor
;;;; whose command is a program that does not exist is a CLI that is not installed.

(cl:in-package #:praxeon/agent-backend/tests)

(in-suite agent-backend)

(defparameter *missing* '("praxeon-no-such-cli-program"))

(defun %fake-command (script mode record)
  (list (namestring sb-ext:*runtime-pathname*)
        "--core" (namestring sb-ext:*core-pathname*)
        "--script" (namestring (asdf:system-relative-pathname :praxeon script))
        (%quicklisp-setup) mode (namestring record)))

(defun %commands (record &key (claude "ok") (codex "ok"))
  "COMMANDS for CHOOSE-BACKEND: each stand-in in MODE, or the missing program when MODE is NIL."
  (list :claude (if claude (%fake-command "tests/fake-claude.lisp" claude record) *missing*)
        :codex (if codex (%fake-command "tests/fake-codex.lisp" codex record) *missing*)))

(defmacro with-record ((record) &body body)
  `(let ((,record (%fresh-record)))
     (unwind-protect (progn ,@body)
       (ignore-errors (delete-file ,record)))))

(defun %agree (from to)
  "A VENDOR-CONSENT that says the user has agreed to change from Claude Code to Codex."
  (and (eq from :claude) (eq to :codex)))

(defun %names (candidates)
  (mapcar (lambda (c) (ab:backend-name (getf c :backend))) candidates))

(defun %of-type (type events)
  (remove type events :key #'evt:event-type :test-not #'eq))

;;; --- the setting ------------------------------------------------------------------------------

(test the-backend-setting-is-read-from-code-or-the-environment
  (is (equal '(:kind :subscription :vendor :claude) (ch:backend-setting "subscription:claude")))
  (is (equal '(:kind :api-key :vendor :claude) (ch:backend-setting " API-KEY:Claude ")))
  (is (equal '(:kind :subscription :vendor :codex)
             (ch:backend-setting '(:kind :subscription :vendor :codex))))
  (is (equal '(:kind :auto) (ch:backend-setting :auto)))
  (is (equal '(:kind :auto) (ch:backend-setting "auto")))
  (dolist (bad '("claude" "subscription:nobody" "api-key:codex" "monthly:claude" 42))
    (signals ch:invalid-backend-setting (ch:backend-setting bad)))
  #-win32
  (with-parent-variable ("PRAXEON_AGENT_BACKEND" "subscription:codex")
    (is (equal '(:kind :subscription :vendor :codex) (ch:backend-setting)))))

(test the-setting-alone-changes-the-backend-the-agent-code-runs-on
  "The same call, with only the setting changed, makes each kind of backend."
  (flet ((make (setting)
           (let ((s (ch:backend-setting setting)))
             (ch:make-backend-for (getf s :kind) (getf s :vendor) :api-key "sk-test-key"))))
    (let ((sub (make "subscription:claude"))
          (key (make "api-key:claude"))
          (codex (make "subscription:codex")))
      (is (eq :subscription (cb:claude-backend-auth sub)))
      (is (equal "claude" (ab:backend-name sub)))
      (is (eq :api-key (cb:claude-backend-auth key)))
      (is (equal "claude-api-key" (ab:backend-name key)))
      (is (typep codex 'cx:codex-backend))
      (is (equal "codex" (ab:backend-name codex))))))

;;; --- detection --------------------------------------------------------------------------------

(test detection-reports-signed-in-not-signed-in-and-not-installed
  (with-record (record)
    (let ((found (ch:detect-backends :commands (%commands record :claude "ok" :codex "logged-out"))))
      (is (equal '(:claude :codex) (mapcar #'ch:detection-vendor found)))
      (is (equal '(:ready :logged-out) (mapcar #'ch:detection-state found)))
      (is (equal '("Claude Code is signed in." "Codex is installed but not signed in.")
                 (mapcar #'ch:detection-sentence found)))
      ;; The backend's own advice on how to sign in, a sentence it wrote, not the CLI's output.
      (is (search "codex login" (ch:detection-note (second found))))
      (is (equal "Claude Code will be used." (ch:detection-summary found))))
    (let ((found (ch:detect-backends :commands (%commands record :claude nil :codex nil))))
      (is (equal '(:not-installed :not-installed) (mapcar #'ch:detection-state found)))
      (is (equal "Claude Code is not installed." (ch:detection-sentence (first found))))
      (is (equal "No signed-in CLI was found. Sign in to one, or enter an API key."
                 (ch:detection-summary found))))
    (is (equal '(:codex) (mapcar #'ch:detection-vendor
                                 (ch:detect-backends :vendors '(:codex)
                                                     :commands (%commands record)))))))

;;; --- the order and consent --------------------------------------------------------------------

(test the-framework-sets-the-order-subscriptions-before-api-keys
  (let ((keys '(:claude "sk-test-key")))
    (is (equal '("claude" "codex" "claude-api-key")
               (%names (ch:backend-candidates :setting :auto :api-keys keys))))
    ;; The vendor the setting names comes first; the rest keep the framework's order.
    (is (equal '("codex" "claude" "claude-api-key")
               (%names (ch:backend-candidates :setting "subscription:codex" :api-keys keys))))
    ;; No key, no API-key candidate.
    (is (equal '("claude" "codex") (%names (ch:backend-candidates :setting :auto))))
    ;; A setting that names an API key runs on it alone, and needs no further consent.
    (let ((only (ch:backend-candidates :setting "api-key:claude" :api-keys keys)))
      (is (equal '("claude-api-key") (%names only)))
      (is (not (getf (first only) :consent-needed))))
    (let ((fallback (third (ch:backend-candidates :setting :auto :api-keys keys))))
      (is (getf fallback :billing))
      (is (getf fallback :consent-needed)))))

(test a-fallback-that-starts-billing-waits-for-the-users-consent
  (with-record (record)
    (let ((commands (%commands record :claude "ok" :codex "logged-out"))
          (keys '(:claude "sk-test-key")))
      ;; Claude's subscription is passed over, as after a usage limit, and Codex is not signed
      ;; in, so the only backend ready is Claude's API key.
      (multiple-value-bind (chosen events)
          (%events-of
           (lambda ()
             (handler-case (ch:choose-backend :setting :auto :api-keys keys :commands commands
                                              :skip '("claude"))
               (ch:billing-consent-required (c)
                 (list :waiting (ab:backend-error-backend c) (ch:billing-consent-required-vendor c))))))
        (is (equal '(:waiting "claude-api-key" :claude) chosen))
        (is (null (%of-type :backend-fallback events)) "no fallback happened before consent"))
      ;; With the consent recorded, the same call falls back to the key and says so.
      (multiple-value-bind (chosen events)
          (%events-of
           (lambda ()
             (ch:choose-backend :setting :auto :api-keys keys :commands commands :skip '("claude")
                                :consent (lambda (vendor) (eq vendor :claude)))))
        (is (equal "claude-api-key" (ab:backend-name chosen)))
        (let ((fallback (first (%of-type :backend-fallback events))))
          (is (equal "claude" (evt:event-get fallback :from)))
          (is (equal "claude-api-key" (evt:event-get fallback :to)))
          (is (eq t (evt:event-get fallback :billing))))
        (is (equal '(("codex" . :logged-out) ("claude-api-key" . :ready))
                   (mapcar (lambda (e) (cons (evt:event-get e :backend) (evt:event-get e :state)))
                           (%of-type :backend-state events)))))
      ;; Or a handler gives the consent once the user has agreed.
      (is (equal "claude-api-key"
                 (ab:backend-name
                  (handler-bind ((ch:billing-consent-required
                                   (lambda (c) (declare (ignore c)) (invoke-restart 'ch:give-billing-consent))))
                    (ch:choose-backend :setting :auto :api-keys keys :commands commands
                                       :skip '("claude"))))))
      ;; Consent for another vendor is not consent for this one.
      (signals ch:billing-consent-required
        (ch:choose-backend :setting :auto :api-keys keys :commands commands :skip '("claude")
                           :consent (lambda (vendor) (eq vendor :codex)))))))

(test a-subscription-at-its-limit-falls-back-to-another-without-billing
  (with-record (record)
    (multiple-value-bind (chosen events)
        (%events-of (lambda ()
                      (ch:choose-backend :setting :auto :commands (%commands record)
                                         :skip '("claude") :vendor-consent #'%agree)))
      (is (equal "codex" (ab:backend-name chosen)))
      (let ((fallback (first (%of-type :backend-fallback events))))
        (is (equal "claude" (evt:event-get fallback :from)))
        (is (null (evt:event-get fallback :billing)))))
    ;; The first in the order, ready, is chosen with no fallback event.
    (multiple-value-bind (chosen events)
        (%events-of (lambda () (ch:choose-backend :setting :auto :commands (%commands record))))
      (is (equal "claude" (ab:backend-name chosen)))
      (is (null (%of-type :backend-fallback events))))
    (signals ab:no-backend-ready
      (ch:choose-backend :setting :auto :commands (%commands record :claude nil :codex nil)))))

(test a-turn-that-finds-the-user-signed-out-or-at-a-limit-emits-the-state
  (with-record (record)
    (let ((session (ab:open-session (%backend "limit" record))))
      (unwind-protect
           (multiple-value-bind (value events)
               (%events-of (lambda () (handler-case (ab:send-turn session "x")
                                        (ab:backend-usage-limit () :limited))))
             (is (eq :limited value))
             (let ((state (first (%of-type :backend-state events))))
               (is (eq :usage-limit (evt:event-get state :state)))
               (is (equal "claude" (evt:event-get state :backend)))
               (is (eql (+ 1800000000 2208988800) (evt:event-get state :resets-at)))))
        (ab:close-session session)))
    (let ((session (ab:open-session (%backend "logged-out" record :auth :subscription))))
      (unwind-protect
           (multiple-value-bind (value events)
               (%events-of (lambda () (handler-case (ab:send-turn session "x")
                                        (ab:backend-not-logged-in () :out))))
             (is (eq :out value))
             (is (eq :logged-out (evt:event-get (first (%of-type :backend-state events)) :state))))
        (ab:close-session session)))))

;;; --- review of #1591: the environment, whitespace, detection order, other statuses -------------

(defmacro with-setting-variable ((value) &body body)
  "Run BODY with PRAXEON_AGENT_BACKEND set to VALUE, or unset when VALUE is NIL, on Unix."
  #-win32
  `(let ((before (uiop:getenv ch:+setting-variable+)))
     (if ,value
         (sb-posix:setenv ch:+setting-variable+ ,value 1)
         (sb-posix:unsetenv ch:+setting-variable+))
     (unwind-protect (progn ,@body)
       (if before
           (sb-posix:setenv ch:+setting-variable+ before 1)
           (sb-posix:unsetenv ch:+setting-variable+))))
  #+win32
  `(progn ,value ,@body))

(test the-setting-from-the-environment-unset-empty-padded-or-malformed
  #+win32 (skip "these tests set PRAXEON_AGENT_BACKEND in this process, which they do only on Unix")
  #-win32
  (progn
    (with-setting-variable (nil)
      (is (equal '(:kind :auto) (ch:backend-setting))))
    (with-setting-variable ("")
      (is (equal '(:kind :auto) (ch:backend-setting))))
    (with-setting-variable (" 	")
      (is (equal '(:kind :auto) (ch:backend-setting))))
    (with-setting-variable (" subscription : codex
")
      (is (equal '(:kind :subscription :vendor :codex) (ch:backend-setting))))
    (dolist (bad '("subscription:" ":claude" "subscription" "api-key:claude:extra"))
      (with-setting-variable (bad)
        (signals ch:invalid-backend-setting (ch:backend-setting))))))

(test a-setting-string-makes-no-new-keyword
  (signals ch:invalid-backend-setting (ch:backend-setting "subscription:zzqq-no-such-vendor"))
  (signals ch:invalid-backend-setting (ch:backend-setting "zzqq-no-such-kind:claude"))
  (is (null (find-symbol "ZZQQ-NO-SUCH-VENDOR" :keyword)))
  (is (null (find-symbol "ZZQQ-NO-SUCH-KIND" :keyword))))

(test an-api-key-setting-from-the-environment-still-needs-consent
  "A value of PRAXEON_AGENT_BACKEND left in a shell profile or CI cannot start per-token billing:
read from the environment, an API-key setting still asks for consent. Passed in code, it does not."
  (is (not (getf (first (ch:backend-candidates :setting "api-key:claude" :api-keys '(:claude "sk-test-key")))
                 :consent-needed)))
  #+win32 (skip "these tests set PRAXEON_AGENT_BACKEND in this process, which they do only on Unix")
  #-win32
  (with-record (record)
    (let ((keys '(:claude "sk-test-key")))
      (with-setting-variable ("api-key:claude")
        (let ((only (ch:backend-candidates :api-keys keys)))
          (is (equal '("claude-api-key") (%names only)))
          (is (getf (first only) :consent-needed)))
        (signals ch:billing-consent-required
          (ch:choose-backend :api-keys keys :commands (%commands record)))
        (is (equal "claude-api-key"
                   (ab:backend-name (ch:choose-backend :api-keys keys :commands (%commands record)
                                                       :consent (lambda (v) (eq v :claude))))))
        (is (equal "Claude Code's API key will be used once you agree to per-token billing."
                   (ch:detection-summary '() :api-keys keys)))
        ;; An explicit NIL reads the environment too, so it needs consent too.
        (is (equal "Claude Code's API key will be used once you agree to per-token billing."
                   (ch:detection-summary '() :setting nil :api-keys keys)))))))

(test a-consent-function-that-signals-stops-the-choice
  (with-record (record)
    (signals simple-error
      (ch:choose-backend :setting :auto :api-keys '(:claude "sk-test-key")
                         :commands (%commands record :claude "ok" :codex "logged-out")
                         :skip '("claude")
                         :consent (lambda (vendor) (declare (ignore vendor))
                                    (error "the consent store could not be read"))))))

(test a-backend-whose-status-is-unknown-or-times-out-is-passed-over
  (with-record (record)
    (dolist (mode '("status-junk" "status-hang"))
      (let ((ab:*status-seconds* 1))
        (multiple-value-bind (chosen events)
            (%events-of (lambda () (ch:choose-backend :setting :auto :vendor-consent #'%agree
                                                      :commands (%commands record :claude mode))))
          (is (equal "codex" (ab:backend-name chosen)) "~A" mode)
          (is (eq :unknown (evt:event-get (first (%of-type :backend-state events)) :state)) "~A" mode)
          (is (equal "claude" (evt:event-get (first (%of-type :backend-fallback events)) :from))))))))

(test a-claude-cli-signed-in-to-an-account-billed-per-token-is-not-a-subscription
  (with-record (record)
    (let ((found (first (ch:detect-backends :vendors '(:claude)
                                            :commands (%commands record :claude "console")))))
      (is (eq :logged-out (ch:detection-state found)))
      (is (search "billed per token" (ch:detection-note found))))
    (is (equal "codex" (ab:backend-name
                        (ch:choose-backend :setting :auto :vendor-consent #'%agree
                                           :commands (%commands record :claude "console")))))))

(test the-summary-follows-the-setting
  (with-record (record)
    (let ((found (ch:detect-backends :commands (%commands record))))
      (is (equal "Claude Code will be used." (ch:detection-summary found :setting :auto)))
      (is (equal "Codex will be used." (ch:detection-summary found :setting "subscription:codex")))
      (is (equal "Claude Code's API key will be used."
                 (ch:detection-summary found :setting "api-key:claude"
                                             :api-keys '(:claude "sk-test-key")))))))

(test a-codex-turn-at-its-usage-limit-emits-the-state
  (let* ((record (%fresh-record))
         (session (ab:open-session (%codex "limit" record))))
    (unwind-protect
         (multiple-value-bind (value events)
             (%events-of (lambda () (handler-case (ab:send-turn session "x")
                                      (ab:backend-usage-limit () :limited))))
           (is (eq :limited value))
           (let ((state (first (%of-type :backend-state events))))
             (is (eq :usage-limit (evt:event-get state :state)))
             (is (equal "codex" (evt:event-get state :backend)))
             (is (eql (+ 1800000000 2208988800) (evt:event-get state :resets-at)))))
      (ab:close-session session)
      (ignore-errors (delete-file record)))))

;;; --- second review of #1591 -----------------------------------------------------------------

(test a-claude-sign-in-that-does-not-say-its-method-is-unknown
  (with-record (record)
    (let ((found (first (ch:detect-backends :vendors '(:claude)
                                            :commands (%commands record :claude "no-method")))))
      (is (eq :unknown (ch:detection-state found))))))

;;; --- a change of vendor, and a chosen vendor that is not set up (the maintainer's ruling) ------

(test changing-to-another-vendors-subscription-waits-for-the-users-consent
  (with-record (record)
    ;; Under auto, both when the first vendor is passed over and when it is not ready.
    (loop for (claude skip) in '(("ok" ("claude")) ("logged-out" ()) (nil ()))
          do (multiple-value-bind (outcome events)
                 (%events-of
                  (lambda ()
                    (handler-case (ch:choose-backend :setting :auto :skip skip
                                                     :commands (%commands record :claude claude))
                      (ch:vendor-change-consent-required (c)
                        (list (ch:vendor-change-consent-required-from c)
                              (ch:vendor-change-consent-required-to c)
                              (ab:backend-error-backend c))))))
               (is (equal '(:claude :codex "codex") outcome))
               (is (null (%of-type :backend-fallback events)) "no change happened before consent")))
    ;; The other way round, when the setting names Codex.
    (flet ((choose (&rest more)
             (ab:backend-name (apply #'ch:choose-backend :setting "subscription:codex"
                                                         :commands (%commands record)
                                                         :skip '("codex") more))))
      (signals ch:vendor-change-consent-required (choose))
      ;; Consent to another change, or to billing, is not consent to this one.
      (signals ch:vendor-change-consent-required (choose :vendor-consent #'%agree))
      (signals ch:vendor-change-consent-required (choose :consent (constantly t)))
      (is (equal "claude" (choose :vendor-consent (lambda (from to)
                                                    (and (eq from :codex) (eq to :claude))))))
      (is (equal "claude" (handler-bind ((ch:vendor-change-consent-required
                                           (lambda (c) (declare (ignore c))
                                             (invoke-restart 'ch:give-vendor-change-consent))))
                            (choose)))))
    ;; Consent to a change of vendor is not consent to billing.
    (signals ch:billing-consent-required
      (ch:choose-backend :setting :auto :skip '("claude" "codex") :commands (%commands record)
                         :api-keys '(:claude "sk-test-key") :vendor-consent (constantly t)))))

(test a-chosen-vendor-that-is-not-set-up-is-reported-and-the-change-waits
  (with-record (record)
    (flet ((choose (setting commands &rest more)
             (handler-case (ab:backend-name (apply #'ch:choose-backend :setting setting
                                                                       :commands commands more))
               (ch:backend-setup-required (c)
                 (list (ch:backend-setup-required-vendor c) (ch:backend-setup-required-kind c)
                       (ab:status-state (ch:backend-setup-required-status c))
                       (praxeon/conditions:praxeon-error-detail c))))))
      ;; Claude Code is ready and every consent is given, but the user chose Codex: it waits.
      (destructuring-bind (vendor kind state detail)
          (choose "subscription:codex" (%commands record :codex "logged-out")
                  :vendor-consent (constantly t) :consent (constantly t))
        (is (equal '(:codex :subscription :logged-out) (list vendor kind state)))
        (is (search "Codex is installed but not signed in." detail))
        (is (search "codex login" detail)))
      (destructuring-bind (vendor kind state detail)
          (choose "subscription:codex" (%commands record :codex nil))
        (is (equal '(:codex :subscription :not-installed) (list vendor kind state)))
        (is (search "Codex is not installed." detail)))
      ;; An API key chosen and not entered yet, with billing agreed to.
      (destructuring-bind (vendor kind state detail)
          (choose "api-key:claude" (%commands record) :consent (constantly t))
        (is (equal '(:claude :api-key :logged-out) (list vendor kind state)))
        (is (equal "Claude Code has no API key." detail)))
      ;; Once it is set up, the same call makes the change.
      (is (equal "codex" (choose "subscription:codex" (%commands record))))
      (is (equal "claude-api-key" (choose "api-key:claude" (%commands record)
                                          :api-keys '(:claude "sk-test-key")))))
    ;; Passing it over goes on to the next, whose consent still applies.
    (signals ch:vendor-change-consent-required
      (handler-bind ((ch:backend-setup-required
                       (lambda (c) (declare (ignore c)) (invoke-restart 'ch:pass-over-backend))))
        (ch:choose-backend :setting "subscription:codex"
                           :commands (%commands record :codex "logged-out"))))))

(test the-summary-says-what-the-choice-waits-for
  (with-record (record)
    (let ((claude-only (ch:detect-backends :commands (%commands record :codex "logged-out")))
          (codex-only (ch:detect-backends :commands (%commands record :claude nil)))
          (neither (ch:detect-backends :commands (%commands record :claude nil :codex nil))))
      (is (equal "Codex is installed but not signed in. Set it up, or choose Claude Code instead."
                 (ch:detection-summary claude-only :setting "subscription:codex")))
      (is (equal "Codex will be used once you agree to use it instead of Claude Code."
                 (ch:detection-summary codex-only :setting :auto)))
      (is (equal "Codex is not installed. Set it up, or choose an API key instead."
                 (ch:detection-summary neither :setting "subscription:codex")))
      ;; The vendor the setting names was not asked about, so only CHOOSE-BACKEND can tell.
      (is (equal "Codex will be used if it is set up."
                 (ch:detection-summary (remove :codex claude-only :key #'ch:detection-vendor)
                                       :setting "subscription:codex")))
      (is (equal "Claude Code has no API key. Enter one to use it."
                 (ch:detection-summary claude-only :setting "api-key:claude")))
      (is (equal "Claude Code is not installed. Install it to use its API key."
                 (ch:detection-summary codex-only :setting "api-key:claude"
                                                  :api-keys '(:claude "sk-test-key")))))))

(test the-summary-under-auto-names-an-api-key-when-no-cli-is-signed-in
  (with-record (record)
    (let* ((commands (%commands record :claude "logged-out" :codex "logged-out"))
           (keys '(:claude "sk-test-key"))
           (found (ch:detect-backends :commands commands)))
      (is (equal (format nil "No signed-in CLI was found. ~A"
                         "Claude Code's API key will be used once you agree to per-token billing.")
                 (ch:detection-summary found :setting :auto :api-keys keys)))
      ;; What it says is what CHOOSE-BACKEND does.
      (signals ch:billing-consent-required
        (ch:choose-backend :setting :auto :api-keys keys :commands commands))
      (is (equal "claude-api-key"
                 (ab:backend-name (ch:choose-backend :setting :auto :api-keys keys
                                                     :commands commands :consent (constantly t)))))
      (is (equal "No signed-in CLI was found. Sign in to one, or enter an API key."
                 (ch:detection-summary found :setting :auto :api-keys '(:claude "")))))
    ;; The key runs through the CLI, so it needs the CLI.
    (let* ((commands (%commands record :claude nil :codex "logged-out"))
           (found (ch:detect-backends :commands commands)))
      (is (equal "No signed-in CLI was found. Install Claude Code to use its API key."
                 (ch:detection-summary found :setting :auto :api-keys '(:claude "sk-test-key"))))
      (signals ab:backend-error
        (ch:choose-backend :setting :auto :api-keys '(:claude "sk-test-key")
                           :commands commands :consent (constantly t))))))

(test billing-consent-alone-does-not-move-a-codex-user-to-a-claude-api-key
  "The setting names Codex, and both subscriptions are passed over, as at their usage limits, so
the order reaches Claude's API key: another vendor, and per-token billing."
  (with-record (record)
    (let ((commands (%commands record)))
      (flet ((choose (&rest more)
               (ab:backend-name (apply #'ch:choose-backend :setting "subscription:codex"
                                                           :commands commands
                                                           :api-keys '(:claude "sk-test-key")
                                                           :skip '("codex" "claude") more)))
             (codex-to-claude (from to) (and (eq from :codex) (eq to :claude))))
        (signals ch:vendor-change-consent-required (choose :consent (constantly t)))
        (signals ch:billing-consent-required (choose :vendor-consent #'codex-to-claude))
        (is (equal "claude-api-key" (choose :consent (lambda (vendor) (eq vendor :claude))
                                            :vendor-consent #'codex-to-claude)))))))

(test each-backend-says-whose-account-it-runs-on-and-whether-it-is-billed
  "What REQUIRE-MOVE-CONSENT reads. It agrees with what BACKEND-CANDIDATES says of each."
  (dolist (candidate (append (ch:backend-candidates :setting :auto :api-keys '(:claude "sk-test-key"))
                             (ch:backend-candidates :setting "api-key:claude"
                                                    :api-keys '(:claude "sk-test-key"))))
    (let ((backend (getf candidate :backend)))
      (is (eq (getf candidate :vendor) (ab:backend-vendor backend)))
      (is (eq (getf candidate :billing) (ab:backend-billed-p backend))))))
