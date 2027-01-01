;;;; persona-ui-trial.lisp --- the editor's "try it": run a draft's sample prompts before it is saved (#1547)
;;;;
;;;; The button is on a persona's form when the app passed :TRIAL. It posts the form, as Save does, to
;;;;
;;;;   POST PREFIX/trial/persona/ID           plan a trial of the posted draft (ID may be "new", and
;;;;                                          "/duplicate" may follow it, as in the form's own address)
;;;;   GET  PREFIX/trials/TOKEN               what the trial will do, and then how it went
;;;;   POST PREFIX/trials/TOKEN/start, /stop
;;;;   GET  PREFIX/trials/TOKEN/edit          the form again, with the draft in it
;;;;
;;;; NO MODEL IS CALLED UNTIL THE PERSON HAS SEEN THE PLAN AND STARTED IT. When the model may cost
;;;; something, they also tick a box that says so, and the server refuses to start without it.
;;;;
;;;; A trial runs on a thread of its own, and its page asks the browser to load it again until it has ended.
;;;; The drafts and the results are kept in this process only, for an hour. A trial belongs to the caller who
;;;; planned it: TOKEN is random, and with :PERSON another person who has the address gets 404.

(cl:in-package #:praxeon/persona-ui)

(defparameter +trials-at-once+ 4 "How many trials one editor runs at the same time.")
(defparameter +trials-at-once-for-one+ 2 "How many of them may be one person's, when the app says who that is.")
(defparameter +trials-kept+ 100 "How many trials one editor keeps. The oldest that is not running goes first.")
(defparameter +trial-seconds+ 3600 "How long a trial is kept after it was planned.")

(defstruct (run (:conc-name %run-))
  "One trial. STATE is :PLANNED, :RUNNING or :ENDED. The editor's TRIALS-LOCK is held to read or change STATE,
REPLIES and RESULT."
  token trial draft name new-p from version caller person
  (made-at (get-universal-time)) (state :planned) (replies '()) result (cancel (actor:make-turn-cancel)))

(defun %person (r)
  (let ((person (editor-person (%r-editor r)))) (and person (funcall person (%r-env r)))))

(defun %keep-run (editor run)
  (let ((old (- (get-universal-time) +trial-seconds+)))
    (flet ((running-p (x) (eq (%run-state x) :running)))
      (bt:with-lock-held ((editor-trials-lock editor))
        (let* ((kept (remove-if (lambda (x) (and (not (running-p x)) (< (%run-made-at x) old))) (editor-trials editor)))
               (spare (- (length kept) (1- +trials-kept+))))
          ;; The list is newest first.
          (loop repeat spare
                for oldest = (find-if-not #'running-p kept :from-end t)
                while oldest do (setf kept (remove oldest kept)))
          (setf (editor-trials editor) (cons run kept))))))
  run)

(defun %find-run (r token)
  (let* ((editor (%r-editor r))
         (run (bt:with-lock-held ((editor-trials-lock editor))
                (find token (editor-trials editor) :key #'%run-token :test #'string=))))
    (and run (eq (%run-caller run) (%r-caller r)) (equal (%run-person run) (%person r)) run)))

;;; --- planning ----------------------------------------------------------------------------------

(defun %may-try-p (r definition)
  (and (editor-trial (%r-editor r)) (p:persona-p definition)))

(defun %trial-url (r d new-p from)
  (cond (from (%url r "trial" (%kind d) from "duplicate")) (new-p (%url r "trial" (%kind d) "new"))
        (t (%url r "trial" (%kind d) (p:definition-id d)))))

(defun %plan (r draft)
  "A trial of DRAFT as the app configures it for this request, or NIL when it has no model for the caller."
  (let* ((e (%r-editor r)) (options (funcall (editor-trial e) (%r-env r) draft)))
    (when options
      ;; The editor's own come first, so the trial has the rules and the caller the pages have.
      (apply #'p:plan-trial draft :rules (or (editor-rules e) "") :caller (%r-caller r)
                                  :excluded-means (editor-excluded-means e) :count-tokens (editor-count-tokens e)
                                  options))))

(defun %plan-request (r id action)
  "Plan a trial of the posted form of the persona ID, or answer with the form and why not."
  (let* ((new-p (and (string= id "new") (null action)))
         (from (and (equal action "duplicate") id))
         (found (if new-p (%blank r "persona") (%find r "persona" id)))
         (base (if (and found from) (%copy r found) found)))
    (cond
      ((or (null found) (and action (null from)) (not (%may-try-p r found))) (%not-found))
      ((and (or new-p from) (not (%may-create-p r))) (%forbidden))
      (t
       (let* ((new-p (or new-p (and from t)))
              (body (or (http:body-string (%r-env r)) ""))
              ;; Somebody who may only read the persona tries it as it is.
              (draft (if (or new-p (%may-edit-p r base)) (%draft r base body) base))
              (version (and (not new-p) (or (http:form-param body "version") (%version base))))
              (findings (%findings r draft)))
         (flet ((again (status key)
                  (%form-page r draft :status status :message (%label r key) :findings findings :name (%name base)
                                      :new-p new-p :from from :version version)))
           (if (%blocking-p findings)
               (again 422 :not-tried)
               (let ((trial (handler-case (%plan r draft)
                              (error (e)
                                (log:warn "praxeon/persona-ui: a trial could not be planned"
                                          :persona (p:persona-id draft) :condition (prin1-to-string (type-of e)))
                                nil))))
                 (cond
                   ((null trial) (again 503 :no-trial-model))
                   ((null (p:trial-samples trial)) (again 422 :no-trial-samples))
                   (t (let ((run (make-run :token (rnd:random-hex 128) :trial trial :draft draft :name (%name base)
                                           :new-p new-p :from from :version version :caller (%r-caller r)
                                           :person (%person r))))
                        (%keep-run (%r-editor r) run)
                        (%redirect (%url r "trials" (%run-token run))))))))))))))

;;; --- running ------------------------------------------------------------------------------------

(defun %start-run (editor run)
  "Start RUN on a thread. Returns true, or NIL when as many trials run as may, for everybody or for RUN's
person. A trial that is running, or has ended, is not started again."
  (let ((started nil))
    (bt:with-lock-held ((editor-trials-lock editor))
      (cond ((not (eq (%run-state run) :planned)) (return-from %start-run t))
            ((let ((running (remove :running (editor-trials editor) :key #'%run-state :test-not #'eq)))
               (or (>= (length running) +trials-at-once+)
                   (and (%run-person run)
                        (>= (count (%run-person run) running :key #'%run-person :test #'equal)
                            +trials-at-once-for-one+))))
             (return-from %start-run nil)))
      (setf (%run-state run) :running started t))
    (when started
      ;; THREAD-LIFETIME: continues -- it does what the request asked for, so its log lines have the request's id.
      (bt:make-thread (aion/dynamic:inheriting
                       (lambda () (aion/dynamic:unblock-interrupts) (%work editor run)))
                      :name "praxeon-persona-trial"))
    t))

(defun %work (editor run)
  (let ((result nil) (lock (editor-trials-lock editor)))
    (unwind-protect
         (handler-case
             (setf result (p:run-trial (%run-trial run)
                                       :cancel (%run-cancel run)
                                       :on-reply (lambda (reply)
                                                   (bt:with-lock-held (lock)
                                                     (setf (%run-replies run) (append (%run-replies run) (list reply)))))))
           (error (e)
             (log:warn "praxeon/persona-ui: a trial failed" :condition (prin1-to-string (type-of e)))))
      (bt:with-lock-held (lock) (setf (%run-result run) result (%run-state run) :ended)))))

;;; --- the page -------------------------------------------------------------------------------------

(defun %write-text (text)
  "TEXT as paragraphs, with its line breaks. It is a model's or a person's, and is written as text."
  (let ((lines (uiop:split-string text :separator '(#\Newline))))
    (spin:with-html
      (:p (loop for (line . more) on lines
                do (spin:with-html (:span line) (when more (:br))))))))

(defparameter +outcome-labels+
  '((:wrapped-up :trial-wrapped-up) (:truncated :trial-truncated) (:halted :trial-halted)
    (:over-budget :trial-over-budget) (:cancelled :trial-cancelled) (:failed :trial-failed)
    (:not-run :trial-not-run)))

(defun %write-reply (r reply)
  (let ((outcome (p:trial-reply-outcome reply)) (tools (p:trial-reply-tools reply))
        (means (editor-means (%r-editor r))))
    (spin:with-html
      (:section :class "box content"
        (:h2 :class "is-size-6" (p:trial-reply-sample reply))
        (when (p:trial-reply-text reply) (%write-text (p:trial-reply-text reply)))
        (unless (eq outcome :answered)
          (:p (:em (%label r (second (assoc outcome +outcome-labels+))))))
        (when tools
          (:p (%label r :trial-tools) " "
              (format nil "~{~A~^, ~}"
                      (loop for (name ran-p) in tools
                            for text = (or (second (assoc name means :test #'string=)) name)
                            collect (if ran-p text (format nil (%label r :trial-tool-not-run) text))))))))))

(defun %write-plan (r run)
  (let ((trial (%run-trial run)))
    (spin:with-html
      (:div :class "block content"
        (:p (format nil (%label r :trial-model) (p:trial-model trial))
            " " (%label r (if (p:trial-local-p trial) :trial-local :trial-remote)))
        (:p (format nil (%label r :trial-cost) (p:trial-calls trial) (p:trial-token-cap trial)))
        (:p (%label r :trial-effects))
        (:h2 :class "is-size-5" (%label r :samples))
        (:ul (dolist (sample (p:trial-samples trial)) (spin:with-html (:li sample))))
        (when (plusp (p:trial-skipped trial))
          (:p (format nil (%label r :trial-skipped) (p:trial-skipped trial))))))))

(defun %run-page (r run &key (status 200) message)
  (multiple-value-bind (state replies result)
      (bt:with-lock-held ((editor-trials-lock (%r-editor r)))
        (values (%run-state run) (%run-replies run) (%run-result run)))
    (let* ((url (%url r "trials" (%run-token run))) (trial (%run-trial run)) (name (p:persona-name (%run-draft run)))
           (title (format nil (%label r :trial-title) name)))
      (%respond r status title
        (lambda ()
          (%header title :breadcrumbs (list (cons (%label r :list) (%url r)) (cons title nil)))
          (when message (%note message "alert"))
          (ecase state
            (:planned
             (%write-plan r run)
             (spin:with-html
               (:form :method "post" :action (format nil "~A/start" url)
                 (when (p:trial-charges trial)
                   (:div :class "field"
                     (:label :class "checkbox"
                       (:input :type "checkbox" :name "agreed" :value "1") " " (%label r :trial-agree))))
                 (:div :class "buttons"
                   (:button :type "submit" :class "button is-primary" (%label r :trial-start))
                   (%link (format nil "~A/edit" url) (%label r :trial-edit))))))
            (:running
             (%note (format nil (%label r :trial-running) (length replies) (length (p:trial-samples trial))) "status")
             (dolist (reply replies) (%write-reply r reply))
             (spin:with-html
               (:form :method "post" :action (format nil "~A/stop" url)
                 (:button :type "submit" :class "button" (%label r :trial-stop)))))
            (:ended
             (%note (if result (format nil (%label r :trial-ended) (p:trial-result-tokens result)) (%label r :trial-failed))
                    (if result "status" "alert"))
             (when result
               (let ((conflicts (p:trial-result-conflicts result)))
                 (when (p:trial-checks-rules-p trial)
                   (spin:with-html
                     (:section :class "block content"
                       (:h2 :class "is-size-5" (%label r :trial-rules))
                       (cond (conflicts
                              (:p (%label r :trial-conflicts))
                              (:ul (dolist (text conflicts) (spin:with-html (:li text)))))
                             ((eq (p:trial-result-rules-check result) :done) (:p (%label r :trial-no-conflicts)))
                             (t (:p (%label r :trial-rules-not-checked)))))))))
             (dolist (reply replies) (%write-reply r reply))
             (spin:with-html (:div :class "buttons" (%link (format nil "~A/edit" url) (%label r :trial-edit)))))))
        ;; The page has no script, so the browser is asked to load it again.
        (and (eq state :running) (list :refresh "3"))))))

(defun %edit-page (r run)
  "The form with RUN's draft in it, as it was when the trial was planned."
  (let* ((draft (%run-draft run)) (id (p:persona-id draft)) (new-p (%run-new-p run))
         (found (if new-p t (%find r "persona" id))))
    (cond ((null found) (%not-found))
          ((and (not new-p) (not (%may-edit-p r found))) (%redirect (%url r "persona" id)))
          (t (%form-page r draft :findings (%findings r draft) :name (%run-name run) :new-p new-p
                                 :from (%run-from run) :version (%run-version run)
                                 :message (%label r :trial-unsaved))))))

(defun %runs-route (r segments post-p)
  (destructuring-bind (&optional token action &rest more) segments
    (let ((run (and token (null more) (%find-run r token))))
      (flet ((is (name method) (and (equal action name) (eq post-p (eq method :post)))))
        (cond ((null run) (%not-found))
              ((is nil :get) (%run-page r run))
              ((is "edit" :get) (%edit-page r run))
              ((is "start" :post)
               (cond ((and (p:trial-charges (%run-trial run))
                           (not (equal "1" (http:form-param (or (http:body-string (%r-env r)) "") "agreed"))))
                      (%run-page r run :status 422 :message (%label r :trial-must-agree)))
                     ((%start-run (%r-editor r) run) (%redirect (%url r "trials" token)))
                     (t (%run-page r run :status 503 :message (%label r :trial-busy)))))
              ((is "stop" :post) (actor:cancel-turn (%run-cancel run)) (%redirect (%url r "trials" token)))
              (t (%not-found)))))))

(defun %trial-segments-p (segments)
  "Whether SEGMENTS, of a request's path, are for this file."
  (and (member (first segments) '("trial" "trials") :test #'equal) t))

(defun %trial-route (r segments post-p)
  (destructuring-bind (kind &rest rest) segments
    (cond ((null (editor-trial (%r-editor r))) (%not-found))
          ((string= kind "trials") (%runs-route r rest post-p))
          ((and post-p (equal (first rest) "persona") (<= 2 (length rest) 3)) (%plan-request r (second rest) (third rest)))
          (t (%not-found)))))
