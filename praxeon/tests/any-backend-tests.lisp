;;;; any-backend-tests.lisp --- the example that runs on any backend by its setting (#1546)
;;;;
;;;; praxeon/examples/any-backend with the stand-ins for the CLIs and for llama-server.

(cl:in-package #:praxeon/agent-backend/tests)

(in-suite agent-backend)

(defun %run-example (setting commands &rest options)
  "Open the example's session on SETTING, get one reply and close it. Returns the backend's name,
the answer and the backend the session's own event named."
  (let ((answer nil) (name nil))
    (multiple-value-bind (value events)
        (%events-of
         (lambda ()
           (multiple-value-bind (session chosen)
               (apply #'ex:open-chosen :setting setting :commands commands options)
             (unwind-protect (setf name chosen
                                   answer (ex:reply session "Hello?"))
               (ab:close-session session)))))
      (declare (ignore value))
      (list name answer
            (evt:event-get (first (%of-type :backend-session events)) :backend)))))

(defun %no-questions (question)
  (error "the user was asked: ~A" question))

(test the-example-changes-backend-with-its-setting-alone
  "One call with one argument changed. The setting names the backend, so the user is not asked.
The stand-in for Claude Code reports the sign-in its mode names, and the backend refuses one that
is not the setting's, so each Claude setting has its own mode."
  (with-record (record)
    (with-llama (local server :replies (list (%says "from the local model")))
      (flet ((run-on (setting claude)
               (%run-example setting (list* :llama-cpp (lb:local-backend-provider local)
                                            (%commands record :claude claude))
                             :api-keys '(:claude "sk-test-key") :ask #'%no-questions)))
        (loop for (setting claude name answer)
                in '(("subscription:claude" "subscription" "claude" "on the subscription")
                     ("subscription:codex" "ok" "codex" "answer 1: Hello?")
                     ("api-key:claude" "ok" "claude-api-key" "answer 1: Hello?")
                     ("local:llama-cpp" "ok" "llama-cpp" "from the local model"))
              do (is (equal (list name answer name) (run-on setting claude))))
        #-win32
        (with-parent-variable ("PRAXEON_AGENT_BACKEND" "local:llama-cpp")
          (is (equal "llama-cpp" (first (run-on nil "ok")))))))))

(test the-example-asks-before-billing-and-before-another-vendor
  (with-record (record)
    (let ((keys '(:claude "sk-test-key")) (asked '()))
      (flet ((yes (question) (push question asked) t)
             (no (question) (push question asked) nil))
        (signals ch:billing-consent-required
          (%run-example "auto" (%commands record :claude "ok" :codex "logged-out")
                        :api-keys keys :skip '("claude") :ask #'no))
        (is (equal '("Use the Claude Code API key? It is billed per token.") asked))
        (is (equal "claude-api-key"
                   (first (%run-example "auto" (%commands record :claude "ok" :codex "logged-out")
                                        :api-keys keys :skip '("claude") :ask #'yes))))
        (setf asked '())
        (is (equal "codex" (first (%run-example "subscription:claude" (%commands record)
                                                :skip '("claude") :ask #'yes))))
        (is (equal '("Claude Code cannot be used. Send this conversation to Codex instead?") asked))))))
