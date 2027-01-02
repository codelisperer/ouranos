;;;; persona-tests.lisp --- praxeon/persona: the file, the canonical text and version, validation,
;;;; the store and the library (#1547).

(cl:defpackage #:praxeon/persona/tests
  (:use #:cl #:fiveam)
  (:local-nicknames (#:p #:praxeon/persona))
  (:export #:run-tests))

(in-package #:praxeon/persona/tests)

(def-suite persona :description "praxeon/persona (#1547).")
(in-suite persona)

(defun run-tests ()
  (let ((result (run 'persona)))
    (explain! result)
    (results-status result)))

(defparameter +editor+
  "format: 1
id: editor
locale: en
name: Vera Lind
title: Editor
title[ru]: Редактор
summary: Reads a draft and says what to cut.
accent: #3366cc
visibility: user
owner: system
means: search, read-document

--- role
You edit drafts for clarity.

--- role [ru]
Вы редактируете черновики.

--- must-not
Rewrite the user's sentences.
Invent quotations.

--- samples
Shorten this paragraph.
")

(defun editor (&rest changes)
  "The editor persona, with CHANGES, alternating accessor names and values, applied."
  (let ((p (p:parse-persona +editor+)))
    (loop for (slot value) on changes by #'cddr
          do (funcall (fdefinition `(setf ,slot)) value p))
    p))

(defun crlf (text)
  (with-output-to-string (out)
    (loop for c across text
          do (if (char= c #\Newline) (progn (write-char #\Return out) (write-char #\Newline out))
                 (write-char c out)))))

;;; --- the file -------------------------------------------------------------------------

(test a-definition-file-is-read-into-the-record
  (let ((e (editor)))
    (is (equal "editor" (p:persona-id e)))
    (is (equal "en" (p:persona-locale e)))
    (is (equal "Vera Lind" (p:persona-name e)))
    (is (equal '(("en" . "Editor") ("ru" . "Редактор")) (p:persona-title e)))
    (is (equal "Редактор" (p:localized (p:persona-title e) "ru" "en")))
    (is (equal "Editor" (p:localized (p:persona-title e) "de" "en")) "a missing locale falls back")
    (is (equal '("search" "read-document") (p:persona-means e)))
    (is (equal '(("en" "Rewrite the user's sentences." "Invent quotations.")) (p:persona-must-not e)))
    (is (equal '(("en" . "You edit drafts for clarity.") ("ru" . "Вы редактируете черновики."))
               (p:persona-role e)))
    (is (eq :user (p:persona-visibility e)))
    (is (eq :system (p:persona-owner e)))))

(defvar *marker* (list nil)
  "Set to :EVALUATED, in the car, by the #. form in the reader test, if it is ever evaluated.")

(test the-file-is-not-read-with-the-lisp-reader
  (setf *marker* (list nil))
  (let* ((*read-eval* t)
         (marker *marker*)
         (text (concatenate 'string +editor+
                            "--- brief
#.(setf (car praxeon/persona/tests::*marker*) :evaluated)
#+sbcl only-on-sbcl
")))
    (let ((e (p:parse-persona text)))
      (is (equal "#.(setf (car praxeon/persona/tests::*marker*) :evaluated)
#+sbcl only-on-sbcl"
                 (p:localized (p:persona-brief e) "en" "en"))
          "the section comes back as the text it was")
      (is (null (car marker)) "nothing in it was evaluated"))
    ;; Control: the same text given to the Lisp reader with *READ-EVAL* on is evaluated, so the
    ;; check above would see it if PARSE-PERSONA used the reader.
    (read-from-string "#.(setf (car praxeon/persona/tests::*marker*) :evaluated)")
    (is (eq :evaluated (car marker)) "the control: the reader evaluates #.")))

(test a-file-that-is-not-a-definition-is-refused-with-its-line
  (dolist (case `(("format: 1
colour: red
" "colour" 2)
                  ("format: 1
id: a
id: b
" "id" 3)
                  ("id[ru]: a
" "id" 1)
                  ("format 1
" nil 1)
                  ("format: 1

stray text
" nil 3)
                  ("format: 1

--- mood
x
" "mood" 3)
                  ("format: 1

--- role
a
--- role
b
" "role" 5)))
    (destructuring-bind (text field line) case
      (handler-case (progn (p:parse-persona text :source "t.persona")
                           (fail "~S was accepted" text))
        (p:persona-file-invalid (c)
          (is (equal field (p:persona-file-invalid-field c)) "the field for ~S" text)
          (is (eql line (p:persona-file-invalid-line c)) "the line for ~S" text)))))
  (signals p:persona-file-invalid (p:parse-persona "visibility: everyone
")))

;;; --- the canonical text and the version ----------------------------------------------------

(test the-canonical-text-follows-the-fixed-order
  (is (equal "format: 1
id: editor
locale: en
name: Vera Lind
title: Editor
title[ru]: Редактор
summary: Reads a draft and says what to cut.
accent: #3366cc
visibility: user
owner: system
means: read-document, search

--- role
You edit drafts for clarity.

--- role [ru]
Вы редактируете черновики.

--- must-not
Rewrite the user's sentences.
Invent quotations.

--- samples
Shorten this paragraph.
"
             (p:persona-text (editor)))))

(test two-editors-saving-the-same-persona-get-the-same-version
  (let ((v (p:persona-version (editor)))
        (messy "id: editor
format: 1
summary: Reads a draft and says what to cut.
title[ru]: Редактор
name: Vera Lind
locale: en
title: Editor
means: search,  read-document, search
accent: #3366cc
owner: system
visibility: user


--- samples
Shorten this paragraph.

--- must-not

Rewrite the user's sentences.

Invent quotations.
--- role [ru]
Вы редактируете черновики.
--- role


You edit drafts for clarity.

"))
    (is (= 64 (length v)))
    (is (equal v (p:persona-version (p:parse-persona (crlf +editor+)))) "CRLF line endings")
    (is (equal v (p:persona-version (p:parse-persona (string-right-trim '(#\Newline) +editor+))))
        "no final newline")
    (is (equal v (p:persona-version (p:parse-persona messy)))
        "another order, trailing spaces and tabs, blank lines, a repeated allowlist entry")
    (is (equal v (p:persona-version (p:parse-persona (p:persona-text (editor)))))
        "the canonical text reads back to the same version")
    ;; Controls: one changed word, and a changed item order, each change the version.
    (is (not (equal v (p:persona-version (p:parse-persona
                                          (uiop:frob-substrings +editor+ '("clarity") "brevity"))))))
    (is (not (equal v (p:persona-version
                       (editor 'p:persona-must-not '(("en" "Invent quotations."
                                                      "Rewrite the user's sentences.")))))))
    (is (equal (p:persona-version (editor 'p:persona-origin :edited 'p:persona-base-version "x")) v)
        "where a definition came from is not part of its version")))

;;; --- validation -----------------------------------------------------------------------------

(defun codes (persona)
  (mapcar (lambda (f) (list (p:finding-code f) (p:finding-field f))) (p:validate-persona persona)))

(test each-structural-rule-has-a-finding
  (is (null (p:validate-persona (editor))) "the control: a good definition has none")
  (is (equal '((:bad-id "id")) (codes (editor 'p:persona-id "two words"))))
  (is (equal '((:bad-id "id")) (codes (editor 'p:persona-id ""))))
  (is (equal '((:bad-format "format")) (codes (editor 'p:persona-format "2"))))
  (is (equal '((:missing-locale "locale")) (codes (editor 'p:persona-locale ""
                                                          'p:persona-title '(("" . "Editor"))
                                                          'p:persona-summary '(("" . "S"))
                                                          'p:persona-role '(("" . "R"))))))
  (is (equal '((:missing-display "name")) (codes (editor 'p:persona-name ""))))
  (is (equal '((:missing-display "title")) (codes (editor 'p:persona-title '(("ru" . "Т"))))))
  (is (equal '((:missing-display "summary")) (codes (editor 'p:persona-summary '()))))
  (is (equal '((:missing-role "role")) (codes (editor 'p:persona-role '(("ru" . "x"))))))
  (dolist (bad '("#36c" "3366cc" "#3366cg" "red"))
    (is (equal '((:bad-accent "accent")) (codes (editor 'p:persona-accent bad))) "~S" bad))
  (is (null (codes (editor 'p:persona-accent ""))) "no accent is allowed: the app's default applies")
  (is (equal '((:bad-visibility "visibility")) (codes (editor 'p:persona-visibility :everyone))))
  (is (equal '((:bad-owner "owner")) (codes (editor 'p:persona-owner :nobody))))
  (is (every (lambda (f) (eq :blocking (p:finding-severity f)))
             (p:validate-persona (editor 'p:persona-id "" 'p:persona-name "")))))

;;; --- the quality checks -------------------------------------------------------------------

(defun quality (persona &rest arguments)
  "The code, the field and the severity of each of PERSONA's findings."
  (mapcar (lambda (f) (list (p:finding-code f) (p:finding-field f) (p:finding-severity f)))
          (apply #'p:check-persona persona arguments)))

(test a-good-definition-has-no-finding
  (is (null (quality (editor) :means '("search" "read-document" "write") :corpora '()
                              :excluded-means '("write") :others (list (editor)) :rules "Be honest."
                              :budget 1000))
      "the control for the tests below; it is not its own duplicate"))

(test each-quality-check-has-a-finding
  (is (equal '((:empty-must-not "must-not" :advisory)) (quality (editor 'p:persona-must-not '()))))
  (is (equal '((:empty-must-not "must-not" :advisory)) (quality (editor 'p:persona-must-not '(("en" "" " "))))))
  (is (equal '((:no-samples "samples" :advisory)) (quality (editor 'p:persona-samples '()))))
  (is (equal '((:locale-gap "role" :advisory))
             (quality (editor 'p:persona-tone '(("en" . "Dry.") ("de" . "Trocken."))))))
  (is (null (quality (editor 'p:persona-tone '(("en" . "Dry.") ("de" . " "))))) "a blank part is no text")
  (is (null (quality (editor))) "control: a locale with a role is not a gap")
  (is (equal '((:missing-role "role" :blocking)) (quality (editor 'p:persona-role '(("ru" . "x")))))
      "a default locale without a role is one finding and not two")
  (is (equal '((:means-not-offered "means" :blocking)) (quality (editor) :means '("search"))))
  (is (equal '((:means-not-offered "means" :blocking) (:means-not-offered "means" :blocking))
             (quality (editor) :means '()))
      "an app that offers none, which is not the same as one that does not say")
  (is (equal '((:corpus-not-offered "corpora" :blocking))
             (quality (editor 'p:persona-corpora '("laws")) :corpora '("cases"))))
  (is (equal '((:means-excluded-by-rules "means" :blocking))
             (quality (editor) :means '("search" "read-document") :excluded-means '("search"))))
  (is (equal '((:duplicate-name "name" :advisory))
             (quality (editor) :others (list (editor 'p:persona-id "other" 'p:persona-name "vera lind")))))
  (is (null (quality (editor) :others (list (editor 'p:persona-id "other" 'p:persona-name "Ada"))))))

(test the-length-check-counts-the-rules-and-the-longest-locale
  (flet ((codes-at (budget &rest more)
           (apply #'quality (editor) :budget budget :count-tokens #'length more)))
    (let* ((en (length (p:persona-instructions (editor))))
           (ru (length (p:persona-instructions (editor) :locale "ru")))
           (n (max en ru)))
      (is (/= en ru))
      (is (equal '((:too-long "brief" :blocking)) (codes-at (1- n))))
      (is (equal '((:too-long "brief" :advisory)) (codes-at n)))
      (is (null (codes-at (* 2 n))) "control")
      (is (equal '((:too-long "brief" :blocking)) (codes-at (* 2 n) :rules (make-string (* 2 n) :initial-element #\x)))
          "the app's rules count too")
      (is (search "about" (p:finding-message (first (p:check-persona (editor) :budget 1))))
          "an estimate is called one")
      (is (null (search "about" (p:finding-message (first (p:check-persona (editor) :budget 1
                                                                                     :count-tokens #'length)))))))))

(test the-instructions-hold-each-part-under-a-heading
  (is (equal "## Role
Вы редактируете черновики.

## What you must not do
- Rewrite the user's sentences.
- Invent quotations."
             (p:persona-instructions (editor) :locale "ru"))
      "a part missing in the locale is taken from the default one, and one it does not have is left out"))

(test a-blank-part-counts-as-missing
  (let ((e (editor 'p:persona-role '(("en" . "You edit.") ("ru" . "  ")) 'p:persona-must-not '(("en" "" "Invent.")))))
    (is (equal "## Role
You edit.

## What you must not do
- Invent."
               (p:persona-instructions e :locale "ru")))))

;;; --- teams --------------------------------------------------------------------------------

(defparameter +desk+
  "format: 1
id: desk
locale: en
name: The Desk
title: Two editors
summary: One edits and one checks facts.
members: editor, checker
lead: checker

--- brief
Work from the same draft.

--- brief [ru]
Работайте над одним черновиком.
")

(defun desk (&rest changes)
  (let ((team (p:parse-team +desk+)))
    (loop for (slot value) on changes by #'cddr
          do (funcall (fdefinition `(setf ,slot)) value team))
    team))

(defun checker (&rest changes)
  (apply #'editor 'p:persona-id "checker" 'p:persona-name "Ada" changes))

(defun team-codes (team &rest arguments)
  (mapcar (lambda (f) (list (p:finding-code f) (p:finding-field f) (p:finding-severity f)))
          (if arguments (apply #'p:check-team team arguments) (p:validate-team team))))

(test the-fields-of-a-team-do-not-change-a-persona-s-version
  "Recorded before teams were added. A stored persona's version must not change with a release."
  (is (equal "4e8506db8c12efd050e0597485054316fc114d39883fc78abe410444f8a24471"
             (p:persona-version (editor)))))

(test a-team-file-is-read-and-has-a-version
  (let ((team (desk)))
    (is (equal '("editor" "checker") (p:team-members team)))
    (is (equal "checker" (p:team-lead team)))
    (is (equal "Two editors" (p:localized (p:team-title team) "ru" "en")))
    (is (equal +desk+ (p:team-text team)))
    (is (equal (p:team-version team)
               (p:team-version (p:parse-team (crlf (uiop:frob-substrings +desk+ '("editor, checker") "editor ,checker"))))))
    (is (not (equal (p:team-version team) (p:team-version (desk 'p:team-members '("checker" "editor")))))
        "the order of the members is part of the definition"))
  (signals p:persona-file-invalid (p:parse-team (format nil "id: x~%means: search~%")))
  (signals p:persona-file-invalid (p:parse-team (format nil "id: x~%~%--- role~%You edit.~%")))
  (signals p:persona-file-invalid (p:parse-persona +desk+)))

(test each-rule-for-a-team-has-a-finding
  (is (null (team-codes (desk))) "control")
  (is (null (team-codes (desk 'p:team-lead ""))) "a lead is optional")
  (is (equal '((:bad-id "id" :blocking)) (team-codes (desk 'p:team-id "a b"))))
  (is (equal '((:missing-display "summary" :blocking)) (team-codes (desk 'p:team-summary '()))))
  (is (equal '((:no-members "members" :blocking)) (team-codes (desk 'p:team-members '() 'p:team-lead ""))))
  (is (equal '((:repeated-member "members" :blocking))
             (team-codes (desk 'p:team-members '("editor" "checker" "editor" "editor")))))
  (is (equal '((:team-lead-not-member "lead" :blocking)) (team-codes (desk 'p:team-lead "nobody"))))
  (is (null (team-codes (desk) (list (editor) (checker)))) "control")
  (is (equal '((:team-member-missing "members" :blocking)) (team-codes (desk) (list (editor))))))

(test the-length-of-a-team-is-its-longest-member-s-with-the-team-s-brief
  (let* ((long (checker 'p:persona-brief (list (cons "en" (make-string 500 :initial-element #\x)))))
         (personas (list (editor) long (editor 'p:persona-id "other" 'p:persona-brief
                                                (list (cons "en" (make-string 900 :initial-element #\x))))))
         (n (length (p:persona-instructions long :team (desk)))))
    (is (> n (length (p:persona-instructions long))))
    (is (equal '((:too-long "brief" :blocking)) (team-codes (desk) personas :budget (1- n) :count-tokens #'length)))
    (is (null (team-codes (desk) personas :budget (* 2 n) :count-tokens #'length))
        "control, and a persona outside the team does not count")))

(test the-team-s-brief-comes-before-the-persona-s-parts
  (is (eql 0 (search (format nil "## Your team~%Work from the same draft.~%~%## Role~%")
                     (p:persona-instructions (editor) :team (desk)))))
  (is (eql 0 (search (format nil "## Your team~%Работайте над одним черновиком.~%~%## Role~%Вы")
                     (p:persona-instructions (editor) :team (desk) :locale "ru")))))

(test a-team-s-choices-are-its-members-with-the-lead-first
  (let* ((others (list (editor) (checker) (editor 'p:persona-id "third")))
         (library (p:make-library :shipped others :teams (list (desk)))))
    (flet ((ids (&rest arguments) (mapcar (lambda (c) (getf c :id)) (apply #'p:persona-choices library arguments))))
      (is (equal '("checker" "editor") (ids :team "desk")))
      (is (equal '("editor" "checker" "third") (ids)) "control: without a team, all of them")
      (signals error (ids :team "nobody"))
      (p:edit-persona library (editor 'p:persona-name "Vera B."))
      (is (equal "Vera B." (getf (second (p:persona-choices library :team "desk")) :name))
          "a member's local edit applies in the team"))
    (is (equal "desk" (p:team-id (p:resolve-team library "desk"))))
    (is (null (p:resolve-team library "x")))
    (is (= 1 (length (p:list-teams library)))))
  (let ((library (p:make-library :shipped (list (editor) (checker 'p:persona-visibility :operator)) :teams (list (desk)))))
    (is (equal '("editor") (mapcar (lambda (c) (getf c :id)) (p:persona-choices library :team "desk")))
        "a user does not see the operator's persona, although it leads the team")
    (is (equal '("checker" "editor")
               (mapcar (lambda (c) (getf c :id)) (p:persona-choices library :team "desk" :caller :operator)))))
  (signals p:persona-invalid (p:make-library :shipped (list (editor)) :teams (list (desk))))
  (signals error (p:make-library :shipped (list (editor) (checker)) :teams (list (desk) (desk)))))

(test a-team-is-edited-authored-reverted-and-deleted
  (let* ((personas (list (editor) (checker))) (store (p:make-memory-persona-store))
         (library (p:make-library :shipped personas :teams (list (desk)) :team-store store)))
    (flet ((name (id) (let ((team (p:resolve-team library id))) (and team (p:team-name team)))))
      (is (eq :not-edited (nth-value 1 (p:team-diff library "desk"))))
      (p:edit-team library (desk 'p:team-name "Our Desk"))
      (is (equal "Our Desk" (name "desk")))
      (is (equal '(((:name "Our Desk" "The Desk")) :unchanged)
                 (multiple-value-list (p:team-diff library "desk"))))
      (let ((next (p:make-library :shipped personas :teams (list (desk 'p:team-lead "editor")) :team-store store)))
        (is (eq :changed (nth-value 1 (p:team-diff next "desk"))) "a later release ships another one"))
      (is (eq :shipped (p:team-origin (p:team-revert library "desk"))))
      (is (equal "The Desk" (name "desk")))
      (let* ((mine (p:author-persona library (editor 'p:persona-name "Mine")))
             (team (p:author-team library (desk 'p:team-members (list "editor" (p:persona-id mine)) 'p:team-lead "")))
             (id (p:team-id team)))
        (is (eql 0 (search "t-" id)))
        (is (equal (list "desk" id) (mapcar #'p:team-id (p:list-teams library))))
        (is (equal (list "editor" (p:persona-id mine))
                   (mapcar (lambda (c) (getf c :id)) (p:persona-choices library :team id)))
            "an authored persona can be a member")
        (p:delete-persona library (p:persona-id mine))
        (is (equal '("editor") (mapcar (lambda (c) (getf c :id)) (p:persona-choices library :team id)))
            "a deleted member is left out")
        (is (equal '((:team-member-missing "members" :blocking))
                   (team-codes (p:resolve-team library id) (p:list-personas library))))
        (signals p:no-shipped-definition (p:team-diff library id))
        (signals p:no-shipped-definition (p:team-revert library id))
        (is-true (p:delete-team library id))
        (is (null (name id))))
      (signals error (p:delete-team library "desk"))
      (signals p:no-shipped-definition (p:edit-team library (desk 'p:team-id "other")))
      (signals p:persona-invalid (p:edit-team library (desk 'p:team-members '("checker" "nobody"))))
      (signals p:persona-invalid (p:author-team library (desk 'p:team-members '())))
      (is (= 1 (length (p:list-teams library))) "nothing refused was stored"))))

;;; --- values the file cannot hold ------------------------------------------------------------

(test a-value-the-file-would-read-back-as-something-else-is-refused
  (let ((broken (format nil "Vera~%means: shell")) (section (format nil "You edit.~%--- must-not~%Nothing.")))
    (flet ((check (expected &rest changes) (is (equal (list expected) (codes (apply #'editor changes))))))
      ;; The reason: without the check, this name adds a tool.
      (let ((text (p:persona-text (editor 'p:persona-means '() 'p:persona-name broken))))
        (is (equal '("shell") (p:persona-means (p:parse-persona text)))))
      (dolist (slot '((p:persona-name "name") (p:persona-icon "icon") (p:persona-model "model")))
        (check (list :line-break (second slot)) (first slot) broken)
        (check (list :line-break (second slot)) (first slot) (format nil "x~Cy" #\Return)))
      (check '(:line-break "title") 'p:persona-title `(("en" . "Editor") ("ru" . ,broken)))
      (check '(:line-break "summary") 'p:persona-summary `(("en" . ,broken)))
      (check '(:line-break "means") 'p:persona-means (list "search" broken))
      (check '(:bad-name "corpora") 'p:persona-corpora '("laws, cases"))
      (check '(:line-break "must-not") 'p:persona-must-not `(("en" ,broken)))
      (check '(:section-line "must-not") 'p:persona-must-not '(("en" "Invent." "--- brief")))
      ;; An item is trimmed when it is read, so it is checked as it will be read.
      (check '(:section-line "must-not") 'p:persona-must-not '(("en" "  --- brief")))
      (check '(:section-line "samples") 'p:persona-samples `(("en" ,(format nil "~C--- brief" #\Tab))))
      (check '(:missing-display "name") 'p:persona-name "  ")
      (check '(:missing-display "title") 'p:persona-title `(("en" . ,(string #\Tab))))
      (check '(:missing-role "role") 'p:persona-role `(("en" . ,(format nil " ~% "))))
      (check '(:section-line "samples") 'p:persona-samples '(("en" "--- brief")))
      (check '(:section-line "role") 'p:persona-role `(("en" . ,section)))
      (check '(:section-line "brief") 'p:persona-brief '(("en" . "--- role")))
      (check '(:bad-locale "title") 'p:persona-title '(("en" . "Editor") ("r]u" . "x")))
      (check '(:repeated-locale "tone") 'p:persona-tone '(("en" . "Dry.") ("en" . "Warm.")))))
  (is (null (codes (editor 'p:persona-brief (list (cons "en" (format nil "a --- b~%---~%----~%name: x"))))))
      "control: hyphens and colons that start nothing")
  (signals p:persona-invalid
    (p:author-persona (p:make-library :shipped '()) (editor 'p:persona-name (format nil "x~%means: shell")))))

(test a-team-s-values-are-checked-too
  (let ((broken (format nil "x~%lead: editor")))
    (is (equal '((:line-break "name" :blocking)) (team-codes (desk 'p:team-name broken))))
    (is (equal '((:line-break "icon" :blocking)) (team-codes (desk 'p:team-icon broken))))
    (is (equal '((:section-line "brief" :blocking)) (team-codes (desk 'p:team-brief '(("en" . "--- brief [de]"))))))
    (is (equal '((:bad-name "members" :blocking)) (team-codes (desk 'p:team-members '("checker" "a,b")))))))

(test a-persona-with-spaces-around-an-item-has-the-version-it-is-read-back-with
  (let ((spaced (editor 'p:persona-must-not '(("en" "  One. " " " "Two.")) 'p:persona-means '(" " "search"))))
    (is (equal (p:persona-version spaced) (p:persona-version (p:parse-persona (p:persona-text spaced)))))
    (is (equal (p:persona-version spaced)
               (p:persona-version (editor 'p:persona-must-not '(("en" "One." "Two.")) 'p:persona-means '("search")))))))

(test a-persona-with-no-finding-reads-back-as-it-was
  "Values made of the pieces the file format uses: each persona either has a finding or comes back the same."
  (let ((pieces (list "a" " " ":" "," "[ru]" "]" "---" "--- " "#." "means: x" "role" (string #\Newline)
                      (string #\Return) (string #\Tab)))
        (state (sb-ext:seed-random-state 1547)) (refused 0) (kept 0))
    (labels ((text ()
               ;; Half of them start with a piece, and half with a letter, so that enough pass.
               (format nil "~:[~;x~]~{~A~}" (zerop (random 2 state))
                       (loop repeat (random 5 state) collect (elt pieces (random (length pieces) state)))))
             (tidy (s) (string-trim '(#\Space #\Tab) s))
             (kept-texts (texts tidy)
               (remove "" (mapcar (lambda (e) (cons (car e) (funcall tidy (cdr e)))) texts) :key #'cdr :test #'equal))
             (items (list) (remove "" (mapcar #'tidy list) :test #'string=))
             (same (a b)
               ;; Blank texts and items are not written, and the lists of names are sorted.
               (and (equal (tidy (p:persona-name a)) (p:persona-name b))
                    (equal (tidy (p:persona-icon a)) (p:persona-icon b))
                    (equal (kept-texts (p:persona-title a) #'tidy) (p:persona-title b))
                    (equal (sort (remove-duplicates (items (p:persona-means a)) :test #'string=) #'string<)
                           (p:persona-means b))
                    (equal (kept-texts (p:persona-role a) #'praxeon/persona/core:normalize-text) (p:persona-role b))
                    (equal (items (rest (first (p:persona-must-not a)))) (rest (first (p:persona-must-not b)))))))
      (loop repeat 4000
            for a = (editor 'p:persona-name (text) 'p:persona-icon (text) 'p:persona-title (list (cons "en" (text)))
                            'p:persona-means (list (text) (text)) 'p:persona-role (list (cons "en" (text)))
                            'p:persona-must-not (list (list "en" (text) (text))))
            do (if (p:validate-persona a)
                   (incf refused)
                   (let ((b (p:parse-persona (p:persona-text a))))
                     (cond ((not (same a b)) (fail "no finding, and read back as something else: ~S" (p:persona-text a)))
                           ((p:validate-persona b) (fail "what was read back has the findings ~S: ~S" (codes b) (p:persona-text a)))
                           ((string/= (p:persona-text a) (p:persona-text b)) (fail "another text: ~S" (p:persona-text a)))
                           (t (incf kept))))))
      (is (< 50 refused))
      (is (< 50 kept) "~D of 4000 had no finding" kept))))

;;; --- files on disk ------------------------------------------------------------------------

(defmacro with-fresh-directory ((dir) &body body)
  "BODY with DIR bound to a new directory whose name no earlier run used."
  `(let ((,dir (uiop:ensure-directory-pathname
                (merge-pathnames (format nil "persona-tests-~A-~36R/"
                                         (get-universal-time) (random (expt 2 64) (make-random-state t)))
                                 (uiop:temporary-directory)))))
     (ensure-directories-exist ,dir)
     (unwind-protect (progn ,@body)
       (uiop:delete-directory-tree ,dir :validate t :if-does-not-exist :ignore))))

(defun write-file (path text)
  (ensure-directories-exist path)
  (with-open-file (out path :direction :output :external-format :utf-8 :if-exists :supersede)
    (write-string text out)))

(test a-directory-of-definitions-is-loaded-and-checked
  (with-fresh-directory (dir)
    (write-file (merge-pathnames "personas/editor.persona" dir) +editor+)
    (write-file (merge-pathnames "personas/scout.persona" dir)
                (uiop:frob-substrings +editor+ '("id: editor") "id: scout"))
    (let ((personas (p:load-persona-directory dir)))
      (is (equal '("editor" "scout") (mapcar #'p:persona-id personas))))
    (write-file (merge-pathnames "personas/bad.persona" dir)
                (uiop:frob-substrings +editor+ '("id: editor") "id: two words"))
    (handler-case (progn (p:load-persona-directory dir) (fail "a bad file was loaded"))
      (p:persona-invalid (c)
        (is (equal "two words" (p:persona-invalid-id c)))
        (is (equal '(:bad-id) (mapcar #'p:finding-code (p:persona-invalid-findings c))))))))

;;; --- the store and the library -----------------------------------------------------------------

(test a-directory-s-teams-are-its-second-value
  (with-fresh-directory (dir)
    (write-file (merge-pathnames "personas/editor.persona" dir) +editor+)
    (is (null (nth-value 1 (p:load-persona-directory dir))) "control: no teams")
    (write-file (merge-pathnames "teams/desk.team" dir) +desk+)
    (handler-case (progn (p:load-persona-directory dir) (fail "a team with a missing member was loaded"))
      (p:persona-invalid (c)
        (is (equal "desk" (p:persona-invalid-id c)))
        (is (equal '(:team-member-missing) (mapcar #'p:finding-code (p:persona-invalid-findings c))))))
    (write-file (merge-pathnames "personas/checker.persona" dir) (p:persona-text (checker)))
    (multiple-value-bind (personas teams) (p:load-persona-directory dir)
      (is (equal '("checker" "editor") (mapcar #'p:persona-id personas)))
      (is (equal '("desk") (mapcar #'p:team-id teams)))
      (is (p:make-library :shipped personas :teams teams)))))

(test the-memory-store-keeps-copies
  (let ((s (p:make-memory-persona-store))
        (e (editor)))
    (p:persona-put s e)
    (setf (p:persona-name e) "Changed")
    (is (equal "Vera Lind" (p:persona-name (p:persona-get s "editor"))))
    (is (equal '("editor") (mapcar #'p:persona-id (p:persona-list s))))
    (is-true (p:persona-delete s "editor"))
    (is (null (p:persona-get s "editor")))
    (is-false (p:persona-delete s "editor"))))

(defun library (&rest shipped)
  (p:make-library :shipped (or shipped (list (editor)))))

(test an-update-keeps-where-a-definition-came-from
  (let* ((lib (p:make-library :shipped (list (editor)) :teams '())) (new (p:author-persona lib (editor))))
    (setf (p:persona-name new) "Nia" (p:persona-origin new) :edited)
    (is (eq :authored (p:persona-origin (p:update-persona lib new))))
    (is (equal "Nia" (p:persona-name (p:resolve-persona lib (p:persona-id new)))))
    (setf (p:persona-name new) "")
    (signals p:persona-invalid (p:update-persona lib new))
    (signals error (p:update-persona lib (editor)) "nothing local has that id")
    ;; An edit that outlives its shipped definition keeps the version it was copied from.
    (let* ((edit (p:edit-persona lib (editor 'p:persona-name "E"))) (base (p:persona-base-version edit))
           (later (p:make-library :shipped '() :store (p:library-store lib))))
      (is (equal base (p:persona-base-version (p:update-persona later (editor 'p:persona-name "E2")))))
      (is (eq :edited (p:persona-origin (p:resolve-persona later "editor")))))
    (let ((team (p:author-team lib (p:make-team :name "T" :title '(("en" . "T")) :summary '(("en" . "S")) :members '("editor")))))
      (setf (p:team-name team) "T2")
      (is (eq :authored (p:team-origin (p:update-team lib team))))
      (is (equal "T2" (p:team-name (p:resolve-team lib (p:team-id team)))))
      (setf (p:team-members team) '("nobody"))
      (signals p:persona-invalid (p:update-team lib team)))))

(test an-edit-replaces-the-shipped-definition-and-reverts
  (let* ((lib (library))
         (shipped-version (p:persona-version (p:resolve-persona lib "editor"))))
    (is (eq :shipped (p:persona-origin (p:resolve-persona lib "editor"))))
    (is (equal '(() :not-edited) (multiple-value-list (p:persona-diff lib "editor"))))
    (p:edit-persona lib (editor 'p:persona-name "Vera"))
    (let ((r (p:resolve-persona lib "editor")))
      (is (eq :edited (p:persona-origin r)))
      (is (equal "Vera" (p:persona-name r)))
      (is (equal shipped-version (p:persona-base-version r))))
    (multiple-value-bind (diff status) (p:persona-diff lib "editor")
      (is (eq :unchanged status) "the shipped definition is the one the edit was copied from")
      (is (equal '((:name "Vera" "Vera Lind")) diff)))
    (is (equal '("editor") (mapcar #'p:persona-id (p:list-personas lib))) "the edit stands in for it")
    (is (equal "Vera Lind" (p:persona-name (p:persona-revert lib "editor"))))
    (is (eq :shipped (p:persona-origin (p:resolve-persona lib "editor"))) "reverted")))

(test a-shipped-definition-that-changed-or-went-away-is-reported
  (let* ((store (p:make-memory-persona-store))
         (lib (p:make-library :shipped (list (editor)) :store store)))
    (p:edit-persona lib (editor 'p:persona-name "Vera"))
    ;; A later release changes the shipped definition.
    (let ((next (p:make-library :shipped (list (editor 'p:persona-title '(("en" . "Copy editor"))))
                                :store store)))
      (is (eq :changed (nth-value 1 (p:persona-diff next "editor")))))
    ;; A later release stops shipping it: the edit keeps working, and revert has nothing to go to.
    (let ((gone (p:make-library :shipped '() :store store)))
      (is (equal "Vera" (p:persona-name (p:resolve-persona gone "editor"))))
      (is (eq :not-shipped (nth-value 1 (p:persona-diff gone "editor"))))
      (is (equal '("editor") (mapcar #'p:persona-id (p:list-personas gone))))
      (signals p:no-shipped-definition (p:persona-revert gone "editor")))))

(test an-authored-persona-gets-an-id-no-shipped-definition-can-have
  (let* ((lib (library))
         (a (p:author-persona lib (editor 'p:persona-name "Mine"))))
    (is (eq :authored (p:persona-origin a)))
    (is (not (equal "editor" (p:persona-id a))) "the id it came with is replaced")
    (is (eql 0 (search "p-" (p:persona-id a))))
    (is (null (p:validate-persona a)) "the generated id passes the id rule")
    (is (equal (list "editor" (p:persona-id a)) (mapcar #'p:persona-id (p:list-personas lib))))
    (signals p:no-shipped-definition (p:persona-diff lib (p:persona-id a)))
    (signals p:no-shipped-definition (p:persona-revert lib (p:persona-id a)))
    (signals error (p:delete-persona lib "editor") "a shipped persona is reverted, not deleted")
    (is-true (p:delete-persona lib (p:persona-id a)))
    (is (null (p:resolve-persona lib (p:persona-id a))))))

(test only-a-shipped-persona-can-be-edited-and-only-a-valid-one-saved
  (let ((lib (library)))
    (signals p:no-shipped-definition (p:edit-persona lib (editor 'p:persona-id "other")))
    (signals p:persona-invalid (p:edit-persona lib (editor 'p:persona-accent "red")))
    (signals p:persona-invalid (p:author-persona lib (editor 'p:persona-role '())))
    (is (null (p:persona-list (p:library-store lib))) "nothing invalid was stored")))

;;; --- choosing one ------------------------------------------------------------------------------

(defun staff ()
  (library (editor)
           (editor 'p:persona-id "auditor" 'p:persona-name "Ada"
                   'p:persona-visibility :operator 'p:persona-icon "shield"
                   'p:persona-accent "")))

(test select-persona-takes-the-first-scope-that-exists-and-is-visible
  (let ((lib (staff)))
    (is (equal "editor" (p:persona-id (p:select-persona lib '(nil "missing" "editor" "auditor")))))
    (is (equal "editor" (p:persona-id (p:select-persona lib '("auditor" "editor"))))
        "a user does not get an operator's persona, even when it is named first")
    (is (equal "auditor" (p:persona-id (p:select-persona lib '("auditor" "editor") :caller :operator))))
    (is (null (p:select-persona lib '("missing" nil))))))

(test persona-choices-gives-the-pane-what-it-agreed-on
  (let* ((lib (staff))
         (user (p:persona-choices lib :locale "ru"))
         (operator (p:persona-choices lib :caller :operator :default-accent "#112233")))
    (is (equal '("editor") (mapcar (lambda (c) (getf c :id)) user))
        "an operator's persona never appears to a user")
    (is (equal '("editor" "auditor") (mapcar (lambda (c) (getf c :id)) operator)))
    (let ((e (first user)))
      (is (equal "Редактор" (getf e :title)) "the title in the locale asked for")
      (is (equal "Reads a draft and says what to cut." (getf e :summary)) "falls back to the default")
      (is (equal "#3366cc" (getf e :accent)))
      (is (equal "VL" (getf e :initials)))
      (is (not (member :icon e)) "exactly one of :icon and :initials")
      (is (= 64 (length (getf e :version)))))
    (let ((a (second operator)))
      (is (equal "shield" (getf a :icon)))
      (is (not (member :initials a)))
      (is (equal "#112233" (getf a :accent)) "a persona with no accent gets the app's default"))
    (dolist (c operator)
      (is (every (lambda (ch) (or (alphanumericp ch) (member ch '(#\_ #\-)))) (getf c :id))))
    (signals error (p:persona-choices lib :default-accent "grey"))))
