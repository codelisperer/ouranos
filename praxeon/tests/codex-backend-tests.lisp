;;;; codex-backend-tests.lisp --- the codex app-server backend (#1546)
;;;;
;;;; These start tests/fake-codex.lisp in place of `codex', with this image's SBCL, so nothing here
;;;; calls a model, needs the Codex CLI, or reads anyone's Codex configuration. The stand-in
;;;; speaks app-server's JSON-RPC in the shapes measured on codex-cli 0.179.0 and records what it
;;;; was sent, which the tests read back.

(cl:in-package #:praxeon/agent-backend/tests)

(in-suite agent-backend)

(defparameter *fake-codex*
  (asdf:system-relative-pathname :praxeon "tests/fake-codex.lisp"))

(defun %codex (mode record)
  (cx:make-codex-backend
   :command (list (namestring sb-ext:*runtime-pathname*)
                  "--core" (namestring sb-ext:*core-pathname*)
                  "--script" (namestring *fake-codex*)
                  (%quicklisp-setup) mode (namestring record))))

(defun %recorded (record prefix)
  "The recorded lines that start with PREFIX, without it."
  (loop for line in (%record-lines record)
        when (uiop:string-prefix-p prefix line) collect (subseq line (length prefix))))

(defun %thread-params (record)
  "The thread/start params the stand-in recorded, parsed."
  (let ((line (first (%recorded record "thread "))))
    (and line (jzon:parse line))))

(defun %path (object &rest keys)
  (loop for key in keys do (setf object (and (hash-table-p object) (gethash key object))))
  object)

(defmacro with-codex-session ((session mode record &rest open-keys) &body body)
  `(let* ((,record (%fresh-record))
          (,session (ab:open-session (%codex ,mode ,record) ,@open-keys)))
     (unwind-protect (progn ,@body)
       (ab:close-session ,session)
       (ignore-errors (delete-file ,record)))))

