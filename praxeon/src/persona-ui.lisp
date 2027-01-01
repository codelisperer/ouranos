;;;; persona-ui.lisp --- pages an app embeds to create and edit its personas and teams (#1547)
;;;;
;;;; MAKE-PERSONA-EDITOR makes the editor, EDITOR-APP serves it under one path prefix of the host
;;;; app's, "/personas" by default, and WRAP-EDITOR puts it in front of the host app. The app
;;;; passes a :LAYOUT function, which writes the page around the editor's contents, so the title,
;;;; the theme and the stylesheets are the app's. The contents use hyperion/kit's components.
;;;;
;;;;   GET  PREFIX                   the personas and the teams this caller may see
;;;;   GET  PREFIX/KIND/new          an empty form; POST saves it as a new definition
;;;;   GET  PREFIX/KIND/ID           the form, with what the checks find; POST saves it
;;;;   GET  PREFIX/KIND/ID/duplicate the form, filled from ID; POST saves it as a new definition
;;;;   GET  PREFIX/KIND/ID/revert    asks; POST drops the local edit of a shipped definition
;;;;   GET  PREFIX/KIND/ID/delete    asks; POST deletes one that was written here
;;;;
;;;;   PREFIX/trial, PREFIX/trials    run a draft's sample prompts: see persona-ui-trial.lisp
;;;;
;;;; where KIND is "persona" or "team". These are ordinary links and form posts, so nothing needs
;;;; script. A saved form answers with a redirect (303) to the definition's page.
;;;;
;;;; WHO MAY DO WHAT IS DECIDED HERE, ON THE SERVER, for every request:
;;;;   - :CALLER returns :USER or :OPERATOR, or NIL, which is answered 403. There is no default.
;;;;   - A user never sees an operator's persona: its page is 404, its name is in no finding, and a
;;;;     team that has it says how many members are not shown.
;;;;   - :MAY-EDIT decides whether the caller may change a definition. Without it, an operator may
;;;;     change any, and a user a persona whose owner is :USER and a team written here with no member
;;;;     the user cannot see.
;;;;   - A team's brief is part of each member's instructions. So a user's copy of a team leaves out the
;;;;     members the user cannot see: with them, the user could write instructions for an operator's
;;;;     persona, which may have tools the user's do not.
;;;;   - A user cannot change the fields in :LOCKED. They are not in the form, and a posted value
;;;;     for one is ignored.
;;;;   - A tool or a corpus the app does not offer, or that its rules exclude, cannot be added.
;;;;
;;;; THE LIBRARY MAY DEPEND ON THE REQUEST. With one library for everyone, each user sees and, by
;;;; the default :MAY-EDIT, can change every other user's personas. An app with accounts passes a
;;;; function that returns the signed-in user's own library.
;;;;
;;;; A POST MUST COME FROM THE APP'S OWN PAGES. One from another site is refused by its
;;;; Sec-Fetch-Site or Origin header. The app's CSRF middleware (HYPERION/CSRF:WRAP-CSRF) works too:
;;;; each form carries its token.
;;;;
;;;; TWO PEOPLE EDITING ONE DEFINITION. A form carries the version it was opened at. When another
;;;; save has changed it since, the post is answered 409 with the form as it was sent and a
;;;; message, and saving again replaces the other change. The editor holds a lock while it compares
;;;; and saves, so this holds within one process.

(cl:defpackage #:praxeon/persona-ui
  (:use #:cl)
  (:local-nicknames (#:p #:praxeon/persona)
                    (#:form #:hyperion/kit/form)
                    (#:page #:hyperion/kit/page)
                    (#:http #:hyperion/http)
                    (#:actor #:praxeon/actor)
                    (#:rnd #:aion/random)
                    (#:log #:aion/log)
                    (#:spin #:spinneret)
                    (#:bt #:bordeaux-threads))
  (:documentation
   "Pages an app embeds to create and edit personas and teams (#1547): MAKE-PERSONA-EDITOR,
    EDITOR-APP, WRAP-EDITOR.")
  (:export #:make-persona-editor #:editor-app #:wrap-editor #:*default-labels*))

(in-package #:praxeon/persona-ui)

;;; --- the words on the pages -------------------------------------------------------------

(defparameter *default-labels*
  '(:personas "Personas" :teams "Teams" :new-persona "New persona" :new-team "New team"
    :no-personas "There are no personas yet." :no-teams "There are no teams yet."
    :edited "edited here" :authored "written here" :operator-only "operators only"
    :save "Save" :cancel "Cancel" :list "Personas and teams"
    :duplicate "Duplicate" :revert "Go back to the app's version" :delete "Delete"
    :revert-text "Your changes to this will be lost."
    :delete-text "This cannot be undone."
    :copy-name "~A (copy)"
    :saved "Saved." :error "Error" :warning "Warning"
    :not-saved "This was not saved. Correct the errors and save it again."
    :changed-since "Somebody else has changed this since you opened it. Saving again replaces their change with yours."
    :read-only "You can read this and duplicate it, but not change it."
    :shipped-changed "The app has a newer version of this than the one you changed."
    :not-shipped "The app no longer has this. Your version keeps working."
    :hidden-members "Members you cannot see, which stay in the team: ~D"
    :left-out "Members you cannot see, which are not in your copy: ~D"
    :rules "The app's rules, which come before every persona"
    :empty "empty" :not-offered "~A (not available in this app)" :no-colour "Use the app's colour"
    :first-member "The first member"
    :user "Users" :operator "Operators only" :system "The app"
    :owner-user "Users"
    :name "Name" :title "Title" :summary "Summary" :accent "Colour" :icon "Icon"
    :role "Role" :expertise "Expertise" :tone "Tone" :must-not "What it must not do"
    :brief "Further instructions" :samples "Sample prompts" :means "Tools"
    :corpora "Collections of documents" :model "Model" :visibility "Who can see it"
    :owner "Who owns it" :members "Members" :lead "Who starts the conversation"
    :help-summary "One sentence, shown where a persona is chosen."
    :help-icon "The name of one of the app's icons. Without it, initials are shown."
    :help-role "What it is for, and for whom. Write to it: \"You edit drafts.\""
    :help-must-not "One rule on each line."
    :help-samples "One prompt on each line, as a user would write it."
    :help-means "It can use only the tools ticked here."
    :help-corpora "It can search only the collections ticked here."
    :help-model "Leave it empty for the user's own choice."
    :try "Try it" :not-tried "This was not tried. Correct the errors first."
    :no-trial-model "This cannot be tried now: there is no model to run it on."
    :no-trial-samples "Write a sample prompt first. Trying a persona runs its sample prompts."
    :trial-title "Try ~A" :trial-model "Model: ~A." :trial-local "It runs on this computer."
    :trial-remote "It does not run on this computer, so the persona and the prompts are sent to its service."
    :trial-cost "At most ~D calls of the model, and about ~:D tokens."
    :trial-effects "Each prompt below starts a new conversation. Nothing is saved, and a tool that could change something is not run."
    :trial-skipped "Sample prompts that are not run, because there are too many: ~D."
    :trial-agree "I agree that this may cost money or use some of my plan."
    :trial-must-agree "Tick the box to say that you agree to the cost."
    :trial-busy "Too many trials are running, yours or other people's. Start this one again when one has ended."
    :trial-start "Start" :trial-stop "Stop" :trial-edit "Back to the form"
    :trial-running "Running: ~D of ~D prompts are done. This page shows each reply when it is ready."
    :trial-ended "The trial has ended. It used about ~:D tokens."
    :trial-unsaved "This draft has not been saved."
    :trial-wrapped-up "It used all its calls, and answered with what it had."
    :trial-truncated "The reply was cut off, because it was too long. What a model writes while it reasons counts too."
    :trial-halted "The app stopped this reply." :trial-over-budget "Stopped: the trial reached its limit."
    :trial-cancelled "Stopped." :trial-failed "This failed: the model's service gave an error."
    :trial-not-run "Not run."
    :trial-tools "Tools it called:" :trial-tool-not-run "~A (not run)"
    :trial-rules "The app's rules"
    :trial-conflicts "The model thinks that the persona contradicts the rules. It can be wrong:"
    :trial-no-conflicts "The model found nothing in the persona that contradicts the rules. It can be wrong."
    :trial-rules-not-checked "The persona was not compared with the rules.")
  "The text on the pages, by key. An app passes its own plist, such as a translation, as
MAKE-PERSONA-EDITOR's :LABELS; a key it leaves out takes the text here.")

;;; --- the fields of the forms --------------------------------------------------------------

(defparameter +persona-fields+
  '((:name :text p:persona-name) (:title :text-by-locale p:persona-title)
    (:summary :text-by-locale p:persona-summary :help-summary)
    (:accent :colour p:persona-accent) (:icon :text p:persona-icon :help-icon)
    (:role :area p:persona-role :help-role) (:expertise :area p:persona-expertise)
    (:tone :area p:persona-tone) (:must-not :lines p:persona-must-not :help-must-not)
    (:brief :area p:persona-brief) (:samples :lines p:persona-samples :help-samples)
    (:means :offered p:persona-means :help-means) (:corpora :offered p:persona-corpora :help-corpora)
    (:model :text p:persona-model :help-model)
    (:visibility (:user :operator) p:persona-visibility) (:owner (:user :system) p:persona-owner))
  "The form of a persona: each field's name, which is also a finding's, its kind, its accessor and the
label of its help.")

(defparameter +team-fields+
  '((:name :text p:team-name) (:title :text-by-locale p:team-title)
    (:summary :text-by-locale p:team-summary :help-summary)
    (:accent :colour p:team-accent) (:icon :text p:team-icon :help-icon)
    (:members :members p:team-members) (:lead :lead p:team-lead) (:brief :area p:team-brief)))

;;; --- the editor -------------------------------------------------------------------------

(defstruct (editor (:constructor %make-editor))
  prefix library caller layout locales locale means corpora excluded-means rules budget count-tokens
  locked may-edit may-create labels finding-text trial person
  (lock (bt:make-lock "praxeon/persona-ui"))
  ;; The trials of persona-ui-trial.lisp, newest first.
  (trials '()) (trials-lock (bt:make-lock "praxeon/persona-ui trials")))

(defun %prefix-p (prefix)
  (and (stringp prefix) (> (length prefix) 1) (char= #\/ (char prefix 0))
       (char/= #\/ (char prefix (1- (length prefix))))
       (null (search "//" prefix))
       (every (lambda (c) (or (and (alphanumericp c) (< (char-code c) 128)) (find c "/-_."))) prefix)))

(defun %check-pairs (pairs what)
  (unless (and (listp pairs)
               (every (lambda (x) (and (consp x) (stringp (first x)) (consp (rest x)) (stringp (second x)))) pairs))
    (error "praxeon/persona-ui: ~A must be a list of (NAME TEXT), two strings each, not ~S." what pairs))
  pairs)

(defun make-persona-editor (&key library caller layout locales (prefix "/personas") locale means corpora
                              excluded-means rules budget count-tokens
                              (locked '(:visibility :owner :model)) may-edit
                              (may-create (constantly t)) labels (finding-text #'p:finding-message)
                              trial person)
  "An editor of an app's personas and teams, for EDITOR-APP. Signals when an argument is missing or not
as described here.

  LIBRARY         a PRAXEON/PERSONA library, or a function of the request's env that returns one. An app
                  with accounts needs the function, or its users can change each other's personas.
  CALLER          a function of the env: :USER, :OPERATOR, or NIL to refuse the request.
  LAYOUT          a function of the env, the page's title and a function that writes the contents into
                  SPINNERET:*HTML*. It returns the whole page as a string. The page needs the
                  stylesheets of Bulma and of hyperion/kit.
  LOCALES         the languages texts are written in, a list of (LOCALE NAME), the app's default first.
  PREFIX          where the pages are, such as \"/settings/personas\".
  LOCALE          a function of the env: the reader's locale, for the titles in the lists.
  MEANS, CORPORA  what the app offers, each a list of (NAME TEXT).
  EXCLUDED-MEANS, RULES, BUDGET, COUNT-TOKENS
                  as in PRAXEON/PERSONA:CHECK-PERSONA. RULES is shown on the forms, read-only.
  LOCKED          the fields a user cannot change, as keywords such as :MODEL.
  MAY-EDIT        a function of the env and a persona or team: whether the caller may change it. See this
                  file's header for the default.
  MAY-CREATE      a function of the env: whether the caller may write a new one.
  LABELS          the pages' text, as *DEFAULT-LABELS*.
  FINDING-TEXT    a function of a finding that returns its text, for an app that translates them.
  TRIAL           a function of the env and a draft persona. It returns a plist of PRAXEON/PERSONA:PLAN-TRIAL's
                  arguments, :RESOLVER and :POLICY at least, or NIL when there is no model for this caller. With
                  it, a persona's form has a button that runs the draft's sample prompts. RULES, CALLER and
                  EXCLUDED-MEANS are the editor's.
  PERSON          a function of the env that returns who the caller is, such as an account's id, compared with
                  EQUAL. Nobody can open or start another person's trial. It is required with TRIAL when
                  LIBRARY is a function, because the app then has accounts."
  (unless (or (p:library-p library) (functionp library))
    (error "praxeon/persona-ui: LIBRARY must be a library or a function of the env, not ~S." library))
  (unless (functionp caller) (error "praxeon/persona-ui: CALLER must be a function of the env."))
  (unless (functionp layout) (error "praxeon/persona-ui: LAYOUT must be a function of the env, a title and a writer."))
  (unless (%prefix-p prefix)
    (error "praxeon/persona-ui: PREFIX must be a path such as \"/personas\", with no slash at its end, not ~S." prefix))
  (unless (%check-pairs locales "LOCALES") (error "praxeon/persona-ui: LOCALES needs at least one language."))
  (loop for (name value) in `(("TRIAL" ,trial) ("PERSON" ,person))
        do (unless (or (null value) (functionp value))
             (error "praxeon/persona-ui: ~A must be a function, not ~S." name value)))
  (when (and trial (functionp library) (null person))
    (error "praxeon/persona-ui: with TRIAL and a LIBRARY for each request, pass PERSON, a function that says who the caller is."))
  (let ((unknown (set-difference locked (append (mapcar #'first +persona-fields+) (mapcar #'first +team-fields+)))))
    (when unknown (error "praxeon/persona-ui: LOCKED names no field of a persona or a team: ~S." unknown)))
  (%make-editor :prefix prefix :library library :caller caller :layout layout :locales locales
                :locale (or locale (constantly (first (first locales))))
                :means (%check-pairs means "MEANS") :corpora (%check-pairs corpora "CORPORA")
                :excluded-means excluded-means :rules rules :budget budget :count-tokens count-tokens
                :locked locked :may-edit may-edit :may-create may-create :labels labels
                :finding-text finding-text :trial trial :person person))

(defstruct (request (:conc-name %r-))
  "One request: the EDITOR, the ENV, the LIBRARY it uses, and who the CALLER is."
  editor env library caller)

(defun %label (r key)
  (or (getf (editor-labels (%r-editor r)) key) (getf *default-labels* key)
      (error "praxeon/persona-ui: there is no label ~S" key)))

(defun %url (r &rest parts)
  (format nil "~A~{/~A~}" (editor-prefix (%r-editor r)) parts))

;;; --- a persona and a team, as one kind of thing ------------------------------------------

(defun %fields (definition) (if (p:team-p definition) +team-fields+ +persona-fields+))
(defun %kind (definition) (if (p:team-p definition) "team" "persona"))
(defun %name (d) (if (p:team-p d) (p:team-name d) (p:persona-name d)))
(defun %default-locale (d) (if (p:team-p d) (p:team-locale d) (p:persona-locale d)))
(defun %version (d) (if (p:team-p d) (p:team-version d) (p:persona-version d)))

(defun %shown (r definition key)
  (p:localized (funcall (second (assoc key (if (p:team-p definition)
                                               '((:title p:team-title) (:summary p:team-summary))
                                               '((:title p:persona-title) (:summary p:persona-summary)))))
                        definition)
               (funcall (editor-locale (%r-editor r)) (%r-env r)) (%default-locale definition)))

(defun %personas (r)
  "The personas the caller may see."
  (remove-if-not (lambda (x) (p:visible-p x (%r-caller r))) (p:list-personas (%r-library r))))

(defun %visible-member-p (r id)
  "Whether the caller may see the member ID. One that does not exist is not hidden, so that the caller can
take it out."
  (let ((persona (p:resolve-persona (%r-library r) id)))
    (or (null persona) (p:visible-p persona (%r-caller r)))))

(defun %hidden-members (r team)
  "How many of TEAM's members the caller may not see."
  (count-if-not (lambda (id) (%visible-member-p r id)) (p:team-members team)))

(defun %visible-p (r definition)
  (if (p:team-p definition)
      (or (eq (%r-caller r) :operator)
          (some (lambda (id) (%visible-member-p r id)) (p:team-members definition)))
      (p:visible-p definition (%r-caller r))))

(defun %find (r kind id)
  "The definition of KIND with ID that the caller may see, or NIL."
  (let ((d (if (string= kind "team") (p:resolve-team (%r-library r) id) (p:resolve-persona (%r-library r) id))))
    (and d (%visible-p r d) d)))

(defun %shipped-p (r definition)
  (find (p:definition-id definition)
        (if (p:team-p definition) (p:library-teams (%r-library r)) (p:library-shipped (%r-library r)))
        :key #'p:definition-id :test #'string=))

(defun %may-edit-p (r definition)
  (let ((may-edit (editor-may-edit (%r-editor r))))
    (cond (may-edit (funcall may-edit (%r-env r) definition))
          ((eq (%r-caller r) :operator) t)
          ((p:team-p definition)
           (and (eq (p:team-origin definition) :authored) (zerop (%hidden-members r definition))))
          (t (eq (p:persona-owner definition) :user)))))

(defun %may-create-p (r) (funcall (editor-may-create (%r-editor r)) (%r-env r)))

(defun %locked-p (r field)
  (and (eq (%r-caller r) :user) (member field (editor-locked (%r-editor r))) t))

(defun %blank (r kind)
  (let ((locale (first (first (editor-locales (%r-editor r))))))
    (if (string= kind "team")
        (p:make-team :id "new" :locale locale :origin :authored)
        (p:make-persona :id "new" :locale locale :owner :user :origin :authored))))

(defun %copy (r definition)
  "A new definition filled from DEFINITION. What a user copies is the user's own, so a copy of a team has
only the members the caller may see: its brief is part of each member's instructions."
  (let ((name (format nil (%label r :copy-name) (%name definition))))
    (if (p:team-p definition)
        (let ((c (p:copy-team definition)))
          (setf (p:team-id c) "new" (p:team-name c) name (p:team-origin c) :authored
                (p:team-members c) (remove-if-not (lambda (id) (%visible-member-p r id)) (p:team-members c)))
          (unless (member (p:team-lead c) (p:team-members c) :test #'string=) (setf (p:team-lead c) ""))
          c)
        (let ((c (p:copy-persona definition)))
          (setf (p:persona-id c) "new" (p:persona-name c) name (p:persona-origin c) :authored
                (p:persona-owner c) :user)
          c))))

(defun %findings (r d)
  "What the checks find in D. They are given only the personas the caller may see, so that no finding names
another one; a team's members are checked against all."
  (let ((e (%r-editor r)))
    (if (p:team-p d)
        (p:check-team d (p:list-personas (%r-library r)) :rules (editor-rules e) :budget (editor-budget e)
                                                         :count-tokens (editor-count-tokens e))
        (p:check-persona d :means (mapcar #'first (editor-means e)) :corpora (mapcar #'first (editor-corpora e))
                           :excluded-means (editor-excluded-means e) :others (%personas r)
                           :rules (editor-rules e) :budget (editor-budget e)
                           :count-tokens (editor-count-tokens e)))))

(defun %blocking-p (findings) (find :blocking findings :key #'p:finding-severity))

(defun %save (r d new-p)
  "Store D and return what was stored."
  (let ((library (%r-library r)) (team-p (p:team-p d)))
    (cond (new-p (if team-p (p:author-team library d) (p:author-persona library d)))
          ((%shipped-p r d) (if team-p (p:edit-team library d) (p:edit-persona library d)))
          (t (if team-p (p:update-team library d) (p:update-persona library d))))))

;;; --- a field's choices ---------------------------------------------------------------------

(defun %offered (r field names)
  "The options for FIELD, :MEANS or :CORPORA: what the app offers and its rules do not exclude, and after
them each of NAMES, the definition's own, that is not among those."
  (let* ((e (%r-editor r))
         (offered (if (eq field :means)
                      (remove-if (lambda (o) (member (first o) (editor-excluded-means e) :test #'string=))
                                 (editor-means e))
                      (editor-corpora e))))
    (append (mapcar (lambda (o) (list (first o) (second o))) offered)
            (loop for name in names
                  unless (find name offered :key #'first :test #'string=)
                    collect (list name (format nil (%label r :not-offered) name))))))

(defun %member-options (r members)
  "The options for a team's members: the personas the caller may see, then each of MEMBERS that does not
exist."
  (append (mapcar (lambda (x) (list (p:persona-id x) (p:persona-name x))) (%personas r))
          (loop for id in members
                unless (p:resolve-persona (%r-library r) id)
                  collect (list id (format nil (%label r :not-offered) id)))))

(defun %locales (r base field)
  "The locales FIELD is edited in: the app's, then any other that BASE has a text in, so that no text is
lost by saving."
  (let* ((locales (mapcar (lambda (l) (list (first l) (second l))) (editor-locales (%r-editor r))))
         (own (cons (%default-locale base) (mapcar #'car (funcall (third field) base)))))
    (append locales
            (loop for tag in (remove-duplicates own :test #'string= :from-end t)
                  unless (find tag locales :key #'first :test #'string=) collect (list tag tag)))))

;;; --- reading a form ------------------------------------------------------------------------

(defun %read-field (r base field body)
  "FIELD's value in BODY, the posted form of BASE. What a form this caller was given could not have sent
gives BASE's value."
  (destructuring-bind (name kind reader &rest help) field
    (declare (ignore help))
    (let ((posted (string-downcase (symbol-name name))) (old (funcall reader base)))
      (flet ((locales (kind)
               (form:form-locales body posted (mapcar #'first (%locales r base field)) :kind kind))
             (choices (options)
               (remove-if-not (lambda (v) (find v options :key #'first :test #'string=))
                              (remove-duplicates (http:form-params body posted) :test #'string= :from-end t))))
        (cond
          ((%locked-p r name) old)
          ((consp kind) (or (find (http:form-param body posted) kind :test #'string-equal) old))
          (t (ecase kind
               (:text (string-trim '(#\Space #\Tab) (or (form:form-text body posted) "")))
               ((:text-by-locale :area) (locales :area))
               (:lines (locales :lines))
               (:colour (or (form:form-colour body posted) old))
               (:offered (choices (%offered r name old)))
               (:members
                ;; The order a team already has is kept; the members added now come after.
                (let ((ticked (choices (%member-options r old))))
                  (append (remove-if (lambda (id) (and (%visible-member-p r id) (not (member id ticked :test #'string=))))
                                     old)
                          (remove-if (lambda (id) (member id old :test #'string=)) ticked))))
               (:lead ;; The form leaves this field out when the caller may not see who leads.
                      (let ((lead (http:form-param body posted)))
                        (if (and lead (or (string= lead "")
                                          (find lead (%member-options r (p:team-members base))
                                                :key #'first :test #'string=)))
                            lead
                            old))))))))))

(defun %draft (r base body)
  "BASE with the values posted in BODY."
  (let ((draft (if (p:team-p base) (p:copy-team base) (p:copy-persona base))))
    (dolist (field (%fields base) draft)
      (funcall (fdefinition `(setf ,(third field))) (%read-field r base field body) draft))))

;;; --- writing the pages -----------------------------------------------------------------------

(defun %respond (r status title contents &optional headers)
  (let ((form:*problem-labels* (list :error (%label r :error) :warning (%label r :warning))))
    (list status (list* :content-type "text/html; charset=utf-8" :cache-control "no-store" headers)
          (list (funcall (editor-layout (%r-editor r)) (%r-env r) title
                         (lambda ()
                           (spin:with-html (:div :class "hy-persona-editor" (funcall contents)))))))))

(defun %redirect (url)
  (list 303 (list :location url :cache-control "no-store") (list "")))

(defun %plain (status text &rest headers)
  (list status (list* :content-type "text/plain; charset=utf-8" headers) (list text)))

(defun %problems (r findings field)
  "FINDINGS on FIELD, a string, as hyperion/kit/form's problems."
  (loop for f in findings
        when (string= field (p:finding-field f))
          collect (list (if (eq (p:finding-severity f) :blocking) :error :warning)
                        (funcall (editor-finding-text (%r-editor r)) f))))

(defun %write-field (r d field findings read-only)
  (destructuring-bind (name kind reader &optional help) field
    (unless (%locked-p r name)
      (let* ((posted (string-downcase (symbol-name name))) (label (%label r name))
             (value (funcall reader d)) (problems (%problems r findings posted))
             (common (list :help (and help (%label r help)) :problems problems)))
        (flet ((by-locale (kind)
                 (let ((default (%default-locale d)))
                   (form:locale-fields posted label value (%locales r d field)
                                       :default default :kind kind :help (and help (%label r help))
                                       :problems (and problems (list (cons default problems)))
                                       :readonly read-only :empty-label (%label r :empty)))))
          (if (consp kind)
              (apply #'form:select-field posted label
                     (loop for k in kind
                           collect (list (string-downcase (symbol-name k))
                                         (%label r (if (and (eq name :owner) (eq k :user)) :owner-user k))))
                     :selected (string-downcase (symbol-name value)) :disabled read-only common)
              (ecase kind
                (:text (apply #'form:text-field posted label value :readonly read-only common))
                (:text-by-locale (by-locale :text))
                (:area (by-locale :area))
                (:lines (by-locale :lines))
                (:colour (apply #'form:colour-field posted label value :disabled read-only
                                                                       :none-label (%label r :no-colour) common))
                (:offered
                 (let ((options (%offered r name value)))
                   (when options
                     (apply #'form:checkbox-group posted label options :checked value :disabled read-only common))))
                (:members
                 (let ((hidden (%hidden-members r d)))
                   (form:checkbox-group posted label (%member-options r value)
                                        :checked value :disabled read-only :problems problems
                                        :help (and (plusp hidden)
                                                   (format nil (%label r :hidden-members) hidden)))))
                (:lead
                 (let ((options (cons (list "" (%label r :first-member)) (%member-options r (p:team-members d)))))
                   ;; A lead the caller may not see is not named; leaving the field out keeps it.
                   (when (find value options :key #'first :test #'string=)
                     (apply #'form:select-field posted label options :selected value :disabled read-only
                            common)))))))))))

(defun %other-problems (r d findings)
  "The problems of FINDINGS that no field on this caller's form shows."
  (let ((shown (loop for (name) in (%fields d)
                     unless (%locked-p r name) collect (string-downcase (symbol-name name)))))
    (loop for f in findings
          unless (member (p:finding-field f) shown :test #'string=)
            append (%problems r (list f) (p:finding-field f)))))

(defun %link (href text &optional (class "button"))
  (spin:with-html (:a :class class :href href text)))

(defun %header (title &rest options)
  "The page's header, with a space under it."
  (spin:with-html (:div :class "block" (apply #'page:page-header title options))))

(defun %note (text &optional (role "note"))
  "A message above the form. An \"alert\" says that nothing was saved, and looks like a field's error."
  (spin:with-html
    (:div :class "notification" :role role
      (:p :class (and (string= role "alert") "hy-problem is-error") text))))

(defun %form-page (r d &key (status 200) findings new-p from message version (left-out 0)
                          (name (%name d)))
  "The form of D. NEW-P when saving makes a new definition, and FROM is the id it was filled from. MESSAGE
is announced. VERSION is the version the form was opened at, and NAME the heading: the saved name, when D is
a draft in which it may be empty. LEFT-OUT is how many members of a copied team are not in the copy."
  (let* ((kind (%kind d)) (id (p:definition-id d))
         (read-only (not (or new-p (%may-edit-p r d))))
         (title (if new-p
                    (%label r (if (p:team-p d) :new-team :new-persona))
                    name))
         (action (cond (from (%url r kind from "duplicate")) (new-p (%url r kind "new")) (t (%url r kind id)))))
    (%respond r status title
      (lambda ()
        (%header title :breadcrumbs (list (cons (%label r :list) (%url r)) (cons title nil)))
        (when message (%note message (if (= status 200) "status" "alert")))
        (when (plusp left-out) (%note (format nil (%label r :left-out) left-out)))
        (unless new-p
          (when read-only (%note (%label r :read-only)))
          (when (eq (p:definition-origin d) :edited)
            (case (nth-value 1 (if (p:team-p d)
                                   (p:team-diff (%r-library r) id)
                                   (p:persona-diff (%r-library r) id)))
              (:changed (%note (%label r :shipped-changed)))
              (:not-shipped (%note (%label r :not-shipped)))))
          (spin:with-html
            (:div :class "buttons"
              (when (%may-create-p r) (%link (%url r kind id "duplicate") (%label r :duplicate)))
              (unless read-only
                (case (p:definition-origin d)
                  (:edited (when (%shipped-p r d) (%link (%url r kind id "revert") (%label r :revert))))
                  (:authored (%link (%url r kind id "delete") (%label r :delete))))))))
        (let ((others (%other-problems r d findings)))
          (when others
            (spin:with-html
              (:ul :class "hy-field-problems"
                (loop for (severity text) in others
                      do (spin:with-html
                           (:li :class (if (eq severity :error) "hy-problem is-error" "hy-problem is-warning")
                             text)))))))
        (when (editor-rules (%r-editor r))
          (spin:with-html
            (:details :class "block"
              (:summary (%label r :rules))
              (:pre (editor-rules (%r-editor r))))))
        (spin:with-html
          (:form :method "post" :action action
            (when version (:input :type "hidden" :name "version" :value version))
            (dolist (field (%fields d)) (%write-field r d field findings read-only))
            (when (or (not read-only) (%may-try-p r d))
              (:div :class "buttons"
                (unless read-only (:button :type "submit" :class "button is-primary" (%label r :save)))
                (when (%may-try-p r d)
                  (:button :type "submit" :class "button" :formaction (%trial-url r d new-p from) (%label r :try)))
                (unless read-only (%link (%url r) (%label r :cancel)))))))))))

(defun %list-section (r heading definitions kind new-label none-label)
  (spin:with-html
    (:section :class "block content"
      (:h2 heading)
      (if definitions
          (:ul
            (dolist (d definitions)
              (spin:with-html
                (:li (%link (%url r kind (p:definition-id d)) (%name d) "is-underlined")
                     (:span " " (%shown r d :title))
                     (let ((marks (append (case (p:definition-origin d)
                                            (:edited (list (%label r :edited)))
                                            (:authored (list (%label r :authored))))
                                          (when (and (p:persona-p d) (eq (p:persona-visibility d) :operator))
                                            (list (%label r :operator-only))))))
                       (dolist (mark marks) (spin:with-html (:span :class "tag ml-2" mark))))))))
          (:p none-label))
      (when (%may-create-p r) (%link (%url r kind "new") new-label)))))

(defun %list-page (r)
  (%respond r 200 (%label r :list)
    (lambda ()
      (%header (%label r :list))
      (%list-section r (%label r :personas) (%personas r) "persona" (%label r :new-persona) (%label r :no-personas))
      (%list-section r (%label r :teams) (remove-if-not (lambda (d) (%visible-p r d)) (p:list-teams (%r-library r)))
                     "team" (%label r :new-team) (%label r :no-teams)))))

(defun %confirm-page (r d action label text)
  "The page that asks before ACTION, \"revert\" or \"delete\". It is a page and not a dialog, so that it needs
no script."
  (let ((kind (%kind d)) (id (p:definition-id d)))
    (%respond r 200 label
      (lambda ()
        (%header label :breadcrumbs (list (cons (%label r :list) (%url r)) (cons (%name d) (%url r kind id))
                                                   (cons label nil)))
        (spin:with-html
          (:p (:strong (%name d)))
          (:p :class "block" text)
          (:form :method "post" :action (%url r kind id action)
            (:div :class "buttons"
              (%link (%url r kind id) (%label r :cancel))
              (:button :type "submit" :class "button is-danger" label))))))))

;;; --- the requests ----------------------------------------------------------------------------

(defun %not-found () (%plain 404 "Not found."))
(defun %forbidden () (%plain 403 "Forbidden."))

(defun %post-form (r base &key new-p from (left-out 0))
  "Save the posted form of BASE, or answer with the form and what is wrong."
  (let* ((body (or (http:body-string (%r-env r)) "")) (draft (%draft r base body)) (version (%version base)))
    (flet ((again (status message findings)
             (%form-page r draft :status status :message message :findings findings
                                 :name (%name base) :left-out left-out
                                 :new-p new-p :from from :version (and (not new-p) version))))
      (let ((findings (%findings r draft)))
        (cond
          ((and (not new-p) (not (equal version (http:form-param body "version"))))
           (again 409 (%label r :changed-since) findings))
          ((%blocking-p findings) (again 422 (%label r :not-saved) findings))
          (t (let ((saved (%save r draft new-p)))
               (%redirect (format nil "~A?saved=1" (%url r (%kind saved) (p:definition-id saved)))))))))))

(defun %saved-p (env)
  (member "saved=1" (uiop:split-string (or (getf env :query-string) "") :separator "&") :test #'string=))

(defun %definition-request (r d action post-p)
  "Answer a request for the definition D, or for ACTION on it."
  (let* ((kind (%kind d)) (id (p:definition-id d)) (library (%r-library r)) (team-p (p:team-p d))
         (origin (p:definition-origin d)))
    (cond
      ((null action)
       (cond ((not post-p)
              (%form-page r d :findings (%findings r d) :version (%version d)
                              :message (and (%saved-p (%r-env r)) (%label r :saved))))
             ((%may-edit-p r d) (%post-form r d))
             (t (%forbidden))))
      ((string= action "duplicate")
       (cond ((not (%may-create-p r)) (%forbidden))
             (t (let ((left-out (if team-p (%hidden-members r d) 0)))
                  (if post-p
                      (%post-form r (%copy r d) :new-p t :from id :left-out left-out)
                      (%form-page r (%copy r d) :new-p t :from id :left-out left-out))))))
      ((and (string= action "revert") (eq origin :edited) (%shipped-p r d))
       (cond ((not (%may-edit-p r d)) (%forbidden))
             (post-p (if team-p (p:team-revert library id) (p:persona-revert library id))
                     (%redirect (%url r kind id)))
             (t (%confirm-page r d action (%label r :revert) (%label r :revert-text)))))
      ((and (string= action "delete") (eq origin :authored))
       (cond ((not (%may-edit-p r d)) (%forbidden))
             (post-p (if team-p (p:delete-team library id) (p:delete-persona library id))
                     (%redirect (%url r)))
             (t (%confirm-page r d action (%label r :delete) (%label r :delete-text)))))
      (t (%not-found)))))

(defun %route (r segments post-p)
  (destructuring-bind (&optional kind id action &rest more) segments
    (cond ((null kind) (if post-p (%plain 405 "Method not allowed." :allow "GET, HEAD") (%list-page r)))
          ((or more (null id) (not (member kind '("persona" "team") :test #'string=))) (%not-found))
          ((and (string= id "new") (null action))
           (cond ((not (%may-create-p r)) (%forbidden))
                 (post-p (%post-form r (%blank r kind) :new-p t))
                 (t (%form-page r (%blank r kind) :new-p t))))
          (t (let ((d (%find r kind id)))
               (if d (%definition-request r d action post-p) (%not-found)))))))

(defun %cross-site-p (env)
  "True when ENV is a browser's request from a page of another origin, as praxeon/web decides it:
Sec-Fetch-Site, which a page cannot set, and otherwise Origin against Host. A request with neither is from a
program."
  (let ((site (http:request-header env "sec-fetch-site"))
        (origin (http:request-header env "origin"))
        (host (http:request-header env "host")))
    (cond (site (not (string-equal site "same-origin")))
          (origin (not (and host (or (string-equal origin (concatenate 'string "https://" host))
                                     (string-equal origin (concatenate 'string "http://" host))))))
          (t nil))))

(defun %under-p (prefix path)
  (let ((n (length prefix)))
    (and (>= (length path) n) (string= prefix path :end2 n)
         (or (= n (length path)) (char= #\/ (char path n))))))

(defun editor-app (editor)
  "A Clack app that answers EDITOR's pages, all under its prefix (see this file's header), and 404 for any
other path."
  (lambda (env)
    (let* ((path (or (getf env :path-info) "/")) (prefix (editor-prefix editor))
           (method (getf env :request-method)) (post-p (eq method :post)))
      (cond
        ((not (%under-p prefix path)) (%not-found))
        ((not (member method '(:get :head :post))) (%plain 405 "Method not allowed." :allow "GET, HEAD, POST"))
        ((and post-p (%cross-site-p env)) (%plain 403 "Forbidden: a request from another site."))
        (t
         (let ((caller (funcall (editor-caller editor) env)))
           (if (null caller)
               (%forbidden)
               (let* ((library (editor-library editor))
                      (r (make-request :editor editor :env env :caller (ecase caller ((:user :operator) caller))
                                       :library (if (functionp library) (funcall library env) library)))
                      (segments (remove "" (uiop:split-string (subseq path (length prefix)) :separator "/")
                                        :test #'string=)))
                 (cond ((%trial-segments-p segments) (%trial-route r segments post-p))
                       (post-p (bt:with-lock-held ((editor-lock editor)) (%route r segments t)))
                       (t (%route r segments nil)))))))))))

(defun wrap-editor (editor app)
  "A Clack app that sends requests under EDITOR's prefix to EDITOR-APP and the rest to APP."
  (let ((editor-app (editor-app editor)) (prefix (editor-prefix editor)))
    (lambda (env)
      (funcall (if (%under-p prefix (or (getf env :path-info) "/")) editor-app app) env))))
