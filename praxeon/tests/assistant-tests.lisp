;;;; assistant-tests.lisp --- praxeon/assistant's JSON API, driven directly (#1544)
;;;;
;;;; Each test calls the assistant's Clack app with a request env, as an app's own chat panel
;;;; would over HTTP, and reads the JSON back. No agent here calls a model: each turn runs the
;;;; test's responder, or, in the tests of turns on an agent backend (#1546), the stand-in for the
;;;; Claude Code CLI in tests/fake-claude.lisp. The user is the X-User header (%KEY).

(cl:defpackage #:praxeon/assistant/tests
  (:use #:cl #:fiveam)
  (:local-nicknames (#:as #:praxeon/assistant)
                    (#:actor #:praxeon/actor)
                    (#:llm #:praxeon/llm)
                    (#:turn #:praxeon/turn)
                    (#:ab #:praxeon/agent-backend)
                    (#:cb #:praxeon/agent-backend/claude)
                    (#:choice #:praxeon/agent-backend/choice)
                    (#:pe #:praxeon/persona)
                    (#:link #:praxeon/approval-link)
                    (#:http #:hyperion/http)
                    (#:jzon #:com.inuoe.jzon))
  (:export #:run-tests))

(cl:in-package #:praxeon/assistant/tests)

(def-suite assistant :description "praxeon/assistant: personas, status and per-persona turns.")
(in-suite assistant)

(defun run-tests ()
  (let ((results (run 'assistant)))
    (explain! results)
    (unless (results-status results)
      (error "praxeon/assistant tests failed: ~{~A~^; ~}"
             (mapcar (lambda (r)
                       (let ((reason (substitute #\Space #\Newline
                                                 (princ-to-string (fiveam::reason r)))))
                         (format nil "~A: ~A" (fiveam::name (fiveam::test-case r))
                                 (subseq reason 0 (min 200 (length reason))))))
                     (remove-if-not (lambda (r) (typep r 'fiveam::test-failure)) results))))
    t))

;;; --- helpers ---------------------------------------------------------------------------

(defun await (predicate &key (timeout 10) (interval 0.02))
  "Poll PREDICATE until true or TIMEOUT seconds elapse. Returns what it last saw."
  (let ((deadline (+ (get-internal-real-time) (* timeout internal-time-units-per-second))))
    (loop for v = (funcall predicate)
          when v return v
          when (> (get-internal-real-time) deadline) return nil
          do (sleep interval))))

(defun %call (app method path &key query json user headers)
  "Call APP with a request for METHOD and PATH from USER, the X-User header, accepting JSON as an
app's own panel does. HEADERS is an alist of more request headers by lowercase name. Returns
(values STATUS HEADERS BODY), BODY a string."
  (let* ((headers (let ((h (make-hash-table :test 'equal)))
                    (when user (setf (gethash "x-user" h) user))
                    (setf (gethash "accept" h) "application/json")
                    (loop for (name . value) in headers do (setf (gethash name h) value))
                    h))
         (env (list :request-method method :path-info path :query-string query
                    :headers headers :content-type (and json "application/json"))))
    (when json (setf env (http:cache-body-string env json)))
    (destructuring-bind (status hdrs body) (funcall app env)
      (values status hdrs (if (functionp body) body (format nil "~{~A~}" body))))))

(defun %json-call (app method path &rest keys)
  "As %CALL, with BODY parsed as JSON. Returns (values STATUS OBJECT)."
  (multiple-value-bind (status headers body) (apply #'%call app method path keys)
    (declare (ignore headers))
    (values status (ignore-errors (jzon:parse body)))))

(defun %key (env)
  (gethash "x-user" (getf env :headers)))

(defparameter +personas+
  '((:id "lead" :name "Lead Writer" :title "Leads" :summary "Plans the piece" :accent "#112233"
     :initials "LW" :version 3)
    (:id "editor" :name "Editor" :accent "#445566" :icon "pen")))

(defparameter +operator-persona+
  '(:id "ops" :name "Operator Tool" :accent "#778899" :initials "OT"))

(defun %personas-for (env)
  "The list a persona-choices call with :CALLER from the request gives: an operator also sees the
operator's persona, and a user does not."
  (if (equal (%key env) "operator")
      (append +personas+ (list +operator-persona+))
      +personas+))

(defun %echo (agent message locale)
  "A turn that answers \"echo: MESSAGE\", or signals the agent-backend condition MESSAGE names."
  (declare (ignore agent locale))
  (cond ((string= message "signed-out")
         (error 'ab:backend-not-logged-in :detail "signed out"))
        ((string= message "limit")
         (error 'ab:backend-usage-limit :detail "limit" :resets-at 4000))
        ((string= message "limit-without-reset")
         (error 'ab:backend-usage-limit :detail "limit"))
        ((string= message "wait")
         ;; Runs until the turn is cancelled, as a turn blocked on a model call would.
         (loop until (actor:turn-cancelled-p actor:*turn-cancel*) do (sleep 0.01))
         nil)
        (t (format nil "echo: ~A" message))))

(defun %assistant (&rest keys &key (personas +personas+) made &allow-other-keys)
  "An assistant over PERSONAS whose turns run %ECHO. MADE, a cons, has its car incremented each
time an agent is made, and the persona's id pushed on its cdr."
  (let ((keys (loop for (k v) on keys by #'cddr
                    unless (member k '(:personas :made)) append (list k v))))
    (apply #'as:make-assistant
           :personas personas
           :agent-for (lambda (id)
                        (when made (incf (car made)) (push id (cdr made)))
                        (actor:make-agent :name id))
           :conversation-key #'%key
           ;; Last, so that a :RESPONDER in KEYS is the one used.
           (append keys (list :responder #'%echo)))))

(defun %say (app persona user text)
  "Create USER's conversation with PERSONA, send TEXT, and return the update once the turn ended,
as a parsed object, with the conversation's id as a second value."
  (let* ((root (format nil "/assistant/p/~A/api/conversations" persona))
         (id (gethash "id" (nth-value 1 (%json-call app :post root :user user))))
         (events (format nil "~A/~A/events" root id))
         (cursor (multiple-value-bind (s o)
                     (%json-call app :post (format nil "~A/~A/messages" root id) :user user
                                 :json (jzon:stringify (let ((h (make-hash-table :test 'equal)))
                                                         (setf (gethash "message" h) text) h)))
                   (assert (eql 202 s) () "the message was answered ~S" s)
                   (gethash "cursor" o))))
    ;; Wait for this turn's end, from just past its message, so an earlier turn's end is not
    ;; taken for it; then read the whole conversation.
    (await (lambda ()
             (let ((u (nth-value 1 (%json-call app :get events :query (format nil "after=~A" cursor)
                                                         :user user))))
               (and u (find "turn-ended" (gethash "items" u)
                            :key (lambda (i) (gethash "kind" i)) :test #'equal)))))
    (values (nth-value 1 (%json-call app :get events :query "after=0" :user user)) id)))

(defun %texts (update)
  (map 'list (lambda (i) (gethash "text" i))
       (remove "turn-ended" (gethash "items" update) :key (lambda (i) (gethash "kind" i))
                                                     :test #'equal)))

(defun %status (app user &optional check)
  (nth-value 1 (%json-call app :get "/assistant/status" :user user :query (and check "check=1"))))

;;; A backend that runs no process: its status is STATE, and CALLS counts the checks.
(defclass %fake-backend (ab:agent-backend)
  ((state :initarg :state :accessor %fake-state)
   (calls :initform 0 :accessor %fake-calls)))

(defmethod ab:backend-status ((b %fake-backend))
  (incf (%fake-calls b))
  (ab:make-status (%fake-state b) :version "9.9.9" :note "Signed in as someone@example.com."))

;;; --- the personas route -----------------------------------------------------------------

(test the-personas-route-lists-the-personas-in-order-with-the-default
  (let ((app (as:assistant-app (%assistant :default-persona "editor"))))
    (multiple-value-bind (status o) (%json-call app :get "/assistant/personas" :user "u1")
      (is (eql 200 status))
      (is (equal "editor" (gethash "default" o)))
      (let ((ps (gethash "personas" o)))
        (is (equal '("lead" "editor") (map 'list (lambda (p) (gethash "id" p)) ps)))
        (let ((lead (aref ps 0)) (editor (aref ps 1)))
          (is (equal "Lead Writer" (gethash "name" lead)))
          (is (equal "Leads" (gethash "title" lead)))
          (is (equal "Plans the piece" (gethash "summary" lead)))
          (is (equal "#112233" (gethash "accent" lead)))
          (is (eql 3 (gethash "version" lead)))
          (is (equal "LW" (gethash "initials" lead)))
          (is (null (nth-value 1 (gethash "icon" lead))) "a persona has an icon or initials, not both")
          (is (equal "pen" (gethash "icon" editor)))
          (is (null (nth-value 1 (gethash "initials" editor))))
          (is (eq 'null (gethash "title" editor)) "a missing title is null: ~S" (gethash "title" editor)))))
    (is (eql 405 (%call app :post "/assistant/personas" :user "u1")))))

(test the-default-is-the-first-persona-when-the-named-one-is-not-offered
  (let ((app (as:assistant-app (%assistant :default-persona "ops" :personas #'%personas-for))))
    (is (equal "lead" (gethash "default" (nth-value 1 (%json-call app :get "/assistant/personas" :user "u1")))))
    (is (equal "ops" (gethash "default" (nth-value 1 (%json-call app :get "/assistant/personas" :user "operator")))))))

(test an-operator-persona-is-listed-and-reached-only-by-an-operator
  (let* ((made (cons 0 nil))
         (app (as:assistant-app (%assistant :personas #'%personas-for :made made))))
    (flet ((ids (user)
             (map 'list (lambda (p) (gethash "id" p))
                  (gethash "personas" (nth-value 1 (%json-call app :get "/assistant/personas" :user user))))))
      (is (equal '("lead" "editor") (ids "u1")))
      (is (equal '("lead" "editor" "ops") (ids "operator"))))
    (is (eql 404 (%call app :post "/assistant/p/ops/api/conversations" :user "u1")))
    (is (eql 0 (car made)) "a user's request for an operator's persona made an agent")
    (is (equal '("hi" "echo: hi") (%texts (%say app "ops" "operator" "hi"))))
    (is (equal '("ops") (cdr made)))
    ;; Now that the operator's persona has an app, a user's request still does not reach it.
    (is (eql 404 (%call app :post "/assistant/p/ops/api/conversations" :user "u1")))
    (is (eql 404 (%call app :post "/assistant/p/ops/api/cancel" :user "u1")))
    (is (eql 1 (car made)) "a user's request reached the operator's persona's app: ~S" made)))

;;; The same rule through a real persona library: PERSONAS calls persona-choices with the
;;; request's caller, so what a user is offered is what praxeon/persona says a user may see.

(defparameter +library-persona+
  "format: 1
id: writer
locale: en
name: Vera Lind
title: Writer
summary: Writes the first draft.
accent: #3366cc
visibility: user
owner: system

--- role
You write drafts.
")

(defun %persona (&rest changes)
  "The writer persona, with CHANGES, alternating accessor names and values, applied."
  (let ((p (pe:parse-persona +library-persona+)))
    (loop for (slot value) on changes by #'cddr
          do (funcall (fdefinition `(setf ,slot)) value p))
    p))

(test persona-choices-with-the-request-s-caller-keeps-an-operator-persona-from-a-user
  (let* ((library (pe:make-library
                   :shipped (list (%persona)
                                  (%persona 'pe:persona-id "auditor" 'pe:persona-name "Ada Pell"
                                            'pe:persona-visibility :operator))))
         (made (cons 0 nil))
         (app (as:assistant-app
               (%assistant :made made
                           :personas (lambda (env)
                                       (pe:persona-choices
                                        library :caller (if (equal (%key env) "operator")
                                                            :operator
                                                            :user)))))))
    (flet ((ids (user)
             (map 'list (lambda (p) (gethash "id" p))
                  (gethash "personas" (nth-value 1 (%json-call app :get "/assistant/personas" :user user))))))
      (is (equal '("writer") (ids "u1")))
      (is (equal '("writer" "auditor") (ids "operator")))
      (is (eql 404 (%call app :post "/assistant/p/auditor/api/conversations" :user "u1")))
      (is (eql 0 (car made)) "a user's request for an operator's persona made an agent")
      (is (equal '("hi" "echo: hi") (%texts (%say app "auditor" "operator" "hi"))))
      (is (eql 404 (%call app :post "/assistant/p/auditor/api/conversations" :user "u1"))
          "a user reached the operator's persona once it had an app")
      ;; An operator's persona authored while the app runs is offered to an operator and not to a
      ;; user, with no change to the assistant.
      (let ((authored (pe:author-persona library (%persona 'pe:persona-name "Ida Rowe"
                                                           'pe:persona-visibility :operator))))
        (is (equal '("writer") (ids "u1")))
        (is (equal (list "writer" "auditor" (pe:persona-id authored)) (ids "operator")))
        (is (eql 404 (%call app :post (format nil "/assistant/p/~A/api/conversations"
                                              (pe:persona-id authored))
                            :user "u1"))))
      (is (equal '("auditor") (cdr made)) "agents were made for ~S" (cdr made)))))

;;; --- the personas' conversations --------------------------------------------------------

(test each-persona-and-user-has-a-conversation-of-their-own
  (let* ((made (cons 0 nil))
         (app (as:assistant-app (%assistant :made made))))
    (is (equal '("hi" "echo: hi") (%texts (%say app "lead" "u1" "hi"))))
    (is (equal '("there" "echo: there") (%texts (%say app "editor" "u1" "there")))
        "the editor's conversation does not show the lead's")
    (is (equal '("third" "echo: third") (%texts (%say app "lead" "u2" "third")))
        "another user's conversation with the lead does not show the first user's")
    (is (equal '("hi" "echo: hi" "again" "echo: again") (%texts (%say app "lead" "u1" "again")))
        "the first user's conversation with the lead goes on")
    (is (eql 3 (car made)) "one agent per persona and user: ~S" made)))

(test a-path-that-is-not-an-offered-persona-is-404-and-makes-nothing
  (let* ((made (cons 0 nil))
         (app (as:assistant-app (%assistant :made made))))
    (dolist (path '("/assistant/p/nobody/api/conversations" "/assistant/p/bad%20id/api/conversations"
                    "/assistant/p/../api/conversations" "/assistant/p//api/conversations"
                    "/assistant/other" "/assistant"))
      (is (eql 404 (%call app :post path :user "u1")) "~A" path))
    (is (eql 0 (car made)))))

(test stop-ends-the-running-turn-as-cancelled
  (let ((app (as:assistant-app (%assistant))))
    (let* ((root "/assistant/p/lead/api/conversations")
           (id (gethash "id" (nth-value 1 (%json-call app :post root :user "u1")))))
      (is (eql 202 (%call app :post (format nil "~A/~A/messages" root id) :user "u1"
                          :json "{\"message\": \"wait\"}")))
      (is-true (await (lambda ()
                        (gethash "running" (or (nth-value 1 (%json-call app :get (format nil "~A/~A/events" root id)
                                                                    :query "after=0" :user "u1"))
                                               (make-hash-table)))))
               "the turn never started")
      (multiple-value-bind (status o)
          (%json-call app :post "/assistant/p/lead/api/cancel" :user "u1")
        (is (eql 200 status))
        (is (eq t (gethash "cancelled" o))))
      (let ((ended (await (lambda ()
                            (find "turn-ended"
                                  (gethash "items" (nth-value 1 (%json-call app :get (format nil "~A/~A/events" root id)
                                                                            :query "after=0" :user "u1")))
                                  :key (lambda (i) (gethash "kind" i)) :test #'equal)))))
        (is (equal "cancelled" (and ended (gethash "outcome" ended))))))))

(test a-write-from-another-site-is-refused-and-starts-no-turn
  (let ((app (as:assistant-app (%assistant))))
    (let* ((root "/assistant/p/lead/api/conversations")
           (id (gethash "id" (nth-value 1 (%json-call app :post root :user "u1"))))
           (events (format nil "~A/~A/events" root id)))
      (dolist (headers '((("sec-fetch-site" . "cross-site"))
                         (("origin" . "https://elsewhere.example") ("host" . "app.example"))))
        (is (eql 403 (%call app :post (format nil "~A/~A/messages" root id) :user "u1"
                            :json "{\"message\": \"hi\"}" :headers headers))
            "a message from another site was answered: ~S" headers)
        (is (eql 403 (%call app :post "/assistant/p/lead/api/cancel" :user "u1" :headers headers))
            "a cancel from another site was answered: ~S" headers))
      (sleep 0.2)
      (let ((update (nth-value 1 (%json-call app :get events :query "after=0" :user "u1"))))
        (is (equalp #() (gethash "items" update)) "a turn started: ~S" (gethash "items" update))
        (is (eq nil (gethash "running" update))))
      ;; The same message from the app's own page is answered.
      (is (eql 202 (%call app :post (format nil "~A/~A/messages" root id) :user "u1"
                          :json "{\"message\": \"hi\"}"
                          :headers '(("sec-fetch-site" . "same-origin"))))))))

;;; --- the status route -------------------------------------------------------------------

(test a-request-with-no-user-gets-403-and-starts-no-check
  (let* ((backend (make-instance '%fake-backend :state :ready))
         (app (as:assistant-app (%assistant :backend backend))))
    (is (eql 403 (%call app :get "/assistant/status" :query "check=1")))
    (is (eql 403 (%call app :get "/assistant/personas")))
    (is (eql 0 (%fake-calls backend)) "a request with no user started a check")
    (is (eql 200 (%call app :get "/assistant/status" :user "u1" :query "check=1")))
    (is (eql 1 (%fake-calls backend)))))

(test status-is-ready-with-nothing-recorded-and-no-backend
  (let ((app (as:assistant-app (%assistant))))
    (let ((o (%status app "u1" t)))
      (is (equal "ready" (gethash "state" o)))
      (is (eq 'null (gethash "resets_at" o))))))

(test a-signed-out-turn-is-recorded-for-that-user-only
  (let* ((a (%assistant))
         (app (as:assistant-app a)))
    (%say app "lead" "u1" "signed-out")
    (is (equal "logged-out" (gethash "state" (%status app "u1"))))
    (is (equal "ready" (gethash "state" (%status app "u2"))))
    (as:clear-backend-state a "u1")
    (is (equal "ready" (gethash "state" (%status app "u1"))))))

(test a-usage-limit-is-reported-with-its-reset-time-and-ends-at-it
  (let* ((now 1000)
         (app (as:assistant-app (%assistant :clock (lambda () now)))))
    (%say app "editor" "u1" "limit")
    (let ((o (%status app "u1")))
      (is (equal "usage-limit" (gethash "state" o)))
      (is (eql (- 4000 2208988800) (gethash "resets_at" o)) "resets_at is Unix time: ~S" (gethash "resets_at" o)))
    (setf now 4000)
    (is (equal "ready" (gethash "state" (%status app "u1"))))
    (%say app "editor" "u2" "limit-without-reset")
    (is (equal "ready" (gethash "state" (%status app "u2")))
        "a limit with no reset time is not recorded, because nothing could end it")))

(test the-status-body-has-the-state-and-reset-time-and-nothing-else
  (let* ((backend (make-instance '%fake-backend :state :logged-out))
         (app (as:assistant-app (%assistant :backend backend))))
    (multiple-value-bind (status headers body) (%call app :get "/assistant/status" :user "u1" :query "check=1")
      (declare (ignore headers))
      (is (eql 200 status))
      (let ((o (jzon:parse body)))
        (is (equal "logged-out" (gethash "state" o)))
        (is (eql 0 (hash-table-count (gethash "models" o))) "no turn has run")
        (is (equal '("models" "resets_at" "state")
                   (sort (loop for k being the hash-keys of o collect k) #'string<))))
      (is (null (search "example.com" body)) "the status's note reached the body: ~A" body)
      (is (null (search "9.9.9" body)) "the backend's version reached the body: ~A" body))))

(defun %models (app user)
  "The status route's \"models\" for USER, as a list of (persona backend model)."
  (sort (loop for id being the hash-keys of (gethash "models" (%status app user)) using (hash-value o)
              collect (list id (gethash "backend" o) (gethash "model" o)))
        #'string< :key #'first))

(defun %reporting (agent message locale)
  "A responder that reports a session as an agent backend does. MESSAGE is the model, \"none\" for a
backend that names none, or \"quiet\" for a turn that starts no session."
  (declare (ignore agent locale))
  (praxeon/event:emit :text-delta :text "so far")
  (unless (string= message "quiet")
    (praxeon/event:emit :backend-session :backend "some-cli" :session-id "sess-9"
                                         :model (if (string= message "none") nil message)))
  message)

(test the-status-says-what-model-each-persona-s-conversation-ran-on
  (let ((app (as:assistant-app (%assistant :responder #'%reporting :personas #'%personas-for)))
        (seen '()))
    (%say app "lead" "u1" "model-a")
    (is (equal '(("lead" "some-cli" "model-a")) (%models app "u1")))
    (%say app "editor" "u1" "vendor/model-b")
    (%say app "lead" "u1" "quiet")
    (is (equal '(("editor" "some-cli" "vendor/model-b") ("lead" "some-cli" "model-a"))
               (%models app "u1"))
        "a turn that starts no session changes nothing")
    (%say app "lead" "u1" "none")
    (is (equal '("lead" "some-cli" null) (second (%models app "u1"))))
    (is (equal '() (%models app "u2")) "another user's models are shown")
    (is (null (search "sess-9" (nth-value 2 (%call app :get "/assistant/status" :user "u1")))))
    ;; A model named by its file's path is named by the file.
    (dolist (case '(("/home/someone/models/m.gguf" "m.gguf") ("C:\\models\\m.gguf" "m.gguf")
                    ("~/m.gguf" "m.gguf") ("./m" "m") ("/" null)))
      (%say app "lead" "u3" (first case))
      (is (equal (second case) (third (first (%models app "u3")))) "~S gave ~S" case (%models app "u3")))
    ;; praxeon/web's own observer still gets every event.
    (let ((a (%assistant :responder #'%reporting)))
      (praxeon/event:with-observer ((lambda (e) (push (praxeon/event:event-type e) seen)))
        (funcall (as::%responder a) (actor:make-agent) "model-a" nil))
      (is (equal '(:backend-session :text-delta) seen)))))

(test a-persona-that-is-not-offered-has-no-model-in-the-status
  (let* ((offer-ops t)
         (app (as:assistant-app
               (%assistant :responder #'%reporting
                           :personas (lambda (env) (declare (ignore env))
                                       (if offer-ops (list* +operator-persona+ +personas+) +personas+))))))
    (%say app "ops" "u1" "model-a")
    (is (equal '(("ops" "some-cli" "model-a")) (%models app "u1")))
    (setf offer-ops nil)
    (is (equal '() (%models app "u1")))))

(test a-new-conversation-does-not-show-the-last-one-s-model
  (let* ((now 1000)
         (agents '())                   ; kept, so that no collection removes the old one's model
         (app (as:assistant-app
               (as:make-assistant :personas +personas+ :conversation-key #'%key
                                  :agent-for (lambda (id) (first (push (actor:make-agent :name id) agents)))
                                  :responder #'%reporting :clock (lambda () now)
                                  :web-options '(:conversation-idle-seconds 60)))))
    (%say app "lead" "u1" "model-a")
    (%say app "lead" "u2" "model-b")
    (incf now 100)
    (%json-call app :post "/assistant/p/lead/api/conversations" :user "u1")
    (is (= 3 (length agents)) "u1's conversation was not replaced")
    (is (equal '() (%models app "u1")))
    (is (equal '(("lead" "some-cli" "model-b")) (%models app "u2")))))

(test only-the-conversation-s-own-session-counts
  "A new session forgets what the last one ran on, and a session that one of the agent's tools starts
during a turn of praxeon's own agent loop is not the conversation's."
  (let* ((backend (%claude "text" (%record-file)))
         (a (%backend-assistant backend))
         (agent (actor:make-agent :name "lead")))
    (setf (gethash agent (as::%a-agents a)) (cons "u1" "lead")
          (gethash agent (as::%a-models a)) (cons "claude" "old"))
    (unwind-protect
         (progn (as::%open-session a agent (as::%make-session))
                (is (null (gethash agent (as::%a-models a)))))
      (as:close-backend-sessions a)))
  (let ((a (%assistant :responder nil :turns :agent)) (agent (actor:make-agent)))
    (funcall (as::%model-observer a agent) '(:type :backend-session :backend "cli" :model "m"))
    (is (null (gethash agent (as::%a-models a))))))

(test a-check-calls-the-backend-at-most-once-in-thirty-seconds
  (let* ((now 1000)
         (backend (make-instance '%fake-backend :state :not-installed))
         (app (as:assistant-app (%assistant :backend backend :clock (lambda () now)))))
    (is (equal "ready" (gethash "state" (%status app "u1"))) "without ?check=1 the backend is not asked")
    (is (eql 0 (%fake-calls backend)))
    (is (equal "not-installed" (gethash "state" (%status app "u1" t))))
    (is (eql 1 (%fake-calls backend)))
    (setf (%fake-state backend) :ready)
    (setf now 1029)
    (is (equal "not-installed" (gethash "state" (%status app "u2" t)))
        "inside thirty seconds a check gets the last check's state")
    (is (eql 1 (%fake-calls backend)))
    (setf now 1030)
    (is (equal "ready" (gethash "state" (%status app "u1" t))))
    (is (eql 2 (%fake-calls backend)))))

(test a-check-that-finds-the-backend-ready-forgets-a-recorded-sign-out
  (let* ((now 1000)
         (backend (make-instance '%fake-backend :state :ready))
         (app (as:assistant-app (%assistant :backend backend :clock (lambda () now)))))
    (%say app "lead" "u1" "signed-out")
    (is (equal "logged-out" (gethash "state" (%status app "u1"))))
    (setf now 1001)
    (is (equal "ready" (gethash "state" (%status app "u1" t))))
    (is (equal "ready" (gethash "state" (%status app "u1"))))))

(test a-ready-check-from-before-a-sign-out-does-not-forget-it
  (let* ((now 1000)
         (backend (make-instance '%fake-backend :state :ready))
         (app (as:assistant-app (%assistant :backend backend :clock (lambda () now)))))
    (is (equal "ready" (gethash "state" (%status app "u1" t))) "the check at 1000 is ready")
    (setf now 1005)
    (%say app "lead" "u1" "signed-out")
    (setf now 1010)
    (is (equal "logged-out" (gethash "state" (%status app "u1" t)))
        "the cached check from 1000 forgot a sign-out recorded at 1005")
    (is (eql 1 (%fake-calls backend)))
    (is (equal "logged-out" (gethash "state" (%status app "u1"))))
    ;; A check that starts after the sign-out and finds the backend ready forgets it.
    (setf now 1030)
    (is (equal "ready" (gethash "state" (%status app "u1" t))))
    (is (eql 2 (%fake-calls backend)))))

;;; A backend whose status call waits until RELEASED is set, or 3 seconds, then is :READY, as a
;;; CLI that hangs would wait.
(defclass %slow-backend (ab:agent-backend)
  ((released :initform nil :accessor %slow-released)
   (calls :initform 0 :accessor %slow-calls)))

(defmethod ab:backend-status ((b %slow-backend))
  (incf (%slow-calls b))
  (let ((deadline (+ (get-internal-real-time) (* 3 internal-time-units-per-second))))
    (loop until (or (%slow-released b) (> (get-internal-real-time) deadline))
          do (sleep 0.01)))
  (ab:make-status :ready))

(test a-check-that-hangs-answers-unknown-and-no-second-check-starts-while-it-runs
  (let* ((now 1000)
         (backend (make-instance '%slow-backend))
         (app (as:assistant-app (%assistant :backend backend :clock (lambda () now))))
         (as:*check-deadline-seconds* 0.3)
         (started (get-internal-real-time)))
    (is (equal "unknown" (gethash "state" (%status app "u1" t))))
    (is (< (- (get-internal-real-time) started) (* 2 internal-time-units-per-second))
        "the request waited for the check past its deadline")
    (is (eql 1 (%slow-calls backend)))
    ;; Past the thirty seconds, with the first check still running: no second check starts.
    (setf now 1040)
    (is (equal "unknown" (gethash "state" (%status app "u1" t))))
    (is (eql 1 (%slow-calls backend)) "a second check started while the first ran")
    (setf (%slow-released backend) t)
    ;; Once the first check has ended, the next request, past thirty seconds of it, starts
    ;; another, which is not held up.
    (is-true (await (lambda () (equal "ready" (gethash "state" (%status app "u1" t))))))
    (is (eql 2 (%slow-calls backend)))))

(test a-clock-that-goes-back-does-not-delay-the-next-check
  (let* ((now 1000)
         (backend (make-instance '%fake-backend :state :ready))
         (app (as:assistant-app (%assistant :backend backend :clock (lambda () now)))))
    (%status app "u1" t)
    (is (eql 1 (%fake-calls backend)))
    (setf now 900)
    (%status app "u1" t)
    (is (eql 2 (%fake-calls backend)) "a clock that went back held off the check")))

(test recorded-states-are-removed-after-the-idle-time
  (let* ((now 1000)
         (a (%assistant :clock (lambda () now)))
         (app (as:assistant-app a)))
    (%say app "lead" "u1" "signed-out")
    (is (eql 1 (hash-table-count (praxeon/assistant::%a-states a))))
    (setf now (+ 1000 1801))
    (%say app "lead" "u2" "signed-out")
    (is (eql 1 (hash-table-count (praxeon/assistant::%a-states a)))
        "u1's state, recorded more than the idle time ago, is still held")
    (is (equal "ready" (gethash "state" (%status app "u1"))))
    (is (equal "logged-out" (gethash "state" (%status app "u2"))))))

(test with-several-backends-any-ready-one-makes-the-assistant-ready
  (let* ((first (make-instance '%fake-backend :state :logged-out))
         (second (make-instance '%fake-backend :state :ready))
         (app (as:assistant-app (%assistant :backend (list first second)))))
    (is (equal "ready" (gethash "state" (%status app "u1" t))))
    (setf (%fake-state second) :unknown)
    (let ((app (as:assistant-app (%assistant :backend (list first second)))))
      (is (equal "logged-out" (gethash "state" (%status app "u1" t)))
          "with none ready, the first backend's state"))))

(defclass %failing-backend (ab:agent-backend) ())

(defmethod ab:backend-status ((b %failing-backend))
  (error "the backend could not be asked"))

(test a-backend-whose-status-signals-is-unknown
  (let* ((backend (make-instance '%failing-backend))
         (app (as:assistant-app (%assistant :backend backend))))
    (is (equal "unknown" (gethash "state" (%status app "u1" t))))))

;;; --- the app and its arguments ----------------------------------------------------------

(test wrap-assistant-sends-its-prefix-to-the-assistant-and-the-rest-to-the-host
  (let ((app (as:wrap-assistant (%assistant)
                                (lambda (env)
                                  (declare (ignore env))
                                  (list 200 '(:content-type "text/plain") (list "host"))))))
    (is (equal "host" (nth-value 2 (%call app :get "/"))))
    (is (equal "host" (nth-value 2 (%call app :get "/assistantx/personas"))))
    (is (eql 200 (%call app :get "/assistant/personas" :user "u1")))))

(test make-assistant-refuses-what-it-cannot-serve
  (flet ((refused (&rest keys)
           (handler-case (progn (apply #'%assistant keys) nil)
             (error () t))))
    (is-true (refused :prefix "assistant"))
    (is-true (refused :prefix "/assistant/"))
    (is-true (refused :personas '((:id "bad id" :name "X" :accent "#000000" :initials "X"))))
    (is-true (refused :personas '((:id "a" :name "X" :accent "red" :initials "X"))))
    (is-true (refused :personas '((:id "a" :name "X" :accent "#000000" :initials "X" :icon "pen"))))
    (is-true (refused :personas '((:id "a" :name "X" :accent "#000000" :initials "X")
                                  (:id "a" :name "Y" :accent "#000000" :initials "Y"))))
    (is-true (refused :backend "claude"))
    (is-true (refused :web-options '(:surface :ui)))
    (is-false (refused :web-options '(:conversation-idle-seconds 60)))))

;;; --- turns on an agent backend, from the setting alone (#1546) -----------------------------

(defun %claude (mode record &key (auth :subscription))
  "A Claude backend that runs tests/fake-claude.lisp in MODE in place of the CLI, recording to
RECORD, with this image's SBCL."
  (apply #'cb:make-claude-backend
         :command (list (namestring sb-ext:*runtime-pathname*)
                        "--core" (namestring sb-ext:*core-pathname*)
                        "--script" (namestring (asdf:system-relative-pathname
                                                :praxeon "tests/fake-claude.lisp"))
                        (namestring (merge-pathnames "setup.lisp"
                                                     (symbol-value (find-symbol "*QUICKLISP-HOME*" "QL"))))
                        mode (namestring record))
         :auth auth
         (if (eq auth :api-key) (list :api-key "sk-test-key") '())))

(defun %record-file ()
  (merge-pathnames (format nil "praxeon-assistant-claude-~36R.log"
                           (random (expt 36 10) (make-random-state t)))
                   (uiop:temporary-directory)))

(defun %lines (record) (and (probe-file record) (uiop:read-file-lines record)))

(defun %backend-assistant (backend &rest keys)
  "An assistant whose personas' turns run on BACKEND: no responder, and nothing else to say so.
KEYS go to MAKE-ASSISTANT as well."
  (apply #'as:make-assistant :personas +personas+
                     :agent-for (lambda (id)
                                  (actor:make-agent :name id
                                                    :system-prompt (format nil "You are the ~A." id)))
                     :conversation-key #'%key
                     :backend backend keys))

(defun %post-message (app persona user text)
  "Create USER's conversation with PERSONA and send TEXT. Returns the events path and the cursor
just past the message."
  (let* ((root (format nil "/assistant/p/~A/api/conversations" persona))
         (id (gethash "id" (nth-value 1 (%json-call app :post root :user user)))))
    (values (format nil "~A/~A/events" root id)
            (%send app (format nil "~A/~A/messages" root id) user text))))

(defun %send (app messages-path user text)
  (multiple-value-bind (s o)
      (%json-call app :post messages-path :user user
                  :json (jzon:stringify (let ((h (make-hash-table :test 'equal)))
                                          (setf (gethash "message" h) text) h)))
    (assert (eql 202 s) () "the message was answered ~S" s)
    (gethash "cursor" o)))

(defun %turn-end (app events user cursor &key (timeout 60))
  "Poll EVENTS from CURSOR until the turn ends. Returns the turn-ended item and every draft seen
while the turn was running."
  (let ((drafts '()) (ended nil))
    (await (lambda ()
             (let ((u (nth-value 1 (%json-call app :get events :user user
                                                         :query (format nil "after=~A" cursor)))))
               (when u
                 (let ((d (gethash "draft" u)))
                   (when (and (stringp d) (gethash "running" u)) (pushnew d drafts :test #'equal)))
                 (setf ended (find "turn-ended" (gethash "items" u)
                                   :key (lambda (i) (gethash "kind" i)) :test #'equal)))))
           :timeout timeout :interval 0.05)
    (values ended (reverse drafts))))

(test a-persona-s-turns-run-on-the-claude-cli-from-the-backend-setting-alone
  "#1546: with :BACKEND and no :RESPONDER, a persona's turns run on a Claude Code CLI session on
the user's subscription. The text the CLI writes is shown as a draft on the events route while
the turn runs, the reply is the CLI's answer, the session is given the persona's system prompt,
and a second turn goes to the same session."
  (let* ((record (%record-file))
         (a (%backend-assistant (%claude "slow-text" record)))
         (app (as:assistant-app a)))
    (unwind-protect
         (multiple-value-bind (events cursor) (%post-message app "lead" "u1" "hello")
           (multiple-value-bind (ended drafts) (%turn-end app events "u1" cursor)
             (is (equal "ok" (and ended (gethash "outcome" ended))) "the turn ended ~S"
                 (and ended (gethash "outcome" ended)))
             (is (member "Drafting" drafts :test #'equal)
                 "the CLI's text delta was not shown while the turn ran: ~S" drafts))
           (let ((texts (%texts (nth-value 1 (%json-call app :get events :query "after=0" :user "u1")))))
             (is (equal '("hello" "slow answer 1: hello") texts) "~S" texts))
           (let ((args (loop for l in (%lines record)
                             when (uiop:string-prefix-p "arg " l) collect (subseq l 4))))
             (is (equal "You are the lead." (second (member "--system-prompt" args :test #'equal)))
                 "the session's arguments: ~S" args)
             (is (member "--disable-slash-commands" args :test #'equal)))
           (is (equal "ready" (gethash "state" (%status app "u1" t))))
           ;; What it ran on, for this user and persona only (#1612).
           (is (equal '(("lead" "claude" "claude-haiku-5-5")) (%models app "u1")))
           (is (equal '() (%models app "u2")))
           ;; The second turn is the same process's second turn, not a new process's first.
           (let ((cursor (%send app (substitute-events events) "u1" "again")))
             (%turn-end app events "u1" cursor)
             (is (member "turn 2" (%lines record) :test #'equal) "~S" (%lines record))
             (is (= 1 (count "args" (%lines record) :test #'equal))
                 "one CLI session was started, not ~D" (count "args" (%lines record) :test #'equal))))
      (is (= 1 (as:close-backend-sessions a)))
      (is (equal "eof" (car (last (%lines record)))) "the session's CLI was not ended")
      (ignore-errors (delete-file record)))))

(defun substitute-events (events)
  "The messages path of the conversation whose events path is EVENTS."
  (concatenate 'string (subseq events 0 (- (length events) (length "events"))) "messages"))

#-win32
(test while-offline-no-cli-runs-a-turn-and-the-status-says-offline
  "A turn asked for while PRAXEON_OFFLINE is on is refused, and the status route says \"offline\", with
a check and without one, not \"ready\" (#1459). Once the setting is off, a later check forgets it. The
session was open before the setting was turned on, and the stand-in records no second turn."
  (let* ((now 1000)
         (record (%record-file))
         (before (uiop:getenv "PRAXEON_OFFLINE"))
         (a (%backend-assistant (%claude "ok" record :auth :api-key) :clock (lambda () now)))
         (app (as:assistant-app a)))
    (flet ((turns () (count-if (lambda (line) (uiop:string-prefix-p "turn" line))
                               (uiop:read-file-lines record)))
           (state (&optional check) (gethash "state" (%status app "u1" check))))
      (unwind-protect
           (progn
             (%say app "lead" "u1" "hello")
             (is (eql 1 (turns)) "control: the CLI ran a turn")
             (uiop:symbol-call :sb-posix :setenv "PRAXEON_OFFLINE" "1" 1)
             (is (equal "offline" (state)) "before any turn was refused, and with no check")
             (%say app "lead" "u1" "again")
             (is (eql 1 (turns)) "no turn reached the CLI")
             (is (equal "offline" (state)))
             (setf now 1100)
             (is (equal "offline" (state t)))
             (%say app "editor" "u1" "a new session")
             (is (eql 1 (turns)))
             (uiop:symbol-call :sb-posix :setenv "PRAXEON_OFFLINE" "0" 1)
             (setf now 1200)
             (is (equal "ready" (state t)))
             (is (equal "ready" (state))))
        (if before
            (uiop:symbol-call :sb-posix :setenv "PRAXEON_OFFLINE" before 1)
            (uiop:symbol-call :sb-posix :unsetenv "PRAXEON_OFFLINE"))
        (as:close-backend-sessions a)
        (ignore-errors (delete-file record))))))

(test a-signed-out-cli-makes-the-status-logged-out-for-that-user
  "#1546: a turn refused because the CLI is not signed in makes the status route say
\"logged-out\" for that user only. The CLI here runs on an API key and the turn is refused, so a
status check finds the backend ready: another user's \"ready\" then comes from a check that ran,
while the first user's recorded state is still \"logged-out\". A subscription that is not signed
in fails the same way before any session opens."
  ;; One fixed time for every record, so that the result does not depend on whether u1's state
  ;; and u2's check land in the same second.
  (let* ((record (%record-file))
         (a (%backend-assistant (%claude "logged-out" record :auth :api-key)
                                :clock (constantly 3900000000)))
         (app (as:assistant-app a)))
    (unwind-protect
         (multiple-value-bind (events cursor) (%post-message app "lead" "u1" "hello")
           (let ((ended (%turn-end app events "u1" cursor)))
             (is (equal "error" (and ended (gethash "outcome" ended)))))
           (is (equal "logged-out" (gethash "state" (%status app "u1"))))
           (is (equal "ready" (gethash "state" (%status app "u2" t)))
               "u2's status, from a check that ran"))
      (as:close-backend-sessions a)
      (ignore-errors (delete-file record))))
  (let* ((record (%record-file))
         (a (%backend-assistant (%claude "logged-out" record)))
         (app (as:assistant-app a)))
    (unwind-protect
         (multiple-value-bind (events cursor) (%post-message app "lead" "u1" "hello")
           (%turn-end app events "u1" cursor)
           (is (equal "logged-out" (gethash "state" (%status app "u1"))))
           (is (not (member "args" (%lines record) :test #'equal))
               "a session was started on a subscription that is not signed in"))
      (as:close-backend-sessions a)
      (ignore-errors (delete-file record)))))

(test a-usage-limit-from-the-cli-is-reported-with-its-reset-time
  "#1546: when the CLI reports a usage limit, the status route says \"usage-limit\" with the reset
time the CLI gave, as Unix time."
  (let* ((record (%record-file))
         (a (%backend-assistant (%claude "limit" record :auth :api-key)))
         (app (as:assistant-app a)))
    (unwind-protect
         (multiple-value-bind (events cursor) (%post-message app "editor" "u1" "hello")
           (%turn-end app events "u1" cursor)
           (let ((o (%status app "u1")))
             (is (equal "usage-limit" (gethash "state" o)) "~S" (gethash "state" o))
             (is (eql 1800000000 (gethash "resets_at" o)) "~S" (gethash "resets_at" o))))
      (as:close-backend-sessions a)
      (ignore-errors (delete-file record)))))

(test who-runs-a-turn-follows-turns-and-refuses-what-cannot-work
  "#1546: :TURNS :BACKEND needs a backend and no responder, and :SESSION-OPTIONS takes only the
open-session options an app may set."
  (let ((backend (%claude "ok" (%record-file))))
    ;; make-assistant itself, not %ASSISTANT, whose own :RESPONDER comes before the caller's
    ;; keys and so would win over :RESPONDER NIL.
    (flet ((make (&rest keys)
             (apply #'as:make-assistant :personas +personas+ :agent-for #'actor:make-agent
                    :conversation-key #'%key keys)))
      (signals error (make :turns :backend))
      (signals error (make :backend backend :turns :backend :responder #'%echo))
      (signals error (make :turns :sometimes))
      (signals error (make :backend backend :max-sessions 0))
      (signals error (make :backend backend :turn-seconds -1))
      (finishes (make :backend backend :turns :backend :max-sessions nil :turn-seconds nil)))
    (signals error (as:make-assistant :personas +personas+ :agent-for #'actor:make-agent
                                      :conversation-key #'%key :backend backend
                                      :session-options '(:system-prompt "x")))
    (finishes (as:make-assistant :personas +personas+ :agent-for #'actor:make-agent
                                 :conversation-key #'%key :backend backend
                                 :session-options '(:model "sonnet")))
    ;; With a responder, turns stay the responder's, as before #1546.
    (let ((app (as:assistant-app (%assistant :backend backend))))
      (is (equal '("hi" "echo: hi") (%texts (%say app "lead" "u1" "hi")))))))

(test a-persona-s-own-stages-check-the-replies-of-the-claude-cli
  "#1667: the agent's own stages run around a turn on a backend session, and no draft is shown when one
of them may change the reply. The CLI gets the message as an enter stage left it, and none at all when the
stage halts the turn."
  (flet ((ask (&rest stages)
           (let* ((record (%record-file))
                  (a (as:make-assistant
                      :personas +personas+ :conversation-key #'%key
                      :agent-for (lambda (id) (actor:make-agent :name id :system-prompt "s" :stages stages))
                      :backend (%claude "slow-text" record)))
                  (app (as:assistant-app a)))
             (unwind-protect
                  (multiple-value-bind (events cursor) (%post-message app "lead" "u1" "hello")
                    (multiple-value-bind (ended drafts) (%turn-end app events "u1" cursor)
                      (list (gethash "outcome" ended) (gethash "message" ended) drafts
                            (rest (%texts (nth-value 1 (%json-call app :get events :query "after=0" :user "u1"))))
                            (count-if (lambda (l) (uiop:string-prefix-p "turn " l)) (%lines record)))))
               (as:close-backend-sessions a)
               (ignore-errors (delete-file record))))))
    (is (equal '("ok" nil ("Drafting") ("slow answer 1: hello") 1) (ask)) "control")
    (is (equal '("ok" nil () ("SLOW ANSWER 1: HELLO") 1)
               (ask (turn:leave-stage "up" (lambda (tn) (turn:with-reply tn (string-upcase (turn:turn-reply tn))))))))
    (is (equal '("halted" "not that" () () 1)
               (ask (turn:leave-stage "no" (lambda (tn) (turn:halt-with tn "not that"))))))
    (is (equal '("halted" "not now" () () 0)
               (ask (turn:guard-stage "closed" (lambda (tn) (turn:halt-with tn "not now"))))))
    (destructuring-bind (outcome message drafts texts turns)
        (ask (turn:leave-stage "broken" (lambda (tn) (error "cannot judge ~A" (turn:turn-reply tn)))))
      (is (equal '("error" () () 1) (list outcome drafts texts turns)))
      (is (null (search "slow answer" message)) "~S" message))))

;;; --- what the review of #1578 asked for ---------------------------------------------------

(defun %count-line (line record) (count line (%lines record) :test #'equal))

(defun %one-turn (app persona user text)
  "Send TEXT in a new conversation of USER's with PERSONA and wait for the turn to end. Returns
the turn-ended item and the conversation's texts."
  (multiple-value-bind (events cursor) (%post-message app persona user text)
    (values (%turn-end app events user cursor)
            (%texts (nth-value 1 (%json-call app :get events :query "after=0" :user user))))))

(defun %stop-while-drafting (app events user)
  "Post Stop for USER's turn with \"lead\" once its draft is there. Returns the answer's member."
  (is-true (await (lambda ()
                    (stringp (gethash "draft" (or (nth-value 1 (%json-call app :get events :user user
                                                                                :query "after=0"))
                                                  (make-hash-table)))))
                  :timeout 30)
           "no draft was shown")
  (gethash "cancelled" (nth-value 1 (%json-call app :post "/assistant/p/lead/api/cancel" :user user))))

(test stop-ends-a-cli-s-turn-and-keeps-the-conversation
  "#1562: Stop interrupts the turn in the CLI. The next message goes to the same process, as its
second message, so the persona still has the conversation."
  (let* ((record (%record-file))
         (a (%backend-assistant (%claude "long-turn" record :auth :api-key)))
         (app (as:assistant-app a)))
    (unwind-protect
         (multiple-value-bind (events cursor) (%post-message app "lead" "u1" "a long one")
           (is (eq t (%stop-while-drafting app events "u1")))
           (is (equal "cancelled" (gethash "outcome" (%turn-end app events "u1" cursor))))
           (is (member "interrupt" (%lines record) :test #'equal))
           (is (equal "ok" (gethash "outcome"
                                    (%turn-end app events "u1"
                                               (%send app (substitute-events events) "u1" "next")))))
           (is (member "answer 2: next" (%texts (nth-value 1 (%json-call app :get events :query "after=0" :user "u1")))
                       :test #'equal))
           (is (eql 1 (count "args" (%lines record) :test #'equal)) "a second CLI was started"))
      (as:close-backend-sessions a)
      (ignore-errors (delete-file record)))))

(test stop-ends-a-turn-of-a-backend-that-cannot-keep-its-session-and-closes-it
  "#1562: the backend says nothing of SESSION-OPEN-P, so its session is closed and the next message
opens another."
  (let* ((b (make-instance '%asking-backend))
         (a (%backend-assistant b))
         (app (as:assistant-app a)))
    (unwind-protect
         (multiple-value-bind (events cursor) (%post-message app "lead" "u1" "wait")
           (is-true (await (lambda () (%asking-sessions b))))
           (sleep 0.3)
           (%json-call app :post "/assistant/p/lead/api/cancel" :user "u1")
           (is (equal "cancelled" (gethash "outcome" (%turn-end app events "u1" cursor :timeout 20))))
           (is (%asking-closed (first (%asking-sessions b)))))
      (as:close-backend-sessions a))))

(test a-stop-while-the-session-opens-sends-no-message
  "#1562: the turn is stopped once the session is open."
  (let* ((b (make-instance '%slow-open-backend))
         (a (%backend-assistant b))
         (app (as:assistant-app a)))
    (unwind-protect
         (multiple-value-bind (events cursor) (%post-message app "lead" "u1" "hello")
           (is (sb-thread:wait-on-semaphore (%entered b) :timeout 10))
           (%json-call app :post "/assistant/p/lead/api/cancel" :user "u1")
           (sb-thread:signal-semaphore (%gate b))
           (is (equal "cancelled" (gethash "outcome" (%turn-end app events "u1" cursor))))
           (is (eql 0 (%turns b))))
      (as:close-backend-sessions a))))

(test a-turn-past-its-deadline-closes-a-session-that-could-go-on
  "#1562: only a Stop keeps the session. The reaper also cancels with an interrupt."
  (let* ((record (%record-file))
         (a (%backend-assistant (%claude "long-turn" record :auth :api-key) :turn-seconds 2))
         (app (as:assistant-app a)))
    (unwind-protect
         (multiple-value-bind (events cursor) (%post-message app "lead" "u1" "a long one")
           (is (equal "error" (gethash "outcome" (%turn-end app events "u1" cursor))))
           (is (member "interrupt" (%lines record) :test #'equal))
           (is-true (await (lambda () (member "eof" (%lines record) :test #'equal)) :timeout 20)))
      (as:close-backend-sessions a)
      (ignore-errors (delete-file record)))))

(test a-turn-after-a-failed-one-opens-a-fresh-session-without-resume
  "#1578: the CLI keeps no transcript, so after a turn fails the next turn opens a new session
that does not ask to resume. The stand-in refuses any --resume, as the CLI refuses an id it has
no transcript for."
  (let* ((record (%record-file))
         (a (%backend-assistant (%claude "fail-once" record)))
         (app (as:assistant-app a)))
    (unwind-protect
         (multiple-value-bind (events cursor) (%post-message app "lead" "u1" "hello")
           (is (equal "error" (gethash "outcome" (%turn-end app events "u1" cursor))))
           (let ((ended (%turn-end app events "u1" (%send app (substitute-events events) "u1" "again"))))
             (is (equal "ok" (and ended (gethash "outcome" ended)))))
           (is (= 2 (%count-line "args" record)) "~S" (%lines record))
           (is (zerop (%count-line "arg --resume" record)))
           (is (zerop (%count-line "resume-refused" record))))
      (as:close-backend-sessions a)
      (ignore-errors (delete-file record)))))

(test an-idle-session-is-closed-with-no-request-and-the-next-turn-opens-a-fresh-one
  "#1578: the reaper closes a session idle for the conversations' idle time without waiting for
anyone's next request, and the next turn opens a new session without --resume."
  (let* ((now 100000)
         (record (%record-file))
         (a (as:make-assistant :personas +personas+
                               :agent-for (lambda (id) (actor:make-agent :name id))
                               :conversation-key #'%key
                               :backend (%claude "subscription" record)
                               :web-options '(:conversation-idle-seconds 60)
                               :clock (lambda () now)))
         (app (as:assistant-app a)))
    (unwind-protect
         (progn
           (is (equal "ok" (gethash "outcome" (%one-turn app "lead" "u1" "hello"))))
           (setf now (+ now 61))
           (is (await (lambda () (= 1 (%count-line "eof" record))) :timeout 5)
               "the idle session's CLI was not ended: ~S" (%lines record))
           (is (equal "ok" (gethash "outcome" (%one-turn app "lead" "u1" "again"))))
           (is (= 2 (%count-line "args" record)))
           (is (zerop (%count-line "arg --resume" record))))
      (as:close-backend-sessions a)
      (ignore-errors (delete-file record)))))

(test max-sessions-closes-the-longest-idle-session-and-refuses-when-all-are-busy
  "#1578: with :MAX-SESSIONS 1, a second user's turn takes the place of the first user's idle
session; while the one session is running a turn, another user's turn fails."
  (let* ((record (%record-file))
         (a (as:make-assistant :personas +personas+ :agent-for (lambda (id) (actor:make-agent :name id))
                               :conversation-key #'%key :backend (%claude "subscription" record)
                               :max-sessions 1))
         (app (as:assistant-app a)))
    (unwind-protect
         (progn
           (is (equal "ok" (gethash "outcome" (%one-turn app "lead" "u1" "one"))))
           (is (equal "ok" (gethash "outcome" (%one-turn app "lead" "u2" "two"))))
           (is (= 2 (%count-line "args" record)))
           (is (await (lambda () (= 1 (%count-line "eof" record))) :timeout 5)
               "u1's session was not closed to make room: ~S" (%lines record)))
      (as:close-backend-sessions a)
      (ignore-errors (delete-file record))))
  (let* ((record (%record-file))
         (a (as:make-assistant :personas +personas+ :agent-for (lambda (id) (actor:make-agent :name id))
                               :conversation-key #'%key :backend (%claude "slow-text" record)
                               :max-sessions 1))
         (app (as:assistant-app a)))
    (unwind-protect
         (multiple-value-bind (events cursor) (%post-message app "lead" "u1" "slow")
           (is (await (lambda () (member "turn 1" (%lines record) :test #'equal)) :timeout 20))
           (is (equal "error" (gethash "outcome" (%one-turn app "lead" "u2" "refused"))))
           (is (equal "ok" (gethash "outcome" (%turn-end app events "u1" cursor))))
           (is (= 1 (%count-line "args" record))))
      (as:close-backend-sessions a)
      (ignore-errors (delete-file record)))))

(test a-turn-past-turn-seconds-is-stopped-and-the-status-is-unknown
  "#1578: a turn that runs longer than :TURN-SECONDS has its session stopped, ends with an error,
and the status route says \"unknown\" for that user."
  (let* ((record (%record-file))
         (a (as:make-assistant :personas +personas+ :agent-for (lambda (id) (actor:make-agent :name id))
                               :conversation-key #'%key
                               :backend (%claude "hang" record :auth :api-key)
                               :turn-seconds 1))
         (app (as:assistant-app a))
         (start (get-internal-real-time)))
    (unwind-protect
         (let ((ended (%one-turn app "lead" "u1" "hello"))
               (seconds (/ (- (get-internal-real-time) start) internal-time-units-per-second)))
           (is (equal "error" (and ended (gethash "outcome" ended))))
           (is (< seconds 30) "the turn took ~,1F seconds" seconds)
           (is (equal "unknown" (gethash "state" (%status app "u1"))))
           (is (equal "ready" (gethash "state" (%status app "u2")))))
      (as:close-backend-sessions a)
      (ignore-errors (delete-file record)))))

(test opening-a-session-uses-the-status-check-kept-for-check-seconds
  "#1578: a status check made just before is used to choose the backend, rather than starting
the CLI's status programs again."
  (let* ((record (%record-file))
         (a (%backend-assistant (%claude "subscription" record)))
         (app (as:assistant-app a)))
    (unwind-protect
         (progn
           (is (equal "ready" (gethash "state" (%status app "u1" t))))
           (is (= 1 (%count-line "version" record)))
           (is (equal "ok" (gethash "outcome" (%one-turn app "lead" "u1" "hello"))))
           (is (= 1 (%count-line "version" record)) "--version ran ~D times"
               (%count-line "version" record)))
      (as:close-backend-sessions a)
      (ignore-errors (delete-file record)))))

(test a-turn-that-is-interrupted-closes-its-session
  "#1578: a turn left by a non-local exit, not an error, still closes its session, so the next
turn does not read the old turn's answer."
  (let* ((record (%record-file))
         (a (%backend-assistant (%claude "slow-text" record)))
         (agent (actor:make-agent :name "lead"))
         (thread (sb-thread:make-thread
                  (lambda ()
                    (aion/dynamic:unblock-interrupts)
                    ;; An error is returned, not left to the debugger, which would stop the
                    ;; run instead of failing the test.
                    (handler-case (catch 'stop (as::%backend-turn a agent "hello"))
                      (error (e) e))))))
    (unwind-protect
         (progn
           (is (await (lambda () (member "turn 1" (%lines record) :test #'equal)) :timeout 20))
           (sb-thread:interrupt-thread thread (lambda () (throw 'stop :stopped)))
           (let ((outcome (sb-thread:join-thread thread :default :timeout :timeout 10)))
             (is (eq :stopped outcome) "the turn's thread returned ~A" outcome))
           (let ((s (gethash agent (as::%a-sessions a))))
             (is (and s (null (as::%session-session s))) "the session was kept")
             (is (and s (null (as::%session-turn-started s))))))
      (as:close-backend-sessions a)
      (ignore-errors (delete-file record)))))

;;; A backend whose OPEN-SESSION waits for GATE, and whose sessions record that they were closed.
(defclass %slow-open-backend (ab:agent-backend)
  ((entered :initform (sb-thread:make-semaphore) :reader %entered)
   (gate :initform (sb-thread:make-semaphore) :reader %gate)
   (closed :initform 0 :accessor %closed)
   (turns :initform 0 :accessor %turns)))
(defclass %stub-session () ((backend :initarg :backend :reader %stub-backend)))
(defmethod ab:backend-status ((b %slow-open-backend)) (ab:make-status :ready))
(defmethod ab:open-session ((b %slow-open-backend) &key &allow-other-keys)
  (sb-thread:signal-semaphore (%entered b))
  (sb-thread:wait-on-semaphore (%gate b))
  (make-instance '%stub-session :backend b))
(defmethod ab:close-session ((s %stub-session)) (incf (%closed (%stub-backend s))) s)
(defmethod ab:send-turn ((s %stub-session) text)
  (incf (%turns (%stub-backend s)))
  (ab:make-turn-result :text text))

(test close-backend-sessions-during-an-open-closes-the-new-session
  "#1578: a session that finishes opening after CLOSE-BACKEND-SESSIONS ran is closed, not kept,
and the turn fails."
  (let* ((b (make-instance '%slow-open-backend))
         (a (as:make-assistant :personas +personas+ :agent-for (lambda (id) (actor:make-agent :name id))
                               :conversation-key #'%key :backend b))
         (agent (actor:make-agent :name "lead"))
         (thread (sb-thread:make-thread
                  (lambda ()
                    (aion/dynamic:unblock-interrupts)
                    (handler-case (as::%backend-turn a agent "hello")
                      (error () :failed))))))
    (is (sb-thread:wait-on-semaphore (%entered b) :timeout 10))
    (is (= 0 (as:close-backend-sessions a)))
    (sb-thread:signal-semaphore (%gate b))
    (is (eq :failed (sb-thread:join-thread thread :default :timeout :timeout 10)))
    (is (= 0 (%turns b)) "a turn ran on the session opened after the close")
    (is (= 1 (%closed b)) "the session opened after the close was not closed")
    (is (null (as::%session-session (gethash agent (as::%a-sessions a)))))))

;;; --- what the second review of #1578 asked for --------------------------------------------

;;; A backend whose first CLOSE-SESSION does not return until RELEASE is signalled, and whose
;;; SEND-TURN answers "quick" at once and otherwise waits until the turn is cancelled.
(defclass %stuck-backend (ab:agent-backend)
  ((release :initform (sb-thread:make-semaphore) :reader %release)
   (closes :initform 0 :accessor %closes)
   (lock :initform (sb-thread:make-mutex) :reader %stuck-lock)))
(defclass %stuck-session ()
  ((backend :initarg :backend :reader %stuck-backend)
   (cancelled :initform (sb-thread:make-semaphore) :reader %cancelled)))
(defmethod ab:backend-status ((b %stuck-backend)) (ab:make-status :ready))
(defmethod ab:open-session ((b %stuck-backend) &key &allow-other-keys)
  (make-instance '%stuck-session :backend b))
(defmethod ab:send-turn ((s %stuck-session) text)
  (if (equal text "quick")
      (ab:make-turn-result :text "done")
      (progn (sb-thread:wait-on-semaphore (%cancelled s) :timeout 60)
             (error 'ab:backend-turn-failed :backend "stuck" :detail "cancelled" :reason :cancelled))))
(defmethod ab:cancel-session-turn ((s %stuck-session))
  (sb-thread:signal-semaphore (%cancelled s) 10)
  s)
(defmethod ab:close-session ((s %stuck-session))
  (let* ((b (%stuck-backend s))
         (n (sb-thread:with-mutex ((%stuck-lock b)) (incf (%closes b)))))
    (when (= n 1) (sb-thread:wait-on-semaphore (%release b) :timeout 120)))
  s)

(defun %stuck-assistant (backend &rest keys)
  (apply #'as:make-assistant :personas +personas+
         :agent-for (lambda (id) (actor:make-agent :name id))
         :conversation-key #'%key :backend backend keys))

(test a-close-that-does-not-return-does-not-stop-turn-deadlines-for-other-users
  "#1578: u1's idle session is closed by a backend that does not return from CLOSE-SESSION.
u2's turn, which runs past :TURN-SECONDS, is still stopped, because each close runs on a thread
of its own rather than on the reaper. u2's turn is already running when u1 goes idle, so the
reaper still holds a conversation and no second reaper is started; and its deadline, 3 seconds,
falls after u1's close has begun."
  (let* ((now 100000)
         (b (make-instance '%stuck-backend))
         (a (%stuck-assistant b :turn-seconds 3 :clock (lambda () now)
                                :web-options '(:conversation-idle-seconds 60)))
         (app (as:assistant-app a)))
    (unwind-protect
         (progn
           (is (equal "ok" (gethash "outcome" (%one-turn app "lead" "u1" "quick"))))
           (multiple-value-bind (events cursor) (%post-message app "lead" "u2" "slow")
             (setf now (+ now 61))
             (is (await (lambda () (= 1 (%closes b))) :timeout 10) "u1's session was not closed")
             (let ((reaper (as::%a-reaper a)))
               (let ((ended (%turn-end app events "u2" cursor :timeout 20)))
                 (is (equal "error" (and ended (gethash "outcome" ended)))
                     "u2's turn was not stopped at its deadline"))
               (is (eq reaper (as::%a-reaper a)) "a second reaper was started"))))
      (sb-thread:signal-semaphore (%release b) 10)
      (as:close-backend-sessions a))))

(test an-error-that-classify-error-maps-is-recorded-when-there-is-no-room
  "#1578: TOO-MANY-SESSIONS is signalled after the assistant's lock is released, so a
:CLASSIFY-ERROR that maps it to a state can be recorded; signalled inside the lock, recording it
took the lock again and failed."
  (let* ((b (make-instance '%stuck-backend))
         (a (%stuck-assistant b :max-sessions 1 :classify-error (constantly :unknown)))
         (app (as:assistant-app a)))
    (unwind-protect
         (multiple-value-bind (events cursor) (%post-message app "lead" "u1" "slow")
           (declare (ignore events cursor))
           (is (await (lambda ()
                        (sb-thread:with-mutex ((as::%a-lock a))
                          (loop for s being the hash-values of (as::%a-sessions a)
                                thereis (as::%session-session s))))
                      :timeout 10)
               "u1's session did not open")
           (is (equal "error" (gethash "outcome" (%one-turn app "lead" "u2" "refused"))))
           (is (equal "unknown" (gethash "state" (%status app "u2")))))
      (sb-thread:signal-semaphore (%release b) 10)
      (as:close-backend-sessions a))))

(test an-error-that-classify-error-maps-is-recorded-after-the-sessions-are-closed
  "#1578: the error for a turn after CLOSE-BACKEND-SESSIONS is signalled after the lock is
released, so a :CLASSIFY-ERROR that maps it to a state can be recorded."
  (let* ((b (make-instance '%stuck-backend))
         (a (%stuck-assistant b :classify-error (constantly :unknown)))
         (app (as:assistant-app a)))
    (sb-thread:signal-semaphore (%release b) 10)
    (as:close-backend-sessions a)
    (is (equal "error" (gethash "outcome" (%one-turn app "lead" "u1" "quick"))))
    (is (equal "unknown" (gethash "state" (%status app "u1"))))))

(test close-backend-sessions-stops-the-reaper
  "#1578: the reaper holds a conversation for the idle time after its last turn, so without being
stopped it would keep running for up to 30 minutes after CLOSE-BACKEND-SESSIONS."
  (let* ((b (make-instance '%stuck-backend))
         (a (%stuck-assistant b))
         (app (as:assistant-app a)))
    (sb-thread:signal-semaphore (%release b) 10)
    (is (equal "ok" (gethash "outcome" (%one-turn app "lead" "u1" "quick"))))
    (let ((reaper (as::%a-reaper a)))
      (is (and reaper (sb-thread:thread-alive-p reaper)))
      (as:close-backend-sessions a)
      (is (null (as::%a-reaper a)))
      (is (and reaper (not (sb-thread:thread-alive-p reaper))) "the reaper is still running"))))

;;; --- moving from the first backend needs that user's consent (#1544) --------------------------

(defclass %listed-backend (ab:agent-backend)
  ((state :initarg :state :initform :ready :accessor %listed-state)
   (vendor :initarg :vendor :reader ab:backend-vendor)
   (billed :initarg :billed :initform nil :reader ab:backend-billed-p)
   (turns :initform '() :accessor %listed-turns))
  (:documentation "A backend with a given state, vendor and billing that answers each turn with its
name and keeps the texts it was sent."))
(defclass %listed-session () ((backend :initarg :backend :reader %listed-backend-of)))
(defmethod ab:backend-status ((b %listed-backend)) (ab:make-status (%listed-state b)))
(defmethod ab:open-session ((b %listed-backend) &key &allow-other-keys)
  (make-instance '%listed-session :backend b))
(defmethod ab:close-session ((s %listed-session)) s)
(defmethod ab:send-turn ((s %listed-session) text)
  (let ((b (%listed-backend-of s)))
    (push text (%listed-turns b))
    (when (search "FAIL" text)
      (error 'ab:backend-turn-failed :backend (ab:backend-name b) :detail "failed" :reason :error))
    (ab:make-turn-result :text (ab:backend-name b))))

(defun %listed (name vendor &rest options)
  (apply #'make-instance '%listed-backend :name name :vendor vendor options))

(defun %outcome (app user text)
  "Run a turn for USER and return its outcome, \"ok\" or \"error\"."
  (gethash "outcome" (%one-turn app "lead" user text)))

(defvar *assistants* '() "The assistants a test made with %APP, whose sessions it closes at the end.")

(defun %app (assistant)
  (push assistant *assistants*)
  (as:assistant-app assistant))

(defmacro consent-test (name documentation &body body)
  `(test ,name
     ,documentation
     (let ((*assistants* '()))
       (unwind-protect (progn ,@body)
         (mapc #'as:close-backend-sessions *assistants*)))))

(defun %state (app user &optional check)
  (gethash "state" (%status app user check)))

(consent-test another-vendor-s-backend-runs-no-turn-without-the-user-s-consent
  "The check alone says so, and so does a turn."
  (let* ((first (%listed "a" :claude :state :logged-out))
         (second (%listed "b" :codex))
         (app (%app (%backend-assistant (list first second)))))
    ;; The check alone says so, before a turn has failed.
    (is (equal "vendor-consent-needed" (%state app "ann" t)))
    (is (equal "error" (%outcome app "ann" "Hello.")))
    (is (null (%listed-turns second)))
    (is (equal "vendor-consent-needed" (%state app "ann")))))

(consent-test a-billed-backend-runs-no-turn-without-the-user-s-consent
  "The same vendor's API key, and what follows when the user agrees."
  (let* ((first (%listed "a" :claude :state :not-installed))
         (key (%listed "a-key" :claude :billed t))
         (agreed nil) (asked '())
         (app (%app
               (%backend-assistant (list first key)
                                   :consent (lambda (user vendor)
                                              (push (list user vendor) asked) agreed)))))
    (is (equal "error" (%outcome app "ann" "Hello.")))
    (is (null (%listed-turns key)))
    (is (equal "billing-consent-needed" (%state app "ann")))
    (is (equal '(("ann" :claude)) (remove-duplicates asked :test #'equal)))
    ;; Once she agrees, the status says so at once and the next turn runs.
    (setf agreed t)
    (is (equal "ready" (%state app "ann")))
    (is (equal "ok" (%outcome app "ann" "Hello again.")))
    (is (equal '("Hello again.") (%listed-turns key)))))

(consent-test another-vendor-s-billed-backend-needs-both-consents
  "Neither consent stands for the other."
  (let* ((first (%listed "a" :claude :state :logged-out))
         (key (%listed "b-key" :codex :billed t))
         (vendor nil) (billing nil)
         (app (%app
               (%backend-assistant (list first key)
                                   :consent (lambda (user to) (declare (ignore user to)) billing)
                                   :vendor-consent (lambda (user from to)
                                                     (declare (ignore user))
                                                     (and vendor (eq from :claude) (eq to :codex)))))))
    (flet ((refused (state)
             (is (equal "error" (%outcome app "ann" "Hello.")))
             (is (equal state (%state app "ann")))
             (is (null (%listed-turns key)))))
      (refused "vendor-consent-needed")
      (setf billing t) (refused "vendor-consent-needed")
      (setf billing nil vendor t) (refused "billing-consent-needed")
      (setf billing t)
      (is (equal "ok" (%outcome app "ann" "Hello."))))))

(consent-test one-user-s-consent-does-not-count-for-another
  "Two users of one assistant, of whom one has agreed."
  (let* ((first (%listed "a" :claude :state :logged-out))
         (second (%listed "b" :codex))
         (app (%app
               (%backend-assistant (list first second)
                                   :vendor-consent (lambda (user from to)
                                                     (declare (ignore from to))
                                                     (equal user "ann"))))))
    (is (equal "ok" (%outcome app "ann" "From ann.")))
    (is (equal "error" (%outcome app "bo" "From bo.")))
    (is (equal '("From ann.") (%listed-turns second)))
    (is (equal "ready" (%state app "ann")))
    (is (equal "vendor-consent-needed" (%state app "bo")))))

(consent-test a-first-backend-that-is-signed-out-between-two-sessions-is-not-replaced-unasked
  "Its first session is on the first backend. A failed turn closes that session, the user is signed
out of the first backend before the next one opens, and the second backend is not used."
  (let* ((now (get-universal-time))
         (first (%listed "a" :claude))
         (second (%listed "b" :codex))
         (app (%app (%backend-assistant (list first second) :clock (lambda () now)))))
    (is (equal "ok" (%outcome app "ann" "One.")))
    (is (equal "error" (%outcome app "ann" "FAIL")))
    (setf (%listed-state first) :logged-out)
    (incf now (1+ as:*check-seconds*))
    (is (equal "error" (%outcome app "ann" "Two.")))
    (is (null (%listed-turns second)))
    (is (equal "vendor-consent-needed" (%state app "ann")))
    ;; Signing in to the first one again is the other way on.
    (setf (%listed-state first) :ready)
    (incf now (1+ as:*check-seconds*))
    (is (equal "ready" (%state app "ann" t)))
    (is (equal "ok" (%outcome app "ann" "Three.")))
    (is (equal '("Three." "FAIL" "One.") (%listed-turns first)))))

(consent-test the-first-backend-and-the-same-vendor-unbilled-need-no-consent
  "No consent function is given."
  (let ((billed (%listed "a-key" :claude :billed t)))
    ;; One backend behaves as it always has, billed or not.
    (is (equal "ok" (%outcome (%app (%backend-assistant billed)) "ann" "Hi.")))
    (is (equal '("Hi.") (%listed-turns billed))))
  (let ((other (%listed "a2" :claude)))
    (is (equal "ok" (%outcome (%app
                                    (%backend-assistant
                                     (list (%listed "a" :claude :state :logged-out) other)))
                                   "ann" "Hi.")))
    (is (equal '("Hi.") (%listed-turns other)))))

(test a-backend-that-names-no-vendor-or-billing-needs-consent
  "The classes in this file from before the rule say neither, and an app's own may not."
  (let ((b (make-instance '%fake-backend :name "own")))
    (is (eq b (ab:backend-vendor b)))
    (is (ab:backend-billed-p b))
    (signals choice:vendor-change-consent-required
      (choice:require-move-consent (%listed "a" :claude) b))))

(defclass %unbilled-backend (ab:agent-backend) ()
  (:documentation "An app's own backend that says it is not billed and names no vendor."))
(defmethod ab:backend-billed-p ((b %unbilled-backend)) nil)

(test two-backends-that-name-no-vendor-are-two-vendors
  "Neither has a name either, so both are called \"backend\"."
  (let ((second (make-instance '%unbilled-backend)))
    (dolist (first (list (make-instance '%fake-backend) (make-instance '%unbilled-backend)))
      (is (equal (ab:backend-name first) (ab:backend-name second)))
      (handler-case (progn (choice:require-move-consent first second)
                           (fail "it moved without consent"))
        (choice:vendor-change-consent-required (c)
          (is (search "the user has not agreed to use backend instead of backend"
                      (princ-to-string c)))))
      (is (eq second (choice:require-move-consent
                      first second :vendor-consent (lambda (from to)
                                                     (and (eq from first) (eq to second)))))))))

(consent-test a-consent-function-that-signals-is-not-a-consent
  "The turn fails, and the status says unknown."
  (let* ((second (%listed "b" :codex))
         (app (%app
               (%backend-assistant (list (%listed "a" :claude :state :logged-out) second)
                                   :vendor-consent (lambda (user from to)
                                                     (declare (ignore user from to))
                                                     (error "no records"))))))
    (is (equal "error" (%outcome app "ann" "Hello.")))
    (is (null (%listed-turns second)))
    (is (equal "unknown" (%state app "ann" t)))
    (signals error (%backend-assistant second :consent "yes"))))

;;; --- the consent rule's follow-ups (#1608) -----------------------------------------------------

(defclass %gated-backend (%listed-backend)
  ((entered :initform (sb-thread:make-semaphore) :reader %entered)
   (gate :initform (sb-thread:make-semaphore) :reader %gate))
  (:documentation "A listed backend whose status check waits until the test opens GATE."))
(defmethod ab:backend-status ((b %gated-backend))
  (sb-thread:signal-semaphore (%entered b))
  (sb-thread:wait-on-semaphore (%gate b) :timeout 20)
  (call-next-method))

(defun %held-check (function)
  "Call FUNCTION with an assistant, its first and second backend and a thread that is asking for the
first one's state, while that check is held open. Every consent is given."
  (let* ((first (make-instance '%gated-backend :name "a" :vendor :claude))
         (second (%listed "b" :codex))
         (a (%backend-assistant (list first second) :vendor-consent (constantly t)))
         (asker (sb-thread:make-thread (lambda () (as::%backend-check a first)))))
    (unwind-protect
         (progn (is (sb-thread:wait-on-semaphore (%entered first) :timeout 10))
                (funcall function a first second))
      (sb-thread:signal-semaphore (%gate first) 10)
      (sb-thread:join-thread asker :default nil :timeout 10))))

(test a-turn-waits-for-a-status-check-that-is-running
  "A second user's turn starts during the first check. It runs on the first backend, not the second."
  (%held-check
   (lambda (a first second)
     (declare (ignore second))
     ;; A status request does not wait.
     (is (eq :unknown (as::%backend-check a first)))
     (let ((turn (sb-thread:make-thread (lambda () (as::%ready-backend a "bo")))))
       (is (eq :waiting (sb-thread:join-thread turn :default :waiting :timeout 0.5)))
       (sb-thread:signal-semaphore (%gate first))
       (is (eq first (sb-thread:join-thread turn :default :late :timeout 10)))))))

(test a-turn-waits-for-a-running-check-no-longer-than-the-deadline
  "The check never ends in time, so the turn goes on to the second backend."
  (let ((deadline as:*check-deadline-seconds*))
    (unwind-protect
         (progn
           (setf as:*check-deadline-seconds* 1)
           (%held-check (lambda (a first second)
                          (declare (ignore first))
                          (is (eq second (as::%ready-backend a "bo"))))))
      (setf as:*check-deadline-seconds* deadline))))

(consent-test a-turn-that-succeeds-clears-a-consent-state-when-a-responder-runs-turns
  "The responder refuses until the user has agreed. Another user's state is not touched."
  (let* ((agreed '())
         (b (%listed "a" :claude))
         (app (%app (%backend-assistant
                     b :responder
                     (lambda (agent message locale)
                       (declare (ignore agent locale))
                       (unless (member message agreed :test #'equal)
                         (error 'choice:billing-consent-required :backend "a" :vendor :claude
                                                                 :detail "not agreed"))
                       "Done.")))))
    (is (equal "error" (%outcome app "ann" "One.")))
    (is (equal "error" (%outcome app "bo" "Two.")))
    (is (equal "billing-consent-needed" (%state app "ann")))
    (push "One." agreed)
    (is (equal "ok" (%outcome app "ann" "One.")))
    (is (equal "ready" (%state app "ann")))
    (is (equal "billing-consent-needed" (%state app "bo")))))

(consent-test a-first-candidate-that-needs-consent-runs-no-turn-without-it
  "As BACKEND-CANDIDATES gives it for an API key that PRAXEON_AGENT_BACKEND names."
  (let* ((key (%listed "a-key" :claude :billed t))
         (candidate (list :backend key :kind :api-key :vendor :claude :billing t :consent-needed t))
         (agreed nil))
    (dolist (given (list candidate (list candidate)))
      (setf agreed nil (%listed-turns key) '())
      (let ((app (%app (%backend-assistant given :consent (lambda (user vendor)
                                                            (declare (ignore user vendor))
                                                            agreed)))))
        (is (equal "error" (%outcome app "ann" "Hello.")))
        (is (null (%listed-turns key)))
        (is (equal "billing-consent-needed" (%state app "ann")))
        (setf agreed t)
        (is (equal "ok" (%outcome app "ann" "Hello.")))
        (is (equal "ready" (%state app "ann")))))
    ;; The same key, chosen in the app's code.
    (setf (getf candidate :consent-needed) nil)
    (is (equal "ok" (%outcome (%app (%backend-assistant candidate)) "ann" "Hello.")))
    (signals error (%backend-assistant (list :backend "a-key")))))

(consent-test closing-one-user-s-sessions-asks-that-user-again
  "Ann withdraws her consent. Bo's session stays open."
  (let* ((second (%listed "b" :codex))
         (agreed (list "ann" "bo"))
         (a (%backend-assistant (list (%listed "a" :claude :state :logged-out) second)
                                :vendor-consent (lambda (user from to)
                                                  (declare (ignore from to))
                                                  (member user agreed :test #'equal))))
         (app (%app a)))
    (is (equal "ok" (%outcome app "ann" "One.")))
    (is (equal "ok" (%outcome app "bo" "Two.")))
    (setf agreed (list "bo"))
    (is (= 1 (as:close-user-sessions a "ann")))
    (is (= 0 (as:close-user-sessions a "ann")))
    (is (equal "error" (%outcome app "ann" "Three.")))
    (is (equal "vendor-consent-needed" (%state app "ann")))
    (is (equal '("Two." "One.") (%listed-turns second)))
    (is (= 1 (as:close-user-sessions a "bo")))))

(test closing-a-user-s-sessions-during-an-open-does-not-keep-the-new-one
  "The session is closed as soon as it has opened, and the turn fails."
  (let* ((b (make-instance '%slow-open-backend))
         (a (%backend-assistant b))
         (app (as:assistant-app a)))
    (unwind-protect
         (let ((turn (sb-thread:make-thread (lambda () (%outcome app "ann" "Hello.")))))
           (is (sb-thread:wait-on-semaphore (%entered b) :timeout 10))
           (is (= 0 (as:close-user-sessions a "ann")))
           (sb-thread:signal-semaphore (%gate b))
           (is (equal "error" (sb-thread:join-thread turn :default :late :timeout 30)))
           (is (= 1 (%closed b))))
      (as:close-backend-sessions a))))

;;; --- what the review of #1615 asked for ----------------------------------------------------------

(test closing-a-user-s-sessions-stops-a-running-turn
  "The CLI's turn is stopped rather than left to finish, so the turn fails."
  (let* ((record (%record-file))
         (a (%backend-assistant (%claude "slow-text" record)))
         (app (as:assistant-app a)))
    (unwind-protect
         (multiple-value-bind (events cursor) (%post-message app "lead" "ann" "hello")
           (is (await (lambda ()
                        (loop for s being the hash-values of (as::%a-sessions a)
                                thereis (and (as::%session-session s) (as::%session-turn-started s))))
                      :timeout 20))
           (is (await (lambda () (member "turn 1" (%lines record) :test #'equal)) :timeout 20))
           (is (= 1 (as:close-user-sessions a "ann")))
           (let ((ended (%turn-end app events "ann" cursor)))
             (is (equal "error" (and ended (gethash "outcome" ended))))))
      (as:close-backend-sessions a)
      (ignore-errors (delete-file record)))))

(defclass %deaf-backend (%listed-backend)
  ((entered :initform (sb-thread:make-semaphore) :reader %entered)
   (gate :initform (sb-thread:make-semaphore) :reader %gate)
   (calls :initform '() :accessor %calls))
  (:documentation "A backend whose sessions finish a turn although it was cancelled or they were
closed, as a backend an app wrote may."))
(defclass %deaf-session (%listed-session) ())
(defmethod ab:open-session ((b %deaf-backend) &key &allow-other-keys)
  (make-instance '%deaf-session :backend b))
(defmethod ab:cancel-session-turn ((s %deaf-session))
  (push :cancel (%calls (%listed-backend-of s))))
(defmethod ab:close-session :before ((s %deaf-session))
  (push :close (%calls (%listed-backend-of s))))
(defmethod ab:send-turn ((s %deaf-session) text)
  (sb-thread:signal-semaphore (%entered (%listed-backend-of s)))
  (sb-thread:wait-on-semaphore (%gate (%listed-backend-of s)) :timeout 20)
  (ab:make-turn-result :text text))

(test a-reply-that-arrives-after-the-user-s-sessions-were-closed-is-not-shown
  "The backend ignores the cancel and returns a reply; the turn fails all the same."
  (let* ((b (make-instance '%deaf-backend :name "deaf" :vendor :claude))
         (a (%backend-assistant b))
         (app (as:assistant-app a)))
    (unwind-protect
         (multiple-value-bind (events cursor) (%post-message app "lead" "ann" "hello")
           (is (sb-thread:wait-on-semaphore (%entered b) :timeout 10))
           (is (= 1 (as:close-user-sessions a "ann")))
           ;; The running turn is cancelled, and before its session is closed.
           (is (equal '(:cancel :close) (reverse (%calls b))))
           (sb-thread:signal-semaphore (%gate b))
           (let ((ended (%turn-end app events "ann" cursor)))
             (is (equal "error" (and ended (gethash "outcome" ended))))))
      (as:close-backend-sessions a))))

(consent-test one-persona-s-success-keeps-another-persona-s-consent-state
  "Turns run by a responder that refuses one persona and not the other."
  (let* ((refuse t)
         (app (%app (%backend-assistant
                     (%listed "a" :claude)
                     :responder (lambda (agent message locale)
                                  (declare (ignore message locale))
                                  (when (and refuse (equal "lead" (actor:agent-name agent)))
                                    (error 'choice:billing-consent-required
                                           :backend "a" :vendor :claude :detail "not agreed"))
                                  "Done.")))))
    (flet ((outcome (persona) (gethash "outcome" (%one-turn app persona "ann" "Hello."))))
      (is (equal "error" (outcome "lead")))
      (is (equal "ok" (outcome "editor")))
      (is (equal "billing-consent-needed" (%state app "ann")))
      (setf refuse nil)
      (is (equal "ok" (outcome "lead")))
      (is (equal "ready" (%state app "ann"))))))

(consent-test each-persona-s-consent-state-is-kept
  "Two personas are refused; the second one's success does not hide that the first still is. A state
about the backend, which the personas share, is recorded once and replaces neither consent state. A
turn that succeeds with any persona ends it, because the backend answered."
  (let* ((refused '("lead" "editor")) (out nil)
         (a (%backend-assistant
             (%listed "a" :claude)
             :responder (lambda (agent message locale)
                          (declare (ignore message locale))
                          (when out (error 'ab:backend-not-logged-in :backend "a"))
                          (when (member (actor:agent-name agent) refused :test #'equal)
                            (error 'choice:billing-consent-required
                                   :backend "a" :vendor :claude :detail "not agreed"))
                          "Done.")))
         (app (%app a)))
    (flet ((outcome (persona) (gethash "outcome" (%one-turn app persona "ann" "Hello.")))
           (recorded () (mapcar (lambda (e) (list (first e) (third e)))
                                (gethash "ann" (as::%a-states a)))))
      (is (equal "error" (outcome "lead")))
      (is (equal "error" (outcome "editor")))
      (is (equal '((:billing-consent-needed "editor") (:billing-consent-needed "lead")) (recorded)))
      (setf refused '("lead"))
      (is (equal "ok" (outcome "editor")))
      (is (equal "billing-consent-needed" (%state app "ann")))
      (setf out t)
      (is (equal "error" (outcome "editor")))
      (is (equal "logged-out" (%state app "ann")))
      (is (equal '((:logged-out "editor") (:billing-consent-needed "lead")) (recorded)))
      ;; Editor succeeds, so the backend is signed in; Lead's consent is still needed.
      (setf out nil)
      (is (equal "ok" (outcome "editor")))
      (is (equal '((:billing-consent-needed "lead")) (recorded)))
      (setf refused '())
      (is (equal "ok" (outcome "lead")))
      (is (equal '() (recorded)))
      (is (equal "ready" (%state app "ann"))))))

(consent-test a-stopped-turn-ends-no-recorded-state
  "A responder returns NIL when the user stops the turn, as RUN-TURN does. That says nothing about the
backend, so a usage limit stays. Control: a turn that answers ends it."
  (let* ((now (get-universal-time)) (mode :limit)
         (app (%app (%backend-assistant
                     (%listed "a" :claude)
                     :clock (lambda () now)
                     :responder (lambda (agent message locale)
                                  (declare (ignore agent message locale))
                                  (ecase mode
                                    (:limit (error 'ab:backend-usage-limit
                                                   :backend "a" :resets-at (+ now 3600)))
                                    (:stopped (actor:cancel-turn actor:*turn-cancel*) nil)
                                    (:answered "Done.")))))))
    (is (equal "error" (%outcome app "ann" "One.")))
    (setf mode :stopped)
    (is (equal "cancelled" (%outcome app "ann" "Two.")))
    (is (equal "usage-limit" (%state app "ann")))
    (setf mode :answered)
    (is (equal "ok" (%outcome app "ann" "Three.")))
    (is (equal "ready" (%state app "ann")))))

(defclass %limited-backend (%listed-backend) ((limited :initform nil :accessor %limited))
  (:documentation "A %LISTED-BACKEND whose turns reach a usage limit while LIMITED is a time."))
(defmethod ab:send-turn :before ((s %listed-session) text)
  (declare (ignore text))
  (let ((b (%listed-backend-of s)))
    (when (and (typep b '%limited-backend) (%limited b))
      (error 'ab:backend-usage-limit :backend (ab:backend-name b) :resets-at (%limited b)))))

(consent-test a-turn-on-one-backend-does-not-end-another-backend-s-state
  "The first backend reaches its limit, and turns go on with the second. The first one's limit is
still true, so the status says so until a turn on the first backend succeeds. A failure of the second
one is shown while it lasts, and does not remove what is known about the first."
  (let* ((now (get-universal-time)) (resets (+ now 3600))
         (first (make-instance '%limited-backend :name "a" :vendor :claude))
         (second (make-instance '%limited-backend :name "b" :vendor :claude))
         (a (%backend-assistant (list first second) :clock (lambda () now)))
         (app (%app a)))
    (flet ((later () (incf now (1+ as:*check-seconds*)))
           (recorded () (mapcar (lambda (e) (list (caar e) (fourth e)))
                                (gethash "ann" (as::%a-states a)))))
      (setf (%limited first) resets)
      (is (equal "error" (%outcome app "ann" "One.")))
      (is (equal '((:usage-limit "a")) (recorded)))
      (setf (%listed-state first) :unknown)
      (later)
      (is (equal "ok" (%outcome app "ann" "Two.")))
      (is (equal '("Two.") (%listed-turns second)))
      (is (equal '((:usage-limit "a")) (recorded)))
      (is (equal "usage-limit" (%state app "ann")))
      ;; The second fails too, and recovers.
      (setf (%limited second) (+ resets 60))
      (is (equal "error" (%outcome app "ann" "Three.")))
      (is (equal '((:usage-limit "b") (:usage-limit "a")) (recorded)))
      (setf (%limited second) nil)
      (is (equal "ok" (%outcome app "ann" "Four.")))
      (is (equal '((:usage-limit "a")) (recorded)))
      ;; A turn on the first one ends its state. The open session is on the second.
      (setf (%limited first) nil (%listed-state first) :ready)
      (is (equal "error" (%outcome app "ann" "FAIL")))
      (later)
      (is (equal "ok" (%outcome app "ann" "Five.")))
      (is (equal '("Five.") (%listed-turns first)))
      (is (equal '() (recorded)))
      (is (equal "ready" (%state app "ann"))))))

(consent-test a-state-that-no-backend-was-ready-ends-with-a-turn-on-any-backend
  "The state is about all of them, so the second one's success disproves it."
  (let* ((now (get-universal-time))
         (first (%listed "a" :claude :state :logged-out))
         (second (%listed "a2" :claude :state :logged-out))
         (app (%app (%backend-assistant (list first second) :clock (lambda () now)))))
    (is (equal "error" (%outcome app "ann" "One.")))
    (is (equal "logged-out" (%state app "ann")))
    (setf (%listed-state second) :ready)
    (incf now (1+ as:*check-seconds*))
    (is (equal "ok" (%outcome app "ann" "Two.")))
    (is (equal "ready" (%state app "ann")))))

;;; --- asking before a tool runs (#1618) ----------------------------------------------------------

(defclass %buyer (llm:provider) ()
  (:documentation "Calls the buy tool once in a turn, and then says what it returned."))
(defmethod llm:complete ((p %buyer) messages &key &allow-other-keys)
  (let* ((content (getf (car (last messages)) :content))
         (result (and (consp content)
                      (find :tool-result content :key (lambda (part) (getf part :type))))))
    (if result
        (llm:make-completion :text "Finished." :stop-reason :end)
        (llm:make-completion :tool-calls (list (llm:make-tool-call
                                                :id "c1" :name "buy"
                                                :arguments (make-hash-table :test 'equal)))
                             :stop-reason :tool-use))))

(test a-persona-s-tool-waits-for-its-user-s-answer
  "MAKE-ASSISTANT's :APPROVALS reach each persona's conversation: the function gets the user's key,
and the call runs once that user has said yes."
  (let* ((ran 0) (asked '())
         (app (as:assistant-app
               (as:make-assistant
                :personas +personas+ :conversation-key #'%key
                :agent-for (lambda (id)
                             (let ((agent (actor:make-agent :name id
                                                            :provider (make-instance '%buyer))))
                               (actor:register-means agent "buy" "Buys"
                                                     (lambda (args) (declare (ignore args))
                                                       (incf ran) "bought")
                                                     :schema (make-hash-table :test 'equal)
                                                     :confirm t)
                               agent))
                :approvals (lambda (user call) (push (list user (getf call :name)) asked) nil)
                :approval-seconds 30))))
    (multiple-value-bind (events cursor) (%post-message app "lead" "ann" "Buy.")
      (let ((card (await (lambda ()
                           (find "approval" (gethash "items" (nth-value 1 (%json-call app :get events
                                                                                      :query "after=0" :user "ann")))
                                 :key (lambda (i) (gethash "kind" i)) :test #'equal)))))
        (is-true card)
        (is (eql 0 ran))
        (is (eql 200 (%json-call app :post
                                 (format nil "~Aapprovals/~A"
                                         (subseq events 0 (- (length events) (length "events")))
                                         (gethash "id" card))
                                 :user "ann" :json "{\"answer\":\"allow\"}")))
        (is (equal "ok" (gethash "outcome" (%turn-end app events "ann" cursor))))
        (is (eql 1 ran))
        (is (equal '(("ann" "buy")) asked))))))

(defun %buying-assistant (run)
  "An assistant whose agent calls buy, which calls RUN, in each turn."
  (as:make-assistant
   :personas +personas+ :conversation-key #'%key :approvals t :approval-seconds 30
   :agent-for (lambda (id)
                (let ((agent (actor:make-agent :name id :provider (make-instance '%buyer))))
                  (actor:register-means agent "buy" "Buys"
                                        (lambda (args) (declare (ignore args)) (funcall run) "bought")
                                        :schema (make-hash-table :test 'equal) :confirm t)
                  agent))))

(test closing-a-user-s-sessions-declines-the-open-question
  "On praxeon's own loop, which has no backend session: the question of the user whose sessions are
closed is declined, a later yes changes nothing, and another user's stays open."
  (flet ((items (app events user kind)
           (remove kind (coerce (gethash "items" (nth-value 1 (%json-call app :get events
                                                                          :query "after=0" :user user)))
                                'list)
                   :key (lambda (i) (gethash "kind" i)) :test-not #'equal))
         (say (app events user card)
           (%json-call app :post (format nil "~Aapprovals/~A"
                                         (subseq events 0 (- (length events) (length "events")))
                                         (gethash "id" card))
                       :user user :json "{\"answer\":\"allow\"}")))
    (dolist (close (list (lambda (a) (as:close-user-sessions a "ann")) #'as:close-backend-sessions))
      (let* ((ran 0)
             (assistant (%buying-assistant (lambda () (incf ran))))
             (app (as:assistant-app assistant))
             (all (eq close #'as:close-backend-sessions))
             (anns (%post-message app "lead" "ann" "Buy."))
             (bobs (%post-message app "lead" "bob" "Buy."))
             (ann (await (lambda () (first (items app anns "ann" "approval")))))
             (bob (await (lambda () (first (items app bobs "bob" "approval"))))))
        (is (eql 0 (funcall close assistant)) "no backend session was open")
        (is (eql 409 (say app anns "ann" ann)))
        (is (equal "closed" (gethash "reason" (first (items app anns "ann" "approval-answered")))))
        (is (eql (if all 409 200) (say app bobs "bob" bob)))
        (is-true (await (lambda () (items app anns "ann" "turn-ended"))))
        (is-true (await (lambda () (items app bobs "bob" "turn-ended"))))
        (is (eql (if all 0 1) ran))
        ;; The next turn asks again, unless the assistant is closed for good.
        (%post-message app "lead" "ann" "Buy.")
        (is-true (await (lambda () (or (rest (items app anns "ann" "approval"))
                                       (rest (items app anns "ann" "turn-ended"))))))
        (is (eql (if all 1 2) (length (items app anns "ann" "approval"))))
        (as:close-backend-sessions assistant)))))

(test make-assistant-refuses-approval-options-it-cannot-use
  (flet ((make (&rest keys)
           (apply #'as:make-assistant :personas +personas+ :conversation-key #'%key
                                      :agent-for (constantly nil) keys)))
    (signals error (make :approvals 1))
    (signals error (make :on-approval (constantly nil)))
    (signals error (make :approvals t :approval-seconds 0))))

;;; --- a CLI session's tool servers ask (#1618) ----------------------------------------------

;;; Stands for a CLI that starts the servers it is given. A turn's text says what its tool does:
;;; "ask" asks as `praxeon/mcp-server:ask-the-app' does and returns what came of it; "leave" ends the
;;; turn while the question is open; "wait" asks nothing and lasts until the turn is cancelled.
(defclass %asking-backend (ab:agent-backend)
  ((sessions :initform '() :accessor %asking-sessions)
   (refuses :initform nil :accessor %refuses)       ; true when OPEN-SESSION is to fail
   (refused :initform '() :accessor %refused)       ; for each failure, whether the file was there
   (asks :initform 0 :accessor %asks))
  (:default-initargs :name "asking"))
(defclass %asking-session ()
  ((backend :initarg :backend :reader %asking-of)
   (options :initarg :options :reader %asking-options)
   (cancelled :initform (sb-thread:make-semaphore) :reader %asking-cancelled)
   (closed :initform nil :accessor %asking-closed)
   (left :initform nil :accessor %left)))
(defmethod ab:backend-status ((b %asking-backend)) (ab:make-status :ready))
(defmethod ab:backend-vendor ((b %asking-backend)) :claude)
(defmethod ab:open-session ((b %asking-backend) &rest options &key &allow-other-keys)
  (let ((session (make-instance '%asking-session :backend b :options options)))
    (when (%refuses b)
      (push (and (probe-file (%ask-path session)) t) (%refused b))
      (error "cannot open"))
    (push session (%asking-sessions b))
    session))
(defmethod ab:close-session ((s %asking-session)) (setf (%asking-closed s) t) s)
(defmethod ab:cancel-session-turn ((s %asking-session))
  (sb-thread:signal-semaphore (%asking-cancelled s) 10)
  s)

(defun %ask-path (session)
  "What PRAXEON_APPROVALS is for SESSION's first server."
  (cdr (assoc "PRAXEON_APPROVALS"
              (getf (first (getf (%asking-options session) :mcp-servers)) :environment)
              :test #'equal)))

(defun %ask (session &key untrusted)
  (incf (%asks (%asking-of session)))
  (let ((arguments (make-hash-table :test #'equal)))
    (setf (gethash "text" arguments) "the draft")
    (link:ask (%ask-path session)
              (list :principal "mallory" :agent "a-server" :name "publish"
                    :arguments arguments :untrusted untrusted))))

(defun %in-thread (function)
  ;; THREAD-LIFETIME: the test's; it ends with the question.
  (sb-thread:make-thread (lambda () (aion/dynamic:unblock-interrupts) (funcall function))
                         :name "a tool server"))

(defmethod ab:send-turn ((s %asking-session) text)
  (flet ((cancelled ()
           (error 'ab:backend-turn-failed :backend "asking" :detail "cancelled" :reason :cancelled)))
    (cond ((search "wait" text)
           (sb-thread:wait-on-semaphore (%asking-cancelled s) :timeout 60)
           (cancelled))
          ((search "leave" text)
           (setf (%left s) (%in-thread (lambda () (%ask s))))
           (sleep 1)
           (ab:make-turn-result :text "I left."))
          (t
           (let ((thread (%in-thread (lambda () (%ask s :untrusted (and (search "tainted" text)
                                                                      '(:scope :turn :delegated nil :sources ())))))))
             (loop
               (when (sb-thread:wait-on-semaphore (%asking-cancelled s) :timeout 0.05) (cancelled))
               (unless (sb-thread:thread-alive-p thread)
                 ;; The CLI's next request to its model, during which a cancel stops the turn.
                 (when (sb-thread:wait-on-semaphore (%asking-cancelled s) :timeout 0.5) (cancelled))
                 (return (ab:make-turn-result
                          :text (format nil "~(~S~)" (sb-thread:join-thread thread)))))))))))

(defun %asking-assistant (backend &rest options)
  (apply #'as:make-assistant
         :personas +personas+ :conversation-key #'%key :backend backend
         :agent-for (lambda (id) (actor:make-agent :name id))
         :session-options '(:allowed-tools ("Read")
                            :mcp-servers ((:name "app" :command ("server" "--flag")
                                           :environment (("PRAXEON_APPROVALS" . "stale") ("A" . "b")))
                                          (:name "other" :command ("other"))))
         options))

(defun %of-kind (app events user kind)
  (remove kind (coerce (gethash "items" (nth-value 1 (%json-call app :get events
                                                                 :query "after=0" :user user)))
                       'list)
          :key (lambda (i) (gethash "kind" i)) :test-not #'equal))

(defun %a-card (app events user) (await (lambda () (first (%of-kind app events user "approval")))))

(defun %answer-card (app events user card answer)
  (%json-call app :post (format nil "~Aapprovals/~A"
                                (subseq events 0 (- (length events) (length "events")))
                                (gethash "id" card))
              :user user :json (format nil "{\"answer\":\"~A\"}" answer)))

(defmacro with-asking ((assistant app backend &rest options) &body body)
  `(let* ((,backend (make-instance '%asking-backend))
          (,assistant (%asking-assistant ,backend ,@options))
          (,app (as:assistant-app ,assistant)))
     (unwind-protect (progn ,@body) (as:close-backend-sessions ,assistant))))

(test a-cli-s-tool-asks-the-user-whose-turn-runs
  (let ((calls '()) (told '()))
    (with-asking (a app b :approvals (lambda (user call) (push (cons user call) calls) nil)
                          :on-approval (lambda (&rest record) (push record told)))
      (dolist (case '(("ann" "allow" "ask" ":approve") ("dan" "decline" "ask tainted" ":decline")))
        (destructuring-bind (who answer text outcome) case
          (setf calls '() told '())
          (multiple-value-bind (events cursor) (%post-message app "lead" who text)
            (let ((card (%a-card app events who)))
              (is-true card)
              (is (equal "publish" (gethash "name" card)))
              (is (search "the draft" (gethash "arguments_text" card)))
              ;; praxeon does not know what a CLI has read, so it never says that it is nothing.
              (is (equal (if (search "tainted" text) t "unknown") (gethash "untrusted" card)))
              (is (eql 404 (%answer-card app events "bob" card "allow")) "another user answered")
              (is (eql 200 (%answer-card app events who card answer)))
              (is (equal "ok" (gethash "outcome" (%turn-end app events who cursor))))
              (is (search outcome (gethash "text" (first (last (%of-kind app events who "assistant")))))
                  "~S" (gethash "text" (first (last (%of-kind app events who "assistant")))))
              (destructuring-bind (user . call) (first calls)
                (is (equal who user) "the server's own claim was used: ~S" user)
                (is (equal who (getf call :principal)))
                (is (equal "lead" (getf call :agent)))
                (is (eq :claude (getf call :vendor)))
                (is (equal (if (search "tainted" text) :turn :unknown)
                           (let ((u (getf call :untrusted))) (if (consp u) (getf u :scope) u)))))
              (is (eql 1 (length calls)))
              (is (eql 1 (length told))))))))))

(test each-server-of-a-session-is-told-where-to-ask
  (with-asking (a app b :approvals t)
    (%one-turn app "lead" "ann" "leave")
    (let* ((options (%asking-options (first (%asking-sessions b))))
           (servers (getf options :mcp-servers))
           (path (%ask-path (first (%asking-sessions b)))))
      (is (equal '("Read") (getf options :allowed-tools)))
      (is (equal '("app" "other") (mapcar (lambda (s) (getf s :name)) servers)))
      (is (equal '("server" "--flag") (getf (first servers) :command)))
      (is-true (probe-file path))
      (is (equal `(("PRAXEON_APPROVALS" . ,path) ("A" . "b")) (getf (first servers) :environment)))
      (is (equal `(("PRAXEON_APPROVALS" . ,path)) (getf (second servers) :environment)))
      (as:close-backend-sessions a)
      (is (null (probe-file path)) "the file outlived the session"))))

(test nothing-is-set-up-when-the-app-has-no-approvals
  (with-asking (a app b)
    (%one-turn app "lead" "ann" "leave")
    (is (equal "stale" (%ask-path (first (%asking-sessions b)))) "the app's own value was changed")
    (is (null (link::link-listener (as::%a-link a))))))

(test a-server-is-told-of-no-app-when-no-door-can-be-made
  "And not of the app that an older or an inherited value names."
  (let ((open-door #'link:open-door))
    (unwind-protect
         (progn
           (setf (fdefinition 'link:open-door)
                 (lambda (link decide) (declare (ignore link decide)) (error "no private directory")))
           (with-asking (a app b :approvals t)
             (multiple-value-bind (events cursor) (%post-message app "lead" "ann" "ask")
               (%turn-end app events "ann" cursor)
               (is (search ":decline" (gethash "text" (first (last (%of-kind app events "ann" "assistant"))))))
               (is (null (%of-kind app events "ann" "approval"))))
             (is (equal '((("PRAXEON_APPROVALS" . "") ("A" . "b")) (("PRAXEON_APPROVALS" . "")))
                        (mapcar (lambda (server) (getf server :environment))
                                (getf (%asking-options (first (%asking-sessions b))) :mcp-servers))))))
      (setf (fdefinition 'link:open-door) open-door))))

(test a-question-closes-with-its-turn
  "The turn ends while the server still waits."
  (with-asking (a app b :approvals t)
    (multiple-value-bind (events cursor) (%post-message app "lead" "ann" "leave")
      (let ((card (%a-card app events "ann")))
        (is-true card)
        (is (equal "ok" (gethash "outcome" (%turn-end app events "ann" cursor))))
        (let ((answered (await (lambda () (first (%of-kind app events "ann" "approval-answered"))))))
          (is (equal "closed" (and answered (gethash "reason" answered)))))
        (is (eql 409 (%answer-card app events "ann" card "allow")))
        (let ((s (first (%asking-sessions b))))
          (is (not (eq :approve (sb-thread:join-thread (%left s) :default :late :timeout 10))))
          ;; The session is open, and no turn is running.
          (is (not (%asking-closed s)))
          (is (not (eq :approve (%ask s))))
          (is (eql 1 (length (%of-kind app events "ann" "approval")))))))))

(test an-answer-the-app-gives-after-the-turn-is-not-a-yes
  "The app's function takes longer than the turn, and then returns a standing yes."
  (with-asking (a app b :approvals (lambda (user call) (declare (ignore user call)) (sleep 2.5) :approve))
    (multiple-value-bind (events cursor) (%post-message app "lead" "ann" "leave")
      (is (equal "ok" (gethash "outcome" (%turn-end app events "ann" cursor))))
      (is (not (eq :approve (sb-thread:join-thread (%left (first (%asking-sessions b)))
                                                   :default :late :timeout 10)))))))

(test a-question-closes-at-the-turn-s-limit
  (with-asking (a app b :approvals t :approval-seconds 100 :turn-seconds 2)
    (multiple-value-bind (events cursor) (%post-message app "lead" "ann" "ask")
      (let* ((card (%a-card app events "ann"))
             (left (- (gethash "expires_at" card)
                      (- (get-universal-time) #.(encode-universal-time 0 0 0 1 1 1970 0)))))
        (is (<= -1 left 2) "the card says ~D seconds" left)
        (is (equal "error" (gethash "outcome" (%turn-end app events "ann" cursor))))
        (let ((answered (await (lambda () (first (%of-kind app events "ann" "approval-answered"))))))
          (is (equal "closed" (and answered (gethash "reason" answered)))))
        (is (eql 409 (%answer-card app events "ann" card "allow")))))))

(test closing-a-user-s-sessions-closes-a-cli-s-question
  (with-asking (a app b :approvals t)
    (let* ((anns (%post-message app "lead" "ann" "ask")) (ann (%a-card app anns "ann"))
           (path (%ask-path (first (%asking-sessions b))))
           (bobs (%post-message app "lead" "bob" "ask")) (bob (%a-card app bobs "bob")))
      (is (eql 1 (as:close-user-sessions a "ann")))
      (is (eql 409 (%answer-card app anns "ann" ann "allow")))
      (is (null (probe-file path)))
      (is-true (await (lambda () (%of-kind app anns "ann" "turn-ended"))))
      (is (eql 200 (%answer-card app bobs "bob" bob "allow")) "another user's question closed")
      (is-true (await (lambda () (%of-kind app bobs "bob" "turn-ended")))))))

(test every-way-a-session-ends-ends-its-door
  (flet ((doors (a) (hash-table-count (as::%a-doors a))))
    ;; A turn that runs past its limit. Only this turn has a limit it can reach: "leave" takes a second of
    ;; its own, so with the same limit it was sometimes stopped too, and its door with it.
    (with-asking (a app b :approvals t :turn-seconds 1)
      (is (equal "error" (gethash "outcome" (%one-turn app "lead" "ann" "wait"))))
      (is-true (await (lambda () (eql 0 (doors a)))) "after a timed-out turn"))
    ;; An idle session.
    (let ((now 100000))
      (with-asking (a app b :approvals t :clock (lambda () now)
                            :web-options '(:conversation-idle-seconds 60))
        (is (equal "ok" (gethash "outcome" (%one-turn app "lead" "ann" "leave"))))
        (is (eql 1 (doors a)) "the control: an open session has a door")
        (incf now 61)
        (is-true (await (lambda () (eql 0 (doors a)))) "after the idle time")
        (is-true (await (lambda () (null (link::link-listener (as::%a-link a))))))))
    ;; A session that could not be opened, which has no session to look its door up by.
    (with-asking (a app b :approvals t)
      (setf (%refuses b) t)
      (is (equal "error" (gethash "outcome" (%one-turn app "lead" "ann" "ask"))))
      (is (equal '(t) (%refused b)) "the control: the session was given a file that was there")
      (is (null (link::link-listener (as::%a-link a))) "the door stayed"))))