(defun %events-of (thunk)
  "Call THUNK, and return its value and the events it emitted, in order."
  (let ((events '()))
    (let ((value (evt:with-observer ((lambda (event) (push event events)))
                   (funcall thunk))))
      (values value (nreverse events)))))

;;; --- status ---------------------------------------------------------------------------------

(test codex-status-reads-the-version-and-whether-codex-is-signed-in-with-chatgpt
  (with-parent-variable ("OPENAI_API_KEY" "sk-from-the-parent")
    (let ((record (%fresh-record)))
      (unwind-protect
           (let ((ready (ab:backend-status (%codex "ok" record))))
             (is (eq :ready (ab:status-state ready)))
             (is (equal "0.179.0" (ab:status-version ready)))
             (is (null (ab:status-note ready)))
             (is (eq :logged-out (ab:status-state (ab:backend-status (%codex "logged-out" record)))))
             ;; Signed in with an API key is not the sign-in this backend runs on.
             (let ((key (ab:backend-status (%codex "api-key" record))))
               (is (eq :logged-out (ab:status-state key)))
               (is (search "ChatGPT" (ab:status-note key))))
             (is (eq :unknown (ab:status-state (ab:backend-status (%codex "no-version" record)))))
             ;; `login status' is asked without the parent's key.
             #-win32
             (is (equal '("OPENAI_API_KEY=none")
                        (remove-duplicates (%recorded record "login-status ") :test #'equal))))
        (ignore-errors (delete-file record))))))

(test codex-status-is-not-installed-when-the-program-cannot-start
  (is (eq :not-installed
          (ab:status-state (ab:backend-status
                            (cx:make-codex-backend :command '("praxeon-no-such-codex-program")))))))

(test codex-status-ends-a-codex-that-never-answers
  (let ((ab:*status-seconds* 2)
        (record (%fresh-record)))
    (unwind-protect
         (let ((started (get-internal-real-time)))
           (is (eq :unknown (ab:status-state (ab:backend-status (%codex "version-hang" record)))))
           (is (< (/ (- (get-internal-real-time) started) internal-time-units-per-second) 15))
           #-win32
           (let ((pid (%recorded-pid record)))
             (is (and pid (%await (lambda () (not (%process-running-p pid))) :timeout 10)))))
      (ignore-errors (delete-file record)))))

;;; --- opening a session ------------------------------------------------------------------------

(test codex-session-starts-app-server-with-codex-s-own-tools-turned-off
  (with-codex-session (session "ok" record)
    (let ((arguments (%recorded record "arg ")))
      (is (equal "app-server" (first arguments)))
      ;; Written out here, so that a name taken out of +DISABLED-FEATURES+ fails. The shell is among
      ;; them (#1546 comment 7950975563); the last five are those a user can turn on (#1617).
      (dolist (feature '("apps" "plugins" "computer_use" "hooks" "shell_tool" "unified_exec"
                         "image_generation" "browser_use" "browser_use_external" "view_image" "goals"
                         "multi_agent" "multi_agent_v2" "tool_suggest" "sleep_tool"
                         "skill_mcp_dependency_install"
                         "host_skills_read" "config_tools" "request_permissions_tool"
                         "multi_env_copy_file" "deferred_executor"))
        (is (search (list "--disable" feature) arguments :test #'equal)
            "~A is not turned off" feature))
      (is (eql (length cx:+disabled-features+) (count "--disable" arguments :test #'equal)))
      ;; MCP tools are called through this one, so turning it off left none that could be (#1617).
      (is (search '("--enable" "code_mode_host") arguments :test #'equal))
      (is (not (search '("--disable" "code_mode_host") arguments :test #'equal))))))

;;; --- keeping apply_patch away from files (#1617) ----------------------------------------------

(test codex-thread-is-always-started-with-no-environments
  "With an environment, apply_patch tells the model whether a guessed line is in a file."
  (dolist (options (list '()
                         '(:system-prompt "You are terse." :model "chosen-model")
                         '(:mcp-servers ((:name "app" :command ("app-server-program")))
                           :allowed-tools ("mcp__app__lookup"))
                         (list :directory (uiop:temporary-directory))))
    (let ((record (%fresh-record)) (session nil))
      (unwind-protect
           (progn
             (setf session (apply #'ab:open-session (%codex "ok" record) options))
             (multiple-value-bind (environments present)
                 (gethash "environments" (%thread-params record))
               (is (and present (equalp #() environments)) "~S sent ~S" options environments)))
        (when session (ab:close-session session))
        (ignore-errors (delete-file record))))))

(test codex-a-session-whose-environment-is-not-off-is-refused
  "A Codex version that ignores the setting reports an environment, and one that does not report
environments gives null, or leaves them out. None of these gets a turn, and neither does an answer
of another type."
  (dolist (mode '("environment-ignored" "environment-unreported" "environment-absent"
                  "environment-string" "environment-object"))
    (let ((record (%fresh-record)))
      (unwind-protect
           (progn
             (signals cx:codex-environment-not-off (ab:open-session (%codex mode record)))
             (is (equal "thread/start" (car (last (%recorded record "call ")))))
             #-win32
             (let ((pid (%recorded-pid record)))
               (is (and pid (not (%process-running-p pid))))))
        (ignore-errors (delete-file record))))))

(test codex-thread-runs-read-only-with-the-user-s-servers-and-web-search-off
  (with-codex-session (session "ok" record)
    (let ((params (%thread-params record)))
      (is (equal "read-only" (%path params "sandbox")))
      (is (equal "never" (%path params "approvalPolicy")))
      (is (eq t (%path params "ephemeral")))
      (is (equal "disabled" (%path params "config" "web_search")))
      ;; The provider is pinned: the stand-in's pretend configuration sets another as its default.
      (is (equal "openai" (%path params "modelProvider")))
      (multiple-value-bind (enabled present) (gethash "enabled" (%path params "config" "agents"))
        (is (and present (null enabled)) "sub-agents are not turned off"))
      (dolist (name '("user-one" "user-two"))
        (multiple-value-bind (enabled present) (gethash "enabled" (%path params "config" "mcp_servers" name))
          (is (and present (null enabled)) "~A is not turned off" name)))
      ;; Only the names are taken from the user's configuration: a server's own settings, which
      ;; can hold a credential, are not copied into the thread.
      (is (not (search "do-not-read" (first (%recorded record "thread ")))))
      (is (not (search "user-one-command" (first (%recorded record "thread ")))))
      ;; The configuration is read for the session's directory, so a project's own servers are
      ;; among the names turned off.
      (is (equal (list (namestring (cx::%session-directory session))) (%recorded record "config-cwd ")))
      (is (equal "thr-1" (ab:session-id session))))))

(test codex-thread-gets-the-default-model-unless-the-app-names-one
  "The user's configuration can name a model their plan refuses, so the session passes model/list's
isDefault model rather than leaving the model to the configuration (#1534)."
  (with-codex-session (session "ok" record)
    (is (equal "default-model" (%path (%thread-params record) "model"))))
  (with-codex-session (session "ok" record :model "chosen-model")
    (is (equal "chosen-model" (%path (%thread-params record) "model")))
    (is (not (member "model/list" (%recorded record "call ") :test #'equal)))))

(test codex-system-prompts-become-base-or-developer-instructions
  (with-codex-session (session "ok" record :system-prompt "You are terse.")
    (is (equal "You are terse." (%path (%thread-params record) "baseInstructions")))
    (is (null (%path (%thread-params record) "developerInstructions"))))
  (with-codex-session (session "ok" record :append-system-prompt "Also be kind.")
    (is (equal "Also be kind." (%path (%thread-params record) "developerInstructions")))
    (is (null (%path (%thread-params record) "baseInstructions")))))

(test codex-session-servers-get-only-the-tools-allowed-tools-names
  ;; The stand-in reports the session's own servers as connected, so the session opening at all
  ;; shows the check after thread/start lets the servers the app asked for through.
  (with-codex-session (session "ok" record
                               :mcp-servers '((:name "app" :command ("app-server-program" "--stdio")
                                               :environment (("APP_TOKEN" . "t")))
                                              (:name "other" :command ("other-program")))
                               :allowed-tools '("mcp__app__lookup" "mcp__app__save"))
    (let ((servers (%path (%thread-params record) "config" "mcp_servers")))
      (is (equal "app-server-program" (%path servers "app" "command")))
      (is (equalp #("--stdio") (%path servers "app" "args")))
      (is (equal "t" (%path servers "app" "env" "APP_TOKEN")))
      (is (equalp #("lookup" "save") (%path servers "app" "enabled_tools")))
      ;; Without this Codex refuses each call of a tool that is not marked read-only (#1617).
      (is (equal "approve" (%path servers "app" "default_tools_approval_mode")))
      (is (eql cx:*tool-seconds* (%path servers "app" "tool_timeout_sec")))
      (is (eql cx:*server-start-seconds* (%path servers "app" "startup_timeout_sec")))
      ;; The user's servers are turned off and given nothing else.
      (is (= 1 (hash-table-count (%path servers "user-one"))))
      ;; A server none of ALLOWED-TOOLS names gets no tools.
      (is (equalp #() (%path servers "other" "enabled_tools")))
      (is (not (nth-value 1 (gethash "enabled" (%path servers "app")))))
      ;; The check after thread/start saw the session's own servers running, and let them through.
      (is (member "listed app connected" (%record-lines record) :test #'equal))
      (is (member "listed other connected" (%record-lines record) :test #'equal))
      (is (member "listed user-one disabled" (%record-lines record) :test #'equal)))))

(test codex-a-session-whose-own-server-did-not-start-is-refused-by-name
  (dolist (mode '("own-failed" "own-missing" "own-stuck"))
    (let ((record (%fresh-record)) (failure nil)
          ;; "own-stuck" is waited for: two and a half seconds here.
          (cx:*server-start-seconds* 1))
      (unwind-protect
           (progn
             (handler-case (ab:open-session (%codex mode record)
                                            :mcp-servers '((:name "app" :command ("app-server-program"))
                                                           (:name "other" :command ("other-program")))
                                            :allowed-tools '("mcp__app__lookup"))
               (ab:backend-mcp-servers-not-started (e) (setf failure e)))
             (is (equal '("app") (and failure (ab:backend-mcp-servers-not-started-servers failure))) "~A" mode)
             (is (and failure (search "\"app\"" (princ-to-string failure))))
             (is (not (member "turn/start" (%recorded record "call ") :test #'equal)))
             ;; The refused session's app-server has been ended.
             #-win32
             (let ((pid (%recorded-pid record)))
               (is (and pid (not (%process-running-p pid))))))
        (ignore-errors (delete-file record))))))

(test codex-a-server-that-is-still-starting-is-waited-for
  "app-server can answer mcpServerStatus/list before the servers have started (#1617)."
  (with-codex-session (session "own-starting" record
                               :mcp-servers '((:name "app" :command ("app-server-program")))
                               :allowed-tools '("mcp__app__lookup"))
    (is (equal "thr-1" (ab:session-id session)))
    (is (eql 4 (count "mcpServerStatus/list" (%recorded record "call ") :test #'equal)))))

(test codex-refuses-options-it-cannot-honour
  (let ((record (%fresh-record)))
    (unwind-protect
         (progn
           (signals ab:backend-option-unsupported (ab:open-session (%codex "ok" record) :resume "thr-0"))
           (signals ab:backend-option-unsupported (ab:open-session (%codex "ok" record) :max-turns 3))
           (signals ab:backend-option-unsupported
             (ab:open-session (%codex "ok" record) :system-prompt "a" :append-system-prompt "b"))
           ;; None of those started app-server.
           (is (null (%recorded record "args")))
           ;; A tool for a server the session does not have.
           (signals ab:backend-option-unsupported
             (ab:open-session (%codex "ok" record) :allowed-tools '("mcp__nowhere__tool")))
           ;; A server named like one of the user's: Codex would merge the user's settings into it.
           (signals ab:backend-option-unsupported
             (ab:open-session (%codex "ok" record)
                              :mcp-servers '((:name "user-one" :command ("x"))))))
      (ignore-errors (delete-file record)))))

(test codex-session-is-refused-when-codex-is-not-signed-in
  (let ((record (%fresh-record)))
    (unwind-protect
         (progn
           (signals ab:backend-not-logged-in (ab:open-session (%codex "logged-out" record)))
           (is (not (member "thread/start" (%recorded record "call ") :test #'equal))))
      (ignore-errors (delete-file record)))))

(test codex-session-is-refused-on-an-api-key-sign-in
  (let ((record (%fresh-record)) (failure nil))
    (unwind-protect
         (progn
           (handler-case (ab:open-session (%codex "api-key" record))
             (ab:backend-auth-mismatch (e) (setf failure e)))
           (is (equal "chatgpt" (and failure (ab:backend-auth-mismatch-expected failure))))
           (is (equal "apiKey" (and failure (ab:backend-auth-mismatch-actual failure))))
           (is (not (member "thread/start" (%recorded record "call ") :test #'equal))))
      (ignore-errors (delete-file record)))))

(test codex-session-gets-no-openai-key-from-this-process
  (with-parent-variable ("OPENAI_API_KEY" "sk-from-the-parent")
    (with-parent-variable ("CODEX_API_KEY" "sk-codex-from-the-parent")
      (with-parent-variable ("PRAXEON_AB_TEST" "kept")
        (with-codex-session (session "ok" record)
          #-win32
          (progn
            (is (equal '("none") (%recorded record "env OPENAI_API_KEY=")))
            (is (equal '("none") (%recorded record "env CODEX_API_KEY=")))
            (is (equal '("kept") (%recorded record "env PRAXEON_AB_TEST=")))))))))

(test codex-session-variables-are-removed-whatever-their-case
  "Windows reads variable names without case, so openai_api_key there is OPENAI_API_KEY. The
filter compares without case on every system; this runs where a test can set the variable."
  (with-parent-variable ("openai_api_key" "sk-lower-case")
    (with-codex-session (session "ok" record)
      #-win32
      (is (equal '("none") (%recorded record "env openai_api_key="))))))

(test codex-session-is-refused-when-turns-would-go-to-another-provider
  (let ((record (%fresh-record)) (failure nil))
    (unwind-protect
         (progn
           (handler-case (ab:open-session (%codex "provider" record))
             (ab:backend-auth-mismatch (e) (setf failure e)))
           (is (equal "openai" (and failure (ab:backend-auth-mismatch-expected failure))))
           (is (equal "custom" (and failure (ab:backend-auth-mismatch-actual failure))))
           (is (not (member "turn/start" (%recorded record "call ") :test #'equal))))
      (ignore-errors (delete-file record)))))

(test codex-a-repeated-page-of-server-status-fails-the-open
  (let ((record (%fresh-record)))
    (unwind-protect
         (let ((failure (handler-case (progn (ab:open-session (%codex "cursor-loop" record)) nil)
                          (ab:backend-turn-failed (e) e))))
           (is (eq :error (and failure (ab:backend-turn-failed-reason failure))))
           (is (<= (count "mcpServerStatus/list" (%recorded record "call ") :test #'equal) 2)))
      (ignore-errors (delete-file record)))))

;;; --- keeping the user's MCP servers out (#1546 comments 7858819493 and 7858824084) -------------

(test codex-a-server-from-a-source-config-read-does-not-name-is-refused
  "A server app-server runs that `config/read' did not name, as from a source added after the
configuration was read, is caught by the check after thread/start, before any turn."
  (let ((record (%fresh-record)) (failure nil))
    (unwind-protect
         (progn
           (handler-case (ab:open-session (%codex "hidden-server" record))
             (cx:codex-mcp-servers-not-off (e) (setf failure e)))
           (is (eql 1 (and failure (cx:codex-mcp-servers-not-off-count failure))))
           ;; The condition's text gives a count and not the server's name.
           (is (and failure (not (search "user-hidden" (princ-to-string failure)))))
           (is (not (member "turn/start" (%recorded record "call ") :test #'equal)))
           ;; The refused session's app-server has been ended.
           #-win32
           (let ((pid (%recorded-pid record)))
             (is (and pid (not (%process-running-p pid))))))
      (ignore-errors (delete-file record)))))

(test codex-a-server-the-session-did-not-ask-for-that-is-starting-is-refused-at-once
  (let ((record (%fresh-record)) (failure nil))
    (unwind-protect
         (progn
           (handler-case (ab:open-session (%codex "hidden-starting" record))
             (cx:codex-mcp-servers-not-off (e) (setf failure e)))
           (is (eql 1 (and failure (cx:codex-mcp-servers-not-off-count failure))))
           (is (eql 1 (count "mcpServerStatus/list" (%recorded record "call ") :test #'equal))))
      (ignore-errors (delete-file record)))))

(test codex-a-server-that-was-starting-is-refused-though-it-is-off-a-moment-later
  "The app's own server is still starting, so the statuses are asked for again; the other one has run
by then. Control: one that Codex had not looked at yet, and that is off, is no problem."
  (flet ((open-it (mode record)
           (ab:open-session (%codex mode record)
                            :mcp-servers '((:name "app" :command ("app-server-program")))
                            :allowed-tools '("mcp__app__lookup"))))
    (let ((record (%fresh-record)) (failure nil))
      (unwind-protect
           (progn
             (handler-case (ab:close-session (open-it "hidden-brief" record))
               (cx:codex-mcp-servers-not-off (e) (setf failure e)))
             (is (eql 1 (and failure (cx:codex-mcp-servers-not-off-count failure))))
             (is (eql 1 (count "mcpServerStatus/list" (%recorded record "call ") :test #'equal))))
        (ignore-errors (delete-file record))))
    (let ((record (%fresh-record)))
      (unwind-protect
           (let ((session (open-it "hidden-late" record)))
             (is (equal "thr-1" (ab:session-id session)))
             (is (eql 4 (count "mcpServerStatus/list" (%recorded record "call ") :test #'equal)))
             (ab:close-session session))
        (ignore-errors (delete-file record))))))

(test codex-a-server-that-stays-starting-is-asked-about-less-and-less-often
  "The wait here is five seconds, which at a fixed 0.2 seconds was about 25 requests (#1617). With
the pauses doubled it is six, and fewer when the machine stalls during the wait, so only too many is
a failure. That a server is asked about again at all is what the own-starting tests show."
  (let ((record (%fresh-record)) (cx:*server-start-seconds* 2))
    (unwind-protect
         (progn
           (signals ab:backend-mcp-servers-not-started
             (ab:open-session (%codex "own-stuck" record)
                              :mcp-servers '((:name "app" :command ("app-server-program")))
                              :allowed-tools '("mcp__app__lookup")))
           (let ((requests (count "mcpServerStatus/list" (%recorded record "call ") :test #'equal)))
             (is (<= 1 requests 7) "~D requests" requests)))
      (ignore-errors (delete-file record)))))

(test codex-a-configured-server-left-on-is-refused
  "Control for the check after thread/start: when the list of servers turned off misses one that
the configuration names, that server stays on, and the session is refused. This shows the check,
not only the list, is what keeps the server out."
  (let* ((record (%fresh-record))
         (original (fdefinition 'cx::%configured-server-names))
         (failure nil))
    (unwind-protect
         (progn
           (setf (fdefinition 'cx::%configured-server-names)
                 (lambda (session) (remove "user-two" (funcall original session) :test #'equal)))
           (handler-case (ab:open-session (%codex "ok" record))
             (cx:codex-mcp-servers-not-off (e) (setf failure e)))
           (is (eql 1 (and failure (cx:codex-mcp-servers-not-off-count failure))))
           (is (not (member "turn/start" (%recorded record "call ") :test #'equal))))
      (setf (fdefinition 'cx::%configured-server-names) original)
      (ignore-errors (delete-file record)))))

(test codex-a-server-that-starts-during-a-turn-ends-the-session
  (with-codex-session (session "late-server" record)
    (signals ab:backend-turn-failed (ab:send-turn session "hello"))
    (signals ab:backend-turn-failed (ab:send-turn session "again"))
    (is (not (member "turn 2 again" (%record-lines record) :test #'equal)))))

(test codex-a-command-item-ends-the-session
  "The backend turns off Codex's shell. A commandExecution item would mean it is on, so the
session ends rather than letting the command's result reach the turn."
  (with-codex-session (session "command" record)
    (let ((failure (handler-case (progn (ab:send-turn session "hello") nil)
                     (ab:backend-turn-failed (e) e))))
      (is (eq :error (and failure (ab:backend-turn-failed-reason failure))))
      (is (search "commandExecution" (princ-to-string failure))))))

(test codex-a-command-on-another-thread-also-ends-the-session
  "A sub-agent's command is on its own thread, which is not the session's, and still ends it."
  (with-codex-session (session "foreign-command" record)
    (let ((failure (handler-case (progn (ab:send-turn session "hello") nil)
                     (ab:backend-turn-failed (e) e))))
      (is (eq :error (and failure (ab:backend-turn-failed-reason failure))))
      (is (search "commandExecution" (princ-to-string failure))))))

(test codex-a-web-search-item-ends-the-session
  (with-codex-session (session "web-search" record)
    (let ((failure (handler-case (progn (ab:send-turn session "hello") nil)
                     (ab:backend-turn-failed (e) e))))
      (is (search "webSearch" (princ-to-string failure))))))

;;; --- turns ----------------------------------------------------------------------------------

(test codex-turn-returns-the-answer-and-emits-its-events
  (with-codex-session (session "ok" record)
    (multiple-value-bind (result events) (%events-of (lambda () (ab:send-turn session "hello")))
      (is (equal "answer 1: hello" (ab:turn-result-text result)))
      (is (equal "thr-1" (ab:turn-result-session-id result)))
      ;; The turn's own usage: `last', not the thread's running `total'.
      (is (eql 120 (ab:turn-result-input result)))
      (is (eql 7 (ab:turn-result-output result)))
      (is (eql 80 (ab:turn-result-cache-read result)))
      (is (null (ab:turn-result-cost result)))
      (flet ((of (kind) (remove kind events :key #'evt:event-type :test-not #'eq))
             (field (key) (lambda (e) (evt:event-get e key))))
        ;; A delta from another thread, such as a sub-agent's, is not this session's text.
        (is (equal '("ans") (mapcar (field :text) (of :text-delta))))
        (is (equal '("mcp__app__lookup") (mapcar (field :name) (of :tool-call))))
        (is (equal '("found") (mapcar (field :content) (of :tool-result))))
        (is (equal '(120) (mapcar (field :input) (of :usage))))
        (let ((limit (first (of :rate-limit))))
          (is (equal "allowed" (and limit (evt:event-get limit :status))))
          (is (equal "300-minute" (and limit (evt:event-get limit :window))))
          (is (eql (+ 1800000000 2208988800) (and limit (evt:event-get limit :resets-at)))))))
    ;; A second turn goes to the same process.
    (is (equal "answer 2: again" (ab:turn-result-text (ab:send-turn session "again"))))
    (is (= 1 (count "args" (%record-lines record) :test #'equal)))))

(test codex-turn-with-a-json-schema-returns-the-record
  (let ((schema (jzon:parse "{\"type\": \"object\", \"properties\": {\"answer\": {\"type\": \"integer\"}}}")))
    (with-codex-session (session "schema" record :json-schema schema)
      (let ((result (ab:send-turn session "hello")))
        (is (eql 42 (gethash "answer" (ab:turn-result-structured result))))
        (is (= 1 (length (%recorded record "output-schema "))))))))

(test codex-failed-turns-signal-what-went-wrong
  (with-codex-session (session "auth" record)
    (signals ab:backend-not-logged-in (ab:send-turn session "hello")))
  (with-codex-session (session "limit" record)
    (let ((failure (handler-case (progn (ab:send-turn session "hello") nil)
                     (ab:backend-usage-limit (e) e))))
      (is (eql (+ 1800000000 2208988800) (and failure (ab:backend-usage-limit-resets-at failure))))
      (is (equal "300-minute" (and failure (ab:backend-usage-limit-window failure))))))
  (with-codex-session (session "failed" record)
    (let ((failure (handler-case (progn (ab:send-turn session "hello") nil)
                     (ab:backend-turn-failed (e) e))))
      (is (eq :api-error (and failure (ab:backend-turn-failed-reason failure))))
      ;; The session survives a failed turn.
      (signals ab:backend-turn-failed (ab:send-turn session "again"))
      (is (member "turn 2 again" (%record-lines record) :test #'equal)))))

(test codex-a-turn-that-ends-before-turn-start-is-answered-is-not-lost
  "When the sign-in is refused at once, turn/completed can come before the answer to turn/start.
The limit on silence is there so that losing it fails this test rather than holding it."
  (let ((cx:*turn-silence-seconds* 10))
    (with-codex-session (session "early-complete" record)
      (let ((started (get-internal-real-time)))
        (signals ab:backend-not-logged-in (ab:send-turn session "hello"))
        (is (< (/ (- (get-internal-real-time) started) internal-time-units-per-second) 8))))))

(test codex-an-error-answer-with-a-null-id-fails-the-turn
  (let ((cx:*turn-silence-seconds* 10))
    (with-codex-session (session "null-error" record)
      (let* ((started (get-internal-real-time))
             (failure (handler-case (progn (ab:send-turn session "hello") nil)
                        (ab:backend-turn-failed (e) e))))
        (is (eq :error (and failure (ab:backend-turn-failed-reason failure))))
        (is (search "refused" (princ-to-string failure)))
        (is (< (/ (- (get-internal-real-time) started) internal-time-units-per-second) 8))))))

(test codex-an-app-server-silent-during-a-turn-fails-it-at-the-silence-limit
  (let ((cx:*turn-silence-seconds* 2))
    (with-codex-session (session "mid-silent" record)
      (let* ((started (get-internal-real-time))
             (failure (handler-case (progn (ab:send-turn session "hello") nil)
                        (ab:backend-turn-failed (e) e))))
        (is (eq :error (and failure (ab:backend-turn-failed-reason failure))))
        (is (< (/ (- (get-internal-real-time) started) internal-time-units-per-second) 15))
        (is (not (sb-ext:process-alive-p (cx::%session-process session))))))))

(test codex-a-turn-s-usage-sent-after-it-ends-is-not-the-next-turn-s
  (with-codex-session (session "late-usage" record)
    (is (null (ab:turn-result-input (ab:send-turn session "one"))))
    (is (null (ab:turn-result-input (ab:send-turn session "two"))))))

(test codex-requests-from-app-server-are-declined
  (with-codex-session (session "ask" record)
    (is (equal "answer 1: hello" (ab:turn-result-text (ab:send-turn session "hello"))))
    (is (equal '("error") (%recorded record "approval-reply ")))))

(test codex-a-cli-that-exits-during-a-turn-fails-the-turn
  (with-codex-session (session "exit" record)
    (let ((failure (handler-case (progn (ab:send-turn session "hello") nil)
                     (ab:backend-turn-failed (e) e))))
      (is (eq :exited (and failure (ab:backend-turn-failed-reason failure)))))))

(test codex-an-app-server-that-never-answers-fails-the-open-in-time
  (let ((cx:*open-seconds* 2)
        (record (%fresh-record)))
    (unwind-protect
         (let ((started (get-internal-real-time))
               (failure (handler-case (progn (ab:open-session (%codex "silent" record)) nil)
                          (ab:backend-turn-failed (e) e))))
           (is (eq :error (and failure (ab:backend-turn-failed-reason failure))))
           (is (< (/ (- (get-internal-real-time) started) internal-time-units-per-second) 20)))
      (ignore-errors (delete-file record)))))

(test codex-cancelling-interrupts-the-turn-and-keeps-the-session
  (with-codex-session (session "hang" record)
    (let ((canceller (sb-thread:make-thread
                      (lambda ()
                        (aion/dynamic:unblock-interrupts)
                        (%await (lambda () (member "turn 1 hello" (%record-lines record) :test #'equal)))
                        (sleep 0.2)
                        (ab:cancel-session-turn session)))))
      (let ((failure (handler-case (progn (ab:send-turn session "hello") nil)
                       (ab:backend-turn-failed (e) e))))
        (sb-thread:join-thread canceller :default nil :timeout 30)
        (is (eq :cancelled (and failure (ab:backend-turn-failed-reason failure))))
        (is (member "turn/interrupt" (%recorded record "call ") :test #'equal))
        ;; turn/interrupt keeps app-server and the thread: the process is still there.
        (is (not (member "eof" (%record-lines record) :test #'equal)))
        (is (sb-ext:process-alive-p (cx::%session-process session)))))))

(test codex-cancelling-the-turn-s-handle-interrupts-the-turn-and-keeps-the-session
  "#1562, as for Claude Code, by turn/interrupt."
  (with-codex-session (session "hang" record)
    (with-turn-cancel (cancel (progn (%await-line record "turn 1 hello") (actor:cancel-turn cancel)))
      (is (eq :cancelled (%turn-outcome session "hello"))))
    (is (member "turn/interrupt" (%recorded record "call ") :test #'equal))
    (is (ab:session-open-p session))))

(test codex-cancelling-a-turn-app-server-does-not-stop-ends-the-process
  (with-codex-session (session "deaf" record)
    (let* ((canceller (sb-thread:make-thread
                       (lambda ()
                         (aion/dynamic:unblock-interrupts)
                         (let ((ab:*kill-seconds* 1))
                           (%await (lambda () (member "turn 1 hello" (%record-lines record) :test #'equal)))
                           (sleep 0.2)
                           (ab:cancel-session-turn session)))))
           (failure (handler-case (progn (ab:send-turn session "hello") nil)
                      (ab:backend-turn-failed (e) e))))
      (is (not (eq :timeout (sb-thread:join-thread canceller :default :timeout :timeout 30))))
      (is (eq :cancelled (and failure (ab:backend-turn-failed-reason failure))))
      (is (not (sb-ext:process-alive-p (cx::%session-process session)))))))

(test codex-a-failed-interrupt-with-a-null-id-does-not-fail-the-turn-as-refused
  "An error answer with a null id that comes while a turn/interrupt is in flight is the
interrupt's, not turn/start's: the turn ends as cancelled."
  (with-codex-session (session "interrupt-null-error" record)
    (let ((canceller (sb-thread:make-thread
                      (lambda ()
                        (aion/dynamic:unblock-interrupts)
                        (%await (lambda () (member "turn 1 hello" (%record-lines record) :test #'equal)))
                        (sleep 0.2)
                        (ab:cancel-session-turn session)))))
      (let ((failure (handler-case (progn (ab:send-turn session "hello") nil)
                       (ab:backend-turn-failed (e) e))))
        (sb-thread:join-thread canceller :default nil :timeout 30)
        (is (eq :cancelled (and failure (ab:backend-turn-failed-reason failure))))
        (is (sb-ext:process-alive-p (cx::%session-process session)))))))

(test codex-a-cancel-whose-turn-has-ended-does-not-stop-the-next-turn
  "CANCEL-SESSION-TURN stops the process only while the turn it was called for is in progress.
Here that turn has ended and the next one is in progress, as when a turn ends just as the cancel's
wait runs out; the process is left alone. The check and the stop are made holding the lock that
SEND-TURN takes to start a turn, which is what keeps the next turn from starting between them."
  (with-codex-session (session "ok" record)
    (ab:send-turn session "one")
    (let ((ended (cx::%session-turn-number session)))
      (sb-thread:with-mutex ((cx::%session-state-lock session))
        (setf (cx::%session-in-turn session) t)
        (incf (cx::%session-turn-number session)))
      (cx::%stop-if-running session ended)
      (is (sb-ext:process-alive-p (cx::%session-process session)))
      ;; The turn in progress is stopped.
      (cx::%stop-if-running session (1+ ended))
      (is (not (sb-ext:process-alive-p (cx::%session-process session)))))))

(test codex-no-interrupt-is-sent-before-turn-start-is-answered
  "A cancel that comes after turn/started has given the turn id, but before turn/start's answer,
sends turn/interrupt only once that answer has come, and only once."
  (with-codex-session (session "started-first" record)
    (let ((canceller (sb-thread:make-thread
                      (lambda ()
                        (aion/dynamic:unblock-interrupts)
                        (let ((ab:*kill-seconds* 5))
                          (%await (lambda () (member "turn 1 hello" (%record-lines record) :test #'equal)))
                          (sleep 0.5)
                          (ab:cancel-session-turn session))))))
      (let ((failure (handler-case (progn (ab:send-turn session "hello") nil)
                       (ab:backend-turn-failed (e) e))))
        (is (not (eq :timeout (sb-thread:join-thread canceller :default :timeout :timeout 30))))
        (is (eq :cancelled (and failure (ab:backend-turn-failed-reason failure))))
        (is (null (remove-if-not (lambda (line) (search "before the answer" line))
                                 (%record-lines record))))
        (is (= 1 (count "call turn/interrupt" (%record-lines record) :test #'equal)))
        (is (sb-ext:process-alive-p (cx::%session-process session)))))))

(test codex-a-turn-start-answer-with-no-turn-id-keeps-the-id-turn-started-gave
  "turn/started gives the turn id, and turn/start's answer has none: a cancel still interrupts the
turn by that id, and the process is kept."
  (with-codex-session (session "answer-no-id" record)
    (let ((canceller (sb-thread:make-thread
                      (lambda ()
                        (aion/dynamic:unblock-interrupts)
                        (let ((ab:*kill-seconds* 2))
                          (%await (lambda () (member "turn 1 hello" (%record-lines record) :test #'equal)))
                          (sleep 0.5)
                          (ab:cancel-session-turn session))))))
      (let ((failure (handler-case (progn (ab:send-turn session "hello") nil)
                       (ab:backend-turn-failed (e) e))))
        (is (not (eq :timeout (sb-thread:join-thread canceller :default :timeout :timeout 30))))
        (is (eq :cancelled (and failure (ab:backend-turn-failed-reason failure))))
        (is (member "call turn/interrupt" (%record-lines record) :test #'equal))
        (is (sb-ext:process-alive-p (cx::%session-process session)))))))

#-win32
(defun %scripted-group (answers sent)
  "A stand-in for %GROUP-SIGNAL: signal 0 answers from ANSWERS in turn, the last one repeating,
and every other signal is pushed onto the cons SENT's car."
  (lambda (f pid signal)
    (declare (ignore f pid))
    (if (zerop signal)
        (if (rest (car answers)) (pop (car answers)) (first (car answers)))
        (progn (push signal (car sent)) t))))

(test codex-a-group-seen-empty-is-not-signalled-again
  "Once the group is seen empty after SIGTERM, no SIGKILL is sent, even if the id answers again,
as it would once the id belongs to a new group."
  #+win32 (skip "Windows has no process groups")
  #-win32
  (let ((ab:*kill-seconds* 1))
    (flet ((stop-with (answers)
             (let ((sent (list '())))
               (sb-int:encapsulate 'cx::%group-signal 'script
                                   (%scripted-group (list answers) sent))
               (unwind-protect (cx::%stop-exited-group 999999)
                 (sb-int:unencapsulate 'cx::%group-signal 'script))
               (reverse (car sent)))))
      (is (equal (list sb-posix:sigterm) (stop-with '(t t nil t))))
      ;; Control: a group that never empties is killed.
      (is (equal (list sb-posix:sigterm sb-posix:sigkill) (stop-with '(t)))))))

(defmacro with-group-signals ((count) &body body)
  "Run BODY with COUNT bound to a list whose length is how many times a process group was signalled
after its leader exited."
  `(let ((,count (list)))
     (sb-int:encapsulate 'cx::%stop-exited-group 'count
                         (lambda (f pid) (push pid ,count) (funcall f pid)))
     (unwind-protect (progn ,@body)
       (sb-int:unencapsulate 'cx::%stop-exited-group 'count))))

(test codex-closing-signals-no-group-for-an-app-server-that-had-already-exited
  "When app-server exited and was reaped before CLOSE-SESSION, its pid may belong to another
process by then, so no process group is signalled. A session the cancel's stop ended is closed,
and closing it again signals nothing either."
  #-win32
  (with-group-signals (signals)
    (with-codex-session (session "ok" record)
      (ab:send-turn session "one")
      (let ((process (cx::%session-process session)))
        (sb-ext:process-kill process sb-posix:sigkill)
        (%await (lambda () (not (sb-ext:process-alive-p process))))
        (ab:close-session session)
        (is (null signals))))
    (with-codex-session (session "ok" record)
      (ab:send-turn session "one")
      (let ((ended (cx::%session-turn-number session)))
        (sb-thread:with-mutex ((cx::%session-state-lock session))
          (setf (cx::%session-in-turn session) t)
          (incf (cx::%session-turn-number session)))
        (cx::%stop-if-running session (1+ ended))
        (is (cx::%closed-p session))
        (ab:close-session session)
        (is (null signals))))
    ;; Control: app-server running at the close, so its group is signalled once it exits.
    (with-codex-session (session "ok" record)
      (ab:send-turn session "one")
      (ab:close-session session)
      (is (= 1 (length signals))))))

(test codex-a-session-keeps-only-the-last-few-ended-turns
  (with-codex-session (session "ok" record)
    (dotimes (i 12) (ab:send-turn session (format nil "turn ~D" i)))
    (is (= cx::+finished-turns-kept+ (length (cx::%session-finished-turns session))))
    (is (equal "turn-12" (first (cx::%session-finished-turns session))))))

(test codex-closing-ends-mcp-servers-that-outlive-app-server
  "An MCP server that does not exit when app-server does is still in app-server's process group,
and closing the session ends it. The stand-in is started through /bin/sh, whose background child
stays in the group as an MCP server would and does not exit at the end of app-server's input."
  #+win32 (skip "process groups are a Unix measurement")
  #-win32
  (let* ((record (%fresh-record))
         (backend (cx:make-codex-backend
                   :command (list "/bin/sh" "-c"
                                  (format nil "sleep 3600 & echo \"child $!\" >> '~A'; exec \"$@\""
                                          (namestring record))
                                  "wrapper"
                                  (namestring sb-ext:*runtime-pathname*)
                                  "--core" (namestring sb-ext:*core-pathname*)
                                  "--script" (namestring *fake-codex*)
                                  (%quicklisp-setup) "ok" (namestring record))))
         (session (ab:open-session backend)))
    (unwind-protect
         (let ((child (loop for line in (%record-lines record)
                            when (uiop:string-prefix-p "child " line)
                              return (parse-integer line :start 6))))
           (is (integerp child) "the wrapper recorded no child")
           (is (and child (%process-running-p child)))
           (ab:close-session session)
           (is (member "eof" (%record-lines record) :test #'equal))
           (is (and child (%await (lambda () (not (%process-running-p child))) :timeout 5))
               "the server ~A is still running after close" child)
           (when (and child (%process-running-p child)) (ignore-errors (sb-posix:kill child 9))))
      (ignore-errors (delete-file record)))))

(test codex-closing-ends-app-server
  (let* ((record (%fresh-record))
         (session (ab:open-session (%codex "ok" record))))
    (unwind-protect
         (progn
           (ab:close-session session)
           (is (member "eof" (%record-lines record) :test #'equal))
           (is (not (sb-ext:process-alive-p (cx::%session-process session))))
           (signals ab:backend-turn-failed (ab:send-turn session "after close"))
           ;; Closing twice does nothing.
           (ab:close-session session))
      (ignore-errors (delete-file record)))))
