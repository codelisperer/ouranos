;;;; persona-agent-tests.lisp --- an agent built from a persona, and the rules it carries on every
;;;; path that runs it (#1547, ADR-0004).

(cl:defpackage #:praxeon/persona/agent-tests
  (:use #:cl #:fiveam)
  (:local-nicknames (#:p #:praxeon/persona)
                    (#:actor #:praxeon/actor)
                    (#:llm #:praxeon/llm)
                    (#:turn #:praxeon/turn)
                    (#:ceiling #:praxeon/ceiling)
                    (#:cnd #:praxeon/conditions)
                    (#:evt #:praxeon/event)
                    (#:wf #:praxeon/workflow)
                    (#:res #:praxeon/results)))

(in-package #:praxeon/persona/agent-tests)

(def-suite persona-agent :description "persona-agent (#1547)." :in praxeon/persona/tests::persona)
(in-suite persona-agent)

;;; --- fixtures ------------------------------------------------------------------------

(defclass fake (llm:provider)
  ((script :initarg :script :accessor script)
   (requests :initform '() :accessor requests)   ; (messages system tool-names), newest first
   (local :initarg :local :initform nil :reader local-p))
  (:documentation "Answers from SCRIPT and keeps what it was sent."))

(defclass other-fake (fake) ())

(defmethod llm:complete ((p fake) messages &key system tools max-tokens temperature tool-choice)
  (declare (ignore max-tokens temperature tool-choice))
  (push (list messages system (mapcar #'llm:tool-spec-name tools)) (requests p))
  (let ((next (or (pop (script p)) (answer "done"))))
    (if (functionp next) (funcall next) next)))

(defmethod llm:provider-on-this-machine-p ((p fake)) (local-p p))
(defmethod llm:model-of ((p fake)) "fake-1")

(defun answer (text &key (in 10) (out 5))
  (llm:make-completion :text text :input-tokens in :output-tokens out))

(defun args (&rest kv)
  (let ((h (make-hash-table :test #'equal)))
    (loop for (k v) on kv by #'cddr do (setf (gethash k h) v))
    h))

(defun call (name &key (id "c1") (arguments (args)) (in 10) (out 5))
  (llm:make-completion :stop-reason :tool-use :input-tokens in :output-tokens out
                       :tool-calls (list (llm:make-tool-call :id id :name name :arguments arguments))))

(defun fake (&rest script) (make-instance 'fake :script script))

(defun ledger (&key (tokens 100000) (calls 100))
  (ceiling:make-ledger (ceiling::%make-grant :principal "u1" :token-cap tokens :call-cap calls)))

(defun persona (id &rest more)
  (apply #'p:make-persona :id id :name id :title '(("en" . "T")) :summary '(("en" . "S"))
                          :role (list (cons "en" (format nil "You are ~A." id))
                                      (cons "ru" (format nil "Вы ~A." id)))
                          more))

(defun library ()
  (p:make-library
   :shipped (list (persona "editor" :means '("search" "records" "write" "gone"))
                  (persona "plain")
                  (persona "boss" :visibility :operator :means '("write")))
   :teams (list (p:make-team :id "desk" :name "Desk" :title '(("en" . "T")) :summary '(("en" . "S"))
                             :members '("boss" "editor") :lead "boss" :brief '(("en" . "Work together."))))))

(defun tools (agent persona)
  (declare (ignore persona))
  (flet ((register (name fn &rest more) (apply #'actor:register-means agent name name fn more)))
    (register "search" (lambda (args) (declare (ignore args)) "found it"))
    (register "records" (lambda (args) (declare (ignore args)) (actor:labelled-result "SECRET-42" :records)))
    (register "write" (lambda (args) (declare (ignore args)) "written") :capability "write")
    (register "delete" (lambda (args) (declare (ignore args)) "deleted"))))

(defun build (provider &rest more &key (id "editor") (ledger (ledger)) (policy :hosted) (library (library))
                                    &allow-other-keys)
  (let ((more (copy-list more)))
    (dolist (key '(:id :ledger :policy :library)) (remf more key))
    (apply #'p:persona-agent library id
           (append more (list :rules "The app's rules." :resolver (constantly provider) :ledger ledger
                              :policy policy :means #'tools
                              :consent (constantly nil))))))

(defun sent (provider &optional (n 0))
  "Every text and tool result in the request N before the last, as one string."
  (format nil "~{~S~%~}" (mapcar (lambda (m) (getf m :content)) (first (nth n (requests provider))))))

(defun events-of (function)
  "The events of FUNCTION, oldest first."
  (let ((events '()))
    (evt:with-observer ((lambda (e) (push e events))) (funcall function))
    (nreverse events)))

(defun of-type (type events) (remove type events :key #'evt:event-type :test-not #'eq))

;;; --- building one --------------------------------------------------------------------

(test the-rules-come-first-then-the-team-then-the-persona
  (let ((persona (p:resolve-persona (library) "editor")))
    (is (equal (format nil "The app's rules.~2%~A" (p:persona-instructions persona))
               (actor:agent-system-prompt (build (fake)))))
    (is (equal (p:persona-instructions persona) (actor:agent-system-prompt (build (fake) :rules ""))))
    (is (search "Вы editor." (actor:agent-system-prompt (build (fake) :locale "ru"))))
    (let ((prompt (actor:agent-system-prompt (build (fake) :team "desk"))))
      (is (< (search "The app's rules." prompt) (search "Work together." prompt) (search "You are editor." prompt))))))

(test what-the-app-must-decide-has-no-default
  (dolist (missing '(:rules :resolver :ledger :policy :consent))
    (signals error
      (let ((all (list :rules "" :resolver (constantly (fake)) :ledger (ledger) :policy :hosted
                       :consent (constantly t))))
        (remf all missing)
        (apply #'p:persona-agent (library) "editor" all))
      "~S" missing))
  (signals error (build (fake) :policy :anything))
  (signals error (build nil))
  (finishes (p:persona-agent (library) "editor" :rules "" :resolver (constantly (fake)) :ledger (ledger)
                                                :policy :hosted :consent (constantly t))))

(test the-persona-gets-only-the-tools-it-names
  (flet ((names (agent) (sort (loop for k being the hash-keys of (actor:agent-means agent) collect k) #'string<)))
    (is (equal '("records" "search" "write") (names (build (fake)))))
    (is (equal '("records" "search") (names (build (fake) :excluded-means '("write")))))
    (is (null (names (build (fake) :id "plain"))) "a persona that names none has none")
    (is (equal '("read-result" "search")
               (names (build (fake) :excluded-means '("write" "records")
                                    :means (lambda (agent persona)
                                             (tools agent persona)
                                             (actor:offload-tool-results agent (res:make-memory-result-store)))))))))

(test the-resolver-gets-the-persona-and-the-context
  (let ((got nil) (provider (fake)))
    (build provider :context :a-request :resolver (lambda (persona context)
                                                    (setf got (list (p:persona-id persona) context))
                                                    provider))
    (is (equal '("editor" :a-request) got))))

;;; --- who may reach whom --------------------------------------------------------------

(test a-user-cannot-reach-a-persona-they-may-not-see
  (flet ((refusal (&rest keys)
           (handler-case (progn (apply #'build (fake) keys) nil)
             (p:persona-unavailable (c) (princ-to-string c)))))
    (let ((hidden (refusal :id "boss")) (absent (refusal :id "nobody")))
      (is (stringp hidden))
      (is (equal (uiop:frob-substrings hidden '("boss") "X") (uiop:frob-substrings absent '("nobody") "X"))
          "the error does not say which ids exist"))
    (is (null (refusal :id "boss" :caller :operator)) "control")
    (is (stringp (refusal :id "boss" :team "desk")) "a team gives no access to a member")
    (is (null (refusal :id "boss" :team "desk" :caller :operator)) "control")
    (is (null (refusal :id "editor" :team "desk")) "the members a user can see still work in the team")
    (is (stringp (refusal :id "plain" :team "desk")) "not a member")
    (is (stringp (refusal :id "editor" :team "no-such-team")))))

(test the-caller-s-permit-is-the-most-the-agent-may-do
  (flet ((tools-sent (own given)
           (let ((provider (fake)))
             (actor:run-turn (build provider :permit own) "hi" :permit given)
             (and (member "write" (third (first (requests provider))) :test #'string=) t))))
    (is (eq nil (tools-sent nil nil)))
    (is (eq t (tools-sent (constantly t) nil)) "the agent's own permit is enough")
    (is (eq nil (tools-sent (constantly nil) (constantly t))) "the caller of RUN-TURN cannot add to it")
    (is (eq nil (tools-sent (constantly t) (constantly nil))) "but can take from it"))
  (let ((agent (build (fake) :permit (constantly nil))))
    (signals cnd:means-failure (actor:act agent "write" (args) :permit (constantly t)))))

;;; --- the provider policy -------------------------------------------------------------

(test local-only-refuses-a-provider-that-may-be-elsewhere
  (signals p:provider-not-local (build (fake) :policy :local-only))
  (finishes (build (make-instance 'fake :script '() :local t) :policy :local-only))
  (flet ((local-p (impl url model)
           (and (llm:provider-on-this-machine-p
                 (make-instance 'llm:openai-compatible :impl impl :base-url url :model model :api-key nil))
                t)))
    (is (eq t (local-p "llamacpp" "http://127.0.0.1:8080/v1" "m")))
    (is (eq nil (local-p "llamacpp" "http://192.168.1.5:8080/v1" "m")))
    (is (eq nil (local-p "openrouter" "https://example.com/v1" "m")))
    (is (eq t (local-p "ollama" "http://localhost:11434/v1" "llama3.2")))
    (is (eq nil (local-p "ollama" "http://localhost:11434/v1" "gpt-oss:120b-cloud"))
        "a model Ollama runs in its cloud"))
  (is (not (llm:provider-on-this-machine-p (make-instance 'llm:anthropic :api-key "x" :model "m")))))

(test under-local-only-a-labelled-result-is-sent-to-the-local-provider-only
  (let* ((provider (make-instance 'fake :local t :script (list (call "records"))))
         (agent (build provider :policy :local-only)))
    (actor:run-turn agent "look")
    (is (search "SECRET-42" (sent provider)))
    (let ((hosted (fake)))
      (setf (actor:agent-provider agent) hosted)
      (actor:run-turn agent "again")
      (is (not (search "SECRET-42" (sent hosted)))))))

(test a-result-without-consent-is-kept-from-the-provider
  (let* ((provider (fake (call "records") (answer "one") (answer "two")))
         (agreed nil) (asked '())
         (agent (build provider :consent (lambda (provider label)
                                           (push (list (class-name (class-of provider)) label) asked)
                                           agreed))))
    (actor:run-turn agent "look")
    (is (equal '((fake "records")) asked))
    (is (not (search "SECRET-42" (sent provider))))
    (is (search "withheld under the app's data policy" (sent provider)))
    (is (search "SECRET-42" (prin1-to-string (actor:agent-history agent))) "the history keeps it")
    ;; Asked for each request, so agreeing later is enough.
    (setf agreed t)
    (actor:run-turn agent "again")
    (is (search "SECRET-42" (sent provider)))))

(test withholding-a-result-says-so-in-an-event
  (let* ((agent (build (fake (call "records"))))
         (seen (events-of (lambda () (actor:run-turn agent "look")))))
    (let ((event (first (of-type :result-withheld seen))))
      (is (equal '("c1" "records" ("records") "fake")
                 (mapcar (lambda (k) (evt:event-get event k)) '(:id :name :labels :provider))))
      (is (not (search "SECRET" (prin1-to-string event)))))))

(test a-result-without-a-label-is-sent
  (let ((provider (fake (call "search"))))
    (actor:run-turn (build provider) "look")
    (is (search "found it" (sent provider)))))

(test a-stored-result-keeps-its-label-when-it-is-read-back
  (let* ((provider (fake (call "records")))
         (agent (build provider
                       :means (lambda (agent persona)
                                (tools agent persona)
                                (actor:offload-tool-results agent (res:make-memory-result-store) :threshold 1)))))
    (actor:run-turn agent "look")
    (is (not (search "SECRET-42" (sent provider))) "the stand-in shows the first lines, so it is withheld too")
    (let* ((history (prin1-to-string (actor:agent-history agent)))
           (start (search "res-" history))
           (handle (subseq history start (+ start 20))))
      (flet ((read-back (handle)
               (setf (script provider) (list (call "read-result" :id (format nil "r~A" (random 1000000))
                                                                 :arguments (args "handle" handle))))
               (actor:run-turn agent "read it")
               (sent provider)))
        (is (not (search "SECRET-42" (read-back handle))))
        (is (search "SECRET-42" (prin1-to-string (last (actor:agent-history agent) 2))) "control: it was read")
        ;; After a restart the index is gone, and the stand-in in the history still names the handle.
        (clrhash (praxeon/actor::agent-result-index agent))
        (is (equal '("records") (praxeon/actor::%handle-labels agent handle)))
        (is (not (search "SECRET-42" (read-back handle))))
        (is (equal '("unknown") (praxeon/actor::%handle-labels agent "res-0000000000000000")))))))

(test a-held-turn-keeps-the-labels-of-the-results-it-holds
  (let* ((part (llm:tool-result-part "c1" "SECRET-42" nil '("records")))
         (held (praxeon/actor::%make-held-turn :id "h" :principal "u" :results (list part) :order '("c1"))))
    (is (equal (list part) (praxeon/actor::held-turn-results
                            (actor:held-turn-from-json (actor:held-turn-to-json held)))))))

(test a-thread-observer-is-not-given-a-labelled-result
  (let ((agent (build (fake (call "records")))))
    (actor:run-turn agent "look")
    (is (not (search "SECRET-42" (prin1-to-string (praxeon/actor::%without-labelled
                                                   agent (actor:agent-history agent))))))))

(test a-conversation-moved-to-an-agent-without-a-policy-keeps-its-own
  (let* ((from (build (fake (call "records")))) (provider (fake))
         (to (actor:make-agent :provider provider)))
    (actor:run-turn from "look")
    (actor:move-conversation from to)
    (actor:run-turn to "go on")
    (is (not (search "SECRET-42" (sent provider))))))

(test a-call-from-outside-gets-no-labelled-result
  (let ((agent (build (fake) :consent (constantly t))))
    (is (not (search "SECRET-42" (actor:run-guarded-call agent (actor:make-call-guard) "records" (args)))))
    (is (equal "found it" (actor:run-guarded-call agent (actor:make-call-guard) "search" (args))) "control")))

(test an-agent-without-a-policy-sends-a-labelled-result-as-text
  (let* ((provider (fake (call "records"))) (agent (actor:make-agent :provider provider)))
    (tools agent nil)
    (actor:run-turn agent "look")
    (is (search "SECRET-42" (sent provider)))))

;;; --- the budget ----------------------------------------------------------------------

(test every-model-call-is-charged
  (let ((ledger (ledger)))
    (actor:run-turn (build (fake (call "search") (answer "done" :in 20 :out 7)) :ledger ledger) "go")
    (is (= 2 (ceiling:ledger-calls ledger)))
    (is (= 42 (ceiling:ledger-tokens ledger)))
    (is (equal '("fake-1" "fake-1") (mapcar (lambda (l) (getf l :model)) (ceiling:usage-report ledger))))))

(test a-call-the-provider-did-not-count-is-charged-by-estimate
  (let ((ledger (ledger)))
    (actor:run-turn (build (fake (answer "a reply of some words" :in nil :out nil)) :ledger ledger) "go")
    (is (= 1 (ceiling:ledger-calls ledger)))
    (is (plusp (ceiling:ledger-tokens ledger)))
    (is (getf (first (ceiling:usage-report ledger)) :estimated))))

(test a-turn-that-fails-after-a-call-is-still-charged-for-it
  (let ((ledger (ledger)))
    (signals error (actor:run-turn (build (fake (call "search") (lambda () (error "the network is down")))
                                          :ledger ledger) "go"))
    (is (= 1 (ceiling:ledger-calls ledger)))))

(test at-the-cap-the-app-is-asked-before-the-next-call
  (flet ((outcome (how)
           (let* ((provider (fake (call "search") (answer "done")))
                  (ledger (ledger :calls 1)))
             (list (handler-case
                       (handler-bind ((ceiling:budget-exhausted (lambda (c) (when how (funcall how c)))))
                         (multiple-value-list (actor:run-turn (build provider :ledger ledger) "go")))
                     (ceiling:budget-exhausted (c) (ceiling:budget-exhausted-limit c)))
                   (length (requests provider))))))
    (is (equal '(:calls 1) (outcome nil)) "with no handler the turn ends, and the second call is not made")
    (is (equal '((nil :abandoned) 1) (outcome #'cnd:abandon-turn)))
    (is (equal '(("done") 2) (outcome #'cnd:continue-over-budget))))
  (let ((provider (fake)))
    (signals ceiling:budget-exhausted (actor:run-turn (build provider :ledger (ledger :tokens 5)) "go"))
    (is (null (requests provider)) "the system prompt alone is over it")))

(test the-budget-holds-on-every-path
  (let ((provider (fake)))
    (signals ceiling:budget-exhausted
      (actor:run-turn-through (build provider :ledger (ledger :calls 0)) "go"))
    (is (null (requests provider))))
  ;; Called by another agent, the app's handler around the outer turn still has the restarts.
  (let* ((ledger (ledger :calls 0))
         (specialist (build (fake (answer "from the specialist")) :ledger ledger))
         (provider (fake (call "editor" :arguments (args "task" "check it")) (answer "all done")))
         (outer (actor:make-agent :provider provider)))
    (actor:register-agent-as-means outer specialist)
    (is (equal "all done" (handler-bind ((ceiling:budget-exhausted #'cnd:continue-over-budget))
                            (actor:run-turn outer "go"))))
    (is (search "from the specialist" (sent provider)))
    (is (= 1 (ceiling:ledger-calls ledger)) "the specialist's call is on its own ledger")))

(test a-delegated-answer-has-the-labels-of-what-it-was-made-from
  (let* ((specialist (build (fake (call "records") (answer "it says 42")) :consent (constantly t)))
         (provider (make-instance 'other-fake :script (list (call "editor" :arguments (args "task" "look")))))
         (outer (build provider :id "plain" :consent (lambda (provider label)
                                                       (declare (ignore label))
                                                       (not (typep provider 'other-fake))))))
    (actor:register-agent-as-means outer specialist)
    (actor:run-turn outer "go")
    (is (not (search "it says 42" (sent provider))))
    (is (search "it says 42" (prin1-to-string (actor:agent-history outer))) "control")))

;;; --- its own stages, and its events --------------------------------------------------

(defun check-reply ()
  (turn:leave-stage "check" (lambda (tn) (turn:with-reply tn (format nil "checked: ~A" (turn:turn-reply tn))))))

(test the-app-s-check-sees-every-reply
  (flet ((agent (&rest script) (build (apply #'fake script) :stages (list (check-reply)))))
    (is (equal "checked: done" (actor:run-turn (agent) "go")))
    (is (equal "outer checked: done is last"
               (let ((chain (list (turn:leave-stage "mine" (lambda (tn) (turn:with-reply tn (format nil "~A is last" (turn:turn-reply tn))))))))
                 (format nil "outer ~A" (turn:turn-reply (actor:run-turn-through (agent) "go" :chain chain)))))
        "it runs outside the caller's chain, once")
    (let ((outer (actor:make-agent :provider (fake (call "editor" :arguments (args "task" "x"))))))
      (actor:register-agent-as-means outer (agent))
      (actor:run-turn outer "go")
      (is (search "checked: done" (sent (actor:agent-provider outer)))))))

(test the-app-s-check-sees-the-reply-of-a-turn-that-was-held
  (let ((agent (build (fake (call "search") (answer "after")) :stages (list (check-reply))
                      :means (lambda (agent persona)
                               (declare (ignore persona))
                               (actor:register-means agent "search" "s" (constantly "found") :confirm t)))))
    (multiple-value-bind (reply outcome held) (actor:run-turn agent "go" :on-hold :hold :principal "u")
      (declare (ignore reply))
      (is (eq :held outcome))
      (is (equal "checked: after" (actor:continue-turn agent held :approve :principal "u"))))))

(test a-turn-its-own-stage-halts-makes-no-call-and-says-why
  (let* ((provider (fake))
         (agent (build provider :stages (list (turn:guard-stage "closed" (lambda (tn) (turn:halt-with tn "closed today")))))))
    (is (equal '(nil :halted "closed today") (multiple-value-list (actor:run-turn agent "go"))))
    (is (turn:turn-halted (actor:run-turn-through agent "go")))
    (is (null (requests provider)))
    (is (null (actor:agent-history agent)))))

;;; --- what its own stages have not checked is shown to nobody (#1667) ------------------
;;;
;;; The model writes MARK-BESIDE next to a tool call and MARK-FINAL as its reply, and both are
;;; streamed. Each test that looks for an absence has a control: the same agent without the stage.

(defclass streaming (fake) ()
  (:documentation "A FAKE that streams each answer's text before it returns it."))

(defmethod llm:complete :around ((p streaming) messages &key &allow-other-keys)
  (declare (ignore messages))
  (let ((completion (call-next-method)))
    (when llm:*on-text* (funcall llm:*on-text* (llm:completion-text completion)))
    completion))

(defun marked-call (&optional (name "search"))
  (let ((c (call name)))
    (setf (llm:completion-text c) "MARK-BESIDE")
    c))

(defun marked (&rest stages)
  "An agent whose turn writes both marks, with STAGES its own."
  (build (make-instance 'streaming :script (list (marked-call) (answer "MARK-FINAL"))) :stages stages))

(defun marked-with (stages)
  "An agent that calls the tool \"fan\" and then answers \"MARK-FINAL\"."
  (build (fake (call "fan") (answer "MARK-FINAL")) :id "plain" :stages stages))

(defun replacing () (turn:leave-stage "check" (lambda (tn) (turn:with-reply tn "checked"))))
(defun halting (&optional (reason "REASON"))
  (turn:leave-stage "check" (lambda (tn) (turn:halt-with tn reason))))
(defun failing ()
  (turn:leave-stage "check" (lambda (tn) (error "cannot judge ~A" (turn:turn-reply tn)))))

(defun marks-in (thing)
  (let ((text (prin1-to-string thing)))
    (remove-if-not (lambda (mark) (search mark text)) '("MARK-BESIDE" "MARK-FINAL"))))

(defun contents (agent) (mapcar #'llm:content (actor:agent-history agent)))

(test no-event-has-text-its-stages-have-not-checked
  (let ((control (events-of (let ((a (marked))) (lambda () (actor:run-turn a "go"))))))
    (is (equal '("MARK-BESIDE" "MARK-FINAL") (marks-in control)) "control")
    (is (= 2 (length (of-type :text-delta control))) "control"))
  (let ((events (events-of (let ((a (marked (replacing)))) (lambda () (actor:run-turn a "go"))))))
    (is (null (marks-in events)))
    (is (null (of-type :text-delta events)))
    (is (equal '("checked") (mapcar (lambda (e) (evt:event-get e :text)) (of-type :answer events)))))
  (let ((events (events-of (let ((a (marked (halting)))) (lambda () (actor:run-turn a "go"))))))
    (is (null (marks-in events)))
    (is (null (of-type :answer events)))
    (is (equal '((:halted "REASON"))
               (mapcar (lambda (e) (list (evt:event-get e :reason) (evt:event-get e :message)))
                       (of-type :turn-ended events))))))

(test only-a-stage-that-may-act-after-the-model-holds-its-text-back
  (flet ((deltas (&rest stages)
           (let ((agent (apply #'marked stages)))
             (length (of-type :text-delta (events-of (lambda () (actor:run-turn agent "go"))))))))
    (is (= 2 (deltas (turn:enter-stage "in" #'identity) (turn:guard-stage "guard" #'identity))))
    (is (= 0 (deltas (turn:enter-stage "in" #'identity) (replacing))))
    (is (= 0 (deltas (turn:leave-stage "meter" #'identity))) "what a leave stage does is not known")))

(test an-agent-it-calls-streams-nothing-either
  (flet ((deltas (&rest stages)
           (let ((outer (build (fake (call "editor" :arguments (args "task" "x"))) :id "plain" :stages stages)))
             (actor:register-agent-as-means outer (marked))
             (length (of-type :text-delta (events-of (lambda () (actor:run-turn outer "go"))))))))
    (is (= 2 (deltas)) "control")
    (is (= 0 (deltas (replacing))))))

(test the-caller-of-an-agent-gets-its-checked-answer-and-nothing-else
  (let ((outer (build (fake (call "editor" :arguments (args "task" "x"))) :id "plain"))
        (seen '()))
    (actor:register-agent-as-means outer (marked (replacing)))
    (setf seen (events-of (lambda () (actor:run-turn outer "go"))))
    (is (search "checked" (sent (actor:agent-provider outer))))
    (is (null (marks-in seen)))
    (is (null (marks-in (actor:agent-history outer))))))

(test an-agent-a-checking-agent-calls-emits-its-answer-without-the-text
  "Its caller's stages have not seen that text. The caller's model still gets it, as a tool result."
  (flet ((ask (inner &rest stages)
           (let ((outer (build (fake (call "editor" :arguments (args "task" "x"))) :id "plain" :stages stages)))
             (actor:register-agent-as-means outer inner)
             (let ((events (events-of (lambda () (actor:run-turn outer "go")))))
               (is (search "MARK-FINAL" (sent (actor:agent-provider outer))))
               (mapcar (lambda (e) (evt:event-get e :text)) (of-type :answer events))))))
    (is (equal "MARK-FINAL" (first (ask (marked)))) "control")
    (is (equal '(:withheld "checked") (ask (marked) (replacing))))))

(test a-parallel-workflow-inside-a-tool-is-part-of-the-checked-turn
  "Its steps run on threads of their own (#1667). A step's agent that checks its replies puts off its own
answer, and not that of the turn the workflow is part of."
  (flet ((ask (&rest stages)
           (let* ((held '()) (threads '()) (lock (sb-thread:make-mutex))
                  (outer (marked-with stages))
                  (events (events-of
                           (lambda ()
                             (actor:register-means
                              outer "fan" "Runs two steps."
                              (lambda (arguments)
                                (declare (ignore arguments))
                                (flet ((note (input)
                                         (declare (ignore input))
                                         (sb-thread:with-mutex (lock)
                                           (pushnew sb-thread:*current-thread* threads)
                                           (push (actor:reply-held-back-p) held))
                                         "task"))
                                  (wf:run-workflow
                                   (wf:make-workflow "w" "e"
                                                     (wf:parallel (wf:step "a" (marked) #'note)
                                                                  (wf:step "b" (marked (halting)) #'note)))))
                                "done"))
                             (actor:run-turn outer "go")))))
             (is (= 2 (length (remove sb-thread:*current-thread* threads))) "two threads of their own")
             (values held events (actor:reply-held-back-p)))))
    (multiple-value-bind (held events) (ask)
      (is (equal '(nil nil) held) "control")
      (is (member "MARK-FINAL" (marks-in events) :test #'equal) "control"))
    (multiple-value-bind (held events after) (ask (replacing))
      (is (equal '(t t) held))
      (is (null after))
      (is (null (marks-in events)))
      (is (equal "checked" (evt:event-get (car (last (of-type :answer events))) :text))))))

(test the-history-has-the-checked-reply-and-keeps-what-the-model-wrote-apart
  (let* ((agent (marked (replacing))) (provider (actor:agent-provider agent)))
    (actor:run-turn agent "go")
    (is (null (marks-in (contents agent))))
    (is (equal '("MARK-BESIDE" "MARK-FINAL")
               (marks-in (mapcar (lambda (m) (getf m :written)) (actor:agent-history agent)))))
    (is (equal "user" (llm:role (first (actor:agent-history agent)))))
    (actor:run-turn agent "again")
    (is (null (marks-in (first (requests provider)))) "what was sent, with every key of every message")
    (is (search "checked" (sent provider)))
    (is (search "found it" (sent provider)) "the call and its result stay"))
  (let* ((agent (marked)) (provider (actor:agent-provider agent)))
    (actor:run-turn agent "go")
    (is (notany (lambda (m) (getf m :written)) (actor:agent-history agent)))
    (actor:run-turn agent "again")
    (is (equal '("MARK-BESIDE" "MARK-FINAL") (marks-in (requests provider))) "control")))

(test a-halted-turn-has-the-reason-in-its-history
  (let ((agent (marked (halting))))
    (is (equal '(nil :halted "REASON") (multiple-value-list (actor:run-turn agent "go"))))
    (is (null (marks-in (contents agent))))
    (is (search "REASON" (prin1-to-string (car (last (contents agent)))))))
  (dolist (stage (list (halting "") (turn:leave-stage "blank" (lambda (tn) (turn:with-reply tn "  ")))))
    (let ((agent (marked stage)))
      (actor:run-turn agent "go")
      (is (equal (list (llm:text-part actor:+withheld-reply+)) (car (last (contents agent))))
          "a provider refuses an empty text"))))

(test when-a-check-fails-the-text-stays-hidden
  (let* ((agent (marked (failing))) (condition nil)
         (events (events-of (lambda ()
                              (handler-case (actor:run-turn agent "go")
                                (error (c) (setf condition c)))))))
    (is (typep condition 'cnd:reply-check-failed))
    (is (null (marks-in (princ-to-string condition))) "the page shows the report")
    (is (search "MARK-FINAL" (princ-to-string (cnd:reply-check-failed-cause condition))) "control")
    (is (null (marks-in events)))
    (is (null (marks-in (contents agent))))
    (is (equal (list (llm:text-part actor:+withheld-reply+)) (car (last (contents agent)))))
    (is (equal "MARK-FINAL" (getf (first (getf (car (last (actor:agent-history agent))) :written)) :text)))))

(test a-stage-s-own-praxeon-error-arrives-as-it-is
  (let ((agent (marked (turn:leave-stage "budget" (lambda (tn) (declare (ignore tn))
                                                    (error 'cnd:praxeon-error :detail "spent"))))))
    (signals cnd:praxeon-error (actor:run-turn agent "go"))
    (is (null (marks-in (contents agent))))
    (is (not (typep (nth-value 1 (ignore-errors (actor:run-turn (marked (turn:leave-stage "b" (lambda (tn) (declare (ignore tn)) (error 'cnd:praxeon-error :detail "spent")))) "go")))
                    'cnd:reply-check-failed)))))

(test a-turn-that-stops-after-a-tool-call-leaves-no-unchecked-text
  "The text beside the call is in the history when the next model call fails or is cancelled."
  (flet ((after (next &rest stages)
           (let ((agent (build (make-instance 'streaming :script (list (marked-call) next)) :stages stages)))
             (ignore-errors (actor:run-turn agent "go" :cancel (actor:make-turn-cancel)))
             agent)))
    (let ((fails (lambda () (error 'cnd:deliberation-failure :detail "down")))
          (stops (lambda () (error 'cnd:completion-cancelled :text "MARK-FINAL"))))
      (dolist (next (list fails stops))
        (is (equal '("MARK-BESIDE") (marks-in (contents (after next)))) "control")
        (is (null (marks-in (contents (after next (replacing))))))))))

(test a-held-turn-hides-the-text-beside-the-held-call
  (flet ((agent (&rest stages)
           (build (make-instance 'streaming :script (list (marked-call) (answer "MARK-FINAL"))) :stages stages
                  :means (lambda (agent persona)
                           (declare (ignore persona))
                           (actor:register-means agent "search" "s" (constantly "found") :confirm t)))))
    (is (equal '("MARK-BESIDE") (let ((a (agent))) (actor:run-turn a "go" :on-hold :hold :principal "u")
                                  (marks-in (contents a))))
        "control")
    (let ((a (agent (replacing))) (held nil) (events nil))
      (setf held (nth-value 2 (actor:run-turn a "go" :on-hold :hold :principal "u")))
      (is (null (marks-in (contents a))))
      (setf events (events-of (lambda ()
                                (is (equal "checked" (actor:continue-turn a held :approve :principal "u"))))))
      (is (null (marks-in events)))
      (is (= 1 (length (of-type :answer events))))
      (is (null (marks-in (contents a)))))))

(test a-caller-s-chain-is-in-the-history-too
  "RUN-TURN-THROUGH's chain runs inside the agent's own stages."
  (let ((agent (marked (check-reply))))
    (actor:run-turn-through agent "go" :chain (list (turn:leave-stage "mine" (lambda (tn) (turn:with-reply tn "translated")))))
    (is (search "checked: translated" (prin1-to-string (car (last (contents agent))))))))

(test a-private-agent-s-checked-reply-stays-private-and-its-event-is-named
  (flet ((last-answer (private)
           (let ((agent (marked (replacing))))
             (setf (actor:agent-private agent) private)
             (first (of-type :answer (events-of (lambda () (actor:run-turn agent "go"))))))))
    (is (equal "checked" (evt:event-get (last-answer nil) :text)) "control")
    (let ((event (last-answer t)))
      (is (not (equal "checked" (evt:event-get event :text))))
      (is (equal "editor" (evt:event-get event :persona))))))

(defun given-to-the-observer (agent)
  "The histories AGENT's thread observer is given in one turn. The memory is attached by the last model
call, because a request made with one reads its store."
  (let* ((given '())
         (provider (actor:agent-provider agent))
         (real #'praxeon/observe:observe-turn)
         (memory (actor::%new-thread-memory)))
    (setf (script provider)
          (list (marked-call) (lambda () (setf (actor::agent-thread-memory agent) memory) (answer "MARK-FINAL"))))
    (unwind-protect
         (progn
           (setf (fdefinition 'praxeon/observe:observe-turn)
                 (lambda (observer history &key flush)
                   (declare (ignore observer flush))
                   (push (copy-tree history) given)
                   nil))
           (actor:run-turn agent "go"))
      (setf (fdefinition 'praxeon/observe:observe-turn) real))
    given))

(test the-thread-s-observer-gets-the-history-after-the-stages
  (let ((given (given-to-the-observer (marked))))
    (is (= 1 (length given)))
    (is (equal '("MARK-BESIDE" "MARK-FINAL") (marks-in given)) "control"))
  (let ((given (given-to-the-observer (marked (replacing)))))
    (is (= 1 (length given)))
    (is (null (marks-in given)))
    (is (search "checked" (prin1-to-string given)))))

(test a-provider-s-raw-items-do-not-bring-the-text-back
  "The Responses API's output items are sent back as they came, and a message item is the text."
  (flet ((body (&rest stages)
           (let* ((item (let ((h (args "type" "message" "role" "assistant")))
                          (setf (gethash "content" h) (vector (args "type" "output_text" "text" "MARK-BESIDE")))
                          h))
                  (tool-call (llm:make-tool-call :id "c1" :name "search" :arguments (args)
                                                 :provider-items (list item (args "type" "function_call" "call_id" "c1"
                                                                                  "name" "search" "arguments" "{}"))))
                  (agent (build (fake (llm:make-completion :text "MARK-BESIDE" :stop-reason :tool-use
                                                           :tool-calls (list tool-call)))
                                :stages stages)))
             (actor:run-turn agent "go")
             (com.inuoe.jzon:stringify
              (llm:responses-request-body
               (make-instance 'llm:openai-responses :base-url "http://127.0.0.1:1/v1" :model "m" :api-key "k")
               (actor:agent-history agent))))))
    (is (equal '("MARK-BESIDE") (marks-in (body))) "control")
    (let ((body (body (replacing))))
      (is (null (marks-in body)))
      (is (search "function_call_output" body))
      (is (search "\"type\":\"function_call\"" body)))))

(test no-adapter-sends-what-the-model-wrote
  (let* ((agent (marked (replacing)))
         (history (progn (actor:run-turn agent "go") (actor:agent-history agent))))
    (is (equal '("MARK-BESIDE" "MARK-FINAL") (marks-in history)) "control")
    (dolist (m history)
      (dolist (sent (list (praxeon/llm::%message->json m) (praxeon/llm::%message->openai m)
                          (praxeon/llm::%message->responses-items m)))
        (is (null (marks-in (com.inuoe.jzon:stringify (if (listp sent) (coerce sent 'vector) sent)))))))))

(test something-else-s-turn-runs-inside-the-agent-s-stages
  (let ((agent (marked (check-reply))) (events '()))
    (setf events (events-of (lambda ()
                              (is (equal "checked: hers"
                                         (actor:run-with-stages agent "go" (lambda (input)
                                                                             (evt:emit :text-delta :text input)
                                                                             "hers")))))))
    (is (null events)))
  (is (equal '(nil :halted "REASON")
             (multiple-value-list (actor:run-with-stages (marked (halting)) "go" #'identity)))))

(test every-event-names-the-persona-and-what-answered
  (let* ((agent (build (fake (call "search")) :team "desk"))
         (seen (events-of (lambda () (actor:run-turn agent "go"))))
         (persona (p:resolve-persona (library) "editor")))
    (is (<= 5 (length seen)))
    (dolist (event seen)
      (is (equal (list "editor" (p:persona-version persona) "desk" "fake-1" "fake")
                 (mapcar (lambda (k) (evt:event-get event k)) '(:persona :persona-version :team :model :provider)))
          "~S" (evt:event-type event)))
    ;; An agent that has no such fields does not take those of the agent that called it.
    (let ((inner (actor:make-agent :name "inner" :provider (fake))))
      (actor:register-agent-as-means agent inner)
      (setf (script (actor:agent-provider agent)) (list (call "inner" :id "c2" :arguments (args "task" "x"))))
      (let ((answers (of-type :answer (events-of (lambda () (actor:run-turn agent "go"))))))
        (is (equal '(nil "editor") (mapcar (lambda (e) (evt:event-get e :persona)) answers)))))))
