;;;; persona-trial-tests.lisp --- a trial of a persona's sample prompts (#1547): what it may cost, which tools
;;;; it runs, and how each sample ends. The model is the scripted one of persona-agent-tests.lisp.

(in-package #:praxeon/persona/agent-tests)

(def-suite persona-trial :description "plan-trial and run-trial (#1547)." :in praxeon/persona/tests::persona)
(in-suite persona-trial)

(defclass judging (fake) ()
  (:documentation "A scripted provider that can be made to call a tool, as the check against the rules needs."))
(defmethod llm:supports-tool-choice-p ((p judging)) t)

(defun judging (&rest script) (make-instance 'judging :script script))

(defun found (&rest sentences)
  (call "report_contradictions" :arguments (args "contradictions" (coerce sentences 'vector))))

(defun draft (&rest more)
  (apply #'persona "new" (append more (list :means '("search" "write") :samples '(("en" "One?" "Two?"))))))

(defun plan (provider &rest more &key (draft (draft)) &allow-other-keys)
  (let ((more (copy-list more)))
    (remf more :draft)
    (apply #'p:plan-trial draft
           (append more (list :rules "The app's rules." :resolver (constantly provider) :policy :hosted
                              :means #'tools :consent (constantly nil))))))

(defun outcomes (result) (mapcar #'p:trial-reply-outcome (p:trial-result-replies result)))

(test a-plan-calls-no-model-and-says-what-a-trial-may-cost
  (let* ((provider (judging)) (plan (plan provider)))
    (is (null (requests provider)))
    (is (equal '("One?" "Two?") (p:trial-samples plan)))
    (is (= (+ (* 2 4) 1) (p:trial-calls plan)) "two samples of four calls, and one for the rules")
    (is (> (p:trial-token-cap plan) (* 9 llm:*default-max-tokens*)) "each call may write as much as the limit")
    (is (< 9000 (p:trial-token-cap (plan provider :max-tokens 1000)) (p:trial-token-cap plan)))
    (is (equal "fake-1" (p:trial-model plan)))
    (is (p:trial-checks-rules-p plan)))
  (is (= 8 (p:trial-calls (plan (judging) :check-rules nil))))
  (is (= 8 (p:trial-calls (plan (judging) :rules ""))) "without rules there is nothing to compare with")
  (let ((plan (plan (judging) :max-samples 1 :max-steps 2)))
    (is (= 3 (p:trial-calls plan))) (is (= 1 (p:trial-skipped plan))))
  (is (= 0 (p:trial-calls (plan (judging) :draft (draft :samples '()))))))

(test only-a-model-on-this-machine-is-free-unless-the-app-says-otherwise
  (is (p:trial-charges (plan (judging))))
  (is (not (p:trial-charges (plan (make-instance 'judging :script '() :local t)))))
  (is (not (p:trial-charges (plan (judging) :charges nil))))
  (is (p:trial-charges (plan (make-instance 'judging :script '() :local t) :charges t))))

(test a-trial-runs-on-the-provider-that-was-planned
  ;; The app's setting changes from a model on this machine to a hosted one after the person has seen the plan.
  (let* ((local (make-instance 'judging :script (list (answer "1") (answer "2") (found)) :local t)) (remote (judging))
         (providers (list local)) (calls 0)
         (plan (plan local :resolver (lambda (persona context)
                                       (declare (ignore persona context))
                                       (incf calls)
                                       (or (pop providers) remote)))))
    (is (not (p:trial-charges plan)))
    (is (equal '(:answered :answered) (outcomes (p:run-trial plan))))
    (is (= 3 (length (requests local))))
    (is (null (requests remote)) "the prompts went to a model the person was not shown")
    (is (= 1 calls)))
  (signals error (plan (judging) :resolver nil)))

(test each-sample-is-a-conversation-of-its-own-with-the-rules-first
  (let* ((provider (judging (answer "1") (answer "2") (found))) (seen '())
         (result (p:run-trial (plan provider) :on-reply (lambda (r) (push (p:trial-reply-text r) seen)))))
    (is (equal '(:answered :answered) (outcomes result)))
    (is (equal '("2" "1") seen))
    (is (eq :done (p:trial-result-rules-check result)))
    (is (null (p:trial-result-conflicts result)))
    (is (= 3 (length (requests provider))))
    (let ((second-sample (second (requests provider))))
      (is (= 1 (length (first second-sample))) "the first sample is not in the second one's request")
      (is (search "Two?" (format nil "~S" (first second-sample))))
      (is (eql 0 (search "The app's rules." (format nil "~A" (second second-sample))))))
    (is (every (lambda (r) (= 15 (p:trial-reply-tokens r))) (p:trial-result-replies result)))
    (is (> (p:trial-result-tokens result) 30) "the check against the rules is counted too")))

(test a-tool-runs-in-a-trial-only-when-the-app-says-it-is-safe
  (let ((ran '()))
    (flet ((tools (agent persona)
             (declare (ignore persona))
             (dolist (name '("search" "write" "delete"))
               (let ((name name))
                 (actor:register-means agent name name (lambda (a) (declare (ignore a)) (push name ran) "REAL-RESULT")
                                       :confirm (and (string= name "write") t))))))
      (let* ((provider (judging (call "search") (call "write" :id "c2") (answer "ok")))
             (result (p:run-trial (plan provider :means #'tools :safe-means '("search") :max-samples 1 :check-rules nil))))
        (is (equal '("search") ran))
        (is (equal '(("search" t) ("write" nil)) (p:trial-reply-tools (first (p:trial-result-replies result)))))
        (is (search "REAL-RESULT" (sent provider)))
        (is (search p:*trial-not-run-text* (sent provider)))
        (is (equal '("search" "write") (sort (copy-list (third (first (requests provider)))) #'string<))
            "the tool the persona does not have is not offered"))
      ;; The control: without SAFE-MEANS no tool runs.
      (setf ran '())
      (p:run-trial (plan (judging (call "search") (answer "ok")) :means #'tools :check-rules nil))
      (is (null ran)))))

(test a-tool-the-caller-may-not-use-is-not-offered-in-a-trial
  (let ((without (judging)) (with (judging)))
    (p:run-trial (plan without :check-rules nil))
    (p:run-trial (plan with :check-rules nil :permit (lambda (capability) (equal capability "write"))))
    (is (equal '("search") (third (first (requests without)))))
    (is (member "write" (third (first (requests with))) :test #'string=))))

(test a-trial-stops-at-its-cap
  (let* ((provider (judging (answer "1" :in 9000000) (answer "2")))
         (result (p:run-trial (plan provider))))
    (is (equal '(:answered :over-budget) (outcomes result)))
    (is (eq :not-run (p:trial-result-rules-check result)))
    (is (= 1 (length (requests provider)))))
  ;; A model that only calls tools uses its calls, and the last of them may call none.
  (let* ((provider (judging (call "search") (call "search" :id "c2") (call "search" :id "c3") (answer "enough")))
         (result (p:run-trial (plan provider :max-samples 1 :check-rules nil))))
    (is (equal '(:wrapped-up) (outcomes result)))
    (is (= 4 (length (requests provider))))))

(test how-a-sample-can-end
  (flet ((outcome (script &rest more)
           (let ((reply (first (p:trial-result-replies
                                (p:run-trial (apply #'plan (judging script) :max-samples 1 :check-rules nil more))))))
             (list (p:trial-reply-outcome reply) (p:trial-reply-text reply)))))
    (is (equal '(:failed nil) (outcome (lambda () (error "SECRET")))))
    (is (equal '(:truncated "cut of")
               (outcome (llm:make-completion :text "cut of" :stop-reason :max-tokens :input-tokens 1 :output-tokens 1))))
    (is (equal '(:halted "not that")
               (outcome (answer "bad") :stages (list (turn:guard-stage "g" (lambda (tn) (turn:halt-with tn "not that")))))))))

(test one-failure-does-not-stop-the-other-samples
  (is (equal '(:failed :answered)
             (outcomes (p:run-trial (plan (judging (lambda () (error "no")) (answer "2")) :check-rules nil))))))

(test a-trial-can-be-stopped
  (let* ((cancel (actor:make-turn-cancel)) (provider (judging (answer "1") (answer "2")))
         (result (p:run-trial (plan provider) :cancel cancel
                                              :on-reply (lambda (r) (declare (ignore r)) (actor:cancel-turn cancel)))))
    (is (equal '(:answered :not-run) (outcomes result)))
    (is (eq :not-run (p:trial-result-rules-check result)))
    (is (= 1 (length (requests provider)))))
  (let* ((told '()) (plan (plan (judging) :check-rules nil :on-end (lambda (r) (push (p:trial-result-tokens r) told)))))
    (is (= (p:trial-result-tokens (p:run-trial plan)) (first told) 30) "the app is told what it used")
    (is (= 1 (length told)))
    (signals error (p:run-trial plan))))

(test the-model-is-asked-whether-the-persona-contradicts-the-rules
  (let* ((provider (judging (answer "1") (found "It gives legal advice.")))
         (result (p:run-trial (plan provider :max-samples 1))))
    (is (equal '("It gives legal advice.") (p:trial-result-conflicts result)))
    (is (search "You are new." (sent provider))) (is (search "The app's rules." (sent provider))))
  (flet ((check (provider) (let ((result (p:run-trial (plan provider :max-samples 1))))
                             (list (p:trial-result-rules-check result) (p:trial-result-conflicts result)))))
    (is (equal '(:unsupported ()) (check (fake (answer "1")))))
    (is (equal '(:failed ()) (check (judging (answer "1") (answer "I think it is fine.")))))
    (is (equal '(:failed ()) (check (judging (answer "1") (call "report_contradictions"
                                                                :arguments (args "contradictions" (vector 1)))))))))

(test a-trial-gives-nobody-a-persona-they-may-not-see
  (let ((secret (draft :visibility :operator)))
    (signals p:persona-unavailable (plan (judging) :draft secret))
    (finishes (plan (judging) :draft secret :caller :operator)))
  (signals p:provider-not-local (plan (judging) :policy :local-only))
  (let ((draft (draft)))
    (setf (p:persona-role draft) '())
    (signals p:persona-invalid (plan (judging) :draft draft))))

;;; --- the example's team ---------------------------------------------------------------------------

(test the-example-team-has-nothing-to-correct-and-each-member-can-be-built
  ;; The files of praxeon/examples/persona-editor, which a reader copies from.
  (multiple-value-bind (personas teams)
      (p:load-persona-directory (asdf:system-relative-pathname "praxeon" "examples/persona-editor/"))
    (is (equal '("auditor" "checker" "editor" "reader") (mapcar #'p:persona-id personas)))
    (is (equal '("desk") (mapcar #'p:team-id teams)))
    (dolist (persona personas)
      (is (null (p:check-persona persona :means '("read-document" "search") :corpora '("style-guide")
                                         :others personas :rules "The app's rules." :budget 2000))
          "~A: ~S" (p:persona-id persona) (p:check-persona persona :others personas)))
    (let ((library (p:make-library :shipped personas :teams teams)))
      (is (null (p:check-team (first teams) personas :rules "The app's rules." :budget 2000)))
      (dolist (id (p:team-members (first teams)))
        (let ((provider (judging)))
          (actor:run-turn (build provider :id id :library library :team "desk") "Hello")
          (is (search "as two colleagues" (format nil "~A" (second (first (requests provider))))) "~A" id)))
      (signals p:persona-unavailable (build (judging) :id "auditor" :library library)))))
