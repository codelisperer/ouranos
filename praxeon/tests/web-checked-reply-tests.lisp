;;;; web-checked-reply-tests.lisp --- no route shows text an agent's own stages have not checked (#1667)
;;;;
;;;; The model writes MARK-BESIDE with a tool call whose argument is MARK-ARGS, and MARK-FINAL as its
;;;; reply, and streams both. What each route answers is read while the tool runs, while the last model
;;;; call is being made, and after the turn. Every test has a control: the same agent with no stage.

(cl:in-package #:praxeon/web/tests)

(in-suite praxeon-web)

(defclass %marking (llm:provider)
  ((calls :initform 0 :accessor %calls)
   (look :initarg :look :initform nil :reader %look)
   (fails :initarg :fails :initform nil :reader %fails))
  (:documentation "Writes the marks, and calls LOOK after it has streamed each text. With FAILS its second
call signals instead of answering."))

(defmethod llm:complete ((p %marking) messages &key &allow-other-keys)
  (declare (ignore messages))
  (flet ((say (text &rest more)
           (when llm:*on-text* (funcall llm:*on-text* text))
           (when (%look p) (funcall (%look p)))
           (apply #'llm:make-completion :text text more)))
    (if (oddp (incf (%calls p)))
        (let ((arguments (make-hash-table :test 'equal)))
          (setf (gethash "query" arguments) "MARK-ARGS")
          (say "MARK-BESIDE" :stop-reason :tool-use
                             :tool-calls (list (llm:make-tool-call :id "c1" :name "look" :arguments arguments))))
        (if (%fails p)
            (progn (say "MARK-FINAL") (error "the connection was lost"))
            (say "MARK-FINAL")))))

(defun %marking-agent (stages &key look history fails)
  (let ((agent (actor:make-agent :provider (make-instance '%marking :look look :fails fails)
                                 :stages stages :history history)))
    (actor:register-means agent "look" "Looks." (lambda (arguments)
                                                  (declare (ignore arguments))
                                                  (when look (funcall look))
                                                  "found"))
    agent))

(defun %replaces () (list (turn:leave-stage "check" (lambda (tn) (turn:with-reply tn "checked reply")))))
(defun %halts () (list (turn:leave-stage "check" (lambda (tn) (turn:halt-with tn "the reason given")))))
(defun %breaks ()
  (list (turn:leave-stage "check" (lambda (tn) (error "cannot judge ~A" (turn:turn-reply tn))))))

(defun %marks (text)
  (remove-if-not (lambda (mark) (search mark text)) '("MARK-BESIDE" "MARK-ARGS" "MARK-FINAL")))

(defun %routes (stages &key fails (stream-text :auto) responder)
  "What each route answered before, during and after one turn of an agent with STAGES, as an alist of a
route's name and a string, and the same for a page then opened on the agent's history."
  (let* ((out '()) (app nil) (id nil) (look (lambda ())))
    (labels ((note (route body)
               (let ((entry (or (assoc route out) (first (push (list route "") out)))))
                 (setf (second entry) (format nil "~A~%~A" (second entry) body))))
             (get-text (path &rest more) (nth-value 2 (apply #'%call app :get path more)))
             (first-event (body) (first (%read-stream body)))
             (look ()
               (note :page (get-text "/"))
               (note :poll (%poll-update app))
               (note :stream (first-event (get-text "/api/events" :query (format nil "after=~A:0" (%page-epoch app)))))
               (let ((events (format nil "/api/conversations/~A/events" id)))
                 (note :service (get-text events :query "after=0"))
                 ;; Without a cursor, the service streams from the start.
                 (note :service-stream (first-event (get-text events))))))
      (let ((agent (%marking-agent stages :look (lambda () (funcall look)) :fails fails)))
        (flet ((app-of (agent)
                 (apply #'web:make-app :agent agent :agent-name "A" :surface :both :transport :sse
                                       :stream-text stream-text
                                       (and responder (list :responder responder)))))
          (setf app (app-of agent)
                id (nth-value 1 (%create app))
                look #'look)
          (note :post (nth-value 2 (%call app :post "/api/message" :json "{\"message\":\"hi\"}"
                                                                   :headers '(("accept" . "application/json")))))
          (look)
          (setf app (app-of (%marking-agent stages :history (actor:agent-history agent))))
          (values out (get-text "/")))))))

(defparameter +routes+ '(:page :poll :stream :service :service-stream :post))

(defun %on (route shown) (second (assoc route shown)))

(test no-route-shows-text-the-agent-s-stages-have-not-checked
  (multiple-value-bind (live reopened) (%routes '())
    (is (null (set-difference +routes+ (mapcar #'first live))))
    (dolist (route '(:poll :stream :service :service-stream))
      (is (subsetp '("MARK-BESIDE" "MARK-FINAL") (%marks (%on route live)) :test #'equal)
          "control, ~S: ~S" route (%marks (%on route live))))
    (is (equal '("MARK-FINAL") (%marks (%on :post live))) "control")
    (is (equal '("MARK-FINAL") (%marks (%on :page live))) "control: a page is loaded without the draft")
    (is (member "MARK-ARGS" (%marks (%on :poll live)) :test #'equal) "control, the status line")
    (is (equal '("MARK-FINAL") (%marks reopened)) "a reply is shown, and not text beside a call"))
  (loop for (stages shown) in (list (list (%replaces) "checked reply") (list (%halts) "the reason given"))
        do (dolist (stream-text '(:auto t))
             (multiple-value-bind (live reopened) (%routes stages :stream-text stream-text)
               (dolist (route +routes+)
                 (is (null (%marks (%on route live))) "~S: ~S" route (%marks (%on route live)))
                 (is (search shown (%on route live)) "~S" route))
               (is (search "using look" (%on :poll live)) "the status line names the tool")
               (is (null (%marks reopened)) "~S" (%marks reopened))
               (is (search shown reopened))))))

(test a-turn-that-fails-shows-none-of-its-text
  (is (equal '("MARK-BESIDE" "MARK-ARGS" "MARK-FINAL") (%marks (prin1-to-string (%routes '() :fails t)))) "control")
  (dolist (case (list (list (%breaks) nil) (list (%replaces) t)))
    (multiple-value-bind (live reopened) (%routes (first case) :fails (second case))
      (is (null (%marks (prin1-to-string live))) "~S" live)
      (is (null (%marks reopened)) "~S" (%marks reopened))))
  (is (search "error: The check of the reply failed" (%on :poll (%routes (%breaks))))))

(test a-halted-turn-ends-with-the-stage-s-reason-and-no-reply
  (flet ((items (agent)
           (let ((conv (web::%new-conversation nil agent "A" #'web::%default-responder)))
             (values (multiple-value-list (web::%turn conv "hi" nil)) (rest (%items-of conv))))))
    (multiple-value-bind (values items) (items (%marking-agent (%halts)))
      (is (equal '(nil nil :halted "the reason given") values))
      (is (equal '((:kind :turn-ended :turn 1 :outcome :halted :message "the reason given")) items)))
    (is (equal '(:assistant :turn-ended)
               (mapcar (lambda (i) (getf i :kind)) (nth-value 1 (items (%marking-agent '())))))
        "control"))
  (let* ((app (web:make-app :agent (%marking-agent (%halts)) :agent-name "A"))
         (o (%json-of (nth-value 2 (%call app :post "/api/message" :json "{\"message\":\"hi\"}"
                                                                   :headers '(("accept" . "application/json")))))))
    (is (equal "the reason given" (gethash "halted" o)))
    (is (not (stringp (gethash "reply" o))))))

(test a-reopened-conversation-shows-what-a-custom-responder-showed
  "The model is still sent its own text, because the responder may have changed only how it is shown."
  (flet ((reopened (responder)
           (let* ((agent (%marking-agent '()))
                  (conv (web::%new-conversation nil agent "A" responder)))
             (web::%turn conv "hi" nil)
             (values (loop for i in (%items-of (web::%new-conversation nil agent "A" responder))
                           when (eq :assistant (getf i :kind)) collect (getf i :text))
                     agent))))
    (multiple-value-bind (replies agent)
        (reopened (lambda (agent message locale)
                    (declare (ignore locale))
                    (actor:run-turn agent message)
                    "shown instead"))
      (is (equal '("shown instead") replies))
      (is (search "MARK-FINAL" (prin1-to-string (actor:request-messages agent))) "what the model is sent"))
    ;; Two turns for one reply, as a translator's second look would be.
    (is (equal '("both") (reopened (lambda (agent message locale)
                                     (declare (ignore locale))
                                     (actor:run-turn agent message)
                                     (actor:run-turn agent "again")
                                     "both"))))
    (is (null (reopened (lambda (agent message locale)
                          (declare (ignore locale))
                          (actor:run-turn agent message)
                          (error "the guardrail failed"))))
        "a reply nobody was shown")
    (multiple-value-bind (replies agent) (reopened #'web::%default-responder)
      (is (equal '("MARK-FINAL") replies) "control")
      (is (notany (lambda (m) (getf m :shown)) (actor:agent-history agent))))))

(test the-status-line-names-no-arguments-of-a-parallel-step-s-tool-call
  "A tool of the checking agent runs a workflow, whose parallel step emits its events on its own thread."
  (flet ((status (stages)
           (let* ((app nil) (seen '()) (step-thread nil)
                  (inner (%marking-agent '() :look (lambda ()
                                                     (setf step-thread sb-thread:*current-thread*)
                                                     (push (%poll-update app) seen))))
                  (outer (%marking-agent stages :look (let ((ran nil))
                                                        (lambda ()
                                                          (unless ran
                                                            (setf ran t)
                                                            (wf:run-workflow
                                                             (wf:make-workflow
                                                              "w" "e" (wf:parallel (wf:step "s" inner "x"))))))))))
             (setf app (web:make-app :agent outer :agent-name "A"))
             (%call app :post "/api/message" :json "{\"message\":\"hi\"}"
                                             :headers '(("accept" . "application/json")))
             (is (and step-thread (not (eq step-thread sb-thread:*current-thread*))))
             (format nil "~{~A~%~}" seen))))
    (is (search "look: MARK-ARGS" (status '())) "control")
    (let ((seen (status (%replaces))))
      (is (search "using look" seen))
      (is (null (%marks seen)) "~S" (%marks seen)))))
