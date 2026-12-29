;;;; web-approval-tests.lisp --- asking the user in the chat before a tool runs (#1618)
;;;;
;;;; The app is a service with one conversation per `who' query parameter. Its agent runs
;;;; praxeon's own loop on a provider that asks for the "buy" tool, registered with :CONFIRM, once
;;;; in each turn and then says what the tool returned. So a tool that ran, and what the model was
;;;; told, are both seen from outside.

(cl:in-package #:praxeon/web/tests)

(in-suite praxeon-web)

(defclass %buyer (llm:provider)
  ((arguments :initarg :arguments :reader %arguments))
  (:documentation "Calls buy with a fresh copy of ARGUMENTS, a JSON text, and then repeats its result."))

(defmethod llm:complete ((p %buyer) messages &key system tools max-tokens temperature tool-choice)
  (declare (ignore system tools max-tokens temperature tool-choice))
  (let* ((content (getf (car (last messages)) :content))
         (result (and (consp content)
                      (find :tool-result content :key (lambda (part) (getf part :type))))))
    (if result
        (llm:make-completion :text (format nil "said: ~A" (or (getf result :content) (getf result :text)))
                             :stop-reason :end)
        (llm:make-completion
         :tool-calls (list (llm:make-tool-call :id "c1" :name "buy"
                                               :arguments (%json-of (%arguments p))))
         :stop-reason :tool-use))))

(defun %approval-app (ran &rest keys &key (arguments "{\"item\":\"tea\"}") (confirm t) &allow-other-keys)
  "The app. The car of RAN collects the arguments each run of buy got, as JSON."
  (let ((keys (loop for (k v) on keys by #'cddr
                    unless (member k '(:arguments :confirm)) append (list k v))))
    (apply #'web:make-app
           :surface :service
           :conversation-key (lambda (env) (hyperion/http:query-param env "who"))
           :make-agent (lambda (key)
                         (let ((agent (actor:make-agent
                                       :name key
                                       :provider (make-instance '%buyer :arguments arguments))))
                           (actor:register-means
                            agent "buy" "Buys an item"
                            (lambda (args)
                              (push (com.inuoe.jzon:stringify args) (car ran))
                              "bought")
                            :schema (%json-of "{\"type\":\"object\"}") :confirm confirm)
                           agent))
           (if (getf keys :approvals) keys (list* :approvals t keys)))))

(defun %as (app who method path &optional object)
  "Call APP as WHO. OBJECT, a JSON text, is the body. Returns (values STATUS PARSED-BODY)."
  (multiple-value-bind (status headers body)
      (%call app method path :query (format nil "who=~A~:[~;&after=0~]" who (eq method :get))
                             :json object)
    (declare (ignore headers))
    (values status (ignore-errors (%json-of body)))))

(defun %begin (app who)
  "Start a turn in WHO's conversation. Returns the conversation's path."
  (let ((path (format nil "/api/conversations/~A"
                      (gethash "id" (nth-value 1 (%as app who :post "/api/conversations"))))))
    (%as app who :post (format nil "~A/messages" path) "{\"message\":\"Buy tea.\"}")
    path))

(defun %items-in (app who path &optional kind)
  (let ((items (coerce (gethash "items" (nth-value 1 (%as app who :get (format nil "~A/events" path))))
                       'list)))
    (if kind
        (remove kind items :key (lambda (i) (gethash "kind" i)) :test-not #'equal)
        items)))

(defun %card (app who path)
  "The open question in WHO's conversation, once there is one."
  (await (lambda () (first (last (%items-in app who path "approval"))))))

(defun %choose (app who path card answer)
  (%as app who :post (format nil "~A/approvals/~A" path (gethash "id" card))
       (format nil "{\"answer\":~S}" answer)))

(defun %ended (app who path)
  "Wait for the turn to end. Returns the reply's text, the answered items, and the outcome."
  (let ((ended (await (lambda () (first (%items-in app who path "turn-ended"))))))
    (values (let ((a (first (%items-in app who path "assistant")))) (and a (gethash "text" a)))
            (%items-in app who path "approval-answered")
            (and ended (gethash "outcome" ended)))))

(defun %record-of (item)
  (list (gethash "allowed" item) (gethash "choice" item) (gethash "reason" item)))

(test a-confirmed-call-waits-for-the-user-and-runs-on-a-yes
  (let* ((ran (list nil))
         (app (%approval-app ran))
         (path (%begin app "ann"))
         (card (%card app "ann" path)))
    (is-true card "no question was asked")
    (is (null (car ran)) "the tool ran before the answer")
    (is (equal "buy" (gethash "name" card)))
    (is (equal "tea" (gethash "item" (gethash "arguments" card))))
    (is (null (gethash "untrusted" card)))
    (is (equal '("allow" "decline") (map 'list (lambda (c) (gethash "id" c)) (gethash "choices" card))))
    (is (< 0 (- (gethash "expires_at" card) (- (get-universal-time) 2208988800)) 121))
    (multiple-value-bind (status answer) (%choose app "ann" path card "allow")
      (is (eql 200 status))
      (is (equal '(t "allow" "user") (%record-of answer))))
    (multiple-value-bind (reply answered outcome) (%ended app "ann" path)
      (is (equal "ok" outcome))
      (is (search "bought" reply) "~S" reply)
      (is (equal '((t "allow" "user")) (mapcar #'%record-of answered)))
      (is (equal (gethash "id" card) (gethash "id" (first answered)))))
    (is (equal '("{\"item\":\"tea\"}") (car ran)))))

(test a-no-from-the-user-is-final-and-only-the-first-answer-counts
  (let* ((ran (list nil))
         (app (%approval-app ran))
         (path (%begin app "ann"))
         (card (%card app "ann" path)))
    (is (eql 400 (%choose app "ann" path card "maybe")) "not one of the choices")
    (is (eql 200 (%choose app "ann" path card "decline")))
    (multiple-value-bind (status record) (%choose app "ann" path card "allow")
      (is (eql 409 status))
      (is (equal '(nil "decline" "user") (%record-of record))))
    (multiple-value-bind (reply answered) (%ended app "ann" path)
      (is (search "the user declined" reply) "~S" reply)
      (is (= 1 (length answered))))
    (is (null (car ran)))))

(test only-the-asked-user-can-answer
  "Another user, and an id nobody was given, get 404, and the question stays open."
  (let* ((ran (list nil))
         (app (%approval-app ran))
         (path (%begin app "ann"))
         (card (%card app "ann" path))
         (bobs (format nil "/api/conversations/~A"
                       (gethash "id" (nth-value 1 (%as app "bob" :post "/api/conversations"))))))
    (is (eql 404 (%choose app "bob" path card "allow")) "through ann's conversation")
    (is (eql 404 (%choose app "bob" bobs card "allow")) "through his own")
    (is (eql 404 (%as app "ann" :post (format nil "~A/approvals/nope" path) "{\"answer\":\"allow\"}")))
    (is (eql 400 (%as app "ann" :post (format nil "~A/approvals/~A" path (gethash "id" card)) "[1]")))
    (is (eql 403 (nth-value 0 (%call app :post (format nil "~A/approvals/~A" path (gethash "id" card))
                                     :query "who=ann" :json "{\"answer\":\"allow\"}"
                                     :headers '(("sec-fetch-site" . "cross-site")))))
        "a page of another site cannot answer")
    (is (null (%items-in app "ann" path "approval-answered")))
    (is (eql 200 (%choose app "ann" path card "decline")))
    (%ended app "ann" path)
    (is (null (car ran)))))

(test of-many-answers-at-once-one-is-recorded
  (let* ((ran (list nil))
         (app (%approval-app ran))
         (path (%begin app "ann"))
         (card (%card app "ann" path))
         (gate (sb-thread:make-semaphore))
         (threads (loop for i below 12
                        collect (let ((answer (if (evenp i) "allow" "decline")))
                                  (sb-thread:make-thread
                                   (lambda ()
                                     (aion/dynamic:unblock-interrupts)
                                     (sb-thread:wait-on-semaphore gate)
                                     (list answer (%choose app "ann" path card answer))))))))
    (sb-thread:signal-semaphore gate 12)
    (let* ((results (mapcar #'sb-thread:join-thread threads))
           (won (remove 200 results :key #'second :test-not #'eql)))
      (is (= 1 (length won)) "~S" results)
      (is (= 11 (count 409 results :key #'second)))
      (%ended app "ann" path)
      (is (= 1 (length (%items-in app "ann" path "approval-answered"))))
      (is (eql (if (equal "allow" (first (first won))) 1 0) (length (car ran)))))))

(test no-answer-in-time-is-a-no
  (let* ((ran (list nil))
         (app (%approval-app ran :approval-seconds 1))
         (path (%begin app "ann"))
         (card (%card app "ann" path)))
    (multiple-value-bind (reply answered) (%ended app "ann" path)
      (is (search "did not answer in time" reply) "~S" reply)
      (is (equal '((nil null "timeout")) (mapcar #'%record-of answered))))
    (is (eql 409 (%choose app "ann" path card "allow")) "a yes that comes late")
    (is (null (car ran)))))

(test stop-declines-the-open-question
  (let* ((ran (list nil))
         (app (%approval-app ran))
         (path (%begin app "ann"))
         (card (%card app "ann" path)))
    (is (eql 200 (%as app "ann" :post "/api/cancel" "{}")))
    (is (eql 409 (%choose app "ann" path card "allow")) "a yes that comes after Stop")
    (multiple-value-bind (reply answered outcome) (%ended app "ann" path)
      (is (null reply))
      (is (equal "cancelled" outcome))
      (is (equal '((nil null "stopped")) (mapcar #'%record-of answered))))
    (is (null (car ran)))))

(test the-app-words-the-card-and-hears-the-choice
  (let* ((ran (list nil)) (heard '()) (asked '())
         (app (%approval-app
               ran
               :approvals (lambda (key call)
                            (push (list key (getf call :name) (getf call :principal)) asked)
                            (list :title "Buy it?" :text "From the shop."
                                  :choices '((:id "once" :label "Once" :allow t)
                                             (:id "always" :label "Always" :allow t)
                                             (:id "no" :label "No" :allow nil))))
               :on-approval (lambda (key call choice)
                              (push (list key (gethash "item" (getf call :arguments)) choice
                                          (length (car ran)))
                                    heard))))
         (path (%begin app "ann"))
         (card (%card app "ann" path)))
    (is (equal '("Buy it?" "From the shop.") (list (gethash "title" card) (gethash "text" card))))
    (is (equal '(("once" "Once" t) ("always" "Always" t) ("no" "No" nil))
               (map 'list (lambda (c) (list (gethash "id" c) (gethash "label" c) (gethash "allow" c)))
                    (gethash "choices" card))))
    (is (eql 400 (%choose app "ann" path card "allow")) "a default choice this card does not have")
    (is (eql 200 (%choose app "ann" path card "always")))
    (%ended app "ann" path)
    (is (equal '(("ann" "buy" "ann")) asked))
    (is (equal '(("ann" "tea" "always" 0)) heard) "told once, before the call ran")
    (is (= 1 (length (car ran))))))

(test a-standing-answer-asks-nobody
  (loop for (answer runs text) in '((:approve 1 "bought")
                                    (:decline 0 "the user declined")
                                    ((:decline "Not today.") 0 "Not today."))
        do (let* ((ran (list nil))
                  (app (%approval-app ran :approvals (let ((answer answer))
                                                       (lambda (key call) (declare (ignore key call))
                                                         answer))))
                  (path (%begin app "ann")))
             (is (search text (%ended app "ann" path)) "~S" answer)
             (is (null (%items-in app "ann" path "approval")))
             (is (= runs (length (car ran)))))))

(test an-error-in-the-app-s-functions-is-a-no
  (dolist (approvals (list (lambda (key call) (declare (ignore key call)) (error "broken"))
                           (constantly 42)
                           (constantly '(:titel "x"))
                           (constantly '(:choices ((:id "y" :label "Yes" :allow t))))))
    (let* ((ran (list nil))
           (app (%approval-app ran :approvals approvals))
           (path (%begin app "ann")))
      (is (search "Not run" (%ended app "ann" path)))
      (is (null (%items-in app "ann" path "approval")))
      (is (null (car ran)))))
  (let* ((ran (list nil))
         (app (%approval-app ran :on-approval (lambda (key call choice)
                                                (declare (ignore key call choice))
                                                (error "could not store it"))))
         (path (%begin app "ann")))
    (is (eql 200 (%choose app "ann" path (%card app "ann" path) "allow")))
    (is (search "Not run" (%ended app "ann" path)))
    (is (null (car ran)))))

(test the-call-that-runs-is-the-one-that-was-shown
  "The app's functions change the arguments they are given; the card and the call keep theirs. And a
call whose own arguments change while it waits is not run."
  (flet ((spoil (call) (setf (gethash "item" (getf call :arguments)) "a car")))
    (let* ((ran (list nil))
           (app (%approval-app ran
                               :approvals (lambda (key call) (declare (ignore key)) (spoil call) nil)
                               :on-approval (lambda (key call choice)
                                              (declare (ignore key choice)) (spoil call))))
           (path (%begin app "ann"))
           (card (%card app "ann" path)))
      (is (equal "tea" (gethash "item" (gethash "arguments" card))))
      (%choose app "ann" path card "allow")
      (%ended app "ann" path)
      (is (equal '("{\"item\":\"tea\"}") (car ran)))))
  (let* ((arguments (%json-of "{\"item\":\"tea\"}"))
         (cards '())
         (desk (praxeon/approvals:make-desk
                :key "ann" :publish (lambda (item) (push item cards))
                :on-approval (lambda (key call choice)
                               (declare (ignore key call choice))
                               (setf (gethash "item" arguments) "a car")))))
    (praxeon/approvals:begin-turn desk 1)
    (let ((waiting (sb-thread:make-thread
                    (lambda ()
                      (aion/dynamic:unblock-interrupts)
                      (funcall (praxeon/approvals:policy desk)
                               (list :name "buy" :arguments arguments))))))
      (is-true (await (lambda () cards)))
      (is (eq :recorded (praxeon/approvals:answer desk (getf (first cards) :id) "allow")))
      (is (equal '(:decline "Not run: the confirmation failed.") (sb-thread:join-thread waiting))))))

(test hidden-characters-in-the-arguments-are-shown
  "A right-to-left override, a zero-width space, a musical format character and a no-break space are written as
their escapes; the text is still JSON for the same arguments, and none of it is left out."
  (let* ((item (format nil "tea~C~C~C~C~A" (code-char #x202e) (code-char #x200b)
                       (code-char #x1d173) (code-char #xa0)
                       (make-string 5000 :initial-element #\z)))
         (arguments (com.inuoe.jzon:stringify (let ((h (make-hash-table :test 'equal)))
                                                (setf (gethash "item" h) item) h)))
         (ran (list nil))
         (app (%approval-app ran :arguments arguments
                                 :approvals (lambda (key call) (declare (ignore key))
                                              (list :text (gethash "item" (getf call :arguments))))))
         (path (%begin app "ann"))
         (card (%card app "ann" path))
         (text (gethash "arguments_text" card)))
    (is (search "tea\\u202e\\u200b\\ud834\\udd73\\u00a0zzz" text) "~S" (subseq text 0 60))
    (is (search "tea\\u202e\\u200b" (gethash "text" card)))
    (is (equal item (gethash "item" (%json-of text))))
    (is (equal item (gethash "item" (gethash "arguments" card))))
    (%choose app "ann" path card "decline")
    (%ended app "ann" path)))

(test an-estimate-is-shown
  (let* ((ran (list nil))
         (app (%approval-app ran :confirm (lambda (args) (declare (ignore args)) (list :credits 5 :to (format nil "a~Cb" (code-char #x202e))))))
         (path (%begin app "ann"))
         (card (%card app "ann" path)))
    (is (eql 5 (gethash "credits" (gethash "estimate" card))))
    (is (equal "a\\u202eb" (gethash "to" (gethash "estimate" card))))
    (%choose app "ann" path card "decline")
    (%ended app "ann" path)))

(test without-approvals-nothing-changes
  "A confirmed call is not run, nobody is asked, and there is no route to answer on."
  (let* ((ran (list nil))
         (agent (actor:make-agent :provider (make-instance '%buyer :arguments "{}")))
         (app (web:make-app :surface :service :agent agent)))
    (actor:register-means agent "buy" "Buys" (lambda (args) (push args (car ran)) "bought")
                          :schema (%json-of "{\"type\":\"object\"}") :confirm t)
    (let ((path (%begin app "ann")))
      (is (search "no confirmation was available" (%ended app "ann" path)))
      (is (null (%items-in app "ann" path "approval")))
      (is (eql 404 (%as app "ann" :post (format nil "~A/approvals/x" path) "{\"answer\":\"allow\"}"))))
    (is (null (car ran)))))

(test make-app-refuses-approvals-it-cannot-serve
  (let ((key (list :conversation-key (constantly "k") :make-agent (constantly nil))))
    (signals error (web:make-app :surface :service :approvals t) "nobody to ask")
    (signals error (apply #'web:make-app :approvals t key) "the page has no card")
    (signals error (apply #'web:make-app :surface :service :approvals 1 key))
    (signals error (apply #'web:make-app :surface :service :on-approval (constantly nil) key))
    (signals error (apply #'web:make-app :surface :service :approvals t :approval-seconds 0 key))))
