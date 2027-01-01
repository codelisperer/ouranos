;;;; persona-ui-trial-tests.lisp --- the editor's "try it": what is asked before a model is called, whose
;;;; trial it is, and what its pages show (#1547). The model is scripted.

(in-package #:praxeon/persona-ui/tests)

(in-suite persona-ui)

(defclass model (praxeon/llm:provider)
  ((replies :initarg :replies :initform '() :accessor replies)
   (asked :initform '() :accessor asked)          ; the system prompts, newest first
   (local :initarg :local :initform nil :reader local)))

(defmethod praxeon/llm:provider-on-this-machine-p ((m model)) (local m))
(defmethod praxeon/llm:model-of ((m model)) "scripted-1")
(defmethod praxeon/llm:complete ((m model) messages &key system tools max-tokens temperature tool-choice)
  (declare (ignore messages tools max-tokens temperature tool-choice))
  (push (format nil "~A" system) (asked m))
  (let ((next (if (replies m) (pop (replies m)) "A reply.")))
    (if (functionp next) (funcall next)
        (praxeon/llm:make-completion :text next :input-tokens 10 :output-tokens 5))))

(defun model (&rest replies) (make-instance 'model :replies replies))

(defun trying (model library &rest options)
  "The editor's app over LIBRARY, in which personas are tried on MODEL."
  (apply #'app library (append options
                               (list :rules "The app's rules."
                                     :trial (lambda (env draft)
                                              (declare (ignore env draft))
                                              (list :resolver (constantly model) :policy :hosted
                                                    :consent (constantly nil)))))))

(defun try (app caller path &rest changes)
  "Open the form at PATH, change it as SUBMIT does, and press Try it."
  (let* ((page (ask app caller path)) (pairs (controls page))
         (button (find-if (lambda (b) (plump:attribute b "formaction")) (tags (plump:parse (text page)) "button"))))
    (loop for (name . values) in changes
          do (setf pairs (append (remove name pairs :key #'car :test #'string=)
                                 (mapcar (lambda (v) (cons name v)) values))))
    (and button (ask app caller (plump:attribute button "formaction") :method :post :body (encode pairs)))))

(defun start (app caller url &optional (body "agreed=1"))
  (ask app caller (format nil "~A/start" url) :method :post :body body))

(defun ended (app caller url)
  "The trial's page when it has ended."
  (loop repeat 500
        for page = (ask app caller url)
        unless (getf (second page) :refresh) return page
        do (sleep 0.02)
        finally (error "the trial at ~A did not end" url)))

(test trying-a-draft-shows-the-plan-and-calls-no-model-until-it-is-started
  (let* ((model (model "<b>Cut</b> it.")) (library (library)) (app (trying model library))
         (answer (try app :user "/personas/persona/editor" '("role[en]" "A new role.") '("samples[en]" "Cut this.")))
         (url (location answer)) (plan (ask app :user url)))
    (is (= 303 (status answer)))
    (is (has "scripted-1" plan)) (is (has "Cut this." plan)) (is (has "At most 5 calls" plan))
    (is (has "may cost money" plan))
    (is (null (asked model)))
    ;; The box is asked for by the server, and not only by the page.
    (is (= 422 (status (start app :user url ""))))
    (is (null (asked model)))
    (is (= 303 (status (start app :user url))))
    (let ((page (ended app :user url)))
      (is (has "&lt;b&gt;Cut&lt;/b&gt; it." page) "the reply is text, not HTML")
      (is (has "not compared with the rules" page) "this model cannot give a structured answer"))
    (is (= 1 (length (asked model))))
    (is (search "A new role." (first (asked model))) "the draft is what was tried")
    (is (eql 0 (search "The app's rules." (first (asked model)))))
    (is (eq :shipped (p:persona-origin (p:resolve-persona library "editor"))) "nothing was saved")
    (start app :user url)
    (is (= 1 (length (asked model))) "a trial runs once")))

(test the-draft-is-still-there-after-a-trial
  (let* ((library (library)) (app (trying (model) library))
         (url (location (try app :user "/personas/persona/editor" '("name" "Vera Two"))))
         (edit (format nil "~A/edit" url)))
    (is (has "has not been saved" (ask app :user edit)))
    (is (= 303 (status (submit app :user edit))))
    (is (equal "Vera Two" (p:persona-name (p:resolve-persona library "editor")))))
  ;; A new persona and a copy keep that they are new.
  (loop for (path name) in '(("/personas/persona/new" "Nova") ("/personas/persona/editor/duplicate" "Copy"))
        do (let* ((library (library)) (app (trying (model) library)) (count (length (p:list-personas library)))
                  (url (location (try app :user path (list "name" name) '("title[en]" "T") '("summary[en]" "S")
                                      '("role[en]" "R") '("samples[en]" "Go?")))))
             (is (= count (length (p:list-personas library))))
             (is (= 303 (status (submit app :user (format nil "~A/edit" url)))))
             (is (= (1+ count) (length (p:list-personas library))))
             (is (member name (names-of library) :test #'string=))))
  ;; The draft remembers the version it was opened at.
  (let* ((library (library)) (app (trying (model) library))
         (url (location (try app :user "/personas/persona/editor" '("name" "Mine")))))
    (submit app :operator "/personas/persona/editor" '("name" "Theirs"))
    (is (= 409 (status (submit app :user (format nil "~A/edit" url)))))))

(test a-draft-that-cannot-be-tried-comes-back-with-the-reason
  (let* ((library (library)) (app (trying (model) library)))
    (let ((answer (try app :user "/personas/persona/editor" '("role[en]" ""))))
      (is (= 422 (status answer))) (is (has "This was not tried." answer)) (is (has "Vera" answer)))
    (let ((answer (try app :user "/personas/persona/editor" '("samples[en]" "") '("samples[ru]" ""))))
      (is (= 422 (status answer))) (is (has "Write a sample prompt first." answer)))
    (dolist (trial (list (constantly nil)
                         (lambda (env draft) (declare (ignore env draft)) (error "no key for ann"))))
      (let ((answer (try (app library :trial trial) :user "/personas/persona/editor")))
        (is (= 503 (status answer))) (is (has "there is no model" answer)) (is (not (has "no key for" answer)))))))

(test a-trial-belongs-to-the-person-who-planned-it
  (let* ((model (model)) (library (library))
         (app (trying model library :person (lambda (env) (http:request-header env "x-person"))))
         (ann '(("x-person" "ann"))) (bob '(("x-person" "bob")))
         (path "/personas/persona/editor")
         (pairs (controls (ask app :user path :headers ann)))
         (url (location (ask app :user "/personas/trial/persona/editor" :method :post :body (encode pairs) :headers ann))))
    (is (= 200 (status (ask app :user url :headers ann))))
    (dolist (page (list url (format nil "~A/edit" url)))
      (is (= 404 (status (ask app :user page :headers bob))))
      (is (= 404 (status (ask app :operator page :headers ann))) "the same person as another kind of caller"))
    (is (= 404 (status (ask app :user (format nil "~A/start" url) :method :post :body "agreed=1" :headers bob))))
    (is (null (asked model)))
    (is (= 404 (status (ask app :user "/personas/trials/0000" :headers ann)))))
  (signals error (trying (model) (constantly (library))))
  (finishes (trying (model) (constantly (library)) :person (constantly "ann"))))

(test trying-gives-a-user-nothing-the-form-does-not
  (let* ((model (model)) (library (library)) (app (trying model library)))
    (flet ((post (path body) (ask app :user path :method :post :body body)))
      (is (= 404 (status (post "/personas/trial/persona/boss" "name=x"))) "an operator's persona")
      (is (= 404 (status (post "/personas/trial/persona/boss/duplicate" "name=x"))))
      (is (= 404 (status (post "/personas/trial/team/desk" "name=x"))))
      (is (= 404 (status (ask app :user "/personas/trial/persona/editor"))) "a GET plans nothing")
      (is (= 403 (status (ask app :user "/personas/trial/persona/editor" :method :post :body "name=x"
                                                                         :headers '(("sec-fetch-site" "cross-site"))))))
      (is (= 403 (status (ask app nil "/personas/trial/persona/editor" :method :post :body "name=x")))))
    (let ((app (trying model library :may-create (constantly nil))))
      (is (= 403 (status (ask app :user "/personas/trial/persona/new" :method :post :body "name=x"))))))
  ;; Somebody who may not change a persona tries it as it is, whatever is posted.
  (let* ((model (model)) (app (trying model (library) :may-edit (constantly nil)))
         (url (location (ask app :user "/personas/trial/persona/editor" :method :post
                                                                        :body (encode '(("role[en]" . "INJECTED")))))))
    (is (has "Try it" (ask app :user "/personas/persona/editor")))
    (is (= 303 (status (start app :user url)))) (ended app :user url)
    (is (not (search "INJECTED" (first (asked model))))) (is (search "You edit" (first (asked model))))))

(test without-a-model-there-is-nothing-to-try
  (let ((app (app (library))))
    (is (not (has "Try it" (ask app :user "/personas/persona/editor"))))
    (is (= 404 (status (ask app :user "/personas/trial/persona/editor" :method :post :body "name=x"))))
    (is (= 404 (status (ask app :user "/personas/trials/x")))))
  (let ((app (trying (model) (library))))
    (is (not (has "Try it" (ask app :operator "/personas/team/desk"))))))

(test a-model-on-this-computer-needs-only-the-button
  (let* ((model (make-instance 'model :local t)) (app (trying model (library)))
         (url (location (try app :user "/personas/persona/editor"))) (plan (ask app :user url)))
    (is (has "It runs on this computer." plan)) (is (not (has "may cost money" plan)))
    (is (= 303 (status (start app :user url ""))))
    (ended app :user url)
    (is (= 1 (length (asked model))))))

(test a-running-trial-shows-what-is-done-and-can-be-stopped
  (let* ((gate (sb-thread:make-semaphore)) (entered (sb-thread:make-semaphore))
         (model (model "First." (lambda ()
                                  (sb-thread:signal-semaphore entered)
                                  (sb-thread:wait-on-semaphore gate :timeout 20)
                                  (praxeon/llm:make-completion :text "Second." :input-tokens 1 :output-tokens 1))))
         (app (trying model (library)))
         (url (location (try app :user "/personas/persona/editor" '("samples[en]" "One?
Two?
Three?")))))
    (start app :user url)
    (is (sb-thread:wait-on-semaphore entered :timeout 20))
    (let ((page (ask app :user url)))
      (is (equal "3" (getf (second page) :refresh)))
      (is (has "1 of 3 prompts are done" page)) (is (has "First." page)))
    (is (= 303 (status (ask app :user (format nil "~A/stop" url) :method :post :body ""))))
    (sb-thread:signal-semaphore gate)
    (let ((page (ended app :user url)))
      (is (has "First." page)) (is (has "Not run." page)))
    (is (= 2 (length (asked model))) "the third prompt was not sent")))

(test only-so-many-trials-run-at-once
  (let* ((gate (sb-thread:make-semaphore))
         (wait (lambda () (sb-thread:wait-on-semaphore gate :timeout 20)
                 (praxeon/llm:make-completion :text "ok" :input-tokens 1 :output-tokens 1)))
         (model (model wait wait wait wait)) (app (trying model (library)))
         (urls (loop repeat 5 collect (location (try app :user "/personas/persona/editor")))))
    (is (= 5 (length (remove-duplicates urls :test #'string=))))
    (is (equal '(303 303 303 303 503) (mapcar (lambda (url) (status (start app :user url))) urls)))
    (sb-thread:signal-semaphore gate 4)
    (mapc (lambda (url) (ended app :user url)) (butlast urls))
    (is (= 303 (status (start app :user (first (last urls))))) "it can be started when the others have ended")
    (ended app :user (first (last urls)))))

(test one-person-cannot-use-every-place
  (let* ((gate (sb-thread:make-semaphore))
         (wait (lambda () (sb-thread:wait-on-semaphore gate :timeout 20)
                 (praxeon/llm:make-completion :text "ok" :input-tokens 1 :output-tokens 1)))
         (app (trying (model wait wait wait) (library)
                      :person (lambda (env) (http:request-header env "x-person"))))
         (runs (loop for person in '("ann" "ann" "ann" "bob")
                     for who = (list (cons "x-person" (list person)))
                     collect (cons who (location (ask app :user "/personas/trial/persona/editor" :method :post :headers who
                                                      :body (encode (controls (ask app :user "/personas/persona/editor"
                                                                                   :headers who)))))))))
    (is (equal '(303 303 503 303)
               (loop for (who . url) in runs
                     collect (status (ask app :user (format nil "~A/start" url) :method :post :body "agreed=1"
                                                                                :headers who)))))
    (sb-thread:signal-semaphore gate 3)
    (loop for (who . url) in runs
          for n from 0
          unless (= n 2)
            do (is-true (loop repeat 500
                              thereis (has "The trial has ended" (ask app :user url :headers who))
                              do (sleep 0.02))))))

(test trials-are-not-kept-for-ever
  (let* ((editor (ui::%make-editor)) (runs (loop repeat 101 collect (ui::make-run :token "t"))))
    (setf (ui::%run-state (first runs)) :running)
    (dolist (run runs) (ui::%keep-run editor run))
    (is (= 100 (length (ui::editor-trials editor))))
    (is (member (first runs) (ui::editor-trials editor)) "a running one stays")
    (is (not (member (second runs) (ui::editor-trials editor))))
    (dolist (run runs) (setf (ui::%run-made-at run) 0))
    (ui::%keep-run editor (ui::make-run :token "new"))
    (is (= 2 (length (ui::editor-trials editor))))))
